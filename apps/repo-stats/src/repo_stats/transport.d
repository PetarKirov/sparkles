/**
GitHub GraphQL + REST transport layer with a DbI capability seam
(`isGitHubTransport!T`), rate-limit gate, retry/backoff, and token resolution.
*/
module repo_stats.transport;

import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;
import std.algorithm.searching : canFind, startsWith;
import std.conv : to;
import std.datetime.systime : Clock;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import std.net.curl : HTTP;
import std.process : environment, execute;
import std.string : indexOf, strip, toLower;

import sparkles.base.expected : Expected, err, ok;
import sparkles.base.sync : Mutex;

@safe:

struct GraphQLErrorItem
{
    string type;
    string message;
}

struct GraphQLResponse
{
    JSONValue data;
    GraphQLErrorItem[] errors;
    int cost;
    int remaining = -1;
}

struct RestResponse
{
    int status;
    string body;
    string linkHeader;
}

struct TransportError
{
    string message;
    int httpStatus;
    bool rateLimited;
}

/// Capability trait for GitHub API transports (allows offline mock transports in tests).
enum bool isGitHubTransport(T) = __traits(compiles, (ref T t) {
    Expected!(GraphQLResponse, TransportError) g = t.graphql("query {}", JSONValue.init);
    Expected!(RestResponse, TransportError) r = t.rest("/repos/a/b");
});

/// Shared pause gate when GitHub signals a primary or secondary rate limit.
struct RateLimitGate
{
    private MonoTime pausedUntil_;
    private Mutex mu_;

    void pauseFor(Duration d) @trusted
    {
        const target = MonoTime.currTime + d;
        mu_.lock();
        scope (exit) mu_.unlock();
        if (target > pausedUntil_)
            pausedUntil_ = target;
    }

    Duration remainingPause() @trusted
    {
        mu_.lock();
        scope (exit) mu_.unlock();
        const now = MonoTime.currTime;
        return pausedUntil_ > now ? pausedUntil_ - now : Duration.zero;
    }

    void waitIfPaused() @trusted
    {
        const rem = remainingPause();
        if (rem > Duration.zero)
            Thread.sleep(rem);
    }
}

struct TransportStats
{
    size_t graphqlCalls;
    size_t restCalls;
    size_t graphqlCost;
}

/// Production GitHub API transport backed by `std.net.curl : HTTP`.
struct CurlGitHubTransport
{
    enum apiBase = "https://api.github.com";

    string token;
    bool verbose;
    RateLimitGate gate;
    TransportStats stats;
    private Mutex statsMu_;

    this(string token, bool verbose = false) @safe
    {
        this.token = token;
        this.verbose = verbose;
    }

    Expected!(GraphQLResponse, TransportError) graphql(scope const(char)[] query, JSONValue variables = JSONValue.init) @trusted
    {
        import std.array : appender;

        const fullQuery = appendRateLimitField(query);
        JSONValue payload = JSONValue.emptyObject;
        payload["query"] = fullQuery;
        if (variables.type == JSONType.object)
            payload["variables"] = variables;
        const bodyStr = payload.toString();

        enum int maxRateLimitRetries = 5;
        int limitRetries = 0;

        for (int attempt = 0; ; attempt++)
        {
            gate.waitIfPaused();
            auto res = doRequest("POST", apiBase ~ "/graphql", bodyStr, "application/json");
            if (res.hasError)
            {
                if (attempt >= 4)
                    return err!GraphQLResponse(res.error);
                Thread.sleep((1000 * (1 << attempt)).msecs);
                continue;
            }

            const lim = handleLimit(res.value.status, res.value.headers, res.value.body, limitRetries);
            if (lim == LimitAction.retry)
                continue;
            if (lim == LimitAction.exhausted)
                return err!GraphQLResponse(TransportError(
                    "GraphQL HTTP " ~ res.value.status.to!string ~ ": rate limit retries exhausted",
                    res.value.status, rateLimited: true));
            if (res.value.status >= 500 && attempt < 3)
            {
                Thread.sleep((2000 * (1 << attempt)).msecs);
                continue;
            }

            {
                statsMu_.lock();
                scope (exit) statsMu_.unlock();
                stats.graphqlCalls++;
            }

            JSONValue parsed;
            try
                parsed = parseJSON(res.value.body);
            catch (JSONException e)
                return err!GraphQLResponse(TransportError("GraphQL invalid JSON: " ~ e.msg, res.value.status));

            GraphQLErrorItem[] errors;
            bool gqlRateLimited;
            if ("errors" in parsed && parsed["errors"].type == JSONType.array)
            {
                foreach (e; parsed["errors"].array)
                {
                    string t = ("type" in e && e["type"].type == JSONType.string) ? e["type"].str : "";
                    string m = ("message" in e && e["message"].type == JSONType.string) ? e["message"].str : "";
                    if (t == "RATE_LIMITED" || m.toLower().canFind("rate limit"))
                        gqlRateLimited = true;
                    errors ~= GraphQLErrorItem(t, m);
                }
            }

            if (gqlRateLimited)
            {
                if (limitRetries < maxRateLimitRetries)
                {
                    limitRetries++;
                    gate.pauseFor(rateLimitPauseDuration(res.value.headers, limitRetries));
                    continue;
                }
                string msg = errors.length ? errors[0].message : "GraphQL RATE_LIMITED";
                return err!GraphQLResponse(TransportError(
                    "GraphQL rate limit retries exhausted: " ~ msg, res.value.status, rateLimited: true));
            }

            if (res.value.status < 200 || res.value.status >= 300 || !("data" in parsed) || parsed["data"].type != JSONType.object)
            {
                string msg = errors.length ? errors[0].message : res.value.body[0 .. res.value.body.length < 200 ? $ : 200];
                return err!GraphQLResponse(TransportError("GraphQL HTTP " ~ res.value.status.to!string ~ ": " ~ msg, res.value.status));
            }

            GraphQLResponse outRes;
            outRes.data = parsed["data"];
            outRes.errors = errors;
            if ("rateLimit" in outRes.data && outRes.data["rateLimit"].type == JSONType.object)
            {
                auto rl = outRes.data["rateLimit"];
                if ("cost" in rl && rl["cost"].type == JSONType.integer)
                {
                    outRes.cost = cast(int) rl["cost"].integer;
                    statsMu_.lock();
                    stats.graphqlCost += outRes.cost;
                    statsMu_.unlock();
                }
                if ("remaining" in rl && rl["remaining"].type == JSONType.integer)
                {
                    outRes.remaining = cast(int) rl["remaining"].integer;
                    if (outRes.remaining < 100)
                        gate.pauseFor(60.seconds);
                }
            }
            return ok!TransportError(outRes);
        }
    }

    Expected!(RestResponse, TransportError) rest(scope const(char)[] pathAndQuery) @trusted
    {
        int limitRetries = 0;
        for (int attempt = 0; ; attempt++)
        {
            gate.waitIfPaused();
            auto res = doRequest("GET", apiBase ~ pathAndQuery.idup, null, "application/vnd.github+json");
            if (res.hasError)
            {
                if (attempt >= 4)
                    return err!RestResponse(res.error);
                Thread.sleep((1000 * (1 << attempt)).msecs);
                continue;
            }
            const lim = handleLimit(res.value.status, res.value.headers, res.value.body, limitRetries);
            if (lim == LimitAction.retry)
                continue;
            if (lim == LimitAction.exhausted)
                return err!RestResponse(TransportError(
                    "REST HTTP " ~ res.value.status.to!string ~ ": rate limit retries exhausted",
                    res.value.status, rateLimited: true));
            if (res.value.status >= 500 && attempt < 3)
            {
                Thread.sleep((2000 * (1 << attempt)).msecs);
                continue;
            }

            {
                statsMu_.lock();
                scope (exit) statsMu_.unlock();
                stats.restCalls++;
            }

            if (auto rem = "x-ratelimit-remaining" in res.value.headers)
            {
                try
                {
                    if ((*rem).to!int < 50)
                        gate.pauseFor(30.seconds);
                }
                catch (Exception) {}
            }

            string link;
            if (auto l = "link" in res.value.headers)
                link = *l;
            return ok!TransportError(RestResponse(res.value.status, res.value.body, link));
        }
    }

    private struct RawHttpResult
    {
        int status;
        string body;
        string[string] headers;
    }

    private Expected!(RawHttpResult, TransportError) doRequest(string method, string url, string postBody, string accept) @trusted
    {
        import std.array : appender;

        try
        {
            auto http = HTTP(url);
            http.addRequestHeader("Authorization", "bearer " ~ token);
            http.addRequestHeader("User-Agent", "sparkles-repo-stats");
            http.addRequestHeader("Accept", accept);
            http.addRequestHeader("X-GitHub-Api-Version", "2022-11-28");
            if (method == "POST")
            {
                http.method = HTTP.Method.post;
                http.addRequestHeader("Content-Type", "application/json");
                http.setPostData(postBody, "application/json");
            }
            else
            {
                http.method = HTTP.Method.get;
            }

            auto buf = appender!string();
            string[string] headers;
            http.onReceive = (ubyte[] chunk) {
                buf.put(cast(const(char)[]) chunk);
                return chunk.length;
            };
            http.onReceiveHeader = (in char[] key, in char[] val) {
                headers[key.idup.toLower()] = val.idup;
            };
            http.perform();
            return ok!TransportError(RawHttpResult(http.statusLine.code, buf[], headers));
        }
        catch (Exception e)
        {
            return err!RawHttpResult(TransportError(e.msg, 0));
        }
    }

    private enum LimitAction { none, retry, exhausted }

    private Duration rateLimitPauseDuration(string[string] headers, int retryNum) @trusted
    {
        if (auto ra = "retry-after" in headers)
        {
            try
            {
                const secs = (*ra).to!long;
                const clamped = secs <= 0 ? 1L : (secs + 1 > 300 ? 300L : secs + 1);
                return clamped.seconds;
            }
            catch (Exception) {}
        }
        if (auto rst = "x-ratelimit-reset" in headers)
        {
            try
            {
                const resetEpoch = (*rst).to!long;
                const nowEpoch = Clock.currTime().toUnixTime();
                if (resetEpoch > nowEpoch)
                {
                    const waitSecs = resetEpoch - nowEpoch + 1;
                    return (waitSecs <= 300 ? waitSecs : 300).seconds;
                }
            }
            catch (Exception) {}
        }
        const backoff = 15L * (1L << (retryNum > 4 ? 4 : retryNum));
        return (backoff <= 120 ? backoff : 120).seconds;
    }

    private LimitAction handleLimit(int status, string[string] headers, const(char)[] bodyText, ref int limitRetries) @trusted
    {
        enum int maxRateLimitRetries = 5;
        if (status != 403 && status != 429)
            return LimitAction.none;

        bool isRateLimit = (status == 429);
        if (!isRateLimit && ("retry-after" in headers) !is null)
            isRateLimit = true;
        if (!isRateLimit)
        {
            if (auto rem = "x-ratelimit-remaining" in headers)
                if (*rem == "0")
                    isRateLimit = true;
        }
        if (!isRateLimit && bodyText.length > 0 && bodyText.toLower().canFind("rate limit"))
            isRateLimit = true;

        if (!isRateLimit)
            return LimitAction.none;
        if (limitRetries >= maxRateLimitRetries)
            return LimitAction.exhausted;
        limitRetries++;
        gate.pauseFor(rateLimitPauseDuration(headers, limitRetries));
        return LimitAction.retry;
    }
}

private string appendRateLimitField(scope const(char)[] query) @safe pure
{
    size_t lastBrace = query.length;
    foreach_reverse (i, c; query)
    {
        if (c == '}')
        {
            lastBrace = i;
            break;
        }
    }
    if (lastBrace == query.length)
        return query.idup;
    return query[0 .. lastBrace].idup ~ " rateLimit { cost remaining resetAt } " ~ query[lastBrace .. $].idup;
}

/// Resolves a GitHub API token from `GITHUB_TOKEN`, `GH_TOKEN`, or `gh auth token`.
Expected!(string, string) resolveToken() @trusted
{
    if (auto t = environment.get("GITHUB_TOKEN"))
        if (t.length) return ok!string(t);
    if (auto t = environment.get("GH_TOKEN"))
        if (t.length) return ok!string(t);
    try
    {
        auto res = execute(["gh", "auth", "token"]);
        auto tok = res.output.strip;
        if (res.status == 0 && tok.length)
            return ok!string(tok);
    }
    catch (Exception) {}
    return err!string("No GitHub token: set GITHUB_TOKEN or log in with `gh auth login`.");
}

static assert(isGitHubTransport!CurlGitHubTransport);
