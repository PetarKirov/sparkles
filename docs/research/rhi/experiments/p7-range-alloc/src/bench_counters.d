/**
Hardware counters around a measured loop, for `p7-bench`: user-space
instructions, cycles, L1d read misses and last-level cache misses, read with
`perf_event_open(2)` (no `perf` process, so the counts cover the replay loop
alone). The same counters are read the same way by `bench_cpp/bench.cpp`.

Instructions are the measure the machine's load cannot distort: they do not
change with the other work on the machine. Cycles and misses do.
*/
module bench_counters;

import core.sys.posix.sys.ioctl : ioctl;
import core.sys.posix.unistd : close, read;

private extern (C) long syscall(long number, ...) nothrow @nogc;

private enum long sysPerfEventOpen = 298; // x86_64
private enum : uint
{
    typeHardware = 0,
    typeHwCache = 3,
}

private enum : ulong
{
    hwCycles = 0,
    hwInstructions = 1,
    hwCacheMisses = 3,
    l1dReadMiss = 0 | (0 << 8) | (1 << 16),
}

private enum : ulong
{
    iocEnable = 0x2400,
    iocDisable = 0x2401,
    iocReset = 0x2403,
}

private struct Attr
{
    uint type, size;
    ulong config, samplePeriod, sampleType, readFormat;
    ulong flags; // bit 0 disabled, bit 5 exclude_kernel, bit 6 exclude_hv
    ubyte[128 - 48] rest;
}

static assert(Attr.sizeof == 128);

/// What the counters read over one measured interval.
struct Counts
{
    ulong instructions, cycles, l1dMisses, llcMisses;
    /// Whether the instruction counter was started, stopped and read whole,
    /// and counted something: what RAL16's verdict needs of every run.
    bool instructionsOk;
}

/// Four counters on the calling thread; `valid` is `false` where
/// `perf_event_open` is refused (the counts then stay 0).
struct Counters
{
    private int[4] fds = [-1, -1, -1, -1];
    private bool startedOk_;

    /// Opens the counters (disabled).
    static Counters open() @trusted nothrow @nogc
    {
        Counters c;
        static immutable uint[4] types = [typeHardware, typeHardware, typeHwCache, typeHardware];
        static immutable ulong[4] configs = [hwInstructions, hwCycles, l1dReadMiss, hwCacheMisses];
        foreach (i; 0 .. 4)
        {
            Attr a;
            a.type = types[i];
            a.size = Attr.sizeof;
            a.config = configs[i];
            a.flags = 1 | (1 << 5) | (1 << 6);
            c.fds[i] = cast(int) syscall(sysPerfEventOpen, &a, 0, -1, -1, 0UL);
        }
        return c;
    }

    /// Whether the instruction counter opened.
    bool valid() const @safe pure nothrow @nogc => fds[0] >= 0;

    /// Resets and starts every counter.
    void start() @trusted nothrow @nogc
    {
        startedOk_ = fds[0] >= 0;
        foreach (i, fd; fds)
            if (fd >= 0)
            {
                const ok = ioctl(fd, iocReset, 0) == 0 && ioctl(fd, iocEnable, 0) == 0;
                if (i == 0 && !ok)
                    startedOk_ = false;
            }
    }

    /// Stops every counter and reads it.
    Counts stop() @trusted nothrow @nogc
    {
        ulong[4] v;
        bool instructionsOk = startedOk_;
        foreach (i, fd; fds)
            if (fd >= 0)
            {
                const ok = ioctl(fd, iocDisable, 0) == 0 && read(fd, &v[i], ulong.sizeof) == ulong.sizeof;
                if (!ok)
                    v[i] = 0;
                if (i == 0 && !ok)
                    instructionsOk = false;
            }
        return Counts(v[0], v[1], v[2], v[3], instructionsOk && v[0] != 0);
    }

    /// Closes the counters.
    void close() @trusted nothrow @nogc
    {
        foreach (ref fd; fds)
            if (fd >= 0)
            {
                .close(fd);
                fd = -1;
            }
    }
}
