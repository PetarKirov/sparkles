{ lib, ... }:
{
  imports = [
    ./examples.nix
    ./bench-tools.nix
  ];

  perSystem =
    {
      config,
      pkgs,
      inputs',
      system,
      ...
    }:
    let
      inherit (config.legacyPackages) d-toolchain;

      # `ci` execs a D compiler at runtime to build the examples, so it lands in
      # ci's runtime closure (and every consumer's — pre-commit devShell, lint
      # CI). Prefer DMD on x86_64-linux for `ci examples standalone` / `ci test`: no
      # LLVM backend, so ~half LDC's closure. DMD only targets
      # x86_64/i686-linux + x86_64-darwin; keep LDC elsewhere. `--wasm`
      # (via `ci test --special-modes all --require-toolchain`) still needs LDC +
      # wasm-ld + a runtime, so those go on PATH even when DMD is the
      # default compiler.
      ciCompiler = if system == "x86_64-linux" then pkgs.dmd else pkgs.ldc;

      # The LDC with the WASI runtimes: the test runner's `--wasm` finds it as
      # `$SPARKLES_WASI_LDC`; the build graph names it through the toolchain table.
      wasiLdc = inputs'.dlang-nix.packages.ldc-sparkles;

      # The terminal, for one of its dub configurations: the default
      # (`application`), the native arm — `sparkles:wsi` windows drawn by
      # `sparkles:ui-vulkan`, on every platform, through MoltenVK on macOS — or
      # `raylib`, the raylib window kept until it is retired.
      terminalPackage =
        {
          pname,
          configuration,
          raylib ? false,
          description,
        }:
        config.legacyPackages.buildSparklesApp (finalAttrs: {
          inherit pname;
          version = "0.1.0";
          appDir = "apps/terminal";
          dubBuildFlags = [ "--config=${configuration}" ];

          # The about page shows the commit (`TPG2`), so this package is
          # rebuilt (step 2 only) on every commit.
          stampBuildInfo = true;
          checkBuildInfo =
            if raylib then
              config.legacyPackages.checkTerminalRaylibBuildInfo
            else
              config.legacyPackages.checkTerminalBuildInfo;

          nativeBuildInputs = [ pkgs.pkg-config ];

          buildInputs = [
            # The document viewer (`TDV`, sparkles:doc-view) highlights through
            # sparkles:syntax.
            pkgs.tree-sitter
            inputs'.ghostty.packages.libghostty-vt
            inputs'.ghostty.packages.libghostty-vt.dev
          ]
          ++ lib.optional raylib pkgs.raylib;

          links = config.legacyPackages.terminalLinks;

          # The credits page (`TPG15`), beside the executable: the document and
          # its staged licence texts, the files the docs site renders (`TPG16`).
          installPhase = ''
            install -Dm755 build/terminal $out/bin/${finalAttrs.pname}
            mkdir -p $out/share/sparkles-terminal
            cp -r ${config.legacyPackages.sparklesCredits.bundle} $out/share/sparkles-terminal/credits
          '';

          # The terminal shells out to `fc-match` (fontconfig) at runtime to
          # resolve fonts (see apps/terminal/src/app.d). Under `nix run` PATH is the
          # ambient user environment, so wrap the binary to guarantee fontconfig
          # is reachable instead of relying on the user's PATH. Step 2 runs
          # this, after the build-info section is replaced.
          postFixup = ''
            wrapProgram $out/bin/${finalAttrs.pname} \
              --set-default SPARKLES_TS_GRAMMAR_PATH ${config.packages.ts-grammars} \
              --prefix PATH : ${lib.makeBinPath [ pkgs.fontconfig ]}
          '';

          meta = {
            inherit description;
            mainProgram = finalAttrs.pname;
          };
        });

      # The sparkles:ui catalog, for one of its dub configurations: the native
      # arm (the default) or the raylib window, each beside the terminal arm.
      # libghostty-vt is the Terminal page's: it embeds
      # `sparkles:terminal-view` (TVW7). `fc-match` is on the same footing as the
      # terminal's.
      uiGalleryPackage =
        {
          pname,
          configuration,
          raylib ? false,
          description,
        }:
        config.legacyPackages.buildSparklesApp (finalAttrs: {
          inherit pname;
          version = "0.1.0";
          appDir = "apps/ui-gallery";
          dubBuildFlags = [ "--config=${configuration}" ];

          nativeBuildInputs = [ pkgs.pkg-config ];
          buildInputs = [
            inputs'.ghostty.packages.libghostty-vt
            inputs'.ghostty.packages.libghostty-vt.dev
          ]
          ++ lib.optional raylib pkgs.raylib;

          postFixup = ''
            wrapProgram $out/bin/${finalAttrs.pname} \
              --prefix PATH : ${lib.makeBinPath [ pkgs.fontconfig ]}
          '';

          meta = {
            inherit description;
            mainProgram = finalAttrs.pname;
          };
        });
    in
    {
      # Sources retained by ci's runtime closure and published with all-desktop.
      # Keep example-only dependencies out of normal application builds.
      packages.dub-sources = pkgs.importDubLock {
        pname = "sparkles";
        version = "sources";
        lock.dependencies =
          (lib.importJSON ../dub-lock.json).dependencies // (lib.importJSON ../ci-dub-lock.json).dependencies;
      };

      # `ci` is `ci-minimal`'s binary behind a wrapper that puts the toolchain
      # on PATH (pipeline CIP17): the two binaries hold the same store
      # references (libcurl, tree-sitter, the C and C++ runtimes), so a second
      # compile of `apps/ci` bought nothing but minutes on every runner that
      # needed both.
      #
      # The wrapper carries what `ci` runs rather than links:
      # - `ciCompiler`, `ldc`, `lld-sparkles`, `nodejs`, `wasmtime`, `dub`, git:
      #   `ci` shells out to `dub --single` to compile examples and runs the
      #   WebAssembly modules' builds and tests;
      # - `wasiLdc`, the toolchain table, the test runner and the DUB sources,
      #   through their environment variables.
      packages.ci =
        let
          path = lib.makeBinPath [
            ciCompiler
            pkgs.ldc
            pkgs.lld-sparkles
            pkgs.nodejs
            pkgs.wasmtime
            pkgs.dub
            pkgs.coreutils
            pkgs.gitMinimal
          ];
          # The toolchain env (non-empty on darwin: CC/CXX/SDKROOT/
          # MACOSX_DEPLOYMENT_TARGET).
          setEnv = lib.escapeShellArgs d-toolchain.wrapperArgs;
          # The examples link C libraries (the cpu-pmu research probes' `libs
          # "dw" "elf"` / `libs "pfm"`). Inside the devshell the shellHook
          # exports their paths (nix/shells); carry them in the wrapper too so
          # `nix run .#ci -- examples standalone` links them outside any shell.
          inherit (d-toolchain) libraryPath;
          exampleLibArgs = lib.optionalString (
            libraryPath != ""
          ) "--prefix LIBRARY_PATH : ${libraryPath} --prefix LD_LIBRARY_PATH : ${libraryPath}";
        in
        pkgs.runCommand "ci-0.1.0"
          {
            nativeBuildInputs = [ pkgs.makeWrapper ];
            passthru.unwrapped = config.packages.ci-minimal;
            meta = {
              description = ''
                Repository CI helper for markdown examples, standalone examples, and
                markdown link maintenance
              '';
              mainProgram = "ci";
            };
          }
          # Best-effort bump of NOFILE: dub/ldc can open many files in parallel
          # builds.
          ''
            mkdir -p $out/bin
            makeWrapper ${lib.getExe config.packages.ci-minimal} $out/bin/ci \
              --argv0 ci \
              --prefix PATH : ${path} \
              --set-default SPARKLES_DUB_SOURCES ${config.packages.dub-sources} \
              --set-default SPARKLES_WASI_LDC ${lib.getExe' wasiLdc "ldc2"} \
              --set-default SPARKLES_TOOLCHAINS ${config.legacyPackages.toolchainTable} \
              --set-default SPARKLES_TEST_RUNNER ${lib.getExe config.packages.test-runner} \
              ${setEnv} \
              ${exampleLibArgs} \
              --run ${lib.escapeShellArg d-toolchain.nofileCommand}
          '';

      # The same `ci` binary with nothing on PATH — for the subcommands that
      # only talk to an HTTP API and never exec a compiler.
      #
      # `packages.ci` is 1.4 GiB on x86_64-linux, and essentially none of it is
      # linked: the wrapper above puts the LDC with its LLVM (1.0 GiB), DMD
      # (529 MiB), lld (378 MiB, shared with the LDC's LLVM), nodejs (204 MiB)
      # and git on PATH so `ci examples standalone` can compile markdown examples.
      # That is right for the job that runs examples and wrong for one that
      # files a check run: `main-checks.yml` sits on the merge path, so a
      # gigabyte-sized substitution there is paid on every merge to buy nothing.
      #
      # So: no `postFixup`, and `buildInputs` narrowed to the two genuine
      # runtime references — libcurl, whose absolute path Phobos bakes into
      # `std.net.curl`, and tree-sitter, which `ci docs fences-audit` links. Everything
      # else returns to the scrub set it was exempted from.
      #
      # It builds `apps/ci` under its own name, so it names its `appDir`, from
      # which `buildSparklesApp` derives the source closure, the unpacked
      # directory to build in, and the binary dub emits (`build/ci`, installed
      # as `bin/ci-minimal`).
      packages.ci-minimal = config.legacyPackages.buildSparklesApp (finalAttrs: {
        pname = "ci-minimal";
        version = "0.1.0";

        appDir = "apps/ci";

        # Every CI job waits for this program when a commit changes it (CIP30),
        # so it is not optimized: that is two thirds of the compile. Its own
        # work then takes two to four times as long, which CPD24 measures.
        # `plain` keeps the assertions, as `checked` does.
        parallelCompile = true;
        dubBuildType = "plain";

        nativeBuildInputs = [ pkgs.pkg-config ];

        buildInputs = [
          pkgs.curl.out
          pkgs.tree-sitter
        ];

        meta = {
          description = ''
            Repository CI helper, unwrapped: the API-driven subcommands
            (ci github mirror-checks, ci github link-rot-issue, ci stats) with no compiler
            toolchain in its closure
          '';
          mainProgram = finalAttrs.pname;
        };
      });

      # The CI pipeline's in-process evaluator (pipeline P14): `nix-eval
      # --targets` evaluates the Nix targets through sparkles:nix on
      # Determinate Nix, on every core, for `ci pipeline plan --evaluator
      # native`. It links the Nix C API through pkg-config, as the shells do.
      packages.nix-eval = config.legacyPackages.buildSparklesApp (finalAttrs: {
        pname = "nix-eval";
        version = "0.1.0";

        # Through the `.pc` files of nix/shells/nix-c-api.nix only, as the
        # shells link it: their headers are the ones ImportC can parse, and
        # the libraries in buildInputs would put Nix's own `.pc` files first.
        nativeBuildInputs = [ pkgs.pkg-config ];
        env = config.legacyPackages.d-toolchain.env // {
          PKG_CONFIG_PATH = config.legacyPackages.nixCApi.determinate.pkgConfigPath;
          PKG_CONFIG_PATH_FOR_TARGET = config.legacyPackages.nixCApi.determinate.pkgConfigPath;
        };

        meta = {
          description = "Evaluate Nix expressions, flake outputs and the CI pipeline's targets via sparkles:nix";
          mainProgram = finalAttrs.pname;
        };
      });

      # The development shells' `dub` (ci CIC30): `dub build|test|run` of a
      # package of a sparkles checkout goes to `ci`, everything else to the
      # pinned dub, which the shells name as `$SPARKLES_REAL_DUB`. Installed
      # as `bin/dub`, and unwrapped: it starts on every `dub` the shell runs,
      # so it is one exec, and reads the pinned dub's path from the shell.
      packages.dub-forward = config.legacyPackages.buildSparklesApp (finalAttrs: {
        pname = "dub-forward";
        version = "0.1.0";

        installPhase = ''
          install -Dm755 build/dub-forward $out/bin/dub
        '';

        meta = {
          description = ''
            The development shell's dub: build, test and run of the repository's
            packages go to ci, everything else to the pinned dub
          '';
          mainProgram = "dub";
        };
      });

      packages.toolchain-pin-check = pkgs.stdenv.mkDerivation {
        pname = "toolchain-pin-check";
        version = "0.1.0";

        src = config.legacyPackages.sparklesSources.sourceFor (
          [
            "apps/ci/tools/check-pin-cache.d"
            "apps/ci/src/derivation_pin_build.d"
            "apps/ci/src/derivation_pin_set.d"
            "apps/ci/src/derivation_pin_cachix.d"
            "libs/core-cli/src"
            # `derivation_pin_set` names narinfo URLs by a parsed store path.
            "libs/build-primitives/src/sparkles/build_primitives/content_addressing/store_path.d"
            "libs/build-primitives/src/sparkles/build_primitives/content_addressing/nix_base32.d"
          ]
          ++ config.legacyPackages.sparklesSources.libsClosure [ "base" ]
        );

        nativeBuildInputs = [
          pkgs.ldc
          pkgs.lld-sparkles
        ];

        buildInputs = [
          pkgs.curl.out
        ];

        buildPhase = ''
          ldc2 -O2 -preview=dip1000 -preview=in -i \
            -Iapps/ci/src \
            -Ilibs/base/src \
            -Ilibs/reflection/src \
            -Ilibs/core-cli/src \
            -Ilibs/test-attributes/src \
            -Ilibs/build-primitives/src \
            -L-lcurl \
            -of=toolchain-pin-check \
            apps/ci/tools/check-pin-cache.d
        '';

        installPhase = ''
          mkdir -p $out/bin
          cp toolchain-pin-check $out/bin/
        '';

        meta = {
          description = "Check that all pinned toolchain outputs are in Cachix or the R2 cache";
          mainProgram = "toolchain-pin-check";
        };
      };

      # Reuse the existing harness, with no foreign-oracle libraries or curl.
      # Foreign dependencies live in a separate opt-in recipe so DUB never
      # resolves them here; the shared builder provisions root manifests.
      packages.text-conformance = config.legacyPackages.buildSparklesApp (finalAttrs: {
        pname = "text-conformance";
        version = "0.1.0";
        sourceDirs = [
          "libs/base/tools/text-conformance/src"
        ]
        ++ config.legacyPackages.sparklesSources.libsClosure [
          "base"
          "core-cli"
        ];
        sourceRoot = "${finalAttrs.src.name}/libs/base/tools/text-conformance";
        dubBuildFlags = [ "--config=offline" ];
        meta = {
          description = "Offline manifest-authenticated owned Unicode conformance harness";
          mainProgram = finalAttrs.pname;
        };
      });

      # Provision every authenticated input before the sandboxed offline gate.
      # Only the reviewed manifest belongs to the source tree; fetchurl checks
      # each upstream file's exact SHA-256 before linkFarm preserves its path.
      packages.unicode-conformance-data =
        let
          manifestPath = ../../libs/base/tools/unicode/manifest.json;
          manifest = builtins.fromJSON (builtins.readFile manifestPath);
        in
        pkgs.linkFarm "unicode-conformance-data" (
          [
            {
              name = "manifest.json";
              path = manifestPath;
            }
          ]
          ++ map (artifact: {
            name = "${manifest.release}/${artifact.path}";
            path = pkgs.fetchurl {
              inherit (artifact) url sha256;
            };
          }) manifest.artifacts
        );

      # Ordinary sandboxed derivation: test execution has no network access,
      # and the offline executable has no downloader compiled in. D verifies
      # the manifest identity against the generated tables and each input hash.
      checks.text-conformance = pkgs.runCommand "text-conformance-official" { } ''
        set -o pipefail
        ${lib.getExe config.packages.text-conformance} \
          --layers 0,1,2,11,12,13,14,15,16 --no-network \
          --manifest ${config.packages.unicode-conformance-data}/manifest.json \
          --ucd-dir ${config.packages.unicode-conformance-data}/18.0.0 \
          | tee "$out"
      '';

      # `buildSparklesApp` derives the source closure from apps/terminal/dub.sdl and
      # supplies the shared dub plumbing (`terminalPackage` above).
      packages.terminal = terminalPackage {
        pname = "terminal";
        configuration = "application";
        description = "A minimal terminal emulator using libghostty-vt";
      };

      packages.terminal-raylib = terminalPackage {
        pname = "terminal-raylib";
        configuration = "raylib";
        raylib = true;
        description = "The terminal in its raylib window, kept until the raylib arm is retired";
      };

      # Buttons on the terminal's about page, desktop and Android alike. The
      # document carries them; the page does not.
      legacyPackages.terminalLinks = {
        source = "https://github.com/PetarKirov/sparkles";
        docs = "https://sparkles.petar-kirov.dev/apps/terminal/";
        credits = "https://sparkles.petar-kirov.dev/credits/terminal";
      };

      # CPU benchmark harness for the terminal. Pure D + core-cli (it only spawns
      # terminal binaries handed to it and reads /proc), so no raylib/ghostty
      # build inputs and no runtime wrapper are needed — just the default
      # `buildSparklesApp` closure (core-cli → base, math, test-attributes).
      packages.terminal-benchmark = config.legacyPackages.buildSparklesApp (finalAttrs: {
        pname = "terminal-benchmark";
        version = "0.1.0";

        meta = {
          description = "CPU/throughput benchmark harness for the sparkles:terminal emulator";
          mainProgram = finalAttrs.pname;
        };
      });

      packages.ui-gallery = uiGalleryPackage {
        pname = "ui-gallery";
        configuration = "application";
        description = "A browsable catalog of the sparkles:ui toolkit, in a terminal or a window";
      };

      packages.ui-gallery-raylib = uiGalleryPackage {
        pname = "ui-gallery-raylib";
        configuration = "raylib";
        raylib = true;
        description = "The sparkles:ui catalog in its raylib window, kept until the raylib arm is retired";
      };

      packages.editor = config.legacyPackages.buildSparklesApp (finalAttrs: {
        pname = "editor";
        version = "0.1.0";
        stampBuildInfo = true;
        nativeBuildInputs = [
          pkgs.pkg-config
          pkgs.makeWrapper
        ];
        buildInputs = [
          pkgs.raylib
          pkgs.tree-sitter
        ];
        postFixup = ''
          wrapProgram $out/bin/${finalAttrs.pname} \
            --set-default SPARKLES_FONTS_PATH ${config.legacyPackages.sparklesFonts.fontBundle}/fonts \
            --set-default SPARKLES_TS_GRAMMAR_PATH ${config.packages.ts-grammars}
        '';
        meta = {
          description = "A text editor showcasing the shared Sparkles editing libraries";
          mainProgram = finalAttrs.pname;
        };
      });

      # The fileset explorer (docs/specs/fileset-explorer/): a `sparkles:ui-app`
      # component whose window is the native arm (`ui-app`'s `full-vulkan`),
      # whose cell font still resolves through sparkles:raylib-text's
      # raylib-free `discovery` half, which shells out to `fc-match`, so it
      # must be reachable at run time. Its help
      # is the docs page `docs/apps/fileset-explorer/index.md`, string-imported,
      # hence `extraSources`. The grammar bundle parses that page, highlights
      # the query's fences and the Export tab's code: defaulted to the one the
      # flake builds, as the terminal's is. Send opens the iroh bridge at run
      # time (`X18`), so the wrapper names it.
      packages.fileset-explorer = config.legacyPackages.buildSparklesApp (finalAttrs: {
        pname = "fileset-explorer";
        version = "0.1.0";
        extraSources = [ "docs/apps/fileset-explorer/index.md" ];

        nativeBuildInputs = [ pkgs.pkg-config ];
        buildInputs = [
          # `sparkles:syntax` links sparkles:tree-sitter, whose ImportC shim
          # includes the runtime's header.
          pkgs.tree-sitter
        ];

        postFixup = ''
          wrapProgram $out/bin/${finalAttrs.pname} \
            --set-default SPARKLES_TS_GRAMMAR_PATH ${config.packages.ts-grammars} \
            --set-default SPARKLES_IROH_SEND_LIB ${config.packages.sparkles-iroh-send}/lib/libsparkles_iroh_send${pkgs.stdenv.hostPlatform.extensions.sharedLibrary} \
            --prefix PATH : ${lib.makeBinPath [ pkgs.fontconfig ]}
        '';

        meta = {
          description = "Write a fileset and watch what it selects: a live tree, its numbers, help, and translations into other build systems";
          mainProgram = finalAttrs.pname;
        };
      });

      # The Vulkan canvas's text lab (`apps/text-lab`): the native arm only.
      packages.text-lab = config.legacyPackages.buildSparklesApp (finalAttrs: {
        pname = "text-lab";
        version = "0.1.0";
        appDir = "apps/text-lab";

        nativeBuildInputs = [
          pkgs.pkg-config
          pkgs.makeWrapper
        ];
        buildInputs = [ ];

        postFixup = ''
          wrapProgram $out/bin/${finalAttrs.pname} \
            --set-default SPARKLES_FONTS_PATH ${config.legacyPackages.sparklesFonts.fontBundle}/fonts
        '';

        meta = {
          description = "The Vulkan canvas's text rendering, switched live and seen through a loupe";
          mainProgram = finalAttrs.pname;
        };
      });

      # Pretext's demos on sparkles:text-layout (`apps/text-demos`): the native
      # arm only. Masonry's cards and the chat's corpora are string-imported
      # from the app's `assets/`, hence `extraSources`; the faces are the
      # bundle's, named by the wrapper (`--font-dir` still overrides).
      packages.text-demos = config.legacyPackages.buildSparklesApp (finalAttrs: {
        pname = "text-demos";
        version = "0.1.0";
        appDir = "apps/text-demos";
        extraSources = [ "apps/text-demos/assets" ];

        nativeBuildInputs = [
          pkgs.pkg-config
          pkgs.makeWrapper
        ];
        buildInputs = [ ];

        postFixup = ''
          wrapProgram $out/bin/${finalAttrs.pname} \
            --set-default SPARKLES_FONTS_PATH ${config.legacyPackages.sparklesFonts.fontBundle}/fonts
        '';

        meta = {
          description = "Pretext's text-layout demos, measured, laid out and drawn natively on the Vulkan canvas";
          mainProgram = finalAttrs.pname;
        };
      });

      packages.release = config.legacyPackages.buildSparklesApp (finalAttrs: {
        pname = "release";
        version = "0.1.0";

        # Deliberately UNWRAPPED. `release` shells out to git, `gh`, `ci` and —
        # for the publishing stages — fdroidserver, a JDK, rclone and
        # bundletool. Bundling all of that would put a Python and JVM toolchain
        # into the closure of a tool most often run to create a tag, and CI
        # would download it just to build an APK.
        #
        # So the lean package is the binary alone and takes its tools from
        # PATH, which the dev shell (and CI's own steps) already provide. When
        # it needs something it cannot find, the stage-aware check in
        # `sparkles.release.store.tools` names the missing program and what it
        # was for, rather than failing three steps in.
        #
        # `release-full` below is the same binary with everything pinned, for
        # the workstation that actually publishes.
        meta = {
          description = ''
            Cut a sparkles release: scan tags, summarize commits, suggest a bump,
            write notes, tag and publish
          '';
          mainProgram = finalAttrs.pname;
        };
      });

      # The publishing configuration: `release` with every external program it
      # can invoke pinned by this repository rather than resolved from PATH.
      #
      # This is what signs and publishes, so "whatever version happens to be
      # installed" is the wrong answer for all of them — an fdroidserver or
      # apksigner picked up from the environment would decide the bytes users
      # install.
      packages.release-full = pkgs.symlinkJoin {
        name = "release-full-${config.packages.release.version}";
        paths = [ config.packages.release ];
        nativeBuildInputs = [ pkgs.makeWrapper ];
        postBuild =
          let
            path = lib.makeBinPath [
              pkgs.gitMinimal
              pkgs.gh
              config.packages.ci
              pkgs.fdroidserver
              # fdroidserver shells out to keytool, jarsigner and jar, and the
              # nixpkgs package wraps only apksigner onto PATH — `fdroid
              # update` fails outright without a JDK.
              pkgs.jdk_headless
              pkgs.apksigner
              pkgs.rclone
              # Builds the App Bundle for the Play channel.
              pkgs.bundletool
            ];
          in
          ''
            wrapProgram $out/bin/release --prefix PATH : ${path}
          '';
        meta = {
          description = "release, with every publishing tool pinned (signing workstation)";
          mainProgram = "release";
        };
      };
      # `nix run .#release-full` — the publishing configuration.

    };
}
