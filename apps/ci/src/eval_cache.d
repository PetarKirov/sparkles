/++
The plan's evaluation cache (pipeline CPD13, version 1): the Nix targets'
evaluation is reused when nothing it read has changed.

An entry is keyed by what no read can show: the evaluator program (its store
path pins the Nix build), the targets as configured, and `flake.lock`. It
records every read the evaluation made, as the patched Nix's hook reported
it, and a fingerprint of what those reads saw. A later plan recomputes the
fingerprint from the repository as it is; equal fingerprints reuse the
evaluation, anything else evaluates again and replaces the entry.

Reads are classified by their path:

- under the repository: the flake's own source, fingerprinted from git's
    index, as a `git+file` flake sees it (a file modified in the work tree
    is hashed afresh);
- `«…»` or `/nix/store/…`: a locked input or an immutable store path, which
    `flake.lock` and the Nix build already pin, so they are not
    fingerprinted;
- any other absolute path: a host file (a user's nixpkgs config),
    fingerprinted from the file system.

Version 1 keeps one union of reads for the whole evaluation, so a change to
any file it read evaluates everything again.
+/
module eval_cache;

import std.algorithm.iteration : filter, map;
import std.algorithm.searching : startsWith;
import std.algorithm.sorting : sort;
import std.array : array, join, split;
import std.digest : toHexString;
import std.digest.sha : sha256Of, SHA256;
import std.format : format;
import std.string : lineSplitter;

/// One recorded read: its kind and its path, relative to the repository for
/// the flake's own source, absolute for a host file.
struct Read
{
    string op; ///
    string path; ///
    bool host; /// A host file outside the repository.
}

/**
The reads of a `nix-eval --reads` file worth fingerprinting, deduplicated
and sorted. Its first line names the flake's store copy, whose paths count
as the repository's too.
*/
Read[] classifyReads(string text, string repoRoot) @safe pure
{
    string self;
    Read[] reads;
    foreach (line; text.lineSplitter)
    {
        const f = line.split("\t");
        if (f.length != 2)
            continue;
        if (f[0] == "self")
        {
            self = f[1];
            continue;
        }
        const path = f[1];
        string rel;
        bool inRepo = relativeTo(path, repoRoot, rel) || (self.length && relativeTo(path, self, rel));
        if (inRepo)
            reads ~= Read(f[0], rel, false);
        else if (path.startsWith("«") || path.startsWith("/nix/store/"))
            continue;
        else
            reads ~= Read(f[0], path, true);
    }
    reads.sort!((a, b) => a.path < b.path || (a.path == b.path && a.op < b.op));
    Read[] unique;
    foreach (r; reads)
        if (!unique.length || unique[$ - 1] != r)
            unique ~= r;
    return unique;
}

private bool relativeTo(string path, string root, out string rel) @safe pure nothrow
{
    if (path == root)
    {
        rel = "";
        return true;
    }
    if (path.length > root.length && path.startsWith(root) && path[root.length] == '/')
    {
        rel = path[root.length + 1 .. $];
        return true;
    }
    return false;
}

///
@("evalCache.classifyReads.kinds")
@safe pure
unittest
{
    enum text = "self\t/nix/store/aaa-source\n"
        ~ "file\t/repo/flake.nix\n"
        ~ "file\t/repo/flake.nix\n"
        ~ "tree\t/nix/store/aaa-source/libs/base\n"
        ~ "file\t«github:NixOS/nixpkgs/abc»/lib/default.nix\n"
        ~ "lstat\t/nix/store/bbb-dep/x\n"
        ~ "lstat\t/etc/nix/nixpkgs-config.nix\n"
        ~ "readdir\t/repo\n";
    const r = classifyReads(text, "/repo");
    assert(r == [Read("readdir", "", false), Read("lstat", "/etc/nix/nixpkgs-config.nix", true),
        Read("file", "flake.nix", false), Read("tree", "libs/base", false)]);
}

/// What the repository's git index says: each tracked path's blob id, with
/// files modified in the work tree hashed afresh.
struct Tracked
{
    string[string] blobOf; /// Tracked path → its content id.
    string[] paths; /// Every tracked path, sorted.
}

/**
The fingerprint of `reads` against `tracked` and the host files (`hostState`
answers for those): a SHA-256 over one line per read.

- `file`, `lstat`, `exists`, `readlink` of a tracked path: its content id;
    of a directory holding tracked paths: `dir`; otherwise `absent`;
- `readdir`: the names directly beneath it, sorted;
- `tree`: every tracked path beneath it with its content id.
*/
string fingerprint(in Read[] reads, in Tracked tracked, scope string delegate(string) @safe hostState) @safe
{
    SHA256 h;
    h.start();
    foreach (r; reads)
    {
        string state;
        if (r.host)
            state = hostState(r.path);
        else if (r.op == "tree" || r.op == "readdir")
        {
            const prefix = r.path.length ? r.path ~ "/" : "";
            string[] entries;
            foreach (p; tracked.paths)
            {
                if (!p.startsWith(prefix))
                    continue;
                const rest = p[prefix.length .. $];
                if (r.op == "tree")
                    entries ~= rest ~ " " ~ tracked.blobOf[p];
                else
                {
                    const slash = rest.indexOfSlash;
                    const name = slash < 0 ? rest : rest[0 .. slash];
                    if (!entries.length || entries[$ - 1] != name)
                        entries ~= name;
                }
            }
            state = entries.join(",");
        }
        else if (auto blob = r.path in tracked.blobOf)
            state = *blob;
        else
        {
            const prefix = r.path.length ? r.path ~ "/" : "";
            bool dir;
            foreach (p; tracked.paths)
                if (p.startsWith(prefix))
                {
                    dir = true;
                    break;
                }
            state = dir ? "dir" : "absent";
        }
        h.put(cast(const(ubyte)[]) format("%s\t%s\t%s\n", r.op, r.path, state));
    }
    return toHexString(h.finish()).idup;
}

private ptrdiff_t indexOfSlash(string s) @safe pure nothrow @nogc
{
    foreach (i, c; s)
        if (c == '/')
            return i;
    return -1;
}

///
@("evalCache.fingerprint.changesWithWhatWasRead")
@safe
unittest
{
    Tracked t;
    t.blobOf = ["flake.nix": "f1", "libs/base/a.d": "a1", "libs/base/b.d": "b1", "libs/ui/c.d": "c1"];
    t.paths = t.blobOf.keys.sort.release;
    const reads = [Read("file", "flake.nix"), Read("tree", "libs/base"), Read("readdir", "libs")];
    string host(string) @safe => "absent";
    const before = fingerprint(reads, t, &host);

    Tracked unrelated = t;
    unrelated.blobOf = t.blobOf.dup;
    unrelated.blobOf["libs/ui/c.d"] = "c2";
    assert(fingerprint(reads, unrelated, &host) == before, "a file nothing read");

    Tracked inTree = t;
    inTree.blobOf = t.blobOf.dup;
    inTree.blobOf["libs/base/b.d"] = "b2";
    assert(fingerprint(reads, inTree, &host) != before, "a file in a tree it read");

    Tracked added = t;
    added.blobOf = t.blobOf.dup;
    added.blobOf["libs/net/d.d"] = "d1";
    added.paths = added.blobOf.keys.sort.release;
    assert(fingerprint(reads, added, &host) != before, "a new entry in a directory it listed");
}

/// The key of an evaluation: the evaluator, the targets and the lock file.
string cacheKey(string evaluatorRealPath, string targetsJson, string flakeLock) @safe pure
{
    return toHexString(sha256Of("sparkles-pipeline-eval-v1\n" ~ evaluatorRealPath ~ "\n" ~ targetsJson ~ "\n"
        ~ flakeLock)).idup;
}

// === The impure half ===

/// The repository's tracked paths and their content ids, as a `git+file`
/// flake sees them.
Tracked readTracked(string repoRoot) @trusted
{
    import sparkles.core_cli.process_utils : runCaptured;

    Tracked t;
    const listed = runCaptured(["git", "-C", repoRoot, "ls-files", "-s", "-z"]);
    foreach (entry; listed.stdout.split("\0"))
    {
        // "<mode> <blob> <stage>\t<path>"
        const tab = entry.indexOfTab;
        if (tab < 0)
            continue;
        const meta = entry[0 .. tab].split(" ");
        if (meta.length >= 2)
            t.blobOf[entry[tab + 1 .. $]] = meta[1];
    }
    const modified = runCaptured(["git", "-C", repoRoot, "diff", "--name-only", "-z"]);
    string[] changed = modified.stdout.split("\0").filter!(p => p.length > 0).array;
    if (changed.length)
    {
        const hashed = runCaptured(["git", "-C", repoRoot, "hash-object", "--"] ~ changed);
        foreach (i, line; hashed.stdout.split("\n").filter!(l => l.length > 0).array)
            if (i < changed.length)
                t.blobOf[changed[i]] = line;
    }
    t.paths = t.blobOf.keys.sort.release;
    return t;
}

private ptrdiff_t indexOfTab(string s) @safe pure nothrow @nogc
{
    foreach (i, c; s)
        if (c == '\t')
            return i;
    return -1;
}

/// A host file's state: `absent`, `dir`, or its content's SHA-256.
string hostFileState(string path) @trusted
{
    import std.file : exists, isDir, read;

    try
    {
        if (!exists(path))
            return "absent";
        if (isDir(path))
            return "dir";
        return toHexString(sha256Of(cast(const(ubyte)[]) read(path))).idup;
    }
    catch (Exception)
        return "unreadable";
}

/// Where the evaluation cache keeps its entries.
string cacheDirectory() @safe
{
    import std.path : buildPath;
    import std.process : environment;

    const home = environment.get("XDG_CACHE_HOME", buildPath(environment.get("HOME", "/tmp"), ".cache"));
    return buildPath(home, "sparkles", "pipeline-eval");
}

/// A cached evaluation whose reads still see what they saw, or null.
string lookup(string key, string repoRoot) @trusted
{
    import std.file : exists, readText;
    import std.json : parseJSON;
    import std.path : buildPath;

    const file = buildPath(cacheDirectory, key ~ ".json");
    if (!exists(file))
        return null;
    try
    {
        auto entry = parseJSON(readText(file));
        Read[] reads;
        foreach (r; entry["reads"].array)
            reads ~= Read(r[0].str, r[1].str, r[2].boolean);
        const now = fingerprint(reads, readTracked(repoRoot), (string p) @trusted => hostFileState(p));
        return now == entry["fingerprint"].str ? entry["evaluation"].str : null;
    }
    catch (Exception)
        return null;
}

/// Record `evaluation` and what it read under `key`; `tracked` is the index
/// as it was when the evaluation started.
void store(string key, in Tracked tracked, in Read[] reads, string evaluation) @trusted
{
    import std.file : mkdirRecurse, rename, write;
    import std.json : JSONValue;
    import std.path : buildPath;
    import std.process : thisProcessID;

    JSONValue[] list;
    foreach (r; reads)
        list ~= JSONValue([JSONValue(r.op), JSONValue(r.path), JSONValue(r.host)]);
    JSONValue entry = [
        "reads": JSONValue(list),
        "fingerprint": JSONValue(fingerprint(reads, tracked, (string p) @trusted => hostFileState(p))),
        "evaluation": JSONValue(evaluation),
    ];
    const dir = cacheDirectory;
    mkdirRecurse(dir);
    const tmp = buildPath(dir, format("%s.%d.tmp", key, thisProcessID));
    write(tmp, entry.toString);
    rename(tmp, buildPath(dir, key ~ ".json"));
}
