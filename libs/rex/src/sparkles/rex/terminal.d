/**
What the programs of a remote terminal report (`TRX9`): the payloads of its block
events and of the methods that go with them, and $(LREF RexCopyReader), which puts a
copied text together from its parts.

Every text here is a program's. Show it as plain text, and limit what is kept of it.
*/
module sparkles.rex.terminal;

import std.typecons : Nullable;

import sparkles.rex.errors : RexErrorKind, RexResult, rexFail;
import sparkles.rex.json : decodeWire, mayBeAbsent;
import sparkles.wired : WireName;

/// One program's status (OSC 7501), as the server holds it.
struct RexProgramStatus
{
    /// Empty for the root record; a slash separates a parent from a child.
    @mayBeAbsent
    string id;
    /// `idle`, `working`, `done`, `blocked` or `error`; others count as `idle`.
    @mayBeAbsent
    string state;
    /// What a blocked program waits for: `permission`, `question`, `auth` or nothing.
    @mayBeAbsent
    string kind;
    @mayBeAbsent
    Nullable!int progress; /// Percent, if the program reported it.
    @mayBeAbsent
    string app;   ///
    @mayBeAbsent
    string title; ///
    @WireName("msg") @mayBeAbsent
    string message; ///
    /// When the report came, by the server's clock (RFC 3339).
    @WireName("updated_at") @mayBeAbsent
    string updatedAt;
}

/// The payload of `program_status_changed`: the new record, which replaces the old one.
struct RexProgramStatusChangedPayload
{
    @mayBeAbsent
    string id; ///
    @mayBeAbsent
    RexProgramStatus record; ///
}

/// The payload of `program_status_removed`.
struct RexProgramStatusRemovedPayload
{
    /// The root record is an empty string.
    @mayBeAbsent
    string[] ids;
}

/// The answer to `com.superlogical.terminal.program_status`: every record.
struct RexProgramStatusReply
{
    @mayBeAbsent
    RexProgramStatus[] records; ///
}

/// A process of a terminal, as far as it names itself.
struct RexProcess
{
    @mayBeAbsent
    string name; /// Of the executable.
    @mayBeAbsent
    string argv0; ///
    @mayBeAbsent
    string script; /// What an interpreter runs.

    /// What to call it, as the protocol says: its script, its first argument or its name.
    string label() const @safe pure nothrow @nogc
    {
        static string last(string path) @safe pure nothrow @nogc
        {
            foreach_reverse (i, c; path)
                if (c == '/')
                    return path[i + 1 .. $];
            return path;
        }

        const first = argv0.length && argv0[0] == '-' ? argv0[1 .. $] : argv0; // a login shell
        foreach (one; [script, first, name].staticOf)
            if (last(one).length)
                return last(one);
        return null;
    }
}

private T[n] staticOf(T, size_t n)(T[n] all) @safe pure nothrow @nogc => all;

///
@("rex.terminal.process.label")
@safe pure nothrow @nogc unittest
{
    assert(RexProcess("python3.12", "python3", "/srv/tools/build.py").label == "build.py");
    assert(RexProcess("zsh", "-zsh").label == "zsh");
    assert(RexProcess("vim", "/usr/bin/vim").label == "vim");
    assert(RexProcess("vim").label == "vim" && RexProcess("x", "-").label == "x");
    assert(RexProcess.init.label is null);
}

/// The payload of `process_changed`, and the answer to `com.superlogical.terminal.process`.
struct RexForegroundPayload
{
    /// Empty when there is none, or it cannot be read.
    @mayBeAbsent
    RexProcess foreground;
}

/// The payload of `desktop_notification` (OSC 9 and OSC 777).
struct RexDesktopNotificationPayload
{
    @mayBeAbsent
    string title; /// Empty for OSC 9.
    @mayBeAbsent
    string body;  ///
}

/// Where a copied text is, which decides the method that reads it.
enum RexCopySource : ubyte
{
    program,   /// `clipboard_written`: a program copied it (OSC 52)
    selection, /// `selection_copied`: a client selected it with the mouse
}

/// The largest copied text that is read.
enum size_t rexMaxCopy = 8 * 1024 * 1024;

/// The payload of `clipboard_written` and `selection_copied`.
struct RexCopyPayload
{
    @mayBeAbsent
    string text; /// Left out when it is empty or too large for the event.
    @mayBeAbsent
    ulong id;    /// What to read it with.
    @mayBeAbsent
    ulong bytes; /// Its length, whether or not it is here.

    /// How the text comes.
    enum Delivery : ubyte
    {
        none,      /// It is empty, or a server that keeps no copies left it out.
        here,      /// In `text`.
        stored,    /// It has to be read.
        tooLarge,  /// It is over $(LREF rexMaxCopy).
        lost,      /// The server could not keep it.
        malformed, /// `text` is not as long as the event says.
    }

    /// ditto
    Delivery delivery() const scope @safe pure nothrow @nogc
    {
        if (text.length)
            return bytes == 0 || bytes == text.length ? Delivery.here : Delivery.malformed;
        if (bytes == 0)
            return Delivery.none;
        return bytes > rexMaxCopy ? Delivery.tooLarge : id == 0 ? Delivery.lost : Delivery.stored;
    }
}

///
@("rex.terminal.copyPayload.delivery")
@safe pure nothrow @nogc unittest
{
    alias D = RexCopyPayload.Delivery;
    assert(RexCopyPayload("héé", 3, 5).delivery == D.here);
    assert(RexCopyPayload("old server").delivery == D.here);
    assert(RexCopyPayload("héé", 3, 3).delivery == D.malformed);
    assert(RexCopyPayload(null, 3, 0).delivery == D.none);
    assert(RexCopyPayload(null, 3, rexMaxCopy).delivery == D.stored);
    assert(RexCopyPayload(null, 3, rexMaxCopy + 1).delivery == D.tooLarge);
    assert(RexCopyPayload(null, 0, 9).delivery == D.lost);
}

/// The arguments of `com.superlogical.terminal.clipboard_read` and `blob_read`.
struct RexCopyReadArgs
{
    ulong id;     ///
    ulong offset; /// In bytes, from the start of the text.
    /// The most to answer, as a JSON string in which a character may take six bytes.
    @WireName("max_bytes")
    ulong maxBytes;
}

/// Their answer.
struct RexCopyReadReply
{
    @mayBeAbsent
    ulong id;    ///
    @mayBeAbsent
    string data; ///
    @mayBeAbsent
    ulong total; ///
    @mayBeAbsent
    bool eof;    ///
}

/// The method that reads a copy from `source`.
string copyMethod(RexCopySource source) @safe pure nothrow @nogc
    => source == RexCopySource.program ? "com.superlogical.terminal.clipboard_read"
        : "com.superlogical.terminal.blob_read";

/**
Puts a stored copy together. Send $(LREF next) and give the answer to $(LREF accept)
until that says it is complete. The first error is the end: a text is whole, or it is
not there.

It has to be the copy that the event named, with the length that the event gave, and
each part has to bring it further.
*/
struct RexCopyReader
{
    /// What one request asks for. Keys and output take turns with it on the connection.
    enum size_t partBytes = 256 * 1024;
    /// More than a server needs, if every character of the text takes six bytes in JSON.
    enum uint maxParts = 1024;

    private ulong _id, _total;
    private char[] _text;
    private uint _parts;
    private bool _isDone;

@safe:

    /// Reads the copy that `payload` names, which has to be a stored one.
    this(in RexCopyPayload payload) pure nothrow
    in (payload.delivery == RexCopyPayload.Delivery.stored)
    {
        _id = payload.id;
        _total = payload.bytes;
    }

    /// The next request.
    RexCopyReadArgs next() const pure nothrow @nogc
        => RexCopyReadArgs(_id, _text.length, partBytes);

    /// Takes the answer to it. Whether the text is complete.
    RexResult!bool accept(in RexCopyReadReply part) pure
    in (!_isDone)
    {
        if (part.id != _id)
            return fail("the server answered with another copy");
        if (part.total != _total)
            return fail("the length of the copy changed");
        if (part.data.length > _total - _text.length)
            return fail("the copy is longer than the server said");
        _text ~= part.data;
        bool isComplete = _text.length == _total;
        if (part.eof != isComplete)
            return fail(part.eof ? "the copy ended early" : "the copy has no end");
        if (!isComplete && (part.data.length == 0 || ++_parts >= maxParts))
            return fail("the copy makes no progress");
        _isDone = isComplete;
        return RexResult!bool(isComplete);
    }

    /// The text, once it is complete.
    string text() const pure nothrow
    in (_isDone)
        => _text.idup;

    private RexResult!bool fail(string why) pure
    {
        _text = null;
        return rexFail!bool(RexErrorKind.protocol, why);
    }
}

version (unittest)
{
    // Answers a reader as the server does: at most `part` bytes, whole characters.
    private string readAll(string text, size_t part, out uint requests) @safe
    {
        import std.utf : stride;

        auto reader = RexCopyReader(RexCopyPayload(null, 7, text.length));
        for (;;)
        {
            const ask = reader.next;
            assert(ask.id == 7 && ask.maxBytes == RexCopyReader.partBytes);
            ++requests;
            size_t end = ask.offset;
            while (end < text.length && end + text.stride(end) - ask.offset <= part)
                end += text.stride(end);
            auto taken = reader.accept(RexCopyReadReply(7, text[ask.offset .. end], text.length, end == text.length));
            assert(!taken.hasError, taken.error.message);
            if (taken.value)
                return reader.text;
        }
    }

    private string refusalOf(RexCopyReadReply[] parts...) @safe
    {
        auto reader = RexCopyReader(RexCopyPayload(null, 7, 6));
        foreach (i, part; parts)
        {
            auto taken = reader.accept(part);
            if (taken.hasError)
            {
                assert(i + 1 == parts.length);
                return taken.error.message;
            }
            assert(!taken.value);
        }
        return null;
    }
}

@("rex.terminal.copyReader.partsAndCap")
@safe unittest
{
    import std.array : replicate;

    uint requests;
    // Offsets are bytes, and no part ends inside a character.
    assert(readAll("aé€😀z", 4, requests) == "aé€😀z" && requests == 4);
    assert(readAll("x", 4, requests) == "x");

    const exact = "0123456789abcdef".replicate(rexMaxCopy / 16);
    requests = 0;
    assert(readAll(exact, RexCopyReader.partBytes, requests) == exact && requests == 32);
}

@("rex.terminal.copyReader.refusals")
@safe unittest
{
    alias R = RexCopyReadReply;
    assert(refusalOf(R(8, "abc", 6)) == "the server answered with another copy");
    assert(refusalOf(R(7, "abc", 6), R(7, "def", 7)) == "the length of the copy changed");
    assert(refusalOf(R(7, "abc", 6), R(7, "defg", 6, true)) == "the copy is longer than the server said");
    assert(refusalOf(R(7, "abc", 6), R(7, "de", 6, true)) == "the copy ended early");
    assert(refusalOf(R(7, "abcdef", 6)) == "the copy has no end");
    assert(refusalOf(R(7, "abc", 6), R(7, "", 6)) == "the copy makes no progress");
    assert(refusalOf(R.init) == "the server answered with another copy");

    // A server that gives one byte at a time does not keep the client busy for long.
    auto slow = RexCopyReader(RexCopyPayload(null, 7, rexMaxCopy));
    uint parts;
    while (!slow.accept(R(7, "x", rexMaxCopy)).hasError)
        ++parts;
    assert(parts + 1 == RexCopyReader.maxParts);
}

@("rex.terminal.payloads.fromTheServer")
@system unittest
{
    auto changed = decodeWire!RexProgramStatusChangedPayload(
        `{"id":"","reason":"report","record":{"state":"blocked","kind":"auth","progress":null,`
        ~ `"msg":"Password?","updated_at":"2027-01-02T10:00:00Z","owner":{"pid":4,"name":"sudo"}}}`);
    assert(changed.hasValue, changed.error.toString);
    assert(changed.value.record.kind == "auth" && changed.value.record.progress.isNull
        && changed.value.record.message == "Password?");

    auto list = decodeWire!RexProgramStatusReply(`{"records":[{"id":"a/b","state":"working","progress":40}]}`);
    assert(list.hasValue && list.value.records[0].progress.get == 40);
    assert(decodeWire!RexProgramStatusReply(`{"records":null}`).value.records.length == 0);

    assert(decodeWire!RexForegroundPayload(`{"generation":2,"foreground":null,"ancestors":null}`)
        .value.foreground.label is null);
    // A negative length is no length.
    assert(decodeWire!RexCopyPayload(`{"id":1,"bytes":-4}`).hasError);
    assert(decodeWire!RexCopyPayload(`{"text":5}`).hasError);
}
