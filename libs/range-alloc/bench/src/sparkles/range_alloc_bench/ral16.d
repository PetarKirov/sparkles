/**
`range-alloc-ral16`: RAL15's placements and RAL16's bounds, measured.

---
range-alloc-ral16 [--cpu N] [--processes N] [--runs N] [--traces NAME,…]
---

Starts itself `--processes` times (15 by default, a number fixed before the
first), one process after another, each pinned to the same CPU, and prints each
one's ratios. Each replays every trace through both allocators and both empty loops, in
turn, seven times. Every process must keep every bound but time's, which is on
the median over the processes ($(MREF sparkles,range_alloc_bench,verdict)).

Exits with 0 when RAL16 holds on every trace, 1 when it does not, and 3 when
the run was filtered or shortened and what it measured passes.
*/
module sparkles.range_alloc_bench.ral16;

version (RangeAllocRal16):

import std.algorithm : canFind, filter, map, maxElement, minElement, splitter, startsWith;
import std.array : array, join;
import std.conv : text;
import std.exception : enforce;
import std.file : thisExePath;
import std.process : execute;
import std.stdio : stdout, writef, writefln, writeln;
import std.string : lineSplitter;

import sparkles.range_alloc.traces_test : Digest, recorded, traceNames;
import sparkles.range_alloc_bench.meter : Meter, Reading;
import sparkles.range_alloc_bench.replay;
import sparkles.range_alloc_bench.verdict;

int main(string[] args)
{
    import std.getopt : getopt;

    int cpu = -1;
    size_t runs = fullRuns, processes = fullProcesses;
    string only;
    bool child;
    getopt(args, "cpu", &cpu, "processes", &processes, "runs", &runs, "traces", &only,
        "child", "one measuring process: a line a trace, for the one that started it", &child);
    enforce(runs && processes, "--runs and --processes must be at least 1");
    const wanted = only.splitter(',').array;
    foreach (name; wanted)
        enforce(traceNames[].canFind(name), "no trace `" ~ name ~ "`");
    const names = traceNames[].filter!(n => !wanted.length || wanted.canFind(n)).array;

    cpu = pin(cpu);
    if (child)
    {
        foreach (name; names)
            writeln(mark, measure(name, runs).toLine);
        return 0;
    }

    writefln("CPU %s, %s processes of %s replays a loop, D %s %s; load %s", cpu, processes, runs, __VENDOR__,
        __VERSION__, load);
    writefln("\nnet figures against the C++ allocator's, by process:");
    writef("%-7s", "process");
    foreach (name; names)
        writef(" %19s", name);
    writef("\n%-7s", "");
    foreach (_; names)
        writef(" %9s %9s", "instr", "time");
    writeln();
    auto traces = new Result[][](names.length);
    foreach (p; 0 .. processes)
    {
        // One after another: side by side they would share a cache.
        const ran = execute([thisExePath, "--child", text("--cpu=", cpu), text("--runs=", runs),
            "--traces=" ~ names.join(",")]);
        enforce(ran.status == 0, text("process ", p + 1, " failed: ", ran.output));
        const results = ran.output.lineSplitter.filter!(l => l.startsWith(mark))
            .map!(l => Result.parse(l[mark.length .. $])).array;
        enforce(results.map!(r => r.trace).array == names, "a process measured other traces than asked");
        writef("%-7s", p + 1);
        foreach (i, ref r; results)
        {
            traces[i] ~= r;
            writef(" %9.3f %9.3f", r.instructionRatio, r.timeRatio);
        }
        writeln();
        stdout.flush();
    }

    foreach (t; traces)
        report(t);
    writeln();
    foreach (t; traces)
    {
        const why = failure(t);
        const times = t.map!(r => r.timeRatio).array, instructions = t.map!(r => r.instructionRatio).array;
        writefln("RAL16 %s: %s; net instructions %.3fx (%.3f to %.3f, each <= %.2f), net time %.3fx "
            ~ "(%.3f to %.3f, median <= %.1f), failures %s vs %s, %s placements differ", t[0].trace,
            why is null ? "pass" : "FAIL (" ~ why ~ ")", instructions.median, instructions.minElement,
            instructions.maxElement, mostInstructions, times.median, times.minElement, times.maxElement, mostTime,
            t[0].dFailures, t[0].cppFailures, t.map!(r => r.placementsThatDiffer).maxElement);
    }
    const end = verdict(traces, traceNames.length);
    final switch (end)
    {
    case Verdict.holds:
        writefln("RAL16: holds on every trace");
        break;
    case Verdict.fails:
        writefln("RAL16: FAILS");
        break;
    case Verdict.diagnostic:
        writefln("RAL16: not verified (%s of %s traces, %s replays, %s processes); what was measured passes",
            names.length, traceNames.length, runs, processes);
        break;
    }
    return end;
}

// Starts each line a measuring process means for the one that started it.
enum mark = "ral16-result ";

// The load averages: what else the machine did.
string load()
{
    import std.file : readText;

    return readText("/proc/loadavg").splitter(' ').array[0 .. 3].join(" ");
}

// One trace's gross and empty figures: the medians over the processes.
void report(in Result[] processes)
{
    const r = processes[0], t = recorded(r.trace);
    writefln("\n%s: %s, %s operations, C++ placements %#018x", r.trace, t.what, t.ops.length, t.recordedPlacements);
    writefln("%-20s %8s %10s %9s %8s %8s", "an operation", "ns", "instr", "cycles", "L1d", "LLC");
    void row(string loop)(string label)
    {
        double of(string what)()
            => processes.map!(p => __traits(getMember, __traits(getMember, p, loop), what)).array.median;
        writefln("%-20s %8.2f %10.1f %9.1f %8.3f %8.3f", label, of!"ns", of!"instructions", of!"cycles",
            of!"l1dMisses", of!"llcMisses");
    }

    row!"cpp"("C++ RangeAllocator");
    row!"cppLoop"("C++, the loop alone");
    row!"d"("D TlsfHeap");
    row!"dLoop"("D, the loop alone");
    writefln("bookkeeping: %s bytes, RAL15 allows %s; %s in leaves of 4096 granules", r.bookkeeping,
        r.bookkeepingBound, r.pagedBookkeeping);
}

// The least power of two at least `x`.
ulong nextPow2(ulong x) @safe pure nothrow @nogc
{
    ulong p = 1;
    while (p < x)
        p *= 2;
    return p;
}

// The CPU this process now keeps to: `cpu`, or the one it runs on.
int pin(int cpu)
{
    import core.sys.linux.sched : CPU_SET, cpu_set_t, sched_getcpu, sched_setaffinity;
    import std.exception : errnoEnforce;

    if (cpu < 0)
        cpu = sched_getcpu();
    cpu_set_t set;
    CPU_SET(cpu, &set);
    errnoEnforce(sched_setaffinity(0, set.sizeof, &set) == 0, "cannot pin to one CPU");
    return cpu;
}

Result measure(string name, size_t runs)
{
    const t = recorded(name);
    auto scratch = Scratch(t);
    auto cppOffsets = new ulong[](t.ids);
    cppOffsets[] = ulong.max;
    Meter meter;
    meter.open();

    Result r;
    r.trace = name;
    r.runs = runs;
    r.bookkeepingBound = 16 * nextPow2(t.maxAllocations + 1UL) + 4 * nextPow2(t.capacity / t.granule);
    Reading[] d, dLoop, cpp, cppLoop;
    // In turn, so that what else the machine does falls on all four alike.
    foreach (run; 0 .. runs)
    {
        cast(void) replayCpp(t, cppOffsets, meter, empty: true);
        cppLoop ~= meter.last;
        const theirs = replayCpp(t, cppOffsets, meter);
        cpp ~= meter.last;
        {
            NoAllocator none;
            cast(void) replay(none, t, scratch, meter);
            dLoop ~= meter.last;
        }
        auto heap = over!Dense(t);
        const ours = replay(heap, t, scratch, meter);
        d ~= meter.last;

        r.cppFailures = theirs.failures;
        r.dFailures = ours.failures;
        r.bookkeeping = heap.bookkeepingBytes;
        foreach (i, o; ours.offsets)
            r.placementsThatDiffer += o != theirs.offsets[i];
    }
    enforce(Digest.of(cppOffsets) == t.recordedPlacements, name ~ ": not the C++ placements that were recorded");

    r.counted = ![d, dLoop, cpp, cppLoop].join.canFind!(x => !x.instructionsOk);
    r.d = Figures(d, t.ops.length);
    r.dLoop = Figures(dLoop, t.ops.length);
    r.cpp = Figures(cpp, t.ops.length);
    r.cppLoop = Figures(cppLoop, t.ops.length);

    auto paged = over!Paged(t);
    cast(void) replay(paged, t, scratch, meter);
    r.pagedBookkeeping = paged.bookkeepingBytes;
    return r;
}
