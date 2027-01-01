# `ci/` — provider-neutral CI scripts

Everything both CI providers do that is more than "run this one command" lives
here. `.github/workflows/` and `.circleci/config.yml` are the two thin YAML
front-ends; a behaviour change belongs in this directory so it lands on both.

> [!NOTE]
> Do not confuse this with `apps/ci`, the repository's D helper (`ci test`,
> `ci examples verify`, …). That tool is the _workload_ CI runs. These scripts are the
> _plumbing_ that gets a runner to the point where it can run it.

## Why shell, and not D

[AGENTS.md](../AGENTS.md) says substantial repo tooling belongs in D, in
`apps/ci`. These scripts are the deliberate exception, for one structural
reason: **they are what makes the D toolchain exist.** `nix-install.sh` and
`nix-configure.sh` run before `nix`, `dub`, or `ldc2` are on `PATH`, so they
cannot be a program that a devShell provides. The remainder
(`with-cache.sh`, `release-pin.sh`, `run-batch.sh`, …) stay shell to keep
the whole layer in one language and one dependency footprint — none of them is
more than a guarded sequence of calls to `nix`, `cachix`, `git`, or `gh`.

`with-cache.sh` comes closest: a queue file and a polling loop around
`nix copy`. It stays shell because it wraps the builds themselves: as `ci`, it
would make every wrapped build first compile `ci` whenever `apps/ci` changes.

If any of these grows real decision logic, promote it to an `apps/ci`
subcommand and have the script shell out to `nix run .#ci`.

## Environment contract

Provider-neutral names. GitHub Actions maps its `inputs`/`vars`/`secrets` onto
these in `.github/actions/setup-nix/action.yml` and at the step level; CircleCI
supplies them from the `sparkles-ci` context.

| Variable                  | Used by                                    | Purpose                                             |
| ------------------------- | ------------------------------------------ | --------------------------------------------------- |
| `CACHIX_CACHE`            | `nix-configure`, `release-pin`             | Cachix cache name (the pins)                        |
| `CACHIX_AUTH_TOKEN`       | same                                       | Read (netrc) and write (push/pin) token             |
| `R2_ACCESS_KEY_ID`        | `with-cache`, `gc-root`, `push-pin-set-r2` | R2 API token's S3 access key (write only)           |
| `R2_SECRET_ACCESS_KEY`    | same                                       | R2 API token's S3 secret (write only)               |
| `R2_ACCOUNT_ID`           | same                                       | The S3 endpoint's account (`CLOUDFLARE_ACCOUNT_ID`) |
| `NIX_R2_SIGNING_KEY`      | same                                       | Signs what is pushed to R2                          |
| `NIX_SUBSTITUTERS`        | `nix-configure`                            | Extra substituters, space-separated                 |
| `NIX_TRUSTED_PUBLIC_KEYS` | `nix-configure`                            | Extra trusted public keys, space-separated          |
| `NIX_GITHUB_TOKEN`        | `nix-configure`                            | `access-tokens` entry for github.com                |
| `NIX_GITLAB_TOKEN`        | `nix-configure`                            | `access-tokens` entry for `NIX_GITLAB_DOMAIN`       |
| `NIX_ACCEPT_FLAKE_CONFIG` | `nix-configure`                            | Trust flake.nix's `nixConfig` caches (see below)    |
| `CI_DEVSHELL`             | `nix-devshell`                             | devShell to activate (`ci`, `pre-commit`)           |
| `CI_NIX_SINGLE_USER`      | `nix-install`                              | Single-user store, required to cache `/nix`         |
| `GITHUB_TOKEN`            | `lint`, `pr-comment`                       | lychee's GitHub API budget; PR preview comment      |
| `CLOUDFLARE_API_TOKEN`    | `deploy-cloudflare-pages`                  | Pages deploy (GitHub Actions only)                  |
| `CLOUDFLARE_ACCOUNT_ID`   | `deploy-cloudflare-pages`                  | Pages deploy (GitHub Actions only)                  |
| `DUB_REGISTRY_SECRET`     | `notify-dub-registry`                      | Optional; only if the package has an update secret  |
| `DC`                      | job step                                   | D compiler for the test suite (`ldc2` / `dmd`)      |

Anything unset degrades rather than failing: no R2 keys means builds run
without a push, no `GITHUB_TOKEN` means no PR comment. That is what lets a fork
PR — which gets no secrets — still run the pipeline.

## Scripts

| Script                       | What it does                                                                             |
| ---------------------------- | ---------------------------------------------------------------------------------------- |
| `lib/common.sh`              | Provider detection, log grouping, and `ci_export` (bridges `$GITHUB_ENV` vs `$BASH_ENV`) |
| `nix-install.sh`             | Installs Nix if absent; re-exports `PATH` when a cached `/nix` was restored              |
| `nix-configure.sh`           | Writes `nix.conf` + `netrc`; adds the job user to `trusted-users` on daemon installs     |
| `nix-devshell.sh`            | Builds a devShell (fail-fast), then exports it to later steps via direnv                 |
| `prepare-cloud-env.sh`       | One-line setup for an ephemeral agent container: Nix, reachable inputs, toolchain        |
| `lib/r2.sh`                  | The R2 cache's credentials check, store URL, `nix copy` and S3 `PUT`                     |
| `with-cache.sh`              | Queues each built path through a post-build hook and `nix copy`s it to the R2 bucket     |
| `action-store.sh`            | Imports and records the build graph's compiles of a placement (build-graph BGS14)        |
| `devshell-handoff.sh`        | Writes the evaluated devShell for the jobs after bootstrap (pipeline CIP28)              |
| `fetch-inputs.sh`            | Substitutes all flake inputs at once before bootstrap evaluates, and caches them (CIP15) |
| `gc-root.sh`                 | Copies a build's closure to R2 and records it as a garbage-collection root               |
| `ci cache gc-r2` (`apps/ci`) | Garbage-collects the R2 bucket, keeping the roots of `main`'s last trees (`r2-gc.yml`)   |
| `push-pin-set-r2.sh`         | Mirrors the pin set's toolchain outputs into the R2 bucket and roots them (`pin-cache`)  |
| `release-pin.sh`             | Highest-tag guard, then `cachix push` + `cachix pin --keep-revisions`                    |
| `toolchain-pin.d`            | Pins the pin set (`nix/pin-targets.nix`) to Cachix, prunes the rest, checks it is cached |
| `notify-dub-registry.sh`     | Pokes code.dlang.org to ingest a new tag                                                 |
| `deploy-cloudflare-pages.sh` | `wrangler pages deploy`, then upserts the preview-URL comment                            |
| `pr-comment.sh`              | Marker-keyed comment upsert, so re-runs edit instead of appending                        |
| `dub-cache-key.sh`           | Digest of every dub manifest, because `{{ checksum }}` takes one literal path            |
| `run-batch.sh`               | Wall-clock `timeout` + non-interactive stdout for the long steps                         |
| `run-all.sh`                 | Local runner for the entire CI pipeline (or individual stages)                           |
| `install-ldc-windows.sh`     | LDC + bundled dub on a Windows runner (CircleCI has no D orb)                            |
| `install-openssl-windows.sh` | Static OpenSSL from vcpkg on a Windows runner, for `sparkles:tls`                        |
| `test-windows.sh`            | The Windows test leg: `dub test` per allowlisted sub-package, `-t 1` then `-t 0`         |

Lint them with `shellcheck -x -s bash ci/*.sh ci/lib/common.sh`.

Cloud setup verification prints the complete `ldc2 --version` output. Do not
pipe it into an early-exiting reader: LLVM treats a closed stdout pipe as an
error, so `head` can turn successful toolchain setup into a failed CI check.

### `toolchain-pin.d` — the pin set

`toolchain-pin.d` keeps Sparkles' Cachix pins equal to the pin set,
`legacyPackages.<system>.pinTargets` (`nix/pin-targets.nix`, TC24), and checks
that the set's outputs are cached (TC23). Run it from the repository root:

```bash
dub run --single ci/toolchain-pin.d -- --help
dub run --single ci/toolchain-pin.d -b checked -- --dry-run -j 4
dub run --single ci/toolchain-pin.d -b checked -- --system x86_64-linux
dub run --single ci/toolchain-pin.d -b checked -- --check
```

The tool evaluates the set for x86_64-linux, aarch64-darwin and aarch64-linux
and pins each entry as `<name>-<system>`, keeping one revision. Selectors are
name filters: `--toolchains` (`toolchain-*`), `--android` (`*-android`) and
`--libs` (the rest) combine as a union; positional entry names
(`toolchain-dmd`) and a repeatable `--system` narrow further. Building an
output needs a builder for its system, so each host pins its own with
`--system`.

After every selected pin succeeds, the tool deletes each of the cache's pins
that the whole set — not the selection — does not name. A dry run evaluates,
measures and lists those deletions, and pushes, pins or deletes nothing.

`--check` builds nothing and needs no token. It evaluates every selected out
path and asks `https://<cache>.cachix.org/<hash>.narinfo`, then exits non-zero
listing each output that is missing or unanswered. CI's `pin-cache` job runs
the same check on the set's `toolchain-*` entries, the outputs TC23 names, on
every trigger, from the compiler-free `ci-minimal` binary:

```bash
nix run .#ci-minimal -- check pin-cache
```

The implementation lives in `apps/ci/src/derivation_pin*.d`. One Event Horizon
scheduler runs at most `--jobs` pin pipelines concurrently; each command is
supervised with separate stdout/stderr capture and joined cleanup. An ordinary
target failure does not stop the other targets. SIGINT or SIGTERM cancels the
run, stops new targets, and waits for supervised children to terminate and reap
before the summary is printed. Cancellation does not undo a completed push or
pin, and a Nix daemon's work is outside the client's process group.

`--token` overrides `CACHIX_AUTH_TOKEN` in child environments and in the
deletion requests' `Authorization` header, never on a command line. Without a
token, the tool defaults to dry-run; `CI_DRY_RUN=1` also selects dry-run.
`--revisions` and `CI_PIN_REVISIONS` must be positive. `--cache` overrides
`CACHIX_CACHE`, with `sparkles` as the final default.

Storage is the deduplicated NAR size of the closure outside `cache.nixos.org`,
not compressed upload size or additional space relative to the target cache;
the footer states it against the cache's 10 GiB cap. Remote measurements follow
transitive references. A `*` marks a partial row; the footer says **Partial**
when any measurement is partial or unavailable. Failed upstream queries can
leave unclassified paths in that estimate. Unknown size is reported as
unavailable, rather than claiming the path is unbuilt.

The launcher targets POSIX hosts: Linux requires a working io_uring backend;
macOS uses kqueue. Native macOS validation is required before claiming parity.
Captured output is bounded to 64 MiB per stream; incomplete output is rejected
before parsing. No command deadline is imposed by default.

`dub run --single` rebuilds when `ci/toolchain-pin.d` changes, not when a module
under `apps/ci/src` does: after editing one, pass `--force`. Tests are
discovered through the `ci` package, rather than the single-file launcher:

```bash
dub test :ci -- -i 'derivation_pin' -v
```

## Job mapping

| GitHub Actions job                  | CircleCI job                         | Notes                                                                                                  |
| ----------------------------------- | ------------------------------------ | ------------------------------------------------------------------------------------------------------ |
| `test` (ubuntu × ldc2/dmd)          | `test-linux-ldc2`, `test-linux-dmd`  | Matrix over the `dc` parameter                                                                         |
| `test` (macos × ldc2)               | `test-macos`                         | Separate job — different executor                                                                      |
| `extracted-tests`                   | `extracted-tests`                    |                                                                                                        |
| `sanitize`                          | `sanitize-tests`                     | Linux LDC only: ASan; own `asan-dub` cache key                                                         |
| `test` (windows × ldc2)             | `test-windows`                       | No Nix: `setup-dlang` / `install-ldc-windows.sh`, `install-openssl-windows.sh`, then `test-windows.sh` |
| `nix-build` (ubuntu, macos)         | `nix-build-linux`, `nix-build-macos` |                                                                                                        |
| `nix-build-android`                 | `nix-build-android`                  |                                                                                                        |
| `lint`                              | `lint`                               |                                                                                                        |
| `docs` (build)                      | —                                    | GitHub Actions only (see below)                                                                        |
| `docs.yml` `deploy`                 | —                                    | GitHub Actions only (see below)                                                                        |
| `release.yml` `notify-dub-registry` | `notify-dub-registry`                |                                                                                                        |
| `release.yml` `nix-build-pin`       | `nix-build-pin-linux/-macos`         |                                                                                                        |
| `cloud-env` (native, restricted)    | —                                    | Bootstraps its own toolchain, so it deliberately skips `setup-nix`                                     |
| `ci` (fan-in)                       | `ci`                                 | CircleCI will not start it unless every `requires:` passed                                             |

### GitHub test-job budgets

The test matrix declares the whole-job timeout per leg: 75 minutes for x86-64
Linux LDC, 40 for Linux DMD and for each Windows LDC shard, 90 for macOS LDC,
and 120 for native ARM Linux LDC. These are cold-build allowances, not expected runtimes. They
include Nix setup, both test-runner modes, the enabled example sweeps, and cleanup.

In run `37375104839`, x86-64 Linux LDC passed the full test sweep in about
45 minutes and the example sweep in about ten minutes, then exceeded the
55-minute job cap during the X11/Wayland demos. Its 75-minute allowance
also covers setup and the remaining demos.

The 40-minute cap cancelled macOS twice after tests passed, during examples.
In cold run `37332583414`, macOS reached package 28/55 near 40 minutes;
the roughly 36-minute test prefix plus five-minute setup projects to about
78 minutes before examples.
Native ARM Linux twice exhausted it while building the uncached SPIR-V LLVM
toolchain, before tests started. An unfinished Nix derivation cannot be published
to the binary cache, so retrying the same capped build does not warm that artifact.
No test or example is skipped to fit these budgets; a completed job still needs
every enabled step to pass.

The aggregate Nix build job allows 90 minutes on macOS. On x86-64 Linux it
builds in four shards (`legacyPackages.<system>.allDesktopShards`,
`nix/packages/all.nix`), each on its own runner with 60 minutes: building one
derivation at a time, a rebuild of every application in one job reached 90
minutes, of which each shard's share is at least 22–30 (the logs end at that cap). The `examples` shard holds every
example, so it alone runs and hashes them after its build. The macOS leg of run `37375104839` hit its previous 40-minute cap while
still compiling desktop applications after cold dependency builds.
`with-cache.sh` publishes completed paths throughout the build, but the
job must finish the full closure and runnable examples in one attempt.

## `prepare-cloud-env.sh` — ephemeral agent containers

An agent container (Claude Code on the web, and anything comparable) clones the
repo into a box with no D toolchain and an egress policy this flake was never
written against. Point its setup script at one line:

```bash
/home/user/sparkles/ci/prepare-cloud-env.sh
```

It delegates to `nix-install.sh` and `nix-configure.sh`, and adds the four
things such a container needs that a CI runner does not: Nix on PATH for
_non-interactive_ shells, a `flake.lock` whose inputs resolve over the git
protocol, the project's Cachix caches, and dub registry packages seeded from
git. The reasoning for each is in the script's header comment.

### Choosing a devShell

`CI_DEVSHELL` names the shell to prebuild and wrap. It defaults to `default` —
the quiet one, because `full`'s `figlet` banner would pollute stdout captured by
an agent.

```bash
ci/prepare-cloud-env.sh                        # devShells.default (quiet)
CI_DEVSHELL=full ci/prepare-cloud-env.sh       # + figlet banner, for humans
CI_DEVSHELL=ci   ci/prepare-cloud-env.sh       # the CI floor, smallest closure
```

Re-running with a different `CI_DEVSHELL` is how you switch: the environment
snapshot and every wrapper are regenerated against whichever shell was named, so
the second run repoints `dub`, `ldc2` and friends at that shell's closure. The
run is otherwise idempotent — Nix, the lock rewrite and the seeded packages are
all reused.

### Other knobs

| Variable              | Effect                                                                     |
| --------------------- | -------------------------------------------------------------------------- |
| `CI_DEVSHELL`         | devShell to prebuild and wrap (default `default`)                          |
| `CI_WRAP_BIN`         | Where wrappers go. Defaults to `/usr/local/bin`, else `~/.local/bin`       |
| `CI_FORCE_GIT_INPUTS` | Rewrite `flake.lock` even where the tarball endpoints work; `0` forces off |
| `CI_FORCE_GIT_DEPS`   | Same, for seeding dub registry packages from git                           |

The two `CI_FORCE_*` knobs exist for the `cloud-env` CI job. A hosted runner has
open egress, so the script's own probes would take the fast native paths and the
workarounds would never run; forcing them exercises both without needing a proxy
that blocks `codeload.github.com`.

### Why the workarounds are shaped the way they are

Three findings are worth not rediscovering:

- **Binary caches cannot serve flake inputs.** With all three substituters
  configured and Nix's fetcher cache cleared, a `builtins.fetchTree` on a
  `github`-typed input still goes straight to `codeload` and fails in 0.33s —
  it never consults a substituter. Flake inputs are fetched at evaluation time; caches
  serve derivation outputs, and an input is not one. (A warm fetcher cache makes
  this look like it works, because a git checkout and a release tarball of the
  same rev have the same NAR hash.)

- **`shallow` carries the win.** Per repo a tarball is ~1.7× faster than a git
  fetch (1.26s vs 2.22s median, same rev, caches cleared between runs). But
  `shallow = true` is worth far more than that: nixpkgs is 66 MiB in 8s shallow
  against 2.69 GiB full. It has to be a lock _attribute_ — inside `flake.lock`
  the `url` is taken literally, so `?shallow=1` is parsed as part of the URL.

- **An untrusted user's substituter list is discarded, not merged.** A
  multi-user daemon ignores `substituters` and `trusted-public-keys` coming
  from a user who is not in `trusted-users` — and the symptom is not an error.
  The build just proceeds from source: LDC, DMD, dub, every tree-sitter
  grammar, about an hour. `nix-configure.sh` has a step for this but skips it
  under GitHub Actions, where it assumes `cachix/install-nix-action` arranged
  trust; `prepare-cloud-env.sh` is the caller that breaks that assumption, so
  it does the step itself for any daemon install and then _asserts_ the caches
  are in effect rather than trusting that they are. (Note `nix store info`
  writes its report to stderr — read `--json` on stdout instead.)

### What still does not work in a blocked-egress container

`ci examples verify` / the `verify-md-examples` hook. A markdown example is a dub
single-file program whose inline recipe pulls registry packages, and dub
resolves those **transitively at build time** — `vibe-container`, for one,
appears in no tracked file at all. The seeding step above works from
`dub.selections.json`, so it cannot know about them in advance, and each one
is another blocked `code.dlang.org` zip.

Commit with `SKIP=verify-md-examples` there, and let CI — which has open
egress — be what actually verifies the examples. The same goes for the
networked `lychee` hook.

One consequence to know: `nix ... --inputs-from .` (which `ci_nix_run` uses)
rejects a shallow git input with "has a commit hash but no branch/tag name". So
under the rewrite, reach for a tool via `nix develop` rather than `ci_nix_run`.

## Switching the primary provider

Both providers run the same suite and each ends in exactly **one** aggregate
job, so which one gates merges is a single setting — not a config change:

| Provider       | Required status check | Defined in                           |
| -------------- | --------------------- | ------------------------------------ |
| GitHub Actions | `CI`                  | `.github/workflows/ci.yml`, job `ci` |
| CircleCI       | `ci/circleci: ci`     | `.circleci/config.yml`, job `ci`     |

To switch, change that one entry in the branch-protection rule for `main`
(Settings → Branches → `main` → Require status checks). Nothing else moves:
both aggregates already `require`/`need` every other job, so adding or
removing a job never touches the protection rule.

Currently **GitHub Actions is primary and CircleCI is the backup.** Keep both
green while both are enabled; to retire one, drop its required check first,
then disable the project (CircleCI) or the workflow triggers (GitHub).

> [!NOTE]
> Neither aggregate covers the docs _deploy_. On GitHub Actions it lives in a
> separate workflow (`docs.yml`) and posts its own status; CircleCI does not
> run it at all (see below). Deliberate either way: a failed preview deploy
> should not block a merge.

> [!NOTE]
> **Post-merge coverage on GitHub Actions is `main-checks.yml`, not `ci.yml`.**
> A merge here is a rebase, so the commit that lands on `main` has a SHA no run
> has seen. Rather than rebuild it or leave it bare, `main-checks.yml` compares
> the landed **tree** against the tree the pull request built and, when they
> match, mirrors that pull request's checks onto the commit (`ci github mirror-checks`,
> run from the 121 MiB `.#ci-minimal` output rather than the 2.4 GiB `.#ci`).
> When they differ — the base moved under the pull request, so the merge produced
> content nothing has built — it calls `ci.yml` as a reusable workflow so the
> real jobs report against that commit.
> `ci stats --merges` measures the split: 75.7% mirrored, 24.3% rebuilt,
> about 2.7 full runs a week.
>
> This is also why no job in `ci.yml` carries an `if:` guard any more. A called
> workflow reports the _caller's_ event, so on the rebuild path the event is
> `push`, and a job gated to `pull_request` would make that rebuild report green
> having built nothing. A merge-queue run is the same trap from the other side:
> it is the only run that sees the batched result, so skipping the matrix there
> would gate merges on nothing. `main-checks.yml` also carries a
> `workflow_dispatch` (defaulting to a dry run) so the mirror can be rehearsed
> against a commit without waiting for a merge.
>
> CircleCI still runs its full matrix on `main` unconditionally, and posts no
> status that is visible on the commit today.

## Setting up the CircleCI project

1. Create a **context** named `sparkles-ci` and add every variable from the
   table above that applies (the two Cachix values, `NIX_SUBSTITUTERS`,
   `NIX_TRUSTED_PUBLIC_KEYS`, `GITHUB_TOKEN`, and optionally
   `DUB_REGISTRY_SECRET`). The Cloudflare values are **not** needed — the docs
   deploy does not run here.
   - `GITHUB_TOKEN` must be a real PAT with `public_repo`. CircleCI has no
     equivalent of the automatic `github.token`.
2. Turn on **Auto-cancel redundant workflows** in project settings. That is the
   replacement for `concurrency.cancel-in-progress`; there is no config-file
   equivalent.
3. macOS jobs need a **Performance plan** — the Free plan has no macOS access
   at all, and a concurrency limit of 1.
4. Nothing needs "dynamic config" / setup workflows. The docs path filter is
   handled inside the job.

## Substituters: two ways to configure them

`flake.nix` declares this project's caches in its `nixConfig` block, but Nix
ignores a flake's own config by default — it warns
`ignoring untrusted flake configuration setting 'extra-substituters'` and then
builds from source, which for this repo means the whole D toolchain.

There are two ways to avoid that, and the two providers use different ones:

- **CircleCI** sets `NIX_ACCEPT_FLAKE_CONFIG: true`, so `flake.nix` is the
  single source of truth. This is only safe because CircleCI does not build
  forked PRs unless the project opts in; a branch that can set
  `extra-trusted-public-keys` can make Nix accept paths from a cache it chose.
  **Do not enable "Build forked pull requests" while this is on.**
- **GitHub Actions** leaves it off and passes the caches explicitly through
  `NIX_SUBSTITUTERS` / `NIX_TRUSTED_PUBLIC_KEYS`, because it _does_ build fork
  PRs. The cost is that those repo variables must list every cache
  `flake.nix` names, and drift between the two is silent.

## Two binary caches: R2 and Cachix

| Cache                                    | Holds                                                     | Bound                               |
| ---------------------------------------- | --------------------------------------------------------- | ----------------------------------- |
| `https://cache.sparkles.petar-kirov.dev` | Everything CI builds, with its closure (the primary)      | None; R2 bills storage by the GB    |
| `sparkles.cachix.org`                    | The pin set (TC24): the toolchain and the heavy libraries | 10 GiB, least recently used evicted |

The first is the Cloudflare R2 bucket `sparkles-nix-cache`, served through
its custom domain. Nix reads it as an ordinary HTTP binary cache, with no
credentials; CI writes it through R2's S3 API (`lib/r2.sh`). Paths pushed
there are signed with `cache.sparkles.petar-kirov.dev-1`, whose secret half
exists only as the `NIX_R2_SIGNING_KEY` repository secret.

Every build CI runs goes to R2 only: `with-cache.sh` pushes each path as it
is built. Cachix used to receive the same pushes, and its 10 GiB filled with
pull-request builds that evicted what was expensive to rebuild — the LLVM
fork's 2.3 GiB source among them. Now it holds only what
`toolchain-pin.d` pushes and pins (TC24) and the releases `release-pin.sh`
pins, so its bound is a budget for pins rather than a race against CI.

The pin set is mostly substituted rather than built, so `with-cache.sh`
never sees it; the `pin-cache` job first mirrors every `toolchain-*` output R2
lacks (`push-pin-set-r2.sh`), and then its gate (TC23) accepts an output
that R2 serves. R2 is the cache of record; Cachix is best effort, a cheaper
source to copy from while it still holds an output.

When R2 lacks a toolchain output — a pull request moved the lock and no one
built it yet — `pin-plan` plans it before the gate runs
(`toolchain-pin-check --plan`, TCD13). One Cachix serves is copied by the
mirror step. Each other missing output whose recorded cost fits the budget in
`ci/pipeline.json`, or that has no recorded cost, is built by `pin-build` on
a runner of its system, through `with-cache.sh`, so it reaches R2 as it
finishes. One over the budget, and one that needs it, is reported with the
`toolchain-pin.d` command that builds it on a developer host. Each build is
recorded as a `pin-build:<pin>` task (`ci perf record`), and a pin's cost is
the median of its records on `refs/perf/data`, which `ci cache pin-costs`
writes out for the plan.

`nix-cache-info` in the bucket was written once by hand, not by Nix (which
writes `StoreDir` alone, leaving priority 50):

```text
StoreDir: /nix/store
WantMassQuery: 1
Priority: 40
```

so Nix asks it before Cachix (41), alongside cache.nixos.org (also 40, and
first in the substituter list). Rewrite it with
`curl --aws-sigv4 "aws:amz:auto:s3" --user "$KEY_ID:$SECRET" --upload-file …`
against `https://<account>.r2.cloudflarestorage.com/sparkles-nix-cache/nix-cache-info`,
then purge its URL in Cloudflare (Caching → Configuration), whose edge keeps
it for a day.

### Served from Cloudflare's edge

The custom domain sits behind three Cache Rules on the `petar-kirov.dev`
zone, without which nothing is cached (`.narinfo` is not an extension
Cloudflare caches by default):

| Rule                | Matches                   | Edge TTL | 404      |
| ------------------- | ------------------------- | -------- | -------- |
| `nix-cache nar`     | path starts with `/nar/`  | 1 month  | no cache |
| `nix-cache narinfo` | path ends with `.narinfo` | 1 hour   | no cache |
| `nix-cache info`    | path is `/nix-cache-info` | 1 day    | —        |

All three ignore the origin's cache-control and bypass the browser cache. A
NAR never changes, so a month is safe; a narinfo is cached for an hour so a
path `ci cache gc-r2` deletes stops being advertised soon after. A 404 is never
cached, because a path pushed a minute ago must not keep looking missing.
NARs over 512 MB exceed Cloudflare's cacheable size and come from R2
directly.

### Garbage-collection roots

R2 does not evict, so the bucket needs collecting, and Nix cannot collect a
binary cache. The roots it keeps are objects in the bucket itself:
`gc-roots/<tree>/<label>-<system>`, one store path per line, written after a
build by `gc-root.sh` (`all-desktop`, `all-desktop-<shard>`, `all-android`,
`static-apps`) and by
`push-pin-set-r2.sh` (`pin-set`), and by `action-store.sh`
(`actions-<placement>-<shard>`). `gc-root.sh` copies the paths' closures
first, so a root names only what the bucket can serve.

They are keyed by the git **tree**, not the commit. A pull request lands by
rebase, and when the landed tree equals the tree the pull request built,
`main-checks.yml` mirrors the pull request's checks instead of rebuilding
(see AGENTS.md). The same equality makes the pull request's roots `main`'s,
with nothing copied.

`ci cache gc-r2` collects, weekly (`.github/workflows/r2-gc.yml`). It keeps the
roots of the trees of `HEAD`'s last 30 first-parent commits — `cachix pin
--keep-revisions`, with git history as the revision list — and every object
younger than 14 days, which covers open pull requests and uploads still in
flight; marks their closures by walking narinfo `References`; and deletes the
narinfos, NARs and roots left over, narinfos first so no client sees a
narinfo whose NAR is gone. It never touches what it does not recognise
(`nix-cache-info`, `log/`), and it refuses to run when no root survives. A
pull request that changes it runs it as a dry run against the bucket; a
manual dispatch is a dry run unless told otherwise:

```bash
gh workflow run r2-gc.yml -f dry_run=false
```

Locally, with the R2 credentials exported, `nix run .#ci-minimal -- cache gc-r2
--dry-run` prints the same plan; `R2_ENDPOINT` points it at another S3 server
(a local MinIO, for testing).

An age-based R2 lifecycle rule cannot do this: narinfos and NARs of every
build share two prefixes, so a rule would expire the toolchain as readily as a
stale pull request.

## Cold start and `devShells.ci`

The first pipeline on a new project has an empty `/nix` cache and pays for the
whole closure, and that is much worse on Linux than on macOS: `devShells.full`
carries Linux-only tools no CI job touches.

So the test jobs on **both** providers activate **`devShells.ci`**
(`nix/shells/default.nix`), not `default`. It is the same shell minus
everything interactive:

|                     | Closure (x86_64-linux) |
| ------------------- | ---------------------- |
| `devShells.default` | 4.8 GiB                |
| `devShells.ci`      | **3.2 GiB**            |

The biggest single cut is `chromium` (1.7 GiB), which exists only for
`libs/twoslash/examples/visual-check.mjs` — a `.mjs`, so neither
`ci examples standalone` (which globs `.d`) nor any other job runs it. Also gone:
`perf` (nothing execs the CLI; the probes call `perf_event_open` and link
libpfm), the profilers, the benchmark harnesses and corpora, the
text-conformance oracle libraries and PyD Python (not a root sub-package), and
the pre-commit tooling.

What deliberately **stays**, because dropping it would turn a test into a
silent skip rather than a saving: the tree-sitter grammar bundle, the JSON
conformance corpora, the DMD import paths, `valgrind` (three
`docs/research/sanitizers/examples` probes exec it and print SKIP without it),
and `elfutils`/`libpfm` (the cpu-pmu examples link `dw`/`elf`/`pfm`, so a
missing one is a link error). The flake-input exports
(`$SPARKLES_FLAKE_INPUT_*`, `$SPARKLES_ALL_FLAKE_INPUTS`) live here too:
`dmd-fmt` corpus tests **assert** `$SPARKLES_FLAKE_INPUT_DMD_SRC` exists, so
dropping them fails the suite rather than skipping it.

`devShells.ci` is in the `all-desktop` aggregate, so `nix-build-*` pushes it to
the R2 cache and the other jobs restore rather than build it. `devShells.full` is in
that aggregate too, so dropping it from the test jobs does not stop it being
built — a breakage in the full shell still fails `nix-build-*`. What the test
jobs would no longer catch is a _test_ that needs something only `full` has, so
everything a CI job links, execs, or skips without deliberately stays in `ci`
(see the list above).

Even so, let the first pipeline finish — it is what populates both the
CircleCI `/nix` cache and the R2 cache. Subsequent runs restore instead of fetching.

## stdin is a TTY on CircleCI

A CircleCI `run` step allocates a terminal on stdin; a GitHub Actions step does
not. Anything that branches on `isatty(0)` therefore behaves differently on the
two providers, and the CircleCI side is the surprising one — a batch job that
looks interactive.

This is not hypothetical: `README.md`'s `readme_prompts` example picks
`PromptPolicy.interactive` vs `takeDefault` exactly that way, and inheriting a
terminal made it render a select prompt and then die on the EOF behind it.

The fix is in `apps/ci`, not here: every example runs with `/dev/null` as its
standard input (`example:run`), and every test worker's standard input is the
runner's command pipe, so children always see a non-terminal, already-EOF
stdin. That makes the behaviour identical on both providers _and_
on a developer's terminal, where `ci examples verify` would otherwise stall on the
same prompt. If you add a step that runs a program which might prompt, either
route it through `ci` or redirect `</dev/null` yourself.

## The docs site is GitHub-only

`docs` (build) and the Cloudflare Pages deploy run on GitHub Actions alone.
Both providers _could_ build the site, but only one can deploy it: there is a
single Pages project behind one set of credentials, and two pipelines pushing
to it would race for the same deployment and post duplicate preview comments.

So CircleCI runs neither — building it twice to deploy it once buys nothing,
and it keeps the Cloudflare credentials out of the CircleCI context entirely.
`ci/deploy-cloudflare-pages.sh` and `ci/pr-comment.sh` stay: GitHub Actions
still uses them, and they were never provider-specific.

## Behaviour that could not be ported

- **No `merge_group` trigger.** CircleCI does not integrate with GitHub merge
  queues. If the queue is in use, GitHub Actions has to stay the gate.
- **No "release published" event.** `release.yml` deliberately fires on the
  published Release rather than the tag push, leaving a window in which a
  mistaken tag can be deleted before the registry is nudged. The CircleCI
  `release` workflow fires on the `v*` tag push, so that window is gone.
- **No per-job wall-clock timeout.** The GitHub `timeout-minutes` caps exist
  because the hosted Apple-Silicon runner occasionally hangs (a 5m job has
  stalled for 78m). CircleCI's `no_output_timeout` only catches a step that
  goes _silent_ — and worse, `ci` renders a live spinner here (stdout is a
  TTY), so a stalled step produces output forever and can never trip it. The
  long steps therefore run under `ci/run-batch.sh <limit> …`, which supplies
  a real `timeout` and pipes stdout so the spinner degrades to plain lines.
- **`paths:` filters** have no CircleCI equivalent short of dynamic config.
  Nothing needs one now that the docs jobs are GitHub-only; the pattern if it
  is ever wanted again is a first step that diffs against the base ref and
  calls `circleci-agent step halt`.

## Cost

Measured with `ci stats` over `2026-07-06 … 2026-08-06`. GitHub's Actions
API caps pagination at 1000 runs, so the sample is the most recent 1000 of the
window's 1396 runs (3176 jobs, 16,363 job-minutes); the monthly figures below
scale that by 1.396.

| Runner         | Jobs/mo | Minutes/mo | CircleCI class   | Credits/min |     Credits/mo |
| -------------- | ------: | ---------: | ---------------- | ----------: | -------------: |
| ubuntu-latest  |  ~3,040 |    ~16,040 | Linux VM `large` |          20 |       ~320,700 |
| macos-latest   |    ~930 |     ~6,480 | `m4pro.medium`   |         200 |     ~1,295,000 |
| windows-latest |    ~465 |       ~330 | `windows.medium` |          40 |        ~13,200 |
| **Total**      |  ~4,435 |    ~22,850 |                  |             | **~1,629,000** |

Against CircleCI's 30,000 included credits and $15 per additional 25,000, that
is roughly **$960/month** — versus **$0 today**, because this repository is
public and GitHub-hosted runners are free for public repos.

**macOS is 79% of that.** The two macOS jobs (`test-macos`, `nix-build-macos`)
run on every pipeline at 200 credits/min, ten times the Linux rate. The single
highest-leverage change is to stop running them per-PR:

| Lever                                                     |           Saving |
| --------------------------------------------------------- | ---------------: |
| macOS on `main` + nightly only, not every PR (≈90% fewer) |         ~$700/mo |
| Linux `medium` instead of `large` (2 vCPU, slower)        |          ~$96/mo |
| Auto-cancel redundant workflows                           | volume-dependent |

For context on the volume itself: 1396 pipeline runs in 31 days is ~45/day,
and the fan-out is ~9 jobs per CI run. Halving the number of runs halves the
bill more reliably than any resource-class change.
