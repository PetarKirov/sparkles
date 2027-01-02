# Range allocators on recorded traces

A standalone D package that replays four recorded traces (textures, roots,
descriptor slots and a mixed heap; 2.5 million operations) through the
allocators of `sparkles:range-alloc` and through the C++ original's
`RangeAllocator`. The traces, with the digests of their operations and of the
C++ allocator's placements, are the package's own test fixture
([`traces_test.d`](../src/sparkles/range_alloc/traces_test.d)).

It answers two questions:

- **`ral16`**, an executable, checks [RAL16](../../../docs/specs/rhi/range-alloc.md#_4-performance):
  `TlsfHeap` takes at most 0.95 times the C++ allocator's net instructions and at
  most its net time, places every request where it does, and fails no more.
- **The matrix**, `@benchCases` under `sparkles:test-runner`, compares every
  allocator on every trace.

## Build the C++ side

From the repository's root, with a [NoGraphicsAPI](https://github.com/sebbbi/NoGraphicsAPI/tree/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89)
checkout at `ffd9f2ab`. The script builds its `heap_allocator.cpp` and
[`shim.cpp`](./cpp/shim.cpp) with clang, outside this repository:

```bash
libs/range-alloc/bench/cpp/build.sh /tmp/range-alloc-cpp "$REPOS/cpp/NoGraphicsAPI"
export LIBRARY_PATH="/tmp/range-alloc-cpp:$LIBRARY_PATH"
cd libs/range-alloc/bench
```

## Check RAL16

```bash
$SPARKLES_REAL_DUB build -c ral16 -b checked --compiler=ldc2
./build/range-alloc-ral16 --cpu 7   # 0: holds; 1: does not; 3: filtered or shortened
```

`checked` keeps assertions live. The program measures in 15 processes, one after
another on the CPU it is given (`--processes` sets how many, before the first
starts), and prints the ratios of each. In each, a net
figure is the median of seven replays less the median of the same language's
loop over no allocator. The instructions are the same in every process, and each
process must meet the bound on them. The time depends on which physical pages a
process is given, so it is judged by the median over the processes; the range
is printed beside it. Fewer than 15 processes, or not every trace, verifies
nothing and exits with 3.

[`results/ral16.txt`](./results/ral16.txt) records five runs in a row.

## Run the matrix

```bash
SPARKLES_DUB_PASSTHROUGH=1 dub test -b bench --compiler=ldc2 -- --bench
SPARKLES_DUB_PASSTHROUGH=1 dub test -b bench --compiler=ldc2 -c unittest-cpp -- --bench
```

The second adds the C++ allocator and needs its library. Without `--bench` it
checks that the recorded digests are what the C++ allocator does today.
