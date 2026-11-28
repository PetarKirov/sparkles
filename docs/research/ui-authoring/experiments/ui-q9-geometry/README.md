# UI-Q9: what may a component read from the previous frame while it builds?

Throwaway prototype over the [`ui-primitives`](../ui-primitives/README.md) builder (copied; the original is
untouched, and its notes are its [README](../ui-primitives/README.md)). It
implements all 14 use cases twice — under **A** (build reads interaction
state only; geometry is resolved after layout in the same frame) and under
**B** (Clay-style `ui.last(id)` lagged geometry, with an optional "settle"
re-run) — and uses tests as the oracle for frame-correctness.

## The answer in brief

- **A is sufficient for all 14 cases.** Every A test is correct on frame one
  and in the resize frame, with no re-run. B is wrong on its first frame in
  every case that depends on geometry (1–6, 9–12), one frame late after every
  change, needs 2–4
  passes to settle, never settles in one (a 16:9 scroll area), and cannot
  correct one at all (rows inserted above a pixel scroll offset). It cannot
  express FLIP or exit animation from a component.
- **A needs eight small core mechanisms** (≈ 250 code lines) plus two
  retained structures the core owns (the UI-Q3 height index, ≈ 80 lines,
  and an animation store, ≈ 135 lines). None breaks a decided invariant,
  the single top-down build included, but four spec clauses need wording
  changes (`AUT8`, `AUT35`/`AUT38`, `AUT36`, `AUT37`, below).
- **Lagged geometry is genuinely needed in two places, and both stay inside
  the core:** FLIP/exit animation (the core keeps last frame's painted
  rectangles and draw commands, keyed by an `animKey`, and applies them at
  paint), and pixel input on a variable-height list (wheel delta → scroll
  anchor, resolved by the host against the last painted frame's measured
  heights, which `AUT7` already sanctions). No component reads either.
- **A's price is building every candidate and letting layout choose**:
  2× nodes on an overflow toolbar, 1.6× on show-more and on a container
  query, 1.6× rows of overscan on the virtual list. At realistic sizes that
  is +1 to +12 µs per frame (LDC, `-b bench`); A is _cheaper_ where B builds
  what A paints (diagram edges: 26 vs 54 µs) and equal elsewhere.
- **Recommendation: adopt A; remove "last frame's measured size" from what
  `AUT8` lets a component read; reject C.** C's "cosmetic" lagged read has no
  customer here: the only cosmetic-and-lagged cases (13, 14) want the _core_
  to hold the old geometry, not a component.

Everything is `@safe pure nothrow @nogc` and runs on the patched toolchain
(built first on `sparkles-lazy-variadic-toolchain` at `a42bf923`, now the repository's own dev shell). 43 tests pass on LDC and
on DMD (`out/test-ldc.txt`, `out/test-dmd.txt`: the 14 inherited ones and 29
UI-Q9 ones).

## What was built

| file                              | what                                                                                                                                                                                                                                                         |
| --------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `src/uicore.d`                    | The builder core, extended. Every addition is tagged `Q9:<mechanism>` (104 tagged lines, 724 lines added in all including docs).                                                                                                                             |
| `src/q9_a.d`                      | Option A: the library layouts (`OverflowRow`, `OverflowMenu`, `ShowIfTruncated`, `ClampLines`, `ChooseByWidth`, `AutoScroll`, `Aspect`, `VirtualRows`, `StickyColumn`, `ReorderColumn`, `Split`), the `EdgePainter`, the components, and the host's `wheel`. |
| `src/q9_b.d`                      | Option B: the same use cases written the way `ui.last` invites.                                                                                                                                                                                              |
| `src/q9_model.d`                  | Shared model and the `Q9Msg` sum type.                                                                                                                                                                                                                       |
| `src/q9_tests.d`                  | 29 tests: per case an `A` test (frame one, resize, the interaction) and a `B` test (what lags, frames to settle).                                                                                                                                            |
| `src/q9_bench.d`                  | One host frame (reset, build, layout, paint, commit) per case and option, in steady state.                                                                                                                                                                   |
| `results/q9-ldc-{1,2}.{txt,json}` | Two bench runs. `results/primitives-after-q9.txt`: the inherited benches on the extended core.                                                                                                                                                               |

Commands, from this directory (`run.sh` enters the repository's own dev shell,
whose compilers carry the lazy-variadic `scope` fix since PR #773):

```bash
./run.sh 'dub test --compiler=ldc2 --skip-registry=all'   # 43 passed (out/test-ldc.txt)
./run.sh 'dub test --compiler=dmd  --skip-registry=all'   # 43 passed (out/test-dmd.txt)
./run.sh 'dub run -c demo --compiler=ldc2 --skip-registry=all'   # = ../ui-primitives/out/demo-ldc.txt
./run.sh 'dub test -b bench --compiler=ldc2 --skip-registry=all && ./build/ui-q9-geometry-test-unittest --bench -i ui.q9 --perf --group-by=case'
```

Re-run in the repository on 2026-11-28 (`origin/main` at `013c2fa51`): 43
passed on LDC and on DMD, the demo's output is byte-identical to
`../ui-primitives/out/demo-ldc.txt`, and the `-b bench` build passes its tests.
The bench tables in `results/` were not re-measured.

## The cases at a glance

"A frame 1 / resize" is what the A test asserts; "B" is what the B test
asserts (frames counted as host passes until the asserted state holds).
Cost is one steady-state host frame, LDC `-b bench`, median of two runs
(identical within 1 µs); nodes in brackets.

| #   | case                            | A mechanism (core)                                                                                                                                                                   | A frame 1 / resize                                                            | B frame 1 · resize · passes to settle                                                | cost A vs B                                   | invariant                                           |
| --- | ------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------- | ------------------------------------------------------------------------------------ | --------------------------------------------- | --------------------------------------------------- |
| 1   | overflow toolbar + "»" menu     | choose-by-fit layout hides children (**hide**), publishes the count (**result**); the menu is an overlay solved after the flow (**overlay**) reading it (**laidOut**)                | ✓ / ✓ (menu lists exactly the hidden items; rows keep identity)               | ✗ all built · 1 late · 2                                                             | 3 vs 2 µs, 30 tools (64 vs 32)                | — (hide: `AUT35`/`AUT38` wording)                   |
| 2   | tooltip only when truncated     | text records `truncated` at layout (**trunc**); tooltip overlay's layout shows its child only if its anchor was cut                                                                  | ✓ / ✓                                                                         | ✗ · stale tooltip 1 frame · 2                                                        | 26 vs 30 µs, 200 labels (401 / 401)           | —                                                   |
| 3   | "Show more" past N lines        | `ClampLines` layout: `heightFor` at the given width, clamp, hide the button                                                                                                          | ✓ / ✓                                                                         | ✗ (unclamped) · stale · 2                                                            | 26 vs 18 µs, 100 paras (401 vs 249)           | —                                                   |
| 4   | container query (parent width)  | `ChooseByWidth` layout builds both structures, shows one; `measure` with a context (**mctx**) agrees                                                                                 | ✓ / ✓ (sidebar change, window unchanged)                                      | ✗ compact · 1 late · 2                                                               | 44 vs 33 µs, 100 panels (801 vs 501)          | —                                                   |
| 5   | scrollbar only on overflow      | `AutoScroll` layout: decide the bar at full width, measure at most twice; clamp and commit the offset (**commit**)                                                                   | ✓ / ✓; 16:9 content stays stable                                              | ✗ no bar · 2 for text; **16:9 oscillates forever** (bar on/off), settle hits the cap | 6 vs 6 µs, 100 paras                          | —                                                   |
| 6   | virtual list, 10⁵ variable rows | scroll state is (anchor key, offset) — interaction state; build bound from the surface height; `VirtualRows` measures, places from the anchor, writes the retained index (**index**) | ✓ / ✓ (viewport tiled, no gap)                                                | ✗ · gap at bottom · 3 cold, 4 after resize                                           | 6 vs 4 µs (105 vs 66: overscan)               | —                                                   |
| 7   | reveal selection past viewport  | build adds the selected row to the window; arrange moves the anchor so it is wholly in view, commits anchor + "revealed"                                                             | ✓ (bottom-aligned in the selection's frame; End jump too)                     | change frame cut by the estimate error · 2                                           | (in 6)                                        | —                                                   |
| 8   | anchoring on insert above       | free: the anchor is a key                                                                                                                                                            | ✓ (row stays at −1)                                                           | **content jumps; nothing re-reads to correct it**                                    | (in 6)                                        | —                                                   |
| 9   | sticky section headers          | `StickyColumn` layout pins and pushes the header, raises it (**z**)                                                                                                                  | ✓ (in the scroll's own frame)                                                 | ✗ · previous section's header · 2                                                    | 47 vs 52 µs, 20×50 (1062 / 1082)              | —                                                   |
| 10a | diagram edges                   | painter reads both endpoints' final rects (**paintctx**)                                                                                                                             | ✓ (label widening and drag, same frame)                                       | ✗ · edge trails drag · 2                                                             | 26 vs 54 µs, 200 nodes 400 edges (403 vs 802) | —                                                   |
| 10b | drag-reorder drop index         | `ReorderColumn` computes the drop gap from the pointer (store) against this frame's rects, publishes it; the drop handler reads the painted frame's value                            | ✓ (follows the list moving under a still pointer)                             | ✓ while static · stale when the list moves · 2                                       | —                                             | —                                                   |
| 11  | label column across groups      | `Sizing.group(g)`: widest fit width of the group, known at build end (**group**)                                                                                                     | ✓                                                                             | ✗ ragged · — · 2                                                                     | 5 vs 5 µs, 3×10                               | —                                                   |
| 12  | splitter drag                   | the handler maps the pointer against the container the user saw (**pointer**); `Split` layout turns the fraction into cells                                                          | ✓ / ✓                                                                         | ✗ left = 0 · old width 1 frame · 2                                                   | —                                             | —                                                   |
| 13  | FLIP between parents            | core paint translates the subtree from the retained rect, keyed by `animKey` (**anim**)                                                                                              | ✓ (move frame paints the old rect; halfway at 100 ms; hit target already new) | not expressible from a component (old rect overwritten, new one unknown at build)    | 16 vs 11 µs per 100 animated cards            | `animKey` is a second key that survives reparenting |
| 14  | exit fade at last rect          | core snapshots exit-animated subtrees' draw commands, turns unmounted ones into ghosts (no hit, no semantics)                                                                        | ✓ (removal frame paints it at α 255, 128 at 100 ms, gone at 200)              | needs the app to keep removed items                                                  | (in 13)                                       | `AUT4`/`AUT45` respected                            |

## The core mechanisms A needs

Code lines exclude comments and blank lines. "Used by" is which cases
cannot be written without it.

| mechanism                | what the core does                                                                                                                                                                                                                                                                           | used by               | core lines                            |
| ------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------- | ------------------------------------- |
| **hide**                 | `arrange` may set `Child.hidden`: the child keeps its identity and store entry, but is not laid out, painted, hit, focused, found or in semantics this frame                                                                                                                                 | 1, 2, 3, 4, 5, 6, 10b | ≈ 25                                  |
| **result** + **laidOut** | `ctx.setResult(int)` publishes one value per layout; `ctx.laidOut(id)` returns rect, hidden, truncated, result of an element _already placed this frame_ (ancestors, earlier siblings, the whole flow during the overlay phase), via a lazily built id → node map; `selfId`, `idOf`, `keyOf` | 1, 2, 10b, 6          | ≈ 50                                  |
| **overlay**              | floating `overlay: true` children are queued and solved after the flow (below the anchor, flip above, shift inside the surface), then laid out; emitted and hit above the flow                                                                                                               | 1, 2                  | ≈ 45 (owed to `AUT43`/`AUT44` anyway) |
| **mctx**                 | `measure` may take the `LayoutCtx` (introspected arity) to ask `heightFor` or `laidOut`; one scratch per nesting depth                                                                                                                                                                       | 1, 3, 4               | ≈ 20                                  |
| **commit**               | `ctx.commitScroll/commitAnchor/commitRevealed` queue corrections to the element's _own_ scroll state, which `commitStore` applies; `Scroll.layoutOffset` hands the offset to the layout                                                                                                      | 5, 6, 7, 9            | ≈ 35                                  |
| **index**                | the retained per-list height index (Fenwick tree; UI-Q3), keyed by the list's identity, written and read only by that list's `arrange` (and the host's wheel)                                                                                                                                | 6, 7                  | ≈ 80                                  |
| **z**                    | `Child.z > 0` paints and hits above its siblings                                                                                                                                                                                                                                             | 9, 10b                | ≈ 6                                   |
| **paintctx**             | a painter may read any element's final rect (`ctx.rectOf(id)`): paint runs after all layout                                                                                                                                                                                                  | 10a                   | ≈ 12                                  |
| **group**                | `Sizing.group(g)`: the widest fit width among the group's members, known when the build ends                                                                                                                                                                                                 | 11                    | ≈ 12                                  |
| **pointer**              | dispatch with a `PointerEvent{x, y, target, parent}` payload from the last painted frame                                                                                                                                                                                                     | 12                    | ≈ 15                                  |
| **trunc**                | a text records `truncated` when placed; paint ends it with "…"                                                                                                                                                                                                                               | 2, 3                  | ≈ 6                                   |
| **anim**                 | the animation store: per `animKey` last painted rect (FLIP, interruptible) and per exit-animated element last frame's draw commands (ghosts)                                                                                                                                                 | 13, 14                | ≈ 135                                 |

Total for A ≈ 440 lines, of which ≈ 215 are the two retained structures;
the eight layout-side mechanisms are ≈ 225. B's own core is ≈ 85 lines
(`track`, `last`, the read log and `readsSettled`, `peekIndex`, `Scroll.setY`,
the B list's index feed). The overlay phase and the height index are owed by
decided requirements (`AUT43`, UI-Q3) whichever option wins.

The `LayoutCtx` A ends up with (verbatim, `src/uicore.d`):

```d
struct LayoutCtx
{
    int heightFor(size_t i, int w);           // as before (LAY4)
    int[] ints(size_t n);                     // as before
    void setResult(int v);                    // Q9:result
    LaidOut laidOut(ulong id);                // Q9:laidout: known only once placed
    ulong idOf(size_t i);  ulong keyOf(size_t i);  ulong selfId();
    void commitScroll(int scrollY);           // Q9:commit: own element only,
    void commitAnchor(ulong key, int index, int offset); //   applied at commitStore
    void commitRevealed(ulong key);
    HeightIndex* heightIndex(int count, int estimate);   // Q9:index
}
struct LaidOut { bool known; Rect rect; bool hidden, truncated; int result; }
```

### Ordering is what makes same-frame reads safe

All A reads are of things already decided _this_ frame, in an order the core
guarantees:

1. **build** (top-down, pre-order; reads arguments, env, interaction state);
2. **fit sizes** at close (and the size-group maxima);
3. **flow layout**, top-down: when a box's `arrange` runs, its own rect,
   its ancestors', its siblings' and every earlier sibling's subtree are
   final (`laidOut` returns `known = false` for anything else);
4. **overlay phase**, in tree order, nested overlays after their parent —
   the whole flow is final, so a menu may read the toolbar's decision and a
   tooltip its anchor's truncation;
5. **paint** — everything is final (`PaintCtx.rectOf`), and the animation
   store applies retained geometry;
6. **commit** — the host writes queued self-corrections and, for B, the
   tracked geometry.

No phase reads a later one, so nothing needs a second frame. The only loop
is inside one `arrange` (the scrollbar's "measure again at the narrower
width"), and it is bounded by construction.

## Where A cannot avoid lagged geometry

| need                                                                 | why it is inherently last-frame                         | where it lives under A                                                                                                                 |
| -------------------------------------------------------------------- | ------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| FLIP: where the element _was_                                        | the previous position exists only in the previous frame | the core's animation store, read at paint; components declare `animKey` only                                                           |
| exit: what the element _looked like_                                 | it is no longer in the tree                             | the same store: last frame's draw commands for exit-animated elements                                                                  |
| wheel / drag in pixels → a logical scroll anchor or a split fraction | the user acted on what was painted                      | input resolution against the last painted frame (`AUT7`), by the host (`wheel`) or a handler's payload (`splitAt`)                     |
| scrollbar thumb of a 10⁵-row list                                    | unmeasured rows are estimated                           | the index, inside the list's `arrange`; this frame's rows are measured before the thumb is computed, so it is an _estimate_, not a lag |

The pattern that confines it: **a layout may queue a correction to its own
element's interaction state** (scroll offset, anchor, revealed key), and
the host commits it after layout. The next build reads interaction state —
an anchor _key_ and an offset into it — never a rectangle, and this frame
already showed the corrected result. That is the "post-layout state write
applied by the same frame's arrange": the arrange both applies and records
the correction, so nothing is ever drawn from the uncorrected value.

What A cannot do at all is _decide how many things to build from
geometry_. It either builds every candidate and hides (1, 3, 4), or builds
against a bound known before layout — the surface height divided by the
minimum row height (6: 51 rows for a 50-row viewport, where B built the 31
it could see). A case that needs "as many as fit" out of an unbounded set
with no minimum size would need a bound from the frame's input; none of the
14 does.

## What B looked like in practice

- **Frame one is always wrong**, and so is the first frame after every
  change, unless the host settles. Settling took 2 passes for most cases,
  3 cold and 4 after a resize for the virtual list (estimates feed the next
  estimate), and **never converged** for the 16:9 scroll area: no bar → 45
  rows tall at 80 wide → bar → 44 rows at 79 → no bar …
  (`q9.B.5.scrollbar.aspect.oscillates` asserts the period-2 cycle and the
  cap). A settle loop therefore needs a cap, and the capped frame is wrong.
- **Settling multiplies the cost of exactly the frames that change** (a
  resize runs build + layout 2–4 times).
- **The view must measure things itself.** The B toolbar cannot ask last
  frame how wide a button it did not build would be, so it re-implements
  text measurement (`cells(label) + 2`). With a real shaper that is not
  available to a pure component.
- **Reads are id arithmetic.** The B form reads every label's last width by
  rebuilding its identity path:
  `Ui.childId(Ui.childIdKeyed(Ui.childIdKeyed(form, 0, g), 1, f), 0)`.
  It breaks silently when the structure changes. Every read target also
  has to opt into `track: true`.
- **Some errors are never corrected.** Inserting rows above a pixel scroll
  offset moves the content, and no `last` read changes in a way that would
  undo it. Anchoring under B needs its own lagged per-row reads.
- **Two B bugs fell out of the lag itself**: a clamp written to the text's
  height made "natural height" read back as the clamp (fixed by committing
  the wrapped height separately), and a "reveal" that over-scrolls on an
  estimate never scrolls back because the row is then "in view".

## Invariants

The single top-down build, positional identity, message handlers, dispatch
against the last painted frame, the four primitives and `@safe pure nothrow
@nogc` components all hold under every A mechanism. No A component runs
during layout and no layout builds. Wording that would change:

- **`AUT8`** lists "last frame's measured size" among the presentation
  state a component may read. That sentence _is_ option B. Under A it
  moves to the core: the store keeps interaction state for components, and
  geometry only for the core (animation, input resolution).
- **`AUT35`/`AUT38`**: `arrange` may hide a child. It is not removal —
  identity, store entry and memo key are untouched — but `AUT38`'s "exactly
  as the children of a built-in direction" must say that a hidden child
  takes no hit target, focus or semantics.
- **`AUT36`** ("must not offer the element store"): the context gains
  `laidOut` (this frame, not the store), queued corrections of the
  element's _own_ scroll state (write-only, committed by the host), and the
  element's retained height index (core-owned). The second and third need
  the clause rewritten.
- **`AUT37`**: `measure` may take the context, so a measure can ask a
  child's height-for-width (needed by choose-by-fit, where the chosen child's
  height is the box's).
- **New attribute, not a new identity**: `animKey` survives a reparent;
  positional identity does not (`AUT18`–`AUT20`). Lifecycle still is a set
  difference (`AUT4`); ghosts take no input (`AUT45`).

## Pros and cons

**A**

- ✓ Correct on frame one and on resize, everywhere; no settle loop, no cap,
  no oscillation (the bar decision is a function, not a fixed point).
- ✓ Components stay one expression over interaction state; the geometry
  logic is in a dozen reusable library layouts (30–60 lines each, written
  once), which an app composes rather than writes.
- ✓ The core can test it: every decision is in the frame that shows it.
- ✓ The cases where B would read geometry for cosmetics (animation) are
  better done in the core, with exact old/new rectangles.
- ✗ Building every candidate: up to 2× nodes in the affected subtrees
  (+1–12 µs at the sizes above); expensive alternatives (two large
  structures) would double their build. `memo` does not help: both are
  built.
- ✗ A larger layout context and a second layout phase (overlays) — though
  the overlay phase is owed to `AUT43` anyway.
- ✗ Unoptimised, the hooks cost every frame: on the inherited benches the
  Stats pane's layout went 621 k → 788 k instructions (27 → 34 µs) and a
  10⁴-event column's 4.54 → 5.46 M, ≈ +45 instructions per node, from the
  second pass over each child list (placed/truncated) and a `NodeRec` grown
  to 192 bytes. A real core would fold the marks into the existing loop.
- ✗ Overscan: the virtual list builds by a bound (51 rows; B built the 31 visible).

**B**

- ✓ Least core (≈ 85 lines), and the shortest code for the container query
  (a ternary on last width).
- ✓ Builds only what is shown (toolbar, virtual list).
- ✗ Wrong on frame one and after every change; settling costs 2–4 passes
  on the frames that change, and can fail to terminate.
- ✗ Forces views to measure (text) and to compute identity paths.
- ✗ Leaves errors no read corrects (insert above), and cannot do FLIP/exit.

**C** (A plus a named cosmetic lagged read): nothing in the set wanted it.
The cosmetic cases are 13 and 14, and both need the _core_ to keep the old
geometry — B could not express them from a component at all.

## Recommendation

1. **Adopt A.** A component reads its arguments, the context and the
   interaction state of the element store; never a rectangle.
2. **Specify the eight layout-side mechanisms** (hide, result/laidOut with
   the phase ordering, overlay phase, measure context, self-state
   corrections, z, painter rect reads, size groups) plus pointer payloads,
   and amend `AUT8`, `AUT35`/`AUT38`, `AUT36`, `AUT37` as above.
3. **Keep last-frame geometry core-only**: the animation store (FLIP, exit)
   and input resolution against the last painted frame.
4. **Make scroll state logical** (anchor key + offset) for virtual and
   anchored lists; pixel offsets only where content is fully laid out.
5. **Reject C**, and do not ship `ui.last(id).rect`.

## Caveats and bugs found

- **Two pre-existing core bugs**, found by these tests and fixed here:
  - keyed identity used `key | 1`, so keys 0 and 1 (and every 2k, 2k + 1)
    collided — `mapByIndex` rows 0 and 1 shared identity and element-store
    entry. Now an additive salt.
  - `heightFor`'s "fits at its fit width" shortcut fired for `grow` boxes,
    whose fit width is recorded as 0, so wrapping content reported one line.
- The height index is keyed by row _position_; an insert resets it (A uses
  it only for the thumb and the wheel; B's content jumps). A real index must
  be keyed by row key or diffed.
- A size-group member's fit width at close is its own, so a `fit` ancestor
  undercounts; the tests use `grow` containers. A real core needs a refit
  after the build, or groups only under `grow`.
- The overlay solve is reduced to flip-y / shift-x; `OverflowMenu`'s size at
  close is the full menu's (only the overlay phase knows the count).
- The animation store looks entries up linearly (1.35 k instructions per
  animated card per frame at 100 cards) and animates _any_ rect change,
  scrolling included; a real one is hashed and animates layout changes only.
- Ghost text is copied into the store; its slices are valid until the next
  paint.
- Bench host: 32 cores, load average 2.4–3.1 during the runs.

## Appendix: the A code, verbatim

Each block is the whole section of `src/q9_a.d` for that case: the library
layout (written once, by the widget set) and the component an app calls.
The module header declares `max`, `min`, `clamp` on `int`.

### 1. Overflow toolbar

```d

/// Choose-by-fit: as many leading children as fit, then the last child (the
/// "»" button) when any is left out. Publishes how many it showed.
struct OverflowRow
{
    int gap = 1;

    static Size measure(in OverflowRow p, Constraints c, scope const(Child)[] kids) @safe pure nothrow @nogc
    {
        int w, h;
        foreach (i, ref k; kids[0 .. $ - 1])
        {
            w += k.fitW + (i ? p.gap : 0);
            h = max(h, k.fitH);
        }
        return Size(w, max(h, kids[$ - 1].fitH));
    }

    static void arrange(in OverflowRow p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const n = cast(int) kids.length - 1;
        int all;
        foreach (i; 0 .. n)
            all += kids[i].fitW + (i ? p.gap : 0);
        int shown = n;
        if (all > inner.w)
        {
            const room = inner.w - kids[n].fitW - p.gap;
            int used;
            for (shown = 0; shown < n && used + (shown ? p.gap : 0) + kids[shown].fitW <= room; shown++)
                used += (shown ? p.gap : 0) + kids[shown].fitW;
        }
        int x;
        foreach (i; 0 .. n)
        {
            kids[i].hidden = i >= shown;
            kids[i].x = x;
            if (i < shown)
                x += kids[i].fitW + p.gap;
        }
        kids[n].hidden = shown == n;
        kids[n].x = inner.w - kids[n].fitW;
        ctx.setResult(shown);
    }
}

/// The menu's rows: hides the rows the toolbar `source` showed (its
/// published count), so the menu lists exactly the overflow.
struct OverflowMenu
{
    ulong source;

    private static int from(in OverflowMenu p, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
    {
        const s = ctx.laidOut(p.source);
        return s.known ? s.result : 0; // at close nothing is laid out: size for all
    }

    static Size measure(in OverflowMenu p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        int w, h;
        foreach (i, ref k; kids)
            if (i >= from(p, ctx))
            {
                w = max(w, k.fitW);
                h += k.fitH;
            }
        return Size(w, h);
    }

    static void arrange(in OverflowMenu p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const k0 = from(p, ctx);
        int y;
        foreach (i, ref k; kids)
        {
            k.hidden = i < k0;
            k.x = 0;
            k.y = y;
            k.w = inner.w;
            if (!k.hidden)
                y += k.h;
        }
    }
}

/// An overflow toolbar. The "»" button's open state is interaction state
/// (the element store); which items overflow is decided by layout.
Node overflowToolbar(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(Item)[] items = null)
    @safe pure nothrow @nogc
    => toolbarAt(ui, ui.peekId, items);

private Node toolbarAt(ref Ui ui, ulong bar, scope const(Item)[] items) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(OverflowRow(gap: 1)),
        sem: Sem(role: Role.toolbar), children:
        items.toUi(ui).mapKeyed!(it => it.key, it => ui.button(label: it.label, onPress: ui.on(Q9Msg(PressItem(it.key))))),
        moreButton(ui, bar, items));

private Node moreButton(ref Ui ui, ulong bar, scope const(Item)[] items) @safe pure nothrow @nogc
    => moreButtonAt(ui, ui.peekState, bar, items);

private Node moreButtonAt(ref Ui ui, in ElemState s, ulong bar, scope const(Item)[] items) @safe pure nothrow @nogc
    => ui.box(layout: Lay(pad: Pad.xy(1, 0)), bg: Slot.surface,
        sem: Sem(role: Role.button, focusable: true), label: "»", onPress: ui.on(Q9Msg(ToggleMore())), children:
        ui.text(text: "»"),
        s.open
            ? ui.box(floating: Floating(active: true, overlay: true, attachX: Align.end), bg: Slot.surface,
                custom: ui.layout(OverflowMenu(bar)), sem: Sem(role: Role.menu), children:
                items.toUi(ui).mapKeyed!(it => it.key, it => ui.box(layout: Lay(pad: Pad.xy(1, 0)),
                    sem: Sem(role: Role.menuItem, merge: true), onPress: ui.on(Q9Msg(PressItem(it.key))),
                    children: ui.text(text: it.label))))
            : Node.none);
```

### 2. Tooltip only when truncated

```d

/// Shows its one child only when the element `target` was cut short.
struct ShowIfTruncated
{
    ulong target;

    static Size measure(in ShowIfTruncated p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const t = ctx.laidOut(p.target);
        return t.known && !t.truncated ? Size(0, 0) : Size(kids[0].fitW, kids[0].fitH);
    }

    static void arrange(in ShowIfTruncated p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        kids[0].hidden = !ctx.laidOut(p.target).truncated;
        kids[0].w = inner.w;
    }
}

/// A one-line label, ellipsized when cut, with a tooltip while hovered —
/// but only when the label is in fact cut.
Node truncLabel(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] text = null) @safe pure nothrow @nogc
    => truncLabelAt(ui, ui.peekId, ui.peekState, text);

private Node truncLabelAt(ref Ui ui, ulong id, in ElemState s, scope const(char)[] text) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), label: text, sem: Sem(role: Role.text), children:
        ui.text(text: text, wrap: Wrap.none),
        s.hover
            ? ui.box(floating: Floating(active: true, overlay: true),
                custom: ui.layout(ShowIfTruncated(Ui.childId(id, 0))), children:
                ui.box(layout: Lay(pad: Pad.xy(1, 0)), bg: Slot.surface, sem: Sem(role: Role.tooltip, merge: true),
                    children: ui.text(text: text)))
            : Node.none);
```

### 3. Show more

```d

/// A text (child 0) clamped to `lines`, and a toggle (child 1) shown only
/// when the text at this width needs more.
struct ClampLines
{
    int lines;
    bool expanded;

    static Size measure(in ClampLines p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        if (!c.boundedW)
            return Size(max(kids[0].fitW, kids[1].fitW), kids[0].fitH);
        const h = ctx.heightFor(0, c.maxW);
        const over = h > p.lines;
        return Size(min(max(kids[0].fitW, kids[1].fitW), c.maxW),
            (over && !p.expanded ? p.lines : h) + (over ? kids[1].fitH : 0));
    }

    static void arrange(in ClampLines p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const h = ctx.heightFor(0, inner.w);
        const over = h > p.lines;
        kids[0].w = inner.w;
        kids[0].h = over && !p.expanded ? p.lines : h;
        kids[1].hidden = !over;
        kids[1].y = kids[0].h;
    }
}

/// A paragraph clamped to `lines`, with "Show more" when it needs more. The
/// expanded state is interaction state.
Node clampedText(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] text = null, int lines = 3,
    int index = 0) @safe pure nothrow @nogc
    => clampedTextAt(ui, ui.peekState, text, lines, index);

private Node clampedTextAt(ref Ui ui, in ElemState s, scope const(char)[] text, int lines, int index)
    @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(ClampLines(lines, s.open)), children:
        ui.text(text: text),
        ui.button(label: s.open ? "Show less" : "Show more", onPress: ui.on(Q9Msg(ToggleExpand(index)))));
```

### 4. Container query

```d

/// Shows child 0 when the box is at least `fullAt` wide, else child 1 (a
/// container query: the width the parent gives, not the window's).
struct ChooseByWidth
{
    int fullAt;

    static Size measure(in ChooseByWidth p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const i = c.boundedW && c.maxW >= p.fullAt ? 0 : 1;
        if (!c.boundedW)
            return Size(kids[0].fitW, kids[0].fitH);
        return Size(min(kids[i].fitW, c.maxW), ctx.heightFor(i, c.maxW));
    }

    static void arrange(in ChooseByWidth p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const pick = inner.w >= p.fullAt ? 0 : 1;
        foreach (i, ref k; kids)
        {
            k.hidden = i != pick;
            k.w = inner.w;
            k.h = i == pick ? ctx.heightFor(i, inner.w) : 0;
        }
    }
}

/// A panel with a full (title beside body) and a compact (title above body)
/// structure. Both are built; layout shows one.
Node responsivePanel(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] title = null,
    scope const(char)[] body = null) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(ChooseByWidth(40)), children:
        ui.box(layout: Lay(dir: Dir.row, gap: 2, w: Sizing.grow), children:
            ui.text(text: title, slot: Slot.heading, w: Sizing.fixed(16), wrap: Wrap.none),
            ui.box(layout: Lay(w: Sizing.grow), children: ui.text(text: body))),
        ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
            ui.text(text: title, slot: Slot.heading, wrap: Wrap.none),
            ui.text(text: body)));
```

### 5. Scrollbar only on overflow

```d

/// Content (child 0) and a bar (child 1). The bar is decided once, at the
/// full width: overflow there means a bar, whatever the narrower width does.
/// Two measures at most, so the decision terminates (CSS's rule).
struct AutoScroll
{
    int scrollY;

    static void arrange(in AutoScroll p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const h0 = ctx.heightFor(0, inner.w);
        const bar = h0 > inner.h;
        const cw = bar ? inner.w - 1 : inner.w;
        const ch = bar ? ctx.heightFor(0, cw) : h0;
        const sy = clamp(p.scrollY, 0, max(0, ch - inner.h));
        kids[0].x = 0;
        kids[0].y = -sy;
        kids[0].w = cw;
        kids[0].h = ch;
        kids[1].hidden = !bar;
        kids[1].x = inner.w - 1;
        kids[1].w = 1;
        kids[1].h = bar ? max(1, inner.h * inner.h / ch) : 0;
        kids[1].y = bar ? sy * inner.h / ch : 0;
        if (sy != p.scrollY)
            ctx.commitScroll(sy);
    }
}

/// A scroll area whose bar appears only when its content overflows.
Node autoScroll(ref Ui ui, NamedOnly _ = NamedOnly.init, Sizing h = Sizing.grow,
    NamedOnly _children = NamedOnly.init, scope ChildFn[] children...) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow, h: h), scroll: Scroll(y: true, layoutOffset: true),
        custom: ui.layout(AutoScroll(ui.peekState.scrollY)), sem: Sem(role: Role.scrollArea), children:
        ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children: children),
        ui.box(bg: Slot.thumb));

/// Height proportional to width (a video, an image): narrower is *shorter*,
/// the case where the scrollbar decision can oscillate.
struct Aspect
{
    int num = 16, den = 9;
    static Size measure(in Aspect p, Constraints c, scope const(Child)[] kids) @safe pure nothrow @nogc
        => Size(c.boundedW ? c.maxW : p.num, (c.boundedW ? c.maxW : p.num) * p.den / p.num);
    static void arrange(in Aspect p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx) @safe pure nothrow @nogc {}
}

Node aspectBox(ref Ui ui, int num = 16, int den = 9) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(Aspect(num, den)), bg: Slot.surface);
```

### 6–8. Virtual list, reveal, anchoring

```d

/// The index of the row keyed `key`, searched outward from `hint` (an
/// insertion above moves it by the number inserted); `hint` when absent.
int findKey(scope const(VRow)[] rows, ulong key, int hint) @safe pure nothrow @nogc
{
    const n = cast(int) rows.length;
    if (n == 0)
        return 0;
    hint = clamp(hint, 0, n - 1);
    if (key == 0)
        return hint;
    for (int d = 0; d < n; d++)
    {
        if (hint + d < n && hashOf(rows[hint + d].key) == key)
            return hint + d;
        if (hint - d >= 0 && hashOf(rows[hint - d].key) == key)
            return hint - d;
    }
    return hint;
}

/**
Rows `[first, first + built)` and, last, the bar. The scroll position is
(anchor row, offset into it) — interaction state, no geometry — so the
anchor row is placed first and the rest stack from it; this frame's
measurements go into the retained index, which only the bar and the host's
wheel conversion read. `reveal` (an index, or −1) is brought fully into view.
*/
struct VirtualRows
{
    int first, anchor, anchorOff, reveal, count, estimate;

    static void arrange(in VirtualRows p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const built = cast(int) kids.length - 1;
        auto idx = ctx.heightIndex(p.count, p.estimate);
        const w = inner.w - 1;
        auto rel = ctx.ints(built + 1); // row tops, relative to the first built row
        foreach (i; 0 .. built)
        {
            kids[i].x = 0;
            kids[i].w = w;
            kids[i].h = ctx.heightFor(i, w);
            idx.set(p.first + i, kids[i].h);
            rel[i + 1] = rel[i] + kids[i].h;
        }
        const ai = p.anchor - p.first;
        int top = ai >= 0 && ai < built ? rel[ai] + p.anchorOff : 0;
        if (p.reveal >= 0)
        {
            const r = p.reveal - p.first;
            if (rel[r] < top)
                top = rel[r];
            else if (rel[r + 1] > top + inner.h)
                top = rel[r + 1] - inner.h;
        }
        if (p.first + built == p.count && rel[built] - top < inner.h)
            top = rel[built] - inner.h; // past the end: settle at the bottom
        if (top < 0 && p.first == 0)
            top = 0;
        int a = 0;
        foreach (i; 0 .. built)
        {
            kids[i].y = rel[i] - top;
            kids[i].hidden = rel[i + 1] <= top || rel[i] >= top + inner.h;
            if (rel[i + 1] <= top)
                a = i + 1;
        }
        if (a >= built)
            a = built - 1;
        if (built > 0)
        {
            if (a != ai || top - rel[a] != p.anchorOff)
                ctx.commitAnchor(ctx.keyOf(a), p.first + a, top - rel[a]);
            if (p.reveal >= 0)
                ctx.commitRevealed(ctx.keyOf(p.reveal - p.first));
        }
        // the bar, from the index: this frame's rows measured, the rest estimated
        const total = max(1, idx.total);
        const pos = idx.prefix(p.first + a) + (built > 0 ? top - rel[a] : 0);
        kids[built].x = inner.w - 1;
        kids[built].w = 1;
        kids[built].h = clamp(inner.h * inner.h / total, 1, inner.h);
        kids[built].y = clamp(pos * inner.h / total, 0, inner.h - kids[built].h);
    }
}

/**
A virtual list over `rows` with variable-height (wrapping) rows. It builds
from the anchor row as many rows as could fill `surfaceH` at `minRowH` each
— a bound from the frame's input, not from layout — plus the newly selected
row when it lies outside that window.
*/
Node virtualRows(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(VRow)[] rows = null,
    int surfaceH = 0, ulong selected = 0, int minRowH = 1, int estimate = 2) @safe pure nothrow @nogc
{
    const s = ui.peekState;
    const n = cast(int) rows.length;
    const anchor = findKey(rows, s.anchorKey, s.anchorIdx);
    const want = selected && hashOf(selected) != s.revealed ? findKey(rows, hashOf(selected), anchor) : -1;
    const reveal = want >= 0 && hashOf(rows[want].key) == hashOf(selected) ? want : -1;
    const cap = surfaceH / minRowH + 1;
    int first = anchor;
    int last = min(n, anchor + cap);
    if (reveal >= 0 && reveal < first)
    {
        first = reveal;
        last = min(n, reveal + cap);
    }
    else if (reveal >= last)
    {
        first = max(0, reveal - cap + 1);
        last = reveal + 1;
    }
    if (last == n)
        first = max(0, min(first, n - cap));
    return ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), scroll: Scroll(y: true, layoutOffset: true),
        custom: ui.layout(VirtualRows(first, anchor, s.anchorOff, reveal, n, estimate)),
        sem: Sem(role: Role.list), children:
        rows[first .. last].toUi(ui).mapKeyed!(r => r.key, r => listRow(ui, r.text, r.key == selected)),
        ui.box(bg: Slot.thumb));
}

Node listRow(ref Ui ui, scope const(char)[] text, bool selected) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), bg: selected ? Slot.accent : Slot.none,
        sem: Sem(role: Role.listItem, merge: true), children: ui.text(text: text));

/// The host's wheel: moves the anchor by `delta` cells against the last
/// painted frame's measurements (the index; estimates beyond it) — input
/// resolved against what the user saw (AUT7), not read by a component.
void wheel(ref Ui ui, ulong list, int delta) @safe pure nothrow @nogc
{
    ref s = ui.store.put(list);
    const idx = ui.peekIndex(list);
    int i = s.anchorIdx, off = s.anchorOff + delta;
    while (idx !is null && i < idx.count - 1 && off >= idx.height(i))
        off -= idx.height(i++);
    while (idx !is null && i > 0 && off < 0)
        off += idx.height(--i);
    s.anchorIdx = i;
    s.anchorOff = off < 0 ? 0 : off;
    s.anchorKey = 0; // the component re-keys from the index hint
}
```

### 9. Sticky headers

```d

/// `n` headers, then their `n` bodies (two keyed runs, in argument order);
/// laid out interleaved. The header of the section at the viewport's top
/// sticks there, pushed up by the next header, and paints above the rows.
struct StickyColumn
{
    int scrollY;

    static void arrange(in StickyColumn p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const n = kids.length / 2;
        int y;
        foreach (s; 0 .. n)
        {
            const size_t[2] pair = [s, n + s];
            foreach (i; pair)
            {
                kids[i].x = 0;
                kids[i].w = inner.w;
                kids[i].h = ctx.heightFor(i, inner.w);
                kids[i].y = y;
                y += kids[i].h;
            }
        }
        const sy = clamp(p.scrollY, 0, max(0, y - inner.h));
        foreach (ref k; kids)
            k.y -= sy;
        foreach (s; 0 .. n)
        {
            ref h = kids[s];
            const next = s + 1 < n ? kids[s + 1].y : kids[n + s].y + kids[n + s].h; // where this section ends
            if (h.y >= 0 || next <= 0)
                continue;
            h.y = min(0, next - h.h);
            h.z = 1;
        }
        if (sy != p.scrollY)
            ctx.commitScroll(sy);
    }
}

Node stickySections(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(Section)[] sections = null)
    @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), scroll: Scroll(y: true, layoutOffset: true),
        custom: ui.layout(StickyColumn(ui.peekState.scrollY)), sem: Sem(role: Role.list), children:
        sections.toUi(ui).mapByIndex!(sec => ui.box(layout: Lay(w: Sizing.grow), bg: Slot.surface,
            sem: Sem(role: Role.heading, merge: true), children: ui.text(text: sec.title))),
        sections.toUi(ui).mapByIndex!(sec => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
            sec.rows.toUi(ui).mapByIndex!(r => ui.text(text: r)))));
```

### 10. Diagram edges and drag-reorder

```d

/// Paint-only edges: endpoints from both nodes' final rectangles.
struct EdgePainter
{
    ulong board;
    const(DEdge)[] edges;

    static void paint(in EdgePainter p, Rect r, ref DrawList list, scope ref const PaintCtx ctx)
        @safe pure nothrow @nogc
    {
        foreach (e; p.edges)
        {
            const a = ctx.rectOf(Ui.childIdKeyed(p.board, 1, hashOf(e.from)));
            const b = ctx.rectOf(Ui.childIdKeyed(p.board, 1, hashOf(e.to)));
            list.line(a.x + a.w, a.y + a.h / 2, b.x - 1, b.y + b.h / 2, Slot.border);
        }
    }
}

/// A board of nodes at model positions, joined by edges drawn after layout.
Node diagram(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(DNode)[] nodes = null,
    const(DEdge)[] edges = null) @safe pure nothrow @nogc
    => diagramAt(ui, ui.peekId, nodes, edges);

private Node diagramAt(ref Ui ui, ulong board, scope const(DNode)[] nodes, const(DEdge)[] edges)
    @safe pure nothrow @nogc
    => ui.box(layout: Lay(dir: Dir.stack, w: Sizing.grow, h: Sizing.grow), sem: Sem(role: Role.diagram), children:
        ui.custom(paint: ui.painter(EdgePainter(board, edges))),
        nodes.toUi(ui).mapKeyed!(n => n.key, n => ui.box(layout: Lay(pad: Pad.xy(1, 0)), border: 1,
            floating: Floating(active: true, x: cast(short) n.x, y: cast(short) n.y),
            sem: Sem(role: Role.button, merge: true), children: ui.text(text: n.label))));

/// Items stacked, plus (last) a drop indicator at the gap nearest the
/// pointer while dragging. Publishes the drop index for the drop handler.
struct ReorderColumn
{
    int pointerY;
    bool dragging;

    static void arrange(in ReorderColumn p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const n = cast(int) kids.length - 1;
        const py = p.pointerY - ctx.laidOut(ctx.selfId).rect.y; // our own rect is final
        int y, drop = n;
        foreach (i, ref k; kids[0 .. n])
        {
            k.x = 0;
            k.y = y;
            k.w = inner.w;
            k.h = ctx.heightFor(i, inner.w);
            if (drop == n && py < y + (k.h + 1) / 2)
                drop = cast(int) i;
            y += k.h;
        }
        kids[n].hidden = !p.dragging;
        kids[n].x = 0;
        kids[n].w = inner.w;
        kids[n].h = 1;
        kids[n].y = drop < n ? kids[drop].y : y;
        kids[n].z = 1;
        ctx.setResult(drop);
    }
}

Node reorderList(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(Item)[] items = null) @safe pure nothrow @nogc
    => reorderAt(ui, ui.peekState, items);

private Node reorderAt(ref Ui ui, in ElemState s, scope const(Item)[] items) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(ReorderColumn(s.pointerY, s.dragging)),
        sem: Sem(role: Role.list), children:
        items.toUi(ui).mapKeyed!(it => it.key, it => ui.box(layout: Lay(w: Sizing.grow),
            sem: Sem(role: Role.listItem, merge: true), children: ui.text(text: it.label))),
        ui.box(bg: Slot.accent));
```

### 11. Aligned label column

```d

Node formField(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] label = null,
    scope const(char)[] value = null) @safe pure nothrow @nogc
    => ui.box(layout: Lay(dir: Dir.row, gap: 1, w: Sizing.grow), children:
        ui.text(text: label, slot: Slot.dim, w: Sizing.group(1), wrap: Wrap.none),
        ui.text(text: value));

Node formGroup(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] title = null,
    scope const(Field)[] fields = null) @safe pure nothrow @nogc
    => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, pad: Pad.all(1)), border: 1, children:
        ui.text(text: title, slot: Slot.heading),
        fields.toUi(ui).mapByIndex!(f => ui.formField(label: f.label, value: f.value)));
```

### 12. Splitter

```d

struct Split
{
    int fraction; // ×10 000 of the width left of the handle

    static int leftOf(int fraction, int w) @safe pure nothrow @nogc => divRound((w - 1) * fraction, 10_000);

    static void arrange(in Split p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
    {
        const l = leftOf(p.fraction, inner.w);
        kids[0] = Child(kids[0].fitW, kids[0].fitH, kids[0].data, 0, 0, l, inner.h);
        kids[1] = Child(kids[1].fitW, kids[1].fitH, kids[1].data, l, 0, 1, inner.h);
        kids[2] = Child(kids[2].fitW, kids[2].fitH, kids[2].data, l + 1, 0, inner.w - l - 1, inner.h);
    }
}

/// The drag handler: the pointer against the container the user saw.
Q9Msg splitAt(PointerEvent e) @safe pure nothrow @nogc
    => Q9Msg(SetSplit(e.parent.w > 1 ? clamp(divRound((e.x - e.parent.x) * 10_000, e.parent.w - 1), 0, 10_000) : 0));

Node splitter(ref Ui ui, NamedOnly _ = NamedOnly.init, int fraction = 5000,
    NamedOnly _children = NamedOnly.init, scope ChildFn[] panes...) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), custom: ui.layout(Split(fraction)), children:
        panes[0](),
        ui.box(bg: Slot.border, sem: Sem(role: Role.separator), onPress: ui.on!splitAt),
        panes[1]());
```

### 13–14. FLIP and exit

```d

/// A card that animates when it moves (even to another parent: `animKey`
/// survives a reparent) and fades out where it was when it unmounts.
Node animatedCard(ref Ui ui, NamedOnly _ = NamedOnly.init, ulong key = 0, scope const(char)[] label = null)
    @safe pure nothrow @nogc
    => ui.box(layout: Lay(pad: Pad.xy(1, 0), w: Sizing.grow), bg: Slot.surface, animKey: key + 1, animExit: true,
        sem: Sem(role: Role.button, merge: true), children: ui.text(text: label));
```

## Appendix: B, for contrast

The toolbar has to measure its buttons itself (`src/q9_b.d`):

```d
private int fitting(in ElemState last, scope const(Item)[] items) @safe pure nothrow @nogc
{
    const n = cast(int) items.length;
    if (last.lastW == 0)
        return n; // frame one: no width yet
    int all;
    foreach (i, it; items)
        all += cast(int) cells(it.label) + 2 + (i ? 1 : 0);
    if (all <= last.lastW)
        return n;
    const room = last.lastW - 3 - 1;
    int used, shown;
    for (; shown < n && used + (shown ? 1 : 0) + cast(int) cells(items[shown].label) + 2 <= room; shown++)
        used += (shown ? 1 : 0) + cast(int) cells(items[shown].label) + 2;
    return shown;
}

private Node toolbarBAt(ref Ui ui, in ElemState last, scope const(Item)[] items) @safe pure nothrow @nogc
    => toolbarBShown(ui, items, fitting(last, items));

```

The container query is shortest under B, and wrong for a frame:

```d
Node responsivePanelB(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] title = null,
    scope const(char)[] body = null) @safe pure nothrow @nogc
    => panelBAt(ui, ui.last(ui.peekId), title, body);

private Node panelBAt(ref Ui ui, in ElemState s, scope const(char)[] title, scope const(char)[] body)
    @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), track: true, children:
        s.lastW >= 40
            ? ui.box(layout: Lay(dir: Dir.row, gap: 2, w: Sizing.grow), children:
                ui.text(text: title, slot: Slot.heading, w: Sizing.fixed(16), wrap: Wrap.none),
                ui.box(layout: Lay(w: Sizing.grow), children: ui.text(text: body)))
            : ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
                ui.text(text: title, slot: Slot.heading, wrap: Wrap.none),
                ui.text(text: body)));

```

The aligned form reads every label by its identity path:

```d
Node formB(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(string)[] titles = null,
    scope const(Field[])[] groups = null) @safe pure nothrow @nogc
{
    const form = ui.peekId;
    int w;
    foreach (g, fields; groups)
        foreach (f; 0 .. fields.length)
            w = max(w, ui.last(Ui.childId(Ui.childIdKeyed(Ui.childIdKeyed(form, 0, g), 1, f), 0)).lastW);
    return ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
        groups.toUi(ui).mapByIndex!(fields => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, pad: Pad.all(1)),
            border: 1, children:
            ui.text(text: "group", slot: Slot.heading),
            fields.toUi(ui).mapByIndex!(f => ui.box(layout: Lay(dir: Dir.row, gap: 1, w: Sizing.grow), children:
                // measured at fit (tracked) until a width is known, then the lagged maximum
                ui.text(text: f.label, slot: Slot.dim, wrap: Wrap.none, track: true,
                    w: w ? Sizing.fixed(max(w, cast(int) cells(f.label))) : Sizing.fit),
                ui.text(text: f.value))))));
}

```

The settling host (`src/q9_tests.d`):

```d
private int settle(Ui* ui, ref DrawList list, int w, int h, scope Build build, int cap = 8) @safe
{
    foreach (i; 0 .. cap)
    {
        step(ui, list, w, h, build);
        if (ui.readsSettled)
            return i + 1;
    }
    return cap;
}
```
