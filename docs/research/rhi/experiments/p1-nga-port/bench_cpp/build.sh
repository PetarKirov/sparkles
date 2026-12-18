#!/usr/bin/env bash
# Builds the C++ benchmark against the original NoGraphicsAPI checkout, compiling
# its Vulkan backend with the original's own Release flags (-O3 -DNDEBUG -std=gnu++20
# -fno-exceptions -fno-rtti, from its CMakeLists.txt) plus -march=native, which the
# D build's -mcpu=native matches. Two binaries:
#   build/bench      the backend as a separate translation unit (a static library's shape)
#   build/bench-lto  the same with -flto, so draw() can inline into the loop as LDC's
#                    cross-module inlining lets the D port's do
# Usage: bench_cpp/build.sh [path to NoGraphicsAPI checkout at ffd9f2ab]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
nga=${1:-$HOME/code/repos/cpp/NoGraphicsAPI}
repo=$(git -C "$here" rev-parse --show-toplevel)
test "$(git -C "$nga" rev-parse HEAD)" = ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89
mkdir -p "$here/build"
exec nix shell --inputs-from "$repo" nixpkgs#clang nixpkgs#vulkan-headers nixpkgs#vulkan-loader -c bash -c '
set -euo pipefail
flags="-O3 -DNDEBUG -march=native -std=gnu++20 -fno-exceptions -fno-rtti -Wno-missing-field-initializers"
export NIX_ENFORCE_NO_NATIVE=0 # the clang wrapper otherwise drops -march=native
headers=$(nix eval --raw --inputs-from '"$repo"' nixpkgs#vulkan-headers.outPath)
loader=$(nix eval --raw --inputs-from '"$repo"' nixpkgs#vulkan-loader.outPath)
inc="-I'"$nga"'/include -I'"$nga"'/utility/include -isystem $headers/include"
clang++ $flags $inc '"$nga"'/src/NoGraphicsAPI.cpp '"$here"'/bench.cpp -o '"$here"'/build/bench -L$loader/lib -lvulkan -Wl,-rpath,$loader/lib
clang++ $flags -flto $inc '"$nga"'/src/NoGraphicsAPI.cpp '"$here"'/bench.cpp -o '"$here"'/build/bench-lto -L$loader/lib -lvulkan -Wl,-rpath,$loader/lib
echo built '"$here"'/build/bench '"$here"'/build/bench-lto
'
