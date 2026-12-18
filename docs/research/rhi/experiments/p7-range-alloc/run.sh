#!/usr/bin/env bash
# P7: build and run the range allocators' tests and benchmark.
#
#   ./run.sh test        the unit, property, matrix and equivalence tests (dub -b unittest)
#   ./run.sh bench [N]   traces -> C++ RangeAllocator -> every D allocator, median of N runs (7);
#                        exits nonzero unless RAL16 holds (p7-bench --verify; 3: runs other than 7)
#   ./run.sh traces      what each trace asks for (sizes, lifetimes, peak occupancy)
#   ./run.sh matrix      print the capability matrix
#
# The benchmark runs pinned to CPU $P7_CPU (7 by default) and prints the load
# average before and after: the instruction counts do not depend on it, the
# times and cycles do.
#
# Run it inside the repository's dev shell. Heavy steps go through
# `ci host-run` (the shared memory slice).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
cd "$here"
dub_build() { ci host-run --mem 6G --name p7 -- env SPARKLES_DUB_PASSTHROUGH=1 dub build "$@" --compiler=ldc2 --skip-registry=all -q; }
case "${1:-test}" in
test)
    dub_build -c unittest -b unittest
    ./build/p7-range-alloc-test-unittest ;;
matrix)
    dub_build -c bench -b bench-exe
    ./build/p7-bench --matrix ;;
bench)
    runs=${2:-7}
    cpu=${P7_CPU:-7}
    dub_build -c bench -b bench-exe
    ./bench_cpp/build.sh >/dev/null
    ./build/p7-bench --write-traces traces
    echo "# load average before: $(cut -d' ' -f1-3 /proc/loadavg); pinned to CPU $cpu"
    taskset -c "$cpu" ./bench_cpp/build/bench traces "$runs"
    status=0
    taskset -c "$cpu" ./build/p7-bench --replay traces --runs "$runs" --verify || status=$?
    echo "# load average after: $(cut -d' ' -f1-3 /proc/loadavg)"
    exit "$status" ;;
traces)
    dub_build -c bench -b bench-exe
    ./build/p7-bench --characterise ;;
*) echo "usage: $0 <test|matrix|traces|bench [runs]>" >&2; exit 2 ;;
esac
