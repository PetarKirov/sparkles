/// OSC 7501 revision 0.4. One live store per PTY, independent of the screen.
module sparkles.terminal_view.program_status;

import sparkles.base.buffer : HeapBuffer;
import sparkles.base.text.utf8 : utf8SequenceLength;
import sparkles.terminal_view.osc_scan : decodeBase64Lenient;

@safe pure nothrow @nogc:

enum ProgramState : ubyte { idle, working, done, blocked, error }
enum BlockedKind : ubyte { unspecified, permission, question, auth }

package bool segmentByte(char c) =>
    c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9'
    || c == '_' || c == '.' || c == '+' || c == '-';

package bool validPair(scope const(char)[] k, scope const(char)[] v)
{
    if (!k.length)
        return false;
    foreach (char c; k)
        if (c < 'a' || c > 'z')
            return false;
    foreach (char c; v)
        if (!segmentByte(c) && c != ',' && c != '/' && c != '=')
            return false;
    return true;
}

// Accept omitted padding, never partial padding or padding inside the text.
package ptrdiff_t decodeLine(scope const(char)[] src, scope char[] dst)
{
    foreach (i, char c; src)
        if (c == '=' && (src.length % 4 || i + 2 < src.length || src[$-1] != '='))
            return -1;
    const n = decodeBase64Lenient(src, cast(ubyte[]) dst);
    if (n < 0)
        return -1;
    const text = dst[0 .. n];
    for (size_t i; i < text.length;)
    {
        const len = text[i] < 128 ? 1 : utf8SequenceLength(text, i);
        if (!len || text[i] < ' ' || text[i] == 127
            || (text[i] == 0xc2 && text[i+1] <= 0x9f))
            return -1;
        i += len;
    }
    return n;
}

package size_t delimiter(scope const(char)[] s, char delimiter)
{
    foreach (i, char c; s)
        if (c == delimiter)
            return i;
    return s.length;
}

private const(char)[] trim(return scope const(char)[] s)
{
    while (s.length && (s[0] == ' ' || s[0] == '\t'))
        s = s[1 .. $];
    while (s.length && (s[$-1] == ' ' || s[$-1] == '\t'))
        s = s[0 .. $-1];
    return s;
}

private bool pathValid(scope const(char)[] path, uint depth)
{
    size_t len;
    foreach (char c; path)
    {
        if (c == '/' && len && depth > 1)
        {
            --depth;
            len = 0;
        }
        else if (!segmentByte(c) || ++len > 32)
            return false;
    }
    return len != 0;
}

/// A report owns its bytes. Empty id denotes the root, -1 indeterminate progress.
struct ProgramStatus
{
    @safe pure nothrow @nogc:
    ProgramState state;
    BlockedKind kind;
    int progress = -1;
    ulong updated;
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
                int p = v.length ? 0 : -1;
                foreach (char c; v)
                {
                    if (c < '0' || c > '9' || (p = p * 10 + c - '0') > 100)
                    {
                        p = -1;
                        break;
                    }
                }
                r.progress = p;
                break;
            case "id":
                if (v.length > r.idBytes.length)
                    return false;
                validId = pathValid(v, 8);
                r.idBytes[0 .. v.length] = v[];
                r.idLen = v.length;
                break;
            case "app":
                if (v.length > r.appBytes.length)
                    return false;
                r.appBytes[0 .. v.length] = v[];
                r.appLen = pathValid(v, 1) ? v.length : 0;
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
        "state=done:msg=Zg=:msg=Zg=="];
    foreach (bad; invalid)
        s.report(bad);
    assert(s.generation == 1 && s.records[0].kind == BlockedKind.auth);
    assert(s.records[0].progress == -1 && s.records[0].title == "Hi");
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
