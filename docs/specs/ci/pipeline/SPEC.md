---
status: draft
owner: sparkles:ci
reviewed: 2026-12-06
---

# The CI pipeline — Specification

## Abstract

The `ci` tool plans a repository's continuous integration from data: which
jobs a run needs, on which runners, and in which order. It reads a
configuration file, the history of earlier runs and the state of the binary
caches, and writes a plan that a CI provider renders into its own jobs. A Nix
output that a required cache already holds gets no job; tests are packed into
shards by their recorded durations; and every job reports how busy its runner
was, step by step, so an idle runner is found and fixed like any other
defect. The planning core names no repository, package or provider.

## Introduction

A repository's continuous integration runs on hosted runners that it does not
control and cannot make faster. GitHub Actions runs at most 20 jobs of a
free-plan repository at once, five of them on macOS
([usage limits](https://docs.github.com/en/actions/reference/limits)). Every
job pays a fixed setup before it does any work: installing Nix, substituting
a toolchain, often building the CI tool itself. In this repository, Sparkles,
the pull requests #782 to #801 started about 57 jobs each and used a median
of 810 runner-minutes, as their
[pull request records](../../build-primitives/observability/SPEC.md#_9-ci-job-metrics)
show. Every one of them had 20 jobs running at once, so work waiting for a
free runner, not the length of any one job, set their median time to green of
76 minutes. A third of their runner-minutes was setup, and on 64-bit Arm
Linux runners two thirds, spent building the same CI tool and its development
shell on every runner.

Hand-written workflows cause most of that. A job that builds Nix outputs runs
whether or not a cache already holds them. The CI tool is built once per job
instead of once per run. Nothing reports a runner that sits at 20% CPU for
half an hour, so under-used runners look the same as busy ones. And fixed
shard lists and per-test jobs drift from the work they divide.

The pipeline plans instead. One planning job reads the configuration, the
history of earlier runs (kept on the git ref `refs/perf/data`) and the
binary caches, and emits a provider-neutral **plan**: the jobs to run, their
runners and dependencies, and the reason for every job it left out. Test work
is the [task graph](../../build-primitives/task-dag/SPEC.md) that `ci`
already runs, partitioned into placements, one per system, compiler and test
mode, and each placement into shards, the slices of it that one job runs, by
recorded durations ([CIC14](../task-dag/SPEC.md#_1-3-ci-pipeline), in the
specification of the `ci` commands). Nix outputs become tasks of the same
graph that count as up to date when every cache they require holds them. A
provider adapter renders the plan as GitHub Actions matrices; GitLab and
CircleCI renderings use the same interface. Per-system bootstrap jobs make
sure the CI tool and its development shell are cached before the jobs that
need them start, so no job builds them twice. Every job samples its runner's
CPU and memory, and the run's aggregating job, the one that waits for all the
others and decides the run's result, reports each under-used step.

This specification covers the plan, its configuration, the cache checks for
Nix outputs, the bootstrap jobs, how a workflow maps onto a plan, runner
utilization and the pull request comment. It does not specify the task model,
which the [task DAG specification](../../build-primitives/task-dag/SPEC.md)
owns; the build graph and its Nix backend, which the
[build graph specification](../../build-primitives/build-graph/SPEC.md) owns;
the run and pull request records, which the
[observability specification](../../build-primitives/observability/SPEC.md)
owns; or how Nix evaluates, which [`sparkles:nix`](../../nix/SPEC.md) owns.
It does not choose runners by price and does not run jobs; the provider does.
Caching evaluation results between runs is outside this contract; its design
is decided in
[CPD13](./decisions.md#cpd13-an-evaluation-cache-keyed-on-traced-reads) and
scheduled in [PLAN.md](./PLAN.md).

Section 1 defines the terms. Sections 2 to 5 specify the configuration, the
plan, Nix targets and bootstrap. Section 6 maps a plan onto GitHub Actions,
§7 specifies runner utilization, §8 the pull request comment, and §9 the
performance target. Section 10 assigns each obligation to its library.
Delivery order lives in [PLAN.md](./PLAN.md), oracles and evidence in
[testing.md](./testing.md), and the reasons for each choice in
[decisions.md](./decisions.md).

## Contract at a glance

1. **Jobs are chosen from data.** Whether a job runs depends on the
   configuration, the caches, the history and the repository's contents,
   never on the event that started the run (CIP12).
2. **No silent skip.** Every target the plan leaves out carries a reason, and
   the aggregating job fails a run in which a planned job did not run
   (CIP13, CIP14).
3. **Built once, pushed once.** A Nix output is built by the job the plan
   assigns it to, which pushes it to every required cache; every other job
   substitutes it (CIP9).
4. **Cached means every required cache.** A target counts as cached only when
   each cache it requires holds its out path (CIP7).
5. **A generic core.** The planning core names no repository, package, path
   or runner of its own; the repository supplies all of them as data (CIP2).
6. **Utilization is measured.** Every step of every Linux and macOS job is
   sampled, and an under-used step is reported (CIP20 to CIP23).

## 1. Terms

**Plan.** A JSON document listing the jobs of one CI run: each job's id,
runner class, system, the tasks or targets it holds, its dependencies on
other jobs and its timeout, together with every task or target left out and
why. A plan is provider-neutral; a provider adapter renders it.

**Placement.** A named partition of the task graph: a system, a compiler, a
test mode, a runner class and a shard count
([CIC14](../task-dag/SPEC.md#_1-3-ci-pipeline)).

**Nix target.** A flake attribute that CI must have built for one or more
systems, declared in the configuration. A target with members is planned
member by member.

**Required cache.** A binary cache, named in the configuration, that must hold
a target's outputs. A target's required caches default to the configuration's
default list.

**Bootstrap job.** A job, one per system, that makes sure the CI tool and the
development shell of that system are in every required cache before the
system's other jobs start.

**Under-utilization finding.** A step or job whose sampled CPU use falls below
a configured threshold for at least a configured time (§7).

## 2. The configuration

**CIP1: One file.** The pipeline **must** be configured by one JSON file,
`ci/pipeline.json` in Sparkles, whose first members are
`"schema": "sparkles.ci.pipeline"` and an integer `"version"`. It holds:

- `platforms`: each system's runner classes per provider, its runner limits
  (cores, memory, the maximum parallel Nix builds) and its timeout;
- `placements`: the test placements of
  [CIC14](../task-dag/SPEC.md#_1-3-ci-pipeline);
- `caches`: each cache's id, narinfo base URL and push method;
- `defaultCaches`: the cache ids a target requires when it names none;
- `nixTargets`: the Nix targets of §4;
- `budgets`: the per-job build budget in minutes and the default weight of a
  task or target with no recorded duration;
- `utilization`: the thresholds of §7.

A reader **must** reject a file of another schema or an unknown version,
naming both. Within one version it **must** ignore unknown members.

**CIP2: A generic core.** The library code that reads the configuration and
computes a plan **must not** name a Sparkles package, path, flake attribute,
runner label or cache URL. A check **must** fail when one appears.

_Rationale:_ the planner serves other repositories as `mcl ci` did; a name
compiled into it would be a policy only this repository can change.

## 3. The plan

**CIP3: The command.** `ci pipeline plan [--provider P] [--output FILE]`
**must** write the plan. `P` is `github`, `gitlab`, `circleci` or `local`;
without `--provider` it is the provider the environment names, and `local`
outside CI. `--provider github` also writes each matrix as an output of the
step (`$GITHUB_OUTPUT`). `local` prints the plan as a table. `ci pipeline run`
**must** execute the `local` plan's tasks on the task-DAG executor; `ci
pipeline` with no subcommand **must** mean `run`.

**CIP4: Inputs.** A plan **must** be a function of the repository's tracked
tree at the measured commit, the configuration, one commit of
`refs/perf/data`, the answers of the required caches and the evaluated out
paths of the Nix targets. The plan names the `refs/perf/data` commit it read,
and every job of the run packs from it
([CIC14](../task-dag/SPEC.md#_1-3-ci-pipeline)).

**CIP5: Determinism.** For the same inputs, two plans **must** be
byte-identical. Jobs, tasks and targets are ordered by their ids.

**CIP6: What a plan holds.** A plan **must** list:

- every test shard of every placement (CIC14), the slow tests included;
- every build job of missing Nix targets (§4);
- the bootstrap job of each system that any job runs on (§5);
- every fixed job the configuration declares (lint, documentation, platform
  checks), unconditionally;
- for every task or target left out, its id and reason: `cached at <ids>`,
  `placement`, `platform` or `over budget`. An `over budget` entry also
  carries the command that builds and pushes it from a developer host
  ([TC23](../../toolchain/SPEC.md#_8-platforms-tests-and-caches)).

## 4. Nix targets

**CIP7: Cached in every required cache.** A Nix target's output **must**
count as cached only when every required cache answers its narinfo request
with success. A cache that answers 404 lacks it. A transport error or a 5xx
after the retries of [`ci stats`](../stats/SPEC.md) **must** count as
lacking it and **must** be reported as a degradation of the plan, so an
unreachable cache costs a build, never a wrong skip.

**CIP8: Members.** A target **may** declare `"members": "entries"`, which
plans each value of the attribute's `entries` attribute set as its own
output, or `"members": "recurse"`, which plans every derivation reachable
through attribute sets that set `recurseForDerivations`. Without `members`, a
target is one output. Nothing is expanded implicitly.

**CIP9: Built once, pushed once.** An output missing from a required cache
**must** be assigned to exactly one build job, on a runner of its system. That
job pushes each derivation as it completes to every required cache that
lacks it. An output that one required cache holds and another lacks is copied
between them by that job, not rebuilt. No other job pushes it.

**CIP10: Packing.** Missing outputs **must** be packed into build jobs longest
first by the median of their recorded build durations on `refs/perf/data`,
against the configuration's per-job budget. An output with no record weighs
the default weight. An output whose own cost exceeds the budget, and an output
whose closure needs one that does, is left out as `over budget` (CIP6). A
build job respects its runner's maximum parallel builds.

**CIP11: Pure evaluation.** The plan **must** evaluate targets with
import-from-derivation disabled. A target that fails to evaluate, for that or
any other reason, **must** fail the plan's job, naming the attribute and the
error, after every other target has been evaluated.

_Rationale:_ an x86-64 Linux job evaluates the targets of every system;
import-from-derivation would ask it to build a Darwin derivation it cannot
build.

## 5. Selection, skips and bootstrap

**CIP12: No event guards.** A job of a planned workflow **may** be conditional
on outputs of the plan or on the results of the jobs it needs. It **must not**
be conditional on the event that started the run. A check **must** reject a
job-level `if:` naming `github.event_name` in such a workflow.

_Rationale:_ a called workflow sees its caller's event and a merge-queue run
is the only run that tests a batch, so a guard on the event can make a run
report green having built nothing. See
[CPD6](./decisions.md#cpd6-jobs-are-chosen-from-data-and-every-skip-is-visible).

**CIP13: Every skip has a reason.** A target or task the plan leaves out
**must** be listed with its reason (CIP6). A job of the plan whose matrix is
empty **must** run one row that states there was nothing to do, rather than
being skipped.

**CIP14: The aggregating job checks the plan.** The run's aggregating job
**must** read the plan and fail the run when a job the plan lists did not
conclude `success`, whatever the provider reports for it. A provider's
`skipped` for a planned job **must** fail the run.

**CIP15: Bootstrap jobs.** Each system that runs a job **must** have a
bootstrap job that starts with the run and needs no other job. It:

1. installs Nix without activating a development shell;
2. evaluates the out paths of the CI tool and of the system's CI development
   shell;
3. requests their narinfo from every required cache;
4. when all are present, ends without substituting anything;
5. otherwise builds them and pushes them as CIP9 requires.

The other jobs of that system **must** need it, and **must** still run when it
ends with nothing to do.

**CIP16: The planning job builds only what it runs.** The planning job
**must** build or substitute only the API-only CI tool, pushing it when no
required cache holds it. When the CI tool's sources changed, it **may** build
it in parallel with its system's bootstrap job.

**CIP17: The CI tool is compiled once.** The CI tool with its toolchain on
`PATH` **must** wrap the API-only CI tool's binary, not compile it again.

**CIP18: Planning misses.** A job that finds a planned-as-cached output
missing **must** build it locally, push nothing, and report the miss as a
degradation in its run record
([OBD11](../../build-primitives/observability/SPEC.md#_11-run-records)). A
miss **must not** fail the job.

**CIP19: Runs without secrets.** When the run has no credentials for a
required cache, as for a pull request from a fork, the plan **must** say so.
Jobs then build what they need locally without reporting misses, and the
pull request comment states that nothing was pushed.

## 6. GitHub Actions

A workflow that follows this specification has, in order of start:

| Job                                     | Needs                           | Runs                                                     |
| --------------------------------------- | ------------------------------- | -------------------------------------------------------- |
| `plan`                                  | none                            | `ci pipeline plan --provider github`, the checks of §6.1 |
| `bootstrap (<system>)`                  | none                            | CIP15                                                    |
| `build (<system>, <n>)`                 | `plan`, that system's bootstrap | the outputs the plan assigned it                         |
| test, sanitizer, extracted, slow shards | `plan`, that system's bootstrap | `ci test --placement P --shard K/N --history-tip T`      |
| fixed jobs                              | as declared                     | lint, documentation, platform checks                     |
| `CI`                                    | every other job, run always     | CIP14, the utilization report of §7, the comment of §8   |

### 6.1 Checks the plan job runs

The planning job also runs the checks that only read the tree: spec evidence,
credits, workflow matrices and the toolchain pin gate when no pin needs
building ([TC23](../../toolchain/SPEC.md#_8-platforms-tests-and-caches)).

### 6.2 Reproducibility comparisons

**CIP24: Hashes from narinfo.** A comparison of an output's contents across
systems **must** compare the `NarHash` of each system's output as its required
caches report it, without substituting it.

### 6.3 Documentation

**CIP25: One documentation build.** A pull request **must** build the
documentation site once, in the job that checks it, and deploy the preview
from that build.

## 7. Runner utilization

**CIP20: Sampling.** Every Linux and macOS job **must** start a sampler in its
first step, before Nix is installed, that records once a second, with a
timestamp, the machine's CPU time by state, its memory in use and available,
and, where the kernel provides them, the CPU, memory and I/O pressure. The
sampler **must** run until the job's last step, which uploads its record
whatever the job's outcome. Its cost **must** stay below 1% of one core.

**CIP21: Per-step utilization.** The aggregating job **must** join each job's
samples with the start and end of its steps, from the provider's API
([OBJ1](../../build-primitives/observability/SPEC.md#_9-ci-job-metrics)), and
compute for each step: its wall time; its cores; its CPU utilization as a
fraction of all cores, mean and 95th percentile; its memory in use, mean and
peak, with the total; its I/O pressure; and its **idle core-minutes**,
`(1 − mean utilization) × cores × wall minutes`.

**CIP22: Findings.** A step whose wall time is at least
`utilization.minStepMinutes` (default 5) and whose mean CPU utilization is
below `utilization.minCpu` (default 50%) **must** be reported as an
under-utilization finding, and so must a job whose idle core-minutes exceed
`utilization.maxIdleShare` (default 50%) of its cores times its wall time.
Steps the repository does not control (the provider's setup, checkout, Nix
installation) are reported with their figures but raise no finding; their
substituted bytes and closure size are recorded
([OBJ2](../../build-primitives/observability/SPEC.md#_9-ci-job-metrics)).

**CIP23: Recorded history.** The per-step figures **must** be recorded in the
run's records as `ci.step.<step>.cpu`, `.mem` and `.idle` metrics, so that
utilization has a history on `refs/perf/data` like every other metric.

Windows jobs record wall times only.

## 8. The pull request comment

**CIP26: A comment from the plan.** On a pull request whose run can write to
it, the planning job **must** create or update one comment that lists every
job and every target the plan left out, with the reason. The aggregating job
**must** update it with each job's conclusion and the run's
under-utilization findings. Where the run cannot write to the pull request,
both write the same table to the step summary and record the missing comment
as a degradation.

## 9. Performance

**CIP27: Time to green.** The pipeline's target is a median
`ci.pr.time-to-green`
([OBJ5](../../build-primitives/observability/SPEC.md#_9-ci-job-metrics)) of at
most 35 minutes over the pull requests of a calendar month, against a
baseline of 76 minutes (pull requests #782 to #801). Runner-minutes may rise
when that buys time to green. A change to the workflows **must** report its
own runs' time to green and runner-minutes against the previous month's
median.

## 10. Ownership

| Obligation                                                                 | Owner                                                         |
| -------------------------------------------------------------------------- | ------------------------------------------------------------- |
| The task model, freshness, outcomes, skip reasons                          | `sparkles:build-primitives` task DAG                          |
| Partitioning a graph into placements, shards and jobs; the plan document   | `sparkles:build-primitives`, a `task` partition module        |
| Nix base-32, narinfo and store-path parsing                                | `sparkles:build-primitives`, content addressing               |
| Evaluating Nix targets and the Nix-target task driver                      | `sparkles:nix`                                                |
| Rendering a plan for a provider; provider outputs and summaries            | `sparkles:ci-provider`                                        |
| The commands, the configuration of this repository, the utilization report | `apps/ci`                                                     |
| Run records, pull request records and their metrics                        | [observability](../../build-primitives/observability/SPEC.md) |

`sparkles:build-primitives` depends on no third-party library, so the Nix
driver that links Nix lives in `sparkles:nix`, and a repository without Nix
links neither.
