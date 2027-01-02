# The decoders of brotli and Zstandard cross-built for Android, three static
# archives per ABI, for `sparkles:content-coding`. The sources are those of
# `pkgs.brotli` and `pkgs.zstd`, and only the parts that decode.
{ inputs, lib, ... }:
let
  # Whether this system can build Android at all (./host.nix).
  androidHost = import ./host.nix { inherit inputs; };
in
{
  perSystem =
    {
      config,
      pkgs,
      system,
      ...
    }:
    let
      ndk = config.legacyPackages.androidNdk;

      decoders-android = pkgs.stdenv.mkDerivation {
        pname = "decoders-android";
        version = "${pkgs.brotli.version}-${pkgs.zstd.version}";
        unpackPhase = ''
          runHook preUnpack
          mkdir brotli zstd
          ${lib.concatMapStrings (p: "cp -r ${pkgs.srcOnly p}/. ${p.pname}/ && chmod -R u+w ${p.pname}\n") [
            pkgs.brotli
            pkgs.zstd
          ]}
          runHook postUnpack
        '';
        dontConfigure = true;

        # Target code: the host's strip/ranlib must not touch it (ndk.nix).
        dontStrip = true;
        disallowedReferences = ndk.toolchainPaths;

        buildPhase = ''
          runHook preBuild
          archive() { # <abi> <compiler> <library> <source>...
            local abi=$1 cc=$2 name=$3 objects=() source object
            shift 3
            for source; do
              object=out/$abi/$name/$(basename $source .c).o
              mkdir -p $(dirname $object)
              $cc -O2 -fPIC ${ndk.cPrefixMapFlags} -Ibrotli/c/include \
                -DXXH_NAMESPACE=ZSTD_ -DZSTD_DISABLE_ASM=1 -DZSTD_LEGACY_SUPPORT=0 -c $source -o $object
              objects+=($object)
            done
            mkdir -p $out/lib/$abi
            ${ndk.ar} rcsD $out/lib/$abi/lib$name.a "''${objects[@]}"
          }
          ${lib.concatMapStrings (t: ''
            archive ${t.abi} ${t.cc} brotlicommon brotli/c/common/*.c
            archive ${t.abi} ${t.cc} brotlidec brotli/c/dec/*.c
            archive ${t.abi} ${t.cc} zstd zstd/lib/common/*.c zstd/lib/decompress/*.c
          '') (lib.attrValues ndk.targets)}
          runHook postBuild
        '';
        dontInstall = true;

        meta = {
          description = "The decoders of brotli and Zstandard for Android, per ABI";
          license = with lib.licenses; [
            mit
            bsd3
          ];
          platforms = (androidHost system).platforms;
        };
      };
    in
    lib.optionalAttrs (androidHost system).supported {
      androidPackages.decoders-android = decoders-android;
    };
}
