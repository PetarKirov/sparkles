/**
Examples on the build graph (ci task-DAG M9, CIC8): each example a
single-file package planned as an application against the variants the run
plans, its extracted source at a content-addressed path (build graph BGG4),
and each run an in-process action, `example:run`, whose output the commands
read back in presentation order.

An example's run is a keyed, cacheable action (CIC31): its result, the
output it printed, is published under a key covering everything the run
sees — the binary's outputs digest, its arguments, its environment, its
working directory, its time limit and the machine — so an example whose
inputs are unchanged reuses its last passing run. A second, never-reused
action, `example:report`, reads that output back, from the store or from
the run that just wrote it.

A full-file example (`sourcePath`) is planned from its own file. A Node
module (`.mjs`) runs under `node` with nothing to build, on every request:
the modules it imports are not known to the graph.
*/
module example_graph;

import core.time : Duration;

import std.algorithm.searching : canFind, countUntil, endsWith, startsWith;
import std.conv : text;
import std.path : baseName, buildPath, relativePath;

import graph_driver : RunOptions;
import sparkles.test_runner.attributes : serial;

/// One example to build and, unless `buildOnly`, run.
struct ExampleJob
{
    string file;      /// the single-file package, absolute; or a `.mjs` module
    string label;     /// how reports name it
    string[] runArgs; ///
    bool buildOnly;   /// `// ci: build-only`: built, never run
    bool runAlways;   /// run on every request, never reused (CIC31)
    /// What is wrong with the output of a run that succeeded, reused or not;
    /// null when nothing is. A node of its own judges it, so a wrong output
    /// fails the graph, and fail-fast with it.
    string delegate(string output) verify;
}

/// What became of one example.
struct ExampleOutcome
{
    bool success;
    string output; /// the run's merged output, or the build's diagnostics
    bool reused;   /// the run's result came from the store (CIC31)
}

/**
The environment an example runs in (CIC31), as `NAME=value` entries sorted
by name: `ci`'s own, less what differs between two commands of one session
(a shell's `OLDPWD`, `SHLVL` and `_`; a contained run's `SPARKLES_CI_SCOPE`
and systemd's `INVOCATION_ID`, which name the run's own scope, CIC22), with
`PWD` naming `cwd` and every temporary directory (`TMPDIR`, `TMP`, `TEMP`,
`TEMPDIR`, and `nix develop`'s `NIX_BUILD_TOP`) naming `tmp`, a directory of
the run's own. What it returns with the run's `tmp` is exactly what the run
sees; with `tmp`'s placeholder, it keys the run, since every run's
temporary directory is new and empty whatever its path.
*/
string[] exampleEnvironment(const string[string] ambient, string cwd, string tmp) @safe pure
{
    import std.algorithm.sorting : sort;

    static immutable dropped = ["INVOCATION_ID", "OLDPWD", "SHLVL", "SPARKLES_CI_SCOPE", "_"];
    static immutable temporary = ["NIX_BUILD_TOP", "TEMP", "TEMPDIR", "TMP", "TMPDIR"];
    string[] env;
    foreach (name, value; ambient)
    {
        if (dropped.canFind(name) || name == "PWD" || temporary.canFind(name))
            continue;
        env ~= name ~ "=" ~ value;
    }
    env ~= "PWD=" ~ cwd;
    foreach (name; temporary)
        if (name in ambient || name == "TMPDIR")
            env ~= name ~ "=" ~ tmp;
    env.sort;
    return env;
}

///
@("example_graph.exampleEnvironment.stableAcrossShellCommands")
@safe pure unittest
{
    const a = exampleEnvironment(["PATH": "/bin", "SHLVL": "2", "OLDPWD": "/x", "TMPDIR": "/tmp/nix-shell.a",
        "PWD": "/r/sub", "SPARKLES_CI_SCOPE": "sparkles-ci-1-2", "INVOCATION_ID": "ab"], "/r", "$MEASURE/tmp");
    const b = exampleEnvironment(["PATH": "/bin", "SHLVL": "3", "_": "/bin/ci", "TMPDIR": "/tmp/nix-shell.b",
        "PWD": "/r", "SPARKLES_CI_SCOPE": "sparkles-ci-3-4", "INVOCATION_ID": "cd"], "/r", "$MEASURE/tmp");
    assert(a == b, "what differs between commands of a session is neither seen nor keyed");
    assert(a == ["PATH=/bin", "PWD=/r", "TMPDIR=$MEASURE/tmp"]);
    // A temporary directory is the run's own even when none was set.
    assert(exampleEnvironment(null, "/r", "/t") == ["PWD=/r", "TMPDIR=/t"]);
    // Any other variable is keyed as it is: a colour switch changes output.
    assert(exampleEnvironment(["NO_COLOR": "1"], "/r", "/t") != exampleEnvironment(null, "/r", "/t"));
}

/**
The facts of the machine an example observes (CIC31), as build graph BGX4
keys a shared verdict with them: the system type, the kernel's name,
release and version, and, on Linux, the first processor's model and
features as `/proc/cpuinfo` names them.
*/
string machineFacts() @safe
{
    string facts;
    version (Posix)
    {
        import core.sys.posix.sys.utsname : uname, utsname;
        import std.string : fromStringz;

        utsname u;
        if ((() @trusted => uname(&u))() == 0)
            facts ~= text("system ", (() @trusted => u.sysname.ptr.fromStringz)(), " ",
                (() @trusted => u.machine.ptr.fromStringz)(), "\nkernel ",
                (() @trusted => u.release.ptr.fromStringz)(), " ", (() @trusted => u.version_.ptr.fromStringz)(), "\n");
    }
    version (linux)
    {
        import std.file : FileException, readText;

        try
        {
            // The first processor's description: the lines before the first
            // blank one that name the model and its features.
            foreach (line; readText("/proc/cpuinfo").lineSplitter)
            {
                if (!line.strip.length)
                    break;
                foreach (field; ["model name", "flags", "Features", "CPU implementer", "CPU part", "vendor_id"])
                    if (line.startsWith(field) && line[field.length .. $].strip.startsWith(":"))
                        facts ~= "cpu " ~ line.strip ~ "\n";
            }
        }
        catch (Exception) // unreadable, or not text
            facts ~= "cpu unknown\n";
    }
    return facts;
}

@("example_graph.machineFacts.stable")
@safe unittest
{
    const facts = machineFacts();
    assert(facts == machineFacts(), "read twice, the same");
    version (Posix)
        assert(facts.startsWith("system "), facts);
}

/**
The lowercase hex SHA-256 of `fields`, each preceded by its length in
decimal and a colon, so no two lists of fields encode alike: one entry
`A=x\nB=y` and the two entries `A=x` and `B=y` digest apart.
*/
private string digestOfFields(const string[] fields) @safe pure
{
    import std.ascii : LetterCase;
    import std.digest.sha : SHA256, toHexString;

    SHA256 h;
    foreach (f; fields)
    {
        h.put(cast(const(ubyte)[]) text(f.length, ":"));
        h.put(cast(const(ubyte)[]) f);
    }
    return h.finish.toHexString!(LetterCase.lower).idup;
}

@("example_graph.digestOfFields.unambiguous")
@safe pure unittest
{
    assert(digestOfFields(["A=x\nB=y"]) != digestOfFields(["A=x", "B=y"]));
    assert(digestOfFields(["ab", "c"]) != digestOfFields(["a", "bc"]));
    assert(digestOfFields(["A=x"]) == digestOfFields(["A=x"]));
}

/// `name` as one segment of a task id: each `:`, whitespace or control
/// character, which a segment cannot hold, and each parenthesis, which would
/// end a `$IN(<id>)`, made `_`.
string segmentOf(string name) @safe pure nothrow
{
    auto s = name.dup;
    foreach (ref c; s)
        if (c == ':' || c <= ' ' || c == '\x7f' || c == '(' || c == ')')
            c = '_';
    return s.length ? s.idup : "_";
}

@("example_graph.segmentOf.validSegments")
@safe pure unittest
{
    assert(segmentOf("a b:c(d).d") == "a_b_c_d_.d");
    assert(segmentOf("plain.d") == "plain.d");
    assert(segmentOf("") == "_");
    assert(taskId("example", "0", segmentOf("x y:(z)")).hasValue);
}

/**
The content-addressed path an inline example's `code` is extracted to,
beneath the worktree's `build/md-examples` (BGG4): an unchanged example keeps
its path, so its compile is reused. `name` keeps the file's module name. An
in-tree dependency the example names by `version="*"`, as a reader copies it,
becomes a path to the worktree, so the file, run as it is written (`ci run`),
builds against this tree, as the graph does.
*/
string extractedExamplePath(string root, string name, string code)
{
    import std.file : exists, mkdirRecurse, readText, write;
    import std.path : dirName;

    const e = extractedExample(root, name, code);
    if (!exists(e.file) || readText(e.file) != e.text)
    {
        mkdirRecurse(e.file.dirName);
        write(e.file, e.text);
    }
    return e.file;
}

/// Where $(LREF extractedExamplePath) puts an example, and what it writes
/// there.
struct ExtractedExample
{
    string file; ///
    string text; ///
}

/// ditto, writing nothing
ExtractedExample extractedExample(string root, string name, string code)
{
    import std.digest.sha : sha256Of, toHexString;
    import std.array : appender;

    import std.ascii : LetterCase;
    import dub_deps : writeInTreeDeps;

    const digest = sha256Of(code).toHexString!(LetterCase.lower)[0 .. 16].idup;
    const dir = buildPath(root, "build", "md-examples", digest);
    const file = buildPath(dir, name ~ ".d");
    auto written = appender!string;
    writeInTreeDeps(written, code, root, dir);
    return ExtractedExample(file, written[]);
}

/**
Examples as part of a build graph run: the single files to plan, the run
actions to add once they are planned, and the handlers that run them. A
client puts `files` in `RunOptions.singleFiles`, calls `contribute` from its
`adjustPlan`, registers each of `handlers` under its name, and reads
`outcomes` from the finished run.
*/
final class ExamplePlan
{
    import graph_driver : GraphRun, Planned;
    import sparkles.build_primitives.task.action : InProcessAction;
    import sparkles.build_primitives.task.executor : TaskContext;
    import sparkles.build_primitives.task.model : TaskOutcome;
    import sparkles.event_horizon.sched : Sched;

    const(ExampleJob)[] jobs; ///
    Duration timeout;         ///
    string root;              /// the worktree every example runs in
    private string[string] ambient; // the environment the runs start from
    private string environmentDigest, machineDigest;
    private string[] runTask, reportTask, verifyTask;
    private size_t[string] jobOfTask;
    private string[string] linkOf;
    private string[size_t] outputOf; // by job, written by the handlers

    /**
    `ambient` is the environment the runs start from ($(LREF
    exampleEnvironment)); `machine`, the facts the runs are keyed with
    ($(LREF machineFacts)).
    */
    this(const ExampleJob[] jobs, Duration timeout, string root, const string[string] ambient, string machine)
    {
        this.jobs = jobs;
        this.timeout = timeout;
        this.root = root;
        foreach (k, v; ambient)
            this.ambient[k] = v;
        // Keyed with the temporary directory's placeholder: each run's own
        // is a directory of its own, the same whatever its path.
        environmentDigest = digestOfFields(exampleEnvironment(this.ambient, root, "$MEASURE/tmp"));
        machineDigest = digestOfFields([machine]);
        runTask = new string[jobs.length];
        reportTask = new string[jobs.length];
        verifyTask = new string[jobs.length];
    }

    /// The single-file packages to plan, each once.
    string[] files() const
    {
        import std.algorithm.iteration : uniq;
        import std.algorithm.sorting : sort;
        import std.array : array;

        string[] result;
        foreach (ref j; jobs)
            if (!j.file.endsWith(".mjs"))
                result ~= j.file;
        return result.sort.uniq.array;
    }

    /// The handlers the run names: `example:run`, `example:report`.
    TaskOutcome delegate(ref TaskContext!Sched, const ref InProcessAction)[string] handlers()
    {
        typeof(return) h;
        h["example:run"] = (ref TaskContext!Sched ctx, const ref InProcessAction a) => runExample(ctx, a);
        h["example:report"] = (ref TaskContext!Sched ctx, const ref InProcessAction a) => reportExample(ctx, a);
        h["example:verify"] = (ref TaskContext!Sched ctx, const ref InProcessAction a) => verifyExample(ctx, a);
        return h;
    }

    /**
    The arguments of an example's keyed run (CIC31), from which its key is
    made: where its output goes, its time limit, its working directory, its
    temporary directory, the digests of its environment and of the machine,
    then, after `--`, the program and its arguments. The binary is named
    through its link (`$IN`), so the key holds the binary's outputs digest.
    The job's position is not among them: an example keeps its key wherever
    it stands in its file.
    */
    /// The version of what `example:run` does with its arguments (CIC31):
    /// raised whenever the program would observe a change (its input, its
    /// environment rules, how its output is captured), so no run recorded
    /// under the old behaviour is reused.
    enum exampleRunProtocol = "1";
    string[] runArguments(string program, const string[] runArgs) const
        => ["$OUT/output", "--protocol=" ~ exampleRunProtocol, text("--time-limit=", timeout.total!"msecs", "ms"),
            "--cwd=" ~ root,
            "--tmp=$MEASURE/tmp", "--environment=" ~ environmentDigest, "--machine=" ~ machineDigest,
            // The arguments by their fields' digest too: the key lists them a
            // line each, which an argument holding a newline would blur.
            "--arguments=" ~ digestOfFields(runArgs), "--", program] ~ runArgs.dup;

    /// Adds each example's run and report, after its link, to the planned graph.
    void contribute(ref Planned p)
    {
        import std.digest.sha : sha256Of, toHexString;
        import std.ascii : LetterCase;
        import sparkles.build_graph.actions : Action, ActionKind, DeclaredOutput;
        import sparkles.build_primitives.task.action : TaskAction;
        import sparkles.build_primitives.task.model : EdgeCondition, EdgeReason, TaskEdge, taskId;

        bool[string] taken;
        // Judges job `i`'s output once `after`, its last task, left it.
        void verified(size_t i, string after, size_t variant)
        {
            if (jobs[i].verify is null)
                return;
            const verify = taskId("example", "verify", text(i), segmentOf(jobs[i].file.baseName)).value;
            verifyTask[i] = verify.text;
            p.graph.actions ~= Action(ActionKind.test, verify, variant,
                TaskAction(InProcessAction("example:verify", [text(i)])), null, 1);
            p.graph.edges ~= TaskEdge(taskId(after.split(":")).value, verify, EdgeCondition.onSuccess,
                EdgeReason.packageDependency);
        }
        foreach (i, ref j; jobs)
        {
            const base = segmentOf(j.file.baseName);
            const id = taskId("example", text(i), base).value;
            if (j.file.endsWith(".mjs"))
            {
                // Nothing to build: `node` runs the module, on every request.
                p.graph.actions ~= Action(ActionKind.test, id, size_t.max,
                    TaskAction(InProcessAction("example:run", runArguments("node", [j.file] ~ j.runArgs.dup))),
                    null, 1);
                runTask[i] = id.text;
                jobOfTask[id.text] = i;
                verified(i, id.text, size_t.max);
                continue;
            }
            const link = j.file in p.singleFileLinks;
            if (link is null)
                continue;
            linkOf[j.file] = *link;
            if (j.buildOnly)
                continue;
            size_t variant = size_t.max;
            string binary;
            foreach (ref a; p.graph.actions)
                if (a.id.text == *link)
                {
                    // The link declares the binary it writes (BGA3).
                    variant = a.variant;
                    binary = "$IN(" ~ a.id.text ~ ")/" ~ a.outputs[0].path;
                }
            auto args = runArguments(binary, j.runArgs);
            // The run's id names the example by its file and arguments, not
            // its position, so its recorded peak and time follow it (CIC23):
            // sixteen digits, which the identity keeps (a key digest's twelve
            // it drops).
            string tag = sha256Of(j.file.relativePath(root) ~ "\0" ~ j.runArgs.join("\0")).toHexString!(LetterCase.lower)[0 .. 16].idup;
            if (tag in taken)
                tag ~= "-" ~ text(i); // the same example twice in one run
            taken[tag] = true;
            const run = taskId("example", "run", base, tag).value;
            if (j.runAlways)
            {
                // `run-always`: a test's kind, which runs on every request.
                const always = taskId("example", "always", base, tag).value;
                p.graph.actions ~= Action(ActionKind.test, always, variant,
                    TaskAction(InProcessAction("example:run", args)), null, 1);
                p.graph.edges ~= TaskEdge(taskId((*link).split(":")).value, always, EdgeCondition.onSuccess,
                    EdgeReason.packageDependency);
                runTask[i] = always.text;
                jobOfTask[always.text] = i;
                verified(i, always.text, variant);
                continue;
            }
            // A generator's kind: keyed, published when it succeeds, and
            // reused while its key holds (CIC31).
            p.graph.actions ~= Action(ActionKind.generate, run, variant,
                TaskAction(InProcessAction("example:run", args)), [DeclaredOutput("output")], 1);
            p.graph.edges ~= TaskEdge(taskId((*link).split(":")).value, run, EdgeCondition.onSuccess,
                EdgeReason.packageDependency);
            // The report runs on every request, reading the output back
            // from the run or the store.
            p.graph.actions ~= Action(ActionKind.test, id, variant,
                TaskAction(InProcessAction("example:report", [text(i), "$IN(" ~ run.text ~ ")/output"])), null, 1);
            p.graph.edges ~= TaskEdge(run, id, EdgeCondition.onSuccess, EdgeReason.packageDependency);
            runTask[i] = run.text;
            reportTask[i] = id.text;
            jobOfTask[run.text] = i;
            verified(i, id.text, variant);
        }
    }

    /// What became of each example in run `g`, in `jobs`' order.
    ExampleOutcome[] outcomes(ref const GraphRun g)
    {
        auto result = new ExampleOutcome[jobs.length];
        string[] lines;
        string[][string] before;
        size_t[][string] linesOf;
        // The transcript names a task by its label (`link base:example
        // 4a0065`), not its id.
        static string labelOf(string id) => shortLabel(taskId(id.split(":")).value);
        // The task whose failure made fail-fast cancel the rest, and its lines.
        static string firstFailure(string log)
        {
            enum summary = "cancelled: fail-fast after ";
            string found;
            foreach (line; log.lineSplitter)
                if (line.startsWith(summary))
                {
                    // The summary names it by id; its lines, by label.
                    const first = labelOf(line[summary.length .. $]);
                    found = line ~ "\n";
                    foreach (l; log.lineSplitter)
                        if (l.startsWith("[" ~ first ~ " ") || l.startsWith(first ~ ": "))
                            found ~= l ~ "\n";
                    break;
                }
            return found;
        }
        foreach (i, ref j; jobs)
        {
            if (runTask[i].length && i in outputOf)
            {
                // Reported (a run that succeeded, executed or reused), or
                // run and failed (its report never ran).
                const reported = reportTask[i].length && g.stats.succeeded.get(reportTask[i], false);
                const ran = g.stats.executedTasks.canFind(runTask[i]);
                string output = outputOf[i];
                // A run that passed but whose report did not run (fail-fast
                // cancelled it): how the report ended says why it failed.
                if (reportTask[i].length && !reported && g.stats.succeeded.get(runTask[i], false))
                    foreach (line; g.log.lineSplitter)
                        if (line.startsWith(labelOf(reportTask[i]) ~ ": "))
                        {
                            output ~= line ~ "\n";
                            if (line.canFind(": cancelled"))
                                output ~= firstFailure(g.log);
                        }
                bool success = reported || (!reportTask[i].length && g.stats.succeeded.get(runTask[i], false));
                // Its verifier must have judged it: a match or a mismatch,
                // which presenting it tells apart. One that never ran, as
                // fail-fast cancels it, is no pass.
                if (success && verifyTask[i].length)
                {
                    const judged = g.stats.outcomes.get(verifyTask[i], OutcomeKind.cancelled);
                    success = judged == OutcomeKind.succeeded || judged == OutcomeKind.failed;
                    if (!success)
                        output ~= text(labelOf(verifyTask[i]), ": ", judged, ": its output was not verified\n");
                }
                result[i] = ExampleOutcome(success, output, reported && !ran);
                continue;
            }
            // Not run: its build failed (or, build-only, it built). The
            // build's diagnostics are the lines its own actions wrote.
            const link = linkOf.get(j.file, null);
            // Executed or reused, its outcome says whether it succeeded.
            const built = link.length && g.stats.outcomes.get(link, OutcomeKind.failed) == OutcomeKind.succeeded;
            // A build-only example that built has nothing more to say.
            if (j.buildOnly && built)
            {
                result[i] = ExampleOutcome(true);
                continue;
            }
            // The run's lines and edges, gathered once, for a failure alone.
            if (lines is null)
            {
                lines = g.log.lineSplitter.array;
                // By the label each line is of: `[<label> <stream>] <text>`, or
                // `<label>: <outcome>` unless it succeeded.
                foreach (at, line; lines)
                    if (line.startsWith("[") && line.indexOf("] ") > 0)
                    {
                        const head = line[1 .. line.indexOf("] ")];
                        if (head.canFind(' '))
                            linesOf[head[0 .. head.lastIndexOf(' ')]] ~= at;
                    }
                    else if (line.indexOf(": ") > 0 && !line[line.indexOf(": ") .. $].startsWith(": succeeded"))
                        linesOf[line[0 .. line.indexOf(": ")]] ~= at;
                foreach (ref e; g.plan.graph.edges)
                    before[e.dependent.text] ~= e.prerequisite.text;
            }
            // The lines of every action the link needs, and how each ended:
            // a dependency's failure, a cancellation or a timeout says why.
            string diagnostics;
            // A Node module has no link: its run is its farthest task.
            if (link.length || runTask[i].length)
            {
                // From the farthest task the example has, so a report or a
                // run that fail-fast cancelled says so.
                bool[string] needed = [reportTask[i].length ? reportTask[i] : runTask[i].length ? runTask[i] : link: true];
                for (string[] stack = needed.keys; stack.length;)
                {
                    const at = stack[$ - 1];
                    stack = stack[0 .. $ - 1];
                    foreach (prior; before.get(at, null))
                        if (prior !in needed)
                        {
                            needed[prior] = true;
                            stack ~= prior;
                        }
                }
                bool[size_t] mine; // the lines, once though labels may be shared
                foreach (id, _; needed)
                    foreach (at; linesOf.get(labelOf(id), null))
                        mine[at] = true;
                foreach (at; mine.keys.sort)
                {
                    const line = lines[at];
                    diagnostics ~= (line.startsWith("[") ? line[line.indexOf("] ") + 2 .. $] : line) ~ "\n";
                }
            }
            // Cancelled by fail-fast: the task that failed first, and its lines.
            if (diagnostics.canFind("cancelled"))
                diagnostics ~= firstFailure(g.log);
            const refused = g.plan.singleFileErrors.get(j.file, null);
            result[i] = ExampleOutcome(j.buildOnly && built, diagnostics.length ? diagnostics
                : refused.length ? "the example could not be planned: " ~ refused
                : link.length ? "" : "the example could not be planned");
        }
        return result;
    }

    /**
    `example:run`: runs the program after `--` in the worktree, in the
    environment $(LREF exampleEnvironment) gives it, its standard error
    merged into its output, within the time limit; writes the output to
    the file its first argument names and records it as its job's, and
    succeeds when the program exits zero.
    */
    private TaskOutcome runExample(ref TaskContext!Sched ctx, const ref InProcessAction action)
    {
        import std.file : FileException, mkdirRecurse, write;
        import sparkles.build_primitives.task.model : Failed, FailureReason, OutputStream, Succeeded;

        const job = jobOfTask[ctx.node.id.text];
        const outputFile = action.arguments[0];
        string tmp;
        size_t at = 1;
        for (; at < action.arguments.length && action.arguments[at] != "--"; ++at)
            if (action.arguments[at].startsWith("--tmp="))
                tmp = action.arguments[at]["--tmp=".length .. $];
        const argv = action.arguments[at + 1 .. $];
        try
            mkdirRecurse(tmp);
        catch (FileException e)
        {
            outputOf[job] = "cannot make the example's temporary directory: " ~ e.msg;
            return TaskOutcome(Failed(FailureReason.spawnFailed));
        }
        string output;
        const outcome = runProgram(ctx, argv, exampleEnvironment(ambient, root, tmp), root, timeout, output);
        outputOf[job] = output;
        if (outcome.match!((ref const Succeeded _) => true, (ref const _) => false))
            try
            {
                import std.path : dirName;

                mkdirRecurse(outputFile.dirName);
                write(outputFile, output);
            }
            catch (FileException e)
            {
                ctx.output(OutputStream.stderr, "cannot write the example's output: " ~ e.msg);
                return TaskOutcome(Failed(FailureReason.contract));
            }
        return outcome;
    }

    /// `example:verify`: job `arguments[0]`'s output, as its run or the store
    /// left it, against what is expected of it.
    private TaskOutcome verifyExample(ref TaskContext!Sched ctx, const ref InProcessAction action)
    {
        import std.conv : to;
        import sparkles.build_primitives.task.model : Failed, FailureReason, OutputStream, Succeeded;

        const job = action.arguments[0].to!size_t;
        const wrong = jobs[job].verify(outputOf[job]);
        if (!wrong.length)
            return TaskOutcome(Succeeded());
        ctx.output(OutputStream.stderr, wrong);
        return TaskOutcome(Failed(FailureReason.exitStatus, 1));
    }

    /// `example:report`: records the output a run left, executed or reused,
    /// as job `arguments[0]`'s.
    private TaskOutcome reportExample(ref TaskContext!Sched ctx, const ref InProcessAction action)
    {
        import std.conv : to;
        import std.file : FileException, read;
        import sparkles.build_primitives.task.model : Failed, FailureReason, OutputStream, Succeeded;

        const job = action.arguments[0].to!size_t;
        // As bytes: the run kept what the program printed, UTF-8 or not.
        try
            outputOf[job] = cast(string) read(action.arguments[1]).idup;
        catch (FileException e)
        {
            outputOf[job] = "cannot read the example's output: " ~ e.msg;
            ctx.output(OutputStream.stderr, outputOf[job]);
            return TaskOutcome(Failed(FailureReason.contract));
        }
        return TaskOutcome(Succeeded());
    }
}

/**
Builds and runs `jobs` on the build graph beneath the store at `cache`,
`capacity` weighted units at once (CIC1), each run limited to `timeout`;
the outcomes in `jobs`' order. `error` is why the graph could not run;
`log`, when given, receives the reporter's transcript.
*/
ExampleOutcome[] runExamplesOnGraph(string root, string cache, const ExampleJob[] jobs, uint capacity,
    Duration timeout, bool failFast, out string error, string* log = null)
{
    import core.atomic : atomicOp;
    import graph_driver : Planned, runGraph, RunOptions;
    import std.datetime.systime : Clock;
    import std.process : environment, thisProcessID;

    auto plan = new ExamplePlan(jobs, timeout, root, environment.toAA, machineFacts());
    RunOptions o;
    // A directory of this run's own, though one process runs several a second.
    static shared size_t made;
    o.into = buildPath(cache, "runs", text("ci-examples-", Clock.currTime.toUnixTime, "-", thisProcessID, "-",
        atomicOp!"+="(made, 1)));
    o.cache = cache;
    o.failFast = failFast;
    o.jobs = capacity;
    addExamples(o, plan);
    o.adjustPlan = (ref Planned p) { plan.contribute(p); };
    auto g = runGraph(root, null, o);
    if (log !is null)
        *log = g.log;
    if (g.error.length)
    {
        error = g.error;
        return new ExampleOutcome[jobs.length];
    }
    // An example the build graph cannot plan fails, saying why (E7): no
    // example builds or runs through dub.
    return plan.outcomes(g);
}

/**
Adds `plan`'s examples to the run `o` asks for, beside whatever else it
plans (M9; `ci pipeline`'s one graph, M12): their single-file packages, the
handlers of their runs and reports, and the runs' keys. The caller's
`adjustPlan` adds their actions with `plan.contribute`, and reads what
became of them with `plan.outcomes`.
*/
void addExamples(ref RunOptions o, ExamplePlan plan)
{
    o.singleFiles ~= plan.files;
    foreach (name, handler; plan.handlers)
        o.handlers[name] = handler;
    // M9, CIC31: an example's run is keyed on its program and the
    // arguments, variables and machine its action names, so an unchanged
    // one reuses its verdict. What the program reads as it runs (the
    // worktree, the tools on `PATH`, the network, the clock) is not
    // declared: an example that reads any of it is `run-always`. The
    // report is a test, never looked up.
    o.keyedHandlers ~= "example:run";
}

import std.array : array, join, split;
import std.algorithm.sorting : sort;
import std.string : indexOf, lastIndexOf, lineSplitter, strip;
import std.sumtype : match;

import sparkles.build_primitives.task.model : OutcomeKind, taskId;
import sparkles.build_graph.actions : shortLabel;

/**
Runs `argv` in `cwd` with exactly `env`, its standard error merged into its
output and its standard input empty, within `timeout`, the output written
to the task's transcript as it comes and returned in `output`; succeeds when
it exits zero.
*/
private auto runProgram(Ctx)(ref Ctx ctx, const string[] argv, const string[] env, string cwd,
    Duration timeout, out string output)
{
    import sparkles.build_primitives.task.model : CancelReason, Cancelled, Failed, FailureReason, OutputStream,
        Succeeded, TaskOutcome;

    version (Posix)
    {
        import sparkles.event_horizon.proc : ProcessEnd, ProcessEvent, ProcessEventKind, StdioMode, StdioSpec,
            SupervisedProcessConfig;
        import sparkles.event_horizon.supervise : supervise;

        SupervisedProcessConfig cfg;
        cfg.timeout = timeout;
        cfg.collectOutput = true;
        cfg.process.stderrSpec = StdioSpec(StdioMode.mergeStdout);
        // An empty, already-ended standard input: a program that would prompt
        // when it sees a terminal never does, on CI or a developer's terminal.
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        cfg.process.env = env;
        cfg.process.cwd = cwd;
        cfg.sampleInterval = Duration.zero;
        cfg.oomScoreAdj = 1000; // an example is the OOM killer's first choice (CIC22)
        // The limit the run admitted it under (task-DAG TDM20), its peak
        // recorded for the next run's prediction (CIC23).
        cfg.memoryMax = ctx.memoryLimit;
        void onEvent(in ProcessEvent ev)
        {
            if (ev.kind == ProcessEventKind.line)
                (() @trusted => ctx.output(OutputStream.stdout, cast(const(char)[]) ev.line.bytes))();
        }
        auto got = (() @trusted => supervise(*ctx.exec, argv, cfg, null, &onEvent))();
        if (got.hasError || got.value.spawnError.code != 0)
        {
            output = "cannot start " ~ argv[0];
            return TaskOutcome(Failed(FailureReason.spawnFailed, got.hasError ? 0 : got.value.spawnError.code));
        }
        output = (cast(const(char)[]) got.value.stdout_[]).idup;
        ctx.memoryPeak = got.value.usage.peakCgroupMemoryBytes;
        ctx.memoryLimitSet = got.value.memoryLimitSet;
        ctx.memoryLimitKilled = got.value.memoryLimitKilled;
        // Killed at its own limit (TDM20): said in its output, which the
        // commands show, as a timeout is.
        if (got.value.memoryLimitKilled)
        {
            output ~= text("\n(killed at its memory limit of ", ctx.memoryLimit / (1024 * 1024), " MiB)\n");
            return TaskOutcome(Failed(FailureReason.memoryLimit, got.value.status.code));
        }
        // How it ended, as the process driver maps it: a leader that exits
        // zero after its time ran out, or once cancelled, did not pass.
        final switch (got.value.end)
        {
            case ProcessEnd.exited:
                // Output cut short at the capture limit is no result to keep.
                if (got.value.status.ok && got.value.stdoutTruncated)
                {
                    output ~= "\n(its output passed the capture limit and was cut short)\n";
                    return TaskOutcome(Failed(FailureReason.contract));
                }
                if (got.value.status.ok)
                    return TaskOutcome(Succeeded());
                return TaskOutcome(got.value.status.signaled
                    ? Failed(FailureReason.signal, got.value.status.code)
                    : Failed(FailureReason.exitStatus, got.value.status.code));
            case ProcessEnd.timedOut:
                output ~= text("\n(timed out after ", timeout, ")\n");
                return TaskOutcome(Failed(FailureReason.timeout));
            case ProcessEnd.cancelled:
                output ~= "\n(cancelled)\n";
                return TaskOutcome(Cancelled(CancelReason.interrupted));
            case ProcessEnd.spawnFailed:
                output = "cannot start " ~ argv[0];
                return TaskOutcome(Failed(FailureReason.spawnFailed, got.value.spawnError.code));
        }
    }
    else
    {
        output = "examples run on POSIX hosts only";
        return TaskOutcome(Failed(FailureReason.spawnFailed));
    }
}

/// CIC31: a run is a keyed generator after its link, reported by a test
/// that reads its output; its key's arguments name the binary through the
/// link, the environment and the machine, never the example's position.
@("example_graph.ExamplePlan.contribute.keyedRunAndReport")
@system unittest
{
    import core.time : seconds;
    import graph_driver : Planned;
    import sparkles.build_graph.actions : Action, ActionKind, DeclaredOutput;
    import sparkles.build_primitives.task.action : InProcessAction, ProcessAction, TaskAction;

    Planned planOf(string[string] env, string machine, const ExampleJob[] jobs, out ExamplePlan plan)
    {
        Planned p;
        p.singleFileLinks["/r/a.d"] = "link:a:application:ldc";
        p.graph.actions ~= Action(ActionKind.link, taskId("link", "a", "application", "ldc").value, 0,
            TaskAction(ProcessAction(argv: ["ld"])), [DeclaredOutput("a")], 1);
        plan = new ExamplePlan(jobs, 5.seconds, "/r", env, machine);
        plan.contribute(p);
        return p;
    }
    const(Action)* find(ref Planned p, string prefix)
    {
        foreach (ref a; p.graph.actions)
            if (a.id.text.startsWith(prefix))
                return &a;
        return null;
    }
    string[] argsOf(const(Action)* a)
        => a.action.match!((ref const InProcessAction i) => i.arguments.dup, (ref const _) => string[].init);

    ExamplePlan plan;
    auto p = planOf(["PATH": "/bin"], "m", [ExampleJob("/r/a.d", "a.d", ["--x"])], plan);
    auto run = find(p, "example:run:a.d:");
    auto report = find(p, "example:0:a.d");
    assert(run !is null && report !is null);
    assert(run.kind == ActionKind.generate && run.outputs == [DeclaredOutput("output")]);
    assert(report.kind == ActionKind.test);
    const args = argsOf(run);
    assert(args[0] == "$OUT/output" && args[$ - 3 .. $] == ["--", "$IN(link:a:application:ldc)/a", "--x"], text(args));
    assert(args.canFind("--cwd=/r") && args.canFind("--time-limit=5000ms"));
    assert(argsOf(report) == ["0", "$IN(" ~ run.id.text ~ ")/output"]);

    // A verified example's verifier waits for that report, which reads back
    // a reused run's output as a fresh one's.
    ExamplePlan judgedPlan;
    auto judged = planOf(["PATH": "/bin"], "m", [ExampleJob("/r/a.d", "a.d", verify: (string o) => cast(string) null)], judgedPlan);
    assert(judged.graph.edges.canFind!(e => e.prerequisite.text == "example:0:a.d"
        && e.dependent.text == "example:verify:0:a.d"), text(judged.graph.edges));

    // Moved down its file, the example keeps its key's arguments and id.
    ExamplePlan second;
    auto q = planOf(["PATH": "/bin"], "m", [ExampleJob("/r/b.mjs", "b"), ExampleJob("/r/a.d", "a.d", ["--x"])], second);
    assert(argsOf(find(q, "example:run:a.d:")) == args && find(q, "example:run:a.d:").id == run.id);
    // Another environment or machine changes the key's arguments.
    ExamplePlan other;
    auto env = planOf(["PATH": "/usr/bin"], "m", [ExampleJob("/r/a.d", "a.d", ["--x"])], other);
    assert(argsOf(find(env, "example:run:a.d:")) != args);
    auto machine = planOf(["PATH": "/bin"], "n", [ExampleJob("/r/a.d", "a.d", ["--x"])], other);
    assert(argsOf(find(machine, "example:run:a.d:")) != args);
    // The same example twice gets two ids.
    auto twice = planOf(null, "m", [ExampleJob("/r/a.d", "a.d"), ExampleJob("/r/a.d", "a.d")], other);
    size_t runs;
    foreach (ref a; twice.graph.actions)
        runs += a.id.text.startsWith("example:run:");
    assert(runs == 2 && find(twice, "example:run:a.d:").id != twice.graph.actions[$ - 2].id);
}

/// CIC22: an example's process runs with `oom_score_adj` 1000, raised by its
/// spawn from a starting score below it, so a shortage the kernel resolves
/// by score takes it before `ci` (900) and anything outside the run.
@("example_graph.runExample.oomScore")
@serial
@system
unittest
{
    import core.time : seconds;
    import std.string : strip;
    import sparkles.test_runner.skip : skipTest;

    version (linux)
    {
        import core.sys.posix.unistd : getpid;
        import std.file : exists, rmdirRecurse, tempDir;
        import std.process : thisProcessID;
        import one_node : lowerOomScoreForTest, printOwnOomScore, runOneAction;
        import sparkles.build_primitives.task.model : Succeeded, TaskOutcome, taskId;
        import sparkles.event_horizon.cgroup : writeOomScoreAdj;

        const previous = lowerOomScoreForTest();
        if (previous == int.min)
            return skipTest("this process cannot lower its oom_score_adj below 1000");
        scope (exit)
            if (previous >= 1000) // lowered: raise it back
                cast(void) writeOomScoreAdj(getpid(), previous);
        const top = buildPath(tempDir, text("example-oom-", thisProcessID));
        scope (exit)
            if (exists(top))
                rmdirRecurse(top);
        // The plan's own handler, its one job the action `runOneAction` runs.
        auto plan = new ExamplePlan([ExampleJob(buildPath(top, "x.d"), "x")], 30.seconds, top, null, "m");
        plan.jobOfTask[taskId("test", "one-action").value.text] = 0;
        const outcome = runOneAction("example:run", [buildPath(top, "out", "output"), "--tmp=" ~ buildPath(top, "tmp"),
            "--", "/bin/sh", "-c", printOwnOomScore], plan.handlers["example:run"]);
        assert(outcome == TaskOutcome(Succeeded()), text(outcome, " ", plan.outputOf));
        assert(plan.outputOf[0].strip == "1000", plan.outputOf[0]);
    }
    else
        return skipTest("oom_score_adj is Linux's");
}

/// An example that passed, its report cancelled because another failed, says
/// which one failed and what that one printed: with fail-fast it may be the
/// only example shown.
@("example_graph.ExamplePlan.reportCancelledByFailFast")
@system unittest
{
    import graph_driver : GraphRun;

    auto plan = new ExamplePlan([ExampleJob("/w/a.mjs", "a")], Duration.zero, "/w", null, "m");
    plan.runTask[0] = "example:run:0:a.mjs";
    plan.reportTask[0] = "example:0:a.mjs";
    plan.outputOf[0] = "fine\n";
    GraphRun g;
    g.stats.succeeded["example:run:0:a.mjs"] = true;
    g.log = "[example:run:1:b.mjs stdout] it broke\nexample:run:1:b.mjs: failed: exit-status 1\n"
        ~ "example:0:a.mjs: cancelled: not-admitted\ncancelled: fail-fast after example:run:1:b.mjs\n";
    const got = plan.outcomes(g)[0];
    assert(!got.success);
    assert(got.output == "fine\nexample:0:a.mjs: cancelled: not-admitted\n"
        ~ "cancelled: fail-fast after example:run:1:b.mjs\n"
        ~ "[example:run:1:b.mjs stdout] it broke\nexample:run:1:b.mjs: failed: exit-status 1\n", got.output);
}

/// An example's output is judged by a node after the task that left it, a
/// run's or its reuse's report: a wrong one fails the graph, not only what
/// is printed after it. A build-only example that built is a success by its
/// link's outcome, whatever the transcript says beside it.
@("example_graph.ExamplePlan.verifyAndBuildOnly")
@system unittest
{
    import graph_driver : GraphRun, Planned;
    import one_node : runOneAction;
    import sparkles.build_primitives.task.model : OutcomeKind, TaskOutcome, kindOf;

    auto plan = new ExamplePlan([ExampleJob("/w/a.mjs", "a", verify: (string o) => o == "right" ? null : "wrong"),
        ExampleJob("/w/b.d", "b", buildOnly: true)], Duration.zero, "/w", null, "m");
    Planned p;
    plan.contribute(p);
    assert(p.graph.actions.length == 2 && p.graph.actions[1].id.text == "example:verify:0:a.mjs");
    assert(p.graph.edges.length == 1 && p.graph.edges[0].prerequisite.text == "example:0:a.mjs");
    auto judge = plan.handlers["example:verify"];
    plan.outputOf[0] = "right";
    assert(kindOf(runOneAction("example:verify", ["0"], judge)) == OutcomeKind.succeeded);
    // The example's run passed, and its verifier was cancelled: no pass.
    GraphRun cancelled;
    cancelled.stats.succeeded["example:0:a.mjs"] = true;
    cancelled.stats.outcomes["example:verify:0:a.mjs"] = OutcomeKind.cancelled;
    assert(!plan.outcomes(cancelled)[0].success);
    cancelled.stats.outcomes["example:verify:0:a.mjs"] = OutcomeKind.succeeded;
    assert(plan.outcomes(cancelled)[0].success);
    plan.outputOf[0] = "other";
    assert(kindOf(runOneAction("example:verify", ["0"], judge)) == OutcomeKind.failed);

    plan.linkOf["/w/b.d"] = "link:b:application:ldc:abc";
    GraphRun g;
    g.log = "link b:application abc: succeeded (1.2s)\n";
    assert(!plan.outcomes(g)[1].success, "by its outcome, not a line");
    g.stats.outcomes["link:b:application:ldc:abc"] = OutcomeKind.succeeded;
    assert(plan.outcomes(g)[1].success);
}
