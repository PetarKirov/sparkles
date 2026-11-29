/**
The admission line ([ci task-DAG CIC28](../../../../docs/specs/ci/task-dag/SPEC.md)):
what the running tasks hold of the run's tokens, threads and memory against
its capacity and budgets, what the host has free, and why the next ready task
waits, in one line that fits the width it is given.

---
tokens 12/32 · threads 20/64 · RAM 14.2GiB/49.5GiB held, 31.0GiB free · disk 210.3GiB free · 8 running, 5 ready · next waits on memory: compile ui [library]
---

The live view draws it beneath its tally; a run without one writes it as a
status line now and then (`StatusOptions.admissionEvery`). Both come from the
executor's `AdmissionState` events (task-DAG TDO10). A line too wide for the
width drops, in turn, the waiting task's name, the free memory and the
counts, then shortens its words, and is cut only when nothing else fits.
*/
module task.admission_line;

import core.time : Duration, MonoTime, seconds;

import sparkles.base.buffer : Buffer;
import sparkles.base.text.grapheme : fitCells, visibleWidth;
import sparkles.base.text.writers : writeBytes, writeInteger;
import sparkles.build_primitives.task.model : AdmissionState, WaitReason;

/// What the admission line shows: the executor's last admission state, the
/// waiting task's name, and what the host has free (`unknown` when it could
/// not be read: a reading of zero shows).
struct AdmissionView
{
    /// A free amount that could not be read.
    enum ulong unknown = ulong.max;

    AdmissionState state;      ///
    const(char)[] head;        /// the first ready task that did not start, by name; empty: none
    ulong memoryFree = unknown; /// the memory available to the run
    ulong diskFree = unknown;   /// free on the store's file system
    /// What the memory budget may grow to, when it follows the memory
    /// available (CIC23); 0, or the budget itself, shows none.
    ulong memoryCap;

    /// The view of `state`, the waiting task named `head`: the budget's cap
    /// taken from the state.
    static AdmissionView of(const AdmissionState state, const(char)[] head) @safe pure nothrow @nogc
    {
        auto v = AdmissionView(state, head);
        v.memoryCap = state.memoryCap;
        return v;
    }
}

/// The free memory and disk the line shows, read at most once a `period`
/// (reading them is a few system calls; a frame comes every 100 ms).
struct HostFree
{
    /// Reads both, `AdmissionView.unknown` for one it cannot; null reads
    /// nothing, and the line leaves them out.
    void delegate(out ulong memory, out ulong disk) @safe read;
    Duration period = 1.seconds; ///
    private MonoTime last;
    private ulong memory = AdmissionView.unknown, disk = AdmissionView.unknown;
    private bool asked;

    /// Fills `v`'s free memory and disk, reading them again when `now` is a
    /// period past the last read.
    void fill(ref AdmissionView v, MonoTime now) @safe
    {
        if (read is null)
            return;
        if (!asked || now - last >= period)
        {
            asked = true;
            last = now;
            read(memory, disk);
        }
        v.memoryFree = memory;
        v.diskFree = disk;
    }
}

/// Why the head waits, as the line says it: in full, then in one word.
const(char)[] waitText(WaitReason r, bool short_) @safe pure nothrow @nogc
{
    final switch (r)
    {
        case WaitReason.none: return null;
        case WaitReason.tokens: return "tokens";
        case WaitReason.threads: return "threads";
        case WaitReason.memory: return "memory";
        case WaitReason.alone: return short_ ? "alone" : "a claim above the memory budget";
        case WaitReason.key: return short_ ? "key" : "an exclusive key";
        case WaitReason.gate: return short_ ? "gate" : "the gate (memory pressure or a full disk)";
    }
}

/**
Writes `v` as one line of at most `width` columns: the most detailed of the
line's forms that fits, cut at `width` when even the shortest does not.
*/
void writeAdmissionLine(W)(ref W w, const ref AdmissionView v, size_t width)
{
    import std.range.primitives : put;

    enum forms = 5;
    foreach (form; 0 .. forms)
    {
        Buffer!(char, 512) b;
        writeForm(b, v, form);
        if (columnsOf(b[]) <= width || form == forms - 1)
        {
            if (columnsOf(b[]) <= width)
                put(w, b[]);
            else if (width)
            {
                put(w, cut(b[], width - 1));
                put(w, "…");
            }
            return;
        }
    }
}

/// The most detailed form, as $(LREF writeAdmissionLine) writes it given
/// room enough.
@("task.admission_line.writeAdmissionLine.full")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.buffer : checkWriter;
    import sparkles.build_primitives.task.model : TaskIndex;

    enum ulong gib = 1UL << 30;
    const v = AdmissionView(AdmissionState(ready: 5, running: 8, tokensUsed: 12, capacity: 32, threadsUsed: 20,
        threadBudget: 64, memoryUsed: 14 * gib + gib / 5, memoryBudget: 49 * gib + gib / 2, head: TaskIndex(3),
        headWaits: WaitReason.memory), "compile ui [library]", 31 * gib, 210 * gib);
    checkWriter!((ref b) => writeAdmissionLine(b, v, 200))(
        "tokens 12/32 · threads 20/64 · RAM 14.2GiB/49.5GiB held, 31.0GiB free · disk 210.0GiB free"
        ~ " · 8 running, 5 ready · next waits on memory: compile ui [library]");
}

/// A narrower width drops the task's name first, then the free memory and
/// the counts, then shortens the words; the narrowest form is cut.
@("task.admission_line.writeAdmissionLine.narrows")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.buffer : checkWriter;
    import sparkles.build_primitives.task.model : TaskIndex;

    enum ulong gib = 1UL << 30;
    const v = AdmissionView(AdmissionState(ready: 5, running: 8, tokensUsed: 12, capacity: 32, threadsUsed: 20,
        threadBudget: 64, memoryUsed: 14 * gib, memoryBudget: 49 * gib, head: TaskIndex(3),
        headWaits: WaitReason.alone), "compile ui [library]", 31 * gib, 210 * gib);
    checkWriter!((ref b) => writeAdmissionLine(b, v, 160))(
        "tokens 12/32 · threads 20/64 · RAM 14.0GiB/49.0GiB held, 31.0GiB free · disk 210.0GiB free"
        ~ " · 8 running, 5 ready · waits on a claim above the memory budget");
    checkWriter!((ref b) => writeAdmissionLine(b, v, 100))(
        "tokens 12/32 · threads 20/64 · RAM 14.0GiB/49.0GiB · disk 210.0GiB free · waits on alone");
    checkWriter!((ref b) => writeAdmissionLine(b, v, 60))("12/32 tok · 20/64 thr · 14.0GiB/49.0GiB · wait: alone");
    checkWriter!((ref b) => writeAdmissionLine(b, v, 42))("12/32 tok · 14.0GiB/49.0GiB · wait: alone");
    checkWriter!((ref b) => writeAdmissionLine(b, v, 20))("12/32 tok · 14.0GiB…");
}

/// Without budgets or a waiting task the line says only what it knows.
@("task.admission_line.writeAdmissionLine.unbounded")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.buffer : checkWriter;

    const v = AdmissionView(AdmissionState(ready: 0, running: 3, tokensUsed: 3, capacity: 8));
    checkWriter!((ref b) => writeAdmissionLine(b, v, 100))("tokens 3/8 · 3 running, 0 ready");
    checkWriter!((ref b) => writeAdmissionLine(b, v, 20))("tokens 3/8");
    checkWriter!((ref b) => writeAdmissionLine(b, v, 8))("3/8 tok");
    // A reading of zero shows: a full disk is news.
    const empty = AdmissionView(AdmissionState(ready: 0, running: 3, tokensUsed: 3, capacity: 8), null, 0, 0);
    checkWriter!((ref b) => writeAdmissionLine(b, empty, 100))("tokens 3/8 · RAM 0B free · disk 0B free · 3 running, 0 ready");
}

/// A budget that follows the memory available shows its cap beside it, only
/// when the two differ.
@("task.admission_line.writeAdmissionLine.cap")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.buffer : checkWriter;

    enum ulong gib = 1UL << 30;
    auto v = AdmissionView(AdmissionState(ready: 0, running: 2, tokensUsed: 2, capacity: 8, memoryUsed: 8 * gib,
        memoryBudget: 9 * gib + 2 * gib / 5));
    v.memoryCap = 23 * gib + gib / 10;
    checkWriter!((ref b) => writeAdmissionLine(b, v, 200))(
        "tokens 2/8 · RAM 8.0GiB/9.4GiB (cap 23.1GiB) held · 2 running, 0 ready");
    // Narrower, the cap stays while the counts go, then in the short form; a
    // small charge keeps its own unit.
    checkWriter!((ref b) => writeAdmissionLine(b, v, 50))("tokens 2/8 · RAM 8.0GiB/9.4GiB (cap 23.1GiB)");
    checkWriter!((ref b) => writeAdmissionLine(b, v, 40))("2/8 tok · 8.0GiB/9.4GiB cap 23.1GiB");
    auto small = v;
    small.state.memoryUsed = 32UL << 20;
    small.memoryCap = 0;
    checkWriter!((ref b) => writeAdmissionLine(b, small, 30))("2/8 tok · 32.0MiB/9.4GiB");
    // A budget cut to nothing shows beside its cap.
    auto cut = v;
    cut.state.memoryBudget = 0;
    checkWriter!((ref b) => writeAdmissionLine(b, cut, 200))(
        "tokens 2/8 · RAM 8.0GiB/0B (cap 23.1GiB) held · 2 running, 0 ready");
    v.memoryCap = v.state.memoryBudget;
    checkWriter!((ref b) => writeAdmissionLine(b, v, 200))("tokens 2/8 · RAM 8.0GiB/9.4GiB held · 2 running, 0 ready");
}

/// A wide task name takes two cells a character, and a cut never splits one.
@("task.admission_line.writeAdmissionLine.wideName")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.buffer : checkWriter;
    import sparkles.build_primitives.task.model : TaskIndex;

    const v = AdmissionView(AdmissionState(ready: 1, running: 1, tokensUsed: 1, capacity: 1, head: TaskIndex(0),
        headWaits: WaitReason.tokens), "compile 界界界界");
    // Form 0 is 72 cells: 64 narrow characters and four wide ones; at 71 the
    // name goes.
    checkWriter!((ref b) => writeAdmissionLine(b, v, 72))(
        "tokens 1/1 · 1 running, 1 ready · next waits on tokens: compile 界界界界");
    checkWriter!((ref b) => writeAdmissionLine(b, v, 71))("tokens 1/1 · 1 running, 1 ready · waits on tokens");
    const v2 = AdmissionView(AdmissionState(capacity: 1), "x");
    checkWriter!((ref b) => writeAdmissionLine(b, v2, 4))("0/1…");
}

private:

// Form 0 is the most detailed; each later one leaves out or shortens more.
void writeForm(W)(ref W w, const ref AdmissionView v, size_t form)
{
    import std.range.primitives : put;

    const s = v.state;
    const terse = form >= 3;
    bool first = true;
    void sep()
    {
        if (!first)
            put(w, " · ");
        first = false;
    }
    void ratio(ulong used, ulong of)
    {
        writeInteger(w, used);
        put(w, '/');
        writeInteger(w, of);
    }

    sep();
    if (terse)
    {
        ratio(s.tokensUsed, s.capacity);
        put(w, " tok");
    }
    else
    {
        put(w, "tokens ");
        ratio(s.tokensUsed, s.capacity);
    }
    if (s.threadBudget && form != 4)
    {
        sep();
        if (terse)
        {
            ratio(s.threadsUsed, s.threadBudget);
            put(w, " thr");
        }
        else
        {
            put(w, "threads ");
            ratio(s.threadsUsed, s.threadBudget);
        }
    }
    // A budget the host's memory has cut to nothing still shows, beside
    // its cap.
    if (s.memoryBudget || v.memoryCap)
    {
        sep();
        if (terse)
        {
            writeBytes(w, s.memoryUsed);
            put(w, '/');
            writeBytes(w, s.memoryBudget);
            if (form == 3 && v.memoryCap && v.memoryCap != s.memoryBudget)
            {
                put(w, " cap ");
                writeBytes(w, v.memoryCap);
            }
        }
        else
        {
            put(w, "RAM ");
            writeBytes(w, s.memoryUsed);
            put(w, '/');
            writeBytes(w, s.memoryBudget);
            // A budget that follows the memory available shows what it may
            // grow to, when that differs.
            if (v.memoryCap && v.memoryCap != s.memoryBudget)
            {
                put(w, " (cap ");
                writeBytes(w, v.memoryCap);
                put(w, ')');
            }
            if (form <= 1)
            {
                put(w, " held");
                if (v.memoryFree != AdmissionView.unknown)
                {
                    put(w, ", ");
                    writeBytes(w, v.memoryFree);
                    put(w, " free");
                }
            }
        }
    }
    else if (v.memoryFree != AdmissionView.unknown && !terse)
    {
        sep();
        put(w, "RAM ");
        writeBytes(w, v.memoryFree);
        put(w, " free");
    }
    if (v.diskFree != AdmissionView.unknown && !terse)
    {
        sep();
        put(w, "disk ");
        writeBytes(w, v.diskFree);
        put(w, " free");
    }
    if (form <= 1)
    {
        sep();
        writeInteger(w, s.running);
        put(w, " running, ");
        writeInteger(w, s.ready);
        put(w, " ready");
    }
    if (s.headWaits != WaitReason.none)
    {
        sep();
        if (terse)
        {
            put(w, "wait: ");
            put(w, waitText(s.headWaits, true));
        }
        else
        {
            put(w, form == 0 && v.head.length ? "next waits on " : "waits on ");
            put(w, waitText(s.headWaits, form >= 2));
            if (form == 0 && v.head.length)
            {
                put(w, ": ");
                put(w, v.head);
            }
        }
    }
}

// The terminal cells `s` takes: a wide character two, a combining mark none.
size_t columnsOf(scope const(char)[] s) @safe pure nothrow @nogc => visibleWidth(s);

// The longest prefix of `s` in at most `width` cells, never splitting a
// grapheme cluster.
const(char)[] cut(return scope const(char)[] s, size_t width) @safe pure nothrow @nogc
    => s[0 .. fitCells(s, width).bytes];
