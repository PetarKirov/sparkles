# The Rex server that sparkles:rex is checked against, opt-in (`TRX`,
# docs/specs/terminal/testing.md). It is closed source, so this package is never
# pushed to a binary cache: it is listed in `excludedCiPackages`
# (nix/flake-exclusions.nix), and the dev shell does not reference it. Point the
# live tests at it by hand:
#
#   SPARKLES_REX_SERVER=$(nix build --no-link --print-out-paths .#rex-server)/bin/rex \
#     dub test :rex -- -i rex.live
#
# The vendor's archive is addressed by commit. The revision is the one whose
# protocol reference the client follows: 1.1.0-preview.2, API revision 64.
{ lib, ... }:
{
  perSystem =
    { system, pkgs, ... }:
    lib.optionalAttrs (system == "x86_64-linux") {
      packages.rex-server = pkgs.stdenvNoCC.mkDerivation {
        pname = "rex-server";
        version = "1.1.0-preview.2";
        src = pkgs.fetchurl {
          url = "https://blob.superlogical.com/download/rex/preview/be7e4dfeaaa349aba882553a7f6ea50d7ee983e2/rex-linux-amd64.tar.gz";
          hash = "sha256-WTkS/pE7fUc5wNo1Hnw0mCaR6MgsutTezPUnQ4zQRSE=";
        };
        sourceRoot = ".";
        nativeBuildInputs = [ pkgs.autoPatchelfHook ];
        dontConfigure = true;
        dontBuild = true;
        # Only the server: its network plugins would open more than a local socket.
        installPhase = ''
          runHook preInstall
          install -Dm755 rex $out/bin/rex
          runHook postInstall
        '';
        meta.mainProgram = "rex";
      };
    };
}
