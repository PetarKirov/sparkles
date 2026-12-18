#!/usr/bin/env bash
# P1: build and run the D port's tests and benchmark, and the C++ original's
# benchmark, on Mesa 26.2.5 from the repository's pinned nixpkgs.
#
#   ./run.sh <radv|lvp> test                 D tests (dub -b unittest)
#   ./run.sh <radv|lvp> bench                D benchmark, -b bench-exe and -b bench-exe-unchecked
#   ./run.sh <radv|lvp> bench-cpp            C++ benchmark (bench_cpp/build.sh), plain and -flto
#   ./run.sh <radv|lvp> <what> --validate    the same under VK_LAYER_KHRONOS_validation with
#                                            synchronization validation and GPU-assisted
#                                            validation; benchmarks run N = 1000 only
#   ./run.sh <radv|lvp> ctest-control        under --validate: the original's own ported tests
#                                            (from the build named by $NGA_BUILD) as the control
#
# The host's system Mesa lacks VK_EXT_descriptor_heap and friends, so the ICD
# is always chosen with VK_DRIVER_FILES. Never time with --validate.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$here" rev-parse --show-toplevel)
source "$here/../mesa.sh"
case "${1:-}" in
    radv) icd=$(rhi_icd radv) ;;
    lvp) icd=$(rhi_icd lvp) ;;
    *) echo "usage: $0 <radv|lvp> <test|bench|bench-cpp|ctest-control> [--validate]" >&2; exit 2 ;;
esac
what=${2:-test}
validate=${3:-}
[ -e "$icd" ] || { echo "missing $icd" >&2; exit 1; }

env_setup="export VK_DRIVER_FILES=$icd;"
maxn=""
if [ "$validate" = --validate ]; then
    # Khronos layer settings by environment (VK_EXT_layer_settings names,
    # upper-cased): sync validation and GPU-AV on top of the default checks.
    env_setup+=" export VK_INSTANCE_LAYERS=VK_LAYER_KHRONOS_validation;"
    env_setup+=" export VK_KHRONOS_VALIDATION_VALIDATE_SYNC=1;"
    env_setup+=" export VK_KHRONOS_VALIDATION_GPUAV_ENABLE=1;"
    env_setup+=" export VK_KHRONOS_VALIDATION_REPORT_FLAGS=error,warn,perf;"
    env_setup+=" export VK_KHRONOS_VALIDATION_DEBUG_ACTION=VK_DBG_LAYER_ACTION_LOG_MSG;"
    maxn=1000
fi

cd "$here"
case "$what" in
test)
    exec nix develop "$repo" -c bash -c "$env_setup
        SPARKLES_DUB_PASSTHROUGH=1 dub build -c unittest -b unittest --compiler=ldc2 --skip-registry=all -q
        ./build/p1-nga-port-test-unittest -t 1 -e probe" ;;  # the syncval probes: -i probe
bench)
    exec nix develop "$repo" -c bash -c "$env_setup
        set -e; for b in bench-exe bench-exe-unchecked; do
            SPARKLES_DUB_PASSTHROUGH=1 dub build -c bench -b \$b --compiler=ldc2 --skip-registry=all -q
            echo \"## D, -b \$b\"; ./build/p1-bench shaders/spv $maxn
        done" ;;
bench-cpp)
    [ -x bench_cpp/build/bench ] || bench_cpp/build.sh
    exec nix develop "$repo" -c bash -c "$env_setup
        echo '## C++ original'; bench_cpp/build/bench shaders/spv $maxn
        echo '## C++ original, -flto'; bench_cpp/build/bench-lto shaders/spv $maxn" ;;
ctest-control)
    build=${NGA_BUILD:?set NGA_BUILD to a Release build of the original with -DNOGRAPHICSAPI_BUILD_TESTS=ON}
    exec nix develop "$repo" -c bash -c "$env_setup
        for t in test_root_data test_command_addresses test_shader_abi test_texture_copy test_render_continuation; do
            echo \"## \$t\"; (cd $build/tests && ./\$t) ; echo \"exit \$?\"
        done
        echo '## test_root_data_aligned'; (cd $build/tests && ./test_root_data shaders/root_data_aligned.comp.spv); echo \"exit \$?\"" ;;
*) echo "unknown: $what" >&2; exit 2 ;;
esac
