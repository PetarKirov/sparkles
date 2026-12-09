# `hue` — Delivery Status

The milestone tracker for the [hue specification](./index.md). The
specification pages state what hue must do; this page records how far each
area has been delivered, so that progress does not have to live in their prose.

Each page's own status line and requirement rows remain authoritative for its
detail. This table is the summary that the documentation map in
[index.md](./index.md) used to carry inline, as recorded there at its
2026-08-05 review. Update a row when its page's status changes.

| Area                                         | Delivery state                                                                           |
| -------------------------------------------- | ---------------------------------------------------------------------------------------- |
| [TUI requirements](./tui.md)                 | full viewer shipped (T1–T4), extending the earlier `PRV` previewer                       |
| [Android](./android.md)                      | shipped v0 (AND1–AND10)                                                                  |
| [Format preview](./format-preview.md)        | shipped v1 (FP0–FP6)                                                                     |
| [Gallery & multi-document nav](./gallery.md) | shipped (G0–G3)                                                                          |
| [Lantern](./lantern.md)                      | shipped (LT0–LT3)                                                                        |
| [Twoslash requirements](./twoslash.md)       | shipped; the page's own status line supersedes the index's earlier `planned/branch-only` |
| [Configuration](./config.md)                 | design (CFG1–CFG12)                                                                      |
| [Document chrome](./chrome.md)               | design; replaces the three private gutters hue painted before it                         |
| [Pager & streaming](./pager.md)              | design                                                                                   |
| [DSV preview](./dsv-preview.md)              | design                                                                                   |
| [Picker](./picker.md)                        | design, over the `sparkles:fuzzy` engine                                                 |
| [UI architecture](./ui-architecture.md)      | architecture                                                                             |
| [Transformer pipeline](./pipeline.md)        | architecture                                                                             |
| [Content folding](./folding.md)              | planned                                                                                  |
| [Tree / DAG view](./tree-view.md)            | planned                                                                                  |
| [Tab view](./tab-view.md)                    | planned                                                                                  |
| [Diff & PR view](./diff-view.md)             | planned                                                                                  |
| [Navigation](./navigation.md)                | planned                                                                                  |
| [Images & diagrams](./media.md)              | planned                                                                                  |
| [Overlay requirements](./overlays.md)        | planned                                                                                  |
| [Notifier requirements](./notifier.md)       | planned                                                                                  |
| [Web integration](./web-integration.md)      | planned; SSG/SSR shell-out first, a wasm client-side backend after it                    |

## One component on both arms (`UIA10`, U5)

hue runs two application routes over `sparkles:ui-app`, and both already go
through `run`, so neither owns a frame loop. They differ in shape:

- **The terminal workspace** (`workspace.d`, `WorkspaceTui`) is a component.
  Its `view`/`handle`/`paint` are templated on the host, but `view` returns an
  empty widget tree and `paint` writes the host's cell grid. Most of that grid
  is already written from display lists (`paintGrid`); the rest is cell writes,
  some of which read the cell back (the selection tint, the format ruler, the
  picker's preview blit).
- **The window** (`gui.d`, `runGui`) is one function of about 4,400 lines. Its
  frame is cut into a view half (`stepFrame`) and a paint half
  (`paintWindowFrame`), with peer locals beside `GuiRunState`
  ([`HUE-O1`](./open-issues.md#hue-o1)) and pixel-positioned chrome
  ([`HUE-O2`](./open-issues.md#hue-o2)).

Both routes share the document's viewer model, the explorer, the picker, the
settings tree, the inspector, the lantern and the keymap. Both also write their
own painting, command dispatch, pointer routing and live-types glue. Every
divergence between the GUI and the terminal is a defect
([`UIA13`](./ui-architecture.md)), and two copies of the dispatch keep
producing them. The target is one component, `runApp` on either arm, with the
window's extras as capabilities of the host. It also gives the native
drivers' glibc decision ([`HST21`](../ui-app/feature-requirements.md)) one
place to happen: the component's `prepare`, not the top of `main`.

| Milestone | Scope                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    | Gate                                                                                                      | Status                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| --------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| H0        | This plan; `UIA10`/U5 restated as partial                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                | —                                                                                                         | done                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| H1        | The workspace paints through a cell target rather than its grid. Every paint path in `workspace.d`, `tui.d` and `explorer.d` takes any `isCellTarget` (`cell_target.d`); the cell writes that read a cell back are named operations there (`tintBg`, `ruleCell`, `blit`), which `GridTarget` implements as the writes they replaced, and a window target implements on its canvas                                                                                                                                                                                                                                                                                                        | Every terminal golden and recorded stream byte-identical; `dub test :hue`                                 | done                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| H2        | The workspace opens on the window arm, in cells, beside `runGui`: `hue view --gui --workspace-window FILE` runs `runWorkspace` with `forceGui`, and its host `paint` hands the frame to `CanvasTarget`, which draws the grid's writes as fills and text runs on the host's canvas. Against `runGui` on `libs/ui/src/sparkles/ui/state.d` the document text, header and horizontal bar agree; the workspace has no one-cell left pad, keeps the terminal's header (`theme (n/m)`) and key-hint status row, draws no vertical bar, and tints selection and matches as translucent cell bands in the terminal's colours. A directory target still opens `runGui`                            | `--debug shot=` captures of the fixtures beside `runGui`'s, the differences listed                        | done                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| H3        | The window-only behaviour moves into the component, each piece served where the host can (a request the workspace records, and its host-templated `view` runs): zoom and fullscreen; the pixel chrome (the left pad, the header, the vertical bar, translucent tints, the toast, the input line with its match count, the modal dimmer, popups placed in pixels); the CRT; touch (the action bar, the soft keyboard, pinch, Back); the capture hooks and the screenshot's settling; the document set (`setNext`/`setPrev`/`setIndex`, the set bar); go-to line and the copy-mode toggles; clipboard reads (`INP25`); the pointer-driven hover popup; resize debounce and the setup phase | Each fixture's capture matches `runGui`'s, or the difference is recorded and agreed                       | in progress — zoom (`Ctrl-=`/`Ctrl--`, `Ctrl`+wheel), fullscreen (`F11`), go-to line and the copy-mode toggles; the window's chrome on both arms (agreed: the left pad, the header's `theme · mode`, no status row, the input line with its match count, notices as toasts, the vertical bars below the headers through the dock's reserved header rows, `DCK10`); clipboard reads (`INP25`) for every field, through a seam the host serves |
| H4        | One route: `app.d` calls `runApp` for both arms. `prepare` reads standard input, loads the document, forks the formatter zygote and fetches the PR. `runGui`, `GuiRunState` and hue's own `reexecOntoDriverGlibc` call are deleted                                                                                                                                                                                                                                                                                                                                                                                                                                                       | `ci --build-each-commit` (native, raylib, Android configurations); every golden; the re-exec checked live | planned                                                                                                                                                                                                                                                                                                                                                                                                                                      |
