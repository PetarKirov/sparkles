# P2: a GPU painter on the RHI, replaying sparkles' own frames

Prototype P2 of the [RHI prototypes](../README.md). It records what sparkles'
applications ask of today's `sparkles:ui-vulkan` canvas, replays those frames
without the applications, and draws each one again with a painter built on
[P1's RHI](../p1-nga-port/) (the D port of NoGraphicsAPI). Every frame is
compared pixel by pixel with the canvas's own drawing of it, and both are
timed.

**The question:** does the model hold up on sparkles' own workloads?

## The answer in brief

- **It does, exactly.** On RADV (RX 9070 XT) and on lavapipe, every frame of
  13 recordings from five applications and a synthetic one is
  pixel-identical to the canvas's own drawing on the same driver: 178 frames
  in all, with shapes, clips, images, shadows, glyphs and colour emoji.
  There are two exceptions. text-lab's loupe is not drawn: it is a blit, and
  the RHI has none. One pixel in the synthetic sRGB frame on lavapipe is off
  by 1 of 255. The painter runs the canvas's own shaders, ported line for
  line to Slang. It reads the canvas's quad records unchanged through a root
  pointer, and its textures through the descriptor heaps.
- **The recordings are faithful.** Each application's last frame, replayed
  through today's canvas, equals that application's own `--debug shot`
  byte for byte, for all 12 application recordings.
- **On the CPU, the RHI's half of a frame is as cheap as the canvas's or
  cheaper, and neither half matters much.** Drawing a lowered frame costs
  3–18 µs on RADV and 2–23 µs on lavapipe. The canvas's `endFrame`, which
  does the same job, costs 4–16 µs on RADV and 14–52 µs on lavapipe. Both
  are small next to the canvas's whole recording, which takes 11–520 µs on
  RADV. In the applications' frames, 85–97 % of that goes to turning calls
  into records above the seam: styles, text shaping and glyph lookup. The
  batched RHI is cheap, as P1 found, but in these workloads the cost lies
  above the seam.
- **On the GPU it is within about 10 % of the canvas, except text-heavy
  frames on RADV**, which are 12–27 % slower (text-demos: 139 against
  119 µs and 159 against 133 µs; the terminal: 42 against 33 µs). The
  likely causes are six vertices per quad, because P1's PSO has only
  triangle lists, and every vertex fetching its 80-byte record through a
  pointer. Neither cause was isolated
  (Open problems).
- **What the painter had to build is the RHI's to-do list.** It needed a
  texture allocator and a descriptor-slot allocator with deferred reuse,
  because the RHI leaves texture placement to the application. Erasing needs
  a second PSO, since there are no blend constants. The loupe needs a blit.
  The painter could only get the canvas's frames at all through a tap below
  the canvas's own batcher and text system. Those are not a library today
  (Findings for the seam).
- **[P7](../p7-range-alloc/) later supplied the two allocators.** The
  painter's textures, descriptor slots and per-frame data now come from P7's
  range allocators. A replaced texture and its slot retire at the timeline
  point of the submission that replaced them. Every frame is still the same
  as before, and repeating a recording no longer grows the texture heap.
  `--repeat N` shows it (P7's README has the numbers).
- **A failed GPU call ends the run cleanly.** A failed `submit`, wait or
  timeline query throws, naming the call and its error. The frame's arenas
  end, and the texture and slot it replaced retire, only once its
  submission has been made. On failure the painter drains the device
  (`waitIdle`). A drain that returns `none` or `deviceLost` (which on a lost
  device returns once nothing runs) lets it return everything retired
  without asking the timeline, whose last answer may predate the loss; any
  other error frees nothing GPU-visible. `--lose-at N` loses the N-th
  frame's submission; `--lose-after N` lets it run and loses the device
  under it, leaving its retirements queued at a point no query sees
  (`results/loss-lvp.txt`: 4 of them go back after the drain).
  `--fail-drains N` makes the drains' waits fail: the drain is then
  unconfirmed, even on the lost device, and nothing is freed.

## What was built

| Where                                       | Lines | What                                                                                                                                                                                                                                                                                                                                                        |
| ------------------------------------------- | ----: | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `libs/ui-vulkan/…/recorder.d`               | 1 408 | The recorder (owner decision Q26), opt-in and off by default. With `SPARKLES_UI_VULKAN_RECORD=DIR`, every canvas writes every call that draws or changes later drawing to `DIR/canvas-<pid>-<gen>.spkrec`, in a versioned binary format documented in the module. The module also holds `CanvasReplay`, `prepareCall` and `FrameTap`                        |
| `libs/ui-vulkan/…/canvas.d`                 |  +118 | The hooks: a mixin per recorded method, `beginFrame`/`endFrame` records, image records in `resolveImage`, and the frame tap at the three upload sites and in `endFrame`                                                                                                                                                                                     |
| `libs/ui-vulkan/…/recorder_test.d`          |   455 | `ui_vulkan.recorder.replayDrawsTheRecordedPixels`: three frames recorded on one canvas and replayed on another, pixel for pixel and with the same image uploads and bindings; the same for images replaced, emptied, removed, evicted and reused between and within frames, and for two registries with equal handles. Plus five unit tests in `recorder.d` |
| `src/replay.d` (`p2-replay`)                |   409 | A recording drawn again through today's `VulkanCanvas` headless: reference PNGs, lowered frames through the tap (`src/lowered.d`), `--time`, `--stats`, and `--externalize`, which names font blobs instead of carrying them                                                                                                                                |
| `src/painter.d` (`p2-painter`)              |   964 | The RHI painter (below), with comparison against the reference and `--time`                                                                                                                                                                                                                                                                                 |
| `shaders/painter.slang`, `painter_shared.h` |   436 | `shading.d`, `canvas_fragment.d`'s fragment function and the vertex function, ported to Slang. The record is read through the root, the textures through the heaps. `build.sh` uses P1's `slangc` flags                                                                                                                                                     |
| `src/synthetic.d` (`p2-synthetic`)          |   149 | The features no application reached, drawn headless with the recorder on: erasing outside a rounded window, a turned image, an arrow, borders, colour emoji, sRGB and transparent targets                                                                                                                                                                   |
| `record.sh`, `oracle.sh`, `paint.sh`        |       | Record the workloads; replay them through the canvas and compare with the shots; paint them on the RHI and compare                                                                                                                                                                                                                                          |
| `measure.sh`, `summarize.d`, `validate.sh`  |       | Phase 4: timing rounds and their table, and the validation runs                                                                                                                                                                                                                                                                                             |
| `recordings/*.spkrec.gz`                    |       | 13 recordings, 226 KB in all                                                                                                                                                                                                                                                                                                                                |
| `results/`                                  |       | Every table below, raw                                                                                                                                                                                                                                                                                                                                      |

### The recorder

- **What it records.** All 32 drawing methods the canvas forwards to its
  painter, recorded with the painter's full parameter lists, defaults filled
  in. Also 26 methods of the canvas's own: bindings (`cellFont`,
  `interfaceFont`, `flowFace`, `specimenFont`), text that draws or measures
  (`flowTextPx`, `interfaceWidthPx`, `flowSizeStep`, …), `textRendering`,
  `loupe`, glyph preparation, and every frame's `beginFrame`/`endFrame`.
- **How parameters are encoded.** Generically, by introspection: scalars as
  bytes, arrays with a length, structs field by field. A byte array of
  256 bytes or more is stored once as a blob and named by its storage. Two
  calls that hand the canvas the same storage holding the same bytes get the
  same id, so the canvas sees the same identity on replay. Every byte is
  hashed each time (BLAKE3), so storage reused with other contents is a new
  storage, never the old bytes replayed.
- **Images.** An image is recorded as the canvas looks it up, whenever that
  changes: its registry (by number), its handle, and either the generation
  of its contents (which `ImageRegistry.replace` bumps under the same
  handle) with its pixels, or that it resolves to nothing (removed, or its
  slot reused). Each image the canvas holds a texture for is looked at
  again before every frame, where the canvas evicts stale textures. A
  replay keeps one registry per number and changes it where the recording
  does: before a frame begins, or as the call that looked the image up is
  made. The committed recordings are format version 1, from before
  registries were numbered, and replay as one registry.
- **Calls inside calls.** A call is written when it returns, so the images
  and blobs it touched come first. A call made inside another recorded call
  is not written: replaying the outer one makes it again.
- **Cost when off.** One null test per call, and nothing changes: the
  `p1-canvas-baseline` scenario measures 27–31 ns per quad, as in P1
  (`results/canvas-baseline-recorder-off-radv.txt`).
- **Cost when on.** Recording changed no application's output: its
  `--debug shot` is byte-identical with the recorder on and off.
- **Not recorded.** Effect programs: a replay binds no effect registry, so a
  bracket draws unaffected, and no workload used one. Also not recorded: the
  queries that change nothing (`measure`, `interfaceStep`). `inspectTextPx`
  is recorded: it may load fallback faces and shape. The canvas's
  configuration is recorded first, and `p2-replay` creates its canvas with
  it, since the upload budget decides which images a frame defers.
- **Warm-up frames.** `SPARKLES_UI_VULKAN_RECORD_SKIP=N` marks the frames
  before the Nth as a warm-up. Since format version 4 they are recorded in
  full, because they leave textures, atlas pages and the upload budget they
  spare behind for later frames. A replay draws them like any other frame.
  The terminal workload's capture hook draws 130 frames to show one. Its
  committed recording is version 1, which left the warm-up frames' drawing
  out. That recording replays as it did, but re-recording it would carry
  all 130 frames.

### The RHI painter

The painter draws the frames as the canvas lowered them. The frame tap hands
`p2-replay` each frame's 80-byte quad records and draw runs, and the texels
the canvas uploaded: atlas pages, images, glyph geometry. `p2-replay` writes
them to a `.p2l` file. For each frame, the painter does this:

1. **Upload.** For every upload, it makes the texture if the upload is new
   or covers a whole texture. Each texture is placed in one `TextureHeap` by
   a bump allocator and given a fresh slot in the texture descriptor heap.
   The painter stages the texels in a `cpuVisible` heap and copies them with
   `copyMemoryToTexture`. Images are premultiplied as `Uploads.stage` does
   it, with the same functions from `sparkles.ui_vulkan.upload`. Slot 0 is a
   transparent texel, as is the canvas's placeholder.
2. **Write the records and roots.** It copies the records, unchanged, into a
   `cpuVisible` instance heap. Each draw run gets a 64-byte root:
   the records' address, the view (extent, sRGB flag, turn), the run's
   three texture slots and the two sampler slots.
3. **Draw.** It opens one render pass, clearing to the ground. Each run is
   `setScissor` and `draw(root, 6, count, 0, first)`. The vertex shader
   reads `root.instances[SV_VulkanInstanceID]`. Erasing runs bind a second
   PSO whose source blend factor is zero, where the canvas sets blend
   constants to 0.

Glyphs need nothing more. The canvas rasterizes them into its `GlyphAtlas`,
with its own rasterizer and coverage. The tap carries the atlas pages' dirty
regions into the painter's textures, and glyphs draw as the same instanced
quads, coverage and colour kinds alike. The rasterizer is not forked: it runs
in `p2-replay`, inside the canvas, and the painter receives its texels. Why
the painter cannot run the rasterizer itself is the first seam finding below.

## What is out of scope

- **Effects.** No workload used one, and effect programs are not recorded.
- **Turned targets** (`CanvasTarget.turn` ≠ 0) and the **geometry-coverage
  glyph path** (`CoverageMode.edges`/`bands`). The painter refuses both
  rather than drawing them wrong. text-lab's `--coverage-mode` does not reach
  the canvas in a native-arm run: no recording calls `beginGlyphPreparation`.
- **The loupe**, which is a debug blit (below).
- **Presentation.** Everything is headless, read back from offscreen
  targets, as in P1.

## How to run

From this directory, inside the repository's dev shell. Build the tools with
`SPARKLES_DUB_PASSTHROUGH=1 dub build -c CONFIG --compiler=ldc2 --skip-registry=all`.
The configurations are `replay`, `painter` and `synthetic`; add
`-b bench-exe` before timing. If `slangc` is missing, build the shaders with
`nix shell --inputs-from ../../../../.. nixpkgs#shader-slang -c shaders/build.sh`.

```bash
dub build :ui-gallery && dub build :text-lab   # …and :text-demos :terminal :hue
./record.sh                         # the workloads → recordings/, their shots → shots/
./oracle.sh > results/oracle-lvp.txt                       # replay = the app's shot?
P2_ICD=radeon P2_OUT=out-radv ./oracle.sh > results/oracle-radv.txt
./paint.sh > results/painter-lvp.txt                       # RHI painter = canvas?
P2_ICD=radeon P2_OUT=out-radv ./paint.sh > results/painter-radv.txt
./measure.sh 15 5                                          # timing, 5 rounds of 15
dub run --single summarize.d -- results/time-radv          # the table, per driver
./validate.sh radv > results/validation-radv.txt           # Khronos layer, syncval, GPU-AV
```

Each script selects Mesa 26.2.5 with `VK_DRIVER_FILES`, as P1 does. The
recordings name their fonts instead of carrying them: 180 files of this
checkout's pinned `sparkles-fonts`. The scripts find them through
`SPARKLES_FONTS_PATH`, which they set from the flake. `record.sh` also gives
each application a fontconfig that sees only that bundle, so discovered
fallbacks are pinned too.

## Results

AMD Ryzen 9 7940HX with an RX 9070 XT, Mesa 26.2.5 (RADV and lavapipe),
Vulkan headers and layer 1.4.363, LDC 1.43.0, Slang 2026.20, December 14, 2026. The load average was 7–11 on 32 threads: other agents were building.

### The workloads

| Recording              | Application, input                                                             | Frames | What the last frame holds                                                       |
| ---------------------- | ------------------------------------------------------------------------------ | -----: | ------------------------------------------------------------------------------- |
| `gallery-primitives`   | ui-gallery page 2 (`sparkles:ui`)                                              |      4 | 635 quads: 568 glyphs, an image, rules, a scrollbar, a wavy line                |
| `gallery-decoration`   | ui-gallery page 8                                                              |      4 | 780 quads: box chrome, a rounded box                                            |
| `gallery-overlays`     | ui-gallery page 19                                                             |      4 | 762 quads: rounded popups, an arrow                                             |
| `gallery-table`        | ui-gallery page 14                                                             |      4 | 1 096 quads, 17 runs                                                            |
| `terminal`             | the terminal app (`libs/terminal-view`), `workloads/term-demo.sh` as its shell |    130 | 919 quads: 256-colour cells, box drawing, CJK, emoji (`clusterPx`)              |
| `text-demos-bubbles`   | text-demos Bubbles (`sparkles:text-layout`)                                    |      4 | 2 200 quads in 52 runs: rounded bubbles, shadows, flow text                     |
| `text-demos-editorial` | text-demos Editorial Engine (animated)                                         |      4 | 1 487 quads: images, shadows, five flow faces                                   |
| `text-demos-richtext`  | text-demos Rich Text                                                           |      4 | 800 quads: chips, code spans, emoji, images                                     |
| `text-lab`, `-noloupe` | text-lab (`sparkles:font` specimens), with and without loupe                   |      4 | 1 157 quads: 1 111 coverage glyphs, 28 colour glyphs                            |
| `source-view`, `-2`    | hue `--gui` on `shading.d` and `buffer.d` (`libs/source-view`)                 |      4 | 123 and 143 quads of highlighted code                                           |
| `synthetic`            | `p2-synthetic`                                                                 |      4 | erase-outside, a mapped image, an arrow, a border, sRGB and transparent targets |

The recordings are 2 KB to 80 KB gzipped, 226 KB in all. Without their
fonts named, one recording is about 150 MB. `results/workload-calls.txt`
counts each recording's calls by method. `results/workload-records.txt`
counts its last frame's records by kind. No application frame used erasing,
a mapped image or an sRGB target. `p2-synthetic` draws all three.

### Pixels

|                                                    | RADV                                    | lavapipe                                         |
| -------------------------------------------------- | --------------------------------------- | ------------------------------------------------ |
| Replay through the canvas vs the app's shot        | not compared (the shots are lavapipe's) | 12 of 12 last frames identical                   |
| RHI painter vs canvas, all frames (178 per driver) | all identical but text-lab's 4          | all identical but text-lab's 4 and one synthetic |
| text-lab (with its loupe)                          | 78.76 % exact: the loupe's square       | the same                                         |
| `synthetic` f002 (sRGB)                            | identical                               | 99.998 %: one pixel off by 1                     |

"Identical" means every byte of every pixel, with `max Δ 0`
(`results/painter-*.txt`, `results/oracle-*.txt`). The canvas itself differs
between the two drivers by up to 2 levels, in up to 7 % of a frame's pixels
(gallery-decoration), in blending and coverage. The RHI painter on each driver reproduces that
driver's canvas exactly. The one lavapipe pixel sits on the turned image's
antialiased edge in the sRGB frame. That is where the D-compiled and the
Slang-compiled shader can round a `pow` or a fused multiply-add differently.

### CPU and GPU time per frame

Each figure is for the recording's last frame (its steady state, with no
uploads): the median over 5 rounds of the median of 15 draws
(`results/time-summary.md`, raw `results/time-*-r*.txt`). The columns:

- **Canvas record:** `p2-replay --time`, from `beginFrame` to `endFrame`.
  The recorded calls are decoded beforehand, so this is the canvas's own
  work.
- **Canvas `endFrame`:** its GPU-facing half alone.
- **RHI record:** `p2-painter --time`, from the first record write to
  `endCommands`. It includes `beginCommands`, which the canvas's timing
  leaves to its host.
- **GPU:** two timestamps from the command buffer's start to after the pass,
  for both.

The validation layer is off for all of these.

RADV:

| Recording            | Quads | Runs | Canvas record µs | Canvas `endFrame` µs | RHI record µs | of it, record copy µs | Canvas GPU µs | RHI GPU µs |
| -------------------- | ----: | ---: | ---------------: | -------------------: | ------------: | --------------------: | ------------: | ---------: |
| gallery-decoration   |   780 |   30 |             99.9 |                  8.0 |           7.2 |                   1.8 |          42.6 |       42.0 |
| gallery-overlays     |   762 |   20 |            142.7 |                  7.4 |           5.9 |                   1.9 |          41.1 |       37.4 |
| gallery-primitives   |   635 |   34 |            112.4 |                  8.0 |           8.0 |                   1.3 |          43.9 |       40.8 |
| gallery-table        | 1 096 |   17 |            201.8 |                  8.1 |           7.2 |                   2.8 |          36.8 |       34.0 |
| source-view          |   123 |    6 |             27.4 |                  4.1 |           2.8 |                   0.1 |          40.7 |       39.6 |
| source-view-2        |   143 |    6 |             32.2 |                  3.9 |           3.5 |                   0.1 |          40.7 |       39.6 |
| synthetic            |    37 |    7 |             10.9 |                  4.4 |           3.6 |                   0.0 |          12.0 |       10.5 |
| terminal             |   919 |   43 |            146.5 |                  9.9 |          12.9 |                   2.3 |          33.0 |       41.8 |
| text-demos-bubbles   | 2 200 |   52 |            519.7 |                 16.0 |          18.4 |                  11.8 |         118.9 |      138.7 |
| text-demos-editorial | 1 487 |   23 |            326.2 |                 11.3 |           8.9 |                   4.5 |         133.2 |      158.8 |
| text-demos-richtext  |   800 |   36 |            164.3 |                  9.8 |           7.2 |                   1.8 |          72.2 |       86.6 |
| text-lab-noloupe     | 1 158 |   30 |            212.7 |                  9.3 |          15.1 |                   7.0 |          32.6 |       36.8 |
| text-lab             | 1 157 |   30 |            216.1 |                 11.9 |          12.1 |                   5.5 |          35.7 |       36.8 |

lavapipe:

| Recording            | Quads | Runs | Canvas record µs | Canvas `endFrame` µs | RHI record µs | of it, record copy µs | Canvas GPU µs | RHI GPU µs |
| -------------------- | ----: | ---: | ---------------: | -------------------: | ------------: | --------------------: | ------------: | ---------: |
| gallery-decoration   |   780 |   30 |            134.7 |                 20.5 |           4.5 |                   1.5 |         1 513 |      1 625 |
| gallery-overlays     |   762 |   20 |            187.1 |                 18.9 |           8.3 |                   4.7 |         1 563 |      1 652 |
| gallery-primitives   |   635 |   34 |            159.6 |                 24.3 |          10.1 |                   4.3 |         1 965 |      1 568 |
| gallery-table        | 1 096 |   17 |            246.6 |                 21.2 |           5.9 |                   3.0 |         1 633 |      1 662 |
| source-view          |   123 |    6 |             62.8 |                 14.5 |           3.2 |                   1.0 |         1 669 |      1 842 |
| source-view-2        |   143 |    6 |             64.6 |                 14.5 |           3.4 |                   0.5 |         1 624 |      1 851 |
| synthetic            |    37 |    7 |             56.6 |                 19.7 |           2.0 |                   0.1 |           834 |        798 |
| terminal             |   919 |   43 |            199.7 |                 24.2 |          12.7 |                   6.6 |         1 790 |      1 301 |
| text-demos-bubbles   | 2 200 |   52 |            639.9 |                 42.8 |          23.2 |                  15.4 |         5 439 |      5 084 |
| text-demos-editorial | 1 487 |   23 |            460.8 |                 51.7 |          14.9 |                  10.0 |         5 014 |      5 503 |
| text-demos-richtext  |   800 |   36 |            265.8 |                 36.2 |          11.6 |                   5.9 |         3 295 |      2 984 |
| text-lab-noloupe     | 1 158 |   30 |            288.1 |                 30.5 |          13.1 |                   8.0 |         1 519 |      1 655 |
| text-lab             | 1 157 |   30 |            293.5 |                 29.8 |           6.3 |                   2.5 |         1 713 |      1 628 |

What this shows:

- **The frames are small, and their cost lies above the seam.** These
  workloads draw 37 to 2 200 quads in 6 to 52 runs, at most 2 % of P1's
  100 000-quad scenario. The canvas's GPU-facing half (`endFrame`) is 3–15 %
  of its recording on RADV in the applications' frames (40 % in the 37-quad
  synthetic one). The rest goes to turning calls into records:
  styles, cell metrics, shaping, glyph lookup.
- **The RHI's half costs what the canvas's does on RADV, and 2–10× less on
  lavapipe.** On RADV, both are 3–18 µs. Copying the records into ReBAR
  memory is the largest single part of the RHI's figure: 12 µs of 18 for
  2 200 records, 176 KB at about 15 GB/s. The canvas copies the same bytes
  into its own host-visible arena. On lavapipe the canvas's `endFrame` costs
  14–52 µs, spent allocating and writing a descriptor set per distinct image
  combination and staging. The RHI writes a 64-byte root per run instead.
- **GPU time is the same work, give or take 10 %, except text on RADV.**
  On the three text-demos frames and the terminal, the painter is 12–27 %
  slower on RADV. On lavapipe the differences go both ways. The painter's
  vertex stage runs six times per quad, against the canvas's four, and each
  time it reads the whole record through a pointer. The canvas fetches its
  record once per vertex as instance-rate attributes. Text frames are where
  quads are many and small, so per-vertex cost shows there.
- **The noise is 5–20 % between rounds** on a host with a load average of
  7–11. The rounds alternate the two programs, so drift hits both.

### Validation

`./validate.sh {radv,lvp}` runs every recording through the painter and,
as the control, through the canvas replay. It uses
`VK_LAYER_KHRONOS_validation` 1.4.363 with synchronization validation and
GPU-AV, as P1 did. On both drivers the layer reported no errors and no
warnings beyond its settings notices: per device, one `VALIDATION-SETTINGS`
and three `WARNING-Setting-Limit-Adjusted` for the painter (GPU-AV forcing
`shaderInt64` and similar), two for the replay
(`results/validation-*.txt`). The pixel results under the layer are the same
as without it. P1's caveat stands: synchronization validation cannot see the
address commands this RHI copies with (`copyMemoryToTexture`,
`copyTextureToMemory`), so a clean run says nothing about the upload
barriers. That the first frame of every recording, the one with the uploads,
matches exactly is the evidence those barriers hold.

## What was surprising

- **Exact on the first attempt that ran.** Once the uploads came before the
  roots that name their slots (the one bug, below), every frame matched to
  the byte on both drivers. The port is mechanical: `vec4` became `float4`,
  and `foreach` loops became `for`. Two different compilers, LDC's dcompute
  SPIR-V and Slang's, then produced the same bits from the same arithmetic.
  The canvas's careful analytic coverage helps: it rounds through `clamp`
  and integer pixel boxes, with no derivatives and no MSAA.
- **The one bug was ordering, and no validation could catch it.** The first
  version wrote each run's root before that frame's uploads had created the
  textures it names. Frame 0 sampled the placeholder for every glyph and
  frames 1–3 were exact. In this API a slot is just an integer the
  application chooses, so nothing in the layer can know a root names a slot
  that is not written yet. A slot allocator that hands out a slot only with
  a written descriptor would make that mistake impossible.
- **The applications' own capture paths were the hard part.** The terminal
  shows its shell's output in a scripted run only through its own
  `--debug-take-screenshot-and-exit` hook, not `--debug shot`. ui-gallery's
  `-k` keys apply only to `--render`, so its Terminal page cannot be
  scripted to spawn a shell. text-demos needed this checkout's font bundle,
  newer than the dev shell's.
- **Fonts dominate a recording: 150 MB each, as 180 font files.** Every
  canvas binds the whole fallback chain. Naming the pinned files instead of
  carrying them brings a recording to tens of kilobytes.
- **D's closures over a template parameter tuple crashed.** A delegate
  returned from a `static foreach` case, closing over a `Parameters!fn`
  tuple, read garbage under LDC. A small class holding the arguments
  replaced it. The decoder also needed byte copies: an unaligned load of a
  `__vector(float[4])` faults.

## Findings for the RHI

What the painter needed that P1's API lacks or makes awkward. These feed the
RHI spec.

1. **A texture allocator with deferred reuse.** `createTexture(heap,
offset)` leaves placement to the application. The painter bump-allocates
   and never frees, which is enough for a replay but not for an atlas that
   regenerates pages or an image cache that evicts. The RHI, or a utility
   above it, needs a heap sub-allocator whose frees retire at a timeline
   point. The canvas has one (`Retired`, `UVK31`).
2. **A descriptor-slot allocator tied to the same retirement.** Slots are
   application namespaces, and a slot must not be rewritten while a
   submitted frame may read it. The painter gives every remade texture a
   fresh slot. Slots and textures should be allocated and retired together,
   which also prevents the ordering bug above.
3. **Blend constants, or blend state per draw.** Erasing is the canvas's
   only second blend mode. Without dynamic blend constants it is a second
   PSO per target format. That is tolerable for two modes, but every new
   blend mode multiplies PSOs by formats.
4. **Topology, or an index buffer for quads.** P1's PSO is triangle-list
   only, so a quad is 6 vertex invocations where the canvas draws a 4-vertex
   strip. This is the leading suspect for the 12–27 % GPU gap on
   text-heavy frames. A strip topology in `GraphicsPSODesc`, or a shared
   6-index buffer with vertex reuse, would test it.
5. **Texture-to-texture copy and blit.** The canvas's loupe blits a region
   of the target, scaled, with nearest filtering. The RHI has only memory↔texture copies, so the loupe would cost a round trip through
   memory plus a sampling draw. Effects (scratch targets read as textures)
   will need the same.
6. **Uploads were the easy part.** Staging into `cpuVisible` memory,
   `copyMemoryToTexture` with an offset and extent, one barrier per frame,
   and no image layouts: this replaced the canvas's `Uploads` and
   `transition` machinery and its per-run descriptor sets. `initializeTexture`
   before first use is the one rule to remember.
7. **One root per run is fine at this scale.** These frames have 6–52 runs,
   and RADV's push-data re-emission (P1) costs well under a microsecond
   here. If runs mattered, the texture slots could move into the records:
   the heap makes that free. Clips could then become a clip rectangle per
   record tested in the shader, merging a frame into one or two draws. The
   painter did not need either.
8. **The record copy is the RHI painter's largest CPU cost on RADV, and it is
   avoidable.** The batcher could write records straight into the
   `cpuVisible` heap, as P1's instanced benchmark does, instead of building
   an array that is then copied. That needs the batcher to take its output
   memory from the painter, which is a seam question.

## Findings for the seam

What a GPU painter needs from the layer above it. These feed the seam
redesign. The RHI stays strictly below the seam: the painter knows quad
records and textures, not widgets.

1. **The canvas's front half is not a library, so a second painter could
   only tap it.** Several parts live as private members of `VulkanCanvas`,
   interleaved with Vulkan calls. They are the batcher's image and glyph
   sources (`resolveImage`, `resolveGlyph`, `resolveCluster`), the cell,
   interface, flow and specimen faces with their shapers, the `GlyphAtlas`
   and its rasterization, and the image cache. The batcher itself
   (`Painter!Images`) is generic, but what it is generic over is the canvas.
   P2 therefore replays through the real canvas and lowers through a tap.
   P2 shows that the lowered frame is enough for a GPU painter on another
   API to reproduce every pixel: quad records, draw runs and texture
   updates. That makes it a candidate for the layer between the seam and
   any GPU backend. The seam effort decides whether it becomes an interface.
2. **Glyph payload.** Today the canvas receives text: strings and styles
   (`textRunIn`, `flowTextAtBaselinePx`), or code points per cell
   (`clusterPx`, 13 608 calls in the terminal recording). It shapes and
   rasterizes them itself. The glyph-run IR of the UI-Q9 round 4 work
   (`proto/ui-q9-r4-f`, `848557ecd`) has a `GlyphRun` carry `g0`/`g1` into
   the glyphs measurement shaped, each with a byte offset, a glyph id and an
   advance. `sparkles:text-layout`'s `FlowFace.glyphs` produces them. That
   IR would plug in above the lowering: a call carrying a run's glyph ids
   and pen positions would replace `flowTextPx`'s shaping at paint. The
   recorder would record it like any other call, by its parameters. The RHI
   painter is unaffected, since it draws atlas quads whatever produced them.
   P2 defines no IR of its own.
3. **Image lifetime as events.** The canvas resolves an image handle at draw
   time and uploads it within a budget. A painter needs three explicit
   events: this texture is created or updated (with texels and a slot
   identity), and this one retired after a given frame. The tap's `upload`
   has the first two. The third is missing, and the painter's leak follows
   from that.
4. **Clips are scissor boxes plus erasing.** Rectangular clips become each
   run's scissor in pixels. Rounded window corners are an `outside` record
   drawn with the erase blend. Both reached the painter as plain data, which
   suits the RHI. A clip rectangle per record would let a painter merge
   runs, if the seam's clip representation stays rectangular.
5. **Extent, turn and transparency belong to the frame**, as
   `CanvasTarget` has them: the display extent, the drawn corner, quarter
   turns and whether the target is transparent. The painter implemented
   turn 0 only. The records are in display pixels, so a turn is the vertex
   shader's business, as it is in the canvas.

## What the text efforts said (December 2026)

Two other efforts answered how glyphs should reach a painter like this one.
Their answers agree with what the painter needed.

- **The glyph-run IR (layout session, UI-Q9 round 4, undecided).** A run
  carries glyph ids, subpixel x positions, a snapped baseline, a ppem and a
  stable face key (file or content hash plus instance, variation
  coordinates included), never atlas coordinates. Ink, slot and clip stay on
  the op. Runs are frame-owned indices into a per-entry glyph store that lives
  across frames (seam finding F8). What exists today: `TextEngine.glyphCapture`
  and `ClusterGlyph` in `libs/text-layout` (#835); the canvas does not draw
  captured glyphs yet. Proposed check once it does: "drawn from captured
  glyphs == measured advance" as a pixel test.
- **The glyph cache (fonts session, `sparkles:font` S3, planned).** The cache
  moves into `sparkles:font`, renderer-independent, keyed as today's
  `GlyphKey` (face, rational ppem, glyph, colour and hinting flags,
  normalized variation coordinates), with LRU eviction under a budget and
  several live ppems for scale changes. It hands the renderer "write these
  regions of page N" uploads. On the RHI those pages are texture-heap slots
  with 32-bit indices and no per-frame descriptor rebuild. Asked of S3:
  explicit page create, update and retire events, and eviction that waits for
  the timeline point that last sampled a page (the retire queue of
  [P6](../p6-present/)).
- **Pixel parity needs the same compositing and hinting:** the default
  `linearCorrected` mode with its contrast value, and light vertical hinting.

## Open problems

- **The GPU gap on text-heavy frames (RADV)** is unexplained beyond
  hypotheses. It could come from the six-vertex quads, from per-vertex
  pointer fetches of the 80-byte record, or from Slang's codegen for the
  coverage loop. Testing each needs topology in the PSO (finding 4), or a
  16-byte per-vertex varying fetch.
- **The loupe** is not drawn (finding 5).
- **No workload exercised effects, turned targets or the geometry-coverage
  glyph path.** text-lab's `--coverage-mode` did not reach the canvas in
  these runs.
- **The terminal's scripted capture** goes through its own hook. ui-gallery's
  Terminal page cannot be driven into a shell from the command line.
- **The tap records lowered frames from the replay, not from the
  application.** That is equivalent only because the replay is exact, which
  `oracle.sh` checks for each recording's last frame.

<!-- References -->
