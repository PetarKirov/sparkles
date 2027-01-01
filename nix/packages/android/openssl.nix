# OpenSSL cross-built for Android, two static archives per ABI, for
# `sparkles:tls` (docs/specs/tls/SPEC.md, TLL2). Android has a TLS library of
# its own that apps may not link.
#
# `src = pkgs.openssl.src` pins the version the desktop links.
#
# A static library must not look for certificates where its build machine keeps
# them: `--openssldir` names a directory that exists nowhere. `sparkles:tls`
# reads the device's authorities itself (TLV3).
{ inputs, lib, ... }:
let
  # Whether this system can build Android at all (./host.nix).
  androidHost = import ./host.nix { inherit inputs; };
in
{
  perSystem =
    {
      config,
      pkgs,
      system,
      ...
    }:
    let
      ndk = config.legacyPackages.androidNdk;
      # OpenSSL's names of the ABIs.
      target = {
        "arm64-v8a" = "android-arm64";
        "x86_64" = "android-x86_64";
      };

      openssl-android = pkgs.stdenv.mkDerivation {
        pname = "openssl-android";
        inherit (pkgs.openssl) version src;

        nativeBuildInputs = [ pkgs.perl ];

        # Target code: the host's strip/ranlib must not touch it (ndk.nix).
        dontStrip = true;
        disallowedReferences = ndk.toolchainPaths;

        # The libraries carry the command line of their compiler as a text, and
        # with it the toolchain's store paths.
        postPatch = ''
          patchShebangs Configure
          substituteInPlace crypto/build.info \
            --replace-fail '"$(CC) $(LIB_CFLAGS) $(CPPFLAGS_Q)"' '"clang"'
        '';

        configurePhase = ''
          runHook preConfigure
          export ANDROID_NDK_ROOT=${ndk.ndkRoot}
          export PATH=${dirOf ndk.ar}:$PATH
          unset CC CXX AR RANLIB NM STRIP # the NDK's, by OpenSSL's own rules
          ${lib.concatMapStrings (t: ''
            mkdir out-${t.abi}
            (cd out-${t.abi} && ../Configure ${target.${t.abi}} \
              -D__ANDROID_API__=${toString ndk.minSdk} ${ndk.cPrefixMapFlags} \
              --prefix=/openssl --openssldir=/nonexistent \
              no-shared no-module no-tests no-apps no-docs no-legacy no-dso no-engine)
          '') (lib.attrValues ndk.targets)}
          runHook postConfigure
        '';

        buildPhase = ''
          runHook preBuild
          ${lib.concatMapStrings (t: ''
            make -C out-${t.abi} -j$NIX_BUILD_CORES build_libs
          '') (lib.attrValues ndk.targets)}
          runHook postBuild
        '';

        # The generated headers differ in one line, the type of a word of RC4's.
        installPhase = ''
          runHook preInstall
          ${lib.concatMapStrings (t: ''
            install -Dm644 -t $out/lib/${t.abi} out-${t.abi}/libssl.a out-${t.abi}/libcrypto.a
            mkdir -p include-${t.abi}
            cp -r include/openssl include-${t.abi}/
            cp out-${t.abi}/include/openssl/*.h include-${t.abi}/openssl/
            rm -f include-${t.abi}/openssl/*.in
          '') (lib.attrValues ndk.targets)}
          arm='# define RC4_INT unsigned char' x86='# define RC4_INT unsigned int'
          both="# ifdef __aarch64__\n $arm\n# else\n $x86\n# endif"
          sed -i "s/^$arm\$/$both/" include-arm64-v8a/openssl/configuration.h
          sed -i "s/^$x86\$/$both/" include-x86_64/openssl/configuration.h
          diff -r include-arm64-v8a include-x86_64
          cp -r include-x86_64 $out/include
          runHook postInstall
        '';

        meta = {
          description = "OpenSSL's static libraries cross-built for Android, per ABI";
          homepage = "https://www.openssl.org";
          license = lib.licenses.asl20;
          platforms = (androidHost system).platforms;
        };
      };
    in
    lib.optionalAttrs (androidHost system).supported {
      androidPackages.openssl-android = openssl-android;
    };
}
