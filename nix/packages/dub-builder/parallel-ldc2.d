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
    * `PARALLEL_LDC_QUEUE` a directory, private to one `dub build`;
    * `PARALLEL_LDC_SPLIT` in how many parts to compile the program itself
        (default 1). One compiler invocation uses one core, so the program's own
        compile otherwise bounds the build. A fixed number, never the machine's
        cores: the parts decide the program's bytes;
    * `PARALLEL_LDC_NO_DEBUG_INFO` set to drop `-g`, where the install phase
        strips what it produces;
    * `PARALLEL_LDC_SAVE` a directory to keep every archive in, named by the
        command that made it (`compileKey`);
    * `PARALLEL_LDC_LIBRARIES_ONLY` set to compile the archives and leave the
        program an empty file;
    * `PARALLEL_LDC_TREE` the source tree, whose place no archive's name depends
        on;
    * `PARALLEL_LDC_PREBUILT` such directories, separated by colons, whose
        archives stand for the compiles they name. The caller vouches that both builds read the same
        sources. An archive no compile asks for fails the link, so that a
        command that changed on one side only is an error and not a slow build.
)

A single file on Phobos alone, as the tools built with it need it first.
+/
module parallel_ldc2;

import core.time : Duration, MonoTime;
import std.algorithm.comparison : max;
import std.algorithm.iteration : filter, map, splitter, sum;
import std.algorithm.searching : canFind, endsWith, minIndex, startsWith;
import std.algorithm.sorting : sort;
import std.array : array;
import std.conv : text, to;
import std.file : copy, dirEntries, exists, getcwd, getSize, mkdirRecurse, readText, remove, SpanMode, write;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath, dirName, setExtension;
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

/**
What names an archive made by `args` in `dir`: a hash of the command without its
output, with every path absolute, and `dubHome` and `tree` taken out, as two
builds keep them in different places.
*/
string compileKey(in string[] args, string dir, string dubHome, string tree) @safe
{
    import std.array : replace;
    import std.digest : toHexString, LetterCase;
    import std.digest.sha : sha256Of;

    string rooted(string path)
    {
        const full = path.absolutePath(dir).buildNormalizedPath;
        const shared_ = dubHome.length ? full.replace(dubHome, "$DUB_HOME") : full;
        return tree.length ? shared_.replace(tree, "$TREE") : shared_;
    }

    string[] named;
    foreach (arg; args)
    {
        if (arg.startsWith("-of"))
            continue;
        if (arg.startsWith("-I") || arg.startsWith("-J"))
            named ~= arg[0 .. 2] ~ rooted(arg[2 .. $]);
        else
            named ~= arg.startsWith("-") ? arg : rooted(arg);
    }
    return sha256Of(writeResponse(named)).toHexString!(LetterCase.lower)[0 .. 32].idup;
}

@("parallel-ldc2.compileKey")
@safe
unittest
{
    const key = compileKey(["-lib", "-I/a/.dub/p/src", "-ofx.a", "../l/m.d"], "/a/t/app", "/a/.dub", "/a/t");
    assert(key == compileKey(["-lib", "-I/b/.dub/p/src", "-ofy.a", "../l/m.d"], "/b/s/app", "/b/.dub", "/b/s"));
    assert(key != compileKey(["-lib", "-O3", "-I/a/.dub/p/src", "../l/m.d"], "/a/t/app", "/a/.dub", "/a/t"));
    assert(key != compileKey(["-lib", "-I/a/.dub/p/src", "../k/m.d"], "/a/t/app", "/a/.dub", "/a/t"));
}

/// A source file among the arguments: what a part of a compile takes a share of.
bool isSource(string arg) @safe pure nothrow @nogc
    => arg.length > 2 && arg[0] != '-' && arg[$ - 2 .. $] == ".d";

/// The name of part `index` of the object `output`.
string partName(string output, size_t index) @safe pure
    => output.setExtension(text("part", index, ".o"));

/**
Splits a compile to one object into `parts` compiles of a share of the sources
each, balanced by `sizeOf`. The command is returned whole when it has fewer
sources than that, or was not given `-linkonce-templates`: without it LDC
leaves a template to another module of the same command, which may be in
another part.
*/
string[][] splitCompile(string[] args, size_t parts, scope ulong delegate(string) sizeOf)
{
    auto sources = args.filter!isSource.array;
    if (parts < 2 || sources.length < parts || args.canFind("-lib")
        || !args.canFind("-linkonce-templates"))
        return [args];

    sources.sort!((a, b) => sizeOf(a) != sizeOf(b) ? sizeOf(a) > sizeOf(b) : a < b);
    auto shares = new string[][parts];
    auto loads = new ulong[parts];
    foreach (source; sources)
    {
        const least = loads.minIndex;
        shares[least] ~= source;
        loads[least] += sizeOf(source);
    }

    const output = outputOf(args);
    const common = args.filter!(a => !isSource(a) && !a.startsWith("-of")).array;
    string[][] split;
    foreach (i, share; shares)
        split ~= common ~ text("-of=", partName(output, i)) ~ share;
    return split;
}

@("parallel-ldc2.splitCompile")
@system
unittest
{
    ulong size(string s) => s == "big.d" ? 10 : 3;
    const common = ["-c", "-O3", "-linkonce-templates"];
    auto split = splitCompile(["-c", "-O3", "-linkonce-templates", "-ofout/x.o",
        "a.d", "big.d", "b.d", "c.d"], 2, &size);
    assert(split == [
        common ~ ["-of=out/x.part0.o", "big.d"],
        common ~ ["-of=out/x.part1.o", "a.d", "b.d", "c.d"],
    ]);

    auto unsplittable = ["-c", "-ofx.o", "a.d", "b.d"];
    assert(splitCompile(unsplittable, 2, &size) == [unsplittable]);
}

/// One compiler run the link waits for.
struct Job
{
    string name;
    string[] args;
    /// Where dub ran it: its paths are relative to there.
    string dir;
    /// The program's own compiles go first: each is longer than any library's.
    bool program;
    ulong size;
    /// Where to keep a copy of the archive, or null.
    string save;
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
            if (status.status == 0 && run.job.save)
                copy(outputOf(run.job.args).absolutePath(run.job.dir), run.job.save);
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
    if (environment.get("PARALLEL_LDC_NO_DEBUG_INFO", "").length)
        args = args.filter!(a => a != "-g").array;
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

    const parts = environment.get("PARALLEL_LDC_SPLIT", "1").to!size_t;
    Job[] jobs;
    string[][string] partsOf;
    const dubHome = environment.get("DUB_HOME", "").buildNormalizedPath;
    const save = environment.get("PARALLEL_LDC_SAVE", "");
    const tree = environment.get("PARALLEL_LDC_TREE", "").buildNormalizedPath;
    const librariesOnly = environment.get("PARALLEL_LDC_LIBRARIES_ONLY", "").length != 0;
    string[string] unused;
    foreach (directory; environment.get("PARALLEL_LDC_PREBUILT", "").splitter(':').filter!(d => d.length))
        foreach (entry; dirEntries(directory, "*.a", SpanMode.shallow))
            unused[entry.name.baseName] = entry.name;
    foreach (entry; dirEntries(queue, "compile-*", SpanMode.shallow).array)
    {
        const recorded = parseResponse(entry.name.readText);
        const dir = recorded[0];
        auto compile = recorded[1 .. $].dup;
        // A later link of the same `dub build` must not run it again.
        entry.name.remove;
        const target = outputOf(compile);
        const program = !compile.canFind("-lib");
        const archive = program ? null : compileKey(compile, dir, dubHome, tree) ~ "-" ~ target.baseName;
        if (program && librariesOnly)
            continue;
        if (auto prebuilt = program ? null : archive in unused)
        {
            copy(*prebuilt, target.absolutePath(dir));
            unused.remove(archive);
            stderr.writefln("prebuilt  %s", target.baseName);
            continue;
        }
        auto split = splitCompile(compile, program ? parts : 1,
            s => sizeOrZero(s.absolutePath(dir)));
        foreach (part; split)
            jobs ~= Job(outputOf(part).baseName, part, dir, program,
                part.filter!isSource.map!(s => sizeOrZero(s.absolutePath(dir))).sum,
                save.length && !program ? buildPath(save, archive) : null);
        if (split.length > 1)
            partsOf[target] = split.map!(part => outputOf(part)).array;
    }

    foreach (archive; unused.byKey)
        stderr.writefln("error: no compile asks for the prebuilt %s: its command, or this one, changed", archive);
    if (unused.length)
        return 1;

    const start = MonoTime.currTime;
    const workers = workerCount;
    if (!runAll(jobs, workers, compiler, queue))
        return 1;
    stderr.writefln("%6.1f s  for %s compiles, %s at once",
        (MonoTime.currTime - start).total!"msecs" / 1000.0, jobs.length, workers);

    if (librariesOnly)
    {
        write(output, "");
        return 0;
    }

    string[] link;
    foreach (arg; args)
        link ~= partsOf.get(arg, [arg]);
    const response = buildPath(queue, "link.rsp");
    write(response, writeResponse(link));
    return execv(compiler, [compiler, "@" ~ response]);
}
