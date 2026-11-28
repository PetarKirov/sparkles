# Critical design and code review of sparkles:ui

UI-Q9 A has release-blocking failures in frame-one materialisation and input routing. Q2 should stay experimental until the layout protocol can guarantee memory bounds, acyclic measurement and identical results with the cache enabled. A public CSS Grid claim also needs independent conformance tests.

The original LDC suites passed 43 geometry and 67 grid tests. The added regression oracles reproduced 6 geometry and 16 grid failures on the pinned LDC. Firefox 150.0.1 supplies independent CSS results where indicated. The subgrid empty-edge padding case has a spec-derived expectation and a conflicting Firefox result, called out below. Findings about production builds, real shapers, and unimplemented interfaces are identified as code analysis or design scenarios.

## Findings, most severe first

### 1. Grid placement can exceed scratch capacity with 60 children

**Critical · Grid memory and capacity · Checked-build failure confirmed.**

Place 60 overlapping items at column 1, row 20,000, in a grid with one column. The last occupied row is 20,000. The allocator reserves 1,200,000 occupancy bytes because the estimate sums every start coordinate. It then hits the 1 MiB per-request assertion before arranging a single child. Row cursors are also allocated from the inflated bound. The checked failure contradicts AUT25. If the assertion is compiled out, the trusted allocator has no remaining size check between allocating a 1 MiB chunk and initialising the oversized pointer slice. The release-build consequence is source analysis. [Grid placement, ui-q9-grid/src/grid.d:535](../../ui-q9-grid/src/grid.d#L535) · [Scratch allocator, ui-q9-grid/src/uicore.d:1079](../../ui-q9-grid/src/uicore.d#L1079) · [60-item repro, ui-q9-grid/src/review_grid_oracles.d:169](ui-q9-grid/src/review_grid_oracles.d#L169) · [AUT25, authoring.md:268](../../../../../specs/ui/authoring.md)

**Fix.** Use checked arithmetic with a hard byte and track budget, and report exhaustion before allocating. Size occupancy from the maximum explicit end plus implicit demand or use sparse occupied intervals. Support oversized scratch blocks safely if the public contract allows them. Enforce borrowing on scratch views and constrain the element types the raw storage can hold.

### 2. A fully subgridded 1×1 area crashes with two children

**Critical · Grid subgrid placement · Confirmed in LDC and Firefox.**

A host has a single 4×2 cell. Its child subgrids both axes and contains two auto-placed children. CSS constrains both children to the one inherited cell. The prototype grows the bounded major axis and indexes row 1 of the one-row host in track classification. The checked run raises `ArrayIndexError` during the host's measure. The documented overlap shortcut is for a row-locked item with no free minor track, a different placement path. [Placement loop, ui-q9-grid/src/grid.d:579](../../ui-q9-grid/src/grid.d#L579) · [Failing index, ui-q9-grid/src/grid.d:958](../../ui-q9-grid/src/grid.d#L958) · [Regression oracle, ui-q9-grid/src/review_grid_oracles.d:67](ui-q9-grid/src/review_grid_oracles.d#L67) · [CSS Grid L2 §9](https://www.w3.org/TR/css-grid-2/#subgrids)

**Fix.** Carry a hard limit for each inherited axis throughout placement, including the transposed flow. Apply the subgrid overflow placement rule before generating contributions or indexing inherited tracks. Cover surplus auto children, explicit out-of-range lines, both flows, and repeated tracks.

### 3. Clearing a selected virtual list aborts the build

**Critical · Q9 virtual scrolling · Confirmed in LDC.**

An empty row array with `selected=42` represents a normal filter change or data reload while selection state is still present. `findKey` returns zero for the empty array and `virtualRows` indexes `rows[0]` before deciding whether the key exists. The frame fails during component build. [Lookup and reveal, ui-q9-geometry/src/q9_a.d:317](../../ui-q9-geometry/src/q9_a.d#L317) · [Unchecked index, ui-q9-geometry/src/q9_a.d:413](../../ui-q9-geometry/src/q9_a.d#L413) · [Regression oracle, ui-q9-geometry/src/review_geometry_oracles.d:19](ui-q9-geometry/src/review_geometry_oracles.d#L19)

**Fix.** Return an explicit missing result. Handle an empty collection before resolving the anchor, reveal or scrollbar. Define what happens to selection and pending reveal when rows reload.

### 4. A moving button paints in one place and receives input in another

**Major · Q9 animation and dispatch · Confirmed in LDC.**

A button moves from x=0 to x=20. On the move frame the rectangle still paints at x=0, where `pressTarget(0,0)` finds no button. Paint offsets draw operations, while hit testing and pointer payloads use the target layout rectangle. The existing FLIP test explicitly expects that mismatch. It violates AUT7's rationale and makes moving editor panels or dashboard controls miss a click or send it to another element. The animation survey identifies this as a policy choice. The prototype silently makes it for every live transition. [Paint translation, ui-q9-geometry/src/uicore.d:699](../../ui-q9-geometry/src/uicore.d#L699) · [Hit testing, ui-q9-geometry/src/uicore.d:1795](../../ui-q9-geometry/src/uicore.d#L1795) · [Existing FLIP test, ui-q9-geometry/src/q9_tests.d:803](../../ui-q9-geometry/src/q9_tests.d#L803) · [Regression oracle, ui-q9-geometry/src/review_geometry_oracles.d:51](ui-q9-geometry/src/review_geometry_oracles.d#L51) · [AUT7, authoring.md:140](../../../../../specs/ui/authoring.md) · [Animation survey, comparison.md:202](../../../../../research/ui-animation/comparison.md)

**Fix.** Commit a presentation snapshot with transforms, effective clips, and input targets at paint time. Resolve pointer events, accessibility bounds, and dependent anchors from it. Give explicitly inert motion its own policy and keep exit snapshots inert.

### 5. A just-hidden toolbar button can still deliver its command

**Major · Q9 focus and semantics · Confirmed in LDC.**

Focus the second toolbar action at width 30, resize to 5 and dispatch to that same action. `shown` is false and the focus traversal skips its subtree, yet the public dispatcher delivers the message. The probe supplies the previously focused action directly because no host focus reconciliation is implemented. This is the failure a keyboard-driven editor would see on Enter after a resize. Moving focus into an overflow menu creates a second identity for the same logical action, so an element-local focus bit cannot perform that handoff. [Visibility and focus traversal, ui-q9-geometry/src/uicore.d:1905](../../ui-q9-geometry/src/uicore.d#L1905) · [Dispatcher, ui-q9-geometry/src/uicore.d:2004](../../ui-q9-geometry/src/uicore.d#L2004) · [Regression oracle, ui-q9-geometry/src/review_geometry_oracles.d:72](ui-q9-geometry/src/review_geometry_oracles.d#L72)

**Fix.** Reconcile focus and capture against the composed scene at commit. Validate eligibility on dispatch and define where focus goes on hide, collapse, unmount, and movement to the overflow menu. Use a stable logical action key for the toolbar-to-menu transition.

### 6. A fully clipped anchor still leaves a clickable overlay

**Major · Q9 overlays and clipping · Confirmed in LDC.**

A 1-row scrollport contains a trigger starting at y=2. Its overlay is queued anyway and takes the press at (0,3) outside the scrollport. The solver reads the anchor rectangle without its resolved clip and overlay hit testing bypasses flow clipping. Tooltips and menus in scrollable inspectors can survive their trigger leaving the viewport. The prototype notes acknowledge a reduced solver. This is an integration gap for the A design and AUT42–AUT43, including both paint and input. [Overlay queue, ui-q9-geometry/src/uicore.d:1308](../../ui-q9-geometry/src/uicore.d#L1308) · [Placement, ui-q9-geometry/src/uicore.d:1222](../../ui-q9-geometry/src/uicore.d#L1222) · [Overlay hit pass, ui-q9-geometry/src/uicore.d:1797](../../ui-q9-geometry/src/uicore.d#L1797) · [Regression oracle, ui-q9-geometry/src/review_geometry_oracles.d:94](ui-q9-geometry/src/review_geometry_oracles.d#L94) · [AUT42–AUT43, authoring.md:391](../../../../../specs/ui/authoring.md)

**Fix.** Carry the intersection of ancestor clips to each anchor. Resolve the anchor relationship using its visible bounds and an explicit offscreen policy. Publish overlay paint, hit, focus, and dismissal state together.

### 7. Widening a virtual list can paint an empty viewport

**Major · Q9 scroll anchoring · Confirmed in LDC.**

Take a viewport 10 rows high, an anchor at index 10, and offset 30 into its wrapped 40-character row. At width 2, one content cell per row keeps the offset valid. Widen to 100 and the anchor shrinks to one row, while the built window still contains only 11 rows. Layout consumes offset 30 and hides all 11. The correction can record a residual offset for a later frame, but the present frame has no rows. Changing fonts or widening a chat pane creates the same state. The prototype's assertion of no settle loop on resize is too broad. [Arrange and correction, ui-q9-geometry/src/q9_a.d:349](../../ui-q9-geometry/src/q9_a.d#L349) · [Build window, ui-q9-geometry/src/q9_a.d:408](../../ui-q9-geometry/src/q9_a.d#L408) · [Frame-one claim, ui-q9-geometry/NOTES.md:235](../../ui-q9-geometry/README.md) · [Regression oracle, ui-q9-geometry/src/review_geometry_oracles.d:28](ui-q9-geometry/src/review_geometry_oracles.d#L28)

**Fix.** Define the anchor intra-row policy when the anchor changes size, for example clamp by default and retain a richer text anchor where needed. Normalise the anchor before placement and before consuming the materialisation budget. For lists whose data can invalidate the window in layout, allow bounded same-frame range expansion.

### 8. Host publication leaves cached ancestor answers stale

**Major · Q2 participation and cache correctness · Confirmed in LDC.**

A layout queries a wrapper's max-content width with a descendant width of 1, publishes a new width of 9 to that descendant, then asks the wrapper again. The cache-enabled result remains 1. The cache-disabled result is 9. `publish` only clears the recipient and its descendants. It leaves callers that have already queried them untouched, even inside the same measure or arrange operation. The public protocol accepts this publication through the wrapper. [Publication, ui-q9-grid/src/uicore.d:1616](../../ui-q9-grid/src/uicore.d#L1616) · [Cache and width recursion, ui-q9-grid/src/uicore.d:1682](../../ui-q9-grid/src/uicore.d#L1682) · [Public handle operations, ui-q9-grid/src/uicore.d:419](../../ui-q9-grid/src/uicore.d#L419) · [Regression oracle, ui-q9-grid/src/review_grid_oracles.d:101](ui-q9-grid/src/review_grid_oracles.d#L101)

**Fix.** Make measurement refer to an immutable input snapshot or invalidate the reverse dependency closure when inputs change. Restrict publication to typed host-to-participant capabilities with versioned inputs and explicit phases.

### 9. A height cache hit leaves a container at the wrong width

**Major · Q2 container resolution · Confirmed in LDC.**

Query a fluid-font container's height at widths 10, 20 and 10, then read the text's max-content width. The cached third query returns without re-establishing the width-10 context. The text reports 20 when the uncached path reports 10. Cache hits and misses have different side effects on subsequent measurements. Repeated grid measures and participant queries can observe those mismatched inputs. [Height hit and rebase, ui-q9-grid/src/uicore.d:2080](../../ui-q9-grid/src/uicore.d#L2080) · [Rebase mutation, ui-q9-grid/src/uicore.d:1516](../../ui-q9-grid/src/uicore.d#L1516) · [Regression oracle, ui-q9-grid/src/review_grid_oracles.d:223](ui-q9-grid/src/review_grid_oracles.d#L223)

**Fix.** Pass a width-specific context into each query and keep speculative resolution local to that context. Commit the final context at placement. Key values by effective context and verify cache-on/off equivalence for entire layout and draw output.

### 10. Participation permits measurement cycles even with ancestor-only joins

**Major · Q2 participation and size groups · Plausible from code.**

Place a label using `Sizing.group(1)` inside a box in the same group and under the same size scope. The first group lookup computes the outer member's content width, which asks the inner member for its intrinsic width, which enters the same group lookup before a result has been installed. The group recursion has no in-progress marker. Custom layouts also get `selfElem`, arbitrary handle queries and unrestricted `publish`; an ancestry rule on membership cannot make those calls acyclic. A grouped subform using a factored-out label component can hit the first cycle without supplying a custom callback. [Group evaluation, ui-q9-grid/src/uicore.d:1649](../../ui-q9-grid/src/uicore.d#L1649) · [Intrinsic call back into groups, ui-q9-grid/src/uicore.d:1700](../../ui-q9-grid/src/uicore.d#L1700) · [Unrestricted context methods, ui-q9-grid/src/uicore.d:419](../../ui-q9-grid/src/uicore.d#L419)

**Fix.** Give groups read-only ungrouped contributions with defined behaviour for nested groups. Evaluate group dependencies in a deterministic order and detect cycles as frame errors. Subgrid needs per-axis parent-to-child bindings. Start there before exposing a general host protocol that also writes layout inputs.

### 11. A rectangle marked placed can still have an unpublished layout result

**Major · Q9 phase ordering · Plausible from code.**

Give an earlier sibling a custom layout that asks for a later toolbar's published shown count. The parent's loop marks both siblings placed before recursing into either. The earlier sibling sees `known=true` and the later sibling's default count of zero, even when the toolbar will show three actions. The earlier arrange runs once. Moving the consumer into flow from an overlay, or using a later sibling's descendant as an anchor, can silently change its answer. The ordering story in the notes conflates rectangle placement with publication. [Sibling placement flags, ui-q9-geometry/src/uicore.d:1327](../../ui-q9-geometry/src/uicore.d#L1327) · [Published value lookup, ui-q9-geometry/src/uicore.d:1629](../../ui-q9-geometry/src/uicore.d#L1629) · [Ordering claim, ui-q9-geometry/NOTES.md:133](../../ui-q9-geometry/README.md)

**Fix.** Model rect readiness and result readiness separately. Restrict same-frame queries to dependencies already settled in their phase or schedule explicitly declared dependencies. Make unsatisfied and cyclic references visible in diagnostics.

### 12. Two height entries do not bound nested measurement work

**Major · Q2 cache complexity · Confirmed by instrumented LDC run.**

A custom parent asks its child for heights at `w`, `w+1` and `w+2`, plausible for width-dependent scrollbar chrome or text fitting. A one-child chain at depths 3, 5 and 7 uses 57, 177 and 401 actual height computations with caching on. The two-level increments are 120 and 224. This falsifies linear growth as a general property. The published linear series covers one nested-grid workload. The subgrid series in the same table is already quadratic in depth because every ancestor re-collects descendants. At depths 2, 4, 6, 8, the cached computations are 59, 125, 215, 329, with successive differences 66, 90, 114. [Height cache slots, ui-q9-grid/src/uicore.d:2080](../../ui-q9-grid/src/uicore.d#L2080) · [Recursive collection, ui-q9-grid/src/grid.d:1342](../../ui-q9-grid/src/grid.d#L1342) · [Reported counts, ui-q9-grid/NOTES.md:174](../../ui-q9-grid/README.md) · [Counter probe, ui-q9-grid/src/review_grid_oracles.d:124](ui-q9-grid/src/review_grid_oracles.d#L124)

**Fix.** State the bound in terms of distinct effective constraints and dependency versions, plus actual grid solver work. Put a per-frame work budget on measurement, avoid repeated subtree enumeration, and benchmark width variation, nesting and mixed-axis subgrid. A larger fixed number of slots only moves the churn threshold.

### 13. Grid treats two CSS automatic minima backwards

**Major · CSS intrinsic track sizing · Both cases confirmed in LDC and Firefox.**

- A 20-cell unbreakable item spanning two `1fr` tracks in a 10-cell grid gets tracks 10+10. CSS §6.6 uses zero automatic minimum when an item spans multiple tracks and any is flexible. The result is 5+5. The ratio is exactly 1:1 and the factors sum to 2, outside the stated approximation for sums below 1. [Grid contribution, ui-q9-grid/src/grid.d:722](../../ui-q9-grid/src/grid.d#L722) · [Regression oracle, ui-q9-grid/src/review_grid_oracles.d:23](ui-q9-grid/src/review_grid_oracles.d#L23) · [CSS Grid L2 §6.6](https://www.w3.org/TR/css-grid-2/#min-size-auto)
- A single `fit-content(4)` track in a 20-cell grid receives a 16-cell unbreakable item. The prototype sizes the track to 4. CSS sizes it to 16 because the fit-content cap never cuts through the automatic minimum. The solver classifies fit-content as a fixed maximum and clamps the minimum. This is the non-spanning case, outside the documented beyond-limits approximation. [Maximum classification, ui-q9-grid/src/grid.d:951](../../ui-q9-grid/src/grid.d#L951) · [Regression oracle, ui-q9-grid/src/review_grid_oracles.d:12](ui-q9-grid/src/review_grid_oracles.d#L12) · [CSS Grid L2 §7.2.1](https://www.w3.org/TR/css-grid-2/#track-sizing)

**Fix.** Model the item's automatic minimum, the limited intrinsic contribution and the track's growth limit independently. Apply the exact CSS selectors and keep both regression oracles.

### 14. A row-locked auto item can overlap a later definite item despite a free column

**Major · CSS auto-placement · Confirmed in LDC and Firefox.**

In a two-column 4+4 grid, place a row-locked item first and a fully locked item at row 1, column 1 second. Both land at x=0. CSS reserves the definite cell first and puts the auto-column item at x=4. This happens with free space, outside the documented decision to overlap when the minor axis is full. [Combined placement pass, ui-q9-grid/src/grid.d:560](../../ui-q9-grid/src/grid.d#L560) · [Regression oracle, ui-q9-grid/src/review_grid_oracles.d:45](ui-q9-grid/src/review_grid_oracles.d#L45) · [CSS Grid L2 §8.5](https://www.w3.org/TR/css-grid-2/#auto-placement-algo)

**Fix.** Mark fully definite items in a distinct pass before processing items locked on one axis. Cover source-order inversion and row/column and sparse/dense symmetry.

### 15. Positional identity can transfer interaction state to the wrong control

**Major · UI-Q7 identity and lifecycle · Duplicate keys confirmed in LDC. Structural edits analysed from code and spec.**

Two rows with key 7 get one identity in the prototype and share the store lookup. The id map resolves to a matching record with no ambiguity check. Even with unique keys, inserting an actual toolbar child before an editor at a fixed argument slot changes the editor identity and can give its old identity to the new control. Moving a document between split panes changes its entire descendant identity path. `Node.none` protects a pre-reserved slot, and `animKey` matches a visual transition, leaving focus, IME composition, capture, and lifecycle attached to a different mechanism. AUT19's prohibition on 64-bit collisions also lacks a collision policy for distinct logical keys. [Keyed expansion, ui-q9-geometry/src/uicore.d:2294](../../ui-q9-geometry/src/uicore.d#L2294) · [Identity lookup, ui-q9-geometry/src/uicore.d:1603](../../ui-q9-geometry/src/uicore.d#L1603) · [Regression oracle, ui-q9-geometry/src/review_geometry_oracles.d:108](ui-q9-geometry/src/review_geometry_oracles.d#L108) · [AUT18–AUT20, authoring.md:218](../../../../../specs/ui/authoring.md)

**Fix.** Treat positions as an opt-in identity default for static children. Offer scoped stable keys for ordinary children and an explicit logical identity and migration scope for reparentable controls. Check collisions and duplicates before committing state or resolving overlays. Define replacement of a control at the same slot, including whether its implementation type participates in identity.

### 16. A missing cached baseline changes which item moves

**Major · Q2 baseline and oracle coverage · Confirmed in LDC.**

A three-row custom box that returns `Size(2,3)` shares a baseline row with one line of terminal text. The uncached code falls back to the custom box's bottom edge, placing the box at y=0 and the text at y=2. The cached code returns its stored `-1` as a baseline, placing the box at y=2 and the text at y=0. This uses a first baseline and one row span, within the documented support. Separately, a nested grid's exported baseline uses the child's row position and shim but drops its actual center/end offset, so a centered child in a taller row can also export an incorrect baseline. The first defect is tested. The second follows from the arrange and baseline expressions. [Baseline fallback, ui-q9-grid/src/uicore.d:1778](../../ui-q9-grid/src/uicore.d#L1778) · [Cached value, ui-q9-grid/src/uicore.d:2132](../../ui-q9-grid/src/uicore.d#L2132) · [Grid's exported baseline, ui-q9-grid/src/grid.d:1299](../../ui-q9-grid/src/grid.d#L1299) · [Regression oracle, ui-q9-grid/src/review_grid_oracles.d:208](ui-q9-grid/src/review_grid_oracles.d#L208)

**Fix.** Return a tagged baseline with explicit absence. Cache the resolved baseline or apply one common fallback at every call. Derive the exported baseline from the same aligned geometry used at placement, and test nested baselines as well as adjacent text.

### 17. One-axis subgrid overrides fixed sizing and alignment in its other axis

**Major · CSS subgrid sizing and alignment · Confirmed in LDC and Firefox.**

A 4-unit-wide row subgrid in a 12-unit cell with end justification belongs at x=8 with width 4. The participant always fills both axes, so it gets x=0 and width 12. Row contribution collection also solves its own columns using the host area width, which can change text wrapping. This defeats ordinary label or control alignment in a form with shared rows. [Participant arrange, ui-q9-grid/src/grid.d:158](../../ui-q9-grid/src/grid.d#L158) · [Row contribution widths, ui-q9-grid/src/grid.d:1421](../../ui-q9-grid/src/grid.d#L1421) · [Regression oracle, ui-q9-grid/src/review_grid_oracles.d:279](ui-q9-grid/src/review_grid_oracles.d#L279) · [CSS Grid L2 §9](https://www.w3.org/TR/css-grid-2/#subgrids)

**Fix.** Stretch and inherit lines per subgridded axis. Resolve the standalone axis using the normal item sizing and alignment path, and pass that actual content width into host contribution collection.

### 18. Zero-minimum auto-fit loses repetitions and large flex factors lose all space

**Major · CSS auto-fit and flexible sizing · Both cases confirmed in LDC and Firefox.**

- At width 4, two auto items under `repeat(auto-fit,minmax(0,1fr))` should occupy adjacent 2-unit tracks with the unused repetitions collapsed. The code skips the repeat-count calculation when the sum is zero, leaving one 4-unit column. This failure occurs before collapse. The W3C requires a positive per-track floor for counting, with 1px suggested. [Auto-repeat count, ui-q9-grid/src/grid.d:353](../../ui-q9-grid/src/grid.d#L353) · [Regression oracle, ui-q9-grid/src/review_grid_oracles.d:57](ui-q9-grid/src/review_grid_oracles.d#L57) · [CSS Grid L2 §7.2.3.2](https://www.w3.org/TR/css-grid-2/#auto-repeat)
- A single `minmax(0,10000fr)` in width 100 occupies zero units. The per-fr fixed-point value truncates to zero before multiplication even though the final size is exactly representable. [Fraction truncation, ui-q9-grid/src/grid.d:900](../../ui-q9-grid/src/grid.d#L900) · [Expansion, ui-q9-grid/src/grid.d:1101](../../ui-q9-grid/src/grid.d#L1101) · [Regression oracle, ui-q9-grid/src/review_grid_oracles.d:35](ui-q9-grid/src/review_grid_oracles.d#L35) · [CSS Grid L2 §12.7.1](https://www.w3.org/TR/css-grid-2/#algo-find-fr-size)

**Fix.** Apply the positive floor in the repeat count and calculate the count algebraically with a documented budget. Keep the fraction as a numerator and denominator until resolving tracks, with checked wide multiplication. Extend tests to all-empty repeats, interior collapsed tracks, and flex factors on both sides of 1. In particular, mixed repeats with an intrinsic fixed sibling deserve a separate oracle because the shared `definite` flag currently rejects the entire repetition calculation.

### 19. A flat data grid creates superlinear solver work without a single cache miss

**Major · Q2 algorithmic complexity · Source-level upper-bound analysis.**

- For `T` intrinsic tracks and `I` items, the non-spanning pass checks `T×I` pairs. A 1,000-track grid with one item per track performs a million tests on that axis before spanning. The row shim copy does another axis-items × direct-items scan even when no shim exists. In a row of `I` baseline-aligned items, each item iterates every other item and `placedOf` scans the placed list, giving cubic lookup work. [Track scan, ui-q9-grid/src/grid.d:972](../../ui-q9-grid/src/grid.d#L972) · [Copy-back scan, ui-q9-grid/src/grid.d:1290](../../ui-q9-grid/src/grid.d#L1290) · [Baseline scan and lookup, ui-q9-grid/src/grid.d:1386](../../ui-q9-grid/src/grid.d#L1386)
- A grid with a single large explicit span still scans all items separately for every integer span length through that maximum. A populated sequence of span lengths repeats whole-track resets and sweeps across multiple substeps, and water filling and flex resolution can repeatedly scan a span as tracks freeze. Largest remainder also scans all tracks per granted unit. A dense grid with a run of occupied cells restarts from the origin per auto item, revisiting at least a triangular number of candidates for a long single-row fill. Repeated-track collapse checks every item per repeated track. [Span buckets and sweeps, ui-q9-grid/src/grid.d:1008](../../ui-q9-grid/src/grid.d#L1008) · [Water filling, ui-q9-grid/src/grid.d:752](../../ui-q9-grid/src/grid.d#L752) · [Dense cursor, ui-q9-grid/src/grid.d:581](../../ui-q9-grid/src/grid.d#L581) · [Collapse, ui-q9-grid/src/grid.d:1230](../../ui-q9-grid/src/grid.d#L1230)

**Fix.** Bucket items by track and span once, use direct indices for placed items, compute one maximum baseline per sharing group, and mark auto-fit occupancy with interval differences. Cap expensive placement and size work by conservatively estimated track, span and dependency costs. LAY1's global O(n) claim cannot cover unrestricted custom solvers. [LAY1, layout.md:64](../../../../../specs/ui/layout.md)

### 20. Q9's virtualisation work depends on model edits and scroll distance as well as visible rows

**Major · Q9 large lists and retained state · Plausible from code.**

In a 100,000-row chat, append one message. `HeightIndex.resize` drops every known height and rebuilds its Fenwick tree using 100,001 logarithmic updates. On a same-count sort or replace, the opposite happens: an offscreen row's measurement is reused for a different row at the same index. After a width or font change, known heights of unseen rows also retain the old wrapping. A wheel event whose delta crosses 50,000 thin rows still steps through each row. A missing selected key sends `findKey` over the entire list, potentially every frame. The Q9 benchmark times an unchanged list near the start. [Index rebuild, ui-q9-geometry/src/uicore.d:504](../../ui-q9-geometry/src/uicore.d#L504) · [Key lookup, ui-q9-geometry/src/q9_a.d:315](../../ui-q9-geometry/src/q9_a.d#L315) · [Wheel loop, ui-q9-geometry/src/q9_a.d:442](../../ui-q9-geometry/src/q9_a.d#L442) · [Benchmark input, ui-q9-geometry/src/q9_bench.d:107](../../ui-q9-geometry/src/q9_bench.d#L107)

**Fix.** Use indexed model keys, keyed height validity with width/font and model generation, incremental updates to the height index, and prefix search for large scroll deltas. Bench append, prepend, deletion, sort, jump and resize. Put prefix, offset and scrollbar products in checked wide types.

### 21. A fixed build cannot express responsive changes to expensive structure

**Major · UI-Q7 and Q9 A materialisation contract · Design scenario.**

A resizable dashboard pane can choose a wide data grid or a narrow cards view with different actions and focus orders. Under AUT21 and A it must build both candidates up front, or have the host know the pane's final width before parent layout. On a 50-row viewport within a 2,000-row surface, the list's suggested bound constructs about 2,001 row candidates per list regardless of the pane height. Toolbars build O(items) candidates and, when open, a second O(items) run. `OverflowMenu.measure` resolves the source identity inside the row loop, even though it depends only on its arguments and the phase. These paths yield correct termination only for the chosen bounded workloads. Masonry with wrapping and dynamic item heights, a sticky header crossing virtualisation boundaries, and nested scrollports need a way to materialise their exact visible range or explicit author-set budgets and placeholders. [No post-build additions, AUT21, authoring.md:241](../../../../../specs/ui/authoring.md) · [Acknowledged materialisation constraint, ui-q9-geometry/NOTES.md:172](../../ui-q9-geometry/README.md) · [Toolbar and menu loops, ui-q9-geometry/src/q9_a.d:29](../../ui-q9-geometry/src/q9_a.d#L29) · [Menu build, ui-q9-geometry/src/q9_a.d:126](../../ui-q9-geometry/src/q9_a.d#L126) · [Virtual window, ui-q9-geometry/src/q9_a.d:408](../../ui-q9-geometry/src/q9_a.d#L408)

**Fix.** Reopen the single-build rule for a restricted layout-owned materialisation interface with a finite budget, stable keys, a preserved context and one commit. Keep ordinary components top-down and geometry-blind. Define fallbacks when no useful bound exists. The copied `layoutBuilder` clock already demonstrates post-close node creation, so the suite must distinguish that experiment from a passing AUT21 test. [Prototype deferred build, ui-q9-geometry/src/uicore.d:1295](../../ui-q9-geometry/src/uicore.d#L1295) · [Clock experiment, ui-q9-geometry/src/layouts.d:139](../../ui-q9-geometry/src/layouts.d#L139)

### 22. Four node kinds plus press messages do not specify an editor or an accessible control

**Major · UI-Q8 editing, input and accessibility · Design scenario grounded in the prototype.**

Select a bidi text range using the mouse, compose IME text and drag outside the window while a sticky header overlaps the editor. The pure field passes a caret column to a text leaf and exposes a press, with no cluster mapping, composition range, selection geometry, native candidate-window rectangle, scroll-into-view request, or reliable pointer capture. The dumped role and focus bit do not define an editable accessibility value, selection action or virtual-list item count and navigation. Building ARIA-like roles around paint primitives cannot supply capabilities the protocol never defines. AUT29 compares to a hypothetical equivalent core kind, so a wrong role-action mapping can pass if both implementations share it. AUT31's strict preorder also makes a grid that visually relocates a control traverse in its source slot; that may be intentionally logical, but neither the relationship nor keyboard navigation for data grids and overlays is specified. [Pure field, ui-q9-geometry/src/widgets_pure.d:25](../../ui-q9-geometry/src/widgets_pure.d#L25) · [Semantics traversal, ui-q9-geometry/src/uicore.d:1949](../../ui-q9-geometry/src/uicore.d#L1949) · [AUT28–AUT31, authoring.md:295](../../../../../specs/ui/authoring.md) · [UI-O3 native pointer grab, open-issues.md:61](../../../../../specs/ui/open-issues.md)

**Fix.** Retain the four render kinds if desired and add first-class editing, capture and semantic interaction contracts. Specify create, update and cancel for IME, editing over stable grapheme positions with shaping transforms, caret bounds for the host, and focus/accessibility actions distinct from pointer press. Test a real platform accessibility client, keyboard focus after layout changes, and a drag across native-window boundaries.

### 23. Q9 A is a convention in the prototype and leaves gesture ordering underspecified

**Major · Q9 API and gesture handling · Plausible from code.**

`peekState` returns the full `ElemState`, including geometry fields. The inherited pure scroll view uses last frame's content height and viewport height to build its thumb, and the inherited pure virtual list uses `lastH` to pick the built range. AUT8 explicitly permits this. The Q9 A demos avoid those reads, but the API still makes the rejected pattern available. Its drag case publishes an unversioned insertion index for a prebuilt indicator. If the list reorders, a row disappears or a different scroll transform reaches the screen between capture and drop, that integer has no stable predecessor/successor or snapshot generation. The API also leaves the host without a caret and clip dependency for IME and tooltip portals, or a native capture contract. [Full store record, ui-q9-geometry/src/uicore.d:451](../../ui-q9-geometry/src/uicore.d#L451) · [Store accessor, ui-q9-geometry/src/uicore.d:973](../../ui-q9-geometry/src/uicore.d#L973) · [Inherited pure controls, ui-q9-geometry/src/widgets_pure.d:33](../../ui-q9-geometry/src/widgets_pure.d#L33) · [Reorder layout, ui-q9-geometry/src/q9_a.d:544](../../ui-q9-geometry/src/q9_a.d#L544) · [AUT8, authoring.md:148](../../../../../specs/ui/authoring.md)

**Fix.** Expose a typed read-only interaction snapshot to build and keep presented geometry in the host transaction. Give drag captures stable identity, generation, display/local transforms and cancellation. Express drops using neighbouring keys. Let active tooltips, sticky headers, selection handles and IME candidates query the appropriate composed-scene bounds without turning geometry into a general component input.

### 24. Memoisation keys omit inputs, and the equality oracle omits observable behaviour

**Major · Q1, Q5 and Q2 memo correctness · Plausible for proposed memo reuse.**

A memoised toolbar rendered with unchanged arguments and environment can open a menu after a store write. The prototype hashes arguments and `currentEnv`, then always calls the function, so that run is unable to catch stale reuse. `pure` in this signature permits observing the state of `ref Ui`. A memo hit would also have to account for children joining different scopes, surface/theme-dependent authored values, captured message payloads and lifetime of copied text or params. AUT1's pre-order comparison of identity, kind, configuration and text lacks a defined equality for erased messages, copied slices, focus, layout results, or draw commands. Before-and-after builds can compare equal while clicking different messages. The Q2 claim that `(container,width)` is a good reuse key is insufficient for a fixed-width card with edited text or a changed font. [Memo seam, ui-q9-geometry/src/uicore.d:2372](../../ui-q9-geometry/src/uicore.d#L2372) · [Q2 memo design, ui-q9-grid/NOTES.md:399](../../ui-q9-grid/README.md) · [AUT1–AUT3, authoring.md:97](../../../../../specs/ui/authoring.md) · [Borrowed frame storage, UI-O4, open-issues.md:107](../../../../../specs/ui/open-issues.md)

**Fix.** Define a memo dependency and invalidation contract before adding splicing. Trace store/context reads or limit memo sites to pure inputs explicitly supplied by the caller. Keep measured results keyed by content revision, effective constraints and dependencies. Test the composed frame and representative input messages with every cache both enabled and bypassed.

### 25. Animation history, clipping and nested exits need a lifetime contract

**Major · Q9 animation and UI-Q10 · Plausible from code.**

An animation-heavy view that displays fresh `animKey` values keeps appending entries, and every paint linearly searches that history. Reusing a key after a long absence animates from its stale old target. A continuous stream of exits with some ghost always live prevents bulk reclamation. Snapshotting an exit-animated parent and child also records the child's draw operations twice. Removing a card inside a scrollport records the card's subtree without the ancestor's active clip, then replays it above the whole frame. A clipped fragment can therefore appear as a full card on exit. The FLIP interpolation computes width and height but only applies x/y deltas to ordinary draw ops. Resizing at a fixed position jumps immediately. [Animation store and lookup, ui-q9-geometry/src/uicore.d:630](../../ui-q9-geometry/src/uicore.d#L630) · [Ghost creation and snapshot, ui-q9-geometry/src/uicore.d:659](../../ui-q9-geometry/src/uicore.d#L659) · [Paint-side clip scope, ui-q9-geometry/src/uicore.d:1766](../../ui-q9-geometry/src/uicore.d#L1766) · [Survey's exit snapshot contract, comparison.md:240](../../../../../research/ui-animation/comparison.md)

**Fix.** Scope animation keys, diagnose duplicate matches, evict completed entries individually, and release snapshots on session removal or reduced motion. Snapshot a composed render subtree with effective clip, layer and resource ownership. Define nested ownership and whether a transition interpolates position, size, or reflow. Validate interrupt, re-entry, reparent, and same-name transitions concurrently.

### 26. The 8–33% overhead is a prototype delta, with several changes in the control

**Major · Q2 performance methodology · Confirmed source differences and reproduced the Q2 benchmark.**

The +33% form calls the rewritten size-group mechanism, so that cohort already exercises a Q2 feature. In the paired rerun, the sampled A workloads rose about 9–34% in instructions. The form went from 94.92k to 127.05k and the closed toolbar from 63.31k to 70.40k. The other cases still carry 232-byte records instead of 192 and pay instrumentation, cache initialisation and intrinsic dispatch. A hot-field tag only targets part of this cost. The benchmark has no controlled ablation for record size, counters, per-frame caches, and size-group replacement. The optimized Q2 rerun reproduced 463k versus 11.07M instructions for cached/uncached depth-6 grids, but the result addresses that shape only. [Reported comparison, ui-q9-grid/NOTES.md:224](../../ui-q9-grid/README.md) · [Q9 rerun on its own core](probes/geometry-bench-ldc.txt) · [Q9 rerun on the Q2 core](probes/q9-on-grid-bench-ldc.txt) · [Form workload, ui-q9-grid/src/q9_bench.d:135](../../ui-q9-grid/src/q9_bench.d#L135) · [Cache initialisation, ui-q9-grid/src/uicore.d:1538](../../ui-q9-grid/src/uicore.d#L1538) · [Rerun log](probes/grid-bench-ldc.txt)

The layout-only timed closure repeatedly lays out an already arranged tree, with no reset or rebuild. `layOut` clears intrinsic/group caches, while previously rebased container widths, published data and the shape cache persist across iterations. Full-frame timing separately calls `reset`. The post-batch hash compares geometry at a fixed input, with no cross-variant equality and no verification of text, visibility behaviour, hit targets or draw content. The length microbench passes array length through `blackBox` and writes the sum to an unread static sink. Current measured instruction totals of 27.60k, 50.95k and 93.22k show substantial work survived optimisation. The harness still permits dead-store elimination and gives no checksum on the resolved lengths. Treat reported wall times as warm measurements and include the perf runner's assert-enabled warning and dropped LLC counters. [Benchmark registration, ui-q9-grid/src/q2_bench.d:48](../../ui-q9-grid/src/q2_bench.d#L48) · [Length microbench, ui-q9-grid/src/q2_bench.d:135](../../ui-q9-grid/src/q2_bench.d#L135) · [Layout reset, ui-q9-grid/src/uicore.d:2010](../../ui-q9-grid/src/uicore.d#L2010) · [Rerun log](probes/grid-bench-ldc.txt)

**Fix.** Isolate costs with same-build switches, including cold/lazy allocation for optional features and a version without counters. Benchmark unchanged frames separately from resize, publication, cache churn and first visits. Black-box the computed sum and compare layout and output across variants. The remaining overhead depends on the protocol and workloads and should be measured before promising that it disappears.

### 27. The Q9 A/B benchmark excludes the events that motivated the decision

**Major · Q9 performance methodology · Confirmed from the timed inputs.**

Registration runs six frames before recording results. Timed inputs keep viewport size and content constant. Tooltips never receive hover in the timed case, the toolbar is closed, the virtual list stays near the start, and the animation benchmark builds the same cards at time zero each iteration. It never moves, retargets, exits or snapshots an animation. A and B each validate against their own steady-state hash. This answers a cost-of-steady-state question, but cannot establish event-to-correct-frame latency, compare equivalent output, or quantify settling and all-candidate build on a real resize. For example, a long press that opens a 30-item overflow menu and then resizes performs work absent from the closed-menu comparison. [Warm-up and hash, ui-q9-geometry/src/q9_bench.d:41](../../ui-q9-geometry/src/q9_bench.d#L41) · [Tooltip fixture, ui-q9-geometry/src/q9_bench.d:73](../../ui-q9-geometry/src/q9_bench.d#L73) · [Animation fixture, ui-q9-geometry/src/q9_bench.d:145](../../ui-q9-geometry/src/q9_bench.d#L145)

The B settle detector also conflates different height-index states. Two known rows of heights `[1,3]` becoming `[3,1]` have the same total and known count, so a reader of the first prefix can return stale while `readsSettled` reports success. A fair evaluation needs a valid convergence predicate even for the variants whose policy is rejected. [Index fingerprint, ui-q9-geometry/src/uicore.d:1660](../../ui-q9-geometry/src/uicore.d#L1660) · [Settle check, ui-q9-geometry/src/uicore.d:1689](../../ui-q9-geometry/src/uicore.d#L1689)

**Fix.** Replay a common interaction trace and report work to the first correct frame, cost per presented frame, tail latency and peak memory. Compare a presentation checksum and hit/focus expectations alongside counters. Include a version of B that uses a stable gutter or the same logical anchor model if measuring those individual design choices.

### 28. The quarter-pixel hit rate cannot justify a shaping policy

**Major · Q2 typography and measurement · Source analysis with an arithmetic counterexample.**

The sweep repeats a small set of labels with one monotone resize, over a cache that has no eviction. It counts speculative layout sizes encountered by the width solver and never paints the sweep. The cache only counts code points and longest words, while the wrap path still scans text. Rehashing reinserts old entries via `put`, which marks them as used in the current frame and can undercount `firstUses` for keys used later in that frame. New chat messages or edited code make the vocabulary grow indefinitely across a long session. Real shaping also varies by font/fallback, variation axis, script, locale, direction and features, none of which the proposed text-hash-and-size key represents. The invisibility claim fails even under the prototype font model: at width 20, four glyphs at 10.09375px exceed the line at half-em advance, and snapping to 10px makes them fit. That changes a whole line. [Sweep, ui-q9-grid/src/q2_report.d:85](../../ui-q9-grid/src/q2_report.d#L85) · [Cache and rehash, ui-q9-grid/src/uicore.d:1018](../../ui-q9-grid/src/uicore.d#L1018) · [Advance and wrapping, ui-q9-grid/src/uicore.d:1435](../../ui-q9-grid/src/uicore.d#L1435) · [Claim, ui-q9-grid/NOTES.md:252](../../ui-q9-grid/README.md)

**Fix.** Measure actual shaping on multilingual, scrolling and edited text with bounded cache size and shaping-context keys. Preserve use stamps on resize. Measure wrap threshold changes, distinct displayed runs, frame time and memory before setting a default quantum. LAY5's grapheme-correct backend seam should cover combining marks, CJK and bidi before terminal cell claims are accepted. [LAY5, layout.md:73](../../../../../specs/ui/layout.md)

### 29. Integer geometry changes meaning at boundaries

**Major · Grid rounding and proportion arithmetic · Three effects confirmed in LDC. Further cases are source analysis.**

- Three one-unit tracks with ½-unit gaps have their third start at x=3. The prototype rounds each gap first and starts it at x=4. Repeated gaps make the error accumulate. The ½-unit bound for `roundEdges` applies to the track prefix it receives and does not establish a bound for actual positions that also include gaps and alignment. Also, three equal `1fr` columns have integer sizes [0,1,0] at width 1 and [1,0,1] at width 2. Total width is preserved in that case, while the middle track loses a cell on window growth. The existing test checks a prefix property, which is different from monotonicity of individual sizes. [Gap resolution, ui-q9-grid/src/grid.d:1212](../../ui-q9-grid/src/grid.d#L1212) · [Track and gap placement, ui-q9-grid/src/grid.d:1131](../../ui-q9-grid/src/grid.d#L1131) · [Gap repro, ui-q9-grid/src/review_grid_oracles.d:254](ui-q9-grid/src/review_grid_oracles.d#L254) · [One-cell repro, ui-q9-grid/src/review_grid_oracles.d:186](ui-q9-grid/src/review_grid_oracles.d#L186)
- `Len.px(33_554_432)` resolves to −33,554,432 after multiplying in an `int`. `Len.px(-1)` can also reach fixed track bases, and applying negative or greater-than-255 padding via a cast to `ubyte` wraps. A one-cell auto-scroll viewport reserves one cell for its bar, allowing a zero or even negative inner width after padding. Measuring text at width ≤0 returns close-time height, a dubious overflow policy. A descending `Len.fluid(24,12,320,800)` interpolates down; a coincident breakpoint silently returns the first endpoint for every width. There is no contract defining whether these inputs are supported, normalised or errors. [Length creation and interpolation, ui-q9-grid/src/fluid.d:42](../../ui-q9-grid/src/fluid.d#L42) · [Padding narrowing, ui-q9-grid/src/uicore.d:1375](../../ui-q9-grid/src/uicore.d#L1375) · [Large length repro, ui-q9-grid/src/review_grid_oracles.d:178](ui-q9-grid/src/review_grid_oracles.d#L178) · [Scrollbar arithmetic, ui-q9-geometry/src/q9_a.d:270](../../ui-q9-geometry/src/q9_a.d#L270) · [Zero remaining text width, ui-q9-geometry/src/uicore.d:1249](../../ui-q9-geometry/src/uicore.d#L1249)

**Fix.** Round shared absolute edges including gaps and distributed alignment. Specify which sum and error properties hold at each conversion and publish an explicit policy for narrow tracks, including minimum visible widths for controls. Use checked wide products and saturating or rejecting conversions with a documented size range. Decide what zero-size content, negative gaps, reversed values and zero-width intervals mean. Distinguish the empty-grid extent from the positive minor count used inside placement. For example, an otherwise empty fit grid with `autoCols: px(5)` and default row flow synthesises one implicit column and reports a width of 5 through its min/max-content solver. [Synthetic minor track, ui-q9-grid/src/grid.d:533](../../ui-q9-grid/src/grid.d#L533)

### 30. The specs need contracts for actual layout inputs, outputs and capacity failure

**Major · AUT22–AUT40 and LAY1–LAY13 · Document and source analysis.**

AUT22–AUT23 require fit sizes at close. A form whose widest group label opens in a later branch has no final answer at the earlier close; a fit summary wrapping at a future container width has the same problem. Q2 deliberately skips close-time measure on provisional boxes and lets `rawKids` layouts receive unresolved child fits. AUT35's title promises one measurement while AUT37 requires close and layout calls, and the core calls once for both fit axes while the wording calls for once per fit axis. LAY4 claims both directions can be queried, but the proposal exposes horizontal intrinsics and height-for-width, insufficient for height-driven content, orthogonal writing and aspect-ratio transfers. `heightDefinite` is currently any size mode besides fit, so a percent or grow mode still counts as definite when its available block size is unresolved. `Grid.measure` treats the presence of a max width as exact width and never passes a definite height to `solve`. A provisional solve and arrange solve can therefore use different track counts. [AUT22–AUT25, authoring.md:251](../../../../../specs/ui/authoring.md) · [AUT33–AUT40, authoring.md:321](../../../../../specs/ui/authoring.md) · [LAY4 and LAY13, layout.md:72](../../../../../specs/ui/layout.md) · [Provisional close, ui-q9-grid/src/uicore.d:1862](../../ui-q9-grid/src/uicore.d#L1862) · [Definiteness test, ui-q9-grid/src/uicore.d:408](../../ui-q9-grid/src/uicore.d#L408) · [Grid measure, ui-q9-grid/src/grid.d:126](../../ui-q9-grid/src/grid.d#L126)

AUT24's no-allocation condition based solely on element count is false as a design constraint. One node can change from a short label to a substantially longer label or params string, or add a new shaping key, while retaining the same element count. Q2 scratch and publication have separate byte high-water marks. AUT25's host-readable capacity failure is deferred even though ordinary Q9/Q2 nesting can hit the 8- and 48-entry recursive measure buffers. AUT34 names two function pointers even as Q2 grows additional intrinsic and participant callbacks. AUT40 and LAY3 need to reconcile abstract cells with GUI pixels and internal fractions. [AUT24–AUT25, authoring.md:262](../../../../../specs/ui/authoring.md) · [Geometry depth assertion, ui-q9-geometry/src/uicore.d:1169](../../ui-q9-geometry/src/uicore.d#L1169) · [Grid depth assertion, ui-q9-grid/src/uicore.d:1990](../../ui-q9-grid/src/uicore.d#L1990) · [LAY3, layout.md:66](../../../../../specs/ui/layout.md)

**Fix.** Distinguish preferred, min/max-content, exact and bounded constraints on both axes. Specify when fit is provisional and which measure requests are deterministic. Define heap reuse against per-table high-water capacities and advance the host error delivery and recovery contract before introducing new scratch structures. Reconcile AUT33–AUT40, LAY1, LAY3, LAY4, LAY9 and LAY13 in one revision. Keep built-in flow's complexity bound separate from the admission limits for optional solvers.

### 31. Copied layout parameters can retain caller-owned memory

**Major · UI-Q7/UI-Q8 lifetime and Q2 extension API · Plausible from code.**

A helper constructs its track list in a local `Track[2]` and passes its slice in `Grid.cols`. The params check only requires D POD and `keep` copies the slice descriptor as part of the enclosing bytes. The function can return a node before an ancestor measures or arranges it. That copy cannot make the track array live as long as the frame. Even for an array that stays alive, another alias can change the tracks between the two solves, invalidating memoisation. The grid comment requires caller-owned frame-stable arrays, while the public AUT34 copy contract does not say which data are borrowed or how the borrow is enforced. This also affects painter data such as diagram edge arrays. [Grid params, ui-q9-grid/src/grid.d:107](../../ui-q9-grid/src/grid.d#L107) · [Layout POD gate, ui-q9-grid/src/uicore.d:506](../../ui-q9-grid/src/uicore.d#L506) · [Arena copy, ui-q9-grid/src/uicore.d:1950](../../ui-q9-grid/src/uicore.d#L1950) · [Diagram painter, ui-q9-geometry/src/q9_a.d:514](../../ui-q9-geometry/src/q9_a.d#L514) · [AUT34, authoring.md:329](../../../../../specs/ui/authoring.md)

**Fix.** Specify which values are owned and enforce the boundary. Copy variable-length params into the arena and store checked handles, or accept immutable frame-long resources through an API that proves their lifetime. Add compile-time negative tests for stack-local slices and delegates and cover mutable aliasing during frame replay.

### 32. RTL and subgrid edge padding have gaps in the stated conformance profile

**Minor · CSS scope and conformance reporting · RTL API gap confirmed by inspection. Edge-padding prototype result confirmed, with a browser disagreement.**

In a 12-unit RTL grid with 4+8 tracks, Firefox places line 1's item at x=8. Grid has only physical x accumulation and no direction input on `Grid` or `Env`. This excludes translated forms and RTL dashboards even when authoring stays in logical row/column terms. Separately, §9 specifies hypothetical contributions from the nearest occupied track when an inherited edge is empty. For columns `2 auto` with 5 units of subgrid start padding and a six-unit item in column 2, the text of that rule suggests an 11-unit contribution spanning both tracks, or at least 9 units in the second. The prototype only transfers padding to a descendant already touching the edge and returns 6. Firefox 150.0.1 also returned 6 in this fixture, so this case establishes a spec interpretation with a competing browser result. [Grid params, ui-q9-grid/src/grid.d:107](../../ui-q9-grid/src/grid.d#L107) · [Logical direction gap, ui-q9-grid/src/grid.d:1163](../../ui-q9-grid/src/grid.d#L1163) · [Subgrid contributions, ui-q9-grid/src/grid.d:1342](../../ui-q9-grid/src/grid.d#L1342) · [Padding probe, ui-q9-grid/src/review_grid_oracles.d:264](ui-q9-grid/src/review_grid_oracles.d#L264) · [Firefox output](probes/firefox.json) · [CSS Grid L2 §9](https://www.w3.org/TR/css-grid-2/#subgrids)

**Fix.** Define writing direction as an input inherited by layout, or exclude RTL explicitly from the initial profile. Check padded, partially occupied subgrids against WPT and a second browser before choosing their compatibility rule. Use validated named areas and check exact names after hashing if accepting arbitrary application-facing names.

## Added probes and reproduction

- [Grid LDC regression oracles](ui-q9-grid/src/review_grid_oracles.d) and [captured output](probes/grid-ldc.txt). Sixteen failing regressions. From `ui-q9-grid`, run `./run.sh 'dub test --compiler=ldc2 --skip-registry=all -- -i review'`.
- [Geometry LDC regression oracles](ui-q9-geometry/src/review_geometry_oracles.d) and [captured output](probes/geometry-ldc.txt). Six failing regressions. Run the same command from `ui-q9-geometry`.
- [Independent CSS fixtures](probes/css-grid-oracles.html), [Firefox recorder](probes/run_css_oracles.py) and [recorded coordinates](probes/firefox.json). From the review root run `python3 probes/run_css_oracles.py`, or open the HTML and read the visible JSON table. The runner uses a temporary profile and localhost only.
- [Optimized LDC Q2 benchmark](probes/grid-bench-ldc.txt). From `ui-q9-grid`, run `./run.sh 'dub test -b bench --compiler=ldc2 --skip-registry=all -- -i ui.q2 --bench --perf --group-by=case'`.

- [Optimized Q9 benchmark on the geometry core](probes/geometry-bench-ldc.txt) and [on the Q2 core](probes/q9-on-grid-bench-ldc.txt). Run the same optimized benchmark command from each directory with `-i ui.q9` in place of `-i ui.q2`.

## Decisions I would reverse or reopen

- **UI-Q7 identity and delivery.** Keep the top-down children stack, but move stable keyed identity and reparent semantics ahead of editor and accessibility migration. Reopen the compiler-specific authoring surface as a delivery gate. A supported scoped-builder entry point can preserve the same node semantics for stock compilers and provide a differential oracle, since AUT50 still depends on frontend behaviour and the research documents prior escape-analysis unsoundness. [UI-Q7 research, index.md:360](../../../../../research/ui-authoring/index.md) · [AUT50, authoring.md:471](../../../../../specs/ui/authoring.md)
- **UI-Q8 capabilities.** Replace the four-kind restriction as a proxy for widget support with explicit editor, accessibility and event capabilities. Keep rendering representation and widget input semantics independently testable.
- **UI-Q9 A.** Keep raw geometry out of ordinary build. Reopen the blanket ban on layout-time materialisation and the implicit input policy. Specify a scoped, budgeted same-frame materialiser, typed layout dependencies, and a committed presentation scene. B's general previous-rectangle read is unnecessary for those changes.
- **UI-Q9 Q2.** Separate fluid lengths and typography policy from CSS Grid and subgrid. Keep an independently tested track solver in the library and the existing core 1-D sizing contract until equivalence is demonstrated. If a public extension cannot enforce phase ownership and bounded dependencies, use a private per-axis subgrid interface for the first implementation. A dedicated core grid kind makes sense only if measured integration costs show that seam cannot meet correctness and performance requirements. Keep the size-group feature independent of general participation.
