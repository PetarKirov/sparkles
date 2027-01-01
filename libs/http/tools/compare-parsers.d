#!/usr/bin/env dub
/+ dub.sdl:
    name "compare-parsers"
    dependency "sparkles:http" path="../../.."
    targetPath "build"
    dflags "-preview=in" "-preview=dip1000"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
Compares the HTTP/1.1 engine with llhttp and h11 on the same bytes (oracle O3 of
`docs/specs/http/testing.md`).

    compare-parsers.d (server|client) <folder with one input per file>...
    compare-parsers.d write <folder>

The second form writes what the engine sends, into `requests` and `responses`
below the folder, so that the first one can show that everybody reads it alike.

`LLHTTP_LIBRARY` is the path of llhttp's shared library, and `H11_PYTHON` a command
that runs Python with h11; without one, that parser is left out. The folders are
those of the fuzzer (`libs/http/fuzz/fuzz.d`).

An input on which two parsers see different messages, or that this library accepts
and another refuses, is printed with the other's reason; the ones that the
requirements explain are only counted. What this library alone refuses is counted:
it is stricter on purpose, and its vectors name the requirements.
*/
module compare_parsers;

import std.algorithm.searching : canFind, startsWith;
import std.array : split;
import std.conv : text, to;
import std.file : dirEntries, read, SpanMode;
import std.process : environment, pipeProcess, Redirect, wait;
import std.stdio : writeln;
import std.string : fromStringz, lineSplitter, toStringz;

import sparkles.http;

/// What a parser makes of an input: one line for each complete message, and why it
/// stopped, if it did.
struct Verdict
{
    string[] messages;
    string refusal;
    bool gaveUp; /// it handed the connection over
    bool hasTrailers;
    bool isCut;  /// the input ended in a head, which is judged when it is complete (H1P1)
}

private string hex(scope const(ubyte)[] bytes)
{
    import std.digest : toHexString;

    return bytes.toHexString.idup;
}

Verdict ours(Role role)(const(ubyte)[] input)
{
    Verdict verdict;
    Fields none;
    const(ubyte)[] body_;
    auto engine = Http1!role(Http1!role.Limits.init);
    static if (role == Role.client)
    {
        cast(void) engine.request(RequestLine.init, parseUrl("http://h/").value.origin, BodySize.none, none);
        engine.sent(engine.pending.bytes);
    }
    bool take(Http1Event event)
    {
        switch (event)
        {
            case Http1Event.head:
                body_ = null;
                return true;
            case Http1Event.interim:
                static if (role == Role.client)
                    verdict.messages ~= text(engine.status, " ");
                return true;
            case Http1Event.end:
                static if (role == Role.client)
                    verdict.messages ~= text(engine.status, " ", hex(body_));
                else
                {
                    verdict.messages ~= text(engine.method, " ", engine.target, " ", hex(body_));
                    cast(void) engine.respond(200, BodySize.none, none);
                    engine.sent(engine.pending.bytes);
                }
                return true;
            case Http1Event.trailers:
                verdict.hasTrailers = true;
                return true;
            case Http1Event.failed:
                if (engine.error.kind == HttpErrorKind.truncated)
                    verdict.isCut = engine.error.phase == HttpPhase.receiveHead;
                else
                    verdict.refusal = engine.error.rule;
                return false;
            case Http1Event.closed:
                verdict.refusal = "surplus";
                return false;
            default:
                verdict.gaveUp = true;
                return false;
        }
    }

    for (;;)
    {
        const got = engine.receive(input);
        input = input[got.consumed .. $];
        if (got.event == Http1Event.needInput)
            break;
        if (got.event == Http1Event.data)
            body_ ~= got.data;
        else if (!take(got.event))
            return verdict;
    }
    if (!engine.isIdle)
    {
        const event = engine.transportEnded(true);
        if (event != Http1Event.closed)
            cast(void) take(event);
    }
    return verdict;
}

/// llhttp 9, declared by hand.
private struct LlhttpState
{
    extern (C):
    int index;
    void* position, callback;
    int error;
    const(char)* reason, errorPosition;
    void* data, current;
    ulong contentLength;
    ubyte type, method, major, minor, headerState;
    ushort lenient;
    ubyte upgrade, finish;
    ushort flags, status;
    ubyte completed;
    void* settings;
}

private extern (C)
{
    alias OnData = int function(LlhttpState*, const(char)*, size_t);
    alias On = int function(LlhttpState*);
}

private struct LlhttpSettings
{
    On onMessageBegin;
    OnData onProtocol, onUrl, onStatus, onMethod, onVersion, onName, onValue, onExtensionName, onExtensionValue;
    On onHeadersComplete;
    OnData onBody;
    On onMessageComplete;
    On[12] others;
}

private __gshared
{
    extern (C) void function(LlhttpState*, int, const(LlhttpSettings)*) llhttpInit;
    extern (C) int function(LlhttpState*, const(char)*, size_t) llhttpExecute;
    extern (C) int function(LlhttpState*) llhttpFinish;
    extern (C) const(char)* function(int) llhttpMethodName;
}

private string llTarget;
private const(ubyte)[] llBody;
private string[] llMessages;

private extern (C) int llBegin(LlhttpState*)
{
    llTarget = null;
    llBody = null;
    return 0;
}

private extern (C) int llUrl(LlhttpState*, const(char)* at, size_t n)
{
    llTarget ~= at[0 .. n];
    return 0;
}

private extern (C) int llBodyPart(LlhttpState*, const(char)* at, size_t n)
{
    llBody ~= cast(const(ubyte)[]) at[0 .. n];
    return 0;
}

private extern (C) int llComplete(LlhttpState* state)
{
    llMessages ~= state.type == 1 ? text(llhttpMethodName(state.method).fromStringz, " ", llTarget, " ", hex(llBody))
        : text(state.status, " ", hex(llBody));
    return 0;
}

Verdict llhttp(Role role, const(ubyte)[] input)
{
    LlhttpSettings settings = {onMessageBegin: &llBegin, onUrl: &llUrl, onBody: &llBodyPart,
        onMessageComplete: &llComplete};
    LlhttpState state;
    llMessages = null;
    llhttpInit(&state, role == Role.server ? 1 : 2, &settings);
    int error = llhttpExecute(&state, cast(const(char)*) input.ptr, input.length);
    if (error == 0)
        error = llhttpFinish(&state);
    Verdict verdict = {messages: llMessages, gaveUp: error == 22 || error == 23};
    if (error != 0 && !verdict.gaveUp && error != 14) // 14: the input ended too early
        verdict.refusal = state.reason is null ? text("error ", error) : state.reason.fromStringz.idup;
    return verdict;
}

private bool loadLlhttp(string path)
{
    import core.sys.posix.dlfcn : dlopen, dlsym, RTLD_NOW;

    auto library = dlopen(path.toStringz, RTLD_NOW);
    if (library is null)
        return false;
    *cast(void**)&llhttpInit = dlsym(library, "llhttp_init");
    *cast(void**)&llhttpExecute = dlsym(library, "llhttp_execute");
    *cast(void**)&llhttpFinish = dlsym(library, "llhttp_finish");
    *cast(void**)&llhttpMethodName = dlsym(library, "llhttp_method_name");
    return llhttpInit && llhttpExecute && llhttpFinish && llhttpMethodName;
}

/// h11 in a process of its own, which gets all paths and answers with one line for
/// each: messages separated by a unit separator, then a tab and the refusal.
private enum h11Program = q"PY
import sys, h11
def verdict(data, server):
    c = h11.Connection(h11.SERVER if server else h11.CLIENT, max_incomplete_event_size=65536)
    if not server:
        c.send(h11.Request(method="GET", target="/", headers=[("Host", "h")]))
        c.send(h11.EndOfMessage())
    out, body, head = [], b"", ""
    def text(b): return b.decode("latin-1")
    try:
        if data: c.receive_data(data)
        ended = False
        while True:
            e = c.next_event()
            if e is h11.NEED_DATA:
                if ended or server: return out, ""
                ended = True
                c.receive_data(b"")
            elif e is h11.PAUSED:
                if c.their_state is h11.MIGHT_SWITCH_PROTOCOL or c.their_state is h11.MUST_CLOSE or not server:
                    return out, "surplus" if c.trailing_data[0] and not server else ""
                return out, ""
            elif isinstance(e, h11.Request):
                head, body = text(e.method) + " " + text(e.target), b""
            elif isinstance(e, h11.InformationalResponse):
                out.append(str(e.status_code) + " ")
            elif isinstance(e, h11.Response):
                head, body = str(e.status_code), b""
            elif isinstance(e, h11.Data):
                body += e.data
            elif isinstance(e, h11.EndOfMessage):
                out.append(head + " " + body.hex().upper())
                if server:
                    c.send(h11.Response(status_code=403, headers=[("Content-Length", "0")]))
                    c.send(h11.EndOfMessage())
                    if c.our_state is not h11.DONE: return out, ""
                    if c.their_state is not h11.DONE: return out, ""
                    c.start_next_cycle()
                elif c.trailing_data[0]: return out, "surplus"
                else: return out, ""
            elif isinstance(e, h11.ConnectionClosed): return out, ""
    except (h11.RemoteProtocolError, h11.LocalProtocolError) as e:
        why = str(e)
        return out, "" if "without sending complete" in why or "incomplete" in why or "unexpectedly closed" in why else why
for path in sys.stdin.read().splitlines():
    m, r = verdict(open(path, "rb").read(), sys.argv[1] == "server")
    print("\x1f".join(m) + "\t" + r.replace("\n", " "))
PY";

private Verdict[] h11(string python, string role, string[] paths)
{
    auto child = pipeProcess(python.split(' ') ~ ["-I", "-c", h11Program, role], Redirect.stdin | Redirect.stdout);
    foreach (path; paths)
        child.stdin.writeln(path);
    child.stdin.close();
    Verdict[] all;
    foreach (line; child.stdout.byLineCopy)
    {
        const parts = line.split('\t');
        all ~= Verdict(parts[0].length ? parts[0].split('\x1f') : null, parts[1]);
    }
    assert(wait(child.pid) == 0 && all.length == paths.length, "the process with h11 failed");
    return all;
}

private enum ofTrailers = "HM7: framing fields in trailers are dropped";

/// The reasons of others to refuse what this library accepts, with the requirement
/// that settles it.
private immutable string[2][] known = [
    // llhttp
    ["Invalid method", "HM3: a method is any token"],
    ["Expected space after method", "HM3: a method is any token"],
    ["Expected SOURCE method", "HM3: a method is any token"],
    ["Data after `Connection: close`", "H1C2: what follows is not read"],
    ["Invalid character in chunk extensions", "H1B1: an extension is skipped"],
    ["Missing expected CR", "P2: a client takes LF alone"],
    ["Invalid character in chunk size", "H1B1: a client skips blanks behind a size"],
    ["Duplicate Content-Length", "HM11: equal lengths are one"],
    ["Invalid character in Content-Length", "HM11: equal lengths are one"],
    ["Transfer-Encoding can't be present", "HM10, step 6: a client takes it and closes"],
    ["Invalid HTTP version", "P10: HTTP/1.2 to 1.9 are read as 1.1"],
    ["Unexpected whitespace after header value", "P6: a client joins the lines"],
    ["Invalid header value char", "P2: a client takes LF alone"],
    ["Invalid header field char", "P2: a client takes LF alone"],
    // h11
    ["conflicting Content-Length headers", ofTrailers],
    ["Only Transfer-Encoding: chunked is supported", ofTrailers],
    ["no request line received", "P1: a server skips empty lines"],
    ["illegal chunk header", "H1B1: an extension is skipped"],
    ["surplus", "H1C4: it ends the connection on both"],
];

/// H1S1, H1S2 and H1S5: the product of what can be asked to be sent.
private void writeMessages(string folder)
{
    import std.file : mkdirRecurse, write;

    Fields fields;
    cast(void) fields.add("X-Empty", "");
    cast(void) fields.add("X-High", "\xff a\tb");
    const origin = parseUrl("http://[::1]:81/").value.origin;
    const pieces = ["first", "0", "0123456789abcdefghijklmnopqrstuvwxyz"];
    size_t length;
    foreach (piece; pieces)
        length += piece.length;
    mkdirRecurse(folder ~ "/requests");
    mkdirRecurse(folder ~ "/responses");
    size_t n;
    string sent(E)(ref E engine, BodySize size)
    {
        string all;
        foreach (piece; size == BodySize.none ? null : pieces)
        {
            cast(void) engine.sendData(cast(const(ubyte)[]) piece);
            foreach (slice; engine.pending[])
                all ~= cast(const(char)[]) slice;
            engine.sent(engine.pending.bytes);
        }
        if (size != BodySize.none)
            cast(void) engine.finish;
        foreach (slice; engine.pending[])
            all ~= cast(const(char)[]) slice;
        engine.sent(engine.pending.bytes);
        return all;
    }

    foreach (size; [BodySize.none, BodySize.of(length), BodySize.unknown])
    {
        foreach (method; ["GET", "HEAD", "POST", "PUT", "DELETE", "OPTIONS"])
            foreach (form; [TargetForm.path, TargetForm.absolute])
                foreach (closes; [false, true])
                {
                    Http1Client engine;
                    const line = RequestLine(method, "/a/b?c=d", form, closes: closes);
                    assert(!engine.request(line, origin, size, fields).hasError);
                    write(text(folder, "/requests/", n++), sent(engine, size));
                }
        foreach (status; [200, 204, 304, 404, 599])
            foreach (versions; ["1.1", "1.0"])
            {
                Http1Server engine;
                const request = "GET / HTTP/" ~ versions ~ "\r\nHost: a\r\n\r\n";
                const used = engine.receive(cast(const(ubyte)[]) request).consumed;
                assert(used == request.length && engine.receive(null).event == Http1Event.end);
                assert(!engine.interim(103, fields).hasError && !engine.respond(status, size, fields).hasError);
                write(text(folder, "/responses/", n++), sent(engine, size));
            }
    }
}

int main(string[] args)
{
    if (args.length == 3 && args[1] == "write")
    {
        writeMessages(args[2]);
        return 0;
    }
    if (args.length < 3 || args[1] != "server" && args[1] != "client")
    {
        writeln("usage: compare-parsers.d ((server|client) <folder>... | write <folder>)");
        return 2;
    }
    const role = args[1] == "server" ? Role.server : Role.client;
    string[] paths;
    foreach (folder; args[2 .. $])
        foreach (entry; dirEntries(folder, SpanMode.shallow))
            paths ~= entry.name;
    Verdict[] mine;
    foreach (path; paths)
    {
        const input = cast(const(ubyte)[]) read(path);
        mine ~= role == Role.server ? ours!(Role.server)(input) : ours!(Role.client)(input);
    }

    bool isClean = true;
    void compare(string name, Verdict[] theirs)
    {
        size_t equal, stricter, cut;
        size_t[string] explained;
        foreach (i, path; paths)
        {
            const a = mine[i], b = theirs[i];
            size_t n = a.messages.length < b.messages.length ? a.messages.length : b.messages.length;
            if (b.gaveUp && n == b.messages.length && n)
                --n; // without the body of what asked for the change
            string finding;
            if (a.isCut && a.messages.length <= b.messages.length + 1 && a.messages[0 .. n] == b.messages[0 .. n])
                ++cut;
            else if (a.messages[0 .. n] != b.messages[0 .. n])
                finding = text("other messages: ", a.messages[0 .. n], " and ", b.messages[0 .. n]);
            else if (a.refusal.length == 0 && b.refusal.length != 0)
            {
                finding = "only the other refuses: " ~ b.refusal;
                foreach (one; known)
                    if (b.refusal.canFind(one[0]) && (one[1] != ofTrailers || a.hasTrailers))
                    {
                        ++explained[one[1]];
                        finding = null;
                        break;
                    }
            }
            else if (a.refusal.length == 0 && a.messages.length != b.messages.length && !a.gaveUp && !b.gaveUp)
                finding = text(a.messages.length, " messages and ", b.messages.length);
            else if (a.refusal.length != 0 && b.refusal.length == 0)
                ++stricter;
            else
                ++equal;
            if (finding.length)
            {
                isClean = false;
                writeln(name, ": ", path, ": ", finding);
            }
        }
        writeln(name, ": ", paths.length, " inputs, ", equal, " alike, ", stricter,
            " refused by this library alone, ", cut, " that end in a head");
        foreach (why, n; explained)
            writeln("    ", n, " accepted by this library alone. ", why);
    }

    if (const path = environment.get("LLHTTP_LIBRARY"))
    {
        assert(loadLlhttp(path), "LLHTTP_LIBRARY is not llhttp");
        Verdict[] theirs;
        foreach (path_; paths)
            theirs ~= llhttp(role, cast(const(ubyte)[]) read(path_));
        compare("llhttp", theirs);
    }
    if (const python = environment.get("H11_PYTHON"))
        compare("h11", h11(python, args[1], paths));
    return isClean ? 0 : 1;
}
