---
status: draft
owner: sparkles:ci
reviewed: 2026-12-06
---

# The CI pipeline — Decisions

Each entry records a question, the alternatives, the choice and when to
revisit it. The owner accepted every entry below in the design review of
2026-12-06, which measured the pull request records of #781 to #801 on
`refs/perf/data`.

## CPD1: Optimize time to green

**Question.** What does the pipeline optimize? **Alternatives:** time to
green; runner-minutes; both equally. **Choice:** the median time to green
(CIP27). Runner-minutes may rise when parallelism buys time to green. **Why:**
every PR of the measured set ran 20 jobs at once, GitHub's limit, so total
work divided by 20 bounded the time to green; cutting fixed setup cuts both.
**Revisit** if the repository moves to runners without a concurrency limit.

## CPD2: One specification for the CI area

**Choice.** `docs/specs/ci/pipeline/` specifies the plan, the configuration
and the workflow mapping. The `ci pipeline` command and its placements
(task DAG §1.3, CIC13 to CIC15) and the observability specification move
under `docs/specs/ci/`, keeping their requirement IDs; the build-primitives
tree links to them. **Why:** the CI area had its contracts in three trees,
and `ci pipeline` was specified in the commands' specification.

## CPD3: The planning job runs the pull request's own CI tool

**Alternatives:** the pull request's `ci-minimal`; a pinned revision, always
cached; the pull request's with a pinned fallback. **Choice:** the pull
request's own, built once and pushed (CIP16). **Why:** CI should test the
tool it runs. About twenty jobs built it in parallel before, so building it
once adds no latency and removes the duplicate work.

## CPD4: Caches are named, and a target requires all of its caches

**Alternatives:** any configured substituter counts, as `mcl ci`'s
`cachedAt` does; a chosen list must all hold it. **Choice:** each target
names its required caches, defaulting to the configuration's list; Sparkles'
default is R2 alone (CIP7). **Why:** R2 is Sparkles' cache of record
([TC23](../../toolchain/SPEC.md#_8-platforms-tests-and-caches)) and Cachix
evicts, so a path only Cachix holds can vanish between plan and use. Other
repositories need a package in several caches, or in one specific cache.
"Any of" is not offered until a use needs it.

## CPD5: Only the assigned job builds and pushes

**Choice.** CIP9 and CIP18. A planning miss builds locally and is a
degradation, not a failure, so a race with a cache never turns a run red.
The planning job and the bootstrap jobs push what they build.

## CPD6: Jobs are chosen from data, and every skip is visible

**Context.** `ci.yml` forbade every `if:` because, when `main-checks.yml`
calls it, jobs see the caller's `push` event, and a merge-queue run is the
only run that tests a batch: a guard on the event made rebuilds report green
having built nothing. The deeper hazard is that the aggregating job counted
`skipped` as success. **Choice:** jobs may depend on plan outputs, never on
the event (CIP12); every skip has a reason (CIP13); the aggregating job fails
a planned job that did not succeed (CIP14). **Why:** a skip because an output
is cached is sound, but a planner bug would otherwise look green.

## CPD7: Steps that run programs stay in the platform jobs

`run-all-examples`, the GPU read-backs and the windowing demos run programs;
no cache can say they would pass. They run in the platform jobs on every run.
Selecting them by changed inputs is future work.

## CPD8: A provider-neutral plan with a generic core

**Choice.** The plan is a JSON document; providers render it (CIP3), and the
planning core names nothing of Sparkles (CIP2). GitHub Actions is rendered
first; GitLab and others follow when needed. **Why:** `ci` is meant as the
successor of `mcl ci`, which served many repositories.

## CPD9: The configuration is `ci/pipeline.json`

`ci/placements.json` grows into `ci/pipeline.json` (schema
`sparkles.ci.pipeline`); "placements" remains the name of one section.

## CPD10: `ci pipeline plan` and `ci pipeline run`

**Alternatives:** a separate `ci plan`; `ci pipeline plan|run` with a
`--provider` option. **Choice:** the latter, with bare `ci pipeline` meaning
`run` and `ci placements list` kept as an alias for one release. **Why:** one
noun for the area; `--provider local` makes "what runs locally is what CI
runs" structural. **Cost:** a plan is about jobs and a run is about tasks,
which the specification keeps apart.

## CPD11: No new graph library

**Question.** Does planning need a `sparkles:pipeline` library? **Choice:**
no. The task DAG is the model; planning is a partitioning pass over it in
`sparkles:build-primitives`; Nix targets are task nodes whose freshness is
the cache check; provider rendering joins `sparkles:ci-provider`, which stays
small because `sparkles:build-graph` depends on it (§10 of the
specification).

## CPD12: Evaluate on Determinate Nix, in process, in parallel

**Alternatives:** `nix-eval-jobs` worker processes; one upstream `nix eval`
process per system; an in-house evaluator. **Measured:** one `nix eval` for
all three systems took 38 s and 1.6 GB; three in parallel, 17 s for the
slowest; `nix-eval-jobs` with 8 workers, 20 to 24 s. **Choice:** an in-house
evaluator on `sparkles:nix`, built on Determinate Nix, whose `eval-cores`
evaluates one `EvalState` on many threads and instantiates derivations in
parallel. Until it beats it, the plan runs Determinate's `nix eval --json`
with `eval-cores = 0`. **Consequences:** the specification of
[`sparkles:nix`](../../nix/SPEC.md) drops "multi-threaded evaluation" from
its non-goals; it binds `GC_register_my_thread` from Determinate's libgc; and
three C API additions are proposed upstream and to Determinate: thread
registration, a parallel deep force, and `nix_eval_state_builder_set_setting`.
Lix offers no C API; upstream Nix has no parallel evaluator.

## CPD13: An evaluation cache keyed on traced reads

**Alternatives:** a key on the whole tracked tree, which hits only on the
same commit; a declared fileset, which is wrong whenever evaluation reads
outside it; OS-level tracing, which sees a whole copied tree and misses
in-process caches; a Nix patch that records each read. **Choice:** a patch in
a Sparkles fork of Determinate's `nix-src`, managed like the toolchain forks
([TCU1 to TCU5](../../toolchain/upstreaming.md)): a tracing source accessor
below the evaluator's caches, plus events for `getEnv`, fetchers and
import-from-derivation. Version 1 keeps the union of reads per group of
targets, as devenv does; version 2 records reads per thunk and is proposed
upstream through NixOS/nix#14234. The key also holds the Nix build, the
system, the settings and `flake.lock`.

## CPD14: Licensing

Sparkles' bindings include Determinate's LGPL-2.1 headers and link the
libraries dynamically, so `sparkles:nix` and `apps/ci` keep their licence.
Relicensing either under LGPL-2.1 remains possible if a static build or
another need requires it.

## CPD15: Pure-D Nix formats in one place

Nix base-32 exists three times and the narinfo parser reads two fields.
`sparkles:build-primitives` gets one implementation of each, modelled on
Snix's `nix-compat` and tested against `nix`: base-32, narinfo and store
paths first; signatures, `.drv` parsing, a NAR reader and flake references
later.

## CPD16: Narinfo over libcurl first

The plan fetches narinfo through libcurl. `sparkles:http` has no client, TLS
or DNS; an HTTP/1.1 and HTTP/2 client is its own effort, and the plan moves
to it when it lands.

**Update:** the requests run sixteen at a time on a `std.parallelism` pool,
each thread with one connection per cache (`askCaches`). The plan runs on no
Event Horizon scheduler, so its blocking pool would have brought one in for
this alone. 298 outputs took 2.2 s one at a time and 0.35 s this way, from a
workstation; a CI runner, farther from the cache, saved more.

## CPD17: Bootstrap jobs per system

**Alternatives:** the arm and macOS development shells as planned build jobs
after the plan; a bootstrap job per system that starts with the run.
**Choice:** the latter (CIP15). **Why:** the former puts plan time plus build
time before every arm and macOS job. A bootstrap job that finds everything
cached costs about a minute and substitutes nothing. When the CI tool
changed, the x86-64 bootstrap and the planning job may both build it; that
duplicate is cheaper than serializing them.

## CPD18: Utilization is a defect class

A step that holds a runner while using a fifth of it costs the run as much
as a step using all of it. The sampler starts before Nix (CIP20) so that Nix
builds are covered too; it is shell because no `ci` exists yet in that step.

## CPD19: The Nix fork's home

The Determinate fork is hosted and managed like the DMD, LDC and LLVM forks,
and its outputs are pinned and cached under
[TC23 and TC24](../../toolchain/SPEC.md#_8-platforms-tests-and-caches).

## CPD20: Nix outputs are task nodes from plan to build

**Alternatives:** keep packing outputs as independent items and building
them in a shell loop; nodes at plan time only, with the jobs unchanged;
nodes at plan time and in the build jobs and the local pipeline.
**Choice:** the last. **Why:** packed as independent items, `desktop/ci`
and `desktop/ci-minimal`, which it wraps, went to different jobs, and the
job holding `ci` built `ci-minimal` a second time; a shell loop builds one
output at a time and records nothing finer than the loop's items. **How the
edges are found:** `nix-store --query --requisites` of each missing
output's derivation, which the evaluation instantiated, intersected with the
other missing outputs' derivations; only missing outputs are queried, so a
warm plan queries none. Parsing `.drv` files in process (CPD15) would
replace the query. **A group over the budget** packs as its members, each
job building what it needs again: a change to a tool most outputs build
with (`shader-compile`) joins nearly all of them, and skipped whole they
would leave CI nothing to build. A job's `after` names only its own items.

## CPD21: The evaluated shell is an artifact

**Alternatives:** fetch the forked LLVM's source as a fixed-output derivation,
which evaluation does not fetch; drop the unread flake inputs from the CI shell;
hand the evaluated environment from the bootstrap job to the others.
**Choice:** the last (CIP28), proposed. **Why:** the first changes the hash of
everything the fork builds, and rebuilds the toolchain on every system; the
second leaves the LLVM tree, which the shell does not export but its evaluation
reads. An artifact needs no credentials, so a fork's pull request gains too.

## CPD22: The documentation in three jobs

**Alternatives:** the site and the annotated listings at once in one job; a
cache of annotated listings; three jobs.
**Choice:** the last (CIP25), proposed. **Why:** each half takes about ten
minutes, and together they passed the whole pipeline's target. Side by side on
one runner they compete for its four processors and 16 GB, half of which the
site's heap takes. An annotation depends on every module its file imports, so a
cache of them needs the build graph's keys.

## CPD23: Several providers, one plan (proposed)

**Question.** A run has 31 to 39 jobs and about 350 runner-minutes. GitHub runs
20 jobs of the account at once, 5 of them on macOS, so a run with the account
to itself needs at least 17.5 minutes at full use, and a second pull request
doubles that. Should the plan place jobs on other providers' free capacity?

**Alternatives.**

- **More GitHub capacity:** a plan with a higher job limit, or self-hosted
  runners. Nothing in the pipeline changes.
- **Fixed placement:** chosen jobs always run on another provider. Its outage,
  or the end of its credits, stops every pull request.
- **Overflow by budget:** the plan knows each provider's slots and what is
  left of its allowance, and moves jobs there only when that finishes the run
  sooner.

**Choice.** Reduce the work first, then the first alternative, and the last
where work still waits for runners. The plan would gain:

- **Capacity as data.** `ci/pipeline.json` names each provider's job limit per
  runner class, its monthly allowance and a reserve the plan leaves unspent.
- **Two more inputs** (CIP4): each provider's remaining allowance and its jobs
  now queued and running, read once when planning starts and recorded in the
  plan, so that a plan stays a function of what it names. A provider that does
  not answer in a few seconds has no capacity in that plan.
- **Placement by finish time.** Jobs go longest first to the provider and slot
  where they would end soonest, by recorded duration plus setup. A job moves
  only when it ends sooner elsewhere, so an idle GitHub account gets every job.
- **What may move.** First Nix builds, whose results reach the run through the
  signed cache, then Linux test shards, which enter through the same bundle and
  shell (BGS14, CIP28). Jobs that deploy, comment or hold other secrets stay.
- **One gate.** The plan lists the moved jobs. GitHub's aggregating job (CIP14)
  waits for each one's commit status, and fails when one is missing or late. A
  job elsewhere is never optional.
- **No secrets for forks.** A fork's pull request uses GitHub alone.

**Trade-offs.** Each provider adds an account, a token with the right to start
jobs, and a second place a run can fail. Its records have to reach
`refs/perf/data` to be packed from.

**Revisit when** an account is linked. Without one there is nothing to
schedule, so none of this is built.

## CPD24: dub plans the CI tool's build, a stand-in compiler runs it

**Alternatives:** build the tool with `ci build` of a pinned revision, on the
build graph; a derivation for each package; a compiler stand-in under dub.
**Choice:** the last (CIP30). **Why:** a pinned `ci` is one more pin to move
whenever a recipe uses something new, and it would still compile the program in
one invocation, which is the longest step. A derivation for each package needs
its compiler flags at evaluation, which only dub computes. The stand-in
(`nix/packages/dub-builder/parallel-ldc2.d`) records the commands dub gives it
and runs them before the link, so the flags stay dub's own.

- **No optimization.** The compiler's time reports put three quarters of the
  program's compile in LLVM, and no template or module stands out in the rest.
  Without optimization the program takes 6.9 s of processor time where it took
  23.6 s (a quarter of it, measured alone). The tool pays for that when it runs:
  a warm plan takes 91 ms instead of 52, `ci check spec-evidence` 0.9 s instead
  of 0.4, `ci check glossary` 5.1 s instead of 1.7, `ci test :base` 13.9 s instead of 13.4, and BLAKE3 hashes 0.8 GB/s
  instead of 5. A run saves more than a minute on each system. Optimizing only
  the libraries that do that work brought the warm plan to 87 ms, so it is not
  worth their compile.
- **No layers.** The DMD frontend, the libraries and the program were a
  derivation each, and the program was compiled in three parts. Each layer waits
  for the one before, 156 s from nothing in run 53184066309, so together they
  are slower than one build that is quick enough not to need them.

**Measured** from nothing on four cores of a 16-core workstation, the whole
derivation: 32 s, where dub alone took about 340 s.

## Open questions

- **Q1.** Which TLS library the HTTP client uses. Decided in that effort.
- **Q2.** Whether durable execution
  ([research](../../../research/algebraic-effects/durable-execution/index.md))
  should let a plan's jobs resume after a failure. Out of scope here.
