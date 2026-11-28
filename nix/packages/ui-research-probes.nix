# The immediate-mode large-view probes in C, C++ and Rust
# (docs/research/ui-virtualization/experiments/imgui-large/, measured in
# docs/research/ui-virtualization/immediate-mode-large-views.md): each is built
# from its committed source against the toolkit revision that page cites, a
# flake input. Opt-in: the CI aggregate skips them and the default shell leaves
# their sources unfetched (nix/flake-exclusions.nix). Run one with
# `nix run .#imgui-large-imgui-probe -- <scenario> <N>`.
{ inputs, ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    let
      probes = ../../docs/research/ui-virtualization/experiments/imgui-large;

      # A single-file C or C++ probe; `build` compiles it in the source dir.
      ccProbe =
        {
          name,
          build,
          description,
        }:
        pkgs.stdenv.mkDerivation {
          pname = "imgui-large-${name}";
          version = "0.1.0";
          src = probes + "/${name}";
          buildPhase = ''
            runHook preBuild
            ${build}
            runHook postBuild
          '';
          installPhase = ''
            runHook preInstall
            install -Dm755 ${name} $out/bin/${name}
            runHook postInstall
          '';
          meta = {
            inherit description;
            mainProgram = name;
          };
        };
    in
    {
      packages = {
        # Clay is a single header; the probe defines CLAY_IMPLEMENTATION.
        imgui-large-clay-probe = ccProbe {
          name = "clay-probe";
          build = "$CC -O2 -g -I${inputs.clay-src} main.c -o clay-probe";
          description = "Per-frame CPU cost of large views in Clay";
        };

        # Dear ImGui's core sources, a null backend, asserts left on.
        imgui-large-imgui-probe = ccProbe {
          name = "imgui-probe";
          build = ''
            $CXX -O2 -g -I${inputs.imgui-src} main.cpp \
              ${
                lib.concatMapStringsSep " " (f: "${inputs.imgui-src}/${f}.cpp") [
                  "imgui"
                  "imgui_draw"
                  "imgui_tables"
                  "imgui_widgets"
                ]
              } -o imgui-probe
          '';
          description = "Per-frame CPU cost of large views in Dear ImGui";
        };

        imgui-large-extent-probe = ccProbe {
          name = "extent-probe";
          build = "$CXX -O2 main.cpp -o extent-probe";
          description = "Locating the visible range over variable row heights";
        };

        # egui is a path dependency (`egui-src/crates/egui`): the source tree is
        # the probe with the pinned egui checkout linked in beside it, as
        # `run.sh` links it for a `cargo` build in the shell.
        imgui-large-egui-probe = pkgs.rustPlatform.buildRustPackage {
          pname = "imgui-large-egui-probe";
          version = "0.1.0";
          src = pkgs.runCommand "egui-probe-src" { } ''
            cp -r ${probes + "/egui-probe"} $out
            chmod -R u+w $out
            ln -s ${inputs.egui-src} $out/egui-src
          '';
          cargoLock.lockFile = probes + "/egui-probe/Cargo.lock";
          doCheck = false;
          meta = {
            description = "Per-frame CPU cost of large views in egui";
            mainProgram = "egui-probe";
          };
        };
      };
    };
}
