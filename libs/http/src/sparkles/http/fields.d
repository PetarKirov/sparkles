/// The fields of a message: names and values, in order and with repetitions
/// (HM2 to HM8 of `docs/specs/http/messages.md`).
module sparkles.http.fields;

import sparkles.http.errors : callerErr, httpErr, HttpError, HttpErrorKind, httpOk, HttpPhase, HttpResult, Processed;
import sparkles.base.memory_source : MemorySource, SourcedArray;
import sparkles.http.syntax : equalsIgnoringCase, isFieldValue, isToken;

/// A part of a text, by its place in it: it stays right when the text moves.
package struct Span
{
    uint start, length;

    package T[] of(T)(return scope T[] text) const => text[start .. start + length];
}

/// One field. It is valid as long as the message and until a field is added.
struct Field
{
    const(char)[] name, value; ///
    bool isSensitive; /// HM8: never to be shown in an error, a log or an observer
}

/// What a lookup by name gives. There is no way to get one of several values
/// without noticing the others.
struct FieldLookup
{
    size_t count;        /// how often the field occurs
    const(char)[] value; /// its value, if it occurs exactly once

@safe pure nothrow @nogc:
    bool isMissing() const scope => count == 0;  ///
    bool isSingle() const scope => count == 1;   ///
    bool isRepeated() const scope => count > 1;  ///
}

/**
The fields of one message. A program fills one with $(LREF add) and hands it to
a request or a response; an engine fills one with what it received.
*/
struct Fields
{
    private static struct Entry
    {
        Span name, value;
        bool sensitive;
    }

    /// The names and values. In a received head also its first line.
    package SourcedArray!char text;
    private SourcedArray!Entry _entries;

    /// What a field takes besides its text.
    package enum size_t bytesPerEntry = Entry.sizeof;

@safe pure nothrow @nogc:
    @disable this(this);

    ///
    this(return scope MemorySource memory)
    {
        text = SourcedArray!char(memory);
        _entries = SourcedArray!Entry(memory);
    }

    /**
    Adds a field behind the others. Fails for a name or a value that HTTP does
    not allow (HM3, HM4), for a field that the library sets itself (HM5), and
    without memory. `sensitive` marks a value as secret; those of
    `Authorization`, `Proxy-Authorization`, `Cookie` and `Set-Cookie` always are.
    */
    HttpResult!void add(scope const(char)[] name, scope const(char)[] value, bool sensitive = false) scope
    {
        if (!isToken(name))
            return callerErr!void("a field's name is empty or has a byte that names cannot have");
        if (!isFieldValue(value))
            return callerErr!void("a field's value has a control byte, or a blank at an end");
        if (isOwned(name))
            return callerErr!void("the library sets this field itself");
        const at = text.length;
        if (text.put(name) && text.put(value)
            && enter(Span(cast(uint) at, cast(uint) name.length),
                Span(cast(uint)(at + name.length), cast(uint) value.length), sensitive))
            return httpOk();
        text.truncate(at);
        return httpErr!void(HttpError(HttpErrorKind.outOfMemory, HttpPhase.request, Processed.no));
    }

    ///
    size_t length() const scope => _entries.length;

    ///
    Field opIndex(size_t i) const return scope
    {
        const entry = _entries[][i];
        return Field(entry.name.of(text[]), entry.value.of(text[]), entry.sensitive);
    }

    /// Looks a field up, without regard to case.
    FieldLookup get(scope const(char)[] name) const return scope
    {
        FieldLookup found;
        foreach (ref entry; _entries[])
            if (equalsIgnoringCase(entry.name.of(text[]), name))
            {
                found.value = entry.value.of(text[]);
                ++found.count;
            }
        if (found.count > 1)
            found.value = null;
        return found;
    }

    /// The values of every field with this name, in order.
    auto all(return scope const(char)[] name) const return scope
    {
        static struct Values
        {
        @safe pure nothrow @nogc:
            private const(char)[] text, name;
            private const(Entry)[] entries;

            private void find() scope
            {
                while (entries.length && !equalsIgnoringCase(entries[0].name.of(text), name))
                    entries = entries[1 .. $];
            }

            bool empty() const scope => entries.length == 0;
            const(char)[] front() const return scope => entries[0].value.of(text);

            void popFront() scope
            {
                entries = entries[1 .. $];
                find();
            }
        }

        auto values = Values(text[], name, _entries[]);
        values.find();
        return values;
    }

    /// Removes all fields and keeps the memory for the next ones.
    void clear() scope
    {
        text.truncate(0);
        _entries.truncate(0);
    }

    /// Removes the fields whose name `isUnwanted`.
    package void removeAll(alias isUnwanted)() scope
    {
        size_t kept;
        auto entries = _entries[];
        foreach (entry; entries)
            if (!isUnwanted(entry.name.of(text[])))
                entries[kept++] = entry;
        _entries.truncate(kept);
    }

    /// Notes a field whose text is in `text` already; false without memory.
    package bool enter(Span name, Span value, bool sensitive = false) scope
        => _entries.put(Entry(name, value, sensitive || isSecret(name.of(text[]))));

    /// Moves the value of the last field's end; for a field on several lines.
    package void extendLast(uint length) scope
    {
        _entries[][$ - 1].value.length = length;
    }

    package Span lastValue() const scope => _entries[][$ - 1].value;
}

private bool isOneOf(scope const(char)[] name, scope const(string)[] names...) @safe pure nothrow @nogc
{
    foreach (other; names)
        if (equalsIgnoringCase(name, other))
            return true;
    return false;
}

/// HM5: what only the library sets.
package bool isOwned(scope const(char)[] name) @safe pure nothrow @nogc
    => isOneOf(name, "Host", "Content-Length", "Transfer-Encoding", "Connection", "Keep-Alive",
        "Proxy-Connection", "Upgrade", "TE", "Trailer", "Expect");

private bool isSecret(scope const(char)[] name) @safe pure nothrow @nogc
    => isOneOf(name, "Authorization", "Proxy-Authorization", "Cookie", "Set-Cookie");

/// HM7: what means nothing behind a body and must not be believed there.
package bool isDroppedFromTrailers(scope const(char)[] name) @safe pure nothrow @nogc
    => isOwned(name) || isSecret(name);

///
@("fields.Fields.lookup")
@safe pure nothrow @nogc unittest
{
    Fields fields;
    assert(!fields.add("Accept", "text/html").hasError);
    assert(!fields.add("X-One", "1").hasError);
    assert(!fields.add("x-one", "2").hasError);

    assert(fields.length == 3 && fields[0].name == "Accept" && fields[2].value == "2");
    assert(fields.get("accept").value == "text/html");
    assert(fields.get("Missing").isMissing);
    const both = fields.get("X-ONE");
    assert(both.isRepeated && both.value is null);
    size_t n;
    foreach (value; fields.all("X-One"))
        assert(value == (n++ == 0 ? "1" : "2"));
    assert(n == 2);
}

/// HM5: a program cannot set what decides where a message ends.
@("fields.Fields.owned")
@safe pure nothrow @nogc unittest
{
    static immutable string[3][10] spellings = [
        ["Host", "host", "HOST"], ["Content-Length", "content-length", "cONTENT-LENGTH"],
        ["Transfer-Encoding", "transfer-encoding", "TRANSFER-ENCODING"],
        ["Connection", "connection", "CONNECTION"], ["Keep-Alive", "keep-alive", "KEEP-ALIVE"],
        ["Proxy-Connection", "proxy-connection", "PROXY-CONNECTION"], ["Upgrade", "upgrade", "UPGRADE"],
        ["TE", "te", "tE"], ["Trailer", "trailer", "TRAILER"], ["Expect", "expect", "EXPECT"],
    ];
    Fields fields;
    foreach (ref names; spellings)
        foreach (name; names)
            assert(fields.add(name, "x").error.kind == HttpErrorKind.invalidRequest, name);
    assert(fields.add(":path", "/").hasError);
    assert(fields.length == 0);
}

/// HM3, HM4: every byte at the start, in the middle and at the end.
@("fields.Fields.everyByte")
@safe pure nothrow @nogc unittest
{
    Fields fields;
    foreach (uint n; 0 .. 256)
        foreach (at; 0 .. 3)
        {
            char[3] text = 'x';
            text[at] = cast(char) n;
            fields.clear();
            assert(fields.add(text[], "v").hasError == !isToken(text[]));
            const blankEdge = at != 1 && (n == ' ' || n == '\t');
            assert(fields.add("name", text[]).hasError == (n < 32 && n != 9 || n == 127 || blankEdge));
        }
}

/// HM8: some fields are always secret, others when the program says so.
@("fields.Fields.sensitive")
@safe pure nothrow @nogc unittest
{
    Fields fields;
    foreach (name; ["authorization", "Proxy-Authorization", "COOKIE", "Set-Cookie"])
        cast(void) fields.add(name, "x");
    cast(void) fields.add("X-Key", "x", sensitive: true);
    cast(void) fields.add("X-Other", "x");
    foreach (i; 0 .. fields.length)
        assert(fields[i].isSensitive == (i != 5));
}

/// Without memory a field is added whole or not at all.
@("fields.Fields.noMemory")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.memory_source : CountingSource;

    foreach (refused; 0 .. 2)
    {
        CountingSource counted;
        counted.refuseFrom = refused;
        auto fields = Fields(counted.source);
        assert(fields.add("Name", "value").error.kind == HttpErrorKind.outOfMemory);
        assert(fields.length == 0 && fields.text.length == 0);
    }
}
