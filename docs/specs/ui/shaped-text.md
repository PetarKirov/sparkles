---
status: draft
owner: sparkles:ui
reviewed: 2026-12-16
---

# `sparkles:ui` shaped text in widgets — Feature Requirements (`STX`)

## Abstract

`sparkles:ui` sets prose, such as documentation paragraphs, hover docs and
rendered Markdown, in a proportional face inside the rectangle its layout gives
a widget, on every target that can draw such text. The paragraph is prepared
once by `sparkles:text-layout`, kept across frames, and asked for its widths,
heights and baselines by arithmetic; the painter then draws exactly the glyphs
that measurement shaped, so a line is never wider or narrower on screen than
layout believed. A terminal draws the same paragraph in its cell font in the
same rectangle. The design keeps room for carets, selection and input methods
without deciding them.

## Introduction

A toolkit window shows prose in many places: a widget's description in the
catalog, a symbol's documentation in a hover popup, a whole Markdown document
in a viewer. Read in a monospace cell font, that prose looks like a terminal.
Set in a proportional sans, it reads as a document, and the design system asks
for exactly that on every target that can draw it
([`GLY7`](../design-system/glyphs.md#fonts-and-icons)). The rest of the toolkit
still lays out in whole [cells](../../glossary.md#cell): the abstract grid unit
a terminal draws one character in and a window gives a pixel size
([`LAY3`](./layout.md)).

Two things make the combination hard. The first is agreement. A paragraph is
measured when layout sizes its box and drawn when the
[display list](../../glossary.md#display-list) is painted. If those are two
shaping passes, they disagree wherever shaping depends on context: a mark
loses its base, a kerning pair is split at a run seam, a fallback face is
chosen differently. When the paragraph engine was reviewed, nine rounds
found such a disagreement in about three findings of five, and each one shows as a line
that overruns its box or breaks early. The second is cost and lifetime. A
widget is rebuilt every frame from application state, but preparing a
paragraph (analysing its Unicode, choosing faces and shaping it, once, so
that any width is then a matter of arithmetic) costs some hundreds of nanoseconds per character and laying it out
at a new width costs under one. Something that outlives the frame must own the
prepared paragraph, and frames must refer to it safely while it can be
replaced.

The approach is one prepared paragraph per distinct text and style, owned by a
store the host keeps beside the one that already retains layout state
between frames, and named by frames through
small handles (an index and a generation number) rather than borrowed memory. Layout asks the store four
questions — the narrowest and widest the paragraph can be, its height at a
width, and the baselines of its first and last lines — each a pure function of the paragraph and the
width it is asked at, rounded up to the next 1/64 px and that, in turn, up to whole cells.
The lines that answer the height question are the lines paint draws: the
display list carries the glyphs preparation shaped, positioned as measured,
and a renderer only rasterizes them. A target that cannot draw shaped glyphs
lays the same widget out as cell text, as it does today.

This page does not implement paragraph composition, which is
[`sparkles:text-layout`](../text-layout/SPEC.md)'s, nor font matching,
fallback and shaping, which are [`sparkles:font`](../font/SPEC.md)'s. It does
not define the font roles' values, which belong to the design system
([`GLY11`](../design-system/glyphs.md#fonts-and-icons)); it defines how a widget
consumes them. Carets, selection, input methods and editing of proportional
text are text-layout's TL-M4 and the [editor](./editor.md)'s; §6 only reserves
room for them. Code, terminal content and interface data stay on the cell
grid ([`GLY10`](../design-system/glyphs.md#fonts-and-icons), D64,
[`GLY13`](../design-system/glyphs.md#fonts-and-icons)). Exclusions, floats and
flow regions, which UI-Q9's prototype showed the layout protocol can carry,
are out of scope until a consumer needs them.

Section 1 states the contract at a glance. Sections 2–6 define ownership,
measurement, painting, fonts and the room left for interaction; §7 lists the
first consumers and what each needs; §8 states the performance budget; §9 the
delivery slices and their acceptance; §10 the oracles. Decisions with their
alternatives are §11; §12 holds the questions still open, and none is.
Progress is tracked in the design system's [plan](../design-system/PLAN.md)
under M9, not here.

## 1. Contract at a glance

1. A paragraph is prepared once per distinct content, style and size, and
   never during layout's queries or paint (`STX3`, `STX20`).
2. The store that owns prepared paragraphs belongs to the host, beside the
   layout store; a widget owns none, and nothing is process-global (`STX1`).
3. Frames and the display list name a paragraph by handle; no slice of a
   prepared paragraph outlives the phase that borrowed it (`STX4`, `STX5`).
4. Every layout answer is a function of the paragraph and the width asked,
   rounded up at the seam, first to 1/64 px and then to whole cells (`STX7`–
   `STX10`).
5. The lines paint draws are the lines that answered layout's height
   question, and their glyphs are the glyphs preparation shaped (`STX13`,
   `STX14`; text-layout TL-025, TL-059).
6. Nothing painted leaves the rectangle layout gave the widget (`STX17`;
   `GLY7`).
7. A target without shaped-glyph drawing lays the same widget out as cell
   text and reports the degradation (`STX18`).
8. A widget names a font role and a type step, never a face (`STX22`;
   `GLY11`); the role carries its line height (`STX12`).
9. Entries the frame no longer names stay within a byte budget, least
   recently used evicted first (`STX29`); a long document prepares what is
   visible first and the rest on workers, and an estimate's replacement never
   moves the first visible line (`STX31`, `STX32`).

## 2. Ownership and lifetime

The **paragraph store** is a retained object owned by the host that runs the
frame loop. It holds a `TextEngine` from text-layout for its UI thread and one
for each of its workers, the faces opened into them, and the **entries**: one
prepared paragraph each, with its key and what is derived from it. A **paragraph handle** names an entry: a slot index and a
generation number that changes whenever the slot is reused.

**STX1: Host-owned store.** Each host frame loop **must** own at most one
paragraph store per UI thread, kept across frames beside its layout store.
A widget, a component's memo and the widget tree **must not** own a prepared
paragraph, and no store **may** be process-global. A store's worker threads
and their engines (`STX31`) belong to the store.

_Rationale:_ Widgets are rebuilt from state every frame and cannot own
anything that outlives one. A process-global cache would be hidden shared
mutable state, which text-layout's contract forbids (SPEC §3).

**STX2: Complete keys.** An entry's key **must** include the paragraph's
bytes, or a caller-supplied source identity and revision that stands for
them; for each inline item its resolved font stack (each face's content hash,
face index and variation coordinates), its size in 1/64 px and its letter
spacing; the item structure (atomic runs, boxes, padding); and the preparation
options. A key **must not** name a face by family name or by pointer
(text-layout TL-053).

**STX3: One preparation per key.** A build that names a key the store holds
**must** reuse its entry. A content hash that matches **must** be confirmed by
comparing the bytes, unless the caller supplied a source identity and
revision. Preparation **must** happen only while the frame is built or on the
store's workers (`STX31`); layout's queries and paint **must not** prepare.

**STX4: Handles, not slices.** A frame record, a display-list operation or a
hit target **must** name a paragraph by handle and by integer positions (line
index, text-layout cursor, byte offset), never by a slice of the prepared
paragraph. Resolving a handle whose generation no longer matches **must**
fail as stale and read nothing of the slot.

_Rationale:_ Re-preparing a paragraph invalidates every slice borrowed from
it. That is accepted rather than engineered away: frames hold ids, and the
store's phase rule (`STX5`) says when a borrowed slice may be read.

**STX5: Phases.** Within one frame, entries **may** be added during the build,
whether prepared by the build or finished by a worker; from the end of the
build until the frame's paint has been recorded by the canvas, no entry **may**
be replaced or freed. Entries the committed frame did not name **may** be
released only after that, as `STX29` allows.

**STX6: Derived lines.** For each entry the store **must** keep the line
breaks of every width asked in the current frame, keyed by the entry's
`Prepared.revision` and the width in 1/64 px, so the height query and paint
read one computation.

**STX29: Retention under a byte budget.** An entry the committed frame did
not name **must** stay in the store while the store's bytes (prepared
paragraphs and their derived lines) are within its retention budget. Past the
budget, the store **must** release such entries least recently named first
until it is within the budget again. An entry the current frame names is
never released to meet the budget. The toolkit **must** set a default budget,
and an application **may** set its own.

_Rationale:_ A list scrolled back and a popup reopened both name text a
recent frame dropped; keeping it costs bytes, not preparation (SD8). The
default, 8 MiB, comes from §8's memory figures.

**STX31: Visible first, the rest on workers.** A build that names entries the
store does not hold **must** prepare on the UI thread those that fill the
viewport: from the entry holding the view's anchor (`STX32`) onward, until
their heights at the width last granted cover the viewport's height. It
**must** hand every other such entry to the store's workers, each worker
preparing with its own engine over the same faces, as the text-demos Markdown
Chat's `ChatThread` does. An entry a worker finishes **must** enter the store
only during a build (`STX5`); a handle to a pending entry **must** stay valid
until then, and no worker **may** read an entry the UI thread holds. A pending
entry that layout still places in the viewport **must** paint nothing in its
rectangle and **must** be prepared on the UI thread at the next build.

_Rationale:_ A long document cannot be prepared within a frame (§8), and a
reader looks at the visible part first. Preparing that part synchronously
keeps what is shown exact; workers finish the rest without a frame waiting
for them (SD11).

**STX32: Estimates settle anchored.** Until it is prepared, a pending entry
**must** answer layout's queries with an estimate that is a function of its
byte length, its role's typography and the width alone, its height
non-increasing in width. When the entry is prepared, its measured answers
**must** replace the estimate at the next build, and the estimate is never
consulted again. A scroll view **must** keep its **anchor** — the start of
its first visible line, as a cursor in that line's entry, and that line's
offset from the viewport's top — fixed on screen across every change of
height in its content: a change above the anchor moves the scroll offset by
the same amount, and a change below it moves nothing shown. The text-demos
Markdown Chat's anchored resizes do the same for its first visible message.

## 3. Measuring for layout

Text-layout measures in `float` pixels at the item's font size. The toolkit's
engine measures in integer cells (`LAY3`), and the
[authoring prototype](../../research/ui-authoring/index.md)'s engine in
integer 1/64 px. The **layout length** below is an integer count of 1/64 px.
The work starts on the cell engine: a paragraph measures in layout lengths
and reaches `LAY3`'s geometry rounded up to whole cells (`STX8`). When the
authoring engine's 1/64 px geometry lands, the same measurer serves it with
the cell rounding left out (SD3, SD15).

**STX7: The queries.** A paragraph measurer **must** answer, for a handle:
min-content (`Prepared.minContent`), max-content (`naturalWidth`), the line
count, height and first and last baselines at a width (`countLines` and
`baseline` over the role's line height), and the line count at a width under a
line budget (`countLines` with a budget). Each answer **must** be a function of
the handle's entry and the width alone; an entry still being prepared answers
by its estimate (`STX32`).

**STX8: Rounding up at the seam.** Every width and height a shaped measurer
returns **must** be rounded up to the next layout length, a value within
1/4096 of a 1/64 px step snapping to it first. A cell engine **must** then
round a layout length up to whole cells with the canvas's cell size in 1/64
px.

_Rationale:_ Rounding up guarantees that a box granted a paragraph's own
max-content width holds it on one line; rounding down breaks a line that
fitted. The snap absorbs float noise in a scaled width.

**STX9: The width laid out is the width granted.** A paragraph **must** be
broken at exactly the content width its frame was given, as a layout length
converted to pixels, for both the height query and paint. Given at least its
max-content width, it **must** lay out on one line.

**STX10: No oscillation.** A greedily broken paragraph's height **must** be
non-increasing in the width it is asked at, and the same at the same width on
every frame, whichever way a resize approached it; a paragraph opted into
optimal breaking is bound by `STX30` instead, and an estimate is replaced only
as `STX32` says. A choice whose room depends on a paragraph (a clamp's "more"
control, a popup's side) **must not** judge that room by a measurement its own
choice changes; it judges against the worst case or at the full width. A
scroll view over prose **must** draw the overlay bar of
[`SCV13`](./containers.md), which takes no content column and expands under
the pointer through [`SCV10`](./containers.md)'s frame composition, so the
width its text is laid out at never depends on whether a bar is shown.

_Rationale:_ Greedy breaking is monotone in width, so the first rule holds
without memory of the last frame. The second is the rule UI-Q9's round 4
proposed for size-chosen structures: its prototype's scroll bar over wrapped
text flipped on and off along a width sweep until judged at the full width.
The overlay bar removes that choice from scroll views altogether, with no
gutter reserved at every width (SD14).

**STX30: Optimal breaking settles.** A widget **may** opt a paragraph into
optimal breaking (`OptimalBreaker`); greedy breaking stays the default (SD5).
An opted-in paragraph **must** be broken greedily while the width it is
granted is changing, through a live resize or a transition animating its box,
and **must** switch to the optimal plan only once that width has held for the
host's live-resize settle interval (hue's `ResizeDebounce` holds four frames).
Layout's queries and paint **must** read the plan shown, through one
computation (`STX6`). Switching plans **must not** change the width allocated
to the paragraph's box; a height it changes is a relayout under `STX32`'s
anchor. At a settled width the optimal plan **must** be the same on every
frame.

_Rationale:_ Knuth–Plass is not monotone in width: a wider column can take
more lines. Showing the greedy plan while the width moves keeps a resize
monotone, and fixing the box's width while the plan changes keeps the height
change from feeding back into the width (SD12).

**STX11: One measurer shape for both arms.** The cell arm and the shaped arm
**must** satisfy the same measurer interface and the same queries. On a cell
target the answers come from base's cell wrapping under the target's width
profile ([`GLY6`](../design-system/glyphs.md#typography-and-sizing)), in whole
cells, with no text-layout call.

_Rationale:_ Text-layout's cell-grid mode (TL-M2) is not scheduled, and
text-layout's own contract lets a base-only terminal consumer stay base-only
(TL-036). One interface keeps the widget code target-free.

**STX12: Line height and rows.** A paragraph's line height **must** come from
its role's typography in the theme (SD13): each font role carries its own
line height, as a multiple of the size, and **may** carry a default type step
that a run naming its own step overrides. The size is the type step's, and
the line height is converted to 1/64 px at that size. A role whose theme sets
no line height uses its first face's own line spacing (ascender, descender
and line gap). A paragraph's height in rows on a cell engine is its height
rounded up to whole cells; its first line's baseline follows CSS half-leading
(`baseline`), so runs that share a line share a baseline (`GLY10`).

## 4. Painting

A **glyph run** is what paint receives for one run of one line: a face, a pen
origin, and a sequence of glyph records (glyph id, position relative to the
origin, and the byte offset of the cluster it belongs to). Glyph runs live in a
side table of the display list; the operation that names them stays a fixed
size.

**STX13: Measured lines, measured glyphs.** For each paragraph, paint **must**
emit the lines `STX6` derived for the width layout granted, each line's runs
in visual order (`lineRuns`), and for each run the glyphs preparation shaped
for its bytes (`TextEngine.glyphCapture`), justification and letter spacing
applied as measured. Paint **must not** shape, measure or re-break text.

**STX14: Exact positions.** Glyph positions **must** be accumulated across a
line without rounding and converted to the grid the canvas draws at (whole
device pixels, on the native window) once per glyph from the accumulated
position, never by summing rounded advances (text-layout TL-019). The size
**must** be rounded to 1/64 px before the paragraph is prepared, so it is
measured at the size it is drawn at.
The last glyph's end **must** equal the line's measured width to within the
rounding of that conversion.

**STX15: A self-contained display list.** The display list **must** carry the
glyph records it paints, copied into the frame's own storage, each run with
its face: the font file's bytes, the index, the coordinates and the size. The
bytes are the one thing borrowed, from the host that keeps them loaded
(`STX23`); a buffer that keeps its operations where the collector does not
look **must** hold them itself until it is reset. A backend **must not** need
text-layout, the store or the theme to draw a glyph run (`TGT2`).

_Rationale:_ A recorded display list is a test's whole observation, and the
TUI compositor and the HTML interpreter treat it as a value. Copying only the
visible lines' glyphs costs little against preparation; borrowing the store's
arrays instead is a revisit condition, not the default.

**STX16: Drawing glyph ids.** A canvas that declares glyph-run drawing
**must** draw each glyph record's glyph id from that face at that size through
`sparkles:font`'s glyph source, at the recorded position, with no shaping
call. Colour, underline and link identity come from the operation's resolved
ink. White space inside a line is a run without glyphs, so a background or an
underline runs on under it. A canvas with room for a fixed number of faces
**must** give a paragraph's place to another when it is full, never one an
application holds a handle to.

**STX17: Inside the rect.** No pixel of a paragraph **may** be painted outside
its frame's rectangle. Lines beyond the frame's height **must** be culled or
clipped; a clamped paragraph's last visible line **must** be laid out again at
its width less the ellipsis's, and that re-laid line is the one both measured
and painted.

**STX18: Declared degradation.** A target that does not declare glyph-run
drawing, or whose role resolution finds no face, **must** lay the widget out
and paint it as cell text in the same rectangle, without visual reordering
(text-layout TL-052), and report `monospaceDocs` or `missingFace` through the
degradation record.

**STX19: Per-target behaviour.** Each target behaves as follows:

| Target                    | Paragraph drawn as                                                                  | Measure equals paint                          |
| ------------------------- | ----------------------------------------------------------------------------------- | --------------------------------------------- |
| Native window (ui-vulkan) | glyph runs, drawn from glyph ids through the flow faces the canvas already binds    | required (`STX13`–`STX16`)                    |
| raylib window             | cell text until raylib is retired (SD9); its interface face does not draw glyph ids | not claimed; `monospaceDocs` is reported      |
| SDL3 window               | draws no text of its own; whichever renderer it hosts answers for it                | the hosted renderer's                         |
| Terminal (ui-tui)         | cell text under the grid's width profile, in the same rect                          | cell measure equals cell paint, as today      |
| HTML                      | the text and its role's CSS font, laid out by the browser                           | not claimed; a static page has no layout here |
| Recording canvas (tests)  | the glyph runs and their side table, recorded as data                               | checked by the properties of §10              |

## 5. Fonts

**STX20: Faces come from roles.** A widget **must** name a run's font role
and type step only. There **must** be one `FontRole` enum, in
`sparkles.ui.theme`, that runs and the theme both name: the roles of a run
(`inherit`, `code`, `ui`, `uiMono`) and of the theme (`body`, `code`,
`heading`) together, with a run's `docs` role being the theme's `body`. The
theme's per-role tables cover every role but `inherit`, which a run resolves
to its enclosing run's role (SD10). Code inside prose **must** take the type step
of the paragraph it is in. The host **must** resolve the role through the theme's
font channel to a font request, a fallback chain and code-point routes
(`GLY11`), open the faces into the store's engine, and hand text-layout a font
stack and a size; the size **must** follow the type step, the display's
density and, where the host sets it, the cell font (`uiFollowsCellFont`).

**STX21: Fallback inside the paragraph.** Within a paragraph a cluster's face
**must** be chosen by text-layout's font stack, with the role's chain as the
stack and its emoji face last. A run may therefore mix faces; each glyph run
names one. A host's chain can hold a face for every script it found, more than
an engine has room for, so a paragraph's stack **must** open only those its own
text needs: for each cluster the primary faces lack, the first in the chain
that has it. A chain of any length **must not** make a paragraph fall back to
cells.

**STX22: Inline styles are items.** Emphasis, strong text, links and inline
code inside a paragraph **must** be inline items of one prepared paragraph
(`prepareInline`), each with its own resolved stack; inline code takes the
code role's face. Emphasis **must** take the family's italic file, or else its
`ital` or `slnt` axis, and strong text its bold file or `wght` axis; a family
with neither shows the text in the nearest style it has. An item a widget
holds together (`noBreak`) keeps its own spaces and the breaks at its edges
(text-layout's `nowrap`). A code block, a table of values or anything compared
character by character stays a cell-scoped subtree (`GLY13`, D64).

**STX23: Face lifetime.** A face opened into the store's engine **must**
outlive every entry and every canvas binding that names it. A zoom or density
change **must** produce new keys; it **must not** rescale an existing entry.

## 6. Room for interaction

Carets, selection, input methods and editing are not specified here; these
requirements keep the design from closing them off.

**STX24: Source positions survive.** The store **must** keep each entry's
source text and the widget's span table, and no toolkit interface **may**
present a prepared paragraph's byte offset as a source offset. Text-layout
offsets index its normalized text (TL-005 is open), so a later caret maps
through that table.

**STX25: Cluster identities in glyph records.** Every glyph record **must**
carry the byte offset of its shaping cluster, so a later hit-test or selection
reads clusters from the painted record instead of shaping again (TL-023,
TL-025).

**STX26: The committed lines are recorded.** The frame **must** record, for
each painted paragraph, its handle, the width it was broken at and its lines'
cursors, so a pointer event resolves against the lines that were on screen.
Editable prose **must** take its caret motion, its clicks and its caret's place
from those lines too ([`EDT7`](./editor.md)): the caret stands at a cluster's
edge, a host draws it there and hands that place to the input method
([`EDI6`](./editor.md)).

**STX27: A paint order for selection.** Within a paragraph's operations,
backgrounds (selection, search hits) **must** be able to precede the glyph
runs and decorations (carets, composition underlines) follow them, without a
change to how a glyph run is recorded. A selection **must not** split a run: the
letters stay where they were, kerned and joined as before.

**STX28: Paragraph granularity.** An entry **must** be one paragraph, not a
document. A document view keys each block separately, so an edit re-prepares
only the paragraphs it touched.

## 7. First consumers

The consumers come in this order. Each later one reuses the earlier ones'
work.

1. **Documentation paragraphs (`GLY7`).** A paragraph widget in the body role
   at the body step: greedy breaking, the four queries, glyph runs on the
   native window, cell text elsewhere. It needs `STX1`–`STX19`, `STX29` and
   the body role's resolution and typography (`STX12`, `STX20`, `STX21`),
   with plain text only. Its first page is a ui-gallery page that shows one
   paragraph at every type step beside its cell rendering.
2. **hue's doc popups.** `viewHoverPopup` sends a symbol's documentation
   through `viewMarkdownInto` in the body role as cell-wrapped rich spans. The
   popup needs max-content to shrink-wrap a short comment and
   min-content to bound its width (hue `SIG1`: the popup's width is the
   smaller of the theme metric and the cells available), height at that width,
   a line budget for its height cap with an ellipsis (`STX17`), and inline
   items for code spans, emphasis and links (`STX22`). The signature line stays
   in the code role on the grid. A popup's text changes with the symbol, so it
   exercises the store's turnover on every hover, and a popup reopened within
   the retention budget prepares nothing (`STX29`).
3. **doc-view's Markdown.** `sparkles:source-view`'s Markdown view builds
   prose as rich spans with a hanging indent; doc-view swaps in a proportional
   measurer through `DelegateMeasure`. A document needs everything above plus
   per-line widths for hanging indents (`nextLine` at the first line's width,
   then the rest), headings at the title step, table cells sized by the track
   sizer from min- and max-content (`LAY9`), link targets from a run's item,
   the retention budget (`STX29`), visible paragraphs prepared first with the
   rest on workers and estimated until they finish (`STX31`, `STX32`), and
   the overlay scroll bar (`STX10`). Code blocks stay cell-scoped (`GLY13`).
4. **ui-gallery.** The catalog shows every paragraph variant under each
   capability profile (`ui-gallery --profile`) and carries M9's screenshot
   A/B gate: the native window against the cell rendering of the same pages,
   every paragraph inside its rect.

## 8. Performance budget

The measured column is evidence; the budget column holds on the reference host
(STX-M0's [experiment](../../research/text-layout/experiments/ui-budget/results.txt):
hue's 1,245 documentation comments as popups and a 100 KiB Markdown document, in
the bundled faces, glyphs captured). Text-layout's figures are from
the [comparison with pretext](../../research/text-layout/comparison.md), real
fonts (Noto Serif with Arabic, Devanagari and CJK fallbacks), LDC `checked`;
the UI-Q9 figures are round 4's variant F, which put text-layout behind a
prototype layout engine.

| Work                            | Measured                                                                                             | Budget                                                                                                                   |
| ------------------------------- | ---------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| Preparing new text              | 125 (English) to 485 (Chinese) ns per UTF-16 unit                                                    | a hover popup of 4 KiB prepares in ≤ 2 ms cold; none in a steady frame (hard: counted, `STX3`)                           |
| A popup, faces open             | cold: 0.1 ms under 256 bytes, 0.3 ms to 1 KiB, 1.3 ms at worst to 4 KiB; words seen: 0.8 ms at worst | as above                                                                                                                 |
| A 100 KiB document              | 29 ms cold; its 735 lines counted at a new width in 41 µs                                            | on workers past the viewport (`STX31`)                                                                                   |
| Preparing text seen before      | 49 to 162 ns per unit into a new paragraph; 39 to 141 into reused storage                            | reuse storage on re-preparation                                                                                          |
| hue's window, 100 KiB document  | p95 4.5 ms a frame scrolling and 5.0 ms while the width changes; in cells 4.5 ms                     | no slower than in cells                                                                                                  |
| A line count at a new width     | 0.19 to 0.62 ns per unit                                                                             | a resize frame of a 100 KiB document's visible paragraphs ≤ 1 ms                                                         |
| All lines with their text       | 0.86 to 2.67 ns per unit                                                                             | paint of a screen of prose ≤ 0.5 ms before rasterization                                                                 |
| Opening an engine               | about 70 k instructions (UI-Q9 F); faces about 3 ms for the chat demo's set                          | once per store, at the host's start                                                                                      |
| Steady frames, text-heavy pages | UI-Q9 F: layout −6 to −14 %, whole frame +5 to +11 % (paint records the runs)                        | ≤ +10 % instructions against the same page on the cell path                                                              |
| Cold frames                     | UI-Q9 F: +180 to +245 % on its text pages (preparation)                                              | covered by the popup and document bounds                                                                                 |
| Memory                          | 15 to 20 bytes per unit prepared (Latin, Arabic, Devanagari); 35 for Chinese                         | `STX29`'s default: 8 MiB, twice hue's whole popup corpus (3 MiB) and a 100 KiB document with its glyphs (2 MiB) together |
| Glyph capture                   | one extra shaping call per measured run while preparing (the run cache keeps no glyphs)              | removed when the run cache keeps glyphs (text-layout, not this page)                                                     |

The 10,000-message chat port shows what a document-sized load costs: 38 ms of
preparation on four workers and 0.9 ms for its worst resize frame's layout.
A document that large cannot be prepared synchronously within a frame, which
is why `STX31` prepares what is visible first and hands the rest to workers.

## 9. Delivery slices

Each slice is accepted only by its listed evidence. Progress is recorded in
the design system's [plan](../design-system/PLAN.md), M9.

**STX-M0: The budget.** A measurement on the reference host prepares the
hover popups of hue's own D sources (the popup corpus) and a 100 KiB Markdown
document with the bundled faces; the proposed budgets of §8 are accepted or
revised from it, and it proposes the default retention budget (`STX29`) from
the bytes the corpus and the document hold prepared. A feasibility check draws
one captured glyph run through the native canvas by glyph id.
_Excludes:_ any toolkit code.

**STX-M1: The store and the measure seam.** `STX1`–`STX12` and `STX29` on
the cell engine of `LAY3` (SD15). `sparkles:ui` holds the seam, an interface a
measurer may carry (`sparkles.ui.paragraph`), and stays free of text-layout;
the store over it is `sparkles:ui-app`'s, with the host that owns it. No new
widget: a wrapping text or rich node in the body role is a paragraph where the
host sets it. Gates:

- `ui.paragraph.store.preparesOncePerKey`: a 1 px resize sweep and a steady
  run prepare nothing after the first frame (counter);
- `ui.paragraph.store.staleHandleReadsNothing`: a handle from a replaced slot
  fails as stale;
- `ui.paragraph.store.evictsLeastRecentlyUsedPastBudget`: entries the frame
  dropped stay until the budget is passed, then leave oldest first, and none
  the frame names leaves;
- `ui.paragraph.measure.widthsAndRows` and
  `ui.paragraph.measure.spansHangAndRefuse`: the answers for known text, and
  what stays in cells;
- over generated paragraphs, in `ui.paragraph.property.measureEqualsPaint`: a
  paragraph's max-content width breaks only where its text says to, its rows
  round up, and every width of a sweep down and up gives the same rows both
  ways, non-increasing in width;
- a measurer that carries no paragraphs, as every cell target's, lays out by
  the code it had (`ui.layout.paragraphs.areMeasuredByTheirHost`).

_Excludes:_ painting glyph runs, fonts beyond one fixed stack, the theme's
per-role typography (`STX12` reads one fixed line height until STX-M2),
workers (`STX31`).

**STX-M2: Painting what was measured, and `GLY7`.** `STX13`–`STX21` on the
native window; the one `FontRole` enum and the theme's per-role typography
(`STX20`, `STX12`; SD10, SD13), the body role resolved through the theme; the
gallery page of §7.1. This slice delivers the renderer half of text-layout's
[step 2](../text-layout/PLAN.md#delivery-order-after-the-slice). Gates:

- `ui.paragraph.property.measureEqualsPaint`: generated paragraphs of mixed
  spans, scripts, steps, hanging indents and alignments (quick tier in every
  run, deep tier `@slow`), laid out through the widget at random widths; every
  painted line lies within its measured width (`STX14`) and in the frame
  (`STX17`). Text-layout's own generator covers shaping and breaking below it;
- text-layout's own `text_layout.property.realFonts` and
  `text_layout.property.sharedGlyphRegressions` green on the same revision;
- `ui_vulkan.canvas.glyphRunDrawsWithoutShaping`: the canvas's shaping counter
  stays at zero while it draws a frame of glyph runs, and the pixels match a
  reference drawn from the same glyph ids;
- `theme_file.typography.lineHeightsRoundTrip` and
  `ui.paragraph.host.setsProseInItsFaces`: a run's role and the theme's are
  one type, and a theme's line height for the body role sets a paragraph's
  line pitch;
- the M9 screenshot A/B on the gallery page; and on every cell target the
  page's `baseline` fences unchanged.

_Excludes:_ popups, documents, the ellipsis on a clamped line (STX-M3), and
the theme choosing the face: the body role is the host's interface face until
`GLY11`'s font requests are resolved through `sparkles:font`.

**STX-M3: hue's doc popups.** `STX22`, the line budget with ellipsis, inline
items in the Markdown view's prose, the popup sizing of §7.2. Gates: the
popup corpus of STX-M0 at three widths each, every popup inside its rect and
within its budget; the cold-open budget of §8 met on the reference host; a
popup reopened within the retention budget prepares nothing (counter); the
popup's cell rendering unchanged on the terminal.
_Excludes:_ long documents.
_State:_ delivered. A popup is set, ends in an ellipsis where its box is too low
(`ui.paragraph.paint.lastLineOfALowBoxEndsInAnEllipsis`), and its text is
selected letter by letter; §8 holds its cold budget. What a popup reopened
prepares is counted for the store
(`ui.paragraph.store.evictsLeastRecentlyUsedPastBudget`), and rows and rects are
held over generated paragraphs (`ui.paragraph.property.measureEqualsPaint`). Not
run: the popup corpus itself at three widths.

**STX-M4: doc-view's Markdown.** Hanging indents, headings, table cells,
links, background preparation and estimates (`STX31`, `STX32`), the overlay
scroll bar over prose (`STX10`). Gates: the browser oracle (below) over a
Markdown corpus of English, mixed-direction and CJK prose, recorded as
evidence; a scroll and resize run over a 100 KiB document within §8's
budgets; `ui.paragraph.document.estimateSettlesAnchored`: while the workers
finish a 100 KiB document, the first visible line's start stays at the same
screen position on every frame; doc-view's raylib measurer removed from the
native path (text-layout TL-036).
_Excludes:_ editing.
_State:_ partial. Prose, headings, lists, links, search, selection and scrolling
read the host's paragraphs (`viewer_model.setProse.readsTheHostsParagraphs`), and
the first visible line holds while estimates settle
(`viewer_model.setProse.estimateSettlesAnchored`). §8 has the run over a 100 KiB
document. Open:

- table cells are measured and set in cells;
- `STX31`'s workers: what is visible is prepared first, and the rest a slice of
  each frame on the UI thread;
- `STX20`: a heading takes the body role's faces at its own step, not a family a
  theme gives headings;
- the browser oracle over a Markdown corpus.

**STX-M5: The catalog and the cutover.** The ui-gallery catalog page of
§7.4 under every profile, and TL-036's cleanup: no proportional prose on the
native window measured or drawn by any helper other than this path. The raylib
arm keeps docs prose on the cell path and reports `monospaceDocs` (SD9).
_State:_ partial. The gallery's Text page shows prose at every type step beside
its cells, and a note to edit; its fences are held under each profile
(`ui_gallery.render.profileGoldens`). Nothing else measures or draws proportional
prose on the native window. hue's picker preview and the panes drawn as cells
still show documents in the cell font.

`STX30` belongs to no slice: it is delivered with the first widget that opts
into optimal breaking, gated by `ui.paragraph.optimal.greedyUntilSettled`, a
live-resize sweep that shows the greedy plan on every frame of the sweep, the
optimal plan once the width has settled, and the box's width unchanged by the
switch.

## 10. Oracles

- **Measure equals paint** is checked against the glyph records themselves:
  the sum the painter will draw is compared with the width layout used, for
  paragraphs text-layout's harness generates (scripts, bidi, fallback, tabs,
  soft hyphens, letter spacing, padding). The oracle is independent of the
  painter because it reads the recorded data, not the canvas's code.
- **Inside the rect** is a containment check over every recorded glyph's ink
  box against its frame, and, on the native window, over the rendered pixels
  outside every paragraph's frame.
- **Line breaks** are compared with the three-browser vote of
  [text-layout's browser oracle](../../research/text-layout/browser-oracle.md),
  where the vote agrees. It needs browsers the CI shell does not carry, so it is
  a recorded run, not a CI job; a skipped run is not a pass.
- **Stability** is a sweep: the same widths visited upward, downward and on a
  fresh store must give the same rows.
- **Cell targets** keep their existing golden fences; a changed fence on a
  cell target is a regression unless a requirement here explains it.

## 11. Decisions

SD1–SD7 are `proposed` until the owner accepts this page. SD8–SD15 are
`accepted`: the owner decided them on 2026-12-16, and each answers the open
question its row names.

| ID   | Question                                                                     | Alternatives                                                                                           | Choice                                                                                                                                                                                                                                                                                                                                   | Revisit when                                                                  |
| ---- | ---------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------- |
| SD1  | Who owns a prepared paragraph?                                               | the widget's memo; a process-wide cache; the host's store                                              | **the host's store**, one per UI thread (`STX1`), its workers' engines with it (SD11)                                                                                                                                                                                                                                                    | a worker needs entries of its own, not handed to the UI thread's store        |
| SD2  | How does paint reach the glyphs?                                             | the op names the store's entry; the op borrows the store's arrays; copy                                | **copy the visible glyphs** into the display list (`STX15`)                                                                                                                                                                                                                                                                              | profiling shows the copy                                                      |
| SD3  | In which unit does the seam round?                                           | cells directly; 1/64 px then cells                                                                     | **1/64 px, then cells** (`STX8`), so the same measurer serves a 1/64 px engine unchanged                                                                                                                                                                                                                                                 | —                                                                             |
| SD4  | Prepare at a reference size and scale?                                       | reference size (UI-Q9 F); the actual size in the key                                                   | **the actual size in the key** (`STX2`, `STX23`): padding and letter spacing do not scale, and sizes change on zoom, not per frame                                                                                                                                                                                                       | the toolkit gains fluid type                                                  |
| SD5  | Which breaker do widgets use?                                                | greedy; Knuth–Plass                                                                                    | **greedy**: it is monotone in width (`STX10`)                                                                                                                                                                                                                                                                                            | a consumer needs optimal breaking during a resize (SD12)                      |
| SD6  | What does a cell target draw?                                                | text-layout's cell-grid mode; base's cell wrapping                                                     | **base's cell wrapping** through the same interface (`STX11`)                                                                                                                                                                                                                                                                            | text-layout TL-M2 is scheduled                                                |
| SD7  | What is an entry?                                                            | a document; a paragraph                                                                                | **a paragraph** (`STX28`)                                                                                                                                                                                                                                                                                                                | —                                                                             |
| SD8  | How long does the store keep an entry the frame no longer names? (Q1)        | one frame; a byte budget with least-recently-used eviction; a budget the application sets              | **a byte budget, least recently used evicted first**, with a toolkit default an application can replace (`STX29`); STX-M0 measures and proposes the default (owner, 2026-12-16)                                                                                                                                                          | the default budget evicts entries a consumer reopens within a session         |
| SD9  | Does the raylib arm draw glyph ids? (Q2)                                     | teach `sparkles:raylib-text` to draw glyph ids; keep docs prose on the cell path                       | **the cell path until raylib is retired**, reporting `monospaceDocs` (`STX19`, STX-M5) (owner, 2026-12-16)                                                                                                                                                                                                                               | raylib's retirement is abandoned                                              |
| SD10 | Are a run's `FontRole` and the theme's one enum? (Q3)                        | two enums with a mapping; one enum                                                                     | **one enum**, in `sparkles.ui.theme`: the union of a run's roles and the theme's, a run's `docs` becoming the theme's `body` (`STX20`); it lands in STX-M2 (owner, 2026-12-16)                                                                                                                                                           | —                                                                             |
| SD11 | How is a document too long for one frame prepared? (Q4)                      | visible paragraphs first with estimated heights for the rest; worker threads with an engine each; both | **both**: the visible paragraphs on the UI thread, the rest on the store's workers, each with its own engine as the Markdown Chat's are, estimates replaced under a scroll anchor on the first visible line (`STX31`, `STX32`) (owner, 2026-12-16)                                                                                       | a document's visible part cannot be prepared within a frame                   |
| SD12 | May widgets break optimally? (Q5)                                            | never; always for justified prose; opt-in with a stability rule                                        | **opt-in, greedy while the width moves and optimal once it has settled**, the box's width fixed across the switch (`STX30`); greedy stays the default (SD5). Constraining the optimal plan to the greedy plan's line count would make the switch change no height, but `OptimalBreaker` has no line-count constraint (owner, 2026-12-16) | text-layout's optimal breaker gains a line-count constraint (TeX's looseness) |
| SD13 | What line height does a role have, and where does it live? (Q6)              | a constant in the toolkit; the face's own spacing; per-role typography in the theme                    | **per-role typography in the theme**: each role carries its line height and may carry a default type step (`STX12`), extending design-system [D63](../design-system/decisions.md) as its D66 records (owner, 2026-12-16)                                                                                                                 | —                                                                             |
| SD14 | How does a scroll view over prose keep its bar out of the text's width? (Q7) | reserve the bar's gutter at every width; judge the bar at the full width; the overlay bar              | **the overlay bar** of [`SCV13`](./containers.md), expanding on hover through [`SCV10`](./containers.md): it takes no content column, so no gutter is reserved and `STX10`'s second rule holds (owner, 2026-12-16)                                                                                                                       | a target cannot draw a bar over its content                                   |
| SD15 | Which layout engine does this start on? (Q8)                                 | the cell engine of `LAY3`; the authoring engine's 1/64 px geometry                                     | **the cell engine**: answers in 1/64 px rounded up to whole cells, moving to 1/64 px geometry with the authoring engine and no change to the measurer (SD3); STX-M1 lands on the cell engine (owner, 2026-12-16)                                                                                                                         | —                                                                             |

## 12. Open questions

None is open. The owner decided Q1–Q8 on 2026-12-16; §11 records them as
SD8–SD15, each row naming the question it answers.

→ [Layout](./layout.md) · [Backends](./backends.md) · [Design-system glyphs](../design-system/glyphs.md) · [text-layout plan](../text-layout/PLAN.md)
