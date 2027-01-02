/**
Time and hardware counters around a replay: user-space instructions, cycles,
L1d read misses and last-level cache misses, from `perf_event_open(2)` with no
`perf` process, so they cover the loop alone. Both languages' loops start and
stop the same meter.

Instructions are what the machine's load cannot distort; time, cycles and
misses move with it.
*/
module sparkles.range_alloc_bench.meter;

import core.sys.posix.sys.ioctl : ioctl;
import core.sys.posix.unistd : closeDescriptor = close, readDescriptor = read;
import core.time : MonoTime;

private extern (C) long syscall(long number, ...) nothrow @nogc;

version (X86_64)
    private enum long sysPerfEventOpen = 298;
else version (AArch64)
    private enum long sysPerfEventOpen = 241;
else
    static assert(0, "perf_event_open's number on this architecture");

private struct Attr
{
    uint type, size;
    ulong config, samplePeriod, sampleType, readFormat;
    ulong flags; // bit 0 disabled, bit 5 exclude_kernel, bit 6 exclude_hv
    ubyte[128 - 48] rest;
}

static assert(Attr.sizeof == 128);

/// What one replay cost, in all.
struct Reading
{
    double ns = 0;
    double instructions = 0, cycles = 0, l1dMisses = 0, llcMisses = 0;
    /// Whether the instruction counter was opened, started, stopped and read
    /// whole, and counted something: what RAL16's verdict needs of every run.
    bool instructionsOk;
}

/// A clock and four counters on the calling thread.
struct Meter
{
    private
    {
        int[4] fds = [-1, -1, -1, -1];
        bool ok;
        MonoTime from;
        Reading reading;
    }

    @disable this(this);

    /// Opens the counters that can be opened.
    void open() nothrow @nogc
    {
        // Instructions, cycles, L1d read misses, last-level cache misses.
        static immutable uint[4] types = [0, 0, 3, 0];
        static immutable ulong[4] configs = [1, 0, 0 | (0 << 8) | (1 << 16), 3];
        foreach (i, ref fd; fds)
        {
            Attr a;
            a.type = types[i];
            a.size = Attr.sizeof;
            a.config = configs[i];
            a.flags = 1 | (1 << 5) | (1 << 6);
            fd = cast(int) syscall(sysPerfEventOpen, &a, 0, -1, -1, 0UL);
        }
    }

    ~this() nothrow @nogc
    {
        foreach (fd; fds)
            if (fd >= 0)
                closeDescriptor(fd);
    }

    /// Resets and starts everything.
    void start() nothrow @nogc
    {
        ok = fds[0] >= 0;
        foreach (i, fd; fds)
            if (fd >= 0 && (ioctl(fd, 0x2403, 0) != 0 || ioctl(fd, 0x2400, 0) != 0) && i == 0)
                ok = false;
        from = MonoTime.currTime;
    }

    /// Stops everything and reads it.
    void stop() nothrow @nogc
    {
        const to = MonoTime.currTime;
        ulong[4] v;
        foreach (i, fd; fds)
            if (fd >= 0)
            {
                const read = ioctl(fd, 0x2401, 0) == 0 && readDescriptor(fd, &v[i], ulong.sizeof) == ulong.sizeof;
                if (!read)
                    v[i] = 0;
                if (!read && i == 0)
                    ok = false;
            }
        reading = Reading(double((to - from).total!"nsecs"), v[0], v[1], v[2], v[3], ok && v[0] != 0);
    }

    /// The last replay's.
    Reading last() const nothrow @nogc => reading;
}
