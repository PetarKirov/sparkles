/++
A stand-in for `ldc2` that makes `dub build` compile packages in parallel.

dub runs one compiler at a time, in dependency order, although a D library is
compiled from its dependencies' sources and never from their archives: only
the link needs them. Given this program as its compiler, dub plans the build
as always and runs its own generate steps, but each package's compile is only
recorded, with an empty file where its output belongs. The link, which dub
starts last, first runs every recorded compile, as many at once as
`$NIX_BUILD_CORES` allows, and then links.

It has to be named `ldc2`: dub knows a compiler by its file's name.

Environment:

$(LIST
    * `PARALLEL_LDC_REAL` the compiler to run;
    * `PARALLEL_LDC_QUEUE` a directory, private to one `dub build`.
)

A single file on Phobos alone, as the tools built with it need it first.
+/
module parallel_ldc2;

import core.time : Duration, MonoTime;
import std.algorithm.comparison : max;
import std.algorithm.iteration : filter, map, splitter, sum;
import std.algorithm.searching : canFind, endsWith, startsWith;
import std.algorithm.sorting : sort;
import std.array : array;
import std.conv : text, to;
import std.file : dirEntries, exists, getcwd, getSize, mkdirRecurse, readText, remove, SpanMode, write;
import std.path : absolutePath, baseName, buildPath, dirName;
import std.process : Config, environment, execv, Pid, spawnProcess, tryWait;
import std.stdio : File, stderr, stdin;

/// What an `ldc2` command line asks for.
enum Request
{
    /// Not a package's compile or link: run the compiler now.
    direct,
    /// A package's compile, which can wait until the link.
    compile,
    /// The link, which needs every compile before it.
    link,
}

/// The value of the last `-of=<path>` (or dub's `-of<path>`), or null.
string outputOf(in string[] args) @safe pure
{
    string found;
    foreach (arg; args)
        if (arg.startsWith("-of"))
            found = arg["-of".length .. $].startsWith("=") ? arg["-of=".length .. $] : arg["-of".length .. $];
    return found;
}

/// `inHook`: dub exports `DUB_PACKAGE` to the commands a recipe runs, whose
/// own builds must finish before dub goes on.
Request classify(in string[] args, bool inHook) @safe pure
{
    if (inHook || outputOf(args) is null || args.canFind("-o-") || args.canFind("-run"))
        return Request.direct;
    return args.canFind("-c") || args.canFind("-lib") ? Request.compile : Request.link;
}

@("parallel-ldc2.classify")
@safe pure
unittest
{
    assert(classify(["-c", "-o-", "-v", "probe.d"], false) == Request.direct);
    assert(classify(["-lib", "-oq", "-oflibx.a", "a.d"], false) == Request.compile);
    assert(classify(["-c", "-of=x.o", "a.d"], false) == Request.compile);
    assert(classify(["-ofx", "x.o", "liby.a"], false) == Request.link);
    assert(classify(["-c", "-ofgen.o", "gen.d"], true) == Request.direct);
}

/// The arguments of a response file, one on each line, quoted or bare, as dub
/// writes them.
string[] parseResponse(string content) @safe pure
{
    string[] args;
    foreach (line; content.splitter('\n'))
    {
        if (line.endsWith("\r"))
            line = line[0 .. $ - 1];
        if (line.length == 0)
            continue;
        if (line.length < 2 || line[0] != '"' || line[$ - 1] != '"')
        {
            args ~= line;
            continue;
        }
        string arg;
        for (size_t i = 1; i + 1 < line.length; i++)
        {
            if (line[i] == '\\' && i + 2 < line.length && (line[i + 1] == '"' || line[i + 1] == '\\'))
                i++;
            arg ~= line[i];
        }
        args ~= arg;
    }
    return args;
}

/// The inverse of `parseResponse`.
string writeResponse(in string[] args) @safe pure
{
    string content;
    foreach (arg; args)
    {
        content ~= '"';
        foreach (char c; arg)
        {
            if (c == '"' || c == '\\')
                content ~= '\\';
            content ~= c;
        }
        content ~= "\"\n";
    }
    return content;
}

@("parallel-ldc2.response.roundTrip")
@safe pure
unittest
{
    const args = ["-of=a b.o", `-d-version=Q"x"`, `C:\dir\`, "plain.d"];
    assert(parseResponse(writeResponse(args)) == args);
    assert(parseResponse("-g\n\n-I/x\r\n\"a b.d\"\n") == ["-g", "-I/x", "a b.d"]);
}

/// A source file among the arguments.
bool isSource(string arg) @safe pure nothrow @nogc
    => arg.length > 2 && arg[0] != '-' && arg[$ - 2 .. $] == ".d";

/// One compiler run the link waits for.
struct Job
{
    string name;
    string[] args;
    /// Where dub ran it: its paths are relative to there.
    string dir;
    /// The program's own compile goes first: it is longer than any library's.
    bool program;
    ulong size;
}

/// Runs `jobs`, at most `workers` at once; false when one failed.
bool runAll(Job[] jobs, size_t workers, string compiler, string queue)
{
    static struct Running
    {
        Job job;
        Pid pid;
        string log;
        MonoTime start;
    }

    jobs.sort!((a, b) => a.program != b.program ? a.program
        : a.size != b.size ? a.size > b.size : a.name < b.name);

    Running[] running;
    size_t next;
    bool failed;
    while (running.length || (next < jobs.length && !failed))
    {
        while (running.length < workers && next < jobs.length && !failed)
        {
            auto job = jobs[next];
            const stem = buildPath(queue, text("run-", next++));
            // Objects of an archive go through a directory of their own, so
            // that two compiles never write one name.
            mkdirRecurse(stem ~ ".objects");
            write(stem ~ ".rsp", writeResponse(job.args ~ (job.args.canFind("-lib")
                ? [text("-od=", stem, ".objects")] : null)));
            // `llvm-ar` adds to the archive it finds: take dub's placeholder away.
            const output = outputOf(job.args).absolutePath(job.dir);
            if (output.exists)
                output.remove;
            auto log = File(stem ~ ".log", "w");
            running ~= Running(job, spawnProcess([compiler, "@" ~ stem ~ ".rsp"], stdin, log, log,
                null, Config.none, job.dir), stem ~ ".log", MonoTime.currTime);
        }

        Running[] still;
        foreach (ref run; running)
        {
            const status = run.pid.tryWait;
            if (!status.terminated)
            {
                still ~= run;
                continue;
            }
            stderr.writefln("%6.1f s  %s%s", (MonoTime.currTime - run.start).total!"msecs" / 1000.0,
                run.job.name, status.status ? text(" failed with status ", status.status) : "");
            stderr.write(run.log.readText);
            failed |= status.status != 0;
        }
        const ended = still.length != running.length;
        running = still;
        if (!ended)
            pause();
    }
    return !failed;
}

private void pause()
{
    import core.thread : Thread;
    import core.time : msecs;

    Thread.sleep(20.msecs);
}

private size_t workerCount()
{
    import std.parallelism : totalCPUs;

    const cores = environment.get("NIX_BUILD_CORES", "0").to!size_t;
    return cores ? cores : max(totalCPUs, 1);
}

private ulong sizeOrZero(string path) => path.exists ? path.getSize : 0;

version (unittest) {}
else
int main(string[] argv)
{
    const compiler = environment["PARALLEL_LDC_REAL"];
    string[] args;
    foreach (arg; argv[1 .. $])
        args ~= arg.startsWith("@") ? parseResponse(arg[1 .. $].readText) : [arg];

    const request = classify(args, environment.get("DUB_PACKAGE", "").length != 0);
    if (request == Request.direct)
        return execv(compiler, [compiler] ~ argv[1 .. $]);

    const queue = environment["PARALLEL_LDC_QUEUE"];
    const output = outputOf(args);

    if (request == Request.compile)
    {
        const count = dirEntries(queue, "compile-*", SpanMode.shallow).array.length;
        write(buildPath(queue, text("compile-", count)), writeResponse(getcwd ~ args));
        // dub copies, and looks at the time of, what a compile leaves.
        mkdirRecurse(output.absolutePath.dirName);
        write(output, "");
        return 0;
    }

    Job[] jobs;
    foreach (entry; dirEntries(queue, "compile-*", SpanMode.shallow).array)
    {
        const recorded = parseResponse(entry.name.readText);
        const dir = recorded[0];
        auto compile = recorded[1 .. $].dup;
        // A later link of the same `dub build` must not run it again.
        entry.name.remove;
        jobs ~= Job(outputOf(compile).baseName, compile, dir, !compile.canFind("-lib"),
            compile.filter!isSource.map!(s => sizeOrZero(s.absolutePath(dir))).sum);
    }

    const start = MonoTime.currTime;
    const workers = workerCount;
    if (!runAll(jobs, workers, compiler, queue))
        return 1;
    stderr.writefln("%6.1f s  for %s compiles, %s at once",
        (MonoTime.currTime - start).total!"msecs" / 1000.0, jobs.length, workers);

    return execv(compiler, [compiler] ~ argv[1 .. $]);
}
