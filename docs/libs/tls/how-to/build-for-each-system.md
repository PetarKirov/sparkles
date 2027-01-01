# Build for each system

`sparkles:tls` is D and C source over OpenSSL 3.5 or later, or AWS-LC. Which one is
chosen by the configuration of the package, and where the library comes from depends on
the system.

| System  | Library                                       | Comes from                                                    |
| ------- | --------------------------------------------- | ------------------------------------------------------------- |
| Linux   | OpenSSL, shared; or AWS-LC                    | `pkg-config`: the dev shell, or the distribution              |
| macOS   | as on Linux                                   | `pkg-config`: the dev shell, or Homebrew                      |
| Android | OpenSSL, static, inside the app's own library | the package `openssl-android` of the flake, for both ABIs     |
| Windows | OpenSSL, static                               | vcpkg on Windows; `nix/packages/openssl-win32.nix` from Linux |

## Use AWS-LC

```sdl
dependency "sparkles:tls" version="*"
subConfiguration "sparkles:tls" "aws-lc"
```

Every part of a program must agree on one of the two. An idle connection takes about
59 KiB with OpenSSL and 14 KiB with AWS-LC ([measurements](../../../research/http/tls.md)).

## Build on Windows

Import the library and its headers through the variables that the compilers read:

```powershell
vcpkg install openssl:x64-windows-static
$root = "$env:VCPKG_INSTALLATION_ROOT\installed\x64-windows-static"
$env:INCLUDE = "$env:INCLUDE;$root\include"
$env:LIB = "$env:LIB;$root\lib"
dub build
```

The triplet matters. LDC links the static C runtime, and a library built for the dynamic
one fails to link with undefined `__imp_` symbols.

From Linux, `nix develop .#win32` has `win32-ldc2` and sets both variables. Wine runs the
result, but it answers some questions about certificates otherwise than Windows does.

## Build for Android

An example with `platforms "android"` whose recipe names `sparkles:tls` gets OpenSSL linked into
its APK, and with `sparkles:tls-event-horizon` also the permission
`android.permission.INTERNET`
([`examples.nix`](../../../../nix/packages/android/examples.nix)). An app with a package of its
own does the same there: it links `openssl-android`, compiles `libs/tls/src/sparkles/tls/bridge.c`,
and asks for the permission. To run the checks on an emulator:

```bash
nix develop .#android -c hue-emulator -no-window &
nix develop .#android -c libs/tls-event-horizon/scripts/verify-android-emulator.sh
```
