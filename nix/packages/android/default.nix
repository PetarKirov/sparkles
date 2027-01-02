# The Android packaging tree for the hue port: SDK tooling (sdk.nix), the
# per-ABI NDK cross-compilation table (ndk.nix), and — as the port progresses —
# the cross-built native dependencies (raylib, tree-sitter, grammar parsers,
# libghostty-vt), the `libhue.so` build, and the nix-native APK assembly
# (aapt2 + zipalign + apksigner; no Gradle, no Java — a pure NativeActivity
# APK with `hasCode="false"`).
#
# Everything in here is opt-in, exists only on the build hosts the NDK ships a
# toolchain for (./host.nix: x86_64-linux and macOS), and pulls *unfree*
# Android SDK components through a scoped nixpkgs import — nothing in the
# default package set references it.
{
  inputs,
  lib,
  flake-parts-lib,
  ...
}:
let
  # Whether this system can build Android at all (./host.nix).
  androidHost = import ./host.nix { inherit inputs; };
in
{
  imports = [
    ./build-aab.nix
    ./build-apk.nix
    ./build-d-android-lib.nix
    ./build-d-android-tests.nix
    ./base-tests.nix
    ./fileset-explorer.nix
    ./font-tests.nix
    ./hello.nix
    ./hue.nix
    ./icon.nix
    ./iroh-send.nix
    ./libghostty-vt.nix
    ./libkqueue.nix
    ./ndk.nix
    ./decoders.nix
    ./openssl.nix
    ./pkg-config.nix
    ./raylib.nix
    ./rex-tests.nix
    ./sdk.nix
    ./shaping.nix
    ./terminal.nix
    ./text-demos.nix
    ./text-lab.nix
    ./editor.nix
    ./examples.nix
    ./terminal-nix.nix
    ./tls-tests.nix
    ./tree-sitter.nix
    ./ts-grammars.nix
  ];

  # Every Android output, declared here rather than in `packages` directly so
  # that the set of names is known (`androidPackageNames`): nix/packages/all.nix
  # subtracts it from the desktop aggregate. A heuristic guarding a multi-GB
  # unfree closure leaks both ways (an Android output whose name does not
  # say "android" would join the desktop aggregate and build on macOS; a
  # desktop package whose name does would drop out of CI), and a hand-kept
  # list drifts.
  options.perSystem = flake-parts-lib.mkPerSystemOption {
    options.androidPackages = lib.mkOption {
      type = lib.types.lazyAttrsOf lib.types.package;
      default = { };
      description = "The Android outputs; each is also in `packages`.";
    };
  };

  config.perSystem =
    {
      config,
      pkgs,
      system,
      ...
    }:
    {
      packages = config.androidPackages;
      legacyPackages.androidPackageNames = lib.attrNames config.androidPackages;
    }
    // lib.optionalAttrs (androidHost system).supported {
      # The Android CI aggregate (the `nix-build-android` job). Kept out of
      # `all-desktop` (see nix/packages/all.nix).
      #
      # `hue-apk-repo` alone would pull the entire cross closure (dual-ABI
      # druntimes, raylib/tree-sitter/ghostty cross builds, all grammar
      # parsers, the Maple font build, the SDK tooling), so it nearly covers
      # the pipeline on its own — but "nearly" left three outputs with no CI
      # coverage at all:
      #
      #   * `hue-apk` — the command AGENTS.md and docs/specs/hue/android.md
      #     both name as THE way to build the port. It differs from the repo
      #     variant only in its asset bundle, so covering it is one extra
      #     aapt2+apksigner run…
      #   * `hue-android-assets` — …which is what that bundle is: the sample
      #     documents behind AND8, previously built by nothing.
      #   * `hello-apk` — the M1 smoke test. It is the only artifact that
      #     isolates "the D-on-Android spine works" (static druntime in a
      #     .so, android_main → main, EGL bring-up, APK tooling) from "hue
      #     works", which is exactly the bisect you want when the emulator
      #     shows a black screen. Cheap once the closure is warm, and
      #     building it is what stops it rotting.
      #   * `hue-apk-unsigned` and `hue-aab-unsigned` — the artifacts that
      #     actually get published
      #     (docs/specs/hue/fdroid.md). It shares the whole closure with
      #     `hue-apk` and differs only in aapt2's debug flag and the absent
      #     signature, so covering it costs one more aapt2+zipalign run and
      #     keeps the release path from rotting between releases.
      androidPackages.all-android = pkgs.linkFarm "sparkles-all-android" {
        hue-apk = config.packages.hue-apk;
        hue-apk-repo = config.packages.hue-apk-repo;
        # The raylib arm, until the raylib window is retired.
        hue-raylib-apk = config.packages.hue-raylib-apk;
        hue-apk-unsigned = config.packages.hue-apk-unsigned;
        hue-aab-unsigned = config.packages.hue-aab-unsigned;
        hello-apk = config.packages.hello-apk;
        # sparkles:base's unit tests per ABI: its Bionic code paths (the sync
        # parker, the text stack) compiled against the real C library.
        base-android-tests = config.packages.base-android-tests;
        # sparkles:font's unit tests per ABI (FTA7), run by sparkles:test-runner;
        # building them keeps the library and the runner cross-compiling.
        font-android-tests = config.packages.font-android-tests;
        # The engine configuration's tests per ABI, linked against the pinned
        # HarfBuzz built for Android.
        font-engine-android-tests = config.packages.font-engine-android-tests;
        # sparkles:tls's tests per ABI, linked against the static OpenSSL, and
        # the app that asks the platform's trust manager.
        tls-android-tests = config.packages.tls-android-tests;
        tls-example-android-verdict =
          config.legacyPackages.androidExamples.tls-event-horizon.android-verdict;
        # The HTTP and WebSocket clients' and sparkles:rex's tests per ABI.
        rex-android-tests = config.packages.rex-android-tests;
        # The terminal's plain-shell APK, on the native arm (sparkles:wsi,
        # Vulkan); the nix-on-droid variant is the same closure with a
        # different session.conf, built in that flake.
        terminal-apk = config.packages.terminal-apk;
        # The raylib arm, until the raylib window is retired.
        terminal-raylib-apk = config.packages.terminal-raylib-apk;
        # The text lab's APK: its own closure (the Vulkan canvas, no
        # tree-sitter), otherwise built by nothing in CI.
        text-lab-apk = config.packages.text-lab-apk;
        # Pretext's demos: the text-layout stack (sparkles:text-layout) and
        # std.parallelism's pool cross-compiled, otherwise built by nothing.
        text-demos-apk = config.packages.text-demos-apk;
        # The fileset explorer on the native arm, the repository as its root.
        fileset-explorer-apk = config.packages.fileset-explorer-apk;
      };
    };
}
