# `packages.tls-android-tests`: the unit tests of sparkles:tls and its stream
# adapter as an Android executable per ABI, linked against the static OpenSSL
# (openssl.nix). Run it with
#   adb push result/bin/x86_64/tls-tests /data/local/tmp/ && \
#   adb shell /data/local/tmp/tls-tests
#
# A program started this way has no Java virtual machine, and so covers the
# device's directory of authorities (docs/specs/tls/SPEC.md, TLV3). The trust
# manager needs an app: libs/tls-event-horizon/examples/android-verdict.d.
{ inputs, lib, ... }:
let
  androidHost = import ./host.nix { inherit inputs; };
in
{
  perSystem =
    { config, system, ... }:
    lib.optionalAttrs (androidHost system).supported {
      androidPackages.tls-android-tests = config.legacyPackages.buildDAndroidTests {
        pname = "tls-android-tests";
        exeName = "tls-tests";
        testedDirs = [
          "libs/tls/src"
          "libs/tls-event-horizon/src"
        ];
        srcDirs =
          config.legacyPackages.sparklesSources.libsClosure [
            "tls-event-horizon"
            "test-utils"
          ]
          ++ [ "libs/android/c" ];
        libraries = [
          {
            name = "event-horizon";
            package = "sparkles.event_horizon";
            dirs = [
              "libs/event-horizon/src"
              "libs/event-horizon-sys/src"
            ];
          }
        ];
        cFiles = [
          "libs/android/c/jni_c.c"
          "libs/tls/src/sparkles/tls/bridge.c"
        ];
        cIncludes = [ "${config.packages.openssl-android}/include" ];
        versions = [
          "Have_sparkles_android"
          "Have_sparkles_base"
          "Have_sparkles_event_horizon"
          "Have_sparkles_event_horizon_sys"
          "Have_sparkles_tls"
        ];
        extraLinkFlags =
          t:
          map (lib: "-L${lib}") [
            "${config.packages.openssl-android}/lib/${t.abi}/libssl.a"
            "${config.packages.openssl-android}/lib/${t.abi}/libcrypto.a"
            "${config.packages.libkqueue-android}/lib/${t.abi}/libkqueue.a"
            "-landroid"
          ];
        description = "sparkles:tls unit tests as Android executables, per ABI";
      };
    };
}
