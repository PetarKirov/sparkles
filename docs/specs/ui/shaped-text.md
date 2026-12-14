---
status: draft
owner: sparkles:ui
reviewed: 2026-12-14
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
alternatives are §11, and the questions only the owner can answer are §12.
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
   `GLY11`).

## 2. Ownership and lifetime

The **paragraph store** is a retained object owned by the host that runs the
frame loop. It holds one `TextEngine` from text-layout, the faces opened into
it, and the **entries**: one prepared paragraph each, with its key and what is
derived from it. A **paragraph handle** names an entry: a slot index and a
generation number that changes whenever the slot is reused.

**STX1: Host-owned store.** Each host frame loop **must** own at most one
paragraph store per UI thread, kept across frames beside its layout store.
A widget, a component's memo and the widget tree **must not** own a prepared
paragraph, and no store **may** be process-global.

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
revision. Preparation **must** happen only while the frame is built; layout's
queries and paint **must not** prepare.

**STX4: Handles, not slices.** A frame record, a display-list operation or a
hit target **must** name a paragraph by handle and by integer positions (line
index, text-layout cursor, byte offset), never by a slice of the prepared
paragraph. Resolving a handle whose generation no longer matches **must**
fail as stale and read nothing of the slot.

_Rationale:_ Re-preparing a paragraph invalidates every slice borrowed from
it. That is accepted rather than engineered away: frames hold ids, and the
store's phase rule (`STX5`) says when a borrowed slice may be read.

**STX5: Phases.** Within one frame, entries **may** be added during the build;
from the end of the build until the frame's paint has been recorded by the
canvas, no entry **may** be replaced or freed. Entries the committed frame did
not name **may** be released only after that, subject to the retention policy
(open question [Q1](#_12-open-questions)).

**STX6: Derived lines.** For each entry the store **must** keep the line
breaks of every width asked in the current frame, keyed by the entry's
`Prepared.revision` and the width in 1/64 px, so the height query and paint
read one computation.

## 3. Measuring for layout

Text-layout measures in `float` pixels at the item's font size. The toolkit's
engine measures in integer cells (`LAY3`), and the
[authoring prototype](../../research/ui-authoring/index.md)'s engine in
integer 1/64 px. The **layout length** below is an integer count of 1/64 px.

**STX7: The queries.** A paragraph measurer **must** answer, for a handle:
min-content (`Prepared.minContent`), max-content (`naturalWidth`), the line
count, height and first and last baselines at a width (`countLines` and
`baseline` over the role's line height), and the line count at a width under a
line budget (`countLines` with a budget). Each answer **must** be a function of
the handle's entry and the width alone.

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

**STX10: No oscillation.** A paragraph's height **must** be non-increasing in
the width it is asked at, and the same at the same width on every frame,
whichever way a resize approached it. A choice whose room depends on a
paragraph (a scroll bar, a clamp's "more" control, a popup's side) **must not**
judge that room by a measurement its own choice changes; it judges against the
worst case or at the full width.

_Rationale:_ Greedy breaking is monotone in width, so the first rule holds
without memory of the last frame. The second is the rule UI-Q9's round 4
proposed for size-chosen structures: its prototype's scroll bar over wrapped
text flipped on and off along a width sweep until judged at the full width.

**STX11: One measurer shape for both arms.** The cell arm and the shaped arm
**must** satisfy the same measurer interface and the same queries. On a cell
target the answers come from base's cell wrapping under the target's width
profile ([`GLY6`](../design-system/glyphs.md#typography-and-sizing)), in whole
cells, with no text-layout call.

_Rationale:_ Text-layout's cell-grid mode (TL-M2) is not scheduled, and
text-layout's own contract lets a base-only terminal consumer stay base-only
(TL-036). One interface keeps the widget code target-free.

**STX12: Line height and rows.** A paragraph's line height **must** come from
its role and type step, in 1/64 px. Its height in rows on a cell engine is the
height rounded up to whole cells; its first line's baseline follows CSS
half-leading (`baseline`), so runs that share a line share a baseline
(`GLY10`).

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
line without rounding and converted to device 1/64 px once per glyph from the
accumulated position, never by summing rounded advances (text-layout TL-019).
The last glyph's end **must** equal the line's measured width to within the
rounding of that conversion.

**STX15: A self-contained display list.** The display list **must** carry the
glyph records it paints, copied into the frame's own storage, and a face table
naming each face by content hash, index, coordinates and size. A backend
**must not** need text-layout, the store or the theme to draw a glyph run
(`TGT2`).

_Rationale:_ A recorded display list is a test's whole observation, and the
TUI compositor and the HTML interpreter treat it as a value. Copying only the
visible lines' glyphs costs little against preparation; borrowing the store's
arrays instead is a revisit condition, not the default.

**STX16: Drawing glyph ids.** A canvas that declares glyph-run drawing
**must** draw each glyph record's glyph id from that face at that size through
`sparkles:font`'s glyph source, at the recorded position, with no shaping
call. Colour, underline and link identity come from the operation's resolved
ink.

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

| Target                    | Paragraph drawn as                                                                                             | Measure equals paint                          |
| ------------------------- | -------------------------------------------------------------------------------------------------------------- | --------------------------------------------- |
| Native window (ui-vulkan) | glyph runs, drawn from glyph ids through the flow faces the canvas already binds                               | required (`STX13`–`STX16`)                    |
| raylib window             | cell text until open question [Q2](#_12-open-questions) is decided; its interface face does not draw glyph ids | not claimed; the degradation is reported      |
| SDL3 window               | draws no text of its own; whichever renderer it hosts answers for it                                           | the hosted renderer's                         |
| Terminal (ui-tui)         | cell text under the grid's width profile, in the same rect                                                     | cell measure equals cell paint, as today      |
| HTML                      | the text and its role's CSS font, laid out by the browser                                                      | not claimed; a static page has no layout here |
| Recording canvas (tests)  | the glyph runs and their side table, recorded as data                                                          | checked by the properties of §10              |

## 5. Fonts

**STX20: Faces come from roles.** A widget **must** name a run's font role
and type step only. The host **must** resolve the role through the theme's
font channel to a font request, a fallback chain and code-point routes
(`GLY11`), open the faces into the store's engine, and hand text-layout a font
stack and a size; the size **must** follow the type step, the display's
density and, where the host sets it, the cell font (`uiFollowsCellFont`).

**STX21: Fallback inside the paragraph.** Within a paragraph a cluster's face
**must** be chosen by text-layout's font stack, with the role's chain as the
stack and its emoji face last. A run may therefore mix faces; each glyph run
names one.

**STX22: Inline styles are items.** Emphasis, strong text, links and inline
code inside a paragraph **must** be inline items of one prepared paragraph
(`prepareInline`), each with its own resolved stack; inline code takes the
code role's face. A code block, a table of values or anything compared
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

**STX27: A paint order for selection.** Within a paragraph's operations,
backgrounds (selection, search hits) **must** be able to precede the glyph
runs and decorations (carets, composition underlines) follow them, without a
change to how a glyph run is recorded.

**STX28: Paragraph granularity.** An entry **must** be one paragraph, not a
document. A document view keys each block separately, so an edit re-prepares
only the paragraphs it touched.

## 7. First consumers

The consumers come in this order. Each later one reuses the earlier ones'
work.

1. **Documentation paragraphs (`GLY7`).** A paragraph widget in the docs role
   at the body step: greedy breaking, the four queries, glyph runs on the
   native window, cell text elsewhere. It needs `STX1`–`STX19` and the docs
   role's resolution (`STX20`, `STX21`), with plain text only. Its first page
   is a ui-gallery page that shows one paragraph at every type step beside its
   cell rendering.
2. **hue's doc popups.** `viewHoverPopup` sends a symbol's documentation
   through `viewMarkdownInto` with `FontRole.docs`, today as cell-wrapped rich
   spans. The popup needs max-content to shrink-wrap a short comment and
   min-content to bound its width (hue `SIG1`: the popup's width is the
   smaller of the theme metric and the cells available), height at that width,
   a line budget for its height cap with an ellipsis (`STX17`), and inline
   items for code spans, emphasis and links (`STX22`). The signature line stays
   in the code role on the grid. A popup's text changes with the symbol, so it
   exercises the store's turnover on every hover.
3. **doc-view's Markdown.** `sparkles:source-view`'s Markdown view builds
   prose as rich spans with a hanging indent; doc-view swaps in a proportional
   measurer through `DelegateMeasure`. A document needs everything above plus
   per-line widths for hanging indents (`nextLine` at the first line's width,
   then the rest), headings at the title step, table cells sized by the track
   sizer from min- and max-content (`LAY9`), link targets from a run's item,
   a retention policy for long documents ([Q1](#_12-open-questions)) and a
   bound on preparation per frame ([Q4](#_12-open-questions)). Code blocks stay
   cell-scoped (`GLY13`).
4. **ui-gallery.** The catalog shows every paragraph variant under each
   capability profile (`ui-gallery --profile`) and carries M9's screenshot
   A/B gate: the native window against the cell rendering of the same pages,
   every paragraph inside its rect.

## 8. Performance budget

The numbers below are measured, not required; §9's first slice turns them
into accepted thresholds on the reference host. Text-layout's figures are from
the [comparison with pretext](../../research/text-layout/comparison.md), real
fonts (Noto Serif with Arabic, Devanagari and CJK fallbacks), LDC `checked`;
the UI-Q9 figures are round 4's variant F, which put text-layout behind a
prototype layout engine.

| Work                            | Measured                                                                                | Proposed budget                                                                                |
| ------------------------------- | --------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| Preparing new text              | 125 (English) to 485 (Chinese) ns per UTF-16 unit                                       | a hover popup of 4 KiB prepares in ≤ 2 ms cold; none in a steady frame (hard: counted, `STX3`) |
| Preparing text seen before      | 49 to 162 ns per unit into a new paragraph; 39 to 141 into reused storage               | reuse storage on re-preparation                                                                |
| A line count at a new width     | 0.19 to 0.62 ns per unit                                                                | a resize frame of a 100 KiB document's visible paragraphs ≤ 1 ms                               |
| All lines with their text       | 0.86 to 2.67 ns per unit                                                                | paint of a screen of prose ≤ 0.5 ms before rasterization                                       |
| Opening an engine               | about 70 k instructions (UI-Q9 F); faces about 3 ms for the chat demo's set             | once per store, at the host's start                                                            |
| Steady frames, text-heavy pages | UI-Q9 F: layout −6 to −14 %, whole frame +5 to +11 % (paint records the runs)           | ≤ +10 % instructions against the same page on the cell path                                    |
| Cold frames                     | UI-Q9 F: +180 to +245 % on its text pages (preparation)                                 | covered by the popup and document bounds                                                       |
| Memory                          | 15 to 20 bytes per unit prepared (Latin, Arabic, Devanagari); 35 for Chinese            | retention bounded by [Q1](#_12-open-questions)'s policy                                        |
| Glyph capture                   | one extra shaping call per measured run while preparing (the run cache keeps no glyphs) | removed when the run cache keeps glyphs (text-layout, not this page)                           |

The 10,000-message chat port shows what a document-sized load costs: 38 ms of
preparation on four workers and 0.9 ms for its worst resize frame's layout.
A document that large cannot be prepared synchronously within a frame, which
is why [Q4](#_12-open-questions) exists.

## 9. Delivery slices

Each slice is accepted only by its listed evidence. Progress is recorded in
the design system's [plan](../design-system/PLAN.md), M9.

**STX-M0: Agreement and the budget.** The owner answers §12; a measurement on
the reference host prepares the hover popups of hue's own D sources (the
popup corpus) and a 100 KiB Markdown document with the bundled faces, and the
proposed budgets of §8 are accepted or revised from it. A feasibility check
draws one captured glyph run through the native canvas by glyph id.
_Excludes:_ any toolkit code.

**STX-M1: The store and the measure seam.** `STX1`–`STX12` in `sparkles:ui`,
the shaped measurer over text-layout and the cell measurer over base, a
paragraph widget in plain text, recorded through the recording canvas. Gates:

- `ui.paragraph.store.preparesOncePerKey`: a 1 px resize sweep and a steady
  run prepare nothing after the first frame (counter);
- `ui.paragraph.store.staleHandleReadsNothing`: a handle from a replaced slot
  fails as stale;
- `ui.paragraph.measure.maxContentHoldsOneLine` and
  `ui.paragraph.measure.roundsUp`: over text-layout's generated paragraphs;
- `ui.paragraph.measure.monotoneSweep`: every width of a 1 px sweep up and down
  gives the same rows both ways, non-increasing in width;
- the same queries' answers on the cell arm equal today's rich-span wrapping
  for the same text.

_Excludes:_ painting glyph runs, fonts beyond one fixed stack.

**STX-M2: Painting what was measured, and `GLY7`.** `STX13`–`STX21` on the
native window, the docs role resolved through the theme, the gallery page of
§7.1. This slice delivers the renderer half of text-layout's
[step 2](../text-layout/PLAN.md#delivery-order-after-the-slice). Gates:

- `ui.paragraph.property.measureEqualsPaint`: text-layout's property
  generator's paragraphs (quick tier in every run, deep tier `@slow`), laid
  out through the widget at random widths; every painted line's glyph records
  end at its measured width (`STX14`), and every glyph lies in the frame
  (`STX17`);
- text-layout's own `text_layout.property.realFonts` and
  `text_layout.property.sharedGlyphRegressions` green on the same revision;
- `ui_vulkan.canvas.glyphRunDrawsWithoutShaping`: the canvas's shaping counter
  stays at zero while it draws a frame of glyph runs, and the pixels match a
  reference drawn from the same glyph ids;
- the M9 screenshot A/B on the gallery page; and on every cell target the
  page's `baseline` fences unchanged.

_Excludes:_ inline items, popups, documents.

**STX-M3: hue's doc popups.** `STX22`, the line budget with ellipsis, inline
items in the Markdown view's prose, the popup sizing of §7.2. Gates: the
popup corpus of STX-M0 at three widths each, every popup inside its rect and
within its budget; the cold-open budget of §8 met on the reference host; the
popup's cell rendering unchanged on the terminal.
_Excludes:_ long documents.

**STX-M4: doc-view's Markdown.** Hanging indents, headings, table cells,
links, retention and the preparation bound. Gates: the browser oracle (below)
over a Markdown corpus of English, mixed-direction and CJK prose, recorded as
evidence; a scroll and resize run over a 100 KiB document within §8's
budgets; doc-view's raylib measurer removed from the native path (text-layout
TL-036).
_Excludes:_ editing.

**STX-M5: The catalog and the cutover.** The ui-gallery catalog page of
§7.4 under every profile, and TL-036's cleanup: no proportional prose on the
native window measured or drawn by any helper other than this path. The raylib
arm follows [Q2](#_12-open-questions)'s answer.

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

All decisions are `proposed` until the owner accepts this page.

| ID  | Question                               | Alternatives                                                            | Choice                                                                                                                             | Revisit when                                                                |
| --- | -------------------------------------- | ----------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------- |
| SD1 | Who owns a prepared paragraph?         | the widget's memo; a process-wide cache; the host's store               | **the host's store**, one per UI thread (`STX1`)                                                                                   | background preparation needs a store per worker ([Q4](#_12-open-questions)) |
| SD2 | How does paint reach the glyphs?       | the op names the store's entry; the op borrows the store's arrays; copy | **copy the visible glyphs** into the display list (`STX15`)                                                                        | profiling shows the copy                                                    |
| SD3 | In which unit does the seam round?     | cells directly; 1/64 px then cells                                      | **1/64 px, then cells** (`STX8`), so the same measurer serves a 1/64 px engine unchanged                                           | —                                                                           |
| SD4 | Prepare at a reference size and scale? | reference size (UI-Q9 F); the actual size in the key                    | **the actual size in the key** (`STX2`, `STX23`): padding and letter spacing do not scale, and sizes change on zoom, not per frame | the toolkit gains fluid type                                                |
| SD5 | Which breaker do widgets use?          | greedy; Knuth–Plass                                                     | **greedy**: it is monotone in width (`STX10`)                                                                                      | a consumer asks for justified prose ([Q5](#_12-open-questions))             |
| SD6 | What does a cell target draw?          | text-layout's cell-grid mode; base's cell wrapping                      | **base's cell wrapping** through the same interface (`STX11`)                                                                      | text-layout TL-M2 is scheduled                                              |
| SD7 | What is an entry?                      | a document; a paragraph                                                 | **a paragraph** (`STX28`)                                                                                                          | —                                                                           |

## 12. Open questions

| ID  | Question                                                                                                                                                                                                                                                         | Affects                | Resolver / decision point   |
| --- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------- | --------------------------- |
| Q1  | How long does the store keep an entry the frame no longer names: one frame, a byte budget with least-recently-used eviction, or a budget the application sets? A list scrolled back and a popup reopened both want the tail.                                     | `STX5`, STX-M3, STX-M4 | owner, STX-M0               |
| Q2  | Does the raylib arm learn to draw glyph ids (an addition to `sparkles:raylib-text`), or does it keep docs prose on the cell path until it is retired?                                                                                                            | `STX19`, STX-M5        | owner, before STX-M5        |
| Q3  | The toolkit has two `FontRole` enums: a run's (`inherit`, `code`, `docs`, `ui`, `uiMono`, in `sparkles.ui.style`) and the theme's (`body`, `code`, `heading`, in `sparkles.ui.theme`). Is a run's `docs` the theme's `body`, and does one enum absorb the other? | `STX20`, `GLY11`       | owner, STX-M2               |
| Q4  | A long document cannot be prepared within a frame. Prepare visible paragraphs first and estimate the rest, prepare on worker threads with an engine each (as the chat port does), or both?                                                                       | `STX1`, `STX3`, STX-M4 | owner, before STX-M4        |
| Q5  | Should widgets ever break optimally (justified prose)? Knuth–Plass is not monotone in width, so it would need its own stability rule.                                                                                                                            | `STX10`, SD5           | owner, when a consumer asks |
| Q6  | What line height does the docs role have, and where does it live? The theme carries families and roles, not per-role typography (D63), and a paragraph needs one.                                                                                                | `STX12`                | owner, STX-M2               |
| Q7  | Does a scroll view over prose reserve its bar's gutter at every width, which satisfies `STX10`'s second rule but changes today's scroll pages, or judge the bar at the full width?                                                                               | `STX10`, STX-M4        | owner, before STX-M4        |
| Q8  | Does this work start on the cell engine of `LAY3`, or wait for the authoring engine's 1/64 px geometry (UI-Q9's recommended variants)? The measurer serves both (SD3); the order decides where STX-M1 lands.                                                     | STX-M1                 | owner, STX-M0               |

→ [Layout](./layout.md) · [Backends](./backends.md) · [Design-system glyphs](../design-system/glyphs.md) · [text-layout plan](../text-layout/PLAN.md)
