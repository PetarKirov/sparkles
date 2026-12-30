# Pretext and sparkles: text layout compared

**Last reviewed:** December 9, 2026

[Pretext](./pretext/index.md) predicts a browser's wrapping from
canvas-measured segment widths. `sparkles` owns every layer below a line of
text: UTF and Unicode algorithms in `sparkles:base`, font parsing, variable
instances, rasterization and HarfBuzz shaping in `sparkles:font`, and the
Vulkan canvas that draws the glyphs. Since December 2026 it also has
`sparkles:text-layout`, a paragraph engine with pretext's prepare-once,
lay-out-by-arithmetic shape. This page sets the two side by side on features,
on performance measured on one machine, and on the porting of pretext's ten
demo pages, which is the practical test of "at least as capable".

## Questions

| #   | Question                                                          | Answer                                                        |
| --- | ----------------------------------------------------------------- | ------------------------------------------------------------- |
| Q1  | Which features does each have, and which does neither?            | [Feature matrix](#feature-matrix)                             |
| Q2  | Is sparkles faster on the work pretext does?                      | [Performance](#performance): yes on layout, prepare and lines |
| Q3  | Can every pretext demo be built natively, and what did that take? | [Demo ports](#demo-ports)                                     |
| Q4  | What does sparkles still lack?                                    | [Gaps and next steps](#gaps-and-next-steps)                   |

## Feature matrix

Pretext's column comes from its [deep-dive](./pretext/index.md). The sparkles
column cites code in this repository.

| Capability                            | pretext 1.0.0                                    | sparkles                                                                                                                                                                                                        |
| ------------------------------------- | ------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Line break opportunities              | Ported Blink/WebKit/Gecko tables (browser-exact) | UAX #14 rev 57, Unicode 18, untailored ([`line_break.d`](../../../libs/base/src/sparkles/base/text/line_break.d)); 80,131 conformance boundaries pass                                                           |
| Dictionary scripts (Thai, Lao, Khmer) | `Intl.Segmenter`                                 | With a word list the caller hands in ([how](../../libs/text-layout/how-to/use-language-data.md)); without one, no breaks inside words                                                                           |
| Grapheme clusters                     | Engine ICU tables                                | UAX #29, streaming, SIMD ([`grapheme.d`](../../../libs/base/src/sparkles/base/text/grapheme.d))                                                                                                                 |
| White space `normal` / `pre-wrap`     | Yes / yes                                        | Yes / yes ([`prepare.d`](../../../libs/text-layout/src/sparkles/text_layout/prepare.d))                                                                                                                         |
| `word-break: keep-all`                | Yes                                              | Yes (letters and ideographs kept together)                                                                                                                                                                      |
| `overflow-wrap: break-word`           | Always on                                        | Always on: a word moves to a new line first, then breaks between clusters                                                                                                                                       |
| Soft hyphens                          | Yes                                              | Yes; the hyphen is counted and drawn                                                                                                                                                                            |
| Automatic hyphenation                 | No                                               | By patterns the caller hands in ([how](../../libs/text-layout/how-to/use-language-data.md)), on base's Liang matcher ([`hyphenation.d`](../../../libs/base/src/sparkles/base/text/hyphenation.d)); none shipped |
| Tabs                                  | `pre-wrap`, tab-size 8                           | `pre-wrap`, configurable stops                                                                                                                                                                                  |
| Letter spacing                        | Yes, per engine quirk                            | Yes, per cluster                                                                                                                                                                                                |
| Shaping                               | Canvas, per segment                              | HarfBuzz through `sparkles:font`, per segment, in design units (one shaping serves every size)                                                                                                                  |
| Variable fonts                        | Only through a CSS font string                   | Any axis value per face (`TextEngine.openFace(bytes, index, coordinates)`)                                                                                                                                      |
| Font fallback                         | The browser's (unobservable)                     | Explicit per-grapheme stacks with emoji presentation, cached per cluster                                                                                                                                        |
| Bidi                                  | **None**: line counts only                       | UAX #9 rev 52 levels in `prepare`, L1/L2 visual order in [`lineRuns`](../../../libs/text-layout/src/sparkles/text_layout/paint.d); 582,553 conformance records pass                                             |
| Justification                         | No (the demo implements its own)                 | `lineRuns(PaintOptions(justify))` stretches inner spaces; base has an exact Knuth–Plass solver ([`wrap_solver.d`](../../../libs/base/src/sparkles/base/text/wrap_solver.d))                                     |
| Optimal / balanced breaking           | No                                               | Base solvers: greedy, balanced, Knuth–Plass with alternatives; text-layout's `OptimalBreaker` wires in Knuth–Plass alone, one plan per paragraph                                                                |
| Variable line widths (flow around)    | `layoutNextLineRange`                            | `nextLine(p, width, cursor)`                                                                                                                                                                                    |
| Rich inline                           | Items, boxes, padding, `gapBefore` painting      | `prepareInline`: items, boxes, atomic items, padding; runs carry `itemStart`/`itemEnd` for decorations                                                                                                          |
| Line text without copying             | Range APIs, then build strings                   | `lineText` returns a slice of the prepared text                                                                                                                                                                 |
| Errors and allocation                 | Throws; GC                                       | `nothrow @nogc`, `LayoutResult` errors, caller-owned reusable `Prepared`                                                                                                                                        |
| Runs outside a browser                | Needs an injected canvas                         | Native everywhere sparkles builds (Linux, macOS, Windows, Android); no canvas needed                                                                                                                            |
| Draws the text                        | No (DOM or canvas)                               | Vulkan canvas flow faces draw what was measured ([`canvas.d`](../../../libs/ui-vulkan/src/sparkles/ui_vulkan/canvas.d) `flowFace`/`flowTextPx`)                                                                 |
| Browser-exact prediction              | **Yes** (its purpose)                            | Not a goal: sparkles lays text out and draws it itself, so there is nothing to predict                                                                                                                          |

## Performance

Both engines were run over the same four corpora from pretext's repository
(English, Chinese, Arabic, Hindi, split into paragraphs at blank lines), on
one machine (x86-64, Linux 6.18). The rows match pretext's own bench: `prepare` of
new text, `prepare` of text already seen (a list preparing its rows again),
`layout` (count lines) averaged over ten widths, and all lines with their text.
Times are nanoseconds per UTF-16 code unit, so a 1,000-character message
costs a thousand times the figure.

Neither operation runs at one width. Both harnesses sweep: `layout` takes
each of its ten widths (200 to 720 px) plus 0.25 px per round, over 50
rounds, and lines + text runs once per round at 320 px plus 0.25 px, from
320 to 332.25 px. Each figure is the mean over its sweep, and the sweeps
are the same on both sides.

"Lines + text" is the same output on both sides: every line of a paragraph
as a record of its own text, its width and its start and end cursors, in a
list. A line's text is what it shows. A soft hyphen (U+00AD) the line does
not break at shows nothing and is left out; a line that ends at one ends in
a hyphen, `-`, which its width counts. Whitespace aside, the lines' texts in
order are the paragraph's, each taken soft hyphen shown as that `-`. That
is pretext's own line text, and the D harness materializes the same:
`lineText` leaves the hyphen out and keeps an untaken soft hyphen's bytes,
so the harness copies each line's text without them and appends the hyphen
a line ends in. Pretext's `layoutWithLines` builds each line's string from
its segments and a new array of line objects; the D harness copies each
line's text into a character buffer and appends a record of its offset,
length, width and cursors to a record list, both buffers reused from
paragraph to paragraph, as a caller of a `nothrow @nogc` API would.
Whether a paragraph holds a soft hyphen at all is found once per paragraph,
after `prepare` and outside both timed intervals (one `memchr` over its
segment kinds; `Prepared` keeps no such flag). A paragraph without one, as
every corpus paragraph, has each line's text copied whole, never scanned
for soft hyphens; pretext's segments carry their kind from `prepare`, and
its lines are built from them either way.
Sparkles' figures in that column come from a later session than the rest
of its row (the median of 7 runs, the same harness and corpora); pretext's
are from the session of the other columns.

Both sides check the records their timed calls produced against that
contract ([`lines-contract.mjs`](./pretext/experiments/lines-contract.mjs)
and `corpus-bench.d`'s `checkLines` apply the same rule), outside the timed
interval, and both check soft hyphens, taken and untaken, on a fixture
whose lines are written out: the corpora hold none. The interval is not
drawn in the same place. The D harness times each paragraph on its own (two
clock reads per paragraph) and between paragraphs folds the timed call's
records and bytes into a checksum printed with the row. The JavaScript
harnesses time all 50 rounds as one interval (two clock reads per corpus)
and inside it fold each result's line count and line widths into a
checksum, so no result goes unused. On both sides an untimed second pass
makes the same calls, checks every result against the contract and folds it
the same way, and the two checksums must agree. In D that makes the timed
calls' records and text, field for field and byte for byte, ones that
passed. In JavaScript the checksum holds only each result's line count and
line widths, so what agrees is those: the timed calls' line texts and
cursors are not compared with the checked ones. Checking the results between the timed calls
instead, or keeping them to check after the interval, slowed the timed
calls themselves (by a fifth in D; by two to four times in JavaScript, its
collector copying the kept results), so neither does. Against the harnesses
before the contract, the timed figures are unchanged within the host's
noise (median of 7 interleaved runs, ns per unit, English / Chinese /
Arabic / Hindi): D without fonts 1.21 / 2.11 / 0.90 / 0.82 before, 1.25 /
2.11 / 0.91 / 0.86 after; pretext under Node 5.21 / 9.86 / 7.41 / 5.22
before, 5.32 / 9.74 / 7.36 / 4.88 after; pretext in Chromium 4.97 / 20.99 /
5.21 / 4.60 before, 4.95 / 20.99 / 5.08 / 4.77 after. Pretext's figures in
the tables were measured before any of the checks.

Each harness pays something the other does not. The D side's per-paragraph
clock reads add their own cost to its figure. The JavaScript side's `fold`
runs inside its interval, and neither JavaScript harness warms `prepare`
or `layoutWithLines` before timing them (only `layout` gets 20 untimed
rounds), so the first corpus, English, also pays for compiling them; D is
compiled ahead of time. The differences are not measured separately.

### With real fonts and real measurement

Pretext ran in Chromium 156 headless and measured with the canvas
([`experiments/chromium-bench`](./pretext/experiments/chromium-bench/run.sh)).
Sparkles ran
[`corpus-bench.d`](../../../libs/text-layout/examples/corpus-bench.d) built
`checked` with LDC and shaped with HarfBuzz. Both used Noto Serif with the
Noto Arabic, Devanagari and CJK faces as fallbacks.

| Corpus (units) | `prepare` new   | `prepare` seen     | reused² | `layout`        | lines + text    |
| -------------- | --------------- | ------------------ | ------- | --------------- | --------------- |
| English (266k) | 319 → **125**   | 99 → **49**        | 39      | 0.69 → **0.41** | 4.97 → **1.43** |
| Chinese (5.5k) | 2,642 → **485** | 271 → **162**      | 141     | 1.70 → **0.62** | 21.0 → **2.67** |
| Arabic (106k)  | 727 → **462**   | **84** → 125 (78¹) | 111     | 0.62 → **0.30** | 5.06 → **0.90** |
| Hindi (24k)    | 841 → **439**   | 92 → **86**        | 76      | 0.69 → **0.19** | 4.60 → **0.86** |

Each cell is pretext → sparkles, the median of 7 runs of each harness in one
session; bold marks the faster. The `prepare` columns' sparkles figures were
re-measured later, the median of 11 runs on a host other work kept busy, so
they read high if anything. In both engines `prepare` seen makes a new
result: pretext's `prepare` returns one, and the D harness prepares into new
`Prepared` values. ² Sparkles only: seen again, into the storage of the last
run, which pretext's API has no form of. ¹ With
`PrepareOptions.resolveBidi` off: pretext never resolves bidi, and sparkles
spends over a third of an Arabic re-preparation on UAX #9 levels it uses to
draw lines in visual order. Off, it also shapes every run left to right, so
that figure times measurement, not the same output: a run whose glyphs
depend on its direction (a mirrored bracket) measures as drawn only with
the levels resolved.

### With a stand-in measurer

Pretext's pure-JavaScript cost, with canvas taken out, ran under Node 24 with a
deterministic stand-in (0.55 em per scalar, 1.1 em for ideographs and emoji)
([`experiments/node-bench`](./pretext/experiments/node-bench/bench.ts)).
Sparkles used a fixed-advance face with the same widths, every scalar of a
cluster charged (Hindi's `कि` is two advances in both).

| Corpus  | `prepare` new | `prepare` seen | reused² | `layout`        | lines + text   |
| ------- | ------------- | -------------- | ------- | --------------- | -------------- |
| English | 151 → **54**  | 69 → **47**    | 40      | 0.86 → **0.43** | 5.4 → **1.53** |
| Chinese | 388 → **188** | 190 → **138**  | 118     | 2.0 → **0.60**  | 10 → **2.80**  |
| Arabic  | 152 → **147** | **69** → 118   | 108     | 0.80 → **0.32** | 7.4 → **1.04** |
| Hindi   | 132 → **114** | **72** → 81    | 72      | 0.83 → **0.14** | 5.0 → **1.00** |

These rows time preparation with a cheap measurer on both sides, not analysis
alone. On each cache miss pretext still calls the injected `measureText`,
which parses the font size from a string, walks the segment by scalar and
builds a metrics object; sparkles sums the fixed face's advances. Neither
harness times measurement separately, so a difference here belongs to
analysis (UAX #14, UAX #29, UAX #9 and decoding, over base's tables against
pretext's ports) and the stand-in's cost together. Over the real-font
numbers, those costs disappear into the measurement savings.

### Why the hot path is faster

`layout` is the operation a resize, a virtualized scroll or an animation
repeats. A plain paragraph (no padding, hyphens, tabs or forced breaks) gets
one `Chunk {content, trail}` per break opportunity at preparation. Counting
lines is then one add and one compare per word over an array of float pairs
([`countLines`](../../../libs/text-layout/src/sparkles/text_layout/layout.d)).
Every other case falls back to the general segment walker, and a test checks
that both give identical lines at 499 widths. `lineText` copies nothing;
the "lines + text" row copies its slice, to make what pretext makes.

### Memory

A prepared paragraph holds 15–20 bytes per UTF-16 unit for Latin, Arabic and
Devanagari, and 35 for Chinese (one segment per ideograph), in one block sized
to what it holds. Pretext's Markdown
chat reports 48 MB of JavaScript heap for 10,000 messages; the
[chat port](#demo-ports) reports its own figure.

## Demo ports

All ten of pretext's demo pages were rebuilt as pages of the
[`text-demos`](../../../apps/text-demos/src/shell.d) application
(`dub run :text-demos -- --page <name>`), drawn on the Vulkan canvas. Each
page shows its layout time per frame in the tab bar.

| Demo                       | Port                                                                      | Layout per frame¹                           | What it needed beyond pretext's API                                                                                                                                       |
| -------------------------- | ------------------------------------------------------------------------- | ------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Accordion                  | [`accordion.d`](../../../apps/text-demos/src/pages/accordion.d)           | 3 µs                                        | Nothing: `layout()` heights, a CSS `ease` tween                                                                                                                           |
| Bubbles                    | [`bubbles.d`](../../../apps/text-demos/src/pages/bubbles.d)               | 11–13 µs                                    | `lineStats` binary search; right-to-left bubbles in visual order                                                                                                          |
| Dynamic Layout             | [`dynamic_layout.d`](../../../apps/text-demos/src/pages/dynamic_layout.d) | 106–145 µs                                  | `nextLine` per slot; hulls from rasters ([`wrap_geometry.d`](../../../apps/text-demos/src/wrap_geometry.d)); public-domain text and original emblems instead of pretext's |
| Variable Typographic ASCII | [`ascii.d`](../../../apps/text-demos/src/pages/ascii.d)                   | 6 µs rows; 0.2–0.8 ms drawing               | Widths of real `wght` 300/500/800 instances and true italics; ink from `sparkles:font`'s own rasterizer, not a canvas readback                                            |
| Editorial Engine           | [`editorial.d`](../../../apps/text-demos/src/pages/editorial.d)           | 15 µs (pretext: "under 0.5 ms")             | Every slot filled per band around moving circles                                                                                                                          |
| Justification Comparison   | [`justification.d`](../../../apps/text-demos/src/pages/justification.d)   | greedy 17–24 µs; Knuth–Plass 2.7 ms         | Optimal breaking in the library ([`justify.d`](../../../libs/text-layout/src/sparkles/text_layout/justify.d), base's exact solver); `lineRuns` justification              |
| Rich Text                  | [`rich_note.d`](../../../apps/text-demos/src/pages/rich_note.d)           | 50–80 µs                                    | `prepareInline` items, boxes and padding; runs' `itemStart`/`itemEnd` for chips and pills; lines grown to their tallest box                                               |
| Markdown Chat              | [`markdown_chat.d`](../../../apps/text-demos/src/pages/markdown_chat.d)   | 1–3 µs scrolling; 0.9 ms worst resize (10k) | A Markdown subset parser; heights from line counts only; `Prepared.compact()` and sparse indexes to cut memory                                                            |
| Ellipsis                   | [`ellipsis.d`](../../../apps/text-demos/src/pages/ellipsis.d)             | 14–22 µs                                    | Clamp, middle and "more" cuts from `nextLine` at chosen widths; the Arabic card in visual order, which pretext leaves to the browser                                      |
| Masonry                    | [`masonry.d`](../../../apps/text-demos/src/pages/masonry.d)               | 102 µs² for 1,904 cards                     | Nothing: `layout()` heights for every card, every frame                                                                                                                   |

¹ From the app's timing readout, checked build, under Xvfb with the lavapipe
software renderer on a loaded host; text layout only, not drawing.
² Measured offline with `corpus-bench.d` over the cards; in the app under load
it reads 0.7 ms.

### Two workloads measured against pretext

**Masonry's 1,904 cards** (Noto Sans, Chromium 156 against `corpus-bench`, ns
per UTF-16 unit): laying out every card at one width takes 239 µs in pretext
and **102 µs** in sparkles; preparing them takes 596 → **138** ns/unit new and
103 → **41** seen, each card into a new `Prepared` as pretext returns a new
result (sparkles' `prepare` figures re-measured since, LDC `checked`, median
of 9 on a busy host; 34 into the storage of the last run).

**The Markdown chat** (pretext's figures from
[`markdown-chat.md`](https://github.com/chenglou/pretext/blob/6ed1edd294698374ab2fb0d3eb36276527084879/pages/demos/markdown-chat.md),
Chrome 153 on an M5 Max; sparkles' under Xvfb and lavapipe on x86-64, so
the comparison is indicative, not like for like):

| Messages | First message: on screen → painted³ | Memory              | Resident memory⁶    | Worst resize frame              |
| -------- | ----------------------------------- | ------------------- | ------------------- | ------------------------------- |
| 10,000   | 0.65–0.74 s → **0.13 s**            | 48 MB → **37.9 MB** | 504 MB → **217 MB** | 7.9–13.1 ms → **0.9 ms** layout |
| 100,000  | 4.9–5.4 s → **0.70 s**              | 402 MB → **372 MB** | — → 838 MB          | ~55 ms → **6.2–7.3 ms** layout  |

³ Not the same moment: pretext's figure is the first message on screen;
sparkles' is the time from `main` to the end of the first paint's CPU work
(the page's "first frame"), stamped before the frame is submitted to the
GPU, rendered and presented, which this does not count. Checked build,
median of 9 runs (5 at 100,000) on a lightly loaded
16-core Ryzen 9 7940HX, under Xvfb with lavapipe, which is slower to start
than a GPU driver. The text work — opening the faces, generating, parsing and
preparing the messages — runs on a worker beside the window's start, so the
first frame waits for whichever ends later; at 10,000 messages that is now
the window:

| At 10,000 messages (ms)            | Before | After                  |
| ---------------------------------- | ------ | ---------------------- |
| Window and Vulkan device, to paint | ≈340⁵  | 127                    |
| Opening the faces                  | 100⁴   | 3                      |
| Generating the messages            | 30⁴    | 24, beside the faces   |
| Parsing the Markdown               | 40     | 46                     |
| Preparing (after parsing ends)     | 250    | 38, on 4 workers       |
| Text work, wall                    | 422    | 107, beside the window |
| First frame                        | 776    | **134**                |

⁴ Reported together as 131 ms. What the window's start lost: binding the
interface's fallback faces hashed each one whole, byte by byte (170 ms), and
finding them ran `fc-match` several times (110 ms); the demos now take
their window's faces from their own bundle. The faces are mapped, not read
(60 ms), and a face's shaper no longer allocates a 2.6 MiB point workspace
it rarely needs (37 ms over the chat's 30 faces). Each preparing worker
opens its own `TextEngine` over the same faces (`TextEngine.openFacesOf`,
now about 3 ms) and prepares batches while the parsing thread goes on;
one per 2,500 messages, up to 8. `--chat-on-paint` builds in the first
paint instead, after the window, as before. Memory counts the prepared
paragraphs and the width caches the thread keeps (the workers' are freed),
where pretext's counts its JavaScript heap. The worst resize frame is the
`--chat-stress` sweep's layout, whose heights are now counted on the
preparing threads too.

⁵ The first frame less the text work and the paint; timestamps put it at
340 ms too, 170 of them hashing faces and most of the rest waiting on
`fc-match`.

⁶ The whole process, `VmRSS` when the thread is built (median of 9; the
run's peak is 287 MB), against the Chromium renderer showing pretext's demo
(headless Chromium 156, 504 MB, median of 5; with the browser's other
processes, 991 MB). The demo was built for the browser by stripping its
TypeScript with Node and loading `marked` 17.0.5 as a module. Before these
changes the process held 531 MB, then 648 MB with the preparing workers:
each face's shaper allocated a 2.6 MiB point workspace, 77 MB an engine.
Of the 217 MB, the collected heap holds about 115 MB live, most of it
before the chat is built (an empty page holds 100 MB of it, 20 MB of
which is the window's cell face, Maple Mono, read whole), the C heap
70 MB (the prepared paragraphs among it), and lavapipe's LLVM 20 MB.

## Gaps and next steps

What sparkles lacks against pretext, or against what a document engine needs:

- **The browsers' own tailoring** of line breaking: Blink's CJK punctuation
  kerning, and Blink's and WebKit's rules for `/` and `-`. Pretext ports them;
  sparkles has CSS `line-break` and otherwise breaks by UAX #14.
- **Carets, hit-testing and selection** over bidi text (the spec's TL-M4).
  Neither engine has them; sparkles has the visual maps to build them.
- **Re-preparing scripts that need bidi.** Pretext skips UAX #9; sparkles' bidi
  costs about 50 ns/unit in Arabic and can be turned off for measurement only.
- **Shaping across segment boundaries.** Both engines shape segments in
  isolation. Sparkles has HarfBuzz's unsafe-to-break flags, so it could reshape
  only the boundaries that need it, as the specification's contextual
  measurement (TL-016) asks.

## Sources

- [Pretext deep-dive](./pretext/index.md) and its sources.
- [`docs/specs/text-layout/`](../../specs/text-layout/SPEC.md): the contract
  `sparkles:text-layout` grows into.
- Harnesses: [`corpus-bench.d`](../../../libs/text-layout/examples/corpus-bench.d),
  [`node-bench`](./pretext/experiments/node-bench/bench.ts),
  [`chromium-bench`](./pretext/experiments/chromium-bench/run.sh).
