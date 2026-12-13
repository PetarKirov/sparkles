# Overlay timing, focus and modal surfaces

When a hover overlay opens, how keyboard focus reaches an overlay, and what a
modal one blocks ([popup spec](../../../specs/ui/popup.md), milestone V3).
Everything here is a value or a pure function, and time is always a
parameter, so a test asserts which deadline was armed instead of waiting for
it.

## Hover intent (`sparkles.ui.state`)

| Symbol                                 | Meaning                                                                                                |
| -------------------------------------- | ------------------------------------------------------------------------------------------------------ |
| `DwellState`                           | `idle`, `warming`, `open`, `cooling`, for one hit id; `visible` only when `open` or `cooling`          |
| `DwellState.Config`                    | `warmupMs`, `cooldownMs`; zero turns a phase off                                                       |
| `hovered(hitId, nowMs, cfg, skip)`     | The pointer rests on `hitId`; another id re-arms the warm-up, or, from an open one, hands over at once |
| `ticked(nowMs, cfg)`                   | A passed deadline fires                                                                                |
| `deadline(cfg)`, `wakeAfter(now, cfg)` | The armed deadline, absolute, and how long the host should wait (`wakeIn`)                             |
| `WarmupArbiter`                        | When the last hover overlay closed, and the window in which the next one skips its warm-up             |
| `DwellTiming.on(frameClock, …)`        | The delays and the reveal fade a target can honour; without a frame clock, all zero and `collapsed`    |

A terminal has no frame clock, so there the overlay opens on the hover event
and closes on the leave event, and `collapsed` says that is what happened.

## Focus (`sparkles.ui.focus`)

| Symbol                                               | Meaning                                                                                                                                       |
| ---------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------- |
| `Widget.focusable`                                   | Focus can rest here; its `hitId` joins the order                                                                                              |
| `focusTargets(tree, frames)`                         | The focus order: tree order, each `enter` overlay the frame has open spliced right after its trigger                                          |
| `revealSteps(tree, frames, hitId, subCell, surface)` | How far each viewport above a focused element must scroll to show it, innermost first; `surface` is the window, which hides what lies past it |
| `OverlayFocus`                                       | `none` (a tooltip), `enter` (a menu: Tab enters and leaves), `contain` (a dialog: the whole order)                                            |
| `restoredFocus(current, inside, trigger)`            | Back to the trigger on close, only if focus was still inside the overlay                                                                      |
| `takesInitialFocus(policy, byPointer, caps)`         | Never for a touch-opened overlay, so no soft keyboard takes its room                                                                          |

Use `move` (it reports the edge) for an `enter` overlay's order and
`FocusState.next` (it wraps) inside a `contain` one.

The order keeps an element scrolled out of its viewport, so the keyboard
reaches all of it. When focus moves, add each `RevealStep`'s `dx`/`dy` to the
`childOffset` of the viewport at its `node` (or its `key`, where keys are
unique), to bring focus into sight wherever scrolling can. A viewport steps toward what
every clipping container outside it shows, and no further than its content
reaches past its box; what it cannot scroll falls to the viewport outside it. A viewport's
reach is the content the tree holds: clamp each step to the scroll range you
know, and expect no step past the rows a long list built (build the focused
row's neighbours too, or scroll it yourself). The search is a best
effort: where nested viewports need an outer one to step away so an inner
one can bring the element in, the steps may show only part of it, or none;
and an element no scrolling can show (a viewport whose padding leaves no
room, or an element laid out with no area) gets none. Two reaches are
approximate: plain text whose frame lies outside what the other axis
shows reaches nothing, even where a wrapped line paints past the frame
into view; and what a viewport scrolling the other axis holds counts while
any of its box shows, whether or not its scroll range can bring it in, so
an outer viewport that could show the element may get no step. Every node but a line reaches at least its whole box, painted or
not (a container, or a label taller than its text); a line reaches the
cells a cell grid paints for it, and never its box, whatever the box carries
(wrap the line in a box to make that content). Plain text reaches
across no further than its box, since fitting it needs the target's
metrics. Pass `subCell` as the target's
`subCellScroll`: a cell target ignores sub-cell scroll, and so must the
steps.

## Modality, keys and surfaces

| Symbol                                                                        | Meaning                                                                                                              |
| ----------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------- |
| `OverlaySpec.modal`                                                           | `hoverTargets` and `keyTargets` list a cut before it: nothing beneath it is hit                                      |
| `keyOrder(arena, into, cutByModal)`                                           | The overlays a key is offered to, front to back; one that does not bind it passes it on                              |
| `tooltip(b, text)`                                                            | A hint-band overlay whose content is a string: no hit entry, nothing focusable                                       |
| `dialog(b, title, body, buttons, hit, key)`                                   | A modal, focus-containing overlay over a scrim, with its box centred                                                 |
| `tooltipSpec`, `menuSpec`, `dialogSpec`                                       | Each surface's band, focus policy and modality                                                                       |
| `replyFrom(arena, key, button)`, `replyDismissed(arena, key, why)`, `accepts` | A dialog's reply, a button or a dismissal, carries its handle and key; one for a closed or closing dialog is dropped |
| `Widget.scrimAlpha`                                                           | The background dims what is beneath it, glyphs included, on cell targets too                                         |
