---
status: draft
owner: sparkles:rhi
reviewed: 2027-01-02
---

# `sparkles:rhi` — Submission, timelines and device loss

## Introduction

A submission hands command buffers to a queue. It may wait for timeline
points first, and it always signals one when its work is done: its
[completion point](../../glossary.md#completion-point). A [timeline
point](../../glossary.md#timeline-point) is a semaphore and a value: a counter
on the GPU that only grows, and a target the CPU or another submission can
wait for. Timelines are the only way work is ordered across queues and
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
general queue. A device **may** have no other queue, and on Metal it **must**
report that one alone ([RHB20](./backends.md#_3-metal-4)). A device with fewer
queues than its creation asked for **must** open with those it has, which the
capability record lists. On a device with
presentation enabled, a queue reserved for presents
([RHW6](./presentation.md#requirements)) is not exposed.

**RHQ2: Submission.** `submit(device, desc, queue)` **must** wait on the GPU
for every timeline point in `desc.waits` before any command of the
submission starts, run the commands of its command buffers as one sequence,
in the order of `desc.commandBuffers` and then of recording, and signal
`desc.completion` after all of them have completed. A barrier in a later
command buffer of the submission orders against commands of an earlier one,
and against commands of earlier submissions to the same queue
([RHS1, RHS5](./commands.md#_2-synchronization)). A submission without a
completion point is a programmer error. A submission with no command buffers
is legal and has RHQ14's outcomes like any other: it waits and signals, and is
how a program joins
points of several queues into one.

**RHQ3: One queue per timeline.** A timeline **must** be created for one
queue, and only submissions to that queue **may** signal it. Each
submission **must** signal a value greater than every value earlier
submissions to it signalled, and greater than the timeline's initial value.
The backend **must** signal a queue's timelines in submission order, so that
a reached value `n` certifies that every submission that signalled a value
up to `n` has completed. A pending value, and one a submission waits for,
reached or not, **must not** differ from the timeline's current value, or from
any value the submission itself or an accepted one that has not completed
waits for or signals, by more than the capability `maxTimelineStep`: where two
points of one
submission do, each of them breaks this rule. A timeline's initial value and
every value a submission signals **must** be at most `2^63 − 1`: the creation
of a timeline above it returns null with `invalidArgument`, a signal above it
is refused like any other value this requirement does not allow (RHG1), and a
timeline that has reached it signals nothing more and is replaced
([RHI-D264](./decisions.md#rhi-d264-the-largest-value-of-a-timeline)). A
submission **may** wait for any value up to the greatest that an accepted
submission (RHQ14) signals on the timeline or that its counter has reached,
one that no submission signals among them, and for none above. Such a wait is
satisfied once the counter is at or past the value, and orders what
[RHS5](./commands.md#_2-synchronization) says of the value it names, not of
the one that satisfied it
([RHI-D268](./decisions.md#rhi-d268-the-points-of-one-submission)). Satisfied
or not, the value of an accepted wait counts for the distances above until the
submission that waits has completed
([RHI-D271](./decisions.md#rhi-d271-a-wait-counts-until-its-submission-completes)).
While a submission that waits for a timeline may be unfinished, a backend
**may** also
refuse with `invalidArgument` a value more than half of `maxTimelineStep` past
the lowest value waited for since the host last observed every such submission
complete; that is no programmer error, and the diagnostic callback alone is
told
([RHI-D202](./decisions.md#rhi-d202-a-far-value-may-be-refused-early)).

_Rationale:_ With two queues signalling one timeline, a short job at 2 can
complete before a long reader at 1, and a program waiting for 1 then frees
the reader's memory. Vulkan orders the signal operations of one queue in
submission order and Metal 4 those of one command queue, so a timeline per
queue gets the prefix guarantee from the driver. A wait for a point nothing
has been submitted to signal can deadlock against the work that would signal
it, and Vulkan bounds the difference between pending values.

**RHQ4: Waiting and observing.** `waitTimeline(point, timeout)` **must**
return `none` once the point is reached, `timeout` if the timeout elapses
first, and, before either, `deviceLost` once a loss has been observed (RHQ5),
even for a point reached earlier. A timeout of zero, or a negative one,
**must** poll; the largest value **must** wait without limit. The point
**may** be one that nobody has signalled yet, which a later submission
reaches, or one above `2^63 − 1`, which none ever does: a wait for that ends
by its timeout or a loss alone, and without limit by a loss alone, absent a
native failure, which gives the value [RHQ14](#_1-queues-and-submissions) maps
it to. What is
left of a timeout **must** be taken from the monotonic clock, and shortened to
the piece that the backend waits at a time, before it is converted to the
driver's unit, so that nothing wraps. `queryTimeline` **must** return the
timeline's current value, or `deviceLost` in the same case, without waiting.

A `none` from
the wait, or a queried value at least the point's, is an _observation_ of
the point: it certifies the completion of every submission RHQ3 covers, of
every submission made to the same queue before one of those, whatever
timeline it signalled, and of every submission those were ordered after by waits, transitively:
the submissions a wait for the point covers
([RHS5](./commands.md#_2-synchronization)). It is what RHD4, RHS3 and the
retire queue rely on. A native wait's success is not proof by itself, since
Vulkan lets a driver return it because the device was lost: there the wait is
an observation only once the timeline's counter, read after the wait
returns, is at least the point, that value being the one it raises RHQ14's
maximum to, and if the counter is below the point the backend marks the
device lost and the wait returns `deviceLost`
([RHB18](./backends.md#_1-vulkan-with-descriptor-heaps)). A `none` from
`waitIdle` is an observation, of each timeline of the device, of the last
value an accepted submission signals on it, and its native wait's success
is no more proof by itself: on Vulkan a successful `vkDeviceWaitIdle` counts as
that observation only once each timeline's counter, read after it
returns, is at least that timeline's last accepted value, each value read
raising that timeline's maximum; if any counter is below it, the backend marks
the device lost, the wait is no observation, and RHQ6 decides what `waitIdle`
returns (RHB18).
On Vulkan a counter read above every value the backend has handed to the
driver for its timeline is no observation either: it marks the device
lost (RHB18). After the native read that reports an observation, a
counter's read or a wait's return, the backend **must** issue an acquire
fence before the observation returns, so that the program's reads of
memory the observation certifies (RHS3) are ordered after that read
without a fence of the program's: the driver's read is not one of the
library's atomics, and on a weakly ordered host nothing else orders the
program's loads after it
([RHI-D87](./decisions.md#rhi-d87-fences-order-the-bound-against-the-driver)).
An observation on one
thread certifies nothing to another until the host orders the two threads,
as with any shared data.

An observation certifies to the host and orders no device work. Once the
program has observed a point that certifies every use of some bytes, the
host **may** free them, rewrite them or reallocate them to another use
([RHS4](./commands.md#_2-synchronization),
[RHG7](./SPEC.md#_4-requirements-that-span-the-topics)). A later submission
whose access conflicts with the certified work **must** still be ordered
after it as RHS5 says: on the queue that did the work, by a barrier; on
another queue, by a wait for the certifying point, which `desc.waits`
**may** list beside any others, or for the point of a join submission
(RHQ2), which is available but not required. The backend **must not** add a
wait the program did not name, and an observation made before a `submit`
call orders that submission no more than one made after it. A timeout, or a
queried value below the point, is no observation.

The backend **must** destroy a native semaphore only after every batch that
names it has completed, not when its value is observed. The signals of one
batch are unordered, so a semaphore the library owns that a submission
signals beside the program's timeline, such as a presenter's
render-finished semaphore
([RHW9](./presentation.md#requirements)), **must** be signalled in a batch
before the one that signals the program's timeline, or the native
destruction of that timeline **must** be deferred until the library's
semaphore is known to be reached. A binary semaphore cannot be queried, so
the evidence is the present fence that consumed it or a later observed
point on its queue, and the deferral's records **must** come from storage
reserved in advance (RHG8). `destroyDevice` on a live device **must**
wait for every native semaphore the library still owns.

_Rationale:_ Ordering device work after an observation would make every
`submit` signal and wait for timelines of the library's own, at 5 to 22 % of
the native call's CPU time on the owned GPUs, for a convenience few programs
use; a program that reuses bytes on another queue names the wait, or takes
it from the retiring allocators ([RAL10](./range-alloc.md#_3-combinators),
[RHI-D58](./decisions.md#rhi-d58-an-observation-certifies-to-the-host-and-orders-no-device-work)).
Vulkan forbids destroying a semaphore while a batch that names it may still
run, and on llvmpipe a timeline was seen reached while another semaphore of
its batch was still unsignalled.

**RHQ14: Submission outcomes.** `submit` **must** return one of three
outcomes:

| Result                                                                                              | Outcome     | The command buffers                                                                | The completion point                                                                                             |
| --------------------------------------------------------------------------------------------------- | ----------- | ---------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| `none`                                                                                              | _accepted_  | pending; they and everything they use stay in use until the point is reached       | committed: waitable by any thread the submitting one hands it to                                                 |
| `outOfMemory`, `invalidArgument` or a poisoned buffer's error ([RHC11](./commands.md#_1-recording)) | _rejected_  | unchanged and executable (poisoned ones stay poisoned); none of their commands ran | not committed; the value is not consumed and **may** be submitted again while no greater value has been accepted |
| `deviceLost`                                                                                        | _uncertain_ | treated as pending until the drain (RHQ6)                                          | treated as committed and never reached                                                                           |

Before the native submission, the backend **must** reserve everything the
submission needs that can fail, so that a failure after the native call
accepted the work is reported as `deviceLost`, never as a rejection, unless
the point was already observed, as the last rule of this requirement says.
An error the driver reports later for accepted work (Metal's commit
feedback) **must** mark the device lost. A native result that is neither
success, a memory failure nor device loss — `VK_ERROR_UNKNOWN`,
`VK_ERROR_VALIDATION_FAILED`, or any result the backend does not map —
**must**, but for `waitIdle`'s native wait (RHQ6), mark the device lost and be
reported as `deviceLost`, uncertain,
subject to that same rule. So **must** one met in a native call the library
makes to prepare the submission, such as the reset of its present fence
([RHW9](./presentation.md#requirements)): the native submission is then not
made, and the point is uncertain all the same.

Once any observation has reported a submission's point reached, that
submission **must** count as accepted, even if its outcome is not yet
published, and this overrides every other outcome RHQ14 and RHQ16 give, a
native memory failure included: `submit` returns `none`, and a failure met
or reported after that is a loss after acceptance, which marks the device
lost, never an uncertain or rejected outcome, so no observation a caller
was given is retracted. Each timeline **must** therefore keep, on the host,
the _maximum of attempted observations_: the greatest value an observation
of it has read from the driver and that passed the backend's bound on
it, where it has one ([RHB18](./backends.md#_1-vulkan-with-descriptor-heaps)), whether or
not that observation went on to report it; a value the bound rejects
raises nothing, so on a backend that keeps the bound a `submit` that
meets a native memory failure is never counted accepted on a value it
never handed to the driver; a backend without one, Metal among them,
trusts its counter reads here
([RHI-D85](./decisions.md#rhi-d85-the-bound-is-loaded-after-the-counter)). An observation
**must** raise it by an atomic maximum and then
read the device's loss mark, returning `deviceLost` instead of the value if
the mark is set. A `submit` whose native call or later step failed **must**
set the loss mark first, when its failure marks the device lost, and only
then read the maximum and compare its point with it, without calling the
driver, before it publishes its outcome. All four operations — the raise
and the read of the mark, the mark and the read of the maximum — **must** be
sequentially consistent. They, the maximum and RHB18's bound and fences
**must** be written over `sparkles.base.sync`'s platform policy, as its
primitives are ([DS12](../base/sync/decisions.md#ds12-an-exhaustive-interleaving-model-as-the-primary-oracle)),
so that oracle 23's F1 explores them on that library's interleaving model,
exactly for the handshake and through enumerated orders for the bound,
and a litmus test on arm64 runs the bound as F1 says: its weakened
platform, which weakens every ordering at once, and the variant without
the reader's fence **must** lose a healthy device, while the variant
without the writer's fence is run and its count recorded, no Arm host
having shown that gap
([RHI-D89](./decisions.md#rhi-d89-locks-atomics-and-waits-come-from-sparkles-base-sync),
RHI-D92). Either the `submit` sees the raise and reports
`none`, or the observation sees the mark and reports no point, and both
**may** happen: an observation that returns `deviceLost` while the
`submit` counts as accepted is a permitted, conservative outcome. The
maximum is never a certificate to the host, a trigger for retirement or a
wait edge: only an observation that returned the point is (RHQ4). A native
memory failure sets no mark: its work cannot run, and no other submission
can reach its point while the call is in progress, since one thread uses
the queue at a time (RHG3) and only that queue signals the timeline, with
increasing values (RHQ3); a later submission that reuses or passes the
value certifies only what it signalled. The value orders no device work.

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
loss was observed, whose outcome RHQ16 decides, a presentation whose borrow
was not ready or whose native present was already decided
([RHW9](./presentation.md#requirements)), a `waitIdle`, whose result RHQ6
decides, and a presenter call RHW6 refuses off its owner thread, and **must**
be `nothrow
@nogc`.
Admission **must** close at the first observation: a call that starts after
any call has observed the loss **must** return `deviceLost`. A wait in
progress when the loss is observed on another thread **must** return
`deviceLost` without waiting for its point or its timeout, a Vulkan
presenter's within one slice ([RHW2](./presentation.md#requirements)), and an
observation in progress returns `deviceLost` as RHQ14's last rule says. A wait
whose native success a counter read that succeeds contradicts is itself an
observation of the loss: it marks the device lost and returns `deviceLost`
(RHQ4, [RHB18](./backends.md#_1-vulkan-with-descriptor-heaps)), and a
`waitIdle` whose native success a counter so contradicts marks the loss too.

**RHQ6: Loss is sticky, and the drain is proven.** After any call has
observed the loss, every later call on that device **must** return
`deviceLost` without calling the driver, except `waitIdle`, the destroy
calls, the generation and capability queries, `quarantineDevice`, `releaseAfterDrain` and `releaseParkedPresenters` ([RHW7](./presentation.md#requirements)). `waitIdle` **must** return `deviceLost`
only once the driver reports that the device runs no more work for the
program: that return _establishes the drain_, as each backend defines it
([RHB17](./backends.md#_4-choosing-a-backend-and-checking-parity)), and on a
Vulkan device with a presenter, attached or parked, only by the steps
[RHW7](./presentation.md#requirements) gives `waitIdle`, which then decide its
result. Without one, a `waitIdle` that finds the device marked lost after its
native wait returned, by a native callback, or marks it itself — a counter
below the last accepted value or above the greatest value handed
to the driver, or a counter read mapped to a loss (RHQ14)
([RHB18](./backends.md#_1-vulkan-with-descriptor-heaps)) — returns
`deviceLost` and so establishes the drain as RHB17 defines it. If the driver's
wait fails for another reason, `waitIdle` **must** return that failure
instead, `outOfMemory` for a memory failure and `driverError` for any other,
never `deviceLost`, which would report a drain. Such a failure leaves the loss
mark as it was, on a live device and on a lost one, an unmapped result
included; the drain is then not established, the program **may** call
`waitIdle` again,
and nothing the device may still read or write **may** be freed. No timeout
and no other return establishes the drain. Once the device is quarantined
(RHQ15), `waitIdle` **must** return `deviceLost` without calling the driver
and establish nothing; a `waitIdle` that itself quarantines it returns
`driverError`.

_Rationale:_ This is the only point at which the program may assume the GPU
no longer touches its memory. The drain has been observed only under
injected loss; whether a driver's report holds after a real hang is
unverified, and the stronger guarantee that imported host memory is safe is
[open question Q6](./decisions.md#q6-importing-caller-memory), which this
requirement does not settle.

**RHQ15: Quarantine.** A device whose drain cannot be established **must**
stay quarantined: its native objects and the memory behind them **must not**
be released for the rest of the process, except by a native release of a
presenter, of a retired generation or of a lost surface, begun before the loss
was observed (RHW2, RHW7), by a presenter's giving up a drawable it had
decided to release or to present before then (RHW9) and, of what was made and
nobody used, by a failed attempt (RHW1) and by an acquire that could not
complete a set of semaphores and fence (step 8 of RHW2's acquire), while the
destroy calls and
`destroyDevice` release only host-side state. A program **may** call
`quarantineDevice` on a lost device whose drain is not established, giving
up on the drain; the call only marks the device and runs nothing. A device
is also marked lost and quarantined at once when a presenter's cleanup cannot
be discharged at the presenter's destruction (RHW9), or `waitIdle` meets an
acquisition nothing can prove finished (RHW7), and admission
closes as for any loss (RHQ5). From the mark on, whichever call made it,
`waitIdle` **must** never establish the drain, no native object of the device
is released but by those exceptions, and the retire queue abandons the
releases it holds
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
the memory behind it, to the drain, except a native release of a presenter, of
a retired generation or of a lost surface, begun before the loss was observed,
which completes (RHW2, RHW7), and what a failed attempt (RHW1) and an acquire
that could not complete a set of semaphores and fence (RHW2) release; once it
is established, a destroy releases both at once, but for a presenter's without
a
ready borrow, which parks the native state (RHW7). The program **must** still
destroy children
before parents — views before their textures, textures before their
texture heap, everything before the device (RHG4) — so a parent is never
destroyed while a child it backs is alive, whichever side of the drain each
destroy falls on; deferred native releases **must** run in the order of their
destroys, but for a parked presenter's, which `releaseParkedPresenters` makes
for one connection at a time ([RHW7](./presentation.md#requirements)).
Destroying the device before its drain is established
**must** quarantine it (RHQ15). The loss lifts the restrictions on GPU use
only; the host-side state a destroy releases is governed by RHQ16. To continue,
the program **must** create a new device and remake its heaps, textures,
descriptor heaps, PSOs, depth-stencil states and command pools. Presenters
**must** survive, and be reattached to the new device once the old one's
drain is established ([RHW7](./presentation.md#requirements)).

**RHQ16: Host state outlives its calls.** On a live device, destroying
an object while another thread calls it is a programmer error (RHG3, RHG7).
A `submit` uses everything it names — its command buffers and their
pools, the timelines it waits for and signals, and their wrappers — until
it returns, even after another thread has observed its point, so
resetting or destroying one of them before then is such an error, and on a
lost device the destroy waits for the call as below.
On a lost device, a destroy **must not** release an object's host-side state while a call on
that object is in progress or a native callback may still reach it. A call
in progress is one admitted before the destroy: on a lost device it returns
promptly (RHQ5), and the destroy **must** wait for it to leave the object,
not for the GPU. Every call that may wait through `sparkles.base.sync`
or runs the program's completions and abandonments pins its caller,
every other wait is native, and no program code a call runs suspends:
neither a completion, an abandonment nor the diagnostic callback (RHG2,
RHG3, RHQ10, RHI-D90, RHI-D97), so a call in progress is never a
suspended fiber of the destroying thread, which a destroy blocking that
thread would never let leave. On a live or a lost device, a native
callback, such as Metal's commit feedback, **must** hold its own reference to the state it reports to, released only
after the callback has run or the native object has been released; under
quarantine (RHQ15) that state lives for the rest of the process. A `submit`
in progress when the loss is observed **must** publish one outcome (RHQ14)
before a destroy of its queue or of a timeline it signals proceeds, and
each admitted wait **must** return exactly once. A call that fails for one of
the reasons RHQ14 lists as rejected — an invalid argument, a poisoned buffer,
or a memory failure while making its reservations or preparing its present
fence — returns that error and is rejected, since no point was consumed. A
call past every reservation
**must** either enter the native submission and take the outcome RHQ14
gives the driver's result — a native memory failure stays a rejection even
when another thread has observed the loss meanwhile, since the driver left
everything it names unaffected — or return `deviceLost` without entering
it, which is uncertain; in either case RHQ14's last rule, for a point an
observation already reported reached, comes first. Once published, an
outcome does not change.

_Rationale:_ A thread woken from an infinite wait by the loss still runs
through the timeline's wrapper on its way out, and a feedback handler can
arrive after quarantine. Deferring the native handle keeps the GPU's view
alive, not the host's; exclusive destruction of the device orders nothing
between a child's destroy and a call on that child.

**RHQ9: Injected loss.** Test builds **must** be able to mark a device lost
on demand, with the same observable effects as a real loss, and to make
`waitIdle`'s native wait fail a chosen number of times, for memory or with an
unmapped result, or report a loss (RHQ6). They **must** also be able to
pause a waiter after the driver returns and a native callback before it
publishes its status, so that a destroy, a failed drain and quarantine can
be raced against each (RHQ16), and to withhold from the library, each until
the test lets it through, a present fence's signalled status and a value a
timeline has reached (RHW5). What is withheld is withheld from every way the
library learns of it, a query of the fence or the counter and a native wait
alike: a wait for it is not satisfied and takes its timeout, which is no
success that a counter fails to confirm (RHB18). They **must** be able to do
the same to the images of a swapchain, which a native acquire then does not
find, and to the signal of an acquired image's semaphore, apart from the
image, which a stand-in for the window system gives, to have a swapchain's
creation ask for more images than RHW2 says and a presenter start with a
chosen number of sets of semaphores and fence, to pause a native present
before the library sees its result, and a native creation likewise, to hold a
Metal presenter's acquisition thread before a call (RHW2), and to mark a loss
or a quarantine just before or
just after a chosen reading of the
loss mark. They **must** also record the
timeout argument
of every native wait the library makes that takes one, and beside it the
remaining timeout it was converted from and the value that conversion gave
before a slice cut it, both zero for a wait that asks for nothing (RHW2), so
that a test can check both (RHW2, RHI-D99, RHI-D109,
RHI-D159), and, from its start, each attempt at a lock the library waits for
or tries, with the
deadline it asked for, if any, and the reading of the clock it was made from,
one that ran out included, each reading of the
loss mark after a slice, and each taking and each release of a lock the
library holds (RHG3), with its thread and its place among the native
calls, so that a test can show which lock a native call was made under (RHW6).

Test builds **must** also be able to capture submissions: from the moment a
test asks, a `submit` **must** do everything it does otherwise, its replay and
its reservations included, make no native call in place of the last one,
record what it would have passed, and, unless it was rejected before, report
the outcome of an accepted submission, whose point an observation finds
reached when the test says so. A device so used makes no native submission
again. A test **must** also be able to hold a `submit`, captured or not, just
before its native call and just after it, for as long as it likes, so that
another thread acts while the `submit` is in progress (RHG7, RHV3); in a
captured one the record stands in for the native call, and its point can be
reached while the `submit` is held
([RHI-D143](./decisions.md#rhi-d143-what-the-tests-may-hold-and-probe)). A
lease a captured `submit` names, as its presentation's or as an ended one,
**must** be granted by a stand-in for the window system, since a real image
acquired for it could be neither presented nor returned. From that acquisition
on everything is the model's: the presenter's own submissions, its waits and
its image returns, and a presentation that reports enqueued, with a present
fence the test signals. On Metal every call from `waitForDrawable` to
`present` is captured with the commits
([RHI-D148](./decisions.md#rhi-d148-no-real-image-behind-a-captured-present)).
Where a test asks for it, native recording, pool resets and
destructions are captured in the same way
([RHI-D127](./decisions.md#rhi-d127-a-broken-variant-never-runs-on-a-driver)).

_Rationale:_ No software driver loses a device, and a real GPU hang on a
workstation resets the display too. Without injection the loss path is
untested code. A wait that returns at once cannot reveal the timeout it
was given, so the conversion RHW2 requires is checked only through the
recorded argument.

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
span queues retires at a join submission's point (RHQ2). A completion
certifies what it releases to the host only: a later submission that reuses
those bytes on another queue still waits for the point (RHQ4, RHS5).
A release of anything a `submit` names — its command buffers and their
pools, the timelines it waits for and signals, and their wrappers
([RHG7](./SPEC.md#_4-requirements-that-span-the-topics)) — **must** be
retired only after that call has returned, even when its point is
observed earlier (RHQ16). Retiring **must**
either queue every release of one call or none, and a call the queue cannot
hold, or with a release that has no completion, **must** return `false` and
leave the releases the caller's. So **must** every call that starts after a
loss of the device has been observed (RHQ5), whatever it retires: RHQ12 speaks
of the releases the queue holds by then. The program then frees what it kept
once the drain is established, or destroys it at once, which RHQ8 defers
([RHI-D266](./decisions.md#rhi-d266-where-a-general-rule-met-a-special-one)).
A queue **must** hold none when it is
destroyed. A collection
**must** query each timeline at most once, take the releases it finds due
out of the queue before running any, run them in the order they were
retired, outside any lock of the queue, and keep every other release queued
when a query fails, returning what that query returned. After such a failure a
release found due but not yet run **may** stay queued too, for a later
collection. Releases on one
timeline, retired at points that do not
decrease, therefore run in the order their points are reached. Across
timelines the queue promises no order of reaching. A release **must not**
call its own retire queue; the debug mode **must** report one that does.
A collection, a join (RHQ11) and `releaseAfterDrain` (RHQ12) run the
program's completions and abandonments inside the call, and each **must**
pin its caller ([SYK9](../base/sync/SPEC.md#_4-parkers)) for the whole
call, as a call that may wait through `sparkles.base.sync` does
([RHG3](./SPEC.md#_4-requirements-that-span-the-topics), RHI-D90), so
that a wait inside a release blocks the thread and no other fiber of that
thread enters the queue while a call it made has taken releases out and
not yet run them. A completion or an abandonment **must not** suspend its
fiber, nor wait on a `Condition`, which the pin forbids, nor wait for
anything another fiber of its own thread provides, which the pin keeps
from running; a suspension or a `Condition` wait there is a programming
error, which builds with assertions detect (SYK9), and a wait for another
fiber of the thread blocks it, undetected (RHI-D97).

_Rationale:_ A release retired before its `submit` returned could
complete on another thread's collection while the call still uses what it
frees. Two semaphores that both pass their points between two
collections cannot reveal which passed first, so only the order of
retirement and the order of points on one timeline are observable. A
texture and the slot naming it retired by two calls can see the second
refused after the first was accepted, leaving one of them unowned.

**RHQ11: Join.** [Joining](../../glossary.md#join) a point **must** wait for
it and then run every release whose point is reached; on a lost device RHQ12
holds instead. A cancelled job is joined,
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
