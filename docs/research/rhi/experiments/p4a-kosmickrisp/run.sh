#!/usr/bin/env bash
# P4a: P1's tests and benchmark and P2's painter on macOS through Vulkan on
# Metal, with the descriptor heaps emulated by descriptor indexing
# (NGA_HEAP_EMULATION=1, ../p1-nga-port/src/nga/vulkan/emulation.d). Run on
# the Mac, inside the repository's dev shell (`nix develop`), from anywhere.
#
#   ./run.sh <kk|mvk> test              P1's tests on the heap emulation (-c unittest-di)
#                                       (the heap SPIR-V, which must skip)
#   ./run.sh <kk|mvk> bench [ROUNDS]    P1's benchmark on spv-di, -b bench-exe and
#                                       -b bench-exe-unchecked, ROUNDS processes (5)
#   ./run.sh <kk|mvk> paint [NAME…]     P2: each recording replayed through today's
#                                       canvas (the reference), then drawn by the RHI
#                                       painter (painter-di) and compared
#   ./run.sh <kk|mvk> time [N] [ROUNDS] P2: canvas and painter timing, medians of N
#   ./run.sh <kk|mvk> validate          the tests, the benchmark at N = 1000 and the
#                                       painter under the Khronos layer, with
#                                       synchronization validation and GPU-AV
#
# kk is KosmicKrisp (Mesa 26.2.5 from the repository's pinned nixpkgs, through
# ../mesa.sh), mvk MoltenVK 1.4.2 as the dev shell builds it (its overlay
# pins MoltenVK's SPIRV-Cross) and names it in VK_DRIVER_FILES; the one chosen
# is set in VK_DRIVER_FILES.
#
# P2's recordings name their font files by length and hash. Linux's and
# macOS's builds of `sparkles-fonts` differ in 36 files, so `paint` and `time`
# need the Linux files: set P2_BLOB_PATH to a directory holding them.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
p1=$here/../p1-nga-port
p2=$here/../p2-painter
case "${1:-}" in
    kk)
        source "$here/../mesa.sh"
        icd=$(rhi_icd kk) ;;
    mvk)
        icd=${VK_DRIVER_FILES:-}
        [[ "$icd" == */MoltenVK_icd.json ]] || {
            echo "mvk: VK_DRIVER_FILES does not name the dev shell's MoltenVK ('$icd'): run inside nix develop" >&2
            exit 1
        } ;;
    *) echo "usage: $0 <kk|mvk> <test|bench|paint|time|validate> [...]" >&2; exit 2 ;;
esac
driver=$1
what=${2:-test}
shift 2 || shift $#
[ -e "$icd" ] || { echo "missing $icd" >&2; exit 1; }
export VK_DRIVER_FILES=$icd VK_ICD_FILENAMES=$icd
dub() { # dub <command> [args...]: the options go before any `--`
    local verb=$1
    shift
    SPARKLES_DUB_PASSTHROUGH=1 command dub "$verb" --compiler=ldc2 --skip-registry=all -q "$@" 2>&1 \
        | grep -v fstack-clash || true
}
recordings() { (cd "$p2/recordings" && ls *.spkrec.gz | sed 's/\.spkrec\.gz$//'); }

validation_env() {
    export VK_INSTANCE_LAYERS=VK_LAYER_KHRONOS_validation
    export VK_KHRONOS_VALIDATION_VALIDATE_SYNC=1
    export VK_KHRONOS_VALIDATION_GPUAV_ENABLE=1
    export VK_KHRONOS_VALIDATION_REPORT_FLAGS=error,warn,perf
    export VK_KHRONOS_VALIDATION_DEBUG_ACTION=VK_DBG_LAYER_ACTION_LOG_MSG
}

case "$what" in
test)
    cd "$p1"
    echo "## -c unittest-di (heap emulation, descriptor-indexing SPIR-V)"
    dub test -c unittest-di -- -t 1 -e probe ;;
    # Since the merge with P4, -c unittest builds the Metal backend on macOS
    # (version NgaMetal), so ../p4-metal/run.sh runs it, not this script.
bench)
    rounds=${1:-5}
    cd "$p1"
    for b in bench-exe bench-exe-unchecked; do
        dub build -c bench -b "$b"
        cp build/p1-bench "build/p1-bench-$b"
    done
    for round in $(seq 1 "$rounds"); do
        for b in bench-exe bench-exe-unchecked; do
            echo "## D, -b $b, round $round"
            NGA_HEAP_EMULATION=1 "./build/p1-bench-$b" shaders/spv-di
        done
    done ;;
paint)
    names=("$@")
    [ ${#names[@]} -gt 0 ] || names=($(recordings))
    cd "$p2"
    dub build -c replay -b bench-exe
    dub build -c painter-di -b bench-exe
    mkdir -p "out-$driver"
    for name in "${names[@]}"; do
        echo "== $name"
        ./build/p2-replay "recordings/$name.spkrec.gz" --out "out-$driver/$name" \
            --lowered "out-$driver/$name.p2l" | grep -v '^frame' | sed "s|$p2/||g"
        ./build/p2-painter-di "out-$driver/$name.p2l" --reference "out-$driver/$name" \
            --out "out-$driver-rhi/$name" --name "$name" | grep -v ': 100.0000% exact' || true
        echo "($name: every other frame exact)"
    done ;;
time)
    n=${1:-15}
    rounds=${2:-5}
    cd "$p2"
    for round in $(seq 1 "$rounds"); do
        canvas=$here/results/time-$driver-canvas-r$round.txt
        rhi=$here/results/time-$driver-rhi-r$round.txt
        : > "$canvas"
        : > "$rhi"
        for name in $(recordings); do
            echo "## $name" >> "$canvas"
            ./build/p2-replay "recordings/$name.spkrec.gz" --time "$n" 2>&1 | grep -v WARNING >> "$canvas"
            ./build/p2-painter-di "out-$driver/$name.p2l" --time "$n" --name "$name" 2>&1 | grep -v WARNING >> "$rhi"
        done
    done ;;
validate)
    validation_env
    cd "$p1"
    echo "## P1 tests (-c unittest-di)"
    dub test -c unittest-di -- -t 1 -e probe
    echo "## P1 benchmark, N = 1000"
    dub build -c bench -b bench-exe
    NGA_HEAP_EMULATION=1 ./build/p1-bench shaders/spv-di 1000
    cd "$p2"
    dub build -c painter-di -b bench-exe
    for name in $(recordings); do
        echo "## P2 painter: $name"
        ./build/p2-painter-di "out-$driver/$name.p2l" --reference "out-$driver/$name" --name "$name" 2>&1 \
            | grep -v ': 100.0000% exact' || true
    done ;;
*) echo "unknown: $what" >&2; exit 2 ;;
esac
