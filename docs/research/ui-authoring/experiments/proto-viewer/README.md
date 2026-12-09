# A viewer for the layout prototypes

This is a throwaway prototype. It shows the `sparkles:ui` design prototypes on
screen so their layout can be reviewed by eye, especially how it responds when
the window is resized. It hosts them through `sparkles:ui-app` on two arms:

- the native arm: `sparkles:wsi` windows drawn by `sparkles:ui-vulkan`;
- the terminal.

The prototypes are pure D libraries, each with its own core. The viewer and a
prototype meet at a small, versioned interface, [the waist](#the-waist). Each
prototype implements the waist in one adapter module, and its core is not
rewritten.

Three prototypes are hosted (`q9-grid` is kept as the frozen baseline of `q9-iter`):

| prototype                                     | binary                          | pages                                                                                                                                                                                                                                                                                                                                                         |
| --------------------------------------------- | ------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [`ui-q9-grid`](../ui-q9-grid/README.md)       | `build/proto-viewer`            | Q2: `dashboard`, `cards` (auto-fit, fluid type and space), `subgrid-cards`, `forms` (the subgrid form above the `Sizing.group` form), `toolbar-grid`, `nested`, and `stats` (the primitives Stats pane on the Q2 core). Q9: `toolbar`, `popups` (menu, tooltip only when truncated, show-more), `virtual`, `scroll`, `flip` (FLIP and exit fades), `splitter` |
| [`ui-q9-iter`](../ui-q9-iter/NOTES.md)        | `build/proto-viewer-iter`       | the same pages as `ui-q9-grid`, on the iterated core (rounds 1 and 2: CSS box properties, the three-engine oracle's fixes); the dashboard stacks below 640 px and the form's values wrap (see [the screenshots](#what-the-screenshots-show))                                                                                                                  |
| [`ui-primitives`](../ui-primitives/README.md) | `build/proto-viewer-primitives` | `stats`, `stats-hybrid`, `settings`, `clock`, `timeline`, `calendar`                                                                                                                                                                                                                                                                                          |

## What it does

- **Lays out at the frame's size.** The whole frame (input, build, layout,
  paint, lowering) runs in the host's draw phase, at that frame's
  `host.pixels`. So each presented frame is laid out for the size it is drawn
  at, during a drag too.
- **Measures text with the font it draws with.** On a pixel surface, the q9-grid
  core's text measurement goes through a `TextMeasure` backed by the Vulkan
  canvas. That is the interface face at each text's exact em, shaped by
  HarfBuzz. Wrapping, min- and max-content, and baselines therefore agree with
  what is drawn (see [the measurement](#text-measurement)).
- **Inspector** (F2):
  - outlines every box and tints its padding green;
  - tints gaps and grid gutters violet;
  - draws grid track edges in yellow and text baselines in red;
  - hovering a node shows its id, rect, fit size, sizing modes, padding, gap,
    text size and flags;
  - the HUD (F3) shows the prototype's build, layout and paint time, the node
    count and the clock. The frame also runs in a `sparkles:profiling` zone,
    `prototype`, which the native arm's zone summary reports.
- **Input reaches the prototype.** Pointer hover marks the hit node and its
  ancestors (CSS `:hover`). A press is routed through `pressTarget` and the
  core's `dispatch`, a drag through `dispatchPointer`, and the wheel goes to
  the nearest list or scroll area. Tab and Shift-Tab move focus over the core's
  `focusOrder`; Enter or Space presses the focused node. On the `flip` page, a
  click moves a card and `x` removes one.
- **Frame clock:** the clock can be paused (F7), stepped (F8), slowed or sped up
  (F9 and F10, by halves and doubles), or advanced a fixed number of ms a frame
  (`--clock-step`), so an animation can be watched or scripted. While the
  prototype reports one running, the viewer asks for another frame.
- **Both arms.** `--tui` runs the same prototype in cells on the terminal. F4,
  or `--unit`, switches a window between px and cells.
- **Resize sweep.** `--sweep FROM:TO:STEP` lays out at one width a frame. The
  window keeps its size, so the run is deterministic and works headless.
  `--shot-at` captures chosen widths, and `--dump` writes every frame's layout
  as JSON lines.
- **Golden overlay.** `--golden` loads a JSON file of expected rects and
  outlines them over the layout: green where they match, red with a red tint
  where they do not.

Keys: F2 inspector · F3 HUD · F4 px/cells · F5/F6 or PgUp/PgDn page · F7 pause ·
F8 step · F9/F10 slower/faster · Ctrl-Q quit.

## Commands

From this directory. `run.sh` enters the repository's own dev shell.

```bash
# build (one at a time; the first build compiles the UI stack, ~2 min, ~2 GiB)
./run.sh 'dub build -c q9-grid    --compiler=ldc2 --skip-registry=all'
./run.sh 'dub build -c primitives --compiler=ldc2 --skip-registry=all'
./run.sh 'dub build -c q9-iter    --compiler=ldc2 --skip-registry=all'

# interactive
./run.sh './build/proto-viewer --page dashboard'          # a window; drag its edge
./run.sh './build/proto-viewer --page popups --inspect'
./run.sh './build/proto-viewer --tui --page toolbar'       # the terminal arm
./run.sh './build/proto-viewer-primitives --page stats-hybrid'
./run.sh './build/proto-viewer --list-pages'

# headless (Xvfb + lavapipe): a shot, a sweep with shots, a layout dump
export VK_ICD_FILENAMES=/run/opengl-driver/share/vulkan/icd.d/lvp_icd.x86_64.json
./run.sh "VK_ICD_FILENAMES=$VK_ICD_FILENAMES xvfb-run -a -s '-screen 0 1920x1200x24' \
  ./build/proto-viewer --gui --window-system x11 --page cards --debug shot=cards.png,frames=10"
./run.sh "VK_ICD_FILENAMES=$VK_ICD_FILENAMES xvfb-run -a -s '-screen 0 1920x1200x24' \
  ./build/proto-viewer --gui --window-system x11 --page cards --sweep 320:1600:8 \
  --shot-at 360,768,1280 --shot-dir shots --dump cards.jsonl"
# scripted hover and click (window pixels): the » menu open, a truncated label hovered
./run.sh "… ./build/proto-viewer --gui --page popups --width 32 --pointer 30,60 --click 324,12 --debug shot=p.png,frames=6"

# the golden overlay
./run.sh './build/proto-viewer --golden goldens/toolbar-grid-700.json --inspect'

# tests (the agreement test draws on a device: opt in, as the canvas's own readbacks do)
./run.sh "SPARKLES_VULKAN_READBACK=1 VK_ICD_FILENAMES=$VK_ICD_FILENAMES dub test --compiler=ldc2 --skip-registry=all"

# regenerate out/*.png (every page at three widths, cropped to the surface;
# needs `magick` on PATH, which the dev shell does not provide)
./run.sh 'dub run --single shots.d'

# re-derive the hooked q9-grid core after the prototype changes
./run.sh 'dub run --single adapters/q9grid/sync.d'
# … and the hooked q9-iter core (`adapters/q9iter/sync.d`, the same hooks on ../ui-q9-iter/src)
./run.sh 'dub run --single adapters/q9iter/sync.d'
# only the q9-iter shots (out/iter/)
./run.sh 'SHOTS_ONLY=proto-viewer-iter dub run --single shots.d'
```

The terminal arm was checked under a pseudo-terminal:
`script -qfec './build/proto-viewer --tui --page dashboard --sweep 60:120:30' out.txt`
draws, sweeps and exits.

## The waist

[`src/waist.d`](src/waist.d), `waistVersion = 1`. It depends on nothing but
druntime, so a prototype's core may import it. The q9-grid core does, for
`TextMeasure`.

```d
// in
struct Surface { int w, h; Unit unit /* px | cells */; float scale; int cellW, cellH; }
struct Clock   { int nowMs, deltaMs; uint frame; }
//  + the frame's sparkles.input Events, positions already in surface units
// service
struct TextMeasure {            // 1/64 px; size64 is the em
    int advance64(run, size64); // an unbreakable run (a word, a code point)
    FontMetrics metrics(size64);// ascent, descent, line gap
    int quantum64 = 16;         // sizes snap to ¼ px, for measuring and drawing alike
}
// + the one line breaker both sides use: wrapLines, eachWord, min/maxContent64
// out
struct Scene { fill · stroke · line · text · pushClip/popClip · tag · guide }
// the prototype
struct Proto {
    static PageInfo[] pages();
    bool open(string page);
    FrameReport frame(in Surface, in Event[], in Clock, ref const TextMeasure, ref Scene);
    // optional: describe(node, sink), dumpLayout(sink), nodeAt(path), rectOf(node),
    //           parentRect(node), bool inspecting
}
```

What each op is for, and why it is in the waist:

| op                   | carries                                                          | why it is needed                                                                                                                                                                                                                                                         |
| -------------------- | ---------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `fill`               | box, rgba                                                        | Backgrounds and chips are how a layout's rectangles become visible at all.                                                                                                                                                                                               |
| `stroke`             | box, rgba, width                                                 | A border must not cover content, and on cells it is a frame of box-drawing glyphs, not a filled block. So it cannot be a `fill`.                                                                                                                                         |
| `line`               | two points, rgba, width                                          | For edges between rectangles (the diagram case) and rules with arbitrary endpoints.                                                                                                                                                                                      |
| `text`               | one **already broken** line: top-left, baseline, run, size, rgba | The prototype owns line breaks and the baseline, because it computed them through `TextMeasure`. The host only shapes and draws. If the host wrapped instead, measurement and drawing could disagree, and that disagreement is exactly what this viewer has to rule out. |
| `pushClip`/`popClip` | box                                                              | Without them a scrolled list or a truncated label paints over its neighbours. That would be a layout bug the viewer invented.                                                                                                                                            |
| `tag`                | node, id, border box, content box, gap                           | Not painted. It feeds the inspector's outlines, padding tints and hover hit test, without the viewer knowing the prototype's records.                                                                                                                                    |
| `guide`              | kind (track, baseline, gap), line or box                         | Not painted unless the inspector is on. It shows what layout decided but no rectangle shows: track edges, gutters, baselines.                                                                                                                                            |

Left out on purpose:

- **Images, rounded corners and shadows.** They test painting, not layout.
- **Slots and themes.** The adapter resolves colour, so the waist carries rgba.
- **Its own event type.** `sparkles.input` events pass through with their
  positions converted to surface units.
- **Fixed point for rects.** The prototypes lay out in whole pixels or cells.
  Only text sizes and baselines are 1/64 px.

The units are those of the surface, px or cells. A cell surface in a window is
drawn at the cell font's cell size, so a cell prototype shows on the native arm
the way it looks on a terminal.

### Text measurement

- **What it measures.** A run's advance is the interface face's shaped advance at
  exactly `size64/64` px a em, from `VulkanCanvas.interfaceSizeStep` and
  `interfaceWidthPx`. `interfaceTextPx` draws the run through the same shaping
  and caches. Metrics come from the face's `hhea` set at that em. Sizes are
  quantised to ¼ px, the prototype's own `fontQuantum`, and measuring and drawing
  use the same quantised em, so the two agree exactly rather than to within
  rounding.
- **Line breaking.** A word is measured as one run, so kerning holds inside it;
  a space is measured on its own. `wrapLines` is the one greedy breaker. A word
  wider than the line is cut into the longest prefixes that fit. On pixels,
  `Wrap.chars` and `Wrap.words` differ only in min-content (the widest code
  point against the longest word), as CSS's `overflow-wrap: anywhere` and
  `normal` do. The host draws each word at the pen position the breaker
  computed. On a terminal the prototypes keep their own cell breaking.
- **Baseline.** The line height stays the prototype's 1.25 em, a style like CSS's
  `line-height`. The baseline is the face's ascent below half the leading, as
  CSS places it. The adapter reads both back from the core (`textBaseline`,
  `textLineHeight`), so the drawn baseline is the one grid baseline alignment
  used.
- **Purity.** The core is `pure`, and the canvas's shaping is not. The function
  pointers are declared `pure` and the viewer casts its implementation to them
  in one place. Measurement is a deterministic function of (run, size) that the
  font stack caches, which is the purity a layout pass needs.
- **The test.** `viewer.agreement.measuredIsDrawn` lays the Q2 pages out with the
  canvas's measurement at 360, 768 and 1280 px, draws every line with the
  viewer's own lowering on a lavapipe device, and reads the image back. Over 658
  lines, the drawn advance equals the measured one to within 1 px. The ink
  passes the measured end by at most 0.70 px (glyph overhang) and stops short
  of it by at most 3.17 px (a last glyph's right bearing).
  `viewer.scene.textStaysInItsBox` checks without a GPU that every page, in both
  units and at three widths, keeps each text line inside its node's box.

## How a prototype plugs in (the adapter contract)

1. **Write `adapters/<name>/adapter.d`, `module adapter`, with a `struct Proto`.**
   - `enum string name`, `static const(PageInfo)[] pages()`, `bool open(string)`.
   - `FrameReport frame(in Surface, scope const(Event)[], in Clock, ref const TextMeasure, ref Scene)`.
     One call is one host frame: apply the events against the last frame's
     layout, build for `Surface`, lay out, paint at `clock.nowMs`, and lower the
     prototype's draw list to scene ops.
   - Optional members switch features on: `describe` (the inspector's hover
     card), `dumpLayout` (`--dump`), `nodeAt`, `rectOf` and `parentRect`
     (`--golden`), and `bool inspecting` (ask for guides only while the
     inspector is on).
2. **Add a configuration to `dub.sdl`** that compiles the adapter and the
   prototype's sources by relative path.
   - The prototypes share module names (`uicore`, `model`, …), so each one is
     its own binary.
   - `--proto` names the prototype a binary hosts; a mismatch says which
     configuration to build.
3. **If the core measures text, give it a hook.** The hook should take a
   `const(waist.TextMeasure)*` that is null by default, and use `wrapLines`,
   `minContent64`, `maxContent64` and `metrics` while it is set.
   - The q9-grid core gets its hook without being edited:
     [`adapters/q9grid/sync.d`](adapters/q9grid/sync.d) derives `core/uicore.d`
     and `core/grid.d` from `../ui-q9-grid/src/`.
   - Each hook is a text insertion at an anchor that must occur exactly once,
     and every inserted line is tagged `Viewer:`.
   - The hooks: `Ui.measure`, `textBaseline`/`textLineHeight`, and
     `Ui.logTracks` plus a `noteTracks` call in `Grid.arrange` for the
     inspector's track lines.
   - With `measure` unset the core behaves exactly as upstream.
   - A cell-only core, like `ui-primitives`, needs no hook. Its adapter is about
     200 lines.

## Resize: what reaches the screen

The viewer lays each frame out at `host.pixels`, in the draw phase. Code
reading (citations below) and runs on X11 (Xvfb) and Wayland (headless Weston,
`--debug trace-frames` logging "laid out W×H in swapchain W×H") give the
following.

- **No path scales an image, so no frame is stretched.**
- **Wayland: every frame is laid out and presented at the configured size.**
  - `onXdgSurfaceConfigure` acks the configure inside the listener, before the
    application sees the size (`libs/wsi/src/sparkles/wsi/platform/wayland.d:3404-3465`).
  - The next pass rebuilds the targets before drawing
    (`libs/ui-app/src/sparkles/ui_app/native_loop.d:3212`, `3256-3268`), and the buffer it commits is drawn at
    that size.
  - During a compositor-driven drag (`ToplevelState.resizing`, with
    `wp_viewporter`), the swapchain is kept with spare room and only its corner
    is drawn and shown (`setBufferCrop`, `native_loop.d:3373-3388`; `roomFor`,
    `4101-4118`; UVK43). That saves a swapchain rebuild per drag step.
  - Measured with `--debug resize-stress` (maximize toggled every 30 frames) on
    headless Weston: 100 of 100 frames were "W×H in W×H", and the layout dump's
    surface changed on the same frame as the window.
  - One untraced risk remains: the code does not guard against Mesa committing
    an older queued present after the ack.
- **X11: a frame can be one ConfigureNotify behind its image.**
  - Layout uses the last drained ConfigureNotify (`session.pixelW/H`).
  - The swapchain extent is the surface's live `currentExtent` at rebuild time
    (`libs/vulkan-wsi/src/sparkles/vulkan_wsi/swapchain.d:45-73`), which can be newer.
  - There is no `_NET_WM_SYNC_REQUEST` and no crop path.
  - The consequences:
    - when the extent is larger, the canvas draws only the laid-out corner, and
      one frame shows **undrawn right and bottom edges**;
    - when it is smaller, one frame is **clipped**;
    - a `VK_SUBOPTIMAL_KHR` acquire is presented at the old extent, then rebuilt
      (`libs/vulkan-wsi/src/sparkles/vulkan_wsi/frame.d:78-92`).
  - Measured with `--debug resize-drag` (a new size every frame, 6 × 3 px a
    step): **21 of 60 frames were laid out at the previous size**, for example
    "646x423 in 652x426". The next frame always caught up. Each step rebuilt the
    swapchain, about 0.3–0.5 ms on lavapipe.
- **This contradicts RES40.** RES40 (`docs/specs/ui-app/resilience.md:303`) says
  "no frame of the old size is presented on the new surface" and is marked
  _partial_. No gap note records the X11 mismatch.
- **Not exercised:**
  - `resize-drag` and `resize-sweep` are client-set sizes, so they never set
    `resizing` and never take the Wayland crop path;
  - an interactive Mutter or KWin drag needs a real session (see
    `docs/specs/ui-sdl3/native-wayland-resize-handoff.md`).

The viewer's own `--sweep` sidesteps all of this on purpose. It changes the
_surface_ width inside a fixed window, which makes the sweep deterministic and
headless; it is not a window resize. Watching a real drag means dragging a
window edge, or `--debug resize-drag` on X11.

## Gaps found in the host and canvas

1. **There was no way to draw proportional text at an arbitrary size.**
   - `canvas.d`'s `DrawOp` speaks integer cells and fixed-width runs.
   - Interface runs existed only at the four type-step sizes, positioned in
     cells.
   - `naturalTextPx` draws one specimen face at one size, capped at 64 code
     points.
   - **Fixed** in a separate commit (`feat(ui-vulkan.canvas): the interface face
at free sizes`):
     - `interfaceSizeStep(size64)` opens the interface face at an exact em as an
       extra step (64 slots, least recently asked replaced);
     - `interfaceTextPx` draws a run at a pixel position;
     - `interfaceSizeMetrics` gives its `hhea` set;
     - a readback test is added.
   - **Still missing:**
     - free sizes are the regular face only, and bold is doubled;
     - no subpixel positioning, so each word starts at a rounded pen;
     - runs are still shaped 64 code points at a time;
     - no fallback face inside an interface run (a cluster the face lacks drops
       to the cell font).
2. **No pixel `TextMeasure` in the host.**
   - The UI's measures (`ui/layout.d`, `ui-app/interface_font.d`) count cells.
   - The viewer's `CanvasMeasure` is the missing piece. It belongs next to the
     canvas once a real layout engine uses pixels.
3. **An application cannot resize its window.**
   - There is no host errand for it; only the `--debug resize-*` switches call
     `setLogicalSize`.
   - So a scripted resize from the application is impossible, and the sweep
     resizes the surface instead.
4. **A screenshot captures the whole swapchain.** `NativeHost.screenshot` takes
   no region, so `shots.d` crops with ImageMagick. The viewer prints each shot's
   surface size for that.
5. **The X11 resize mismatch** above, against RES40.
6. **`h.canvas()` returns a pointer on the native arm and a value on the
   terminal.** An application that draws on both has to spell that out with a
   `static if`.

## What the screenshots show

[`out/`](out/) holds every page at three widths:

- the Q2 pages in px at 360, 768 and 1280;
- the Q9 and primitives pages in cells at 24, 48 and 120.

`golden-*.png` shows the overlay: a match, and a deliberately broken golden.

[`out/iter/`](out/iter/) holds the same pages on `q9-iter` (round 2), and
`golden-toolbar-grid-700.png`: the hand-made golden matches it too (4 of 4).

Round 3 resynced it (`ea3eaa329`, round 3's final code: the viewer's fixes, the fuzz fixes and the
line-budget protocol) and retook the shots that changed: `forms-px-360` (the subgrid form keeps
"Europe/London" whole, and the `Sizing.group` form below it stacks each label over its value below
480 px, so "ada@example.org" stays whole too), `dashboard-px-*` (the toolbar a spacing step from the
heading, centred on it, its "»" beside its items) and `toolbar-grid-px-*` ("»" beside the items).
Before that, `adapters/q9iter/core/` was synced with round 2's final `../ui-q9-iter/src`
(`45f598fdb`, after the baselines, atomic inline lines, line-clamp and the font
tier). The shots were regenerated from that core and came out byte-identical to
the ones taken mid-way through round 2: the rest of the round changed none of
these pages. The one exception is `flip-cells-120.png`, a frame taken partway
through a FLIP transition, which changes on every run, so it is kept as it was.

The `utopia` page (`q9-iter` only) rebuilds the demo at the top of
https://utopia.fyi/ on the engine's fluid lengths (`../ui-q9-iter/src/utopia_page.d`, which
lists the CSS values it takes; the text and logo are ours). Resizing the window drives its
`--fluid-screen`; in a fixed window `[` and `]` set the demo viewport from 210 to 767 px, `0`
returns it to the window's, `s` shows space (`utopia-space` starts with it shown).
Shots: `out/iter/utopia-px-{210,360,500,686,767}.png` and `out/iter/utopia-space-px-*.png`.

Things to look at:

- **`dashboard-px-360`** overflows: the grid has no breakpoint, and its fixed
  minimums (a 160 px nav, 200 px KPI tracks) exceed 360. At 768 and 1280 it
  reflows as intended. **Fixed in `q9-iter`** (round 2): below 640 px the
  dashboard stacks its areas in one column (`out/iter/dashboard-px-360.png`;
  test `review.viewer.dashboard.fitsAt360`).
- **`forms-px-360`**: the subgrid form's value column runs past its fieldsets.
  The label track is `max-content` against `1fr`, and the fr track cannot go
  below its content. The `Sizing.group` form below it wraps the value instead.
  **Fixed in `q9-iter`**: the value track is `minmax(0, 1fr)`, so the values
  wrap (`out/iter/forms-px-360.png`; test `review.viewer.forms.valuesInsideFieldsets`).
  A value with no break opportunity is split mid-word to fit: `Europe/Londo`
  then `n` at 360 px, in both forms.
- **`subgrid-cards`**: title, body and action rows line up across each row of
  cards at every width.
- **Q9 widgets drawn in px** (F4) get 1 px padding. Their numbers were written
  for cells. The Q9 pages are therefore shown in cells by default.
- **The dashboard in cells is empty.** Its `px` track sizes become that many
  cells. The prototype ran it on the GUI backend only.
- **`scroll-cells-*`** (both cores): the scroll area is the window, so its text
  wraps at the window's width and its bar is at the window's right edge. Its
  three paragraphs wrap at spaces, a cell apart. It was a fixed 40 × 12 cells
  of the popups page's paragraph, wrapped mid-word, which promised a clamp
  this page never built. The thumb, at `scrollY × h / contentH` rounded down,
  can stop a cell short of the bottom at the end of the content; that is the
  core's rounding, in both cores.

## The hand-made golden

The schema is `proto-viewer.golden/1`, a subset of the fixture expectations
proposed in [`../../../ui-layout/`](../../../ui-layout/index.md)'s CSS Grid
oracle study:

- the border-box `x y w h` of each node, relative to its parent, named by its
  tree path (child indices from the root);
- any of the four fields may be left out.

[`goldens/toolbar-grid-700.json`](goldens/toolbar-grid-700.json) is worked by
hand from CSS Grid §11 for `120px 1fr 1fr`, a 10 px gap and 700 px: the grid
and its three items. All four match. Shifting one by a pixel turns it red, as
`out/golden-mismatch-demo.png` shows.

## Not done

- Option B (lagged `ui.last`) pages, and the diagram, reorder, sticky and
  label-column Q9 cases: their adapters would be a page each.
- Text editing: there are no carets or hit-tests inside text.
- An interactive Wayland drag under a real compositor.
- A DMD build.
