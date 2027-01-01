---
status: draft
owner: sparkles:ci
reviewed: 2026-12-06
---

# The CI pipeline — Delivery plan

The [specification](./SPEC.md) is delivered in two pull requests and two
separate efforts. Each milestone is one or more commits that build and pass
on their own; [testing.md](./testing.md) holds the oracles its acceptance
cites.

## Pull request A — planned CI

Branch `ci/pipeline-plan`. Milestones P1 to P13, in order; the pull request
is measured on its own runs (P12) before it merges.

| Milestone | Obligations                            | Status  |
| --------- | -------------------------------------- | ------- |
| P1        | CPD2                                   | done    |
| P2        | CIP11 prerequisite                     | done    |
| P3        | CIP17                                  | done    |
| P4        | CPD15                                  | done    |
| P5        | CIP1, CIP2, CIP4 to CIP8, CIP10, CIP11 | done    |
| P6        | CIP3, CIP13                            | done    |
| P7        | CIP9, CIP12, CIP14 to CIP19, CIP24     | done    |
| P8        | CIP20 to CIP23                         | done    |
| P9        | CIP26                                  | done    |
| P10       | CIP25                                  | done    |
| P11       | slow tests in shards (CIP6)            | done    |
| P12       | CIP27                                  | partial |
| P13       | CPD12, CPD14                           | done    |

### P1: One specification area

Move `docs/specs/ci/observability/` to
`docs/specs/ci/observability/`, and task DAG §1.3 (CIC13 to CIC15) into this
specification, keeping every requirement ID. Update every link, the sidebar
and `docs/specs/evidence-backlog.txt`; leave a link in each old place.
**Accept:** `ci check sidebar`, `ci check spec-evidence`, the docs build and
`lychee-offline` pass; `grep` finds no link to the old paths.

### P2: Pure evaluation

Remove the import-from-derivation in `libs/iroh-send/package.nix` and
`nix/packages/android/iroh-send.nix`: vendor sendme's crates with a fixed
hash and patch its lock in `postPatch`, or commit the patched lock.
**Accept:** `nix eval --option allow-import-from-derivation false` of every
target of CI, for all three systems, succeeds; `fsx` and
`fileset-explorer-apk` build with unchanged out-path contents.

### P3: One compile of the CI tool

`packages.ci` wraps `packages.ci-minimal`'s binary with the toolchain on
`PATH`. **Accept:** building `.#ci` after `.#ci-minimal` compiles no D;
`ci --version` from both reports the same build info.

### P4: Nix formats in build-primitives

One Nix base-32 codec (encode and decode), a narinfo parser covering every
field Nix writes, and a store-path parser, in
`sparkles.build_primitives.content_addressing`. The copies in
`build_graph.fetch`, `apps/ci`'s pin modules and `r2_gc` move onto them.
**Accept:** the oracle of testing.md §1.

### P5: The partition pass and Nix targets

- The packing of placements and shards moves from `apps/ci` into a `task`
  partition module of `sparkles:build-primitives`, unchanged in behavior.
- `ci/placements.json` becomes `ci/pipeline.json` (CIP1), and its readers
  move with it.
- Nix targets are evaluated through Determinate's `nix eval --json` with
  `eval-cores = 0`, one process for every system, and their narinfo checked
  through libcurl (`apps/ci/src/pipeline_plan.d`). Nix targets as task nodes
  with a `sparkles:nix` driver belong to P14.
- Members (CIP8), the cache check (CIP7) and packing by cost (CIP10).
- Build durations of Nix derivations are recorded from Nix's internal-JSON
  log as tasks of the run record, so packing has costs.
  **Accept:** testing.md §2 and §3; `ci placements list` prints the same
  shards from the same history as before.

### P6: `ci pipeline plan`

The command and its `github` and `local` renderings (CIP3), the plan
document (CIP6) and the no-op row (CIP13). `ci placements list`,
`ci slow-tests list` and the pin plan become parts of it.
**Accept:** testing.md §4.

### P7: The workflow

Rewrite `ci.yml` as §6 of the specification:

- a `plan` job that builds and pushes `ci-minimal` and runs the read-only
  checks; `placements`, `slow-tests-list`, `pin-plan`, `pin-cache` and
  `spec-evidence` fold into it;
- `bootstrap (<system>)` for every system;
- `build (<system>, <n>)` from the plan; `nix-build`, `nix-build-android`,
  `static-apps`, `text-conformance` and `nix-wasm`'s builds fold into it, and
  `allDesktopShards` goes;
- the reproducibility comparisons read `NarHash` (CIP24);
- the aggregating job checks the plan (CIP14);
- a check rejects event guards (CIP12).
  **Accept:** testing.md §5; a run on a commit that changes nothing Nix builds
  schedules no build job; a run on a commit that changes `apps/ci` builds
  `ci-minimal` at most twice.

### P8: Runner utilization

The sampler (CIP20), the per-step join and the findings in the aggregating
job (CIP21, CIP22), and the `ci.step.*` metrics (CIP23).
**Accept:** testing.md §6.

**Result:** the report job's `ci pipeline utilization --record` writes one
run record with a task `ci-job:<job>` per job and each sampled step's
`ci.step.<step>.cpu`, `.mem` and `.idle` (`jobTasks`); the record is uploaded
as `perf-records-report`, so `perf append` takes it to `refs/perf/data` with
the jobs' own records.

### P9: The pull request comment

CIP26. **Accept:** a pull request from a branch of this repository gets one
comment, updated in place; a pull request from a fork writes the step
summary and records the degradation.

### P10: One documentation build

The documentation job of `ci.yml` deploys the preview; `docs.yml` keeps only
its push to `main`. **Accept:** a pull request that changes `docs/` builds
the site once.

### P11: Slow tests in the shards

`ci test --placement P --shard K/N` packs the placement's `@slow` tests with
its other tests by recorded duration; the per-leg slow jobs go.
**Accept:** every `@slow` test of `ci slow-tests list` runs in exactly one
shard per leg, and a slow test with no record weighs the default weight.

### P12: Measured

**Accept:** CIP27 reported on the pull request's own runs: time to green and
runner-minutes against #782 to #801 (medians 76 and 810 minutes), the
under-utilization findings, and the job count.

**Measured** on the first green runs of both pull requests, on a warm cache
(2026-12-06), and on #802, the last run of the old workflow:

| Run                   | Time to green | Runner-minutes | Jobs run (skipped) |
| --------------------- | ------------: | -------------: | -----------------: |
| #782 to #801, median  |        76 min |            810 |                  — |
| #802, run 47583455034 |        48 min |            567 |             44 (1) |
| A, run 47710736495    |        76 min |            365 |             34 (2) |
| B, run 47710736326    |        59 min |            350 |             34 (2) |

Runner-minutes fell by 55% against the median and by 37% against #802,
mostly because the setup is done once: the plan job finished after 3.3
minutes, and every build output was cached.

Time to green did not fall, and these runs cannot show whether the pipeline
lowers it. In every run, #802's included, an x86-64 test shard set it, and
how long that shard took depended on how many tasks it admitted at once:

| Run  | Shard | Work (compile + test) | Admitted at once |   Wall |
| ---- | ----- | --------------------: | ---------------: | -----: |
| #802 | 1/2   |                52 min |                3 | 24 min |
| #802 | 2/2   |                28 min |                1 | 29 min |
| A    | 1/2   |                28 min |                2 | 16 min |
| A    | 2/2   |                65 min |                1 | 66 min |
| B    | 1/2   |                34 min |                2 | 18 min |
| B    | 2/2   |                34 min |                1 | 35 min |

`ci test` capped its capacity by the 1-minute load it read at the start,
which right after the runner's Nix setup was anywhere from 1 to 3 or more.
The utilization report names the cost: the test, sanitizer and DMD shards ran
at 26% CPU (p95 30%) on 4 cores, 196 idle core-minutes in A's slowest shard
alone. Two other effects blur the comparison: A's runner ran the same tests
2.5 times slower than B's (`font-oracle` took 16 minutes against 5), and A
and B ran at the same time, sharing GitHub's 20 concurrent jobs, so B's
slowest shard queued for 20 minutes.

A dedicated runner ignores its load at the start (`capacityLoad`): the load
there is the job's own setup. On Linux a run now also sizes itself again as
it goes: the gate gives the processors online less the work outside the run,
its own cgroup's CPU time discounted (task-DAG TDM10, `RunWatch.followCpu`),
so a shared host's run widens when other work ends and narrows when it
starts. CIP27 stays
open until the monthly median is measured.

### P13: `sparkles:nix` on Determinate

Make Determinate's `nix-src` a flake input and `sparkles:nix`'s default Nix,
with upstream as a second tested configuration. Rewrite
[its specification](../../nix/SPEC.md) for multi-threaded evaluation: a real
`GcThreadGuard` binding `GC_register_my_thread`, per-state settings, a
helper that forces many attributes with errors isolated per attribute. Open
the three C API proposals of CPD12. **Accept:** the nix library's tests pass
on both configurations; a test forces 100 attributes from 4 registered
threads.

**Result:** `sparkles:nix` links Determinate Nix 3.24.5 by default
(`determinate-nix-src` in `flake.nix`) and upstream Nix as its
`unittest-upstream` configuration, which CI tests on its own. The
[specification](../../nix/SPEC.md) covers multi-threaded evaluation:
`GcThreadGuard` (`libs/nix/src/sparkles/nix/gc.d`) binds
`GC_register_my_thread`, and `forceAttrPaths` (`sparkles.nix.force`) forces
many attribute paths on the evaluator's threads with each path's error its
own. `nix.force.registeredThreads.hundredAttrsFourThreads` forces 100
attributes from 4 registered threads. The three C API proposals are drafted
in [c-api-proposals.md](../../nix/c-api-proposals.md) for the owner to file
with NixOS/nix and Determinate; none has been filed yet.

P13 belongs to pull request A so that pull request B starts from it.

## Pull request B — the in-house evaluator and its cache

| Milestone | Obligations  | Status |
| --------- | ------------ | ------ |
| P14       | CPD12        | done   |
| P15       | CPD13, CPD19 | done   |

### P14: The in-house evaluator

The Nix-target driver evaluates through `sparkles:nix` in process: one
`EvalState`, `eval-cores`, one parallel force of every target's paths.
**Accept:** it replaces the CLI backend only when its median of seven plan
runs is faster.

**Result:** `nix-eval --targets` (`apps/nix-eval`, `sparkles.nix.force`) is
the evaluator, and `ci pipeline plan --evaluator native` runs it. On a
32-core x86-64 host, with the history unreachable in both, a whole plan took
21.4 s (median of three) against 50.2 s with upstream Nix's `nix eval`, and
produced the same plan; the evaluation alone took 5.2 s. The plan job uses it
whenever Determinate Nix's C libraries are cached, and falls back to `nix
eval` otherwise. Nix targets as task nodes of the graph remain open.

### P15: The traced evaluation cache

The Sparkles fork of Determinate's `nix-src` with the tracing patch,
registered as a toolchain component; version 1 of the cache in the shared
store. **Accept:** a commit that touches no file a target read reuses its
out paths; a commit that changes one such file re-evaluates that target's
group; a cold run and a cached run plan byte-identical plans (CIP5).

**Result:** the patch is `nix/patches/determinate-source-read-hook.patch`
(upstreaming UN1), applied to the pinned source until a fork repository
holds it. A target's `evalGroup` names its group; Android's APKs embed the
whole repository, so they read every file and form a group of their own.
On a 32-core host: a cold plan 26.1 s; a warm one 15.7 s, both groups
reused, the plan byte-identical; after editing a file no target read, the
default group was reused and the Android group evaluated again, the plan
byte-identical; after editing a file the default group read, both groups
evaluated again. What remained of a warm plan was mostly the narinfo
requests, one at a time; they now run sixteen at a time (CPD16): 298
outputs in 0.35 s instead of 2.2 s, the plan byte-identical.

## Pull request C — Nix outputs as task nodes

| Milestone | Obligations  | Status  |
| --------- | ------------ | ------- |
| P16       | CPD11, CPD20 | done    |
| P18       | CIP30, CPD24 | partial |

### P16: Nix outputs as task nodes

Each output the plan finds missing becomes a task node (CPD11, CPD20): its
prerequisites are the other missing outputs of its system whose derivation
its own derivation's closure holds, and the outputs an edge joins pack into
one build job, weighed together, so a chain is built once. A build job runs
its outputs as a task graph, `ci pipeline build`: one `nix build` node per
output, the plan's edges, a node fresh when every required cache holds its
output, at most `maxParallelBuilds` at once, each recorded as
`nix-build:<item>`. Local `ci pipeline` runs the same graph for the host's
system instead of skipping the Nix builds. **Accept:** `ci-minimal` and
`ci`, which wraps it, land in one build job; a build job whose outputs the
cache already holds builds nothing; the plan stays byte-identical across
repeated runs (CIP5).

**Result:** `prerequisitesFrom` and `dependencyGroups` in
`apps/ci/src/pipeline_plan.d`; `ci pipeline build` and `ci pipeline
--nix-builds` in `apps/ci/src/pipeline_build.d`. On this branch's own plan
the `ci` chain (`ci-minimal`, `ci`, the three dev shells, `release-full`)
is one job per system, with its edges in `after`; a job of two outputs, one
after the other, built in that order and recorded both, and with the first
broken, the second was not started and the job failed naming both. A
build job's freshness is still the plan's cache check: an output the cache
holds is never in a job, and `nix build` substitutes what a job's outputs
share with the cache.

### P17: Capacity across providers (proposed)

Blocked on an account with a second provider (CPD23). In order: capacity and
allowances in the configuration; the remaining allowance and queue as recorded
inputs of the plan; placement by finish time, printed and not acted on, and
compared with what the runs did; then Nix builds moved, then Linux shards.
**Accept:** with every other provider's capacity at zero the plan is
byte-identical to today's; a moved job that never reports fails the run; a
fork's pull request moves nothing.

### P18: The CI tool's own build

The CI tool's packages compiled in parallel and without optimization (CIP30,
CPD24). **Accept:** a build from nothing takes under one minute on a hosted
four-core runner.

## Separate efforts

- **HTTP client.** HTTP/1.1 and HTTP/2 over Event Horizon in `sparkles:http`,
  with TLS and DNS, in its own worktree and specification. The plan moves its
  narinfo requests onto it when it lands (CPD16).
- **Later.** A worker pool in Event Horizon; durable execution; per-thunk
  read tracing (CPD13 version 2); narinfo signatures, `.drv` parsing and a
  NAR reader (CPD15); selecting platform checks by changed inputs (CPD7).
