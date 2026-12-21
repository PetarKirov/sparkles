---
status: draft
owner: sparkles:rhi
reviewed: 2026-12-19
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

That role fixes what a reached value must mean. A program that sees value
`n` reached frees what every submission up to `n` used, so `n` must prove
that all of them have finished, not only the one that signalled `n`. Each
timeline therefore belongs to one queue, whose submissions complete their
signals in order; work from several queues meets at an explicit join
submission. A submission's call can also fail, and the caller then needs to
know whether its work may still run: section 1 gives every result one
meaning.

A GPU can also be lost — reset after a hang, a driver update or a removed
eGPU. This page makes the loss an ordinary error value that every call able
to observe it returns, and states what a program must rebuild, and what it
may free only once the device is proven idle. Presentation, which joins
submissions to a window, is on [its own page](./presentation.md).

## 1. Queues and submissions

**RHQ1: Queues.** A device **must** expose its queues by flat index, general
queues first, then compute-only, then copy-only. Queue zero **must** be a
general queue. On a device with presentation enabled, a queue reserved for presents ([RHW6](./presentation.md#requirements)) is not exposed.

**RHQ2: Submission.** `submit(device, desc, queue)` **must** wait on the GPU
for every timeline point in `desc.waits` before any command of the
submission starts, run the commands of its command buffers as one sequence,
in the order of `desc.commandBuffers` and then of recording, and signal
`desc.completion` after all of them have completed. A barrier in a later
command buffer of the submission orders against commands of an earlier one
([RHS1](./commands.md#_2-synchronization)). A submission without a
completion point is a programmer error. A submission with no command buffers
**must** be accepted: it waits and signals, and is how a program joins
points of several queues into one.

**RHQ3: One queue per timeline.** A timeline **must** be created for one
queue, and only submissions to that queue **may** signal it. Each
submission **must** signal a value greater than every value earlier
submissions to it signalled, and greater than the timeline's initial value.
The backend **must** signal a queue's timelines in submission order, so that
a reached value `n` certifies that every submission that signalled a value
up to `n` has completed. A pending value **must not** differ from the
timeline's current value, or from any value an accepted submission still
waits for or signals, by more than the capability `maxTimelineStep`, and a timeline whose next value
would pass `2^63 − 1` **must** be replaced. A submission **may** wait only
for points that an accepted submission (RHQ14) signals, or that are already
reached.

_Rationale:_ With two queues signalling one timeline, a short job at 2 can
complete before a long reader at 1, and a program waiting for 1 then frees
the reader's memory. Vulkan orders the signal operations of one queue in
submission order and Metal 4 those of one command queue, so a timeline per
queue gets the prefix guarantee from the driver. A wait for a point nothing
has been submitted to signal can deadlock against the work that would signal
it, and Vulkan bounds the difference between pending values.

**RHQ4: Waiting and observing.** `waitTimeline(point, timeout)` **must**
return `none` once the point is reached, `timeout` if the timeout elapses
first, and `deviceLost` if the device is lost. A timeout of zero **must**
poll; the largest value **must** wait without limit. `queryTimeline`
**must** return the timeline's current value without waiting. A `none` from
the wait, or a queried value at least the point's, is an _observation_ of
the point: it certifies the completion of every submission RHQ3 covers and
of every submission those were ordered after by waits, transitively
([RHS5](./commands.md#_2-synchronization)), and is what RHD4, RHS3 and the
retire queue rely on. An observation on one
thread certifies nothing to another until the host orders the two threads,
as with any shared data.

An observation also ends the history of what it certifies. Every
submission whose `submit` call the observation happens before on the host,
on any queue, **must** be ordered after the certified work, its accesses included, as if it waited
for the observed point, and the backend **must** make that hold without the
program naming the point. The call's entry is the boundary: the
observations that happen before it are fixed when the call begins, and one
made while the call is in progress, even before it is accepted, orders
nothing for it. A timeout, or a queried value below the point, is no
observation and orders nothing. Memory whose every use an observation certified
**may** be reused by any later submission, even after the timeline that
ordered its uses is destroyed: a new lifetime of those bytes starts, and no
conflict with an access before the observation remains.

The backend **must** meet this with waits. Each queue has an internal
timeline that every accepted submission to it signals, after all of its
commands, with every stage and access in the signal's scope. The backend
records, for each submission, the internal value it signals and the
internal values it covers on other queues, transitively: each wait covers
the waited submission's internal value and every value that submission's
record covers, read when the record is written (a record already dropped
covers nothing more, its values being raised). The record **must** be
published before the native call, so that every point an observation can
find reached has a record, and withdrawn before the outcome is published
if the submission is rejected (RHQ14); an uncertain submission keeps its
record, since its work may run. An observation raises each queue's
watermark to the greatest internal value covered on that queue by the
records of the submissions RHQ3 covers at the observed value — the value
a query returned, or the point a successful wait waited for — a record
covering its own internal value on its own queue; the raise **must** happen before the
observation returns, and a watermark never decreases, each raise being an
atomic maximum. Each `submit` reads the watermarks at its
entry, and the read **must** see every raise that happens before the call
begins; it waits for every queue's internal timeline at its watermark, with
every stage and access in the wait's scope; it **may** omit a wait its own
queue has already made at that value or a greater one. A submission's record **may** be dropped once its point is observed and the watermarks it raises are raised.

_Rationale:_ Without the boundary, recycled memory would carry wait edges
to every timeline that ever touched it, and a program could neither destroy
a timeline nor reuse an arena without keeping them. A barrier orders only
work of its own queue, and a semaphore's signal makes the signalled work's
writes available only to a submission that waits for it, so a backend
relying on either passes on a coherent GPU such as RADV and breaks on one
with non-coherent caches or compression metadata (RHM9). The waits are
normally satisfied when they are made, so they cost one wait entry per queue
and do not stall the GPU; slice R2 measures that cost. They survive the
destruction of the program's timeline because they name the library's own. Their native justification is Vulkan's text alone: RADV and lavapipe are coherent, and the synchronization validation layer forgets accesses at a host observation, so no native run on the project's hardware can show a missing wait; an intercepting layer checks that the waits are made (oracle 23, L3).

**RHQ14: Submission outcomes.** `submit` **must** return one of three
outcomes:

| Result                                                                                              | Outcome     | The command buffers                                                                | The completion point                                                                                             |
| --------------------------------------------------------------------------------------------------- | ----------- | ---------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| `none`                                                                                              | _accepted_  | pending; they and everything they use stay in use until the point is reached       | committed: waitable by any thread the submitting one hands it to                                                 |
| `outOfMemory`, `invalidArgument` or a poisoned buffer's error ([RHC11](./commands.md#_1-recording)) | _rejected_  | unchanged and executable (poisoned ones stay poisoned); none of their commands ran | not committed; the value is not consumed and **may** be submitted again while no greater value has been accepted |
| `deviceLost`                                                                                        | _uncertain_ | treated as pending until the drain (RHQ6)                                          | treated as committed and never reached                                                                           |

Before the native submission, the backend **must** reserve everything the
submission needs that can fail, so that a failure after the native call
accepted the work is reported as `deviceLost`, never as a rejection. An
error the driver reports later for accepted work (Metal's commit feedback)
**must** mark the device lost. A native result that is neither success, a
memory failure nor device loss — `VK_ERROR_UNKNOWN`,
`VK_ERROR_VALIDATION_FAILED`, or any result the backend does not map —
**must** be reported as `deviceLost`, uncertain, and mark the device lost.

_Rationale:_ A caller freeing what a rejected submission named is safe only
if none of it can run, and a caller joining an accepted point is safe only
if something will signal it. Vulkan's `vkQueueSubmit2` leaves the state of
everything it names unaffected when it fails for memory, so a rejection is
native there; a failure in the backend's own scratch growth after the
native call is the case this rules out.

## 2. Device loss

**RHQ5: Loss is a value.** `submit`, `waitTimeline`, `queryTimeline`,
`waitIdle`, and the presenter's acquire and present **must** return
`deviceLost` once the device is lost, except a `submit` admitted before the
loss was observed, whose outcome RHQ16 decides, and a presenter call RHW6 refuses off its owner thread, and **must** be `nothrow @nogc`.
Admission **must** close at the first observation: a call that starts after
any call has observed the loss **must** return `deviceLost`. A wait in
progress when the loss is observed on another thread **must** return
`deviceLost` without waiting for its point or its timeout.

**RHQ6: Loss is sticky, and the drain is proven.** After any call has
observed the loss, every later call on that device **must** return
`deviceLost` without calling the driver, except `waitIdle`, the destroy
calls, the generation and capability queries, `quarantineDevice`, `releaseAfterDrain` and `releaseParkedPresenters` ([RHW7](./presentation.md#requirements)). `waitIdle` **must** return `deviceLost`
only once the driver reports that the device runs no more work for the
program: that return _establishes the drain_, as each backend defines it
([RHB17](./backends.md#_4-choosing-a-backend-and-checking-parity)). If the driver's wait fails
for another reason, `waitIdle` **must** return that error instead; the
drain is then not established, the program **may** call `waitIdle` again,
and nothing the device may still read or write **may** be freed. No timeout
and no other return establishes the drain. Once the device is quarantined
(RHQ15), `waitIdle` **must** return `deviceLost` without calling the driver
and establish nothing.

_Rationale:_ This is the only point at which the program may assume the GPU
no longer touches its memory. The drain has been observed only under
injected loss; whether a driver's report holds after a real hang is
unverified, and the stronger guarantee that imported host memory is safe is
[open question Q6](./decisions.md#q6-importing-caller-memory), which this
requirement does not settle.

**RHQ15: Quarantine.** A device whose drain cannot be established **must**
stay quarantined: its native objects and the memory behind them **must
not** be released for the rest of the process, except by a presenter's
native release begun before the loss was observed (RHW7), while the destroy calls and
`destroyDevice` release only host-side state. A program **may** call
`quarantineDevice` on a lost device whose drain is not established, giving
up on the drain; the call only marks the device and runs nothing. A device
is also marked lost and quarantined at once when a presenter's cleanup
cannot be discharged at the presenter's destruction (RHW9), and admission
closes as for any loss (RHQ5). From the mark on, whichever call made it,
`waitIdle` **must** never establish the drain, no native object of the
device is released but by a presenter's native release begun before the
loss was observed (RHW7), and the retire queue abandons the releases it holds
instead of completing them (RHQ10, RHQ12), so that the device's children
can be destroyed before it (RHG4). An abandonment that frees memory the
library does not own, such as memory the program imported, does so on the
program's responsibility ([Q6](./decisions.md#q6-importing-caller-memory)).
Calling `quarantineDevice` on a live device, or on one whose drain is
established, is a programmer error and changes nothing. The capability
record **must** say whether the device is lost, whether its drain is
established and whether it is quarantined; a device is never both drained
and quarantined.

_Rationale:_ Retaining memory is safe and observable; reclaiming it on a
guess is neither. A program that cannot afford the retained memory restarts
the process. Running a release as if its work had completed would hand
storage back to a producer while a half-reset GPU may still write it, so a
quarantined device's releases are abandoned, never completed. A live device
kept open after a window's cleanup failed would need its own rule for the
private work it can no longer observe; closing it costs every window on the
device: under quarantine none is reattached (RHW7), so each is kept alive and replaced by a new window on a new device, a cost a program meets only when cleanup fails again at destruction.

**RHQ7: Generations.** `deviceGeneration` **must** return a number that no
other device created in the process shares, so that a cache keyed by it can
tell in O(1) that its handles belong to a lost device.

**RHQ8: Rebuilding.** After a loss, every call on the device **may** still be
made and returns as RHQ5, RHQ6 and RHQ12 say; the calls that do work are the
destroy calls, `waitIdle`, `quarantineDevice` (RHQ15), the device's
generation and capability record, the retire queue's
`releaseAfterDrain` (RHQ12), and `releaseParkedPresenters` (RHW7).
Every destroy call of an object RHG4 names on a lost device, made in the order RHG4 requires, **must** succeed and **must not** wait
for the GPU; a presenter's destruction also returns whether it released,
parked or retained its native state (RHW7). Until the drain is established (RHQ6), a destroy **must**
release only the object's host-side state and defer the native release, and
the memory behind it, to the drain, except a presenter's native release
begun before the loss was observed, which completes (RHW7); once it is
established, a destroy releases both at once. The program **must** still destroy children
before parents — views before their textures, textures before their
texture heap, everything before the device (RHG4) — so a parent is never
destroyed while a child it backs is alive, whichever side of the drain each
destroy falls on; deferred native releases **must** run in the order of
their destroys. Destroying the device before its drain is established
**must** quarantine it (RHQ15). The loss lifts the restrictions on GPU use
only; the host-side state a destroy releases is governed by RHQ16. To continue,
the program **must** create a new device and remake its heaps, textures,
descriptor heaps, PSOs, depth-stencil states and command pools. Presenters
**must** survive, and be reattached to the new device once the old one's
drain is established ([RHW7](./presentation.md#requirements)).

**RHQ16: Host state outlives its calls.** On a live device, destroying
an object while another thread calls it is a programmer error (RHG3, RHG7).
On a lost device, a destroy **must not** release an object's host-side state while a call on
that object is in progress or a native callback may still reach it. A call
in progress is one admitted before the destroy: on a lost device it returns
promptly (RHQ5), and the destroy **must** wait for it to leave the object,
not for the GPU. On a live or a lost device, a native callback, such as
Metal's commit feedback,
**must** hold its own reference to the state it reports to, released only
after the callback has run or the native object has been released; under
quarantine (RHQ15) that state lives for the rest of the process. A `submit`
in progress when the loss is observed **must** publish one outcome (RHQ14)
before a destroy of its queue or of a timeline it signals proceeds, and
each admitted wait **must** return exactly once. A call that fails for one
of the reasons RHQ14 lists as rejected — an invalid argument, a poisoned
buffer, or a failure while making its reservations — returns that error and
is rejected, since no point was consumed. A call past every reservation
**must** either enter the native submission and take the outcome RHQ14
gives the driver's result — a native memory failure stays a rejection even
when another thread has observed the loss meanwhile, since the driver left
everything it names unaffected — or return `deviceLost` without entering
it, which is uncertain. Once published, an outcome does not change.

_Rationale:_ A thread woken from an infinite wait by the loss still runs
through the timeline's wrapper on its way out, and a feedback handler can
arrive after quarantine. Deferring the native handle keeps the GPU's view
alive, not the host's; exclusive destruction of the device orders nothing
between a child's destroy and a call on that child.

**RHQ9: Injected loss.** Test builds **must** be able to mark a device lost
on demand, with the same observable effects as a real loss, and to make
`waitIdle` fail a chosen number of times. They **must** also be able to
pause a waiter after the driver returns and a native callback before it
publishes its status, so that a destroy, a failed drain and quarantine can
be raced against each (RHQ16).

_Rationale:_ No software driver loses a device, and a real GPU hang on a
workstation resets the display too. Without injection the loss path is
untested code.

## 3. Retiring and joining

**RHQ10: Retire queue.** The library **must** provide a retire queue that
holds releases keyed by timeline point. Each release has two actions, and
exactly one of them runs, once: its _completion_, after an observation of
its point (RHQ4) or after the drain (RHQ12), and its _abandonment_, when the
device is quarantined instead (RHQ15). An abandonment **may** destroy
host-side state, in the order the releases were retired, and **must not**
make memory or a slot the GPU can reach available for reuse; the library's
own releases (RHM10) abandon by destroying host-side state and dropping
their deferred frees. A program supplies a completion and **may** supply an abandonment; without one, its abandonment is empty, counts as run, and does nothing. A retired point **must** be one every
use of what the release frees happens before (RHG7); a program whose uses
span queues retires at a join submission's point (RHQ2). Retiring **must**
either queue every release of one call or none, and a call the queue cannot
hold **must** fail and leave the releases the caller's. A collection
**must** query each timeline at most once, take the releases it finds due
out of the queue before running any, run them in the order they were
retired, outside any lock of the queue, and keep every other release queued
when a query fails. Releases on one timeline, retired at points that do not
decrease, therefore run in the order their points are reached. Across
timelines the queue promises no order of reaching. A release **must not**
call its own retire queue; the debug mode **must** report one that does.

_Rationale:_ Two semaphores that both pass their points between two
collections cannot reveal which passed first, so only the order of
retirement and the order of points on one timeline are observable. A
texture and the slot naming it retired by two calls can see the second
refused after the first was accepted, leaving one of them unowned.

**RHQ11: Join.** [Joining](../../glossary.md#join) a point **must** wait for it
and then run every release whose point is reached. A cancelled job is joined,
never forgotten: memory a submission reads **must** be released only after its
point is reached. Cancellation **must** stop new submissions of the job
before the join, and join every point an accepted submission of the job
signals (RHQ14), including a submission that was in progress when
admission closed and is accepted afterwards. No release **may** run because
of the cancellation alone. A presenter's own consuming submissions
([RHW9](./presentation.md#requirements)) belong to no job, and cancelling a
job does not stop them.

**RHQ12: Join on a lost device.** A join or collection that observes the
loss **must** return `deviceLost` and hold every release it had not found due
before; every later one on that device **must** return `deviceLost` and run
none. The program drains the device with `waitIdle` and then calls
`releaseAfterDrain`, which **must** run each held release's completion once
if the drain is established, run each one's abandonment once if the device
is quarantined (RHQ15), and otherwise run nothing and keep them for a later
call; a later call after either finds nothing to run. The join does not drain the
device itself. The guarantee is exactly RHQ6's: no stronger than the
driver's drain.

_Rationale:_ A lost device may still be running work when the loss is
reported, so memory returned to the system before the drain may be read or
written by it. RHQ8 keeps the library's own memory until the drain; the
retire queue does the same for the program's.

**RHQ13: Cancel granularity.** The finest cancellation the API offers is a
submission. A program that needs a cancellation latency `L` **must** split
its work into submissions shorter than `L`. The latency of a join after a
cancel is best effort: it includes every accepted submission ahead of the
cancelled work on its queue and the time its releases take, and the library
promises no bound.

_Rationale:_ With the work split into submissions of about 1.2 ms, two in
flight, the join after a cancel took a median of 2.08 ms and at most 2.15 ms
over 30 trials on RADV, for 5 % more total time. On lavapipe, with
submissions of about 1.6 ms, it took a median of 2.27 ms and at most
3.16 ms, for 56 % more. Two submissions already queued ahead of the
cancelled one would double the first figure. Cancelling inside a shader
needs memory the GPU reads uncached, which no memory type provides
([decisions Q5](./decisions.md#q5-cooperative-cancellation)).
