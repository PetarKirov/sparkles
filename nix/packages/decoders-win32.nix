# The decoders of brotli and Zstandard as static libraries for
# x86_64-pc-windows-msvc: what `sparkles:content-coding` links in the Win32
# shell, under the names that vcpkg gives them on Windows. Only the parts that
# decode, from the sources of `pkgs.brotli` and `pkgs.zstd`.
#
# The SDK is unfree: as with ldc-win32-runtime.nix, never push this to a cache.
{
  lib,
  runCommand,
  srcOnly,
  brotli,
  zstd,
  # The raw clang of the project's LLVM: `clang` and `llvm-ar`.
  clang,
  # The xwin splat (`windows.sdk`).
  winSdk,
}:
let
  # Without clang's own headers first, the SDK's declare the vector instructions as
  # functions that only Microsoft's compiler knows.
  include = lib.concatMapStringsSep " " (dir: "-isystem ${dir}") (
    [ "$(${clang}/bin/clang --print-resource-dir)/include" ]
    ++ map (dir: "${winSdk}/${dir}") [
      "crt/include"
      "sdk/include/ucrt"
      "sdk/include/um"
      "sdk/include/shared"
    ]
  );
  brotliSource = srcOnly brotli;
  zstdSource = srcOnly zstd;
in
runCommand "decoders-static-x86_64-pc-windows-msvc" { } ''
  archive() { # <library> <source>...
    local name=$1 objects=() source
    shift
    mkdir $name
    for source; do
      # The dynamic C runtime, as LDC links it.
      ${clang}/bin/clang --target=x86_64-pc-windows-msvc -O2 -D_MT -D_DLL -Wno-everything ${include} \
        -I${brotliSource}/c/include \
        -DXXH_NAMESPACE=ZSTD_ -DZSTD_DISABLE_ASM=1 -DZSTD_LEGACY_SUPPORT=0 \
        -c $source -o $name/$(basename $source .c).obj
    done
    mkdir -p $out/lib
    ${clang}/bin/llvm-ar rcsD $out/lib/$name.lib $name/*.obj
  }
  archive brotlicommon ${brotliSource}/c/common/*.c
  archive brotlidec ${brotliSource}/c/dec/*.c
  archive zstd ${zstdSource}/lib/common/*.c ${zstdSource}/lib/decompress/*.c
''
