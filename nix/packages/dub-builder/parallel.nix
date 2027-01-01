# `dub build` with every package compiled in parallel, for `buildSparklesApp`'s
# `parallelCompile` (nix/packages/build-sparkles-app.nix).
#
# dub starts one compiler at a time. `parallel-ldc2.d`, which it is given as its
# compiler, records each compile and runs them all together before the link;
# that file says how.
#
# Exposed as `legacyPackages.parallelDub.compilerFor ldc`: the stand-in, in front
# of `ldc`.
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
    in
    {
      legacyPackages.parallelDub = { inherit compilerFor; };
    };
}
