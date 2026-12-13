{ lib, ... }:
let
  generatedJsonFiles = [
    # Nix Flake lock file
    "flake.lock"

    # Dub lock file
    "dub.selections.json"
    "dub-lock.json"

    # NPM / Yarn lock files
    "package-lock.json"
    "yarn.lock"
  ];

  yarnPnPFiles = [
    ".pnp.cjs"
    ".pnp.loader.mjs"
    ".pnp.data.json"
  ];

  # JSON whose *key order* carries meaning for the reader and must survive a
  # commit. `pretty-format-json` sorts keys alphabetically, which would push
  # every sidebar group's `"text"` label below its (often hundreds of lines
  # long) `"items"` array — you could no longer tell which group you were
  # editing. Prettier still normalizes indentation and whitespace for these;
  # only the key sorter is excluded.
  keyOrderedJsonFiles = [
    "docs/.vitepress/sidebar.json"
    "docs/.vitepress/docs-config.json"
    # Each entry reads id → term → summary → definition; sorted, the term
    # would land between `owner` and `seeAlso`.
    "docs/.vitepress/glossary.json"
    "docs/.vitepress/catalog.json"
    # Not key-ordered, but the same docs-data-file class: prettier owns its
    # shape, and the sorter's multiline-array style fights prettier's inline
    # one — the two can never both pass on a short array.
    "docs/hue-site.json"
    # Same story again, and these are not hand-edited at all: `ci stats
    # --merges --badge-dir` regenerates them during the docs deploy. The
    # committed copies only seed the first one.
    "docs/public/badges/merged-prs.json"
    "docs/public/badges/merged-green.json"
    # Each placement reads name first, and its `legs` are a short array the
    # two formatters disagree on (CIC14, OD22).
    "ci/pipeline.json"
  ];

  filesToExcludeRegex =
    files: lib.concatMapStringsSep "|" (entry: "(${lib.escapeRegex entry})") files;
in
{
  perSystem =
    { config, pkgs, ... }:
    let
      # A hook that runs one `ci` mode. Whole-tree checks take no file names
      # and run alone (`require_serial`); a mode that takes them gets them
      # after its `args` (`passFilenames`).
      mkCiHook =
        {
          name,
          files,
          args,
          passFilenames ? false,
          requireSerial ? true,
          excludes ? null,
        }:
        {
          enable = true;
          inherit name files args;
          entry = lib.getExe config.packages.ci;
          language = "system";
          pass_filenames = passFilenames;
          require_serial = requireSerial;
        }
        // lib.optionalAttrs (excludes != null) { inherit excludes; };
    in
    {
      devShells.pre-commit =
        let
          inherit (config.pre-commit.settings) enabledPackages package configFile;
        in
        # No C toolchain needed to lint — mkShellNoCC keeps the default stdenv's
        # cc/binutils out of the shell's own closure.
        pkgs.mkShellNoCC {
          packages = enabledPackages ++ [ package ];
          shellHook = ''
            ln -fvs ${configFile} .pre-commit-config.yaml
            echo "Running Pre-commit checks"
            echo "========================="
          '';
        };

      # `nix fmt` runs prek, but only the hooks that *rewrite* files — formatting
      # is the job, not linting. Checkers (editorconfig-checker, lychee,
      # verify-md-examples, the `check-*`/`detect-*` family) and generators
      # (gen-text-svg) are deliberately excluded; they run on commit, not on
      # `nix fmt`. Defining a concrete formatter also resolves flake-parts'
      # heuristic, which otherwise can't prove `formatter` is null for the custom
      # `systems` input and emits a broken `formatter.<system>` output.
      #
      # Note: like `prek`/`pre-commit` itself, this exits non-zero when a hook
      # reformats a file; re-run until clean. Pass paths to format a subset.
      formatter =
        let
          inherit (config.pre-commit.settings) package configFile;
          formattingHooks = [
            "nixfmt"
            "prettier"
            "fix-markdown-reference-links"
            "trailing-whitespace"
            "end-of-file-fixer"
            "file-contents-sorter"
            "fix-byte-order-marker"
            "pretty-format-json"
            "mixed-line-ending"
          ];
        in
        pkgs.writeShellApplication {
          name = "sparkles-fmt";
          runtimeInputs = [
            package
            # gitMinimal (no python/perl) over full git: the hook only needs
            # `git rev-parse`, and full git drags a second CPython (git-p4's
            # shebang) into the closure — see nix/shells/default.nix for why we
            # keep the closure to a single Python (the PyD-pinned 3.11).
            pkgs.gitMinimal
          ];
          text = ''
            hooks=(${lib.concatStringsSep " " formattingHooks})
            if [ "$#" -eq 0 ]; then
              exec prek run --config ${configFile} --all-files "''${hooks[@]}"
            else
              exec prek run --config ${configFile} "''${hooks[@]}" --files "$@"
            fi
          '';
        };

      # impl: https://github.com/cachix/git-hooks.nix/blob/bca82caa46d5ec0f5d422c61fb1e30bc51313cbe/flake-module.nix
      pre-commit = {
        # Disable `checks` flake output
        check.enable = false;

        # Enable commonly used formatters
        settings = {
          # Use Rust-based alternative to pre-commit:
          # * https://github.com/j178/prek
          # * https://prek.j178.dev/
          package = pkgs.prek;

          excludes = [
            "^.*\.age$"
            # The twoslash example corpus is owned by `regen.mjs`: hand-authored
            # `.ts` sources plus generated `.json` fixtures in its canonical
            # 1-space / insertion-order form — which is neither Prettier's nor
            # pretty-format-json's shape. Exclude `src/` and `fixtures/` from
            # every hook and let regen own them (the harness `.mjs` files under
            # `examples/` stay formatted).
            "^libs/twoslash/examples/src/"
            "^libs/twoslash/examples/fixtures/"
            # Same deal for the D corpus: annotated `.d` samples (their
            # notation must not be reformatted) plus payloads generated by
            # `twoslash-extract` (regenerate + `--verify` own the shape).
            "^libs/twoslash-d/examples/src/"
            "^libs/twoslash-d/examples/fixtures/"
            # Authenticated Unicode upstream bytes and their manifest identity
            # must survive unchanged, including whitespace, BOMs and EOFs.
            # gen_unicode_tables authenticates every input before parsing.
            "^libs/base/tools/unicode/"
            # Narinfo files as caches served them and `nix path-info --json`
            # as Nix printed it: the narinfo parser's oracle, byte for byte
            # (`References: ` ends in a space when a path has none).
            "^libs/build-primitives/test/data/narinfo/"
            # Patches carried on pinned sources (git format-patch output),
            # whose context lines must match the source byte for byte.
            "^nix/patches/"
            # `tree-sitter generate` owns the fileset grammar's parser:
            # `parser.c`, its headers and the JSON beside them are regenerated
            # from `grammar.js`, never edited.
            "^nix/packages/tree-sitter-fileset/src/"
          ];

          hooks =
            let
              # Shared by both lychee hooks below.
              lycheeExcludes = [
                "^AGENTS\\.md$"
                "^docs/research/.*/grounding/"
                "^docs/guidelines/d-language-features/grounding/"
              ];

              # One wrapper, two variants. `offline` blocks network requests, so
              # the same config, exclude files and auth handling serve both.
              mkLycheeEntry =
                { offline }:
                toString (
                  pkgs.writeShellScript "lychee-with-auth${lib.optionalString offline "-offline"}" ''
                                ${lib.optionalString offline "export LYCHEE_OFFLINE=1"}
                    extra_args=()
                    repo_root=$(git rev-parse --show-toplevel 2>/dev/null || true)

                    if [ -z "$repo_root" ] && [ "$#" -gt 0 ]; then
                      first_arg_dir=$(dirname "$1")
                      repo_root=$(git -C "$first_arg_dir" rev-parse --show-toplevel 2>/dev/null || true)
                    fi

                    if [ -z "$repo_root" ]; then
                      echo "Failed to determine repository root for lychee config" >&2
                      exit 1
                    fi

                    lychee_config_file="$repo_root/lychee.toml"
                    shared_exclude_file="$repo_root/lychee.exclude"
                    ci_exclude_file="$repo_root/lychee.ci.exclude"

                    for exclude_file in "$shared_exclude_file" "$ci_exclude_file"; do
                      if [ "$exclude_file" = "$ci_exclude_file" ] && [ -z "$CI" ]; then
                        continue
                      fi

                      if [ ! -f "$exclude_file" ]; then
                        continue
                      fi

                      while IFS= read -r pattern || [ -n "$pattern" ]; do
                        case "$pattern" in
                          ""|\#*)
                            continue
                            ;;
                        esac

                        extra_args+=(--exclude "$pattern")
                      done < "$exclude_file"
                    done
                    if [ -n "$LYCHEE_OFFLINE" ]; then
                      extra_args+=(--offline)
                    fi

                    if [ -n "$GITHUB_TOKEN" ]; then
                      extra_args+=(--header "Authorization: Bearer $GITHUB_TOKEN")
                    fi

                    exec ${lib.getExe pkgs.lychee} \
                      --config "$lychee_config_file" \
                      "''${extra_args[@]}" \
                      "$@"
                  ''
                );
            in
            {
              editorconfig-checker.enable = true;

              # *.nix formatting
              nixfmt.enable = true;

              # *.{js,jsx,ts,tsx,css,html,md,json} formatting
              prettier = {
                enable = true;
                args = [
                  "--check"
                  "--list-different=false"
                  "--log-level=warn"
                  "--ignore-unknown"
                  "--write"
                ];
                excludes = builtins.map lib.escapeRegex (generatedJsonFiles ++ yarnPnPFiles);
              };

              fix-markdown-reference-links = mkCiHook {
                name = "fix-markdown-reference-links";
                files = "\\.md$";
                args = [
                  "fix"
                  "reference-links"
                  "--include-files"
                ];
                passFilenames = true;
                requireSerial = false;
              };

              verify-md-examples = mkCiHook {
                name = "verify-md-examples";
                files = "\\.md$";
                # The markdown RENDERING fixtures are inputs to the golden
                # suite, not runnable examples — a fixture may hold any code
                # (a deliberately huge dub script, a fence with fake paths)
                # purely for how it renders.
                excludes = [
                  "^libs/syntax/test/data/"
                  "^libs/source-view/test/data/"
                ];
                # Hand every matched *.md to ONE `ci` invocation instead of letting
                # prek fan out file batches across parallel processes. `ci` then
                # parallelizes the per-example builds itself, capped by available
                # cores/memory (see SPARKLES_CI_JOBS) — example builds are OOM-prone,
                # and one coordinator bounds total concurrency where N independent
                # prek processes (~32 here) cannot. The build-artifact race itself is
                # fixed in `ci` via dub `--temp-build`; serializing here is about
                # bounded, predictable parallelism rather than correctness.
                args = [
                  "examples"
                  "verify"
                  "--fail-fast"
                  "--include-files"
                ];
                passFilenames = true;
              };

              # Regenerate the cell-grid SVG for docs/specs/base/text/ whenever the
              # text algorithm or its generator changes, so the committed SVG can
              # never drift from `byGraphemeCluster`; prek reports a failure if the
              # file was rewritten, mirroring prettier.
              #
              # Built on demand with `ci run`, on the build graph against the shared
              # store, the way `ci examples verify` builds every markdown example:
              # pointing at the prebuilt example derivation would put it — and its
              # deps bundle — in the dev shell, since `installationScript` carries
              # every hook entry there. A single file's artifact stays in `ci`'s run
              # directory, clear of the concurrent example builds.
              gen-text-svg = {
                enable = true;
                files = "(^libs/base/src/sparkles/base/text/.*\\.d$)|(^libs/base/examples/text-cell-svg\\.d$)";
                language = "system";
                name = "gen-text-svg";
                pass_filenames = false;
                entry = toString (
                  pkgs.writeShellScript "gen-text-svg" ''
                    set -euo pipefail
                    export PATH=${lib.makeBinPath [ pkgs.gitMinimal ]}:$PATH
                    repo_root=$(git rev-parse --show-toplevel)
                    exec ${lib.getExe config.packages.ci} run -b checked --compiler ldc2 --temp-build \
                      "$repo_root/libs/base/examples/text-cell-svg.d" \
                      -- --out "$repo_root/docs/public/text-cells.svg"
                  ''
                );
              };

              # Link checking is split in two, because the halves cost different things
              # and catch different things.
              #
              # `lychee` is the NETWORK half: minutes, subject to rate limits and
              # outages, and it only says something about the URLs a change introduces.
              # CI runs it over the diff; the full sweep runs on a schedule, where slow
              # is free.
              #
              # `lychee-offline` is the LOCAL half: ~0.4 s over the whole repository, and
              # it catches what a diff cannot see — a renamed heading or a deleted page
              # breaks relative links in files the change never touched. CI runs it over
              # `--all-files` on every push.
              #
              # See `.github/workflows/ci.yml` for the invocations.
              lychee = {
                enable = true;
                files = "\\.md$";
                excludes = lycheeExcludes;
                pass_filenames = true;
                # Run a single lychee process over all matched files. Without this,
                # prek splits `--all-files` into many parallel lychee invocations
                # (~32 on this repo); the aggregate connection rate exhausts local
                # sockets (ResourceBusy / connect failures) and each process keeps
                # its own per-host throttle governor, defeating the web.archive.org
                # request_interval and re-tripping its connection-refusal limit.
                require_serial = true;
                entry = lib.mkForce (mkLycheeEntry {
                  offline = false;
                });
              };

              lychee-offline = {
                enable = true;
                name = "lychee (local links)";
                files = "\\.md$";
                excludes = lycheeExcludes;
                pass_filenames = true;
                require_serial = true;
                entry = lib.mkForce (mkLycheeEntry {
                  offline = true;
                });
              };

              check-vcs-urls = mkCiHook {
                name = "check-vcs-urls";
                files = "\\.md$";
                args = [
                  "check"
                  "vcs-urls"
                  "--include-files"
                ];
                passFilenames = true;
              };

              # VitePress sidebar ↔ published docs/**/*.md consistency (pages must
              # appear in the sidebar; sidebar links must resolve to pages). Logic
              # lives in D (apps/ci check sidebar) per the project guideline
              # that substantial hook logic must not be shell. pass_filenames=false:
              # the check is whole-tree (orphans are about files *not* staged), and
              # runs when any path under docs/ changes — including the sidebar config.
              check-docs-sidebar = mkCiHook {
                name = "check-docs-sidebar";
                files = "^docs/";
                args = [
                  "check"
                  "sidebar"
                ];
              };

              # The glossary data (docs/.vitepress/glossary.json) and every docs
              # link into it (apps/ci check glossary). Whole-tree like the
              # sidebar check: removing an entry breaks pages nobody staged.
              check-glossary = mkCiHook {
                name = "check-glossary";
                files = "^docs/";
                args = [
                  "check"
                  "glossary"
                ];
              };

              # The credits document against the build inputs (apps/ci
              # ci check credits, docs/specs/terminal/pages.md TPG14): every
              # component an application links or ships has a part, and every
              # part names something shipped. Whole-tree, triggered by the
              # document and by everything that names a component — the dub
              # lock and manifests, and the Nix builders.
              check-credits = mkCiHook {
                name = "check-credits";
                files = "(^docs/credits/|dub\\.sdl$|dub\\.selections\\.json$|^nix/)";
                args = [
                  "check"
                  "credits"
                ];
              };

              # Every symbol a spec's evidence column cites must exist in the
              # tree (apps/ci check spec-evidence). Whole-tree,
              # and triggered by D sources as well as specs (and the Nix files
              # whose bindings a row may cite): a citation goes
              # stale when the code it names is renamed, not when the spec is
              # edited. Runs in CI through the lint job's `prek run --all-files`.
              check-spec-evidence = mkCiHook {
                name = "check-spec-evidence";
                files = "(^docs/specs/|\\.d$|\\.nix$|dub\\.sdl$)";
                args = [
                  "check"
                  "spec-evidence"
                ];
              };

              # No D source matches SDL text by hand (apps/ci check adhoc-sdl,
              # lossless editing SDE9): SDL is read through sparkles.wired.sdl or
              # the dub.sdl schema, and the reviewed exceptions sit in
              # apps/ci/sdl-audit-allowlist.txt. Whole-tree, like the evidence
              # check; runs in CI through the lint job's `prek run --all-files`.
              check-adhoc-sdl = {
                enable = true;
                name = "check-adhoc-sdl";
                files = "(\\.d$|^apps/ci/sdl-audit-allowlist\\.txt$)";
                entry = lib.getExe config.packages.ci;
                args = [
                  "check"
                  "adhoc-sdl"
                ];
                language = "system";
                pass_filenames = false;
                require_serial = true;
              };

              # The workflows' job matrices are ci/pipeline.json's (apps/ci
              # check workflow-matrices, ci task-DAG M13): GitHub's platform
              # legs and CircleCI's parallelism, written by `ci fix
              # workflow-matrices`.
              check-workflow-matrices = {
                enable = true;
                name = "check-workflow-matrices";
                files = "(^ci/placements\\.json$|^\\.github/workflows/ci\\.yml$|^\\.circleci/config\\.yml$)";
                entry = lib.getExe config.packages.ci;
                args = [
                  "check"
                  "workflow-matrices"
                ];
                language = "system";
                pass_filenames = false;
                require_serial = true;
              };

              # No recipe entry that no input set can hold, unless reviewed
              # (apps/ci check opaque-recipes; fileset-native workspace
              # BGW3/BGW4): a command, a flag carrying a path, or a path through
              # a variable or outside the repository makes every request that
              # builds it selected by any change. The check says what to write
              # instead; the reviewed exceptions sit in
              # apps/ci/opaque-recipe-allowlist.txt.
              check-opaque-recipes = {
                enable = true;
                name = "check-opaque-recipes";
                files = "(dub\\.sdl$|^apps/ci/opaque-recipe-allowlist\\.txt$)";
                entry = lib.getExe config.packages.ci;
                args = [
                  "check"
                  "opaque-recipes"
                ];
                language = "system";
                pass_filenames = false;
                require_serial = true;
              };
            };

          # Prek built-in hooks:
          # https://prek.j178.dev/builtin/#supported-hooks_1
          rawConfig.repos = [
            {
              # detailed-scope is implemented in D (apps/ci) per the project guideline
              # that substantial (> ~10 lines) hook logic must live in D, not shell.
              # We register via an explicit "local" repo so that `stages = ["commit-msg"]`
              # is honoured.
              repo = "local";
              hooks = [
                {
                  id = "detailed-scope";
                  name = "detailed commit scope";
                  entry = lib.getExe config.packages.ci;
                  args = [
                    "check"
                    "commit-scope"
                  ];
                  language = "system";
                  pass_filenames = false;
                  stages = [ "commit-msg" ];
                  require_serial = true;
                }
              ];
            }
            {
              repo = "builtin";
              hooks = [
                { id = "trailing-whitespace"; }
                {
                  id = "check-added-large-files";
                  # Unicode tables are generated from the authenticated manifest;
                  # their fused property pages intentionally exceed the size cap.
                  exclude = "^libs/base/src/sparkles/base/text/unicode_tables\\.d$";
                }
                { id = "check-case-conflict"; }
                { id = "check-illegal-windows-names"; }
                {
                  id = "end-of-file-fixer";
                  # Test data files contain exact byte sequences — no trailing newline.
                  # The DSV sample corpus's defect file deliberately lacks one (DSM3).
                  exclude = "^(libs/ui/test/data/|apps/hue/samples/dsv/)";
                }
                { id = "file-contents-sorter"; }
                {
                  id = "fix-byte-order-marker";
                  # The DSV corpus's defect file deliberately opens with a BOM.
                  exclude = "^apps/hue/samples/dsv/";
                }
                { id = "check-json"; }
                { id = "check-json5"; }
                {
                  id = "pretty-format-json";
                  exclude = filesToExcludeRegex ([ "package.json" ] ++ generatedJsonFiles ++ keyOrderedJsonFiles);
                }
                { id = "check-toml"; }
                { id = "check-vcs-permalinks"; }
                { id = "check-yaml"; }
                { id = "check-xml"; }
                {
                  id = "mixed-line-ending";
                  args = [ "--fix=lf" ];
                  # The DSV corpus's defect file is deliberately CRLF (DSD6).
                  exclude = "^apps/hue/samples/dsv/";
                }
                { id = "check-symlinks"; }
                { id = "destroyed-symlinks"; }
                { id = "check-merge-conflict"; }
                { id = "detect-private-key"; }
                { id = "no-commit-to-branch"; }
                { id = "check-shebang-scripts-are-executable"; }
                { id = "check-executables-have-shebangs"; }
              ];
            }
          ];
        };
      };
    };
}
