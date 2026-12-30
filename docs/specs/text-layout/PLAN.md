---
status: draft
owner: sparkles:text-layout
reviewed: 2026-10-04
---

# `sparkles:text-layout` — Delivery plan

## Abstract

This plan delivers paragraph composition in independently executable slices. A
first shaped-flow slice over real fonts exists: it prepares a paragraph once and
lays it out at any width by arithmetic. The slices after it put a property and
differential harness around that slice in CI, give measurement and renderers one
shaped glyph-run contract, and move the engine into the toolkit's widgets before
interaction and publication interfaces. Fixed-object plans, cell-grid integration
and publication typography remain specified but unscheduled.

## Introduction

The [specification](./SPEC.md) owns the behavioral requirements, [testing](./testing.md)
owns acceptance scenarios and evidence, and [decisions](./decisions.md) owns the
architectural trade-offs. This is the sole milestone tracker for text-layout.

Its milestones keep the names the contract was planned with: Stage 0 review,
fixed-object plans (TL-M1), cell-grid integration (TL-M2), shaped flow (TL-M3),
interaction (TL-M4), publication typography (TL-M5) and the alternatives, page and
export handoff (TL-M6). Delivery did not follow that numbering. The first shaped
flow slice of TL-M3 shipped before TL-M1 and TL-M2, and the owner's order in
[§1](#delivery-order-after-the-slice) sequences what follows it. Sections 3–8 keep
each milestone's obligations and acceptance, whatever its place in that order.

## 1. Progress and dependencies

Approval of the scope, contract review, feasibility, the package's existence and
font integration are separate gates; passing one does not imply another.

| Gate                                                | State                                                                       | Passes when                                                                                                  |
| --------------------------------------------------- | --------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------ |
| Owner approves owned text foundations and this seam | passed (scope discussion, 2026-10-04)                                       | —                                                                                                            |
| Independent contract review of the specification    | passed through TL-038 ([testing](./testing.md#independent-contract-review)) | a recheck covers TL-039–TL-059, split from reviewed text, and TL-052's cell-grid reordering rule             |
| Owner acceptance of the specification               | pending                                                                     | the owner records acceptance after Stage 0's exit gate                                                       |
| `libs/font` exists with real shaping                | passed (font M4 and M7 delivered)                                           | [font M4](../font/PLAN.md#m4-shaping) and [font M7](../font/PLAN.md#m7-discovery-and-fallback) are delivered |
| `libs/text-layout` exists                           | passed (2026-12-09, the shaped-flow slice below)                            | a slice delivers its first executable paragraph operation                                                    |

The slices, in delivery order:

| Slice                                                     | State                                                                                       | Delivery prerequisite                                                                           |
| --------------------------------------------------------- | ------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| Stage 0: contract review and bounded feasibility          | contract review complete; feasibility pending                                               | Repaired-trace review recorded in testing.md; experiments require actual base/font capabilities |
| TL-M3: real shaped-flow paragraphs                        | in progress: [the slice](#the-delivered-slice) delivered, the rest open                     | Actual font M2/M4/M7; contextual measurement feasibility                                        |
| Steps 1–3 of [the order](#delivery-order-after-the-slice) | step 1 delivered; step 2's library half delivered; step 3 designed                          | The delivered slice; step 2 belongs to the UI-Q9 work, step 3 to design-system M9               |
| TL-M4: source/visual interaction and consumer cutover     | partial: [state](#state-of-tl-m4)                                                           | TL-M2/TL-M3 for each enabled mode; step 2's glyph-run contract                                  |
| TL-M6: alternatives, fragmentation and page/export seam   | text-layout's part delivered on [the slice](#the-delivered-slice): [state](#state-of-tl-m6) | Actual base exact alternatives; TL-M5 only for typography a request enables                     |

These milestones hold no place in the owner's order. Each starts only when the owner
schedules it or a consumer needs it:

| Slice                                                | State       | Delivery prerequisite                                   |
| ---------------------------------------------------- | ----------- | ------------------------------------------------------- |
| TL-M1: fixed-object plan and projections             | not started | Stage 0; actual base rich primitive/solver APIs         |
| TL-M2: analysis and cell-grid paragraph integration  | not started | Actual base owned Unicode/cell behavior and conformance |
| TL-M5: publication typography and object composition | not started | TL-M3/TL-M4; actual font publication capabilities       |

### The delivered slice

By the owner's decision, a pixel paragraph engine was delivered ahead of TL-M1 and
TL-M2 (2026-12-09), as `sparkles`' counterpart to pretext's prepare/layout split
([comparison](../../research/text-layout/comparison.md)). It is the first TL-M3
slice. It is not a TL-M1 deliverable, and TL-M1 is not renamed to cover it.

**What it implements.** Each item names the public entry point that carries it.

- **Preparation** (`prepare`, `prepareInline`). White space is normalized as CSS
  `white-space: normal` or `pre-wrap` does. Line-break opportunities come from
  base's UAX #14 (`lineOpportunities`), grapheme clusters from base, and bidi
  levels from base's UAX #9 (`resolveBidiParagraph`). The text is cut into
  _segments_, the units a line is filled with, each measured through
  `sparkles:font`'s HarfBuzz cluster shaper at any variable-font instance, shaped
  in its resolved direction, a script run at a time, in shaping calls of at most
  `maxClusterGlyphs` clusters. A `FontStack` picks a face per grapheme cluster.
  Inline items carry styled text, atomic runs, fixed-width objects, padding and
  letter spacing; soft hyphens, zero-width spaces, tabs and forced breaks are
  segments of their own.
- **Greedy layout** (`nextLine`, with `layout`, `lineStats`, `walkLines`,
  `naturalWidth` and `lineText` over it) at fixed or per-line widths. A word too
  wide for its line breaks between clusters shaping does not join. A chunked fast
  path fills lines whole chunks at a time and agrees with the segment walker.
- **Optimal breaking** (`OptimalBreaker`) lowers a prepared paragraph to boxes,
  glue and penalties for base's Knuth–Plass solver (`WrapSolver.knuthPlass`).
- **Paint** (`lineRuns`) yields a line's runs in visual order (UAX #9 L1 and L2),
  each a slice of the prepared text in one face at one level, justified on request
  within the breaker's shrink limit.
- **Width cache** (`RunCache`): each face caches run widths in design units by
  text and direction, independent of any paragraph, so one entry serves every
  pixel size.

**Against the contract.** Every requirement below was checked against the code at
`ed65b1bd5`. The table claims nothing for a requirement it does not name.

| Requirement                     | State in the slice | What the code does                                                                                                                                                                       |
| ------------------------------- | ------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| TL-001 unique owners            | met                | Unicode through base's UTF, grapheme, line-break, bidi and table modules; shaping through font's cluster shaper; no `std.uni` or `std.utf`                                               |
| TL-002 backend neutrality       | partial            | No window, GPU or atlas; widths are pixels at the caller's font size, with no separate device scale                                                                                      |
| TL-003 explicit mode            | open               | Shaped flow only, implicitly; no request names a mode, and there is no cell-grid mode                                                                                                    |
| TL-004 qualified identities     | open               | `Prepared.revision` is a process-unique preparation number used as a cache key; cursors and lines carry none, and nothing returns `staleIdentity`                                        |
| TL-005 no implicit editing      | open               | Preparation stores normalized text; its byte ranges index that text, not the source, with no provenance map                                                                              |
| TL-007 atomic effects           | open               | A failed preparation leaves the destination empty, not unchanged                                                                                                                         |
| TL-008 structured exhaustion    | partial            | `LayoutErrorKind` names eighteen failures; `staleIdentity`, `missingFont`, `workLimit` and the capacity outcomes are absent                                                              |
| TL-009, TL-039 declared limits  | open               | Limits are fixed constants (64 faces, 65 535 items, 4 GiB of text), not declared per request                                                                                             |
| TL-014 whole-paragraph analysis | met                | UAX #14 and UAX #9 run over the whole normalized paragraph; tailorings and hyphenation patterns are resources and modes the caller names (`PrepareOptions`), apart from default behavior |
| TL-015 itemization              | open               | Shaping is partitioned at segments, which are break-opportunity units, as well as at face, level and script                                                                              |
| TL-016 context-safe fallback    | open               | Fallback picks a face per grapheme cluster by character-map coverage, not through font's whole-span fallback (FTD5, FTD7)                                                                |
| TL-017, TL-049 exact candidates | open               | A candidate line's width is a sum of separately shaped segments; nothing is shaped across a segment boundary                                                                             |
| TL-018 break safety             | partial            | A word breaks only between clusters shaping does not join; no unsafe-to-break flag is consulted, and paint reshapes rather than realizing a token                                        |
| TL-019 physical scale           | open               | Widths are `float` pixels, not base's `LayoutUnit`; only the optimal breaker converts to the solver's fixed point                                                                        |
| TL-020 line bidi                | partial            | Visual run order per line from resolved levels; alignment is left to the host                                                                                                            |
| TL-021 justification            | partial            | Inner spaces stretch or shrink in proportion within `spaceShrink`; applied adjustments are not reported                                                                                  |
| TL-022 independent caches       | partial            | Each face's width cache is independent of paragraphs and keyed by text and direction; nothing keys on snapshot, projection or base and font revisions                                    |
| TL-023 complete mapping         | partial            | `caretClusters`, `lineClusters`, `Prepared.sourceOf`: source, cluster, glyph, line and visual order; identities last as long as the preparation                                          |
| TL-024, TL-055 carets           | partial            | `caretStop`, `nearestStop`: both places of a bidi or wrap boundary, `estimated` shares of a ligature; the font's own ligature carets are not read                                        |
| TL-032 alternatives             | met on the slice   | `OptimalBreaker.alternatives`: ranked by base's `trySolveWrapAlternatives`, over width schedules and line-count bounds, with a state budget                                              |
| TL-033, TL-058 fragments        | met on the slice   | `Composition.fragment`, `Composition.recompose`; recomposing fills line by line, the optimal breaker re-breaks only a whole paragraph                                                    |
| TL-034 page feedback            | met on the slice   | `settle`: a bounded number of rounds, each naming the result it answers                                                                                                                  |
| TL-035 export handoff           | partial            | `lineClusters`: glyphs, faces, source, reading order, synthetic hyphens; no vertical orientation (TL-M5) and no anchors but lines and items                                              |
| TL-051 no silent downgrade      | partial            | A word too wide for its line always breaks between clusters, never inside one; that emergency break is not a request policy                                                              |
| TL-059 measure equals paint     | partial            | Each run's measured width equals the glyphs preparation measured it with (`glyphCapture`); the renderer does not yet draw them ([testing](./testing.md#_3-evidence-ledger))              |
| TL-060 language data            | met                | `word_list.d`, `hyphenate.d` and `tailoring.d`, over resources `language_compiler.d` compiles; tests in `language_test.d` and the property harness                                       |

Because the renderer reshapes each run's text rather than drawing glyphs the layout
measured, the slice holds layout and paint together only through TL-059. Nine
review rounds of the slice found that rule broken in about three findings of
five: at shaping-call seams, fallback faces, bidi reordering, justification, soft
hyphens, tabs, letter spacing, separators and inline item edges. That is why the
order below starts with a harness that checks it on generated paragraphs and then
removes the second shaping pass.

Evidence: `libs/text-layout`'s tests, `real_fonts_test.d` over the bundled fonts,
`libs/text-layout/examples/corpus-bench.d`, the ten demo pages of
`apps/text-demos`, and the [three-browser comparison](../../research/text-layout/browser-oracle.md),
a research harness outside CI.

### Delivery order after the slice

The owner set this order once the slice merged. Each step starts when the one
before it is delivered; step 5 is filler, taken up whenever no other step is
ready.

| Step | Work                                                                         | Owner                                                                            | Text-layout obligations                                               |
| ---- | ---------------------------------------------------------------------------- | -------------------------------------------------------------------------------- | --------------------------------------------------------------------- |
| 1    | A property and differential test harness, run in CI                          | text-layout                                                                      | TL-059 and every row the slice meets or partially meets               |
| 2    | One shaped glyph-run contract shared by measurement and renderers            | the [UI-Q9](../ui/authoring.md#_16-open-questions) work                          | TL-018 realization, TL-023 glyph identities, TL-025 shared geometry   |
| 3    | Text-layout inside `sparkles:ui` widgets                                     | [design-system M9](../design-system/PLAN.md), [GLY7](../design-system/glyphs.md) | TL-025 and TL-036 for the migrated widgets                            |
| 4    | Carets, selection and IME (TL-M4), then pagination and PDF handoff (TL-M6)   | text-layout                                                                      | Those milestones' obligations                                         |
| 5    | Language data: hyphenation patterns, dictionary line breaking, CJK tailoring | text-layout                                                                      | TL-014's explicit, versioned tailoring and hyphenation inputs; TL-060 |

**Step 1.** Properties run over generated paragraphs with retained seeds and
minimized counterexamples ([testing §4](./testing.md#_4-sampling-and-limits-of-evidence)):
measure equals paint (TL-059), the chunked fast path against the segment walker,
and greedy against optimal breaking where both must agree. Differential checks
compare with an independent reference, such as one-line shaping outside the
engine; the browser comparison needs browsers the CI shell does not carry, so it
stays research until a CI job can run it. Delivered when these run in CI's
text-layout tests.

**Step 2.** The painter draws the glyphs the layout measured instead of reshaping a
run's text, so TL-059 holds by construction rather than by agreement of two
shaping passes. The contract belongs to the UI-Q9 work that defines what a renderer
reads from layout; text-layout consumes it.

**Step 3.** GLY7's proportional documentation prose is a shaped-flow paragraph in
a widget's rect (SPEC §6). In this order it follows steps 1 and 2 on the delivered
slice, not TL-M3's open obligations. Its design is `sparkles:ui`'s
[shaped text in widgets](../ui/shaped-text.md); its slices are tracked in the
[design-system plan](../design-system/PLAN.md) under M9. That design's STX-M2
delivers step 2's renderer half: the native canvas draws the captured glyphs.

**State of steps 1 and 2.** Step 1's harness runs in CI: a quick tier in every
test run and a `@slow` deep tier (`text_layout.property.realFonts`). Step 2's
library half is delivered: preparation hands a painter the glyphs it measured
with (`TextEngine.glyphCapture`, `FlowFace.glyphs`), `ParagraphGlyphs` keeps them
and `placedGlyphs` places a line's. So is its renderer half: `VulkanCanvas` draws
glyphs by id, shaping nothing, for the demos (`flowGlyphsPx`) and for widgets
(`glyphRun`). The Markdown chat still shapes as it draws: its workers do not keep
glyphs yet.

**State of step 3.** STX-M1 and STX-M2 are delivered: body-role text in a widget is
a text-layout paragraph on the native window. hue's popups (STX-M3) follow the same
path, and so do doc-view's Markdown and the catalog, but for what
[shaped text §9](../ui/shaped-text.md#_9-delivery-slices) lists as open: table
cells, background workers and the remaining panes.

**Step 5.** SPEC §2 assigns hyphenation dictionaries to the document host, base owns
untailored UAX #14, and text-layout applies what the host hands in
([TLD-010](./decisions.md#tld-010-language-data-tailor-opportunities-outside-base-s-algorithm)).
Delivered: word lists for the scripts of class SA, CSS `line-break`, and
hyphenation patterns, in greedy and optimal breaking
([how to use them](../../libs/text-layout/how-to/use-language-data.md)). With the
first two, text-layout breaks as most browsers do in 287 of the
[browser comparison](../../research/text-layout/browser-oracle.md#with-language-data)'s
296 cases that have a majority, 261 without. Open: patterns that respell a word,
joining a word split between items before it is looked up, and the browsers' own
rules for `/` and `-`.

**TL-M3's open obligations** are not a numbered step. TL-004 and TL-007 are TL-M4
obligations too, so they land no later than step 4; TL-009 is a TL-M6 obligation as
well. Contextual measurement (TL-015, TL-017, TL-018) and context-safe fallback
(TL-016) are unscheduled; step 1's harness is where their failing cases are kept.

Package dependencies and delivery dependencies are different. The package imports
base and font. TL-M1's fixed-object operations must execute without loading
font bytes or linking a fabricated engine; organizing those operations into a
font-independent module is permitted, but creating an empty `font` package to make
a build succeed is not. A shaped public configuration must not be released until
[font M4](../font/PLAN.md#m4-shaping) and
[font M7](../font/PLAN.md#m7-discovery-and-fallback) actually run. Font M2 supplies
instances/metrics; later publication data gates are additional, not substitutes.

Downstream consumers wait on these slices without becoming text-layout milestones.
[Design-system M9](../design-system/PLAN.md)'s proportional documentation runs
([GLY7](../design-system/glyphs.md)) are step 3 above; no interim `raylib-text`
paragraph engine stands in for text-layout.

## 2. Stage 0: agreement and experiments

**Scope.** Review SPEC boundaries and TL-001–TL-013 at operation level before the
first implementation slice; review contextual/publication contracts before their
slices. Keep the contract draft until an independent adversarial reviewer walks
success, failure and boundary traces and the owner records dispositions.

**Experiments.** These are planned, not results. Each names its question, its
bounded experiment and the criterion that decides it.

1. **Can a rich plan and projection be independently useful without fonts?**
   - _Experiment:_ execute fixed box/glue/kern/discretionary/anchor paragraphs
     through the actual base exact solver, then project selected branches into
     caller storage. Include a negative kern and overflow/capacity rejection.
   - _Criterion:_ exact output/source identities and the exhaustive small-model
     optimum agree, with no font invocation or unresolved fake text width.
     Otherwise, change the first-slice interface before implementation.
2. **Can candidate metrics equal realized line metrics with a real engine?**
   - _Experiment:_ once the font prerequisites exist, measure and realize Arabic
     joining, a Latin ligature, an Indic conjunct and discretionary replacements
     at several widths using the same engine request and exact-measure token.
     Compare to independent one-line reference shaping.
   - _Criterion:_ every selected candidate reproduces origins, advance and
     glyph/cluster identities. Any disagreement blocks an exact provider claim;
     investigate source, context and scale rather than widen tolerances.
3. **Does exact contextual search fit bounded workloads?**
   - _Experiment:_ measure candidate count, solver states, font calls and
     workspace for 1 KiB, 16 KiB and 256 KiB mixed paragraphs, at fixed and
     varying measures, on named hardware and toolchain with cold and reused font
     caches.
   - _Criterion:_ resource counters conform to the stated bounds and a proposed
     workload budget can be reviewed. Exhaustion is a valid failure, not a
     justification for undeclared greedy fallback.
4. **Are the publication handoffs sufficient?**
   - _Experiment:_ a throwaway host chooses among real composed alternatives,
     fragments at a line boundary, changes exclusion geometry and consumes
     glyph/source export records without a renderer handle.
   - _Criterion:_ the host can distinguish continuation, changed geometry,
     nonconvergence and synthetic/source text. An inability identifies a missing
     contract, not a reason to implement page policy here.

These spikes establish feasibility for the specified configuration only. Neither a
manually measured box nor a dependency fake counts as real-font evidence. Negative
results and minimized stimuli are retained in testing's evidence ledger before any
contract changes.

**Exit gate.** Ownership and non-goals agreed; first-slice success/failure/work-limit
traces independently reviewed; base interface compatibility checked; feasibility
results recorded; unresolved shaped gates acknowledged. Owner acceptance changes
contract status only after the review, not merely after this documentation merges.

## 3. TL-M1: fixed-object plans and projections

**Obligations.** TL-004–TL-013, TL-038–TL-044 and TL-046 for fixed-object content,
TL-032/TL-033 only to the
extent of base exact solver choices and already composed fixed-object lines.

**Deliverable.** Real executable paragraph validation, immutable plans, selected
branch projection, anchor placement and source-copy/projection export for fixed
objects. Use base's units, primitives and solver; no new width algorithm. A fixed
box-only optimization has value but must be labelled fixed-object mode, not shaped
text. Text, ruby or objects without resolved metrics return the specified missing
capability outcome.

**Acceptance.** Run scenarios P1–P5 and R1 from [testing](./testing.md). Exercise the
public plan → base solver → selected projection path with manually derived item
advances and source associations. Exact small graphs match a separately written
exhaustive enumerator including post-break continuations and path-dependent costs.
Byte-for-byte unchanged prior outputs are checked on every injected failure.

**Excluded.** Unicode text itemization, font fallback/shaping, glyph carets,
script-aware justification and claims of publication-grade text output.

## 4. TL-M2: owned analysis and cell-grid integration

**Obligations.** TL-001–TL-003, TL-005, TL-009–TL-015, TL-020/TL-022–TL-025,
TL-039–TL-044, TL-046–TL-048, TL-052–TL-054 and TL-056 for cell-grid mode, TL-037
for projected choices, and TL-036 for a selected cell consumer.

**Prerequisites.** Base delivers its owned codec, grapheme, script/line/bidi and
cell projection contracts with the versioned corpus and limits; dependency tests
alone are not this integration's proof. Audit all selected consumer helpers before
cutover, including measurement and source offset reconstruction.

**Deliverable.** Whole-paragraph analysis and cell-grid plan/result operations using
actual base APIs; source maps retain wide cells, controls and synthetic branches.
Font-independent cell occupancy remains useful without shaping. An optional ink
adapter, if included, requires real font prerequisites and does not redefine cell
geometry.

**Acceptance.** Run A1–A4, I1/I3 in cell-grid mode and C1. Exercise accent, CJK, flag,
ZWJ and long Indic/combining cases through a public consumer surface and observe
source hits and reflow, not just a dependency conformance runner. Reflow at a new
cell measure preserves snapshot-qualified logical identities.

## 5. TL-M3: real contextual shaped flow

**Obligations.** TL-001–TL-003, TL-006–TL-009, TL-014–TL-023, TL-037, TL-039–TL-041,
TL-045, TL-047–TL-054 and TL-059.

**State.** [The delivered slice](#the-delivered-slice) meets TL-001, and TL-014 for
the inputs it takes; it meets TL-002, TL-008, TL-018, TL-020–TL-022, TL-051 and
TL-059 in part, and the rest of this milestone's obligations not at all. Its segment-local
shaping is not the exact contextual provider this milestone delivers.

**Prerequisites.** Real font M2, M4 and M7, including the refined contextual input,
flags, physical scale and whole-span fallback contracts. The font engine's Unicode
callbacks/version reconciliation and its error behavior must be recorded. A direct
layout-only HarfBuzz binding would be a second owner and cannot satisfy the gate.

**Deliverable.** Itemization over base analysis; font matching/fallback; exact
candidate provider for base; line realization with actual bidi and alignment;
physical metrics and independent cache keys. Exact and explicitly bounded alternative
search modes are reported distinctly. There is no “initial” ASCII-only shaper that
stands in for Arabic/Indic correctness.

**Acceptance.** Run A1/A3/A4, S1–S6 and R1 with a manifest of actual Latin, Arabic,
Hebrew, Indic, CJK and variable fonts. A public command composes and exports the
same paragraph at two widths and two device scales; independent one-line shaping
matches chosen candidate traces, bidi maps match manually derived fixtures, and
changing device scale alone leaves physical line choices unchanged. Validate
font-cache reuse and width-cache invalidation separately.

**Blocked release claims.** Until these checks run, no shaped path, RTL interaction,
contextual optimum, font fallback or renderer-neutral physical text layout is
verified. TL-M1 must not be renamed to satisfy this milestone.

## 6. TL-M4: interaction and clean consumer migration

**Obligations.** TL-004–TL-007, TL-013, TL-023–TL-025, TL-036, TL-055, TL-056.

The owner's order names input-method composition with this milestone; TL-061 is its
requirement.

**Deliverable.** Source/glyph/logical/visual mappings, caret affinity, selection and
raw-source versus visible-text copy. Migrate one actual consumer end-to-end, naming
its measurement, painting, hit-test and copy call sites in the evidence record.
Delete competing width/paragraph/source-position helpers in the migrated slice;
no aliases, dual layout trees or renderer-based fallback.

**Acceptance.** Run I1–I4 and C1. Render a real-font LTR/RTL mixed paragraph, select
across a ligature and bidi transition, copy logical source, resize and repeat with
source IDs unchanged and visual IDs invalidated. Record actual visual proof and
public hit-test outputs; pure geometry tests do not replace this surface check.

### State of TL-M4

`interaction` reads the clusters, caret stops and selected spans of a line from the
paragraph and the glyphs its painter draws. Its consumers are the widgets of
`sparkles:ui`, through the host's paragraph store:

- hue's documents and popups: hit test, links, search marks and selection
  ([shaped text](../ui/shaped-text.md), STX-M3 and STX-M4);
- the toolkit's editor over prose, `ProseContext`: visual motion, Home and End,
  vertical motion, clicks, the caret and its input-method area, with a preedit laid
  out in its line (TL-061). ui-gallery's Text page has a note to try it in.

Copy returns the source's bytes in logical order. Open: TL-004's projections and
TL-007's snapshots, the font's ligature carets, objects' interaction maps, and an
input-method area on AppKit, which `sparkles:wsi` does not forward yet. I1–I4 have
unit tests over fixed-advance and bundled faces; C1 is not recorded.

## 7. TL-M5: publication typography and inline composition

**Obligations.** TL-026–TL-031, TL-057 and the corresponding
TL-017/TL-018/TL-021/TL-023 consequences.

**Prerequisites.** Font exposes tested physical design metrics, safe elongation,
justification trial shaping, baselines/vertical data and optional ligature carets.
Vertical typography profiles wait for required vertical-orientation policy and real fonts;
math objects require real host-composed metrics, with font MATH parsing owned by
font. Absence must produce a named unsupported capability, not a fallback claiming
the requested feature.

**Deliverable.** Finite bounded typography profiles, explicit protrusion, baseline
unions, writing-mode transforms, ruby and inline objects with provenance. A full
mathematical composer is excluded; the font MATH interface and measured-object
handoff are mandatory prerequisites for math consumers, not delivered formulae.

**Acceptance.** Run U1–U5 against actual fonts and independent hand-derived layouts.
Show that every width-affecting adjustment participates in candidate measurement,
vertical caret geometry follows the transform, ruby/object extents participate in
line fitting, and unprovided capabilities reject without mutating prior output.

## 8. TL-M6: alternatives and publication handoff

**Obligations.** TL-032–TL-035, TL-058, and TL-004/TL-007/TL-009/TL-039 for all
handoff operations.

The owner's order calls this step pagination and PDF. Text-layout's part is the
fragmentation, page feedback and export handoff; TL-035 leaves PDF serialization,
font embedding and tagged structure to an export host above it.

**Deliverable.** Real alternative layouts with objective provenance/completeness,
immutable fragments and revisioned continuations, finite host geometry feedback,
and glyph/source/logical-order export. Build only a bounded exercise host to prove
the boundary; do not make it a second page, document, math or PDF owner.

**Acceptance.** Run F1–F5 with actual shaped paragraphs. Enumerate small alternative
graphs independently; fragment/rejoin unchanged layouts; vary suffix geometry,
include an anchor/float exclusion feedback loop and observe fixed-point or
nonconverged outcome. An export exercise reconstructs logical text and recognizes
synthetic hyphens from actual records. No test substitutes a mocked layout summary
for real composition. Remove the exercise scaffolding after recording reproducible
proof, keeping behavior regressions at the real interface.

### State of TL-M6

The interfaces are in `libs/text-layout`: `alternatives`, `fragments`, `feedback`
and `clusters`. They stand on the slice's `Prepared`, so what TL-M1 and TL-M4 owe
(TL-004's projections, TL-007, TL-009, TL-039) is still owed here too: a revision
names a preparation, not a source and font snapshot. F1–F5 run in
`handoff_test.d` over a fixed-advance face, which lets every number be checked by
hand.

The exercise host is that test module; none is in the library. The real consumers
are [`sparkles:paged`](../paged/SPEC.md), which owns widows, orphans and keeps, and
[`sparkles:pdf`](../pdf/SPEC.md), which owns serialization. They run the same
interfaces over the bundled fonts.

## 9. Release and handoff

Each accepted slice needs source revision or explicit dirty-tree snapshot, command,
configuration, actual execution count, artifacts and remaining gaps in
[testing](./testing.md). Tests alone do not prove an integrated surface: execute a
public paragraph operation or actual consumer at the changed path.

Do not add compatibility shims for proposed APIs. When a slice disproves a contract
assumption, update the owning contract and acceptance scenario before proceeding.
The next executable work for this tree is what step 3 of
[the delivery order](#delivery-order-after-the-slice) has open, first the table
cells of [shaped text in widgets](../ui/shaped-text.md) (STX-M4), then TL-M4's
projections and snapshots (TL-004, TL-007). Shaped work builds on `libs/font`, which exists (see
the gates above), and is never started by inventing a font library of its own.
