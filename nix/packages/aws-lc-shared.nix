# nixpkgs' AWS-LC under names of its own, so that it can stand beside OpenSSL in
# one shell: both projects call their libraries `libssl` and `libcrypto`, and
# their pkg-config files `openssl`, `libssl` and `libcrypto`. A linker or loader
# that searches for one finds the other.
# `libs "aws-lc-shared"` in libs/tls/dub.sdl.
{ ... }:
{
  perSystem =
    { pkgs, ... }:
    let
      inherit (pkgs) aws-lc lib;
      inherit (pkgs.stdenv.hostPlatform) isDarwin;
      extension = pkgs.stdenv.hostPlatform.extensions.sharedLibrary;
    in
    {
      packages.aws-lc-shared =
        pkgs.runCommandCC "aws-lc-shared-${aws-lc.version}"
          {
            nativeBuildInputs = [ (if isDarwin then pkgs.darwin.sigtool else pkgs.patchelf) ];
            meta = {
              description = "AWS-LC's shared libraries and headers, beside OpenSSL";
              inherit (aws-lc.meta) platforms;
            };
          }
          ''
            mkdir -p $out/lib/pkgconfig
            for name in ssl crypto; do
              cp ${lib.getLib aws-lc}/lib/lib$name${extension} $out/lib/libaws-lc-$name${extension}
            done
            chmod u+w $out/lib/*${extension}
            cd $out/lib
            ${
              if isDarwin then
                ''
                  for name in ssl crypto; do
                    install_name_tool -id $out/lib/libaws-lc-$name${extension} libaws-lc-$name${extension}
                  done
                  old=$(otool -L libaws-lc-ssl${extension} | awk '/libcrypto/ { print $1 }')
                  install_name_tool -change "$old" $out/lib/libaws-lc-crypto${extension} \
                    libaws-lc-ssl${extension}
                  for name in ssl crypto; do
                    codesign --force --sign - libaws-lc-$name${extension}
                  done
                ''
              else
                ''
                  for name in ssl crypto; do
                    patchelf --set-soname libaws-lc-$name.so libaws-lc-$name.so
                  done
                  old=$(patchelf --print-needed libaws-lc-ssl.so | grep libcrypto)
                  patchelf --replace-needed "$old" libaws-lc-crypto.so --add-rpath $out/lib \
                    libaws-lc-ssl.so
                ''
            }
            cat > pkgconfig/aws-lc-shared.pc <<EOF
            Name: AWS-LC
            Description: AWS-LC beside another library with OpenSSL's names
            Version: ${aws-lc.version}
            Cflags: -I${lib.getDev aws-lc}/include
            Libs: -L$out/lib -laws-lc-ssl -laws-lc-crypto
            EOF
          '';
    };
}
