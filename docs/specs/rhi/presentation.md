---
status: draft
owner: sparkles:rhi
reviewed: 2027-01-02
---

# `sparkles:rhi` — Presentation

## Introduction

Putting frames in a window means a swapchain: a ring of images the window
system shows in turn, with binary semaphores that Vulkan requires and the
rest of this API does not have. The window system also decides things the
device cannot: on Wayland the surface has no size of its own, a minimised
window has none at all, and every call that may touch the display must hold
the application's display connection.

The library keeps all of that out of the device. A
[presenter](../../glossary.md#presenter) is a separate object that attaches
one `sparkles:wsi` window to a device able to present, and builds on
`sparkles:vulkan-wsi`'s surfaces and swapchain. It hands swapchain images to
the program as ordinary textures and render views, joins the binary
semaphores to the program's own submission, and outlives a lost device.
Headless programs link none of it, since it is a package of its own,
`sparkles:rhi-present`.

Metal 4 has no swapchain. The window's `CAMetalLayer` hands out _drawables_,
each a texture that goes back to the layer once nobody holds it, and has
neither present fences nor binary semaphores. So each requirement below says
first what holds on every backend, and then, under _On Vulkan_ and _On Metal_,
what each adds; a clause under one of them does not bind the other. A program
written to the first parts alone runs on both. The result types are one set
on every backend, and RHW2 and RHW9 name the values Metal never returns. The
Metal part comes from prototype P9, which never had a window anyone could see
([limits of the evidence](./testing.md#_5-limits-of-the-evidence)).

## Requirements

**RHW1: A presenter per window.** A device created with presentation
enabled **must** accept presenters, one per window, created from the
window's native handles. Creation **must** fail with `unsupported` when the
device cannot present to the window, and **must** name a missing predicate to
the diagnostic callback. Creating a presenter for a window
that still has a presenter, attached, detached, parked or retained (RHW7),
**must** fail with `invalidArgument` before any native call, and the debug
mode reports it. A device **must** never own a window.

A window here is the native one, which lives as long as `sparkles:wsi`'s and
is known by the identity in its handles, which `sparkles:wsi` never gives out
twice ([RHI-D292](./decisions.md#rhi-d292-a-claim-is-on-the-native-window)).
An Android window is not such a one and is
[RHW10's](#presentation-on-android). A creation that is given one, in a build
without RHW10, **must** return `unsupported`, as for a window the device
cannot present to, after RHW6's checks and before every other, with no native
call and no claim, and name the window system to the diagnostic callback; it
is no programmer error
([RHI-D295](./decisions.md#rhi-d295-android-is-a-slice-of-its-own)).

An _attempt_ is a creation or a reattachment (RHW7), each from its first
native creation on, or, on Vulkan, a whole rebuild, its reservations included
(step 6 of RHW2's acquire). At its end, whether it
has made
everything or failed, it **must** read the loss mark of the device it makes
the presenter on. With a loss found it has failed with `deviceLost`, whatever
else it met, and the reading itself owes no report but RHG1's; with none, what
it made is the presenter's from that reading on,
and a later loss is one of a presenter's device like any other. An attempt
that fails **must** release at once, in its own call, every object it made, on
a device marked lost or quarantined meanwhile too: no acquisition and no
submission has named one. What the presenter had before the attempt keeps the
rules of RHW5 and RHW7
([RHI-D192](./decisions.md#rhi-d192-an-attempt-releases-what-nobody-used)).

_On Vulkan_, the predicates are these. A presenter **must** fail with
`unsupported` when
queue zero cannot present to the window's surface, when the surface offers
none of the formats named below, when no complete pair
of maintenance extensions is present — `VK_KHR_swapchain_maintenance1` on
the device with `VK_KHR_surface_maintenance1` on the instance, or the
predecessors `VK_EXT_swapchain_maintenance1` with
`VK_EXT_surface_maintenance1` — whose present fences, image release and
per-mode image counts RHW2 and RHW5 need, when the device was created without
the swapchain maintenance feature enabled, or when the instance lacks
`VK_KHR_get_surface_capabilities2`, which RHW2's image count needs; it
**must** use one complete pair, never a mix.

Of `bgra8Unorm`, `rgba8Unorm`, `bgra8Srgb` and `rgba8Srgb`, in this order, the
presenter **must** take the first that the surface offers with the colour
space `VK_COLOR_SPACE_SRGB_NONLINEAR_KHR`, whatever order the surface lists
them in ([RHI-D191](./decisions.md#rhi-d191-one-format-and-one-image-count)).

Every other failure of a native call that makes a presenter, in a creation, a
reattachment (RHW7) or a rebuild (RHW5) — the surface's creation, its queries,
the swapchain's creation, and all that step 6 of RHW2's acquire makes after it
— **must** give, with a report to the diagnostic callback
([RHI-D185](./decisions.md#rhi-d185-a-busy-window-costs-no-device)):

| The native result                   | The call returns                                                                                                            |
| ----------------------------------- | --------------------------------------------------------------------------------------------------------------------------- |
| a memory failure                    | `outOfMemory`                                                                                                               |
| a lost surface                      | surface lost                                                                                                                |
| `VK_ERROR_NATIVE_WINDOW_IN_USE_KHR` | `invalidArgument` from a creation or a reattachment; surface lost from a rebuild (RHW5); the device stays live in each case |
| a device loss, and any other        | `deviceLost`, the device the presenter was being made on marked lost                                                        |

An attempt that fails **must** leave every other presenter as it was, but that
a loss ends their leases too.

_On Metal_, a presenter is created from the window's `CAMetalLayer`, which it
**must** retain. It **must** fail with `invalidArgument`, the layer
unchanged, when the layer's `device` is already set, since someone else then
draws into it. It sets the layer's device, and only then asks the layer for
its residency set, which belongs to that device, and adds it to queue zero; a
layer that has none for the device is `unsupported`. A queue takes 32
residency sets and [RHB11](./backends.md#_3-metal-4) uses one, so a device has
at most 31 presenters, parked ones included, and one more **must** fail with
`outOfMemory`. Until it releases the layer, the presenter owns its `device`,
`pixelFormat`, `framebufferOnly`, `drawableSize`, `maximumDrawableCount` and
`displaySyncEnabled`, and leaves `allowsNextDrawableTimeout` on and
`presentsWithTransaction` off; the window keeps the others, `contentsScale`
among them, and the program changes none of the presenter's. Any other
creation that fails leaves the layer with no device, as it found it.

**RHW2: Acquire, and the lease.** Acquiring **must** take a timeout and
return a lease: a render view and a texture for the next image of the window,
its extent and format, the generation, an acquisition serial and
whether the image is suboptimal; or `paused` when the size passed has no area,
whatever the surface reports, having made no native call. Every other result
acquires nothing:
`timeout`; `invalidArgument` for an extent the window system does not take;
out of date, surface lost, or `unsupported` for a surface that no longer
offers what creation found (RHW5), which only Vulkan returns; `outOfMemory`;
or `deviceLost`. A _generation_ is one configuration of the window's images,
and
a new extent starts another (RHW5).

The timeout is one budget for the waits the whole call requests, each asking
for at most what the earlier ones left. With zero, or a negative one, the
acquire **must not** wait: it grants a lease if an image is ready and returns
`timeout` otherwise.
The longest timeout (`Duration.max`) waits without limit and **must not**
return `timeout` because a sum or a conversion wrapped (RHI-D93, RHI-D99). The
budget bounds what the call asks to wait, not the time it takes: a wait
**may** be rounded up, so the elapsed time can pass the timeout, and a
test records it apart. When the program's own leases alone leave no image to
give, the acquire **must** return `timeout` at once.

A lease's handles **must** be usable as a colour target, and as a copy source
if the presenter was created to allow that, which fails with `unsupported`
where the window system does not; they have no other usage, a further render
view of the texture is null, and the program destroys neither. A lease's
texture
starts initialized, its contents unspecified: the program records no
`initializeTexture` for it, which
[RHM8](./memory.md#_2-texture-heaps-and-placement) requires for every other
texture. The presenter **must** order every earlier use of that image, an
earlier lease's, its own and the window system's, before the lease's first
access, with the writes among them visible to it, so the program waits for
none of them. Commands that use one lease are ordered by the program's
barriers as on any texture, a pass that writes it before a copy that reads it
among them ([RHI-D137](./decisions.md#rhi-d137-a-lease-starts-initialized)).
The handles **must** be
used only by the submission that presents that lease, and by nothing recorded
for a later one: a `submit`, or another lease's present, of a command buffer
that holds a live lease's handle is a programmer error the debug mode **must**
report. Recording or submitting a
handle of a lease that ended on a live device is a programmer error the debug
mode **must** report when it sees that use, in the order given below, even
when a later acquire returns the same image; a copy of a handle the program
merely keeps is no use. Without the debug mode nothing is promised of that
use, as of a destroyed object's handle
([RHG1](./SPEC.md#_4-requirements-that-span-the-topics)). A lease **may** be
discarded unpresented, as RHW9
says. A present or a discard given a lease that has ended, was never granted,
or is another presenter's, **must** do nothing in any build and return
`invalidArgument`;
the debug mode reports it once, after the checks of steps 1 and 2 below and
before any of a present's command buffers
([RHI-D187](./decisions.md#rhi-d187-what-the-presenter-s-table-of-states-left-open)).

A lease ends when a submission that presents it is accepted, when it is
discarded, by the program or by the presenter's destruction, or when its
device is lost. A command buffer that holds one of its handles **may** be open
then, on another thread too, but the program **must** order each recording
call that names such a handle, or is made on such a command buffer, before or
after every present, discard and destruction that can end the lease; a loss
needs no order
([RHI-D288](./decisions.md#rhi-d288-the-program-orders-a-lease-s-end-with-its-recordings)).
Its end **must** end
the hold that every command buffer not yet accepted has on the lease's handles
([RHG7](./SPEC.md#_4-requirements-that-span-the-topics)), and no other hold:
an accepted submission's stays until it is observed complete, and so does the
recording's on everything else it names. From the lease's end such a command
buffer is good only for ending, if it is still open, and for discarding with
its pool. A pass still open in it counts as closed, a command recorded into it
afterwards **must** be dropped, and ending it **must** return what any `end`
returns: `deviceLost` once a loss has been observed
([RHQ6](./submission.md#_2-device-loss)), otherwise the value saved by a
command that failed ([RHC11](./commands.md#_1-recording)), otherwise success.
None of these **may** make a native call on the command buffer, which Vulkan
makes invalid when the lease's view is destroyed
([RHI-D138](./decisions.md#rhi-d138-no-native-end-for-an-ended-lease-s-recording),
[RHI-D145](./decisions.md#rhi-d145-an-ended-lease-s-recording-ends-like-any-other)).
Only its pool's reset or destruction touches it again. On Metal, whose
allocator serves one open command buffer at a time, that call **must** first
finish the native encoding left open, and only then reuse or release the
allocator.
A call that uses a lease, or such a command buffer, **must** be judged in this
order
([RHI-D151](./decisions.md#rhi-d151-one-order-of-checks-after-a-lease-ends)):

1. A presenter call from the wrong thread is refused (RHW6).
2. A call that begins after a loss of the device it is made on has been
   observed gets no ended-lease
   report, since the loss may have ended the lease before the program could
   know of it: `end`, `submit` and a present return `deviceLost` (RHQ6), and a
   recording call is dropped and makes no report.
3. On a live device, the debug mode reports one ended-lease error at a command
   that names a handle of an ended lease in its arguments, and one at a
   `submit` of a command
   buffer recorded with one, by the lease's serial, even when a later lease
   has the same image
   ([RHI-D130](./decisions.md#rhi-d130-the-end-of-a-lease-ends-its-recordings-holds)).
   The command is dropped before every other check and before any space is
   taken, so it is one error whatever else is wrong with it. The debug mode, which
   alone sees it, also poisons its
   recording with `invalidArgument`, as [RHC11](./commands.md#_1-recording)
   has it, unless the recording is ended or poisoned already or holds the handle
   of an ended lease itself
   ([RHI-D252](./decisions.md#rhi-d252-a-command-that-names-an-ended-lease-poisons)).
4. Every other command recorded into a command buffer that holds the handle of
   an ended lease is dropped before any check of its place, its bindings, its
   arguments or the pool's reservation. It makes no report, saves no failure and uses nothing it names
   (RHG7); what the commands recorded before the lease's end name stays in
   use, but for the lease's handles.

_On Vulkan_, an acquire **must** take these steps in this order, and it ends
at the first that gives it a result
([RHI-D204](./decisions.md#rhi-d204-an-acquire-is-one-list-of-steps)). After
step 1 it returns nothing before a reading of the loss mark made once the
result is known, and a loss found there, or by any reading below, makes the
result `deviceLost`. No reading but those this list names, its own or those of
a rule it refers to, ends an acquire early.

1. _Checks._ RHW6's, with its results. Then a passed size without area is
   `paused`.
2. _Cleanup._ The first three phases of RHW9's cleanup: submissions, points and
   returns. What its waits and those of step 3, all made with no lock held, ask
   for is in the table after this list
   ([RHI-D218](./decisions.md#rhi-d218-a-usable-swapchain-waits-for-no-retired-one)).
   A wait for a point or a present fence that runs out leaves its step due, and
   the cleanup goes on. The first step refused for memory ends the cleanup,
   step 3 included, with `outOfMemory`, and a wait for queue zero's lock that
   runs out ends it with `timeout`, for step 4 to return; what was done stays
   done, and the rest is left to a later call
   ([RHI-D181](./decisions.md#rhi-d181-the-first-refusal-ends-an-acquire-s-cleanup)).
3. _Releases._ RHW9's fourth phase, for every generation that is retired when
   the phase begins, one that step 2 has just retired included, but not one
   that step 6 is still to name: the checks and waits that let it go (RHW5),
   and its release, but for the semaphores and fences the presenter keeps for
   reuse; and that of a lost surface with no generation left. A reading of the
   loss mark comes before each release; one that finds no loss starts it, and
   it then completes, whatever is marked meanwhile
   ([RHQ15](./submission.md#_2-device-loss),
   [RHI-D200](./decisions.md#rhi-d200-a-generation-is-released-whole)). Waits
   and refusals are step 2's.
4. _What is left._ A reading of the loss mark, whatever steps 2 and 3 had to
   do. Then the first of these that holds is the result: surface lost, for a
   surface known to be lost and not yet released
   ([RHI-D160](./decisions.md#rhi-d160-a-lost-surface-comes-before-a-timeout));
   the `outOfMemory` or `timeout` that ended the cleanup; `timeout`, where
   swapchains are left and a creation has named each of them (RHW5).
5. _Choice._ It reads the extent the surface reports, if it has a surface,
   whatever size was passed, by a query that does not name the present mode; a
   failure of that query gives what RHW1 says of one in a rebuild, its report
   included
   ([RHI-D205](./decisions.md#rhi-d205-every-acquire-reads-the-surface-s-extent)).
   A rebuild is needed where the presenter has no surface or no swapchain, or
   where its swapchain is out of date or does not have the image extent (RHW3).
   Otherwise it goes on with step 7.
6. _Rebuild_, an attempt (RHW1), in this order: the surface, if there is none;
   RHW5's checks of it, which give `unsupported`, and only then the image
   counts for its mode; the image extent, a new surface's read here, which
   RHW3 answers with `invalidArgument`; the first reservation (RHW9); the
   swapchain, naming the one it replaces, if there is one, as `oldSwapchain`;
   its images, a view of each, and the pool and command buffers that change
   their layouts; the rest of the reservation; the timeline that the
   presenter's own submissions signal, if it has none on this device; the
   semaphores and fences. A failed native call gives what RHW1's table says,
   and a failed reservation `outOfMemory`. A check **may** have read the
   surface's capabilities before: a new surface's extent is what the query
   made in the extent's own place reports
   ([RHI-D285](./decisions.md#rhi-d285-what-a-presenter-makes-beside-its-swapchain)).
7. _Bound._ If the presenter holds more images of the swapchain now chosen than
   the bound below, the result is `timeout`. An image of a retired generation
   counts only against its own swapchain.
8. _Request._ First it secures a set of semaphores and fence for the cycle,
   with its record, one unused or proven free (RHW5), and makes one where there
   is none
   ([RHI-D217](./decisions.md#rhi-d217-an-acquire-makes-the-set-it-lacks)). A
   failed reservation is `outOfMemory`, and a failed native call gives what
   RHW1 says of one in a rebuild, its report included; either **must** release
   at once, inside the acquire, what was made of that set, on a device marked
   lost or quarantined meanwhile too, since no acquisition and no submission
   has named it
   ([RHI-D221](./decisions.md#rhi-d221-a-set-that-was-not-completed-is-released-at-once)).
   It requests no image, starts no cycle, and leaves the swapchain and the
   older sets as they were. Then the native acquire, in slices of what is left
   of the timeout, with a reading of the loss mark after each. An image gives a
   lease, or, where that reading finds a loss, is never leased and belongs to
   the presenter's native state (RHW7). Without one the result is `timeout`,
   for `VK_NOT_READY` as for `VK_TIMEOUT`; out of date, which retires the
   generation; surface lost, which retires every generation of the surface; or
   `outOfMemory`. Any other native result marks the device lost.

The cleanup's waits are chosen on entry, by the first row that holds then
([RHI-D209](./decisions.md#rhi-d209-a-cleanup-s-waits-are-chosen-on-entry)).
Each asks for at most what is left of the timeout, or for nothing: what is not
there at once has then run out.

| On entry                                                                                     | Queue zero's lock | The points of step 2 | The proofs of step 3 |
| -------------------------------------------------------------------------------------------- | ----------------- | -------------------- | -------------------- |
| a swapchain can still grant, and the program's own leases of it alone exceed its bound below | nothing           | nothing              | nothing              |
| the surface is not lost, and the program's own leases alone keep step 4 at `timeout`         | nothing           | nothing              | nothing              |
| a swapchain can still grant, and the presenter holds more of its images than that bound      | what is left      | what is left         | nothing              |
| a swapchain can still grant, or step 6 is still to name one                                  | what is left      | nothing              | nothing              |
| none of these, as where the surface is lost or the presenter recovers (RHW5)                 | what is left      | what is left         | what is left         |

An image is _held_ from its native
acquisition until it is presented or released to the swapchain, and a result
that acquires nothing starts no signal cycle (RHW9). Every creation of a
swapchain **must** ask for one image more than the minimum the surface reports
for the promised mode, or for the maximum it reports there, if that is less
and not zero, which means none, so that the program can hold one lease while
it acquires the
next. The bound is the swapchain's image count, read from the swapchain after
creation, less the minimum image
count the surface reports for the swapchain's present mode, read through the
surface maintenance extension RHW1 requires. Because the swapchain names only
that mode (RHW8), Vulkan's own progress bound is the same number. That refusal
is the library's rule, stricter than Vulkan's, which forbids only an infinite
wait past the bound.

No driver ends a wait for a loss the library itself has marked, so every wait
a presenter's call makes, with a timeout or, in a present, a
discard and a destruction, without one, **must** be made in _slices_: a slice
asks for 250 ms, or for what is left of the timeout if that is less, from
which the time that has passed since the call began is taken. After each
slice, whatever it
found, the call **must** read the loss mark, and a loss ends the waiting, so
that a mark or a quarantine ends a blocked call within one slice (RHQ5), a
destruction then parking or retaining its state (RHW7). A slice that ends with
nothing reached is no `timeout` of the call until the timeout itself is used
up, but at the cleanup's lock where the table asks for nothing. The native
present takes no timeout and
is
not cut ([RHI-D159](./decisions.md#rhi-d159-a-presenter-waits-in-slices)). A
slice of the wait for the lock is made by the lock's deadline form
([RHG3](./SPEC.md#_4-requirements-that-span-the-topics)), its deadline the
slice's end, and leaves the later requests what remains of the timeout when it
returns (RHI-D99, RHI-D164). The conversion of what the timeout leaves to the
nanoseconds of a native wait, the
cleanup's, the present fences' and the native acquire's, **must** saturate,
never wrap: at the largest value each native call accepts, which for the first
two is `UINT64_MAX` always, and for the acquire one below it where forward
progress cannot be guaranteed for the surface
(VUID-vkAcquireNextImageKHR-surface-07783, RHI-D99). Within the bound above
that is only while an image of a retired generation is held, since Vulkan does
not say whether that image counts there (RHI-D114); the native argument is the
smaller of that value and
the slice. The presenter **must** make every layout
transition the native swapchain needs itself, out of sight of the program
(RHS6). It **must** create every swapchain unclipped, whether or not it allows
copies from a lease, so that a pixel another window covers keeps what the
program drew and its fragment shader runs
([RHI-D156](./decisions.md#rhi-d156-every-swapchain-is-unclipped)), and ask
for transfer-source usage only where it allows them.

_On Metal_, `nextDrawable` takes no timeout: it blocks for up to one second and
then returns `nil`. The presenter therefore has a thread of its own, the
_acquisition thread_, which makes that call and nothing else
([RHI-D120](./decisions.md#rhi-d120-a-library-thread-calls-nextdrawable)):

- One request **must** be outstanding at most, and each answer, `nil`
  included, ends its request. The thread **must** make a request only when the
  owner's acquire asks for one, and the acquire **must** ask only while no
  request is outstanding and no answer is kept, the device is live, the layer
  has the acquire's
  size, and the drawables that count are below the bound below; it asks even
  with a zero timeout, and then takes only an answer that is already there. It
  waits for the answer within its budget. One that times out leaves the
  request, and its answer **must** be kept for a later acquire.
- `nil` is no result of the acquire. The acquire **must** pause, for 1 ms at
  first and twice as long each time up to 16 ms, starting over once a drawable
  comes, so that a layer that refuses at once is not called in a spin. After
  the pause it **must** check the conditions above afresh, first observing the
  points of accepted, unpresented submissions and releasing the drawables of
  those reached, which **may** be all the layer lacked, and then ask again; it
  returns `timeout` when its budget ends.
- A loss marked by any thread
  **must** end the acquire's wait, for an answer, a pause or a point alike,
  and it returns `deviceLost` without waiting for the native call (RHQ5),
  however long its timeout. No request is asked for once a reading has found
  it, and each only after a reading that found none; the outstanding one is
  left to the reattachment or the destruction (RHW7).
- An answer **must** be released, unleased, if it was asked for before a
  change of the layer's size or device, or if its texture has another extent
  than the acquire's. While a submission that used that texture is not
  observed complete, the presenter keeps the drawable instead, as one of those
  RHW9 has it keep.
- An answer whose texture belongs to a submission of this presenter that is
  not yet observed complete **must not** be leased until it is; the acquire
  waits for that point within its budget and keeps the answer if it ends.
- The bound is `maximumDrawableCount` (RHW8), over every generation. The
  drawables that count are the program's leases and those the presenter keeps,
  of accepted submissions that were not presented (RHW9). At the bound an
  acquire makes no
  request: it returns `timeout` at once if its own leases alone reach it, and
  otherwise waits within its budget for the points of the latter; below it,
  one **may** still
  time out, because the remaining drawable can be the one on screen.
- An acquire whose extent differs from the layer's **must** set
  `drawableSize` only while no request is outstanding, as **must** any change
  of a property the presenter owns
  ([RHI-D121](./decisions.md#rhi-d121-the-layer-changes-only-between-requests)).
  It first waits within its budget for the outstanding answer, whatever it is,
  releases it, and asks for no other until the size is set; on a `nil` it sets
  the size at once, without a pause.
  If the budget ends before, it returns `timeout` and the layer keeps its old
  size, so after a resize the program **may** see `timeout` for as long as one
  request lasts. It then sets the size and reads it back, since the layer
  ignores a size it cannot take without a word; a size not taken returns
  `invalidArgument`, and the generation stays.

Metal's acquire never returns out of date, surface lost, `unsupported` or a
suboptimal lease. The presenter **must** set the layer's `pixelFormat` to
`bgra8Unorm`, which is every lease's format. The layer's textures allow
copying from
them (`framebufferOnly` off) only if the presenter was created to.

**RHW3: The window decides the extent.** The image extent **must** be the
surface's own where it reports one, and otherwise the window's size in pixels,
passed to each creation, reattachment and acquire. A Metal layer never reports
one. On Vulkan a creation and a reattachment **must** make the first swapchain
themselves. Once the predicates hold (RHW1), and before it asks for a
swapchain, every call that needs one **must** judge the image extent, and no
other size: for one without area, or outside what the surface takes, it
returns `invalidArgument` and names the extent to the diagnostic callback. A
creation then releases what it made, and
a reattachment leaves the presenter detached (RHW7). On Metal the two refuse a
size without area in the same way, before they configure the layer, which
takes its size at the first acquire.

A window whose image extent has no area therefore gets no presenter, and needs
none: the program makes or reattaches it when the window gets
an area. The window **may** have changed since the program read its size, so
the refusal is no programmer error, and the program tries again on the
window's next size
([RHI-D193](./decisions.md#rhi-d193-a-presenter-is-made-at-a-size),
[RHI-D198](./decisions.md#rhi-d198-one-extent-is-judged)).

**RHW4: Timeline-only public API.** Presenting **must** take the frame's
lease and `SubmitDesc` and submit it, to queue zero, together with the window
system's own synchronization: the swapchain's semaphores on Vulkan, the
drawable's wait and signal on Metal. The public API **must** have no binary
semaphores and no drawables.

_On Metal_, everything that can fail **must** be done before the drawable's
wait is queued: the check of the loss mark, the submission's reservations and
the registration of its commit feedback
([RHI-D122](./decisions.md#rhi-d122-nothing-leaves-between-the-drawable-s-wait-and-its-signal)).
Then, holding queue zero's lock, the backend **must** call `waitForDrawable`,
make the submission's commits, as [RHB20](./backends.md#_3-metal-4) divides
them, call `signalDrawable` once and then the signals of the submission's
point
and of the queue's completion event (RHB11), in that order, and leave by no
other path; a `SubmitDesc` with no command buffers commits exactly one buffer
of the library's, RHB20's barrier buffer if a wait is left once that
requirement has dropped those for an initial value or a lower one, and an
empty one otherwise, so no drawable's wait is queued without a commit. After
releasing the
lock it
calls the drawable's `present`, never before the signal. A loss observed while
those calls are made stops none of them: the submission is accepted. The last
reading of the loss mark, which RHW9 places before `present`, decides for the
drawable: if a loss is found, the presenter keeps it until the drain, or for
the rest of the process under quarantine; if none is, the presenter **must**
call `present` and give up its own reference exactly once, when that call has
returned, whatever loss or quarantine is observed meanwhile
([RHI-D161](./decisions.md#rhi-d161-one-check-decides-the-handoff)). An error
in a later commit
feedback leaves the accepted point and the returned outcomes as they are and
marks the device lost ([RHQ14](./submission.md#_1-queues-and-submissions)).

**RHW9: Two outcomes, and every exit owned.** Presenting **must** return the
outcome of the submission ([RHQ14](./submission.md#_1-queues-and-submissions))
and, apart from it, the outcome of the presentation, one of these:

| Outcome                   | It means                                                                                              | On Metal |
| ------------------------- | ----------------------------------------------------------------------------------------------------- | -------- |
| enqueued                  | the frame was handed to the window system; whether and when it is shown is not known                  | returned |
| suboptimal                | enqueued, and the swapchain no longer matches the surface exactly                                     | never    |
| out of date, surface lost | the window system took the present and rejected it                                                    | never    |
| failed to enqueue         | the native present failed for memory and queued nothing                                               | never    |
| not attempted             | the borrow was not ready (RHW6), or the submission was rejected, whatever loss is observed meanwhile  | returned |
| device lost               | the device was lost; an unmapped native result of the present gives it too, and marks the device lost | returned |

An accepted submission's completion point **must** be returned whatever the
presentation's outcome. It certifies the submission's commands, never that the
frame was shown. Of an accepted submission with a ready borrow one reading of
the loss mark decides the presentation: the last before the native present,
made once every lock that call needs is held, or, where a loss ends the wait
for one of those locks (RHW2), the reading that found it. If it finds a loss,
the native
present is not made and the presentation is device lost; if it finds none, the
native present is made and its result is the outcome, whatever loss is
observed meanwhile. Without a ready borrow (RHW6) there is no such reading,
and the presentation is not attempted. Every exit **must** leave each
acquisition with
one owner
until it is discharged, as its backend's table says, and a discard ends the
lease: a command buffer recorded with its handles **must not** be submitted.
Destroying a presenter with a ready borrow, where one is required (RHW6),
**must** first discard every lease the program still holds, of every
generation, as a discard call would, so that each ends and its
handles are an ended lease's (RHW2), whether or not a recording still names
them; that recording is no reason to wait, and no error
([RHI-D117](./decisions.md#rhi-d117-destruction-discards-the-leases-still-held)).

_On Vulkan_, each acquisition's signal cycle — the acquire's
semaphore or fence, the frame's render-finished semaphore and the present
fence — **must** have one owner until it is discharged, and every exit
**must** discharge it as the table says:

| Exit                                                                                                    | The work and the lease                                                                                                                                                                                                                         | The native obligation                                                                                                                                                                                  |
| ------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Submission rejected, a memory failure to prepare the present fence included                             | no point committed; the lease stays held and **may** be presented again                                                                                                                                                                        | the acquisition's semaphore stays pending, owned by the lease, and the retry waits for it                                                                                                              |
| Lease discarded before a submission accepted                                                            | the lease ends; a command buffer recorded with its handles **must not** be submitted                                                                                                                                                           | the presenter consumes the acquisition by a submission of its own that waits for it and signals the presenter's timeline, and returns the image, without a native present, once that point is observed |
| Accepted, borrow not ready                                                                              | the point is returned; presentation not attempted                                                                                                                                                                                              | the presenter consumes the render-finished semaphore by a submission of its own that signals the presenter's timeline, arms no present fence, and returns the image once that point is observed        |
| Accepted, native present failed to enqueue                                                              | the point is returned; failed to enqueue                                                                                                                                                                                                       | as above: nothing was queued, so no present fence is waited for                                                                                                                                        |
| Accepted, present enqueued but rejected                                                                 | the point is returned with the window system's outcome (out of date, surface lost)                                                                                                                                                             | the queued present waits for the semaphore; the image returns by its present fence, and the swapchain is rebuilt                                                                                       |
| Submission uncertain, an unmapped failure to prepare the present fence included, or loss observed later | the lease is invalid; the submission's outcome is reported as known, and the presentation's is device lost where the submission is uncertain, and otherwise as the deciding reading of the loss mark or a borrow that was not ready decided it | the presenter's native state is released after the drain (RHW7), or kept under quarantine; no wait for an unreachable point                                                                            |

A loss found by the deciding reading leaves no present fence armed and the
frame's render-finished semaphore with the presenter's native state
([RHI-D163](./decisions.md#rhi-d163-a-loss-at-a-present-s-lock-decides-it)).
Once a loss is observed, the last row's native obligation replaces that of
every other row.

The presenter **must** return an image only once its present fence has
signalled, or, where none was armed, once the point of the presenter's own
consuming submission is observed; those submissions are admitted operations
like any other ([RHB17](./backends.md#_4-choosing-a-backend-and-checking-parity)); it **must not** wait for a fence it did not arm, wait for a
semaphore twice, or wait for a point that a lost device will never reach.
A present fence has no counter to confirm it
([RHB18](./backends.md#_1-vulkan-with-descriptor-heaps)), and a signalled
one suffices in place of a wait for that fence, for the image's return and
the presenter's native release, even when the device was lost before it
signalled; it replaces only that wait: before the native release after a
loss, every submission that used one of the swapchain's images **must**
still have been observed complete and every acquisition waited for, or the
drain established, as RHW5 and RHW7 require. It certifies nothing about the
contents of any memory, and
is no observation
([RHQ4](./submission.md#_1-queues-and-submissions)).
The presenter **must** prepare the present fence — reset it, unarmed — after
the submission's last reservation and before its native call, in every present
that gets that far, with a ready
borrow or without and even where the fence is already unsignalled, and a reset
is never counted as arming the
fence. A memory failure there **must** reject the submission with
`outOfMemory`, the lease held and nothing submitted, as in the table's first
row. Any other
failure, an unmapped native result such as `VK_ERROR_UNKNOWN`, **must** mark
the device lost, as RHQ14 maps such a result: no native submission is made,
the submission is uncertain, the presentation is device lost, the lease is
invalid and no fence is armed, as in the table's last row
([RHI-D110](./decisions.md#rhi-d110-an-unmapped-failure-to-prepare-a-present-fence-loses-the-device)).
A failure of the presenter's own cleanup, a lost surface that a step finds
included, **must** be reported to the diagnostic callback, and the presenter
**must** retry only the step that
failed, never one that succeeded: a consuming submission that was rejected
**must** be submitted again, an accepted one **must** keep its point, and
an observed one leaves only the image's return outstanding. Only a refusal for
memory is retried. An unmapped native result of a step, an observation, a wait
for a present fence and an image's return among them, **must** mark the device
lost, as RHQ14 maps such a result, and the step is never made again: an
outcome the call has already decided stands, and RHW7 takes the rest, but for
a destruction, which quarantines as said below. For an image's return every
failure but a lost surface counts as unmapped: Vulkan lists none for memory,
nothing tells whether the image went back, and a second return of it is not
allowed
([RHI-D179](./decisions.md#rhi-d179-an-image-is-never-returned-twice)). A call
**must** take the steps due in phases: the consuming submissions to be made,
then the observations of the points of such submissions, and of no others, and
the waits for them, then the images' returns, then the checks and waits that
let a retired generation go (RHW5).
Each of the first three **must** go by the order of the acquisitions, across
generations, and the fourth by the creation of the generations, oldest first,
with or without an acquisition, and within one by the order of its
acquisitions
([RHI-D206](./decisions.md#rhi-d206-generations-go-in-the-order-they-were-made)).
In the fourth a call **must** look, by its check or its wait, for each
acquisition, first at the frame's
point, where the release still needs it and no observation, the program's
included, has it, and then at
the armed present fence, where it is unobserved, and at the fence even if the
point was not reached, and with another lease of the generation still held
too; the generation goes only with every proof (RHW5). An observation that
covers a frame's point **must** be remembered when it is made, so that no look
names a timeline the program has since destroyed: on a live device that
destroy is legal only after one, and a presenter keeps the timeline (RHG7)
only while its look at the point, or its wait for it, is in progress
([RHI-D223](./decisions.md#rhi-d223-what-round-36-s-readers-asked-to-have-said)).
Of a
generation that still grants, whose state is reused on the same two proofs, a
call **must** look at them in the third, in the same way, after the
acquisition's return if one is due, and wait for neither; the image of an
enqueued present goes back with its fence, by no call of the presenter's
([RHI-D213](./decisions.md#rhi-d213-the-point-is-looked-at-before-the-fence)).
An acquire has all four, in steps 2 and 3 of RHW2's acquire; a present and a
discard have the first three, polling the points and waiting for none, after
their own consuming submission and only for the acquisitions whose leases
ended in an earlier call
([RHI-D216](./decisions.md#rhi-d216-a-present-s-own-proofs-are-a-later-call-s));
a destruction has all four, every generation
counting as retired, and the consuming submissions of the leases it discards
take their places in the
first
([RHI-D184](./decisions.md#rhi-d184-one-order-for-the-steps-of-a-cleanup)).
Before each step, and after one that failed, it **must** read the loss mark: a
loss found there, whichever thread marked it, ends the cleanup, a destruction
then parks or retains (RHW7), and the outcomes a present or a discard has
decided stand. Cleanup, retries included, **must** run only inside the
presenter's own calls: an acquire, a present, a discard and the destruction.
The consuming submissions belong to no
job: cancelling a job does not stop them
([RHQ11](./submission.md#_3-retiring-and-joining)). A discard, and a present
whose accepted frame leaves its render-finished semaphore to the presenter,
**must** make that consuming submission in the same call, unless a loss is
found; only a step that failed or is outstanding is left to a later one. A
discard of a held lease on a live device **must** return `none` once the lease
is handed back, its consuming submission refused for memory included, and
`deviceLost` if that submission, or a reading of the loss mark before it,
finds or marks a loss; a loss found after that leaves `none`, and the lease
has ended either way. Every discard, and every
present whose submission was accepted, an
enqueued one too, **must** then, its own outcomes decided and the device still
live, take on the steps of those older acquisitions that need no wait for a
point, by acquisition serial, a step that a successful retry makes possible
included: submit a rejected consuming submission again, poll the points of the
accepted, return the images of those reached, where RHW6 allows it, and look
at the two proofs of a generation that still grants. The point and the fence
of its own submissions **must** be left to a later call. The first cleanup
step refused
for memory, its own consuming submission included, ends that call's cleanup,
and what
becomes of an older step changes no outcome of the call. A present whose
submission was rejected takes on none
([RHI-D180](./decisions.md#rhi-d180-what-a-present-and-a-discard-owe-the-older-work)).
Presenter creation **must** reserve
the library's memory that its destruction's consuming submissions need
(RHQ14), or `waitIdle`'s batches in their place (RHW7): one for each image the
presenter can hold at once, which for one swapchain is its image bound (RHW2)
plus one. The number of images is known
only once the swapchain exists, since a driver **may** make more than it is
asked for, so every creation of a swapchain, a presenter's first, a rebuild's
(RHW5) and a reattachment's (RHW7), reserves in two steps
([RHI-D131](./decisions.md#rhi-d131-the-reservation-is-settled-once-the-images-are-counted)).
Before it creates a swapchain, and in a reattachment before it releases
anything, it **must** reserve a share for the images it will ask for, which
two records always cover, known or not, since RHW2 asks for at most one more
than the minimum, beside the shares of the retired generations that still have
a lease
or an outstanding step; a failure there is `outOfMemory` and leaves everything
as it was, an old swapchain that could still grant leases included. After it
has read the image count, and before the new swapchain grants a lease, it
**must** grow that share to fit; a failure there, or one for memory while it
reads the images, destroys the new swapchain,
of which no image was acquired, and is `outOfMemory` too. The old swapchain is
then retired (RHW5) and grants no lease, those already held keep what RHW5
gives them, and the next acquires recover as RHW5 says; a presenter's creation
fails and a reattachment leaves the presenter detached.
So destruction never fails for want of the library's memory, however many
generations the held leases span. The bound on held images is none on the sets
of semaphores and fence: an enqueued present holds no image, and keeps its set
until both its proofs are there. With a set made in step 8 of RHW2's acquire
the presenter **must** reserve what the submission, the cleanup and the
destruction need for its cycle beyond the image's own share, so that each
stays within what was reserved
([RHG8](./SPEC.md#_4-requirements-that-span-the-topics), RHI-D217). A retired
generation's share **may** be
reused once it has
neither. Destruction takes a ready borrow (RHW6; without one, RHW7) and, once
the leases are discarded, **must** discharge every outstanding step;
a step the driver refuses for memory, in a consuming submission, an
observation or a wait for a present fence, it retries at once, without
sleeping, up to
three times, four attempts in all. While a lost device's drain is not established, a step that
fails because the device is lost parks with the rest of the presenter's
native state (RHW7); once the drain is established, it has discharged
every outstanding step, and destruction releases. Native release begins
only after every step is discharged, and issues no wait, submission or
image release of its own. If a step still fails on a device that the reading
after it finds live, past those retries or with an unmapped result, the
presenter **must** mark the device lost and quarantined at once, by one mark,
and only a loss marked before that, never the failure's own, has the
destruction park or retain as RHW7 says
([RHQ15](./submission.md#_2-device-loss),
[RHI-D231](./decisions.md#rhi-d231-a-destruction-s-own-failure-marks-both-at-once)).
That mark **must** be one step that changes a live device alone: where another
thread has marked a loss since the reading, it changes nothing and that loss
decides
([RHI-D289](./decisions.md#rhi-d289-the-quarantine-of-a-live-device-is-one-step)).
Once the mark is made,
the presenter's native state (RHW7) and the device's are retained for the rest
of the process, but for a native release already
begun (RHW7), and the window **must** stay alive as long. A step the window
system answers with out of date or surface lost is discharged by retiring the
generation (RHW5), and once a surface is known to be lost no other image of it
is returned, since its swapchains' destruction takes them all.
Leases are counted by serial, so a later acquire of the same image
starts a new cycle.

_On Metal_, an acquisition owes the window system nothing, so there are no
present fences, no consuming submissions, no retries and no memory reserved
for them, and a paused acquire has no cleanup to skip. What an exit leaves is
the drawable
([RHI-D123](./decisions.md#rhi-d123-a-drawable-is-kept-only-while-nobody-else-keeps-it)):

| Exit                                         | The work and the lease                                                                                                                                                                                                                         | The drawable                                                                                                                                        |
| -------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------- |
| Submission rejected                          | no point committed; the lease stays held and **may** be presented again                                                                                                                                                                        | the lease's                                                                                                                                         |
| Lease discarded before a submission accepted | the lease ends                                                                                                                                                                                                                                 | released at once; nothing is submitted                                                                                                              |
| Accepted, borrow not ready                   | the point is returned; not attempted                                                                                                                                                                                                           | kept until the point is observed, then released                                                                                                     |
| Accepted and presented                       | the point is returned; enqueued                                                                                                                                                                                                                | released after `present`, a loss or a quarantine meanwhile included: the window system holds it                                                     |
| Accepted, a loss seen before `present`       | the point is returned; device lost                                                                                                                                                                                                             | kept until the drain, or for the rest of the process under quarantine                                                                               |
| Submission uncertain, or loss observed later | the lease is invalid; the submission's outcome is reported as known, and the presentation's is device lost where the submission is uncertain, and otherwise as the deciding reading of the loss mark or a borrow that was not ready decided it | one that the presenter had not yet decided to release or to present is kept until the drain (RHW7), or for the rest of the process under quarantine |

The presenter **must** release what it keeps inside its own calls, as soon as
one of them observes the point, and **must not** keep a presented drawable: the
layer has two or three, and keeping them starves the presenter itself. An
observation of that point by the program counts like one of its own and **must**
be remembered when it is made, as on Vulkan, and the presenter keeps the
point's timeline (RHG7) only while its look at the point, or a wait for it, is in
progress.

_Rationale:_ In the presentation prototype a present that failed for
memory left its fence reset with no present queued to signal it, and the
next wait for that fence would never have returned; and a failure to borrow
the display after the submission was reported like a failed submission,
though the frame's work was already running. Vulkan distinguishes a present
that failed for memory and queued nothing from one that was queued and
reported out of date or a lost surface, and releasing an acquired image
requires the device to have stopped using it. The prototype also reset the
fence after the work was accepted and ignored the result, though a reset
can fail for memory; and a cleanup restarted from its first step would wait
on the render-finished semaphore a second time. A present fence that a lost device
signalled suffices in place of its wait, since Vulkan counts a lost
device's work as no longer in use; that rule speaks of a wait that
returned `VK_ERROR_DEVICE_LOST`, not of a success, so it does not stand in
for RHW5's observations of the submissions that used the images.

**RHW5: Retirement without waiting.** The presenter **must** release what a
submission still uses only once that submission has been observed complete, or
the drain of a lost device is established (RHW7), and **must not** wait for
the device to idle for it. A new extent starts a generation and retires the
last one, which **must not** grant new leases; a lease of it stays the
program's until it is presented or discarded, at the extent it was given.

_On Vulkan_, the presenter **must** reuse its per-frame presentation state,
and destroy an old swapchain, only once the present fences that prove it
unused have also signalled, and every acquisition of it was waited for by a
submission since observed complete, or by the drain (RHW7). A
device that lacks swapchain present fences is outside this contract
([decisions Q3](./decisions.md#q3-an-older-device-tier)).

A retired swapchain **must** live until every lease of it has ended, and its
images' views and its command pool go with it. What the
program **may** do with the lease depends on why the generation retired
([RHI-D114](./decisions.md#rhi-d114-a-lease-outlives-its-generation)):

| The generation retired because                  | The lease                                                                                                                                                      |
| ----------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| it is out of date, or the swapchain was rebuilt | **may** be presented or discarded; a present's outcome is whatever the window system answers, out of date included, and says nothing of the current generation |
| the surface is lost                             | **must** be discarded: presenting it is refused with `invalidArgument`, nothing submitted and the lease held                                                   |

Creating a swapchain retires the one it names even when the creation fails, or
when the new swapchain is destroyed for a failure after it (RHW1, RHW9). The
presenter
then has no current swapchain, no retired one **may** be named again, and a
creation that names none can be refused while the window still has one. So it
_recovers_: its acquires return `timeout` until step 3 of RHW2's acquire has released
every old swapchain, which takes the end of their leases, and only then does
one create a swapchain that names none
([RHI-D139](./decisions.md#rhi-d139-recovery-waits-for-the-old-swapchains)).

Every rebuild **must** first check, on the surface it will use, a new one
included, what a creation checks there: that queue zero can present to it
(RHW1) and
it offers a format of RHW1's list, that it offers the promised mode (RHW8)
and,
if the presenter was
created to allow copies, that its images can be copied from (RHW2). Where one
fails it **must** name one that failed to the diagnostic callback, and **must
not** pass the mode to any other query
([RHI-D186](./decisions.md#rhi-d186-a-new-surface-is-checked-like-the-first)).
It **must** keep the format and colour space of the last lease granted since
the presenter was created or last reattached, where the surface still offers
the pair, and otherwise, or before such a lease, choose from RHW1's list, as a
creation and a reattachment always do; each lease names its own format
([RHI-D194](./decisions.md#rhi-d194-a-rebuild-keeps-the-format-last-leased)).
A rebuild that fails releases what it made, a surface included (RHW1). Where
it had not named an old swapchain yet, the swapchains and leases from before
stay as they were, unless the device or the surface is lost, and the next
acquire chooses anew (step 5 of RHW2's acquire;
[RHI-D199](./decisions.md#rhi-d199-a-rebuild-is-retried-while-it-is-needed)).
A rebuild that finds the window in use by another owner's swapchain (RHW1)
**must** treat its surface as lost, the device staying live
([RHI-D185](./decisions.md#rhi-d185-a-busy-window-costs-no-device)). A loss of
the surface belongs to that surface and not to the presenter, and ends with
its release: one made next, by a rebuild or by a reattachment (RHW7), which
releases the old one first, begins without it, and no later acquire returns
surface lost for it
([RHI-D296](./decisions.md#rhi-d296-a-surface-s-loss-goes-with-it)).

The library never sleeps in place of an acquire that returns surface lost or
`unsupported`, so the program **must** pace its retries itself, by the
window's events or a timer. An out of date or suboptimal answer to a
lease of a retired generation **must not** retire the current one; a lost
surface retires every generation of that surface.

_Rationale:_ Vulkan lets a program present images it acquired from a swapchain
before that swapchain retired, for as long as the window system accepts them,
and release them unpresented. It offers a lost surface no way back, and a
surface cannot be destroyed before its swapchains, nor a swapchain before the
uses of its images are complete.

_On Metal_, there is no swapchain to retire: a drawable of an old extent
stays valid for as long as it is held, and a lease of a
retired generation **may** be presented or discarded like any other. What
outlives a generation is the presenter's hold on the layer: it **must** take
the layer's residency set off queue zero, clear the layer's `device` and
release the layer only once every submission that used one of its drawables has
been observed complete, or the drain is established.

**RHW6: Display borrowing.** Every presenter call that may touch the window
system's connection — creation, acquire, present, reattachment and destruction
— **must** take the borrow of that connection as
a parameter when the window system requires one. Wayland and AppKit require
one; X11 and Win32 do not, and no presenter call there takes one, so
that a destruction on a live device there is always RHW9's. A _connection_ is
Wayland's display or X11's connection, and on Win32 and AppKit the
owner thread of the windows
([RHI-D175](./decisions.md#rhi-d175-a-parked-release-names-its-connection)).
The borrow is the window system's: on a connection whose window system
confines it to one thread, as
Wayland's and AppKit's do, it **may** be taken only on that owner thread, and
it is not reentrant. The program **must** make it _ready_ there before the
call, and take the connection back after it, or after several. Both are calls
of the window system's package, not of this library: on Wayland the first ends
the event loop's pending read of the display and the second starts it again,
and each **may** wait, fail and run the program's other callbacks; on X11,
AppKit and every other window system neither has anything to do. The second
ends the borrow even when it fails, and a borrow that has ended, or that
belongs to another connection, is not ready. A presenter's use of a ready
borrow **must not** wait, fail or run program code, and an
error of the program's two calls changes no result a presenter has returned
([RHI-D162](./decisions.md#rhi-d162-the-program-makes-the-borrow-ready)).
While the borrow is ready nobody reads the events of the connection's windows,
so the program takes the connection back between frames, and **must not** keep
the borrow across an idle wait, which no event of the display could then end.
A presenter **must** be used by one thread at a time, which
**must** be the owner thread of its window's connection where there is
one; since each of its calls that may wait through `sparkles.base.sync`
pins its caller for the whole call, every other wait is native and the
program code such a call runs, the diagnostic callback, which RHG2
forbids to suspend, does not suspend (RHG2, RHG3, RHI-D90, RHI-D97), one
thread at a time is also one call at a time, and a second fiber of the
owner thread cannot enter a presenter while a first waits there; a call
from another thread **must** be refused with `invalidArgument` before any
native call or submission, a check made before any other, a lost device's
`deviceLost` included. Next comes the loss: a call on a device whose loss has
been observed **must** return `deviceLost` before every other result RHW1 to
RHW9 name, `paused`, `timeout`, surface lost, `unsupported` and
`invalidArgument` among them ([RHQ6](./submission.md#_2-device-loss)), but for
the calls RHW7 gives a lost device, a destruction, a reattachment and
`releaseParkedPresenters`. Those requirements state the results on a live
device
([RHI-D147](./decisions.md#rhi-d147-a-stated-result-is-a-live-device-s)). Then
comes the borrow. Where the window system requires one and the call is given
none, or one that is not ready, a present submits as always, and the
presentation of an accepted submission is not attempted (RHW9); a destruction
goes on as RHW7 says; and
every other call **must** return `invalidArgument` before it does anything, an
acquire for a window with no area included, and a reattachment whatever the
state of the drain. So **must** `releaseParkedPresenters`, whatever the state
of the drain, on every window system, when its connection argument (RHW7) is
missing or not ready. A step of cleanup
that might touch the connection, an image's return to its swapchain among
them, is made, where a borrow is required, only in a call with a ready one: a
present without one, and a discard, which takes none, leave it outstanding for
a later call
([RHI-D171](./decisions.md#rhi-d171-what-round-26-s-readers-asked-to-have-said)).

_On Vulkan_, an acquire uses the borrow for its native acquire, which requests
no
longer a wait than a slice or what the acquire's timeout leaves (RHW2). The
timeout bounds those requests and not how long the other windows' events wait,
since a driver
may round the wait up and the thread may be descheduled before it serves them;
P1 records that delay and gives no verdict on it
([RHI-D109](./decisions.md#rhi-d109-p1-checks-the-waits-requested-not-the-delay)).
A present uses it for its native present, which takes no timeout and may block
under FIFO, so a
hidden window's present can stall the connection's other windows, which P1
measures ([Q9](./decisions.md#q9-present-mode-and-pacing)). The windows of
one connection are therefore paced one after another on its owner thread. Its acquires,
presents, discards and destruction submit to queue zero, which other
threads may use at once on a device with presentation enabled
([RHG3](./SPEC.md#_4-requirements-that-span-the-topics)): the library
serializes the native calls there, and an acquire waiting for an image holds
no lock, so a waiting acquire never delays another thread's submission.
Where queue zero's family has a second queue, a device with presentation
enabled **must** reserve it for presents, unexposed (RHQ1), and serialize
the presents there with a lock of its own, so that a native present that
blocks, as FIFO may, delays no submission. A present **must** wait for that
lock only once its own submission is accepted and queue zero's lock released;
without one, queue zero's lock
covers the present, and P1 measures the delay. The presenter's own consuming
submissions (RHW9) run only inside its calls.

_On Metal_, where nothing has to be made ready, a borrow is ready once the
program has taken it, and the presentation of an accepted submission is not
attempted only when the present is given none, or one that has ended or
belongs to another connection. An acquire uses the borrow
while it sets the layer's
properties and not while it waits for the acquisition thread, which calls
`nextDrawable` without one, and a present uses it for the drawable's
`present`, which took 0.03 ms at the median in P9. The owner
thread is AppKit's main thread, where the program also reads the window's size
and its layer. A present takes queue zero's lock for its submission (RHW4) and
none for `present`, which is no queue operation, so no queue is reserved.

**RHW7: Surviving loss.** A presenter's _native state_ is, on Vulkan, its
swapchains, each with its images' views and its command pool, its surface, its
timeline, its semaphores and its fences, and, on Metal, the drawables it
keeps, the layer's residency set on queue zero, the layer's `device` and its
reference to the layer. After a device loss, a presenter **must**
survive: once the lost device's drain is established
([RHQ8](./submission.md#_2-device-loss)), it releases its own native
state when it is next reattached or destroyed, and reattaching it to a new
device, once RHW6's checks have passed, **must** fail with `deviceLost` until
the lost device's drain is
established ([RHQ6](./submission.md#_2-device-loss)), because the window's
surface and swapchain, or its layer, stay with the lost device until then; once it is
established, reattaching **must** rebuild that state for the same window, with
the window, its event loop and the program's reference to the presenter
untouched. Before it touches anything, a reattachment **must** return
`invalidArgument` for a presenter whose own device is live, and then
`deviceLost` where the new device is lost, the one the presenter is attached
to included. A reattachment
**must** release the whole old native state first and only then create the new
one. A creation that then fails returns what a presenter's creation returns
for that failure (RHW1, RHW9), on Vulkan by RHW1's table, releases whatever it
already created and leaves
the presenter _detached_, with no native
state and its window alive: a detached presenter makes no native call,
its acquire, present and discard return `deviceLost` as on the lost device,
`releaseParkedPresenters` finds nothing of it, and a later reattachment tries
again. Leases of the
lost device **must** be invalid after the loss. The program **must** reattach or
destroy every presenter attached to a lost device before destroying that
device; destroying a lost device while a presenter is still attached to
it, drained or not, is a programmer error the debug mode reports. Under quarantine ([RHQ15](./submission.md#_2-device-loss)) the presenter cannot be
reattached: the old window **must** stay alive with the quarantined device,
and the program presents to a new window.

A presenter's destruction **must** release its host-side state in every case,
and **must** do with its native state, and with its claim on the window (RHW1),
what this table says, and report it, so that the program knows which windows to
keep: a window whose claim is not free **must** stay alive. To _park_ both is
to leave them with the device, and an attached presenter's claim is parked or
retained also where no native object is left
([RHI-D210](./decisions.md#rhi-d210-the-claim-on-the-window-is-parked-too)).

| The presenter, and its device at the decision                                                   | The borrow (RHW6)          | It reports | Who releases the native state                      | The claim on the window     |
| ----------------------------------------------------------------------------------------------- | -------------------------- | ---------- | -------------------------------------------------- | --------------------------- |
| attached, live                                                                                  | ready, or none is required | released   | the destruction, after RHW9's cleanup              | free                        |
| attached, live on entry and marked lost by this destruction, unless quarantined at the decision | required and missing       | parked     | `releaseParkedPresenters`, once the drain is there | held until that release     |
| attached, lost, the drain not established, unless quarantined at the decision                   | any                        | parked     | `releaseParkedPresenters`, once the drain is there | held until that release     |
| attached, lost and drained                                                                      | ready, or none is required | released   | the destruction                                    | free                        |
| attached, lost and drained                                                                      | required and missing       | parked     | `releaseParkedPresenters`                          | held until that release     |
| attached, quarantined, whichever call marked it (RHQ15)                                         | any                        | retained   | nobody                                             | held as long as the process |
| detached, whatever the device                                                                   | any                        | released   | there is none                                      | free                        |

Destruction decides once, when its native release begins, or
would if it had one, and from the device's state read then, whether it
releases, parks or retains; a quarantine after that reading turns what it
parked into retained state and leaves its answer as it was; a loss observed
between that read and the first native release call
counts as observed after the decision, and native release calls cannot
fail, so no presenter's state is split between the two. A native release
that began before the loss was observed **must** complete, under
quarantine too: it begins only after every step is discharged, so every
use of its objects was observed complete. A destruction given no ready borrow
where one is required (RHW6) **must
not** be refused, since a connection that failed may never be ready again. One
of a presenter attached to a live device **must** first mark the device lost,
before anything else of it, which closes admission and ends the leases, and
then goes on as if the
loss had been observed just before. A destruction without that borrow **must**
attempt no lock of a queue and make no submission, wait for the GPU, image
return, native release or call into the window system
([RHI-D169](./decisions.md#rhi-d169-a-destruction-without-a-borrow-parks)).
Where the connection never lends again, the program can quarantine the device
before the drain; after it, the parked state, the window, the connection and
the device have to stay for as long as the process lives. Once
the drain is established,
`releaseParkedPresenters(device, borrow)`, a quiesced operation called with exclusive access to
the device as `waitIdle` is (RHG3), on the owner thread of the borrow's
connection, **must** release the state parked for that connection's windows,
the claims on them included, and no other's. Its second argument names the
connection on every window
system: where a borrow is required (RHW6) it is the ready borrow, and
elsewhere a token of the open connection, which the window system's package
gives out with or without a window and which nothing has to make ready. Any
connection's is good, whether or not anything is parked for it. Once RHW6's
checks have passed, it **must** return `none` on a live device, with which
nothing can be parked; on a lost one before the drain is established, or under
quarantine, it **must** return `deviceLost` and
release nothing, the state
staying parked or retained; after the drain it returns `none`, also where
nothing is parked for that connection, and a later call finds nothing to
release; destroying a drained device while state or a claim is still parked is
a programmer error the debug mode reports. Under quarantine,
parked state and its windows are retained for the rest of the process.
`waitIdle` and `destroyDevice` never touch the window system.

_On Vulkan_, the drain **must** cover the acquisitions too. A native acquire
that hands over an image starts a signal of its semaphore that belongs to no
queue, so idle queues prove nothing about it unless a queue was made to wait
for it
([RHI-D170](./decisions.md#rhi-d170-the-drain-waits-for-what-no-queue-waited-for)).
On a lost device that is not quarantined, `waitIdle`, which has exclusive
access (RHG3), **must** therefore sort every acquisition of an attached or a
parked presenter, of any generation, leased or not, by the native submissions
that were to wait for its semaphore, a lease's or a consuming one:

- _Covered:_ one counts as accepted (RHQ14), or itself reported device loss. A
  native wait made after it covers it.
- _Uncovered:_ none was made, or only ones that were rejected. A submission
  that a failure to prepare its present fence stopped was not made.
- _Unknown:_ one had an unmapped native result, and none counts as accepted.
  Nothing tells whether a queue waits for the semaphore, no later result does, a native loss included,
  and a second wait for it is not allowed.

An unmapped result of a submission that waits for the render-finished semaphore
alone changes none of this, since the accepted frame before it covers the
acquisition.

A `waitIdle` that finds the device live makes its native wait
first. Where that wait reports a loss, or a counter read after it marks the
device lost ([RHB18](./backends.md#_1-vulkan-with-descriptor-heaps)), it goes
on with step 1 below, and with step 2 if it made a submission there; if there
was none to make, the wait it has already made stands for step 2's. The steps,
not the counter, then decide its result
([RHI-D174](./decisions.md#rhi-d174-the-drain-s-steps-decide-waitidle-s-result)).

With the device lost, `waitIdle` **must** take these steps
([RHI-D173](./decisions.md#rhi-d173-an-unknown-wait-stays-unknown)):

1. For each uncovered acquisition, one presenter after another in the order of
   their creation and each one's in the order of the acquisitions (RHW9), make
   one native submission to queue zero, of
   one batch that waits for its semaphore, in every stage
   (`VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT`), and does nothing else. Accepted,
   or answered with a device loss, it leaves the acquisition covered, is never
   made again, and the next one follows. Refused for memory, it leaves the
   acquisition uncovered, and `waitIdle` **must** return `outOfMemory` at once,
   the drain not established; it can be called again. With any other result the
   device **must** be quarantined, and `waitIdle` return `driverError` at once.
2. Make the native wait. If it fails for memory or with an unmapped result,
   RHQ6 gives the result, and the drain is not established.
3. If it succeeds or reports a device loss, the drain is established and
   `waitIdle` returns `deviceLost`, unless an acquisition is unknown: then the
   device **must** be quarantined and `waitIdle` return `driverError`, whatever
   reported a loss before.

Once the device is quarantined, a later call returns `deviceLost` and proves
nothing (RHQ6).

These are the only submissions a lost device gets. They are the library's own,
signal nothing, are no work of the program's, need no borrow, and use the
record RHW9 reserved for that image's consuming submission, which parking
keeps. A signal the window system never gives keeps the native wait from
returning, and a program that
cannot risk that quarantines the device instead.

_On Vulkan_, a reattachment reserves its cleanup memory for the images it will
ask for before it releases anything, and grows it once they are counted
(RHW9), and releases the swapchains, in any order, before the surface. It
releases
before it creates because
Vulkan allows a window at most one swapchain that is not retired (some
window systems enforce it per surface) and the old one belongs to the lost
device; releasing the old surface first is
conservative, since some window systems accept a second surface of a
window. Releasing before creating is the portable order, holding under
Vulkan's per-window text and under a per-surface enforcement alike.

_On Metal_, a reattachment sets the new device on the same layer and adds the
layer's new residency set to the new device's queue zero; the old set is
invalid once the device changes. A reattachment **must** check the drain first
and, where it is not established, return `deviceLost` at once, the request,
the thread and the layer untouched. A reattachment allowed to go on, and a
destruction, first wait for the outstanding request, if any, and ask for no
other. Its answer, a free drawable or one whose texture a submission used,
joins the drawables the presenter keeps, and the state of the teardown, read
when its native release begins, **must** decide for all of them alike
([RHI-D141](./decisions.md#rhi-d141-one-disposition-for-all-that-a-teardown-holds)):
on a live device each is released, a used one once its submission is observed
complete; once the drain is established, each is released, unless a
destruction was given no ready borrow, which parks them; before it, the
destruction parks them all with the rest of the native state, and
`releaseParkedPresenters` releases them after the drain; under quarantine they
are all retained with the layer for the rest of the process, a free one that
came late included (RHQ15). Only a destruction ends the acquisition thread,
which it joins, on a lost device and under quarantine too; a reattachment,
failed or not, keeps it. So each **may** take as long as one request:
up to a second by Apple's documentation, and the reason the layer's timeout
stays on. A failed reattachment leaves the layer with no device, and the
detached presenter's thread idle. The presenter holds its own reference to the
layer, but the rule that the window stays alive holds here as well: a window
closed during a loss was never run.

**RHW8: Present mode.** The present mode — FIFO, mailbox or immediate —
**must** be a parameter of presenter creation, and a mode the window system
does not offer **must** be
refused with `unsupported` rather than replaced. Which mode a program
should use for pacing is [open question Q9](./decisions.md#q9-present-mode-and-pacing).

_On Vulkan_, the mode is changeable only by recreating the swapchain, which
**must** be created with a present-mode list naming only that mode, so that
Vulkan bounds its progress by that mode's minimum image count (RHW2).

_On Metal_, FIFO is `displaySyncEnabled` on and immediate is it off; a layer
has no mailbox, which **must** be refused with `unsupported` as above.
Creation also takes the number of
drawables, `maximumDrawableCount`: 2 or 3, 3 if it is left out, and any other
number **must** be refused with `invalidArgument`, since the layer throws an
exception at one. The Vulkan presenter ignores that number: its count follows
the surface
([RHI-D124](./decisions.md#rhi-d124-a-metal-layer-offers-fifo-and-immediate)).

## Presentation on Android

**RHW10: An Android window.** Android takes a window back from the program that
draws into it, which no other window system here does. What a presenter of one
owes is this section, and none of it is a part of RHW1 to RHW9, whose readiness
says nothing of it. A build without it refuses such a window as RHW1 says. The
section is a draft until its slice
([R9](./PLAN.md#r9-presentation-on-android)) is cleared: the slice lists what is
open in it, and settles that by a prototype first
([RHI-D295](./decisions.md#rhi-d295-android-is-a-slice-of-its-own)).

A presenter's calls there take no borrow, and its connection is the owner thread
of the windows (RHW6, RHI-D175). The window that `sparkles:wsi` keeps for the
process has one native window after another, each from its arrival to its
withdrawal, and each **must** have an identity of its own, which its handles
carry. That native window is the one RHW1 counts presenters by and RHW7's claim
is on
([RHI-D292](./decisions.md#rhi-d292-a-claim-is-on-the-native-window)). A claim
that is not free asks nothing of the program: the surface keeps a reference to
the native window until it is destroyed, the system withdraws the window all the
same, and the next one has no claim on it.

A presenter **must not** make a surface in a rebuild. Once Vulkan
has reported the surface lost, or the window is in use (RHW5), each acquire
that reaches step 4 of RHW2's makes what cleanup and releases are due and returns
surface lost, also after the surface is released; one for a size without area
is `paused` as ever. Only another presenter draws again
([RHI-D287](./decisions.md#rhi-d287-an-android-window-takes-its-presenter-with-it)).

The system also _withdraws_ the window, by a callback on a thread of
its own, whether Vulkan reports anything or not, and allows no drawing into
the window once that callback has returned. So the withdrawal is an event that
the program has to answer, and no result of a presenter's call stands for it.
The program **must** make no acquire, present or reattachment with the
window's presenter once it has been told, have those in progress return before
it acknowledges the withdrawal, and then destroy the presenter, whatever state
its surface or its device is in, its recordings ordered as RHW2 says. The
withdrawal ends no lease, and the destruction does. The next window's presenter is
created from that window's own handles, on the same device if it is live. What
this asks of `sparkles:wsi`: an event of its own for the withdrawal, which
names the window and is not only a size of zero; no handles of a withdrawn
window; an acknowledgement by the program, for which the callback waits; and a
reference to the native window kept until that acknowledgement, so that a
callback whose own time runs out first returns without taking it for one
([RHI-D291](./decisions.md#rhi-d291-a-withdrawn-window-is-told-by-the-system)).
