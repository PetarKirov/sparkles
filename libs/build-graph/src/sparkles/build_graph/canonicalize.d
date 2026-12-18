/**
Toolchain `execv` canonicalization schemas for `sparkles:build-graph` (BGA6, BGV1, D64).

Defines declarative `sparkles:core-cli` `ArgvSchema` descriptors for `ldc2` and
`dmd` so equivalent compiler/linker invocations collapse to one canonical normal
form before execution and before entering variant/action keys. Unrecognized
flags act as soundness barriers (everything from the first unrecognized flag
onward is emitted verbatim), and unrecognized executables pass through unchanged.
*/
module sparkles.build_graph.canonicalize;

import std.algorithm.searching : startsWith;
import std.path : baseName;

import sparkles.core_cli.args : ArgvSchema, canonicalizeArgv, FlagAlgebra, FlagDialect, FlagSpec,
    PreparedArgvSchema, prepareSchema;

@safe:

/// Canonicalization schema for `ldc2` (and `ldmd2`).
ArgvSchema ldc2Schema() @safe pure
{
    ArgvSchema s;
    s.toolName = "ldc2";
    s.dialect = FlagDialect.singleDashLong;

    // Commutative idempotent toggles and multi-value set flags (deduped + sorted).
    // LDC accepts both single-dash and double-dash spellings for long flags.
    foreach (flag; [
        "-lib", "-c", "-oq", "-singleobj", "-allinst", "-linkonce-templates",
        "-unittest", "-cov", "-cov=ctfe", "-release",
        "-betterC", "-d-debug", "-cleanup-obj", "-vcolumns",
        "-fdmd-trace-functions", "-v", "-o-", "-lowmem", "-shared",
    ])
        s.addFlag(FlagSpec(canonicalName: flag, aliases: ["-" ~ flag], algebra: FlagAlgebra.commutative));

    foreach (vflag; ["-preview", "-revert", "-d-version", "-fsanitize"])
        s.addFlag(FlagSpec(canonicalName: vflag, aliases: ["-" ~ vflag], takesValue: true, valueSeparator: "=",
            algebra: FlagAlgebra.commutative));

    // `-d-debug=<ident>` is distinct from bare `-d-debug` (`prefixOnly` matches after `-d-debug`).
    s.addFlag(FlagSpec(canonicalName: "-d-debug=", aliases: ["--d-debug="], takesValue: true, prefixOnly: true,
        valueSeparator: "", algebra: FlagAlgebra.commutative));

    // Last-wins overrides (right-zero semigroup).
    foreach (opt; ["-O", "-O0", "-O1", "-O2", "-O3", "-Os", "-Oz"])
        s.addFlag(FlagSpec(canonicalName: opt, aliases: ["-" ~ opt], algebra: FlagAlgebra.lastWins, overrideGroup: "opt"));

    // LDC treats `-w` and `-wi` as assignments to the same warning setting.
    s.addFlag(FlagSpec(canonicalName: "-w", aliases: ["--w"], algebra: FlagAlgebra.lastWins, overrideGroup: "warnings"));
    s.addFlag(FlagSpec(canonicalName: "-wi", aliases: ["--wi"], algebra: FlagAlgebra.lastWins, overrideGroup: "warnings"));

    // LDC treats `-d`, `-dw`, and `-de` as assignments to the same deprecation setting.
    s.addFlag(FlagSpec(canonicalName: "-d", aliases: ["--d"], algebra: FlagAlgebra.lastWins, overrideGroup: "deprecations"));
    s.addFlag(FlagSpec(canonicalName: "-dw", aliases: ["--dw"], algebra: FlagAlgebra.lastWins, overrideGroup: "deprecations"));
    s.addFlag(FlagSpec(canonicalName: "-de", aliases: ["--de"], algebra: FlagAlgebra.lastWins, overrideGroup: "deprecations"));

    // LDC treats `-g`, `-gc`, and `--gline-tables-only` as assignments to the same debug-info setting.
    s.addFlag(FlagSpec(canonicalName: "-g", aliases: ["--g"], algebra: FlagAlgebra.lastWins, overrideGroup: "debuginfo"));
    s.addFlag(FlagSpec(canonicalName: "-gc", aliases: ["--gc"], algebra: FlagAlgebra.lastWins, overrideGroup: "debuginfo"));
    s.addFlag(FlagSpec(canonicalName: "--gline-tables-only", aliases: ["-gline-tables-only"],
        algebra: FlagAlgebra.lastWins, overrideGroup: "debuginfo"));

    s.addFlag(FlagSpec(canonicalName: "--link-defaultlib-shared", aliases: ["-link-defaultlib-shared"],
        acceptsEqualsOnBool: true, algebra: FlagAlgebra.lastWins, overrideGroup: "linkDefaultlibShared"));
    s.addFlag(FlagSpec(canonicalName: "-enable-inlining", aliases: ["--enable-inlining"],
        acceptsEqualsOnBool: true, algebra: FlagAlgebra.lastWins, overrideGroup: "enableInlining"));
    // `-enable-cross-module-inlining=false` turns off what a dependency's bare flag turned on.
    s.addFlag(FlagSpec(canonicalName: "-enable-cross-module-inlining", aliases: ["--enable-cross-module-inlining"],
        acceptsEqualsOnBool: true, algebra: FlagAlgebra.lastWins, overrideGroup: "enableCrossModuleInlining"));
    s.addFlag(FlagSpec(canonicalName: "-enable-color", aliases: ["--enable-color"],
        acceptsEqualsOnBool: true, algebra: FlagAlgebra.lastWins, overrideGroup: "enableColor"));

    s.addFlag(FlagSpec(canonicalName: "--linker", aliases: ["-linker"], takesValue: true,
        valueSeparator: "=", algebra: FlagAlgebra.lastWins, overrideGroup: "linker"));
    foreach (lw; ["-checkaction", "-boundscheck", "-mcpu", "-mtriple", "-defaultlib", "-gcc", "-of", "-od",
        "-fvisibility", "-relocation-model", "-flto", "-mexec-model"])
        s.addFlag(FlagSpec(canonicalName: lw, aliases: ["-" ~ lw], takesValue: true, valueSeparator: "=",
            algebra: FlagAlgebra.lastWins));
    s.addFlag(FlagSpec(canonicalName: "--cov-increment", aliases: ["-cov-increment"], takesValue: true,
        valueSeparator: "=", algebra: FlagAlgebra.lastWins));

    // LDC `--makedeps*=<file>` flags are last-wins and do not consume a space-separated
    // next token (bare `--makedeps` prints to stdout and acts as a soundness barrier).
    foreach (md; ["--makedeps", "--makedeps-probes", "--makedeps-absent", "--makedeps-digests", "--makedeps-bodies"])
        s.addFlag(FlagSpec(canonicalName: md, aliases: [md[1 .. $]], takesValue: true,
            separateValue: false, valueSeparator: "=", algebra: FlagAlgebra.lastWins));

    // Left-absorptive ordered flags (preserve relative order, dedup repeats).
    s.addFlag(FlagSpec(canonicalName: "-I", takesValue: true, prefixAttached: true,
        valueSeparator: "=", algebra: FlagAlgebra.firstWinsOrdered));
    s.addFlag(FlagSpec(canonicalName: "-J", takesValue: true, prefixAttached: true,
        valueSeparator: "=", algebra: FlagAlgebra.firstWinsOrdered));
    s.addFlag(FlagSpec(canonicalName: "-P-I", takesValue: true, prefixOnly: true,
        valueSeparator: "", algebra: FlagAlgebra.firstWinsOrdered));
    s.addFlag(FlagSpec(canonicalName: "-L-L", takesValue: true, prefixOnly: true,
        valueSeparator: "", algebra: FlagAlgebra.firstWinsOrdered));

    // Order-sensitive sequences (free monoid: exact order & repeats preserved).
    // Prefix maps can repeat with different targets (later entries win on overlap).
    // `-mdcompute-targets` is cumulative in LDC (multiple flags emit multiple device targets).
    s.addFlag(FlagSpec(canonicalName: "-mdcompute-targets", aliases: ["--mdcompute-targets"],
        takesValue: true, valueSeparator: "=", algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "--ffile-prefix-map", aliases: ["-ffile-prefix-map"],
        takesValue: true, valueSeparator: "=", algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "--fdebug-prefix-map", aliases: ["-fdebug-prefix-map"],
        takesValue: true, valueSeparator: "=", algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "-L-l", takesValue: true, prefixOnly: true,
        valueSeparator: "", algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "-L", takesValue: true, prefixOnly: true,
        valueSeparator: "", algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "-P-D", takesValue: true, prefixOnly: true,
        valueSeparator: "", algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "-P-U", takesValue: true, prefixOnly: true,
        valueSeparator: "", algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "-Xcc", aliases: ["--Xcc"], takesValue: true,
        valueSeparator: "=", algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "-conf", aliases: ["--conf"], takesValue: true,
        valueSeparator: "=", algebra: FlagAlgebra.ordered));

    return s;
}

/// Canonicalization schema for `dmd`.
ArgvSchema dmdSchema() @safe pure
{
    ArgvSchema s;
    s.toolName = "dmd";
    s.dialect = FlagDialect.singleDashLong;

    // Commutative idempotent toggles and multi-value set flags.
    foreach (flag; [
        "-lib", "-c", "-allinst", "-unittest", "-cov", "-cov=ctfe", "-release",
        "-inline", "-betterC", "-debug", "-O", "-fPIC", "-vcolumns",
        "-gs", "-profile", "-profile=gc", "-v", "-o-", "-lowmem", "-shared",
    ])
        s.addFlag(FlagSpec(canonicalName: flag, algebra: FlagAlgebra.commutative));

    s.addFlag(FlagSpec(canonicalName: "-version", takesValue: true, separateValue: false, valueSeparator: "=",
        algebra: FlagAlgebra.commutative));
    s.addFlag(FlagSpec(canonicalName: "-debug=", takesValue: true, prefixOnly: true, valueSeparator: "",
        algebra: FlagAlgebra.commutative));

    // In DMD, `-preview=X` and `-revert=X` override each other in order (last wins).
    foreach (vflag; ["-preview", "-revert"])
        s.addFlag(FlagSpec(canonicalName: vflag, takesValue: true, separateValue: false, valueSeparator: "=",
            algebra: FlagAlgebra.ordered));

    // Last-wins overrides.
    s.addFlag(FlagSpec(canonicalName: "-w", algebra: FlagAlgebra.lastWins, overrideGroup: "warnings"));
    s.addFlag(FlagSpec(canonicalName: "-wi", algebra: FlagAlgebra.lastWins, overrideGroup: "warnings"));
    s.addFlag(FlagSpec(canonicalName: "-d", algebra: FlagAlgebra.lastWins, overrideGroup: "deprecations"));
    s.addFlag(FlagSpec(canonicalName: "-dw", algebra: FlagAlgebra.lastWins, overrideGroup: "deprecations"));
    s.addFlag(FlagSpec(canonicalName: "-de", algebra: FlagAlgebra.lastWins, overrideGroup: "deprecations"));
    s.addFlag(FlagSpec(canonicalName: "-color", acceptsEqualsOnBool: true,
        algebra: FlagAlgebra.lastWins, overrideGroup: "color"));
    s.addFlag(FlagSpec(canonicalName: "-L-fuse-ld", takesValue: true, separateValue: false, valueSeparator: "=",
        algebra: FlagAlgebra.lastWins, overrideGroup: "linker"));
    foreach (lw; ["-checkaction", "-boundscheck", "-mcpu", "-defaultlib", "-of", "-od"])
        s.addFlag(FlagSpec(canonicalName: lw, takesValue: true, separateValue: false, valueSeparator: "=",
            algebra: FlagAlgebra.lastWins));

    // Left-absorptive ordered flags & search paths (DMD never accepts space-separated `-I path`).
    s.addFlag(FlagSpec(canonicalName: "-g", algebra: FlagAlgebra.lastWins, overrideGroup: "debuginfo"));
    s.addFlag(FlagSpec(canonicalName: "-I", takesValue: true, prefixAttached: true, separateValue: false,
        valueSeparator: "=", algebra: FlagAlgebra.firstWinsOrdered));
    s.addFlag(FlagSpec(canonicalName: "-J", takesValue: true, prefixAttached: true, separateValue: false,
        valueSeparator: "=", algebra: FlagAlgebra.firstWinsOrdered));
    s.addFlag(FlagSpec(canonicalName: "-P-I", takesValue: true, prefixOnly: true,
        valueSeparator: "", algebra: FlagAlgebra.firstWinsOrdered));
    s.addFlag(FlagSpec(canonicalName: "-P=-I", takesValue: true, prefixOnly: true,
        valueSeparator: "", algebra: FlagAlgebra.firstWinsOrdered));
    s.addFlag(FlagSpec(canonicalName: "-L-L", takesValue: true, prefixOnly: true,
        valueSeparator: "", algebra: FlagAlgebra.firstWinsOrdered));

    // Order-sensitive sequences.
    // DMD rejects duplicate `-makedeps=<file>`, so keep it `ordered` (not `lastWins`).
    s.addFlag(FlagSpec(canonicalName: "-makedeps", takesValue: true, separateValue: false, valueSeparator: "=",
        algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "-ffile-prefix-map",
        takesValue: true, separateValue: false, valueSeparator: "=", algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "-L-l", takesValue: true, prefixOnly: true,
        valueSeparator: "", algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "-L", takesValue: true, prefixOnly: true,
        valueSeparator: "", algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "-P-D", takesValue: true, prefixOnly: true,
        valueSeparator: "", algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "-P-U", takesValue: true, prefixOnly: true,
        valueSeparator: "", algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "-Xcc", takesValue: true, separateValue: false,
        valueSeparator: "=", algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "-conf", takesValue: true, separateValue: false,
        valueSeparator: "=", algebra: FlagAlgebra.ordered));

    return s;
}

private static immutable PreparedArgvSchema preparedLdc2 = prepareSchema(ldc2Schema());
private static immutable PreparedArgvSchema preparedDmd = prepareSchema(dmdSchema());

/// Canonicalizes `argv` for a recognized toolchain executable (`ldc2`, `ldmd2`, `dmd`);
/// when `vendor` is provided (`"ldc"` or `"dmd"`), it takes precedence over `argv[0]`.
/// Unrecognized executables return `argv` unchanged (sound fallback).
string[] canonicalizeToolArgv(const string[] argv, string vendor = null) @safe pure
{
    if (argv.length <= 1)
        return argv.dup;
    if (vendor == "ldc")
        return canonicalizeArgv(preparedLdc2, argv, preserveProgram: true);
    if (vendor == "dmd")
        return canonicalizeArgv(preparedDmd, argv, preserveProgram: true);
    const tool = argv[0].baseName;
    if (tool == "ldc2" || tool.startsWith("ldc2-") || tool == "ldmd2")
        return canonicalizeArgv(preparedLdc2, argv, preserveProgram: true);
    if (tool == "dmd" || tool.startsWith("dmd-"))
        return canonicalizeArgv(preparedDmd, argv, preserveProgram: true);
    return argv.dup;
}

/// Canonicalizes `dflags` for variant keying (BGV1) according to compiler vendor.
/// Caches results per `(vendor, dflags)` in a bounded thread-local map so
/// identical `dflags` across variants are canonicalized once.
string[] canonicalizeDFlags(string vendor, const string[] dflags) @safe
{
    if (dflags.length == 0)
        return null;
    if (vendor != "ldc" && vendor != "dmd")
        return dflags.dup;

    static struct CacheKey
    {
        string vendor;
        const(string)[] dflags;
    }
    static string[][CacheKey] cache;
    const key = CacheKey(vendor, dflags);
    if (auto hit = key in cache)
        return (*hit).dup;

    const ref schema = vendor == "ldc" ? preparedLdc2 : preparedDmd;
    auto res = canonicalizeArgv(schema, dflags, preserveProgram: false);
    if (cache.length < 512)
    {
        const(string)[] ownedKey = dflags.dup;
        cache[CacheKey(vendor, ownedKey)] = res.dup;
    }
    return res;
}

@("build_graph.canonicalize.ldc2.crossModuleInliningLastWins")
@safe unittest
{
    // A dependency's bare flag, then a build type's `=false`: the last one wins,
    // and the canonical form is idempotent.
    const canon = canonicalizeToolArgv(["ldc2", "-enable-cross-module-inlining", "-lib",
        "-enable-cross-module-inlining=false", "a.d"]);
    assert(canon == ["ldc2", "-lib", "-enable-cross-module-inlining=false", "a.d"]);
    assert(canonicalizeToolArgv(canon) == canon);
    const bare = canonicalizeToolArgv(["ldc2", "-enable-cross-module-inlining", "-lib",
        "-enable-cross-module-inlining", "a.d"]);
    assert(bare == ["ldc2", "-lib", "-enable-cross-module-inlining", "a.d"]);
}

@("build_graph.canonicalize: collapses repeated diamond dflags and preserves order-sensitive args")
@safe unittest
{
    // Simulate diamond-duplicated ldc2 flags from `dub` upward merging.
    const raw = [
        "/nix/store/x-ldc/bin/ldc2",
        "-lib", "-oq",
        "-preview=in", "-preview=dip1000", "--linker=lld",
        "-preview=in", "-preview=dip1000", "--linker=lld",
        "-linkonce-templates", "-linkonce-templates",
        "-O0", "-O2",
        "-I=libs/base/src", "-I=libs/ui/src", "-I=libs/base/src",
        "-L-L/nix/store/a/lib", "-L-L/nix/store/b/lib", "-L-L/nix/store/a/lib",
        "-L-lfoo", "-L-lbar", "-L-lfoo",
        "src/app.d",
    ];
    const canon = canonicalizeToolArgv(raw);
    assert(canon == [
        "/nix/store/x-ldc/bin/ldc2",
        "-lib", "-linkonce-templates", "-oq", "-preview=dip1000", "-preview=in",
        "--linker=lld", "-O2",
        "-I=libs/base/src", "-I=libs/ui/src",
        "-L-L/nix/store/a/lib", "-L-L/nix/store/b/lib",
        "-L-lfoo", "-L-lbar", "-L-lfoo",
        "src/app.d",
    ]);
    // Idempotence.
    assert(canonicalizeToolArgv(canon) == canon);

    // Unknown tool falls back to raw argv unchanged.
    const unknown = ["/usr/bin/my-gen", "-a", "-a", "x"];
    assert(canonicalizeToolArgv(unknown) == unknown);

    // BGV1 variant dflags equivalence across permutations & duplicates.
    assert(canonicalizeDFlags("ldc", ["-preview=in", "-preview=dip1000", "--linker=lld", "-preview=in"])
        == canonicalizeDFlags("ldc", ["--linker=lld", "-preview=dip1000", "-preview=in"]));

    // -w / -wi are mutually overriding (last wins).
    assert(canonicalizeDFlags("ldc", ["-w", "-wi"]) == ["-wi"]);
    assert(canonicalizeDFlags("ldc", ["-wi", "-w"]) == ["-w"]);

    // -g / --gline-tables-only share the debuginfo override group (last wins).
    assert(canonicalizeDFlags("ldc", ["-g", "--gline-tables-only", "-g"]) == ["-g"]);
    assert(canonicalizeDFlags("ldc", ["-g", "--gline-tables-only"]) == ["--gline-tables-only"]);

    // --boundscheck and -boundscheck share the same canonical last-wins slot.
    assert(canonicalizeDFlags("ldc", ["--boundscheck=off", "-boundscheck=on"]) == ["-boundscheck=on"]);
    assert(canonicalizeDFlags("ldc", ["-boundscheck=on", "--boundscheck=off"]) == ["-boundscheck=off"]);

    // Prefix maps preserve exact order and repetitions.
    assert(canonicalizeDFlags("ldc", [
        "--ffile-prefix-map=/r=/a", "--ffile-prefix-map=/r=/b", "--ffile-prefix-map=/r=/a"])
        == ["--ffile-prefix-map=/r=/a", "--ffile-prefix-map=/r=/b", "--ffile-prefix-map=/r=/a"]);

    // -Xcc keeps its operand attached and does not reorder -g out of it.
    const xcc = canonicalizeToolArgv(["ldc2", "-Xcc", "-g", "a.d"]);
    assert(xcc == ["ldc2", "-Xcc=-g", "a.d"]);

    // -fvisibility / -relocation-model / --link-defaultlib-shared are last-wins.
    assert(canonicalizeDFlags("ldc", ["-fvisibility=hidden", "-fvisibility=public"])
        == ["-fvisibility=public"]);

    // Single-element dflags still normalize (e.g. -Isrc == -I=src).
    assert(canonicalizeDFlags("ldc", ["-Isrc"]) == canonicalizeDFlags("ldc", ["-Isrc", "-Isrc"]));

    // DMD -preview / -revert preserve relative order (last wins in DMD).
    assert(canonicalizeDFlags("dmd", ["-revert=dip1000", "-preview=dip1000"])
        == ["-revert=dip1000", "-preview=dip1000"]);
    assert(canonicalizeDFlags("dmd", ["-preview=dip1000", "-revert=dip1000"])
        == ["-preview=dip1000", "-revert=dip1000"]);

    // DMD never accepts space-separated `-I path` or `-of path`; keep them verbatim.
    assert(canonicalizeToolArgv(["dmd", "-I", "src/a.d"]) == ["dmd", "-I", "src/a.d"]);
    assert(canonicalizeToolArgv(["dmd", "-of", "src/a.d"]) == ["dmd", "-of", "src/a.d"]);
    // Attached and `=` forms still normalize.
    assert(canonicalizeToolArgv(["dmd", "-Isrc", "-I=src", "a.d"]) == ["dmd", "-I=src", "a.d"]);

    // Invalid flag spellings (`-O=3`, `-g=false` on LDC; `-gc` on DMD) act as
    // soundness barriers so a later valid flag never silently drops them.
    assert(canonicalizeToolArgv(["ldc2", "-O=3", "-O2", "a.d"]) == ["ldc2", "-O=3", "-O2", "a.d"]);
    assert(canonicalizeToolArgv(["ldc2", "-g=false", "-g", "a.d"]) == ["ldc2", "-g=false", "-g", "a.d"]);
    assert(canonicalizeToolArgv(["dmd", "-gc", "-g", "a.d"]) == ["dmd", "-gc", "-g", "a.d"]);

    // Vendor parameter overrides argv[0] basename dispatch.
    assert(canonicalizeToolArgv(["custom-cc", "-preview=in", "-revert=in"], "dmd")
        == ["custom-cc", "-preview=in", "-revert=in"]);
    assert(canonicalizeToolArgv(["custom-cc", "-revert=in", "-preview=in"], "ldc")
        == ["custom-cc", "-preview=in", "-revert=in"]);

    // LDC `--makedeps*` flags are last-wins and do not consume space-separated next arg.
    assert(canonicalizeToolArgv([
        "ldc2", "-makedeps=a", "--makedeps=b",
        "-makedeps-probes=p1", "--makedeps-probes=p2",
        "--makedeps-absent=ab1", "--makedeps-absent=ab2",
        "--makedeps-digests=d1", "--makedeps-digests=d2",
        "-makedeps-bodies=b1", "--makedeps-bodies=b2",
        "-preview=in", "-preview=in", "a.d",
    ]) == [
        "ldc2", "-preview=in",
        "--makedeps=b", "--makedeps-absent=ab2", "--makedeps-bodies=b2", "--makedeps-digests=d2", "--makedeps-probes=p2",
        "a.d",
    ]);
    // Bare `--makedeps` (prints to stdout) acts as a barrier.
    assert(canonicalizeToolArgv(["ldc2", "--makedeps", "-lib", "-lib", "a.d"])
        == ["ldc2", "--makedeps", "-lib", "-lib", "a.d"]);
    // DMD `-makedeps=` is ordered (DMD rejects duplicates), so duplicates remain.
    assert(canonicalizeToolArgv(["dmd", "-makedeps=a", "-makedeps=b", "-lib", "-lib", "a.d"])
        == ["dmd", "-lib", "-makedeps=a", "-makedeps=b", "a.d"]);
}

@("build_graph.canonicalize: seeded property tests for ldc2Schema and dmdSchema")
@safe unittest
{
    import std.algorithm.searching : startsWith;
    import std.format : format;
    import std.random : Mt19937, randomShuffle, uniform;
    import std.range : lockstep;

    static struct TokenCase
    {
        string[] raw;      // 1 or 2 argv tokens (complete flag)
        string canonKey;   // canonical key in reference model ("" for ordered/positional)
        string[] canonOut; // canonical output tokens
        string groupKey;   // lastWins group key (or "")
        FlagAlgebra alg;
        bool isBarrier;
    }

    static TokenCase[] ldcPool()
    {
        return [
            // Commutative
            TokenCase(["-lib"], "-lib", ["-lib"], "", FlagAlgebra.commutative),
            TokenCase(["--lib"], "-lib", ["-lib"], "", FlagAlgebra.commutative),
            TokenCase(["-oq"], "-oq", ["-oq"], "", FlagAlgebra.commutative),
            TokenCase(["-cov=ctfe"], "-cov=ctfe", ["-cov=ctfe"], "", FlagAlgebra.commutative),
            TokenCase(["-preview=in"], "-preview\0=in", ["-preview=in"], "", FlagAlgebra.commutative),
            TokenCase(["--preview=dip1000"], "-preview\0=dip1000", ["-preview=dip1000"], "", FlagAlgebra.commutative),
            TokenCase(["-d-version=Foo"], "-d-version\0=Foo", ["-d-version=Foo"], "", FlagAlgebra.commutative),
            TokenCase(["-d-debug=Bar"], "-d-debug=\0Bar", ["-d-debug=Bar"], "", FlagAlgebra.commutative),
            // Last-wins
            TokenCase(["-O0"], "g:opt", ["-O0"], "g:opt", FlagAlgebra.lastWins),
            TokenCase(["--O3"], "g:opt", ["-O3"], "g:opt", FlagAlgebra.lastWins),
            TokenCase(["-w"], "g:warnings", ["-w"], "g:warnings", FlagAlgebra.lastWins),
            TokenCase(["-wi"], "g:warnings", ["-wi"], "g:warnings", FlagAlgebra.lastWins),
            TokenCase(["-g"], "g:debuginfo", ["-g"], "g:debuginfo", FlagAlgebra.lastWins),
            TokenCase(["--gline-tables-only"], "g:debuginfo", ["--gline-tables-only"], "g:debuginfo", FlagAlgebra.lastWins),
            TokenCase(["-makedeps=d1"], "f:--makedeps", ["--makedeps=d1"], "f:--makedeps", FlagAlgebra.lastWins),
            TokenCase(["--makedeps=d2"], "f:--makedeps", ["--makedeps=d2"], "f:--makedeps", FlagAlgebra.lastWins),
            TokenCase(["--linker=lld"], "g:linker", ["--linker=lld"], "g:linker", FlagAlgebra.lastWins),
            TokenCase(["-linker", "gold"], "g:linker", ["--linker=gold"], "g:linker", FlagAlgebra.lastWins),
            // First-wins ordered
            TokenCase(["-I=src"], "-I\0src", ["-I=src"], "", FlagAlgebra.firstWinsOrdered),
            TokenCase(["-Isrc"], "-I\0src", ["-I=src"], "", FlagAlgebra.firstWinsOrdered),
            TokenCase(["-I=deps"], "-I\0deps", ["-I=deps"], "", FlagAlgebra.firstWinsOrdered),
            TokenCase(["-L-L/lib1"], "-L-L\0/lib1", ["-L-L/lib1"], "", FlagAlgebra.firstWinsOrdered),
            // Ordered
            TokenCase(["--ffile-prefix-map=/a=/b"], "", ["--ffile-prefix-map=/a=/b"], "", FlagAlgebra.ordered),
            TokenCase(["-Xcc", "-g"], "", ["-Xcc=-g"], "", FlagAlgebra.ordered),
            TokenCase(["-L-lfoo"], "", ["-L-lfoo"], "", FlagAlgebra.ordered),
            TokenCase(["-L-soname"], "", ["-L-soname"], "", FlagAlgebra.ordered),
            TokenCase(["app.d"], "", ["app.d"], "", FlagAlgebra.ordered),
            // Barriers
            TokenCase(["-unknown-opt"], "", ["-unknown-opt"], "", FlagAlgebra.ordered, true),
            TokenCase(["@resp.rsp"], "", ["@resp.rsp"], "", FlagAlgebra.ordered, true),
            TokenCase(["-O=3"], "", ["-O=3"], "", FlagAlgebra.ordered, true),
            TokenCase(["--makedeps"], "", ["--makedeps"], "", FlagAlgebra.ordered, true),
            TokenCase(["--"], "", ["--"], "", FlagAlgebra.ordered, true),
        ];
    }

    static TokenCase[] dmdPool()
    {
        return [
            // Commutative
            TokenCase(["-lib"], "-lib", ["-lib"], "", FlagAlgebra.commutative),
            TokenCase(["-gs"], "-gs", ["-gs"], "", FlagAlgebra.commutative),
            TokenCase(["-cov=ctfe"], "-cov=ctfe", ["-cov=ctfe"], "", FlagAlgebra.commutative),
            TokenCase(["-version=Foo"], "-version\0=Foo", ["-version=Foo"], "", FlagAlgebra.commutative),
            TokenCase(["-debug=Bar"], "-debug=\0Bar", ["-debug=Bar"], "", FlagAlgebra.commutative),
            // Last-wins
            TokenCase(["-w"], "g:warnings", ["-w"], "g:warnings", FlagAlgebra.lastWins),
            TokenCase(["-wi"], "g:warnings", ["-wi"], "g:warnings", FlagAlgebra.lastWins),
            TokenCase(["-d"], "g:deprecations", ["-d"], "g:deprecations", FlagAlgebra.lastWins),
            TokenCase(["-de"], "g:deprecations", ["-de"], "g:deprecations", FlagAlgebra.lastWins),
            TokenCase(["-of=out.o"], "f:-of", ["-of=out.o"], "f:-of", FlagAlgebra.lastWins),
            TokenCase(["-color=off"], "g:color", ["-color=off"], "g:color", FlagAlgebra.lastWins),
            // First-wins ordered
            TokenCase(["-Isrc"], "-I\0src", ["-I=src"], "", FlagAlgebra.firstWinsOrdered),
            TokenCase(["-I=deps"], "-I\0deps", ["-I=deps"], "", FlagAlgebra.firstWinsOrdered),
            TokenCase(["-P=-Icinc"], "-P=-I\0cinc", ["-P=-Icinc"], "", FlagAlgebra.firstWinsOrdered),
            TokenCase(["-L-L/lib1"], "-L-L\0/lib1", ["-L-L/lib1"], "", FlagAlgebra.firstWinsOrdered),
            // Ordered
            TokenCase(["-preview=dip1000"], "", ["-preview=dip1000"], "", FlagAlgebra.ordered),
            TokenCase(["-revert=dip1000"], "", ["-revert=dip1000"], "", FlagAlgebra.ordered),
            TokenCase(["-makedeps=m1"], "", ["-makedeps=m1"], "", FlagAlgebra.ordered),
            TokenCase(["-Xcc=-g"], "", ["-Xcc=-g"], "", FlagAlgebra.ordered),
            TokenCase(["-L-lfoo"], "", ["-L-lfoo"], "", FlagAlgebra.ordered),
            TokenCase(["app.d"], "", ["app.d"], "", FlagAlgebra.ordered),
            // Barriers
            TokenCase(["-gc"], "", ["-gc"], "", FlagAlgebra.ordered, true),
            TokenCase(["-I"], "", ["-I"], "", FlagAlgebra.ordered, true),
            TokenCase(["-unknown-opt"], "", ["-unknown-opt"], "", FlagAlgebra.ordered, true),
            TokenCase(["--"], "", ["--"], "", FlagAlgebra.ordered, true),
        ];
    }

    static string[] referenceModel(const TokenCase[] seq)
    {
        import std.algorithm.sorting : sort;
        import std.array : array;

        bool[string] comm;
        string[][string] lw;
        bool[string] fwo;
        string[] tail;
        foreach (idx, tc; seq)
        {
            if (tc.isBarrier)
            {
                foreach (rem; seq[idx .. $])
                    tail ~= rem.raw;
                break;
            }
            final switch (tc.alg)
            {
                case FlagAlgebra.ignored:
                    break;
                case FlagAlgebra.commutative:
                    comm[tc.canonKey] = true;
                    break;
                case FlagAlgebra.lastWins:
                    lw[tc.groupKey] = tc.canonOut.dup;
                    break;
                case FlagAlgebra.firstWinsOrdered:
                    if (tc.canonKey !in fwo)
                    {
                        fwo[tc.canonKey] = true;
                        tail ~= tc.canonOut;
                    }
                    break;
                case FlagAlgebra.ordered:
                    tail ~= tc.canonOut;
                    break;
            }
        }
        string[] outArgs;
        auto commKeys = comm.keys;
        commKeys.sort();
        foreach (k; commKeys)
        {
            // Find matching canonOut from seq (single-token in our pool, or 2-token if space-sep).
            foreach (tc; seq)
                if (!tc.isBarrier && tc.alg == FlagAlgebra.commutative && tc.canonKey == k)
                {
                    outArgs ~= tc.canonOut;
                    break;
                }
        }
        auto lwKeys = lw.keys;
        lwKeys.sort();
        foreach (k; lwKeys)
            outArgs ~= lw[k];
        return outArgs ~ tail;
    }

    enum uint seed = 0x5EED_B6A6;
    auto rng = Mt19937(seed);

    foreach (vendor, pool; ["ldc": ldcPool(), "dmd": dmdPool()])
    {
        TokenCase[] cleanPool;
        TokenCase[] commPool;
        TokenCase[] ordPool;
        TokenCase[] barrierPool;
        foreach (tc; pool)
        {
            if (tc.isBarrier)
                barrierPool ~= tc;
            else
            {
                cleanPool ~= tc;
                if (tc.alg == FlagAlgebra.commutative)
                    commPool ~= tc;
                else if (tc.alg == FlagAlgebra.ordered)
                    ordPool ~= tc;
            }
        }

        foreach (trial; 0 .. 300)
        {
            const n = uniform(1, 20, rng);
            TokenCase[] seq;
            string[] raw;
            foreach (_; 0 .. n)
            {
                auto pick = pool[uniform(0, pool.length, rng)];
                seq ~= pick;
                raw ~= pick.raw;
            }
            const pi1 = canonicalizeDFlags(vendor, raw);
            const pi2 = canonicalizeDFlags(vendor, pi1);
            assert(pi1 == pi2, format("seed=%s vendor=%s trial=%s idempotence failed: %s != %s",
                seed, vendor, trial, pi1, pi2));

            const expected = referenceModel(seq);
            assert(pi1 == expected, format("seed=%s vendor=%s trial=%s refModel failed: got=%s exp=%s raw=%s",
                seed, vendor, trial, pi1, expected, raw));

            // Homomorphism pi(x ~ y) == pi(pi(x) ~ pi(y)) when x has no barrier.
            const nx = uniform(0, 10, rng);
            const ny = uniform(0, 10, rng);
            string[] x;
            string[] y;
            foreach (_; 0 .. nx)
                x ~= cleanPool[uniform(0, cleanPool.length, rng)].raw;
            foreach (_; 0 .. ny)
                y ~= pool[uniform(0, pool.length, rng)].raw;
            const lhs = canonicalizeDFlags(vendor, x ~ y);
            const rhs = canonicalizeDFlags(vendor, canonicalizeDFlags(vendor, x) ~ canonicalizeDFlags(vendor, y));
            assert(lhs == rhs, format("seed=%s vendor=%s trial=%s homomorphism failed: lhs=%s rhs=%s",
                seed, vendor, trial, lhs, rhs));

            // Commutative flags give the same result in any order.
            TokenCase[] commSeq;
            foreach (_; 0 .. uniform(1, 10, rng))
                commSeq ~= commPool[uniform(0, commPool.length, rng)];
            string[] commA;
            foreach (tc; commSeq)
                commA ~= tc.raw;
            auto shuffled = commSeq.dup;
            randomShuffle(shuffled, rng);
            string[] commB;
            foreach (tc; shuffled)
                commB ~= tc.raw;
            assert(canonicalizeDFlags(vendor, commA) == canonicalizeDFlags(vendor, commB),
                format("seed=%s vendor=%s trial=%s commutative permutation failed", seed, vendor, trial));

            // Ordered sequences remain unchanged (when already in canonical spelling).
            string[] ordRaw;
            foreach (_; 0 .. uniform(1, 8, rng))
                ordRaw ~= ordPool[uniform(0, ordPool.length, rng)].canonOut;
            assert(canonicalizeDFlags(vendor, ordRaw) == ordRaw,
                format("seed=%s vendor=%s trial=%s ordered changed: %s", seed, vendor, trial, ordRaw));

            // Barrier + suffix remains verbatim at the end.
            const bar = barrierPool[uniform(0, barrierPool.length, rng)];
            string[] suffix;
            foreach (_; 0 .. uniform(1, 6, rng))
                suffix ~= pool[uniform(0, pool.length, rng)].raw;
            const barRes = canonicalizeDFlags(vendor, x ~ bar.raw ~ suffix);
            const tailStart = barRes.length - (bar.raw.length + suffix.length);
            assert(barRes[tailStart .. $] == bar.raw ~ suffix,
                format("seed=%s vendor=%s trial=%s barrier suffix mutated", seed, vendor, trial));
        }
    }
}

version (unittest)
{
    import sparkles.test_runner.attributes : slow;

    @("build_graph.canonicalize: differential test against real ldc2 and dmd")
    @slow @safe unittest
    {
        import std.file : exists, mkdirRecurse, read, remove, rmdirRecurse, tempDir, write;
        import std.path : buildPath;
        import std.process : execute;
        import std.uuid : randomUUID;
        import sparkles.test_runner.skip : skipTest;

        static string findOnPath(string exe) @trusted
        {
            import std.process : environment;
            import std.algorithm.iteration : splitter;

            foreach (dir; environment.get("PATH", "").splitter(':'))
            {
                if (!dir.length)
                    continue;
                const p = buildPath(dir, exe);
                if (exists(p))
                    return p;
            }
            return null;
        }

        const ldc = findOnPath("ldc2");
        const dmd = findOnPath("dmd");
        if (!ldc.length && !dmd.length)
            return skipTest("neither ldc2 nor dmd is on PATH");

        const root = buildPath(tempDir(), "bg-canon-diff-" ~ randomUUID().toString());
        mkdirRecurse(root);
        scope (exit)
            () @trusted {
                if (exists(root))
                    rmdirRecurse(root);
            }();

        const dirA = buildPath(root, "incA");
        const dirB = buildPath(root, "incB");
        mkdirRecurse(dirA);
        mkdirRecurse(dirB);
        // `enum picked` is baked into the importer's object code, so -I order changes .o bytes.
        write(buildPath(dirA, "pick.d"), "module pick;\nenum int picked = 11;\n");
        write(buildPath(dirB, "pick.d"), "module pick;\nenum int picked = 22;\n");

        const mainSrc = buildPath(root, "main.d");
        write(mainSrc, q{
            module main_mod;
            import pick : picked;
            int value() { return picked; }
        });

        const dipSrc = buildPath(root, "dip.d");
        write(dipSrc, q{
            module dip_mod;
            @safe int* escape(scope int* p) { return p; }
        });

        const depSrc = buildPath(root, "dep.d");
        write(depSrc, q{
            module dep_mod;
            deprecated("old") void oldFn() {}
            void callOld() { oldFn(); }
        });

        const objPath = buildPath(root, "out.o");

        static const(ubyte)[] compileOne(const string[] argv, string objPath,
            out int status, out string diag) @trusted
        {
            if (exists(objPath))
                remove(objPath);
            const r = execute(argv);
            status = r.status;
            diag = r.output;
            if (r.status == 0 && exists(objPath))
                return cast(const(ubyte)[]) read(objPath);
            return null;
        }

        static const(ubyte)[] assertSameCompile(const string[] rawArgv, const string[] canonArgv,
            string objPath, string label, bool expectSuccess = true) @trusted
        {
            assert(rawArgv != canonArgv, label ~ ": test case did not exercise canonicalization");
            int s1, s2;
            string d1, d2;
            const b1 = compileOne(rawArgv, objPath, s1, d1);
            const b2 = compileOne(canonArgv, objPath, s2, d2);
            if (expectSuccess)
            {
                assert(s1 == 0, label ~ ": raw failed: " ~ d1);
                assert(s2 == 0, label ~ ": canonical failed: " ~ d2);
                assert(b1.length > 0 && b1 == b2, label ~ ": object file bytes differ");
            }
            else
            {
                assert(s1 != 0, label ~ ": expected failure but raw succeeded");
                assert(s1 == s2, label ~ ": exit status differs");
                assert(d1 == d2, label ~ ": diagnostics differ");
            }
            return b1;
        }

        if (ldc.length)
        {
            // 1. Conflicting last-wins + -I precedence + commutative repeats, plus wrong-order control.
            const rawIncA = [
                ldc, "-c", "-of=" ~ objPath,
                "--ffile-prefix-map=" ~ root ~ "=.",
                "-O0", "-O2", "-g", "--gline-tables-only", "-g",
                "-preview=in", "-preview=dip1000", "-preview=in",
                "-I=" ~ dirA, "-I=" ~ dirB, "-I=" ~ dirA,
                mainSrc,
            ];
            const bytesIncA = assertSameCompile(rawIncA, canonicalizeToolArgv(rawIncA, "ldc"),
                objPath, "ldc lastWins and -I precedence (A first)");
            const rawIncB = [
                ldc, "-c", "-of=" ~ objPath,
                "--ffile-prefix-map=" ~ root ~ "=.",
                "-I=" ~ dirB, "-I=" ~ dirA,
                mainSrc,
            ];
            int sCtrl;
            string dCtrl;
            const bytesIncB = compileOne(rawIncB, objPath, sCtrl, dCtrl);
            assert(sCtrl == 0 && bytesIncA != bytesIncB, "ldc -I control: incB first must differ from incA first");

            // 2. LDC -preview/-revert (commutative in LDC: both orders compile).
            const rawLdcPrev = [
                ldc, "-c", "-of=" ~ objPath,
                "--ffile-prefix-map=" ~ root ~ "=.",
                "-revert=dip1000", "-preview=dip1000",
                dipSrc,
            ];
            assertSameCompile(rawLdcPrev, canonicalizeToolArgv(rawLdcPrev, "ldc"),
                objPath, "ldc -revert/-preview");

            // 3. LDC -d/-dw/-de deprecation control (last wins).
            const rawDepSilent = [ldc, "-c", "-of=" ~ objPath, "-de", "-d", "-de", "-d", depSrc];
            assertSameCompile(rawDepSilent, canonicalizeToolArgv(rawDepSilent, "ldc"),
                objPath, "ldc -de -d (silent pass)");
            const rawDepErr = [ldc, "-c", "-of=" ~ objPath, "-d", "-de", depSrc];
            assertSameCompile(rawDepErr, canonicalizeToolArgv(rawDepErr, "ldc"),
                objPath, "ldc -d -de (error control)", expectSuccess: false);

            // 4. LDC --cov-increment last-wins + non-atomic control.
            const rawCovAtomic = [
                ldc, "-c", "-of=" ~ objPath,
                "--ffile-prefix-map=" ~ root ~ "=.",
                "-cov", "--cov-increment=non-atomic", "--cov-increment=atomic",
                "-I=" ~ dirA,
                mainSrc,
            ];
            const bytesCovAtomic = assertSameCompile(rawCovAtomic, canonicalizeToolArgv(rawCovAtomic, "ldc"),
                objPath, "ldc --cov-increment=atomic");
            const rawCovNonAtomic = [
                ldc, "-c", "-of=" ~ objPath,
                "--ffile-prefix-map=" ~ root ~ "=.",
                "-cov", "--cov-increment=atomic", "--cov-increment=non-atomic",
                "-I=" ~ dirA,
                mainSrc,
            ];
            const bytesCovNonAtomic = assertSameCompile(rawCovNonAtomic, canonicalizeToolArgv(rawCovNonAtomic, "ldc"),
                objPath, "ldc --cov-increment=non-atomic control");
            assert(bytesCovAtomic != bytesCovNonAtomic, "ldc --cov-increment control must produce different bytes");

            // 5. LDC `-mdcompute-targets` is cumulative (multiple flags emit multiple device outputs).
            const compSrc = buildPath(root, "comp.d");
            write(compSrc, q{
                @compute(CompileFor.deviceOnly) module comp_mod;
                import ldc.dcompute;
                @kernel void k(GlobalPointer!float p) { *p = 1.0f; }
            });
            static string[string] compileDirOutputs(const string[] argv, string dir, string label) @trusted
            {
                import std.algorithm.sorting : sort;
                import std.file : dirEntries, SpanMode;
                import std.path : baseName;

                if (exists(dir))
                    rmdirRecurse(dir);
                mkdirRecurse(dir);
                const r = execute(argv);
                assert(r.status == 0, label ~ " failed: " ~ r.output);
                string[string] files;
                foreach (de; dirEntries(dir, SpanMode.shallow))
                    files[de.name.baseName] = cast(string) cast(const(char)[]) read(de.name);
                return files;
            }
            const dcRawDir = buildPath(root, "dc_raw");
            const dcCanonDir = buildPath(root, "dc_canon");
            const rawComp = [
                ldc, "-c", "-od=" ~ dcRawDir,
                "-mdcompute-targets=vulkan-130", "-mdcompute-targets=ocl-220",
                compSrc,
            ];
            const canonComp = canonicalizeToolArgv([
                ldc, "-c", "-od=" ~ dcCanonDir,
                "-mdcompute-targets=vulkan-130", "-mdcompute-targets=ocl-220",
                compSrc,
            ], "ldc");
            const rawFiles = compileDirOutputs(rawComp, dcRawDir, "ldc @compute raw");
            const canonFiles = compileDirOutputs(canonComp, dcCanonDir, "ldc @compute canon");
            assert("kernels_vulkan130_64.spv" in rawFiles && "kernels_ocl220_64.spv" in rawFiles,
                "ldc @compute must emit both vulkan and ocl targets");
            assert(rawFiles == canonFiles, "ldc @compute outputs differ after canonicalization");
        }

        if (dmd.length)
        {
            // 1. Conflicting last-wins + -I precedence + wrong-order control.
            const rawIncB = [
                dmd, "-c", "-of=" ~ objPath,
                "-ffile-prefix-map=" ~ root ~ "=.",
                "-I=" ~ dirB, "-I=" ~ dirA, "-I=" ~ dirB,
                mainSrc,
            ];
            const bytesIncB = assertSameCompile(rawIncB, canonicalizeToolArgv(rawIncB, "dmd"),
                objPath, "dmd -I precedence (B first)");
            const rawIncA = [
                dmd, "-c", "-of=" ~ objPath,
                "-ffile-prefix-map=" ~ root ~ "=.",
                "-I=" ~ dirA, "-I=" ~ dirB,
                mainSrc,
            ];
            int sCtrl;
            string dCtrl;
            const bytesIncA = compileOne(rawIncA, objPath, sCtrl, dCtrl);
            assert(sCtrl == 0 && bytesIncB != bytesIncA, "dmd -I control: incA first must differ from incB first");

            // 2. DMD -preview/-revert order sensitivity (`-preview=dip1000 -revert=dip1000` compiles;
            //    reversed `-revert=dip1000 -preview=dip1000` fails).
            const rawPrevRev = [
                dmd, "-c", "-of=" ~ objPath,
                "-ffile-prefix-map=" ~ root ~ "=.",
                "-preview=dip1000", "-revert=dip1000", "-lib", "-lib",
                dipSrc,
            ];
            assertSameCompile(rawPrevRev, canonicalizeToolArgv(rawPrevRev, "dmd"),
                objPath, "dmd -preview=dip1000 -revert=dip1000 (must pass)");

            const rawRevPrev = [
                dmd, "-c", "-of=" ~ objPath,
                "-ffile-prefix-map=" ~ root ~ "=.",
                "-revert=dip1000", "-preview=dip1000", "-lib", "-lib",
                dipSrc,
            ];
            assertSameCompile(rawRevPrev, canonicalizeToolArgv(rawRevPrev, "dmd"),
                objPath, "dmd -revert=dip1000 -preview=dip1000 (must fail control)", expectSuccess: false);

            // 3. DMD -d/-dw/-de deprecation control (last wins).
            const rawDepSilent = [dmd, "-c", "-of=" ~ objPath, "-de", "-d", "-de", "-d", depSrc];
            assertSameCompile(rawDepSilent, canonicalizeToolArgv(rawDepSilent, "dmd"),
                objPath, "dmd -de -d (silent pass)");
            const rawDepErr = [dmd, "-c", "-of=" ~ objPath, "-d", "-de", depSrc];
            assertSameCompile(rawDepErr, canonicalizeToolArgv(rawDepErr, "dmd"),
                objPath, "dmd -d -de (error control)", expectSuccess: false);
        }
    }
}
