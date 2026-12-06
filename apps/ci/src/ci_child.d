/**
`ci` as a process of its own for its tests: the test binary, told so by its
first arguments, is `ci`. A fixture that runs it checks what a body called in
process cannot: the command line's dispatch, the exit status and the two
standard streams apart.
*/
module ci_child;

version (unittest)
{
    import cli : ciMain;

    /// What `ci` did as a process.
    struct CiRun
    {
        int status; /// its exit status
        string output; /// its standard output
        string err; /// its standard error
    }

    private enum asCi = ["--no-runner", "--as-ci"];

    // Before the runner: a test binary started as `ci` is `ci`, and ends as it
    // does. The one module constructor among `ci`'s modules: a second would
    // need an order the cycle between them does not give (druntime says so).
    static this()
    {
        import core.runtime : Runtime;
        import core.stdc.stdlib : exit;
        import core.thread.threadbase : thread_isMainThread;
        import std.process : environment;

        const args = Runtime.args;
        if (args.length <= asCi.length || args[1 .. 1 + asCi.length] != asCi || !thread_isMainThread)
            return;
        environment["SPARKLES_DUB_PASSTHROUGH"] = "1";
        exit(ciMain("ci" ~ args[1 + asCi.length .. $].dup));
    }

    /// Runs `ci <args>` in `workDir`, uncoloured, and outside any repository
    /// git may have exported.
    CiRun runCi(const string[] args, string workDir) @system
    {
        import sparkles.build_primitives.git_env : gitChildEnvironment;
        import core.atomic : atomicOp;
        import std.conv : text;
        import std.file : exists, readText, remove, tempDir, thisExePath;
        import std.path : buildPath;
        import std.process : Config, spawnProcess, thisProcessID, wait;
        import std.stdio : File, stdin;

        static shared uint made;
        const stem = buildPath(tempDir, text("ci-child-", thisProcessID, "-", atomicOp!"+="(made, 1)));
        const outPath = stem ~ ".out", errPath = stem ~ ".err";
        scope (exit)
            foreach (path; [outPath, errPath])
                if (exists(path))
                    remove(path);
        auto env = gitChildEnvironment();
        env["NO_COLOR"] = "1";
        const status = wait(spawnProcess([thisExePath] ~ asCi ~ args, File("/dev/null"), File(outPath, "w"),
            File(errPath, "w"), env, Config.newEnv, workDir));
        return CiRun(status, readText(outPath), readText(errPath));
    }
}
