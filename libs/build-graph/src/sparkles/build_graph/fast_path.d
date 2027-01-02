/**
The whole-run record (build-graph SPEC BGS12): what a run that reused every
keyed action from the store read to decide so, and the result each action
was served. A later run of the same plan and selection checks every fact in
it; when all still hold, every keyed action takes its recorded result
without building a key or looking anything up, and otherwise the run looks
every action up as usual.

A fact names one thing a key or a lookup rested on, and how to tell it is
unchanged: a worktree file by its identity, or by its content's digest when
its times were too recent to vouch for it (BGK5); whether a path exists; a
directory a listing or a tree walk read, by its identity, or, when that
cannot vouch for it, by the names and kinds of its entries; a
store entry, list or block by its identity, or its absence.

The record is text, one line per header field, hit or fact, its fields
separated by tabs, after a line holding the BLAKE3 digest of the rest. A
record that does not parse, or names a field it does not know, is no
record.
*/
module sparkles.build_graph.fast_path;

import sparkles.base.vfs.types : EntryKind, Stat;

/// The record's format: a record in another is no record.
/// 8: hits recorded under the declaration check that includes the declared
/// key (codex review 20, on finding 8); a record of 7 was checked without it.
/// 9: hits on results of the store's format 8, whose diagnostics are a
/// transcript; a record of 8 named format-7 results, whose are not, and a
/// run of either format serves only its own (agy review 29).
/// 10: hits on results of the store's format 9; a record of 9 may name
/// format-8 results, whose library names a format-9 run does not trust
/// (codex review 31, finding 9).
/// 11: hits on results of the store's format 10, whose library names say
/// their reader (codex review 32, blocker 1).
enum uint fastRecordFormat = 11;

/// A keyed action the record served from the store.
struct FastHit
{
    string task;          ///
    string declared;      /// its declared key (BGK1)
    string result;        /// the result key it was served (BGK2)
    string outputsDigest; /// its result's outputs digest, which its consumers' keys hold
    /// BGP7: the digest of the action as planned, which its key rests on
    /// besides its facts; another action under the same id is not served.
    string action;
    /// BGP7: the facts its key and lookup rested on, as indices into the
    /// record's; it is served while they hold and its producers are served.
    size_t[] facts;
    /// BGP7: the groups of facts it rests on, as indices into the record's:
    /// each a path its key or lookup consulted, with every fact beneath it.
    size_t[] groups;
    /// BGP7: what of directories' listings its lookup rested on: nothing, the
    /// probe block of this digest (BGK2), or `-`, what no block holds.
    string probes;
}

/// What a fact says, and so how it is checked.
enum FactKind : ubyte
{
    file,      /// a worktree file, unchanged by its identity
    hash,      /// a file whose content has `digest`, read again
    unread,    /// a file that could not be read
    present,   /// whether a path exists, as a stat of it says
    dir,       /// a listed directory, unchanged by its identity
    entries,   /// a listed directory whose entries, by name and kind, have `digest`, listed again
    tree,      /// a directory a tree walk read, unchanged by its identity
    treeEntries, /// ditto, whose entries, by name and kind, have `digest`, listed again
    treeGone,  /// a directory a tree walk could not open
    store,     /// a store path, unchanged by its identity
    storeGone, /// a store path that is missing
}

/// Which root a fact's path lies beneath.
enum FactRoot : char
{
    worktree = 'w', /// relative to the worktree
    system = '/',   /// absolute
    store = 's',    /// relative to the store's layout directory
}

/// One thing a run's keys or lookups rested on.
struct Fact
{
    FactKind kind;   ///
    FactRoot root;   ///
    string path;     ///
    /// For `file`, `hash` and `unread` in the worktree: the path its links
    /// lead to, as the run resolved it; the path itself when it crosses none.
    string target;
    bool exists;     /// `present`: whether it existed; `store`: whether `digest` is its content's
    EntryKind entry; /// `store`, `present`: its kind
    ulong device;    ///
    ulong inode;     ///
    ulong size;      /// `file`, `store`
    long mtime;      ///
    long ctime;      ///
    ubyte[32] digest; /// `hash`, a directory's entries', a parsed store file's

    /// Whether the fact is its file's bytes, whatever file holds them: a
    /// store file a lookup parsed whole, which rests on nothing else of it
    /// (a probe block, written again by each compile that names it; an
    /// action's list of manifests, written again by a hit).
    bool byContent() const @safe pure nothrow @nogc
    {
        static bool beneath(string p, string dir) @safe pure nothrow @nogc
            => p.length > dir.length && p[0 .. dir.length] == dir;

        return kind == FactKind.store && exists && (beneath(path, "probes/") || beneath(path, "manifests/"));
    }

    /// The fact's key among a run's facts: one per kind, root and path.
    string key() const @safe pure nothrow => [cast(char)('a' + kind), cast(char) root] ~ path;

    /// Whether `st` is the identity this fact recorded.
    bool sameIdentity(const ref Stat st, bool withSize) const @safe pure nothrow @nogc
        => st.hasIdentity && st.hasMtime && st.hasCtime && !st.ctimeSettable && st.device == device
            && st.inode == inode && st.mtimeNs == mtime && st.ctimeNs == ctime && (!withSize || st.size == size);

    /// A fact of `kind` recording `st`'s identity.
    static Fact identified(FactKind kind, FactRoot root, string path, const ref Stat st) @safe pure nothrow
    {
        Fact f = Fact(kind, root, path);
        f.entry = st.kind;
        f.device = st.device;
        f.inode = st.inode;
        f.size = st.size;
        f.mtime = st.mtimeNs;
        f.ctime = st.ctimeNs;
        return f;
    }
}

/// The record of a run that reused every keyed action (BGS12).
struct FastRecord
{
    string key;       /// the plan and selection it answers (`RunLayout.fastPath`)
    string toolchain; /// the run's toolchain identity (§8)
    string root;      /// the worktree
    string cache;     /// the cache directory
    string secret;    /// the digest of the store's secret (BGS8), as hex
    string plan;      /// BGP7: the contents of the plan it was made under; another compares each action
    FastHit[] hits;   ///
    Fact[] facts;     ///
    /// BGP7: groups of facts, each as indices into `facts`, shared by hits.
    size_t[][] groups;
    /// BGP7: the facts every hit rests on, as indices into `facts`.
    size_t[] global;

    /// The record's text: its format, the digest of the rest, then the rest.
    string text() const @safe
    {
        import std.array : appender;
        import std.conv : to;
        import sparkles.base.hash.blake3 : blake3;
        import sparkles.build_graph.store : hexOf;

        auto b = appender!string;
        b.reserve(256 * (facts.length + hits.length) + 1024);
        void field(scope const(char)[] s)
        {
            b ~= '\t';
            b ~= s;
        }
        foreach (pair; [["key", key], ["toolchain", toolchain], ["root", root], ["cache", cache], ["secret", secret],
            ["plan", plan]])
        {
            b ~= pair[0];
            field(pair[1]);
            b ~= '\n';
        }
        void list(const size_t[] xs)
        {
            b ~= '\t';
            foreach (k, i; xs)
            {
                if (k)
                    b ~= ',';
                b ~= i.to!string;
            }
        }
        b ~= "global";
        list(global);
        b ~= '\n';
        foreach (ref g; groups)
        {
            b ~= "group";
            list(g);
            b ~= '\n';
        }
        foreach (ref h; hits)
        {
            b ~= "hit";
            foreach (s; [h.task, h.declared, h.result, h.outputsDigest, h.action])
                field(s);
            list(h.facts);
            list(h.groups);
            field(h.probes);
            b ~= '\n';
        }
        foreach (ref f; facts)
        {
            b ~= f.kind.to!string;
            field([cast(char) f.root]);
            field(f.path);
            field(f.target);
            field(f.exists ? "1" : "0");
            field(f.entry.to!string);
            field(f.device.to!string);
            field(f.inode.to!string);
            field(f.size.to!string);
            field(f.mtime.to!string);
            field(f.ctime.to!string);
            field(hexOf(f.digest[]));
            b ~= '\n';
        }
        const body = b[];
        return "sparkles-fast-path " ~ fastRecordFormat.to!string ~ "\n" ~ hexOf(blake3(body)[]) ~ "\n" ~ body;
    }
}

/// Whether every path and value `r` holds can be written in its text: none
/// holds a tab or a line break.
bool writable(const ref FastRecord r) @safe pure nothrow
{
    static bool plain(scope const(char)[] s) @safe pure nothrow @nogc
    {
        foreach (c; s)
            if (c == '\t' || c == '\n' || c == '\r')
                return false;
        return true;
    }
    foreach (s; [r.key, r.toolchain, r.root, r.cache, r.secret, r.plan])
        if (!plain(s))
            return false;
    foreach (ref h; r.hits)
        if (!plain(h.task) || !plain(h.declared) || !plain(h.result) || !plain(h.outputsDigest) || !plain(h.action)
                || !plain(h.probes))
            return false;
    foreach (ref f; r.facts)
        if (!plain(f.path) || !plain(f.target))
            return false;
    return true;
}

/// Parses a record's text; false for another format, a digest that does
/// not match, or any line it does not know. Without `lists`, the facts and
/// groups each hit rests on, and the groups, are left empty: a run all of whose
/// facts hold asks for none.
bool parseFastRecord(string source, out FastRecord r, bool lists = true) @safe
{
    import std.algorithm.iteration : splitter;
    import std.conv : ConvException, to;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_graph.store : hexOf, parseHex;

    enum magic = "sparkles-fast-path ";
    size_t first = 0;
    while (first < source.length && source[first] != '\n')
        ++first;
    if (first >= source.length || source[0 .. first] != magic ~ fastRecordFormat.to!string)
        return false;
    const digestEnd = first + 1 + 64;
    if (source.length <= digestEnd || source[digestEnd] != '\n')
        return false;
    const body = source[digestEnd + 1 .. $];
    if (source[first + 1 .. digestEnd] != hexOf(blake3(body)[]))
        return false;
    string[12] fields;
    try
    {
        foreach (line; body.splitter('\n'))
        {
            if (!line.length)
                continue;
            size_t n;
            foreach (f; line.splitter('\t'))
            {
                if (n == fields.length)
                    return false;
                fields[n++] = f;
            }
            const name = fields[0];
            if (n == 2 && (name == "key" || name == "toolchain" || name == "root" || name == "cache"
                    || name == "secret" || name == "plan"))
            {
                final switch (name)
                {
                case "key": r.key = fields[1]; break;
                case "toolchain": r.toolchain = fields[1]; break;
                case "root": r.root = fields[1]; break;
                case "cache": r.cache = fields[1]; break;
                case "secret": r.secret = fields[1]; break;
                case "plan": r.plan = fields[1]; break;
                }
                continue;
            }
            static size_t[] indices(string s)
            {
                size_t[] xs;
                if (s.length)
                    foreach (i; s.splitter(','))
                        xs ~= i.to!size_t;
                return xs;
            }
            if (name == "global")
            {
                if (n != 2)
                    return false;
                r.global = indices(fields[1]);
                continue;
            }
            if (name == "group")
            {
                if (n != 2)
                    return false;
                if (lists)
                    r.groups ~= indices(fields[1]);
                continue;
            }
            if (name == "hit")
            {
                if (n != 9)
                    return false;
                auto h = FastHit(fields[1], fields[2], fields[3], fields[4], fields[5]);
                if (lists)
                {
                    h.facts = indices(fields[6]);
                    h.groups = indices(fields[7]);
                }
                h.probes = fields[8];
                r.hits ~= h;
                continue;
            }
            if (n != 12 || fields[1].length != 1)
                return false;
            Fact f;
            f.kind = fields[0].to!FactKind;
            const root = fields[1][0];
            if (root != FactRoot.worktree && root != FactRoot.system && root != FactRoot.store)
                return false;
            f.root = cast(FactRoot) root;
            f.path = fields[2];
            f.target = fields[3];
            if (fields[4] != "0" && fields[4] != "1")
                return false;
            f.exists = fields[4] == "1";
            f.entry = fields[5].to!EntryKind;
            f.device = fields[6].to!ulong;
            f.inode = fields[7].to!ulong;
            f.size = fields[8].to!ulong;
            f.mtime = fields[9].to!long;
            f.ctime = fields[10].to!long;
            if (!parseHex(fields[11], f.digest))
                return false;
            r.facts ~= f;
        }
    }
    catch (ConvException)
        return false;
    foreach (ref h; r.hits)
    {
        foreach (i; h.facts)
            if (i >= r.facts.length)
                return false;
        foreach (g; h.groups)
            if (g >= r.groups.length)
                return false;
    }
    foreach (i; r.global)
        if (i >= r.facts.length)
            return false;
    foreach (ref g; r.groups)
        foreach (i; g)
            if (i >= r.facts.length)
                return false;
    return r.key.length && r.secret.length;
}

/// A record reads back as written; a flipped byte, another format or an
/// unknown line is no record.
@("build_graph.fast_path.roundTrips")
@safe unittest
{
    import sparkles.base.hash.blake3 : blake3;

    FastRecord r;
    r.key = "k";
    r.toolchain = "ldc 1.42 abc";
    r.root = "/w";
    r.cache = "/c";
    r.secret = "00ff";
    r.plan = "p";
    r.global = [1];
    r.groups = [[1, 2], []];
    r.hits = [FastHit("compile:a:library:ldc:abc", "d1", "r1", "o1", "a1", [0, 2], [1], "b1"), FastHit("link:b", "d2", "r2", "o2")];
    Stat st;
    st.kind = EntryKind.regular;
    st.device = 7;
    st.inode = 9;
    st.size = 3;
    st.mtimeNs = 1;
    st.ctimeNs = 2;
    st.hasIdentity = st.hasMtime = st.hasCtime = true;
    r.facts = [Fact.identified(FactKind.file, FactRoot.worktree, "a b/c.d", st)];
    r.facts[0].target = "a b/c.d";
    Fact h = Fact(FactKind.hash, FactRoot.system, "/etc/x");
    h.digest = blake3("x");
    r.facts ~= h;
    r.facts ~= Fact(FactKind.present, FactRoot.worktree, "gone", exists: true);
    assert(writable(r));
    const text_ = r.text;
    FastRecord back;
    assert(parseFastRecord(text_, back));
    assert(back.key == "k" && back.toolchain == r.toolchain && back.hits == r.hits && back.plan == "p"
        && back.groups == r.groups && back.global == r.global);
    assert(back.facts.length == 3 && back.facts[0].sameIdentity(st, true) && back.facts[0].path == "a b/c.d");
    assert(back.facts[1].digest == blake3("x") && back.facts[2].exists);

    auto flipped = text_.dup;
    flipped[$ - 2] = flipped[$ - 2] == '0' ? '1' : '0';
    assert(!parseFastRecord(flipped.idup, back), "a digest that does not match");
    {
        import std.conv : to;

        const rest = text_[("sparkles-fast-path " ~ fastRecordFormat.to!string).length .. $];
        assert(!parseFastRecord("sparkles-fast-path 0" ~ rest, back));
        // A record of format 9 may name format-8 results (codex review 31,
        // finding 9).
        assert(!parseFastRecord("sparkles-fast-path 9" ~ rest, back), "a format-9 record was read");
        assert(!parseFastRecord("sparkles-fast-path 10" ~ rest, back), "a format-10 record was read");
    }
    r.facts[0].path = "tab\there";
    assert(!writable(r));
}

/// The digest of a directory's entries, as an `entries` or `treeEntries`
/// fact holds it: by name, each name with its length and then its kind, so
/// no two sets of entries share one, and an entry that became another kind
/// changes it.
ubyte[32] entriesDigest(const EntryKind[string] kinds) @safe
{
    import std.algorithm.sorting : sort;
    import std.conv : to;
    import sparkles.base.hash.blake3 : blake3;

    auto names = kinds.keys.sort.release;
    string s;
    foreach (n; names)
        s ~= n.length.to!string ~ ":" ~ n ~ " " ~ kinds[n].to!string ~ "\n";
    return blake3(s);
}

/// An entry that became a directory under the same name changes the digest.
@("build_graph.fast_path.entriesDigest")
@safe unittest
{
    const EntryKind[string] file = ["b": EntryKind.regular, "a": EntryKind.directory];
    const EntryKind[string] dir = ["b": EntryKind.directory, "a": EntryKind.directory];
    const EntryKind[string] joined = ["a\n0:b": EntryKind.directory];
    assert(entriesDigest(file) != entriesDigest(dir));
    assert(entriesDigest(file) != entriesDigest(joined));
    assert(entriesDigest(file) == entriesDigest(["a": EntryKind.directory, "b": EntryKind.regular]));
}
