/**
Variants: the ways each package is compiled, keyed so that two requests that
compile a package the same way share it (build-graph SPEC BGV1–BGV3).

$(LREF planVariants) takes resolutions and gives each binary target a
$(LREF Variant). A variant's key holds what changes its object code: the
package, its configuration and role, its build options and flags, its
versions and debug versions, the inheritance mode, the toolchain and the
platform. Versions a dependent passed down are **pruned**: one is kept only
if a file under the variant's source, import or string import roots
mentions it, since an identifier nothing the compile reads tests cannot
change what it emits. So a test root's configuration-local version no longer
forks its whole dependency closure, and the dependency libraries of many
test roots dedupe into one.

Planning reads the files through the resolution's tree, so each read joins
the read set (BGP1). Two lints come with the scan and fail the plan: an
`isVersion` use whose argument is not a predefined version identifier
(BGV1), and, in the divergent mode, a dependency that tests a version its
dependent withholds from it (D13).
*/
module sparkles.build_graph.variants;

import std.algorithm.iteration : filter, map;
import std.algorithm.searching : canFind, startsWith;
import std.algorithm.sorting : sort;
import std.array : array, join;
import std.conv : text;

import sparkles.build_primitives.resolve.configure : Resolution, ResolvedTarget, VersionInheritance;
import sparkles.build_primitives.resolve.describe : describeDevice;
import sparkles.build_primitives.resolve.platform : BuildPlatform;
import sparkles.build_primitives.resolve.libraries : PkgConfigDriver;
import sparkles.build_primitives.resolve.settings : BuildSettings, TargetType, optionNames, requirementNames;
import sparkles.build_primitives.resolve.tree : ResolveTree;
import sparkles.build_primitives.task.model : PlanExpected, planErr, planOk;
import sparkles.build_primitives.task.action : EnvEntry;
import sparkles.build_graph.actions : TestLeg;
import sparkles.build_graph.canonicalize : canonicalizeDFlags;
import sparkles.build_graph.cutoff : PlanClosure, PlanParts, PlanRoot, noParent;
import sparkles.build_graph.generators : Generator, GeneratorError, GeneratorKind, recognizeGenerator;
import sparkles.d_source.mentions : IsVersionCandidate, Mention, ScannedSource, StringConditionKind,
    isPredefinedVersion, isVersionUses, scanSource, scanText;
import sparkles.build_graph.summaries : LayoutVerdict, PlanMemo, ScanSummary, planningDigest, verdictDigest;
import sparkles.build_primitives.workspace.discovery : ReadEntry;

/// A variant's role (BGV2).
enum Role : ubyte
{
    /// The package's own sources compiled with `-unittest` into its test
    /// binary.
    testRoot,
    /// What a dependent links against: the library configuration, without
    /// `-unittest`.
    dependencyLibrary,
    /// A root compiled for shipping.
    application,
}

/**
The toolchain a variant is compiled with (§8). Planning takes it as given:
`identity` is the digest §8 specifies, `vendor` the compiler's vendor
(`ldc`, `dmd`), which a task id carries in its place (OBD2).
*/
struct ToolchainIdentity
{
    string vendor;   ///
    string identity; ///
}

/// One way of compiling one package.
struct Variant
{
    string package_;      /// the package
    string configuration; /// the configuration it builds in
    Role role;            ///
    string directory;     /// the package directory
    /// The packages compiled into it: itself, then the source libraries it
    /// folds in (BGV3: a source library has no variant of its own).
    string[] packages;
    /// The resolved settings, with versions and debug versions pruned.
    BuildSettings settings;
    /// The inherited versions and debug versions kept, because a scanned
    /// file mentions them or because nothing can be pruned (see `keptAll`).
    string[] keptVersions;
    string[] keptDebugVersions; /// ditto
    /// The inherited ones dropped.
    string[] prunedVersions;
    string[] prunedDebugVersions; /// ditto
    /// Why every inherited identifier is kept, if one is: a string-built
    /// condition or a generated root. Null when pruning applied.
    string keptAll;
    VersionInheritance inheritance; ///
    ToolchainIdentity toolchain;    ///
    BuildPlatform platform;         ///
    /// The `.pc` files its `libs` resolved through (BGR5).
    string[] pcFiles;
    /// The search that resolved them, as key lines (BGK9).
    string[] pcSearch;
    /// The generators its compile waits for, as indices into
    /// `VariantPlan.generators` (§7), in the order its settings run them.
    size_t[] generators;
    /// The flags of its request's profile, which every compile and link of
    /// it takes after the recipe's: in the key, apart from `settings`, so a
    /// test runner's own compiles, which take the recipe's, do not.
    string[] profileFlags;

    /// For the root of a request with a profile ($(LREF RequestProfile)): the
    /// variables its tests run with, and the legs they run in, empty for the
    /// graph's. Neither changes object code, so neither is in the key.
    EnvEntry[] runtimeEnvironment;
    TestLeg[] testLegs; /// ditto
    /// The SHA-256 of $(LREF Variant.keyText).
    ubyte[32] key;

    /// The canonical text the key digests, one field per line.
    string keyText() const @safe
    {
        string[] versions = settings.versions.dup.sort.release;
        string[] debugVersions = settings.debugVersions.dup.sort.release;
        return [
            "package=" ~ package_,
            "configuration=" ~ configuration,
            text("role=", role),
            "targetType=" ~ text(settings.targetType),
            "options=" ~ optionNames(settings.options).join(","),
            "requirements=" ~ requirementNames(settings.requirements).join(","),
            // D64 / BGV1: canonicalize dflags algebraically so equivalent flag
            // orderings and diamond-merged duplicates share one variant key.
            "dflags=" ~ canonicalizeDFlags(toolchain.vendor, settings.dflags).join("\x1f"),
            "versions=" ~ versions.join(","),
            "debugVersions=" ~ debugVersions.join(","),
            text("inheritance=", inheritance),
            "toolchain=" ~ toolchain.vendor ~ ":" ~ toolchain.identity,
            "platform=" ~ platformText(platform),
        ].join("\n") ~ "\n"
            // Only a profiled variant has the line, so no other key moves.
            ~ (profileFlags.length ? "profileFlags=" ~ profileFlags.join("\x1f") ~ "\n" : "");
    }

    /// The key as lowercase hexadecimal.
    string keyHex() const @safe pure nothrow => hex(key);
}

/// A string-built condition planning found (D34): it keeps every inherited
/// identifier of the variants that scan its file.
struct ConditionReport
{
    string file; ///
    uint line;   ///
    StringConditionKind kind; ///
    /// Inside a `unittest` block: reported, and it keeps nothing.
    bool insideUnittest;
}

/// What planning resolved the requests' variants to.
struct VariantPlan
{
    /// Every distinct variant, in the order first met.
    Variant[] variants;
    /// For each request, the variant of each of its resolution's targets,
    /// in the targets' order.
    size_t[][] requests;
    /// Every string-built condition in a scanned file, sorted.
    ConditionReport[] conditions;
    /// Every layout finding, sorted; those in registry packages are all
    /// that a plan that succeeded can hold.
    LayoutFinding[] layout;
    /// Every generator a variant runs, each once (§7).
    Generator[] generators;
    /// The resolutions of the generators' tools that are applications of
    /// their own (the shader compiler's), each a request after the given
    /// ones: `requests` holds their variants at the same indices.
    Resolution[] toolResolutions;
    /// How it came of the D files it read (BGP6).
    PlanParts parts;
}

/// Why planning failed: a lint's finding, at a place in a file.
struct PlanError
{
    string message; ///
    string file;    /// empty when no one place is at fault
    uint line;      ///

    void toString(W)(ref W w) const
    {
        import std.range.primitives : put;

        if (file.length)
            put(w, text(file, ":", line, ": "));
        put(w, message);
    }
}

/**
How one request's variants differ from what its recipes say (ci task-DAG
M12): the flags every compile and link of its variants takes after the
recipe's, such as a sanitizer's, which are part of each variant's settings and
so of its key; and, for its root, the variables its tests run with and the
legs they run in. A sanitized test root and a plain one are two variants,
keyed apart, in one plan.
*/
struct RequestProfile
{
    string[] dflags;               ///
    EnvEntry[] runtimeEnvironment; ///
    TestLeg[] testLegs;            /// empty: the graph's
}

/// What planning takes besides the resolutions.
/// One finding of the layout lint (BGV5).
struct LayoutFinding
{
    string package_; /// the package whose library compiles the file
    string file;     ///
    uint line;       ///
    string what;     /// what the `version (unittest)` changes, as a phrase
    /// Whether the package comes from the registry: reported, and it does
    /// not fail the plan, since this repository cannot fix it.
    bool registry;
}

/**
The layout lint, as planning calls it: `sparkles:unittest-layout`'s
`checkLayout`, which parses with DMD's frontend, so it reaches planning as a
callback and this package links no frontend (D56).

Params:
    path = the file's path, for its findings
    source = its text
    dependedOn = whether the library configuration depends on a module's
        package, by the module's dotted name
    versionSet = whether the variant sets a version identifier
    finding = called with each finding's line and what it changes

Returns: whether the file parsed.
*/
alias LayoutCheck = bool delegate(string path, const(char)[] source,
    scope bool delegate(const(char)[] module_) @safe dependedOn,
    scope bool delegate(const(char)[] identifier) @safe versionSet,
    scope void delegate(uint line, string what) @safe finding) @safe;

/// What planning takes besides the resolutions.
struct PlanOptions
{
    ToolchainIdentity toolchain; ///
    /// The layout lint (BGV5); null plans without it.
    LayoutCheck layoutCheck;
    /// The root names of the registry packages, whose findings are
    /// reported without failing the plan.
    const(string)[] registry;
    /// Resolves each target's `libs` (BGR5); null leaves them as resolved.
    /// Planning's own goes through a `RecordingPkgConfig`, so the read set
    /// holds its queries (BGP1).
    PkgConfigDriver pkgConfig;
    /// Resolves a generator's requests (§7, D53): the shader compiler's
    /// application (`configuration` null) and the device configuration of
    /// the package it compiles, by package directory. Null leaves the
    /// shader compiler dub's command, unplanned.
    ToolResolver resolveTool;
    /// The worktree, beneath which a generator's description names paths as
    /// `$ROOT/…`.
    string root;
    /// The build platform, where every action runs, for which a generator's
    /// tool is planned whatever its reader's host (BGG6, BGH3); empty takes
    /// the reader's.
    BuildPlatform build;
    /// The toolchain of each host other than the build platform, by its
    /// `config` (BGH7); `toolchain` is the build platform's.
    ToolchainIdentity[string] hostToolchains;
    /// Each given request's profile, by its index; one past the end, or a
    /// default profile, changes nothing.
    const(RequestProfile)[] profiles;
    /// Resolves the `libs` of each host other than the build platform, by its
    /// `config` (BGH6); a host without one resolves none, and a target of it
    /// that names any is refused.
    PkgConfigDriver[string] hostPkgConfigs;
    /// Where summaries of scanned files are kept across plans (BGP3); null
    /// scans every file.
    PlanMemo memo;

    /// Whether `platform` is another host than the build platform's.
    bool isOtherHost(const BuildPlatform platform) const @safe pure nothrow
        => platform.config.length && platform.config != build.config;
}

/// Resolves a request for a generator (see `PlanOptions.resolveTool`).
alias ToolResolver = PlanExpected!(Resolution, PlanError) delegate(string directory, string configuration) @safe;

/**
Gives each target of each resolution its variant, deduplicated across all of
them.

Params:
    resolutions = one per request, each read through `tree`
    options = the toolchain
    tree = the tree the resolutions read; the scans read through it, so its
        read set covers them

Returns: the plan, or the first lint finding, by file and line.
*/
PlanExpected!(VariantPlan, PlanError) planVariants(const Resolution[] resolutions,
    PlanOptions options, ResolveTree tree) @safe
{
    auto scans = SourceScans(tree);
    scans.memo = options.memo;
    import sparkles.build_primitives.plan_profile : PlanSpan, planSpanBegin, planSpanEnd;
    const spanLoop = planSpanBegin("variants loop");
    // BGF3: a link the resolutions met that leaves its root.
    if (auto e = treeFault(tree))
        return planErr!VariantPlan(*e);
    VariantPlan plan;
    size_t[string] byKey;

    foreach (ri, ref r; resolutions)
    {
        size_t[] indices;
        const profile = ri < options.profiles.length ? options.profiles[ri] : RequestProfile.init;
        foreach (i, ref t; r.targets)
        {
            auto v = variantOf(r, t, i == 0, options, pkgConfigFor(options, r.platform), scans);
            if (v.hasError)
                return planErr!VariantPlan(v.error);
            auto variant = v.value;
            if (profile.dflags.length)
            {
                import std.digest.sha : sha256Of;

                variant.profileFlags = profile.dflags.dup;
                variant.key = sha256Of(variant.keyText);
            }
            if (i == 0)
            {
                variant.runtimeEnvironment = profile.runtimeEnvironment.dup;
                variant.testLegs = profile.testLegs.dup;
            }
            const hexKey = variant.keyHex;
            if (auto existing = hexKey in byKey)
            {
                // One variant runs its tests one way: two profiles that plan
                // it alike but test it apart are refused.
                if (i == 0 && (plan.variants[*existing].testLegs != variant.testLegs
                    || plan.variants[*existing].runtimeEnvironment != variant.runtimeEnvironment))
                    return planErr!VariantPlan(PlanError(text(variant.package_,
                        ": two requests plan one variant with different test legs or variables")));
                indices ~= *existing;
            }
            else
            {
                byKey[hexKey] = plan.variants.length;
                indices ~= plan.variants.length;
                plan.variants ~= variant;
            }
        }
        plan.requests ~= indices;

        if (r.inheritance == VersionInheritance.divergent)
            if (auto e = divergentLint(r, scans))
                return planErr!VariantPlan(PlanError(e.message, e.file, e.line));
    }

    planSpanEnd(spanLoop);
    const spanGen = planSpanBegin("planGenerators");
    if (auto e = planGenerators(plan, options, tree, scans))
        return planErr!VariantPlan(*e);
    planSpanEnd(spanGen);

    if (auto e = treeFault(tree))
        return planErr!VariantPlan(*e);
    if (auto e = scans.firstLintError)
        return planErr!VariantPlan(*e);
    if (options.layoutCheck !is null)
    {
        auto spanLay = PlanSpan("layoutFindings");
        plan.layout = layoutFindings(plan, options, scans);
        if (auto e = layoutError(plan.layout))
            return planErr!VariantPlan(PlanError(e.message, e.file, e.line));
    }
    // BGP5: what planning took from each file it scanned, in the read set.
    scans.noteSummaries();
    plan.parts = scans.parts(resolutions, plan.toolResolutions);
    plan.conditions = scans.conditionReports
        .sort!((a, b) => a.file != b.file ? a.file < b.file : a.line < b.line).release;
    return planOk!PlanError(plan);
}

private:

// The first lookup the tree refused (BGF3), as a planning error naming the
// link or path.
PlanError* treeFault(ResolveTree tree) @safe
{
    const faults = tree.faults;
    if (faults.length == 0)
        return null;
    const f = faults[0];
    return new PlanError(f.target.length ? text(f.reason, ": `", f.path, " -> ", f.target, "`")
        : text(f.reason, ": `", f.path, "`"), f.path);
}

// The layout lint over every dependency library's own files (BGV5), once per
// file and set of versions: the lint skips the imports of branches a variant
// does not compile.
LayoutFinding[] layoutFindings(ref const VariantPlan plan, const PlanOptions options, ref SourceScans scans) @safe
{
    bool[string] done;
    LayoutFinding[] found;
    foreach (ref v; plan.variants)
    {
        if (v.role != Role.dependencyLibrary)
            continue;
        const versions = v.settings.versions.dup.sort.release;
        const registry = options.registry.canFind(rootName(v.package_));
        foreach (file; v.settings.sourceFiles)
        {
            import std.algorithm.searching : endsWith;

            const key = file ~ "\0" ~ versions.join(",");
            if (!file.endsWith(".d") || key in done)
                continue;
            done[key] = true;
            string text_;
            ubyte[32] digest;
            bool direct;
            if (!scans.tree.readSource(file, text_, digest, direct))
                continue;
            const importPaths = v.settings.importPaths;
            bool dependedOn(const(char)[] module_) @safe
                => isToolchainModule(module_) || scans.moduleFile(module_.idup, importPaths).length > 0;
            const pkg = v.package_;
            auto verdict = layoutVerdictOf(scans.memo, options.layoutCheck, options.root, file, digest, text_,
                versions.join(","), &dependedOn);
            // BGP5: the read set holds the verdict, not the bytes.
            if (direct)
                scans.layoutRuns[key] = LayoutRun(file, versions.join(","), verdict, verdictDigest(verdict), digest);
            foreach (i, line; verdict.lines)
                found ~= LayoutFinding(pkg, file, line, verdict.whats[i], registry);
            const parsed = verdict.parsed;
            if (!parsed)
                found ~= LayoutFinding(pkg, file, 0, "a module the layout lint could not parse", registry);
        }
    }
    // One finding per place, whichever variants met it.
    found.sort!((a, b) => a.file != b.file ? a.file < b.file : a.line != b.line ? a.line < b.line : a.what < b.what);
    LayoutFinding[] unique;
    foreach (f; found)
        if (!unique.length || unique[$ - 1].file != f.file || unique[$ - 1].line != f.line || unique[$ - 1].what != f.what)
            unique ~= f;
    return unique;
}

/// A layout verdict on a file under a set of versions (BGP5).
public struct LayoutRun
{
    string file;          ///
    string versions;      /// comma-separated, sorted
    LayoutVerdict verdict; ///
    ubyte[32] digest;     /// `verdictDigest(verdict)`
    ubyte[32] content;    /// the digest of the bytes it was made from
}

/// A layout summary entry's `names`: `layout <versions>`, then each module the
/// lint asked about and its answer, tab-separated (BGP5); a toolchain module,
/// always present, is none.
public string layoutNames(string versions, in LayoutVerdict v) @safe pure
{
    string s = "layout " ~ versions;
    foreach (i, m; v.asked)
        if (!isToolchainModule(m))
            s ~= "\t" ~ m ~ (v.answers[i] ? "=1" : "=0");
    return s;
}

/// The versions, questions and answers `names` holds; false when it is no
/// layout summary's.
public bool parseLayoutNames(string names, out string versions, out bool[string] answers) @safe pure
{
    import std.algorithm.iteration : splitter;
    import std.algorithm.searching : endsWith;
    import std.string : indexOf;

    if (!names.startsWith("layout "))
        return false;
    const rest = names["layout ".length .. $];
    const tab = rest.indexOf('\t');
    versions = tab < 0 ? rest : rest[0 .. tab];
    if (tab < 0)
        return true;
    foreach (part; rest[tab + 1 .. $].splitter('\t'))
    {
        if (part.length < 3 || !(part.endsWith("=1") || part.endsWith("=0")))
            return false;
        answers[part[0 .. $ - 2]] = part[$ - 1] == '1';
    }
    return true;
}

///
@("build_graph.variants.layoutNames")
@safe pure unittest
{
    const v = LayoutVerdict(true, null, null, ["a.b", "c"], [true, false]);
    string versions;
    bool[string] answers;
    assert(parseLayoutNames(layoutNames("X,Y", v), versions, answers));
    assert(versions == "X,Y" && answers == ["a.b": true, "c": false]);
    assert(parseLayoutNames(layoutNames("", LayoutVerdict.init), versions, answers) && versions == "");
    assert(!parseLayoutNames("scan", versions, answers));
}

/// The planning summary of a D file whose bytes, `content`, have `digest`:
/// kept in `memo` (BGP3), else scanned and kept.
public ScanSummary summaryOf(PlanMemo memo, const ubyte[32] digest, const(char)[] content) @safe
{
    import sparkles.build_graph.summaries : decode, encode, summarize;

    const key = "scan " ~ hex(digest);
    ScanSummary m;
    const kept = memo is null ? null : memo.get(key);
    if (kept is null || !decode(kept, m))
    {
        m = summarize(scanSource(content));
        if (memo !is null)
            memo.put(key, encode(m));
    }
    return m;
}

/**
The layout lint's verdict on `file` (BGV5), whose bytes `content` have
`digest`, under `versions` (comma-separated, sorted), with `dependedOn`
answering whether a module is present: kept in `memo` for these bytes and
versions while every module it asked about is present or absent as it was
(BGP3), else made and kept.
*/
public LayoutVerdict layoutVerdictOf(PlanMemo memo, LayoutCheck check, string root, string file, const ubyte[32] digest,
    const(char)[] content, string versions, scope bool delegate(const(char)[]) @safe dependedOn) @safe
{
    import std.array : split;
    import sparkles.build_graph.summaries : decode, encode;

    // Relative to the worktree, so worktrees share them.
    const named = root.length && file.startsWith(root ~ "/") ? file[root.length + 1 .. $] : file;
    const memoKey = "layout " ~ named ~ "\0" ~ hex(digest) ~ "\0" ~ versions;
    LayoutVerdict verdict;
    if (memo !is null)
        if (const kept = memo.get(memoKey))
            if (decode(kept, verdict))
            {
                bool holds = true;
                foreach (i, m; verdict.asked)
                    if (dependedOn(m) != verdict.answers[i])
                    {
                        holds = false;
                        break;
                    }
                if (holds)
                    return verdict;
            }
    verdict = LayoutVerdict.init;
    const set = versions.length ? versions.split(",") : null;
    bool versionSet(const(char)[] id) @safe => set.canFind(id);
    bool asking(const(char)[] module_) @safe
    {
        const answer = dependedOn(module_);
        verdict.asked ~= module_.idup;
        verdict.answers ~= answer;
        return answer;
    }
    verdict.parsed = check(file, content, &asking, &versionSet,
        (uint line, string what) @safe { verdict.lines ~= line; verdict.whats ~= what; });
    if (memo !is null)
        memo.put(memoKey, encode(verdict));
    return verdict;
}

/**
Whether the D file of the summary entry `e`, whose bytes are now `content`,
leaves the plan whose parts are `parts` as it was (BGP6), though its summary
is another: $(REF leavesPlan, sparkles,build_graph,cutoff). Its summary then
is what `memo` kept for the bytes `e` names, and `digest` the one now.
*/
public bool summaryLeavesPlan(const ref PlanParts parts, const ref ReadEntry e, const(char)[] content, PlanMemo memo,
    out ubyte[32] digest) @safe
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_graph.cutoff : leavesPlan;
    import sparkles.build_graph.summaries : decode;

    if (e.names != "scan" || memo is null)
        return false;
    const kept = memo.get("scan " ~ hex(e.content));
    ScanSummary before;
    if (kept is null || !decode(kept, before) || planningDigest(before) != e.digest)
        return false;
    const after = summaryOf(memo, blake3(cast(const(ubyte)[]) content), content);
    digest = planningDigest(after);
    return leavesPlan(parts, e.path, before, after);
}

/// The digest of what planning takes from a text file a compile may import:
/// the identifiers its conditions mention (BGP5).
public ubyte[32] textDigest(const Mention[] mentions) @safe
{
    import sparkles.base.hash.blake3 : blake3;

    bool[string] lines;
    foreach (ref m; mentions)
        lines[text(m.debug_ ? "debug " : "version ", m.identifier, "\n")] = true;
    return blake3(cast(const(ubyte)[]) ("text 1\n" ~ lines.keys.sort.release.join("")));
}

/// An edit to a text file holds while the identifiers it mentions are the same.
@("build_graph.variants.summaryHolds.text")
@safe unittest
{
    import sparkles.build_primitives.workspace.discovery : ReadKind;

    const before = "body { }\nversion (X) {}";
    auto e = ReadEntry("/r/a.css", true, textDigest(scanText(before)), ReadKind.summary, "text");
    assert(summaryHolds(e, "\n" ~ before ~ before, null, null, "/r"));
    assert(!summaryHolds(e, before ~ " version (Y) {}", null, null, "/r"));
}

/**
Whether the summary entry `e` (BGP5) still holds for the file's bytes
`content`: its planning digest, or its layout verdict made again with the
answers it recorded, is the one recorded. A verdict that asks about a module
the entry does not answer does not hold.
*/
public bool summaryHolds(const ref ReadEntry e, const(char)[] content, PlanMemo memo, LayoutCheck check, string root) @safe
{
    import sparkles.base.hash.blake3 : blake3;

    const digest = blake3(cast(const(ubyte)[]) content);
    if (e.names == "scan")
    {
        const m = summaryOf(memo, digest, content);
        return planningDigest(m) == e.digest;
    }
    if (e.names == "text")
        return textDigest(scanText(content)) == e.digest;
    string versions;
    bool[string] answers;
    if (check is null || !parseLayoutNames(e.names, versions, answers))
        return false;
    bool unanswered;
    bool dependedOn(const(char)[] module_) @safe
    {
        if (auto a = module_ in answers)
            return *a;
        if (isToolchainModule(module_))
            return true;
        unanswered = true;
        return false;
    }
    const verdict = layoutVerdictOf(memo, check, root, e.path, digest, content, versions, &dependedOn);
    return !unanswered && verdictDigest(verdict) == e.digest;
}

///
@("build_graph.variants.summaryHolds")
@safe unittest
{
    import sparkles.build_primitives.workspace.discovery : ReadKind;

    const before = "module a;\nimport b;\nversion (X) {}\nvoid f() { int x = 1; }\n";
    const body = "module a;\n\nimport b;\n// moved\nversion (X) {}\nvoid f() { int x = 2; }\n";
    const imported = "module a;\nimport b;\nimport c;\nversion (X) {}\n";
    const mentioned = "module a;\nimport b;\nversion (Y) {}\n";
    const m = summaryOf(null, (ubyte[32]).init, before);
    auto e = ReadEntry("/r/a.d", true, planningDigest(m), ReadKind.summary, "scan");
    assert(summaryHolds(e, before, null, null, "/r"));
    assert(summaryHolds(e, body, null, null, "/r"), "a body edit, its lines moved");
    assert(!summaryHolds(e, imported, null, null, "/r"), "an import added");
    assert(!summaryHolds(e, mentioned, null, null, "/r"), "a version mention changed");

    // A layout verdict, made again with the answers recorded.
    LayoutCheck lint = (string path, const(char)[] source, scope bool delegate(const(char)[]) @safe dependedOn,
        scope bool delegate(const(char)[]) @safe versionSet, scope void delegate(uint, string) @safe finding) @safe {
        if (source.canFind("bad"))
            finding(3, "bad");
        cast(void) dependedOn(source.canFind("import c") ? "c" : "b");
        return true;
    };
    bool present(const(char)[] module_) @safe => module_ == "b";
    const v = layoutVerdictOf(null, lint, "/r", "/r/a.d", (ubyte[32]).init, before, "", &present);
    auto l = ReadEntry("/r/a.d", true, verdictDigest(v), ReadKind.summary, layoutNames("", v));
    assert(summaryHolds(l, body, null, lint, "/r"));
    assert(!summaryHolds(l, body ~ "bad", null, lint, "/r"), "a finding");
    assert(!summaryHolds(l, imported, null, lint, "/r"), "a question it did not ask");
}

// The plan fails on the in-tree findings, all of them in one message.
const(PlanError)* layoutError(const LayoutFinding[] findings) @safe
{
    string message;
    const(LayoutFinding)* first;
    foreach (ref f; findings)
        if (!f.registry)
        {
            if (first is null)
                first = &f;
            message ~= text("\n  ", f.file, ":", f.line, ": ", f.what);
        }
    if (first is null)
        return null;
    return new PlanError("`version (unittest)` changes what a dependent sees (BGV4):" ~ message,
        first.file, first.line);
}

// Modules of the toolchain's own import directories, which no recipe names.
bool isToolchainModule(scope const(char)[] m) @safe pure nothrow @nogc
    => m == "object" || m.startsWith("std.") || m.startsWith("core.") || m.startsWith("etc.")
        || m.startsWith("ldc.") || m.startsWith("gcc.");

string rootName(string package_) @safe pure nothrow @nogc
{
    foreach (i, c; package_)
        if (c == ':')
            return package_[0 .. i];
    return package_;
}

/*
§7: recognizes each variant's pre-generate commands as generators, each
command of each package once, and plans each single-file program's tool
as an application variant (BGG6). The shader compiler's tool is an
application of the repository's, planned by its own request; it stays
unplanned here.
*/
PlanError* planGenerators(ref VariantPlan plan, PlanOptions options, ResolveTree tree,
    ref SourceScans scans) @safe
{
    import std.digest.sha : sha256Of;
    import sparkles.build_primitives.dub_manifest : parseDubRecipeText;
    import sparkles.build_primitives.resolve.settings : BuildOption;

    size_t[string] byCommand;
    const planned = plan.variants.length;
    foreach (vi; 0 .. planned)
    {
        const s = &plan.variants[vi].settings;
        size_t[] uses;
        foreach (n, command; s.preGenerateCommands)
        {
            const directory = n < s.preGenerateDirectories.length ? s.preGenerateDirectories[n]
                : plan.variants[vi].directory;
            const at = directory ~ "\0" ~ command;
            if (auto existing = at in byCommand)
            {
                uses ~= *existing;
                continue;
            }
            Generator g;
            GeneratorError e;
            if (!recognizeGenerator(directory, command, s.stringImportPaths, g, e))
                return new PlanError(e.message, directory ~ "/dub.sdl");
            if (g.kind == GeneratorKind.singleFile)
            {
                string source;
                if (!tree.readText(g.program, source))
                    return new PlanError("a single-file generator that cannot be read", g.program);
                const manifest = parseDubRecipeText(source, g.program);
                if (manifest.hasError)
                    return new PlanError(text("its inline recipe: ", manifest.error), g.program);
                if (manifest.value.dependencies.length)
                    return new PlanError("a single-file generator with dependencies, which the graph does not "
                        ~ "resolve", g.program);
                // The declaring package's root names the tool, as `dmd:config`.
                string owner = rootName(plan.variants[vi].package_);
                foreach (ref other; plan.variants[0 .. planned])
                    if (other.directory == directory)
                    {
                        owner = rootName(other.package_);
                        break;
                    }
                Variant t;
                t.package_ = owner ~ ":" ~ manifest.value.name;
                t.configuration = "application";
                t.role = Role.application;
                t.directory = directoryOf(g.program);
                t.packages = [t.package_];
                t.settings.targetType = TargetType.executable;
                t.settings.targetName = manifest.value.name;
                t.settings.sourceFiles = [g.program];
                t.settings.importPaths = [t.directory];
                // dub's default build type for a single file, `debug`.
                t.settings.options = BuildOption.debugMode | BuildOption.debugInfo;
                t.toolchain = options.toolchain;
                // BGG6, BGH3: the build platform's, whatever its reader's host: the build runs it.
                t.platform = options.build.compiler.length ? options.build.dup : plan.variants[vi].platform.dup;
                t.key = sha256Of(t.keyText);
                g.tool = plan.variants.length;
                plan.variants ~= t;
            }
            else if (options.resolveTool !is null)
            {
                // D53: the tool is the shader compiler's application, a
                // request of its own; the unit is the package's device
                // configuration, which the tool reads as a description.
                auto tool = options.resolveTool(g.program, null);
                if (tool.hasError)
                    return new PlanError(tool.error.message, tool.error.file, tool.error.line);
                size_t[] indices;
                foreach (i, ref target; tool.value.targets)
                {
                    auto v = variantOf(tool.value, target, i == 0, options, pkgConfigFor(options, tool.value.platform), scans);
                    if (v.hasError)
                        return new PlanError(v.error.message, v.error.file, v.error.line);
                    indices ~= addVariant(plan, v.value);
                }
                g.tool = indices[0];
                plan.requests ~= indices;
                plan.toolResolutions ~= tool.value;

                string configuration = "shaders";
                foreach (a; g.arguments)
                    if (a.length > "--config=".length && a[0 .. "--config=".length] == "--config=")
                        configuration = a["--config=".length .. $];
                auto device = options.resolveTool(directory, configuration);
                if (device.hasError)
                    return new PlanError(device.error.message, device.error.file, device.error.line);
                // D64: canonicalize dflags before serializing device.json so
                // diamond-duplicated flags do not bloat the generator payload.
                foreach (ref dt; device.value.targets)
                    dt.settings.dflags = canonicalizeDFlags(options.toolchain.vendor, dt.settings.dflags);
                g.described = describeDevice(device.value, options.root);
            }
            byCommand[at] = plan.generators.length;
            uses ~= plan.generators.length;
            plan.generators ~= g;
        }
        plan.variants[vi].generators = uses;
    }
    return null;
}

// The `pkg-config` that resolves the libraries of a target of `platform`:
// the build platform's, or its host's own (BGH6), null when it has none.
PkgConfigDriver pkgConfigFor(ref PlanOptions options, const BuildPlatform platform) @safe
    => options.isOtherHost(platform) ? options.hostPkgConfigs.get(platform.config, null) : options.pkgConfig;

// `v`'s index in the plan, added unless a variant with its key is there.
size_t addVariant(ref VariantPlan plan, Variant v) @safe
{
    foreach (i, ref existing; plan.variants)
        if (existing.key == v.key)
            return i;
    plan.variants ~= v;
    return plan.variants.length - 1;
}

string directoryOf(string path) @safe pure nothrow @nogc
{
    size_t slash = path.length;
    while (slash > 0 && path[slash - 1] != '/')
        --slash;
    return slash > 1 ? path[0 .. slash - 1] : "/";
}

/**
BGG7: why the graph cannot build `t` as dub does, naming the directive that
blocks it, or null. dub runs a build or run command around the build, which
no action of the graph does, and builds no binary under the `syntax` build
type; building past either would make an artifact dub does not.
*/
string unmodelled(ref const ResolvedTarget t, bool isRoot) @safe pure
{
    import sparkles.build_primitives.resolve.settings : BuildOption;

    static immutable string[] commands = ["postGenerateCommands", "preBuildCommands", "postBuildCommands",
        "preRunCommands", "postRunCommands"];
    static foreach (name; commands)
        if (__traits(getMember, t.settings, name).length)
            return text("`", t.package_, "` declares ", name, " `", __traits(getMember, t.settings, name)[0],
                "`, which the build graph does not run");
    // What dub does around the binary: files it copies beside it, the
    // environment it builds and runs it in, and macOS frameworks it links.
    static immutable string[] around = ["copyFiles", "frameworks"];
    static foreach (name; around)
        if (__traits(getMember, t.settings, name).length)
            return text("`", t.package_, "` declares ", name, " `", __traits(getMember, t.settings, name)[0],
                "`, which the build graph does not model");
    static foreach (name; ["environments", "buildEnvironments", "runEnvironments"])
        if (__traits(getMember, t.settings, name).length)
            return text("`", t.package_, "` declares ", name, ", which the build graph does not model");
    if (isRoot && t.settings.targetType == TargetType.none)
        return text("`", t.package_, "` has target type none, which builds no binary for the build graph to make");
    if (t.settings.targetType == TargetType.object)
        return text("`", t.package_, "` has target type object, which the build graph does not build");
    if (!isRoot && t.settings.targetType == TargetType.dynamicLibrary)
        return text("`", t.package_, "` is a dynamic library dependency, which the build graph does not build");
    if (t.settings.options & BuildOption.syntaxOnly)
        return text("`", t.package_, "` is requested under a build type with the syntaxOnly option (dub's ",
            "`syntax`), which builds no binary for the build graph to make");
    return null;
}

@("build_graph.variants.unmodelled")
@safe pure unittest
{
    import sparkles.build_primitives.resolve.settings : BuildOption;

    ResolvedTarget t;
    t.package_ = "r:app";
    assert(unmodelled(t, true) is null);
    t.settings.postBuildCommands = ["strip $$TARGET"];
    assert(unmodelled(t, false) == "`r:app` declares postBuildCommands `strip $$TARGET`, which the build graph "
        ~ "does not run");
    t.settings.postBuildCommands = null;
    t.settings.options = BuildOption.syntaxOnly;
    assert(unmodelled(t, false).canFind("syntaxOnly"), "a dependency builds no binary either");
    assert(unmodelled(t, true).canFind("syntaxOnly"));
    t.settings.options = 0;
    t.settings.copyFiles = ["assets/x"];
    assert(unmodelled(t, true).canFind("copyFiles"));
    t.settings.copyFiles = null;
    t.settings.runEnvironments = ["MODE": "production"];
    assert(unmodelled(t, true).canFind("runEnvironments"));
    t.settings.runEnvironments = null;
    t.settings.targetType = TargetType.object;
    assert(unmodelled(t, true).canFind("object"));
}

PlanExpected!(Variant, PlanError) variantOf(ref const Resolution r, ref const ResolvedTarget t, bool isRoot,
    const PlanOptions options, PkgConfigDriver pkgConfig, ref SourceScans scans) @safe
{
    import sparkles.build_primitives.resolve.libraries : resolveLibraries;

    Variant v;
    v.package_ = t.package_;
    v.configuration = t.configuration;
    v.directory = t.directory;
    v.packages = t.packages.dup;
    import sparkles.build_primitives.plan_profile : PlanSpan, planSpanBegin, planSpanEnd;
    const spanDup = planSpanBegin("v.dup");
    v.settings = t.settings.dup;
    planSpanEnd(spanDup);
    if (const why = unmodelled(t, isRoot))
        return planErr!Variant(PlanError(why));
    // BGH6: a host's libraries resolve through its own `pkg-config` (the
    // caller's choice, `pkgConfigFor`), and a host without one has none.
    const otherHost = options.isOtherHost(r.platform);
    if (otherHost && pkgConfig is null && v.settings.libs.length)
        return planErr!Variant(PlanError(text(t.package_, " needs the libraries ", v.settings.libs.join(", "),
            " for ", r.platform.config, ", whose toolchain names no pkg-config directory")));
    if (pkgConfig !is null)
    {
        import sparkles.build_primitives.plan_profile : PlanSpan, planSpanBegin, planSpanEnd;
        auto spanPc = PlanSpan("v.resolveLibraries");
        const resolved = resolveLibraries(v.settings, r.platform, pkgConfig);
        v.pcFiles = resolved.pcFiles.dup;
        v.pcSearch = resolved.pcSearch.dup;
    }
    // BGH5: another host's variant takes its own toolchain, never the build
    // platform's, and its own target: a recipe that names one is refused.
    if (otherHost && r.platform.config !in options.hostToolchains)
        return planErr!Variant(PlanError(text(t.package_, " is requested for ", r.platform.config,
            ", for which the plan has no toolchain")));
    if (otherHost)
        foreach (flag; v.settings.dflags ~ v.settings.lflags)
            if (flag.startsWith("-mtriple") || flag.startsWith("--mtriple"))
                return planErr!Variant(PlanError(text(t.package_, "'s recipe sets its own target (", flag,
                    "), which would override ", r.platform.config, "'s")));
    // A Windows DLL's exports come from LDC's `-shared` compile defaults,
    // which a graph that compiles before it links does not reproduce: dub
    // builds it instead (BGV2).
    if (isRoot && t.settings.targetType == TargetType.dynamicLibrary && r.platform.isWindows)
        return planErr!Variant(PlanError(text(t.package_, " is a Windows shared library, which the build graph does not",
            " build: its exports need LDC's -shared compile defaults")));
    v.inheritance = r.inheritance;
    v.toolchain = otherHost ? options.hostToolchains[r.platform.config] : options.toolchain;
    v.platform = r.platform.dup;
    v.role = !isRoot ? Role.dependencyLibrary
        : r.testRoot.configuration.length ? Role.testRoot
        // A shared library a program loads is linked as an executable is.
        : t.settings.targetType == TargetType.executable || t.settings.targetType == TargetType.dynamicLibrary
            ? Role.application
        : Role.dependencyLibrary;

    foreach (id; t.inheritedVersions)
        scans.passedVersions[id] = true;
    foreach (id; t.inheritedDebugVersions)
        scans.passedDebugVersions[id] = true;
    if (t.inheritedVersions.length || t.inheritedDebugVersions.length)
    {
        const facts = scans.factsOf(t.settings);
        if (facts.keepAll.length)
        {
            v.keptAll = facts.keepAll;
            v.keptVersions = t.inheritedVersions.dup;
            v.keptDebugVersions = t.inheritedDebugVersions.dup;
        }
        else
        {
            foreach (id; t.inheritedVersions)
                (facts.versions.canFind(id) ? v.keptVersions : v.prunedVersions) ~= id;
            foreach (id; t.inheritedDebugVersions)
                (facts.debugVersions.canFind(id) ? v.keptDebugVersions : v.prunedDebugVersions) ~= id;
        }
        v.settings.versions = v.settings.versions.filter!(id => !v.prunedVersions.canFind(id)).array;
        v.settings.debugVersions = v.settings.debugVersions
            .filter!(id => !v.prunedDebugVersions.canFind(id)).array;
    }
    else
        // Even with nothing to prune, the lints read every variant's files.
        cast(void) scans.factsOf(t.settings);

    auto spanKey = PlanSpan("v.key");
    import std.digest.sha : sha256Of;

    v.key = sha256Of(v.keyText);
    return planOk!PlanError(v);
}

// D13's divergent-mode lint: in the divergent mode a dependent's
// configuration-level versions do not pass down, so a dependency whose
// files test one of them silently builds without it.
const(PlanError)* divergentLint(ref const Resolution r, ref SourceScans scans) @safe
{
    foreach (ref parent; r.targets)
    {
        if (parent.withheldVersions.length == 0 && parent.withheldDebugVersions.length == 0)
            continue;
        foreach (name; parent.dependencies)
        {
            auto child = r.target(name);
            if (child is null)
                continue;
            foreach (ref m; scans.ownMentionsOf(*child))
            {
                const withheld = m.mention.debug_ ? parent.withheldDebugVersions : parent.withheldVersions;
                if (withheld.canFind(m.mention.identifier))
                    return new PlanError(text("`", child.package_, "` tests ",
                        m.mention.debug_ ? "debug version" : "version", " `", m.mention.identifier,
                        "`, which its dependent `", parent.package_,
                        "` sets in its configuration and the divergent mode withholds (D13)"),
                        m.file, m.mention.line);
            }
        }
    }
    return null;
}

struct Facts
{
    const(string)[] versions;      // every mentioned version identifier
    const(string)[] debugVersions; // and debug identifier
    string keepAll;                // why nothing may be pruned, or null
}

struct Reached
{
    string[] dFiles, textFiles;
    ScannedFile[] scanned; // `dFiles`, each found once
    const(string)[] importPaths;
    uint[] parents; // the position of the file that led to each of `dFiles` (BGP6)
    bool everything; // every D file beneath the roots
}

// A D file's scan, null when it cannot be read, and the identifiers it
// mentions (`SourceScans.mentionsIn`).
struct ScannedFile
{
    const(ScannedSource)* source;
    const(uint)[] mentions;
}

// What planning took from a text file, read through no link (BGP5).
struct TextRun
{
    ubyte[32] digest, content;
}

struct LocatedMention
{
    string file;
    Mention mention;
}

// The scans of every file planning reads, each read once.
struct SourceScans
{
    ResolveTree tree;
    ScannedSource*[string] sources; // D files, by path
    IsVersionCandidate[][string] candidates; // their `isVersion` candidates, by path
    ubyte[32][string] digests;      // their bytes' digests, by path
    PlanMemo memo;                  // the summaries kept across plans (BGP3), or null
    Mention[][string] texts;        // string-import files, by path
    string[][string] listings;      // by root and patterns
    bool[string] reexporting;       // module name and roots → re-exports isVersion
    string[string][string] moduleIndex; // root → module name → file
    bool[const(ScannedSource)*] lintedSources; // the scans `lint` was asked of
    bool[string] linted;            // D files whose isVersion uses were checked
    Reached[string] reached;         // what `filesOf` found, by files and roots
    Facts[string] factsMemo;         // what `factsOf` found, by the same and its generators
    // BGP5: the D files read through no link, which the read set records by
    // what planning took from them; their planning digests; and the layout
    // verdicts on them, by file and versions.
    bool[string] direct;
    ubyte[32][string] planning;
    LayoutRun[string] layoutRuns;
    TextRun[string] textRuns;
    uint[][string] mentionsOf;  // `mentionsIn`, by file (a text file's after a NUL)
    uint[string] mentionIds;
    Mention[] mentionNames;
    // BGP6: every version and debug identifier a target inherits.
    bool[string] passedVersions, passedDebugVersions;

    // What a plan of these scans keeps of them (BGP6).
    PlanParts parts(const Resolution[] resolutions, const Resolution[] tools) @safe
    {
        PlanParts p;
        foreach (rs; [resolutions, tools])
            foreach (ref r; rs)
                if (r.inheritance != VersionInheritance.faithful)
                    return p;
        p.usable = true;
        p.versions = passedVersions.keys.sort.release;
        p.debugVersions = passedDebugVersions.keys.sort.release;
        uint[string] ids;
        foreach (key; reached.keys.sort.release)
        {
            const r = &reached[key];
            PlanClosure c;
            c.importPaths = r.importPaths.dup;
            c.parents = r.parents.dup;
            c.everything = r.everything;
            foreach (f; r.dFiles)
                c.files ~= ids.require(f, { p.files ~= f; return cast(uint)(p.files.length - 1); }());
            p.closures ~= c;
        }
        foreach (root; moduleIndex.keys.sort.release)
        {
            PlanRoot r = PlanRoot(root);
            r.names = moduleIndex[root].keys.sort.release;
            foreach (n; r.names)
                r.files ~= moduleIndex[root][n];
            p.roots ~= r;
        }
        return p;
    }

    // Notes in the tree's read set what planning took from each D file it
    // read through no link (BGP5).
    void noteSummaries() @safe
    {
        import std.algorithm.sorting : sort;

        foreach (path; planning.keys.sort.release)
            tree.noteSummary(path, "scan", planning[path], digests[path]);
        foreach (key; layoutRuns.keys.sort.release)
        {
            const run = &layoutRuns[key];
            tree.noteSummary(run.file, layoutNames(run.versions, run.verdict), run.digest, run.content);
        }
        foreach (path; textRuns.keys.sort.release)
            tree.noteSummary(path, "text", textRuns[path].digest, textRuns[path].content);
    }

    // A variant's files and roots, as one key: their digest, so the memos
    // hash a short key, not every path (BGP4).
    static string reachKey(const ref BuildSettings s) @safe pure
    {
        import sparkles.base.hash.blake3 : Blake3;

        Blake3 h;
        foreach (part; [s.sourceFiles, s.importPaths, s.stringImportPaths])
        {
            foreach (p; part)
            {
                h.put(p);
                h.put("\0");
            }
            h.put("\1");
        }
        const ubyte[32] d = h.finish;
        return hex(d);
    }
    ConditionReport[] conditionReports;
    PlanError* firstLintError;

    this(ResolveTree tree) @safe
    {
        this.tree = tree;
    }

    string[] list(string root, string[] names) @safe
    {
        const k = root ~ "\0" ~ names.join("\0");
        if (auto l = k in listings)
            return *l;
        auto l = tree.files(root, names);
        listings[k] = l;
        return l;
    }

    const(ScannedSource)* source(string path) @safe
    {
        if (auto s = path in sources)
            return *s;
        import sparkles.build_primitives.plan_profile : PlanSpan, planSpanBegin, planSpanEnd;
        string content;
        {
            auto span = PlanSpan("source read");
            ubyte[32] digest;
            bool isDirect;
            if (!tree.readSource(path, content, digest, isDirect))
                return null;
            digests[path] = digest;
            if (isDirect)
                direct[path] = true;
        }
        auto s = new ScannedSource;
        {
            auto span = PlanSpan("scanSource");
            import sparkles.build_graph.summaries : ScanSummary, planningDigest;

            auto m = summaryOf(memo, contentDigest(path, content), content);
            *s = m.scan;
            candidates[path] = m.candidates.dup;
            // BGP5: the read set holds what planning took from it, not its bytes.
            if (path in direct)
                planning[path] = planningDigest(m);
        }
        foreach (c; s.stringConditions)
            if (!(s.moduleName == "sparkles.base.meta" && c.kind == StringConditionKind.mixin_))
                conditionReports ~= ConditionReport(path, c.line, c.kind, c.insideUnittest);
        sources[path] = s;
        return s;
    }

    // The digest of the bytes of `path`, read as `content`.
    ubyte[32] contentDigest(string path, const(char)[] content) @safe
    {
        import sparkles.base.hash.blake3 : blake3;

        if (auto d = path in digests)
            return *d;
        return digests[path] = blake3(cast(const(ubyte)[]) content);
    }

    const(Mention)[] textOf(string path) @safe
    {
        if (auto m = path in texts)
            return *m;
        string content;
        ubyte[32] digest;
        bool isDirect;
        const m = tree.readSource(path, content, digest, isDirect) ? scanText(content) : null;
        if (isDirect)
            textRuns[path] = TextRun(textDigest(m), digest);
        texts[path] = m.dup;
        return texts[path];
    }

    // The D files a compile with `s` can reach, and every file under its
    // string import roots: its source files, then each module one of them
    // imports, found under the import roots as the compiler searches them.
    // A reached file that may import through a `mixin` makes every D file
    // under the import roots reachable.
    void filesOf(const ref BuildSettings s, out string[] dFiles, out string[] textFiles, out ScannedFile[] scanned) @safe
    {
        import sparkles.build_primitives.plan_profile : PlanSpan, planSpanBegin, planSpanEnd;
        auto span = PlanSpan("filesOf");
        // Many variants share their files and roots (a package under each
        // dependent, a coverage attempt beside its plain test): each set once.
        const key = reachKey(s);
        if (auto known = key in reached)
        {
            dFiles = known.dFiles;
            textFiles = known.textFiles;
            scanned = known.scanned;
            return;
        }
        uint[] parents;
        bool everything;
        scope (success)
            reached[key] = Reached(dFiles, textFiles, scanned, s.importPaths, parents, everything);
        bool[string] seen;
        void addD(string f, uint parent = noParent)
        {
            if (f !in seen && (f.endsWithAny(".d", ".di")))
            {
                seen[f] = true;
                dFiles ~= f;
                parents ~= parent;
            }
        }
        foreach (f; s.sourceFiles)
            addD(f);
        for (size_t next = 0; next < dFiles.length && !everything; ++next)
        {
            auto src = source(dFiles[next]);
            scanned ~= ScannedFile(src, src is null ? null : mentionsIn(dFiles[next], src.mentions));
            if (src is null)
                continue;
            if (src.mixinImports.length)
                everything = true;
            foreach (ref imp; src.imports)
                if (auto f = moduleFile(imp.module_, s.importPaths))
                    addD(f, cast(uint) next);
        }
        if (everything)
            foreach (root; s.importPaths)
                foreach (f; list(root, ["*.d", "*.di"]))
                    addD(f);
        foreach (f; dFiles[scanned.length .. $])
        {
            auto src = source(f);
            scanned ~= ScannedFile(src, src is null ? null : mentionsIn(f, src.mentions));
        }
        foreach (root; s.stringImportPaths)
            foreach (f; list(root, ["*"]))
                if (f !in seen)
                {
                    seen[f] = true;
                    textFiles ~= f;
                }
    }

    // The distinct identifiers of `mentions`, `file`'s, as numbers into
    // `mentionNames`.
    const(uint)[] mentionsIn(string file, const Mention[] mentions) @safe
    {
        if (auto known = file in mentionsOf)
            return *known;
        uint[] ids;
        bool[uint] have;
        foreach (ref m; mentions)
        {
            const key = (m.debug_ ? "d" : "v") ~ m.identifier;
            auto id = key in mentionIds;
            uint n;
            if (id is null)
            {
                n = cast(uint) mentionNames.length;
                mentionIds[key] = n;
                mentionNames ~= Mention(m.identifier, 0, m.debug_);
            }
            else
                n = *id;
            if (n !in have)
            {
                have[n] = true;
                ids ~= n;
            }
        }
        return mentionsOf[file] = ids;
    }

    Facts factsOf(const ref BuildSettings s) @safe
    {
        import sparkles.build_primitives.plan_profile : PlanSpan, planSpanBegin, planSpanEnd;
        auto span = PlanSpan("factsOf");
        Facts facts;
        if (s.preGenerateCommands.length || s.preBuildCommands.length)
            facts.keepAll = "a generator fills one of its roots";
        const key = (facts.keepAll.length ? "g" : "-") ~ reachKey(s);
        if (auto known = key in factsMemo)
            return *known;
        scope (success)
            factsMemo[key] = facts;

        string[] dFiles, textFiles;
        ScannedFile[] scanned;
        filesOf(s, dFiles, textFiles, scanned);
        // Each identifier once per file, by its number: a file is in many closures.
        auto seen = new bool[mentionIds.length];
        void note(const(uint)[] ids)
        {
            if (seen.length < mentionNames.length)
                seen.length = mentionNames.length;
            foreach (id; ids)
                seen[id] = true;
        }
        foreach (i, f; dFiles)
        {
            auto src = scanned[i].source;
            if (src is null)
                continue;
            note(scanned[i].mentions);
            if (!facts.keepAll.length)
                foreach (c; src.stringConditions)
                    // A `unittest` block compiles only in its own test root,
                    // which inherits nothing.
                    if (!c.insideUnittest
                        && !(src.moduleName == "sparkles.base.meta" && c.kind == StringConditionKind.mixin_))
                    {
                        facts.keepAll = text("a condition built from strings at ", f, ":", c.line);
                        break;
                    }
            // Linted once, whichever closure comes first.
            if (src !in lintedSources)
            {
                lintedSources[src] = true;
                lint(f, *src, s);
            }
        }
        foreach (f; textFiles)
            note(mentionsIn("\0" ~ f, textOf(f)));
        foreach (id, there; seen)
            if (there)
                (mentionNames[id].debug_ ? facts.debugVersions : facts.versions) ~= mentionNames[id].identifier;
        return facts;
    }

    // A target's own files' mentions: its source files only, the ones its
    // own recipe names.
    LocatedMention[] ownMentionsOf(const ref ResolvedTarget t) @safe
    {
        LocatedMention[] found;
        foreach (f; t.settings.sourceFiles)
            if (f.startsWith(t.directory))
                if (auto src = source(f))
                    foreach (m; src.mentions)
                        found ~= LocatedMention(f, m);
        return found;
    }

    // The `isVersion` lint (BGV1) over one file.
    void lint(string path, const ref ScannedSource src, const ref BuildSettings s) @safe
    {
        if (path in linted || firstLintError !is null)
            return;
        linted[path] = true;
        bool reexports(const(char)[] module_) @safe => reexportsIsVersion(module_.idup, s.importPaths);
        foreach (use; isVersionUses(src.imports, src.moduleName, src.declaresIsVersion, candidates[path], &reexports))
            if (!use.literalArgument || !isPredefinedVersion(use.literal))
            {
                firstLintError = new PlanError(use.literalArgument
                    ? text("`isVersion!\"", use.literal, "\"` names no predefined version identifier;",
                        " a configuration's version would be pruned from it (BGV1, D34)")
                    : "`isVersion` takes a string literal naming a predefined version identifier"
                        ~ " (BGV1, D34)", path, use.line);
                return;
            }
    }

    // Whether `module_`'s public names include `sparkles.base.meta.isVersion`:
    // it is that module, or publicly imports one that does. Each module is
    // visited once, so neither a cycle nor the order of asking shows.
    bool reexportsIsVersion(string module_, const string[] importPaths) @safe
    {
        // As the roots say: another request's may resolve it otherwise.
        const key = module_ ~ "\0" ~ importPaths.join("\0");
        if (auto known = key in reexporting)
            return *known;
        bool[string] seen = [module_: true];
        string[] pending = [module_];
        bool result;
        while (pending.length && !result)
        {
            const m = pending[$ - 1];
            pending = pending[0 .. $ - 1];
            if (m == "sparkles.base.meta")
            {
                result = true;
                break;
            }
            const file = moduleFile(m, importPaths);
            auto src = file.length ? source(file) : null;
            if (src is null)
                continue;
            foreach (ref imp; src.imports)
                if (imp.public_ && imp.module_ !in seen
                    && (imp.bindings.length == 0 || imp.bindings.canFind!(b => b.name == "isVersion")))
                {
                    seen[imp.module_] = true;
                    pending ~= imp.module_;
                }
        }
        return reexporting[key] = result;
    }

    // The file a module name resolves to under `importPaths`, or null: from
    // the roots' listings, which the scans make anyway, so no lookup probes
    // a path that is not there.
    string moduleFile(string module_, const string[] importPaths) @safe
    {
        foreach (root; importPaths)
            if (auto f = module_ in modulesUnder(root))
                return *f;
        return null;
    }

    // The modules beneath `root`, by the name their path gives them.
    string[string] modulesUnder(string root) @safe
    {
        import std.algorithm.searching : endsWith;
        import std.array : replace;

        if (auto m = root in moduleIndex)
            return *m;
        string[string] index;
        foreach (f; list(root, ["*.d", "*.di"]))
        {
            if (f.length <= root.length + 1)
                continue;
            auto rel = f[root.length + 1 .. $];
            rel = rel[0 .. rel.endsWith(".di") ? $ - 3 : $ - 2];
            if (rel.endsWith("/package"))
                rel = rel[0 .. $ - "/package".length];
            const name = rel.replace("/", ".");
            // The first listed wins. D rejects `a.d` beside `a/package.d`, and a
            // `.d` and its `.di` declare the same imports.
            if (name !in index)
                index[name] = f;
        }
        moduleIndex[root] = index;
        return index;
    }
}

bool endsWithAny(string s, string a, string b) @safe pure nothrow @nogc
{
    import std.algorithm.searching : endsWith;

    return s.endsWith(a) || s.endsWith(b);
}

string platformText(const BuildPlatform p) @safe
    => text(p.config, "|", p.platform.join(","), "|", p.architecture.join(","), "|", p.compiler, "|",
        p.frontendVersion, "|", p.compilerVersion);

string hex(const ubyte[32] bytes) @safe pure nothrow
{
    static immutable digits = "0123456789abcdef";
    char[64] buf;
    foreach (i, b; bytes)
    {
        buf[2 * i] = digits[b >> 4];
        buf[2 * i + 1] = digits[b & 0xF];
    }
    return buf[].idup;
}

version (unittest)
{
    import sparkles.build_primitives.resolve.configure : ResolveRequest, resolve;
    import sparkles.build_primitives.resolve.tree : memoryTree;

    private enum linuxLdc = BuildPlatform(["linux", "posix"], ["x86_64"], "ldc", "ldc2", 2111, "1.41.0");
    private enum ldc = PlanOptions(ToolchainIdentity("ldc", "test-toolchain"));

    // Two test roots, `t1` and `t2`, each with a configuration-local version
    // and both on `mid`, which uses `leaf`. `mid` mentions `T1Only`; `leaf`
    // mentions neither.
    private string[string] fixtureFiles() @safe
    {
        return [
            "/r/dub.sdl": "name \"r\"\nsubPackage \"t1\"\nsubPackage \"t2\"\nsubPackage \"mid\"\nsubPackage \"leaf\"\n",
            "/r/t1/dub.sdl": "name \"t1\"\ndependency \"r:mid\" path=\"..\"\n"
                ~ "configuration \"library\" {\n}\nconfiguration \"unittest\" {\n    versions \"T1Only\"\n}\n",
            "/r/t1/source/t1.d": "module t1;\n",
            "/r/t2/dub.sdl": "name \"t2\"\ndependency \"r:mid\" path=\"..\"\n"
                ~ "configuration \"library\" {\n}\nconfiguration \"unittest\" {\n    versions \"T2Only\"\n}\n",
            "/r/t2/source/t2.d": "module t2;\n",
            "/r/mid/dub.sdl": "name \"mid\"\ndependency \"r:leaf\" path=\"..\"\n",
            "/r/mid/source/mid.d": "module mid;\nversion (T1Only) enum traced = true;\n",
            "/r/leaf/dub.sdl": "name \"leaf\"\n",
            "/r/leaf/source/leaf.d": "module leaf;\nint leaf;\n",
        ];
    }

    private Resolution resolvedIn(string[string] files, string pkg,
        VersionInheritance inheritance = VersionInheritance.faithful) @safe
    {
        auto r = resolve(ResolveRequest(directory: "/r", subPackage: pkg, buildType: "unittest",
            platform: linuxLdc, testRoot: true, inheritance: inheritance), memoryTree(files));
        assert(r.hasValue, r.hasError ? r.error.message : null);
        return r.value;
    }

    private VariantPlan planned(string[string] files, string[] packages...) @safe
    {
        auto tree = memoryTree(files);
        Resolution[] rs;
        foreach (p; packages)
        {
            auto r = resolve(ResolveRequest(directory: "/r", subPackage: p, buildType: "unittest",
                platform: linuxLdc, testRoot: true), tree);
            assert(r.hasValue, r.hasError ? r.error.message : null);
            rs ~= r.value;
        }
        auto plan = planVariants(rs, ldc, tree);
        assert(plan.hasValue, plan.hasError ? text(plan.error) : null);
        return plan.value;
    }

    private const(Variant) variantIn(const VariantPlan plan, size_t request, string pkg) @safe
    {
        foreach (i; plan.requests[request])
            if (plan.variants[i].package_ == pkg)
                return plan.variants[i];
        assert(false, "no variant of " ~ pkg);
    }
}

///
@("build_graph.variants.planVariants.prunesAndDedupes")
@safe unittest
{
    const plan = planned(fixtureFiles, ":t1", ":t2");

    // `leaf` mentions neither root's version: both prune it, and the two
    // requests share one `leaf`.
    const leaf1 = variantIn(plan, 0, "r:leaf"), leaf2 = variantIn(plan, 1, "r:leaf");
    assert(leaf1.key == leaf2.key);
    // One variant serves both: the dropped identifiers it records are the
    // first request's.
    assert(leaf1.prunedVersions == ["T1Only"] && leaf2.prunedVersions == ["T1Only"]);
    assert(!leaf1.settings.versions.canFind("T1Only"));
    assert(plan.variants.filter!(v => v.package_ == "r:leaf").array.length == 1);

    // `mid` mentions `T1Only`, so `t1`'s `mid` keeps it and differs from
    // `t2`'s, which prunes `T2Only`.
    const mid1 = variantIn(plan, 0, "r:mid"), mid2 = variantIn(plan, 1, "r:mid");
    assert(mid1.keptVersions == ["T1Only"] && mid1.settings.versions.canFind("T1Only"));
    assert(mid2.prunedVersions == ["T2Only"]);
    assert(mid1.key != mid2.key);

    // Two test roots, two `mid`s, one `leaf`.
    assert(plan.variants.length == 5);
}

@("build_graph.variants.planVariants.roles")
@safe unittest
{
    const plan = planned(fixtureFiles, ":t1");
    assert(variantIn(plan, 0, "r:t1").role == Role.testRoot);
    assert(variantIn(plan, 0, "r:mid").role == Role.dependencyLibrary);
    assert(variantIn(plan, 0, "r:leaf").role == Role.dependencyLibrary);
    // Planning again gives the same keys, in the same order.
    const again = planned(fixtureFiles, ":t1");
    assert(again.variants.map!(v => v.keyHex).array == plan.variants.map!(v => v.keyHex).array);
}

@("build_graph.variants.planVariants.stringBuiltConditionKeepsAll")
@safe unittest
{
    auto files = fixtureFiles;
    files["/r/leaf/source/leaf.d"] = "module leaf;\nmixin(\"version (\" ~ name ~ \") {}\");\n";
    const plan = planned(files, ":t1");
    const leaf = variantIn(plan, 0, "r:leaf");
    assert(leaf.keptVersions == ["T1Only"] && leaf.prunedVersions.length == 0);
    assert(leaf.keptAll.canFind("/r/leaf/source/leaf.d:2"), leaf.keptAll);
    assert(plan.conditions.length == 1 && plan.conditions[0].file == "/r/leaf/source/leaf.d");
}

@("build_graph.variants.planVariants.stringImportMentions")
@safe unittest
{
    auto files = fixtureFiles;
    files["/r/leaf/dub.sdl"] = "name \"leaf\"\nstringImportPaths \"views\"\n";
    files["/r/leaf/views/template.txt"] = "{% version (T1Only) %}\n";
    const plan = planned(files, ":t1");
    assert(variantIn(plan, 0, "r:leaf").keptVersions == ["T1Only"]);
}

@("build_graph.variants.planVariants.isVersionLint")
@safe unittest
{
    auto files = fixtureFiles;
    files["/r/leaf/source/leaf.d"] = "module leaf;\nimport sparkles.base.meta : isVersion;\n"
        ~ "enum ok = isVersion!\"linux\";\nenum bad = isVersion!\"T1Only\";\n"
        ~ "unittest { enum fine = isVersion!\"T1Only\"; }\n";
    auto tree = memoryTree(files);
    const r = resolve(ResolveRequest(directory: "/r", subPackage: ":t1", buildType: "unittest",
        platform: linuxLdc, testRoot: true), tree);
    const plan = planVariants([r.value], ldc, tree);
    assert(plan.hasError);
    assert(plan.error.file == "/r/leaf/source/leaf.d" && plan.error.line == 4, text(plan.error));
}

@("build_graph.variants.planVariants.divergentLint")
@safe unittest
{
    auto files = fixtureFiles;
    auto tree = memoryTree(files);
    const r = resolve(ResolveRequest(directory: "/r", subPackage: ":t1", buildType: "unittest",
        platform: linuxLdc, testRoot: true, inheritance: VersionInheritance.divergent), tree);
    assert(r.hasValue, r.hasError ? r.error.message : null);
    // `mid` tests `T1Only`, which `t1`'s configuration sets and the
    // divergent mode withholds.
    const plan = planVariants([r.value], ldc, tree);
    assert(plan.hasError);
    assert(plan.error.file == "/r/mid/source/mid.d" && plan.error.line == 2, text(plan.error));
    assert(plan.error.message.canFind("`r:mid` tests version `T1Only`"), plan.error.message);

    // `t2`'s version is tested by no dependency: it plans.
    const r2 = resolve(ResolveRequest(directory: "/r", subPackage: ":t2", buildType: "unittest",
        platform: linuxLdc, testRoot: true, inheritance: VersionInheritance.divergent), tree);
    assert(planVariants([r2.value], ldc, tree).hasValue);
}

@("build_graph.variants.planVariants.scansWhatIsReachable")
@safe unittest
{
    // `leaf` gains a module with a string-built condition. `mid` reads
    // `leaf`'s sources through its import paths, but imports nothing from
    // it, so `t2`'s `mid` still prunes `T2Only`.
    auto files = fixtureFiles;
    files["/r/leaf/source/gen.d"] = "module gen;\nmixin(\"version (\" ~ name ~ \") {}\");\n";
    assert(variantIn(planned(files, ":t2"), 0, "r:mid").prunedVersions == ["T2Only"]);

    // Once `mid` imports it, the condition is reachable: nothing is pruned.
    files["/r/mid/source/mid.d"] = "module mid;\nimport gen;\nversion (T1Only) enum traced = true;\n";
    const mid = variantIn(planned(files, ":t2"), 0, "r:mid");
    assert(mid.keptVersions == ["T2Only"] && mid.keptAll.canFind("/r/leaf/source/gen.d:2"), mid.keptAll);

    // A mention is reachable the same way: `mid` importing `leaf2`, which
    // tests `T2Only`, keeps it.
    files = fixtureFiles;
    files["/r/leaf/source/leaf2.d"] = "module leaf2;\nversion (T2Only) int x;\n";
    assert(variantIn(planned(files, ":t2"), 0, "r:mid").prunedVersions == ["T2Only"]);
    files["/r/mid/source/mid.d"] = "module mid;\nimport leaf2 : x;\n";
    assert(variantIn(planned(files, ":t2"), 0, "r:mid").keptVersions == ["T2Only"]);
}

@("build_graph.variants.planVariants.mixedInImportsWidenTheScan")
@safe unittest
{
    // A `mixin` that may import makes every file under the import roots
    // reachable, so `leaf2`'s mention keeps `T2Only` in `mid`.
    auto files = fixtureFiles;
    files["/r/leaf/source/leaf2.d"] = "module leaf2;\nversion (T2Only) int x;\n";
    files["/r/mid/source/mid.d"] = "module mid;\nmixin(\"import \" ~ which ~ \";\");\n";
    assert(variantIn(planned(files, ":t2"), 0, "r:mid").keptVersions == ["T2Only"]);
}

@("build_graph.variants.planVariants.unittestConditionsKeepNothing")
@safe unittest
{
    // A unittest block compiles only in its own package's test root, which
    // inherits nothing: its condition is reported and prunes as before.
    auto files = fixtureFiles;
    files["/r/leaf/source/leaf.d"] = "module leaf;\nunittest { mixin(\"version (\" ~ name ~ \") {}\"); }\n";
    const plan = planned(files, ":t1");
    assert(variantIn(plan, 0, "r:leaf").prunedVersions == ["T1Only"]);
    assert(plan.conditions.length == 1 && plan.conditions[0].insideUnittest);
}

@("build_graph.variants.planVariants.layoutLint")
@safe unittest
{
    import std.algorithm.searching : canFind;

    // A stand-in for `sparkles:unittest-layout`: a finding on every line
    // that says `version (unittest) int`, and the predicates it is given.
    bool sawPredicates;
    bool check(string path, const(char)[] source,
        scope bool delegate(const(char)[]) @safe dependedOn,
        scope bool delegate(const(char)[]) @safe versionSet,
        scope void delegate(uint, string) @safe finding) @safe
    {
        import std.string : lineSplitter;

        if (path.canFind("/leaf/"))
            sawPredicates = dependedOn("std.stdio") && dependedOn("leaf") && !dependedOn("absent.module")
                && !versionSet("T1Only");
        uint n;
        foreach (l; source.lineSplitter)
        {
            ++n;
            if (l.canFind("version (unittest) int"))
                finding(n, "a field");
        }
        return true;
    }

    auto files = fixtureFiles;
    files["/r/leaf/source/leaf.d"] = "module leaf;\nstruct S {\nversion (unittest) int x;\n}\n";
    auto tree = memoryTree(files);
    const r = resolve(ResolveRequest(directory: "/r", subPackage: ":t1", buildType: "unittest",
        platform: linuxLdc, testRoot: true), tree);

    // In-tree: the plan fails, naming the place.
    auto options = PlanOptions(ToolchainIdentity("ldc", "test-toolchain"), &check);
    const failed = planVariants([r.value], options, tree);
    assert(failed.hasError && failed.error.file == "/r/leaf/source/leaf.d" && failed.error.line == 3,
        text(failed.error));
    assert(sawPredicates);
    // The test root's own files are not a library's: `t1` is not linted.

    // From the registry: reported, and the plan stands.
    options.registry = ["r"];
    const reported = planVariants([r.value], options, tree);
    assert(reported.hasValue);
    assert(reported.value.layout.length == 1 && reported.value.layout[0].registry);
}

/// BGG6: a generator's tool is planned for the host, whatever the platform of
/// the variant that reads its output; a WebAssembly variant's tool still
/// runs on the build machine.
@("build_graph.variants.planVariants.generatorToolIsHost")
@safe unittest
{
    import sparkles.build_primitives.resolve.configure : ResolveRequest, resolve;
    import sparkles.build_primitives.resolve.tree : memoryTree;

    auto tree = memoryTree([
        "/r/dub.sdl": "name \"r\"\nsubPackage \"g\"\n",
        "/r/g/dub.sdl": "name \"g\"\nstringImportPaths \"gen\"\n"
            ~ "preGenerateCommands `\"$DUB_EXE\" --single \"${PACKAGE_DIR}/tool.d\" -- \"${PACKAGE_DIR}/gen\"`\n",
        "/r/g/source/g.d": "module g;\n",
        "/r/g/tool.d": "/+ dub.sdl:\n    name \"tool\"\n+/\nmodule tool;\nvoid main() {}\n",
    ]);
    auto wasm = BuildPlatform(["wasi"], ["wasm32"], "ldc", "ldc2", 2113, "1.43.0");
    auto host = BuildPlatform(["linux", "posix"], ["x86_64"], "ldc", "ldc2", 2113, "1.43.0");
    auto r = resolve(ResolveRequest(directory: "/r", subPackage: ":g", platform: wasm), tree);
    assert(r.hasValue, r.hasError ? r.error.message : null);
    auto options = PlanOptions(ToolchainIdentity("ldc", "toolchain-1"));
    options.build = host;
    const plan = planVariants([r.value], options, tree);
    assert(plan.hasValue, plan.hasError ? plan.error.message : null);
    assert(plan.value.generators.length == 1);
    const tool = &plan.value.variants[plan.value.generators[0].tool];
    assert(tool.role == Role.application && tool.platform == host, text(tool.platform));
    // Its reader is the WebAssembly variant.
    foreach (ref v; plan.value.variants)
        if (v.package_ == "r:g")
            assert(v.platform == wasm);
}

/// BGH3, BGH6: two WASI previews share every dub identifier, so only their
/// `config` tells their variants apart; and a host's `libs` resolve through
/// its own `pkg-config` alone, so one whose toolchain names none refuses
/// them, naming what is missing.
@("build_graph.variants.hostPlatforms")
@safe unittest
{
    import std.algorithm.searching : canFind;
    import sparkles.build_primitives.resolve.configure : ResolveRequest, resolve;
    import sparkles.build_primitives.resolve.tree : memoryTree;

    auto tree = memoryTree([
        "/r/dub.sdl": "name \"r\"\nsubPackage \"m\"\nsubPackage \"c\"\n",
        "/r/m/dub.sdl": "name \"m\"\ntargetType \"executable\"\n",
        "/r/m/source/app.d": "module app;\n",
        "/r/c/dub.sdl": "name \"c\"\ntargetType \"executable\"\nlibs \"freetype2\"\n",
        "/r/c/source/app.d": "module app;\n",
    ]);
    auto build = BuildPlatform(["linux", "posix"], ["x86_64"], "ldc", "ldc2", 2113, "1.43.0",
        "x86_64-unknown-linux-gnu");
    BuildPlatform wasi(string config) => BuildPlatform(["posix", "wasm", "wasi"], ["wasm32"], "ldc", "ldc2", 2113,
        "1.43.0", config);
    auto options = PlanOptions(ToolchainIdentity("ldc", "build-toolchain"));
    options.build = build;
    options.hostToolchains["wasm32-unknown-wasip1"] = ToolchainIdentity("ldc", "wasi-toolchain");
    options.hostToolchains["wasm32-unknown-wasip2"] = ToolchainIdentity("ldc", "wasi-toolchain");

    auto p1 = resolve(ResolveRequest(directory: "/r", subPackage: ":m", platform: wasi("wasm32-unknown-wasip1")), tree);
    auto p2 = resolve(ResolveRequest(directory: "/r", subPackage: ":m", platform: wasi("wasm32-unknown-wasip2")), tree);
    assert(p1.hasValue && p2.hasValue);
    const both = planVariants([p1.value, p2.value], options, tree);
    assert(both.hasValue, both.hasError ? both.error.message : null);
    assert(both.value.variants.length == 2 && both.value.variants[0].key != both.value.variants[1].key,
        "a variant per preview");
    assert(both.value.variants[0].toolchain.identity == "wasi-toolchain");

    auto c = resolve(ResolveRequest(directory: "/r", subPackage: ":c", platform: wasi("wasm32-unknown-wasip1")), tree);
    assert(c.hasValue);
    const refused = planVariants([c.value], options, tree);
    assert(refused.hasError && refused.error.message.canFind("freetype2")
        && refused.error.message.canFind("wasm32-unknown-wasip1"), refused.hasError ? refused.error.message : null);

    // A host the plan has no toolchain for is refused, never built with the
    // build platform's; so is a recipe that names its own target.
    auto p3 = resolve(ResolveRequest(directory: "/r", subPackage: ":m", platform: wasi("wasm32-unknown-wasip3")), tree);
    assert(p3.hasValue);
    const unknown = planVariants([p3.value], options, tree);
    assert(unknown.hasError && unknown.error.message.canFind("wasm32-unknown-wasip3")
        && unknown.error.message.canFind("no toolchain"), unknown.hasError ? unknown.error.message : null);
    auto t = memoryTree([
        "/t/dub.sdl": "name \"t\"\ntargetType \"executable\"\ndflags \"-mtriple=x86_64-unknown-linux-gnu\"\n",
        "/t/source/app.d": "module app;\n",
    ]);
    auto own = resolve(ResolveRequest(directory: "/t", platform: wasi("wasm32-unknown-wasip1")), t);
    assert(own.hasValue);
    const overriding = planVariants([own.value], options, t);
    assert(overriding.hasError && overriding.error.message.canFind("sets its own target"),
        overriding.hasError ? overriding.error.message : null);

    // A Windows DLL is left to dub.
    auto dll = memoryTree([
        "/d/dub.sdl": "name \"d\"\ntargetType \"dynamicLibrary\"\n",
        "/d/source/d.d": "module d;\n",
    ]);
    auto windows = BuildPlatform(["windows"], ["x86_64"], "ldc", "ldc2", 2113, "1.43.0", "x86_64-pc-windows-msvc");
    auto onWindows = resolve(ResolveRequest(directory: "/d", platform: windows), dll);
    assert(onWindows.hasValue);
    auto native = PlanOptions(ToolchainIdentity("ldc", "build-toolchain"));
    native.build = windows;
    const refusedDll = planVariants([onWindows.value], native, dll);
    assert(refusedDll.hasError && refusedDll.error.message.canFind("Windows shared library"),
        refusedDll.hasError ? refusedDll.error.message : null);
}

/// BGV1: two requests whose roots resolve to one variant, flags alike, but
/// whose tests run differently, are refused.
@("build_graph.variants.planVariants.profilesThatTestOneVariantApart")
@safe unittest
{
    import sparkles.build_graph.actions : TestLeg;
import sparkles.build_graph.canonicalize : canonicalizeDFlags;
    import sparkles.build_primitives.resolve.configure : ResolveRequest, resolve;
    import sparkles.build_primitives.resolve.platform : BuildPlatform;
    import sparkles.build_primitives.resolve.tree : memoryTree;
    import sparkles.build_primitives.task.action : EnvEntry;

    auto tree = memoryTree([
        "/r/dub.sdl": "name \"r\"\nconfiguration \"library\" {\n}\nconfiguration \"unittest\" {\n}\n",
        "/r/source/r.d": "module r;\n",
    ]);
    const platform = BuildPlatform(["linux", "posix"], ["x86_64"], "ldc", "ldc2", 2111, "1.41.0");
    Resolution[] rs;
    foreach (_; 0 .. 2)
    {
        auto r = resolve(ResolveRequest(directory: "/r", buildType: "unittest", platform: platform.dup,
            testRoot: true), tree);
        assert(r.hasValue, r.hasError ? r.error.message : null);
        rs ~= r.value;
    }
    auto options = PlanOptions(ToolchainIdentity("ldc", "toolchain-1"));
    options.profiles = [RequestProfile(null, null, [TestLeg(1, true, "serial")]),
        RequestProfile(null, [EnvEntry("ASAN_OPTIONS", "x")])];
    const refused = planVariants(rs, options, tree);
    assert(refused.hasError && refused.error.message.canFind("different test legs or variables"));
    // Alike, they share the variant.
    options.profiles = [RequestProfile.init, RequestProfile.init];
    const shared_ = planVariants(rs, options, tree);
    assert(shared_.hasValue && shared_.value.requests[0] == shared_.value.requests[1]);
}
