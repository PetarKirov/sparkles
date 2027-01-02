/++
An interactive POSIX adapter for $(REF writeStatus, sparkles,core_cli,program_protocol)
and OSC 7577. Owns stdin until `finish`; applications that already have a
terminal event loop should use the writers directly.
+/
module sparkles.core_cli.program_terminal;

import core.time : MonoTime, msecs;
import std.algorithm.searching : startsWith;
import std.process : environment;
import std.stdio : stdout;

import sparkles.base.buffer : UniqueBuffer;
import sparkles.core_cli.program_protocol;

version (Android) {}
else version (Posix) version = PosixInput;

/// One foreground interaction. No queries, input or reports on pipes.
struct ProgramTerminal
{
    @disable this(this);
    private void delegate() nothrow @nogc restore;
    private bool offered;
    private Replies replies;
    private char pending;

    /// Optional trace of printable sequences. Resume data is always redacted.
    void delegate(string line) trace;

    /// Enter byte input and query support, optionally including colour queries.
    /// A DA1 reply ends the probe early, including on unsupported terminals.
    bool begin(bool colours = false, int timeoutMs = 350) @system
    in (restore is null && timeoutMs > 0)
    {
        version (PosixInput)
        {
            import sparkles.base.term_caps : isTerminal, StdStream;
            import sparkles.core_cli.key_input : enterCbreak;

            if (!isTerminal(StdStream.stdin) || !isTerminal()
                || environment.get("TERM") == "dumb" || environment.get("TERM") == "linux")
                return false;
            restore = enterCbreak();
            if (restore is null)
                return false;
            scope (failure) finish();
            replies = Replies.init;
            pending = 0;
            send(statusQuery);
            if (colours)
            {
                send("\x1b]10;?\x1b\\");
                send("\x1b]11;?\x1b\\");
                send("\x1b[?996n");
            }
            send("\x1b[c");
            readInput(timeoutMs, true);
            return true;
        }
        else return false;
    }

    /// Restore the tty even on exceptions. Withdrawal is a separate decision:
    /// never withdraw because the terminal itself went away.
    void finish() @system nothrow @nogc
    {
        if (restore !is null)
            restore();
        restore = null;
        offered = false;
    }

    /// Results of the probe. Resume is advertised by the environment alone.
    bool statusSupported() const @safe pure nothrow @nogc => replies.status;
    /// ditto
    bool resumeAvailable() const @safe => resumeToken.length != 0;

    // Keep the secret out of the struct, including its default formatting.
    private string resumeToken() const @safe =>
        restore is null ? null : environment.get("OSC7577_TOKEN");
    /// Most recent CSI 997 report, or "unknown".
    string scheme() const @safe pure nothrow @nogc => replies.scheme;

    /// Read one ASCII key while handling terminal replies. Zero means timeout,
    /// Ctrl+D means EOF, and Ctrl+C is delivered as a key. Negative waits forever.
    char key(int timeoutMs = -1) @system
    {
        if (restore is null)
            return '\x04';
        if (pending)
        {
            const c = pending;
            pending = 0;
            return c;
        }
        return readInput(timeoutMs, false);
    }

    /// Send only when the feature probe succeeded.
    bool report(in ProgramStatus status) @system
    {
        UniqueBuffer!(char, 512) bytes;
        if (!statusSupported || restore is null || !writeStatus(bytes, status))
            return false;
        send(bytes[]);
        return true;
    }

    /// Offer this executable with replacement arguments and the current cwd.
    /// If the new command cannot be represented, withdraw the stale offer.
    bool checkpoint(scope const(string)[] arguments) @system
    {
        import std.file : getcwd;
        import sparkles.base.driver_libc : thisProgramPath;

        const token = resumeToken;
        if (!token.length)
            return false;
        UniqueBuffer!(char, 2048) bytes;
        if (!writeResume(bytes, owner(), token, [thisProgramPath()] ~ arguments, getcwd()))
        {
            withdraw();
            return false;
        }
        send(bytes[], "argv=<private>:cwd=<private>");
        offered = true;
        return true;
    }

    /// On user cancellation or completion, remove a previously sent offer.
    bool withdraw() @system
    {
        UniqueBuffer!(char, 128) bytes;
        if (!offered || !writeResumeClear(bytes, owner(), resumeToken))
            return false;
        send(bytes[], "clear=1");
        offered = false;
        return true;
    }

    private static ResumeOwner owner() @system
    {
        import std.datetime : Clock;
        import std.process : thisProcessID;

        return ResumeOwner(thisProcessID, Clock.currTime.toUnixTime);
    }

    private void send(scope const(char)[] bytes, string resume = null) @system
    {
        stdout.rawWrite(bytes);
        stdout.flush();
        if (trace !is null)
            trace(resume.length ? "→ OSC 7577 ; " ~ resume ~ ":mac=<redacted> ST"
                : "→ " ~ printable(bytes));
    }

    // Read exactly through DA1. Keep one early keystroke for the caller.
    private char readInput(int timeoutMs, bool probing) @system
    {
        version (PosixInput)
        {
            import core.stdc.errno : EINTR, errno;
            import core.sys.posix.poll : poll, pollfd, POLLIN;
            import sparkles.core_cli.key_input : readBytePosix;

            const deadline = MonoTime.currTime + timeoutMs.msecs;
            pollfd fd;
            fd.events = POLLIN;
            bool first = true;
            while (true)
            {
                const left = (deadline - MonoTime.currTime).total!"msecs";
                if (!first && timeoutMs >= 0 && left <= 0)
                    return 0;
                first = false;
                const n = poll(&fd, 1, timeoutMs < 0 ? -1 : left <= 0 ? 0 : cast(int) left);
                if (n == 0)
                    return 0;
                if (n < 0 && errno == EINTR)
                    continue;
                char c;
                if (n < 0 || readBytePosix(c) != 1)
                    return '\x04';
                const event = replies.feed(c, probing);
                if (event == Event.key)
                {
                    if (!probing)
                        return c;
                    if (!pending || c == '\x03')
                        pending = c;
                }
                if (trace !is null && (event == Event.reply || event == Event.fence))
                    trace("← " ~ printable(replies.frame));
                if (probing && event == Event.fence)
                    return 0;
            }
        }
        else return '\x04';
    }
}

/// An unopened session cannot take input or emit sequences.
@("program_terminal.inactive")
@system unittest
{
    ProgramTerminal t;
    assert(!t.statusSupported && !t.resumeAvailable && t.scheme == "unknown");
    assert(!t.report(ProgramStatus.init) && !t.checkpoint(null) && !t.withdraw());
    assert(t.key() == '\x04');
    t.finish();
}

private string printable(scope const(char)[] bytes) @safe pure
{
    const osc = bytes[1] == ']';
    const end = !osc ? bytes.length : bytes[$-1] == '\a' ? bytes.length - 1 : bytes.length - 2;
    string result = osc ? "OSC " : "CSI ";
    foreach (char c; bytes[2 .. end])
        result ~= c >= ' ' && c <= '~' ? c : '?';
    return result ~ (osc ? " ST" : "");
}

private enum Event { none, key, reply, fence }

// Keep partial sequences across poll timeouts. Never interpret the contents
// of a terminal reply as a decision at an approval prompt.
private struct Replies
{
    bool status;
    string scheme = "unknown";
    char[4096] data;
    size_t used, complete;

    const(char)[] frame() const scope return @safe pure nothrow @nogc => data[0 .. complete];

    Event feed(char c, bool probing) @safe pure nothrow @nogc
    {
        if (c == '\x03' || c == '\x04')
        {
            used = 0;
            return Event.key;
        }
        if (!used && c != '\x1b')
            return c == '\r' || c == '\n' || (c >= ' ' && c <= '~') ? Event.key : Event.none;
        if (used < data.length)
            data[used] = c;
        ++used;
        if (used < 2)
            return Event.none;
        const osc = data[1] == ']';
        if (osc ? c != '\a' && c != '\\' : data[1] == '[' && (used == 2 || c < '@' || c > '~'))
            return Event.none;
        if (osc && c == '\\' && used <= data.length && data[used-2] != '\x1b')
            return Event.none;
        complete = used;
        used = 0;
        if (complete > data.length)
            return Event.none;
        if (osc)
        {
            const body_ = frame[2 .. $ - (c == '\a' ? 1 : 2)];
            if (body_ == "7501;?" || body_.startsWith("7501;?:") || body_.startsWith("7501;? :"))
            {
                if (probing)
                    status = true;
            }
            else if (!body_.startsWith("10;rgb:") && !body_.startsWith("11;rgb:"))
                return Event.none;
        }
        else if (frame == "\x1b[?997;1n" || frame == "\x1b[?997;2n")
            scheme = frame[$-2] == '1' ? "dark" : "light";
        else if (frame.startsWith("\x1b[?") && c == 'c')
            return Event.fence;
        else return Event.none;
        return Event.reply;
    }
}

/// BEL, ST, optional fields, keyboard input and the DA1 fence can interleave.
@("program_terminal.fragmentedReplies")
@safe pure nothrow @nogc unittest
{
    Replies r;
    int replies, keys;
    foreach (char c; "q\x1b]7501;?:states=idle,done:future=x\a\x1b]10;rgb:f/f/f\x1b\\"
        ~ "\x1b[?997;2n\x1b[A\x1b[?1;2c")
    {
        const e = r.feed(c, true);
        replies += e == Event.reply;
        keys += e == Event.key;
        if (e == Event.fence)
            break;
    }
    assert(r.status && r.scheme == "light" && replies == 3 && keys == 1);
    assert(r.frame == "\x1b[?1;2c");
    r = Replies.init;
    foreach (char c; statusQuery)
        r.feed(c, true);
    assert(r.status);
}

/// A late reply cannot change the probe's verdict or answer a prompt.
@("program_terminal.afterFence")
@safe pure nothrow @nogc unittest
{
    Replies r;
    foreach (char c; "\x1b]7501;?:extension=yes\x1b\\\x1b[?997;1n")
        assert(r.feed(c, false) != Event.key);
    assert(!r.status && r.scheme == "dark");
    assert(r.feed('y', false) == Event.key);
}
