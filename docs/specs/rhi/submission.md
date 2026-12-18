---
status: draft
owner: sparkles:rhi
reviewed: 2026-12-14
---

# `sparkles:rhi` — Submission, timelines and device loss

## Introduction

A submission hands command buffers to a queue. It may wait for timeline
points first, and it always signals one when its work is done: its
[completion point](../../glossary.md#completion-point). A [timeline
point](../../glossary.md#timeline-point) is a semaphore and a value: a counter
on the GPU that only grows, and a target the CPU or another submission can
wait for. Timelines are the only way work is ordered across submissions and
observed by the CPU, which makes them also the basis of everything that must
wait for the GPU to stop using memory: freeing it, reusing it, cancelling
work.

A GPU can also be lost — reset after a hang, a driver update or a removed
eGPU. This page makes the loss an ordinary error value that every call able
to observe it returns, and states what a program must rebuild. Presentation,
which joins submissions to a window, is on [its own page](./presentation.md).

## 1. Queues and submissions

**RHQ1: Queues.** A device **must** expose its queues by flat index, general
queues first, then compute-only, then copy-only. Queue zero **must** be a
general queue.

**RHQ2: Submission.** `submit(device, desc, queue)` **must** wait on the GPU
for every timeline point in `desc.waits` before any command of the
submission starts, run the command buffers in order, and signal
`desc.completion` after all of them have completed. A submission without a
completion point is a programmer error.

**RHQ3: Monotonic points.** Each submission **must** signal a value greater
than every value already signalled or pending on its semaphore.

**RHQ4: Waiting.** `waitTimeline(point, timeout)` **must** return `none`
once the point is reached, `timeout` if the timeout elapses first, and
`deviceLost` if the device is lost. `queryTimeline` **must** return the
semaphore's current value without waiting.

## 2. Device loss

**RHQ5: Loss is a value.** `submit`, `waitTimeline`, `queryTimeline`,
`waitIdle`, and the presenter's acquire and present **must** return
`deviceLost` once the device is lost, and **must** be `nothrow @nogc`.

**RHQ6: Loss is sticky.** After any call has observed the loss, every later
call on that device **must** return `deviceLost` without calling the driver,
except `waitIdle` and the destroy calls. `waitIdle` **must** return only
once the driver reports that the device runs no more work for the program,
and then return `deviceLost`. If the driver's wait fails for another reason,
`waitIdle` **must** return that error instead: the drain is then not
established, and nothing the device may still read may be freed.

_Rationale:_ This is the only point at which the program may assume the GPU
no longer touches its memory. The drain has been observed only under
injected loss; whether a driver's report holds after a real hang is
unverified, and the stronger guarantee that imported host memory is safe is
[open question Q6](./decisions.md#q6-importing-caller-memory), which this
requirement does not settle.

**RHQ7: Generations.** `deviceGeneration` **must** return a number that no
other device created in the process shares, so that a cache keyed by it can
tell in O(1) that its handles belong to a lost device.

**RHQ8: Rebuilding.** After a loss, the program **may** only destroy the
device's objects and call `waitIdle`. Every destroy call on a lost device
**must** succeed and **must not** wait for the GPU. Before `waitIdle` has
returned, a destroy **must** release only the object's host-side state and defer
the native release, and the memory behind it, to the drain; after, it releases
both at once. The device itself **must** be destroyed only after `waitIdle` has
returned. To continue, it **must** create a new device and remake its heaps,
textures, descriptor heaps, PSOs and command pools. Presenters **must** survive
and be reattached ([presentation](./presentation.md)).

**RHQ9: Injected loss.** Test builds **must** be able to mark a device lost
on demand, with the same observable effects as a real loss.

_Rationale:_ No software driver loses a device, and a real GPU hang on a
workstation resets the display too. Without injection the loss path is
untested code.

## 3. Retiring and joining

**RHQ10: Retire queue.** The library **must** provide a retire queue that
holds releases keyed by timeline point and runs each release, once, after
its point is reached. A collection **must** run the releases it finds due in
the order they were retired. Releases on one timeline, retired at points
that do not decrease, therefore run in the order their points are reached.
Across timelines the queue promises no order of reaching.

_Rationale:_ Two semaphores that both pass their points between two
collections cannot reveal which passed first, so only the order of
retirement and the order of points on one timeline are observable.

**RHQ11: Join.** [Joining](../../glossary.md#join) a point **must** wait for it
and then run every release whose point is reached. A cancelled job is joined,
never forgotten: memory a submission reads **must** be released only after its
point is reached.

**RHQ12: Join on a lost device.** A join or collection that observes the
loss **must** return `deviceLost` and hold every release it had not found due
before; every later one on that device **must** return `deviceLost` and run
none. The program drains the device with `waitIdle` and then calls
`releaseAfterDrain`, which **must** run every held release once. The join
does not drain the device itself. The guarantee is exactly RHQ6's: no
stronger than the driver's drain.

_Rationale:_ A lost device may still be running work when the loss is
reported, so memory returned to the system before the drain may be read or
written by it. RHQ8 keeps the library's own memory until the drain; the
retire queue does the same for the program's.

**RHQ13: Cancel granularity.** The finest cancellation the API offers is a
submission. A program that needs a cancellation latency `L` **must** split
its work into submissions shorter than `L`.

_Rationale:_ With the work split into submissions of about 1.2 ms, two in
flight, the join after a cancel took a median of 2.08 ms and at most 2.15 ms
over 30 trials on RADV, for 5 % more total time. On lavapipe, with
submissions of about 1.6 ms, it took a median of 2.27 ms and at most
3.16 ms, for 56 % more. Cancelling inside a shader needs
memory the GPU reads uncached, which no memory type provides ([decisions
Q5](./decisions.md#q5-cooperative-cancellation)).
