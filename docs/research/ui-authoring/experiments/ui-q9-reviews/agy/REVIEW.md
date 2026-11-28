# Adversarial Review: `sparkles:ui` Authoring Design (UI-Q1–UI-Q9) and Prototypes

All 25 empirical probes referenced below live in `ui-q9-grid/src/adversarial_probes.d` and pass under LDC (`cd ui-q9-grid && ./run.sh 'dub test --compiler=ldc2 --skip-registry=all -- -i probe.'`). Line numbers cite `ui-q9-grid/src/*` (and `ui-q9-geometry/src/*` where identical), `docs/specs/ui/authoring.md`, `docs/specs/ui/layout.md`, `docs/research/ui-authoring/index.md`, and `docs/research/ui-animation/comparison.md`.

---

## Findings (ranked most severe first)

### 1. `@safe` DIP1000 memory-safety hole: `ui.layout`, `ui.painter`, and `ui.on` escape stack slices into `ui.arena` (use-after-return)

- **Severity:** critical
- **Area:** core memory safety / `AUT5`, `AUT33`, `AUT34`, `UI-O1`
- **Status:** confirmed (running `probe.1.safeUseAfterReturn.layoutParams`)
- **Evidence:**
  - `ui-q9-grid/src/uicore.d:506-531` (`layout(L)(ref Ui, in L)`, `painter(P)(ref Ui, in P)`), `uicore.d:1951-1958` (`keep(T)(scope ref const T)`), `uicore.d:3263-3268` (`on(M)`), `uicore.d:465-469` (`viewAs!T`). Same in `ui-q9-geometry/src/uicore.d:405, 414, 1133, 2332`.
  - Under `-preview=in -preview=dip1000`, `in L params` means `scope const L`. `__traits(isPOD, Grid)` and `__traits(isPOD, EdgePainter)` are **true** even though `Grid` holds four slices (`const(Track)[] cols, rows`, `colRepeat.tracks`, `areas`) and `EdgePainter` holds `const(DEdge)[]`.
  - `ui.keep` takes `scope ref const T` and `@trusted`-blits its raw bytes into `ui.arena`, smuggling any `scope` stack pointer past DIP1000; `viewAs!L` casts it back during `layOut` after the component's stack frame is gone.
  - **Repro (`probe.1`):** `@safe` `buildWithStackTracks` builds `Track[2] localCols = [px(10), px(20)]` and calls `ui.layout(Grid(cols: localCols[]))`. It compiles cleanly under `@safe -preview=in -preview=dip1000`, `clobberStack()` overwrites the stack, and `layOut` reads garbage: laid-out widths become `25, 25` instead of `10, 20`.
- **Suggested fix:** Enforce `static assert(!hasIndirections!L)` (from `std.traits`) for `layout`, `painter`, and `on`, OR store variable-length data (track lists, area tables, edge arrays) in the frame arena via explicit `ui.copySlice(...)` handles rather than raw D slices inside POD structs. Never accept `scope` indirections into a `@trusted` byte-copying `keep`.

### 2. Intrinsic cache ON vs OFF produces different layouts for baseline-aligned custom layouts (falsifies cache soundness claim)

- **Severity:** critical
- **Area:** core layout / intrinsic cache / `NOTES.md:29-30`
- **Status:** confirmed (running `probe.11.cache.baselineDivergesCacheOnVsOff`)
- **Evidence:**
  - `ui-q9-grid/src/uicore.d:2134` (`computeHeight` stores `base = m.baseline >= 0 ? m.baseline + r.pad.t + r.border : -1`), `uicore.d:1789-1799` (`baselineFor`).
  - When any custom layout has no first baseline (`m.baseline == -1` — including every layout whose `measure` returns `Size`, such as `Aspect`, `ClampLines`, `ChooseByWidth`, or an empty `Grid`), `computeHeight` caches `c.b0 = -1`.
  - `baselineFor` checks `if (c.w0 == w && c.b0 != -2) return c.b0;` and returns **`-1`** instead of synthesising the baseline from `heightFor(n, w)`. With `intrinsicCache = false`, line 1799 sees `m.baseline < 0` and returns `heightFor(n, w)`.
  - **Repro (`probe.11`):** Grid `[100px, 100px]` with `alignItems: GA.baseline` containing `32px` text (`ascent=26`) and `Aspect(16, 9)` (`h=56`). Cache ON: `text=(0,0,100,40)`, `aspect=(100,27,100,56)`. Cache OFF: `text=(0,30,100,40)`, `aspect=(100,0,100,56)`. Directly refutes `NOTES.md:29-30` ("identical with the intrinsic cache on or off").
- **Suggested fix:** In `computeHeight` (`uicore.d:2134`), store `base = m.baseline >= 0 ? m.baseline + r.pad.t + r.border : m.h + extra` (or in `baselineFor`, treat `< 0` as `heightFor(n, w)` rather than only `-2`).

### 3. "Cached growth is linear" is false: 2-slot `ICache` + container `rebase` invalidation still explodes cubically ($O(d^3)$) and exponentially ($O(2^d)$) WITH the cache ON

- **Severity:** critical
- **Area:** algorithmic complexity / `ICache` / `rebase` / `NOTES.md:48`
- **Status:** confirmed (running `probe.12.cache.thrashAndContainerExponential`)
- **Evidence:**
  - `ui-q9-grid/src/uicore.d:957-962` (`ICache` has only 2 height slots `w0, w1` with alternating eviction), `uicore.d:1516-1527` (`rebase` calls `invalidate(c + 1, r.end)`, wiping the ENTIRE subtree's `ICache` whenever a container is queried at a different width).
  - `q2_report.d`'s `nestedGrids` was linear only because each level queried its child grid at a single width with no `container: true`.
  - **Repro (`probe.12a`):** Nesting a 3-width probing layout with `intrinsicCache = true` thrashes the 2-slot cache: `heightC` at depths 2, 4, 6, 8 = **`25 → 105 → 273 → 561`** ($O(d^3)$).
  - **Repro (`probe.12b`):** Nesting a **2-width** probing layout (like `AutoScroll`) with `container: true` and `intrinsicCache = true`: every width toggle calls `rebase`, wiping all descendant caches: `heightC` at depths 2, 4, 6, 8 = **`14 → 92 → 422 → 1760`** (pure **$O(2^d)$ exponential**, ~4× per 2 levels).
- **Suggested fix:** Expand the height cache to ≥ 8–9 slots (as Taffy does in `CACHE_SIZE = 9`) and key `ICache` entries on `(width, basisW)` (or keep per-container memoisation) instead of mutating `NodeRec` in place and wiping `[c+1, r.end)` on every `rebase`.

### 4. `Kind.text` with `w: Sizing.grow` or `w: Sizing.percent(...)` NEVER wraps in `heightFor` (always reports 1 line)

- **Severity:** critical
- **Area:** core layout / `ui-q9-grid` & `ui-q9-geometry`
- **Status:** confirmed (running `probe.15.layout.computeHeightDisagreesWithArrange`)
- **Evidence:**
  - `ui-q9-grid/src/uicore.d:2124-2126` and `ui-q9-geometry/src/uicore.d:1258`:
    `if (!r.provisional && w >= cast(int) r.fitW && !custom && (r.kind == Kind.text || (r.wMode != SizeMode.grow && r.wMode != SizeMode.percent))) return r.fitH;`
  - For `wMode == SizeMode.grow` or `SizeMode.percent`, `sizeOf` (`uicore.d:1889`) sets `r.fitW = 0`. Because `r.kind == Kind.text` bypasses the `wMode` check, `w >= 0` is always true and `computeHeight` returns `r.fitH` (`1` line) without ever wrapping.
  - **Repro (`probe.15a`):** 50-char text in a 40-wide column with `w: Sizing.percent(50)` (`w=20`, needs 3 lines) and `w: Sizing.grow` (`w=40`, needs 2 lines) both lay out with **`h = 1`**!
  - **Related `computeHeight` bugs confirmed in `probe.15b–d`:**
    - `Dir.column` (`uicore.d:2145`) computes `kw = min(fitWOf(c), innerW)` for non-`grow` children, which gives **`kw = 0`** for `Sizing.percent` boxes (measuring 1 line instead of 3: `col.h=1` while child `box.h=3`), and clamps `Sizing.fixed` children that `arrangeFlow` does not clamp.
    - Non-provisional `Dir.stack` (`uicore.d:2153`) checks `&& r.provisional`, falling through to `return r.fitH` (`1`) when narrowed (`stack.h=1` while child `box.h=3`).
    - `Grid` (`grid.d:171-174`) ignores `Sizing.percent` on children completely (stretches `Sizing.percent(50)` to 100%).
- **Suggested fix:** Remove the `r.kind == Kind.text ||` bypass at `uicore.d:2125` (only shortcut when `r.wMode == SizeMode.fit`); use `resolve(...)` for `kw` in `computeHeight(Dir.column)`; remove `&& r.provisional` on `Dir.stack`; handle `SizeMode.percent` in `Grid`.

### 5. `ui.memo` and `ui.mapMsg` insert real `NodeRec` wrappers, breaking `Grid` placement, `subgrid`, `LayoutData`, `Sizing.grow`, and `AUT3`

- **Severity:** critical
- **Area:** core architecture / `AUT3`, `AUT6`, `AUT38`
- **Status:** confirmed (running `probe.14.memoAndMapMsgBreakGridAndSubgrid`)
- **Evidence:**
  - `ui-q9-grid/src/uicore.d:3289` (`mapMsg` appends `Kind.mapMsg`), `uicore.d:3319` (`memo` appends `Kind.memo`).
  - `Grid` inspects direct children (`grid.d:158, 483, 518`: `ctx.dataOf(e)`, `ctx.participantOf(e, inst.self)`). Wrapping any grid child in `ui.memo` or `ui.mapMsg` hides its `LayoutData` (`cell`, `area`) and `host` behind the wrapper node.
  - **Repro (`probe.14`):** `ui.memo!memoSubgrid()` inside a Grid has `publishedOf(subNode) == []` (subgrid completely disabled). `ui.mapMsg!idMsg(ui.text(..., data: cell(col: 2, row: 2)))` is placed at `y = 0` instead of `y = 1`.
  - **Spec contradiction (`AUT3`):** `AUT3` keys `memo` only on `(fn, args, env)` — omitting `ElementStore` (`peekState`), `ui.surface`, and `ui.theme`! Yet `AUT1` lets components read `ElementStore` (hover, open, focus, scrollY, caret), and Q2 lets components read `ui.surface`/`ui.theme`. Memoising any stateful widget (`truncLabel`, `clampedText`, `autoScroll`, `virtualRows`, `moreButton`) or responsive widget (`shell`) returns stale UI, directly violating `AUT3` ("equal to every memo site evaluated").
- **Suggested fix:** Make `mapMsg` a pure scope push/pop on the builder's open stack (zero `NodeRec` emitted; store the `mapMsg` chain index on `MsgRec` at `ui.on` time!). Make `memo` splice its child directly without a layout-participating wrapper node, and either include store-read version/surface/theme in the memo key or forbid `peekState`/`surface` reads inside `memo`.

### 6. Unlisted CSS Grid L2 track-sizing bugs in `grid.d` (4 distinct spec violations)

- **Severity:** critical
- **Area:** CSS Grid L2 correctness (`ui-q9-grid/src/grid.d`)
- **Status:** confirmed (running `probe.2`, `probe.3`, `probe.4`, `probe.7`)
- **Evidence:** None of these four divergences is on `NOTES.md:583-618`'s deviation list:
  1. **Span-1 + span-2 on flexible tracks over-allocates (`grid.d:976, 1036-1044`, `probe.2`):** Step 2 (non-spanning items) skips `tr.maxK == TF.flex` and lumps span-1 items into Step 4 alongside spanning items in a single `distribute` batch. With `[1fr, 1fr]`, Item 0 (col 1, span 1, width 20) + Item 1 (cols 1..2, span 2, width 24) in `W=24`: CSS Grid L2 §11.5 sets Track 0 = 20 in Step 2, then distributes `24 - 20 = 4` → **`[22, 2]` (sum 24)**. `grid.d` runs both from `base = [0, 0]` → **`[20, 12]` (sum 32, 33% overflow)**.
  2. **Non-affected tracks illegally swallow `space` in `distribute` (`grid.d:847-853`, `probe.3`):** CSS Grid L2 §11.5.1 has no step where non-affected tracks absorb remaining `space` before beyond-limits distribution. With `[minmax(10px, 100px), minmax(auto, 20px)]` and a spanning item of `min-content = 50`: CSS yields `min-content = 50` (`[10, 40]`). `grid.d:847-853` lets non-affected Track 0 absorb the remaining `20`, reporting **`min-content = 30`** (`[10, 20]`) — overflowing the grid's own min-content width by 20 cells!
  3. **`auto` minimum under `max-content` constraint uses `limitedMin` instead of `limitedMax` (`grid.d:987-993`, `probe.4`):** In Step 2 (non-spanning items), `if (constrained)` uses `CK.limitedMin` for BOTH `min-content` and `max-content` constraints instead of `CK.limitedMax` under `Cons.maxContent` (CSS Grid L2 §11.5.2). For `[minmax(auto, min-content)]` with `"hello world"` (min 5, max 11) at fit-width: CSS gives **`11`**, `grid.d` gives **`5`**.
  4. **`auto-fill`/`auto-fit` broken whenever any non-repeated template track is intrinsic (`grid.d:374-379`, `probe.7`):** `sizeOf(t)` sets `definite = false` when iterating non-repeated `tmpl`, forcing `count = 1`. For `cols: [auto]` + `repeat(auto-fill, 10px)` at `W=100`: CSS Grid L2 §7.2.3.2 treats non-repeated intrinsic tracks as 0 and produces 10 repeats; `grid.d` produces **1 repeat** (wrapping item 2 onto row 1).
- **Suggested fix:** (1) Do not skip `TF.flex` in Step 2 (only skip `TF.flex` for growth-limit updates); only pass `span > 1 && crossesFlex` to Step 4. (2) Delete lines 847–853 in `distribute`. (3) Split `constrained` in Step 2: `ax.cons == Cons.maxContent ? CK.limitedMax : ax.cons == Cons.minContent ? CK.limitedMin : CK.minimum`. (4) Only clear `definite` when sizing `rep.tracks`, not `tmpl`.

### 7. CSS Grid §8.5 placement bugs: Step 1 & Step 2 merged (causes item overlap) and negative lines silently turn into `auto`

- **Severity:** major
- **Area:** CSS Grid L2 placement (`ui-q9-grid/src/grid.d`)
- **Status:** confirmed (running `probe.5`, `probe.6`)
- **Evidence:**
  1. **Overlap (`grid.d:562-578`, `probe.5`):** CSS Grid L2 §8.5 places items with definite positions in _both_ axes (Step 1) before items locked to only the major axis (Step 2). `grid.d` merges them into one DOM-order loop. Item 0 (`cell(row: 1)`) + Item 1 (`cell(row: 1, col: 1)`) in `[5px, 5px]`: CSS places B at `(0,0)` and A at `(5,0)`; `grid.d` places **both at `(0,0)`** on top of each other.
  2. **Negative line sentinel collision (`grid.d:453-475`, `probe.6`):** `ls = nl + a`, using `-1` as the `auto` sentinel. In a 3-column grid (`nl = 4`), `cell(col: -5)` computes `ls = -1` (and `-6` computes `-2`, failing `ls >= 0` and falling into `else s = -1`), silently turning negative lines before line 1 into **`auto`** (contradicting `NOTES.md:593` "such lines clamp to 0"; line 473 `if (s < -1) s = 0;` is dead code).
  3. **O(items × cols) occupancy matrix crashes `ScratchStack` (`grid.d:536-541`, `uicore.d:1102`):** `majorMax += (ms[k] >= 0 ? ms[k] : 0) + mspan[k]` allocates `majorMax × minorCount` bools (e.g. 5,000 items in 250 cols = 1.25 MiB > 1 MiB chunk → `assert` crash).
- **Suggested fix:** Run Step 1 (`ms >= 0 && ns >= 0`) and Step 2 (`ms >= 0 && ns < 0`) in two separate loops; track `hasStart`/`hasEnd` booleans separately from clamped indices; size `occ` dynamically or use a sparse/row-indexed bitmap.

### 8. Subgrid row measurement bugs: misses `auto-fit` collapse and resolves fluid `colGap`/tracks against the HOST instead of the subgrid

- **Severity:** major
- **Area:** Subgrid (`ui-q9-grid/src/grid.d:1430-1479`)
- **Status:** confirmed (running `probe.9`, `probe.10`)
- **Evidence:**
  1. **Missing `collapse` (`grid.d:1454-1467`, `probe.9`):** For `subRows: true, subCols: false`, `collectRowsInto` re-implements column solving inline and omits `auto-fit` collapse. A subgrid with `colRepeat: autoFit` of `minmax(100, 1fr)` in a `300`-wide cell holding one 250-cell wrapping text measures row height at `w=100` (**3 lines**), while `arrange` collapses empty tracks and lays out the text at `w=300` (**1 line**), leaving 2 blank rows.
  2. **Wrong container basis (`grid.d:1454, 1456, 1461, 1466`, `probe.10`):** `ctx` in `collectRowsInto` is the **host's** `LayoutCtx` (`ctx.self == host`), not the subgrid's. Calling `ctx.resolve(sub.colGap)` and `makeTracks(..., ctx)` resolves `Basis.container` fluid gaps and tracks against the host's width instead of the subgrid's (`ctx.enter(it.e, aw)` rebased `it.e`, not `host`!). In `probe.10`, `collectRowsInto` resolves `colGap = 200` (host 1200) → `colW = 50` → `h = 3`, while `arrange` resolves `colGap = 0` (subgrid 300) → `colW = 150` → `h = 1`.
  3. **`deepCount` / `descendants` (`grid.d:1532-1548`)** walks _every_ descendant inside non-subgrid subtrees and allocates `AxisItem`s for all of them, crashing the 1 MiB `ScratchStack` on rich card contents.
- **Suggested fix:** Factor column-solve into a helper called with a `LayoutCtx` bound to `it.e` (with `collapse` included), and stop `descendants` recursion at any non-subgrid element.

### 9. `fr` truncation violates "total = container" integer-exact invariant; `auto` stretch dumps all remainder onto the last track

- **Severity:** major
- **Area:** Grid fixed-point arithmetic & rounding (`ui-q9-grid/src/grid.d:917, 1102-1103, 1119`)
- **Status:** confirmed (running `probe.8.grid.frDriftTotalNotContainer`)
- **Evidence:**
  - `grid.d:917`: `const hyp = left * 100 / flex;` truncates to 1/64 before multiplying by `n` tracks, losing up to `n/64` pixels (and `fraction * tr.flex / 100` at line 1103 truncates a second time).
  - **Repro (`probe.8`):** `199 × 1fr` in `W = 1000`: `hyp = 321`, `199 * 321 = 63879`, `roundLu(63879) = 998` — **2 px short of 1000**, violating the core `total == container` invariant (`LAY6`, `NOTES.md:142`). (At 65 tracks it is already off by 1 px; at 1000 tracks off by ~15 px.)
  - `grid.d:1119` (§12.8 `auto` stretch): `const share = ++seen == autos ? left : free / autos;` dumps the entire `free % autos` remainder (up to `autos - 1` sub-units) onto the last track.
- **Suggested fix:** Keep `hyp` at higher precision (e.g. `×65536` or rational `(left, flex)` with running exact prefix sum) until `roundEdges`, and distribute `free % autos` one sub-unit per track in §12.8.

### 10. `q2_bench.d` `(layout)` benchmarks are invalid: they skip 100% of container rebases, length resolutions, and subgrid publishes

- **Severity:** major
- **Area:** benchmark methodology (`ui-q9-grid/src/q2_bench.d:54-56`, `NOTES.md:157-173`)
- **Status:** confirmed (running `probe.19.bench.layoutOnlySkipsRebaseAndPublish`)
- **Evidence:**
  - `q2_bench.d:54-55` times `() { c.ui.layOut(c.w, c.h); ... }` repeatedly on the same built frame without resetting `nodes[c].basisW` or `pubs`.
  - `rebase` (`uicore.d:1519`) short-circuits when `r.basisW == outerW`, and `publish` (`uicore.d:1623`) short-circuits when `pubArena[...] == data`.
  - **Repro (`probe.19`):** On `24 fluid cards` at 1280 px, a real frame's `layOut` runs **`rebases=24, lensResolved=134, invalidations=24`**. On the repeated `layOut` timed by `q2_bench.d`, it runs **`rebases=0, lensResolved=14, invalidations=0`**! Every `(layout)` number in `NOTES.md:159-172` under-reports Q2's real layout cost.
  - **Other benchmark flaws:**
    - **Shaping cache sweep (`q2_report.d:19-26, 85-109, 121-128`, `probe.20`):** `cards24` repeats only 6 strings (`i % 6`) and `cards12` repeats only 3 (`i % 3`), AND auto-fit column jumps recycle the same card widths repeatedly. On 36 _unique_ `Basis.surface` fluid texts (`step(2)`, 320→1240 px, `probe.20`), unquantised `1/64 px` drops to **42.9% hit rate (20.56 misses/frame, 18,936 entries)** vs `¼ px` **96.3% (1.33 misses/frame, 1,224 entries)** — showing `q2_report.d` understated unquantised miss rate by 5× and cache growth by 3.7× (and `ShapeCache` never evicts, leaking unboundedly).
    - **Biased A vs B diagram benchmark (`q9_bench.d:124-133`):** `A` paints 400 edges in 1 `EdgePainter` node (403 nodes), while `B` builds 400 separate `ui.custom` nodes (802 nodes), exaggerating B's cost by 2×.
    - **1000-lengths microbenchmark (`q2_bench.d:135-158`):** measures `fluid.resolve64` in isolation, ignoring the 112 B `LenRec` allocation, `fnv(text)` per GUI text, `provisional` propagation disabling close-time fit, and `ICache` overhead — the actual sources of the **+8% to +33% tax** on non-Q2 pages (`NOTES.md:226-238`).
- **Suggested fix:** In `layoutOnly` benchmarks, reset `basisW = -1`, `pub = none`, `pubs.clear()`, `pubArena.clear()` before `layOut`; use unique strings and non-recycling sweeps for shaping cache studies; give `B`'s diagram a single `EdgePainterB`.

### 11. `Sizing.group` on participation has 3 soundness/correctness defects (and costs +33% instructions)

- **Severity:** major
- **Area:** Participation / `Sizing.group` (`ui-q9-grid/src/uicore.d:1567-1584, 1651-1667, 1979-1980`)
- **Status:** confirmed (running `probe.13`, `probe.24`)
- **Evidence:**
  1. **Poisoned stale cache in containers (`probe.13a`):** Putting a `container: true, sizeScope: true` form inside _any_ custom layout without `rawKids = true` (e.g. `AutoScroll`) causes `fillChildren` (`uicore.d:1980`) to call `heightFor(container, 0)` → `rebase(container, 0)` → `groupWidth` caches width at `w=0` (`14px` → **`56px`**). When `arrange` later rebases to `1280` (`28px` → needs `112px`), `rebase` never clears `groupVals`, leaving every label truncated to **56px** (half its needed width)!
  2. **Hidden branches pollute visible size groups (`probe.13b`):** `join()` records `PartRec` at build time before `arrange` hides inactive branches. In `ChooseByWidth(40)` at `w=30`, a hidden `"VERY LONG HIDDEN LABEL"` widens the visible `"Hi"` label from 2 to **22**.
  3. **Single `NodeRec.host` clobbered (`uicore.d:1575, 1581`, `probe.24`):** A subgrid box with `w: Sizing.group(1)` writes `r.host = grid` then immediately overwrites `r.host = openScope()`, silently detaching it from its Grid host (`published == []`).
  4. **Performance:** Moving `Sizing.group` to participation increased `11 form-3x10` instructions from `95.7k` to `127k` (**+33%**, `NOTES.md:236`) and `groupWidth` is $O(\text{groups} \times \text{participants})$.
- **Suggested fix:** Clear affected `groupVals` on `rebase`; skip hidden nodes (or defer group sizing until visibility is known); support multiple host links or separate `sizeScope` from `custom.host`; pre-bucket `parts` per `(host, key)` instead of scanning `parts[]`.

### 12. Option A's container-query pattern (`ChooseByWidth`) breaks identity, loses state, and strands focus on hidden nodes

- **Severity:** major
- **Area:** UI-Q9 Option A / `AUT18`, `AUT20`, `AUT31` (`ui-q9-grid/src/q9_a.d:237-273`, `uicore.d:2425, 2858`)
- **Status:** confirmed (running `probe.21.q9.chooseByWidthBreaksIdentityAndFocus`)
- **Evidence:**
  - `ChooseByWidth` builds the wide subtree in child slot 0 and the compact subtree in child slot 1, so every control inside has **two different positional identities** (`AUT18`).
  - Crossing `fullAt` hides slot 0 without clearing or transferring `ElementStore.focused` (or caret, scroll offset, open state).
  - **Repro (`probe.21`):** Focus `"Save"` in wide branch (`id=4605345793cfbb17`), narrow from 50 to 30: `store.get(wideId).focused` stays **`true`** while `wideId` disappears from `focusOrder`, and the visible compact `"Save"` (`id=55d7bc2ea212165`) has **`focused == false`**.
  - Same issue affects any focused button hidden by `OverflowRow` or scrolled out by `VirtualRows`, AND building every branch doesn't scale ($2^k$ dead subtrees for nested queries).
- **Suggested fix:** Define a host focus-reconciliation rule whenever the focused identity is hidden/unmounted (move focus to nearest visible ancestor or sibling, e.g. `"»"` button in `OverflowRow`), and for container queries prefer CSS-style layout/property switching on the _same_ children (single identity, e.g. `Grid` / `Lay` direction switch) rather than duplicating subtrees.

### 13. Boundary & integer-overflow defects: `VirtualRows` thumb snaps to 0 at 95%, `AutoScroll` thumb overflows & can divide by zero, `ubyte` padding wraps

- **Severity:** major
- **Area:** boundary cases & integer overflow (`ui-q9-grid/src/q9_a.d`, `fluid.d`, `uicore.d`)
- **Status:** confirmed (`probe.16a–e`, `probe.25`) + plausible div-by-zero from reading `q9_a.d:299`
- **Evidence:**
  1. **32-bit overflow in `VirtualRows` (`q9_a.d:411-412`, `ui-q9-geometry/src/q9_a.d:398`, `probe.16e`):** `pos * inner.h / total` overflows 32-bit `int` on a 100k-row GUI list (`24px`/row, `inner.h = 1000`): at row 95,000, `pos * inner.h = 2.28 × 10^9 > int.max`, wrapping negative and clamping **`thumb.y = 0`** (top of scrollbar at 95%!). Same `inner.h * inner.h` overflow risk in `AutoScroll` (`q9_a.d:299`).
  2. **`AutoScroll` thumb overflow & divide-by-zero (`q9_a.d:287-300`, `probe.16d`):** With `Aspect(1, 2)` in `5×9`, `h0=10 > 9` enables bar, `cw=4 → ch=8`, `9*9/8 = 10 > 9` (thumb overflows container!). At `w=1, h=1`, `h0=2 > 1 → cw=0 → ch=0` → **`inner.h * inner.h / ch` divides by zero (SIGFPE)**. Also `uicore.d:1463, 2128` treats `w <= 0` as `cpl = int.max` (1 line), breaking 1-cell terminals.
  3. **Silent `ubyte`/`ushort` wrapping in `applyLens` & `insetOf` (`uicore.d:439, 1388-1392`, `grid.d:1359, 1479`, `probe.16a–b`):** `padX: Len.px(260)` wraps to **`4`**; `padX: Len.px(-4)` wraps to **`252`**; `gapL: Len.px(-1)` wraps to **`65535`**.
  4. **`fluid.d` boundary bugs (`fluid.d:66-73, 108-112`, `probe.16c`):** `Len.fluid(24, 16, ...)` (`min > max`) interpolates downward to `20` instead of CSS `clamp` (`min` wins = `24`); `fromW == toW` returns `min64` even for `w > toW`; `step(-3)` or `step(6)` crashes with `RangeError` in `Theme.token`; `(max64 - min64)` and `(w - fromW)` subtract in 32-bit `int` before casting to `long`.
  5. **Deleted anchor in `VirtualRows` causes permanent $O(N)$ scan (`q9_a.d:331-347, 401`, `probe.25`):** Deleting the anchored row makes `findKey` scan all 100,000 rows, return `hint`, and since `a == ai && off == anchorOff`, `arrange` never commits the new row's key — scanning all 100,000 rows on **every subsequent frame forever**. Also `selected == 0` can never be revealed (`q9_a.d:428`), and `cap = surfaceH / minRowH + 1` overscans by **10×–270×** when a small virtual list sits inside a 1080p/4K GUI surface.
- **Suggested fix:** Use `long` in thumb arithmetic and clamp `thumb.h` to `[1, inner.h]` with `ch = max(1, ch)`; widen `Pad`/`gap` to `short`/`int` and clamp fluid lengths to `>= 0`; clamp `step` indices and widen subtractions to `long`; always commit `anchorKey` when `ctx.keyOf(a) != p.anchorKey`; bound virtual-list build window using viewport hints or container height constraints rather than `surfaceH / 1`.

### 14. `AnimStore` bugs: dangling `string` slice in `@trusted` `paintGhosts`, unbounded memory leaks, resize snaps, ghosts paint above modal overlays, and hit-test contradicts animation research

- **Severity:** major
- **Area:** animation / memory safety / `AUT7`, `AUT24`, `AUT44` (`ui-q9-grid/src/uicore.d:746-884, 2644-2650`)
- **Status:** confirmed (`probe.18.q9.animStoreResizeAndOverlayOrder`) + reading (`uicore.d:783, 820, 876`)
- **Evidence:**
  1. **Unsound `@trusted` cast (`uicore.d:876`):** `op.lit = cast(string) ghostText[...]` casts mutable `RawBuffer!char` storage to `immutable` `string`; reallocating or clearing `ghostText` leaves dangling pointers in any retained `DrawList`.
  2. **Unbounded leaks (`uicore.d:783-788, 819-822`, violates `AUT24`):** `ghosts`/`ghostOps`/`ghostText` only clear when `liveGhosts(now) == 0`; overlapping exits (one every < 200 ms) leak forever. `entries` is never pruned and scanned linearly ($O(\text{lifetime keys} \times \text{active keys})$).
  3. **Paint order & clipping (`uicore.d:2646-2649`, `probe.18`):** `paintGhosts` runs _after_ `overlayQueue`, so fading list items paint **on top of modal dialogs and menus** (`ghost op[3]` > `MODAL op[1]`) and escape their scroll viewport's clip!
  4. **FLIP ignores resize (`uicore.d:833-844`, `probe.18`):** `painted` shifts only `(dx, dy)`, never interpolating `(w, h)` (`w` snaps immediately to `30` at halfway instead of `20`).
  5. **Spec/research contradiction (`q9_tests.d:805` vs `ui-animation/comparison.md:204-207`):** Q9 prototype asserts hit targets use the _new target rect_, while the animation research explicitly concludes `AUT7` requires hit-testing the _presented_ rect.
- **Suggested fix:** Compact expired ghosts individually and prune unmounted `entries` via a hash map; copy ghost text into the frame's `TextStore` (or `DrawList` arena) rather than aliasing `ghostText`; emit ghosts in their parent's clip/layer band before overlays; resolve whether hit-testing tracks target or presented rect in `AUT7`.

### 15. No fragments / multi-sibling returns force `StickyColumn` and `subgridForm` to scramble Tab focus and accessibility reading order

- **Severity:** major
- **Area:** UI-Q7 ergonomics / accessibility (`AUT29`, `AUT31`, `q9_a.d:520-523`, `q2_pages.d:153-156`)
- **Status:** confirmed (running `probe.23.accessibility.stickyAndSubgridFormOrderScrambled`)
- **Evidence:**
  - Because a component returns a single `Node`, `stickySections` emits all `N` section headers in run 0 and all `N` bodies in run 1 (`q9_a.d:520-523`), and `subgridForm` emits all labels in run 1 and all values in run 2 (`q2_pages.d:153-156`, relying on `Flow.rowDense`).
  - **Repro (`probe.23`):** Tree order, `ui.semantics`, and `ui.focusOrder` (`AUT31`) visit **all headings/labels before any body/input** (`["First", "Second", "v1", ...]`). Screen readers announce all form labels disconnected from their inputs, and keyboard Tab order jumps across the entire form.
- **Suggested fix:** Add a zero-node fragment/splice primitive (e.g. `ui.fragment(children: ...)` that evaluates children directly into the parent's `pending` run under the fragment's positional slot, like `mapKeyed` already does!). That eliminates the two-run hack for both `subgridForm` and `StickyColumn`.

### 16. Negative `Child.z` is invisible (never painted) yet still captures pointer hits

- **Severity:** minor
- **Area:** core paint/hit parity (`ui-q9-grid/src/uicore.d:2696-2704, 2745-2756`, `ui-q9-geometry/src/uicore.d:1772-1826`)
- **Status:** confirmed (running `probe.17.q9.negativeZHitNotPainted`)
- **Evidence:** `paintNode` only paints `zOrder == 0` and `zOrder > 0`, dropping `zOrder < 0` (`Child.z` is `short`). `hitFrom` tests `zOrder != 0`, so negative `zOrder` captures hits while emitting 0 draw ops (`probe.17`). Also distinct positive values (`z = 1` vs `z = 2`) are not ordered relative to each other.
- **Suggested fix:** Make `Child.z` unsigned (`ubyte`) or support a real `z < 0` paint pass, and sort/bucket if more than 2 z-levels are allowed.

### 17. `ShowIfTruncated` leaves an empty `0×0` overlay open in `overlayQueue` when NOT truncated, violating `AUT47` & wasting `AUT48`'s 16-overlay budget

- **Severity:** minor
- **Area:** overlays / `AUT47`, `AUT48` (`ui-q9-grid/src/q9_a.d:155-188`)
- **Status:** confirmed (running `probe.22.q9.showIfTruncatedWastesOverlaySlot`)
- **Evidence:** When hovering a non-truncated `truncLabel`, `ShowIfTruncated.arrange` hides `kids[0]`, leaving the overlay container itself `hidden == false, placed == true, rect == (0,1,0,0)` in `overlayQueue`. Similarly, `OverflowToolbar` widening hides `"»"` without clearing `s.open`, so the menu spontaneously re-opens on a later narrow.
- **Suggested fix:** Allow an overlay's layout (or `placeOverlay`) to mark the overlay itself hidden/dismissed when its measured size is `0×0` or its anchor's condition fails, and add a commit hook to clear transient `open` state when an anchor hides.

### 18. Spec defects & contradictions across `authoring.md`, `layout.md`, and prototypes

- **Severity:** major (aggregate)
- **Area:** specification (`docs/specs/ui/authoring.md`, `layout.md`)
- **Status:** confirmed by reading
- **Evidence:**
  1. **`AUT19` (duplicate-key detection) is unimplemented and unbenchmarked (`authoring.md:228-232, 544`, `uicore.d:2538-2552`):** `nodeById` silently returns the first duplicate. Detecting duplicates per frame requires hashing every node or every keyed row — the exact per-element hash-map cost `ui-authoring/index.md:302-303` cited to beat Clay by 2×!
  2. **`AUT25` & `AUT48` violated everywhere:** `maxDepth=64` (`uicore.d:1818`), `measureScratch=48` (`uicore.d:1990`), `scratch=1024 B` (`uicore.d:1250` — overflows at ~100 formatted numbers!), `ScratchStack.chunk=1 MiB` (`uicore.d:1102`), `TimelineLayout.maxLanes=64` (`layouts.d:196`), `CalendarLayout.maxColumns=32` (`layouts.d:298`) all crash via `assert`, and `overlayQueue` has no 16-overlay cap.
  3. **`AUT40` / `LAY3` vs Q2's "one unit = pixel or cell" breaks widget constants:** `q9_a.d:298` (`AutoScroll` bar width `1`), `q9_a.d:627` (`Split` handle `1`), `widgets_common.d:55` (`button` `Pad.xy(1, 0)`), `q9_a.d:132` (`OverflowRow(gap: 1)`) render as **1-pixel** scrollbars, splitters, padding, and gaps on GUI (`q2_tests.d:612` literally tests 1-pixel button padding on a 1280px GUI!). Unifying pixels and cells into one integer engine without migrating every widget constant to `Len`/theme tokens breaks GUI ergonomics across the board.
  4. **`AUT39` ("painter must emit only draw commands within `r`")** is unenforced (no clip push around `Kind.custom` in `uicore.d:2674-2678`) and violated by `CalendarGrid` (`layouts.d:321`, draws on `r.x + r.w`) and `EdgePainter` (`q9_a.d:540`).
  5. **`AUT29`** is unfalsifiable for arbitrary composites ("same semantics tree as a core kind with the same meaning would"). **`AUT17`** references "release build" checks, contradicting `AGENTS.md` (which ships `checked` with live asserts, never `release`). **`AUT10`** ("must name that parameter `children`") is violated by `shell` (`q2_pages.d:65`) and `splitter` (`q9_a.d:637`), which name it `panes`.
  6. **Brittle ID arithmetic in Option A (`q9_a.d:184, 538-539`):** `NOTES.md:195-198` rejects Option B for `Ui.childId(...)` arithmetic breaking on structural edits, yet Option A's `ShowIfTruncated` (`Ui.childId(id, 0)`) and `EdgePainter` (`Ui.childIdKeyed(p.board, 1, hashOf(e.from))`) use the exact same fragile positional ID arithmetic.
  7. **`AUT50` (custom compiler fork):** Every consumer is blocked on stock DMD/LDC (`dlang/dmd#22885`), DMD does not inline lazy delegates (2–3× slower), and DMD `-inline` has a known use-after-destroy miscompilation on delegate literals (`ui-authoring/index.md:649`).
  8. **Unchecked `pureMalloc` / memory leaks (`uicore.d:1104, 1110, 2577`):** `ScratchStack` does not check `pureMalloc` for null; `Ui` has no destructor freeing `HeightIndex*` entries allocated in `indexFor`.
- **Suggested fix:** Benchmark and implement `AUT19` before locking build-cost claims; enforce `AUT25` capacities with non-crashing overflow flags; clip `Kind.custom` painters to `r`; define a theme-scaled `unit`/`px`/`cell` convention for widget chrome; add explicit named-element handles (or `id:` attribute) instead of positional `childId` arithmetic.

---

## Real-App Design Gaps (beyond the 14 Q9 cases)

- **Cross-container drag-and-drop (Kanban boards, docking, tree→pane drag):** `ReorderColumn` works only inside one box. Under strict Option A, highlighting a target container or opening a drop gap in _another_ column while dragging requires either making every potential drop zone a custom layout reading global pointer coordinates, or host-side hit-testing against last frame's rects (which re-introduces lagged geometry for build decisions).
- **2D virtualized data grids (100k rows × 500 cols) and virtualized sticky headers / masonry:** `surfaceH / minRowH` explodes in 2D (`(surfaceH / minRowH) × (surfaceW / minColW)`), and `StickyColumn` cannot compose with `VirtualRows` because it builds all sections eagerly.
- **Chat / bottom-anchored streaming lists:** `VirtualRows` is top-anchored only; streaming tokens growing the bottom message cannot stay pinned to the bottom without bottom-anchor mode.
- **Rich multi-element text selection & IME:** Selecting across multiple text nodes requires mapping pointer coordinates to character indices across laid-out runs; IME candidate windows require reporting the laid-out caret rect back to `wsi` post-layout (viable host-side, but completely unspecified).
- **Widget `intrinsic` boilerplate (`q9_a.d:43-52`):** Any custom layout placed inside a `Grid` (`ClampLines`, `ChooseByWidth`, `Aspect`) blows out `1fr` columns unless it also implements `intrinsic` — and even `OverflowRow.intrinsic` returns `minContent (3) > maxContent (0)` when empty!

---

## Probes & Tests Added

All 25 probes are in `ui-q9-grid/src/adversarial_probes.d` (run via `cd ui-q9-grid && ./run.sh 'dub test --compiler=ldc2 --skip-registry=all -- -i probe.'`):

1. `probe.1.safeUseAfterReturn.layoutParams` — `@safe` DIP1000 stack-slice escape & corruption via `ui.layout`/`ui.keep`
2. `probe.2.grid.span1PlusSpan2Flex` — CSS Grid §11.5 span-1 + span-2 flex over-allocation (`[20,12]` vs `[22,2]`)
3. `probe.3.grid.nonAffectedSwallowsSpace` — CSS Grid §11.5.1 non-affected track absorbs space (`minContent=30` vs `50`)
4. `probe.4.grid.autoMinUnderMaxContent` — CSS Grid §11.5.2 `minmax(auto, min-content)` gives `5` vs `11`
5. `probe.5.grid.placementStep1Step2Overlap` — CSS Grid §8.5 Step 1/2 merge causes item overlap at `(0,0)`
6. `probe.6.grid.negativeLineBecomesAuto` — `col: -5` in 3-col grid collides with `-1` auto sentinel
7. `probe.7.grid.autoRepeatWithIntrinsicSibling` — `auto + repeat(auto-fill, 10px)` collapses to 1 repeat
8. `probe.8.grid.frDriftTotalNotContainer` — `199 × 1fr` in `1000` sums to `998`
9. `probe.9.subgrid.autoFitNotCollapsedInRowMeasure` — `subRows` skips `auto-fit` collapse (`h=3` vs `1`)
10. `probe.10.subgrid.containerFluidColGapWrongBasis` — `subRows` resolves fluid `colGap` against host (`h=3` vs `1`)
11. `probe.11.cache.baselineDivergesCacheOnVsOff` — baseline cache ON (`y=27`) vs OFF (`y=0`) divergence
12. `probe.12.cache.thrashAndContainerExponential` — 3-width cubic $O(d^3)$ (`25→561`) & container 2-width exponential $O(2^d)$ (`14→1760`) with cache ON
13. `probe.13.sizeGroup.staleInContainerAndHiddenPollutes` — `fillChildren` poisons `groupVals` to `56px` (needs `112px`), hidden branch widens visible label `2→22`
14. `probe.14.memoAndMapMsgBreakGridAndSubgrid` — `ui.memo` breaks subgrid, `ui.mapMsg` hides `cell(col:2, row:2)`
15. `probe.15.layout.computeHeightDisagreesWithArrange` — `text(w:grow/percent)` never wraps (`h=1`), `percent` box in column measures at `w=0`, non-provisional `stack` ignores wrap, Grid ignores `percent`
16. `probe.16.boundaries.overflows` — `ubyte` pad wrap (`260→4`, `-4→252`), `min>max` fluid, `AutoScroll` thumb overflow (`10>9`), `VirtualRows` 32-bit thumb overflow (`y=0` at 95%)
17. `probe.17.q9.negativeZHitNotPainted` — `Child.z = -1` emits 0 draw ops yet captures hits
18. `probe.18.q9.animStoreResizeAndOverlayOrder` — FLIP snaps width on resize; ghosts paint above modal overlays
19. `probe.19.bench.layoutOnlySkipsRebaseAndPublish` — `q2_bench` `(layout)` runs `0` rebases vs `24` in real frames
20. `probe.20.bench.shapingCacheSurfaceFluid` — 36 unique surface-fluid texts: `42.9%` hit rate (`18,936` entries) unquantised vs `96.3%` (`1,224`) at `¼ px`
21. `probe.21.q9.chooseByWidthBreaksIdentityAndFocus` — `ChooseByWidth` strands `focused=true` on hidden wide node
22. `probe.22.q9.showIfTruncatedWastesOverlaySlot` — non-truncated hovered label leaves open `0×0` overlay
23. `probe.23.accessibility.stickyAndSubgridFormOrderScrambled` — `StickyColumn` and `subgridForm` scramble semantics/Tab order
24. `probe.24.participation.singleHostClobbered` — subgrid with `Sizing.group` overwrites `NodeRec.host`
25. `probe.25.q9.virtualRowsDeletedAnchorNeverRecommits` — deleted anchor key never re-commits, forcing $O(N)$ scan forever

---

## Decisions I Would Reverse or Reopen

1. **Reverse "Grid as a library custom layout via public participation" (UI-Q9 Q2).** Keeping `Grid` "outside the core kinds" cost **815 lines of leaky, untyped core protocol** (`Elem` grandchild handles, `paramsOf!P`, untyped `int[]` `publish`/`fromHost`, manual `enter`/`rebase`, `rawKids`, non-`scope` `@trusted` `ScratchStack`), slowed non-Q2 pages by **8–33%**, broke `Sizing.group` (+33% slower + stale cache + `r.host` clobber), and STILL only has one real customer (`Grid`). Either make Grid (or a 2D track sizer + subgrid) a core layout engine with internal access and **drop the public participation/grandchild/publish protocol**, or keep `LAY9` 1D tracks in core and drop subgrid until there is a clean, typed, layout-memo-compatible design.
2. **Reopen `Sizing.group` on participation.** Keep Q9's lightweight scoped group table (extended to track scopes and skip hidden nodes) rather than replacing it with `PartRec` + `groupVals` (+33% overhead, broken under `rebase` and `subgrid`).
3. **Reopen strict Option A for container queries and virtual list sizing (UI-Q9 Q1).** Option A is right for animation, scrollbars, toolbars, tooltips, and anchoring, **but** duplicating subtrees in `ChooseByWidth` destroys identity/focus/state and scales exponentially, and `surfaceH / minRowH` fails for small panes on 4K displays and 2D grids. Allow _either_ a single-identity responsive layout switch (same children, different layout config by width) _or_ a bounded, explicit, non-oscillating viewport-size hint (e.g. clamped monotonic/debounced viewport for virtualization only).
4. **Reopen `AUT3` (`memo`) and `AUT6` (`mapMsg`) representation (UI-Q1/Q4/Q7).** Neither `memo` nor `mapMsg` may emit layout-participating `NodeRec` wrappers, and `AUT3` cannot be sound while `memo`'s key ignores `ElementStore`, `surface`, and `theme`. Add a zero-node `fragment` primitive so components can return multiple siblings without scrambling Tab and screen-reader order.
5. **Reopen `AUT50` (forked compiler dependency) and `LAY3`/`AUT40` unit unification.** Shipping `sparkles:ui` blocked on an unmerged DMD/LDC fork with a live DMD `-inline` miscompilation is high risk; revisit whether scoped `with` or a small proc/mixin helper is worth keeping as a fallback until `dlang/dmd#22885` actually merges. And explicitly specify physical/logical pixel vs cell units in the theme rather than pretending `1` means both `1 cell` and `1 px`.
