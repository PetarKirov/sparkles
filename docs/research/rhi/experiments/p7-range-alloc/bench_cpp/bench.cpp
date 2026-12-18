// P7: the C++ original's offset allocator on P7's traces (see ../src/bench.d for
// the format). It replays each trace through HeapAllocator::RangeAllocator — the
// allocator under HeapAllocator (16-byte granule) and TextureAllocator (the
// texture heap's alignment as granule) — with the trace's granule, and writes
// NAME.cpp.offsets (one uint64 per allocation, ~0 when it failed) and
// NAME.cpp.time (medians over the runs, per operation: ns, instructions,
// cycles, L1d misses, LLC misses; then the number of runs, and 1 when every
// run's instruction count was read, 0 otherwise), and
// NAME.cpp.harness, the same for the loop over no allocator.
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include <linux/perf_event.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <unistd.h>

// RangeAllocator is private (TextureAllocator is its friend); the benchmark
// reaches it the blunt way.
#define private public
#include <NoGraphicsAPIUtility/heap_allocator.hpp>
#undef private

struct Header
{
    char magic[8];
    uint64_t capacity, granule;
    uint32_t maxAllocations, ids;
    uint64_t ops;
};
static_assert(sizeof(Header) == 40);

struct Op
{
    uint32_t idAndKind, padding;
    uint64_t size;
};
static_assert(sizeof(Op) == 16);

// The counters ../src/bench_counters.d reads, the same way: user-space
// instructions, cycles, L1d read misses, last-level cache misses.
struct Counters
{
    int fds[4] = {-1, -1, -1, -1};
    // Whether the instruction counter was opened, started, stopped and read
    // whole since the last `start`, with a nonzero count: what RAL16 needs.
    bool instructionsOk = false;

    Counters()
    {
        const uint32_t types[4] = {PERF_TYPE_HARDWARE, PERF_TYPE_HARDWARE, PERF_TYPE_HW_CACHE, PERF_TYPE_HARDWARE};
        const uint64_t configs[4] = {
            PERF_COUNT_HW_INSTRUCTIONS, PERF_COUNT_HW_CPU_CYCLES,
            PERF_COUNT_HW_CACHE_L1D | (PERF_COUNT_HW_CACHE_OP_READ << 8) | (PERF_COUNT_HW_CACHE_RESULT_MISS << 16),
            PERF_COUNT_HW_CACHE_MISSES};
        for (int i = 0; i < 4; ++i)
        {
            perf_event_attr a{};
            a.type = types[i];
            a.size = sizeof a;
            a.config = configs[i];
            a.disabled = 1;
            a.exclude_kernel = 1;
            a.exclude_hv = 1;
            fds[i] = int(syscall(SYS_perf_event_open, &a, 0, -1, -1, 0UL));
        }
    }
    ~Counters()
    {
        for (int fd : fds)
            if (fd >= 0)
                close(fd);
    }
    void start()
    {
        instructionsOk = fds[0] >= 0;
        for (int i = 0; i < 4; ++i)
            if (fds[i] >= 0)
            {
                const bool ok = ioctl(fds[i], PERF_EVENT_IOC_RESET, 0) == 0
                    && ioctl(fds[i], PERF_EVENT_IOC_ENABLE, 0) == 0;
                if (i == 0 && !ok)
                    instructionsOk = false;
            }
    }
    void stop(uint64_t (&v)[4])
    {
        for (int i = 0; i < 4; ++i)
        {
            v[i] = 0;
            if (fds[i] >= 0)
            {
                const bool ok = ioctl(fds[i], PERF_EVENT_IOC_DISABLE, 0) == 0
                    && read(fds[i], &v[i], sizeof v[i]) == sizeof v[i];
                if (!ok)
                    v[i] = 0;
                if (i == 0 && !ok)
                    instructionsOk = false;
            }
        }
        if (v[0] == 0)
            instructionsOk = false;
    }
};

static double median(std::vector<double> v)
{
    std::sort(v.begin(), v.end());
    return v[v.size() / 2];
}

static std::vector<char> readFile(const std::string& path)
{
    std::vector<char> bytes;
    FILE* f = fopen(path.c_str(), "rb");
    if (!f)
        return bytes;
    fseek(f, 0, SEEK_END);
    bytes.resize(ftell(f));
    fseek(f, 0, SEEK_SET);
    const size_t got = fread(bytes.data(), 1, bytes.size(), f);
    fclose(f);
    // A trace must be whole: its magic, and exactly the operations its
    // header counts. Anything else reads as no trace.
    Header h;
    if (got != bytes.size() || bytes.size() < sizeof h)
        return {};
    memcpy(&h, bytes.data(), sizeof h);
    if (memcmp(h.magic, "P7TRACE1", 8) != 0 || (bytes.size() - sizeof h) % sizeof(Op) != 0
        || (bytes.size() - sizeof h) / sizeof(Op) != h.ops)
        return {};
    // A header the replay can trust: a space, a power-of-two granule, a cap,
    // and every operation's id within the arrays the replay indexes unchecked.
    if (h.capacity == 0 || h.granule == 0 || (h.granule & (h.granule - 1)) != 0 || h.maxAllocations == 0)
        return {};
    // Each id allocated at most once and freed at most once, after its
    // allocation: so the allocations fit the `ids` offsets the replay stores
    // through unchecked pointers.
    std::vector<uint8_t> state(h.ids); // 0 unborn, 1 live, 2 freed
    for (uint64_t k = 0; k < h.ops; ++k)
    {
        Op op;
        memcpy(&op, bytes.data() + sizeof h + k * sizeof(Op), sizeof op);
        const uint32_t id = op.idAndKind & 0x7fffffffu;
        if (id >= h.ids)
            return {};
        const bool isFree = (op.idAndKind & 0x80000000u) != 0;
        if (state[id] != (isFree ? 1 : 0))
            return {};
        state[id] = isFree ? 2 : 1;
    }
    return bytes;
}

int main(int argc, char** argv)
{
    if (argc < 2)
    {
        fprintf(stderr, "usage: bench DIR [runs] [names...]\n");
        return 2;
    }
    const std::string dir = argv[1];
    const int runs = argc > 2 ? atoi(argv[2]) : 7;
    if (runs < 1)
    {
        fprintf(stderr, "bench: runs must be at least 1\n");
        return 2;
    }
    std::vector<std::string> names;
    for (int i = 3; i < argc; ++i)
        names.push_back(argv[i]);
    if (names.empty())
        names = {"textures", "roots", "slots", "mixed"};

    using Ranges = gpu::HeapAllocator::RangeAllocator;
    for (const std::string& name : names)
    {
        const std::vector<char> bytes = readFile(dir + "/" + name + ".trace");
        if (bytes.size() < sizeof(Header))
        {
            fprintf(stderr, "%s: no whole trace\n", name.c_str());
            return 1;
        }
        Header h;
        memcpy(&h, bytes.data(), sizeof h);
        const Op* ops = reinterpret_cast<const Op*>(bytes.data() + sizeof h);

        std::vector<uint32_t> tokens(h.ids);
        std::vector<char> ok(h.ids);
        std::vector<uint64_t> offsets;
        offsets.reserve(h.ids);
        Counters counters;

        // The same loop over the allocator (Real) or over nothing (the
        // harness's own cost, which ../src/bench.d measures too).
        auto replay = [&](auto make, auto allocate, auto free, double (&med)[6]) {
            std::vector<double> times, counts[4];
            bool instructionsOk = true;
            for (int run = 0; run < runs; ++run)
            {
                auto ranges = make();
                std::fill(ok.begin(), ok.end(), 0);
                offsets.assign(h.ids, 0);
                // The same work per operation as ../src/bench.d's loop: an
                // indexed store of the offset, a failure count, raw pointers.
                char* okp = ok.data();
                uint32_t* tp = tokens.data();
                uint64_t* offp = offsets.data();
                const uint64_t granule = h.granule;
                size_t allocations = 0;
                uint64_t failures = 0;
                counters.start();
                const auto t0 = std::chrono::steady_clock::now();
                for (uint64_t k = 0; k < h.ops; ++k)
                {
                    const Op op = ops[k];
                    const uint32_t id = op.idAndKind & 0x7fffffffu;
                    if (op.idAndKind & 0x80000000u)
                    {
                        if (okp[id])
                            free(ranges, tp[id]);
                    }
                    else
                    {
                        const gpu::HeapAllocator::Range r = allocate(ranges, op.size);
                        const bool got = r.offset != gpu::HeapAllocator::unused_node;
                        okp[id] = got;
                        tp[id] = r.token;
                        offp[allocations++] = got ? uint64_t{r.offset} * granule : ~uint64_t{0};
                        failures += !got;
                    }
                }
                const auto t1 = std::chrono::steady_clock::now();
                offsets.resize(allocations);
                asm volatile("" : : "r"(failures));
                // The stores are the loop's work: nothing reads `ok` or the
                // tokens before the next run's `fill`, so without this the
                // compiler could drop them from the empty loop as dead.
                asm volatile("" : : "r"(okp), "r"(tp), "r"(offp) : "memory");
                uint64_t v[4];
                counters.stop(v);
                instructionsOk &= counters.instructionsOk;
                for (int i = 0; i < 4; ++i)
                    counts[i].push_back(double(v[i]) / double(h.ops));
                times.push_back(std::chrono::duration<double, std::nano>(t1 - t0).count() / double(h.ops));
            }
            med[0] = median(times);
            for (int i = 0; i < 4; ++i)
                med[i + 1] = median(counts[i]);
            med[5] = instructionsOk ? 1 : 0; // every run's instruction count read
        };
        double harness[6], real[6];
        replay([] { return 0; },
            [](int&, uint64_t) { return gpu::HeapAllocator::Range{.offset = 0, .token = 0}; },
            [](int&, uint32_t) {}, harness);
        replay([&] { return Ranges(h.capacity, h.maxAllocations, h.granule); },
            [](Ranges& r, uint64_t size) { return r.allocate(size); },
            [](Ranges& r, uint32_t token) { r.free(token); }, real);
        const double ns = real[0];

        // Full precision (`%.17g` round-trips a double): the D side computes
        // the net figures from these, as it does from its own unrounded ones.
        // A file that cannot be written whole fails the run.
        bool written = true;
        FILE* f = fopen((dir + "/" + name + ".cpp.offsets").c_str(), "wb");
        written &= f && fwrite(offsets.data(), sizeof(uint64_t), offsets.size(), f) == offsets.size();
        written &= f && fclose(f) == 0;
        f = fopen((dir + "/" + name + ".cpp.time").c_str(), "wb");
        written &= f && fprintf(f, "%.17g %.17g %.17g %.17g %.17g %d %d", ns, real[1], real[2], real[3], real[4], runs,
                    int(real[5])) > 0;
        written &= f && fclose(f) == 0;
        f = fopen((dir + "/" + name + ".cpp.harness").c_str(), "wb");
        written &= f
            && fprintf(f, "%.17g %.17g %.17g %.17g %.17g %d %d", harness[0], harness[1], harness[2], harness[3],
                    harness[4], runs, int(harness[5]))
                > 0;
        written &= f && fclose(f) == 0;
        if (!written)
        {
            fprintf(stderr, "%s: cannot write the results to %s\n", name.c_str(), dir.c_str());
            return 1;
        }
        printf("%-9s C++ RangeAllocator %8.1f ns/op %8.1f instr/op (harness %.1f ns, %.1f instr)\n", name.c_str(),
            ns, real[1], harness[0], harness[1]);
    }
    return 0;
}
