# P8's oracle on aarch64-linux, as a Nix build: on a Mac, nix-darwin's
# linux-builder runs it (a QEMU VM on the host's cores). From the repository's
# root, with any nonce to force a rerun:
#
#   nix build --impure -L --expr \
#     "import ./docs/research/rhi/experiments/p8-counter-bound/linux-builder.nix \
#        { repo = $PWD; nonce = \"$(date +%s)\"; }" && cat result
#
# The compiler is the pinned nixpkgs' `ldc`, not the dev shell's fork: the
# experiment and base.sync's sources need nothing newer.
{ repo, nonce }:
let
  flake = builtins.getFlake "git+file://${toString repo}";
  pkgs = flake.inputs.nixpkgs.legacyPackages.aarch64-linux;
  keep = [
    "libs"
    "libs/base"
    "libs/base/src"
    "libs/base/src/sparkles"
    "libs/base/src/sparkles/base"
    "libs/base/src/sparkles/base/sync"
    "docs"
    "docs/research"
    "docs/research/rhi"
    "docs/research/rhi/experiments"
    "docs/research/rhi/experiments/p8-counter-bound"
  ];
  src = builtins.path {
    path = repo;
    name = "p8-sources";
    filter =
      path: type:
      let
        rel = pkgs.lib.removePrefix "${toString repo}/" (toString path);
        under = prefix: pkgs.lib.hasPrefix "${prefix}/" rel;
      in
      builtins.elem rel keep
      || under "libs/base/src/sparkles/base/sync"
      || under "docs/research/rhi/experiments/p8-counter-bound";
  };
in
pkgs.runCommandCC "p8-counter-bound-${nonce}"
  {
    nativeBuildInputs = [ pkgs.ldc ];
  }
  ''
    cp -r ${src} repo
    chmod -R u+w repo
    export TMPDIR=$PWD
    {
      echo "nproc: $(nproc); ldc2 $(ldc2 --version | head -1)"
      ldc2 -of=check repo/docs/research/rhi/experiments/p8-counter-bound/tools/check-counter-bound.d
      ./check --asm | grep -E ", (reader|writer):"
      ./check
      echo "exit status: $?"
    } > $out 2>&1 || true
  ''
