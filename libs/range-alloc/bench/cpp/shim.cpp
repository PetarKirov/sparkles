// The C++ original's offset allocator behind `extern "C"`, for the D side:
// the allocator itself, and a replay loop compiled with it, so that no call
// across the language border is in what RAL16 measures.
#include <cstddef>
#include <cstdint>
#include <vector>

// RangeAllocator is private (TextureAllocator is its friend); the benchmark
// reaches it the blunt way.
#define private public
#include <NoGraphicsAPIUtility/heap_allocator.hpp>
#undef private

using Ranges = gpu::HeapAllocator::RangeAllocator;
using Range = gpu::HeapAllocator::Range;

// `sparkles.range_alloc.traces_test.Op`.
struct Op
{
    uint32_t idAndKind, padding;
    uint64_t size;
};
static_assert(sizeof(Op) == 16);

// Whether every id is below `ids`, allocated once, and freed at most once,
// after its allocation: the replay indexes its arrays by them, unchecked.
static bool fit(const Op* ops, uint64_t count, uint32_t ids)
{
    std::vector<uint8_t> state(ids); // 0 unborn, 1 live, 2 freed
    for (uint64_t k = 0; k < count; ++k)
    {
        const uint32_t id = ops[k].idAndKind & 0x7fffffffu;
        const bool isFree = (ops[k].idAndKind & 0x80000000u) != 0;
        if (id >= ids || state[id] != (isFree ? 1 : 0))
            return false;
        state[id] = isFree ? 2 : 1;
    }
    return true;
}

// The loop `replay.d`'s `loop` mirrors: an indexed store of the handle, of
// whether there is one, and of the offset, and a failure count.
template <class A, class Allocate, class Free>
static uint64_t loop(A& ranges, const Op* ops, uint64_t count, uint64_t granule, uint32_t* tokens, char* ok,
    uint64_t* offsets, void (*start)(void*), void (*stop)(void*), void* context, Allocate allocate, Free free)
{
    uint64_t failures = 0;
    size_t allocations = 0;
    start(context);
    for (uint64_t k = 0; k < count; ++k)
    {
        const Op op = ops[k];
        const uint32_t id = op.idAndKind & 0x7fffffffu;
        if (op.idAndKind & 0x80000000u)
        {
            if (ok[id])
                free(ranges, tokens[id]);
        }
        else
        {
            const Range r = allocate(ranges, op.size);
            const bool got = r.offset != gpu::HeapAllocator::unused_node;
            ok[id] = got;
            tokens[id] = r.token;
            offsets[allocations++] = got ? uint64_t{r.offset} * granule : ~uint64_t{0};
            failures += !got;
        }
    }
    // The stores are the loop's work: nothing may drop them as dead.
    asm volatile("" : : "r"(ok), "r"(tokens), "r"(offsets), "r"(failures) : "memory");
    stop(context);
    return failures;
}

extern "C" {

// One replay, between `start` and `stop`, through the allocator or (`empty`)
// through none; each allocation's offset in `offsets`. The failures, or ~0 for
// a trace whose ids would index past the arrays.
uint64_t range_alloc_cpp_replay(const Op* ops, uint64_t count, uint32_t ids, uint64_t capacity, uint64_t granule,
    uint32_t maxAllocations, bool empty, uint64_t* offsets, void (*start)(void*), void (*stop)(void*), void* context)
{
    if (!fit(ops, count, ids))
        return ~uint64_t{0};
    std::vector<uint32_t> tokens(ids);
    std::vector<char> ok(ids);
    if (empty)
    {
        int none = 0;
        return loop(none, ops, count, granule, tokens.data(), ok.data(), offsets, start, stop, context,
            [](int&, uint64_t) { return Range{.offset = 0, .token = 0}; }, [](int&, uint32_t) {});
    }
    Ranges ranges(capacity, maxAllocations, granule);
    return loop(ranges, ops, count, granule, tokens.data(), ok.data(), offsets, start, stop, context,
        [](Ranges& r, uint64_t size) { return r.allocate(size); }, [](Ranges& r, uint32_t token) { r.free(token); });
}

} // extern "C"
