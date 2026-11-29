/**
The forwarding `dub`'s process side (ci CIC30): it reads the host, applies
the rules, and starts what they name, replacing itself, so the exit status,
standard output and standard error are that program's own.

`$SPARKLES_REAL_DUB` names the pinned dub (the development shell exports
it); without it, the first other `dub` on `PATH`. `$SPARKLES_DUB_FORWARD_CI`
names the `ci` it forwards to, else `ci` on `PATH`. While
`$SPARKLES_DUB_PASSTHROUGH` is set and not empty, every command line goes to
the pinned dub: `ci` sets it for itself and everything it starts, and the
forwarding `dub` for the pinned dub it starts, so no `dub` that `ci`, dub, a
test or a tool runs is forwarded back.
*/
module dub_forward.launch;

import std.algorithm.searching : canFind, startsWith;
import std.file : exists, isFile;
import std.path : buildPath, dirName, pathSeparator;
import std.stdio : File;

import dub_forward.rules : Context, decide, Launch, Route;

/// Set and not empty: every `dub` goes to the pinned dub.
enum passthrough = "SPARKLES_DUB_PASSTHROUGH";
/// The process id a forwarding dub exec'd the pinned dub in.
enum handoff = "SPARKLES_DUB_HANDOFF";

/// The process the forwarding `dub` runs in.
struct Host
{
    string cwd;         /// absolute
    string[string] env; /// the environment
}

/// The rules' context over the host's file system.
Context contextOf(const Host host) @safe
{
    return Context(host.cwd, host.env.get("DFLAGS", null), host.env.get("DC", null),
        (string p) => sparklesCheckout(p), (string p) => isFileAt(p),
        (string r, string d) => isSubPackageOf(r, d));
}

/**
The root of the sparkles checkout holding the absolute `path`: the nearest
directory at or above it with a `.git` entry, when its `dub.sdl` names the
package `sparkles`; else null.
*/
string sparklesCheckout(string path) @safe
{
    import std.file : read;

    for (auto d = path; ; d = d.dirName)
    {
        if (exists(buildPath(d, ".git")))
        {
            const recipe = buildPath(d, "dub.sdl");
            if (!isFileAt(recipe))
                return null;
            string text;
            try
                text = (() @trusted => cast(string) read(recipe))();
            catch (Exception)
                return null;
            return declares(text, "name", "sparkles") ? d : null;
        }
        if (d == d.dirName)
            return null;
    }
}

/**
Whether the absolute `directory` is a `subPackage` of the root recipe of the
checkout at `repository`: what `ci test` tests.
*/
bool isSubPackageOf(string repository, string directory) @safe
{
    import std.file : read;
    import std.path : relativePath;

    if (!directory.startsWith(repository ~ "/"))
        return false;
    const relative = relativePath(directory, repository);
    string text;
    try
        text = (() @trusted => cast(string) read(buildPath(repository, "dub.sdl")))();
    catch (Exception)
        return false;
    return declares(text, "subPackage", relative);
}

/**
Whether the SDL `text` holds a top-level line `<key> "<value>"`, a comment
after it or not. The forwarding `dub` links Phobos alone, so it reads these
two directives itself; a recipe it misreads only sends a request to dub.
*/
bool declares(string text, string key, string value) @safe pure
{
    import std.array : split;
    import std.string : lineSplitter;

    foreach (line; text.lineSplitter)
    {
        const words = line.split;
        if (words.length >= 2 && words[0] == key && words[1] == `"` ~ value ~ `"`
            && (words.length == 2 || words[2].startsWith("//") || words[2].startsWith("#")
                || words[2].startsWith("--")))
            return true;
    }
    return false;
}

///
@("dub_forward.launch.declares")
@safe pure unittest
{
    assert(declares("name \"sparkles\"\n", "name", "sparkles"));
    assert(declares("  name  \"sparkles\"  // the monorepo\n", "name", "sparkles"));
    assert(!declares("name \"sparkles-x\"\n", "name", "sparkles"));
    assert(!declares("description \"name sparkles\"\n", "name", "sparkles"));
    assert(declares("subPackage \"libs/base\"\n", "subPackage", "libs/base"));
}

private bool isFileAt(string p) @safe
{
    try
        return exists(p) && isFile(p);
    catch (Exception)
        return false;
}

/// Where `args` goes on `host`.
Launch launchOf(const string[] args, const Host host) @safe
{
    if (host.env.get(passthrough, null).length)
        return Launch(Route.dub, args.dup, null, null);
    return decide(args, contextOf(host));
}

/**
The pinned dub: `$SPARKLES_REAL_DUB`, else the first executable `dub` on
`$PATH` that is not `self` (this program, resolved). Null when there is none,
or when `$SPARKLES_REAL_DUB` names this program, which would start itself
forever.
*/
string realDub(const Host host, string self) @safe
{
    import std.algorithm.iteration : splitter;
    import std.path : absolutePath;

    // Without knowing itself, it cannot tell the pinned dub from itself.
    if (self is null)
        return null;
    string onPath(string name)
    {
        foreach (dir; host.env.get("PATH", "").splitter(pathSeparator))
        {
            if (!dir.length)
                continue;
            const candidate = buildPath(absolutePath(dir, host.cwd), name);
            if (isExecutableAt(candidate) && resolved(candidate) != self)
                return candidate;
        }
        return null;
    }

    if (const named = host.env.get("SPARKLES_REAL_DUB", null))
        if (named.length)
        {
            // A bare name is looked up as execvp would, past this program.
            const path = named.canFind('/') ? absolutePath(named, host.cwd) : onPath(named);
            return path is null || resolved(path) == self ? null : path;
        }
    return onPath("dub");
}

private bool isExecutableAt(string p) @safe
{
    import core.sys.posix.unistd : access, X_OK;
    import std.string : toStringz;

    if (!isFileAt(p))
        return false;
    const z = p.toStringz;
    return (() @trusted => access(z, X_OK) == 0)();
}

private string resolved(string path) @safe
{
    import core.stdc.stdlib : free;
    import core.sys.posix.stdlib : realpath;
    import std.string : fromStringz, toStringz;

    const z = path.toStringz;
    auto r = (() @trusted => realpath(z, null))();
    if (r is null)
        return path;
    scope (exit)
        (() @trusted => free(r))();
    return (() @trusted => r.fromStringz.idup)();
}

/// This program, resolved: what `realDub` skips on `$PATH`.
string selfPath() @safe
{
    import std.file : thisExePath;

    try
        return resolved(thisExePath);
    catch (Exception)
        return null;
}

/**
Runs `launch` on `host` in place of this process, so its exit status and
streams are the program's. A fallback's notice goes to `diagnostics` first.
Returns 127 when the program cannot be started.
*/
int start(const Launch launch, const Host host, File diagnostics, string self) @system
{
    string program;
    string[] argv;
    if (!resolve(launch, host, diagnostics, self, program, argv))
        return 127;
    return execute(program, argv, launch.directory, launch.route == Route.dub, diagnostics);
}

/**
Runs `launch` as `start` does, but as a child whose standard output is
`output`, and returns its exit status (a signal's as 128 plus it).
*/
int startChild(const Launch launch, const Host host, File diagnostics, string self, File output) @system
{
    import std.process : Config, spawnProcess, wait;
    import std.stdio : stdin;

    string program;
    string[] argv;
    if (!resolve(launch, host, diagnostics, self, program, argv))
        return 127;
    argv[0] = program;
    try
    {
        string[string] env;
        foreach (k, v; host.env)
            env[k] = v;
        if (launch.route == Route.dub)
            env[passthrough] = "1";
        const status = wait(spawnProcess(argv, stdin, output, diagnostics, env,
            Config.newEnv | Config.retainStdin | Config.retainStdout | Config.retainStderr,
            launch.directory.length ? launch.directory : host.cwd));
        return status < 0 ? 128 - status : status;
    }
    catch (Exception e)
    {
        diagnostics.writeln("dub: cannot run ", program, ": ", e.msg);
        return 127;
    }
}

// The program `launch` starts and its argv, or false, said, when there is none.
private bool resolve(const Launch launch, const Host host, File diagnostics, string self, out string program,
    out string[] argv) @safe
{
    if (launch.route == Route.dub)
    {
        program = realDub(host, self);
        if (program is null)
        {
            diagnostics.writeln("dub: no pinned dub to run: $SPARKLES_REAL_DUB is unset or names this dub, "
                ~ "and $PATH holds no other");
            return false;
        }
        if (launch.notice.length)
            diagnostics.writeln("dub: ", launch.notice, "; running the pinned dub (", program, ")");
        argv = ["dub"] ~ launch.arguments.dup;
    }
    else
    {
        import std.path : absolutePath;

        program = host.env.get("SPARKLES_DUB_FORWARD_CI", null);
        if (!program.length)
            program = "ci";
        // A relative path is the caller's, whatever directory ci starts in.
        else if (program.canFind('/'))
            program = absolutePath(program, host.cwd);
        argv = ["ci"] ~ launch.arguments.dup;
    }
    diagnostics.flush();
    return true;
}

private int execute(string program, string[] argv, string directory, bool toDub, File diagnostics) @system
{
    import core.stdc.errno : errno;
    import core.stdc.string : strerror;
    import std.file : chdir;
    import std.process : environment, execv, execvp;
    import std.string : fromStringz;

    if (directory.length)
        try
            chdir(directory);
        catch (Exception e)
        {
            diagnostics.writeln("dub: cannot enter ", directory, ": ", e.msg);
            return 127;
        }
    if (toDub)
    {
        import std.conv : text;
        import std.process : thisProcessID;

        environment[passthrough] = "1";
        // Should the pinned dub be a forwarding dub after all, it learns it
        // is this very process and stops (see `forward`).
        environment[handoff] = text(thisProcessID);
    }
    // A path runs as given; a bare name is looked up on $PATH.
    if (program.canFind('/'))
        execv(program, argv);
    else
        execvp(program, argv);
    diagnostics.writeln("dub: cannot run ", program, ": ", (() @trusted => strerror(errno).fromStringz)());
    return 127;
}

/// The forwarding `dub`: `args` after the program's name.
int forward(const string[] args, const Host host, File diagnostics) @system
{
    import std.conv : text;
    import std.process : thisProcessID;

    if (isHandoffLoop(host, thisProcessID))
    {
        diagnostics.writeln("dub: the pinned dub this process exec'd is a forwarding dub too; set "
            ~ "$SPARKLES_REAL_DUB to dub itself");
        return 127;
    }
    return start(launchOf(args, host), host, diagnostics, selfPath);
}

/**
Whether this process, `pid`, is a forwarding dub that a forwarding dub
exec'd as the pinned one: exec keeps the process id it set as `handoff`.
*/
bool isHandoffLoop(const Host host, int pid) @safe
{
    import std.conv : text;

    return host.env.get(handoff, null) == text(pid);
}

///
@("dub_forward.launch.isHandoffLoop")
@safe unittest
{
    assert(isHandoffLoop(Host("/", [handoff: "42"]), 42));
    assert(!isHandoffLoop(Host("/", [handoff: "42"]), 43), "a child of the pinned dub");
    assert(!isHandoffLoop(Host("/", null), 42));
}


version (unittest)
{
    import std.file : mkdirRecurse, readText, rmdirRecurse, setAttributes, tempDir, write;
    import std.conv : octal, text;
    import std.process : thisProcessID, thisThreadID;

    // A sparkles checkout with one package, a single-file program, and a
    // fake `ci` and pinned dub that record their working directory, the
    // passthrough variable and each argument in `<>`, print to standard
    // output and exit with 3 and 4.
    private struct Fixture
    {
        string base, repo, log;

        static Fixture make(string tag)
        {
            Fixture f;
            // Resolved, as a child shell sees its working directory: macOS's
            // temporary directory is under a symbolic link to /private.
            const unresolved = buildPath(tempDir, text("dub-forward-", tag, "-", thisProcessID, "-", thisThreadID));
            mkdirRecurse(unresolved);
            f.base = resolved(unresolved);
            f.repo = buildPath(f.base, "repo");
            f.log = buildPath(f.base, "log");
            mkdirRecurse(buildPath(f.repo, ".git"));
            mkdirRecurse(buildPath(f.repo, "libs", "base"));
            mkdirRecurse(buildPath(f.repo, "docs", "demo"));
            mkdirRecurse(buildPath(f.base, "bin"));
            write(buildPath(f.repo, "dub.sdl"), "name \"sparkles\"\nsubPackage \"libs/base\"\n");
            write(buildPath(f.repo, "libs", "base", "dub.sdl"), "name \"base\"\n");
            write(buildPath(f.repo, "x.d"), "#!/usr/bin/env dub\n/+ dub.sdl:\n    name \"x\"\n+/\nvoid main() {}\n");
            foreach (name, status; ["ci": 3, "dub": 4])
            {
                const fake = buildPath(f.base, "bin", name);
                write(fake, text("#!/bin/sh\n{ printf '%s' \"", name, " $PWD [$SPARKLES_DUB_PASSTHROUGH]\"; ",
                    "for a; do printf ' <%s>' \"$a\"; done; echo; } >> '", f.log, "'\necho ", name, " out\nexit ",
                    status, "\n"));
                setAttributes(fake, octal!755);
            }
            return f;
        }

        Host host(string cwd, string[string] extra = null) const
        {
            string[string] env = ["PATH": "/usr/bin:/bin", "SPARKLES_REAL_DUB": buildPath(base, "bin", "dub"),
                "SPARKLES_DUB_FORWARD_CI": buildPath(base, "bin", "ci")];
            foreach (k, v; extra)
                env[k] = v;
            return Host(cwd, env);
        }

        void remove() const
        {
            if (exists(base))
                rmdirRecurse(base);
        }
    }
}

///
@("dub_forward.launch.sparklesCheckout")
@system unittest
{
    auto f = Fixture.make("checkout");
    scope (exit)
        f.remove();
    assert(sparklesCheckout(buildPath(f.repo, "libs", "base")) == f.repo);
    assert(sparklesCheckout(f.repo) == f.repo);
    assert(sparklesCheckout(f.base) is null, "no .git above");
    // A checkout of another package is not one.
    write(buildPath(f.repo, "dub.sdl"), "name \"other\"\n");
    assert(sparklesCheckout(buildPath(f.repo, "libs", "base")) is null);
}

///
@("dub_forward.launch.isSubPackageOf")
@system unittest
{
    auto f = Fixture.make("sub");
    scope (exit)
        f.remove();
    assert(isSubPackageOf(f.repo, buildPath(f.repo, "libs", "base")));
    assert(!isSubPackageOf(f.repo, buildPath(f.repo, "docs", "demo")));
    assert(!isSubPackageOf(f.repo, f.repo));
}

///
@("dub_forward.launch.fakes")
@system unittest
{
    import std.string : splitLines;

    auto f = Fixture.make("fakes");
    scope (exit)
        f.remove();
    const notices = buildPath(f.base, "notices"), printed = buildPath(f.base, "stdout");
    auto diagnostics = File(notices, "w");
    auto output = File(printed, "w");
    int run(string[] args, const Host host)
        => startChild(launchOf(args, host), host, diagnostics, "/self", output);

    // Forwarded: ci's argv, argument for argument, in the request's
    // checkout, and its exit status.
    assert(run(["test", ":base", "--", "-i", "Buffer pool"], f.host(f.repo)) == 3);
    assert(run(["run", ":base", "--", "", "-x y"], f.host(f.repo)) == 3);
    assert(run(["build", "-b", "checked"], f.host(buildPath(f.repo, "libs", "base"))) == 3);
    assert(run(["./x.d", "a b"], f.host(f.repo)) == 3);
    assert(run(["--root", f.repo, "test", ":base"], f.host(f.base)) == 3);
    // dub's: unchanged, its exit status, a notice only for a fallback.
    assert(run(["describe", ":base"], f.host(f.repo)) == 4);
    assert(run(["build", ":base", "--force"], f.host(f.repo)) == 4);
    assert(run(["test", ":base"], f.host(f.repo, ["SPARKLES_DUB_PASSTHROUGH": "1"])) == 4);
    assert(run(["test", ":base"], f.host(f.base)) == 4, "outside the checkout");
    assert(run(["--root=docs/demo", "test"], f.host(f.repo)) == 4, "no sub-package");
    diagnostics.close();
    output.close();

    const base = buildPath(f.repo, "libs", "base");
    assert(readText(f.log).splitLines == [
        "ci " ~ f.repo ~ " [] <test> <:base> <--no-coverage> <--> <-i> <Buffer pool>",
        "ci " ~ f.repo ~ " [] <run> <:base> <--> <> <-x y>",
        "ci " ~ base ~ " [] <build> <--build> <checked>",
        "ci " ~ f.repo ~ " [] <run> <" ~ buildPath(f.repo, "x.d") ~ "> <--temp-build> <--> <a b>",
        "ci " ~ f.repo ~ " [] <test> <:base> <--no-coverage>",
        "dub " ~ f.repo ~ " [1] <describe> <:base>",
        "dub " ~ f.repo ~ " [1] <build> <:base> <--force>",
        "dub " ~ f.repo ~ " [1] <test> <:base>",
        "dub " ~ f.base ~ " [1] <test> <:base>",
        "dub " ~ f.repo ~ " [1] <--root=docs/demo> <test>",
    ], readText(f.log));
    // Standard output is the program's alone; the notices are on standard
    // error, one for each fallback.
    assert(readText(printed).splitLines == ["ci out", "ci out", "ci out", "ci out", "ci out", "dub out", "dub out",
        "dub out", "dub out", "dub out"], readText(printed));
    const said = readText(notices).splitLines;
    assert(said.length == 2 && said[0].startsWith("dub: ci does not model dub's `--force`; running the pinned dub (")
        && said[1].canFind("is none"), readText(notices));
}

///
@("dub_forward.launch.realDub")
@system unittest
{
    import std.stdio : stdout;

    auto f = Fixture.make("real");
    scope (exit)
        f.remove();
    const bin = buildPath(f.base, "bin");
    auto host = Host(f.repo, ["PATH": bin]);
    assert(realDub(host, "/self") == buildPath(bin, "dub"), "the first dub on $PATH");
    assert(realDub(host, resolved(buildPath(bin, "dub"))) is null, "never itself");
    // A file named dub that cannot run is passed over.
    mkdirRecurse(buildPath(f.base, "plain"));
    write(buildPath(f.base, "plain", "dub"), "");
    assert(realDub(Host(f.repo, ["PATH": buildPath(f.base, "plain") ~ ":" ~ bin]), "/self") == buildPath(bin, "dub"));
    host.env["SPARKLES_REAL_DUB"] = "/pinned/dub";
    assert(realDub(host, "/self") == "/pinned/dub");
    // Named as this program, it would start itself forever.
    host.env["SPARKLES_REAL_DUB"] = buildPath(bin, "dub");
    assert(realDub(host, resolved(buildPath(bin, "dub"))) is null);
    // A bare name is looked up on $PATH, past this program.
    host.env["SPARKLES_REAL_DUB"] = "dub";
    assert(realDub(host, resolved(buildPath(bin, "dub"))) is null);
    assert(realDub(host, "/self") == buildPath(bin, "dub"));
    // Not knowing itself, it guesses nothing.
    assert(realDub(host, null) is null);
    // None at all: 127, said.
    const notices = buildPath(f.base, "notices");
    auto diagnostics = File(notices, "w");
    assert(startChild(Launch(Route.dub, ["--version"]), Host(f.repo, ["PATH": ""]), diagnostics, null, stdout) == 127);
    diagnostics.close();
    assert(readText(notices).canFind("no pinned dub"));
}
