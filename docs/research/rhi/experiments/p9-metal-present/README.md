# P9: a presenter on Metal 4

Prototype P9 of the [RHI prototypes](../README.md). The spec's
[presentation contract](../../../../specs/rhi/presentation.md), RHW1–RHW9, was
written from [P6](../p6-present/), a Vulkan swapchain. P9 puts
[P1's Metal backend](../p1-nga-port/) (see [P4](../p4-metal/)) in front of a
`CAMetalLayer` and asks which of those requirements survive.

**The question** is the spec's open question
[Q8](../../../../specs/rhi/decisions.md#q8-presenting-on-metal-4), in six parts:

1. Does each of RHW1–RHW9 hold for a `CAMetalLayer` drawable with Metal 4?
2. What replaces swapchain retirement, and what observation proves a release safe?
3. How do `nextDrawable`'s blocking, its timeout and its `nil` map to RHW2?
4. What do resizes, zero area, hidden windows, a display change, a window closed
   under a lease and two windows do, and what is confined to the main thread?
5. What does a shared event signalled after the submission certify, and what
   does a device loss do to the leases and the two outcomes?
6. What do `displaySyncEnabled` and `maximumDrawableCount` change?

> [!IMPORTANT]
> **The Mac's screen was locked for every run, and its lid closed.** The
> process reached the window server over ssh, made real windows and got real
> drawables, but no window was ever visible to a person:
> `occlusionState` never reported visible, and every drawable's `presentedTime`
> was 0, which Apple documents as "not presented, or dropped". The lock was not
> circumvented. So P9 shows what the API does with drawables, memory and
> queues. It shows nothing about frames on glass or pacing. Each answer
> below says whether it was **run**, comes from Apple's **docs**, or is
> **unanswered**.

## The answer in brief

- **The contract survives, and the Metal half of it is smaller.** RHW3, RHW4 and
  RHW7 hold. RHW1, RHW2, RHW6, RHW8 and RHW9 hold with another mechanism. Of
  RHW5 only the rule survives, never the swapchain: there is no object to
  retire. The [table](#question-1-rhw1–rhw9) goes through them, and the
  [proposed contract](#proposed-contract-for-q8) gives the text.
- **Nothing has to be retired on a resize.** A drawable leased before a resize
  keeps its size, draws right and can still be presented (run). What needs an
  observation is narrower: a drawable that was **submitted but not presented**
  must be kept until its submission is observed complete. Released early, the
  layer handed out the same texture at the very next request while the GPU was
  still writing it. After `present`, the system holds the drawable itself and
  the presenter lets go at once.
- **RHW2's timeout needs a helper thread.** `nextDrawable` has no timeout
  parameter: it waits up to one second, or for ever (docs). A thread makes the
  call and the acquire waits for it on a `base.sync` semaphore. Timeouts of 1, 2
  and 4 ms were kept to within 15 %. An answer that comes late serves the next
  acquire.
- **A discard is a plain release.** An acquisition owes the window system
  nothing, so RHW9's consuming submissions, present fences and retries have no
  counterpart.
- **A point certifies rendering, never display.** With a 40 ms job in the
  frame, `present()` returned in 0.03 ms, and the point and an event signalled
  behind `signalDrawable` arrived together when the GPU finished. Only the
  drawable's presented handler speaks of the display, and it can run before
  the GPU is done.
- **After a loss the same layer takes the new device**, once the old one is
  drained. The loss was injected; no real GPU loss was attempted on a machine
  with the owner's session on it.

## What was built

| File                                       | Lines | What                                                                                                                                                                                                                                                                                                        |
| ------------------------------------------ | ----: | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `../p1-nga-port/src/nga/metal/` (P9 parts) |  +185 | P6's hooks for the Metal backend, marked "P9": `submitExtended` with a drawable, loss as a value in `submit`, `waitTimeline` (with a timeout), `queryTimeline` and `waitIdle`, `deviceLost`, `deviceGeneration`, `deviceDrained`, two loss injections, and a commit feedback handler counted into the drain |
| `src/presenter.d`                          |   441 | `Presenter`: RHW1–RHW9 as far as Metal keeps them                                                                                                                                                                                                                                                           |
| `src/layer.d`                              |   210 | `CAMetalLayer`, `CAMetalDrawable`, presented handlers, a deallocation probe, the session's state                                                                                                                                                                                                            |
| `src/rig.d`                                |   329 | Windows from `sparkles:wsi`, as an accessory that takes no focus; the scene: P1's instanced quads, P6's burn job and a copy of the drawable, checked pixel by pixel                                                                                                                                         |
| `src/raw.d`                                |   710 | The layer without a presenter: what it does when held, resized, hidden, shared and misused                                                                                                                                                                                                                  |
| `src/checks.d`                             |   324 | The presenter: acquire, every exit, six losses, and a 300-frame run                                                                                                                                                                                                                                         |
| `run.sh`                                   |    60 | Builds, and records every scenario to `results/`, without validation and with it                                                                                                                                                                                                                            |

Frames go to the layer as Metal 4 asks: `waitForDrawable:`, `commit:`,
`signalDrawable:`, then `present` on the drawable.

Run it on macOS 26 or later with Xcode's Metal toolchain, in the dev shell:

```bash
./run.sh build
./run.sh all      # about two minutes
./run.sh asleep   # once the display is asleep
```

## Results

An M4 Max on macOS 27.2.1, one 120 Hz display. Every scenario ran without validation
and with `MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1`
([`results/`](./results/), `…-validation.txt`). Neither layer reported
anything, and every frame read back was right.

P1's own tests against the changed backend gave what
[P4](../p4-metal/) recorded: 11 pass and `renderContinuation` fails on its
timestamps, with validation and without.

### Question 1: RHW1–RHW9

| Requirement | On Metal 4                                 | What was seen                                                                                                                                                                                         |
| ----------- | ------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| RHW1        | holds, other predicates                    | Needs a Metal 4 device and a `CAMetalLayer`. A layer whose `device` is set already has a presenter, so a second one was refused                                                                       |
| RHW2        | holds, with a helper thread                | Every clause has a counterpart but three results: a layer reports no out of date, no lost surface and no suboptimal                                                                                   |
| RHW3        | holds                                      | The layer does not follow the window: `drawableSize` was 0 × 0 until set and stayed put when the window grew. Each acquire sets it                                                                    |
| RHW4        | holds                                      | `waitForDrawable` and `signalDrawable` are queue operations inside the presenting submission                                                                                                          |
| RHW5        | the rule holds; the swapchain cannot       | See question 2                                                                                                                                                                                        |
| RHW6        | holds, and its queue rules are not needed  | `present` took a median of 0.01–0.03 ms and submits nothing, so it needs no second queue and no consuming submissions. Layer calls are not confined to the main thread; window calls are (question 4) |
| RHW7        | holds                                      | The layer is the window's: a new device is set on the same layer. Before the drain, reattaching gave `deviceLost` and destroying parked                                                               |
| RHW8        | holds for two modes                        | FIFO and immediate are `displaySyncEnabled`. There is no mailbox                                                                                                                                      |
| RHW9        | the two outcomes hold; most exits are gone | The presentation is enqueued, not attempted or device lost. Nothing in `present` returns an error                                                                                                     |

### Question 2: what may be released, and when

`lifetime` gives each frame a 130 ms job, drops every reference at once and
watches for the deallocations.

| The drawable was                                                | Its texture                                                                           | The drawable object                                                    |
| --------------------------------------------------------------- | ------------------------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| submitted, signalled, presented, then released                  | not handed out again in 15 requests, until the submission ended                       | deallocated when the submission ended                                  |
| submitted, signalled, released without a present                | **handed out at request 1, the submission still writing it**                          | deallocated at once                                                    |
| submitted only, released                                        | the same in the recorded runs; in one earlier run it did not come back in 17 requests | deallocated at once                                                    |
| presented, and its window closed before or after the submission | the frame was still right, with no error and no loss                                  | deallocated when the submission ended; at once with the display asleep |

Metal 4 command buffers
[create no strong references][core-api] to what they use, so the second row is
a write to memory someone else now owns, and **no validation layer reported
it**. The observation that ends it is the submission's completion point.

The layer's textures and the layer itself lived until three things were gone:
the references, the window, and the layer's residency set on the queue.
Apple says [removing a residency set][remove-set] does not affect committed
work. P9 still removes it only after every point is observed, or after the
drain, which costs nothing.

So the rule is: release a **presented** drawable at once; keep an
**accepted, unpresented** one until its point is observed; release the residency
set and the layer's device after every submission that used a drawable is
observed complete, or the lost device is drained.

### Question 3: acquisition

Docs: [`nextDrawable`][next] waits for a drawable, and returns `nil` after one
second unless [`allowsNextDrawableTimeout`][allows] is `NO`, in which case it
waits for ever. It also returns `nil` for invalid layer properties.
[`maximumDrawableCount`][count] is 2 or 3.

**None of the three could be provoked.** In this session the pool had no bound:
with a maximum of 3, the layer handed out 8 drawables on 8 textures, all held at
once; with a maximum of 2, it handed out 7. A layer in no window did the same, and with
the timeout off the call still returned. Each request took about 8 ms, one
refresh. No run ever saw a `nil`. The documented bound must be designed
for, and a visible window has to confirm it.

With a helper thread around the call, the presenter's acquire kept its timeout:

| Timeout | Against the layer's own 8 ms, median elapsed | Against an injected 600 ms stall |
| ------: | -------------------------------------------: | -------------------------------: |
|    0 ms |                                      0.00 ms |                          0.00 ms |
|    1 ms |                                      1.13 ms |                                — |
|    2 ms |                                      2.26 ms |                                — |
|    4 ms |                                      4.38 ms |                                — |
|    5 ms |                                            — |                          5.65 ms |
|   50 ms |                                            — |                         50.88 ms |

After those timeouts, a 5-second acquire took the answer to the _same_ request;
nothing was lost. An answer made for an older size or for a lost device was dropped and
asked for again. The price is at destruction, which joins the helper: 554 ms
behind the injected stall, and up to the layer's one second by the docs.

### Question 4: the window

- **Resize (run).** A drawable held across a resize stayed 640 × 400 beside a
  new one of 800 × 520, and both drew right. So did 60 frames, each with a
  size of its own, several in flight.
- **Zero area and impossible sizes (run).** Setting 0 × 0, 640 × 0 or
  20000 × 20000 was **silently ignored**: the layer kept its old size and
  handed out a drawable of it. So the presenter answers `paused` itself, before any native call, and reads the
  size back after setting it.
- **Hidden windows (run, in this session).** Ordered out and miniaturized, the
  window got its 8 drawables of 8 and never blocked. An unlocked
  session may differ. `sparkles:wsi` reported `occluded` false throughout, even
  for the hidden window, so a presenter cannot pause on it yet.
- **Window closed while leased or in flight (run).** The layer, retained by the
  presenter, outlives the window; frames stayed right.
- **Two windows on one device (run).** Each layer has a residency set of its
  own. Holding three drawables of one did not delay the other (0.13 ms), and
  40 interleaved frames were right.
- **Display change (unanswered).** The Mac has one display.
- **Threads (run, under Xcode's Main Thread Checker).** Five frames acquired and
  presented off the main thread, and the layer's setters, drew no
  report. `NSWindow`'s `backingScaleFactor`, `occlusionState`,
  `isMiniaturized` and `isVisible` were each reported, as the control. Apple's
  [thread summary][threads] confines views and windows to the main thread. The window's
  size and its layer must therefore be read there.

### Question 5: the timeline and a loss

`order`, with a 40 ms job per frame, in ms from the submission (medians):

| Event                                   | Display on | Display asleep |
| --------------------------------------- | ---------: | -------------: |
| `present()` returns                     |       0.03 |           0.01 |
| completion point observed               |       41.0 |           49.9 |
| event signalled behind `signalDrawable` |       41.0 |           49.9 |
| presented handler runs                  |       41.1 |           0.58 |
| `presentedTime`                         |   always 0 |       always 0 |

The point proves that the commands finished and that the drawable was
signalled. It says nothing about display. The handler proves no completion
either: with the display asleep it ran while the GPU was still working.
Only a non-zero [`presentedTime`][ptime] would say a frame was shown, and P9
never saw one.

The injected loss, at three moments, then reattaching or destroying:

| The loss comes                          | Submission                        | Presentation | The lease                                |
| --------------------------------------- | --------------------------------- | ------------ | ---------------------------------------- |
| before the present call                 | device lost, nothing committed    | device lost  | ends; the drawable is kept for the drain |
| at the submission                       | device lost, treated as uncertain | device lost  | as above                                 |
| after the commit, its job still running | accepted                          | enqueued     | ended already                            |

In all six cases the next acquire gave `deviceLost` without a native call. Before
`waitIdle` had drained the old device, reattaching was refused (three cases) and
destroying parked the state (three cases). Afterwards ten
frames on the new device in the same window were right. The first was handed
over 0.8–1.9 ms after the drain. In the 300-frame run, with eleven
configurations, five pauses and one loss, 291 frames were checked and none was
wrong.

### Question 6: modes and pacing

All four combinations of `displaySyncEnabled` and a count of 2 or 3 ran at 120–121
frames per second, without one `presentedTime`. In this session
`nextDrawable` itself is paced to the refresh, so the settings cannot be told
apart. **What they do on a visible window is unanswered.** The
docs give [`displaySyncEnabled`][sync] as the switch for synchronizing with the
refresh.

## Proposed contract for Q8

The Metal presenter keeps RHW3 and RHW4 as written. For the others, "on Metal 4"
text would be added, as below. The evidence is marked _(run)_, _(docs)_ or
_(inferred)_; nothing here was seen on a visible window.

**RHW1.** A Metal presenter is created from the window's `CAMetalLayer`. It
**must** fail with `unsupported` when the device is not a Metal 4 device; the
maintenance extensions are Vulkan's predicate only. It **must** refuse a layer
whose `device` is already set with `invalidArgument`, before changing the layer
_(run)_. It **must** retain the layer, and add the layer's residency set to
queue zero after setting the device _(run)_.

**RHW2.**

- The library **must** call `nextDrawable` on a thread of its own, one request
  outstanding at a time, and the acquire **must** wait for the answer no
  longer than its budget leaves _(run)_. With a zero timeout it returns
  `timeout` unless an answer is ready.
- An answer that arrives after a timeout **must** be kept for a later acquire.
  One made for an earlier extent or device **must** be released, unleased _(run)_.
- A `nil` answer is no result of its own: the acquire asks again while its
  budget lasts, then returns `timeout` _(docs, inferred)_. A `nil` for invalid
  layer properties may come at once, so asking again **must not** spin; P9's
  loop does not guard against that.
- The acquire **must** set `drawableSize`, read it back, and return
  `invalidArgument` if the layer did not take it _(run)_.
- The bound is `maximumDrawableCount`. The acquire **must** return `timeout` at
  once when the program's leases alone reach it, and wait within its budget for the points of
  accepted, unpresented drawables that do _(run)_. One
  lease below the bound, the remaining drawable may be the one on screen, so
  an acquire **may** time out until a lease is presented or discarded
  _(inferred)_.
- `outOfDate`, `surfaceLost` and suboptimal are never returned on Metal. The
  cleanup submits nothing, so RHI-D99's wait for queue zero's lock has no
  counterpart; RHI-D93's single budget stands.

**RHW5.** A Metal presenter has no swapchain to retire. Its generation counts
configurations of the layer, and a lease of an earlier one **may** still be
presented _(run)_. It **must** keep an accepted, unpresented drawable until its
submission is observed complete, and **may** release a presented one as soon
as `present` returns _(run)_. It **must** remove the residency set, clear the
layer's device and release the layer only after every submission that used a
drawable is observed complete, or the drain is established.

**RHW6.** The owner-thread rule stays, because the window's size, state and
layer are read on AppKit's main thread _(run, docs)_. The library's own thread
**may** call `nextDrawable`, and nothing else of the window _(run)_. An acquire
needs no borrow while it waits. No present queue is reserved.

**RHW7.** As written, with "the layer's device, its residency set and the
unpresented drawables" for "swapchain, surface, semaphores and fences". Reattachment
**must** set the new device on the same layer _(run)_. The window **may** close
while state is parked, since the presenter holds the layer
_(inferred from the closed-window runs)_. Destruction **must** join the library's
thread, so it **may** take as long as one `nextDrawable`: up to a second
_(docs)_. The layer's timeout **must** therefore stay enabled.

**RHW8.** FIFO is `displaySyncEnabled = YES`, immediate is `NO`, and mailbox
**must** be refused with `unsupported` _(docs)_. The image count is
`maximumDrawableCount`, 2 or 3; any other is `invalidArgument`. Neither
setting's effect was measured.

**RHW9.** The two outcomes stay (RHI-D16). The presentation is one of
_enqueued_, _not attempted_ and _device lost_; "presented" **must not** be read
as shown, on any backend. The table becomes:

| Exit                                         | The work and the lease                                  | The native obligation                                           |
| -------------------------------------------- | ------------------------------------------------------- | --------------------------------------------------------------- |
| Submission rejected                          | no point committed; the lease stays held                | none                                                            |
| Lease discarded before a submission accepted | the lease ends                                          | the drawable is released; nothing is submitted                  |
| Accepted, display not borrowed               | the point is returned; not attempted                    | the drawable is kept until the point is observed, then released |
| Accepted and presented                       | the point is returned; enqueued                         | none: the system holds the drawable                             |
| Submission uncertain, or loss observed later | the lease is invalid; the presentation's is device lost | kept until the drain (RHW7), or under quarantine                |

The order is `waitForDrawable`, commit, `signalDrawable`, `present`. The library
**must** signal exactly once and never after `present` _(docs, run: the late
signal crashed)_. The present-fence and consuming-submission paragraphs, with
their retries and reserved memory, are Vulkan's only.

**Before Metal becomes the macOS default**, the pool's bound, the one-second
`nil`, `presentedTime` and the two sync settings need one run on an unlocked,
visible session: `./run.sh all` records all of them. The evidence supports the
contract's shape without it, not the numbers.

## What was surprising

- **Misuse is silent or fatal.** With API validation on, leaving out
  `signalDrawable`, signalling twice and presenting twice reported
  nothing. Signalling after `present`, which [Apple forbids][signal], crashed inside
  `-[CAMetalDrawable signalOnCommandQueue:]`, every time and without a message.
  A debug mode has to check the order itself.
- **Commit options are for one commit.** An `MTL4CommitOptions` reused for five
  commits called its feedback handler once. Added again before each
  commit, the handler ran five times of five. A drain that counted on the
  first form hung.
- **A presenter can starve itself.** P9's first version kept presented drawables
  until its next call looked at their points. In a bounded pool it would have
  waited for drawables it was holding. Releasing right after `present` removed
  the case.
- **Autorelease pools hide leaks.** `nextDrawable` returns an autoreleased
  object. Without a pool around each frame, and one in the helper, the
  layer and its textures outlived everything.
- **A lid-closed Mac still presents**, at 120 frames per second, to nobody.
  The display fell asleep in the middle of the first recording, so every result
  file names the session's state at both ends.

## What it does not show

- **Anything on a visible window:** the pool's real bound, a `nil`, the
  one-second wait, occlusion, `presentedTime`, tearing, latency, and a comparison
  with the screen. P6 had the compositor's own picture; P9 has the
  drawable's pixels only.
- **A real device loss.** The injection marks the device lost; Metal's own work
  still completes, which makes the drain easy. What a layer does when its
  device really resets is unknown.
- **Two different GPUs.** "A new device" was a new RHI device over the same
  `MTLDevice`, as Apple silicon has one.
- **A rejected submission.** P1's `submit` has no path that rejects one, so
  that row is by design, not by test.
- **The thread-safety of the layer's setters against a `nextDrawable` in progress.** P9
  does this on a resize and had no fault, but Apple's pages do not
  promise it. An implementation can avoid the question by setting the size
  only while no request is outstanding, at the price of a late resize.
- **A display change, HDR and colour spaces, and [`CAMetalDisplayLink`][link]**,
  which delivers drawables by callback and might replace the helper thread.

<!-- References -->

[core-api]: https://developer.apple.com/documentation/metal/understanding-the-metal-4-core-api
[remove-set]: https://developer.apple.com/documentation/metal/mtl4commandqueue/removeresidencyset(_:)
[next]: https://developer.apple.com/documentation/quartzcore/cametallayer/nextdrawable()
[allows]: https://developer.apple.com/documentation/quartzcore/cametallayer/allowsnextdrawabletimeout
[count]: https://developer.apple.com/documentation/quartzcore/cametallayer/maximumdrawablecount
[sync]: https://developer.apple.com/documentation/quartzcore/cametallayer/displaysyncenabled
[signal]: https://developer.apple.com/documentation/metal/mtl4commandqueue/signaldrawable(_:)
[ptime]: https://developer.apple.com/documentation/metal/mtldrawable/presentedtime
[link]: https://developer.apple.com/documentation/quartzcore/cametaldisplaylink
[threads]: https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/Multithreading/ThreadSafetySummary/ThreadSafetySummary.html
