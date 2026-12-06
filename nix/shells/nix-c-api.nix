# The Nix C API `sparkles:nix` binds through ImportC, as the dev and CI
# shells provide it: the libraries to link, and a pkg-config path whose
# headers ImportC can parse. Exported as `legacyPackages.nixCApi`.
#
# Two Nixes (docs/specs/nix/SPEC.md §3):
#
# - Determinate Nix (the `determinate-nix-src` input), the default: its
#   `.pc` files keep their names, so `libs "nix-expr-c" …` in
#   libs/nix/dub.sdl finds them.
# - Upstream Nix, as nixpkgs builds it, for the `upstream` and
#   `unittest-upstream` configurations: every `nix-*-c` name in its `.pc`
#   files gains an `-upstream` suffix, so both sit on one PKG_CONFIG_PATH and
#   a configuration picks one by name.
#
# Only one of them may reach a process: both name their libraries
# `libnix*c.so` and their collector `libgc.so.1`, and Determinate's
# libnixexpr needs Determinate's patched Boehm GC.
{ inputs, ... }:
{
  perSystem =
    { pkgs, ... }:
    let
      inherit (pkgs) lib;

      cLibNames = [
        "nix-util-c"
        "nix-store-c"
        "nix-expr-c"
        "nix-fetchers-c"
        "nix-flake-c"
        "nix-main-c"
      ];

      # One Nix's C API: `cLibs`, its libraries by `.pc` name; `libs`, their
      # `out` outputs (the .so's, for linking); and `pkgConfig`, one prefix
      # with their headers and `.pc` files (`pkgConfigPath` is its directory
      # of `.pc` files).
      #
      # LDC's ImportC cannot parse the C23 `[[deprecated(...)]]` attribute that
      # `nix_api_value.h` / `nix_api_expr.h` put on the deprecated `Value`
      # typedef (which `sparkles:nix` does not use), so every dev output is
      # copied with the attribute stripped and its `.pc` repointed at the copy.
      # All headers are supplied via pkg-config (PKG_CONFIG_PATH), NOT via
      # buildInputs `.dev` outputs: the cc wrapper would otherwise inject the
      # unpatched include dirs into NIX_CFLAGS_COMPILE.
      mkNixCApi =
        {
          name,
          cLibs,
          suffix ? "",
        }:
        let
          renames = lib.optionalString (suffix != "") (
            lib.concatMapStringsSep " " (n: "-e '/^Requires/ s/\\b${n}\\b/${n}${suffix}/g'") cLibNames
          );
          # One prefix holding every header and `.pc` file of the six
          # libraries, so a shell, or a `nix build` of it, names one path.
          pkgConfig = pkgs.runCommand "nix-c-api-${name}" { } ''
            mkdir -p $out/include $out/lib/pkgconfig
            ${lib.concatMapStrings (n: ''
              cp -r --no-preserve=mode ${cLibs.${n}.dev}/include/. $out/include/
              for pc in ${cLibs.${n}.dev}/lib/pkgconfig/*.pc; do
                sed -E -e "s|${lib.escapeRegex "${cLibs.${n}.dev}"}|$out|g" ${renames} "$pc" \
                  > "$out/lib/pkgconfig/$(basename "$pc" .pc)${suffix}.pc"
              done
            '') cLibNames}
            for h in $out/include/nix_api_*.h; do
              sed -i -E 's/\[\[[^]]*\]\]//g' "$h"
            done
          '';
        in
        {
          inherit name pkgConfig;
          cLibs = lib.genAttrs cLibNames (n: cLibs.${n});
          libs = map (n: cLibs.${n}) cLibNames;
          pkgConfigPath = "${pkgConfig}/lib/pkgconfig";
        };

      # Determinate's components on Sparkles' nixpkgs, through its overlay
      # rather than its `packages` so the scope can be overridden. With
      # nixpkgs' Meson 1.12, a source under a subdirectory named like the
      # build directory is lost: libnixstore's `build/build-log.cc`, seen
      # from the build directory `build` as `../build/build-log.cc`, is
      # shortened to `build/build-log.cc` and not found (observed with
      # Determinate 3.24.5). Each component configures in `meson-build`.
      #
      # Patched with the source read hook (nix/patches/, pipeline CPD13):
      # every read an evaluation makes is told to the client, which keys
      # the CI planner's evaluation cache on them. The patch is Sparkles'
      # carried change on Determinate Nix, managed like the toolchain
      # forks' (docs/specs/toolchain/upstreaming.md).
      determinateComponents =
        ((pkgs.extend inputs.determinate-nix-src.overlays.internal).nixComponents2.overrideScope (
          _: prev: {
            mesonComponentOverrides = lib.composeExtensions prev.mesonComponentOverrides (
              _: _: { mesonBuildDir = "meson-build"; }
            );
          }
        )).appendPatches
          [ ../patches/determinate-source-read-hook.patch ];

      determinate = mkNixCApi {
        name = "determinate";
        cLibs = determinateComponents;
      };

      # nixpkgs' build, on cache.nixos.org: no source build.
      upstream = mkNixCApi {
        name = "upstream";
        cLibs = pkgs.nixVersions.latest.libs;
        suffix = "-upstream";
      };
    in
    {
      legacyPackages.nixCApi = {
        inherit determinate upstream;
        # Both Nixes, each reached only through its `.pc` files: their `-L`
        # flags name its library directories on the link line and in the
        # test binary's runpath. Neither belongs in a shell's packages, whose
        # library directories every link searches first.
        pkgConfigPath = lib.concatStringsSep ":" [
          determinate.pkgConfigPath
          upstream.pkgConfigPath
        ];
      };
    };
}
