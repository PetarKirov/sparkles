/// Runs an engine over bytes and writes down what it reports, in one line that
/// does not depend on how the bytes were split.
module transcript;

import std.array : Appender, appender;
import std.conv : text;

import sparkles.http;

@safe:

/// Where the input is cut.
struct Cuts
{
    size_t every; /// after this many bytes each time, if not 0
    size_t at;    /// else once, here
}

/// What the client asked, whose answer the bytes are.
struct Asked
{
    string method = "GET";
    string upgrade;
}

/// ditto
string transcriptOf(Role role)(scope const(ubyte)[] bytes, Cuts cuts, Asked asked = Asked.init)
{
    auto engine = Http1!role((Http1!role.Limits).init);
    auto all = appender!string;
    Fields none;
    string bodyText;

    void endData()
    {
        if (bodyText !is null)
            all ~= text(" data[", escaped(bodyText), "]");
        bodyText = null;
    }

    static if (role == Role.client)
    {
        const line = RequestLine(asked.method, asked.method == "CONNECT" ? "" : "/",
            asked.method == "CONNECT" ? TargetForm.tunnel : TargetForm.path, upgrade: asked.upgrade);
        assert(!engine.request(line, parseUrl("http://example.com/").value.origin, BodySize.none, none).hasError);
        flush(engine);
    }

    // Returns whether anything can follow.
    bool take(Http1Event event, scope const(ubyte)[] data)
    {
        if (event == Http1Event.data)
        {
            bodyText ~= cast(const(char)[]) data;
            return true;
        }
        if (event != Http1Event.needInput)
            endData();
        final switch (event)
        {
            case Http1Event.needInput:
                return true;
            case Http1Event.data:
                assert(false);
            case Http1Event.head:
            case Http1Event.interim:
                if (all[].length)
                    all ~= "; ";
                static if (role == Role.client)
                    all ~= text(engine.status);
                else
                {
                    all ~= text(engine.method, " ", engine.path, engine.query.length ? "?" : "", engine.query);
                    if (engine.host.kind != HostKind.none)
                        all ~= text(" at ", engine.host.text);
                    if (engine.offer.length)
                        all ~= text(" offers ", engine.offer);
                }
                writeFields(all, engine.fields);
                return true;
            case Http1Event.trailers:
                all ~= " trailers";
                writeFields(all, engine.trailers);
                return true;
            case Http1Event.end:
                all ~= " end";
                static if (role == Role.server)
                {
                    assert(!engine.respond(200, BodySize.none, none).hasError);
                    flush(engine);
                }
                return true;
            case Http1Event.failed:
                if (engine.error.kind == HttpErrorKind.truncated)
                {
                    all ~= text(all[].length ? "; " : "", "truncated");
                    return false;
                }
                all ~= text(all[].length ? "; " : "", "refused");
                static if (role == Role.server)
                    all ~= text(" ", engine.error.status);
                all ~= text(": ", engine.error.rule);
                return false;
            case Http1Event.paused:
            case Http1Event.closed:
            case Http1Event.handedOver:
                all ~= text("; ", event);
                return false;
        }
    }

    size_t from, to;
    while (to < bytes.length)
    {
        to = cuts.every ? to + cuts.every : to < cuts.at ? cuts.at : bytes.length;
        if (to > bytes.length)
            to = bytes.length;
        for (;;)
        {
            const got = engine.receive(bytes[from .. to]);
            assert(got.consumed <= to - from);
            from += got.consumed;
            if (!take(got.event, got.data))
                return all[];
            if (got.event == Http1Event.needInput)
                break;
        }
        assert(from == to, "input was neither consumed nor refused");
    }
    endData();
    const wasIdle = engine.isIdle;
    const event = engine.transportEnded(inOrder: true);
    if (!wasIdle && event != Http1Event.closed)
        cast(void) take(event, null);
    return all[];
}

private void writeFields(ref Appender!string to, ref const Fields fields)
{
    to ~= "(";
    foreach (i; 0 .. fields.length)
        to ~= text(i ? ", " : "", fields[i].name, "=", escaped(fields[i].value));
    to ~= ")";
}

/// Everything that is pending leaves.
void flush(E)(ref E engine)
{
    while (engine.hasPending)
        engine.sent(engine.pending.bytes);
}

/// Bytes as the vector files have them.
string escaped(scope const(char)[] bytes)
{
    auto all = appender!string;
    foreach (c; bytes)
        switch (c)
        {
            case '\\': all ~= `\\`; break;
            case '\r': all ~= `\r`; break;
            case '\n': all ~= `\n`; break;
            case '\t': all ~= `\t`; break;
            default:
                if (c >= 0x20 && c < 0x7f)
                    all ~= c;
                else
                    all ~= text(`\x`, "0123456789abcdef"[c >> 4], "0123456789abcdef"[c & 15]);
        }
    return all[];
}

/// The other way.
string unescaped(scope const(char)[] written) pure
{
    import std.conv : to;

    string all;
    for (size_t i; i < written.length; ++i)
    {
        if (written[i] != '\\')
        {
            all ~= written[i];
            continue;
        }
        switch (written[++i])
        {
            case 'r': all ~= '\r'; break;
            case 'n': all ~= '\n'; break;
            case 't': all ~= '\t'; break;
            case 'x':
                all ~= cast(char) written[i + 1 .. i + 3].to!ubyte(16);
                i += 2;
                break;
            default: all ~= written[i];
        }
    }
    return all;
}
