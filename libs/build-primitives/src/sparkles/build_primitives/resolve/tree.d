/**
The resolver's file access (build-graph SPEC §11; fileset-native workspace
design BGW1, BGW8): every recipe read, existence probe and file listing
resolution makes goes through a $(LREF ResolveTree), and its one
implementation, $(LREF VfsTree), reads through the capability VFS. A listing
is a fileset resolution, not a directory walk, so it skips what dub skips by
the same rule the input sets state.

Paths are absolute and normalized. A tree serves them from the directories
mounted on it: $(LREF systemTree) mounts the file system's roots as it meets
them, with ambient authority, and is the only place resolution names the
process's file system; $(LREF memoryTree) serves a map of files from memory,
so a test reads no disk. Every read and probe is recorded in the tree's read
set (BGP1): the files resolution depended on, found or absent.
*/
module sparkles.build_primitives.resolve.tree;

import sparkles.base.vfs.handles : Dir;
import sparkles.base.vfs.types : EntryKind, OpenMode, Rights;
import sparkles.base.vfs.types : Stat, StatMask;
import sparkles.build_primitives.task.model : PlanExpected;
import sparkles.build_primitives.workspace.discovery : EnvironmentSource, ReadEntry, ReadKind, ReadSet, Workspace;
import sparkles.build_primitives.workspace.package_graph : DiscoveryError;

/// What resolution reads of the file system.
interface ResolveTree
{
    /// The text of the file at the absolute `path`; false when there is no
    /// such file.
    bool readText(string path, out string text) @safe;

    /**
    The text of the D file at `path`, which planning summarizes (BGP5), and
    the digest of its bytes. When `direct`, the file was found without
    crossing a link and nothing is recorded: the caller notes what it
    extracted ($(LREF ResolveTree.noteSummary)). Otherwise it is recorded as
    `readText` records it.
    */
    bool readSource(string path, out string text, out ubyte[32] digest, out bool direct) @safe;

    /// Records `digest`, of what planning extracted from the file at `path`
    /// whose bytes have the digest `content`, as `names` names it (BGP5).
    void noteSummary(string path, string names, const ubyte[32] digest, const ubyte[32] content) @safe;

    /// Whether `path` names a directory, a link to one included: a probe
    /// whose `names` is `directory`.
    bool isDirectory(string path) @safe;

    /// Whether `path` names anything.
    bool exists(string path) @safe;

    /**
    The files beneath the directory `root` whose base name matches one of
    the fileset name patterns `names` (`*.d`), without any with a hidden
    component beneath `root`, as dub's `collectFiles` takes them: absolute,
    sorted. Empty when `root` is no directory.
    */
    string[] files(string root, scope const(string)[] names) @safe;

    /// The files read, the paths probed and the directories listed so far,
    /// each with what was found.
    ReadSet reads() @safe;

    /**
    Runs `work` and returns what it read, probed and listed, a listing the
    tree had cached included: the read set of one resolution, when the tree
    serves several.
    */
    ReadSet recorded(scope void delegate() @safe work) @safe;

    /// Notes `entries` again, as the reads that made them noted them: what a
    /// memo of work done earlier through this tree read, in the read set and
    /// in the one being recorded.
    void replay(scope const(ReadEntry)[] entries) @safe;

    /// How many listings the tree has made, as opposed to served from its
    /// cache.
    size_t listingsMade() @safe;

    /**
    The workspace whose root recipe is in the directory `root`, read through
    the root that serves it (BGF2), its reads recorded with absolute paths.
    */
    PlanExpected!(Workspace, DiscoveryError) workspace(string root) @safe;

    /// Records a `pkg-config` query, its exit status and its output (BGP1).
    void noteQuery(scope const(string)[] arguments, int status, scope const(char)[] output) @safe;

    /// Records that planning consulted the environment variable `name` of
    /// `source`, and its value, or that it was unset (BGP1).
    void noteEnvironment(string name, scope const(char)[] value, bool set,
        EnvironmentSource source = EnvironmentSource.process) @safe;

    /// What must fail planning: a link that is absolute or climbs above the
    /// root holding it, and a path beneath no root (BGF3).
    const(TreeFault)[] faults() @safe;

    /**
    The identity of the regular file at `path` (BGP2): its device, inode,
    size, modification and change times, found as `readText` finds it,
    through the same links under the same rules (BGF3). False when there is
    no such file or a lookup is refused, which `faults` then names. Nothing
    is recorded in the read set.
    */
    bool identify(string path, out Stat stat) @safe;

    /**
    The digest of the regular file at `path` and its identity, both taken on
    the one handle that read the bytes, with the identity unchanged across
    the read (BGP2); false when there is no such file or it changed while it
    was read. Nothing is recorded in the read set.
    */
    bool readIdentified(string path, out Stat stat, out ubyte[32] digest) @safe;

    /// The target of the symbolic link at `path`, its directory found as
    /// `exists` finds it (BGF3); false when `path` is no link. Nothing is
    /// recorded in the read set.
    bool linkTarget(string path, out string target) @safe;

    /**
    Lists `root` by `names` as `files` does, afresh, and returns the digest
    its listing entry records with the directories the listing rests on
    (BGP2): each directory beneath `root` it listed, `root` included, with
    its identity taken on the handle that listed it, before the listing; and
    each directory from the mount serving `root` down to `root`'s parent,
    reached through no link, with its identity. False when anything else
    decided the listing (a link met or followed beneath `root` or above it, an
    entry whose kind the listing did not tell, an entry it could not read, a
    resolution that did not run to its end), or `root` is no directory. The
    read set and the faults hold what the listing's lookups record.
    */
    bool walkIdentified(string root, scope const(string)[] names, out ubyte[32] digest,
        out WalkedDirectory[] walked) @safe;

    /**
    The identity of each directory `paths` names (absolute), reached from the
    mount serving it one entry at a time, through no link, into `stats`, and
    in `found` whether it was so reached: a directory that is gone, is a link
    now or lies beneath one, or beneath no mount, is not found. Nothing is
    recorded in the read set. Paths sorted, so a directory's ancestors come
    before it, open each directory once.
    */
    void identifyDirectories(scope const(string)[] paths, scope Stat[] stats, scope bool[] found) @safe;

    /**
    The entry each of `paths` names (absolute), as `identifyDirectories`
    finds a directory: reached one entry at a time through directories, no
    link among them, its own entry statted without following it (a link's
    stat is its own). `found` says whether it was reached. Nothing is
    recorded in the read set.
    */
    void identifyEntries(scope const(string)[] paths, scope Stat[] stats, scope bool[] found) @safe;
}

/// A directory a listing rests on ($(LREF ResolveTree.walkIdentified)).
struct WalkedDirectory
{
    string path; /// absolute, without a trailing slash
    /// Its identity: device, inode, size, modification and change times.
    Stat stat;
    /// Above the listed directory: only that it is the same directory,
    /// reached through no link, bears on the listing, not its entries.
    bool ancestor;
}

/// A lookup the tree refused (BGF3).
struct TreeFault
{
    string path;   /// the link, absolute; or the path no root serves
    string target; /// the link's target; empty for a path no root serves
    string reason; ///
}

/**
A tree over the capability-VFS backend `V`: the directories mounted on it
serve the absolute paths beneath them. With `ambient`, a path no mount
serves mounts its file system's root (`/`, or a drive on Windows) on first
use.

`keep` is held for the tree's lifetime and dropped after its mounts are
closed: the owner of the storage `vfs` points into, when nothing else owns
it. The mounts live off the GC heap, so that the tree's destructor closes
them before `keep` goes. As GC objects of their own they could be finalized
after the tree, closing a handle on a backend already freed.
*/
final class VfsTree(V, Keep = typeof(null)) : ResolveTree
{
    private V* vfs;
    private Mount*[] mounts; // each malloc'd, released by the destructor
    private bool ambient;
    private ReadSet reads_;
    // What is being recorded, and the memos' reads replayed into it whole.
    private static struct Recording
    {
        ReadSet reads;
        size_t[const(ReadEntry)*] replayed; // each slice's length, by its start
    }

    private Recording* recording;
    private size_t[const(ReadEntry)*] replayed; // ditto, into the tree's own
    private string[][string] listed; // by root and names: each listing made once
    private ReadEntry[][string] listedLinks; // the links each crossed
    private bool[string] rootFound;  // by the same key: whether the root was a directory
    private size_t listingsMade_;
    private TreeFault[] faults_;
    private bool strict; // a path beneath no mount is a fault
    // Each path looked up and each file read once per tree (one plan): what a
    // lookup found, with the links it crossed, which a repeat notes again;
    // and each entry statted beneath a mount, by mount, directory and name.
    private Looked[string] looked;
    private FileRead[string] fileReads;
    private Statted[string] statted;
    private Keep keep; // destroyed after the destructor's body, so after the mounts

    private static struct Looked
    {
        bool found;
        size_t at;
        string dir, name;
        Stat stat;
        ReadEntry[] links;
    }

    private static struct FileRead
    {
        bool found;
        const(ubyte)[] bytes;
        string resolved;
        ubyte[32] digest;
    }

    private static struct Statted
    {
        bool ok;
        Stat stat;
    }

    // A directory mounted at an absolute prefix.
    private static struct Mount
    {
        string prefix; // absolute, ending in `/`
        Dir!(V, Rights.readOnly) dir;
    }

    /// A tree with nothing mounted, reading through `vfs`.
    this(V* vfs, bool ambient = false) @safe pure nothrow @nogc
    {
        this.vfs = vfs;
        this.ambient = ambient;
    }

    static if (!is(Keep == typeof(null)))
    {
        /// A tree with nothing mounted, reading through `vfs`, which `keep`
        /// owns.
        this(V* vfs, Keep keep) @safe
        {
            import core.lifetime : move;

            this.vfs = vfs;
            this.keep = move(keep);
        }
    }

    ~this()
    {
        import core.memory : GC, pureFree;

        foreach (m; mounts)
            (() @trusted {
                destroy(*m);
                GC.removeRange(m);
                pureFree(m);
            })();
        mounts = null;
    }

    /// Serves the absolute directory `prefix` from `dir`.
    void mount(string prefix, Dir!(V, Rights.readOnly) dir) @safe
    {
        import core.lifetime : emplace, move;
        import core.memory : GC, pureMalloc;

        auto m = (() @trusted {
            auto p = cast(Mount*) pureMalloc(Mount.sizeof);
            assert(p !is null, "out of memory for a mount");
            // The prefix is GC memory, and so may be what the handle holds.
            GC.addRange(p, Mount.sizeof);
            return emplace(p);
        })();
        m.prefix = withSlash(slashes(prefix));
        m.dir = move(dir);
        mounts ~= m;
    }

    bool readText(string path, out string text) @safe
    {
        ubyte[32] digest;
        bool direct;
        return readFile(path, text, digest, direct, false);
    }

    bool readSource(string path, out string text, out ubyte[32] digest, out bool direct) @safe
        => readFile(path, text, digest, direct, true);

    void noteSummary(string path, string names, const ubyte[32] digest, const ubyte[32] content) @safe
    {
        auto e = ReadEntry(slashes(path), true, digest, ReadKind.summary, names);
        e.content = content;
        note(e);
    }

    // `readText`, and with `summarized` `readSource`: a file found through
    // no link and without a fault is left for the caller to note.
    private bool readFile(string path, out string text, out ubyte[32] digest, out bool direct, bool summarized) @safe
    {
        import sparkles.base.hash.blake3 : blake3;

        const(ubyte)[] bytes;
        string resolved;
        bool found;
        bool crossed;
        if (auto known = path in fileReads)
        {
            found = known.found;
            bytes = known.bytes;
            resolved = known.resolved;
            digest = known.digest;
            // The links its lookup crossed, noted again.
            if (auto l = path in looked)
            {
                crossed = l.links.length > 0;
                foreach (link; l.links)
                    note(link);
            }
        }
        else
        {
            const faultsBefore = faults_.length;
            found = read(path, bytes, resolved);
            if (found)
                digest = blake3(bytes);
            if (faults_.length == faultsBefore)
                fileReads[path] = FileRead(found, bytes, resolved, digest);
            else
                crossed = true;
            if (auto l = path in looked)
                crossed |= l.links.length > 0;
        }

        auto e = ReadEntry(slashes(path), found);
        direct = summarized && found && !crossed && resolved == e.path;
        if (direct)
        {
            text = (() @trusted => cast(string) bytes)();
            return true;
        }
        if (found)
            e.digest = digest;
        note(e);
        // Read through a link: the target is read too (BGF3).
        if (found && resolved != e.path)
        {
            e.path = resolved;
            note(e);
        }
        if (found)
            text = (() @trusted => cast(string) bytes)();
        return found;
    }

    bool isDirectory(string path) @safe
    {
        size_t at;
        string dir, name;
        Stat st;
        const found = lookup(path, at, dir, name, st) && st.kind == EntryKind.directory;
        note(ReadEntry(slashes(path), found, (ubyte[32]).init, ReadKind.probe, "directory"));
        return found;
    }

    bool exists(string path) @safe
    {
        size_t at;
        string dir, name;
        Stat st;
        const found = lookup(path, at, dir, name, st);
        note(ReadEntry(slashes(path), found, (ubyte[32]).init, ReadKind.probe));
        return found;
    }

    PlanExpected!(Workspace, DiscoveryError) workspace(string root) @safe
    {
        import sparkles.build_primitives.task.model : planErr;
        import sparkles.build_primitives.workspace.discovery : readWorkspace;
        import sparkles.build_primitives.workspace.package_graph : DiscoveryErrorKind;

        size_t at;
        string relative;
        if (!locate(root, at, relative))
            return planErr!Workspace(DiscoveryError(DiscoveryErrorKind.unreadableRecipe,
                root ~ ": beneath no root the tree serves"));
        auto w = (() {
            if (relative.length == 0)
                return readWorkspace(mounts[at].dir.borrow);
            auto dir = mounts[at].dir.walk(relative);
            if (dir.hasError)
                return planErr!Workspace(DiscoveryError(DiscoveryErrorKind.unreadableRecipe,
                    root ~ ": not a directory"));
            return readWorkspace(dir.value.borrow);
        })();
        if (!w.hasError)
        {
            const base = withSlash(slashes(root));
            foreach (e; w.value.reads.entries)
            {
                auto absolute = e;
                absolute.path = base ~ e.path;
                note(absolute);
            }
        }
        return w;
    }

    void noteQuery(scope const(string)[] arguments, int status, scope const(char)[] output) @safe
    {
        import std.conv : text;
        import sparkles.base.hash.blake3 : blake3;

        string joined;
        foreach (i, a; arguments)
            joined ~= (i ? " " : "") ~ a;
        const answer = text(status, "\n", output);
        note(ReadEntry("pkg-config", status == 0, blake3(cast(const(ubyte)[]) answer), ReadKind.query, joined));
    }

    void noteEnvironment(string name, scope const(char)[] value, bool set,
        EnvironmentSource source = EnvironmentSource.process) @safe
    {
        import sparkles.base.hash.blake3 : blake3;

        note(ReadEntry(name, set, set ? blake3(cast(const(ubyte)[]) value) : (ubyte[32]).init,
            ReadKind.environment, source));
    }

    const(TreeFault)[] faults() @safe => faults_;

    // What a file's identity is taken with.
    private enum identityMask = cast(StatMask)(StatMask.mtime | StatMask.identity | StatMask.change);

    bool identify(string path, out Stat stat) @safe
    {
        size_t at;
        string dir, name;
        Stat st;
        if (!lookup(path, at, dir, name, st) || name.length == 0 || st.kind != EntryKind.regular)
            return false;
        auto full = statIn(at, dir, name, identityMask);
        if (full.hasError || full.value.kind != EntryKind.regular)
            return false;
        stat = full.value;
        return true;
    }

    bool readIdentified(string path, out Stat stat, out ubyte[32] digest) @safe
    {
        import sparkles.base.hash.blake3 : blake3;

        size_t at;
        string dir, name;
        Stat st;
        if (!lookup(path, at, dir, name, st) || name.length == 0 || st.kind != EntryKind.regular)
            return false;
        bool from(D)(ref D d)
        {
            auto file = d.openFile!(OpenMode.regularRead)(name);
            if (file.hasError)
                return false;
            auto before = file.value.stat(identityMask);
            const(ubyte)[] bytes;
            if (before.hasError || before.value.kind != EntryKind.regular || !readAllOf(file.value, bytes))
                return false;
            auto after = file.value.stat(identityMask);
            if (after.hasError || !sameIdentity(before.value, after.value) || after.value.size != bytes.length)
                return false;
            stat = after.value;
            digest = blake3(bytes);
            return true;
        }
        if (dir.length == 0)
            return from(mounts[at].dir);
        auto parent = mounts[at].dir.walk(dir);
        return !parent.hasError && from(parent.value);
    }

    bool linkTarget(string path, out string target) @safe
    {
        const p = slashes(path);
        size_t slash = p.length;
        while (slash > 0 && p[slash - 1] != '/')
            --slash;
        if (slash == 0 || slash == p.length)
            return false;
        // The link's directory, reached through no link (as `lookup` leaves it).
        size_t at;
        string dir, name;
        Stat st;
        const parentPath = slash == 1 ? "/" : p[0 .. slash - 1];
        if (!lookup(parentPath, at, dir, name, st) || st.kind != EntryKind.directory)
            return false;
        const holder = name.length ? (dir.length ? dir ~ "/" ~ name : name) : dir;
        char[4096] buffer;
        return readlinkIn(at, holder, p[slash .. $], buffer, target);
    }

    string[] files(string root, scope const(string)[] names) @safe
    {
        const base = withSlash(slashes(root));
        string key = base;
        foreach (name; names)
            key ~= " " ~ name;
        if (auto cached = key in listed)
        {
            // The links its making crossed, noted again.
            if (auto links = key in listedLinks)
                foreach (l; *links)
                    note(l);
            noteListing(base, names, *cached, rootFound[key]);
            return (*cached).dup;
        }
        bool found;
        string[] made;
        auto reads = recorded(() { made = list(root, names, found); });
        // `recorded` holds them apart from any recording around it.
        replay(reads.entries);
        foreach (ref e; reads.entries)
            if (e.kind == ReadKind.link)
                listedLinks[key] ~= e;
        listed[key] = made;
        rootFound[key] = found;
        ++listingsMade_;
        noteListing(base, names, made, found);
        return made.dup;
    }

    // A copy: `put` inserts in place, which a shared array would show.
    ReadSet reads() @safe => ReadSet(reads_.entries.dup, reads_.conflicting);

    ReadSet recorded(scope void delegate() @safe work) @safe
    {
        auto into = new Recording;
        auto outer = recording;
        recording = into;
        scope (exit)
            recording = outer;
        work();
        return into.reads;
    }

    void replay(scope const(ReadEntry)[] entries) @safe
    {
        if (!entries.length)
            return;
        // A memo's reads, noted whole once, are noted: planning replays a
        // package's for each request that reaches it, thousands of entries.
        // The slice is the memo's, which nothing changes, and is held here.
        enum size_t few = 8;
        bool once(ref size_t[const(ReadEntry)*] done) @trusted
        {
            if (entries.length < few)
                return false;
            const at = cast(const(ReadEntry)*) entries.ptr;
            if (auto n = at in done)
                if (*n >= entries.length)
                    return true;
            done[at] = entries.length;
            return false;
        }
        if (!once(replayed))
            foreach (e; entries)
                reads_.put(e);
        if (recording !is null && !once(recording.replayed))
            foreach (e; entries)
                recording.reads.put(e);
    }

    size_t listingsMade() @safe => listingsMade_;

    // Records `e` in the tree's read set and in the one being recorded.
    private void note(ReadEntry e) @safe
    {
        reads_.put(e);
        if (recording !is null)
            recording.reads.put(e);
    }

    // Records a listing of `base` by `names`: its members' digest, or that
    // `base` was no directory.
    private void noteListing(string base, scope const(string)[] names, scope const(string)[] members,
        bool found) @safe
    {
        import sparkles.base.hash.blake3 : blake3;

        string joined, patterns;
        foreach (m; members)
            joined ~= m ~ "\n";
        foreach (i, name; names)
            patterns ~= (i ? " " : "") ~ name;
        note(ReadEntry(base, found, found ? blake3(cast(const(ubyte)[]) joined) : (ubyte[32]).init,
            ReadKind.listing, patterns));
    }

    // Lists `root` by `names`, through a fileset resolution; `found` says
    // whether `root` is a directory.
    private string[] list(string root, scope const(string)[] names, out bool found) @safe
    {
        import sparkles.build_primitives.fileset.driver : PathCollector;

        PathCollector sink;
        size_t at;
        string relative;
        bool complete;
        return list(root, names, found, sink, at, relative, complete);
    }

    // ditto, into `sink`; `at` and `relative` say where `root` was found, and
    // `complete` whether the resolution ran to its end.
    private string[] list(Sink)(string root, scope const(string)[] names, out bool found, ref Sink sink,
        out size_t at, out string relative, out bool complete) @safe
    {
        import std.algorithm.sorting : sort;
        import sparkles.build_primitives.fileset.driver : resolve;
        import sparkles.build_primitives.fileset.pattern : CasePolicy;
        import sparkles.build_primitives.fileset.value : Fileset, Filesets;

        string parentDir, entry;
        Stat st;
        if (!lookup(root, at, parentDir, entry, st) || st.kind != EntryKind.directory)
            return null;
        relative = parentDir.length ? parentDir ~ "/" ~ entry : entry;
        // Resolved from the mount, not from the listed directory: a link
        // beneath it whose target climbs above it but stays in the mount
        // resolves (FSD6), as `ui-app`'s link to its specification does.
        const prefix = relative.length ? "/" ~ globEscaped(relative) : "";
        auto sets = Filesets(CasePolicy.sensitive);
        Fileset f = sets.nothing;
        foreach (name; names)
        {
            auto g = sets.glob(prefix ~ "/**/" ~ name);
            if (!g.hasError)
                f = sets.union_(f, g.value);
        }
        f = sets.difference(f, sets.glob(prefix ~ "/**/.*").value);
        complete = !resolve(mounts[at].dir.borrow, sets, f, sink).hasError;
        found = true;
        // A link the resolution refused to follow out of the mount (BGF3).
        foreach (u; sink.unreadable)
            if (u.length > 13 && u[$ - 13 .. $] == ": escapesRoot")
                faults_ ~= TreeFault(mounts[at].prefix ~ u[0 .. $ - 13], null, "a link that leaves the root");
        const base = withSlash(slashes(root));
        const strip = relative.length ? relative.length + 1 : 0;
        string[] result;
        foreach (member; sink.members)
            if (member.length > strip)
                result ~= base ~ member[strip .. $];
        return result.sort.release;
    }

    bool walkIdentified(string root, scope const(string)[] names, out ubyte[32] digest,
        out WalkedDirectory[] walked) @safe
    {
        import sparkles.base.hash.blake3 : blake3;

        // The way down to `root`, each directory reached through no link: the
        // listing is of the directory these lead to.
        size_t at;
        string relative;
        if (!locate(root, at, relative))
            return false;
        const parts = components(relative);
        auto above = new string[parts.length];
        foreach (i; 0 .. parts.length)
            above[i] = mounts[at].prefix ~ joinPath(parts[0 .. i]);
        foreach (ref a; above)
            if (a.length > 1 && a[$ - 1] == '/')
                a = a[0 .. $ - 1];
        auto aboveStats = new Stat[above.length];
        auto aboveFound = new bool[above.length];
        identifyDirectories(above, aboveStats, aboveFound);
        foreach (i, a; above)
        {
            if (!aboveFound[i])
                return false;
            walked ~= WalkedDirectory(a, aboveStats[i], true);
        }
        bool found;
        size_t listedAt;
        string listedRelative;
        WalkCollector sink;
        const faultsBefore = faults_.length;
        bool complete;
        const members = list(root, names, found, sink, listedAt, listedRelative, complete);
        if (!found || !complete || sink.opaque || sink.unreadable.length || faults_.length != faultsBefore
                || listedAt != at
                || listedRelative != joinPath(parts) || !sink.paths.length || sink.paths[0] != listedRelative)
            return false;
        foreach (i, p; sink.paths)
        {
            // The mount itself without its trailing slash, as `above` names it.
            const path = mounts[at].prefix ~ p;
            walked ~= WalkedDirectory(path.length > 1 && path[$ - 1] == '/' ? path[0 .. $ - 1] : path,
                sink.stats[i], false);
        }
        string joined;
        foreach (m; members)
            joined ~= m ~ "\n";
        digest = blake3(cast(const(ubyte)[]) joined);
        return true;
    }

    void identifyDirectories(scope const(string)[] paths, scope Stat[] stats, scope bool[] found) @safe
    {
        identifyEntries(paths, stats, found);
        foreach (i, ref st; stats)
            if (found[i] && st.kind != EntryKind.directory)
                found[i] = false;
    }

    void identifyEntries(scope const(string)[] paths, scope Stat[] stats, scope bool[] found) @safe
    {
        assert(stats.length == paths.length && found.length == paths.length, "a stat and a verdict per path");
        import core.lifetime : move;

        // The directories open on the way to the last one, from its mount
        // down: `held[k]` is the one `names[0 .. k + 1]` names.
        enum depthBound = 64;
        Dir!(V, Rights.readOnly)[depthBound] held;
        string[depthBound] names;
        size_t depth;
        size_t heldAt = size_t.max;
        foreach (i, path; paths)
        {
            found[i] = false;
            stats[i] = Stat.init;
            size_t at;
            string relative;
            if (!locate(path, at, relative))
                continue;
            const parts = components(relative);
            if (parts.length > depthBound)
                continue;
            if (at != heldAt)
            {
                foreach (ref h; held[0 .. depth])
                    h = Dir!(V, Rights.readOnly).init;
                depth = 0;
                heldAt = at;
            }
            // Keep what this path shares with the last one, but its own last
            // entry, which is statted from its parent.
            size_t same;
            while (same < depth && same < parts.length && names[same] == parts[same])
                ++same;
            if (same == parts.length && same > 0)
                --same;
            foreach (ref h; held[same .. depth])
                h = Dir!(V, Rights.readOnly).init;
            depth = same;
            if (parts.length == 0)
            {
                auto st = mounts[at].dir.stat(identityMask);
                if (!st.hasError)
                {
                    stats[i] = st.value;
                    found[i] = true;
                }
                continue;
            }
            bool reached = true;
            foreach (k; depth .. parts.length)
            {
                // `statAt` never follows a link: one met on the way is no
                // directory, and one at the end is the link's own entry.
                auto st = k == 0 ? mounts[at].dir.statAt(parts[k], identityMask)
                    : held[k - 1].statAt(parts[k], identityMask);
                // A root that crosses no mount is not crossed here either.
                if (st.hasError || !mounts[at].dir.policy.crossMounts && st.value.device != mountDevice(at))
                {
                    reached = false;
                    break;
                }
                if (k + 1 == parts.length)
                {
                    stats[i] = st.value;
                    break;
                }
                if (st.value.kind != EntryKind.directory)
                {
                    reached = false;
                    break;
                }
                // `openDir` follows no link; and the directory opened is the
                // one statted, or the entry was replaced between the two.
                auto opened = k == 0 ? mounts[at].dir.openDir(parts[k]) : held[k - 1].openDir(parts[k]);
                if (opened.hasError)
                {
                    reached = false;
                    break;
                }
                auto own = opened.value.stat(identityMask);
                if (own.hasError || !own.value.hasIdentity || !st.value.hasIdentity
                        || own.value.device != st.value.device || own.value.inode != st.value.inode)
                {
                    reached = false;
                    break;
                }
                held[k] = move(opened.value);
                names[k] = parts[k];
                depth = k + 1;
            }
            found[i] = reached;
        }
    }

    // The device of mount `at`'s root.
    private ulong mountDevice(size_t at) @safe
    {
        auto st = mounts[at].dir.stat(StatMask.basic);
        return st.hasError ? ulong.max : st.value.device;
    }

    // The bytes of the file at `path`, and the path it resolved to.
    private bool read(string path, out const(ubyte)[] bytes, out string resolved) @safe
    {
        size_t at;
        string dir, name;
        Stat st;
        if (!lookup(path, at, dir, name, st) || name.length == 0 || st.kind != EntryKind.regular)
            return false;
        resolved = mounts[at].prefix ~ (dir.length ? dir ~ "/" : "") ~ name;
        if (dir.length == 0)
            return readIn(mounts[at].dir, name, bytes);
        auto parent = mounts[at].dir.walk(dir);
        return !parent.hasError && readIn(parent.value, name, bytes);
    }

    /*
    Resolves the absolute `path` one entry at a time from the mount that
    serves it, as `symlinks = beneath` does (VFP5), recording each link it
    crosses with its target (BGF3). A link that is absolute or climbs above
    its mount is a fault, named by the link. On success, `at` is the mount,
    `dir` the directory holding the final entry beneath it (empty for the
    mount itself), `name` that entry (empty when `path` is the mount), and
    `stat` the entry's, with links followed.

    The directories `dir` walks through are reached through no link, so a
    walk to them under any policy finds the same directory.
    */
    private bool lookup(string path, out size_t at, out string dir, out string name, out Stat stat) @safe
    {
        if (auto l = path in looked)
        {
            foreach (link; l.links)
                note(link);
            at = l.at;
            dir = l.dir;
            name = l.name;
            stat = l.stat;
            return l.found;
        }
        const faultsBefore = faults_.length;
        auto outer = linksCrossed;
        linksCrossed = null;
        const found = lookupUncached(path, at, dir, name, stat);
        auto links = linksCrossed;
        // A lookup made inside another (none is today) adds its links to it.
        linksCrossed = outer.length ? outer ~ links : null;
        // A lookup that faulted is made again, so each repeat reports it.
        if (faults_.length == faultsBefore)
            looked[path] = Looked(found, at, dir, name, stat, links);
        return found;
    }

    private ReadEntry[] linksCrossed; // the links the lookups under way crossed

    private bool lookupUncached(string path, out size_t at, out string dir, out string name, out Stat stat) @safe
    {
        import sparkles.base.hash.blake3 : blake3;

        string relative;
        if (!locate(path, at, relative))
        {
            if (strict)
                faults_ ~= TreeFault(slashes(path), null, "beneath none of the build graph's roots");
            return false;
        }
        string[] pending = components(relative);
        string[] done;
        string lastLink, lastTarget;
        size_t hops;
        while (pending.length)
        {
            const c = pending[0];
            pending = pending[1 .. $];
            if (c == "..")
            {
                if (done.length == 0)
                {
                    faults_ ~= TreeFault(lastLink, lastTarget, "a link that climbs out of " ~ mounts[at].prefix);
                    return false;
                }
                done = done[0 .. $ - 1];
                continue;
            }
            const parent = joinPath(done);
            Stat entry;
            if (!statCached(at, parent, c, entry))
                return false;
            if (entry.kind == EntryKind.symlink)
            {
                const link = mounts[at].prefix ~ (parent.length ? parent ~ "/" : "") ~ c;
                char[4096] buffer;
                string target;
                if (!readlinkIn(at, parent, c, buffer, target))
                    return false;
                {
                    const linkEntry = ReadEntry(link, true, blake3(cast(const(ubyte)[]) target), ReadKind.link, target);
                    note(linkEntry);
                    linksCrossed ~= linkEntry;
                }
                if (++hops > 40)
                {
                    faults_ ~= TreeFault(link, target, "a link loop");
                    return false;
                }
                if (target.length == 0 || fileSystemRoot(slashes(target)) !is null)
                {
                    faults_ ~= TreeFault(link, target, "an absolute link");
                    return false;
                }
                lastLink = link;
                lastTarget = target;
                pending = components(slashes(target)) ~ pending;
                continue;
            }
            if (pending.length == 0)
            {
                dir = parent;
                name = c;
                stat = entry;
                return true;
            }
            if (entry.kind != EntryKind.directory)
                return false;
            done ~= c;
        }
        // The path ended in the directory `done` names, through a link or `..`.
        stat.kind = EntryKind.directory;
        if (done.length)
        {
            dir = joinPath(done[0 .. $ - 1]);
            name = done[$ - 1];
        }
        return true;
    }

    // The entry `name` in the directory `parent` beneath mount `at`, links
    // not followed.
    // `statIn` with the basic mask, each entry statted once per tree.
    private bool statCached(size_t at, string parent, string name, out Stat stat) @safe
    {
        import std.conv : to;

        const key = to!string(at) ~ "\0" ~ parent ~ "\0" ~ name;
        if (auto s = key in statted)
        {
            stat = s.stat;
            return s.ok;
        }
        auto st = statIn(at, parent, name);
        const ok = !st.hasError;
        if (ok)
            stat = st.value;
        statted[key] = Statted(ok, stat);
        return ok;
    }

    private auto statIn(size_t at, string parent, string name, StatMask mask = StatMask.basic) @safe
    {
        if (parent.length == 0)
            return mounts[at].dir.statAt(name, mask);
        auto d = mounts[at].dir.walk(parent);
        if (d.hasError)
            return typeof(d.value.statAt(name, mask))(d.error);
        return d.value.statAt(name, mask);
    }

    private bool readlinkIn(size_t at, string parent, string name, ref char[4096] buffer, out string target) @safe
    {
        if (parent.length == 0)
        {
            auto t = mounts[at].dir.readlinkAt(name, buffer[]);
            if (t.hasError)
                return false;
            target = t.value.idup;
            return true;
        }
        auto d = mounts[at].dir.walk(parent);
        if (d.hasError)
            return false;
        auto t = d.value.readlinkAt(name, buffer[]);
        if (t.hasError)
            return false;
        target = t.value.idup;
        return true;
    }

    private static bool readIn(D)(ref D dir, scope const(char)[] name, out const(ubyte)[] bytes) @safe
    {
        auto file = dir.openFile!(OpenMode.regularRead)(name);
        return !file.hasError && readAllOf(file.value, bytes);
    }

    // Whether two stats of one handle name the file unchanged.
    private static bool sameIdentity(const ref Stat a, const ref Stat b) @safe pure nothrow @nogc
        => a.hasIdentity && b.hasIdentity && a.hasMtime && b.hasMtime && a.hasCtime && b.hasCtime
        && a.device == b.device && a.inode == b.inode && a.size == b.size && a.mtimeNs == b.mtimeNs
        && a.ctimeNs == b.ctimeNs;

    private static bool readAllOf(F)(ref F file, out const(ubyte)[] bytes) @safe
    {
        ubyte[] buffer = new ubyte[4096];
        size_t n;
        while (true)
        {
            if (n == buffer.length)
                buffer.length *= 2;
            auto r = file.read(buffer[n .. $]);
            if (r.hasError)
                return false;
            if (r.value == 0)
                break;
            n += r.value;
        }
        bytes = buffer[0 .. n];
        return true;
    }

    // The mount serving `path` and the path beneath it, the longest mount
    // first; with `ambient`, the root of `path`'s file system is mounted
    // when nothing serves it.
    private bool locate(string path, out size_t at, out string relative) @safe
    {
        const p = slashes(path);
        if (findMount(p, at, relative))
            return true;
        if (!ambient)
            return false;
        const root = fileSystemRoot(p);
        if (root is null)
            return false;
        static if (is(typeof(openAmbient!V(vfs, root))))
        {
            auto opened = openAmbient!V(vfs, root);
            if (opened.hasError)
                return false;
            import core.lifetime : move;

            mount(root, move(opened.value));
        }
        else
            return false;
        return findMount(p, at, relative);
    }

    private bool findMount(string p, out size_t at, out string relative) @safe pure nothrow
    {
        ptrdiff_t best = -1;
        foreach (i, m; mounts)
        {
            const inside = (p ~ "/") == m.prefix
                || (p.length >= m.prefix.length && p[0 .. m.prefix.length] == m.prefix);
            if (inside && (best < 0 || m.prefix.length > mounts[best].prefix.length))
                best = i;
        }
        if (best < 0)
            return false;
        at = best;
        const prefix = mounts[best].prefix;
        relative = p.length >= prefix.length ? trimSlashes(p[prefix.length .. $]) : "";
        return true;
    }
}

// A listing's sink that also hears what the resolution walked
// (`isWalkObserver`): each directory listed, by its path beneath the mount,
// with its identity, and whether anything else decided the listing.
private struct WalkCollector
{
    import sparkles.build_primitives.fileset.driver : PathCollector;

    PathCollector collected;
    alias collected this;
    string[] paths; // in the order listed, the listed root first
    Stat[] stats;   // ditto
    bool opaque;
    private string[] byId; // each directory in progress by its id
    private bool[] known;  // ditto: whether `byId` names it

    void walkedDirectory(uint id, uint parent, scope const(char)[] name, Stat stat) @safe
    {
        import sparkles.build_primitives.fileset.machine : noDir;

        string path;
        if (parent == noDir)
            path = name.idup;
        else if (parent < known.length && known[parent])
            path = byId[parent].length ? byId[parent] ~ "/" ~ name.idup : name.idup;
        else
            return walkedOpaque();
        if (id >= byId.length)
        {
            byId.length = id + 1;
            known.length = id + 1;
        }
        byId[id] = path;
        known[id] = true;
        paths ~= path;
        stats ~= stat;
    }

    void walkedOpaque() @safe pure nothrow @nogc
    {
        opaque = true;
    }
}

// Opens the file system root `root` read-only on `vfs` with ambient
// authority. As dub reads it: links are followed, and a file system mounted
// beneath it is crossed, so the policy follows links beneath the root, which
// every target is, and crosses mounts.
private auto openAmbient(V)(V* vfs, string root) @safe
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

    const policy = ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject, crossMounts: true);
    return openRoot!(Rights.readOnly)(vfs, root, ambientAuthority(), policy);
}

/**
A tree over the process's file system, read through the blocking backend:
each file system root is mounted, with ambient authority, when a path first
needs it.
*/
ResolveTree systemTree() @safe
{
    import sparkles.event_horizon.sys : BlockingVfs;

    return new VfsTree!BlockingVfs(new BlockingVfs, ambient: true);
}

/**
`base` with `files`, absolute path to text, laid over it: a file planned
before it is written, as a dry run's are, which writes nothing. Such a file
and the directories above it exist; everything else is `base`'s.
*/
ResolveTree withFiles(ResolveTree base, const string[string] files) @safe
    => new OverlayTree(base, files);

private final class OverlayTree : ResolveTree
{
    private ResolveTree base;
    private const string[string] laid;

    this(ResolveTree base, const string[string] laid) @safe
    {
        this.base = base;
        this.laid = laid;
    }

    private bool above(string path) @safe
    {
        import std.algorithm.searching : any, startsWith;

        return laid.byKey.any!(f => f.startsWith(path ~ "/"));
    }

    bool readText(string path, out string text) @safe
    {
        if (auto f = path in laid)
        {
            text = *f;
            return true;
        }
        return base.readText(path, text);
    }

    // A file laid over the tree is on no disk to be read again: not direct.
    bool readSource(string path, out string text, out ubyte[32] digest, out bool direct) @safe
    {
        import sparkles.base.hash.blake3 : blake3;

        if (auto f = path in laid)
        {
            text = *f;
            digest = blake3(*f);
            return true;
        }
        return base.readSource(path, text, digest, direct);
    }

    void noteSummary(string path, string names, const ubyte[32] digest, const ubyte[32] content) @safe
    {
        if (path !in laid)
            base.noteSummary(path, names, digest, content);
    }

    bool isDirectory(string path) @safe => path !in laid && (above(path) || base.isDirectory(path));
    bool exists(string path) @safe => path in laid || above(path) || base.exists(path);

    string[] files(string root, scope const(string)[] names) @safe
    {
        import std.algorithm.iteration : uniq;
        import std.algorithm.searching : startsWith;
        import std.algorithm.sorting : sort;
        import std.array : array;
        import std.path : baseName, globMatch;

        auto found = base.files(root, names);
        foreach (f; laid.byKey)
            if (f.startsWith(root ~ "/"))
                foreach (n; names)
                    if (f.baseName.globMatch(n))
                    {
                        found ~= f;
                        break;
                    }
        return found.sort.uniq.array;
    }

    ReadSet reads() @safe => base.reads;
    ReadSet recorded(scope void delegate() @safe work) @safe => base.recorded(work);
    void replay(scope const(ReadEntry)[] entries) @safe
    {
        base.replay(entries);
    }
    size_t listingsMade() @safe => base.listingsMade;
    PlanExpected!(Workspace, DiscoveryError) workspace(string root) @safe => base.workspace(root);
    void noteQuery(scope const(string)[] arguments, int status, scope const(char)[] output) @safe
    {
        base.noteQuery(arguments, status, output);
    }
    void noteEnvironment(string name, scope const(char)[] value, bool set,
        EnvironmentSource source = EnvironmentSource.process) @safe
    {
        base.noteEnvironment(name, value, set, source);
    }
    const(TreeFault)[] faults() @safe => base.faults;
    bool identify(string path, out Stat stat) @safe => base.identify(path, stat);
    bool readIdentified(string path, out Stat stat, out ubyte[32] digest) @safe
        => base.readIdentified(path, stat, digest);
    bool linkTarget(string path, out string target) @safe => base.linkTarget(path, target);
    bool walkIdentified(string root, scope const(string)[] names, out ubyte[32] digest,
        out WalkedDirectory[] walked) @safe => base.walkIdentified(root, names, digest, walked);
    void identifyDirectories(scope const(string)[] paths, scope Stat[] stats, scope bool[] found) @safe
    {
        base.identifyDirectories(paths, stats, found);
    }
    void identifyEntries(scope const(string)[] paths, scope Stat[] stats, scope bool[] found) @safe
    {
        base.identifyEntries(paths, stats, found);
    }
}

/// A file laid over a tree is read, listed and found with its directories,
/// and the rest is the tree's.
@("build_primitives.resolve.tree.withFiles")
@system unittest
{
    auto tree = memoryTree(["/r/a.d": "a"]).withFiles(["/r/build/x/demo.d": "demo"]);
    string text;
    assert(tree.readText("/r/build/x/demo.d", text) && text == "demo");
    assert(tree.readText("/r/a.d", text) && text == "a");
    assert(tree.exists("/r/build/x") && tree.isDirectory("/r/build") && !tree.isDirectory("/r/build/x/demo.d"));
    assert(!tree.exists("/r/other"));
    assert(tree.files("/r/build", ["*.d"]) == ["/r/build/x/demo.d"]);
    ubyte[32] digest;
    bool direct;
    assert(tree.readSource("/r/build/x/demo.d", text, digest, direct) && text == "demo" && !direct);
    assert(tree.readSource("/r/a.d", text, digest, direct) && text == "a" && direct);
}

/**
A tree over the process's file system that serves only `roots` (BGF2), each
opened once, read-only, with ambient authority. The first is the worktree,
whose listings follow links beneath it; the others are pinned registry
source directories, which follow none. A path beneath no root is a fault
(`faults`), and so is a root that cannot be opened.
*/
ResolveTree rootedTree(scope const(string)[] roots) @safe
{
    import core.lifetime : move;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    auto vfs = new BlockingVfs;
    auto tree = new VfsTree!BlockingVfs(vfs);
    tree.strict = true;
    foreach (i, root; roots)
    {
        const policy = ResolvePolicy(i == 0 ? SymlinkPolicy.beneath : SymlinkPolicy.none, DotDotPolicy.reject,
            crossMounts: true);
        auto opened = openRoot!(Rights.readOnly)(vfs, root, ambientAuthority(), policy);
        if (opened.hasError)
        {
            tree.faults_ ~= TreeFault(root, null, "a root that cannot be opened");
            continue;
        }
        tree.mount(root, move(opened.value));
    }
    return tree;
}

/**
A tree that serves `files`, a map from absolute `/`-separated path to text,
from memory: built into a tree literal, so it is read through the VFS as a
disk would be, with `links`, a map from absolute path to link target, as
its symbolic links. Tests change a file by building the tree again.
*/
ResolveTree memoryTree(const string[string] files, const string[string] links = null) @safe
{
    import core.lifetime : move;
    import sparkles.base.unique : Unique;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemVfs;
    import sparkles.build_primitives.fileset.tree_literal : MemTree, memTree;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

    string literal;
    size_t bytes;
    foreach (path, text; files)
    {
        // An empty file is its bare path: a trailing ` = ` would be trimmed.
        literal ~= trimSlashes(path) ~ (text.length ? " = " ~ escapedLiteral(text) : "") ~ "\n";
        bytes += text.length + path.length;
    }
    foreach (path, target; links)
        literal ~= trimSlashes(path) ~ " -> " ~ target ~ "\n";
    auto made = memTree(literal, spareNodes: 64 + 4 * files.length, spareBytes: 4096 + 2 * bytes);
    assert(!made.hasError, "a tree literal of the files");
    // The tree owns the `MemTree`, whose storage stays where it is as the
    // owner moves, and closes its root before freeing it.
    auto vfs = &made.value.get().vfs;
    auto tree = new VfsTree!(MemVfs, Unique!MemTree)(vfs, move(made.value));
    // As the worktree is mounted: listings follow links beneath the root.
    auto root = openRoot!(Rights.readOnly)(vfs, "", ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject, crossMounts: true));
    assert(!root.hasError, "the tree's root");
    tree.mount("/", move(root.value));
    return tree;
}

// `text` as a tree literal's value writes it: `\n` and `\\` escaped.
private string escapedLiteral(string text) @safe pure nothrow
{
    string result;
    foreach (c; text)
        result ~= c == '\n' ? `\n` : c == '\\' ? `\\` : [c];
    return result;
}

// `path` with `\` as `/`.
private string slashes(string path) @safe pure nothrow
{
    foreach (c; path)
        if (c == '\\')
        {
            auto copy = path.dup;
            foreach (ref d; copy)
                if (d == '\\')
                    d = '/';
            return (() @trusted => cast(string) copy)();
        }
    return path;
}

private string withSlash(string path) @safe pure nothrow => path.length && path[$ - 1] == '/' ? path : path ~ "/";

private string trimSlashes(string path) @safe pure nothrow @nogc
{
    while (path.length && path[0] == '/')
        path = path[1 .. $];
    while (path.length && path[$ - 1] == '/')
        path = path[0 .. $ - 1];
    return path;
}

// `path` with the fileset glob's special characters escaped.
private string globEscaped(string path) @safe pure nothrow
{
    string result;
    foreach (c; path)
    {
        if (c == '*' || c == '?' || c == '[' || c == ']' || c == '{' || c == '}' || c == '\\' || c == '!')
            result ~= '\\';
        result ~= c;
    }
    return result;
}

// The non-empty components of a `/`-separated path, without `.`.
private string[] components(string path) @safe pure nothrow
{
    string[] result;
    size_t start;
    foreach (i; 0 .. path.length + 1)
        if (i == path.length || path[i] == '/')
        {
            const c = path[start .. i];
            if (c.length && c != ".")
                result ~= c;
            start = i + 1;
        }
    return result;
}

private string joinPath(scope const(string)[] parts) @safe pure nothrow
{
    string result;
    foreach (i, p; parts)
        result ~= (i ? "/" : "") ~ p;
    return result;
}

// The root of the file system `path` lies on: `/`, or `C:/`; null for a
// relative path.
private string fileSystemRoot(string path) @safe pure nothrow
{
    if (path.length && path[0] == '/')
        return "/";
    if (path.length >= 3 && path[1] == ':' && path[2] == '/')
        return path[0 .. 3];
    return null;
}

/// A memory tree serves its files, lists by fileset patterns without hidden
/// components, and records what was read and probed.
@("build_primitives.resolve.tree.memoryTree")
@safe
unittest
{
    auto tree = memoryTree([
        "/r/dub.sdl": "name \"r\"\n",
        "/r/source/app.d": "void main() {}",
        "/r/source/sub/b.d": "",
        "/r/source/.hidden/c.d": "",
        "/r/source/.d": "",
        "/r/source/notes.txt": "",
        "/r/views/logo.txt": "",
    ]);
    string content;
    assert(tree.readText("/r/dub.sdl", content) && content == "name \"r\"\n");
    assert(!tree.readText("/r/dub.json", content));
    assert(tree.isDirectory("/r/source") && tree.isDirectory("/r") && !tree.isDirectory("/r/dub.sdl"));
    assert(tree.exists("/r/views/logo.txt"), "a file exists");
    assert(tree.exists("/r/views"), "a directory exists");
    assert(!tree.exists("/r/src"), "an absent one does not");
    assert(tree.files("/r/source", ["*.d"]) == ["/r/source/app.d", "/r/source/sub/b.d"]);
    assert(tree.files("/r/source/", ["*"]) == ["/r/source/app.d", "/r/source/notes.txt", "/r/source/sub/b.d"]);
    assert(tree.files("/r/absent", ["*"]) == []);
    // What was read, probed and listed, each with what it found.
    string[] reads;
    foreach (ref e; tree.reads.entries)
        reads ~= text(e.path, " ", e.kind, e.names.length ? " " ~ e.names : "", e.found ? "" : " absent");
    assert(reads == [
        "/r probe directory", "/r/absent/ listing * absent", "/r/dub.json file absent", "/r/dub.sdl file",
        "/r/dub.sdl probe directory absent", "/r/source probe directory", "/r/source/ listing *",
        "/r/source/ listing *.d", "/r/src probe absent", "/r/views probe", "/r/views/logo.txt probe",
    ], reads.text);

    // A listing is made once per root and names, and served again from the
    // tree's cache, recorded each time.
    const made = tree.listingsMade;
    const recorded = tree.recorded(() { cast(void) tree.files("/r/source", ["*.d"]); });
    assert(tree.listingsMade == made && recorded.entries.length == 1 && recorded.entries[0].kind == ReadKind.listing);
}

version (unittest) import std.conv : text;

/// A lookup through a link records the link and its target (BGF3); one to a
/// directory serves its files and listings. An absolute link, and one that
/// climbs above the root, fail the lookup as faults naming the link.
@("build_primitives.resolve.tree.links")
@safe
unittest
{
    import std.algorithm : canFind, map;
    import std.array : array;

    const files = ["/r/docs/spec.md": "spec", "/r/docs/other.md": "other"];
    auto tree = memoryTree(files, ["/r/app/spec.md": "../docs/spec.md", "/r/app/abs.md": "/etc/passwd",
        "/r/app/out.md": "../../../x", "/r/lib": "docs"]);
    string content;
    assert(tree.readText("/r/app/spec.md", content) && content == "spec");
    assert(tree.reads.entries.canFind!(e => e.kind == ReadKind.file && e.path == "/r/docs/spec.md"), "the target");
    assert(tree.reads.entries.canFind!(e => e.kind == ReadKind.link && e.path == "/r/app/spec.md"
        && e.names == "../docs/spec.md"));
    assert(tree.readText("/r/lib/other.md", content) && content == "other", "through a directory link");
    assert(tree.isDirectory("/r/lib"));
    assert(tree.files("/r/lib", ["*.md"]) == ["/r/lib/other.md", "/r/lib/spec.md"]);
    assert(tree.faults.length == 0);

    assert(!tree.readText("/r/app/abs.md", content));
    assert(!tree.exists("/r/app/out.md"));
    assert(tree.faults.map!(f => f.path ~ " " ~ f.reason).array == [
        "/r/app/abs.md an absolute link", "/r/app/out.md a link that climbs out of /",
    ], tree.faults.text);

    // Retargeting the link changes the read set.
    auto retargeted = memoryTree(files, ["/r/app/spec.md": "../docs/other.md"]);
    assert(retargeted.readText("/r/app/spec.md", content) && content == "other");
    const before = tree.reads.entries.filter!(e => e.kind == ReadKind.link && e.path == "/r/app/spec.md").front;
    const after = retargeted.reads.entries.filter!(e => e.kind == ReadKind.link).front;
    assert(before.digest != after.digest && after.names == "../docs/other.md");
}

version (unittest) import std.algorithm : filter;

/// BGP5: a D file read for its summary is left to the caller to note, unless
/// a link led to it or it is absent: then it is recorded as `readText` would.
@("build_primitives.resolve.tree.readSource")
@safe
unittest
{
    import std.algorithm : canFind;
    import sparkles.base.hash.blake3 : blake3;

    auto tree = memoryTree(["/r/a.d": "module a;", "/r/docs/b.d": "module b;"], ["/r/l.d": "docs/b.d"]);
    string content;
    ubyte[32] digest;
    bool direct;
    assert(tree.readSource("/r/a.d", content, digest, direct) && direct && content == "module a;");
    assert(digest == blake3("module a;"));
    assert(!tree.reads.entries.canFind!(e => e.path == "/r/a.d"), "left to the caller");
    // Read again, from the tree's memo: still the caller's.
    assert(tree.readSource("/r/a.d", content, digest, direct) && direct);
    tree.noteSummary("/r/a.d", "scan", blake3("summary"), digest);
    assert(tree.reads.entries.canFind!(e => e.path == "/r/a.d" && e.kind == ReadKind.summary && e.names == "scan"
        && e.digest == blake3("summary") && e.content == blake3("module a;")));

    // Noted otherwise than before: no one set says what was read.
    assert(!tree.reads.conflicting);
    auto other = memoryTree(["/r/a.d": "module a;"]);
    other.noteSummary("/r/a.d", "scan", blake3("summary"), digest);
    other.noteSummary("/r/a.d", "scan", blake3("another"), digest);
    assert(other.reads.conflicting);
    assert(tree.readSource("/r/l.d", content, digest, direct) && !direct && content == "module b;");
    assert(tree.reads.entries.canFind!(e => e.path == "/r/l.d" && e.kind == ReadKind.file), "through a link");
    assert(tree.reads.entries.canFind!(e => e.path == "/r/docs/b.d" && e.kind == ReadKind.file));
    assert(!tree.readSource("/r/gone.d", content, digest, direct) && !direct);
    assert(tree.reads.entries.canFind!(e => e.path == "/r/gone.d" && e.kind == ReadKind.file && !e.found));
}

/// A listing walked with its directories' identities (BGP2) names the
/// directories it rests on: the way down to it, through no link, and each one
/// listed. Every change that can change the listing changes one of them; a
/// change that cannot (a file's contents) changes none. A link beneath the
/// listing, or on the way down to it, leaves it to be listed again.
version (Posix) // links made on the file system
@("build_primitives.resolve.tree.walkIdentified")
@system
unittest
{
    import std.algorithm : map;
    import std.array : array;
    import std.conv : to;
    import std.datetime.systime : SysTime;
    import std.file : dirEntries, mkdirRecurse, remove, rename, rmdirRecurse, setTimes, SpanMode, symlink,
        tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const top = buildPath(tempDir, "tree-walk-" ~ thisProcessID.to!string);
    scope (exit)
        rmdirRecurse(top);
    const lib = buildPath(top, "pkg", "src");
    mkdirRecurse(buildPath(lib, "sub", "deep"));
    write(buildPath(lib, "a.d"), "module a;");
    write(buildPath(lib, "sub", "b.d"), "module b;");
    write(buildPath(lib, "sub", "deep", "c.d"), "module c;");
    // Each directory's times set back, so any change after moves them on a
    // file system with coarse timestamps too.
    void settle()
    {
        const past = SysTime.fromUnixTime(1_000_000_000);
        foreach (d; dirEntries(top, SpanMode.breadth))
            if (d.isDir && !d.isSymlink)
                setTimes(d.name, past, past);
        setTimes(top, SysTime.fromUnixTime(1_000_000_000), SysTime.fromUnixTime(1_000_000_000));
    }
    settle();
    // The walk, and whether every directory it rests on still holds.
    bool holds(const WalkedDirectory[] walked)
    {
        auto tree = rootedTree([top]);
        auto stats = new Stat[walked.length];
        auto found = new bool[walked.length];
        tree.identifyDirectories(walked.map!(w => w.path).array, stats, found);
        foreach (i, ref w; walked)
            if (!found[i] || stats[i].inode != w.stat.inode || stats[i].device != w.stat.device
                    || !w.ancestor && (stats[i].mtimeNs != w.stat.mtimeNs || stats[i].ctimeNs != w.stat.ctimeNs
                    || stats[i].size != w.stat.size))
                return false;
        return true;
    }
    WalkedDirectory[] walk()
    {
        auto tree = rootedTree([top]);
        ubyte[32] digest;
        WalkedDirectory[] walked;
        assert(tree.walkIdentified(lib, ["*.d"], digest, walked));
        // The digest is the listing entry's.
        auto again = rootedTree([top]);
        cast(void) again.files(lib, ["*.d"]);
        assert(again.reads.entries[$ - 1].kind == ReadKind.listing && again.reads.entries[$ - 1].digest == digest);
        return walked;
    }
    auto walked = walk();
    assert(walked.map!(w => w.path[top.length .. $] ~ (w.ancestor ? " above" : "")).array
        == [" above", "/pkg above", "/pkg/src", "/pkg/src/sub", "/pkg/src/sub/deep"], walked.text);
    assert(holds(walked), "nothing changed");

    write(buildPath(lib, "sub", "b.d"), "module b; // edited");
    assert(holds(walked), "a file's contents are no part of its directory's identity");

    // Each change that could change the listing, deep and shallow.
    void changes(string what, void delegate() change)
    {
        settle();
        walked = walk();
        change();
        assert(!holds(walked), what);
    }
    changes("a file added two levels down", { write(buildPath(lib, "sub", "deep", "d.d"), ""); });
    changes("a file removed", { remove(buildPath(lib, "sub", "deep", "d.d")); });
    changes("a file renamed", { rename(buildPath(lib, "sub", "b.d"), buildPath(lib, "sub", "b2.d")); });
    changes("a hidden file added", { write(buildPath(lib, ".x.d"), ""); });
    changes("a directory replaced by a link to a copy", {
        rename(buildPath(lib, "sub", "deep"), buildPath(top, "deep-copy"));
        symlink(buildPath(top, "deep-copy"), buildPath(lib, "sub", "deep"));
    });
    // Each walk now meets the link: listed again.
    ubyte[32] digest;
    WalkedDirectory[] none;
    assert(!rootedTree([top]).walkIdentified(lib, ["*.d"], digest, none), "a link beneath the listing");
    remove(buildPath(lib, "sub", "deep"));
    rename(buildPath(top, "deep-copy"), buildPath(lib, "sub", "deep"));
    changes("the listed directory replaced", {
        rename(lib, buildPath(top, "pkg", "old"));
        mkdirRecurse(buildPath(lib, "sub", "deep"));
    });
    changes("a directory on the way down replaced by a link", {
        rename(buildPath(top, "pkg"), buildPath(top, "pkg2"));
        symlink("pkg2", buildPath(top, "pkg"));
    });
    assert(!rootedTree([top]).walkIdentified(lib, ["*.d"], digest, none), "a link on the way down");
}

/// `identifyEntries` reaches each path through directories and no link: a
/// link at the end is its own entry, one on the way is not reached, a path
/// after its own child is statted still, and the mount itself is found.
version (Posix) // links made on the file system
@("build_primitives.resolve.tree.identifyEntries")
@system
unittest
{
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, symlink, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const top = buildPath(tempDir, "tree-entries-" ~ thisProcessID.to!string);
    scope (exit)
        rmdirRecurse(top);
    mkdirRecurse(buildPath(top, "a", "b"));
    write(buildPath(top, "a", "b", "f.d"), "");
    symlink("b", buildPath(top, "a", "l"));
    auto tree = rootedTree([top]);
    const paths = [top, buildPath(top, "a", "b", "f.d"), buildPath(top, "a", "b"), buildPath(top, "a", "l"),
        buildPath(top, "a", "l", "f.d"), buildPath(top, "a", "none"), "/elsewhere/x"];
    auto stats = new Stat[paths.length];
    auto found = new bool[paths.length];
    tree.identifyEntries(paths, stats, found);
    assert(found == [true, true, true, true, false, false, false], found.text);
    assert(stats[0].kind == EntryKind.directory && stats[1].kind == EntryKind.regular);
    assert(stats[2].kind == EntryKind.directory && stats[2].hasIdentity, "a parent after its child");
    assert(stats[3].kind == EntryKind.symlink, "a link at the end is its own entry");
    tree.identifyDirectories(paths, stats, found);
    assert(found == [true, false, true, false, false, false, false], found.text);
}

/// A pipe that took a source file's place after it was looked up is refused,
/// not waited on: nobody may ever write to it.
version (Posix)
@("build_primitives.resolve.tree.pipeInPlace")
@system
unittest
{
    import core.sys.posix.sys.stat : mkfifo;
    import std.conv : octal, text;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.string : toStringz;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.event_horizon.sys : BlockingVfs;

    const top = buildPath(tempDir, text("tree-pipe-", thisProcessID));
    scope (exit)
        rmdirRecurse(top);
    mkdirRecurse(top);
    assert(mkfifo(buildPath(top, "a.d").toStringz, octal!600) == 0);
    auto root = openRoot!(Rights.readOnly)(new BlockingVfs, top, ambientAuthority());
    assert(!root.hasError);
    const(ubyte)[] bytes;
    assert(!VfsTree!BlockingVfs.readIn(root.value, "a.d", bytes));
}
