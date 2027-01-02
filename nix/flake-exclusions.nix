# Central manifest of opt-in / lazy flake inputs and package derivations.
#
# - `excludedFlakeInputs`: omitted from $SPARKLES_FLAKE_INPUT_* in nix/shells/default.nix
#   so `nix develop` and CI shells do not eagerly fetch multi-gigabyte corpora,
#   or inputs only an opt-in output reads.
# - `excludedCiPackages`: omitted from `packages.all-desktop` in nix/packages/all.nix
#   so CI's `nix build .#all-desktop` never builds/fetches opt-in benchmark data or runners.
let
  datasets = import ./packages/wired-bench-datasets.nix;
in
{
  # The external dataset catalog's inputs, nix-on-droid (read only by the
  # `terminal-nix-*` outputs, nix/packages/android/terminal-nix.nix), the
  # upstream nixpkgs tree (read only by Darwin's glfw3, nix/d-toolchain.nix),
  # and the UI research probes' sources (read only by
  # nix/packages/ui-research-probes.nix and the `ui-research` shell):
  excludedFlakeInputs = map (d: d.input) (builtins.filter (d: d ? input) datasets.external) ++ [
    "nix-on-droid"
    "nixpkgs-upstream-glfw"
    "clay-src"
    "imgui-src"
    "egui-src"
    "taffy-src"
  ];

  # Packages excluded from the desktop CI build aggregate:
  excludedCiPackages = [
    "wired-bench-medium-data"
    "run-wired-bench"
    # The FreeBSD image (~700 MiB), fetched only when the VM is wanted.
    "freebsd-vm"
    # Unfree fonts whose licence forbids redistributing them (nix/packages/font-unfree-corpus.nix).
    "sparkles-font-unfree-corpus"
    # The closed-source server of the live Rex tests (nix/packages/rex-server.nix).
    "rex-server"
    # Built, checked and pushed by CI's `static-apps` job (nix/packages/static-apps.nix).
    "hue-static"
    "terminal-static"
    # UI research probes in C, C++ and Rust (nix/packages/ui-research-probes.nix),
    # built on request to re-run a measurement.
    "imgui-large-clay-probe"
    "imgui-large-imgui-probe"
    "imgui-large-extent-probe"
    "imgui-large-egui-probe"
  ];
}
