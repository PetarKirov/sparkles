/**
Store memory model ST31, by construction: the only handles the store holds
on its own layout are `GatedDir`s and `GatedFile`s, and the raw handle each
wraps is private to this module. Every change one makes to the file system
passes one admission, immediately before its primitive:

- by default, the change is durable: it runs under the gate's lock and only
    while the owner has not stopped (`Gate.stop`), so a stop that has returned
    admits no later change from any thread;
- otherwise it names its `Exempt` kind, one of ST31's table of exempt kinds,
    each narrowed here to what its kind allows.

No primitive starts while the calling thread is inside another (a backend's
hook that reenters the store): it is refused before any I/O, so a stop can
never be raised from inside a primitive that then goes on. A tree is removed
one entry at a time, each entry admitted on its own, so a stop takes effect
between two entries.

Code elsewhere in the store never holds a raw handle on the layout, so no
call can skip the admission; the test `store.gated.noRawHandle` checks that
nothing reaches around the type.
*/
module sparkles.store.gated;

import core.atomic : atomicLoad, atomicStore;
import core.lifetime : move;
import std.algorithm.searching : startsWith;

import sparkles.base.io.errors : ErrorKind, IoErrorStage, IoResult, ioErr, ioOk, OpKind;
import sparkles.base.sync : Mutex;
import sparkles.base.vfs.types : Access, Disposition, EntryKind, OpenMode, StatMask;

/// The kinds of change ST31's table exempts from the stop (its table of
/// exempt kinds names them and why), as narrowed here.
enum Exempt : ubyte
{
    none,     /// durable: admitted only before the stop, under the gate's lock
    open,     /// the opener's, before the store is returned to its caller
    close,    /// the owner's own file, removed at close (ST34)
    private_, /// the owner's own staging entries and probe files
    caller,   /// the caller's tree: its outputs moved in and given back (ST9)
    signal,   /// `eviction-due` and an evictor's claim (ST10)
    mark,     /// the owner's marks (ST17)
    lease,    /// the owner's lease files (ST4)
    journal,  /// journals; after the stop, only the owner's own (`<owner>-…`)
    reclaim,  /// garbage collection of a dead owner's leftovers (ST6)
    flush,    /// an open for writing that only flushes
    fixed,    /// a fixed directory of the layout; after the stop, never made
    layout,   /// layout retirement (ST28, ST29), made by no owner, on the caller's raw top
}

/// What `Gate.stop` did.
enum Stop : ubyte
{
    done,     /// stopped: no durable change in progress or to come
    deferred, /// stopped from inside a durable primitive, which completes
}

/**
One opened store's gate: its stop, the lock its durable changes take, and
the owner whose journals stay its own. A class, so every handle of the store
shares it.
*/
final class Gate
{
    private Mutex lock;
    private shared bool stopped_;
    private shared bool opened_;
    package string owner_; // set by the opener once registered

    ///
    this(string owner) @safe pure nothrow
    {
        owner_ = owner;
    }

    /// Whether the owner stopped making durable changes (ST31).
    bool stopped() const @safe nothrow @nogc => atomicLoad(stopped_);

    /**
    Stops the owner's durable changes. `done`: once this returns, no durable
    change is admitted on any thread, and none is in progress. `deferred`:
    called from inside a durable primitive of this gate (a backend's
    callback), that primitive is admitted already and completes; no durable
    change is admitted after it. The store itself never stops from inside a
    primitive: none reenters it (codex review 21, blocker).
    */
    Stop stop() @safe nothrow @nogc
    {
        if (holding(this))
        {
            atomicStore(stopped_, true); // the change in progress completes
            return Stop.deferred;
        }
        auto g = lock.guard();
        atomicStore(stopped_, true);
        return Stop.done;
    }

    /// Ends the opener's exemption: the store is about to be returned.
    void opened() @safe nothrow @nogc
    {
        atomicStore(opened_, true);
    }

    /// The owner's name, which its journals begin with.
    string owner() const @safe pure nothrow @nogc => owner_;
}

// The gates whose primitives this thread runs, innermost last, and whether
// it holds each one's lock: a primitive of one store may run inside a
// backend call of another's (a test's hook acting out a second process),
// but never inside its own.
private static Gate[16] insideOf;
private static bool[16] heldAt;
private static size_t depth;

private bool inside(scope Gate g) @trusted nothrow @nogc
{
    foreach (i; 0 .. depth)
        if (insideOf[i] is g)
            return true;
    return false;
}

private bool holding(scope Gate g) @trusted nothrow @nogc
{
    foreach (i; 0 .. depth)
        if (insideOf[i] is g && heldAt[i])
            return true;
    return false;
}

/// Whether the calling thread is inside a primitive of the store whose gate
/// is `g`: an operation of that store started there (from a backend's hook)
/// is refused before any I/O. Another store's is not: its gate is its own.
bool insidePrimitive(scope Gate g) @safe nothrow @nogc => g !is null && inside(g);

private IoResult!T refusal(T)(OpKind op, string why) @safe
    => ioErr!T(ErrorKind.other, op, 0, IoErrorStage.submit, why);

// The one admission every change passes: null when admitted, and the
// caller then calls `leave` once its primitive returns; otherwise why not.
private string enter(scope Gate g, Exempt k, scope const(char)[] name) @trusted nothrow @nogc
{
    if (g is null)
        return null; // a read-only store's handle: nothing to admit
    if (inside(g))
        return "a store change from inside another of its primitives (ST31)";
    if (depth == insideOf.length)
        return "store primitives nested too deep (ST31)";
    // A kind whose permission depends on the stop is admitted as a durable
    // change: its check and its primitive under the gate's lock, so a stop
    // that has returned admits neither (codex review 21, blocker): `fixed`
    // (a fixed directory made), and `journal` on another owner's journal.
    const durable = k == Exempt.none || k == Exempt.fixed
        || (k == Exempt.journal && !name.startsWith(g.owner_));
    if (durable)
    {
        g.lock.lock();
        if (g.stopped)
        {
            g.lock.unlock();
            return "this store makes no durable change any more (ST31)";
        }
    }
    else if (k == Exempt.open && atomicLoad(g.opened_))
        return "an opener's change once the store is open (ST31)";
    // The kinds bound to particular names (codex review 21): `signal`,
    // `eviction-due` and its claims; `close`, the owner's own file.
    else if (k == Exempt.signal && !name.startsWith("eviction-due"))
        return "a signal's change to a name that is no signal (ST31)";
    else if (k == Exempt.close && name != g.owner_)
        return "a close's change to a file other than its owner's (ST31)";
    insideOf[depth] = cast(Gate) g;
    heldAt[depth] = durable;
    ++depth;
    return null;
}

// Ends what `enter` admitted.
private void leave(scope Gate g, Exempt k) @trusted nothrow @nogc
{
    if (g is null)
        return;
    --depth;
    insideOf[depth] = null;
    if (heldAt[depth])
        g.lock.unlock();
}

// The body of a gated method: `call`, admitted as `k` on `name`.
private enum string admitted(string ret, string op, string name, string call) = `
    if (auto why_ = enter(gate, k, ` ~ name ~ `))
        return refusal!(` ~ ret ~ `)(OpKind.` ~ op ~ `, why_);
    scope (exit)
        leave(gate, k);
    return ` ~ call ~ `;`;

/// Whether `T` is one of this module's gated handles.
enum isGated(T) = is(T == GatedDir!D, D) || is(T == GatedFile!F, F);

/**
A directory of the store's layout, the raw handle private to this module.
Reads pass straight through; each change is admitted (module comment), as a
durable change unless `exempt` names its kind.
*/
struct GatedDir(D)
{
    private D raw;
    private Gate gate;

    @disable this(this);

    package this(D raw, Gate gate)
    {
        this.raw = move(raw);
        this.gate = gate;
    }

    /// The rights of the handle wrapped.
    enum rights = D.rights;

    // ---- reads: straight through ----

    ///
    bool alive() const scope => raw.alive;
    ///
    auto close() => raw.close();
    ///
    void abandon() scope
    {
        raw.abandon();
    }
    ///
    auto list()() scope => raw.list();
    ///
    auto statAt()(scope const(char)[] name, StatMask mask = StatMask.basic) scope => raw.statAt(name, mask);
    ///
    auto stat()(StatMask mask = StatMask.basic) scope => raw.stat(mask);
    ///
    auto readFile(W)(scope const(char)[] name, ref W sink, size_t maximum = size_t.max) scope
        => raw.readFile(name, sink, maximum);
    ///
    auto readlinkAt()(scope const(char)[] name) scope => raw.readlinkAt(name);
    static if (__traits(hasMember, D, "fsInfo"))
        /// ditto
        auto fsInfo()() scope => raw.fsInfo();
    /// A directory's flush changes nothing a stop forbids.
    auto sync()() scope => raw.sync();

    /// Opens the directory `path` beneath this one, gated as this one is,
    /// one component at a time and never through a link: nothing the store
    /// keeps is a link, so a link where one of its directories should be is
    /// no such directory (codex review 30, finding 4; agy review 30, finding
    /// 2). However it is spelled: `.` components, repeated and trailing
    /// slashes are skipped, and an absolute path or one naming `..` is
    /// refused, never walked under the root's policy (codex review 31,
    /// finding 7). The empty path is this directory.
    IoResult!(GatedDir!D) walk()(scope const(char)[] path) scope
    {
        if (path.length && path[0] == '/')
            return refusal!(GatedDir!D)(OpKind.openAt, "an absolute path is no layout path");
        // The first component that names something, and the rest.
        size_t at;
        while (true)
        {
            while (at < path.length && path[at] == '/')
                ++at;
            if (at < path.length && path[at] == '.'
                    && (at + 1 == path.length || path[at + 1] == '/'))
            {
                ++at;
                continue;
            }
            break;
        }
        if (at == path.length)
        {
            auto r = raw.walk("");
            if (r.hasError)
                return ioErr!(GatedDir!D)(r.error);
            return ioOk(GatedDir!D(move(r.value), gate));
        }
        size_t end = at;
        while (end < path.length && path[end] != '/')
            ++end;
        if (path[at .. end] == "..")
            return refusal!(GatedDir!D)(OpKind.openAt, "a layout path names no `..`");
        auto first = openDir(path[at .. end]);
        if (first.hasError || end == path.length)
            return move(first);
        // The rest, its separators consumed: a repeated slash is no
        // absolute path (codex review 32, finding 11; agy review 32, finding 9).
        auto rest = path[end .. $];
        while (rest.length && rest[0] == '/')
            rest = rest[1 .. $];
        return first.value.walk(rest);
    }

    /// ditto, one entry.
    IoResult!(GatedDir!D) openDir()(scope const(char)[] name) scope
    {
        auto r = raw.openDir(name);
        if (r.hasError)
            return ioErr!(GatedDir!D)(r.error);
        return ioOk(GatedDir!D(move(r.value), gate));
    }

    // ---- changes, admitted ----

    /// `path`, made where missing: a durable change unless exempt.
    IoResult!(GatedDir!D) walkAll(Exempt k = Exempt.none)(scope const(char)[] path) scope
    {
        // A fixed directory after the stop: opened, never made.
        static if (k == Exempt.fixed)
            if (gate !is null && gate.stopped)
                return walk(path);
        static if (__traits(compiles, raw.mkdirAt(path)))
        {
            import sparkles.base.io.errors : ErrorKind;

            // Each missing component is its own admitted change, so a stop
            // between two leaves the rest unmade (codex review 22).
            static IoResult!(GatedDir!D) step(ref GatedDir!D from, scope const(char)[] part)
            {
                {
                    auto there = from.walk(part);
                    if (!there.hasError || there.error.kind != ErrorKind.notFound)
                        return move(there);
                }
                auto made = from.mkdirAt!k(part);
                if (made.hasError && made.error.kind != ErrorKind.exists)
                    return ioErr!(GatedDir!D)(made.error);
                return from.walk(part);
            }
            static IoResult!(GatedDir!D) from(ref GatedDir!D dir, scope const(char)[] rest)
            {
                while (rest.length && rest[0] == '/')
                    rest = rest[1 .. $];
                size_t end;
                while (end < rest.length && rest[end] != '/')
                    ++end;
                auto next = step(dir, rest[0 .. end]);
                auto tail = rest[end .. $];
                while (tail.length && tail[0] == '/')
                    tail = tail[1 .. $];
                if (next.hasError || !tail.length)
                    return move(next);
                return from(next.value, tail);
            }
            // The whole path checked first, as the resolver checks it: an
            // absolute one, or one naming `.` or `..`, makes nothing (codex
            // review 23).
            if (path.length && path[0] == '/')
                return refusal!(GatedDir!D)(OpKind.mkdirAt, "an absolute path is no layout path");
            {
                size_t at;
                while (at < path.length)
                {
                    size_t end = at;
                    while (end < path.length && path[end] != '/')
                        ++end;
                    const part = path[at .. end];
                    if (part == "." || part == "..")
                        return refusal!(GatedDir!D)(OpKind.mkdirAt, "a layout path names no `.` or `..`");
                    at = end + 1;
                }
            }
            return path.length ? from(this, path) : walk(path);
        }
        else
            return walk(path);
    }

    /// Opens the file `name`: reading is straight through; writing or
    /// creating is admitted.
    auto openFile(OpenMode mode, Exempt k = Exempt.none, S...)(scope const(char)[] name, S sharing) scope
    {
        alias F = typeof(raw.openFile!mode(name, sharing).value);
        enum readsOnly = mode.access == Access.read && mode.disposition == Disposition.existing;
        // `flush` opens an existing file to flush it, and nothing more: it
        // neither makes nor empties one (codex review 22).
        static assert(k != Exempt.flush || mode.disposition == Disposition.existing,
            "flush only opens an existing file to flush it (ST31)");
        static if (!readsOnly)
            if (auto why_ = enter(gate, k, name))
                return refusal!(GatedFile!F)(OpKind.openAt, why_);
        auto r = (() {
            static if (!readsOnly)
                scope (exit) leave(gate, k);
            return raw.openFile!mode(name, sharing);
        })();
        if (r.hasError)
            return ioErr!(GatedFile!F)(r.error);
        return ioOk(GatedFile!F(move(r.value), gate, k, name.idup));
    }

    ///
    IoResult!void mkdirAt(Exempt k = Exempt.none)(scope const(char)[] name) scope
    {
        static assert(k != Exempt.flush, "flush only opens an existing file to flush it (ST31)");
        mixin(admitted!("void", "mkdirAt", "name", "raw.mkdirAt(name)"));
    }
    ///
    IoResult!void unlinkAt(Exempt k = Exempt.none)(scope const(char)[] name) scope
    {
        static assert(k != Exempt.flush, "flush only opens an existing file to flush it (ST31)");
        mixin(admitted!("void", "unlinkAt", "name", "raw.unlinkAt(name)"));
    }
    ///
    IoResult!void rmdirAt(Exempt k = Exempt.none)(scope const(char)[] name) scope
    {
        static assert(k != Exempt.flush, "flush only opens an existing file to flush it (ST31)");
        mixin(admitted!("void", "rmdirAt", "name", "raw.rmdirAt(name)"));
    }
    ///
    IoResult!void symlinkAt(Exempt k = Exempt.none)(scope const(char)[] name, scope const(char)[] target) scope
    {
        static assert(k != Exempt.flush, "flush only opens an existing file to flush it (ST31)");
        mixin(admitted!("void", "symlinkAt", "name", "raw.symlinkAt(name, target)"));
    }
    ///
    IoResult!void setPermissions(Exempt k = Exempt.none)(uint bits) scope
    {
        static assert(k != Exempt.flush, "flush only opens an existing file to flush it (ST31)");
        mixin(admitted!("void", "statAt", "null", "raw.setPermissions(bits)"));
    }

    /// Renames `name` to `dstName` in `dst`: another gated directory of the
    /// store, or the caller's own (`Exempt.caller`, ST9).
    IoResult!void renameAt(Exempt k = Exempt.none, T)(scope const(char)[] name, ref T dst,
        scope const(char)[] dstName) scope
    {
        static assert(k != Exempt.flush, "flush only opens an existing file to flush it (ST31)");
        static if (isGated!T)
        {
            if (dst.gate !is gate) // both ends one store's (codex review 23)
                return refusal!void(OpKind.renameAt, "a rename stays within one store's gate (ST31)");
            if (const why = signalEnds!k(dst, dstName))
                return refusal!void(OpKind.renameAt, why);
            mixin(admitted!("void", "renameAt", "name", "raw.renameAt(name, dst.raw, dstName)"));
        }
        else
        {
            static assert(k == Exempt.caller, "a rename into a raw directory is the caller's (Exempt.caller)");
            mixin(admitted!("void", "renameAt", "name", "raw.renameAt(name, dst, dstName)"));
        }
    }

    /// ditto, never replacing `dstName`.
    IoResult!void renameNoReplaceAt(Exempt k = Exempt.none, T)(scope const(char)[] name, ref T dst,
        scope const(char)[] dstName) scope
    {
        static assert(k != Exempt.flush, "flush only opens an existing file to flush it (ST31)");
        static assert(isGated!T, "a no-replace rename stays in the store");
        if (dst.gate !is gate)
            return refusal!void(OpKind.renameAt, "a rename stays within one store's gate (ST31)");
        if (const why = signalEnds!k(dst, dstName))
            return refusal!void(OpKind.renameAt, why);
        mixin(admitted!("void", "renameAt", "name", "raw.renameNoReplaceAt(name, dst.raw, dstName)"));
    }

    // ST31: a signal's rename binds both its ends, as its admission binds
    // its source's name: the destination is a signal's name too, in the
    // same directory, so no signal rename installs anything elsewhere,
    // `results/` included (codex review 24). Null when allowed, else why.
    private string signalEnds(Exempt k, T)(ref T dst, scope const(char)[] dstName) scope
    {
        static if (k != Exempt.signal)
            return null;
        else
        {
            if (!dstName.startsWith("eviction-due"))
                return "a signal's rename to a name that is no signal (ST31)";
            auto here = raw.stat(StatMask.identity);
            auto there = dst.raw.stat(StatMask.identity);
            if (here.hasError || there.hasError || !here.value.hasIdentity || !there.value.hasIdentity
                || here.value.device != there.value.device || here.value.inode != there.value.inode)
                return "a signal's rename stays in its own directory (ST31)";
            return null;
        }
    }

    /// Writes `name` atomically: its file flushed, so only an exempt kind
    /// may (the gate's lock never spans a flush, ST31): a durable record is
    /// staged and renamed instead.
    auto writeFileAtomic(Exempt k)(scope const(char)[] name, scope const(char)[] text) scope
    {
        static assert(k != Exempt.none, "a durable file is staged, then renamed through the gate (ST31)");
        // Several changes under one admission: only for a kind the stop does
        // not govern, so no part of it lands after a stop (codex review 22).
        static assert(k == Exempt.open || k == Exempt.private_ || k == Exempt.caller,
            "writeFileAtomic is one admission around several changes: only for a kind the stop does not govern (ST31)");
        alias R = typeof(raw.writeFileAtomic(name, text).value);
        mixin(admitted!("R", "openAt", "name", "raw.writeFileAtomic(name, text)"));
    }

    /// ditto, bytes.
    auto writeFileAtomic(Exempt k)(scope const(char)[] name, scope const(ubyte)[] bytes) scope
        => writeFileAtomic!k(name, cast(const(char)[]) bytes);

    /**
    Removes the tree `name`: one entry at a time, each admitted on its own,
    so a stop takes effect between two entries; directories are made
    writable first, files left as they are (a sealed tree, ST8).
    */
    IoResult!void removeTree(Exempt k = Exempt.none)(scope const(char)[] name) scope
    {
        auto st = raw.statAt(name);
        if (st.hasError)
            return ioErr!void(st.error);
        if (st.value.kind != EntryKind.directory)
            return unlinkAt!k(name);
        {
            auto sub = walk(name);
            if (sub.hasError)
                return ioErr!void(sub.error);
            // Its result tested whatever it holds: `if (auto …)` enters only on
            // success, which dropped every failure (codex review 21).
            auto made = sub.value.setPermissions!k(octal755);
            if (made.hasError && made.error.kind != ErrorKind.unsupported)
                return made;
            string[] names;
            {
                auto listing = sub.value.raw.list();
                if (listing.hasError)
                    return ioErr!void(listing.error);
                while (true)
                {
                    auto more = listing.value.next();
                    if (more.hasError)
                        return ioErr!void(more.error);
                    if (!more.value)
                        break;
                    names ~= listing.value.front.name.idup;
                }
            }
            foreach (n; names)
            {
                auto gone = sub.value.removeTree!k(n);
                if (gone.hasError)
                    return gone;
            }
        }
        return rmdirAt!k(name);
    }

    /// The same directory, its changes admitted as `k`.
    auto exempt(Exempt k)() return @trusted => Exempted!(GatedDir!D, k)(&this); // used within its expression
}

private enum uint octal755 = 493;

/// A file of the store's layout; writing and changing its mode are admitted.
struct GatedFile(F)
{
    private F raw;
    private Gate gate;
    private Exempt kind; // the kind it was opened under, its writes' too (codex review 21)
    private string name_; // its name as opened, which a kind's narrowing reads

    @disable this(this);

    package this(F raw, Gate gate, Exempt kind = Exempt.none, string name = null)
    {
        this.raw = move(raw);
        this.gate = gate;
        this.kind = kind;
        this.name_ = name;
    }

    ///
    auto close() => raw.close();
    ///
    void abandon() scope
    {
        raw.abandon();
    }
    ///
    auto read()(scope ubyte[] buffer) scope => raw.read(buffer);
    ///
    auto stat()(StatMask mask = StatMask.basic) scope => raw.stat(mask);
    /// A file's flush changes nothing a stop forbids.
    auto sync()() scope => raw.sync();
    static if (__traits(hasMember, F, "lock"))
    {
        ///
        auto lock(L)(L kind, bool wait) scope => raw.lock(kind, wait);
        ///
        auto unlock()() scope => raw.unlock();
    }
    static if (__traits(hasMember, F, "fsInfo"))
        ///
        auto fsInfo()() scope => raw.fsInfo();

    ///
    /// Admitted as the kind the file was opened under, unless `k` names one.
    IoResult!size_t write(Exempt k = Exempt.none)(scope const(ubyte)[] bytes) scope @safe
    {
        static assert(k != Exempt.flush, "a file opened to flush is only flushed (ST31)");
        const kind_ = k == Exempt.none ? kind : k;
        if (kind_ == Exempt.flush || kind == Exempt.flush)
            return refusal!size_t(OpKind.write, "a file opened to flush is only flushed (ST31)");
        if (auto why_ = enter(gate, kind_, name_))
            return refusal!size_t(OpKind.write, why_);
        scope (exit)
            leave(gate, kind_);
        return raw.write(bytes);
    }
    /// ditto
    IoResult!void setPermissions(Exempt k = Exempt.none)(uint bits) scope
    {
        static assert(k != Exempt.flush, "a file opened to flush is only flushed (ST31)");
        const kind_ = k == Exempt.none ? kind : k;
        if (kind_ == Exempt.flush || kind == Exempt.flush)
            return refusal!void(OpKind.statAt, "a file opened to flush is only flushed (ST31)");
        if (auto why_ = enter(gate, kind_, name_))
            return refusal!void(OpKind.statAt, why_);
        scope (exit)
            leave(gate, kind_);
        return raw.setPermissions(bits);
    }

    /// The same file, its changes admitted as `k`.
    auto exempt(Exempt k)() return @trusted => Exempted!(GatedFile!F, k)(&this); // used within its expression
}

/// A gated handle whose changes are admitted as `k`.
struct Exempted(H, Exempt k)
{
    private H* h;

    static if (is(H == GatedDir!D, D))
    {
        ///
        auto walkAll()(scope const(char)[] path) => h.walkAll!k(path);
        ///
        auto openFile(OpenMode mode, S...)(scope const(char)[] name, S sharing) => h.openFile!(mode, k)(name, sharing);
        ///
        auto mkdirAt()(scope const(char)[] name) => h.mkdirAt!k(name);
        ///
        auto unlinkAt()(scope const(char)[] name) => h.unlinkAt!k(name);
        ///
        auto rmdirAt()(scope const(char)[] name) => h.rmdirAt!k(name);
        ///
        auto symlinkAt()(scope const(char)[] name, scope const(char)[] target) => h.symlinkAt!k(name, target);
        ///
        auto setPermissions()(uint bits) => h.setPermissions!k(bits);
        ///
        auto renameAt(T)(scope const(char)[] name, ref T dst, scope const(char)[] dstName)
            => h.renameAt!(k, T)(name, dst, dstName);
        ///
        auto renameNoReplaceAt(T)(scope const(char)[] name, ref T dst, scope const(char)[] dstName)
            => h.renameNoReplaceAt!(k, T)(name, dst, dstName);
        ///
        auto removeTree()(scope const(char)[] name) => h.removeTree!k(name);
        ///
        auto writeFileAtomic(B)(scope const(char)[] name, scope const(B)[] content) => h.writeFileAtomic!k(name, content);
    }
    else
    {
        ///
        auto write()(scope const(ubyte)[] bytes) => h.write!k(bytes);
        ///
        auto setPermissions()(uint bits) => h.setPermissions!k(bits);
    }
}

/**
The exempt form of `h` for code that also runs on a raw handle (a helper
module's own tests): a gated handle's exempt view, or the raw handle itself,
which no store holds.
*/
auto exempt(Exempt k, H)(return ref H h)
{
    static if (isGated!H)
        return h.exempt!k();
    else
        return (() @trusted => RawView!H(&h))(); // used within its expression
}

/// A raw handle under `exempt`: every call straight through.
struct RawView(H)
{
    private H* h;

    auto opDispatch(string op, A...)(auto ref A args)
    {
        import core.lifetime : forward;

        return mixin("h." ~ op ~ "(forward!args)");
    }

    ///
    auto openFile(OpenMode mode, S...)(scope const(char)[] name, S sharing) => h.openFile!mode(name, sharing);
}

/// Wraps `raw`, a directory of the store's layout, in `gate`.
GatedDir!D gated(D)(D raw, Gate gate) => GatedDir!D(move(raw), gate);

/// Moves the caller's `name`, in its own raw directory `parent`, to
/// `dstName` in the store's `dst`: a publication staging the outputs (ST9),
/// admitted as the caller's change.
IoResult!void moveIn(P, D)(ref P parent, scope const(char)[] name, ref GatedDir!D dst, scope const(char)[] dstName)
{
    if (auto why_ = enter(dst.gate, Exempt.caller, name))
        return refusal!void(OpKind.renameAt, why_);
    scope (exit)
        leave(dst.gate, Exempt.caller);
    return parent.renameAt(name, dst.raw, dstName);
}
