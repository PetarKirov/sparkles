# mheily/libkqueue cross-built for Android, one static archive per ABI,
# linked into libhue.so. The app seccomp policy denies io_uring_setup and
# the library has no epoll fallback (SPEC §3.4), so the Android triple
# selects the kqueue PEER backend over this epoll shim — the same pair
# Linux CI exercises via `EventHorizonLibkqueue` (fiber-echo `-c libkqueue`
# + nixpkgs' host `pkgs.libkqueue`; no parallel host package here).
#
# `src = pkgs.libkqueue.src` pins the same version the host shell links.
# Needs CMake (generated headers); cross-built with the NDK toolchain. The
# D side has its own extern(C) bindings, so only the archive is consumed.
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

      libkqueue-android = pkgs.stdenv.mkDerivation {
        pname = "libkqueue-android";
        version = pkgs.libkqueue.version;
        src = pkgs.libkqueue.src;

        nativeBuildInputs = [ pkgs.cmake ];
        dontUseCmakeConfigure = true; # per-ABI configure below

        # Target code: the host's strip/ranlib must not touch it (ndk.nix).
        dontStrip = true;
        disallowedReferences = ndk.toolchainPaths;

        # Two Android-isms:
        # - The NDK toolchain file sets CMAKE_SYSTEM_NAME=Android, which
        #   libkqueue's OS dispatch does not recognize ("unsupported host
        #   os"). Android IS its Linux platform (epoll/eventfd/signalfd/
        #   timerfd all present in bionic), so widen the match.
        # - bionic has NO pthread cancellation (pthread_setcancelstate /
        #   pthread_testcancel / PTHREAD_CANCEL_*), which libkqueue uses to
        #   make its kevent wait a cancellation point. Stub them to no-ops:
        #   sound for this consumer, which never pthread_cancels a thread
        #   parked in kevent (fibers unwind via in-loop cancellation, not
        #   thread cancellation).
        postPatch = ''
          substituteInPlace CMakeLists.txt \
            --replace-fail 'elseif(CMAKE_SYSTEM_NAME STREQUAL Linux)' \
              'elseif(CMAKE_SYSTEM_NAME MATCHES "^(Linux|Android)$")'

          {
            echo ""
            echo "/* Android/bionic: no pthread cancellation; stub the"
            echo " * cancellation-point plumbing (libkqueue.nix). */"
            echo "#ifdef __ANDROID__"
            echo "#ifndef PTHREAD_CANCEL_DISABLE"
            echo "#define PTHREAD_CANCEL_DISABLE 0"
            echo "#define PTHREAD_CANCEL_ENABLE 1"
            echo "#define pthread_setcancelstate(state, oldstate) (0)"
            echo "#define pthread_testcancel() ((void) 0)"
            echo "/* The monitor thread SELF-exits when the last kqueue"
            echo " * closes (kq_cnt == 0 breaks its loop). When a kqueue is"
            echo " * still open at exit, the library cancels the thread and"
            echo " * joins it. Without the one, the other would wait for"
            echo " * ever, so both do nothing, and the end of the process"
            echo " * ends the thread. */"
            echo "#define pthread_cancel(t) (0)"
            echo "#define pthread_join(t, result) (*(result) = NULL, 0)"
            echo "#define PTHREAD_CANCELED ((void *) -1)"
            echo "#endif"
            echo "#endif"
          } >> src/common/private.h
        '';

        buildPhase = ''
          runHook preBuild

          # This library is why the repo-wide floor cannot go below 23: bionic
          # hides sigwaitinfo before then (__INTRODUCED_IN) and libkqueue's
          # monitor thread waits on it. ndk.minSdk is higher still (./min-sdk.nix
          # lists what sets it), so derive the platform from it
          # rather than pinning a literal — a literal 23 here silently
          # reintroduces the skew that let the APK declare a floor it could not
          # actually run on.
          ${lib.concatMapStrings (t: ''
            cmake -S . -B build-${t.abi} \
              -DCMAKE_TOOLCHAIN_FILE=${ndk.ndkRoot}/build/cmake/android.toolchain.cmake \
              -DANDROID_ABI=${t.abi} \
              -DANDROID_PLATFORM=android-${ndk.minSdk} \
              -DCMAKE_BUILD_TYPE=Release \
              -DSTATIC_KQUEUE=ON \
              -DENABLE_TESTING=OFF \
              "-DCMAKE_C_FLAGS=${ndk.cPrefixMapFlags}"
            cmake --build build-${t.abi} -j$NIX_BUILD_CORES
          '') (lib.attrValues ndk.targets)}

          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall
          ${lib.concatMapStrings (t: ''
            install -Dm644 build-${t.abi}/libkqueue.a $out/lib/${t.abi}/libkqueue.a
          '') (lib.attrValues ndk.targets)}
          runHook postInstall
        '';

        meta = {
          description = "libkqueue (kqueue-over-epoll shim) cross-built for Android, per ABI";
          homepage = "https://github.com/mheily/libkqueue";
          license = lib.licenses.bsd2;
          platforms = (androidHost system).platforms;
        };
      };
    in
    lib.optionalAttrs (androidHost system).supported {
      androidPackages.libkqueue-android = libkqueue-android;
    };
}
