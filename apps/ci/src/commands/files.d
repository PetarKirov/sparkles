/// Which files a command reads: tracked files, `--include-files` and
/// `--exclude-files` selection, and the repository root.
module commands.files;

import cli : FileSelection;
import sparkles.base.expected : ok;
import sparkles.base.logger : error;
import sparkles.core_cli.args : failRun, RunError, RunExpected;
import std.algorithm : canFind, filter, map, startsWith;
import std.array : array;
import std.conv : text, to;
import std.path : globMatch;
import std.process : execute;
import std.string : endsWith, lineSplitter, strip;

private string[] trackedMarkdownFiles()
{
    const result = execute(["git", "ls-files", "--", "*.md"]);
    if (result.status != 0)
    {
        error(i"Failed to enumerate markdown files with git ls-files");
        return [];
    }

    return result.output
        .lineSplitter
        .filter!(line => line.length != 0)
        .map!(line => line.idup)
        .array;
}

/// Git pathspecs for the repository's standalone example `.d` files — the
/// defaults `ci examples standalone` uses when no `--include-files` selection is
/// given: the `base`, `build-primitives`, and `core-cli` library demos plus the
/// worked examples that accompany the research docs
/// (`docs/research/async-io/io-uring/`, `docs/research/async-io/gcd/`,
/// `docs/research/units-of-measure/`,
/// `docs/research/cpu-pmu/`, `docs/research/sanitizers/`, `docs/research/manim/`,
/// `docs/research/anchored-overlays/`, `docs/research/property-tree/`,
/// `docs/research/http/`, and the four
/// per-subject `examples/`
/// directories under `docs/research/platform-ui-guidelines/`).
@safe pure nothrow
private string[] standaloneExampleGlobs()
{
    return [
        "libs/base/examples/*.d",
        "libs/build-primitives/examples/*.d",
        "libs/core-cli/examples/*.d",
        "libs/event-horizon/examples/*.d",
        "docs/libs/event-horizon/tutorial/snippets/*.d",
        "libs/wired/examples/*.d",
        "libs/http-legacy/examples/*.d",
        "docs/research/async-io/io-uring/examples/*.d",
        "docs/research/async-io/gcd/examples/*.d",
        "docs/research/build-systems/examples/*.d",
        "docs/research/units-of-measure/examples/*.d",
        "docs/research/cpu-pmu/examples/*.d",
        "docs/research/sanitizers/examples/*.d",
        "docs/research/manim/examples/*.d",
        "docs/research/anchored-overlays/examples/*.d",
        "docs/research/property-tree/examples/*.d",
        "docs/research/algebraic-effects/durable-execution/examples/*.d",
        "docs/research/images/mir-algorithm/examples/*.d",
        "docs/research/images/wired-flat-fit/examples/*.d",
        "docs/research/platform-ui-guidelines/color-derivation/examples/*.d",
        "docs/research/platform-ui-guidelines/gnome/examples/*.d",
        "docs/research/platform-ui-guidelines/kde/examples/*.d",
        "docs/research/platform-ui-guidelines/terminal/examples/*.d",
        "docs/research/autological-artifacts/cosmopolitan-ape/examples/*.d",
        "docs/research/autological-artifacts/self-selfdb/examples/*.d",
        "docs/research/linux-on-macos/examples/*.d",
        "docs/research/android-dev-env/concepts/examples/*.d",
        "docs/research/android-dev-env/device-validation/examples/*.d",
        "docs/research/android-dev-env/termux-play-store/examples/*.d",
        "docs/research/safe-path-traversal/examples/*.d",
        "docs/research/font-libraries/examples/*.d",
        "docs/research/fine-grained-locking/examples/*.d",
        "docs/research/shading-languages/examples/*.d",
        "docs/research/http/baseline-probe.d",
        // `glob` keeps `*` out of subdirectories: `support/` holds no programs.
        ":(glob)docs/research/http/codec-experiments/*.d",
        ":(glob)docs/research/http/tls-experiments/*.d",
        ":(glob)docs/research/http/quic-experiments/*.d",
        ":(glob)docs/research/http/h3-experiments/*.d",
        ":(glob)docs/research/http/io-experiments/*.d",
        ":(glob)docs/research/http/platform-experiments/*.d",
        ":(glob)docs/research/http/static-experiments/*.d",
    ];
}

private string[] trackedStandaloneExampleFiles()
{
    const result = execute(["git", "ls-files", "--"] ~ standaloneExampleGlobs());
    if (result.status != 0)
    {
        error(i"Failed to enumerate standalone example files with git ls-files");
        return [];
    }

    return result.output
        .lineSplitter
        .filter!(line => line.length != 0)
        .map!(line => line.idup)
        .array;
}

@safe pure nothrow @nogc
private bool isGlobSelector(string selector)
{
    return selector.canFind("*")
        || selector.canFind("?")
        || selector.canFind("[");
}

/// True when `path` should be dropped by a single `--exclude-files` selector.
///
/// Glob selectors use $(REF globMatch, std,path) (supports `**`). Non-glob
/// selectors match the path exactly, or any path under that directory
/// (`libs/foo` excludes `libs/foo` and `libs/foo/bar.md`).
@safe pure
private bool pathMatchesExclude(string path, string selector)
{
    if (path.length == 0 || selector.length == 0)
        return false;

    if (isGlobSelector(selector))
        return globMatch(path, selector);

    if (path == selector)
        return true;

    // Directory / prefix form: `libs/syntax/test/data` excludes the tree.
    const prefix = selector.endsWith("/") ? selector : selector ~ "/";
    return path.startsWith(prefix);
}

/// True when `path` matches any selector in `excludeSelectors`.
@safe pure
private bool isExcludedBy(string path, const(string)[] excludeSelectors)
{
    foreach (selector; excludeSelectors)
        if (pathMatchesExclude(path, selector))
            return true;
    return false;
}

@("ci.pathMatchesExclude.globAndPrefix")
@safe pure
unittest
{
    enum golden = "libs/syntax/test/data/md/goldens/code-tall.md";

    assert(pathMatchesExclude(golden, "libs/syntax/test/data/**"));
    assert(pathMatchesExclude(golden, "**/goldens/**"));
    assert(pathMatchesExclude(golden, "libs/syntax/test/data"));
    assert(pathMatchesExclude(golden, "libs/syntax/test/data/"));
    assert(pathMatchesExclude(golden, golden));
    assert(!pathMatchesExclude(golden, "libs/syntax/test/other/**"));
    assert(!pathMatchesExclude(golden, "libs/syntax/test/dat")); // not a path prefix
    assert(!pathMatchesExclude("README.md", "libs/syntax/test/data/**"));
    assert(!pathMatchesExclude("", "**"));
    assert(!pathMatchesExclude(golden, ""));
}

@("ci.isExcludedBy.anySelector")
@safe pure
unittest
{
    enum golden = "libs/syntax/test/data/md/goldens/code-tall.md";
    assert(isExcludedBy(golden, ["docs/**", "libs/syntax/test/data/**"]));
    assert(!isExcludedBy(golden, ["docs/**", "apps/**"]));
    assert(!isExcludedBy(golden, cast(string[])[]));
}

private string[] trackedFilesMatching(string pattern)
{
    const result = execute(["git", "ls-files", "--", pattern]);
    if (result.status != 0)
    {
        error(i"Failed to enumerate tracked files matching $(pattern)");
        return [];
    }

    return result.output
        .lineSplitter
        .filter!(line => line.length != 0)
        .map!(line => line.idup)
        .array;
}

/// The files `selectors` name: globs through `git ls-files`, paths as given.
package string[] selectedFiles(in string[] selectors)
{
    string[] selected;
    foreach (selector; selectors)
    {
        if (selector.length == 0)
            continue;

        if (isGlobSelector(selector))
            selected ~= trackedFilesMatching(selector);
        else
            selected ~= selector.idup;
    }
    return selected;
}

/// What a file-selecting command reads by default, and which files it takes.
package enum InputFiles
{
    markdown,         /// `.md` files, by default the tracked ones
    markdownExamples, /// `.md` files, with no default: the files must be named
    standalone,       /// `.d` example programs, by default the tracked example directories
}

/**
The files a command reads: `files.include` (or the defaults of `kind`), minus
`files.exclude`. An error when nothing is left: a selection that matched
nothing is a mistake, and so is a command with no default given no files.
*/
package RunExpected!(string[]) collectInputFiles(in FileSelection files, InputFiles kind, string command)
{
    string[] inputFiles = selectedFiles(files.include);
    if (inputFiles.length == 0 && files.include.length == 0)
        final switch (kind)
        {
            case InputFiles.markdown:
                inputFiles = trackedMarkdownFiles();
                break;
            case InputFiles.standalone:
                inputFiles = trackedStandaloneExampleFiles();
                break;
            case InputFiles.markdownExamples:
                return failRun!(string[])(command ~ " needs --include-files FILE|GLOB...");
        }

    const requiredSuffix = kind == InputFiles.standalone ? ".d" : ".md";
    auto selected = inputFiles
        .filter!(path => path.length > 0)
        .filter!(path => path.endsWith(requiredSuffix))
        .filter!(path => !isExcludedBy(path, files.exclude))
        .map!(path => path.idup)
        .array;
    if (selected.length == 0)
        return failRun!(string[])(text(command, ": the selection matched no ", requiredSuffix, " file"));
    return ok!RunError(selected);
}

/**
The top of the working tree the working directory lies in, as `git rev-parse
--show-toplevel` says it. Found without starting git where git's own search is
plain: no variable redirects it (`GIT_DIR`, `GIT_WORK_TREE` and the rest a
hook or a caller may set), and the nearest directory holding `.git` (a
repository's directory with its `HEAD`, or a worktree's `gitdir:` file) is
the caller's own and is not inside a `.git` directory. Anything else asks git.
*/
string detectRepoRoot()
{
    import std.file : getcwd;

    version (Posix)
    {
        string cwd;
        try
            cwd = getcwd();
        catch (Exception)
            cwd = null; // a directory gone: git says what that means
        if (const top = plainRepoRoot(cwd))
            return top;
    }
    const result = execute(["git", "rev-parse", "--show-toplevel"]);
    return result.status == 0
        ? result.output.strip
        : null;
}

// `detectRepoRoot` for the directory `cwd` (absolute, physical) where git's
// search is plain; null where git must say. Upward from `cwd`, on its file
// system only, as git searches: the first directory holding a `.git` entry
// git would take (a directory with its `HEAD`, or a `gitdir:` file naming
// one), each the caller's own; a directory that may itself be a repository's
// (`HEAD`, `objects` and `refs` in it) leaves the answer to git.
// Whether a repository's `config` may say anything of its work tree: `bare`
// set (`bare` alone is true) to anything but `false`, any `worktree`, an
// include, or a section header with more on its line. git reads those; the
// search without it does not.
private bool movesWorkTree(string config) @safe pure
{
    import std.algorithm.iteration : filter;
    import std.algorithm.searching : canFind;
    import std.array : array;
    import std.string : indexOf, lineSplitter, startsWith, toLower;
    import std.uni : isWhite;

    foreach (raw; config.lineSplitter)
    {
        const line = raw.filter!(c => !c.isWhite).array.toLower;
        if (line.startsWith("#") || line.startsWith(";"))
            continue;
        if (line == "bare" || line.startsWith("bare=") && line != "bare=false" || line.startsWith("worktree")
                || line.startsWith("[include"))
            return true;
        if (line.startsWith("["))
        {
            const close = line.indexOf(']');
            if (close < 0 || close + 1 < line.length && !line[close + 1 .. $].startsWith("#")
                    && !line[close + 1 .. $].startsWith(";"))
                return true;
        }
        if (line.canFind("\\"))
            return true; // a continued line: what it continues is git's to read
    }
    return false;
}

///
@("files.movesWorkTree")
@safe pure unittest
{
    assert(!movesWorkTree("[core]\n\trepositoryformatversion = 0\n\tbare = false\n\tlogallrefupdates = true\n"
        ~ "[remote \"origin\"]\n\turl = x\n# a comment\n"));
    assert(movesWorkTree("[core]\n\tbare = true\n"));
    assert(movesWorkTree("[core]\n\tbare\n"), "a key alone is true");
    assert(movesWorkTree("[core]\n\tworktree = /elsewhere\n"));
    assert(movesWorkTree("[core]\n\tBare = yes\n"));
    assert(movesWorkTree("[core] bare = true\n"), "a key on the section's line");
    assert(movesWorkTree("[include]\n\tpath = other\n"));
    assert(movesWorkTree("[includeIf \"gitdir:x\"]\n\tpath = other\n"));
}

version (Posix)
private string plainRepoRoot(string cwd) @trusted
{
    import core.sys.posix.sys.stat : lstat, stat, stat_t, S_IFDIR, S_IFMT, S_IFREG;
    import core.sys.posix.unistd : geteuid;
    import std.file : exists, readText;
    import std.path : absolutePath, buildNormalizedPath, buildPath, dirName, isAbsolute;
    import std.process : environment;
    import std.string : chomp, toStringz;

    static immutable redirecting = ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_CEILING_DIRECTORIES",
        "GIT_DISCOVERY_ACROSS_FILESYSTEM", "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
        "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM"];
    foreach (name; redirecting)
        if (environment.get(name) !is null)
            return null;
    if (!cwd.length || cwd[0] != '/')
        return null;
    stat_t here;
    if (lstat(cwd.toStringz, &here) != 0)
        return null;
    const device = here.st_dev;
    const uid = geteuid();
    bool owned(string path, uint kind)
    {
        stat_t st;
        return stat(path.toStringz, &st) == 0 && st.st_uid == uid && (st.st_mode & S_IFMT) == kind;
    }
    // A repository's directory, the caller's: its `HEAD`, its `objects` and
    // `refs`, and a configuration that says nothing of its work tree.
    bool repository(string path)
    {
        if (!owned(path, S_IFDIR) || !owned(buildPath(path, "HEAD"), S_IFREG)
                || !owned(buildPath(path, "objects"), S_IFDIR) || !owned(buildPath(path, "refs"), S_IFDIR))
            return false;
        const config = buildPath(path, "config");
        try
            return !exists(config) || owned(config, S_IFREG) && !movesWorkTree(readText(config));
        catch (Exception)
            return false;
    }
    // A worktree's own directory (`gitdir:`): its `HEAD`, and its `commondir`
    // naming the repository's; or a repository's directory itself.
    bool gitDirectory(string path)
    {
        if (!owned(path, S_IFDIR) || !owned(buildPath(path, "HEAD"), S_IFREG))
            return false;
        const common = buildPath(path, "commondir");
        if (!exists(common))
            return repository(path);
        string named;
        try
            named = readText(common).chomp;
        catch (Exception)
            return false;
        if (!owned(common, S_IFREG) || !named.length || exists(buildPath(path, "config.worktree")))
            return false;
        return repository(buildNormalizedPath(named.isAbsolute ? named : absolutePath(named, path)));
    }
    for (string dir = cwd; ; dir = dir.dirName)
    {
        stat_t st;
        if (lstat(dir.toStringz, &st) != 0 || st.st_dev != device)
            return null; // git stops at a file system's edge
        const dotGit = buildPath(dir, ".git");
        stat_t entry;
        if (lstat(dotGit.toStringz, &entry) == 0)
        {
            if (st.st_uid != uid || entry.st_uid != uid)
                return null; // git refuses a repository another user owns (`safe.directory`)
            if ((entry.st_mode & S_IFMT) == S_IFDIR)
                return repository(dotGit) ? dir : null;
            if ((entry.st_mode & S_IFMT) != S_IFREG)
                return null;
            string line;
            try
                line = readText(dotGit).chomp;
            catch (Exception)
                return null;
            enum prefix = "gitdir: ";
            if (line.length <= prefix.length || line[0 .. prefix.length] != prefix)
                return null;
            const target = line[prefix.length .. $];
            return gitDirectory(buildNormalizedPath(target.isAbsolute ? target : absolutePath(target, dir)))
                ? dir : null;
        }
        if (exists(buildPath(dir, "HEAD")) || exists(buildPath(dir, "objects")) || exists(buildPath(dir, "refs")))
            return null; // perhaps a repository's own directory, bare or `.git`: git says
        if (dir == "/")
            return null;
    }
}

/// The working tree's top, found without git, is the one git names: in a
/// repository git made and in a worktree it added, from the top and from
/// beneath it. A gitdir that is no repository's, an odd `.git`, a bare
/// repository on the way up and a configuration that speaks of the work
/// tree are left to git.
version (Posix)
@("files.plainRepoRoot")
@system unittest
{
    import std.file : getcwd, mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.test_runner.skip : skipTest;

    const plain = environment.get("GIT_DIR") is null && environment.get("GIT_WORK_TREE") is null
        && environment.get("GIT_CONFIG_PARAMETERS") is null;
    if (!plain)
        return skipTest("git's search is redirected here");
    // Physical, as `getcwd` gives a directory and git names it: Darwin's
    // temporary directory lies behind a link (`/tmp` is `/private/tmp`).
    const top = () @trusted {
        import core.stdc.stdlib : free;
        import core.sys.posix.stdlib : realpath;
        import std.string : fromStringz, toStringz;

        const logical = buildPath(tempDir, "plain-root-" ~ thisProcessID.to!string);
        mkdirRecurse(logical);
        auto p = realpath(logical.toStringz, null);
        assert(p !is null, logical);
        scope (exit)
            free(p);
        return p.fromStringz.idup;
    }();
    const main = buildPath(top, "main");
    mkdirRecurse(buildPath(main, "a", "b"));
    scope (exit)
        rmdirRecurse(top);
    string gitIn(string dir, string[] args...)
    {
        const r = execute(["git", "-C", dir] ~ args);
        assert(r.status == 0, r.output);
        return r.output.strip;
    }
    if (execute(["git", "--version"]).status != 0)
        return skipTest("no git here");
    gitIn(main, "init", "-q");
    gitIn(main, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x");
    gitIn(main, "worktree", "add", "-q", buildPath(top, "linked"));
    mkdirRecurse(buildPath(top, "linked", "c"));
    foreach (where; [main, buildPath(main, "a", "b"), buildPath(top, "linked"), buildPath(top, "linked", "c")])
        assert(plainRepoRoot(where) == gitIn(where, "rev-parse", "--show-toplevel"), where);

    const tree = buildPath(top, "tree");
    mkdirRecurse(buildPath(tree, "a", "b"));
    write(buildPath(tree, ".git"), "gitdir: " ~ buildPath(top, "repo", "worktrees", "gone") ~ "\n");
    assert(plainRepoRoot(buildPath(tree, "a")) is null, "a gitdir that is no repository's: git decides");
    write(buildPath(tree, ".git"), "not a gitdir line\n");
    assert(plainRepoRoot(buildPath(tree, "a")) is null, "nor what an odd .git means");
    mkdirRecurse(buildPath(tree, "a", "objects"));
    mkdirRecurse(buildPath(tree, "a", "refs"));
    write(buildPath(tree, "a", "HEAD"), "ref: refs/heads/main\n");
    assert(plainRepoRoot(buildPath(tree, "a", "b")) is null, "a bare repository on the way up: git decides");
    gitIn(main, "config", "core.worktree", buildPath(top, "tree"));
    assert(plainRepoRoot(main) is null, "a configuration that moves the work tree: git decides");
    assert(plainRepoRoot("relative") is null);
}
