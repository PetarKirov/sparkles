/**
Algebraic `argv` canonicalization over `sparkles:core-cli` flag schemas.

Implements the idempotent quotient map $\pi: \text{argv} \to \text{argv} / {\sim}$
from `docs/specs/core-cli/SPEC.md` and build-graph `D64`:
- `argvSchemaOf!Cmd` derives a runtime `ArgvSchema` from any `@Command` struct's
    `@Option` UDAs (single source of truth between CLI parsing and canonicalization).
- Callers may also build or extend `ArgvSchema` at run time for third-party
    tools (`ldc2`, `dmd`, `git`, etc.).
- Supports both `FlagDialect.posix` (short-flag cluster expansion `-abc`,
    `-ofile`, `--out=file` / `--out file`) and `FlagDialect.singleDashLong`
    (LLVM/DMD multi-char single-dash options and prefix-attached passthroughs).
*/
module sparkles.core_cli.args.canonicalize;

import std.algorithm.searching : canFind, startsWith;
import std.algorithm.sorting : sort;
import std.array : split;
import std.string : indexOf;
import std.traits : getUDAs, hasUDA, isArray, isSomeString;

import sparkles.core_cli.args.uda : Command, FlagAlgebra, FlagDialect, hasFlatten, Option;

@safe:

/// Runtime descriptor for one CLI option participating in `canonicalizeArgv`.
struct FlagSpec
{
    string canonicalName;        /// canonical spelling emitted (e.g. `"--output"`, `"-preview"`, `"-I"`)
    string[] aliases;            /// alternative spellings normalized to `canonicalName` (e.g. `["-o"]`)
    bool takesValue;             /// whether the option takes an argument
    bool prefixAttached;         /// whether a value may follow with no separator (e.g. `-ofile`, `-Ipath`, `-L-Ldir`)
    bool prefixOnly;             /// if true, only matches prefix-attached tokens (`tok.length > name.length`), never consuming next argv token
    bool separateValue = true;   /// whether `--flag value` (space-separated next argv token) is accepted; false for DMD-style `=`/attached-only flags
    bool acceptsEqualsOnBool;    /// whether a no-value (`!takesValue`) flag accepts `=true`/`=false` (true for POSIX `@Option bool` fields)
    bool variadic;               /// if true, list option acts as a soundness barrier (emitted verbatim from here onward)
    string valueSeparator = "="; /// separator emitted between name and value (`"="`, `" "`, or `""`)
    FlagAlgebra algebra = FlagAlgebra.ordered;
    string overrideGroup;        /// shared key for `FlagAlgebra.lastWins` mutual exclusion (e.g. `"optLevel"`)
}

/// Runtime CLI grammar descriptor for one executable/tool.
struct ArgvSchema
{
    string toolName;
    FlagDialect dialect = FlagDialect.posix;
    FlagSpec[] flags;
    bool passthroughUnknown = true;

    /// Appends a flag specification and returns this schema for fluent chaining.
    ref ArgvSchema addFlag(FlagSpec spec) return pure nothrow
    {
        flags ~= spec;
        return this;
    }
}

/// Derives a runtime `ArgvSchema` at compile time from a `@Command` struct `T`
/// and its `@Option` / `@Flatten` fields.
ArgvSchema argvSchemaOf(T)() @safe
{
    ArgvSchema schema;
    static if (hasUDA!(T, Command))
    {
        enum cmd = getUDAs!(T, Command)[0];
        schema.toolName = cmd.name;
        schema.dialect = cmd.dialect_;
    }
    collectFields!T(schema);
    return schema;
}

private void collectFields(T)(ref ArgvSchema schema) @safe
{
    static foreach (i, field; T.tupleof)
    {{
        alias FieldT = typeof(field);
        static if (hasFlatten!(T.tupleof[i]))
        {
            collectFields!FieldT(schema);
        }
        else static if (hasUDA!(T.tupleof[i], Option))
        {
            const opt = getUDAs!(T.tupleof[i], Option)[0];
            enum isBool = is(FieldT == bool);
            const parts = opt.aliases.length ? opt.aliases.split("|") : [toKebabFieldName(__traits(identifier, T.tupleof[i]))];
            string[] names;
            foreach (raw; parts)
            {
                if (!raw.length)
                    continue;
                if (raw.startsWith("-"))
                    names ~= raw;
                else if (raw.length == 1)
                    names ~= "-" ~ raw;
                else
                    names ~= (schema.dialect == FlagDialect.singleDashLong ? "-" : "--") ~ raw;
            }
            if (names.length)
            {
                // Prefer the first long spelling as canonicalName, else the first spelling.
                size_t canonIdx = 0;
                foreach (idx, nm; names)
                {
                    if (nm.length > 2)
                    {
                        canonIdx = idx;
                        break;
                    }
                }
                string[] otherAliases;
                foreach (idx, nm; names)
                    if (idx != canonIdx)
                        otherAliases ~= nm;

                enum isVariadic = isArray!FieldT && !isSomeString!FieldT;
                schema.addFlag(FlagSpec(
                    canonicalName: names[canonIdx],
                    aliases: otherAliases,
                    takesValue: !isBool && !opt.counter_,
                    prefixAttached: opt.prefixAttached_,
                    acceptsEqualsOnBool: isBool,
                    variadic: isVariadic,
                    valueSeparator: opt.valueSeparator_,
                    algebra: opt.algebra_,
                    overrideGroup: opt.overrideGroup_,
                ));
            }
        }
    }}
}

/// Canonicalizes `argv` using the compile-time schema derived from `@Command` struct `T`.
string[] canonicalizeArgv(T)(const string[] argv, bool preserveProgram = false) @safe
{
    const schema = argvSchemaOf!T();
    return canonicalizeArgv(schema, argv, preserveProgram);
}

/// Precomputed longest-name-first lookup entry for `PreparedArgvSchema`.
struct MatchEntry
{
    string name;
    string nameEq; /// `name ~ "="` precomputed to avoid per-token heap allocations
    size_t specIdx;
}

/// Precompiled `ArgvSchema` with its lookup tables built once.
struct PreparedArgvSchema
{
    ArgvSchema schema;
    size_t[string] exactMap;    /// `!prefixOnly` exact flag name -> `schema.flags` index
    size_t[string] eqPrefixMap; /// `=`-capable flag name -> `schema.flags` index
    size_t[string] shortMap;    /// all 2-char (`-x`) entries (including `prefixOnly`), first in sorted order
    MatchEntry[] prefixEntries; /// `prefixAttached || prefixOnly` entries, longest-first
    bool hasEqInEqKey;          /// true when any `eqPrefixMap` key itself contains `'='`
}

/// Precomputes and sorts the lookup tables for `schema`.
PreparedArgvSchema prepareSchema(ArgvSchema schema) @safe pure
{
    size_t[string] exactMap;
    size_t[string] eqPrefixMap;
    size_t[string] shortMap;
    MatchEntry[] prefixEntries;
    bool hasEqInEqKey;
    buildLookupTables(schema, exactMap, eqPrefixMap, shortMap, prefixEntries, hasEqInEqKey);
    return PreparedArgvSchema(schema, exactMap, eqPrefixMap, shortMap, prefixEntries, hasEqInEqKey);
}

private void buildLookupTables(
    const ref ArgvSchema schema,
    out size_t[string] exactMap,
    out size_t[string] eqPrefixMap,
    out size_t[string] shortMap,
    out MatchEntry[] prefixEntries,
    out bool hasEqInEqKey,
) @safe pure
{
    MatchEntry[] entries;
    foreach (idx, ref f; schema.flags)
    {
        if (f.canonicalName.length)
            entries ~= MatchEntry(f.canonicalName, f.canonicalName ~ "=", idx);
        foreach (a; f.aliases)
            if (a.length)
                entries ~= MatchEntry(a, a ~ "=", idx);
    }
    entries.sort!((a, b) => a.name.length > b.name.length || (a.name.length == b.name.length && a.name < b.name));
    foreach (ref e; entries)
    {
        const ref spec = schema.flags[e.specIdx];
        if (e.name.length == 2 && e.name !in shortMap)
            shortMap[e.name] = e.specIdx;
        if (!spec.prefixOnly)
        {
            if (e.name !in exactMap)
                exactMap[e.name] = e.specIdx;
            if (!(spec.prefixAttached && spec.valueSeparator.length == 0) && e.name !in eqPrefixMap)
            {
                eqPrefixMap[e.name] = e.specIdx;
                if (e.name.indexOf('=') >= 0)
                    hasEqInEqKey = true;
            }
        }
        if (spec.takesValue && (spec.prefixAttached || spec.prefixOnly))
            prefixEntries ~= e;
    }
}

/// Canonicalizes `argv` under `schema` into its deterministic normal form.
///
/// Guarantees:
/// - Idempotence: `canonicalizeArgv(s, canonicalizeArgv(s, x)) == canonicalizeArgv(s, x)`.
/// - Soundness: unknown flags, response files (`@file`), variadic list options,
///   and `--` act as soundness barriers (everything from that token onward is
///   emitted verbatim).
string[] canonicalizeArgv(const ref ArgvSchema schema, const string[] argv, bool preserveProgram = false) @safe pure
{
    if (argv.length == 0)
        return null;
    size_t[string] exactMap;
    size_t[string] eqPrefixMap;
    size_t[string] shortMap;
    MatchEntry[] prefixEntries;
    bool hasEqInEqKey;
    buildLookupTables(schema, exactMap, eqPrefixMap, shortMap, prefixEntries, hasEqInEqKey);
    return canonicalizeArgvImpl(schema, exactMap, eqPrefixMap, shortMap, prefixEntries, hasEqInEqKey, argv, preserveProgram);
}

/// Canonicalizes `argv` using a precompiled `PreparedArgvSchema`.
string[] canonicalizeArgv(const ref PreparedArgvSchema prepared, const string[] argv, bool preserveProgram = false) @safe pure
{
    if (argv.length == 0)
        return null;
    return canonicalizeArgvImpl(prepared.schema, prepared.exactMap,
        prepared.eqPrefixMap, prepared.shortMap, prepared.prefixEntries, prepared.hasEqInEqKey, argv, preserveProgram);
}

private string[] canonicalizeArgvImpl(
    const ref ArgvSchema schema,
    const size_t[string] exactMap,
    const size_t[string] eqPrefixMap,
    const size_t[string] shortMap,
    const MatchEntry[] prefixEntries,
    bool hasEqInEqKey,
    const string[] argv,
    bool preserveProgram,
) @safe pure
{

    string[] prefix;
    const(string)[] tokens = argv;
    if (preserveProgram)
    {
        prefix = [argv[0]];
        tokens = argv[1 .. $];
    }

    // Parsed normalized items.
    string[] commutativeSet;
    bool[string] commutativeSeen;

    string[][string] lastWinsByKey;
    string[] lastWinsKeys;

    string[] orderedTail;
    bool[string] firstWinsSeen;

    void emitItem(const ref FlagSpec spec, string[] rendered)
    {
        if (rendered.length == 0)
            return;
        final switch (spec.algebra)
        {
            case FlagAlgebra.ignored:
                return;
            case FlagAlgebra.commutative:
                const key = rendered.length == 1 ? rendered[0] : rendered[0] ~ "\0" ~ rendered[1];
                if (key !in commutativeSeen)
                {
                    commutativeSeen[key] = true;
                    commutativeSet ~= key;
                }
                return;
            case FlagAlgebra.lastWins:
                const groupKey = spec.overrideGroup.length
                    ? "g:" ~ spec.overrideGroup
                    : "f:" ~ spec.canonicalName;
                if (groupKey !in lastWinsByKey)
                    lastWinsKeys ~= groupKey;
                lastWinsByKey[groupKey] = rendered;
                return;
            case FlagAlgebra.firstWinsOrdered:
                const key = rendered.length == 1 ? rendered[0] : rendered[0] ~ "\0" ~ rendered[1];
                if (key !in firstWinsSeen)
                {
                    firstWinsSeen[key] = true;
                    orderedTail ~= rendered;
                }
                return;
            case FlagAlgebra.ordered:
                orderedTail ~= rendered;
                return;
        }
    }

    string[] formatFlag(const ref FlagSpec spec, bool hasVal, string val, bool preserveEquals = false)
    {
        if (!hasVal)
            return [spec.canonicalName];
        if (!spec.takesValue)
            return [spec.canonicalName ~ "=" ~ val];
        if (schema.dialect == FlagDialect.posix && (val == "help" || val == "?"))
            return preserveEquals ? [spec.canonicalName ~ "=" ~ val] : [spec.canonicalName, val];
        if (spec.valueSeparator == " ")
            return [spec.canonicalName, val];
        return [spec.canonicalName ~ spec.valueSeparator ~ val];
    }

    size_t i = 0;
    while (i < tokens.length)
    {
        const tok = tokens[i];
        // End-of-options sentinel: preserve `--` and everything after verbatim.
        if (tok == "--")
        {
            orderedTail ~= tokens[i .. $];
            break;
        }

        // Response file (`@file`): opaque flags may override earlier or later
        // options, so treat it as a soundness barrier and keep the rest verbatim.
        if (tok.startsWith("@") && tok.length > 1)
        {
            orderedTail ~= tokens[i .. $];
            break;
        }

        // Non-option positional token.
        if (!tok.startsWith("-") || tok == "-")
        {
            orderedTail ~= tok;
            ++i;
            continue;
        }

        // Try exact / `=` / prefixAttached match against precomputed lookup tables (longest-first).
        bool matched;
        if (auto exactIdx = tok in exactMap)
        {
            const ref spec = schema.flags[*exactIdx];
            if (spec.takesValue)
            {
                if (spec.variadic || !spec.separateValue)
                {
                    orderedTail ~= tokens[i .. $];
                    return assemble(prefix, commutativeSet, lastWinsKeys, lastWinsByKey, orderedTail);
                }
                if (i + 1 < tokens.length && tokens[i + 1] != "--")
                {
                    emitItem(spec, formatFlag(spec, true, tokens[i + 1]));
                    i += 2;
                }
                else
                {
                    orderedTail ~= tok;
                    ++i;
                }
            }
            else
            {
                emitItem(spec, formatFlag(spec, false, null));
                ++i;
            }
            matched = true;
        }
        else
        {
            const eqIdx = tok.indexOf('=');
            // When any `eqPrefixMap` key itself contains `'='` and `tok` has later
            // `'='` positions, try `'='` splits longest-first (`last` down to `first`),
            // interleaving `prefixEntries` longest-first so `-a=b=c` matches `-a=b`
            // before `-a` and `--d-debug=` before `--d-debug`.
            ptrdiff_t[] eqPositions;
            if (eqIdx > 0)
            {
                if (hasEqInEqKey && tok[eqIdx + 1 .. $].indexOf('=') >= 0)
                {
                    foreach_reverse (pos, char c; tok)
                        if (c == '=' && pos > 0)
                            eqPositions ~= cast(ptrdiff_t) pos;
                }
                else
                {
                    eqPositions = [eqIdx];
                }
            }

            size_t prefixIdx = 0;
            void tryPrefixAbove(size_t minExclusiveLen)
            {
                while (!matched && prefixIdx < prefixEntries.length
                    && prefixEntries[prefixIdx].name.length > minExclusiveLen)
                {
                    const ref pe = prefixEntries[prefixIdx++];
                    if (tok.startsWith(pe.name) && tok.length > pe.name.length)
                    {
                        const ref spec = schema.flags[pe.specIdx];
                        if (spec.variadic)
                        {
                            orderedTail ~= tokens[i .. $];
                            matched = true;
                            return;
                        }
                        const rest = tok[pe.name.length .. $];
                        const val = (spec.valueSeparator == "=" && rest.startsWith("=")) ? rest[1 .. $] : rest;
                        emitItem(spec, formatFlag(spec, true, val));
                        ++i;
                        matched = true;
                        return;
                    }
                }
            }

            bool hitBarrier;
            foreach (curEq; eqPositions)
            {
                tryPrefixAbove(cast(size_t) curEq);
                if (matched)
                {
                    if (prefixIdx > 0 && schema.flags[prefixEntries[prefixIdx - 1].specIdx].variadic)
                        hitBarrier = true;
                    break;
                }
                if (auto eqSpecIdx = tok[0 .. curEq] in eqPrefixMap)
                {
                    const ref spec = schema.flags[*eqSpecIdx];
                    if (spec.variadic
                        || (!spec.takesValue && (!spec.acceptsEqualsOnBool || spec.algebra != FlagAlgebra.lastWins)))
                    {
                        orderedTail ~= tokens[i .. $];
                        hitBarrier = true;
                    }
                    else
                    {
                        const val = tok[curEq + 1 .. $];
                        emitItem(spec, formatFlag(spec, true, val, preserveEquals: true));
                        ++i;
                    }
                    matched = true;
                    break;
                }
            }
            if (hitBarrier)
                return assemble(prefix, commutativeSet, lastWinsKeys, lastWinsByKey, orderedTail);
            if (!matched)
            {
                tryPrefixAbove(0);
                if (matched && prefixIdx > 0 && schema.flags[prefixEntries[prefixIdx - 1].specIdx].variadic)
                    return assemble(prefix, commutativeSet, lastWinsKeys, lastWinsByKey, orderedTail);
            }
        }
        if (matched)
            continue;

        // POSIX short-flag cluster expansion (`-abc` -> `-a -b -c`, `-ofile` -> `-o file`).
        if (schema.dialect == FlagDialect.posix && tok.length > 2 && tok[0] == '-' && tok[1] != '-')
        {
            size_t pos = 1;
            bool clusterOk = true;
            struct ClusterHit
            {
                size_t specIdx;
                bool hasVal;
                string val;
            }
            ClusterHit[] hits;
            while (pos < tok.length)
            {
                const shortName = "-" ~ tok[pos .. pos + 1];
                auto foundPtr = shortName in shortMap;
                if (foundPtr is null)
                {
                    clusterOk = false;
                    break;
                }
                const foundIdx = *foundPtr;
                const ref spec = schema.flags[foundIdx];
                if (spec.takesValue)
                {
                    if (spec.variadic || !spec.separateValue)
                    {
                        clusterOk = false;
                        break;
                    }
                    if (pos + 1 < tok.length)
                    {
                        hits ~= ClusterHit(cast(size_t) foundIdx, true, tok[pos + 1 .. $]);
                        pos = tok.length;
                    }
                    else if (i + 1 < tokens.length && tokens[i + 1] != "--")
                    {
                        hits ~= ClusterHit(cast(size_t) foundIdx, true, tokens[i + 1]);
                        ++i;
                        pos = tok.length;
                    }
                    else
                    {
                        clusterOk = false;
                        break;
                    }
                }
                else
                {
                    hits ~= ClusterHit(cast(size_t) foundIdx, false, null);
                    ++pos;
                }
            }
            if (clusterOk && hits.length)
            {
                foreach (ref h; hits)
                {
                    const ref spec = schema.flags[h.specIdx];
                    emitItem(spec, formatFlag(spec, h.hasVal, h.val));
                }
                ++i;
                continue;
            }
        }

        // Unrecognized flag: treat as a soundness barrier and keep the rest
        // verbatim so no recognized flag after it is hoisted across an opaque
        // option (which could be an alias/override or take the next token).
        orderedTail ~= tokens[i .. $];
        break;
    }

    // Assemble canonical normal form:
    //   [program] + sorted(commutative) + sortedByKey(lastWins) + orderedTail
    return assemble(prefix, commutativeSet, lastWinsKeys, lastWinsByKey, orderedTail);
}

private string[] assemble(
    string[] prefix,
    string[] commutativeSet,
    string[] lastWinsKeys,
    string[][string] lastWinsByKey,
    string[] orderedTail,
) @safe pure
{
    string[] result = prefix;

    commutativeSet.sort();
    foreach (k; commutativeSet)
    {
        const nul = k.indexOf('\0');
        if (nul >= 0)
        {
            result ~= k[0 .. nul];
            result ~= k[nul + 1 .. $];
        }
        else
        {
            result ~= k;
        }
    }

    lastWinsKeys.sort();
    foreach (gk; lastWinsKeys)
        result ~= lastWinsByKey[gk];

    result ~= orderedTail;
    return result;
}

private string toKebabFieldName(string ident) @safe pure
{
    string outName;
    foreach (i, char c; ident)
    {
        if (c == '_')
        {
            if (i + 1 < ident.length)
                outName ~= '-';
            continue;
        }
        if (c >= 'A' && c <= 'Z')
        {
            if (i > 0 && outName.length && outName[$ - 1] != '-')
                outName ~= '-';
            outName ~= cast(char)(c + ('a' - 'A'));
        }
        else
        {
            outName ~= c;
        }
    }
    return outName;
}

@("args.canonicalize.posixClusterAndAlgebra")
@safe unittest
{
    @(Command("tool", dialect: FlagDialect.posix))
    struct Tool
    {
        @(Option("v|verbose", algebra: FlagAlgebra.commutative))
        bool verbose;

        @(Option("w|warn", algebra: FlagAlgebra.commutative))
        bool warn;

        @(Option("o|output", algebra: FlagAlgebra.lastWins, prefixAttached: true, valueSeparator: "="))
        string output;
    }

    const a = canonicalizeArgv!Tool(["-wv", "-ofirst", "--output", "final", "in.c"]);
    const b = canonicalizeArgv!Tool(["--verbose", "--warn", "-v", "--output=final", "in.c"]);
    assert(a == b);
    assert(a == ["--verbose", "--warn", "--output=final", "in.c"]);
    // Idempotence: pi(pi(x)) == pi(x).
    assert(canonicalizeArgv!Tool(a) == a);

    // Explicit non-variadic ArgvSchema (e.g. third-party tools) normalizes
    // firstWinsOrdered and ordered multi-value flags.
    ArgvSchema s = argvSchemaOf!Tool();
    s.addFlag(FlagSpec(canonicalName: "--include", aliases: ["-I"], takesValue: true,
        prefixAttached: true, valueSeparator: "=", algebra: FlagAlgebra.firstWinsOrdered));
    s.addFlag(FlagSpec(canonicalName: "-l", takesValue: true,
        prefixAttached: true, valueSeparator: "", algebra: FlagAlgebra.ordered));

    const c = canonicalizeArgv(s, ["-wv", "-I/a", "-I/b", "-I/a", "-ofirst", "--output", "final", "-lfoo", "-lbar", "-lfoo", "in.c"]);
    const d = canonicalizeArgv(s, ["--verbose", "--warn", "-v", "-I=/a", "--include=/b", "--output=final", "-lfoo", "-lbar", "-lfoo", "in.c"]);
    assert(c == d);
    assert(c == ["--verbose", "--warn", "--output=final", "--include=/a", "--include=/b", "-lfoo", "-lbar", "-lfoo", "in.c"]);
    assert(canonicalizeArgv(s, c) == c);
}

@("args.canonicalize.singleDashLongAndOverrideGroup")
@safe unittest
{
    ArgvSchema s;
    s.toolName = "ldc2";
    s.dialect = FlagDialect.singleDashLong;
    s.addFlag(FlagSpec(canonicalName: "-preview", takesValue: true, algebra: FlagAlgebra.commutative));
    s.addFlag(FlagSpec(canonicalName: "--linker", takesValue: true, algebra: FlagAlgebra.lastWins));
    s.addFlag(FlagSpec(canonicalName: "-O0", algebra: FlagAlgebra.lastWins, overrideGroup: "opt"));
    s.addFlag(FlagSpec(canonicalName: "-O2", algebra: FlagAlgebra.lastWins, overrideGroup: "opt"));
    s.addFlag(FlagSpec(canonicalName: "-I", takesValue: true, prefixAttached: true, algebra: FlagAlgebra.firstWinsOrdered));

    const raw = ["ldc2", "-O0", "-preview=dip1000", "--linker=gold", "-preview=in", "-preview=dip1000",
        "--linker=lld", "-O2", "-I=src", "-I=deps", "-I=src", "-unknown-flag", "app.d"];
    const canon = canonicalizeArgv(s, raw, preserveProgram: true);
    assert(canon == ["ldc2", "-preview=dip1000", "-preview=in", "--linker=lld", "-O2",
        "-I=src", "-I=deps", "-unknown-flag", "app.d"]);
    assert(canonicalizeArgv(s, canon, preserveProgram: true) == canon);
}

@("args.canonicalize.soundnessEdgeCases")
@safe unittest
{
    // 1. Unknown flag without '=' acts as a soundness barrier so its operand isn't detached.
    ArgvSchema s;
    s.toolName = "tool";
    s.dialect = FlagDialect.singleDashLong;
    s.addFlag(FlagSpec(canonicalName: "-g", algebra: FlagAlgebra.commutative));
    s.addFlag(FlagSpec(canonicalName: "-L-l", takesValue: true, prefixAttached: true, prefixOnly: true,
        valueSeparator: "", algebra: FlagAlgebra.ordered));
    s.addFlag(FlagSpec(canonicalName: "-D", takesValue: true, prefixAttached: true,
        valueSeparator: "", algebra: FlagAlgebra.commutative));

    const barrier = canonicalizeArgv(s, ["-mystery", "-g", "a.d"]);
    assert(barrier == ["-mystery", "-g", "a.d"]);
    assert(canonicalizeArgv(s, barrier) == barrier);

    // 2. prefixOnly flag does not consume the following token when bare.
    const barePrefix = canonicalizeArgv(s, ["-L-l", "-g"]);
    assert(barePrefix == ["-L-l", "-g"]);

    // 3. prefixAttached with empty valueSeparator preserves leading '=' (idempotence on -D==x).
    const defEq = canonicalizeArgv(s, ["-D==x"]);
    assert(defEq == ["-D==x"]);
    assert(canonicalizeArgv(s, defEq) == defEq);

    // 4. '--' is never consumed as the value of a preceding takesValue flag.
    ArgvSchema s2;
    s2.dialect = FlagDialect.posix;
    s2.addFlag(FlagSpec(canonicalName: "--out", aliases: ["-o"], takesValue: true, algebra: FlagAlgebra.lastWins));
    const dashDash = canonicalizeArgv(s2, ["-o", "--", "file.txt"]);
    assert(dashDash == ["-o", "--", "file.txt"]);

    // 5. argvSchemaOf!T falls back to kebab-case field name when Option has no aliases,
    //    and preserves explicit --bool=false values.
    @(Command("app", dialect: FlagDialect.posix))
    struct App
    {
        @(Option("", description: "Dry run", algebra: FlagAlgebra.lastWins))
        bool dryRun;
    }
    const boolEq = canonicalizeArgv!App(["--dry-run", "--dry-run=false"]);
    assert(boolEq == ["--dry-run=false"]);
    assert(canonicalizeArgv!App(boolEq) == boolEq);

    // 6. Variadic list options act as soundness barriers so commas, short clusters,
    //    and dash values never change parsing semantics.
    @(Command("listapp", dialect: FlagDialect.posix))
    struct ListApp
    {
        @(Option("v|verbose", description: "Verbose", algebra: FlagAlgebra.commutative))
        bool verbose;

        @(Option("i|inc", description: "Includes", algebra: FlagAlgebra.ordered))
        string[] inc;
    }
    const commaList = canonicalizeArgv!ListApp(["-v", "--inc", "a,b"]);
    assert(commaList == ["--verbose", "--inc", "a,b"]);
    assert(canonicalizeArgv!ListApp(commaList) == commaList);

    const clusterList = canonicalizeArgv!ListApp(["-vi", "a", "b"]);
    assert(clusterList == ["-vi", "a", "b"]);
    assert(canonicalizeArgv!ListApp(clusterList) == clusterList);

    const dashVal = canonicalizeArgv!ListApp(["--inc", "-x"]);
    assert(dashVal == ["--inc", "-x"]);
    assert(canonicalizeArgv!ListApp(dashVal) == dashVal);
}

@("args.canonicalize.equalsInFlagNameAndRandomizedRef")
@safe unittest
{
    import std.format : format;
    import std.random : Mt19937, uniform;

    // Simple linear-scan reference matcher over `schema` (pre-optimization contract).
    static string[] refCanonicalize(const ref ArgvSchema schema, const string[] argv) @safe pure
    {
        MatchEntry[] entries;
        foreach (idx, ref f; schema.flags)
        {
            if (f.canonicalName.length)
                entries ~= MatchEntry(f.canonicalName, f.canonicalName ~ "=", idx);
            foreach (a; f.aliases)
                if (a.length)
                    entries ~= MatchEntry(a, a ~ "=", idx);
        }
        entries.sort!((a, b) => a.name.length > b.name.length || (a.name.length == b.name.length && a.name < b.name));

        string[] commutativeSet;
        bool[string] commutativeSeen;
        string[][string] lastWinsByKey;
        string[] lastWinsKeys;
        string[] orderedTail;
        bool[string] firstWinsSeen;

        void emit(const ref FlagSpec spec, string[] rendered)
        {
            final switch (spec.algebra)
            {
                case FlagAlgebra.ignored: return;
                case FlagAlgebra.commutative:
                    const k = rendered.length == 1 ? rendered[0] : rendered[0] ~ "\0" ~ rendered[1];
                    if (k !in commutativeSeen) { commutativeSeen[k] = true; commutativeSet ~= k; }
                    return;
                case FlagAlgebra.lastWins:
                    const gk = spec.overrideGroup.length ? "g:" ~ spec.overrideGroup : "f:" ~ spec.canonicalName;
                    if (gk !in lastWinsByKey) lastWinsKeys ~= gk;
                    lastWinsByKey[gk] = rendered;
                    return;
                case FlagAlgebra.firstWinsOrdered:
                    const k = rendered.length == 1 ? rendered[0] : rendered[0] ~ "\0" ~ rendered[1];
                    if (k !in firstWinsSeen) { firstWinsSeen[k] = true; orderedTail ~= rendered; }
                    return;
                case FlagAlgebra.ordered:
                    orderedTail ~= rendered;
                    return;
            }
        }

        string[] fmt(const ref FlagSpec spec, bool hasVal, string val, bool preserveEquals = false)
        {
            if (!hasVal) return [spec.canonicalName];
            if (!spec.takesValue) return [spec.canonicalName ~ "=" ~ val];
            if (schema.dialect == FlagDialect.posix && (val == "help" || val == "?"))
                return preserveEquals ? [spec.canonicalName ~ "=" ~ val] : [spec.canonicalName, val];
            if (spec.valueSeparator == " ") return [spec.canonicalName, val];
            return [spec.canonicalName ~ spec.valueSeparator ~ val];
        }

        size_t i = 0;
        while (i < argv.length)
        {
            const tok = argv[i];
            if (tok == "--" || (tok.startsWith("@") && tok.length > 1))
            {
                orderedTail ~= argv[i .. $];
                break;
            }
            if (!tok.startsWith("-") || tok == "-")
            {
                orderedTail ~= tok;
                ++i;
                continue;
            }
            bool matched;
            foreach (ref e; entries)
            {
                const ref spec = schema.flags[e.specIdx];
                if (!spec.prefixOnly && tok == e.name)
                {
                    if (spec.takesValue)
                    {
                        if (spec.variadic || !spec.separateValue)
                        {
                            orderedTail ~= argv[i .. $];
                            return assemble(null, commutativeSet, lastWinsKeys, lastWinsByKey, orderedTail);
                        }
                        if (i + 1 < argv.length && argv[i + 1] != "--")
                        {
                            emit(spec, fmt(spec, true, argv[i + 1]));
                            i += 2;
                        }
                        else { orderedTail ~= tok; ++i; }
                    }
                    else { emit(spec, fmt(spec, false, null)); ++i; }
                    matched = true;
                    break;
                }
                if (!spec.prefixOnly && !(spec.prefixAttached && spec.valueSeparator.length == 0)
                    && tok.startsWith(e.nameEq))
                {
                    if (spec.variadic || (!spec.takesValue && (!spec.acceptsEqualsOnBool || spec.algebra != FlagAlgebra.lastWins)))
                    {
                        orderedTail ~= argv[i .. $];
                        return assemble(null, commutativeSet, lastWinsKeys, lastWinsByKey, orderedTail);
                    }
                    emit(spec, fmt(spec, true, tok[e.name.length + 1 .. $], true));
                    ++i;
                    matched = true;
                    break;
                }
                if (spec.takesValue && (spec.prefixAttached || spec.prefixOnly)
                    && tok.startsWith(e.name) && tok.length > e.name.length)
                {
                    if (spec.variadic)
                    {
                        orderedTail ~= argv[i .. $];
                        return assemble(null, commutativeSet, lastWinsKeys, lastWinsByKey, orderedTail);
                    }
                    const rest = tok[e.name.length .. $];
                    const val = (spec.valueSeparator == "=" && rest.startsWith("=")) ? rest[1 .. $] : rest;
                    emit(spec, fmt(spec, true, val));
                    ++i;
                    matched = true;
                    break;
                }
            }
            if (matched) continue;
            if (schema.dialect == FlagDialect.posix && tok.length > 2 && tok[0] == '-' && tok[1] != '-')
            {
                size_t pos = 1;
                bool clusterOk = true;
                struct ClusterHit { size_t specIdx; bool hasVal; string val; }
                ClusterHit[] hits;
                while (pos < tok.length)
                {
                    const shortName = "-" ~ tok[pos .. pos + 1];
                    ptrdiff_t foundIdx = -1;
                    foreach (ref e; entries)
                        if (e.name == shortName) { foundIdx = cast(ptrdiff_t) e.specIdx; break; }
                    if (foundIdx < 0) { clusterOk = false; break; }
                    const ref spec = schema.flags[cast(size_t) foundIdx];
                    if (spec.takesValue)
                    {
                        if (spec.variadic || !spec.separateValue) { clusterOk = false; break; }
                        if (pos + 1 < tok.length)
                        {
                            hits ~= ClusterHit(cast(size_t) foundIdx, true, tok[pos + 1 .. $]);
                            pos = tok.length;
                        }
                        else if (i + 1 < argv.length && argv[i + 1] != "--")
                        {
                            hits ~= ClusterHit(cast(size_t) foundIdx, true, argv[i + 1]);
                            ++i;
                            pos = tok.length;
                        }
                        else { clusterOk = false; break; }
                    }
                    else { hits ~= ClusterHit(cast(size_t) foundIdx, false, null); ++pos; }
                }
                if (clusterOk && hits.length)
                {
                    foreach (ref h; hits)
                        emit(schema.flags[h.specIdx], fmt(schema.flags[h.specIdx], h.hasVal, h.val));
                    ++i;
                    continue;
                }
            }
            orderedTail ~= argv[i .. $];
            break;
        }
        return assemble(null, commutativeSet, lastWinsKeys, lastWinsByKey, orderedTail);
    }

    ArgvSchema s;
    s.dialect = FlagDialect.singleDashLong;
    s.addFlag(FlagSpec(canonicalName: "-a", takesValue: true, valueSeparator: "=", algebra: FlagAlgebra.lastWins));
    s.addFlag(FlagSpec(canonicalName: "-a=b", aliases: ["-b="], takesValue: true, valueSeparator: "=", algebra: FlagAlgebra.commutative));
    s.addFlag(FlagSpec(canonicalName: "-cov=ctfe", algebra: FlagAlgebra.commutative));
    s.addFlag(FlagSpec(canonicalName: "-d-debug", algebra: FlagAlgebra.commutative));
    s.addFlag(FlagSpec(canonicalName: "-d-debug=", takesValue: true, prefixOnly: true, valueSeparator: "", algebra: FlagAlgebra.commutative));
    s.addFlag(FlagSpec(canonicalName: "-I", takesValue: true, prefixAttached: true, valueSeparator: "=", algebra: FlagAlgebra.firstWinsOrdered));

    // Direct regressions for flag names containing '='.
    assert(canonicalizeArgv(s, ["-b==b=c", "-a=b=x"]) == ["-a=b=b=c", "-a=b=x"]);
    assert(canonicalizeArgv(s, ["-b=", "x", "-a=1"]) == ["-a=b=x", "-a=1"]);
    assert(canonicalizeArgv(s, ["-cov=ctfe=bogus", "-a=1"]) == ["-cov=ctfe=bogus", "-a=1"]);

    const pool = [
        "-a=1", "-a", "v", "-a=b=c", "-a=b=d", "-b==b=c", "-b=", "z",
        "-cov=ctfe", "-cov=ctfe=bad", "-d-debug", "-d-debug=Foo",
        "-I=src", "-I=src=2", "pos.d", "-unknown", "--",
    ];
    const prepared = prepareSchema(s);
    auto rng = Mt19937(0xE0A1_5EED);
    foreach (t; 0 .. 500)
    {
        const n = uniform(0, 16, rng);
        string[] raw;
        foreach (_; 0 .. n)
            raw ~= pool[uniform(0, pool.length, rng)];
        const got = canonicalizeArgv(prepared, raw);
        const exp = refCanonicalize(s, raw);
        assert(got == exp, format("seed=0xE0A15EED trial=%s got=%s exp=%s raw=%s", t, got, exp, raw));
    }

    // POSIX short-cluster regression with prefixOnly and prefixAttached short flags
    // (this failed on 911449718 because exactMap omitted prefixOnly short flags).
    ArgvSchema posix;
    posix.dialect = FlagDialect.posix;
    posix.addFlag(FlagSpec(canonicalName: "-a", algebra: FlagAlgebra.commutative));
    posix.addFlag(FlagSpec(canonicalName: "--ab", algebra: FlagAlgebra.commutative));
    posix.addFlag(FlagSpec(canonicalName: "-b", takesValue: true, prefixAttached: true, prefixOnly: true,
        separateValue: true, valueSeparator: " ", algebra: FlagAlgebra.ordered));
    posix.addFlag(FlagSpec(canonicalName: "--q", aliases: ["-qa"], takesValue: true,
        valueSeparator: "=", algebra: FlagAlgebra.lastWins));
    posix.addFlag(FlagSpec(canonicalName: "-c", takesValue: true, prefixAttached: true,
        valueSeparator: "=", algebra: FlagAlgebra.firstWinsOrdered));

    assert(canonicalizeArgv(posix, ["-ab=x", "-c=b", "--ab=", "pos"])
        == ["-a", "-b", "=x", "-c=b", "--ab=", "pos"]);

    const posixPool = [
        "-a", "--ab", "--ab=", "-ab=x", "-ab", "-b", "-bx", "-b=x",
        "-c=b", "-cb", "-c", "val", "-acval", "--q=1", "-qa=2", "pos", "-unknown", "--",
    ];
    const preparedPosix = prepareSchema(posix);
    foreach (t; 0 .. 500)
    {
        const n = uniform(0, 16, rng);
        string[] raw;
        foreach (_; 0 .. n)
            raw ~= posixPool[uniform(0, posixPool.length, rng)];
        const got = canonicalizeArgv(preparedPosix, raw);
        const exp = refCanonicalize(posix, raw);
        assert(got == exp, format("seed=0xE0A15EED posix trial=%s got=%s exp=%s raw=%s", t, got, exp, raw));
    }
}
