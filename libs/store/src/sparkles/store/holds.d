/**
An owner's holds, store memory model ST11, ST12, ST14 and ST33: where the
owner announces them (its journals, or lease files when no journal can take
a line), how it withdraws one, how it releases them all, and the counted
in-memory set its own collections read under one lock.

Works on a layout directory through a `Dir` of any backend, so the failure
paths are tested on `MemVfs` with injected faults.
*/
module sparkles.store.holds;

import std.algorithm.searching : canFind;
import std.conv : text;
import std.traits : lvalueOf;

import sparkles.base.io.errors : ErrorKind;
import sparkles.base.sync : Mutex;
import sparkles.base.vfs.types : Access, Disposition, OpenMode, StatMask;
import sparkles.store.journal : headerLine, holdLine, journalName, useLine, withdrawLine;
import sparkles.store.gated : Exempt, exempt;

@safe:

// Where one hold of a key was announced.
private struct Place
{
    string journal; // the journal holding its `H` line, or null
    string file;    // else the lease file `leases/<key>/<file>`
}

/**
One owner's holds (ST11). Move-only. Not shared between processes: a forked
child never reaches it (the store's fork guard, ST36, refuses first).
*/
struct Holds(D)
{
    private enum journalMode = OpenMode(Access.append, Disposition.createNew);
    private alias F = typeof(lvalueOf!D.openFile!journalMode("").value);

    private string owner;
    private ulong nextGeneration = 1;
    private ulong nextLeaseFile = 1;
    private F journal;          // the current journal, while `journaling`
    private bool journaling;
    private string current;     // its name
    private string[] live;      // this owner's journals in `journals/`
    private Place[][string] places;
    private Mutex lock;         // ST13: every access to `held`
    private Mutex writing;      // ST12: one thread at a time writes the journals
    private int[string] held;   // the in-memory set, counted
    // ST26: when this owner last wrote a use line for each key, by the
    // monotonic clock, under `writing`.
    private long[string] useWritten;

    @disable this(this);

    /**
    ST26: appends `U <seconds> <key>` to the current journal, beginning one
    when there is none, unless this owner wrote a use line for `key` less
    than an hour ago by the monotonic clock (`nowMono`, in nanoseconds; a
    wall clock set back changes nothing). False when it could not be
    written, which fails no use.
    */
    bool use(ref D v, string key, long seconds, long nowMono)
        => useAll(v, [key], [seconds], nowMono);

    /// ditto, for each of `keys`, in one append, `seconds[i]` the time
    /// `keys[i]` was used (codex review 18, finding 20).
    bool useAll(ref D v, scope const string[] keys, scope const long[] seconds, long nowMono)
    in (keys.length == seconds.length)
    {
        enum long hour = 3600L * 1_000_000_000L;
        auto w = writing.guard();
        // A key used more than once in the batch is dated by its latest use
        // (codex review 19, finding 20).
        long[string] latest;
        string[] order;
        foreach (i, key; keys)
        {
            if (auto t = key in useWritten)
                if (nowMono - *t < hour)
                    continue;
            if (auto at = key in latest)
            {
                if (seconds[i] > *at)
                    *at = seconds[i];
                continue;
            }
            latest[key] = seconds[i];
            order ~= key;
        }
        string lines;
        string[] written;
        foreach (key; order)
        {
            lines ~= useLine(latest[key], key);
            written ~= key;
        }
        if (!lines.length)
            return true;
        foreach (attempt; 0 .. 2)
        {
            if (!journaling && !begin(v))
                return false;
            if (append(lines))
            {
                foreach (key; written)
                    useWritten[key] = nowMono;
                return true;
            }
        }
        return false;
    }

    /// The holds of the owner named `owner` (ST2).
    this(string owner) nothrow
    {
        this.owner = owner;
    }

    /**
    ST11's announcement of each of `keys`, in the layout directory `v`: one
    append of their `H` lines to the current journal, beginning one when
    there is none; after an append that fails or writes part of a line, that
    journal is sealed (ST12) and the keys go to a new one, or to lease files
    when none can be begun. Adds each key announced to the in-memory set.
    `announced[i]` says whether `keys[i]` was; returns whether all were.
    */
    bool announce(ref D v, scope const string[] keys, out bool[] announced)
    {
        auto w = writing.guard();
        announced = new bool[keys.length];
        string lines;
        foreach (k; keys)
            lines ~= holdLine(k);
        bool inJournal;
        foreach (attempt; 0 .. 2)
        {
            if (!journaling && !begin(v))
                break;
            if (append(lines))
            {
                inJournal = true;
                break;
            }
        }
        bool all = true;
        foreach (i, k; keys)
        {
            if (inJournal)
                note(k, Place(current, null));
            else
            {
                string file;
                if (!leaseFile(v, k, file))
                {
                    all = false;
                    continue;
                }
                note(k, Place(null, file));
            }
            announced[i] = true;
        }
        return all;
    }

    /**
    ST11's withdrawal of one hold of `key`: `D <key>` appended to the journal
    holding its `H` line, which must still be the current one (a sealed
    journal is never written again, ST12), or its lease file removed; then
    the key leaves the in-memory set once. False, leaving the hold until
    release, when it cannot.
    */
    bool withdraw(ref D v, string key)
    {
        auto w = writing.guard();
        auto ps = key in places;
        if (ps is null || !(*ps).length)
            return false;
        const p = (*ps)[$ - 1];
        if (p.journal !is null)
        {
            if (!journaling || p.journal != current || !append(withdrawLine(key)))
                return false;
        }
        else
        {
            auto dir = v.walk("leases/" ~ key);
            if (dir.hasError || dir.value.exempt!(Exempt.lease).unlinkAt(p.file).hasError)
                return false;
        }
        *ps = (*ps)[0 .. $ - 1];
        lock.lock();
        scope (exit)
            lock.unlock();
        if (--held[key] <= 0)
            held.remove(key);
        return true;
    }

    /**
    ST14's release: moves this owner's journals from `journals/` to `ended/`
    (removing one that cannot move), removes its lease files and empties the
    in-memory set. The next announcement begins a new journal. The caller
    excludes acquisitions while this runs.
    */
    void release(ref D v)
    {
        auto w = writing.guard();
        if (journaling)
        {
            cast(void) journal.close();
            journaling = false;
        }
        auto journals = v.walk("journals");
        auto ended = v.walk("ended");
        if (!journals.hasError)
            foreach (j; live)
                if (ended.hasError || journals.value.exempt!(Exempt.journal).renameAt(j, ended.value, j).hasError)
                    cast(void) journals.value.exempt!(Exempt.journal).unlinkAt(j);
        live = null;
        foreach (key, ps; places)
            foreach (p; ps)
                if (p.file !is null)
                {
                    auto dir = v.walk("leases/" ~ key);
                    if (!dir.hasError)
                        cast(void) dir.value.exempt!(Exempt.lease).unlinkAt(p.file);
                }
        places = null;
        lock.lock();
        scope (exit)
            lock.unlock();
        held = null;
    }

    /// ST36: leaves the current journal's descriptor open and untouched, in
    /// a forked child that must close nothing it inherited.
    void abandon() nothrow
    {
        journal.abandon();
        journaling = false;
    }

    /// ST13: whether this owner holds `key`, read under the set's lock.
    bool holdsOwn(scope const(char)[] key)
    {
        lock.lock();
        scope (exit)
            lock.unlock();
        return (key in held) !is null;
    }

    /// The names of this owner's journals in `journals/`.
    const(string)[] journals() const => live;

    // Begins the next journal: an exclusive create and its header. A journal
    // whose header append failed announced nothing and is removed (ST12).
    private bool begin(ref D v)
    {
        auto dir = v.walk("journals");
        if (dir.hasError)
            return false;
        foreach (attempt; 0 .. 3)
        {
            const name = journalName(owner, nextGeneration++);
            auto f = dir.value.exempt!(Exempt.journal).openFile!journalMode(name);
            if (f.hasError)
            {
                if (f.error.kind == ErrorKind.exists)
                    continue;
                return false;
            }
            const header = headerLine(owner, nextGeneration - 1);
            auto w = f.value.write(cast(const(ubyte)[]) header);
            if (w.hasError || w.value != header.length)
            {
                cast(void) f.value.close();
                cast(void) dir.value.exempt!(Exempt.journal).unlinkAt(name);
                return false;
            }
            journal = move(f.value);
            journaling = true;
            current = name;
            live ~= name;
            return true;
        }
        return false;
    }

    // Appends `lines` in one write; seals the journal when it fails or
    // writes part of them.
    private bool append(string lines)
    {
        auto w = journal.write(cast(const(ubyte)[]) lines);
        if (!w.hasError && w.value == lines.length)
            return true;
        cast(void) journal.close();
        journaling = false;
        return false;
    }

    // ST11, ST33: creates the lease file `leases/<key>/<owner>-<n>`.
    private bool leaseFile(ref D v, string key, out string file)
    {
        foreach (attempt; 0 .. 4)
        {
            const name = text(owner, "-", nextLeaseFile++);
            const made = createInLeases!(Exempt.lease)(v, key, name);
            if (made == Created.made)
            {
                file = name;
                return true;
            }
            if (made == Created.failed)
                return false;
        }
        return false;
    }

    private void note(string key, Place p)
    {
        places[key] ~= p;
        lock.lock();
        scope (exit)
            lock.unlock();
        ++held.require(key, 0);
    }
}

private import core.lifetime : move;

/**
ST34: every operation of an owner's store in flight, which close waits for
before the owner ends, and refuses once closed. An operation nested in
another on its thread counts once.
*/
struct OperationCount
{
    import sparkles.base.sync : Condition;

    private Mutex m;
    private Condition changed;
    private size_t inFlight;
    private bool closed;
    private static size_t[const(void)*] depth; // this thread's nesting

    @disable this(this);

    /// Admits an operation until the value returned is destroyed; its
    /// `admitted` is false once the store is closed.
    Admitted admit() @trusted
    {
        const key = cast(const(void)*) &this;
        if (depth.get(key, 0) == 0)
        {
            auto g = m.guard();
            if (closed)
                return Admitted(null);
            ++inFlight;
        }
        ++depth.require(key, 0);
        return Admitted(&this);
    }

    /// ditto
    static struct Admitted
    {
        private OperationCount* count;

        @disable this(this);

        /// Whether the operation may run.
        bool admitted() const @safe nothrow @nogc => count !is null;

        ~this() @trusted
        {
            if (count is null)
                return;
            const key = cast(const(void)*) count;
            if (--depth[key] == 0)
            {
                depth.remove(key);
                auto g = count.m.guard();
                --count.inFlight;
                count.changed.notifyAll();
            }
            count = null;
        }
    }

    /// Closes: no operation is admitted from now on, and this waits for
    /// those in flight to end (but the calling thread's own, if it is in one).
    void closeAndDrain() @trusted
    {
        const mine = (cast(const(void)*) &this in depth) !is null ? 1 : 0;
        auto g = m.guard();
        closed = true;
        while (inFlight > mine)
            changed.wait(g);
    }

    /// Whether the calling thread is inside an admitted operation.
    bool insideHere() @trusted
    {
        return (cast(const(void)*) &this in depth) !is null;
    }

    /// Whether `closeAndDrain` ran.
    bool isClosed() @trusted
    {
        auto g = m.guard();
        return closed;
    }
}

/// What `createInLeases` did.
enum Created : ubyte
{
    made,   /// the entry is in the directory `leases/<key>` names
    exists, /// an entry of that name is there already
    failed, /// it could not be made
}

/**
ST33: creates the empty entry `leases/<key>/<name>` exclusively in the
layout directory `v`, through a handle to `leases/<key>/` walked just
before, then checks that `leases/<key>` still names that directory: once
the entry is in it, the directory cannot be removed (it is not empty), so
the entry is reachable. A directory removed during the walk or the create
is made again, and the entry created again.
*/
Created createInLeases(Exempt k, D)(ref D v, scope const(char)[] key, scope const(char)[] name)
{
    enum fileMode = OpenMode(Access.write, Disposition.createNew);
    foreach (attempt; 0 .. 4)
    {
        // The fixed `leases/` opened, never made: only the key's own
        // directory is the kind's to make (codex review 21).
        auto top = v.walk("leases");
        if (top.hasError)
            return Created.failed;
        auto dir = top.value.exempt!k.walkAll(key);
        if (dir.hasError)
        {
            if (dir.error.kind == ErrorKind.notFound)
                continue; // removed while it was walked
            return Created.failed;
        }
        auto f = dir.value.exempt!k.openFile!fileMode(name);
        if (f.hasError)
        {
            if (f.error.kind == ErrorKind.notFound)
                continue; // the directory was removed meanwhile
            return f.error.kind == ErrorKind.exists ? Created.exists : Created.failed;
        }
        cast(void) f.value.close();
        auto leases = v.walk("leases");
        if (leases.hasError)
        {
            cast(void) dir.value.exempt!k.unlinkAt(name); // unconfirmed: not left behind
            return Created.failed;
        }
        // Both stats must have supplied an identity (codex review 17, on
        // review 16, finding 5).
        auto named = leases.value.statAt(key, StatMask.identity);
        auto mine = dir.value.stat(StatMask.identity);
        if (!named.hasError && !mine.hasError && named.value.hasIdentity && mine.value.hasIdentity
            && named.value.device == mine.value.device && named.value.inode == mine.value.inode)
            return Created.made;
        cast(void) dir.value.exempt!k.unlinkAt(name);
    }
    return Created.failed;
}

/**
ST14's exclusion between an owner's acquisitions and its release: a release
waits for every acquisition in flight to end, and no acquisition starts
until the release has ended. An acquisition nested in another on its thread
(a lookup that holds its key through `lease`) counts once and never waits,
so a thread inside an acquisition is never stopped by a release it would
have to finish first. Waiting holds no lock an acquisition needs.
*/
struct AcquisitionGate
{
    import sparkles.base.sync : Condition;

    private Mutex m;
    private Condition changed;
    private size_t inFlight;
    private bool releasing;
    // This thread's nesting per gate (module variables are thread-local).
    // A thread stands for one operation: the store's operations never
    // yield to another fiber of their thread (DB4), so none inherits them.
    private static size_t[const(void)*] depth;
    // The gates this thread is releasing.
    private static bool[const(void)*] releasingHere;

    @disable this(this);

    /// Enters an acquisition, until the value returned is destroyed.
    Entered enter() @trusted
    {
        const key = cast(const(void)*) &this;
        if (key in releasingHere)
            return Entered(null); // this thread runs the release: no wait
        if (depth.require(key, 0)++ == 0)
        {
            auto g = m.guard();
            while (releasing)
                changed.wait(g);
            ++inFlight;
        }
        return Entered(&this);
    }

    /// ditto
    static struct Entered
    {
        private AcquisitionGate* gate;

        @disable this(this);

        ~this() @trusted
        {
            if (gate is null)
                return;
            const key = cast(const(void)*) gate;
            if (--depth[key] == 0)
            {
                depth.remove(key);
                auto g = gate.m.guard();
                --gate.inFlight;
                gate.changed.notifyAll();
            }
            gate = null;
        }
    }

    /**
    Begins a release: waits for any other release, then for every
    acquisition in flight to end. False, beginning nothing, when the calling
    thread is itself inside an acquisition: the release would either wait
    for that acquisition forever or move its announcement before its
    hand-off (review 17, finding 7).
    */
    bool beginRelease() @trusted
    {
        // Inside an acquisition, or inside a release this thread runs
        // already, which would wait for itself (codex review 17, finding 7).
        if ((cast(const(void)*) &this in depth) !is null
            || (cast(const(void)*) &this in releasingHere) !is null)
            return false;
        auto g = m.guard();
        while (releasing)
            changed.wait(g);
        releasing = true;
        while (inFlight > 0)
            changed.wait(g);
        releasingHere[cast(const(void)*) &this] = true;
        return true;
    }

    /// Ends a release: acquisitions may start again.
    void endRelease() @trusted
    {
        releasingHere.remove(cast(const(void)*) &this);
        auto g = m.guard();
        releasing = false;
        changed.notifyAll();
    }
}

version (unittest)
{
    import sparkles.base.io.errors : OpKind;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : Fault, MemNode, MemVfs;
    import sparkles.base.vfs.types : Rights;

    private alias MemDir = typeof(openRoot!(Rights.all)(lvalueOf!(MemVfs*), "", ambientAuthority()).value);

    private MemVfs* testVfs() @safe => new MemVfs(new MemNode[256], new ubyte[1 << 16]);

    private enum owner = "0123456789abcdef0123456789abcdef";

    private auto layout(MemVfs* v) @safe
    {
        v.mkdirs("v7/journals");
        v.mkdirs("v7/ended");
        v.mkdirs("v7/leases");
        return openRoot!(Rights.all)(v, "v7", ambientAuthority());
    }

    private string contents(MemVfs* v, string path) @safe => cast(string) v.contents(path).idup;
}

/// ST11, ST12: keys announced together are one append to the owner's
/// journal, after its header; the in-memory set has them.
@("store.holds.ST11.announce")
@safe unittest
{
    auto v = testVfs();
    auto r = layout(v);
    auto h = Holds!MemDir(owner);
    bool[] ok;
    assert(h.announce(r.value, ["a", "b"], ok) && ok == [true, true]);
    assert(contents(v, "v7/journals/" ~ owner ~ "-1") == headerLine(owner, 1) ~ "H a\nH b\n");
    assert(h.holdsOwn("a") && h.holdsOwn("b") && !h.holdsOwn("c"));
    assert(h.announce(r.value, ["a"], ok));
    assert(contents(v, "v7/journals/" ~ owner ~ "-1") == headerLine(owner, 1) ~ "H a\nH b\nH a\n");
}

/// ST12: an append that fails, or writes part of its line, seals the
/// journal, which stays with its complete lines; the key goes to a new one.
@("store.holds.ST12.sealAfterAFailedAppend")
@safe unittest
{
    auto v = testVfs();
    auto r = layout(v);
    auto h = Holds!MemDir(owner);
    bool[] ok;
    assert(h.announce(r.value, ["a"], ok));
    // Part of the line: the journal holds "H a\nH" and is never written again.
    auto torn = Fault(OpKind.write, owner ~ "-1");
    torn.shortTo = 1;
    assert(v.injectFault(torn));
    assert(h.announce(r.value, ["b"], ok) && ok == [true]);
    v.clearFaults();
    assert(contents(v, "v7/journals/" ~ owner ~ "-1") == headerLine(owner, 1) ~ "H a\nH");
    assert(contents(v, "v7/journals/" ~ owner ~ "-2") == headerLine(owner, 2) ~ "H b\n");
    // A failed append: the same.
    assert(v.injectFault(Fault(OpKind.write, owner ~ "-2")));
    assert(h.announce(r.value, ["c"], ok));
    v.clearFaults();
    assert(contents(v, "v7/journals/" ~ owner ~ "-2") == headerLine(owner, 2) ~ "H b\n");
    assert(contents(v, "v7/journals/" ~ owner ~ "-3") == headerLine(owner, 3) ~ "H c\n");
    assert(h.journals == [owner ~ "-1", owner ~ "-2", owner ~ "-3"]);
}

/// ST11, ST12: when no journal can be begun, holds go to lease files; a
/// journal whose header failed is removed, having announced nothing.
@("store.holds.ST11.leaseFilesWithoutAJournal")
@safe unittest
{
    auto v = testVfs();
    auto r = layout(v);
    auto h = Holds!MemDir(owner);
    // Every journal's header fails.
    assert(v.injectFault(Fault(OpKind.write, null, 0, uint.max)));
    bool[] ok;
    assert(h.announce(r.value, ["a", "b"], ok) && ok == [true, true]);
    v.clearFaults();
    assert(!v.exists("v7/journals/" ~ owner ~ "-1"));
    assert(v.exists("v7/leases/a/" ~ owner ~ "-1") && v.exists("v7/leases/b/" ~ owner ~ "-2"));
    assert(h.holdsOwn("a") && h.holdsOwn("b"));
}

/// ST11: a withdrawal appends `D` to the journal with the `H` line, or
/// removes the lease file, and the set counts each hold: one withdrawn
/// leaves the other. A hold in a sealed journal cannot be withdrawn and
/// stays until release.
@("store.holds.ST11.withdraw")
@safe unittest
{
    auto v = testVfs();
    auto r = layout(v);
    auto h = Holds!MemDir(owner);
    bool[] ok;
    assert(h.announce(r.value, ["a"], ok) && h.announce(r.value, ["a"], ok));
    assert(h.withdraw(r.value, "a") && h.holdsOwn("a"));
    assert(contents(v, "v7/journals/" ~ owner ~ "-1") == headerLine(owner, 1) ~ "H a\nH a\nD a\n");
    assert(h.withdraw(r.value, "a") && !h.holdsOwn("a"));
    assert(!h.withdraw(r.value, "a"), "nothing left to withdraw");

    // Sealed: the withdrawal's own append fails, and the hold stays.
    assert(h.announce(r.value, ["b"], ok));
    assert(v.injectFault(Fault(OpKind.write, owner ~ "-1")));
    assert(!h.withdraw(r.value, "b") && h.holdsOwn("b"));
    v.clearFaults();
    assert(!h.withdraw(r.value, "b"), "a sealed journal is never written again");

    // A lease file is removed.
    auto h2 = Holds!MemDir("fedcba9876543210fedcba9876543210");
    assert(v.injectFault(Fault(OpKind.write, null, 0, uint.max)));
    assert(h2.announce(r.value, ["c"], ok));
    v.clearFaults();
    assert(v.exists("v7/leases/c/fedcba9876543210fedcba9876543210-1"));
    assert(h2.withdraw(r.value, "c") && !h2.holdsOwn("c"));
    assert(!v.exists("v7/leases/c/fedcba9876543210fedcba9876543210-1"));
}

/// ST14: release moves the journals to `ended/`, removes the lease files and
/// empties the set; the next hold begins a new journal.
@("store.holds.ST14.release")
@safe unittest
{
    auto v = testVfs();
    auto r = layout(v);
    auto h = Holds!MemDir(owner);
    bool[] ok;
    assert(h.announce(r.value, ["a"], ok));
    assert(v.injectFault(Fault(OpKind.write, null, 0, uint.max)));
    assert(h.announce(r.value, ["b"], ok));
    v.clearFaults();
    assert(v.exists("v7/leases/b/" ~ owner ~ "-1"));
    h.release(r.value);
    assert(!v.exists("v7/journals/" ~ owner ~ "-1") && v.exists("v7/ended/" ~ owner ~ "-1"));
    assert(!v.exists("v7/leases/b/" ~ owner ~ "-1"));
    assert(!h.holdsOwn("a") && !h.holdsOwn("b") && !h.journals.length);
    assert(h.announce(r.value, ["c"], ok));
    assert(contents(v, "v7/journals/" ~ owner ~ "-3") == headerLine(owner, 3) ~ "H c\n");
}

/// ST33: a `leases/<key>/` removed between the walk and the create is made
/// again and the lease file created in it, never in a directory no listing
/// reaches.
@("store.holds.ST33.removedDirectoryRetried")
@safe unittest
{
    auto v = testVfs();
    auto r = layout(v);
    auto h = Holds!MemDir(owner);
    assert(v.injectFault(Fault(OpKind.write, null, 0, uint.max)));
    v.resetCounts();
    bool fired;
    v.hook = (size_t index, ref MemVfs fs) @safe nothrow @nogc {
        // Before the first lease file's create: another process removes the
        // empty directory the walk just made.
        if (!fired && fs.exists("v7/leases/k") && !fs.exists("v7/leases/k/" ~ owner ~ "-1"))
        {
            fired = true;
            fs.remove("v7/leases/k");
        }
    };
    bool[] ok;
    assert(h.announce(r.value, ["k"], ok) && ok == [true]);
    v.hook = null;
    v.clearFaults();
    assert(fired);
    assert(v.exists("v7/leases/k/" ~ owner ~ "-1") || v.exists("v7/leases/k/" ~ owner ~ "-2"),
        "the lease file is in the live directory");
}

/// ST14: a release waits for every acquisition in flight to end, and no
/// acquisition starts while a release runs; an acquisition nested in
/// another on its thread does not wait for itself.
@("store.holds.ST14.releaseExcludesAcquisitions")
@system unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs;

    AcquisitionGate gate;
    shared bool released;
    {
        auto outer = gate.enter();
        auto inner = gate.enter(); // nested: no wait
        auto t = new Thread({
            gate.beginRelease();
            atomicStore(released, true);
            gate.endRelease();
        });
        t.start();
        Thread.sleep(100.msecs);
        assert(!atomicLoad(released), "a release ran over an acquisition in flight");
        destroy(inner);
        Thread.sleep(50.msecs);
        assert(!atomicLoad(released), "a release ran over the outer acquisition");
        destroy(outer);
        t.join();
        assert(atomicLoad(released));
    }

    // While a release runs, a new acquisition waits for it.
    shared bool entered;
    gate.beginRelease();
    auto t = new Thread({
        auto a = gate.enter();
        atomicStore(entered, true);
    });
    t.start();
    Thread.sleep(100.msecs);
    assert(!atomicLoad(entered), "an acquisition started during a release");
    gate.endRelease();
    t.join();
    assert(atomicLoad(entered));
}

/// ST14: the thread that runs a release may acquire inside it (a removal's
/// own lookup of the key it is collecting): it does not wait for itself.
@("store.holds.ST14.releaserMayAcquire")
@system unittest
{
    AcquisitionGate gate;
    gate.beginRelease();
    {
        auto a = gate.enter();
        auto b = gate.enter();
    }
    gate.endRelease();
    auto c = gate.enter(); // and the gate is open again
}

/// ST14 (review 17, finding 7): a release asked for from inside an
/// acquisition on its own thread (a callback the store made) is refused,
/// not let through: it would move the acquisition's own announcement
/// before its hand-off.
@("store.holds.ST14.releaseInsideAnAcquisitionRefused")
@system unittest
{
    AcquisitionGate gate;
    {
        auto a = gate.enter();
        assert(!gate.beginRelease());
    }
    assert(gate.beginRelease());
    gate.endRelease();
}

/// ST14 (codex review 17, finding 7): a release asked for by the thread
/// already running one is refused, where it used to wait for itself.
@("store.holds.ST14.releaseInsideARelease")
@system unittest
{
    AcquisitionGate gate;
    assert(gate.beginRelease());
    assert(!gate.beginRelease(), "a nested release went through");
    gate.endRelease();
    assert(gate.beginRelease());
    gate.endRelease();
}

/// ST26: a use line per key at most once an hour by the monotonic clock,
/// whatever the wall clock says; a second key is written at once.
@("store.holds.ST26.useLinesThrottled")
@safe unittest
{
    auto v = testVfs();
    auto r = layout(v);
    auto h = Holds!MemDir(owner);
    enum long hour = 3600L * 1_000_000_000L;
    assert(h.use(r.value, "a", 100, 0));
    assert(h.use(r.value, "a", 200, hour - 1)); // throttled: nothing written
    assert(h.use(r.value, "b", 50, hour - 1));  // another key: written
    assert(h.use(r.value, "a", 90, hour));      // an hour on, though the wall clock went back
    assert(contents(v, "v7/journals/" ~ owner ~ "-1")
        == headerLine(owner, 1) ~ "U 100 a\nU 50 b\nU 90 a\n");
}
