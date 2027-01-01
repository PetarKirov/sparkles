#!/usr/bin/env bash
#
# Install OpenSSL's static libraries on a Windows runner, and let the compiler
# and the linker find them for the rest of the job: what `sparkles:tls` needs
# there (docs/specs/tls/SPEC.md, TLL2).
#
# vcpkg builds it from source, with the port that the runner's image carries.
# The triplet has static libraries, the static C runtime as LDC links it, and
# no debug build. Point VCPKG_DEFAULT_BINARY_CACHE at a directory that outlives
# the job, and the next one unpacks the result instead.
set -euo pipefail

# shellcheck source=ci/lib/common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

vcpkg=$(cygpath -u "${VCPKG_INSTALLATION_ROOT:-C:/vcpkg}")
if [ ! -x "$vcpkg/vcpkg.exe" ]; then # CircleCI's image has none
  git clone --depth 1 https://github.com/microsoft/vcpkg "$vcpkg"
  "$vcpkg/bootstrap-vcpkg.bat" -disableMetrics
fi
triplet=x64-windows-static-release

if [ -n "${VCPKG_DEFAULT_BINARY_CACHE:-}" ]; then
  mkdir -p "$(cygpath -u "$VCPKG_DEFAULT_BINARY_CACHE")"
fi

ci_group "vcpkg install openssl:$triplet"
"$vcpkg/vcpkg.exe" install "openssl:$triplet"
ci_endgroup

installed=$vcpkg/installed/$triplet
[ -f "$installed/lib/libssl.lib" ] || ci_die "no static OpenSSL in $installed"

# cl.exe and link.exe search these after their own directories.
ci_export INCLUDE "$(cygpath -w "$installed/include");${INCLUDE:-}"
ci_export LIB "$(cygpath -w "$installed/lib");${LIB:-}"
