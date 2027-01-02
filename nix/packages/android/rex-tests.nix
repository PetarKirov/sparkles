# `packages.rex-android-tests`: the tests of the HTTP client, of the WebSocket
# client and of sparkles:rex as one Android executable per ABI, linked against
# the static OpenSSL (openssl.nix) and the decoders (decoders.nix). Run it with
#   adb push result/bin/x86_64/rex-tests /data/local/tmp/ && \
#   adb shell /data/local/tmp/rex-tests
#
# The servers of these tests are in the same program, so the emulator needs no
# network. The judgement of a certificate by the trust manager needs an app:
# see tls-tests.nix.
{ inputs, lib, ... }:
let
  androidHost = import ./host.nix { inherit inputs; };
in
{
  perSystem =
    { config, system, ... }:
    lib.optionalAttrs (androidHost system).supported {
      androidPackages.rex-android-tests = config.legacyPackages.buildDAndroidTests {
        pname = "rex-android-tests";
        exeName = "rex-tests";
        testedDirs = [
          "libs/content-coding/src"
          "libs/content-coding/test"
          "libs/http-event-horizon/src"
          "libs/http-event-horizon/test"
          "libs/rex/src"
          "libs/websocket-event-horizon/test"
        ];
        srcDirs =
          config.legacyPackages.sparklesSources.libsClosure [
            "content-coding"
            "rex"
            "test-utils"
          ]
          ++ [ "libs/android/c" ];
        stringImportDirs = [ "libs/content-coding/test/vectors" ];
        libraries = [
          {
            name = "event-horizon";
            package = "sparkles.event_horizon";
            dirs = [
              "libs/event-horizon/src"
              "libs/event-horizon-sys/src"
            ];
          }
          {
            # Its tests need packages that the client does not.
            name = "wired";
            package = "sparkles.wired";
            dirs = [ "libs/wired/src" ];
          }
        ];
        cFiles = [
          "libs/android/c/jni_c.c"
          "libs/tls/src/sparkles/tls/bridge.c"
        ];
        cIncludes = [ "${config.packages.openssl-android}/include" ];
        versions = [
          "ContentCodingBrotli"
          "ContentCodingZstd"
          "Have_sparkles_android"
          "Have_sparkles_base"
          "Have_sparkles_event_horizon"
          "Have_sparkles_event_horizon_sys"
          "Have_sparkles_http"
          "Have_sparkles_http_event_horizon"
          "Have_sparkles_tls"
          "Have_sparkles_tls_event_horizon"
          "Have_sparkles_websocket"
          "Have_sparkles_websocket_event_horizon"
          "Have_sparkles_wired"
        ];
        extraLinkFlags =
          t:
          map (lib: "-L${lib}") [
            "${config.packages.openssl-android}/lib/${t.abi}/libssl.a"
            "${config.packages.openssl-android}/lib/${t.abi}/libcrypto.a"
            "${config.packages.decoders-android}/lib/${t.abi}/libbrotlidec.a"
            "${config.packages.decoders-android}/lib/${t.abi}/libbrotlicommon.a"
            "${config.packages.decoders-android}/lib/${t.abi}/libzstd.a"
            "${config.packages.libkqueue-android}/lib/${t.abi}/libkqueue.a"
            "-landroid"
          ];
        description = "The HTTP, WebSocket and Rex clients' tests as Android executables, per ABI";
      };
    };
}
