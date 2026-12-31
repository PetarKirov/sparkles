/**
 * What the programs in `docs/research/http/io-experiments` share.
 *
 * The measurement rule: one thread, pinned to one CPU, plays both ends of every
 * connection, so the wall clock counts everything the transfer costs. A CPU-time
 * clock would not: this repository's hosts run `CONFIG_IRQ_TIME_ACCOUNTING=y`,
 * which charges the loopback receive path (a softirq) to no thread.
 */
module io_lab;

import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.stdc.errno : errno;
import core.stdc.stdio : printf;
import core.stdc.string : strerror;
import core.sys.linux.sched : cpu_set_t, sched_setaffinity;
import core.sys.posix.arpa.inet : htonl;
import core.sys.posix.netinet.in_ : INADDR_LOOPBACK, sockaddr_in;
import core.sys.posix.sys.mman;
import core.sys.posix.sys.socket;
import core.time : MonoTime;

import sparkles.event_horizon.sys.uring;

@system nothrow @nogc:

private extern (C) int sched_getcpu();
private extern (C) long syscall(long number, ...);

/// Pins the calling thread to the CPU it is running on.
void pinHere()
{
    cpu_set_t set;
    const cpu = sched_getcpu();
    if (cpu < 0 || cpu >= 8 * set.sizeof)
        return;
    (cast(ubyte*) &set)[cpu / 8] |= 1 << (cpu % 8);
    cast(void) sched_setaffinity(0, set.sizeof, &set);
}

/// Page-aligned, touched memory that lives as long as the process.
ubyte[] pages(size_t bytes)
{
    auto p = mmap(null, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(p != MAP_FAILED);
    auto m = (cast(ubyte*) p)[0 .. bytes];
    foreach (i, ref b; m)
        b = pattern(i);
    return m;
}

/// The payload every transfer checks.
ubyte pattern(size_t i) @safe pure => cast(ubyte) (i * 7 + (i >> 12));

/// The text of a negative result.
const(char)* why(int res) => strerror(res < 0 ? -res : res);

/// A loopback address with a port the kernel picks.
sockaddr_in loopback(ushort portBe = 0)
{
    sockaddr_in a;
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    a.sin_port = portBe;
    return a;
}

/// Binds `fd` to a free loopback port and returns the address.
sockaddr_in bindLoopback(int fd)
{
    auto a = loopback();
    socklen_t len = a.sizeof;
    const ok = bind(fd, cast(sockaddr*) &a, a.sizeof) == 0 && getsockname(fd, cast(sockaddr*) &a, &len) == 0;
    assert(ok);
    return a;
}

/// A connected TCP pair on loopback, `TCP_NODELAY` on both ends.
struct TcpPair
{
    @system nothrow @nogc:

    int client = -1, server = -1;

    static TcpPair open()
    {
        TcpPair p;
        const l = socket(AF_INET, SOCK_STREAM, 0);
        auto a = bindLoopback(l);
        cast(void) listen(l, 1);
        p.client = socket(AF_INET, SOCK_STREAM, 0);
        const c = connect(p.client, cast(sockaddr*) &a, a.sizeof);
        p.server = accept(l, null, null);
        assert(c == 0 && p.server >= 0);
        closeFd(l);
        setInt(p.client, 6, 1, 1);
        setInt(p.server, 6, 1, 1);
        return p;
    }

    void close()
    {
        closeFd(client);
        closeFd(server);
    }
}

void closeFd(int fd)
{
    static import core.sys.posix.unistd;

    core.sys.posix.unistd.close(fd);
}

/// `setsockopt` with an `int`; 0 or the errno.
int setInt(int fd, int level, int name, int value)
    => setsockopt(fd, level, name, &value, value.sizeof) == 0 ? 0 : errno;

/// Opens a ring; false after printing why not.
bool openRing(ref Uring io, uint entries, SetupFlags flags)
{
    const r = io.setup(entries, flags);
    if (r < 0)
        printf("SKIP: io_uring_setup: %s\n", why(r));
    return r >= 0;
}

/// `recv`/`send` without waiting; `core.sys.posix` does not declare it.
enum MSG_DONTWAIT = 0x40;

/// The flags of `event-horizon`'s exclusive loop mode.
enum exclusive = SetupFlags.SINGLE_ISSUER | SetupFlags.DEFER_TASKRUN | SetupFlags.COOP_TASKRUN;

/// A completion, copied out of the ring.
struct Cqe
{
    @safe pure nothrow @nogc:

    ulong tag;
    int res;
    uint flags;
    ulong[2] big; /// the second half, on a `CQE32` ring

    bool more() const => (flags & CQEFlags.MORE) != 0;
    bool notif() const => (flags & CQEFlags.NOTIF) != 0;
    bool hasBuffer() const => (flags & CQEFlags.BUFFER) != 0;
    ushort bufferId() const => cast(ushort) (flags >> 16);
}

/// Takes one completion if there is one.
bool poll(ref Uring io, out Cqe c, bool big = false)
{
    if (io.empty)
        return false;
    const e = &io.front();
    c = Cqe(e.user_data, e.res, e.flags);
    if (big)
        c.big = (cast(const(ulong)*) (e + 1))[0 .. 2];
    io.popFront();
    return true;
}

/// Submits what is queued, runs deferred work, and waits up to `ms` for one.
bool await(ref Uring io, out Cqe c, int ms = 200, bool big = false)
{
    if (io.capacity == io.params.sq_entries && poll(io, c, big))
        return true;
    KernelTimespec ts = {tv_nsec: ms * 1_000_000L};
    io_uring_getevents_arg arg = {ts: cast(ulong) &ts};
    cast(void) io.submitAndWait(1, &arg);
    return poll(io, c, big);
}

/// A provided buffer ring (`IORING_REGISTER_PBUF_RING`).
struct BufferRing
{
    @system nothrow @nogc:

    io_uring_buf* ring;
    ubyte[] store;
    uint size, entries;
    ushort group, tail;

    int open(ref Uring io, ushort group_, uint entries_, uint size_, uint flags = 0)
    {
        group = group_;
        entries = entries_;
        size = size_;
        ring = cast(io_uring_buf*) pages(io_uring_buf.sizeof * entries).ptr;
        ring[0 .. entries] = io_uring_buf.init;
        store = pages(cast(size_t) entries * size);
        io_uring_buf_reg reg = {ring_addr: cast(ulong) ring, ring_entries: entries, bgid: group};
        const r = io.registerBufRing(reg, flags);
        if (r == 0)
            foreach (i; 0 .. entries)
                give(cast(ushort) i);
        return r;
    }

    ubyte[] at(ushort id) => store[cast(size_t) id * size .. (cast(size_t) id + 1) * size];

    /// Hands buffer `id` back to the kernel.
    void give(ushort id)
    {
        auto slot = &ring[tail & (entries - 1)];
        slot.addr = cast(ulong) at(id).ptr;
        slot.len = size;
        slot.bid = id;
        ++tail;
        atomicStore!(MemoryOrder.rel)(ring[0].resv, tail);
    }
}

/// The ring flags zero-copy receive requires, on top of the exclusive ones.
enum zcRing = exclusive | SetupFlags.CQE32;
enum ulong offsetMask = ~IORING_ZCRX_AREA_MASK;

/// A registered receive queue: the area payloads land in, and the queue that
/// hands them back.
struct ReceiveQueue
{
    @system nothrow @nogc:

    ubyte[] area, region;
    io_uring_zcrx_ifq_reg reg;
    io_uring_zcrx_area_reg areaReg;
    io_uring_region_desc desc;
    uint tail;
    uint held; /// completions whose buffer we have not given back

    int open(ref Uring io, uint flags, uint device, uint queue, uint entries, size_t areaBytes) return
    {
        area = pages(areaBytes);
        region = pages((entries * io_uring_zcrx_rqe.sizeof + 2 * 4096 - 1) & ~4095UL);
        region[] = 0;
        areaReg = io_uring_zcrx_area_reg(cast(ulong) area.ptr, area.length);
        desc.user_addr = cast(ulong) region.ptr;
        desc.size = region.length;
        desc.flags = IORING_MEM_REGION_TYPE_USER;
        reg.if_idx = device;
        reg.if_rxq = queue;
        reg.rq_entries = entries;
        reg.flags = flags;
        reg.area_ptr = cast(ulong) &areaReg;
        reg.region_ptr = cast(ulong) &desc;
        return io.registerIfq(reg);
    }

    /// The bytes a data completion names. They are ours until `give`.
    ubyte[] lease(in Cqe c)
    {
        ++held;
        return area[cast(size_t) (c.big[0] & offsetMask) .. $][0 .. c.res];
    }

    /// Puts the buffer of completion `c` on the refill queue: one store, no call.
    void give(in Cqe c)
    {
        auto entries = cast(io_uring_zcrx_rqe*) (region.ptr + reg.offsets.rqes);
        const slot = tail & (reg.rq_entries - 1);
        entries[slot] = io_uring_zcrx_rqe((c.big[0] & offsetMask) | areaReg.rq_area_token, c.res);
        ++tail;
        atomicStore!(MemoryOrder.rel)(*cast(uint*) (region.ptr + reg.offsets.tail), tail);
        --held;
    }

    /// Entries given back that the kernel has not looked at.
    uint unread() => tail - atomicLoad(*cast(uint*) (region.ptr + reg.offsets.head));

    int control(ref Uring io, ref zcrx_ctrl c)
    {
        c.zcrx_id = reg.zcrx_id;
        return syscall(427, io.fd, 36 /* IORING_REGISTER_ZCRX_CTRL */, &c, 0) < 0 ? -errno : 0;
    }
}

/// Submits a `RECV_ZC`; `limit` ends it after that many bytes.
void armZeroCopy(ref Uring io, int fd, uint queueId, ulong tag, uint limit = 0, bool multishot = true)
{
    auto e = &io.next();
    (*e).prepRecvZc(fd, limit, MsgFlags.NONE, queueId);
    if (multishot)
        e.ioprio |= IORING_RECV_MULTISHOT; // the only mode the kernel accepts
    e.user_data = tag;
}

/// The smallest and the middle of several runs, in nanoseconds.
struct Timing
{
    double best = 0, median = 0;
}

/// Runs `task` `rounds` times.
Timing measure(scope void delegate() nothrow @nogc task, uint rounds = 7)
{
    double[32] t = void;
    foreach (r; 0 .. rounds)
    {
        const start = MonoTime.currTime;
        task();
        t[r] = (MonoTime.currTime - start).total!"nsecs";
        for (auto i = r; i > 0 && t[i - 1] > t[i]; --i)
        {
            const x = t[i];
            t[i] = t[i - 1];
            t[i - 1] = x;
        }
    }
    return Timing(t[0], t[rounds / 2]);
}
