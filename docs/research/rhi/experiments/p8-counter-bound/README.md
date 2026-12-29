# P8: the counter bound's fences, as a litmus test

Prototype P8 of the [RHI prototypes](../README.md). The RHI spec's
[RHB18](../../../../specs/rhi/backends.md) bounds a timeline's counter: the
backend records the greatest value it has handed to the driver, sequentially
consistent, before the native submit; a reader reads the counter, then loads
the bound, sequentially consistent; a counter above the bound marks the
device lost. Round 15 of the independent review found that on Arm a
sequentially consistent load does not order a plain load before it, so the
bound can be loaded before the counter is read, and a healthy device marked
lost. RHI-D87 adds two fences: an acquire fence between the reader's counter
read and its bound load, and a sequentially consistent fence between the
writer's record of the bound and the submit. The review's own test was C
(`bound_litmus.c`, in the review's notes). P8 rewrites it as a litmus test in
the shape of `base.sync`'s
([oracle 9](../../../../specs/base/sync/testing.md#oracle-9-litmus-tests)).

**The question:** with RHI-D87's fences, does a reader ever see a counter
above the bound on the Arm machines we have, and does the test see the
failure when the orderings are taken away?

## The answer in brief

- **With both fences, no false loss on any machine:** 1.2–5.0 billion
  checked reads in 20 s of rounds on each of x86-64, aarch64-darwin and
  aarch64-linux.
- **The test sees the failure on Arm.** The weakened bound (every ordering
  relaxed, no fences) shows a false loss in its first round on both Arm
  systems, and none in 1,000 rounds on x86-64, the control.
- **The reader's fence is the one that matters.** Without it, but with the
  writer's, a healthy device is marked lost 180 times in 0.94 billion reads
  on an M4 Max under macOS and 707 times in 1.1 billion under Linux on the
  same machine. Without either fence (RHB18 as worded before RHI-D87):
  2,339 and 2,423. On x86-64 none of the variants loses a device.
- **The writer-side gap was not observed.** Without the writer's fence, but
  with the reader's, no run lost a device, as in the C test. The fence stays:
  the memory model allows the reordering, and a real driver's submit is not
  the relaxed store modelled here.
- **`base.sync`'s platform needs a fence member.** RHB18's bound is two
  standalone fences, and the platform policy (DS12) orders only through its
  atomics. P8 adds `fence!(o)` in a thin wrapper (`WithFence`); the RHI's
  backends, written over `base.sync`'s platform, need the platform itself to
  gain one, with the model platform (`sparkles.base.sync.model`) treating it
  as a scheduling point and the weakened one dropping it.

## What was built

| File                                                                   | What                                                                                                                                                                                                                                                                                                       |
| ---------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [`src/counter_bound/platform.d`](./src/counter_bound/platform.d)       | `WithFence!(P, fenceImpl)`: a `base.sync` platform `P` (its `load` and `store`) plus `fence!(o)`. Five policies: `NativeFenced` (`NativePlatform`, `core.atomic`'s fences), `WeakFenced` (`WeakPlatform`, no fences), and the ablations `NoReaderFence`, `NoWriterFence`, `NoFences` over `NativePlatform` |
| [`src/counter_bound/bound.d`](./src/counter_bound/bound.d)             | `CounterBound!P`, the bound written once over the policy: `record` (store, `fence!seqCst`) and `exceeded` (`fence!acquire`, load, compare); `Counter!P`, the driver's counter modelled as relaxed stores and loads                                                                                         |
| [`src/counter_bound/litmus_test.d`](./src/counter_bound/litmus_test.d) | the litmus test: each round streams through 20,000 independent timelines, one signal apiece                                                                                                                                                                                                                |
| [`tools/check-counter-bound.d`](./tools/check-counter-bound.d)         | the oracle, after `libs/base/tools/check-sync-litmus.d`: builds `base.sync` at `-O3`, then P8's modules at `-O3` with `-unittest`, and runs them with a time limit; `--asm` prints each policy's instructions                                                                                              |
| [`linux-builder.nix`](./linux-builder.nix)                             | the same oracle as a Nix build for `aarch64-linux`, which nix-darwin's linux-builder runs on a Mac                                                                                                                                                                                                         |
| [`results/`](./results/)                                               | the three machines' runs, with the instructions each policy compiled to                                                                                                                                                                                                                                    |

The ablations do not drop fences by side: `fenceExcept!(Order.acquire)`
drops the reader's fence and `fenceExcept!(Order.seqCst)` the writer's,
because the bound uses each order on one side only.

**The round.** The writer stands for a submit followed by the GPU's signal:
for each timeline it records the bound 1, then signals the counter 1. The
reader, started first, polls its current timeline: it reads the counter,
checks it against the bound, and moves to the next timeline once the counter
is 1. Every read is checked, and nothing branches between the counter's read
and the bound's load (`k += c != 0`): a branch on the counter would hold the
bound's load until the read resolved and hide the reordering under test.
This is `base.sync`'s shape (many instances, one message each, the reader
ahead). It finds more than the C test's single timeline counting to 20
million: on Linux, without either fence, the C test found 8 false losses in
0.29 billion reads, and without the reader's 41 in 16.6 billion; this test
finds 2,423 and 707 in about 1.1 billion each.

**The budgets.** As in `base.sync`: the native policy must show no false
loss, here in 20 s of rounds; the weakened one runs until its first false
loss, within 90 s on arm64, where it must show one, and within 1,000 rounds on
x86-64, where it is expected to pass. The ablations run 15 s each and assert
nothing: they are what is measured.

## How to run

From the repository's root, in the dev shell:

```bash
dub run --single --temp-build docs/research/rhi/experiments/p8-counter-bound/tools/check-counter-bound.d
dub run --single --temp-build docs/research/rhi/experiments/p8-counter-bound/tools/check-counter-bound.d -- --asm
```

A run takes about 75 s and exits nonzero on a native false loss or on an
arm64 weakened run without one. On a Mac with nix-darwin's linux-builder, the
`aarch64-linux` run (the files must be tracked, since the flake is read
through Git):

```bash
nix build --impure --expr \
  "import ./docs/research/rhi/experiments/p8-counter-bound/linux-builder.nix \
     { repo = $PWD; nonce = \"$(date +%s)\"; }" && cat result
```

## Results

Runs of December 29, 2026; the files in [`results/`](./results/) have each
policy's instructions as well.

| Machine                                                                                  | Compiler             | Native (both fences) | Weakened                    | No reader fence   | No writer fence | No fences           |
| ---------------------------------------------------------------------------------------- | -------------------- | -------------------- | --------------------------- | ----------------- | --------------- | ------------------- |
| [x86-64](./results/x86-64.txt): Ryzen 9 7940HX, Linux 6.18                               | LDC 1.43 (dev shell) | 0 in 5.02 G reads    | 0 in 1,000 rounds           | 0 in 3.69 G       | 0 in 2.66 G     | 0 in 2.65 G         |
| [aarch64-darwin](./results/aarch64-darwin.txt): Apple M4 Max, macOS 27.2                 | LDC 1.43 (dev shell) | 0 in 1.22 G reads    | 509 in round 1 (20 k reads) | **180** in 0.94 G | 0 in 1.05 G     | **2,339** in 1.02 G |
| [aarch64-linux](./results/aarch64-linux.txt): the same M4 Max, linux-builder VM, 8 vCPUs | LDC 1.42 (nixpkgs)   | 0 in 1.34 G reads    | 795 in round 1 (20 k reads) | **707** in 1.10 G | 0 in 1.03 G     | **2,423** in 1.09 G |

A first pair of Arm runs, with the same sources, gave 38 and 1,246 (darwin)
and 205 and 1,166 (Linux) for no reader fence and no fences: the rates vary
by a few times from run to run, the zeros do not.

**The instructions.** On both Arm systems the reader compiles to `ldr`
(the counter); `dmb ishld` (the acquire fence); `ldar` (the bound). Without
the fence it is `ldr; ldar`, the pair the review flagged. The writer is `stlr`
(the bound); `dmb ish`; `str` (the counter). The weakened policy is plain
`ldr` and `str` throughout. On x86-64 every load is a plain `mov`, the
bound's store an `xchg` and the writer's fence a `lock`-prefixed
instruction.

## Limits

- **A CPU model of the driver, not a driver.** The counter is a relaxed
  word written by a CPU thread. A real counter is written by the GPU and read
  through `vkGetSemaphoreCounterValue`, whose implementation may order more
  (a syscall, a lock) or differently (a read of device memory). The test
  shows the bound's own orderings are enough against the weakest driver read
  the memory model allows, and that they are needed against that read.
- **The writer-side gap is untested in practice.** A submit is a driver
  call, not a relaxed store; no run here reordered the writer's record after
  its signal without the fence. The fence is kept because the model allows
  it and costs one barrier per submit.
- **One submitter per timeline.** `record` stores rather than raises a
  maximum; RHB18's "greatest value" with concurrent submitters is not
  exercised.
- **Deviations from `base.sync`'s style.** The litmus test lives in the
  experiment, not in `libs/base`, so `dub test` does not run it; only the
  oracle does. Its native policy and ablations run for a fixed time rather
  than a fixed number of rounds, so their counts compare as rates. And the
  fence is a wrapper's member, not the platform's.
- **One Arm core.** Both Arm systems are the same Apple
  M4 Max; no Neoverse or Qualcomm core was tried.
