/**
A plan reused while nothing it read has changed (build-graph SPEC BGP2).

Planning records what it read (BGP1): every file with its digest, every
probe, listing and link, every environment variable and `pkg-config` query.
After it plans, `ci` keeps the plan beside the store, under
`<cache>/plans/<request>.plan`, with that read set and each file's identity
(device, inode, size, modification and change times), taken on the handle
that read the file again and found the digest planning recorded. The next
run with the same request (the same arguments, tools, toolchain and its
table, `ci` binary and store layout, $(LREF planRequest)) checks the read set
($(LREF reusePlan)) through a fresh tree over the plan's roots, under the
rules planning read by (BGF3), and, when every entry still holds, takes the
plan instead of planning:

$(LIST
    * a file in the Nix store, which still exists, holds: its contents are its
        name's;
    * any other file holds unread when its identity is unchanged, it lies on
        the file system whose clock the plan was made by (a probe file's mtime,
        as BGK5 reads it), neither of its times is within two seconds of that
        clock when planning began, and its change time cannot be set; any other
        is read and its digest compared;
    * a listing holds unlisted when every directory it rests on keeps the
        identity kept with the plan ($(LREF listingsHolding)), and is made
        again and compared otherwise;
    * a probe and a link are made again and compared;
    * an environment variable is read and compared, but one a host's entry in
        the toolchain table supplies (its name holds the host, `<host>:NAME`),
        which the request covers through the table's digest;
    * a `pkg-config` query holds as the caller's check says: unasked while the
        program, every directory it searches and every variable it reads are
        covered by the request and lie in the Nix store, else asked again.
)

A lookup the tree refuses, as planning would, plans again. Any doubt plans
again, and the reason is logged at trace level.
*/
module plan_reuse;

import core.thread : Thread;
import std.algorithm.searching : startsWith;
import std.conv : text, to;

import sparkles.build_graph.cutoff : PlanParts;
import sparkles.build_graph.actions : Action, ActionGraph, ActionKind, DeclaredOutput;
import sparkles.build_primitives.resolve.tree : ResolveTree, WalkedDirectory;
import sparkles.build_primitives.task.action : EnvEntry, InertAction, InProcessAction, ProcessAction,
    SandboxPolicy, StdinPolicy, TaskAction;
import sparkles.build_primitives.task.model : EdgeCondition, EdgeReason, TaskEdge, TaskId;
import sparkles.base.vfs.types : EntryKind, Stat;
import sparkles.build_primitives.workspace.discovery : EnvironmentSource, ReadEntry, ReadKind, ReadSet;

/// The cache's own format: any change to what it holds, or to how a request
/// or an entry is checked, moves it.
enum uint planCacheFormat = 8;

/// BGK5: the clock a plan was made by, as the file system holding the cache
/// keeps it (the mtime of a file written as planning began), and that file
/// system's device. A file's identity vouches for it only on that device.
struct PlanClock
{
    bool known;   /// false: no identity vouches for any file
    long nowNs;   /// nanoseconds since the epoch
    ulong device; ///
}

/// BGK5's margin: a time this close to the clock does not vouch for a file.
enum long racyNs = 2_000_000_000;

/// What a reused plan carries: everything the run takes from planning but
/// the variant plan, which only `ci commits build-each` reads, and which
/// therefore never reuses.
struct ReusablePlan
{
    ActionGraph graph;          ///
    ReadSet reads;              ///
    string text;                /// the rendered plan
    size_t requests, targets;   ///
    string[] packageDirectories; ///
    string[] roots;             /// the trees planning read through
    string[][string] testTools; ///
    string[string] singleFileLinks;  ///
    string[string] singleFileErrors; ///
    RequestArtifact[] artifacts;     ///
    PlanParts parts;                 /// BGP6: kept apart; a plan taken back has none
    /// The digest of its actions, edges and text, as hex: what names its
    /// actions for the whole-run record (BGS12), which keeping it again with
    /// other identities does not move; empty until it is first kept.
    string contents;
}

/**
What a package command's request builds (`ci build`, `ci run`, build-graph
E7): the action whose output is its artifact, and where dub would write and
run it.
*/
struct RequestArtifact
{
    /// The action whose output it is; empty when the request makes none.
    string task;
    string file;             /// its name among the action's outputs
    string targetPath;       /// the directory dub writes it to, absolute
    string workingDirectory; /// where dub runs it, absolute; empty for the caller's directory
    bool executable;         /// an executable, which `ci run` runs
}

// ── the stored form: plain fields, so the codec needs no access to any type's
// internals, and the format is this module's to version ──────────────────────

private struct StoredEntry
{
    string path;
    bool found;
    string digest; // hex
    ReadKind kind;
    string names;
    // A file's identity when the plan was kept; `identified` false for any
    // other kind, or a file that could not be stat'ed (it is then read).
    bool identified;
    ulong device, inode, size;
    long mtime, ctime;
    // A listing's: the directories it rests on, with their identities
    // (BGP2); none when it is checked by listing it again.
    StoredDirectory[] directories;
    // A summary's: the digest of the bytes it was extracted from (BGP5),
    // which its identity vouches for, as a file's vouches for its digest.
    string content; // hex
}

// A directory a listing rests on, and its identity when the plan was kept.
private struct StoredDirectory
{
    string path;
    bool ancestor; // above the listed directory: only that it is the same one bears
    ulong device, inode, size;
    long mtime, ctime;
}

private struct StoredProcess
{
    string[] argv;
    EnvEntry[] envDelta;
    string cwd;
    StdinPolicy stdin;
    long timeoutHnsecs;
    SandboxPolicy sandbox;
    bool completeEnvironment;
}

private struct StoredAction
{
    ActionKind kind;
    string id;
    size_t variant;
    // Which of `TaskAction`'s kinds it is: 0 a process, 1 in-process, 2 inert.
    uint actionKind;
    StoredProcess process;
    string handler;
    string[] arguments;
    string note;
    DeclaredOutput[] outputs;
    uint weight;
    bool provisional;
    string[] searchInputs;
    string[] exclusiveKeys;
    string toolchain;
}

private struct StoredEdge
{
    string prerequisite, dependent;
    EdgeCondition condition;
    EdgeReason reason;
}

private struct Pair
{
    string key;
    string[] values;
}

private struct StoredPlan
{
    uint format;
    string request;
    bool clocked;      // whether the file system's clock was read (BGK5)
    long madeAtNs;     // when planning began, by that clock, in ns since the epoch
    ulong clockDevice; // the device that clock is the clock of
    StoredEntry[] reads;
    StoredAction[] actions;
    StoredEdge[] edges;
    string text;
    size_t requests, targets;
    string[] packageDirectories;
    string[] roots;
    Pair[] testTools;
    Pair[] singleFileLinks;  // one value each
    Pair[] singleFileErrors; // ditto
    RequestArtifact[] artifacts;
    string contents; // `ReusablePlan.contents`
    // Made afresh each time a plan is kept, and held by its reads: reads kept
    // for another keeping of a plan of the same contents are not its own.
    string nonce;
}

// A plan's parts (BGP6), kept apart: read only when a summary changed.
private struct StoredParts
{
    uint format;
    string nonce; // its plan's
    PlanParts parts;
}

// ── the stored form's bytes: every field in declaration order, a number in
// its own width little-endian, a string or an array after its length; a
// string read back is a slice of the kept bytes, so a 20 MiB plan decodes
// without copying its text ────────────────────────────────────────────────

private enum string planMagic = "sparkles-plan\n";

private void encode(T, W)(ref W w, const ref T v) @safe
{
    import std.traits : isIntegral, OriginalType;

    static if (is(T == enum))
    {
        const OriginalType!T raw = v;
        encode(w, raw);
    }
    else static if (is(T == bool))
        w ~= cast(ubyte)(v ? 1 : 0);
    else static if (isIntegral!T)
    {
        ulong x = cast(ulong) v;
        ubyte[T.sizeof] b;
        foreach (i; 0 .. T.sizeof)
            b[i] = cast(ubyte)(x >> (8 * i));
        w ~= b[];
    }
    else static if (is(T : const(char)[]))
    {
        const ulong n = v.length;
        encode(w, n);
        w ~= cast(const(ubyte)[]) v;
    }
    else static if (is(T : const(E)[], E))
    {
        const ulong n = v.length;
        encode(w, n);
        foreach (ref e; v)
            encode(w, e);
    }
    else static if (is(T == struct))
    {
        foreach (ref f; v.tupleof)
            encode(w, f);
    }
    else
        static assert(false, "no encoding for " ~ T.stringof);
}

// The fewest bytes `T` encodes in: a length for a string or an array.
private template leastBytes(T)
{
    import std.traits : isIntegral, OriginalType;

    static if (is(T == enum))
        enum size_t leastBytes = leastBytes!(OriginalType!T);
    else static if (is(T == bool))
        enum size_t leastBytes = 1;
    else static if (isIntegral!T)
        enum size_t leastBytes = T.sizeof;
    else static if (is(T : const(E)[], E))
        enum size_t leastBytes = ulong.sizeof;
    else static if (is(T == struct))
    {
        enum size_t leastBytes = () {
            size_t n;
            static foreach (F; typeof(T.tupleof))
                n += leastBytes!F;
            return n;
        }();
        static assert(leastBytes > 0, T.stringof ~ " encodes in no bytes");
    }
}

// `bytes` as the text they hold: a slice of them, which nothing writes.
private string asText(immutable(ubyte)[] bytes) @trusted pure nothrow @nogc => cast(string) bytes;

// Reads `v` from the front of `r`; false when `r` ends first.
private bool decode(T)(ref immutable(ubyte)[] r, out T v) @safe
{
    import std.traits : EnumMembers, isIntegral, OriginalType;

    static if (is(T == enum))
    {
        OriginalType!T raw;
        if (!decode(r, raw))
            return false;
        // Only a member: a `final switch` meets nothing else.
        static foreach (m; EnumMembers!T)
            if (raw == m)
            {
                v = m;
                return true;
            }
        return false;
    }
    else static if (is(T == bool))
    {
        if (!r.length || r[0] > 1)
            return false;
        v = r[0] == 1;
        r = r[1 .. $];
        return true;
    }
    else static if (isIntegral!T)
    {
        if (r.length < T.sizeof)
            return false;
        ulong x;
        foreach (i; 0 .. T.sizeof)
            x |= cast(ulong) r[i] << (8 * i);
        v = cast(T) x;
        r = r[T.sizeof .. $];
        return true;
    }
    else static if (is(T == string))
    {
        ulong n;
        if (!decode(r, n) || n > r.length)
            return false;
        v = asText(r[0 .. cast(size_t) n]);
        r = r[cast(size_t) n .. $];
        return true;
    }
    else static if (is(T : E[], E))
    {
        ulong n;
        // Each element takes at least its smallest encoding: a length the rest
        // cannot hold is damage, refused before anything is allocated.
        if (!decode(r, n) || n > r.length / leastBytes!E)
            return false;
        v = new E[cast(size_t) n];
        foreach (ref e; v)
            if (!decode(r, e))
                return false;
        return true;
    }
    else static if (is(T == struct))
    {
        foreach (ref f; v.tupleof)
            if (!decode(r, f))
                return false;
        return true;
    }
    else
        static assert(false, "no decoding for " ~ T.stringof);
}

/// A stored plan's bytes read back as they were written; a truncated or
/// damaged one is refused.
@("plan_reuse.codec")
@safe unittest
{
    import std.array : appender;

    StoredPlan s;
    s.format = planCacheFormat;
    s.request = "req";
    s.madeAtNs = -5;
    s.reads = [StoredEntry("/r/a.d", true, "00", ReadKind.listing, "*.d", true, 1, 2, 3, 4, -6)];
    StoredAction a;
    a.id = "compile:x";
    a.process.argv = ["ldc2", "-c"];
    a.process.envDelta = [EnvEntry("A", "1", true)];
    a.outputs = [DeclaredOutput("x.o", false)];
    s.actions = [a];
    s.testTools = [Pair("k", ["a", "b"])];
    auto w = appender!(ubyte[]);
    encode(w, s);
    immutable(ubyte)[] bytes = w[].idup;
    StoredPlan back;
    auto r = bytes;
    assert(decode(r, back) && !r.length && back == s);
    // Its text is read in place.
    assert(() @trusted {
        const at = cast(const(ubyte)*) back.request.ptr;
        return at >= bytes.ptr && at < bytes.ptr + bytes.length;
    }());
    // An enum holds a member or nothing; a length its bytes cannot hold is
    // refused before it is allocated.
    {
        auto bad = appender!(ubyte[]);
        const int noKind = 99;
        encode(bad, noKind);
        immutable(ubyte)[] b = bad[].idup;
        ReadKind k;
        assert(!decode(b, k));
        auto huge = appender!(ubyte[]);
        const ulong many = 1000;
        encode(huge, many);
        huge ~= cast(const(ubyte)[]) "short";
        immutable(ubyte)[] h = huge[].idup;
        StoredAction[] actions;
        assert(!decode(h, actions));
    }
    foreach (cut; [0, 1, bytes.length / 2, bytes.length - 1])
    {
        auto partial = bytes[0 .. cut];
        StoredPlan none;
        assert(!decode(partial, none), "a truncated plan");
    }
}

private string hex(const ubyte[32] d) @safe pure
{
    import std.digest : toHexString, LetterCase;

    return toHexString!(LetterCase.lower)(d).idup;
}

private bool unhex(string s, out ubyte[32] d) @safe pure
{
    if (s.length != 64)
        return false;
    foreach (i; 0 .. 32)
    {
        try
            d[i] = s[2 * i .. 2 * i + 2].to!ubyte(16);
        catch (Exception)
            return false;
    }
    return true;
}

private TaskId idOf(string text_) @safe pure
{
    import std.array : split;
    import sparkles.build_primitives.task.model : taskId;

    const id = taskId(text_.split(":"));
    return id.hasValue ? id.value : TaskId.init;
}

private Pair[] pairs(const string[][string] aa) @safe pure
{
    import std.algorithm.sorting : sort;

    Pair[] r;
    foreach (k; aa.keys.sort.release)
        r ~= Pair(k, aa[k].dup);
    return r;
}

private Pair[] pairs(const string[string] aa) @safe pure
{
    import std.algorithm.sorting : sort;

    Pair[] r;
    foreach (k; aa.keys.sort.release)
        r ~= Pair(k, [aa[k]]);
    return r;
}

private StoredAction stored(const ref Action a) @safe
{
    import std.sumtype : match;

    StoredAction s;
    s.kind = a.kind;
    s.id = a.id.text;
    s.variant = a.variant;
    a.action.match!(
        (ref const ProcessAction p) {
            s.actionKind = 0;
            s.process = StoredProcess(p.argv.dup, p.envDelta.dup, p.cwd, p.stdin, p.timeout.total!"hnsecs",
                p.sandbox, p.completeEnvironment);
        },
        (ref const InProcessAction p) {
            s.actionKind = 1;
            s.handler = p.handler;
            s.arguments = p.arguments.dup;
        },
        (ref const InertAction p) {
            s.actionKind = 2;
            s.note = p.note;
        });
    s.outputs = a.outputs.dup;
    s.weight = a.weight;
    s.provisional = a.provisional;
    s.searchInputs = a.searchInputs.dup;
    s.exclusiveKeys = a.exclusiveKeys.dup;
    s.toolchain = a.toolchain;
    return s;
}

// The action `s` stores, or one with an empty id when it does not restore.
private Action restored(const ref StoredAction s) @safe
{
    import core.time : hnsecs;

    static TaskAction actionOf(const ref StoredAction s, out bool ok) @safe
    {
        ok = true;
        if (s.actionKind == 0)
        {
            ProcessAction p;
            p.argv = s.process.argv.dup;
            p.envDelta = s.process.envDelta.dup;
            p.cwd = s.process.cwd;
            p.stdin = s.process.stdin;
            p.timeout = s.process.timeoutHnsecs.hnsecs;
            p.sandbox = s.process.sandbox;
            p.completeEnvironment = s.process.completeEnvironment;
            return TaskAction(p);
        }
        if (s.actionKind == 1)
            return TaskAction(InProcessAction(s.handler, s.arguments.dup));
        ok = s.actionKind == 2;
        return TaskAction(InertAction(s.note));
    }
    bool ok;
    auto act = actionOf(s, ok);
    const id = idOf(s.id);
    if (!ok || id.empty)
        return Action.init;
    return Action(s.kind, id, s.variant, act, s.outputs.dup, s.weight, s.provisional, s.searchInputs.dup,
        s.exclusiveKeys.dup, s.toolchain);
}

/**
The bytes a plan is kept as, for `request`, made by `clock`: a magic line
naming the format, the BLAKE3 digest of the rest, and its stored form. `identities`
gives a file entry's identity when the file still holds the digest planning
recorded, taken on the handle that read it (null: no identities); an
identity is kept only on the clock's device. `walks` gives the
directories a listing entry rests on when listing it again finds the digest
planning recorded (null: none); they are kept only when every directory listed
lies on the clock's device.
*/
immutable(ubyte)[] planBytes(const ref ReusablePlan p, string request, PlanClock clock,
    scope bool delegate(string path, const ubyte[32] digest, out Stat identity) @safe identities,
    scope bool delegate(string path, string names, const ubyte[32] digest, out WalkedDirectory[] walked) @safe walks
        = null, string* contents = null, immutable(ubyte)[]* reads = null, immutable(ubyte)[]* parts = null) @safe
{
    import std.array : appender;

    StoredPlan s = storedContents(p);
    s.format = planCacheFormat;
    s.request = request;
    s.clocked = clock.known;
    s.madeAtNs = clock.nowNs;
    s.clockDevice = clock.device;
    foreach (ref e; p.reads.entries)
    {
        StoredEntry t = StoredEntry(e.path, e.found, hex(e.digest), e.kind, e.names);
        if (e.kind == ReadKind.summary)
            t.content = hex(e.content);
        Stat st;
        // A summary's identity vouches for the bytes it was taken from.
        const bytes = e.kind == ReadKind.summary ? e.content : e.digest;
        if ((e.kind == ReadKind.file || e.kind == ReadKind.summary) && e.found && clock.known && identities !is null
                && identities(e.path, bytes, st) && st.device == clock.device && !st.ctimeSettable)
        {
            t.identified = true;
            t.device = st.device;
            t.inode = st.inode;
            t.size = st.size;
            t.mtime = st.mtimeNs;
            t.ctime = st.ctimeNs;
        }
        WalkedDirectory[] walked;
        if (e.kind == ReadKind.listing && e.found && clock.known && walks !is null
                && walks(e.path, e.names, e.digest, walked) && keepsWalk(walked, clock.device))
            foreach (ref w; walked)
                t.directories ~= StoredDirectory(w.path, w.ancestor, w.stat.device, w.stat.inode, w.stat.size,
                    w.stat.mtimeNs, w.stat.ctimeNs);
        s.reads ~= t;
    }
    s.contents = p.contents.length ? p.contents : contentsDigest(s);
    if (contents !is null)
        *contents = s.contents;
    // BGP5: the reads apart, so a plan kept again on the bytes it rests on
    // writes them alone.
    if (reads !is null)
    {
        import std.random : unpredictableSeed;
        import core.time : MonoTime;
        import sparkles.base.hash.blake3 : blake3;

        s.nonce = hex(blake3(text(unpredictableSeed, " ", MonoTime.currTime.ticks)));
        *reads = framed(readsPart(s));
        if (parts !is null)
            *parts = framed(StoredParts(planCacheFormat, s.nonce, partsCopy(p.parts)));
        s.reads = null;
        s.clocked = false;
        s.madeAtNs = 0;
        s.clockDevice = 0;
    }
    return framed(s);
}

// `s`'s reads, clock and what names its plan, the rest empty.
private StoredPlan readsPart(ref StoredPlan s) @safe
{
    StoredPlan r;
    r.format = s.format;
    r.request = s.request;
    r.clocked = s.clocked;
    r.madeAtNs = s.madeAtNs;
    r.clockDevice = s.clockDevice;
    r.reads = s.reads;
    r.contents = s.contents;
    r.nonce = s.nonce;
    return r;
}

// A deep copy of `p`.
private PlanParts partsCopy(const ref PlanParts p) @safe
{
    import sparkles.build_graph.cutoff : PlanClosure, PlanRoot;

    auto c = PlanParts(p.usable, p.versions.dup, p.debugVersions.dup, p.files.dup);
    foreach (ref x; p.closures)
        c.closures ~= PlanClosure(x.importPaths.dup, x.files.dup, x.parents.dup, x.everything);
    foreach (ref x; p.roots)
        c.roots ~= PlanRoot(x.root, x.names.dup, x.files.dup);
    return c;
}

// `s`'s stored bytes: the magic, the BLAKE3 digest of the rest, the rest.
private immutable(ubyte)[] framed(T)(const T s) @safe
{
    import std.array : appender;
    import sparkles.base.hash.blake3 : blake3;

    auto payload = appender!(ubyte[]);
    encode(payload, s);
    const ubyte[32] digest = blake3(payload[]);
    return (cast(const(ubyte)[]) planMagic ~ digest[] ~ payload[]).idup;
}

// What `source` frames, or false when it does not parse.
private bool unframed(T)(immutable(ubyte)[] source, out T s) @safe
{
    import sparkles.base.hash.blake3 : blake3;

    enum head = planMagic.length + 32;
    if (source.length < head || source[0 .. planMagic.length] != cast(const(ubyte)[]) planMagic
            || blake3(source[head .. $]) != source[planMagic.length .. head])
        return false;
    auto rest = source[head .. $];
    return decode(rest, s) && !rest.length;
}

// Whether the directories `walked` can vouch for a listing: each it listed
// on the clock's `device`, its change time one no call can set, and each
// with the times its identity needs.
private bool keepsWalk(const WalkedDirectory[] walked, ulong device) @safe pure nothrow @nogc
{
    bool listed;
    foreach (ref w; walked)
    {
        if (w.ancestor)
        {
            if (!w.stat.hasIdentity)
                return false;
            continue;
        }
        listed = true;
        if (w.stat.device != device || w.stat.ctimeSettable || !w.stat.hasIdentity || !w.stat.hasMtime
                || !w.stat.hasCtime)
            return false;
    }
    return listed;
}

// Whether the directory `d` a listing rests on still has the identity kept,
// found now as `st`: the same directory for one above the listed directory;
// for a listed one, its whole identity, on the clock's device, neither time
// within BGK5's margin of the clock when planning began.
private bool directoryHolds(const ref StoredDirectory d, const ref Stat st, ulong clockDevice, long madeAtNs)
    @safe pure nothrow @nogc
{
    if (!st.hasIdentity || st.device != d.device || st.inode != d.inode)
        return false;
    if (d.ancestor)
        return true;
    const settled = madeAtNs > long.min + racyNs ? madeAtNs - racyNs : long.min;
    return st.hasMtime && st.hasCtime && !st.ctimeSettable && st.device == clockDevice && st.size == d.size
        && st.mtimeNs == d.mtime && st.ctimeNs == d.ctime && st.mtimeNs < settled && st.ctimeNs < settled;
}

/**
Which of the listing entries of `reads` hold by the identities of the
directories each rests on, found through `tree` (BGP2): every one of them
reached through no link with the identity kept. A directory changes its
identity when an entry is added to it, removed, renamed or replaced, and
the listing rests on every directory it listed, so a listing whose
directories all hold names the same files. Only directories on the clock's
device vouch, and only when neither of their times is within two seconds of
the clock when planning began: a change made after that moves them on a file
system whose timestamps are at least that fine.
*/
private bool[] listingsHolding(const StoredEntry[] reads, ResolveTree tree, bool clocked, ulong clockDevice,
    long madeAtNs) @safe
{
    import std.algorithm.sorting : sort;
    import std.algorithm.iteration : uniq;
    import std.array : array;

    auto holding = new bool[reads.length];
    if (!clocked)
        return holding;
    string[] paths;
    foreach (ref e; reads)
        if (e.kind == ReadKind.listing)
            foreach (ref d; e.directories)
                paths ~= d.path;
    if (!paths.length)
        return holding;
    paths = paths.sort.uniq.array;
    auto stats = new Stat[paths.length];
    auto found = new bool[paths.length];
    tree.identifyDirectories(paths, stats, found);
    size_t indexOf(string path)
    {
        import std.range : assumeSorted;

        return assumeSorted(paths).lowerBound(path).length;
    }
    foreach (i, ref e; reads)
    {
        if (e.kind != ReadKind.listing || !e.directories.length)
            continue;
        bool all = true;
        foreach (ref d; e.directories)
        {
            const k = indexOf(d.path);
            if (!found[k] || !directoryHolds(d, stats[k], clockDevice, madeAtNs))
            {
                all = false;
                break;
            }
        }
        holding[i] = all;
    }
    return holding;
}

/// What checking a kept plan found.
struct Checked
{
    bool reused;        /// every entry held
    string why;         /// why not, when not
    ReusablePlan plan;  /// the plan, when reused
    size_t rehashed;    /// files read because their identity did not settle it
    /// listings held by their directories' identities, not listed again
    size_t listingsHeld;
    /// summary entries whose files' bytes changed and whose extracts held
    /// (BGP5): the plan is kept again with the bytes it now rests on
    size_t resummarized;
    /// those of them whose extracts changed and leave the plan as it was (BGP6)
    size_t cutOff;
    /// Its reads, kept again (`planBytes`'s `reads`), when `resummarized`.
    immutable(ubyte)[] rekept;
    /// The kept plan's digest, as hex, when reused: what names its actions (BGS12).
    string digest;
    /// Where the check's time went, when reused, for the trace.
    string detail;
}

// Joins `th`, returning what it threw, or what joining it threw.
private Throwable joinQuietly(Thread th) @trusted nothrow
{
    try
        return th.join(false);
    catch (Throwable e)
        return e;
}

// A summary entry whose file's bytes changed (BGP5): its index, the bytes,
// and their digest.
private struct Rescan
{
    size_t index;
    string bytes;
    ubyte[32] digest;
}

// Why one of the kept entries `reads[part]` (files, probes, listings, links)
// no longer holds through `tree`, or a lookup it made is refused (BGF3); null
// when every one holds. `rehashed` counts the files read because their
// identity did not settle them.
private string checkOnDisk(const StoredEntry[] reads, const size_t[] part, ResolveTree tree, bool clocked,
    ulong clockDevice, long madeAtNs, ref size_t rehashed, ref Rescan[] rescans) @safe
{
    import std.algorithm.iteration : splitter;
    import std.array : array;
    import sparkles.base.hash.blake3 : blake3;

    // The files' entries found in one pass, each directory on the way opened
    // once; one reached through a link, or not regular, is found as
    // planning found it, below.
    string[] files;
    size_t[] fileAt;
    foreach (i; part)
        if ((reads[i].kind == ReadKind.file || reads[i].kind == ReadKind.summary) && reads[i].found)
        {
            fileAt ~= files.length;
            files ~= reads[i].path;
        }
        else
            fileAt ~= size_t.max;
    auto fileStats = new Stat[files.length];
    auto fileFound = new bool[files.length];
    tree.identifyEntries(files, fileStats, fileFound);
    // The identity of the file at `k` in `part`: the pass's, else through the tree.
    bool identity(size_t k, string path, out Stat st)
    {
        const f = fileAt[k];
        if (f != size_t.max && fileFound[f] && fileStats[f].kind == EntryKind.regular)
        {
            st = fileStats[f];
            return true;
        }
        return tree.identify(path, st);
    }

    foreach (k, i; part)
    {
        const e = reads[i];
        ubyte[32] want;
        if (!unhex(e.digest, want))
            return "a kept entry's digest does not parse: " ~ e.path;
        final switch (e.kind)
        {
        case ReadKind.file:
            if (!e.found)
            {
                if (tree.exists(e.path))
                    return e.path ~ " appeared";
                break;
            }
            Stat st;
            if (e.path.startsWith("/nix/store/") && identity(k, e.path, st))
                break; // a store path's contents are its name's
            if (e.identified && clocked && identity(k, e.path, st) && st.device == clockDevice
                && !st.ctimeSettable && st.device == e.device && st.inode == e.inode && st.size == e.size
                && st.mtimeNs == e.mtime && st.ctimeNs == e.ctime && st.mtimeNs < madeAtNs - racyNs
                && st.ctimeNs < madeAtNs - racyNs)
                break;
            string bytes;
            ++rehashed;
            if (!tree.readText(e.path, bytes) || blake3(cast(const(ubyte)[]) bytes) != want)
                return e.path ~ " changed";
            break;
        case ReadKind.probe:
            const now = e.names == "directory" ? tree.isDirectory(e.path) : tree.exists(e.path);
            if (now != e.found)
                return e.path ~ (e.found ? " is gone" : " appeared");
            break;
        case ReadKind.listing:
            const patterns = e.names.splitter(' ').array;
            const listed = tree.recorded(() { cast(void) tree.files(e.path, patterns); });
            bool same;
            foreach (ref r; listed.entries)
                if (r.kind == ReadKind.listing && r.path == e.path && r.names == e.names)
                    same = r.found == e.found && r.digest == want;
            if (!same)
                return "the listing of " ~ e.path ~ " (" ~ e.names ~ ") changed";
            break;
        case ReadKind.link:
            string target;
            if (!tree.linkTarget(e.path, target) || target != e.names)
                return "the link " ~ e.path ~ " changed";
            break;
        case ReadKind.summary:
            // BGP5: held by its identity, or by its bytes; bytes that changed
            // are summarized again by the caller, on its own thread.
            ubyte[32] content;
            if (!unhex(e.content, content))
                return "a kept entry's digest does not parse: " ~ e.path;
            Stat st;
            if (e.path.startsWith("/nix/store/") && identity(k, e.path, st))
                break;
            if (e.identified && clocked && identity(k, e.path, st) && st.device == clockDevice
                && !st.ctimeSettable && st.device == e.device && st.inode == e.inode && st.size == e.size
                && st.mtimeNs == e.mtime && st.ctimeNs == e.ctime && st.mtimeNs < madeAtNs - racyNs
                && st.ctimeNs < madeAtNs - racyNs)
                break;
            string bytes;
            ++rehashed;
            if (!tree.readText(e.path, bytes))
                return e.path ~ " is gone";
            const now = blake3(cast(const(ubyte)[]) bytes);
            if (now != content)
                rescans ~= Rescan(i, bytes, now);
            break;
        case ReadKind.query:
        case ReadKind.environment:
            break; // the caller's
        }
    }
    // A lookup refused, as planning would refuse it (BGF3).
    foreach (ref f; tree.faults)
        return "a lookup is refused: " ~ f.path ~ (f.target.length ? " -> " ~ f.target : "") ~ " (" ~ f.reason ~ ")";
    return null;
}

/**
Checks the plan kept as `source` for `request` against the file system,
through the tree `treeOver` makes over the plan's roots (a fresh one), with
`environment` reading a variable. `queryHolds` says whether a `pkg-config`
query (its arguments, and whether and what it answered) still answers the
same (see the module).
*/
Checked reusePlan(immutable(ubyte)[] source, string request,
    scope ResolveTree delegate(const(string)[] roots) @safe treeOver,
    scope bool delegate(string name, out string value) @safe environment,
    scope bool delegate(string arguments, bool succeeded, const ubyte[32] answer) @safe queryHolds,
    scope bool delegate(const ref ReadEntry e, const(char)[] content) @safe summaryHolds = null,
    immutable(ubyte)[] readsSource = null,
    scope immutable(ubyte)[] delegate() @safe partsSource = null,
    scope bool delegate(const ref PlanParts parts, const ref ReadEntry e, const(char)[] content,
        out ubyte[32] digest) @safe leavesPlan = null) @safe
{
    import sparkles.base.hash.blake3 : blake3;

    import core.time : MonoTime;

    // Where the check's time goes, for the trace.
    auto mark = MonoTime.currTime;
    string spent;
    void lap(string what)
    {
        const now = MonoTime.currTime;
        spent ~= text(spent.length ? ", " : "", what, " ", (now - mark).total!"usecs" / 1000.0, " ms");
        mark = now;
    }
    Checked c;
    StoredPlan s;
    if (!unframed(source, s))
        return Checked(why: "the kept plan does not parse");
    lap("decoded");
    if (s.format != planCacheFormat)
        return Checked(why: text("the kept plan is in format ", s.format));
    if (s.request != request)
        return Checked(why: "the kept plan is another request's");
    // BGP5: its reads, kept apart, for this plan.
    if (readsSource is null && s.nonce.length)
        return Checked(why: "the kept plan's reads are kept apart, and not given");
    if (readsSource !is null)
    {
        StoredPlan r;
        if (!unframed(readsSource, r) || r.format != planCacheFormat || r.request != request
            || r.contents != s.contents || r.nonce != s.nonce || s.reads.length)
            return Checked(why: "the kept plan's reads are another plan's, or do not parse");
        s.reads = r.reads;
        s.clocked = r.clocked;
        s.madeAtNs = r.madeAtNs;
        s.clockDevice = r.clockDevice;
        lap("reads decoded");
    }
    // The listings their directories' identities vouch for, unlisted.
    const holding = listingsHolding(s.reads, treeOver(s.roots), s.clocked, s.clockDevice, s.madeAtNs);
    lap("directories");
    // The file system's entries are checked on threads of their own, each
    // through a tree of its own over the plan's roots; the queries and
    // variables, through the caller's delegates, here.
    size_t[] onDisk;
    foreach (i, ref e; s.reads)
    {
        if (e.kind == ReadKind.query)
        {
            ubyte[32] want;
            if (!unhex(e.digest, want))
                return Checked(why: "a kept entry's digest does not parse: " ~ e.path);
            if (!queryHolds(e.names, e.found, want))
                return Checked(why: "a pkg-config query answers otherwise: " ~ e.names);
        }
        else if (e.kind == ReadKind.environment)
        {
            import sparkles.base.hash.blake3 : blake3;

            ubyte[32] want;
            if (!unhex(e.digest, want))
                return Checked(why: "a kept entry's digest does not parse: " ~ e.path);
            // A host's variable, from its toolchain table entry: the request
            // holds the table's digest.
            if (e.names == EnvironmentSource.table)
                continue;
            string value;
            const set = environment(e.path, value);
            if (set != e.found || set && blake3(cast(const(ubyte)[]) value) != want)
                return Checked(why: "the environment variable " ~ e.path ~ " changed");
        }
        else if (holding[i])
            ++c.listingsHeld;
        else
            onDisk ~= i;
    }
    enum perThread = 256;
    const want = onDisk.length / perThread;
    const threads = want < 1 ? 1 : want > 8 ? 8 : want;
    auto trees = new ResolveTree[threads];
    foreach (ref t; trees)
        t = treeOver(s.roots);
    auto whys = new string[threads];
    auto rehashed = new size_t[threads];
    auto rescans = new Rescan[][threads];
    (() @trusted {
        static Thread worker(const StoredEntry[] reads, const size_t[] part, ResolveTree tree, bool clocked,
            ulong clockDevice, long madeAtNs, string* why, size_t* rehashed, Rescan[]* rescans)
        {
            return new Thread({
                *why = checkOnDisk(reads, part, tree, clocked, clockDevice, madeAtNs, *rehashed, *rescans);
            });
        }
        // In order of their paths, a share of neighbours each, so a thread
        // opens each directory on the way to its files once.
        import std.algorithm.sorting : sort;

        onDisk.sort!((a, b) => s.reads[a].path < s.reads[b].path);
        auto parts = new size_t[][threads];
        foreach (k, i; onDisk)
            parts[k * threads / onDisk.length] ~= i;
        // Every thread started is joined, however this ends: they write to
        // this frame. A share no thread could start is checked here; one
        // that threw says nothing held.
        Thread[] running;
        scope (exit)
            foreach (th; running)
                cast(void) joinQuietly(th);
        foreach (t; 0 .. threads)
        {
            // One share is checked here: a thread of its own would only be waited for.
            if (threads == 1)
            {
                whys[t] = checkOnDisk(s.reads, parts[t], trees[t], s.clocked, s.clockDevice, s.madeAtNs,
                    rehashed[t], rescans[t]);
                continue;
            }
            try
                running ~= worker(s.reads, parts[t], trees[t], s.clocked, s.clockDevice, s.madeAtNs, &whys[t],
                    &rehashed[t], &rescans[t]).start();
            catch (Exception)
                whys[t] = checkOnDisk(s.reads, parts[t], trees[t], s.clocked, s.clockDevice, s.madeAtNs,
                    rehashed[t], rescans[t]);
        }
        foreach (k, th; running)
        {
            if (joinQuietly(th) !is null)
                whys[0] = whys[0].length ? whys[0] : "a thread checking the plan's reads failed";
        }
        running = null;
    })();
    lap(text("entries (", threads, " threads)"));
    foreach (n; rehashed)
        c.rehashed += n;
    foreach (w; whys)
        if (w.length)
            return Checked(why: w);
    // BGP5: a file whose bytes changed holds while what planning took from
    // it is what it took before, summarized here, on one thread.
    ubyte[32][size_t] contentNow;
    // BGP6: or while what changed of it leaves the plan as it was.
    ubyte[32][size_t] digestNow;
    StoredParts parts;
    bool partsAsked, partsHere;
    bool cutOff(const ref ReadEntry entry, string bytes, size_t index)
    {
        if (partsSource is null || leavesPlan is null)
            return false;
        if (!partsAsked)
        {
            partsAsked = true;
            partsHere = unframed(partsSource(), parts) && parts.format == planCacheFormat && s.nonce.length
                && parts.nonce == s.nonce;
            lap("parts");
        }
        ubyte[32] now;
        if (!partsHere || !leavesPlan(parts.parts, entry, bytes, now))
            return false;
        digestNow[index] = now;
        return true;
    }
    foreach (ref part; rescans)
        foreach (ref r; part)
        {
            const e = &s.reads[r.index];
            ReadEntry entry = ReadEntry(e.path, e.found);
            cast(void) unhex(e.digest, entry.digest);
            entry.kind = e.kind;
            entry.names = e.names;
            cast(void) unhex(e.content, entry.content);
            if (summaryHolds is null || !summaryHolds(entry, r.bytes) && !cutOff(entry, r.bytes, r.index))
                return Checked(why: text("what planning takes from ", e.path, " changed (", e.names.length > 6
                    ? e.names[0 .. 6] ~ "…" : e.names, ")"));
            contentNow[r.index] = r.digest;
            ++c.resummarized;
        }
    lap("summaries");
    // Kept again on the bytes it now rests on, each such file read again
    // next time (its identity is not taken here): the reads alone.
    if (contentNow.length)
    {
        foreach (i, d; contentNow)
        {
            s.reads[i].content = hex(d);
            s.reads[i].identified = false;
        }
        foreach (i, d; digestNow)
            s.reads[i].digest = hex(d);
        c.rekept = framed(readsPart(s));
    }
    // Every entry held: the plan.
    ReusablePlan p;
    foreach (i, ref e; s.reads)
    {
        ReadEntry r = ReadEntry(e.path, e.found);
        cast(void) unhex(e.digest, r.digest); // `digestNow`'s where it changed
        r.kind = e.kind;
        r.names = e.names;
        if (auto now = i in contentNow)
            r.content = *now;
        else if (e.kind == ReadKind.summary)
            cast(void) unhex(e.content, r.content);
        p.reads.entries ~= r; // kept in the order the set had them
    }
    foreach (ref a; s.actions)
    {
        auto restoredAction = restored(a);
        if (restoredAction.id.empty)
            return Checked(why: "a kept action does not restore: " ~ a.id);
        p.graph.actions ~= restoredAction;
    }
    foreach (ref e; s.edges)
        p.graph.edges ~= TaskEdge(idOf(e.prerequisite), idOf(e.dependent), e.condition, e.reason);
    p.text = s.text;
    p.requests = s.requests;
    p.targets = s.targets;
    p.packageDirectories = s.packageDirectories;
    p.roots = s.roots;
    foreach (ref t; s.testTools)
        p.testTools[t.key] = t.values;
    foreach (ref t; s.singleFileLinks)
        if (t.values.length)
            p.singleFileLinks[t.key] = t.values[0];
    foreach (ref t; s.singleFileErrors)
        if (t.values.length)
            p.singleFileErrors[t.key] = t.values[0];
    p.artifacts = s.artifacts;
    p.contents = s.contents;
    lap("restored");
    // The plan's contents name its actions (BGS12): another set of reads
    // under the same contents is the same plan.
    if (!p.contents.length)
        return Checked(why: "the kept plan names no digest of its contents");
    return Checked(reused: true, plan: p, rehashed: c.rehashed, listingsHeld: c.listingsHeld,
        resummarized: c.resummarized, cutOff: digestNow.length, digest: p.contents, detail: spent, rekept: c.rekept);
}

/**
What names `p`'s actions (BGS12): the digest of all of it but its reads,
whatever name it carries. Equal for two plans exactly when they plan alike.
*/
string contentsOf(const ref ReusablePlan p) @safe => contentsDigest(storedContents(p));

// `p`'s stored form, but its reads.
private StoredPlan storedContents(const ref ReusablePlan p) @safe
{
    StoredPlan s;
    foreach (ref a; p.graph.actions)
        s.actions ~= stored(a);
    foreach (ref e; p.graph.edges)
        s.edges ~= StoredEdge(e.prerequisite.text, e.dependent.text, e.condition, e.reason);
    s.text = p.text;
    s.requests = p.requests;
    s.targets = p.targets;
    s.packageDirectories = p.packageDirectories.dup;
    s.roots = p.roots.dup;
    s.testTools = pairs(p.testTools);
    s.singleFileLinks = pairs(p.singleFileLinks);
    s.singleFileErrors = pairs(p.singleFileErrors);
    s.artifacts = p.artifacts.dup;
    return s;
}

/**
How the plan `kept` took back differs from `fresh`, made anew (BGP6); null
when it does not: its actions, edges and text, then what it says it read. It
may say more than the fresh one, which costs at most a plan made again: a
listing an import it lost had planning make, or a question the layout lint
no longer asks.
*/
string planDifference(const ref ReusablePlan kept, const ref ReusablePlan fresh) @safe
{
    import std.algorithm.sorting : sort;

    if (kept.text != fresh.text)
        return "the rendered plans differ";
    if (contentsOf(kept) != contentsOf(fresh))
        return "the plans' actions, edges or artifacts differ";
    static string[] lines(const ref ReadSet reads)
    {
        string[] all;
        foreach (ref e; reads.entries)
        {
            // A layout entry but its questions.
            string names = e.names;
            if (e.kind == ReadKind.summary)
                foreach (i, ch; e.names)
                    if (ch == '\t')
                    {
                        names = e.names[0 .. i];
                        break;
                    }
            all ~= text(e.kind, " ", e.path, " ", names, " ", e.found, " ", hex(e.digest), " ", hex(e.content));
        }
        return all.sort.release;
    }
    const a = lines(kept.reads), b = lines(fresh.reads);
    size_t i;
    foreach (line; b)
    {
        while (i < a.length && a[i] < line)
            ++i;
        if (i == a.length || a[i] != line)
            return text("the kept plan does not rest on ", line);
    }
    return null;
}

/// Whether two plans say they read the same, bytes included.
bool sameReads(const ref ReusablePlan a, const ref ReusablePlan b) @safe
{
    if (a.reads.entries.length != b.reads.entries.length)
        return false;
    foreach (i, ref x; a.reads.entries)
        if (x != b.reads.entries[i])
            return false;
    return true;
}

/// A kept plan that differs from a fresh one in its text, an action or a read
/// is told apart; one that differs in nothing is not.
@("plan_reuse.planDifference")
@safe unittest
{
    import sparkles.build_primitives.resolve.tree : memoryTree;
    import sparkles.build_primitives.task.model : taskId;

    static ReusablePlan made(string argument, string source)
    {
        auto tree = memoryTree(["/r/a.d": source]);
        string a;
        cast(void) tree.readText("/r/a.d", a);
        ReusablePlan p;
        p.reads = tree.reads;
        p.graph.actions ~= Action(ActionKind.compile, taskId("compile", "a", "library", "ldc", "k").value, 0,
            TaskAction(ProcessAction(argv: ["ldc2", argument])), [DeclaredOutput("a.o")], 2);
        p.text = "plan";
        return p;
    }
    auto a = made("-c", "1"), same = made("-c", "1"), act = made("-w", "1"), read = made("-c", "2");
    same.contents = "its own name";
    assert(planDifference(a, same) is null);
    assert(planDifference(a, act) == "the plans' actions, edges or artifacts differ");
    assert(planDifference(a, read).length);
    assert(sameReads(a, same) && !sameReads(a, read));
    auto more = made("-c", "1");
    more.reads.entries ~= ReadEntry("/r/z", true);
    assert(planDifference(more, a) is null, "a read more costs a plan made again");
    assert(planDifference(a, more).length, "a read fewer may miss a change");
    same.text = "other";
    assert(planDifference(a, same) == "the rendered plans differ");
}

// The digest of all `s` holds but its reads, its clock and its request, as
// hex: its contents.
private string contentsDigest(const StoredPlan s) @safe
{
    import std.array : appender;
    import sparkles.base.hash.blake3 : blake3;

    auto w = appender!(ubyte[]);
    encode(w, s.actions);
    encode(w, s.edges);
    encode(w, s.text);
    encode(w, s.artifacts);
    encode(w, s.requests);
    encode(w, s.targets);
    encode(w, s.packageDirectories);
    encode(w, s.roots);
    encode(w, s.testTools);
    encode(w, s.singleFileLinks);
    encode(w, s.singleFileErrors);
    return hex(blake3(w[]));
}


/**
The request a plan answers, as a digest: every value planning reads that is
not in its read set. A field added to `T` (the tools) is covered without a
change here, as each is written in order, an associative array's entries
sorted.
*/
string planRequest(T)(const ref T tools, scope const(string)[] parts) @safe
{
    import sparkles.base.hash.blake3 : blake3;

    string s = text("plan-cache ", planCacheFormat, "\n");
    foreach (part; parts)
        s ~= part ~ "\n";
    s ~= fieldsText(tools);
    return hex(blake3(cast(const(ubyte)[]) s));
}

// The fields of `value`, one per line, an associative array's by sorted key.
private string fieldsText(T)(const ref T value) @safe
{
    import std.algorithm.sorting : sort;
    import std.traits : isAssociativeArray;

    string s;
    static foreach (i, field; T.tupleof)
    {{
        alias F = typeof(field);
        s ~= __traits(identifier, T.tupleof[i]) ~ " ";
        static if (isAssociativeArray!F)
        {
            foreach (k; value.tupleof[i].keys.sort.release)
                s ~= text("[", k, "]=", value.tupleof[i][k], " ");
        }
        else
            s ~= text(value.tupleof[i]);
        s ~= "\n";
    }}
    return s;
}

///
@("plan_reuse.roundTripAndChecks")
@safe unittest
{
    import core.time : seconds;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_primitives.resolve.tree : memoryTree;
    import sparkles.build_primitives.task.model : taskId;

    // A plan of two actions, an edge and one read of each kind but a link.
    auto tree = memoryTree(["/r/a.d": "module a;", "/r/lib/b.d": "module b;"]);
    string a;
    cast(void) tree.readText("/r/a.d", a);
    cast(void) tree.exists("/r/none.d");
    cast(void) tree.isDirectory("/r/lib");
    cast(void) tree.files("/r/lib", ["*.d"]);
    tree.noteEnvironment("V", "1", true);
    tree.noteEnvironment("android:MIN_SDK", "24", true, EnvironmentSource.table);
    ReusablePlan p;
    p.reads = tree.reads;
    const compile = taskId("compile", "r.a", "library", "ldc", "abc").value;
    const link = taskId("link", "r.a", "application", "ldc", "abc").value;
    p.graph.actions ~= Action(ActionKind.compile, compile, 0,
        TaskAction(ProcessAction(argv: ["ldc2", "-c", "a.d"], timeout: 30.seconds)), [DeclaredOutput("a.o")], 2);
    p.graph.actions ~= Action(ActionKind.link, link, 0, TaskAction(InProcessAction("link", ["x"])),
        [DeclaredOutput("a")], 2);
    p.graph.edges ~= TaskEdge(compile, link, EdgeCondition.onSuccess, EdgeReason.packageDependency);
    p.text = "plan";
    p.requests = 1;
    p.roots = ["/r"];
    p.testTools["a"] = ["dub"];
    p.artifacts = [RequestArtifact(link.text, "a", "/r", null, true)];
    const kept = planBytes(p, "req", PlanClock.init, null);
    assert(kept.length);

    bool env(string name, out string value)
    {
        value = name == "V" ? "1" : null;
        return name == "V";
    }
    bool holds(string, bool, const ubyte[32]) => true;

    auto same = memoryTree(["/r/a.d": "module a;", "/r/lib/b.d": "module b;"]);
    const c = reusePlan(kept, "req", (const(string)[]) => same, &env, &holds);
    assert(c.reused, c.why);
    assert(c.rehashed == 1, "with no identity, the file is read");
    assert(c.plan.graph.actions.length == 2 && c.plan.graph.actions[0].id == compile);
    assert(c.plan.graph.actions == p.graph.actions && c.plan.graph.edges == p.graph.edges);
    assert(c.plan.text == "plan" && c.plan.testTools["a"] == ["dub"] && c.plan.reads.entries == p.reads.entries);
    assert(c.plan.artifacts == p.artifacts, "a package command's artifacts survive the round trip");

    // Each kind of entry, changed, plans again, naming it.
    assert(reusePlan(kept, "other", (const(string)[]) => same, &env, &holds).why == "the kept plan is another request's");
    assert(reusePlan(kept, "req", (const(string)[]) => memoryTree(["/r/a.d": "module a2;", "/r/lib/b.d": "module b;"]),
        &env, &holds).why == "/r/a.d changed");
    assert(reusePlan(kept, "req", (const(string)[]) => memoryTree(["/r/a.d": "module a;", "/r/lib/b.d": "module b;",
        "/r/none.d": ""]), &env, &holds).why == "/r/none.d appeared");
    assert(reusePlan(kept, "req", (const(string)[]) => memoryTree(["/r/a.d": "module a;", "/r/lib/b.d": "module b;",
        "/r/lib/c.d": ""]), &env, &holds).why == "the listing of /r/lib/ (*.d) changed");
    bool otherEnv(string name, out string value)
    {
        value = "2";
        return true;
    }
    assert(reusePlan(kept, "req", (const(string)[]) => same, &otherEnv, &holds).why
        == "the environment variable V changed");
    // A variable of this process's is read again whatever its name holds.
    {
        auto named = memoryTree(["/r/a.d": "module a;"]);
        named.noteEnvironment("CI:MODE", "One", true);
        ReusablePlan q;
        q.reads = named.reads;
        q.roots = ["/r"];
        const keptNamed = planBytes(q, "req", PlanClock.init, null);
        string mode = "One";
        bool modeOf(string name, out string value)
        {
            value = name == "CI:MODE" ? mode : null;
            return name == "CI:MODE";
        }
        Checked again() => reusePlan(keptNamed, "req", (const(string)[]) => named, &modeOf, &holds);
        assert(again().reused, again().why);
        mode = "Two";
        assert(again().why == "the environment variable CI:MODE changed", again().why);
    }
    assert(!reusePlan(cast(immutable(ubyte)[]) "{", "req", (const(string)[]) => same, &env, &holds).reused);
}

/// A file whose identity is unchanged, on the clock's device and not racily
/// recent by it, holds unread; any other is read.
@("plan_reuse.identityShortcut")
@safe unittest
{
    import sparkles.base.vfs.types : Stat;
    import sparkles.build_primitives.resolve.tree : memoryTree;

    auto tree = memoryTree(["/r/a.d": "module a;"]);
    string a;
    cast(void) tree.readText("/r/a.d", a);
    ReusablePlan p;
    p.reads = tree.reads;
    p.roots = ["/r"];
    Stat st;
    assert(tree.identify("/r/a.d", st));
    bool ids(string path, const ubyte[32] digest, out Stat s)
    {
        ubyte[32] d;
        return tree.readIdentified(path, s, d) && d == digest;
    }
    bool env(string, out string v) => false;
    bool holds(string, bool, const ubyte[32]) => true;
    // The memory tree stamps every file at 0.
    const clock = PlanClock(true, 100_000_000_000, st.device);
    const kept = planBytes(p, "req", clock, &ids);

    // Unchanged identity: not read, even though this tree's content differs
    // (in memory, a same-sized edit at the same instant keeps the identity).
    auto edited = memoryTree(["/r/a.d": "module b;"]);
    assert(reusePlan(kept, "req", (const(string)[]) => edited, &env, &holds).rehashed == 0);
    // A size changed: read, and the change seen.
    assert(reusePlan(kept, "req", (const(string)[]) => memoryTree(["/r/a.d": "module bb;"]), &env, &holds).why
        == "/r/a.d changed");
    // Kept racily recent by the clock, on another device, or unclocked: read.
    foreach (other; [PlanClock(true, 1_000_000_000, st.device), PlanClock(true, 100_000_000_000, st.device + 1),
        PlanClock.init])
    {
        const k = planBytes(p, "req", other, &ids);
        assert(reusePlan(k, "req", (const(string)[]) => edited, &env, &holds).why == "/r/a.d changed");
    }
    // A file that changed since planning read it keeps no identity.
    bool stale(string path, const ubyte[32] digest, out Stat s)
    {
        ubyte[32] d;
        return edited.readIdentified(path, s, d) && d == digest;
    }
    const keptStale = planBytes(p, "req", clock, &stale);
    assert(reusePlan(keptStale, "req", (const(string)[]) => edited, &env, &holds).why == "/r/a.d changed");
}

/// A listing whose directories keep their identities holds unlisted; a
/// change to any of them lists it again, and plans again only when the
/// listing changed. Kept racily recent by the clock, or on another device, a
/// listing is listed again.
@("plan_reuse.listingsByIdentity")
@system unittest
{
    import std.algorithm.searching : endsWith;
    import std.conv : to;
    import std.datetime.systime : Clock, SysTime;
    import std.file : dirEntries, mkdirRecurse, rmdirRecurse, setTimes, SpanMode, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import sparkles.build_primitives.resolve.tree : rootedTree;

    const top = buildPath(tempDir, "plan-listings-" ~ thisProcessID.to!string);
    scope (exit)
        rmdirRecurse(top);
    const lib = buildPath(top, "src");
    mkdirRecurse(buildPath(lib, "sub"));
    write(buildPath(lib, "a.d"), "module a;");
    write(buildPath(lib, "sub", "b.d"), "module b;");
    const past = SysTime.fromUnixTime(1_000_000_000);
    foreach (d; dirEntries(top, SpanMode.breadth))
        if (d.isDir)
            setTimes(d.name, past, past);
    auto planned = rootedTree([top]);
    cast(void) planned.files(lib, ["*.d"]);
    ReusablePlan p;
    p.reads = planned.reads;
    p.roots = [top];
    auto probe = rootedTree([top]);
    Stat[1] topStat;
    bool[1] found;
    probe.identifyDirectories([lib], topStat[], found[]);
    assert(found[0]);
    bool walks(string path, string names, const ubyte[32] digest, out WalkedDirectory[] walked)
    {
        import std.array : split;

        ubyte[32] now;
        return rootedTree([top]).walkIdentified(path, names.split(' '), now, walked) && now == digest;
    }
    bool env(string, out string v) => false;
    bool holds(string, bool, const ubyte[32]) => true;
    // The directories' change times are now: a clock a minute ahead puts
    // them outside the margin.
    const ahead = (Clock.currTime - SysTime.fromUnixTime(0)).total!"nsecs" + 60_000_000_000;
    const clock = PlanClock(true, ahead, topStat[0].device);
    const kept = planBytes(p, "req", clock, null, &walks);
    Checked check() => reusePlan(kept, "req", (const(string)[] roots) => rootedTree(roots), &env, &holds);

    auto c = check();
    assert(c.reused && c.listingsHeld == 1, c.why);
    // Racily recent, on another device, or unclocked: no directory vouches,
    // and the listing, made again, holds.
    foreach (other; [PlanClock(true, ahead - 120_000_000_000, topStat[0].device),
        PlanClock(true, ahead, topStat[0].device + 1), PlanClock.init])
    {
        const k = planBytes(p, "req", other, null, &walks);
        const r = reusePlan(k, "req", (const(string)[] roots) => rootedTree(roots), &env, &holds);
        assert(r.reused && r.listingsHeld == 0, r.why);
    }
    write(buildPath(lib, "sub", "b.d"), "module b; // edited");
    c = check();
    assert(c.reused && c.listingsHeld == 1, "a file's contents are no part of a listing");
    write(buildPath(lib, "sub", ".hidden.d"), "");
    c = check();
    assert(c.reused && c.listingsHeld == 0, "its directory changed: listed again, the same");
    write(buildPath(lib, "sub", "c.d"), "");
    c = check();
    assert(!c.reused && c.why.endsWith("(*.d) changed"), c.why);
}

/// A link is read again through the tree: a changed target plans again, and
/// so does a lookup the tree refuses, as planning would.
@("plan_reuse.links")
@safe unittest
{
    import sparkles.build_primitives.resolve.tree : memoryTree;

    auto tree = memoryTree(["/r/real/a.d": "module a;", "/r/other/a.d": "module a;"], ["/r/l": "real"]);
    string a;
    assert(tree.readText("/r/l/a.d", a));
    ReusablePlan p;
    p.reads = tree.reads;
    p.roots = ["/r"];
    const kept = planBytes(p, "req", PlanClock.init, null);
    bool env(string, out string v) => false;
    bool holds(string, bool, const ubyte[32]) => true;
    const files = ["/r/real/a.d": "module a;", "/r/other/a.d": "module a;"];
    assert(reusePlan(kept, "req", (const(string)[]) => memoryTree(files, ["/r/l": "real"]), &env, &holds).reused);
    assert(reusePlan(kept, "req", (const(string)[]) => memoryTree(files, ["/r/l": "other"]), &env, &holds).why
        == "the link /r/l changed");
    const refused = reusePlan(kept, "req", (const(string)[]) => memoryTree(files, ["/r/l": "/r/real"]), &env, &holds);
    assert(!refused.reused);
}

/// A query holds only as the caller's check says.
@("plan_reuse.queries")
@safe unittest
{
    import sparkles.build_primitives.resolve.tree : memoryTree;

    auto tree = memoryTree(null);
    tree.noteQuery(["--libs", "zlib"], 0, "-lz");
    ReusablePlan p;
    p.reads = tree.reads;
    bool env(string, out string v) => false;
    string asked;
    bool same(string arguments, bool ok, const ubyte[32])
    {
        asked = arguments;
        return ok;
    }
    bool other(string, bool, const ubyte[32]) => false;
    const kept = planBytes(p, "req", PlanClock.init, null);
    assert(reusePlan(kept, "req", (const(string)[]) => memoryTree(null), &env, &same).reused);
    assert(asked == "--libs zlib");
    assert(reusePlan(kept, "req", (const(string)[]) => memoryTree(null), &env, &other).why
        == "a pkg-config query answers otherwise: --libs zlib");
}
