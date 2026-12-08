# `shader-compile` (`EFX20`, `EFX25`): turns a dub package's single-source D
# shaders into the GLSL `sparkles:ui-raylib` loads. See apps/shader-compile.
#
# Its toolchain is invisible in its dub manifest, because the tool shells out
# to it:
#
#   * `ldc2-vulkan`: dlang.nix's `ldc-vulkan` — LDC with dcompute's Vulkan
#     target and the `@fragment` graphics stage (PetarKirov/ldc
#     `sparkles/main`), built against LLVM main with the SPIR-V
#     backend — under the name the tool looks for. Stock LDC has neither.
#   * spirv-tools (spirv-val, spirv-opt, spirv-dis), spirv-cross, glslang.
#     Their versions shape the output (an spirv-opt upgrade rewrites a branch),
#     so a build's GLSL is only as reproducible as their pins.
#
# It runs no dub: it resolves the device configuration in-process, with
# `sparkles:build-primitives`' resolver.
#
# The wrapper carries all of it, so
#
#     nix run .#shader-compile -- --package=libs/ui --out=libs/ui/generated/shaders
#
# generates the effect GLSL with no devshell and no local compiler build. A
# build does the same by itself (sparkles:ui's `gpu-effects` pre-generate step),
# and Nix builds it once as `.#ui-shaders` (./ui-shaders.nix). It builds wherever dlang.nix defines
# `ldc-vulkan` (Linux and macOS), and takes that package's platforms.
#
# `shader-compile-pinned` is the same tool built from the revision
# nix/shader-compile-pin.json names, as the test runner is pinned
# (nix/packages/test-runner.nix). The prebuilt shaders run it, so they depend
# on the tool's toolchain and the shaders' own package, never on the tool's
# sources: before, a change to `sparkles:build-primitives`, whose resolver the
# tool uses, rebuilt every shader output and every app that places them.
#
# `checks.shader-compile-agrees` (./ui-shaders.nix, a CI target) fails when the
# working tree's tool writes other shaders than the pinned one, so a change to
# the tool's output moves the pin in the same pull request: `rev` the pushed
# commit that changes it (GitHub keeps a pull request's commits fetchable),
# `hash` from `nix flake prefetch --json github:PetarKirov/sparkles/<rev>`.
# A change that keeps the output needs no move.
{ lib, ... }:
{
  perSystem =
    {
      config,
      inputs',
      pkgs,
      ...
    }:
    let
      pin = lib.importJSON ../shader-compile-pin.json;
      # Fetched at evaluation, like the test runner's pinned tree.
      pinnedSrc =
        builtins.fetchTree {
          type = "github";
          owner = "PetarKirov";
          repo = "sparkles";
          inherit (pin) rev;
          narHash = pin.hash;
        }
        // {
          name = "source";
        };
      wrapToolchain = exe: ''
        wrapProgram ${exe} \
          --prefix PATH : ${
            lib.makeBinPath [
              config.packages.ldc2-vulkan
              pkgs.spirv-tools
              pkgs.spirv-cross
              pkgs.glslang
            ]
          }
      '';
    in
    {
      packages = {
        # A symlink, not a wrapper script: LDC finds its `ldc2.conf` (and so
        # the dcompute druntime) from its resolved executable path. The
        # compiler without the wrapper that defaults `CC`: shaders are only
        # compiled (`-c`), never linked, so the closure carries no C compiler.
        ldc2-vulkan = pkgs.runCommand "ldc2-vulkan" { meta.mainProgram = "ldc2-vulkan"; } ''
          mkdir -p $out/bin
          ln -s ${lib.getExe' inputs'.dlang-nix.packages.ldc-vulkan.unwrapped "ldc2"} $out/bin/ldc2-vulkan
        '';

        shader-compile = config.legacyPackages.buildSparklesApp (finalAttrs: {
          pname = "shader-compile";
          version = "0.1.0";

          postFixup = wrapToolchain "$out/bin/${finalAttrs.pname}";

          meta = {
            description = "Compile a dub package's single-source D shaders to the GLSL sparkles:ui-raylib loads";
            mainProgram = finalAttrs.pname;
            inherit (inputs'.dlang-nix.packages.ldc-vulkan.meta) platforms;
          };
        });

        shader-compile-pinned = config.legacyPackages.buildSparklesApp (finalAttrs: {
          pname = "shader-compile";
          version = "pin-${builtins.substring 0 12 pin.rev}";
          appDir = "apps/shader-compile";
          src = pinnedSrc;
          sourceRoot = "${pinnedSrc.name}/apps/shader-compile";
          # The pinned tree's own lock, read at evaluation.
          dubLock = lib.importJSON "${pinnedSrc}/nix/dub-lock.json";
          postFixup = wrapToolchain "$out/bin/${finalAttrs.pname}";
          meta = {
            description = "shader-compile at the revision nix/shader-compile-pin.json names, which builds the prebuilt shaders";
            mainProgram = finalAttrs.pname;
            inherit (inputs'.dlang-nix.packages.ldc-vulkan.meta) platforms;
          };
        });
      };
    };
}
