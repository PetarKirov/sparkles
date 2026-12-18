# Sourced by the prototypes' scripts: the Vulkan drivers of Mesa 26.2.5 from
# the repository's pinned nixpkgs (the `nixpkgs` input in flake.lock),
# resolved through the flake rather than named by store path, so a fresh
# machine builds or substitutes them on first use.
#
#   rhi_icd <radv|radeon|lvp|kk>   the ICD manifest, for VK_DRIVER_FILES
#
# SPARKLES_RHI_MESA, when set, names the Mesa output to use instead. Sourcing
# exports it, so child scripts skip the lookup.

if [ -z "${SPARKLES_RHI_MESA:-}" ]; then
    SPARKLES_RHI_MESA=$(nix build --inputs-from "$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)" \
        --no-link --print-out-paths nixpkgs#mesa.out) || {
        echo "mesa.sh: cannot build the pinned nixpkgs' mesa" >&2
        exit 1
    }
    export SPARKLES_RHI_MESA
fi

rhi_icd() {
    local arch
    arch=$(uname -m)
    [ "$arch" = arm64 ] && arch=aarch64
    case "$1" in
    radv | radeon) echo "$SPARKLES_RHI_MESA/share/vulkan/icd.d/radeon_icd.$arch.json" ;;
    lvp) echo "$SPARKLES_RHI_MESA/share/vulkan/icd.d/lvp_icd.$arch.json" ;;
    kk) echo "$SPARKLES_RHI_MESA/share/vulkan/icd.d/kosmickrisp_mesa_icd.$arch.json" ;;
    *) echo "mesa.sh: unknown driver '$1'" >&2; return 1 ;;
    esac
}
