#!/usr/bin/env bash
# The checks of docs/specs/tls/testing.md on Android: the unit tests, started
# from `adb shell` and so without a Java virtual machine, then the app that asks
# the platform's trust manager. Run from the repository root inside the Android
# shell, with an emulator already booted:
#
#   nix develop .#android -c hue-emulator -no-window &
#   nix develop .#android -c libs/tls-event-horizon/scripts/verify-android-emulator.sh
#
# It targets the first `emulator-*` device; ANDROID_SERIAL names another.
set -euo pipefail

system="$(nix eval --raw --impure --expr builtins.currentSystem)"
app=".#legacyPackages.${system}.androidExamples.tls-event-horizon.android-verdict${APK_VARIANT:+.$APK_VARIANT}"
mapfile -t built < <(nix build --no-link --print-out-paths .#tls-android-tests "$app")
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
echo ">> the unit tests on $ANDROID_SERIAL ($abi) ..."
adb push "${built[0]}/bin/$abi/tls-tests" /data/local/tmp/tls-tests >/dev/null
adb shell 'cd /data/local/tmp && TMPDIR=/data/local/tmp ./tls-tests'

echo ">> $package ..."
adb install -r "${built[1]}"/*.apk >/dev/null
adb shell am force-stop "$package"
adb logcat -c
adb shell am start -W -n "$package/android.app.NativeActivity" >/dev/null
for _ in $(seq 1 120); do
  log="$(adb logcat -d -s sparkles-tls:V)"
  case "$log" in *'sparkles-tls: ok: '* | *'sparkles-tls: failed: '*) break ;; esac
  sleep 0.5
done
sed -n 's/.*sparkles-tls *: //p' <<<"$log"
adb shell am force-stop "$package"
grep -q 'sparkles-tls: ok: ' <<<"$log"
echo ">> sparkles:tls verified on $ANDROID_SERIAL."
