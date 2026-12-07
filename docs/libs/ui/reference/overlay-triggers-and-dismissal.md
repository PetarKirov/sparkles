# Overlay triggers and dismissal

`sparkles.ui.overlay.policy` decides what opens an overlay and what closes it
([popup spec](../../../specs/ui/popup.md), milestone V2). Both halves are
values and pure functions over them. A decision can be asserted without
applying it, and an application that disagrees with a dismissal plan simply
does not apply it.

## Triggers

An overlay declares the triggers it opens on. `resolve` answers, against the
target's `InputCapabilities`, what each one became.

| Symbol                            | Meaning                                                                                        |
| --------------------------------- | ---------------------------------------------------------------------------------------------- |
| `Trigger`                         | `hover`, `focusVisible`, `activate`, `longPress`, `contextMenu`                                |
| `TriggerSet(ts...)`               | A declaration; `has`, `empty`                                                                  |
| `resolve(declared, caps)`         | A `TriggerResolution`: every declared trigger is `served`, `dropped` or `substituted`          |
| `TriggerResolution.substituteFor` | What a substituted trigger became: hover becomes `activate`, a tap that pins the overlay       |
| `TriggerResolution.opensOn(t)`    | Whether `t` opens it here, as declared or as a substitute                                      |
| `TriggerResolution.degraded`      | Something declared did not survive as declared, so the resolution must be published            |
| `describe(w, resolution)`         | The published words: `hover → tap to pin`, `long press: unavailable`; nothing when whole       |
| `OpenCause`, `causeOf(t)`         | Why an overlay is open, carried on `OverlaySpec.cause` and the arena record                    |
| `TriggerLatch`                    | Hover suppressed until a deadline, after a close on its anchor, and for pointer-made focus     |
| `revealTimeline(cfg, declared)`   | A `Timeline.Config` that holds until dismissed whenever hover or focus can open the overlay    |
| `corridor(rect, side, gap)`       | The strip between an anchor and an overlay `gap` cells away, hit-listed under the overlay's id |

The resolution per target, for an overlay that declares all five:

| Target                        | hover             | focusVisible | activate | longPress | contextMenu        |
| ----------------------------- | ----------------- | ------------ | -------- | --------- | ------------------ |
| Mouse (`mousePointer`)        | served            | served       | served   | dropped   | served             |
| Terminal with bare motion     | served            | served       | served   | dropped   | served             |
| Terminal without bare motion  | tap to pin        | served       | served   | dropped   | dropped            |
| Touch, no recognizer          | tap to pin        | served       | served   | dropped   | dropped            |
| Touch with a recognizer       | tap to pin        | served       | served   | served    | becomes long press |
| Static HTML (`staticPointer`) | served (`:hover`) | dropped      | served   | dropped   | dropped            |

`InputCapabilities.gestures` says a recognizer is wired. Only a host sets it:
the native and raylib arms do on Android when `RunConfig.touchGestures` is not
`none`.

## Dismissal

| Symbol                             | Meaning                                                                                                 |
| ---------------------------------- | ------------------------------------------------------------------------------------------------------- |
| `DismissReason`                    | The cause the router offers and, once accepted, the reason the closing overlay carries                  |
| `mandatory(r)`                     | `anchorGone` and `unplaceable`: they close whatever the policy says                                     |
| `DismissPolicy.of(rs...)`          | Which reasons an overlay honours; `passOutsidePress` says the dismissing press also reaches what it hit |
| `menuDismissal`                    | Request, outside press (spent), its trigger again, window deactivated, application                      |
| `hoverDismissal`                   | Request, hover exit, focus left, outside press (passed through), pointer left the window                |
| `dialogDismissal`                  | Request and application only                                                                            |
| `dismissal(policy, input)`         | The `DismissPlan`: `close`, the `reason`, and `passThrough`                                             |
| `DismissInput.openedThisFrame`     | Exempts a just-opened overlay from an outside press: its rect is one frame stale                        |
| `OutsidePress`                     | The two-phase outside test over its own `PressState`: press and release both outside fire it            |
| `closeRequestOf(key)`              | Escape or back, on the press only                                                                       |
| `anchorCause(v)`, `anchorHides(v)` | An anchor `gone` closes the overlay; one scrolled away hides it                                         |
| `placementCause(refused)`          | A placement no adjustment could fit (`OverlayRecord.refused`) is `unplaceable`                          |
| `detectable(cause, caps)`          | Whether a target can offer the cause at all: a terminal never sees the pointer leave its window         |
| `cascade(arena, id, into)`         | The overlay and every open overlay inside it, in arena order                                            |

The closing overlay's `OverlaySpec.reason` lands on its arena record next to
`closing`, so a recording reads the close back as a value. The gallery's
Overlays page shows the last reason under "the last click"; its test
`ui_gallery.pages.overlaysMenuCloseReasons` walks every close the page can
produce.
