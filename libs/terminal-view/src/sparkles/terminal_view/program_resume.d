/// OSC 7577 revision 0.6. Verify the original wire bytes before interpreting
/// commands. Only the last accepted candidate is retained for a PTY.
module sparkles.terminal_view.program_resume;

import std.digest.sha : SHA256;

import sparkles.base.text.readers : readInteger;

import sparkles.terminal_view.osc_scan : decodeLine, delimiter, validPair;

private enum ResumeResult { ignored, rejected, cleared, accepted }
private enum hex = "0123456789abcdef";

private ulong positive(scope const(char)[] s) @safe pure nothrow @nogc
{
    if (!s.length || s[0] == '0')
        return 0;
    const n = readInteger!ulong(s);
    return n.hasValue && !s.length ? n.value : 0;
}

private char[64] signature(scope const(char)[] raw, scope const(char)[] token)
    @safe pure nothrow @nogc
{
    SHA256 hash;
    hash.put(cast(const(ubyte)[])raw);
    hash.put(cast(const(ubyte)[])":");
    hash.put(cast(const(ubyte)[])token);
    char[64] result;
    foreach (i, b; hash.finish())
    {
        result[i*2] = hex[b >> 4];
        result[i*2+1] = hex[b & 15];
    }
    return result;
}

/// Data only. No shell command text or environment crosses this boundary.
struct ResumeCandidate
{
    /// OSC 7577's minimum supported argument count, including argv[0].
    enum maxArguments = 64;

    int pid;
    ulong time;
    ulong started;
    private char[4096] data;
    private ushort[maxArguments + 1] offsets;
    private ushort size;
    private ushort cwdBegin, cwdEnd;
    size_t count;

    @safe pure nothrow @nogc:
    const(char)[] argument(size_t i) const scope return
        in (i < count)
        => data[offsets[i] .. offsets[i+1]];
    const(char)[] cwd() const scope return => data[cwdBegin .. cwdEnd];

    private bool append(scope const(char)[] value)
    {
        const n = decodeLine(value, data[size .. $]);
        if (n < 0)
            return false;
        size += n;
        return true;
    }

    private bool parse(scope const(char)[] body)
    {
        bool clear;
        size_t at;
        while (true)
        {
            const end = at + delimiter(body[at .. $], ':');
            const pair = body[at .. end];
            const eq = delimiter(pair, '=');
            if (eq == pair.length)
                return false;
            const key = pair[0 .. eq];
            const v = pair[eq+1 .. $];
            if (!validPair(key, v))
                return false;
            // Compare against earlier keys, including unknown extensions.
            for (size_t i; i < at;)
            {
                const j = i + delimiter(body[i .. at], ':');
                if (body[i .. i + delimiter(body[i .. j], '=')] == key)
                    return false;
                i = j + 1;
            }
            switch (key)
            {
                case "mac": return false;
                case "pid":
                case "time": break;
                case "clear":
                    if (v != "1")
                        return false;
                    clear = true;
                    break;
                case "cwd":
                    cwdBegin = size;
                    if (!append(v))
                        return false;
                    cwdEnd = size;
                    if (!cwd.length || cwd[0] != '/')
                        return false;
                    break;
                case "argv":
                    offsets[0] = size;
                    for (size_t i;;)
                    {
                        const j = i + delimiter(v[i .. $], ',');
                        if (count == maxArguments || !append(v[i .. j]))
                            return false;
                        offsets[++count] = size;
                        if (j == v.length)
                            break;
                        i = j + 1;
                    }
                    const cmd = argument(0);
                    if (!cmd.length || cmd[0] == '-'
                        || (cmd[0] != '/' && delimiter(cmd, '/') < cmd.length))
                        return false;
                    break;
                case "need":
                    for (size_t i;;)
                    {
                        const j = i + delimiter(v[i .. $], ',');
                        switch (v[i .. j])
                        {
                            case "pid", "time", "mac", "argv", "cwd", "clear", "need": break;
                            default: return false;
                        }
                        if (j == v.length)
                            break;
                        i = j + 1;
                    }
                    break;
                default: break;
            }
            if (end == body.length)
                break;
            at = end + 1;
        }
        return clear != (count != 0);
    }
}

/// Linux process start ticks, guarded by UID, session and controlling tty.
/// A PID is a lifetime hint; authentication always precedes this check.
package ulong ownerStart(int pid, int session) @system nothrow @nogc
{
    version (linux)
    {
        import core.sys.posix.fcntl : open, O_RDONLY, O_CLOEXEC;
        import core.sys.posix.sys.stat : fstat, stat_t;
        import core.sys.posix.unistd : close, read, getuid;
        import sparkles.base.buffer : UniqueBuffer;
        import sparkles.base.text.writers : writeText;

        UniqueBuffer!(char, 64) path;
        writeText(path, i"/proc/$(pid)/stat");
        path ~= '\0';
        const fd = open(path[].ptr, O_RDONLY | O_CLOEXEC);
        if (fd < 0)
            return 0;
        scope (exit) close(fd);
        stat_t st;
        char[1024] buf;
        const n = read(fd, buf.ptr, buf.length);
        if (n <= 0 || fstat(fd, &st) || st.st_uid != getuid())
            return 0;
        size_t at = n;
        while (at && buf[at-1] != ')')
            --at;
        if (!at || at + 2 >= n || buf[at+1] == 'Z')
            return 0;
        ++at;
        foreach (field; 3 .. 23)
        {
            const end = at + delimiter(buf[at .. n], ' ');
            if (end == n)
                return 0;
            const value = buf[at .. end];
            if ((field == 6 && positive(value) != session) || (field == 7 && value == "0"))
                return 0;
            if (field == 22)
                return positive(value);
            at = end + 1;
        }
    }
    return 0;
}

struct ResumeInbox
{
    private char[64] secret;
    private int session;
    private struct Stamp { int pid; ulong time; }
    private Stamp[128] clocks;
    private ResumeCandidate current;
    private ulong missingSince;
    private ulong lastCheck;
    package bool dirty;

    // Only the Linux launcher can validate the owning process in ownerStart.
    version (linux)
    /// Begin a fresh PTY. Never adopt an outer terminal's token.
    package bool begin() @system nothrow @nogc
    {
        import core.sys.posix.fcntl : open, O_RDONLY, O_CLOEXEC;
        import core.sys.posix.unistd : close, read, geteuid, getuid, getegid, getgid;

        this = ResumeInbox.init;
        if (!getuid() || geteuid() != getuid() || getegid() != getgid())
            return false;
        const fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
        if (fd < 0)
            return false;
        scope (exit) close(fd);
        ubyte[32] bytes;
        if (read(fd, bytes.ptr, bytes.length) != bytes.length)
            return false;
        foreach (i, b; bytes)
        {
            secret[2*i] = hex[b >> 4];
            secret[2*i+1] = hex[b & 15];
        }
        return true;
    }

    package const(char)[] token() const scope return @safe pure nothrow @nogc => secret[];
    package void attach(int child) @safe pure nothrow @nogc { session = child; }
    package ref const(ResumeCandidate) record() const return @safe pure nothrow @nogc => current;

    package void checkExit(ulong now) @system nothrow @nogc
    {
        if (!current.pid || lastCheck == now)
            return;
        lastCheck = now;
        if (ownerStart(current.pid, session) == current.started)
            missingSince = 0;
        else if (!missingSince)
            missingSince = now;
        else if (now >= missingSince + 2)
            remove();
    }

    private void remove() @safe pure nothrow @nogc
    {
        current = ResumeCandidate.init;
        dirty = true;
        missingSince = 0;
    }

    package void observe(scope const(char)[] body, ulong now) @system nothrow @nogc
    {
        if (session > 0)
            accept(body, now, secret[]);
    }

    private ResumeResult accept(scope const(char)[] body, ulong now,
        scope const(char)[] token) @system nothrow @nogc
    {
        if (body.length < 69 || body[$-69 .. $-64] != ":mac=")
            return ResumeResult.ignored;
        const raw = body[0 .. $-69];
        const mac = signature(raw, token);
        uint diff;
        foreach (i, c; mac)
            diff |= c ^ body[$-64+i];
        if (diff)
            return ResumeResult.ignored;

        ulong pid, time;
        for (size_t at; at < raw.length;)
        {
            const end = at + delimiter(raw[at .. $], ':');
            const pair = raw[at .. end];
            if (pair.length >= 5 && pair[0 .. 5] == "time=")
            {
                const t = positive(pair[5 .. $]);
                if (!t || (t > now ? t-now : now-t) > 60)
                    return ResumeResult.ignored;
                if (!time)
                    time = t;
            }
            if (!pid && pair.length >= 4 && pair[0 .. 4] == "pid=")
                pid = positive(pair[4 .. $]);
            at = end + 1;
        }
        if (!time)
            return ResumeResult.ignored;
        if (!pid || pid > int.max)
            return ResumeResult.rejected;
        Stamp* slot;
        foreach (ref stamp; clocks)
        {
            if (stamp.pid == pid)
            {
                if (time < stamp.time)
                    return ResumeResult.ignored;
                slot = &stamp;
                break;
            }
            if (!stamp.pid || stamp.time + 60 < now)
                slot = &stamp;
        }
        ResumeCandidate r;
        r.pid = cast(int) pid;
        r.time = time;
        if (!slot || !r.parse(raw)
            || (r.count && session && (r.started = ownerStart(r.pid, session)) == 0))
        {
            if (current.pid == pid)
                remove();
            return ResumeResult.rejected;
        }
        *slot = Stamp(r.pid, time);
        if (!r.count)
        {
            if (current.pid == pid)
                remove();
            return ResumeResult.cleared;
        }
        current = r;
        missingSince = 0;
        dirty = true;
        return ResumeResult.accepted;
    }
}

///
@("program_resume.upstreamVectorsAndReplay")
@system nothrow @nogc unittest
{
    enum token = "dummy-token-replace-me";
    enum raw = "pid=74877:time=1795543200:";
    enum body = raw ~ "argv=bGF6eWdpdA==:cwd=L2hvbWUvdXNlci9zcmMvcHJvamVjdA=="
        ~ ":mac=35cb909805c380336efd3689a125acc774a9dec8422a1d21492ebec06ca758e1";
    enum clear = raw ~ "clear=1:mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93";
    ResumeInbox s;
    with (ResumeResult)
    {
        assert(s.accept(body, 1795543200, token) == accepted);
        assert(s.record.argument(0) == "lazygit" && s.record.cwd == "/home/user/src/project");
        assert(s.accept(clear, 1795543261, token) == ignored);
        assert(s.accept(clear, 1795543200, "other") == ignored && s.record.pid == 74877);
        assert(s.accept(clear, 1795543260, token) == cleared && !s.record.pid);
    }
}

///
@("program_resume.strictRejectionAndEmptyArgs")
@system unittest
{
    ResumeInbox s;
    auto send(string raw)
    {
        const mac = signature(raw, "test");
        return s.accept(raw ~ ":mac=" ~ mac[], 100, "test");
    }
    enum prefix = "pid=1:time=100:";
    with (ResumeResult)
    {
        foreach (bad; ["argv=Li9ydW4uc2g=", "argv=YQ==:clear=1", "argv=YQ==:cwd=cHJvamVjdA==",
            "argv=YQ==:need=later", "argv=YQ==:x=y:x=z", "argv=YQ=", "argv=YQ==,Cg==",
            "argv=YQ==:", "argv=YQ==:argv=YQ==", "argv=YQ==,/w==", "argv=,YQ=="])
        {
            assert(send(prefix ~ "argv=YQ==,,Yg,") == accepted);
            assert(s.record.count == 4 && s.record.argument(1) == "" && s.record.argument(2) == "b");
            assert(send("pid=1:time=99:clear=1") == ignored && s.record.pid == 1);
            assert(send(prefix ~ bad) == rejected && !s.record.pid);
        }
    }
}

///
@("program_resume.minimumCapacityOwnerIsolationAndReplay")
@system unittest
{
    import std.array : replicate;

    ResumeInbox s;
    auto send(string raw)
    {
        const mac = signature(raw, "test");
        return s.accept(raw ~ ":mac=" ~ mac[], 100, "test");
    }
    enum prefix = "pid=1:time=100:argv=YQ";
    with (ResumeResult)
    {
        const args = prefix ~ ",".replicate(63);
        const padded = args ~ ":extension=";
        const raw = padded ~ "x".replicate(2048 - 9 - 69 - padded.length);
        assert(send(raw) == accepted && s.record.count == 64);
        assert(send("pid=2:time=100:argv=YQ=:x=1") == rejected && s.record.pid == 1);
        assert(send("pid=2:time=100:clear=1") == cleared && s.record.pid == 1);
        assert(send("pid=1:time=9999999999999999999999:clear=1") == ignored);
        assert(send(args ~ ",") == rejected && !s.record.pid);
        assert(send(prefix) == accepted);
        assert(send("pid=1:time=101:clear=1") == cleared);
        assert(send(prefix) == ignored && !s.record.pid);
    }
}
