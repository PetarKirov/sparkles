#!/usr/bin/env bash
# P4: build and run P1's tests and benchmark on the Metal 4 backend, and the
# C++ original's Metal backend as the baseline, on macOS (Apple silicon).
#
#   ./run.sh shaders                    P1's and P2's shaders as metallibs (Slang → MSL → metallib)
#   ./run.sh test [--validate]          P1's tests on Metal (dub -b unittest)
#   ./run.sh bench [rounds]             D benchmark, -b bench-exe and -b bench-exe-unchecked
#   ./run.sh bench-cpp [rounds]         C++ original's Metal backend (bench_cpp/build-metal.sh), plain and -flto
#   ./run.sh bench --validate           N = 1000 only, under validation; never time with it
#   ./run.sh ctest [--validate]         the original's own CTest suite ($NGA, a Release build in $NGA/build)
#
# --validate sets MTL_DEBUG_LAYER=1 (Metal API validation) and
# MTL_SHADER_VALIDATION=1 (shader validation), as the original's
# docs/metal-validation.md runs its tests. D builds run in the repository's dev
# shell; the C++ builds use Xcode's clang and SDK.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$here" rev-parse --show-toplevel)
p1=$here/../p1-nga-port
p2=$here/../p2-painter
nga=${NGA:-$HOME/code/tmp/rhi-p4/NoGraphicsAPI}
what=${1:-test}
shift || true
validate=
rounds=5
for arg in "$@"; do
    case "$arg" in
    --validate) validate=1 ;;
    [0-9]*) rounds=$arg ;;
    esac
done
env_setup=""
maxn=""
if [ -n "$validate" ]; then
    env_setup="export MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1;"
    maxn=1000
fi
dev() { nix develop "$repo" -c bash -c "$1"; }

# The instanced table follows the per-draw one in the same output; give it a
# `## … instanced` label of its own, so summarize.d folds the two apart.
label_instanced() { awk '/^## /{label=$0} /^# instanced/{print label ", instanced"} {print}'; }

case "$what" in
shaders)
    dev "$p1/shaders/build.sh metal && $p2/shaders/build.sh metal" ;;
test)
    cd "$p1"
    dev "$env_setup
        SPARKLES_DUB_PASSTHROUGH=1 dub build -c unittest -b unittest --compiler=ldc2 --skip-registry=all -q
        ./build/p1-nga-port-test-unittest -t 1" ;;
bench)
    cd "$p1"
    dev "set -e; for b in bench-exe bench-exe-unchecked; do
            SPARKLES_DUB_PASSTHROUGH=1 dub build -c bench -b \$b --compiler=ldc2 --skip-registry=all -q
            cp build/p1-bench build/p1-bench-\$b
        done"
    for round in $(seq 1 "$rounds"); do
        echo "### round $round $(date -Iseconds) load $(sysctl -n vm.loadavg | awk '{print $2}')"
        for b in bench-exe bench-exe-unchecked; do
            echo "## D, -b $b"
            (eval "$env_setup"; ./build/p1-bench-$b shaders/metallib $maxn)
        done
    done | label_instanced ;;
bench-cpp)
    cd "$p1"
    [ -x bench_cpp/build/bench-metal ] || bench_cpp/build-metal.sh "$nga" >&2
    for round in $(seq 1 "$rounds"); do
        echo "### round $round $(date -Iseconds) load $(sysctl -n vm.loadavg | awk '{print $2}')"
        echo "## C++ original"; (eval "$env_setup"; bench_cpp/build/bench-metal shaders/metallib $maxn)
        echo "## C++ original, -flto"; (eval "$env_setup"; bench_cpp/build/bench-metal-lto shaders/metallib $maxn)
    done ;;
ctest)
    (eval "$env_setup"; nix shell --inputs-from "$repo" nixpkgs#cmake -c ctest --test-dir "$nga/build" --output-on-failure -j1) ;;
*) echo "unknown: $what" >&2; exit 2 ;;
esac
