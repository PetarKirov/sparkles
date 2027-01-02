/**
Owners and their liveness, store memory model §4.2: an owner's name (ST2),
its registration under a lock (ST3), how another process judges it (ST4,
ST5), and its close (ST34), with the fork guard (ST36) deciding whether a
store value may touch its owner file at all.

Everything here works on the `owners/` directory of a layout, through a
`Dir` of any backend that offers file locks (VFB10), so the races are
tested on `MemVfs`.
*/
module sparkles.store.owners;

// D predefines OSX and the other Apple versions, not Darwin, and a
// `version = Darwin` in another module does not reach this one: without
// these lines the `version (Darwin)` random source below is left out of
// every Apple build, and an owner can draw no name there.
version (OSX) version = Darwin;
else version (iOS) version = Darwin;
else version (TVOS) version = Darwin;
else version (WatchOS) version = Darwin;

import core.lifetime : move;
import std.traits : lvalueOf;

import sparkles.base.io.errors : ErrorKind, IoError, IoErrorStage, OpKind;
import sparkles.base.vfs.types : Access, Disposition, LockKind, OpenMode, StatMask;
import sparkles.store.fork_guard : ForkGuard, IdentitySource, processIdentity;
import sparkles.store.gated : Exempt, exempt;

@safe:

/// ST2: an owner's name is this many lowercase hexadecimal digits.
enum size_t ownerNameLength = 32;

/// The prefix of an owner file not yet registered (ST3).
enum string newOwnerPrefix = ".new-";

/// Where an owner's name comes from: fills `bytes`, or returns false.
alias NameSource = bool delegate(ref ubyte[16] bytes) @safe nothrow;

/**
ST2: fills `bytes` from the operating system's cryptographic random source
(`getrandom` on Linux, `arc4random_buf` on macOS and the BSDs). False where
there is none, or it failed.
*/
bool systemRandom(ref ubyte[16] bytes) @trusted nothrow @nogc
{
    version (linux)
    {
        size_t done;
        while (done < bytes.length)
        {
            const n = getrandom(&bytes[done], bytes.length - done, 0);
            if (n < 0)
            {
                import core.stdc.errno : EINTR, errno;

                if (errno == EINTR)
                    continue;
                return false;
            }
            done += n;
        }
        return true;
    }
    else version (Darwin)
    {
        arc4random_buf(&bytes[0], bytes.length);
        return true;
    }
    else version (FreeBSD)
    {
        arc4random_buf(&bytes[0], bytes.length);
        return true;
    }
    else
        return false;
}

version (linux)
    private extern (C) ptrdiff_t getrandom(void* buf, size_t length, uint flags) nothrow @nogc;
else version (Darwin)
    private extern (C) void arc4random_buf(void* buf, size_t length) nothrow @nogc;
else version (FreeBSD)
    private extern (C) void arc4random_buf(void* buf, size_t length) nothrow @nogc;

/// An owner file read: only a regular file, never waiting on another kind
/// (a FIFO with no writer at an owner's name, say), which would stall the
/// one thread every store operation runs on (codex review 23).
enum OpenMode readRegular = OpenMode(Access.read, Disposition.existing, regularOnly: true);

/// ST2: the name `bytes` spell, in lowercase hexadecimal.
string ownerName(const ref ubyte[16] bytes) pure nothrow
{
    static immutable digits = "0123456789abcdef";
    auto s = new char[ownerNameLength];
    foreach (i, b; bytes)
    {
        s[2 * i] = digits[b >> 4];
        s[2 * i + 1] = digits[b & 15];
    }
    return (() @trusted => cast(string) s)();
}

/// Whether `s` is an owner's name (ST2): exactly 32 lowercase hexadecimal digits.
bool isOwnerName(scope const(char)[] s) pure nothrow @nogc
{
    if (s.length != ownerNameLength)
        return false;
    foreach (c; s)
        if (!(c >= '0' && c <= '9' || c >= 'a' && c <= 'f'))
            return false;
    return true;
}

///
@("store.owners.ST2.names")
@safe pure nothrow unittest
{
    ubyte[16] b;
    foreach (i, ref x; b)
        x = cast(ubyte)(i * 17);
    const n = ownerName(b);
    assert(n == "00112233445566778899aabbccddeeff");
    assert(isOwnerName(n));
    assert(!isOwnerName(n[0 .. $ - 1]));
    assert(!isOwnerName("00112233445566778899AABBCCDDEEFF"));
    assert(!isOwnerName(".new-00112233445566778899aabbcc"));
}

@("store.owners.ST2.systemRandom")
@safe nothrow unittest
{
    ubyte[16] a, b;
    version (linux)
    {
        assert(systemRandom(a) && systemRandom(b));
        assert(a != b);
    }
}

/// What a process judges another owner to be (ST4).
enum Liveness : ubyte
{
    alive, ///
    dead,  ///
}

/**
ST4: whether the owner `name` is alive, judged through the `owners/`
directory `owners`. Opens `owners/<name>` read-only and tries a shared lock
without waiting: held by another, alive; taken, dead (the lock is dropped at
once); absent, dead; any other outcome, alive. A name that is not an owner's
(ST2), a `.new-` file's included, is never an owner: it is judged alive, so
nothing of it is removed for it.
*/
Liveness probe(D)(ref D owners, scope const(char)[] name)
{
    if (!isOwnerName(name))
        return Liveness.alive;
    auto f = owners.openFile!readRegular(name);
    if (f.hasError)
        return f.error.kind == ErrorKind.notFound ? Liveness.dead : Liveness.alive;
    // ST32: an owner file not in the tree (a file bind-mounted over it) is
    // no lock another process takes: the owner counts as alive.
    {
        import sparkles.store.mounts : deviceOf, inTheTree;

        ulong device;
        if (!deviceOf(owners, device) || !inTheTree(f.value, device))
            return Liveness.alive;
    }
    auto l = f.value.lock(LockKind.shared_, false);
    if (l.hasError)
        return Liveness.alive;
    cast(void) f.value.unlock();
    return Liveness.dead;
}

/**
ST5: what one process remembers of other owners. A dead owner stays dead,
so a judgement of dead is kept for as long as this lives; one of alive only
until `newPass`, which a collection calls before each pass.
*/
struct LivenessMemo
{
    private bool[string] dead;
    private bool[string] aliveThisPass;

    /// Judges `name` (ST4), remembering the judgement (ST5).
    Liveness judge(D)(ref D owners, string name)
    {
        if (name in dead)
            return Liveness.dead;
        if (name in aliveThisPass)
            return Liveness.alive;
        const l = probe(owners, name);
        if (l == Liveness.dead)
            dead[name] = true;
        else
            aliveThisPass[name] = true;
        return l;
    }

    /// Forgets every judgement of alive (ST5).
    void newPass() nothrow
    {
        aliveThisPass = null;
    }
}

/// The points of ST3's registration a test may act between.
enum RegisterStep : ubyte
{
    created, /// `.new-<owner>` was created
    locked,  /// and locked
    renamed, /// and renamed to `<owner>`
}

/// ST3: how many attempts failing with the same error end a registration.
enum uint sameFailureLimit = 4;

/// ST3: how many attempts end a registration whatever their errors.
enum uint attemptLimit = 64;

/**
A registered owner (ST3): its name, and the locked descriptor of its owner
file, kept until `close`. Move-only. In a process forked from the one that
registered it (ST36) it touches nothing: `close` and the destructor abandon
the descriptor, which stays open, and the lock held, until that process
exits or runs another program.
*/
struct Owner(D)
{
    private alias F = typeof(lvalueOf!D.openFile!(OpenMode.createNew)("").value);

    /// The owner's name (ST2).
    string name;
    private F file;
    private ForkGuard guard;

    /// The identity of the file this owner holds locked (ST32: a probe's
    /// second description must be of this very file).
    auto fileIdentity()() => file.stat(StatMask.identity);
    private bool registered;

    @disable this(this);

    ~this()
    {
        if (registered && !guard.stillOwner)
            file.abandon();
    }

    /// Whether this is a registered owner in the process that registered it.
    bool usable() const nothrow @nogc => registered && guard.stillOwner;

    /**
    ST3: registers a new owner in `owners`, into `o`. Draws a name from
    `names`, creates `.new-<name>` exclusively, locks it exclusively without
    waiting, renames it to `<name>` without replacing, then opens `<name>`
    and checks that it is the file locked. Any step failing closes the
    descriptor, removes nothing and starts over under a new name; garbage
    collection removes what is left (ST6). Gives up, reporting the error in
    `error`, after `sameFailureLimit` attempts failing alike, or
    `attemptLimit` in all. `step`, when set, runs after each step, for tests;
    `info` is written into the owner file for people to read.
    */
    static bool register(ref D owners, scope NameSource names, ref Owner o, out IoError error,
        scope const(char)[] info = null, scope void delegate(RegisterStep, string) @safe step = null,
        IdentitySource identity = &processIdentity)
    {
        uint same, attempts;
        IoError last;
        while (attempts++ < attemptLimit)
        {
            ubyte[16] bytes;
            if (!names(bytes))
            {
                error = IoError(ErrorKind.other, 0, OpKind.none, IoErrorStage.completion,
                    "no random source for an owner's name");
                return false;
            }
            const name = ownerName(bytes);
            IoError failure;
            if (attempt(owners, name, o, failure, info, step, identity))
                return true;
            if (attempts > 1 && failure.kind == last.kind && failure.code == last.code)
                same++;
            else
                same = 1;
            last = failure;
            if (same >= sameFailureLimit)
                break;
        }
        error = last;
        return false;
    }

    private static bool attempt(ref D owners, string name, ref Owner o, out IoError failure,
        scope const(char)[] info, scope void delegate(RegisterStep, string) @safe step,
        IdentitySource identity)
    {
        const fresh = newOwnerPrefix ~ name;
        auto f = owners.exempt!(Exempt.open).openFile!(OpenMode.createNew)(fresh);
        if (f.hasError)
            return fail(failure, f.error);
        if (step)
            step(RegisterStep.created, name);
        auto locked = f.value.lock(LockKind.exclusive, false);
        if (locked.hasError)
            return fail(failure, locked.error);
        if (step)
            step(RegisterStep.locked, name);
        if (info.length)
            cast(void) f.value.write(cast(const(ubyte)[]) info);
        auto renamed = owners.exempt!(Exempt.open).renameNoReplaceAt(fresh, owners, name);
        if (renamed.hasError)
            return fail(failure, renamed.error);
        if (step)
            step(RegisterStep.renamed, name);
        auto check = owners.openFile!readRegular(name);
        if (check.hasError)
            return fail(failure, check.error);
        auto named = check.value.stat(StatMask.identity);
        if (named.hasError)
            return fail(failure, named.error);
        auto mine = f.value.stat(StatMask.identity);
        if (mine.hasError)
            return fail(failure, mine.error);
        if (named.value.device != mine.value.device || named.value.inode != mine.value.inode)
            return fail(failure, IoError(ErrorKind.other, 0, OpKind.renameAt, IoErrorStage.completion,
                "the owner file is not the file locked"));
        o.name = name;
        o.file = move(f.value);
        o.guard = ForkGuard.make(identity);
        o.registered = true;
        return true;
    }

    private static bool fail(out IoError failure, IoError e) nothrow @nogc
    {
        failure = e;
        return false;
    }

    /**
    ST34's last three steps, after the store waited for its operations and
    released its holds: removes `owners/<name>`, unlocks the descriptor
    (ending the lock for every descriptor sharing it, a forked child's
    included) and closes it. The unlock makes the owner dead even when the
    removal failed. In a forked child (ST36) it touches nothing. Returns the
    first failure.
    */
    IoError close(ref D owners)
    {
        if (!registered)
            return IoError.init;
        registered = false;
        if (!guard.stillOwner)
        {
            file.abandon();
            return IoError.init;
        }
        IoError first;
        // The lock and the descriptor end however what comes before them
        // ends: teardown has begun, and a second call, which `registered`
        // stops, could not retry them (codex review 26). On a throw, here;
        // otherwise below, before the first error is returned (codex review
        // 27). The descriptor closes even when its unlock throws.
        bool released;
        void release()
        {
            released = true;
            scope (exit)
            {
                auto closed = file.close();
                if (closed.hasError && first == IoError.init)
                    first = closed.error;
            }
            auto unlocked = file.unlock();
            if (unlocked.hasError && first == IoError.init)
                first = unlocked.error;
        }
        scope (failure)
            if (!released)
                release();
        // Only the file this owner holds: a name that now holds another
        // (one put there by a bind, say, which the ST32 probe refuses) is
        // left alone (codex review 22).
        // A stat that fails is reported, never a silent success (codex
        // review 23); the name is left either way.
        {
            // One pair of stats decides: the name's (no-follow) and the
            // file's own, compared once, so no second stat that fails can
            // turn into "not mine" and a silent success (codex review 24,
            // on review 23).
            auto at = owners.statAt(name, StatMask.identity);
            auto mine = file.stat(StatMask.identity);
            if (at.hasError && at.error.kind != ErrorKind.notFound)
                first = at.error;
            else if (mine.hasError)
                first = mine.error;
            // Without an identity on either side nothing decides that the
            // name is this owner's: the name is left, and that is reported,
            // never a silent success (agy review 25, finding 16).
            else if (!at.hasError && !(at.value.hasIdentity && mine.value.hasIdentity))
                first = IoError(ErrorKind.unsupported, 0, OpKind.statAt, IoErrorStage.completion,
                    "an owner file without an identity is left: nothing says it is this owner's");
            else if (!at.hasError && at.value.hasIdentity && mine.value.hasIdentity
                && at.value.device == mine.value.device && at.value.inode == mine.value.inode)
            {
                auto removed = owners.exempt!(Exempt.close).unlinkAt(name);
                if (removed.hasError)
                    first = removed.error;
            }
        }
        release();
        return first;
    }
}

/**
ST6's removal of a `.new-<owner>` file left by a registration that failed:
removes `name` (which starts with `.new-`) only when this process can take
its lock, and the file it locked is still the one at `name`. False when it
is locked, gone or replaced, or could not be removed.
*/
bool removeAbandonedNew(D)(ref D owners, scope const(char)[] name)
{
    if (name.length <= newOwnerPrefix.length || name[0 .. newOwnerPrefix.length] != newOwnerPrefix)
        return false;
    auto f = owners.openFile!readRegular(name);
    if (f.hasError || f.value.lock(LockKind.exclusive, false).hasError)
        return false;
    auto mine = f.value.stat(StatMask.identity);
    auto named = owners.statAt(name, StatMask.identity);
    if (mine.hasError || named.hasError || mine.value.device != named.value.device
        || mine.value.inode != named.value.inode)
        return false;
    return !owners.exempt!(Exempt.reclaim).unlinkAt(name).hasError;
}

version (unittest)
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;
    import sparkles.base.vfs.types : Rights;
    import sparkles.store.fork_guard : ForkIdentity;

    private alias MemDir = typeof(openRoot!(Rights.all)(lvalueOf!(MemVfs*), "", ambientAuthority()).value);

    private MemVfs* testVfs() @safe => new MemVfs(new MemNode[256], new ubyte[1 << 16]);

    // A name source that hands out the names `script` spells, in order.
    private NameSource scripted(const(ubyte)[] script) @safe
    {
        size_t next;
        return (ref ubyte[16] b) @safe nothrow {
            if (next == script.length)
                return false;
            b[] = script[next++];
            return true;
        };
    }

    private string nameOf(ubyte fill) @safe pure nothrow
    {
        ubyte[16] b = fill;
        return ownerName(b);
    }

    // The process identity a test acts out.
    private ForkIdentity testIdentity = ForkIdentity(1, 1, 1);
    private ForkIdentity readTestIdentity() @safe nothrow @nogc => testIdentity;
}

/// ST3, ST4: a registered owner is alive to every other open of its file,
/// in its own process too; once closed it is dead and its file gone.
@("store.owners.ST3.registerAndProbe")
@safe unittest
{
    auto v = testVfs();
    v.mkdirs("owners");
    auto owners = openRoot!(Rights.all)(v, "owners", ambientAuthority());
    Owner!MemDir o;
    IoError e;
    assert(Owner!MemDir.register(owners.value, scripted([1]), o, e, "pid 1\n"), e.context);
    assert(o.name == nameOf(1) && o.usable);
    assert(v.exists("owners/" ~ o.name) && !v.exists("owners/.new-" ~ o.name));
    assert(v.contents("owners/" ~ o.name) == "pid 1\n");
    assert(probe(owners.value, o.name) == Liveness.alive);

    // Another process judges it alive too.
    v.process = v.newProcess();
    assert(probe(owners.value, o.name) == Liveness.alive);
    v.process = 0;

    assert(o.close(owners.value) == IoError.init);
    assert(!o.usable && !v.exists("owners/" ~ o.name));
    assert(probe(owners.value, o.name) == Liveness.dead);

    // Its name holding another file when it closes (put there by a bind,
    // which the ST32 probe refuses): that file stays (codex review 22).
    Owner!MemDir p;
    assert(Owner!MemDir.register(owners.value, scripted([2]), p, e, "pid 1\n"), e.context);
    v.remove("owners/" ~ p.name);
    v.writeFile("owners/" ~ p.name, cast(const(ubyte)[]) "another");
    cast(void) p.close(owners.value);
    assert(v.exists("owners/" ~ p.name) && v.contents("owners/" ~ p.name) == "another",
        "closing an owner removed the file at its name that was not its own");

    // A close whose identity stat fails reports it (codex review 23).
    {
        import sparkles.base.io.errors : OpKind;
        import sparkles.base.vfs.mem : Fault;

        Owner!MemDir q;
        assert(Owner!MemDir.register(owners.value, scripted([3]), q, e, "pid 1\n"), e.context);
        assert(v.injectFault(Fault(OpKind.statAt, q.name)));
        assert(q.close(owners.value) != IoError.init, "a close whose stat failed reported success");
        v.clearFaults();
        // A later stat of the name failing (before, one beyond the pair the
        // close compares): never a success that
        // leaves its own file behind (codex review 24, on review 23).
        Owner!MemDir w;
        assert(Owner!MemDir.register(owners.value, scripted([4]), w, e, "pid 1\n"), e.context);
        assert(v.injectFault(Fault(OpKind.statAt, w.name, 2, 1)));
        const closed = w.close(owners.value);
        v.clearFaults();
        assert(closed != IoError.init || owners.value.statAt(w.name).hasError,
            "a close reported success and left its own file");
        // A backend without identities: nothing decides the name is this
        // owner's, so it is left, and that is reported (agy review 25,
        // finding 16).
        Owner!MemDir z;
        assert(Owner!MemDir.register(owners.value, scripted([5]), z, e, "pid 1\n"), e.context);
        v.omitsIdentity = true;
        const unidentified = z.close(owners.value);
        v.omitsIdentity = false;
        // Reported, and the name left: nothing said it was this owner's
        // (agy review 27).
        assert(unidentified != IoError.init && unidentified.kind == ErrorKind.unsupported,
            "a close without identities reported success");
        assert(!owners.value.statAt(z.name).hasError, "a close without identities removed a name");
        // Its unlock fails after the name went: reported, not lost to the
        // order in which the return value was taken (codex review 27).
        Owner!MemDir u;
        assert(Owner!MemDir.register(owners.value, scripted([6]), u, e, "pid 1\n"), e.context);
        assert(v.injectFault(Fault(OpKind.lockFile, u.name, 0, 1)));
        const unlocked = u.close(owners.value);
        const fired = v.faultsFired;
        v.clearFaults();
        assert(fired == 1, "the owner's unlock was not the operation failed");
        assert(unlocked != IoError.init, "a close whose unlock failed reported success");
    }
}

/// ST4: every outcome of a probe.
@("store.owners.ST4.probeOutcomes")
@safe unittest
{
    import sparkles.base.vfs.mem : Fault;

    auto v = testVfs();
    v.mkdirs("owners");
    auto owners = openRoot!(Rights.all)(v, "owners", ambientAuthority());
    const dead = nameOf(2);
    // Absent: dead.
    assert(probe(owners.value, dead) == Liveness.dead);
    // Present and unlocked (its owner died before removing it): dead.
    v.writeFile("owners/" ~ dead, null);
    assert(probe(owners.value, dead) == Liveness.dead);
    // The probe's lock is gone again: a second probe agrees.
    assert(probe(owners.value, dead) == Liveness.dead);
    // An open that fails another way: alive.
    assert(v.injectFault(Fault(OpKind.openAt, dead, 0, 1, ErrorKind.permission, 13)));
    assert(probe(owners.value, dead) == Liveness.alive);
    v.clearFaults();
    // Not an owner's name, a `.new-` file's included: never judged dead.
    v.writeFile("owners/.new-" ~ dead, null);
    assert(probe(owners.value, ".new-" ~ dead) == Liveness.alive);
    assert(probe(owners.value, "x") == Liveness.alive);
}

/// ST5: dead is remembered for good, alive for one pass.
@("store.owners.ST5.memo")
@safe unittest
{
    auto v = testVfs();
    v.mkdirs("owners");
    auto owners = openRoot!(Rights.all)(v, "owners", ambientAuthority());
    Owner!MemDir o;
    IoError e;
    assert(Owner!MemDir.register(owners.value, scripted([3]), o, e), e.context);
    LivenessMemo memo;
    assert(memo.judge(owners.value, o.name) == Liveness.alive);
    const name = o.name;
    assert(o.close(owners.value) == IoError.init);
    // Within the pass the judgement of alive stands.
    assert(memo.judge(owners.value, name) == Liveness.alive);
    memo.newPass();
    assert(memo.judge(owners.value, name) == Liveness.dead);
    // Dead stays dead, whatever the file system says later.
    v.writeFile("owners/" ~ name, null);
    auto f = owners.value.openFile!readRegular(name);
    assert(!f.value.lock(LockKind.exclusive, false).hasError);
    memo.newPass();
    assert(memo.judge(owners.value, name) == Liveness.dead);
}

/// ST3: a name another owner holds is never taken over: the rename fails,
/// and the opener starts over under a new name, leaving its `.new-` file
/// for garbage collection, which can take its lock.
@("store.owners.ST3.collisionStartsOver")
@safe unittest
{
    auto v = testVfs();
    v.mkdirs("owners");
    auto owners = openRoot!(Rights.all)(v, "owners", ambientAuthority());
    Owner!MemDir a, b;
    IoError e;
    assert(Owner!MemDir.register(owners.value, scripted([4]), a, e), e.context);
    assert(Owner!MemDir.register(owners.value, scripted([4, 5]), b, e), e.context);
    assert(a.name == nameOf(4) && b.name == nameOf(5));
    assert(probe(owners.value, a.name) == Liveness.alive);
    assert(v.exists("owners/.new-" ~ nameOf(4)));
    assert(removeAbandonedNew(owners.value, ".new-" ~ nameOf(4)));
    assert(!v.exists("owners/.new-" ~ nameOf(4)));
    assert(probe(owners.value, a.name) == Liveness.alive);
}

/// ST3: garbage collection removes the `.new-` file before it is locked,
/// and a second opener drawing the same name creates its own there. The
/// first opener's rename then moves the second's file; its identity check
/// sees that the owner file is not the file it locked, and it starts over.
/// Without the check both would believe they own one name.
@("store.owners.ST3.replacedNewFileStartsOver")
@safe unittest
{
    auto v = testVfs();
    v.mkdirs("owners");
    auto owners = openRoot!(Rights.all)(v, "owners", ambientAuthority());
    Owner!MemDir a, b;
    IoError e;
    const shared_ = nameOf(6);
    bool acted;
    void race(RegisterStep s, string name) @safe
    {
        if (acted || s != RegisterStep.created)
            return;
        acted = true;
        // Garbage collection takes the unlocked `.new-` file's lock and
        // removes it.
        assert(removeAbandonedNew(owners.value, newOwnerPrefix ~ name));
        // Another opener draws the same name and creates its own, then
        // stops before locking it.
        auto theirs = owners.value.openFile!(OpenMode.createNew)(newOwnerPrefix ~ name);
        assert(!theirs.hasError);
        theirs.value.abandon();
    }
    assert(Owner!MemDir.register(owners.value, scripted([6, 7]), a, e, null, &race), e.context);
    assert(acted);
    assert(a.name == nameOf(7), "the opener whose file was replaced started over");
    // The name it gave up holds the other opener's file, unlocked: dead,
    // never this owner.
    assert(probe(owners.value, shared_) == Liveness.dead);
    assert(probe(owners.value, a.name) == Liveness.alive);
}

/// ST3: after a few attempts failing alike, registration reports the error
/// and registers nothing.
@("store.owners.ST3.sameFailureGivesUp")
@safe unittest
{
    import sparkles.base.vfs.mem : Fault;

    auto v = testVfs();
    v.mkdirs("owners");
    auto owners = openRoot!(Rights.all)(v, "owners", ambientAuthority());
    assert(v.injectFault(Fault(OpKind.renameAt, null, 0, uint.max, ErrorKind.other, 5)));
    Owner!MemDir o;
    IoError e;
    assert(!Owner!MemDir.register(owners.value, scripted([8, 9, 10, 11, 12, 13]), o, e));
    assert(e.code == 5 && !o.usable);
    v.clearFaults();
    foreach (fill; 8 .. 12)
        assert(!v.exists("owners/" ~ nameOf(cast(ubyte) fill)));
    // With no name to draw, nothing is registered either.
    assert(!Owner!MemDir.register(owners.value, scripted([]), o, e));
}

/// ST34: the close removes the owner file, then unlocks. An owner whose
/// file could not be removed is still dead once its lock is free.
@("store.owners.ST34.closeUnlocksEvenWhenRemovalFails")
@safe unittest
{
    import sparkles.base.vfs.mem : Fault;

    auto v = testVfs();
    v.mkdirs("owners");
    auto owners = openRoot!(Rights.all)(v, "owners", ambientAuthority());
    Owner!MemDir o;
    IoError e;
    assert(Owner!MemDir.register(owners.value, scripted([14]), o, e), e.context);
    const name = o.name;
    assert(v.injectFault(Fault(OpKind.unlinkAt, name, 0, 1, ErrorKind.other, 5)));
    assert(o.close(owners.value).code == 5);
    assert(v.exists("owners/" ~ name));
    assert(probe(owners.value, name) == Liveness.dead);
}

/// ST36: in a process forked from the owner's, the owner value touches
/// nothing: its close removes no file and leaves the lock, shared with the
/// parent's descriptor, held.
@("store.owners.ST36.forkedChildTouchesNothing")
@safe unittest
{
    auto v = testVfs();
    v.mkdirs("owners");
    auto owners = openRoot!(Rights.all)(v, "owners", ambientAuthority());
    const parent = v.newProcess();
    v.process = parent;
    Owner!MemDir o;
    IoError e;
    testIdentity = ForkIdentity(1, 1, 1);
    assert(Owner!MemDir.register(owners.value, scripted([15]), o, e, null, null, &readTestIdentity), e.context);
    const name = o.name;
    // The fork: the child's identity differs.
    const child = v.fork(parent);
    v.process = child;
    testIdentity = ForkIdentity(1, 2, 2);
    assert(!o.usable);
    assert(o.close(owners.value) == IoError.init);
    assert(v.exists("owners/" ~ name));
    v.process = 0;
    assert(probe(owners.value, name) == Liveness.alive);
    // The parent's lock lives while the child does, after the parent exits.
    v.exit(parent);
    assert(probe(owners.value, name) == Liveness.alive);
    v.exit(child);
    assert(probe(owners.value, name) == Liveness.dead);
    testIdentity = ForkIdentity(1, 1, 1);
}

/// ST34: the close's explicit unlock ends the lock for every descriptor
/// sharing it, so a child forked without `exec`, still running, does not
/// keep a closed owner alive.
@("store.owners.ST34.unlockEndsAForkedChildsCopy")
@safe unittest
{
    import sparkles.base.vfs.mem : Fault;

    auto v = testVfs();
    v.mkdirs("owners");
    auto owners = openRoot!(Rights.all)(v, "owners", ambientAuthority());
    const parent = v.newProcess();
    v.process = parent;
    Owner!MemDir o;
    IoError e;
    assert(Owner!MemDir.register(owners.value, scripted([16]), o, e), e.context);
    const name = o.name;
    const child = v.fork(parent);
    // The removal fails, so only the unlock can make the owner dead.
    assert(v.injectFault(Fault(OpKind.unlinkAt, name, 0, 1, ErrorKind.other, 5)));
    assert(o.close(owners.value).code == 5);
    v.process = 0;
    assert(v.exists("owners/" ~ name));
    assert(probe(owners.value, name) == Liveness.dead, "the child's copy kept the lock");
    v.exit(child);
    v.exit(parent);
}

/// ST6: a `.new-` file whose registration holds its lock is never removed;
/// one whose lock garbage collection can take is.
@("store.owners.ST6.lockedNewFileStays")
@safe unittest
{
    auto v = testVfs();
    v.mkdirs("owners");
    auto owners = openRoot!(Rights.all)(v, "owners", ambientAuthority());
    Owner!MemDir o;
    IoError e;
    bool tried;
    void collect(RegisterStep s, string name) @safe
    {
        if (s == RegisterStep.locked)
        {
            tried = true;
            assert(!removeAbandonedNew(owners.value, newOwnerPrefix ~ name));
        }
    }
    assert(Owner!MemDir.register(owners.value, scripted([17]), o, e, null, &collect), e.context);
    assert(tried && o.name == nameOf(17), "the registration went through untouched");
    assert(probe(owners.value, o.name) == Liveness.alive);
    // Names that are no `.new-` file are refused outright.
    v.writeFile("owners/stray", null);
    assert(!removeAbandonedNew(owners.value, "stray") && v.exists("owners/stray"));
}

/// ST2: every platform the store runs on has a live random source, so an
/// owner can draw its name: on Linux `getrandom`, on macOS and FreeBSD
/// `arc4random_buf` (a `version (Darwin)` branch D never selected until
/// `Darwin` was defined from `OSX`).
@("store.owners.systemRandomIsLive")
@safe unittest
{
    version (Posix)
    {
        ubyte[16] a, b;
        assert(systemRandom(a) && systemRandom(b), "no random source on this platform");
        assert(a != b, "two draws were equal");
    }
}

/// A FIFO with no writer at an owner's name: the probe refuses it at once,
/// never waiting on it, so it cannot stall the thread every store operation
/// runs on (codex review 23).
@("store.owners.probeNeverWaitsOnAFifo")
@system unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.sys.posix.sys.stat : mkfifo;
    import core.thread.osthread : Thread;
    import core.time : msecs;
    import std.conv : octal, text;
    import std.file : mkdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.string : toStringz;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : Rights;
    import sparkles.event_horizon.sys : BlockingVfs;
    import sparkles.store.seal : removeStoreTree;

    const dir = buildPath(tempDir, text("owner-fifo-", thisProcessID));
    removeStoreTree(dir);
    mkdirRecurse(dir);
    scope (exit)
        removeStoreTree(dir);
    enum name = "0123456789abcdef0123456789abcdef";
    assert(mkfifo(buildPath(dir, name).toStringz, octal!600) == 0);
    auto owners = openRoot!(Rights.all)(new BlockingVfs, dir, ambientAuthority());
    assert(!owners.hasError);
    static shared bool returned;
    atomicStore(returned, false);
    auto t = new Thread({
        cast(void) probe(owners.value, name);
        atomicStore(returned, true);
    });
    t.isDaemon = true; // a probe still blocked must not keep the process alive
    t.start();
    foreach (_; 0 .. 200)
    {
        if (atomicLoad(returned))
            break;
        Thread.sleep(10.msecs);
    }
    assert(atomicLoad(returned), "the probe waited on a FIFO at an owner's name");
}
