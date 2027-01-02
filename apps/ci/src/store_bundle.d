/**
Bundles: part of the build graph's store, carried from one CI job to another
(build-graph BGS14).

A CI runner starts with an empty store, so every test job compiled the whole
graph again although most pull requests reach a few packages. A bundle is the
part of the store a later job can use: the results of the compiles, archives
and generators a run used, the manifest lists that lead to them and the probe
blocks those name. `ci cache export` writes one as a plain directory, which
`ci/action-store.sh` keeps in the binary cache as a store path, signed and
garbage-collected as any other; `ci cache import` adds one to a store.

What is left out:

$(LIST
    * linked programs, which are large and relink in a fraction of a second;
    * test results, which only BGX3 and BGX4 may share;
    * everything private to a machine: the secret, the preimages, the leases,
the digest cache and the whole-run records.
)

Neither side trusts the other. An export takes only a result whose inputs
still hold the bytes its compile read, and an import takes only a result whose
outputs hash to its record. What a lookup then does with the entry is
unchanged: it derives the keys from the requesting tree itself.
*/
module store_bundle;

import std.algorithm.comparison : among;
import std.algorithm.searching : all, canFind, startsWith;
import std.conv : text;
import std.file : copy, dirEntries, exists, isDir, isFile, mkdirRecurse, read, readText, rename, rmdirRecurse,
    setAttributes, SpanMode, write;
import std.path : baseName, buildPath, dirName, isAbsolute, pathSplitter;
import std.process : thisProcessID;
import std.string : indexOf;

import sparkles.base.hash.blake3 : blake3;
import sparkles.build_primitives.store : layoutVersion, Manifest, manifestBound, manifestListText, parseManifestList,
    parseRecord, ResultRecord, StoreEntry;

/// The kinds of action a bundle carries, as task ids start.
private static immutable carriedKinds = ["compile:", "archive:", "generate:"];

/// What an export or an import did.
struct BundleReport
{
    size_t taken;    /// results carried over
    size_t present;  /// results the store already had (imports)
    size_t refused;  /// results left out: an input or an output does not match
    ulong bytes;     /// the carried results' output bytes
    string[] notes;  /// why each refused result was, the first few
}

private void refuse(ref BundleReport r, string why) @safe pure nothrow
{
    if (r.notes.length < 10)
        r.notes ~= why;
    ++r.refused;
}

/// The directory of this revision's layout beneath a store or a bundle.
string layoutDirectory(string root) @safe pure
    => buildPath(root, text("v", layoutVersion));

/// Whether `name` can be a key: 64 lowercase hexadecimal digits.
private bool isKey(scope const(char)[] name) @safe pure nothrow @nogc
{
    if (name.length != 64)
        return false;
    foreach (c; name)
        if (!(c >= '0' && c <= '9' || c >= 'a' && c <= 'f'))
            return false;
    return true;
}

/// Whether an output's path stays beneath its result's `out/`.
private bool isContained(string path) @safe pure
    => path.length && !path.isAbsolute && !path.canFind('\\') && path.pathSplitter.all!(p => p != ".." && p != ".");

/**
Writes to `bundle` the results of `store` (a layout directory) that `entries`
lists with a recency of `sinceNs` or later, with what leads to them.

`root` is the checkout they were built from. A compile whose sources do not
hold now the bytes it recorded reading is refused, so a file edited while the
run went on reaches no other machine. A result one of `bases` holds is left
out, as `present`: whoever imports this bundle imports those too.
*/
BundleReport exportBundle(string store, in StoreEntry[] entries, long sinceNs, string root, string bundle,
    in string[] bases = null) @system
{
    BundleReport report;
    const target = layoutDirectory(bundle);
    foreach (dir; ["results", "manifests", "probes"])
        mkdirRecurse(buildPath(target, dir));

    Manifest[][string] lists; // what leads to the exported results
    ubyte[32][string] digests; // the checkout's files, each hashed once
    bool holds(string path, in ubyte[32] digest)
    {
        // A generated input is another result; a store path cannot change.
        if (path.startsWith("$") || path.isAbsolute)
            return true;
        if (path !in digests)
        {
            const file = buildPath(root, path);
            digests[path] = file.exists && file.isFile ? blake3(cast(const(ubyte)[]) file.read) : ubyte[32].init;
        }
        return digests[path] == digest;
    }

    foreach (ref e; entries)
    {
        if (e.recency < sinceNs || !carriedKinds.canFind!(k => e.task.startsWith(k)))
            continue;
        if (bases.canFind!(b => carries(b, e.key)))
        {
            ++report.present;
            continue;
        }
        const from = buildPath(store, "results", e.key);
        ResultRecord record;
        if (!buildPath(from, "record").exists || !parseRecord(readText(buildPath(from, "record")), record))
            continue;
        // A failure may be its machine's, such as a full disk: it stays there.
        if (record.status != 0)
            continue;

        // A generator's declared key is its result key and it has no list.
        const list = buildPath(store, "manifests", record.declaredKey);
        string probes;
        if (list.exists)
        {
            string changed;
            bool led;
            Manifest leading;
            foreach (ref m; parseManifestList(readText(list)))
                if (m.resultKey == e.key)
                {
                    led = true;
                    foreach (ref f; m.files)
                        if (!holds(f.path, f.digest))
                            changed = f.path;
                    probes = m.probes;
                    leading = m;
                }
            if (!led || changed.length)
            {
                report.refuse(text(e.task, ": ", led ? changed ~ " changed since the compile read it"
                        : "no manifest leads to its result"));
                continue;
            }
            lists[record.declaredKey] ~= leading;
        }
        else if (record.declaredKey != e.key)
        {
            report.refuse(e.task ~ ": its manifest list is gone");
            continue;
        }

        const to = buildPath(target, "results", e.key);
        foreach (ref o; record.outputs)
            copyOutput(buildPath(from, "out", o.path), buildPath(to, "out", o.path), o.executable);
        copy(buildPath(from, "record"), buildPath(to, "record"));
        if (probes.length && buildPath(store, "probes", probes).exists)
            copy(buildPath(store, "probes", probes), buildPath(target, "probes", probes));
        ++report.taken;
        report.bytes += e.bytes;
    }
    foreach (declared, list; lists)
        write(buildPath(target, "manifests", declared), manifestListText(list));
    return report;
}

// Whether an import of `bundle` gives the result `key`.
private bool carries(string bundle, string key) @system
{
    const path = buildPath(layoutDirectory(bundle), "results", key, "record");
    ResultRecord record;
    return path.exists && parseRecord(readText(path), record) && record.status == 0;
}

/**
Adds to `store` (a layout directory) each result of `bundle` it lacks whose
outputs hash to what its record says. A bundle of another layout adds nothing.
*/
BundleReport importBundle(string bundle, string store) @system
{
    import std.parallelism : parallel;

    BundleReport report;
    const source = layoutDirectory(bundle);
    if (!source.exists)
    {
        report.notes ~= text("the bundle holds no ", source.baseName, " layout");
        return report;
    }
    foreach (dir; ["results", "manifests", "probes", "staging"])
        mkdirRecurse(buildPath(store, dir));

    string[] keys;
    foreach (entry; dirEntries(buildPath(source, "results"), SpanMode.shallow))
        keys ~= entry.name.baseName;
    BundleReport[] each = new BundleReport[keys.length];
    foreach (i, key; parallel(keys, 1))
        each[i] = importResult(source, store, key);
    foreach (ref r; each)
    {
        report.taken += r.taken;
        report.present += r.present;
        report.refused += r.refused;
        report.bytes += r.bytes;
        if (report.notes.length < 10)
            report.notes ~= r.notes;
    }

    void place(string dir, string name, in char[] bytes)
    {
        const staged = buildPath(store, "staging", text("import-", thisProcessID, "-", name));
        write(staged, bytes);
        rename(staged, buildPath(store, dir, name));
    }

    // What leads to the results, after them: the probe blocks, whose name is
    // their digest, then the lists, which name the blocks.
    foreach (entry; dirEntries(buildPath(source, "probes"), SpanMode.shallow))
        if (entry.name.baseName.isKey && !buildPath(store, "probes", entry.name.baseName).exists)
            place("probes", entry.name.baseName, readText(entry.name));
    // Two bundles may lead from one declared key to different results, such as
    // a pull request's and its base's, so a list the store has gains what it
    // lacks, behind its own.
    foreach (entry; dirEntries(buildPath(source, "manifests"), SpanMode.shallow))
    {
        const name = entry.name.baseName;
        if (!name.isKey)
            continue;
        const path = buildPath(store, "manifests", name);
        Manifest[] list = path.exists ? parseManifestList(readText(path)) : null;
        const had = list.length;
        foreach (m; parseManifestList(readText(entry.name)))
            if (list.length < manifestBound && !list.canFind!(x => x.resultKey == m.resultKey))
                list ~= m;
        if (list.length > had)
            place("manifests", name, manifestListText(list));
    }
    return report;
}

// One result of `importBundle`, staged beside the store and renamed into it
// whole, as a publication is (BGS2).
private BundleReport importResult(string source, string store, string key) @system
{
    BundleReport report;
    if (buildPath(store, "results", key).exists)
    {
        ++report.present;
        return report;
    }
    const from = buildPath(source, "results", key);
    ResultRecord record;
    if (!key.isKey || !buildPath(from, "record").exists
            || !parseRecord(readText(buildPath(from, "record")), record) || record.resultKey != key)
    {
        report.refuse(key ~ ": no valid record");
        return report;
    }
    if (!carriedKinds.canFind!(k => record.task.startsWith(k)))
    {
        report.refuse(record.task ~ ": not a kind a bundle carries");
        return report;
    }
    if (record.status != 0)
    {
        report.refuse(record.task ~ ": a failure, which a bundle does not carry");
        return report;
    }
    const staged = buildPath(store, "staging", text("import-", thisProcessID, "-", key));
    scope (exit)
        if (staged.exists)
            rmdirRecurse(staged);
    mkdirRecurse(buildPath(staged, "out"));
    foreach (ref o; record.outputs)
    {
        const file = buildPath(from, "out", o.path);
        if (!o.path.isContained || !file.exists || !file.isFile)
        {
            report.refuse(text(record.task, ": output ", o.path, " is missing"));
            return report;
        }
        const bytes = cast(const(ubyte)[]) file.read;
        if (bytes.length != o.size || blake3(bytes) != o.digest)
        {
            report.refuse(text(record.task, ": output ", o.path, " does not match its record"));
            return report;
        }
        copyOutput(file, buildPath(staged, "out", o.path), o.executable);
        report.bytes += o.size;
    }
    copyOutput(buildPath(from, "record"), buildPath(staged, "record"), false);
    rename(staged, buildPath(store, "results", key));
    ++report.taken;
    return report;
}

// Copies one file, making its directory, with the mode the store gives it
// (a Nix store path's files are read-only, and its times are all one).
private void copyOutput(string from, string to, bool executable) @system
{
    import std.conv : octal;
    import std.datetime.systime : Clock;
    import std.file : setTimes;
    import std.typecons : No;

    mkdirRecurse(to.dirName);
    copy(from, to, No.preserveAttributes);
    version (Posix)
        setAttributes(to, executable ? octal!755 : octal!644);
    const now = Clock.currTime;
    setTimes(to, now, now);
}

version (unittest)
{
    import std.file : deleteme;

    import sparkles.build_primitives.store : hexOf, ManifestEntry, manifestListText, OutputRecord, resultKey;

    /// A store holding one compile of `a.d` and one link, and the checkout.
    private struct Fixture
    {
        string dir, store, root, key, declared;
        StoreEntry[] entries;

        this(string name)
        {
            dir = deleteme ~ "-bundle-" ~ name;
            store = buildPath(dir, "store");
            root = buildPath(dir, "root");
            mkdirRecurse(root);
            write(buildPath(root, "a.d"), "module a;");
            declared = hexOf(blake3(cast(const(ubyte)[]) "declared"));
            Manifest m = Manifest([ManifestEntry("a.d", blake3(cast(const(ubyte)[]) "module a;"))]);
            m.resultKey = resultKey(declared, m);
            key = m.resultKey;
            mkdirRecurse(buildPath(store, "manifests"));
            write(buildPath(store, "manifests", declared), manifestListText([m]));
            add(key, declared, "compile:a:library", "object", 100);
            const linked = hexOf(blake3(cast(const(ubyte)[]) "linked"));
            add(linked, linked, "link:a:test-root", "program", 100);
        }

        void add(string key, string declared, string task, string bytes, long recency, int status = 0)
        {
            const out_ = buildPath(store, "results", key, "out");
            mkdirRecurse(out_);
            write(buildPath(out_, "a.o"), bytes);
            const record = ResultRecord(task, "tools", declared, key, status,
                [OutputRecord("a.o", bytes.length, false, blake3(cast(const(ubyte)[]) bytes))]);
            write(buildPath(store, "results", key, "record"), record.text);
            entries ~= StoreEntry(key, task, "tools", bytes.length, recency);
        }

        string bundle() const => buildPath(dir, "bundle");
        string other() const => buildPath(dir, "other");
        ~this()
        {
            if (dir.length && dir.exists)
                rmdirRecurse(dir);
        }
    }
}

/// A run's compiles go over whole, with the list that leads to them; its links do not.
@("store_bundle.roundTrip")
@system unittest
{
    auto f = Fixture("roundTrip");
    const sent = exportBundle(f.store, f.entries, 100, f.root, f.bundle);
    assert(sent.taken == 1 && sent.refused == 0, sent.text);

    const got = importBundle(f.bundle, f.other);
    assert(got.taken == 1 && got.refused == 0, got.text);
    assert(readText(buildPath(f.other, "results", f.key, "out", "a.o")) == "object");
    assert(readText(buildPath(f.other, "manifests", f.declared)) == readText(buildPath(f.store, "manifests", f.declared)));
    assert(dirEntries(buildPath(f.other, "staging"), SpanMode.shallow).empty);

    const again = importBundle(f.bundle, f.other);
    assert(again.taken == 0 && again.present == 1, again.text);
}

/// BGS14: a result a base bundle holds is not carried twice.
@("store_bundle.export.leavesOutWhatABaseHolds")
@system unittest
{
    auto f = Fixture("base");
    exportBundle(f.store, f.entries, 0, f.root, f.bundle);
    const r = exportBundle(f.store, f.entries, 0, f.root, f.bundle ~ "-2", [f.bundle]);
    assert(r.taken == 0 && r.present == 1, r.text);
}

/// BGS14: bundles that lead from one declared key to two results both count.
@("store_bundle.import.mergesManifestLists")
@system unittest
{
    auto f = Fixture("merge");
    auto g = Fixture("merge-2");
    write(buildPath(g.root, "a.d"), "module other;");
    Manifest m = Manifest([ManifestEntry("a.d", blake3(cast(const(ubyte)[]) "module other;"))]);
    m.resultKey = resultKey(g.declared, m);
    write(buildPath(g.store, "manifests", g.declared), manifestListText([m]));
    g.add(m.resultKey, g.declared, "compile:a:library", "another", 100);
    assert(f.declared == g.declared && f.key != m.resultKey);

    exportBundle(f.store, f.entries, 0, f.root, f.bundle);
    exportBundle(g.store, g.entries, 0, g.root, g.bundle);
    importBundle(f.bundle, f.other);
    importBundle(g.bundle, f.other);
    const list = parseManifestList(readText(buildPath(f.other, "manifests", f.declared)));
    assert(list.length == 2 && list[0].resultKey == f.key && list[1].resultKey == m.resultKey, list.text);
}

/// A result no later than the run is not the run's.
@("store_bundle.export.leavesWhatTheRunDidNotUse")
@system unittest
{
    auto f = Fixture("unused");
    assert(exportBundle(f.store, f.entries, 101, f.root, f.bundle).taken == 0);
}

/// BGS14: a source that no longer holds what the compile read keeps its result home.
@("store_bundle.export.refusesAChangedInput")
@system unittest
{
    auto f = Fixture("changed");
    write(buildPath(f.root, "a.d"), "module b;");
    const r = exportBundle(f.store, f.entries, 0, f.root, f.bundle);
    assert(r.taken == 0 && r.refused == 1 && r.notes[0].canFind("a.d changed"), r.text);
}

/// BGS14: an output that is not what its record says never enters the store.
@("store_bundle.import.refusesAnAlteredOutput")
@system unittest
{
    auto f = Fixture("altered");
    exportBundle(f.store, f.entries, 0, f.root, f.bundle);
    write(buildPath(layoutDirectory(f.bundle), "results", f.key, "out", "a.o"), "abject");
    const r = importBundle(f.bundle, f.other);
    assert(r.taken == 0 && r.refused == 1 && r.notes[0].canFind("does not match"), r.text);
    assert(!buildPath(f.other, "results", f.key).exists);
}

/// BGS14: a failed compile neither leaves its machine nor enters another.
@("store_bundle.failuresStayHome")
@system unittest
{
    auto f = Fixture("failure");
    f.entries = null;
    f.add(f.key, f.declared, "compile:a:library", "object", 100, 1);
    assert(exportBundle(f.store, f.entries, 0, f.root, f.bundle).taken == 0);
    assert(!buildPath(layoutDirectory(f.bundle), "results", f.key).exists);

    // A bundle of an older `ci`, which carried them.
    f.add(f.key, f.declared, "compile:a:library", "object", 100, 0);
    exportBundle(f.store, f.entries, 0, f.root, f.bundle);
    f.add(f.key, f.declared, "compile:a:library", "object", 100, 1);
    copy(buildPath(f.store, "results", f.key, "record"),
        buildPath(layoutDirectory(f.bundle), "results", f.key, "record"));
    const r = importBundle(f.bundle, f.other);
    assert(r.taken == 0 && r.refused == 1 && r.notes[0].canFind("a failure"), r.text);
}

/// An output path that leaves its result is refused.
@("store_bundle.isContained")
@safe pure unittest
{
    assert("a.o".isContained && "sub/a.o".isContained);
    assert(!"".isContained && !"/etc/passwd".isContained && !"../record".isContained && !"a/../../b".isContained);
}

/// A bundle of another layout adds nothing and says so.
@("store_bundle.import.ignoresAnotherLayout")
@system unittest
{
    auto f = Fixture("layout");
    mkdirRecurse(buildPath(f.bundle, "v1"));
    const r = importBundle(f.bundle, f.other);
    assert(r.taken == 0 && r.refused == 0 && r.notes.length == 1);
}
