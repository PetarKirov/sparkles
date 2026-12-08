# Generated shaders, built once per package that generates them:
#
#   * `ui-shaders`: sparkles:ui's effect GLSL and SPIR-V;
#   * `vulkan-wsi-shaders`: sparkles:vulkan-wsi's triangle SPIR-V;
#   * `ui-vulkan-shaders`: sparkles:ui-vulkan's canvas SPIR-V.
#
# Each package's opt-in configuration (`gpu-effects`, `gpu-shaders`)
# generates its shaders at build time (a `preGenerateCommands` step running
# `shader-compile --if-stale`), which takes the dcompute-enabled LDC. Nix
# builds do not repeat that per app: these derivations run the tool once, and
# every build that reaches the configuration gets the output copied into the
# package's `generated/shaders/` with a `prebuilt` stamp
# (`sparklesSources.placeUiShaders`, `placeVulkanWsiShaders`), which the step
# takes as fresh. So no app derivation needs LLVM in its build closure, and
# the Android build — which bypasses dub — string-imports the same files.
#
# Linux and macOS: that is where dlang.nix defines `ldc-vulkan`.
{ lib, ... }:
{
  perSystem =
    {
      config,
      pkgs,
      inputs',
      ...
    }:
    let
      inherit (config.legacyPackages.sparklesSources) libsClosure sourceForWith;

      # Copies a generated-shaders package, with its `prebuilt` stamp, into
      # `libs/<lib>/generated/shaders/` of the source tree at `rootDir`.
      placeShaders =
        {
          package,
          lib',
          exts,
        }:
        rootDir:
        stubShaderCompile rootDir
        + ''
          chmod -R u+w "${rootDir}"
          install -d "${rootDir}/libs/${lib'}/generated/shaders"
          cp ${lib.concatMapStringsSep " " (ext: "${package}/*.${ext}") exts} ${package}/.stamp \
            "${rootDir}/libs/${lib'}/generated/shaders/"
        '';

      # The output of `shader-compile` for the package `libs/<lib>`, whose
      # device-only entry points (if any) are in `extraDirs`. The tool is the
      # pinned one (`shader-compile-pinned`), so the output depends on the
      # package's closure (sources and recipes), the device entry points and
      # the toolchain the tool's wrapper names: not on the tool's sources.
      # `shader-compile-agrees` builds the same with the working tree's tool.
      prebuiltShaders =
        {
          pname,
          lib',
          extraDirs ? [ ],
          description,
          tool ? config.packages.shader-compile-pinned,
        }:
        pkgs.stdenvNoCC.mkDerivation {
          inherit pname;
          version = "0.1.0";
          src = sourceForWith (extraDirs ++ libsClosure [ lib' ]) [ ];
          nativeBuildInputs = [ tool ];
          dontConfigure = true;
          buildPhase = ''
            runHook preBuild
            export HOME=$TMPDIR
            shader-compile --package=libs/${lib'} --out=$out --quiet
            # Taken as fresh wherever it is copied: the output is this
            # derivation's, not the copy's to re-derive.
            echo prebuilt > $out/.stamp
            runHook postBuild
          '';
          dontInstall = true;
          dontFixup = true;
          meta = {
            inherit description;
            platforms = lib.platforms.linux ++ lib.platforms.darwin;
          };
        };

      # What a build that places the shaders gets as `apps/shader-compile`:
      # the pre-generate step (`$DUB run --root=…/apps/shader-compile -- …
      # --if-stale`) runs it, and the placed `prebuilt` stamp is all it has
      # to find. Standing in for the tool keeps its sources, and
      # `sparkles:build-primitives` with them, out of every app's inputs.
      stubShaderCompile = rootDir: ''
        chmod -R u+w "${rootDir}/apps/shader-compile" 2>/dev/null || true
        rm -rf "${rootDir}/apps/shader-compile"
        install -d "${rootDir}/apps/shader-compile/stub"
        cp ${shaderCompileStub}/dub.sdl "${rootDir}/apps/shader-compile/dub.sdl"
        cp ${shaderCompileStub}/app.d "${rootDir}/apps/shader-compile/stub/app.d"
      '';
      shaderCompileStub = pkgs.symlinkJoin {
        name = "shader-compile-stub";
        paths = [
          (pkgs.writeTextDir "dub.sdl" ''
            name "shader-compile"
            targetType "executable"
            sourcePaths "stub"
            mainSourceFile "stub/app.d"
          '')
          (pkgs.writeTextDir "app.d" ''
            // Stands in for shader-compile where Nix placed prebuilt shaders
            // (nix/packages/ui-shaders.nix): the output directory must hold them.
            import std.algorithm.searching : startsWith;
            import std.file : exists, readText;
            import std.stdio : stderr;
            import std.string : strip;

            int main(string[] args)
            {
                foreach (a; args[1 .. $])
                    if (a.startsWith("--out="))
                    {
                        const stamp = a["--out=".length .. $] ~ "/.stamp";
                        if (stamp.exists && stamp.readText.strip == "prebuilt")
                            return 0;
                        stderr.writeln("shader-compile (Nix stand-in): no prebuilt shaders at ", stamp);
                        return 1;
                    }
                stderr.writeln("shader-compile (Nix stand-in): no --out");
                return 1;
            }
          '')
        ];
      };

      # Each package's shader set, by the package that builds it.
      shaderSets = {
        ui-shaders = {
          pname = "ui-shaders";
          lib' = "ui";
          extraDirs = [ "libs/ui/shaders" ];
          description = "sparkles:ui's effect fragment shaders, GLSL and SPIR-V generated from their single-source D";
        };
        vulkan-wsi-shaders = {
          pname = "vulkan-wsi-shaders";
          lib' = "vulkan-wsi";
          description = "sparkles:vulkan-wsi's triangle shaders, SPIR-V generated from their D";
        };
        ui-vulkan-shaders = {
          pname = "ui-vulkan-shaders";
          lib' = "ui-vulkan";
          extraDirs = [ "libs/ui-vulkan/shaders" ];
          description = "sparkles:ui-vulkan's canvas shaders, SPIR-V generated from their D";
        };
      };
    in
    {
      # Where a build's source tree gets the generated shaders. sparkles:ui's
      # `gpu-effects` configuration generates its effect GLSL in a
      # pre-generate step that takes the dcompute-enabled LDC; Nix runs that
      # once (`ui-shaders`) and every build that reaches the configuration
      # (through `sparkles:ui-raylib`, whose dependents select it) gets the
      # output copied in, so the step finds it fresh and no app build needs
      # LLVM. The step still builds the tool to read the stamp, hence its
      # sources. (The closure is read from the manifests, so it can
      # over-approximate: an unused copy, nothing more.) sparkles:ui-vulkan's
      # canvas SPIR-V likewise, for every build that reaches the native
      # canvas, and sparkles:vulkan-wsi's `gpu-shaders` configuration, which
      # the triangle examples select. Re-exported by `sparklesSources`.
      legacyPackages.uiShaderPlacement = rec {
        # ui-raylib and ui-vulkan both select `gpu-effects`: the GLSL for the
        # one, the SPIR-V for the other.
        needsUiShaders =
          srcDirs: builtins.elem "libs/ui-raylib/src" srcDirs || builtins.elem "libs/ui-vulkan/src" srcDirs;
        needsUiVulkanShaders = srcDirs: builtins.elem "libs/ui-vulkan/src" srcDirs;
        placeUiShaders = placeShaders {
          package = config.packages.ui-shaders;
          lib' = "ui";
          exts = [
            "frag"
            "spv"
          ];
        };
        placeUiVulkanShaders = placeShaders {
          package = config.packages.ui-vulkan-shaders;
          lib' = "ui-vulkan";
          exts = [ "spv" ];
        };
        placeVulkanWsiShaders = placeShaders {
          package = config.packages.vulkan-wsi-shaders;
          lib' = "vulkan-wsi";
          exts = [ "spv" ];
        };
      };

      packages = lib.mapAttrs (_: prebuiltShaders) shaderSets;

      # Whether the working tree's `shader-compile` writes what the pinned one
      # wrote, for every shader set. Nix's apps place the pinned tool's
      # shaders while a developer's build runs the working tree's, so a change
      # to the tool's output, or to `sparkles:build-primitives`' resolver it
      # uses, fails here until the pin moves (nix/shader-compile-pin.json).
      checks.shader-compile-agrees =
        pkgs.runCommand "shader-compile-agrees"
          {
            meta.platforms = lib.platforms.linux ++ lib.platforms.darwin;
          }
          ''
            status=0
            ${lib.concatStrings (
              lib.mapAttrsToList (
                name: set:
                let
                  current = prebuiltShaders (
                    set
                    // {
                      pname = "${name}-current";
                      tool = config.packages.shader-compile;
                    }
                  );
                in
                ''
                  if ! diff -r --exclude=.stamp ${config.packages.${name}} ${current}; then
                    echo "${name}: the working tree's shader-compile writes other shaders than the pinned one" >&2
                    status=1
                  fi
                ''
              ) shaderSets
            )}
            if [ "$status" != 0 ]; then
              echo "Nix's prebuilt shaders come from the tool nix/shader-compile-pin.json names:" >&2
              echo "move the pin to a commit with this change (docs/guidelines/AGENTS.md, Pitfalls)." >&2
              exit 1
            fi
            touch $out
          '';
    };
}
