# P6: presentation, device loss and join-on-cancel

Prototype P6 of the [RHI prototypes](../README.md). It covers what Sebastian
Aaltonen's [No Graphics API][nga] post leaves out, on
[P1's D port](../p1-nga-port/) and on Linux with sparkles' own window system.
The three parts are putting frames on screen, losing the device, and
cancelling work whose memory the caller wants back.

**The questions:**

1. What shape should presentation take in a timeline-only RHI, given that
   `sparkles:vulkan-wsi` already handles Wayland, X11, pre-rotation, present
   wait and swapchain retirement?
2. Can device loss be an error value on a `nothrow @nogc` path, and what must
   an application rebuild after one?
3. What must the RHI give `sparkles:image` so that a cancelled submission
   joins before its memory is freed, and how long does the join take?

## The answer in brief

- **Presentation is a layer beside the device, not a device feature.** The
  original puts the window in `DeviceDesc.window` and the swapchain inside
  the device. A faithful port cannot present on Wayland at all, because a
  Wayland surface reports `currentExtent` = 0xFFFFFFFF and the original's
  `recreate_swapchain` returns `unsupported` for that. P6 instead makes a
  device able to present (`DeviceDesc.presentation`) and attaches windows to
  it later. A `Presenter` (`nga.present`) builds on `sparkles:vulkan-wsi`'s
  surface creation and its `Swapchain`, and hands the swapchain images to the
  application as ordinary RHI `RenderView`s and `Texture`s. A window outlives
  a lost device, and one device can serve several windows.
- **The public API stays timeline-only.** The binary semaphores Vulkan's WSI
  requires live in internal _presentation contexts_. `Presenter.present`
  adds them to the application's own submission, beside its timeline
  completion point, through one new core hook (`submitExtended`). A context is
  reused once its submission's timeline point is reached and its present
  fence (`VK_KHR_swapchain_maintenance1`) has signalled. An old swapchain is
  destroyed as soon as no pending present names its generation, so a resize
  never waits for the frames in flight.
- **It presents correctly on X11 and Wayland, with lavapipe and with the RX
  9070 XT.** Every frame is read back from the swapchain image itself and
  checked: 2,932 frames in total, with no mismatch. The last frame of each run
  is also compared with the compositor's own screen and matches pixel for
  pixel, on Xvfb, on Weston (software) and on headless Weston fed by RADV.
  Resizes (driver- and window-driven), zero-extent windows, an sRGB storage
  format and a device loss in mid-run all work. The validation layer, with
  synchronization validation, reports nothing; a deliberately wrong present
  layout makes it report the expected VUID.
- **Device loss is a value, and recovery means rebuilding everything, which
  takes about 20 ms.** `submit`, `waitTimeline` (now with a timeout),
  `queryTimeline`, `waitIdle`, `acquire` and `present` all return
  `deviceLost`, the lost state is sticky, and none of them asks the driver
  again. `deviceGeneration` numbers devices, so a cache can tell in O(1) that
  its handles belong to a dead one. With a loss injected into a presenting
  application, tearing down and rebuilding the device, the presenter and the
  scene took 17–19 ms, and the next frame was on screen 20–27 ms after the
  loss. Device creation dominates that time: heaps and PSOs cost under 1 ms on a
  quiet host, and under 4 ms on a busy one.
- **A cancel joins at submission granularity, and only chunking makes that
  granularity small.** A join on a point already reached costs 2 µs on RADV
  and under 1 µs on lavapipe. A 50 ms job submitted in one piece joins after
  whatever is left of it (up to 46 ms). The same work split into
  submissions of about 1 ms (1.2 ms on RADV, 1.6 ms on lavapipe), two in
  flight, joined in a median of 2.08 ms and at most 2.15 ms over 30 trials
  on RADV (lavapipe: 2.27 ms, at most 3.16 ms), at a throughput cost of 5 %
  (RADV) or 56 % (lavapipe). A cancel
  word that the shader polls stops the job within 0.1 ms on lavapipe. On RADV
  the shader never saw it, because the model's only CPU-visible memory is
  device-local ReBAR VRAM, which the GPU caches. On a lost device the join
  returns `deviceLost` and holds the releases; the caller drains the device
  with `waitIdle`, which now returns only once nothing runs, and then runs
  them with `releaseAfterDrain`.

## What was built

| File                                  | Lines | What                                                                                                                                                                                                                                                                                                                                                                      |
| ------------------------------------- | ----: | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `../p1-nga-port/src/nga/…` (P6 parts) |  +284 | `DeviceDesc.presentation`: the surface extensions of every window system the loader has, plus `VK_KHR_swapchain`, maintenance1 and present id/wait (`createDevice`). Loss as a value in `submit`, `waitTimeline` (with a timeout), `queryTimeline` and `waitIdle`. `deviceLost`, `deviceGeneration`, `injectDeviceLoss` and `submitExtended`. Each change is marked "P6". |
| `src/nga/present.d`                   |   871 | `Presenter`: a surface from `sparkles:wsi` handles, `sparkles:vulkan-wsi`'s `Swapchain` through a `WsiContext` adapter, presentation contexts, image views as RHI handles, retirement by present fences and generations, present ids and `waitPresented`, and the Wayland display borrow.                                                                                 |
| `src/nga/retire.d`                    |   175 | `RetireQueue`: releases that run once their timeline point is reached, in the order retired, a `join` (wait, then collect) that returns loss as a value, and the hold-until-drained rule for a lost device. `nothrow @nogc`.                                                                                                                                              |
| `src/app.d`                           |  1312 | `p6 present` (a window drawing P1's instanced quads, with every frame read back), `p6 loss` (35 headless checks, 9 of them the retire queue on fake timelines and 5 the presenter's room for retired images, and the cost of rebuilding), `p6 cancel` (join latency), and the screenshot tools `xwd2png` and `compare`.                                                   |
| `shaders/burn.slang`                  |    23 | A compute job of any length, which can poll a cancel word. It is compiled with P1's exact `slangc` flags (`shaders/build.sh`).                                                                                                                                                                                                                                            |
| `run.sh`                              |   104 | Each scenario, under Xvfb, Weston-in-Xvfb or headless Weston, with the screenshot comparisons.                                                                                                                                                                                                                                                                            |
| `results/`                            |       | Raw output of every run (`*.txt`, the cancel trials as `*.tsv`), the validation runs and a few screenshots with their readbacks.                                                                                                                                                                                                                                          |

### Why a layer, and why on `sparkles:vulkan-wsi`

The two options were porting the original's API (`DeviceDesc.window`,
`acquire`, `submit_and_present`, `set_swapchain_format`,
`get_drawable_extent`) or building a separate layer. The layer is better for
four reasons, all of them observed here:

1. **The original's swapchain policy is Win32's.** It sizes the swapchain
   from `currentExtent`, refuses the 0xFFFFFFFF sentinel and supports only
   FIFO. Every Wayland run here reported 0xFFFFFFFF (see the line
   `surface currentExtent` in `results/wayland-*.txt`). `sparkles:vulkan-wsi`'s
   `chooseExtent` takes the window's pixels there, and it also handles
   pre-rotation, alpha, present-mode switching and present ids. Rewriting all
   of that inside the RHI would duplicate a library sparkles already ships.
2. **Device loss must not take the presentation with it.** The original
   keeps the swapchain as device state, so it is destroyed with the device,
   which recovering from a loss requires destroying, while the
   application's window, which must outlive the device, stays. In P6 the
   window, its `sparkles:wsi` state and the event loop live on, and only
   the surface, swapchain and device are made again.
3. **One device, several windows.** `DeviceCaps` already says that queue zero
   presents. A presenter checks that for its own surface
   (`vkGetPhysicalDeviceSurfaceSupportKHR`) and refuses the window otherwise.
4. **The core stays headless-first.** Presentation needs exactly one core
   hook, a submission that carries extra binary waits and signals and an
   epilogue buffer (`submitExtended`). Everything else is a client of the
   public API plus `nga.vulkan.state`.

What `sparkles:vulkan-wsi` could not supply as it stands:
`Swapchain.create` picks the surface format itself (UNORM), so an sRGB
format costs one extra `recreate`. `Swapchain.present` chains no present
fence, so the presenter calls `vkQueuePresentKHR` itself (35 lines).
`FrameSync`'s fences and per-image semaphores are replaced by timeline
points and present fences.

### How a frame goes

```d
auto commands = beginCommands(pool);
auto got = presenter.acquire(commands, window.physicalSize, io);   // records UNDEFINED → GENERAL
if (got.status == PresentStatus.paused) …                         // zero-size window: draw nothing
if (got.status == PresentStatus.deviceLost) …                     // rebuild everything
beginRenderPass(commands, RenderingDesc(colors: [ColorAttachment(got.frame.view, LoadOp.clear)]));
…
endRenderPass(commands);
copyTextureToMemory(commands, got.frame.texture, gpuRange(readback)); // the image is a Texture too
endCommands(commands);
++value;
presenter.present(SubmitDesc(commands: [commands], completion: TimelinePoint(timeline, value)), io, id);
presenter.waitPresented(id - 1, 100_000_000, io);                  // pacing: one frame queued
```

Inside `present`, the context's acquire semaphore is waited on and its
rendered semaphore signalled in the same batch as the application's buffers.
An internal epilogue buffer then transitions the image to `PRESENT_SRC`. The
present carries the context's fence and, where the device offers it, a
present id. The application sees only the timeline point it supplied, and the
presenter uses that same point to know when the acquire semaphore is free
again.

## What is out of scope

- **P2's painter frames.** P1's instanced quads are presented instead (48
  quads, with colours that change every frame, so that each frame can be
  checked). P2's painter owns its device and draws into a target of its own.
  Presenting its frames needs only that the painter accept a `RenderView`,
  but it would also bring `sparkles:ui` into this build.
- **A swapchain without maintenance1.** The presenter refuses such a device.
  The fallback would be per-image rendered semaphores, retired by
  reacquisition, as `sparkles:vulkan-wsi`'s `FrameSync` does it.
- **HDR colour spaces** (`set_swapchain_format`'s `extended_srgb_linear`),
  `VK_EXT_present_timing`, AppKit, Android and Win32 surfaces, a lost
  surface and several windows. The code has paths for the lost surface and
  the window systems, but none was run.
- **A real device loss.** A hang on the RX 9070 XT would reset the GPU under
  the user's locked desktop session, so it was not attempted. Every loss
  here is injected (Open problems).

## How to run

From this directory, inside the repository's dev shell (`ldc2`, `slangc`,
`weston`, `xvfb-run`, the validation layer). The driver is always chosen with
`VK_DRIVER_FILES`, from Mesa 26.2.5 in the pinned nixpkgs. Nothing runs on
the user's own session.

```bash
./run.sh build              # dub build -b run (LDC, optimized, assertions live)
./run.sh x11                # Xvfb + lavapipe: 5 scenarios, each frame read back, the last compared with Xvfb's screen
./run.sh wayland lvp        # Weston (X11 backend) inside Xvfb + lavapipe
./run.sh wayland radv       # headless Weston (GL renderer on a render node) + RADV
./run.sh wayland-mailbox-repeat   # the lavapipe Weston run 5 times (P6_MODE=immediate …)
./run.sh loss radv          # loss as a value, rebuild costs (lvp the same)
./run.sh cancel radv        # join latency, 30 trials per strategy (lvp the same)
shaders/build.sh            # the burn shader's SPIR-V
P6_TRACE=1 build/p6 present …   # each acquire and present on stderr
```

The validation runs add `VK_INSTANCE_LAYERS=VK_LAYER_KHRONOS_validation` with
`VK_KHRONOS_VALIDATION_VALIDATE_SYNC=1`, as P1's `run.sh --validate` does.
`P6_BREAK_PRESENT_LAYOUT=1` presents in `GENERAL`, the positive control.

## Results

AMD Ryzen 9 7940HX, RX 9070 XT, Mesa 26.2.5 (RADV, lavapipe), Weston 16.0.0,
LDC 1.43.0, December 14, 2026. The screen was locked, so RADV presented to a
headless Weston whose GL renderer ran on the integrated Radeon 610M, with
frames crossing GPUs as dmabufs. That proves correctness but says nothing
about pacing on a real display.

### Presentation

Every run reads every frame back from the swapchain image and checks 49
pixels against the expected colours (48 quad centres and the clear colour,
with the sRGB encoding where the format has it). The last frame of each run is
then searched for on the compositor's screen and compared pixel for pixel.

| Run (`results/…`)                                     | Frames (+ held) | Checked | Wrong | Screen match       | Swapchains (made / reaped) | Out of date (acquire / present) |
| ----------------------------------------------------- | --------------: | ------: | ----: | ------------------ | -------------------------- | ------------------------------- |
| `x11-lvp-unorm`, Xvfb, `bgra8Unorm`                   |             240 |     240 |     0 | 256 000 of 256 000 | 1 / 0                      | 0 / 0                           |
| `x11-lvp-srgb`, `bgra8Srgb`                           |             240 |     240 |     0 | 256 000 of 256 000 | 1 / 0                      | 0 / 0                           |
| `x11-lvp-resize`, size every 30 frames, by the window |             300 |     300 |     0 | 416 000 of 416 000 | 10 / 9                     | 0 / 0                           |
| `x11-lvp-resize-driver`, the same, by the driver      |             300 |     300 |     0 | 416 000 of 416 000 | 10 / 9                     | 2 / 7                           |
| `x11-lvp-zero-loss`, 5 zero-size frames, loss at 200  |             300 |     292 |     0 | 256 000 of 256 000 | 2 / 0                      | 0 / 0                           |
| `wayland-lvp-mailbox`, Weston in Xvfb                 |       240 + 179 |     419 |     0 | 256 000 of 256 000 | 1 / 0                      | 0 / 0                           |
| `wayland-lvp-resize-loss`, maximize every 60, loss    |       300 + 179 |     471 |     0 | 256 000 of 256 000 | 6 / 4                      | 0 / 0                           |
| `wayland-radv-mailbox`, headless Weston, RX 9070 XT   |        240 + 60 |     300 |     0 | 256 000 of 256 000 | 1 / 0                      | 0 / 0                           |
| `wayland-radv-resize-loss`                            |        300 + 60 |     352 |     0 | 256 000 of 256 000 | 6 / 4                      | 0 / 0                           |
| `wayland-lvp-fifo`, `wayland-radv-fifo`               |           11, 7 |   11, 7 |     0 | (stalled)          | 1 / 0                      | 0 / 0                           |

On Weston, the last frame is presented again every 16 ms for 3 s (the
"held" frames). The screenshot is taken 2 s into that hold, because
Weston inside Xvfb shows a burst of frames up to 1.5 s late (What was
surprising). Five repeats of the lavapipe mailbox run all matched
(`wayland-lvp-mailbox-repeat.txt`).

Runs with a loss check 292 of 300 frames. The frames in flight at the loss
die with the device, and five zero-size frames were never drawn. A resize
driven by the window rebuilds before the driver notices. Left to the driver,
lavapipe's X11 path answers a resize with `VK_ERROR_OUT_OF_DATE_KHR` from the
present, never with `VK_SUBOPTIMAL_KHR`. Every old swapchain was destroyed
once its presents' fences had signalled, without waiting for any frame. The
reap count trails the make count by one, the live swapchain.

**Zero extent.** A zero-size window returns `paused` and touches nothing. The
next acquire at a non-zero size draws again. The surface cannot report this
on Wayland, because it never has a size of its own, so the window system
must supply it.

**Pacing.** On RADV, `waitPresented(id − 1)` returned in a median 3 µs,
because headless Weston repaints every 34 ms, slower than the frames come.
Lavapipe offers no present wait. FIFO on both Westons stalls after 7–11
presents (What was surprising). The runs therefore use mailbox, as
`sparkles:ui-app`'s loop does on Wayland.

**Validation.** Three runs reported nothing: X11 on lavapipe (resize driven
by the driver, zero extent, a loss, sRGB), Wayland on RADV (resize, zero
extent, loss, present wait) and `p6 loss` on both drivers
(`results/validation-*.txt`). The positive control produced
`VUID-VkPresentInfoKHR-pImageIndices-01430` (`validation-x11-lvp-control.txt`).

### Device loss

`p6 loss` runs 35 checks, all passing on both drivers (`results/loss-*.txt`).
The first 9 drive a `RetireQueue` through fake timelines whose queries fail,
or move, on demand. A failed query on a second timeline, `driverError` or
`deviceLost`, must leave the queue without the release already run on the
first, so no later collection or drain runs it again. On one timeline
releases run in the order of their points, even when another timeline's
entries sit between them and the timeline moves during the collection:
the queue asks each timeline once per collection. Two timelines due in one
collection run in the order retired, the only order the queue can observe.
The next 5 drive `makeRoom`, the presenter's guard before a rebuild retires
the current swapchain images into a full array: a failed wait for the
presents or a failed collection is returned, and nothing is appended. The
rest run on a real device: before the loss, a query returns the value
reached and a bounded wait for a point nothing signals returns `timeout`;
then a loss is injected, and the checks after it include a `waitIdle` whose wait
fails (`injectWaitIdleFailures`): on the lost device it reports
`outOfMemory`, not `deviceLost`, because only the driver's own success or
loss establishes the drain. Its timings (2026-12-17, on a host
shared with other builds; the first device creation and the destroy vary
the most from run to run):

| Step                                                                                      |    RADV | lavapipe |
| ----------------------------------------------------------------------------------------- | ------: | -------: |
| `createDevice`, the first in the process                                                  | 22.0 ms |  38.2 ms |
| destroying the lost device and its objects                                                |  4.8 ms |   1.2 ms |
| `createDevice` again                                                                      |  8.5 ms |  11.7 ms |
| P2's painter heaps: 512 MiB texture heap, 4096 + 2 descriptor slots, 165 MiB of GPU heaps | 0.12 ms |  0.04 ms |
| P2's four PSOs (RADV's on-disk shader cache is warm)                                      | 1.64 ms |  1.16 ms |
| `waitIdle` on the lost device, with a 193 / 194 ms job running                            |  193 ms |   184 ms |

During presentation, with a loss injected at frame 200, tearing down and
rebuilding the device, the presenter (a new surface) and the scene took
16.9 ms (X11, lavapipe), 19.1 ms (Wayland, lavapipe) and 17.5 ms (Wayland,
RADV). The next frame was presented 22.5, 27.1 and 20.3 ms after the loss.
Heaps are allocated lazily, so the 0.1 ms they take here is not the cost of
filling them again.

The presenter reports a loss as the submit and the waits do. With the device
marked lost between an acquire and its present (`./run.sh x11-present-loss`,
`results/x11-lvp-present-loss.txt`), the present returns `deviceLost`
without recording its epilogue, and the next acquire returns `deviceLost`.
`waitPresented` is checked the same way where the driver offers present wait,
which lavapipe does not. A present fence whose status query reports the loss
makes the next acquire return `deviceLost` too; no injection reaches that
query, because an injected loss is seen first by the sticky state.

### Join-on-cancel

A compute job of about 50 ms, 16,384 threads, on a GPU warmed up for 1 s.
Each trial cancels at a uniform random time between 5 % and 90 % of the job
and measures from the cancel to the return of the join. There are 30 trials
per strategy (`results/cancel-*.txt`, the trials in `*.tsv`).

| Strategy                                                |     RADV: join median / max | uncancelled job | lavapipe: join median / max | uncancelled job |
| ------------------------------------------------------- | --------------------------: | --------------: | --------------------------: | --------------: |
| join on a point already reached (2,000 calls)           |            0.002 / 0.044 ms |                 |          < 0.001 / 0.001 ms |                 |
| one submission                                          |              24.7 / 46.6 ms |         49.7 ms |              25.3 / 46.3 ms |         49.3 ms |
| 1 ms submissions, two in flight                         |              2.08 / 2.15 ms |  52.3 ms (+5 %) |              2.27 / 3.16 ms | 77.2 ms (+56 %) |
| one submission polling a cancel word every 1,024 rounds | 23.0 / 45.2 ms (never seen) |         48.1 ms |            0.061 / 0.105 ms |         49.4 ms |

## What was surprising

- **The original cannot present on Wayland, even after a port.** Every
  Wayland surface here reported `currentExtent` 0xFFFFFFFF, which the
  original refuses with `unsupported`. Its `get_drawable_extent` reports an
  error and returns zero for the same reason, so a Wayland window also looks
  minimised forever.
- **FIFO stalls on Weston 16, with both drivers, after 7–11 presents.**
  This happens on headless Weston (pixman or GL) and on Weston's X11 backend
  inside Xvfb, with lavapipe and with RADV. The acquire waits for an image
  the compositor never releases. The window also receives only 2–3 frame
  callbacks in a FIFO run, against about 60 a second in a mailbox run. So
  Weston stops repainting the surface once Mesa's commits carry FIFO
  barriers, which looks like a compositor-side deadlock.
  `sparkles:vulkan-wsi`'s own Wayland triangle stalls the same way with
  `--present-mode fifo`, so the cause is not the presenter. Holding the
  display borrow across the whole frame does not help. Mailbox and
  immediate run fine, and `sparkles:ui-app` uses mailbox on Wayland and
  paces by frame callbacks.
- **Mailbox did not drop frames on Weston inside Xvfb.** After a burst of
  240 frames drawn in 0.15 s, a screenshot half a second later showed frame 153. In one traced run, the screen showed frame 223 0.3 s into the hold and
  frame 239 a second in. The frames queued somewhere between Mesa's
  `wl_shm` path and Weston's X11 backend. A screenshot taken too early fails
  the comparison, which is how this was found.
- **On Wayland a present wait hangs forever without the display borrow.**
  `vkWaitForPresentKHR` reads the display to learn of presentation feedback,
  and `sparkles:wsi` holds a prepared read between turns of its loop. The
  first `--pace wait` run on RADV hung on its first wait. Every
  window-system entry point needs the borrow, the present wait included.
- **The cancel word never reached the shader on RADV.** The model's
  `cpuVisible` memory is device-local, host-visible and coherent (ReBAR
  VRAM). The host's writes reach VRAM, but the GPU's L2 cache keeps serving
  the line the shader's atomic already loaded. The original even forbids the
  AMD device-uncached memory types that would fix this. Vulkan promises
  host writes to the device only at a submission, so a cancel word works on
  lavapipe by accident.
- **A cold GPU runs at half speed.** Calibrated on an idle RX 9070 XT, the
  "50 ms" job took 23 ms once the clocks rose, and the first cancel table
  measured nothing. Calibrating after a second of warm-up fixed it.
- **Lavapipe crashes on a dispatch with no PSO bound** (a null pointer in
  `llvmpipe_launch_grid`). The bug was in P6's own code, and the validation
  layer was off. It is one more check for the RHI debug mode that P3
  recommends.
- **`waitIdle` on a lost device must still drain.** P6 first made it return
  `deviceLost` at once, as the other calls do. A teardown after that would
  have freed a heap that a 200 ms job, still running on the real device under
  the injected loss, was reading. Draining costs nothing on a real loss,
  where the kernel has already stopped the context, though that was not run
  here.
- **An optimized build failed to link** against `sparkles:wsi`'s library. A
  `std.sumtype.match` instance was inlined into P6 but never emitted by the
  library. Passing `-enable-cross-module-inlining=false` fixed it (`dub.sdl`).

## Findings for the RHI spec

1. **A presenter is its own object, attached to a device that can present.**
   `createDevice` enables presentation; a presenter takes a
   `sparkles:wsi` window's native handles and fails with `unsupported` when
   queue zero cannot present to it. The device never owns a window.
2. **Swapchain images are ordinary handles, valid for one swapchain
   generation.** An acquire returns a `RenderView`, a `Texture`, the extent,
   the format and the generation. A frame can be drawn, copied and read back
   like any other target, because the images are created with
   `TRANSFER_SRC` where the surface allows it.
3. **Timeline-only works if the frame's submission goes through the
   presenter.** The acquire and rendered semaphores have to join the batch
   that draws the frame. The core therefore needs one internal hook, a
   submission with extra binary waits and signals and an epilogue
   (`submitExtended`), and the public API gains only
   `present(SubmitDesc)`.
4. **Require swapchain maintenance1.** Its present fences let the presenter
   reuse contexts and retire swapchains by proof, with no device-wide wait.
   The retirement rule is the original's, keyed to the application's own
   timeline points instead of an internal timeline of its own. A
   resize-heavy run made 10 swapchains and reaped 9 with zero waits.
5. **The window decides the extent and the pause.** The extent comes from
   the window system's pixel size where the surface has none, and a zero
   size is `paused`. `get_drawable_extent` and `set_swapchain_format` become
   presenter parameters: the window's size per acquire, and the format and
   present mode at creation.
6. **On Wayland, every call that may touch the display borrows it**: surface
   creation, swapchain creation, acquire, present, present wait and
   destruction. The presenter takes the borrow as an `Io` argument, by
   introspection, as `sparkles:vulkan-wsi`'s presenter does.
7. **Device loss is an error value on every call that can see it**:
   `submit`, `waitTimeline` (which needs a timeout), `queryTimeline`,
   `waitIdle`, `acquire` and `present`, all `nothrow`, and all but `acquire`
   `@nogc` (its swapchain rebuild allocates; `app.d` checks this at compile
   time). The lost state
   is sticky, and the driver is not called again, except by `waitIdle`. The
   RHI must also offer a loss-injection hook, because no software driver
   loses a device on demand.
8. **After a loss the application rebuilds everything, and the RHI can only
   make that cheap and detectable.** It does so with `deviceGeneration`
   (sparkles' `Canvas.generation()` one level down) and with presenters that
   survive as windows. Device creation is the cost; heaps and PSOs take under
   1 ms with a warm shader cache on a quiet host, and under 4 ms on a busy
   one.
9. **Cancelling means joining at a timeline point.** The RHI provides a
   point per submission and a `RetireQueue` whose `join` waits for the point
   and then runs the releases. The cancel granularity is the submission, so
   `sparkles:image` must split long passes into chunks of about 1 ms to get a
   join of a few milliseconds, which costs 5 % on RADV.
10. **A lost device's join is the caller's `waitIdle`, and it drains.** The
    join returns `deviceLost` and holds the releases; the caller calls
    `waitIdle`, then `releaseAfterDrain`. Only then may memory a submission
    read be freed.
    Whether the spec guarantees that a lost device stops touching memory,
    which matters for host memory imported without a copy, is open.
11. **No in-shader cancel without memory the GPU reads uncached.** If the
    spec wants cooperative cancellation, it needs a memory type outside the
    current three (AMD device-uncached, or host-cached system memory with an
    explicit visibility rule), or else submission-level chunking only.

## Open problems

- **Destroying before the drain.** After a loss, `p6 loss` destroys its
  objects only once `waitIdle` has returned. P1's destroy calls
  (`destroyGpuHeap`, `destroyTexture` and the rest) release the native
  object and its memory at once, whatever the loss state, so a program that
  destroys between the loss and the drain frees memory a still-running
  submission may read. Deferring the native release on a lost device to the
  drain, as the spec's RHQ8 asks, is not implemented or tested.

- **A real GPU hang.** The obvious test, an infinite-loop shader run into
  amdgpu's job timeout, resets the GPU that also drives the user's (locked)
  desktop session. It was not attempted. pc2-local's RX Vega, without a
  session, is the safe place for it, with `amdgpu.lockup_timeout` checked
  first.
- **FIFO on Weston.** The frame callbacks stop, but why Weston stops
  repainting is unconfirmed. It needs a Weston debug-scope trace of the
  fifo-v1 barriers, and a run on a real compositor session, where sparkles
  measured FIFO at 16–17 ms per frame on RADV.
- **Pacing on a real display.** The RADV numbers come from a headless
  Weston that composites on another GPU. Present-wait latency against a real
  vblank, mailbox against FIFO, and frame callbacks against present wait all
  need a compositor session.
- **P2's frames on screen**, which needs the painter to accept a
  `RenderView` (out of scope above).
- **The maintenance1 fallback**, for the Adreno 660 and MoltenVK targets the
  plan defers.
- **`Swapchain` in `sparkles:vulkan-wsi`** allocates on the GC and reports
  errors as strings. The presenter's rebuild path is therefore `nothrow` but
  not `@nogc`. A `@nogc` swapchain that takes the format as a parameter and
  can chain a present fence would let the presenter reuse more of it.

<!-- References -->

[nga]: https://github.com/sebbbi/NoGraphicsAPI/tree/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89
