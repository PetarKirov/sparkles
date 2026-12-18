#!/usr/bin/env bash
# Builds the C++ benchmark against the original NoGraphicsAPI checkout's utility
# library (heap_allocator.cpp only), with the original's Release flags
# (-O3 -DNDEBUG -std=gnu++20 -fno-exceptions -fno-rtti) plus -march=native, as
# P1's bench_cpp/build.sh does.
# Usage: bench_cpp/build.sh [path to NoGraphicsAPI checkout at ffd9f2ab]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
nga=${1:-$HOME/code/repos/cpp/NoGraphicsAPI}
repo=$(git -C "$here" rev-parse --show-toplevel)
test "$(git -C "$nga" rev-parse HEAD)" = ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89
mkdir -p "$here/build"
exec nix shell --inputs-from "$repo" nixpkgs#clang -c bash -c '
set -euo pipefail
export NIX_ENFORCE_NO_NATIVE=0 # the clang wrapper otherwise drops -march=native
flags="-O3 -DNDEBUG -march=native -std=gnu++20 -fno-exceptions -fno-rtti"
inc="-I'"$nga"'/include -I'"$nga"'/utility/include"
clang++ $flags $inc '"$nga"'/utility/src/heap_allocator.cpp '"$here"'/bench.cpp -o '"$here"'/build/bench
echo built '"$here"'/build/bench
'
