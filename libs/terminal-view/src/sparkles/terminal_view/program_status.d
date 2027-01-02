/// OSC 7501 revision 0.4. One live store per PTY, independent of the screen.
module sparkles.terminal_view.program_status;

import sparkles.base.buffer : HeapBuffer;
import sparkles.base.text.readers : readInteger;

import sparkles.terminal_view.osc_scan : appendSanitized, decodeLine, delimiter, isIdentifier, validPair;

@safe pure nothrow @nogc:

enum ProgramState : ubyte { idle, working, done, blocked, error }
enum BlockedKind : ubyte { unspecified, permission, question, auth }

private const(char)[] trim(return scope const(char)[] s)
{
    while (s.length && (s[0] == ' ' || s[0] == '\t'))
        s = s[1 .. $];
    while (s.length && (s[$-1] == ' ' || s[$-1] == '\t'))
        s = s[0 .. $-1];
    return s;
}

// A malformed path can be superseded by a later id. A size limit applies
// to every pair, even when a later id would otherwise win.
private bool pathWithinLimits(scope const(char)[] path, out bool valid)
{
    valid = true;
    foreach (level; 0 .. 8)
    {
        const n = delimiter(path, '/');
        if (n > 32)
            return false;
        if (!n || !isIdentifier(path[0 .. n]))
            valid = false;
        if (n == path.length)
            return true;
        path = path[n + 1 .. $];
    }
    return false;
}

/// A report owns its bytes. Empty id denotes the root, -1 indeterminate progress.
struct ProgramStatus
{
    @safe pure nothrow @nogc:
    ProgramState state;
    BlockedKind kind;
    int progress = -1;
    ulong updated;
    /// Tells a report of a terminal elsewhere from a repeated one; 0 for a local one.
    ulong stamp;
    private char[128] idBytes;
    private char[32] appBytes;
    private char[192] titleBytes;
    private char[2048] messageBytes;
    private size_t idLen, appLen, titleLen, messageLen;
    const(char)[] id() const scope return => idBytes[0 .. idLen];
    const(char)[] app() const scope return => appBytes[0 .. appLen];
    const(char)[] title() const scope return => titleBytes[0 .. titleLen];
    const(char)[] message() const scope return => messageBytes[0 .. messageLen];
}

/// What a terminal elsewhere says of one of its programs (`TRX9`), already decoded.
struct ProgramReport
{
    const(char)[] id, state, kind, app, title, message; ///
    int progress = -1; ///
    ulong stamp;       /// Another one for each report.
}

/**
`from` as a record, under the limits of OSC 7501: an unknown state is `idle`, controls are
dropped and a long text is cut. False when its id is not one.
*/
bool readReport(scope const ProgramReport from, out ProgramStatus r)
{
    static size_t keep(scope const(char)[] text, scope char[] into)
    {
        size_t n;
        cast(void) appendSanitized(text, into, n);
        return n;
    }

    bool isValid = true;
    if (from.id.length > r.idBytes.length
        || from.id.length && (!pathWithinLimits(from.id, isValid) || !isValid))
        return false;
    r.idBytes[0 .. from.id.length] = from.id[];
    r.idLen = from.id.length;
    static foreach (s; __traits(allMembers, ProgramState))
        if (from.state == s)
            r.state = __traits(getMember, ProgramState, s);
    static foreach (k; __traits(allMembers, BlockedKind))
        if (from.kind == k && r.state == ProgramState.blocked)
            r.kind = __traits(getMember, BlockedKind, k);
    if (from.progress >= 0 && from.progress <= 100
        && (r.state == ProgramState.working || r.state == ProgramState.blocked))
        r.progress = from.progress;
    if (from.app.length <= r.appBytes.length && isIdentifier(from.app))
    {
        r.appBytes[0 .. from.app.length] = from.app[];
        r.appLen = from.app.length;
    }
    r.titleLen = keep(from.title, r.titleBytes[]);
    r.messageLen = keep(from.message, r.messageBytes[]);
    r.stamp = from.stamp;
    return true;
}

private bool parse(scope const(char)[] body, out ProgramStatus r, out bool clear)
{
    bool known, validId = true;
    while (body.length)
    {
        const end = delimiter(body, ':');
        const pair = body[0 .. end];
        body = body[end + (end < body.length) .. $];
        const eq = delimiter(pair, '=');
        const key = trim(pair[0 .. eq]);
        if (key.length > 16)
            return false;
        if (eq == pair.length)
            continue;
        const v = trim(pair[eq+1 .. $]);
        if (!validPair(key, v))
        {
            if (key == "id")
                validId = false;
            continue;
        }
        switch (key)
        {
            case "state":
                known = clear = v == "clear";
                static foreach (s; __traits(allMembers, ProgramState))
                    if (v == s)
                    {
                        known = true;
                        r.state = __traits(getMember, ProgramState, s);
                    }
                break;
            case "kind":
                r.kind = v == "auth" ? BlockedKind.auth :
                    v == "permission" ? BlockedKind.permission :
                    v == "question" ? BlockedKind.question : BlockedKind.unspecified;
                break;
            case "progress":
                const(char)[] rest = v;
                const p = readInteger!uint(rest);
                r.progress = p.hasValue && !rest.length && p.value <= 100 ? cast(int) p.value : -1;
                break;
            case "id":
                if (v.length > r.idBytes.length || !pathWithinLimits(v, validId))
                    return false;
                r.idBytes[0 .. v.length] = v[];
                r.idLen = v.length;
                break;
            case "app":
                if (v.length > r.appBytes.length)
                    return false;
                r.appBytes[0 .. v.length] = v[];
                r.appLen = isIdentifier(v) ? v.length : 0;
                break;
            case "msg":
            case "title":
                const msg = key == "msg";
                if (v.length > (msg ? 2732 : 256))
                    return false;
                const n = decodeLine(v, msg ? r.messageBytes[] : r.titleBytes[]);
                if (n < 0)
                    return false;
                if (msg)
                    r.messageLen = n;
                else
                    r.titleLen = n;
                break;
            default: break;
        }
    }
    if (r.state != ProgramState.blocked)
    {
        r.kind = BlockedKind.unspecified;
        if (r.state != ProgramState.working)
            r.progress = -1;
    }
    return known && validId;
}

private bool below(scope const(char)[] id, scope const(char)[] parent) =>
    !parent.length || (id.length >= parent.length && id[0 .. parent.length] == parent
        && (id.length == parent.length || id[parent.length] == '/'));

struct ProgramStatuses
{
    @safe pure nothrow @nogc:
    private HeapBuffer!ProgramStatus rows;
    ulong generation;
    /// Forget all records when the host turns status reporting off.
    void reset() => prune(false);
    /// Borrowed until the next mutation.
    const(ProgramStatus)[] records() const return scope => rows[];

    /// Exact lookup, with the root addressed by an empty id.
    const(ProgramStatus)* find(scope const(char)[] id) const return scope
    {
        foreach (ref r; rows[])
            if (r.id == id)
                return &r;
        return null;
    }

    /// Resolve at read time: a parent can change after the child reports.
    const(char)[] effectiveApp(scope const(char)[] id) const return scope
    {
        size_t best = rows.length;
        foreach (i, ref r; records)
            if (r.app.length && below(id, r.id)
                && (best == rows.length || r.id.length > rows[best].id.length))
                best = i;
        return best == rows.length ? null : rows[best].app;
    }

    package void prune(bool transientOnly, scope const(char)[] id = null)
    {
        size_t keep;
        foreach (i, ref r; rows[])
        {
            if (transientOnly ? r.state == ProgramState.working || r.state == ProgramState.blocked
                : below(r.id, id))
                continue;
            if (keep != i)
                rows[keep] = r;
            ++keep;
        }
        if (keep != rows.length)
        {
            rows.length = keep;
            ++generation;
        }
    }

    package void report(scope const(char)[] body)
    {
        ProgramStatus r;
        bool clear;
        if (!parse(body, r, clear))
            return;
        if (clear)
            return prune(false, r.id);
        set(r);
    }

    /// Replaces the record of `r`'s id, or adds it.
    private void set(ref ProgramStatus r)
    {
        r.updated = ++generation;
        size_t oldest;
        foreach (i, ref current; rows[])
        {
            if (current.id == r.id)
            {
                current = r;
                return;
            }
            if (current.updated < rows[oldest].updated)
                oldest = i;
        }
        if (rows.length == 256)
            rows[oldest] = r;
        else
            rows ~= r;
    }

    /// Takes a report of a terminal elsewhere. One that is here already changes nothing.
    package void take(scope const ProgramReport report)
    {
        ProgramStatus r;
        if (!readReport(report, r))
            return;
        if (auto held = find(r.id))
        {
            r.updated = held.updated;
            if (r == *held)
                return;
        }
        set(r);
    }

    /// Removes one record, and not those below it.
    package void remove(scope const(char)[] id)
    {
        foreach (i, ref r; rows[])
            if (r.id == id)
            {
                foreach (next; i + 1 .. rows.length)
                    rows[next - 1] = rows[next];
                rows.length = rows.length - 1;
                ++generation;
                return;
            }
    }

    /// Makes `all` the only records. Those that stay keep their place and generation.
    package void replace(scope const(ProgramReport)[] all)
    {
        for (size_t i = rows.length; i > 0; --i)
        {
            bool stays;
            foreach (ref report; all)
                if (report.id == rows[i - 1].id)
                    stays = true;
            if (!stays)
            {
                const gone = rows[i - 1].idBytes;
                remove(gone[0 .. rows[i - 1].idLen]);
            }
        }
        foreach (ref report; all)
            take(report);
    }
}

///
@("program_status.replaceHierarchyAndLifetime")
@safe pure nothrow @nogc unittest
{
    ProgramStatuses s;
    s.report("state=working:id=a/b:progress=100:kind=auth");
    s.report("state=idle:app=root");
    s.report("state=error:id=a:app=worker");
    assert(s.find("").state == ProgramState.idle && s.find("a/b").progress == 100);
    assert(s.effectiveApp("a/b") == "worker" && s.effectiveApp("ab") == "root");
    s.report("state=done:id=a:msg=SGk");
    assert(s.records[2].message == "Hi" && s.effectiveApp("a/b") == "root");
    s.report("state=clear:id=a");
    assert(s.records.length == 1 && s.find("a/b") is null);
    s.report("state=blocked:id=b:progress=0:kind=auth");
    s.report("state=done:id=c");
    s.prune(true);
    assert(s.records.length == 2 && s.records[1].id == "c");
    s.reset();
    assert(!s.records.length);
}

///
@("program_status.atomicValidation")
@safe pure nothrow @nogc unittest
{
    ProgramStatuses s;
    s.report("state=idle:broken: state = blocked :future=1:progress=101:kind=auth:title=SGk=");
    static immutable invalid = ["state=clear:id=", "state=clear:id=bad//path", "state=future",
        "state=clear:msg=AQ==", "state=idle:msg=woA=", "state=done:title=/w==",
        "state=done:msg=Zg=:msg=Zg==",
        "state=done:id=a/b/c/d/e/f/g/h/i:id=ok",
        "state=done:id=123456789012345678901234567890123:id=ok"];
    foreach (bad; invalid)
        s.report(bad);
    assert(s.generation == 1 && s.records[0].kind == BlockedKind.auth);
    assert(s.records[0].progress == -1 && s.records[0].title == "Hi");
    s.report("state=working:progress=100x:id=bad//path:id=a/b/c/d/e/f/g/h");
    assert(s.records.length == 2 && s.records[1].progress == -1);
    s.report("state=working:progress=429496729600");
    assert(s.records[0].progress == -1);
}

/// A server sends every record again after a reconnection.
@("program_status.remoteReports")
@safe pure nothrow @nogc unittest
{
    ProgramStatuses s;
    static immutable ProgramReport[3] first = [
        {state: "blocked", kind: "auth", app: "sudo", message: "Pass\x1bword\n?", progress: 7, stamp: 1},
        {id: "a/b", state: "done", kind: "auth", progress: 50, stamp: 2},
        {id: "bad//id", state: "done", stamp: 3},
    ];
    s.replace(first[]);
    assert(s.records.length == 2 && s.generation == 2);
    assert(s.find("").kind == BlockedKind.auth && s.find("").progress == 7);
    assert(s.find("").message == "Password?" && s.effectiveApp("a/b") == "sudo");
    assert(s.find("a/b").kind == BlockedKind.unspecified && s.find("a/b").progress == -1);

    s.replace(first[]);
    assert(s.generation == 2, "nothing is new");
    static immutable ProgramReport again = {id: "a/b", state: "done", stamp: 4};
    s.take(again);
    assert(s.generation == 3, "the same state, reported again");
    static immutable ProgramReport unknown = {id: "a", state: "sleeping", app: "not an app"};
    s.take(unknown);
    assert(s.find("a").state == ProgramState.idle && !s.find("a").app.length);

    s.remove("a");
    assert(s.find("a") is null && s.find("a/b") !is null, "only the one that was named");
    s.replace(null);
    assert(!s.records.length);
}

@("program_status.remoteReports.longTextIsCut")
@safe pure nothrow @nogc unittest
{
    static immutable char[5000] long_ = 'x';
    const ProgramReport huge = {state: "error", title: long_[], message: long_[], app: long_[]};
    ProgramStatus r;
    assert(readReport(huge, r));
    assert(r.title.length == 192 && r.message.length == 2048 && !r.app.length);
    const ProgramReport badId = {id: long_[], state: "error"};
    assert(!readReport(badId, r));
}

///
@("program_status.evictLeastRecentlyUpdated")
@safe pure nothrow @nogc unittest
{
    ProgramStatuses s;
    char[20] report = "state=idle:id=000000";
    foreach (i; 0 .. 256)
    {
        report[$-2] = cast(char) ('a' + i / 16);
        report[$-1] = cast(char) ('a' + i % 16);
        s.report(report[]);
    }
    s.report("state=working:id=0000aa");
    s.report("state=error:id=new");
    assert(s.records.length == 256 && s.records[1].id == "new");
}
