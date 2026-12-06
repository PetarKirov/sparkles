/**
Whether an edit to a D file can change a plan (build-graph SPEC BGP6).

Planning takes one thing from the D files a compile can reach, its
$(I closure): which of the version and debug identifiers its dependents pass
down any of them mentions. So a changed file leaves the plan as it was when
each closure it is in still holds the same files, when no identifier it began
or ceased to mention is one that is passed down anywhere in the plan, and when
nothing it says to the lints changed.

A closure's files are found from its source files, by following imports. With
each file a closure keeps the file that led to it. An import that leads to a
file already there adds none. One that is gone takes none away unless it is
the one by which its file was kept: every other file is still led to by
imports that are still there.
*/
module sparkles.build_graph.cutoff;

import sparkles.build_graph.summaries : ScanSummary;
import sparkles.d_source.mentions : ImportDecl;

/// A file no import led to: a source file, or one listed.
enum uint noParent = uint.max;

/// The files a compile can reach (`SourceScans.filesOf`).
struct PlanClosure
{
    string[] importPaths; /// the roots its imports are found under, in order
    uint[] files;         /// as indices into `PlanParts.files`
    uint[] parents;       /// the position in `files` of the file that led to each, or `noParent`
    /// Whether it holds every D file beneath its roots, as one of its files
    /// may import any by a `mixin`: no import adds one, then.
    bool everything;
    string key;           /// what names it among a plan's: its source files' and roots' digest
    uint[] texts;         /// the files beneath its string import roots, as indices into `PlanParts.files`
    string[] stringRoots; /// those roots
    uint[] linted;        /// the positions in `files` of those that may use `isVersion`
}

/// Which identifiers a closure mentions, and whether none may be pruned.
struct PlanFacts
{
    string key;       /// its closure's, after `g` when a generator fills a root, else after `-`
    uint[] versions;  /// as indices into `PlanParts.mentions`
    uint[] debugVersions; /// ditto
    string keepAll;   /// why nothing may be pruned, or null
}

/// The files beneath a root that planning listed.
struct PlanListing
{
    string root;     ///
    string patterns; /// the name patterns listed by, one space between
    uint[] files;    /// as indices into `PlanParts.files`
}

/// The modules beneath an import root, as planning listed it.
struct PlanRoot
{
    string root;    ///
    string[] names; /// sorted
    string[] files; /// each module's file
}

/// What a plan keeps of how it came of the D files it read.
struct PlanParts
{
    /// Whether the rest says all there is: a plan in the divergent mode
    /// (D13) reads more of each file.
    bool usable;
    string[] versions;      /// every version identifier passed down, sorted
    string[] debugVersions; /// and debug identifier
    string[] files;         /// every closure's files
    PlanClosure[] closures; ///
    PlanRoot[] roots;       /// every import root listed
    PlanListing[] listings; /// and every listing made
    PlanFacts[] facts;      /// of each closure
    string[] mentions;      /// the identifiers `facts` name
}

/// Whether the file at `path`, summarized as `before` when `parts` was made,
/// leaves the plan as it was, now that it is summarized as `after`.
bool leavesPlan(const ref PlanParts parts, string path, const ref ScanSummary before, const ref ScanSummary after)
    @safe
{
    import std.algorithm.searching : canFind, countUntil;

    if (!parts.usable || before.scan.moduleName != after.scan.moduleName
        || before.scan.declaresIsVersion != after.scan.declaresIsVersion
        || (before.scan.mixinImports.length == 0) != (after.scan.mixinImports.length == 0))
        return false;
    // The string-built conditions, but their lines.
    if (before.scan.stringConditions.length != after.scan.stringConditions.length)
        return false;
    foreach (i, ref c; before.scan.stringConditions)
    {
        const d = &after.scan.stringConditions[i];
        if (c.kind != d.kind || c.insideUnittest != d.insideUnittest)
            return false;
    }
    // The places `isVersion` may be instantiated, but their lines; which
    // they resolve to is the imports', compared whole where there are any.
    if (before.candidates.length != after.candidates.length)
        return false;
    foreach (i, ref c; before.candidates)
    {
        const d = &after.candidates[i];
        if (c.name != d.name || c.qualified != d.qualified || c.qualifier != d.qualifier
            || c.use.literal != d.use.literal || c.use.literalArgument != d.use.literalArgument)
            return false;
    }
    const id = parts.files.countUntil(path);
    if (before.candidates.length)
    {
        // Those that name a file; any other exports nothing.
        ImportDecl[] naming(const ImportDecl[] imports)
        {
            ImportDecl[] some;
            foreach (ref i; imports)
                if (i.module_ == "sparkles.base.meta" || namesFile(parts, id, i.module_))
                    some ~= ImportDecl(i.module_, i.renamed, i.public_, i.static_, i.bindings.dup);
            return some;
        }
        if (!sameImports(naming(before.scan.imports), naming(after.scan.imports), false))
            return false;
    }
    else if (!sameImports(before.scan.imports, after.scan.imports, true))
        return false;
    // The identifiers one mentions and the other does not.
    static bool[string] mentioned(const ref ScanSummary m, bool debug_)
    {
        bool[string] ids;
        foreach (ref x; m.scan.mentions)
            if (x.debug_ == debug_)
                ids[x.identifier] = true;
        return ids;
    }
    foreach (debug_; [false, true])
    {
        const a = mentioned(before, debug_), b = mentioned(after, debug_);
        const passed = debug_ ? parts.debugVersions : parts.versions;
        foreach (name, _; a)
            if (name !in b && passed.canFind(name))
                return false;
        foreach (name, _; b)
            if (name !in a && passed.canFind(name))
                return false;
    }
    // The closures.
    bool[string] was, now;
    foreach (ref i; before.scan.imports)
        was[i.module_] = true;
    foreach (ref i; after.scan.imports)
        now[i.module_] = true;
    string[] added, gone;
    foreach (m, _; now)
        if (m !in was)
            added ~= m;
    foreach (m, _; was)
        if (m !in now)
            gone ~= m;
    if (!added.length && !gone.length)
        return true;
    foreach (ref c; parts.closures)
    {
        const at = id < 0 ? -1 : c.files.countUntil(cast(uint) id);
        if (at < 0)
            continue;
        string file;
        foreach (m; c.everything ? null : added)
        {
            if (!moduleFile(parts, c.importPaths, m, file))
                return false;
            if (file.length && positionIn(parts, c, file) < 0)
                return false;
        }
        // None that it led to: none is lost with an import.
        foreach (m; c.parents.canFind(cast(uint) at) ? gone : null)
        {
            if (!moduleFile(parts, c.importPaths, m, file))
                return false;
            if (!file.length)
                continue;
            const p = positionIn(parts, c, file);
            if (p < 0)
                return false;
            if (c.parents[p] != at)
                continue;
            // It led to the file: another of its imports must.
            bool still;
            foreach (other, _; now)
            {
                string otherFile;
                if (!moduleFile(parts, c.importPaths, other, otherFile))
                    return false;
                still = still || otherFile == file;
            }
            if (!still)
                return false;
        }
    }
    return true;
}

// Whether two import lists are alike in what they bind and how, or with
// `publicOnly` in what they export again (`SourceScans.reexportsIsVersion`).
private bool sameImports(const ImportDecl[] a, const ImportDecl[] b, bool publicOnly) @safe
{
    import std.algorithm.iteration : filter;
    import std.array : array;

    const x = publicOnly ? a.filter!(i => i.public_).array : a;
    const y = publicOnly ? b.filter!(i => i.public_).array : b;
    if (x.length != y.length)
        return false;
    foreach (i, ref p; x)
    {
        const q = &y[i];
        if (p.module_ != q.module_ || p.renamed != q.renamed || (p.renamed is null) != (q.renamed is null)
            || p.public_ != q.public_ || p.static_ != q.static_ || p.bindings != q.bindings)
            return false;
    }
    return true;
}

// Whether `module_` may name a file for the file at `id`: one beneath a root
// listed, or a root of a closure holding it is not listed.
private bool namesFile(const ref PlanParts parts, ptrdiff_t id, string module_) @safe
{
    import std.algorithm.searching : any, canFind;
    import std.range : assumeSorted;

    foreach (ref r; parts.roots)
        if (r.names.assumeSorted.contains(module_))
            return true;
    foreach (ref c; parts.closures)
        if (id >= 0 && c.files.canFind(cast(uint) id)
            && c.importPaths.any!(p => !parts.roots.canFind!(r => r.root == p)))
            return true;
    return id < 0; // what it was scanned for is not known
}

private ptrdiff_t positionIn(const ref PlanParts parts, const ref PlanClosure c, string file) @safe
{
    import std.algorithm.searching : countUntil;

    const id = parts.files.countUntil(file);
    return id < 0 ? -1 : c.files.countUntil(cast(uint) id);
}

// The file `module_` names under `importPaths`, empty when it names none, as
// planning found it; false when a root it would look in was not listed.
private bool moduleFile(const ref PlanParts parts, const string[] importPaths, string module_, out string file) @safe
{
    import std.algorithm.searching : countUntil;
    import std.range : assumeSorted;

    foreach (root; importPaths)
    {
        const at = parts.roots.countUntil!(r => r.root == root);
        if (at < 0)
            return false;
        const r = &parts.roots[at];
        const below = r.names.assumeSorted.lowerBound(module_).length;
        if (below < r.names.length && r.names[below] == module_)
        {
            file = r.files[below];
            return true;
        }
    }
    return true;
}

///
@("build_graph.cutoff.leavesPlan")
@safe unittest
{
    import sparkles.build_graph.variants : summaryOf;

    static ScanSummary of(string source) => summaryOf(null, (ubyte[32]).init, source);
    // `a` is the source file; it led to `b`, which led to `c`; `d` is beneath
    // the root and in no closure.
    PlanParts parts;
    parts.usable = true;
    parts.versions = ["Passed"];
    parts.debugVersions = ["Dbg"];
    parts.files = ["/r/a.d", "/r/b.d", "/r/c.d"];
    parts.closures = [PlanClosure(["/r"], [0, 1, 2], [noParent, 0, 1])];
    parts.roots = [PlanRoot("/r", ["a", "b", "c", "d"], ["/r/a.d", "/r/b.d", "/r/c.d", "/r/d.d"])];
    bool leaves(string path, string before, string after)
    {
        const x = of(before), y = of(after);
        return leavesPlan(parts, path, x, y);
    }
    const a = "module a; import b;";
    assert(leaves("/r/a.d", a, a ~ " import std.math;"), "a module of no root");
    assert(leaves("/r/a.d", a, a ~ " import c;"), "one already there");
    assert(leaves("/r/a.d", a ~ " import c;", a), "one another file led to");
    assert(!leaves("/r/a.d", a, a ~ " import d;"), "a file the closure lacks");
    assert(!leaves("/r/a.d", a, "module a;"), "the import that led to `b`");
    assert(!leaves("/r/a.d", a, "module a2; import b;"));
    assert(leaves("/r/a.d", a, a ~ " version (Other) {}"));
    assert(!leaves("/r/a.d", a, a ~ " version (Passed) {}"));
    assert(!leaves("/r/a.d", a ~ " version (Passed) {}", a));
    assert(leaves("/r/a.d", a, a ~ " debug (Passed) {}"), "a debug identifier is another");
    assert(!leaves("/r/a.d", a, a ~ " debug (Dbg) {}"));
    assert(!leaves("/r/a.d", a, a ~ ` mixin("import " ~ "d;");`), "anything may be reached");
    assert(!leaves("/r/a.d", a, a ~ " public import c;"), "what it exports again");
    assert(!leaves("/r/a.d", a, a ~ " enum q = isVersion!\"X\";"), "a place `isVersion` is used");
    const q = a ~ " enum q = isVersion!\"X\";";
    assert(leaves("/r/a.d", q, q ~ " import std.math;"), "a module of no file exports no `isVersion`");
    assert(!leaves("/r/a.d", q, q ~ " import c;"), "one that may");
    // A file of no closure changes none.
    assert(leaves("/r/d.d", "module d;", "module d; import a;"));
    // A closure of every file beneath its roots.
    parts.closures[0].everything = true;
    assert(leaves("/r/a.d", a, a ~ " import d;"));
    assert(leaves("/r/c.d", "module c; import b;", "module c;"));
    assert(!leaves("/r/a.d", a, "module a;"), "the import may lead to the `mixin`");
    parts.closures[0].everything = false;
    // A root that was never listed says nothing.
    parts.closures[0].importPaths = ["/other", "/r"];
    assert(!leaves("/r/a.d", a, a ~ " import std.math;"));
    parts.closures[0].importPaths = ["/r"];
    parts.usable = false;
    assert(!leaves("/r/a.d", a, a ~ " import std.math;"));
}
