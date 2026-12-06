# The iroh bridge of `sparkles:iroh-send`, written as nixpkgs writes a package
# (callPackage with nixpkgs' own arguments): `libsparkles_iroh_send.so`, which
# the fileset explorer and `fsx` load at run time to send and to receive a
# collection as `sendme` does, and with `withOracle`, `iroh-collection`, the
# oracle of the D collection (content addressing `CAI1`).
#
# Both are built inside `sendme`'s own source tree, as targets of its package,
# against its Cargo.lock with one edge more: the receive half names bao-tree,
# which the lock already holds through iroh-blobs, so no crate is added and
# the vendored sources are the ones the upstream lock names.
#
# That lock is committed (`sendme-Cargo.lock`) rather than derived from
# `sendme.src` while evaluating: reading a built file at evaluation time is an
# import-from-derivation, and CI evaluates with it forbidden. `postPatch`
# derives the lock again from the tree it builds and compares, so a `sendme`
# that nixpkgs moves fails the build, naming the file to regenerate, rather
# than building against a stale lock.
{
  lib,
  stdenv,
  rustPlatform,
  sendme,
  withOracle ? false,
}:
let
  bridge = ./rust;
  lock = ./sendme-Cargo.lock;
  # Shared with the Android build (nix/packages/android/iroh-send.nix): the
  # bridge's sources and targets added to sendme's tree, the committed lock
  # checked against upstream's with the one edge added, and put in place.
  postPatch = ''
    cp ${bridge}/sparkles_iroh_send.rs ${bridge}/sparkles_iroh_receive.rs ${bridge}/iroh_collection.rs src/
    cat ${bridge}/targets.toml >> Cargo.toml
    sed '/^name = "sendme"$/,/^]$/ s/^ "anyhow",$/ "anyhow",\n "bao-tree",/' Cargo.lock > Cargo.lock.patched
    if ! cmp -s Cargo.lock.patched ${lock}; then
      echo "libs/iroh-send/sendme-Cargo.lock is not sendme ${sendme.version}'s Cargo.lock with bao-tree added to sendme's dependencies; regenerate it with this sed over sendme's Cargo.lock:" >&2
      diff -u ${lock} Cargo.lock.patched >&2 || true
      exit 1
    fi
    rm Cargo.lock.patched
    cp ${lock} Cargo.lock
  '';
in
rustPlatform.buildRustPackage {
  pname = "sparkles-iroh-send";
  inherit (sendme) version src;
  cargoLock.lockFile = lock;
  inherit postPatch;

  cargoBuildFlags = [
    "--lib"
  ]
  ++ lib.optionals withOracle [
    "--bin"
    "iroh-collection"
  ];
  doCheck = false;

  # The library, and the oracle when asked for; `sendme`'s own binary is not
  # installed.
  postInstall = ''
    mkdir -p $out/lib
    find target -name libsparkles_iroh_send${stdenv.hostPlatform.extensions.sharedLibrary} -path '*/release/*' -exec cp {} $out/lib/ \;
    ${lib.optionalString (!withOracle) "rm -rf $out/bin"}
  '';

  passthru = { inherit lock postPatch; };

  meta = {
    description = "sendme's send and receive, as a library a D program loads at run time";
    license = with lib.licenses; [
      mit
      asl20
    ];
  }
  // lib.optionalAttrs withOracle { mainProgram = "iroh-collection"; };
}
