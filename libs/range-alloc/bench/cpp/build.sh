#!/usr/bin/env bash
# Builds librange-alloc-bench-cpp.a: shim.cpp and the C++ original's
# heap_allocator.cpp, with the original's Release flags and -march=native.
# Usage: build.sh OUTPUT_DIRECTORY [NoGraphicsAPI checkout at ffd9f2ab]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=$(mkdir -p "$1" && cd "$1" && pwd)
nga=${2:-${REPOS:-$HOME/code/repos}/cpp/NoGraphicsAPI}
test "$(git -C "$nga" rev-parse HEAD)" = ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89
export here out nga NIX_ENFORCE_NO_NATIVE=0 # the wrapper otherwise drops -march=native
exec nix shell --inputs-from "$here" nixpkgs#clang -c bash -euc '
flags=(-O3 -DNDEBUG -march=native -std=gnu++20 -fno-exceptions -fno-rtti -fPIC
    -I"$nga/include" -I"$nga/utility/include")
clang++ "${flags[@]}" -c "$nga/utility/src/heap_allocator.cpp" -o "$out/heap_allocator.o"
clang++ "${flags[@]}" -c "$here/shim.cpp" -o "$out/shim.o"
ar rcs "$out/librange-alloc-bench-cpp.a" "$out/heap_allocator.o" "$out/shim.o"
clang++ --version | head -1'
