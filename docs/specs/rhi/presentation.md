---
status: draft
owner: sparkles:rhi
reviewed: 2026-12-14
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
Headless programs link none of it.

The requirements below are the Vulkan presenter's, on both Vulkan paths.
A Metal 4 presenter, over a `CAMetalLayer`, is needed before the Metal
backend can be the default on macOS; whether it keeps this contract
unchanged is [open question Q8](./decisions.md#q8-presenting-on-metal-4).

## Requirements

**RHW1: A presenter per window.** A device created with presentation
enabled **must** accept presenters, one per window, created from the
window's native handles. A presenter **must** fail with `unsupported` when
queue zero cannot present to the window's surface. A device **must** never
own a window.

**RHW2: Acquire.** Acquiring **must** return a render view and a texture for
the next swapchain image, its extent and format, and the swapchain
generation they belong to; or `paused` when the window has no area, having
touched nothing. The handles **must** be valid until that generation is
retired and usable like any other texture, including as a copy source where
the surface allows it.

**RHW3: The window decides the extent.** When the surface reports no extent
of its own, the swapchain extent **must** be the window's size in pixels,
passed to each acquire.

**RHW4: Timeline-only public API.** Presenting **must** take the frame's
`SubmitDesc` and submit it together with the swapchain's semaphores. The
public API **must** have no binary semaphores.

**RHW5: Retirement without waiting.** The presenter **must** reuse its
per-frame presentation state, and destroy an old swapchain, only once the
present fences that prove it unused have signalled, without waiting for the
device to idle. A device that lacks swapchain present fences is outside this
contract ([decisions Q3](./decisions.md#q3-an-older-device-tier)).

**RHW6: Display borrowing.** Every presenter call that may touch the window
system's connection — creation, acquire, present, present wait and
destruction — **must** take the borrow of that connection as a parameter
when the window system requires one, as `sparkles:vulkan-wsi` does.

**RHW7: Surviving loss.** After a device loss, a presenter **must** be
destroyable and recreatable for the same window on the new device, with the
window and its event loop untouched.

**RHW8: Present mode.** The present mode — FIFO, mailbox or immediate —
**must** be a parameter of presenter creation, changeable only by
recreating the swapchain, and a mode the surface does not offer **must** be
refused with `unsupported` rather than replaced. Which mode a program
should use for pacing is [open question Q9](./decisions.md#q9-present-mode-and-pacing).
