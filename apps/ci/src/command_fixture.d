/**
What a command's parity fixture needs (ci task-DAG M10): a fixture
repository to run it in, and its run captured as a person sees it.

A fixture runs a command's body as `ci` does, the one node of a graph on the
task-DAG executor, with `ci`'s uncoloured console as the logger, and keeps
every byte it writes to standard output and standard error besides the
executor's transcript. It compares them, and the exit status, with what the
command printed before it moved onto the graph, so a change to either fails
it. The capture points the process's file descriptors 1 and 2 at a file for
the run, so a fixture is `@serial`: nothing else may write meanwhile.
*/
module command_fixture;

version (unittest)
{
    import sparkles.build_primitives.task.model : TaskKind;
    import sparkles.core_cli.args : RunExpected;

    /// A command's run: what it wrote, its transcript with each duration
    /// replaced by `<t>`, and its result.
    struct CapturedRun
    {
        string output; /// standard output and standard error, interleaved
        string transcript; /// the executor's plain transcript, durations elided
        RunExpected!void result; /// the command's result

        /// The exit status `ci` would end with: 0 on success.
        int exitCode() const @safe pure nothrow @nogc => result.hasError ? result.error.exitCode : 0;
    }

    /**
    Runs `body` as the node `<kind>:<name>` of a one-node graph, as `ci check`
    and `ci fix` do (`one_node.runOneNode`), with `ci`'s console uncoloured at
    `info`, and captures the run. The process's logger, log levels and
    standard streams are restored after it.
    */
    CapturedRun captureCommand(string name, TaskKind kind, RunExpected!void delegate() body) @system
    {
        import console : ConsoleLogger;
        import core.stdc.stdio : fflush;
        import core.sys.posix.unistd : close, dup, dup2;
        import one_node : runFileNodesInto;
        import sparkles.base.logger : coreGlobalLogLevel, LogLevel, sharedCoreLog;
        import std.array : appender;
        import std.conv : text;
        import std.file : readText, remove, tempDir;
        import std.logger : globalLogLevel, sharedLog;
        import std.path : buildPath;
        import std.process : thisProcessID;
        import std.stdio : File, stderr, stdout;

        static size_t made;
        const path = buildPath(tempDir, text("ci-command-fixture-", thisProcessID, "-", ++made, ".txt"));
        auto file = File(path, "w+");
        scope (exit)
            remove(path);

        auto oldCore = sharedCoreLog;
        auto oldLog = sharedLog;
        const oldCoreLevel = coreGlobalLogLevel, oldLevel = globalLogLevel;
        auto console = new shared ConsoleLogger(LogLevel.info, false);
        sharedLog = console;
        sharedCoreLog = console;
        coreGlobalLogLevel = LogLevel.info;
        globalLogLevel = LogLevel.info;
        scope (exit)
        {
            sharedCoreLog = oldCore;
            sharedLog = oldLog;
            coreGlobalLogLevel = oldCoreLevel;
            globalLogLevel = oldLevel;
        }

        stdout.flush();
        stderr.flush();
        const savedOut = dup(1), savedErr = dup(2);
        assert(savedOut >= 0 && savedErr >= 0);
        dup2(file.fileno, 1);
        dup2(file.fileno, 2);
        auto transcript = appender!string;
        CapturedRun run;
        {
            scope (exit)
            {
                stdout.flush();
                stderr.flush();
                fflush(null);
                dup2(savedOut, 1);
                dup2(savedErr, 2);
                close(savedOut);
                close(savedErr);
            }
            run.result = runFileNodesInto(name, kind, null, null, body, transcript);
        }
        file.close();
        run.output = readText(path);
        run.transcript = elideDurations(transcript[]);
        return run;
    }

    /// `text` with every duration (`1.1s`, `12ms`, `850µs`, `2m3s`) replaced by
    /// `<t>`: what a fixture's transcript can compare.
    string elideDurations(string text) @safe
    {
        import std.regex : regex, replaceAll;

        return text.replaceAll(regex(`\d+(\.\d+)?(ns|µs|us|ms|s|m|h)(\d+(\.\d+)?(ms|s))?\b`), "<t>");
    }

    /**
    The plain transcript of the one-node graph `<kind>:<name>` that exited
    with `exitCode` (0, or the failure's status), durations elided: what
    every `ci check` and `ci fix` prints after its own lines (CIC2).
    */
    string oneNodeTranscript(string kind, string name, int exitCode) @safe pure
    {
        import std.conv : text;

        enum tail = " 0 degraded, 0 skipped, 0 blocked, 0 unneeded, 0 cancelled\n";
        if (exitCode == 0)
            return text(name, ": succeeded (<t>)\nsummary: 1 tasks: 1 succeeded, 0 failed,", tail,
                "time: <t>\nexit: 0\n");
        return text(name, ": failed: exit-status ", exitCode, " (<t>)\nsummary: 1 tasks: 0 succeeded, 1 failed,",
            tail, "failed: ", kind, ":", name, "\ntime: <t>\nexit: ", exitCode, "\n");
    }

    ///
    @("command_fixture.elideDurations")
    @safe unittest
    {
        assert(elideDurations("check: succeeded (1.1s)\ntime: 12ms\n") == "check: succeeded (<t>)\ntime: <t>\n");
        assert(elideDurations("summary: 1 tasks: 1 succeeded") == "summary: 1 tasks: 1 succeeded");
    }

    /**
    A git repository at a new directory of the temporary directory holding
    `files` (repository-relative path → contents), each added to the index,
    as a fixture's tree: its root. The caller removes it.
    */
    string fixtureRepository(string name, const string[string] files) @system
    {
        import sparkles.build_primitives.git_env : runGit;
        import std.conv : text;
        import std.file : mkdirRecurse, tempDir, write;
        import std.path : buildPath, dirName;
        import std.process : thisProcessID;

        static size_t made;
        const root = buildPath(tempDir, text("ci-", name, "-", thisProcessID, "-", ++made));
        mkdirRecurse(root);
        foreach (rel, contents; files)
        {
            const path = buildPath(root, rel);
            mkdirRecurse(path.dirName);
            write(path, contents);
        }
        foreach (args; [["init", "-q"], ["add", "-A"]])
        {
            const r = runGit(args, root);
            assert(r.status == 0, text(args, ": ", r.output));
        }
        return root;
    }

    /// Writes `contents` to `rel` in the fixture repository at `root` and
    /// adds it to the index; null contents remove it.
    void updateFixture(string root, string rel, string contents) @system
    {
        import sparkles.build_primitives.git_env : runGit;
        import std.file : exists, mkdirRecurse, remove, write;
        import std.path : buildPath, dirName;

        const path = buildPath(root, rel);
        if (contents is null)
        {
            if (exists(path))
                remove(path);
        }
        else
        {
            mkdirRecurse(path.dirName);
            write(path, contents);
        }
        const r = runGit(["add", "-A"], root);
        assert(r.status == 0, r.output);
    }
}
