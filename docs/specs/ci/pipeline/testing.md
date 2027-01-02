---
status: draft
owner: sparkles:ci
reviewed: 2026-12-06
---

# The CI pipeline — Testing

Each section names the obligations it covers, the scenarios that would
falsify them, and the oracle that decides the expected result
independently of the implementation.

## 1. Nix formats (CPD15)

- **Oracle:** `nix` itself. Narinfo files fetched from cache.nixos.org and
  R2 for a fixed set of store paths, checked in as fixtures with the values
  `nix path-info --json` reports for the same paths; Snix's `nix-compat`
  fixtures for base-32 and store paths.
- **Scenarios:** base-32 round trips and decodes every fixture hash; a hash
  of the wrong length or with a character outside the alphabet is rejected;
  every narinfo field matches `nix path-info`; unknown narinfo keys are kept
  and ignored; a missing `StorePath` or `NarHash` is an error, not a default.

## 2. Cache checks (CIP7, CIP18, CIP19)

- **Oracle:** a fake cache, an HTTP server serving a chosen set of narinfo
  files, with injectable 404, 500 and dropped connections.
- **Scenarios:** a target present in both of two required caches is cached; in
  one of them, it is planned for a build that copies it; a 500 after retries
  plans a build and records a degradation; with no credentials the plan says
  so and no job reports a miss.

## 3. Targets and packing (CIP8, CIP10, CIP11, CIP29)

- **Oracle:** a small test flake with a `linkFarm` aggregate, a nixpkgs-style
  `recurseForDerivations` set, an attribute that throws and one that uses
  import-from-derivation; hand-derived expected member lists and packings.
- **Scenarios:** `entries` and `recurse` each list exactly the expected
  members, and a target without `members` lists one; the throwing and the
  import-from-derivation attributes fail the plan, naming each, after every
  other target was evaluated; packing places outputs longest first within
  budget; a builder's target length makes more, shorter jobs and leaves no
  output out; an over-budget output and one whose closure needs it are left out
  with the command that builds them; outputs of a `buildTogether` list pack
  into one job, whose facts carry the builder's memory and each output's
  claim, and a claim of zero or a list of one is refused.

## 4. The plan (CIP3 to CIP6, CIP13)

- **Oracle:** golden plans for fixed inputs: a configuration, a
  `refs/perf/data` fixture commit, a fake cache and a fixture evaluation.
- **Scenarios:** two runs give byte-identical plans; every left-out target
  has a reason; an empty matrix renders a no-op row; the `github` rendering
  encodes the same jobs as the plan; `ci check` rejects a configuration of
  an unknown version, naming it.

## 5. The workflow (CIP12, CIP14 to CIP17, CIP24, CIP25, CIP28, CIP30)

- **Oracle:** the provider's own record of the run, read through the jobs
  API, compared with the plan the run produced.
- **Scenarios:**
  - a commit that touches only Markdown schedules no build job, and the
    bootstrap jobs substitute nothing;
  - a commit that changes `apps/ci` builds `ci-minimal` at most twice in the
    run, and no test job builds it; rebuilt with another number of cores, it is
    the same file;
  - a deliberately failing planned job, and a planned job forced to
    `skipped`, each fail the `CI` job;
  - `ci check` rejects a workflow with `if: github.event_name …` on a job;
  - the shader and WebAssembly comparisons pass on matching `NarHash`es and
    fail when one fixture hash differs;
  - a test job's log shows the development shell fetched and no flake input
    unpacked; with the artifact withheld, the job evaluates the flake and passes;
  - the joined documentation site holds the annotated listings, and a manifest
    that differs fails the job that joins it.

## 6. Utilization (CIP20 to CIP23)

- **Oracle:** synthetic sample files with known CPU and memory curves and
  step boundaries, whose per-step figures are computed by hand.
- **Scenarios:** a 30-minute step at 20% CPU on 4 cores is a finding with 96
  idle core-minutes; a 4-minute idle step is not; a job that failed still
  uploads its samples; steps of the provider's setup raise no finding; the
  sampler's own CPU stays below 1% of a core over a 30-minute run.

## 7. Performance (CIP27)

- **Oracle:** the pull request records on `refs/perf/data`, read through the
  derivations of OBJ5.
- **Evidence:** the pull request's own runs against the median of #782 to
  #801 (time to green 76 min, runner-minutes 810), with the job count and
  the findings. One run is a sample, not a distribution: the monthly median
  decides CIP27.
