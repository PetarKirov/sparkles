# OpenSSL's static libraries for x86_64-pc-windows-msvc, cross-built from the
# source of `pkgs.openssl`: what `sparkles:tls` links in the Win32 shell
# (docs/research/http/platforms.md, "A TLS library for Windows").
#
# OpenSSL's own `VC-WIN64A` target needs nmake and a Windows perl. This one is
# the Unix makefile with clang as the compiler, which OpenSSL neither supports
# nor tests: it serves development here. CI on Windows takes vcpkg's build.
#
# The SDK is unfree: as with ldc-win32-runtime.nix, never push this to a cache.
{
  lib,
  stdenvNoCC,
  perl,
  writeText,
  openssl,
  # The raw clang of the project's LLVM: `clang` and `llvm-ar`.
  clang,
  # The xwin splat (`windows.sdk`).
  winSdk,
}:
let
  include = lib.concatMapStringsSep " " (dir: "-isystem ${winSdk}/${dir}") [
    "crt/include"
    "sdk/include/ucrt"
    "sdk/include/um"
    "sdk/include/shared"
  ];

  target = writeText "90-cross-msvc.conf" ''
    my %targets = (
        "cross-msvc-x64" => {
            inherit_from   => [ "BASE_unix" ],
            CC             => "${clang}/bin/clang",
            AR             => "${clang}/bin/llvm-ar",
            RANLIB         => "true",
            CFLAGS         => "-O2",
            cflags         => "--target=x86_64-pc-windows-msvc -fms-compatibility -fms-extensions -Wno-everything ${include}",
            # The dynamic C runtime, as LDC links it.
            cppflags       => "-D_MT -D_DLL",
            defines        => [ "OPENSSL_SYS_WIN32", "WIN32_LEAN_AND_MEAN", "UNICODE", "_UNICODE",
                                "_CRT_SECURE_NO_DEPRECATE", "_WINSOCK_DEPRECATED_NO_WARNINGS" ],
            lib_cppflags   => "-DL_ENDIAN",
            sys_id         => "WIN64A",
            bn_ops         => "SIXTY_FOUR_BIT",
            asm_arch       => "x86_64",
            perlasm_scheme => "mingw64", # clang assembles it, without NASM
            thread_scheme  => "winthreads",
            dso_scheme     => "win32",
        },
    );
  '';
in
stdenvNoCC.mkDerivation {
  pname = "openssl-static-x86_64-pc-windows-msvc";
  inherit (openssl) version src;

  nativeBuildInputs = [ perl ];

  postPatch = ''
    patchShebangs Configure
    cp ${target} Configurations/90-cross-msvc.conf
  '';

  configurePhase = ''
    runHook preConfigure
    unset CC AR RANLIB # the environment would win over the target
    ./Configure cross-msvc-x64 --prefix=/openssl --openssldir=/nonexistent \
      no-shared no-module no-tests no-apps no-docs no-legacy no-dso
    runHook postConfigure
  '';

  buildPhase = ''
    runHook preBuild
    make -j$NIX_BUILD_CORES build_libs
    runHook postBuild
  '';

  # COFF archives: the host's `strip` has nothing to do with them.
  dontStrip = true;

  installPhase = ''
    runHook preInstall
    install -Dm644 libssl.a $out/lib/libssl.lib
    install -Dm644 libcrypto.a $out/lib/libcrypto.lib
    mkdir -p $out/include
    cp -r include/openssl $out/include/
    rm -f $out/include/openssl/*.in
    runHook postInstall
  '';

  meta = {
    description = "OpenSSL's static libraries for the MSVC ABI";
    homepage = "https://www.openssl.org";
    license = lib.licenses.asl20;
    platforms = [ "x86_64-linux" ];
  };
}
