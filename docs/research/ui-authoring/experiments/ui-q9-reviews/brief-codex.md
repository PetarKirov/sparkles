# Critical design and code review: sparkles:ui authoring design (UI-Q1 … UI-Q9) and its prototypes

You are a rigorous, skeptical reviewer of a UI layout library design. Your job is to find what is wrong: bugs, false
claims, unsound invariants, missed boundary cases, poor algorithms, misleading
benchmarks, and design decisions that will not survive contact with real apps.
Do not praise. Do not summarise what works unless it is needed to frame a defect.
Every finding must be checkable: cite `file:line`, give a concrete input/state
and the wrong result, and say how confident you are (confirmed by running it /
plausible from reading). Run code to confirm findings where you can.

## Context

`sparkles:ui` is a D (dlang) UI toolkit, immediate-mode flavoured: components
are pure per-frame functions over `const` state, built top-down (Clay-style
children stack, lazy variadic children), then laid out, painted, hit-tested. It
targets GUI (pixels, Vulkan) and terminal (cells) backends with one integer
layout engine. Hot paths are `@safe pure nothrow @nogc`.

## What to review (read all of it)

1. **Decisions so far.** Table of UI-Q1–UI-Q8 and their rationale:
   [`docs/research/ui-authoring/index.md`](../../index.md).
   The draft spec built on them (50 requirements, AUT1–AUT50):
   [`docs/specs/ui/authoring.md`](../../../../specs/ui/authoring.md).
   Related: `docs/specs/ui/layout.md`, `docs/specs/ui/open-issues.md` in the same tree.
2. **UI-Q9 Q1 (decided: option A).** Build reads only interaction state and
   logical scroll state (anchor key + offset) from the element store, never
   geometry. Anything geometry-dependent (overflow toolbars, popups, virtual
   lists, scrollbars) is resolved after layout in the same frame
   (hide-by-layout, overlay phase, measure context, own-state corrections).
   Last frame's geometry is core-only, for animation (FLIP/exit by `animKey`)
   and pointer input. Option B (components read last frame's rects) was
   rejected for oscillation, jumps and inexpressible animations.
   Prototype + measurements: `ui-q9-geometry/` (NOTES.md, src/, results/).
3. **UI-Q9 Q2 (proposed, not decided).** Fluid responsive design (Utopia-style
   `clamp(min, a + b·w, max)` lengths, surface or container basis, theme type and
   space scales, ¼ px text-size quantisation), CSS Grid L2 + subgrid as a
   library custom layout, a cross-element "participation" mechanism that also
   reimplements `Sizing.group`, and eight core protocol additions (intrinsic
   min/max-content queries with a cache, a baseline out-field, participation,
   containment boundary, participant child handles, host→participant publish
   during measure with cache invalidation, re-entrant scratch, height
   definiteness). Prototype: `ui-q9-grid/` (NOTES.md has the claims, cost
   tables, architecture implications, spec conflicts, Taffy comparison).
4. **Animation research** that informed Q1:
   [`docs/research/ui-animation/`](../../../ui-animation/index.md).

The prototypes are YOUR OWN COPIES under `<your dir>` (given below); edit, add
tests and probes freely there. Do not modify anything else, do not touch any git
repository, do not commit or push.

## Building and running

From your copy of each prototype directory: `./run.sh '<command>'` enters the
pinned dev shell and runs the command in that directory, e.g.

    ./run.sh 'dub test --compiler=ldc2 --skip-registry=all'
    ./run.sh 'dub test --compiler=dmd  --skip-registry=all'
    ./run.sh 'dub test -b bench --compiler=ldc2 --skip-registry=all -- -i ui.q2 --bench --perf --group-by=case'

Never run `nix develop` yourself from a directory under the scratch directory holding the copies
(run.sh handles this). The machine is low on memory: run one build at a time,
no `-j` beyond default, and no full sparkles repo test runs.

## Questions to examine (at least)

- **Correctness of the grid track-sizing algorithm** against CSS Grid L2
  (§11 track sizing, spanning items, `fr` resolution, auto-fit collapse,
  baselines, subgrid). Find inputs where it diverges from CSS and is not on the
  NOTES' list of deliberate deviations. Write oracle tests that fail.
- **Algorithmic complexity**: worst cases of recursive `measure` with the
  intrinsic cache (cache keys, invalidation correctness, stale entries after
  host publish), nested subgrids, participation cycles, spanning items, the
  overflow/hide-by-layout loops. Is "cached growth is linear" true in general
  or only for the benchmark shape?
- **Performance claims**: are the benchmarks measuring what they say (dead-code
  elimination, warm caches, unrepresentative trees, ¼ px quantisation hit-rate
  methodology)? Is the 8–33% overhead on pages not using Q2 inherent or an
  artefact?
- **Invariants**: frame-one correctness, no one-frame lag, top-down single
  build, determinism, identity stability, memo soundness, hidden children
  leaving hit-testing/focus/semantics, scroll anchor corrections, terminal
  rounding (sums, monotonicity, ½-unit claims).
- **Boundary cases**: zero/negative/huge sizes, integer overflow, empty grids,
  one-cell terminals, `min > max` in fluid lengths, `fromW == toW`, deep
  nesting, thousands of children, RTL, focus moving into a just-hidden child.
- **Design decisions**: give the strongest counter-arguments to UI-Q7, UI-Q8, UI-Q9 A
  and the Q2 proposal where you find weakness; name what real apps (editors,
  dashboards, data grids, chat, forms, animation-heavy UIs) will hit. Is
  participation the right abstraction or an ad-hoc escape hatch? Should Grid be
  core? Is option A sufficient for drag-and-drop, tooltips, text selection,
  sticky headers, masonry, IME, accessibility trees?
- **Spec**: requirements in authoring.md that are unfalsifiable, contradict
  each other or the prototypes, or are missing.

## Output

Write your full review to `<your dir>/REVIEW.md`, findings ranked most severe
first, each with: title, severity (critical / major / minor), area, evidence
(`file:line`, repro or test you added), confirmed/plausible, and a suggested
fix. Put any tests or probes you add in `<your dir>/probes/` or inside the
prototype copies and list them. End with a short section "Decisions I would
reverse or reopen". Your final message should be that file's top-15 findings
in ≤ 80 lines.
