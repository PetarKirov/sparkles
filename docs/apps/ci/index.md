# CI cheatsheet

From the repository root, enter the development shell with `nix develop`
(skip this if direnv already loaded it). Start with one package.

```bash
ci test :base                 # Run the package's ordinary tests
ci test :base -- -i Buffer    # Run only tests matching Buffer
ci test :base --watch         # Wait for edits and retest until Ctrl+C
```

Replace `:base` with a package name like `:ui` or a directory like `libs/ui`.
Arguments after `--` go to the test runner or the program. Use `ci test --help`
for CI options and `ci test :base -- --help` for runner options.

## Build and run

```bash
ci build :hue -b checked               # Optimized build with assertions
ci build :hue -c raylib                # Choose a configuration
ci run :hue -- --help                  # Show hue's help
ci run libs/base/examples/build-mode-probe.d
```

The development shell forwards supported `dub build`, `dub test` and `dub run`
commands to `ci`. After editing `apps/ci` itself, use `dub run :ci -- test :base`
to try your changes. The shell's `ci` binary comes from the Nix store.

## Choose what to test

| Goal                                         | Command                                      |
| -------------------------------------------- | -------------------------------------------- |
| Preview the plan without building            | `ci test --from base --dependents --dry-run` |
| Test a library and its consumers             | `ci test --from base --dependents`           |
| Test an app and its dependencies             | `ci test --from hue --dependencies`          |
| Test packages affected by changes since main | `ci test --since origin/main`                |
| Compile tests without running them           | `ci test :base --build-only`                 |
| Run a specific test configuration            | `ci test :base -c unittest-portable`         |
| Run all packages until one fails             | `ci test --fail-fast`                        |
| Run only slow tests                          | `ci test --slow`                             |
| Run BetterC and WebAssembly tests            | `ci test --special-modes all`                |
| Run AddressSanitizer on Linux                | `DC=ldc2 ci test :base --sanitize address`   |

If `--since` reports that no request claims a changed path, check
`git status --short` for untracked files. Use `--from` to select packages
explicitly, or `ci test` to cover all packages.

Ordinary tests skip `@slow` and write coverage to `build/coverage`.
Add `--no-coverage` to skip coverage during local iteration.

## Check docs and run the pipeline

```bash
ci examples verify --include-files README.md  # Compare output with the docs
ci examples standalone                        # Check standalone examples
ci check sidebar                              # Check page navigation
ci check catalog                              # Check package entries and links
ci check spec-evidence                        # Check references in specs
ci pipeline run --dry-run                     # Preview local CI jobs
ci pipeline run                               # Run the jobs this host supports
```

The pipeline includes tests, repository checks, examples and a determinism
check. Its report lists skipped jobs and explains why each was skipped.

## Investigate a rebuild

```bash
ci graph deps :hue --depth 1               # Show direct dependencies
ci test :base --dry-run=explain            # Show cache hits and misses
ci --cache-dir "$(mktemp -d)" test :base   # Try an empty cache
```

For one task, copy its handle from the test output and pass it to
`ci cache explain`, for example `ci cache explain compile:b70e70`.
The empty-cache command leaves the shared cache intact and keeps the
temporary directory for inspection.

See the [test runner guide](../../libs/test-runner/index.md) for test modes
and the [CI specification](../../specs/ci/task-dag/SPEC.md) for how CI plans work.
