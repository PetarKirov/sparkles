# Language data sparkles:text-layout's tests compile and check against, in its
# source form: ICU's word lists for the scripts written without spaces, and
# hyph-utf8's patterns for American English and German. Nothing ships them;
# apps/text-demos embeds its own copy of the English patterns. The devshell
# exposes this as $SPARKLES_LANGUAGE_DATA and the tests skip when it is unset.
#
#   word-lists/{thai,lao,khmer,burmese}dict.txt   Unicode-3.0, BSD (LICENSE-ICU)
#   patterns/hyph-en-us.tex                       permissive, stated in the file
#   patterns/hyph-de-1996.tex                     MIT, stated in the file
#
# The word lists are fetched one by one: ICU's source release leaves them out.
_: {
  perSystem =
    { lib, pkgs, ... }:
    let
      icu =
        path: hash:
        pkgs.fetchurl {
          url = "https://raw.githubusercontent.com/unicode-org/icu/21d1eb0f306e1141c10931e914dfc038c06121da/${path}";
          inherit hash;
        };
      dictionary = name: icu "icu4c/source/data/brkitr/dictionaries/${name}dict.txt";
      patterns = package: "${package.tex}/tex/generic/hyph-utf8/patterns/tex";
      files = {
        # ICU 78.3
        "LICENSE-ICU" = icu "LICENSE" "sha256-5VUi2B7caHo0GkQR4HduVMplTpAUfzVKkEWKrO1BFq8=";
        "word-lists/thaidict.txt" = dictionary "thai" "sha256-MWar3kDA9Eq5HCj1zpbX0Ucst4guHAvaCnL49p26QnQ=";
        "word-lists/laodict.txt" = dictionary "lao" "sha256-PIdpNKP6gQMdIzNSXq+spqfJ+ELjuY8Yw4iAQgr7XTY=";
        "word-lists/khmerdict.txt" =
          dictionary "khmer" "sha256-h77i0XzVFIqjaVfrBUCe78Ek3orVGbgbeJKY7z5gtdk=";
        "word-lists/burmesedict.txt" =
          dictionary "burmese" "sha256-Ydirw9kQKy+b8Mn0TbDXq4mxgXLYzSaDLkyDF0vYZzs=";
        "patterns/hyph-en-us.tex" = "${patterns pkgs.texlivePackages.hyphen-english}/hyph-en-us.tex";
        "patterns/hyph-de-1996.tex" = "${patterns pkgs.texlivePackages.hyphen-german}/hyph-de-1996.tex";
      };
    in
    {
      packages.language-data = pkgs.runCommand "sparkles-language-data" { } (
        lib.concatLines (lib.mapAttrsToList (name: source: "install -Dm444 ${source} $out/${name}") files)
      );
    };
}
