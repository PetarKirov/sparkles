#!/usr/bin/env bash
# The checks of docs/specs/http/testing.md on Android: the tests of the client and of what
# stands on it, started from `adb shell`, then the app that fetches a page with HTTPS. Run
# from the repository root inside the Android shell, with an emulator already booted:
#
#   nix develop .#android -c hue-emulator -no-window &
#   nix develop .#android -c libs/http-event-horizon/scripts/verify-android-emulator.sh
#
# It targets the first `emulator-*` device; ANDROID_SERIAL names another. The app needs a
# network.
set -euo pipefail

system="$(nix eval --raw --impure --expr builtins.currentSystem)"
app=".#legacyPackages.${system}.androidExamples.http-event-horizon.android-fetch${APK_VARIANT:+.$APK_VARIANT}"
mapfile -t built < <(nix build --no-link --print-out-paths .#rex-android-tests "$app")
package="$(nix eval --raw "$app.applicationId")"

if [ -z "${ANDROID_SERIAL:-}" ]; then
  ANDROID_SERIAL="$(adb devices | awk '/^emulator-[0-9]+\tdevice$/ {print $1; exit}')"
  if [ -z "$ANDROID_SERIAL" ]; then
    echo "no booted emulator; start one with: nix develop .#android -c hue-emulator -no-window &" >&2
    exit 2
  fi
fi
export ANDROID_SERIAL
adb wait-for-device
until [ "$(adb shell getprop sys.boot_completed | tr -d '\r')" = 1 ]; do sleep 2; done

abi="$(adb shell getprop ro.product.cpu.abi | tr -d '\r')"
echo ">> the tests on $ANDROID_SERIAL ($abi) ..."
adb push "${built[0]}/bin/$abi/rex-tests" /data/local/tmp/rex-tests >/dev/null
adb shell 'cd /data/local/tmp && TMPDIR=/data/local/tmp ./rex-tests'

echo ">> $package ..."
adb install -r "${built[1]}"/*.apk >/dev/null
adb shell am force-stop "$package"
adb logcat -c
adb shell am start -W -n "$package/android.app.NativeActivity" >/dev/null
for _ in $(seq 1 120); do
  log="$(adb logcat -d -s sparkles-http:V)"
  case "$log" in *'sparkles-http: ok: '* | *'sparkles-http: failed: '*) break ;; esac
  sleep 0.5
done
sed -n 's/.*sparkles-http *: //p' <<<"$log"
adb shell am force-stop "$package"
grep -q 'sparkles-http: ok: ' <<<"$log"
echo ">> sparkles:http-event-horizon verified on $ANDROID_SERIAL."
