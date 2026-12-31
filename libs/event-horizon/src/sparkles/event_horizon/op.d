/**
Portable operation vocabulary: typed op descriptors, the `user_data` token
discipline, the op-slot slab with its lifetime state machine, and the
completion shape (SPEC §4). This module is portable — it imports no backend
and never sees an SQE; backend-specific lowering lives in
`sparkles.event_horizon.backend.*`.
*/
module sparkles.event_horizon.op;

import core.lifetime : move;

import std.experimental.allocator : dispose, makeArray, stateSize;
import std.experimental.allocator.mallocator : Mallocator;

import sparkles.event_horizon.admission : Admission;
import sparkles.event_horizon.buffer : Buf, BufGroupId;
import sparkles.event_horizon.errors : IoResult, OpKind, fromRes;
public import sparkles.event_horizon.sys.descriptor : NativeHandle;

/// What kind of slot a completion routes to (packed into the token's top
/// byte). Internal classes let the loop consume its own completions (timers,
/// waker, cancel bookkeeping) without heap contexts.
enum OpClass : ubyte
{
    user,     /// a user-submitted op (dispatches the slot's callback)
    timer,    /// a user-visible timer (dispatches the slot's callback)
    wake,     /// loop-internal waker op (consumed silently)
    internal, /// loop-internal bookkeeping, e.g. cancel CQEs (consumed silently)
    /// The linked timeout of a futex wait (`FutexDeadline`): it names the
    /// wait's slot, and its completion is consumed silently.
    linkTimeout,
}

/**
ABA-safe packed `user_data`: `| class:8 | generation:24 | index:32 |`.

`raw == 0` is reserved invalid — a default `OpToken` never matches a live
slot (generations start at 1 and skip 0 on wrap).
*/
struct OpToken
{
    ulong raw;

    @safe pure nothrow @nogc const:

    /// Slot index within the op slab.
    uint index() => cast(uint) raw;

    /// Generation counter; must match the slot's to resolve.
    uint generation() => cast(uint) ((raw >> 32) & 0xFF_FFFF);

    /// Which completion route this token takes.
    OpClass cls() => cast(OpClass) (raw >> 56);

    /// `false` for the reserved invalid token.
    bool opCast(T : bool)() => raw != 0;

    /// Packs the three fields; the generation is masked to its 24 bits.
    static OpToken pack(uint index, uint generation, OpClass cls) @safe pure nothrow @nogc
        => OpToken((ulong(cls) << 56) | (ulong(generation & 0xFF_FFFF) << 32) | index);
}

/// Public, copyable reference to an in-flight op — the target of
/// cancellation and detach (SPEC §4.2, §5.1).
struct OpHandle
{
    package OpToken token;

    /// `false` for a default (never-submitted) handle.
    bool opCast(T : bool)() const @safe pure nothrow @nogc => cast(bool) token;
}

/// `__kernel_timespec` mirror — library-owned so peer backends satisfy the
/// concept without importing the io_uring binding (SPEC §4.1).
struct KernelTimespec
{
    long tv_sec;  /// seconds
    long tv_nsec; /// nanoseconds
}

/// The address POD lives effects-side with its helpers (`ipv4`, …) and is
/// re-exported here for tier-A callers, which may fill `storage` with any
/// raw `sockaddr`.
public import sparkles.event_horizon.address : SockAddr;

// ── descriptors (SPEC §4.1) ─────────────────────────────────────────────────
// A descriptor may contain (a) values copied into the SQE, (b) an owned Buf
// (moved into the op slot and pinned until the terminal completion), and
// (c) values needing kernel-stable storage (SockAddr) — copied into the
// slot's operand store at submit, so the descriptor itself may die
// immediately.

/// The no-op descriptor: a pure submit/complete round-trip.
struct OpNop
{
    /// The portable kind every descriptor names.
    enum kind = OpKind.nop;
}

/// Positioned read into an owned buffer (the buffer's full capacity).
struct OpRead
{
    enum kind = OpKind.read;
    NativeHandle fd; /// file/pipe handle (a descriptor on POSIX)
    Buf buf;      /// destination; comes back via `Completion.buf`
    ulong offset; /// file offset (`ulong.max` = current position)
}

/// Positioned write of the buffer's valid bytes (`buf.length`).
struct OpWrite
{
    enum kind = OpKind.write;
    NativeHandle fd;
    Buf buf;
    ulong offset;
}

/// Socket receive into the buffer's full capacity.
struct OpRecv
{
    enum kind = OpKind.recv;
    int fd;
    Buf buf;
}

/// Socket send of the buffer's valid bytes.
struct OpSend
{
    enum kind = OpKind.send;
    int fd;
    Buf buf;
}

version (Posix)
{
    import core.sys.posix.sys.uio : iovec;

    /// One piece of memory of a gathering send, in the system's own layout.
    alias IoSegment = iovec;
}
else version (Windows)
{
    /// One piece of memory of a gathering send, in the system's own layout
    /// (`WSABUF`).
    struct IoSegment
    {
        uint length;       /// bytes at `base`
        const(void)* base; /// the memory
    }
}

/// The segment for `bytes`, which must outlive the operation: the type system
/// does not follow the pointer into the segment.
IoSegment ioSegment(scope const(ubyte)[] bytes) @trusted pure nothrow @nogc
in (bytes.length <= int.max)
{
    version (Posix)
        return IoSegment(cast(void*) cast(size_t) bytes.ptr, bytes.length);
    else
        return IoSegment(cast(uint) bytes.length, cast(void*) cast(size_t) bytes.ptr);
}

/**
Socket send of several pieces of memory in order, as if they were one
(`sendmsg`, `WSASend`). It may accept fewer bytes than were given. The segments
and the memory they name follow the kernel-stable rule of SPEC §4.1: both stay
valid until the terminal completion. Together they hold at most `int.max`
bytes, so that the count fits the completion.
*/
struct OpSendSegments
{
    enum kind = OpKind.send;
    int fd;
    const(IoSegment)* segments;
    uint count;
}

/// Datagram send to an address (lowered via `SENDMSG`; the address and the
/// msghdr/iovec live in the slot's operand store).
struct OpSendTo
{
    enum kind = OpKind.sendTo;
    int fd;
    Buf buf;
    SockAddr to;
}

/// Datagram receive with source address (lowered via `RECVMSG`; the address
/// is copied into the completion's `Completion.peer`). A datagram larger than
/// the buffer completes with `-EMSGSIZE`: the kernel dropped the rest of it.
/// The buffer then holds the part that fit, and `peer` still names the source.
struct OpRecvFrom
{
    enum kind = OpKind.recvFrom;
    int fd;
    Buf buf;
}

/// Buffer-selecting receive (SPEC §6.4): no buffer at submit; the kernel
/// picks one from the provided ring `group`, capped at `maxLen`, and the
/// completion carries a ring-leased `Buf`.
struct OpRecvSelect
{
    enum kind = OpKind.recvSelect;
    int fd;
    BufGroupId group;
    uint maxLen;
}

/**
Multishot read (Linux 6.7, `IORING_OP_READ_MULTISHOT`): one armed submission
reads `fd` again each time it turns readable, into a buffer the kernel picks
from the provided ring `group`, and posts one completion per read: `res` the
byte count, `bufferId` the buffer, `flags.more` while it stays armed. It ends
with end of file (`res == 0`), an error, `-ENOBUFS` when the ring has no free
buffer, or a cancellation; a final completion may also carry bytes. `fd` must
be pollable and non-blocking. Present where the backend reports the
`multishotRead` capability.
*/
struct OpReadMultishot
{
    enum kind = OpKind.readMultishot;
    int fd;
    BufGroupId group;
}

/// Accept one connection; the completion `res` is the new fd. The peer
/// address is fetched on demand (`getpeername`), not stored per slot.
struct OpAccept
{
    enum kind = OpKind.accept;
    int listenFd;
}

/// Multishot accept: one armed submission posts a completion per connection
/// (`CQE_F_MORE` set until the last) with no re-arm syscall (SPEC §4.3).
struct OpAcceptMultishot
{
    enum kind = OpKind.acceptMultishot;
    int listenFd;
}

/// Outbound connect; the address is copied into the operand store.
struct OpConnect
{
    enum kind = OpKind.connect;
    int fd;
    SockAddr addr;
}

/// A relative timer (in-ring `TIMEOUT`); the timespec lives in the operand
/// store. Used by `EventLoop.submitAfter`/`submitAt`.
struct OpTimeout
{
    enum kind = OpKind.timeout;
    KernelTimespec rel; /// relative expiry
}

// The pointer operands below (paths, statx/siginfo out-buffers) follow the
// kernel-stable rule of SPEC §4.1: the memory must stay valid until the
// terminal completion. At tier B the verbs keep them on the parked frame
// (the §6.5 argument); tier-A callers own the lifetime explicitly.

/// Opens a file relative to `dirFd` (`AT_FDCWD` for absolute/cwd paths);
/// the completion `res` is the new fd. `path` is NUL-terminated.
struct OpOpenAt
{
    enum kind = OpKind.openAt;
    int dirFd;
    const(char)* path;
    int flags;
    uint mode;
}

/// Closes a descriptor through the ring.
struct OpClose
{
    enum kind = OpKind.close;
    int fd;
}

/// Flushes a file's data (and metadata) to storage.
struct OpFsync
{
    enum kind = OpKind.fsync;
    NativeHandle fd;
}

/// Stats a path; the kernel writes into caller-owned `statxBuf` (a
/// `struct statx` mirror, see `fs.Statx`).
struct OpStatx
{
    enum kind = OpKind.statAt;
    int dirFd;
    const(char)* path;
    int flags;
    uint mask;
    void* statxBuf;
}

/// Resolves `path` under `dirFd` with `openat2(2)`; `how` points at a kernel-stable
/// `open_how` (`flags`, `mode`, `resolve`, three `ulong`s). The completion's `res` is
/// the new descriptor.
struct OpOpenAt2
{
    enum kind = OpKind.resolve;
    int dirFd;
    const(char)* path;
    const(void)* how;
}

/// Creates the directory `path` relative to `dirFd`. `path` is NUL-terminated
/// and kernel-stable.
struct OpMkdirAt
{
    enum kind = OpKind.mkdirAt;
    int dirFd;
    const(char)* path;
    uint mode;
}

/// Removes `path` relative to `dirFd`; `flags` is 0 for a file and
/// `AT_REMOVEDIR` for an empty directory.
struct OpUnlinkAt
{
    enum kind = OpKind.unlinkAt;
    int dirFd;
    const(char)* path;
    int flags;
}

/// Renames `oldPath` under `oldDirFd` to `newPath` under `newDirFd`.
struct OpRenameAt
{
    enum kind = OpKind.renameAt;
    int oldDirFd;
    const(char)* oldPath;
    int newDirFd;
    const(char)* newPath;
}

/// Creates the symbolic link `linkPath` under `newDirFd`, holding `target`.
struct OpSymlinkAt
{
    enum kind = OpKind.symlinkAt;
    const(char)* target;
    int newDirFd;
    const(char)* linkPath;
}

/// Reaps a child process (`WAITID`); the kernel writes the caller-owned
/// `siginfo_t`.
struct OpWaitid
{
    enum kind = OpKind.waitid;
    int idType;    /// `idtype_t` (`P_PID`, …)
    uint id;       /// pid / pgid per `idType`
    void* siginfo; /// `siginfo_t*` out-buffer
    int options;   /// `WEXITED`, …
}

/// Waits until a waitable native handle signals — a Windows process
/// handle's exit — without consuming it: the handle stays open and valid,
/// and the completion's `res` is 0. IOCP lowers it to a wait completion
/// packet associated with the port (SPEC §13.9).
struct OpWaitHandle
{
    enum kind = OpKind.waitid;
    NativeHandle handle; /// borrowed; must outlive the operation
}

/**
Portable readiness-event bits for `OpPollAdd` — the `POLLIN`/`POLLOUT`/
`POLLERR`/`POLLHUP` subset every backend can honour. The values match
POSIX `poll(2)` on all supported platforms, so lowering is a pass-through;
`error`/`hangup` are result-only (requesting them is a no-op — the kernel
always reports them).
*/
enum PollEvents : ushort
{
    none     = 0,
    readable = 0x001, /// POLLIN
    writable = 0x004, /// POLLOUT
    error    = 0x008, /// POLLERR (result-only)
    hangup   = 0x010, /// POLLHUP (result-only)
}

/**
Foreign-fd readiness (SPEC §15.1): completes when `fd` is ready for
`events` rather than when I/O finishes — the integration op for
descriptors whose I/O a foreign library performs itself. The completion
`res` is the ready `PollEvents` mask (a level snapshot, not a byte count).
`multishot` keeps the submission armed, one completion per readiness edge
(`flags.more`).
*/
struct OpPollAdd
{
    enum kind = OpKind.pollAdd;
    int fd;
    PollEvents events;
    bool multishot;
}

/**
How a futex wait ends early: a deadline the kernel enforces with an
`IORING_OP_LINK_TIMEOUT` linked to the wait, so both reach the kernel in one
submission and need two submission entries (SPEC §5.6, fiber-parker.md EFP7).
An expiry completes the wait with `-ETIME`.
*/
struct FutexDeadline
{
    KernelTimespec at; /// the expiry, relative or on `CLOCK_MONOTONIC`
    bool absolute;     /// `at` is a `CLOCK_MONOTONIC` instant, not a delay
    bool armed;        /// a deadline applies at all
}

/**
Waits in the kernel while the 32-bit process-private futex word at `word`
holds `expected`. The completion `res` is `0` once woken, `-EAGAIN` if the
word already differed, and `-ETIME` if `deadline` passed first. `word` must
stay valid until the terminal completion (SPEC §4.1).
*/
struct OpFutexWait
{
    enum kind = OpKind.futexWait;
    shared(uint)* word;
    uint expected;
    uint mask = uint.max; /// `FUTEX_BITSET_MATCH_ANY`; a wake must share a bit
    FutexDeadline deadline;
}

/**
Wakes up to `count` waiters on the futex word at `word`, in-ring or blocked
in `futex(2)` alike. The completion `res` is the number woken.
*/
struct OpFutexWake
{
    enum kind = OpKind.futexWake;
    shared(uint)* word;
    uint count = 1;
    uint mask = uint.max; /// wakes only waiters whose mask shares a bit
}

/// One word of an `OpFutexWaitv`; the layout of `struct futex_waitv`.
struct FutexWaitvEntry
{
    ulong expected; /// the value the word must hold for the wait to sleep
    ulong word;     /// the word's address
    uint flags;     /// `FUTEX2_SIZE_U32 | FUTEX2_PRIVATE`; `futexWaitvFlags`
    uint reserved;  /// must be zero
}

/// The flags of a 32-bit process-private `FutexWaitvEntry`.
enum uint futexWaitvFlags = 0x02 /* FUTEX2_SIZE_U32 */ | 0x80 /* FUTEX2_PRIVATE */;

/**
Waits in the kernel until any of the futex words `entries` names is woken.
The completion `res` is the index of the woken entry, `-EAGAIN` if a word
already differed, and `-ETIME` if `deadline` passed first. The array and the
words must stay valid until the terminal completion (SPEC §4.1).
*/
struct OpFutexWaitv
{
    enum kind = OpKind.futexWaitv;
    const(FutexWaitvEntry)* entries;
    uint count;
    FutexDeadline deadline;
}

/// DbI trait: exactly what submission accepts — any struct naming its
/// portable `OpKind`.
enum bool isOpDesc(Op) = __traits(compiles, { enum OpKind k = Op.kind; });

static assert(isOpDesc!OpNop);
static assert(isOpDesc!OpRead);
static assert(!isOpDesc!int);

// ── completions (SPEC §4.4) ─────────────────────────────────────────────────

/// Portable projection of completion flags.
enum CompletionFlags : uint
{
    none           = 0,
    more           = 1 << 0, /// multishot: this completion is not the last
    bufferSelected = 1 << 1, /// buf carries a provided-ring lease (M8)
}

/**
What a tier-A callback receives. Passed by `ref`: the callback may
`move(done.buf)` to keep the buffer; otherwise the loop recycles it to its
origin after the callback returns.
*/
struct Completion
{
    OpToken token;         /// the completed op's token
    OpKind kind;           /// portable op kind
    int res;               /// raw result: `>= 0` payload or `-errno`
    CompletionFlags flags; /// portable completion flags
    Buf buf;               /// the buffer moving back out (may be empty)
    SockAddr peer;         /// datagram source (`recvFrom` only)
    ushort bufferId;       /// selected ring buffer id (`recvSelect`; valid when `flags.bufferSelected`)

    /// The typed view of `res`.
    IoResult!uint result() @safe pure nothrow @nogc => fromRes(res, kind);

    /// `false` while a multishot op will post further completions.
    bool isFinal() const @safe pure nothrow @nogc
        => (flags & CompletionFlags.more) == 0;
}

/// Tier-A completion callback: a `@nogc nothrow` function pointer with an
/// explicit context — not a delegate (stored until an arbitrary future
/// completion; dip1000 cannot scope-check that capture, and the
/// function-pointer shape is the `-betterC`/C-ABI floor).
alias OpCallback = void function(void* ctx, ref Completion done) nothrow @nogc;

/// Generates the C-ABI trampoline for a handler taking `(ref State, ref
/// Completion)`. The handler must be nothrow and @nogc. This only removes casts
/// from callers: the state must remain address-stable until terminal completion
/// (or successful detach), including after a cancellation request.
void contextCallback(alias handler, State)(void* context, ref Completion done) nothrow @nogc
{
    handler(*cast(State*) context, done);
}

// ── the op-slot slab (SPEC §4.2–§4.3) ───────────────────────────────────────

/// Slot lifetime states.
///
/// ---
/// free ──submit──▶ armed ──terminal CQE──▶ (callback) ──▶ free
/// armed ──CQE with flags.more──▶ armed              (multishot fan-out)
/// armed ──cancel(), submits──▶ cancelSubmitted ──terminal CQE──▶ (callback) ──▶ free
/// armed ──cancel(), cannot submit──▶ cancelQueued ──retry submits──▶ cancelSubmitted
/// cancelQueued ──terminal CQE wins──▶ unlink ──▶ (callback) ──▶ free
/// any live state ──detach()──▶ same state + detached: callback never runs,
///                                cancellation progress unchanged
/// ---
///
/// Cancellation progress and callback ownership are orthogonal: `detach`
/// clears ownership only, so a detached non-completing read still reaches
/// its terminal CQE (the queued cancel is still submitted for it) and the
/// loop can still drain.
enum OpState : ubyte
{
    free,            /// recyclable
    armed,           /// in flight
    /// Cancel accepted but not yet submittable (reserved slot busy or the
    /// backend full): on the loop's pending set, retried at every drive.
    cancelQueued,
    cancelSubmitted, /// `ASYNC_CANCEL` submitted; terminal CQE still pending
}

/// Why a cancellation reached this op — disambiguates `-ECANCELED` at the
/// fiber tier (SPEC §8.5); recorded here so the slab layout is stable.
enum CancelProvenance : ubyte
{
    none,      /// not cancelled
    explicit_, /// `EventLoop.cancel` / scope interrupt
    deadline,  /// a linked timeout fired
}

version (Posix)
{
    import core.sys.posix.sys.socket : msghdr;

    /// msghdr + iovec storage for the `SENDMSG`/`RECVMSG` lowerings.
    struct MsgOperands
    {
        msghdr hdr;
        iovec iov;
    }
}
else
{
    /// Placeholder until the IOCP backend defines its overlapped storage (M11).
    struct MsgOperands
    {
    }
}

/// Kernel-stable operand storage: anything the submission points at (rather
/// than copies) must live here until the terminal completion — the
/// async-offload rule (SPEC §4.1). One union per slot.
union OperandStore
{
    SockAddr addr;      /// connect / accept peer / datagram address
    KernelTimespec ts;  /// timeout
    MsgOperands msg;    /// sendTo / recvFrom (includes `msg.hdr.msg_name` → `addr`)
    ubyte[8] wake;      /// the waker's drain target (SPEC §5.6) — slab-stable
}

/// One in-flight operation's bookkeeping.
struct OpSlot
{
    OpCallback callback;      /// completion target (tier B stores its trampoline here)
    void* ctx;                /// callback context
    OpState state;            /// lifetime state
    OpKind kind;              /// portable op kind
    OpClass cls;              /// completion routing class
    CancelProvenance provenance; /// why `-ECANCELED`, when it arrives
    ubyte pendingCqes = 1;    /// CQEs before the slot may be released (linked pairs: 2)
    /// Owner gone: the callback never runs and resources recycle silently;
    /// orthogonal to cancellation progress.
    bool detached;
    /// A linked timeout follows the op (`FutexDeadline`): an `-ECANCELED`
    /// no explicit cancellation explains is its expiry.
    bool linkedTimeout;
    /// Drawn on the slots the slab holds back (`OpSlab.hold`).
    bool held;
    uint generation = 1;      /// bumped on release; token must match to resolve
    Buf pinned;               /// keep-alive across the in-flight window
    OperandStore operands;    /// kernel-stable operands
    uint nextFree;            /// intrusive free list
    /// Pending-cancel set links (loop-owned; `uint.max` = unlinked). Kept in
    /// dedicated fields, never `nextFree`, and the loop unlinks a queued
    /// target $(B before) `release` — so natural completion of a queued slot
    /// can never corrupt the set, and a callback may reuse the index at once.
    uint pendPrev = uint.max;
    uint pendNext = uint.max;
    SockAddr peerOut;         /// recvFrom: where the kernel-written address lands
}

/**
Fixed-capacity slot slab, allocated once at loop creation from `Allocator`
(the guideline-§4 generic-library shape: `stateSize` embed, `Mallocator`
default, attributes inferred). Resolution is one indexed load plus a
generation compare; a stale token (recycled slot) never resolves.
*/
struct OpSlab(Allocator = Mallocator)
{
    @disable this(this);

    // The standard state idiom: a monostate allocator costs zero bytes.
    static if (stateSize!Allocator)
        Allocator alloc;
    else
        alias alloc = Allocator.instance;

    /// Allocates `capacity` user slots plus the one reserved internal cancel
    /// slot (index `capacity`, never on the user free list); all-or-nothing.
    IoResult!void initialize(uint capacity) @trusted
    in (_slots is null, "already initialized")
    in (capacity > 0)
    {
        import sparkles.event_horizon.errors : IoErrorStage, ioErr, ioOk;

        auto mem = alloc.makeArray!OpSlot(capacity + 1);
        if (mem is null)
            return ioErr!void(12 /* ENOMEM */, OpKind.none, IoErrorStage.setup,
                "op slab allocation failed");
        _slots = mem.ptr;
        _capacity = capacity;
        _budget = Admission(capacity);
        foreach (i; 0 .. capacity)
            _slots[i].nextFree = i + 1 == capacity ? uint.max : i + 1;
        _slots[capacity].nextFree = uint.max; // reserved: never linked
        _freeHead = 0;
        _reservedActive = false;
        return ioOk();
    }

    /// Frees the slab; every slot must have been released.
    void terminate() @trusted
    in (_slots is null || _budget.inUse == 0, "op slots still in flight")
    in (!_reservedActive, "internal cancel slot still active")
    {
        if (_slots !is null)
            cast(void) alloc.dispose(_slots[0 .. _capacity + 1]);
        _slots = null;
        _capacity = 0;
        _budget = Admission.init;
        _freeHead = uint.max;
    }

    /// A slab with slots still live is leaked: the loop that owned it
    /// was abandoned by a defect, and the kernel may still write into
    /// a slot (SPEC §11).
    ~this() @safe nothrow @nogc
    {
        if (_budget.inUse == 0 && !_reservedActive)
            terminate();
    }

    /// Holds `n` of the slots back for `acquire(…, held: true)`: other
    /// acquisitions leave them free, so a holder's acquisition never finds
    /// the slab exhausted (the fiber parker's parks, fiber-parker.md EFP22).
    void hold(uint n) @safe nothrow @nogc
    in (n <= _capacity && _budget.reservedInUse == 0)
    {
        _budget.reserve(n);
    }

    /// Pops a free slot and arms it; the invalid token (`raw == 0`) when
    /// exhausted (the loop maps that to `ENOBUFS`). A `held` acquisition
    /// draws on the slots `hold` set aside, and the others leave those free.
    OpToken acquire(OpKind kind, OpClass cls, OpCallback cb, void* ctx, bool held = false)
        @trusted nothrow @nogc
    {
        if (_freeHead == uint.max)
            return OpToken.init;
        if (!_budget.tryAcquire(1, held))
            return OpToken.init;
        const idx = _freeHead;
        auto slot = &_slots[idx];
        _freeHead = slot.nextFree;
        slot.held = held;

        slot.callback = cb;
        slot.ctx = ctx;
        slot.state = OpState.armed;
        slot.kind = kind;
        slot.cls = cls;
        slot.provenance = CancelProvenance.none;
        slot.pendingCqes = 1;
        slot.linkedTimeout = false;
        slot.detached = false;
        slot.pendPrev = slot.pendNext = uint.max;
        return OpToken.pack(idx, slot.generation, cls);
    }

    /// Resolves a token to its live slot — user or reserved — `null` on
    /// stale generation or out-of-range index (a recycled slot's late
    /// completion).
    OpSlot* resolve(OpToken t) @trusted nothrow @nogc
    {
        const idx = t.index;
        if (idx > _capacity)
            return null;
        auto slot = &_slots[idx];
        if ((slot.generation & 0xFF_FFFF) != t.generation
            || slot.state == OpState.free)
            return null;
        return slot;
    }

    /// The slot at `index` (live or not); the loop's pending-set walk.
    OpSlot* slotAt(uint index) @trusted nothrow @nogc
    in (index <= _capacity)
        => &_slots[index];

    /// Recycles a user slot: releases any still-pinned buffer, bumps the
    /// generation (skipping 0 on wrap), and pushes it on the free list.
    void release(OpToken t) @trusted nothrow @nogc
    in (t.index < _capacity, "release of the reserved cancel slot")
    {
        auto slot = resolve(t);
        assert(slot !is null, "release of a stale token");
        assert(slot.pendPrev == uint.max && slot.pendNext == uint.max,
            "release of a slot still on the pending-cancel set");
        slot.pinned.release();
        slot.callback = null;
        slot.ctx = null;
        slot.state = OpState.free;
        slot.detached = false;
        const wasHeld = slot.held;
        slot.held = false;
        ++slot.generation;
        if ((slot.generation & 0xFF_FFFF) == 0)
            slot.generation = 1;
        slot.nextFree = _freeHead;
        _freeHead = t.index;
        _budget.release(1, wasHeld);
    }

    // ── the reserved internal cancel slot ────────────────────────────────
    // Index `capacity`, with its own lifecycle: it never touches `nextFree`
    // or `_freeHead`, so it can never leak into the user budget; it keeps
    // its own generation so a late internal CQE cannot match a newer
    // cancellation; and only one internal cancel is ever in flight —
    // cancellation is serialized through it.

    /// Arms the reserved slot for one internal cancel; the invalid token
    /// while it is still active (the caller queues the target instead).
    OpToken acquireCancelSlot() @trusted nothrow @nogc
    {
        if (_reservedActive)
            return OpToken.init;
        auto slot = &_slots[_capacity];
        slot.callback = null;
        slot.ctx = null;
        slot.state = OpState.armed;
        slot.kind = OpKind.cancel;
        slot.cls = OpClass.internal;
        slot.provenance = CancelProvenance.none;
        slot.pendingCqes = 1;
        slot.linkedTimeout = false;
        slot.detached = false;
        slot.pendPrev = slot.pendNext = uint.max;
        _reservedActive = true;
        return OpToken.pack(_capacity, slot.generation, OpClass.internal);
    }

    /// Releases the reserved slot: bumps its generation and marks it idle
    /// — never writes `nextFree` or `_freeHead`.
    void releaseCancelSlot(OpToken t) @trusted nothrow @nogc
    in (t.index == _capacity, "not the reserved cancel slot")
    {
        auto slot = resolve(t);
        assert(slot !is null && _reservedActive, "stale internal cancel token");
        slot.state = OpState.free;
        ++slot.generation;
        if ((slot.generation & 0xFF_FFFF) == 0)
            slot.generation = 1;
        _reservedActive = false;
    }

    /// `true` while an internal cancel occupies the reserved slot.
    bool reservedActive() const @safe pure nothrow @nogc => _reservedActive;

    /// Slots currently armed / cancel-pending / detached — the reserved
    /// slot counts while active (an in-flight internal cancel is work the
    /// loop must still drive), the waker is excluded by the loop.
    uint liveCount() const @safe pure nothrow @nogc
        => _budget.inUse + (_reservedActive ? 1 : 0);

    /// User slots (the admission budget); the reserved slot is not
    /// advertised.
    uint capacity() const @safe pure nothrow @nogc => _capacity;

    /// Slots `hold` set aside, and how many of them are live.
    uint held() const @safe pure nothrow @nogc => _budget.reserved;
    /// ditto
    uint heldLive() const @safe pure nothrow @nogc => _budget.reservedInUse;

private:
    OpSlot* _slots;
    uint _capacity;
    // The user slots' admission budget (SPEC §14.2): the `hold` share is
    // its reserved units. The internal cancel slot is outside it.
    Admission _budget;
    uint _freeHead = uint.max;
    bool _reservedActive;
}

@("op.OpToken.packRoundTrip")
@safe pure nothrow @nogc
unittest
{
    const t = OpToken.pack(7, 0xABCDEF, OpClass.timer);
    assert(t.index == 7);
    assert(t.generation == 0xABCDEF);
    assert(t.cls == OpClass.timer);
    assert(t);
}

@("op.OpToken.generationMask")
@safe pure nothrow @nogc
unittest
{
    // Generations wrap at 24 bits; the class byte must survive untouched.
    const t = OpToken.pack(uint.max, 0x1FF_FFFF, OpClass.internal);
    assert(t.index == uint.max);
    assert(t.generation == 0xFF_FFFF);
    assert(t.cls == OpClass.internal);
}

@("op.OpToken.invalidDefault")
@safe pure nothrow @nogc
unittest
{
    OpToken zero;
    assert(!zero);

    OpHandle none;
    assert(!none);
}

@("op.OpSlab.acquireResolveRelease")
@safe nothrow @nogc
unittest
{
    OpSlab!() slab;
    assert(!slab.initialize(2).hasError);
    assert(slab.capacity == 2);
    assert(slab.liveCount == 0);

    const t = slab.acquire(OpKind.nop, OpClass.user, null, null);
    assert(t);
    assert(t.index == 0 && t.generation == 1 && t.cls == OpClass.user);
    assert(slab.liveCount == 1);

    auto slot = slab.resolve(t);
    assert(slot !is null);
    assert(slot.state == OpState.armed);
    assert(slot.kind == OpKind.nop);

    slab.release(t);
    assert(slab.liveCount == 0);
    assert(slab.resolve(t) is null, "stale token must not resolve");

    // The recycled slot hands out a new generation.
    const t2 = slab.acquire(OpKind.read, OpClass.user, null, null);
    assert(t2.index == 0 && t2.generation == 2);
    slab.release(t2);
}

@("op.OpSlab.exhaustion")
@safe nothrow @nogc
unittest
{
    OpSlab!() slab;
    assert(!slab.initialize(1).hasError);
    const a = slab.acquire(OpKind.nop, OpClass.user, null, null);
    assert(a);
    const b = slab.acquire(OpKind.nop, OpClass.user, null, null);
    assert(!b, "exhausted slab must hand out the invalid token");
    slab.release(a);
    const c = slab.acquire(OpKind.nop, OpClass.user, null, null);
    assert(c);
    slab.release(c);
}

/// The internal cancel slot is outside the user budget: while it is active
/// every user slot can still be acquired, and it counts as live work.
@("op.OpSlab.cancelSlotOutsideBudget")
@safe nothrow @nogc
unittest
{
    OpSlab!() slab;
    assert(!slab.initialize(2).hasError);
    const cancel = slab.acquireCancelSlot();
    assert(cancel);
    const a = slab.acquire(OpKind.nop, OpClass.user, null, null);
    const b = slab.acquire(OpKind.nop, OpClass.user, null, null);
    assert(a && b, "an active internal cancel takes no user slot");
    assert(slab.liveCount == 3);
    slab.release(a);
    slab.release(b);
    slab.releaseCancelSlot(cancel);
    assert(slab.liveCount == 0);
}

@("op.OpSlab.pinnedBufferReleasedOnRelease")
@safe nothrow @nogc
unittest
{
    import sparkles.event_horizon.buffer : BufferPool;

    BufferPool!() pool;
    assert(!BufferPool!().create(pool, 1, 64).hasError);

    OpSlab!() slab;
    assert(!slab.initialize(1).hasError);

    const t = slab.acquire(OpKind.read, OpClass.user, null, null);
    auto slot = slab.resolve(t);
    auto acquired = pool.acquire();
    slot.pinned = move(acquired.value);
    assert(pool.available == 0);

    // Releasing the slot returns the pinned buffer to its pool — the
    // keep-alive invariant's recycling half.
    slab.release(t);
    assert(pool.available == 1);
}
