# `dub build` with every package compiled in parallel, for `buildSparklesApp`'s
# `parallelCompile` (nix/packages/build-sparkles-app.nix).
#
# dub starts one compiler at a time. `parallel-ldc2.d`, which it is given as its
# compiler, records each compile and runs them all together before the link;
# that file says how.
#
# Exposed as `legacyPackages.parallelDub`:
#
# - `compilerFor ldc`: the stand-in, in front of `ldc`.
# - `dmdArchives`: the static libraries of the DMD frontend, the largest
#   dependency whose source no commit here changes. It is its own derivation,
#   of nothing but the lock's `dmd` entry and the compiler, so it is built when
#   either moves and every program that links the frontend takes it from the
#   cache.
{ lib, ... }:
{
  perSystem =
    { config, pkgs, ... }:
    let
      ldc = pkgs.ldc.reproducible;

      # Built by the compiler it stands in front of, from one file on Phobos.
      parallelLdc =
        pkgs.runCommand "parallel-ldc2"
          {
            nativeBuildInputs = [
              ldc
              pkgs.lld-sparkles
            ];
            env = config.legacyPackages.d-toolchain.env;
            disallowedReferences = [ ldc ];
          }
          ''
            flags="-preview=in -preview=dip1000 -w"
            cp ${./parallel-ldc2.d} parallel-ldc2.d
            ldc2 $flags -unittest -main -of=unittests parallel-ldc2.d
            ./unittests
            mkdir -p $out/libexec
            ldc2 $flags -O -of=$out/libexec/parallel-ldc2 parallel-ldc2.d
            rm -f $out/libexec/*.o
          '';

      # dub knows a compiler by its file's name, so the stand-in is `ldc2` too.
      compilerFor =
        real:
        pkgs.writeShellScriptBin "ldc2" ''
          export PARALLEL_LDC_REAL=${lib.getExe real}
          exec ${parallelLdc}/libexec/parallel-ldc2 "$@"
        '';

      lock = lib.importJSON ../../dub-lock.json;
      dmd = lock.dependencies.dmd;
      # A program that would link the whole frontend: dub plans its libraries,
      # `dmd:lexer`'s configuration step included, as it does for `ci`.
      dmdRoot = pkgs.writeTextDir "dub.sdl" ''
        name "dmd-archives"
        targetType "executable"
        dependency "dmd:frontend" repository="git+${dmd.repository}" version="${dmd.version}"
        buildType "checked" {
            buildOptions "optimize" "inline" "debugInfo"
        }
      '';
    in
    {
      legacyPackages.parallelDub = {
        inherit compilerFor;

        dmdArchives = pkgs.buildDubPackage {
          pname = "dmd-archives";
          version = builtins.substring 0 12 dmd.version;
          src = dmdRoot;
          dubLock.dependencies = { inherit dmd; };
          compiler = ldc;
          env = config.legacyPackages.d-toolchain.env // {
            PARALLEL_LDC_NO_DEBUG_INFO = "1";
            PARALLEL_LDC_LIBRARIES_ONLY = "1";
          };
          nativeBuildInputs = [
            pkgs.gitMinimal
            pkgs.lld-sparkles
          ];
          dubBuildType = "checked";
          preBuild = ''
            chmod -R u+w "$NIX_BUILD_TOP"
            mkdir -p source "$out" "$NIX_BUILD_TOP/compiles"
            echo 'void main() {}' > source/app.d
            # The last one wins, and the configure phase set its own.
            dubFlags+=("--compiler=${lib.getExe (compilerFor ldc)}")
            export PARALLEL_LDC_QUEUE="$NIX_BUILD_TOP/compiles" PARALLEL_LDC_SAVE="$out"
          '';
          dontInstall = true;
          # Object code, not programs: nothing to strip or to patch.
          dontFixup = true;
          disallowedReferences = [ ];
          meta.description = "The DMD frontend's static libraries, for programs built with parallelCompile";
        };
      };
    };
}
