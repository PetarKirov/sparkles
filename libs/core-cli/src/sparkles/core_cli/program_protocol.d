/++
Program-side OSC 7501 (Program Status 0.4) and OSC 7577 (Program Resume
0.6). The writers validate a whole report before writing anything. A
successful write says nothing about whether an emulator accepted it.

The status hierarchy belongs to the PTY. A resume report replaces the
owning process's previous command; it describes how to start a new process.
See `docs/libs/core-cli/program-protocol.md`.
+/
module sparkles.core_cli.program_protocol;

import std.digest.sha : SHA256;
import std.range.primitives : put;

import sparkles.base.buffer : UniqueBuffer;
import sparkles.base.text.base_codecs : encodeBase64;
import sparkles.base.text.utf8 : utf8SequenceLength;
import sparkles.base.text.writers : writeInteger;

/// `clear` removes a subtree. An omitted id addresses the root.
enum StatusState { idle, working, done, blocked, error, clear }
/// What a blocked program is waiting for.
enum WaitKind { unspecified, permission, question, auth }

/// Each report replaces all the fields of the previous report at `id`.
struct ProgramStatus
{
    StatusState state;
    string id; /// Up to eight slash-separated segments.
    string app; /// Inherited by descendants that omit it.
    string title;
    string message;
    int progress = -1; /// Indeterminate, or a percentage from 0 to 100.
    WaitKind kind;
}

/// Probe for status support. Send primary DA immediately afterwards to
/// bound the wait on terminals which answer DA but ignore unknown OSCs.
enum statusQuery = "\x1b]7501;?\x1b\\";

private bool word(char c) @safe pure nothrow @nogc =>
    c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9'
    || c == '_' || c == '-';

private bool identifier(scope const(char)[] s, bool path) @safe pure nothrow @nogc
{
    if (!s.length)
        return true;
    if (s.length > 128)
        return false;
    size_t segment, depth = 1;
    foreach (char c; s)
    {
        if (path && c == '/' && segment && depth < 8)
        {
            ++depth;
            segment = 0;
        }
        else if (!(word(c) || c == '.' || c == '+') || ++segment > 32)
            return false;
    }
    return segment != 0;
}

private bool singleLine(scope const(char)[] s) @safe pure nothrow @nogc
{
    for (size_t i; i < s.length;)
    {
        const c = s[i];
        const n = c < 128 ? 1 : utf8SequenceLength(s, i);
        if (!n || c < ' ' || c == 127 || (c == 0xc2 && s[i + 1] <= 0x9f))
            return false;
        i += n;
    }
    return true;
}

/// Write one ST-terminated OSC 7501. False on invalid input, including
/// fields the requested state cannot carry. Plain text is encoded here.
bool writeStatus(W)(ref W out_, in ProgramStatus s)
{
    const active = s.state == StatusState.working || s.state == StatusState.blocked;
    if (!identifier(s.id, true) || !identifier(s.app, false)
        || s.title.length > 192 || s.message.length > 2048
        || !singleLine(s.title) || !singleLine(s.message)
        || s.progress < -1 || s.progress > (active ? 100 : -1)
        || (s.state != StatusState.blocked && s.kind != WaitKind.unspecified)
        || (s.state == StatusState.clear && (s.app.length || s.title.length || s.message.length)))
        return false;
    static immutable states = [__traits(allMembers, StatusState)];
    static immutable kinds = [__traits(allMembers, WaitKind)];
    if (s.state >= states.length || s.kind >= kinds.length)
        return false;
    put(out_, "\x1b]7501;state=");
    put(out_, states[s.state]);
    if (s.id.length)
    {
        put(out_, ":id=");
        put(out_, s.id);
    }
    if (s.app.length)
    {
        put(out_, ":app=");
        put(out_, s.app);
    }
    if (s.kind != WaitKind.unspecified)
    {
        put(out_, ":kind=");
        put(out_, kinds[s.kind]);
    }
    if (s.progress >= 0)
    {
        put(out_, ":progress=");
        writeInteger(out_, s.progress);
    }
    if (s.title.length)
    {
        put(out_, ":title=");
        encodeBase64(out_, cast(const(ubyte)[]) s.title);
    }
    if (s.message.length)
    {
        put(out_, ":msg=");
        encodeBase64(out_, cast(const(ubyte)[]) s.message);
    }
    put(out_, "\x1b\\");
    return true;
}

/// Status uses plain identifiers and encodes free text, including colons.
@("program_protocol.status.fieldsAndAtomicRejection")
@safe pure nothrow @nogc unittest
{
    UniqueBuffer!(char, 256) b;
    assert(writeStatus(b, ProgramStatus(StatusState.blocked, "ci/test", "demo",
        "Hi", "a:b", 0, WaitKind.question)));
    assert(b[] == "\x1b]7501;state=blocked:id=ci/test:app=demo:kind=question:progress=0"
        ~ ":title=SGk=:msg=YTpi\x1b\\");
    b.length = 0;
    static immutable bad = ["a//b", "a/b/c/d/e/f/g/h/i", "/root", "test:", "x/", "\x1b"];
    foreach (id; bad)
        assert(!writeStatus(b, ProgramStatus(StatusState.clear, id)));
    assert(!writeStatus(b, ProgramStatus(StatusState.done, progress: 5)));
    assert(!writeStatus(b, ProgramStatus(StatusState.working, progress: 101)));
    assert(!writeStatus(b, ProgramStatus(message: "x\u0080")));
    assert(!writeStatus(b, ProgramStatus(title: "\xc2")));
    assert(!b.length);
    assert(writeStatus(b, ProgramStatus(StatusState.clear, "ci")));
    assert(b[] == "\x1b]7501;state=clear:id=ci\x1b\\");
}

private bool validToken(scope const(char)[] token) @safe pure nothrow @nogc
{
    if (token.length < 22 || token.length > 64)
        return false;
    foreach (char c; token)
        if (!word(c))
            return false;
    return true;
}

/// Owner PID and Unix time in seconds. Supply the PTY's own token only to
/// the writer; never include it in the command, logs or checkpoint data.
struct ResumeOwner
{
    int pid;
    long time;
}

/// Write a signed OSC 7577 for a POSIX command. Use a bare command name
/// or absolute executable and an optional absolute cwd. The portable limits
/// are 64 arguments and 2048 bytes for the entire sequence.
bool writeResume(W)(ref W out_, in ResumeOwner owner, scope const(char)[] token,
    scope const(string)[] argv, string cwd = null)
{
    if (!argv.length || argv.length > 64 || !argv[0].length || argv[0][0] == '-')
        return false;
    if (argv[0][0] != '/')
        foreach (char c; argv[0])
            if (c == '/')
                return false;
    if (cwd.length && cwd[0] != '/')
        return false;
    return emitResume(out_, owner, token, argv, cwd);
}

/// Fixed example from Program Resume revision 0.6.
@("program_protocol.resume.upstreamVector")
@safe pure nothrow @nogc unittest
{
    UniqueBuffer!(char, 256) b;
    static immutable args = ["lazygit"];
    assert(writeResume(b, ResumeOwner(74877, 1795543200), "dummy-token-replace-me",
        args, "/home/user/src/project"));
    assert(b[] == "\x1b]7577;pid=74877:time=1795543200:argv=bGF6eWdpdA=="
        ~ ":cwd=L2hvbWUvdXNlci9zcmMvcHJvamVjdA=="
        ~ ":mac=35cb909805c380336efd3689a125acc774a9dec8422a1d21492ebec06ca758e1\x1b\\");
}

/// Withdraw this owner's offer on completion or deliberate cancellation.
/// On terminal shutdown leave the last checkpoint intact.
bool writeResumeClear(W)(ref W out_, in ResumeOwner owner, scope const(char)[] token) =>
    emitResume(out_, owner, token, null, null);

///
@("program_protocol.resume.upstreamClear")
@safe pure nothrow @nogc unittest
{
    UniqueBuffer!(char, 128) b;
    assert(writeResumeClear(b, ResumeOwner(74877, 1795543200), "dummy-token-replace-me"));
    assert(b[] == "\x1b]7577;pid=74877:time=1795543200:clear=1"
        ~ ":mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93\x1b\\");
}

private bool emitResume(W)(ref W out_, in ResumeOwner owner, scope const(char)[] token,
    scope const(string)[] argv, string cwd)
{
    enum prefix = "\x1b]7577;";
    enum suffix = "\x1b\\";
    enum maxBody = 2048 - prefix.length - ":mac=".length - 64 - suffix.length;
    if (owner.pid <= 0 || owner.time <= 0 || !validToken(token))
        return false;
    UniqueBuffer!(char, 2048) body;
    body ~= "pid=";
    writeInteger(body, owner.pid);
    body ~= ":time=";
    writeInteger(body, owner.time);
    if (!argv.length)
        body ~= ":clear=1";
    else
    {
        foreach (i; 0 .. argv.length + (cwd.length != 0))
        {
            const value = i == argv.length ? cwd : argv[i];
            const sep = !i ? ":argv=" : i == argv.length ? ":cwd=" : ",";
            if (value.length > maxBody
                || body.length + sep.length + (value.length + 2) / 3 * 4 > maxBody
                || !singleLine(value))
                return false;
            body ~= sep;
            encodeBase64(body, cast(const(ubyte)[]) value);
        }
    }
    SHA256 hash;
    hash.put(cast(const(ubyte)[]) body[]);
    hash.put(cast(const(ubyte)[]) ":");
    hash.put(cast(const(ubyte)[]) token);
    body ~= ":mac=";
    enum digits = "0123456789abcdef";
    foreach (byte_ ; hash.finish())
    {
        body ~= digits[byte_ >> 4];
        body ~= digits[byte_ & 15];
    }
    put(out_, prefix);
    put(out_, body[]);
    put(out_, suffix);
    return true;
}

/// The caller can distinguish invalid input from an explicit withdrawal.
@("program_protocol.resume.limitsAndArgumentBoundaries")
@safe pure nothrow @nogc unittest
{
    import std.algorithm.searching : canFind;

    UniqueBuffer!(char, 2048) b;
    enum token = "dummy-token-replace-me";
    enum owner = ResumeOwner(1, 1);
    static immutable bad = ["", "-x", "dir/exe", "x\n", "\xff"];
    foreach (name; bad)
    {
        string[1] arg = [name];
        assert(!writeResume(b, owner, token, arg[]));
    }
    string[65] args;
    args[0] = "/bin/app";
    assert(!writeResume(b, owner, token, args[]));
    assert(!writeResume(b, owner, token, args[0 .. 1], "relative"));
    assert(!writeResumeClear(b, owner, "short"));
    assert(!b.length);
    args[2] = "a; b";
    assert(writeResume(b, owner, token, args[0 .. 64]));
    assert(b[].canFind("argv=L2Jpbi9hcHA=,,YTsgYg==,") && !b[].canFind(token));
}

/// Count the introducer, MAC and ST in the limit, including base64 padding.
@("program_protocol.resume.fullSequenceLimit")
@safe pure nothrow @nogc unittest
{
    static immutable char[1465] name = 'x';
    enum token = "dummy-token-replace-me";
    enum owner = ResumeOwner(1, 1);
    UniqueBuffer!(char, 2048) b;
    string[1] args = [name[]];
    assert(!writeResume(b, owner, token, args[]));
    assert(!b.length);
    args[0] = name[0 .. 1464];
    assert(writeResume(b, owner, token, args[]));
    assert(b.length == 2048);
}
