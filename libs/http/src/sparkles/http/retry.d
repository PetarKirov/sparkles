/**
When a client may send a request again, as far as the request and the server's answer
decide it (section 5 of `docs/specs/http/client.md`).
*/
module sparkles.http.retry;

import core.time : Duration, msecs, seconds;

import sparkles.http.dates : readHttpDate;
import sparkles.http.fields : Fields;
import sparkles.http.syntax : isDigit;

/// Whether doing a request twice has the same effect as doing it once. Names of
/// methods have a case, and a method that is not known here may do anything.
bool isIdempotent(scope const(char)[] method) @safe pure nothrow @nogc
{
    static immutable string[6] names = ["GET", "HEAD", "OPTIONS", "TRACE", "PUT", "DELETE"];
    foreach (name; names)
        if (method == name)
            return true;
    return false;
}

/**
Repeating after the statuses 429 and 503, and when no connection could be made (HC24).
A value as it is by default does none of that.
*/
struct RetryPolicy
{
    /// The attempts in all, the first included. With 0 or 1 nothing is repeated.
    uint attempts;

    /// The longest pause before the second attempt. It doubles for each further one, and
    /// a random part of up to a half is taken off.
    Duration firstDelay = 250.msecs;

    /// No pause is longer. A response whose `Retry-After` asks for more is final.
    Duration longestDelay = 10.seconds;

@safe pure nothrow @nogc:
    /// The most attempts that a policy may ask for.
    enum uint maxAttempts = 16;

    ///
    bool isValid() const
        => attempts <= maxAttempts && firstDelay >= Duration.zero && longestDelay >= firstDelay;

    /// Whether a status is one that passes.
    static bool repeats(uint status) => status == 429 || status == 503;

    /// The pause after `done` attempts. `random` has any value.
    Duration delayAfter(uint done, uint random) const
    in (done >= 1)
    {
        Duration whole = firstDelay;
        foreach (_; 1 .. done)
        {
            if (whole >= longestDelay)
                break;
            whole *= 2;
        }
        if (whole > longestDelay)
            whole = longestDelay;
        return whole - whole / 2 * (random % 1024) / 1024;
    }
}

/// What an origin has left for repetitions: one for ten requests. It begins with ten and
/// never saves more.
struct RetryBudget
{
    private enum ubyte price = 10, most = 10 * price;
    private ubyte _credit = most;

@safe pure nothrow @nogc:
    /// A request was made for the first time.
    void earn()
    {
        _credit += _credit < most;
    }

    /// Pays for a repetition, if there is enough.
    bool pay()
    {
        if (_credit < price)
            return false;
        _credit -= price;
        return true;
    }
}

/**
The pause that a response asks for in `Retry-After`, or `Duration.max` if it does not. A
date counts from the response's own `Date`, so that no clock has to be right.
*/
Duration retryAfter(ref const Fields fields) @safe pure nothrow @nogc
{
    const asked = fields.get("Retry-After");
    if (!asked.isSingle || asked.value.length == 0)
        return Duration.max;
    ulong count;
    foreach (c; asked.value)
    {
        if (!isDigit(c))
        {
            const from = readHttpDate(fields.get("Date").value), until = readHttpDate(asked.value);
            if (from == long.min || until == long.min)
                return Duration.max;
            return until <= from ? Duration.zero : (until - from).seconds;
        }
        if (count < 1_000_000_000)
            count = count * 10 + (c - '0');
    }
    return count.seconds;
}

@("retry.isIdempotent")
@safe pure nothrow @nogc unittest
{
    assert(isIdempotent("PUT") && isIdempotent("GET"));
    assert(!isIdempotent("POST") && !isIdempotent("PATCH") && !isIdempotent("get") && !isIdempotent("FROB"));
}

/// The pauses double up to the cap, and a half of each is left to chance.
@("retry.RetryPolicy.delays")
@safe pure nothrow @nogc unittest
{
    const policy = RetryPolicy(5, 100.msecs, 1.seconds);
    static immutable uint[6] whole = [100, 200, 400, 800, 1000, 1000];
    foreach (i, most; whole)
    {
        assert(policy.delayAfter(cast(uint) i + 1, 0) == most.msecs);
        foreach (random; [1, 1023, uint.max])
        {
            const delay = policy.delayAfter(cast(uint) i + 1, random);
            assert(delay < most.msecs && delay > most.msecs / 2);
        }
    }
    assert(RetryPolicy().isValid && RetryPolicy().attempts == 0);
    assert(!RetryPolicy(17).isValid && !RetryPolicy(2, 2.seconds, 1.seconds).isValid);
}

@("retry.RetryBudget")
@safe pure nothrow @nogc unittest
{
    RetryBudget budget;
    foreach (_; 0 .. 10)
        assert(budget.pay);
    assert(!budget.pay);
    foreach (_; 0 .. 9)
        budget.earn;
    assert(!budget.pay);
    budget.earn;
    assert(budget.pay && !budget.pay);
    foreach (_; 0 .. 1000)
        budget.earn;
    foreach (_; 0 .. 10)
        assert(budget.pay);
    assert(!budget.pay);
}

@("retry.retryAfter")
@safe pure nothrow @nogc unittest
{
    static Duration asked(string value, string date = null)
    {
        Fields fields;
        cast(void) fields.add("Retry-After", value);
        if (date.length)
            cast(void) fields.add("Date", date);
        return retryAfter(fields);
    }

    assert(asked("0") == Duration.zero && asked("120") == 120.seconds);
    assert(asked("99999999999999999999") > 1_000_000.seconds);
    enum now = "Sun, 06 Nov 1994 08:49:37 GMT", later = "Sun, 06 Nov 1994 08:50:37 GMT";
    assert(asked(later, now) == 60.seconds && asked(now, later) == Duration.zero);
    foreach (wrong; ["-1", "1.5", "soon", later])
        assert(asked(wrong) == Duration.max);
    Fields none;
    assert(retryAfter(none) == Duration.max);
}
