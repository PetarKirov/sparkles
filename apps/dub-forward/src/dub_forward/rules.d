/**
The forwarding rules of the development shell's `dub` (ci CIC30): which
command lines `ci` runs on the build graph, and which reach the pinned dub.

`dub build`, `dub test` and `dub run` of a package of a sparkles checkout go
to `ci build|test|run` with what `ci` models: the package (`:<name>` or
`sparkles:<name>` from the checkout's root, the root's or working
directory's package, or a single-file package), `--root`, `-c`, `-b`,
`--compiler`, `--single`, `--temp-build`, and the arguments after `--` (a
program's, unchanged; a test runner's, those `ci test` hands its legs). A
shebang file run directly is `dub run -q --temp-build --single <file> --
<args>`, as dub reads it, and `dub :<name> …` is `dub run :<name> …`.

Everything else is dub's, unchanged: another subcommand, a request outside a
sparkles checkout or naming a package dub resolves itself (a registry
package, a version), and the requests whose meaning `ci` does not model.
Those last ones say so on standard error first, naming what sent them to
dub, so nothing is built by dub unannounced.

The command line is read as dub reads it: the arguments after the first `--`
are the application's before any option is parsed, and only dub's common
options (`--root`, `--skip-registry`, `-q`) may precede the command.

The rules read the file system only through `Context`, so they are tested
over fakes.
*/
module dub_forward.rules;

import std.algorithm.searching : canFind, endsWith, startsWith;
import std.path : absolutePath, buildNormalizedPath, dirName, expandTilde;

@safe:

/// Where a command line goes.
enum Route
{
    dub, /// the pinned dub, with the command line unchanged
    ci,  /// `ci`, with `Launch.arguments`
}

/// What the forwarding `dub` starts.
struct Launch
{
    Route route;        ///
    string[] arguments; /// the arguments after the program's name
    string directory;   /// with `Route.ci`, the working directory; null for the caller's
    string notice;      /// with `Route.dub`, why a build, test or run went to dub; null for none
}

/// What the rules read beyond the command line.
struct Context
{
    string cwd;    /// the caller's working directory, absolute
    string dflags; /// `$DFLAGS`, null when unset
    string dc;     /// `$DC`, null when unset
    /// The root of the sparkles checkout holding the absolute `path`, or null.
    string delegate(string path) @safe repositoryOf;
    bool delegate(string path) @safe isFile;      ///
    /// Whether the absolute `directory` is a sub-package of the root recipe
    /// of the checkout at `repository`: what `ci test` tests.
    bool delegate(string repository, string directory) @safe isSubPackage;
}

/// The runner options `ci test` hands each of a package's test legs
/// (CIC26), with whether each takes a value. Any other runner option sends
/// `dub test` to dub.
private immutable string[] runnerValueOptions = ["-i", "--include", "-e", "--exclude"];
// `-v` is not one: ci test reports a leg's summary, not its per-test lines.
private immutable string[] runnerFlags = ["--no-colors", "--skip-slow"];

/// The compilers the build graph builds with, by the names dub runs them by.
private immutable string[] graphCompilers = ["ldc2", "dmd"];

/// dub's common options (its `CommonOptions`), which it reads first, wherever
/// they stand before `--`: those taking a value, and the flags.
private immutable string[] commonValueOptions = ["--root", "--skip-registry", "--recipe", "--registry", "--color",
    "--cache"];
private immutable string[] commonFlags = ["-h", "--help", "--version", "-q", "--quiet", "-v", "--verbose",
    "--vverbose", "--verror", "--vquiet", "--annotate", "--bare"];

/// The package commands' options that take a value and `ci` does not model.
private immutable string[] otherValueOptions = ["-a", "--arch", "-d", "--debug", "--d-version", "--build-mode",
    "--override-config", "--main-file", "--arch-triple", "--dest"];

/// The values dub's `--skip-registry` takes.
private immutable string[] skipRegistryValues = ["none", "standard", "configured", "all"];

/**
Decides where `args`, a command line after the program's name, goes.
*/
Launch decide(const string[] args, const Context context)
{
    auto line = args.dup;
    // dub's shebang syntax: `dub ./x.d a b` runs the file with `a b`.
    if (line.length && line[0].endsWith(".d") && !line[0].startsWith("-"))
        line = ["run", "-q", "--temp-build", "--single", line[0], "--"] ~ line[1 .. $];

    // As dub does, the application's arguments go before any option is read.
    size_t dashes = line.length;
    foreach (i, a; line)
        if (a == "--")
        {
            dashes = i;
            break;
        }
    Parsed p;
    p.trailing = dashes < line.length ? line[dashes + 1 .. $] : null;
    const parsed = parse(line[0 .. dashes], p);
    if (!p.isPackageCommand)
        return toDub(args, null);
    if (!parsed)
        // A notice only for a request `ci` would have taken but for this.
        return toDub(args, inCheckout(p, context) ? p.why : null);
    return route(args, p, context);
}

///
@("dub_forward.rules.decide")
@safe unittest
{
    const c = fake("/r");
    assert(decide(["test", ":base"], c) == ci(["test", ":base", "--no-coverage"]));
    assert(decide(["describe", ":base"], c) == Launch(Route.dub, ["describe", ":base"], null, null));
}

private struct Parsed
{
    string command;          // the subcommand
    string operand;          // the package, as given
    bool hasOperand;
    string root;             // `--root`'s value
    bool hasRoot;
    string configuration;
    bool hasConfiguration;
    string buildType;
    bool hasBuildType;
    string compiler;
    bool hasCompiler;
    bool single;
    bool tempBuild;
    string[] trailing;       // after `--`
    string why;              // why it goes to dub

    bool isPackageCommand() const @safe pure nothrow @nogc
        => command == "build" || command == "test" || command == "run";
}

// Reads the options and operands before `--` in dub's order: its common
// options first, wherever they stand, then the command (`run` when the
// first remaining argument is an option or `:<name>`), then the command's
// options. False, with `why`, when one makes the command line dub's.
private bool parse(const string[] head, ref Parsed p)
{
    bool ok = true;
    bool fail(string why)
    {
        if (!p.why.length)
            p.why = why;
        ok = false;
        return false;
    }

    // Pass 1: the common options.
    string[] rest;
    for (size_t i = 0; i < head.length; ++i)
    {
        const a = head[i];
        const eq = indexOf(a, '=');
        const name = eq < a.length ? a[0 .. eq] : a;
        if (commonValueOptions.canFind(name))
        {
            string value;
            if (eq < a.length)
                value = a[eq + 1 .. $];
            else if (i + 1 < head.length)
                value = head[++i];
            else
            {
                fail("`" ~ name ~ "` has no value");
                continue;
            }
            if (name == "--root")
            {
                if (p.hasRoot || !value.length)
                    fail("`--root` is given twice, or empty");
                p.root = value;
                p.hasRoot = true;
            }
            else if (name == "--skip-registry")
            {
                if (!skipRegistryValues.canFind(value))
                    fail("dub's --skip-registry does not take `" ~ value ~ "`");
            }
            else
                fail("ci does not model dub's `" ~ name ~ "`");
            continue;
        }
        if (eq == a.length && commonFlags.canFind(a))
        {
            // Help and the version are dub's to give, whatever the command.
            if (a == "-h" || a == "--help" || a == "--version")
            {
                p.command = null;
                return false;
            }
            if (a != "-q" && a != "--quiet")
                fail("ci does not model dub's `" ~ a ~ "`");
            continue;
        }
        rest ~= a;
    }

    // The command, explicit or dub's default.
    if (!rest.length)
        return false;
    size_t from = 1;
    if (rest[0].startsWith("-") || rest[0].startsWith(":") || rest[0].startsWith("sparkles:"))
    {
        p.command = "run";
        from = 0;
    }
    else
        p.command = rest[0];

    // Pass 2: the command's options and its package.
    string pending; // an option whose value is the next token; "-" to skip it
    foreach (a; rest[from .. $])
    {
        if (pending == "-")
        {
            pending = null;
            continue;
        }
        if (pending.length)
        {
            setValue(p, pending, a, &fail);
            pending = null;
            continue;
        }
        if (a.startsWith("-") && a.length > 1)
        {
            const eq = indexOf(a, '=');
            const name = eq < a.length ? a[0 .. eq] : a;
            if (name == "-c" || name == "--config" || name == "-b" || name == "--build" || name == "--compiler")
            {
                if (eq < a.length)
                    setValue(p, name, a[eq + 1 .. $], &fail);
                else
                    pending = name;
                continue;
            }
            if (eq == a.length && a == "--single")
            {
                p.single = true;
                continue;
            }
            if (eq == a.length && a == "--temp-build")
            {
                p.tempBuild = true;
                continue;
            }
            // `ci` never prompts; dub's test command takes neither.
            if (eq == a.length && (a == "-y" || a == "--yes" || a == "-n" || a == "--non-interactive")
                && p.command != "test")
                continue;
            fail("ci does not model dub's `" ~ name ~ "`");
            if (eq == a.length && otherValueOptions.canFind(name))
                pending = "-";
            continue;
        }
        if (!p.hasOperand)
        {
            p.operand = a;
            p.hasOperand = true;
        }
        else
            fail("`" ~ a ~ "`: dub " ~ p.command ~ " takes one package, and a program's arguments follow --");
    }
    if (pending.length && pending != "-")
        fail("`" ~ pending ~ "` has no value");
    return ok;
}

// Sets `-c`, `-b` or `--compiler`, failing when it is given twice or empty.
private void setValue(ref Parsed p, string name, string value, scope bool delegate(string) @safe fail) @safe
{
    static void once(ref string slot, ref bool has, string name, string value,
        scope bool delegate(string) @safe fail) @safe
    {
        if (has || !value.length)
            fail("`" ~ name ~ "` is given twice, or empty");
        slot = value;
        has = true;
    }

    switch (name)
    {
    case "-c", "--config":
        return once(p.configuration, p.hasConfiguration, name, value, fail);
    case "-b", "--build":
        return once(p.buildType, p.hasBuildType, name, value, fail);
    default:
        return once(p.compiler, p.hasCompiler, name, value, fail);
    }
}

private size_t indexOf(string s, char c) @safe pure nothrow @nogc
{
    foreach (i, ch; s)
        if (ch == c)
            return i;
    return s.length;
}

private Launch toDub(const string[] args, string why)
    => Launch(Route.dub, args.dup, null, why);

// Whether the request names a package of a sparkles checkout, as `route`
// reads it: what earns a fallback its notice.
private bool inCheckout(const ref Parsed p, const Context context)
{
    const root = p.hasRoot && p.root.length ? buildNormalizedPath(absolutePath(expandTilde(p.root), context.cwd))
        : context.cwd;
    if (p.single)
        return p.hasOperand && p.operand.endsWith(".d")
            && context.repositoryOf(buildNormalizedPath(absolutePath(p.operand, root)).dirName) !is null;
    if (p.hasOperand && !p.operand.startsWith(":"))
        return false;
    return context.repositoryOf(root) !is null;
}

private Launch route(const string[] args, ref Parsed p, const Context context)
{
    const command = p.command;
    const root = p.hasRoot ? buildNormalizedPath(absolutePath(expandTilde(p.root), context.cwd)) : context.cwd;

    // The repository the request names, and the operand `ci` takes.
    string repository;
    string operand;
    bool directoryOperand;
    if (p.single)
    {
        if (!p.hasOperand || !p.operand.endsWith(".d"))
            return toDub(args, p.hasOperand ? "--single takes a .d file" : "--single names no file");
        if (command == "test")
            return toDub(args, "ci test takes the repository's packages, not a single-file one");
        // dub reads the file against its root.
        operand = buildNormalizedPath(absolutePath(p.operand, root));
        if (!context.isFile(operand))
            return toDub(args, null);
        repository = context.repositoryOf(operand.dirName);
    }
    else if (p.hasOperand)
    {
        // Only `:<name>` binds the request to the package dub loaded:
        // `sparkles:<name>`, a version, a registry package or another name
        // dub resolves itself, perhaps to another copy (`dub add-local`).
        if (!p.operand.startsWith(":") || p.operand.canFind('@'))
            return toDub(args, null);
        repository = context.repositoryOf(root);
        if (repository is null)
            return toDub(args, null);
        // dub reads `:<name>` against the root's package, `ci` against the
        // repository's.
        if (root != repository)
            return toDub(args, "`" ~ p.operand ~ "` names a sub-package of " ~ root
                ~ "'s package; ci takes the checkout's root's");
        operand = p.operand;
    }
    else
    {
        repository = context.repositoryOf(root);
        if (repository !is null && root == repository)
            return toDub(args, "the checkout's root package builds nothing of its own; name a sub-package");
        // `ci test` with no package tests them all; dub tests the root's.
        if (p.hasRoot || command == "test")
        {
            operand = root;
            directoryOperand = true;
        }
    }
    if (repository is null)
        return toDub(args, null);
    if (command == "test" && directoryOperand && !context.isSubPackage(repository, operand))
        return toDub(args, "ci test tests the root recipe's sub-packages, and " ~ operand ~ " is none");

    // `ci` takes its repository from its working directory; a program runs
    // in the caller's.
    string directory;
    const here = context.repositoryOf(context.cwd);
    if (here != repository)
    {
        if (command == "run")
            return toDub(args, "ci runs a program from its own repository's directory, not from outside "
                ~ repository);
        directory = repository;
    }

    if (p.hasCompiler && !graphCompilers.canFind(p.compiler))
        return toDub(args, "the build graph builds with ldc2 or dmd, not --compiler=" ~ p.compiler);
    if (!p.hasCompiler && context.dc.length && !graphCompilers.canFind(context.dc))
        return toDub(args, "the build graph builds with ldc2 or dmd, not $DC=" ~ context.dc);
    if (p.trailing.length && command == "build")
        return toDub(args, "dub build runs nothing to take the arguments after --");
    if (command == "test")
        if (const why = checkRunnerArguments(p.trailing))
            return toDub(args, why);
    // dub adds $DFLAGS to every build type; ci test resolves without it.
    if (command == "test" && context.dflags.length)
        return toDub(args, "ci test builds without $DFLAGS, which dub test builds with");

    string[] forwarded = [command];
    if (operand.length)
        forwarded ~= operand;
    forwarded ~= option("--config", p.configuration) ~ option("--build", p.buildType)
        ~ option("--compiler", p.compiler);
    // A test's binaries are never placed; ci test takes no --temp-build.
    if (p.tempBuild && command != "test")
        forwarded ~= "--temp-build";
    // dub test measures no coverage; ci test does unless told.
    if (command == "test")
        forwarded ~= "--no-coverage";
    if (p.trailing.length)
        forwarded ~= ["--"] ~ p.trailing;
    return Launch(Route.ci, forwarded, directory, null);
}

// An option for `ci`: none for an empty value; attached (`--config=-x`) when
// the value begins with `-`, which would read as an option, else apart, so a
// value such as `help` is not read as a request for help.
private string[] option(string name, string value) @safe pure nothrow
    => !value.length ? null : value.startsWith("-") ? [name ~ "=" ~ value] : [name, value];

// Null when `ci test` hands every one of `runner` to the tests' runner.
private string checkRunnerArguments(const string[] runner) @safe pure
{
    for (size_t i = 0; i < runner.length; ++i)
    {
        const a = runner[i];
        const eq = indexOf(a, '=');
        const name = eq < a.length ? a[0 .. eq] : a;
        if (runnerValueOptions.canFind(name))
        {
            if (eq == a.length && ++i == runner.length)
                return "the runner's `" ~ a ~ "` has no value";
            // ci test reads the runner's arguments as options of their own.
            const value = eq == a.length ? runner[i] : a[eq + 1 .. $];
            if (value.startsWith("-"))
                return "the runner's `" ~ name ~ "` value `" ~ value ~ "` reads as an option to ci test";
            continue;
        }
        if (eq == a.length && runnerFlags.canFind(a))
            continue;
        return "ci test hands its legs' runner -i, -e, --no-colors and --skip-slow, not `" ~ a ~ "`";
    }
    return null;
}

version (unittest)
{
    // A checkout at /r (and another at /w); /r/libs/base and /w/libs/versions
    // are sub-packages, /r/docs/demo a package that is none, /r/x.d and
    // /r/tools/t.d files.
    private Context fake(string cwd, string dflags = null, string dc = null)
    {
        static string repo(string p) @safe
            => p == "/r" || p.startsWith("/r/") ? "/r" : p == "/w" || p.startsWith("/w/") ? "/w" : null;
        static bool file(string p) @safe => p == "/r/x.d" || p == "/r/tools/t.d" || p == "/elsewhere/y.d";
        static bool sub(string r, string d) @safe => d == "/r/libs/base" || d == "/w/libs/versions";
        return Context(cwd, dflags, dc, (string p) => repo(p), (string p) => file(p),
            (string r, string d) => sub(r, d));
    }

    private Launch ci(string[] arguments, string directory = null) => Launch(Route.ci, arguments, directory, null);

    private Launch dub(string[] arguments) => Launch(Route.dub, arguments, null, null);

    private bool fellBack(const Launch l, const string[] line)
        => l.route == Route.dub && l.arguments == line && l.notice.length;
}

@("dub_forward.rules.packageCommands")
@safe unittest
{
    const c = fake("/r");
    assert(decide(["test", ":base", "-c", "unittest-portable"], c)
        == ci(["test", ":base", "--config", "unittest-portable", "--no-coverage"]));
    assert(decide(["build", ":twoslash-extract", "-b", "checked"], c)
        == ci(["build", ":twoslash-extract", "--build", "checked"]));
    assert(decide(["build", "--build=checked", "--config=-odd", "--compiler=dmd", ":x"], c)
        == ci(["build", ":x", "--config=-odd", "--build", "checked", "--compiler", "dmd"]),
        "a value that begins with - stays attached");
    assert(decide(["build", ":x", "-c", "help"], c) == ci(["build", ":x", "--config", "help"]),
        "a value is never a request for help");
    assert(decide(["run", ":versions", "--", "--help"], c) == ci(["run", ":versions", "--", "--help"]));
    // Common options anywhere before --, and dropped flags.
    assert(decide(["-q", "--skip-registry=all", "run", "-y", ":ci", "--", "check", "sidebar"], c)
        == ci(["run", ":ci", "--", "check", "sidebar"]));
    assert(decide(["run", ":ci", "--skip-registry", "all", "-q"], c) == ci(["run", ":ci"]));
    // dub's default command, `run`.
    assert(decide([":ci", "--", "check"], c) == ci(["run", ":ci", "--", "check"]));
    assert(decide(["--build=checked", ":ci"], c) == ci(["run", ":ci", "--build", "checked"]));
    assert(decide(["build"], fake("/r/libs/base")) == ci(["build"]), "the working directory's package");
    assert(decide(["test"], fake("/r/libs/base")) == ci(["test", "/r/libs/base", "--no-coverage"]),
        "the working directory's, not every package");
    assert(decide(["run", "--temp-build", ":x"], c) == ci(["run", ":x", "--temp-build"]));
}

@("dub_forward.rules.root")
@safe unittest
{
    // Another checkout: ci starts there; a test or build only.
    assert(decide(["--root", "/w", "test", ":versions"], fake("/r"))
        == ci(["test", ":versions", "--no-coverage"], "/w"));
    assert(decide(["--root=/w/libs/versions", "test"], fake("/tmp"))
        == ci(["test", "/w/libs/versions", "--no-coverage"], "/w"));
    assert(decide(["--root=libs/base", "run"], fake("/r")) == ci(["run", "/r/libs/base"]), "ci run <dir>");
    assert(decide(["--root=docs/demo", "run"], fake("/r")) == ci(["run", "/r/docs/demo"]), "any package runs");
    assert(decide(["--root=/w/libs/versions", "run"], fake("/r")).notice.canFind("own repository"));
    assert(decide(["--root=/r/libs/base", "test", ":x"], fake("/r")).notice.canFind("sub-package"));
    // dub reads `:<name>` against the working directory's package.
    assert(fellBack(decide(["test", ":versions"], fake("/r/libs/base")), ["test", ":versions"]));
    // ci test takes the root recipe's sub-packages only.
    assert(decide(["--root=docs/demo", "test"], fake("/r")).notice.canFind("is none"));
    // The root package itself builds nothing.
    assert(fellBack(decide(["build"], fake("/r")), ["build"]));
}

@("dub_forward.rules.single")
@safe unittest
{
    const c = fake("/r/tools");
    assert(decide(["run", "--single", "t.d", "--", "a", "--b"], c) == ci(["run", "/r/tools/t.d", "--", "a", "--b"]));
    assert(decide(["build", "--single", "../x.d", "-b", "checked"], c)
        == ci(["build", "/r/x.d", "--build", "checked"]));
    // A shebang file run directly: dub's `run -q --temp-build --single`.
    assert(decide(["./t.d", "x", "-v"], c) == ci(["run", "/r/tools/t.d", "--temp-build", "--", "x", "-v"]));
    assert(decide(["/r/x.d"], c) == ci(["run", "/r/x.d", "--temp-build"]));
    assert(decide(["./t.d", "--", "x"], c) == ci(["run", "/r/tools/t.d", "--temp-build", "--", "--", "x"]),
        "a script's own -- is its argument");
    // dub reads the file against --root.
    assert(decide(["--root=tools", "run", "--single", "t.d"], fake("/r")) == ci(["run", "/r/tools/t.d"]));
    // A file outside every checkout, or none at all, is dub's, silently.
    assert(decide(["/elsewhere/y.d"], c) == dub(["/elsewhere/y.d"]));
    assert(decide(["run", "--single", "missing.d"], c) == dub(["run", "--single", "missing.d"]));
    // From outside the file's checkout, the program would run elsewhere.
    assert(decide(["/r/x.d"], fake("/elsewhere")).notice.canFind("own repository"));
    assert(decide(["build", "--single", "/r/x.d"], fake("/elsewhere")) == ci(["build", "/r/x.d"], "/r"));
    assert(decide(["test", "--single", "/r/x.d"], c).notice.canFind("single-file"));
}

@("dub_forward.rules.runnerArguments")
@safe unittest
{
    const c = fake("/r");
    assert(decide(["test", ":base", "--", "-i", "Buffer"], c)
        == ci(["test", ":base", "--no-coverage", "--", "-i", "Buffer"]));
    assert(decide(["test", ":base", "--", "--include=a b", "-e", "slow", "--no-colors"], c)
        == ci(["test", ":base", "--no-coverage", "--", "--include=a b", "-e", "slow", "--no-colors"]));
    foreach (other; [["-t", "1"], ["-l"], ["-v"], ["--verbose"], ["--bench"], ["--threads=2"], ["--only-slow"],
            ["-i"], ["-e", "--list"], ["--include=-x"]])
        assert(fellBack(decide(["test", ":base", "--"] ~ other, c), ["test", ":base", "--"] ~ other), other[0]);
}

@("dub_forward.rules.toDub")
@safe unittest
{
    const c = fake("/r");
    // Another subcommand, or none, help, or a package dub resolves: dub's,
    // silently.
    foreach (line; [["describe", ":base"], ["--version"], [], ["fetch", "dfmt"], ["-h"], ["add-local", "."],
            ["build", "dfmt"], ["run", "dfmt@0.15.0"], ["build", "libs/base"], ["test", "sparkles:base@1.0.0"],
            ["build", "sparkles:base"], ["-"], ["./script"], ["build", "--help"], ["test", ":x", "-h"],
            ["build", ":x", "-c", "--help"], ["run", "dfmt", "--force"], ["-b", "checked", "build", ":x"]])
        assert(decide(line, c) == dub(line), line.length ? line[0] : "");
    // Outside every checkout, whatever it asks for.
    assert(decide(["build"], fake("/elsewhere")) == dub(["build"]));
    assert(decide(["build", "--force"], fake("/elsewhere")) == dub(["build", "--force"]));
    assert(decide(["test", ":base"], fake("/tmp")) == dub(["test", ":base"]));
    // What ci does not model, or dub rejects: dub's, with a notice.
    foreach (line; [["build", ":x", "--force"], ["build", ":x", "-a", "x86"], ["test", ":x", "--coverage"],
            ["build", ":x", "--compiler=gdc"], ["build", ":x", "--compiler=ldc"], ["build", ":x", "-c", "a", "-c", "b"],
            ["build", ":x", "--", "a"], ["run", ":x", "y"], ["build", ":x", "-b"], ["build", ":x", "-cfoo"],
            ["build", "-c", "--", ":x"], ["--skip-registry=bogus", "build", ":x"], ["test", "-n", ":x"],
            ["--recipe", "foo.sdl", "build", ":x"], ["--color", "never", "build", ":x"], ["-v", "test", ":x"],
            ["build", ":x", "--arch", "x86"], ["--root=", "build"], ["build", ":x", "--dest", "out"]])
        assert(fellBack(decide(line, c), line), line[$ - 1]);
    assert(decide(["test", ":x"], fake("/r", "-O")).notice.canFind("DFLAGS"));
    assert(decide(["test", ":x", "-b", "unittest"], fake("/r", "-O")).notice.canFind("DFLAGS"),
        "dub adds $DFLAGS to -b's flags too");
    assert(decide(["build", ":x"], fake("/r", null, "/opt/gdc")).notice.canFind("$DC"));
    assert(decide(["build", ":x"], fake("/r", "-O", "dmd")) == ci(["build", ":x"]), "ci build reads $DFLAGS");
}
