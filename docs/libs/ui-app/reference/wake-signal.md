# Wake signal

A window that shows nothing new sleeps. An application whose news comes from another
thread, such as a network client, wakes it with the host's `WakeSignal`:

```d
// Once, on the loop's thread.
client.wakes(host.wakeSignal);

// On the client's thread: put first, then raise.
updates.put(update);
signal.raise();

// In every frame: empty the queue.
foreach (u; updates.takeAll)
    apply(u);
```

| Member                          | Meaning                                                                         |
| ------------------------------- | ------------------------------------------------------------------------------- |
| `host.wakeSignal`               | The signal of this run, always the same one                                     |
| `raise()`                       | Makes a frame pass due. Any thread may call it; it allocates and waits for none |
| `isRaised`                      | Whether a pass is due that has not begun                                        |
| `isAttached`                    | Whether the loop notices a raise                                                |
| `wakes`                         | How often the loop's sleep was interrupted                                      |
| `attach`, `detach`, `beginPass` | For a loop that owns a host                                                     |
| `canSignal!Host` (compile time) | Whether the host has a signal                                                   |

The signal stays raised until a frame pass begins, and the pass lowers it before the
application's frame. So:

- a raise before the loop sleeps, while it sleeps or while the application empties its
  queue each leads to a later pass;
- any number of raises before a pass leads to one pass;
- a raise after the loop has ended does nothing, so the other thread may keep the signal
  as long as it likes.

## What each loop does

| Loop                        | After a raise                                                       |
| --------------------------- | ------------------------------------------------------------------- |
| Native window, also Android | Wakes at once                                                       |
| Terminal on the event loop  | Wakes at once                                                       |
| raylib window               | Runs at a fixed rate; its next pass takes the signal                |
| Blocking terminal fallback  | Does not notice: `isAttached` is false, so ask for `wakeIn` instead |
| Recording host (tests)      | The next scripted event's pass takes the signal                     |

A window that is hidden has its pass when it is shown again. Nothing wakes the loop for
it before that.

Use `host.wake()` from a fiber of the loop itself, and `host.wakeIn(duration)` for a
deadline.
