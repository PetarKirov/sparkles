# `benchCase` API shapes (O14)

The prototype and repros behind O14's resolution: `benchCase` takes its case as
a struct the runner owns (SPEC §3, TRB1–TRB4).

- **`proto.d`**: four API shapes against a mock deferred runner, which clobbers
  the stack and churns the heap between registration and measurement, as the
  real worker does.
  - Design 0 is the closure API that was removed. `version (Trap)` shows it
    reading a dead frame.
  - Design A makes the case a value: a struct the runner owns. This is the
    shape that was chosen.
  - Design B holds state plus non-capturing function literals.
  - Design C re-runs the body for each case, like Catch2 sections.
  - Design B′ is function-pointer hooks over a state block. This is the
    erasure that sits behind A.
  - A and B reject frame capture at compile time.

  Run it from this directory inside the repo's dev shell:

  ```bash
  dmd -preview=dip1000 -preview=in -unittest -main -run proto.d   # 8 passed
  ldc2 -preview=dip1000 -preview=in -unittest -main -O -run proto.d
  ```

- **`repro/`**: three repros that run against the real runner, using the
  delegate form of `benchCase`:
  - `repro`: a helper's frame is lost;
  - `repro2`: the `ui-api-demo-lazy` bench's shape;
  - `repro3`: GC visibility of the closures.

  They were written against the delegate form, which the commit
  "remove benchCase's delegate form" removed. To run them, check out a revision
  before that one in a worktree. The fix "keep a benchCase's frame off the stack" is
  one. Copy `repro/` to this same path in that worktree, then run
  `dub test -b bench -- --bench` from it.
