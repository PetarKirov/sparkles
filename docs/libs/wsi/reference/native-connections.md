# Native connections

A graphics driver can use the window system's connection itself: Mesa's Wayland
code reads the shared display while it queries a surface, makes a swapchain,
acquires and presents. `NativeConnection` (`sparkles.wsi.connection`) is the
value that says which connection, and that its owner lends it now.

| Backend        | How to get one  | How it ends                              |
| -------------- | --------------- | ---------------------------------------- |
| Wayland        | `beginNativeIo` | `endNativeIo(borrow)`, or the WSI closes |
| AppKit         | `beginNativeIo` | `endNativeIo(borrow)`, or the WSI closes |
| X11            | `connection`    | the WSI closes                           |
| Win32, Android | `connection`    | the WSI closes                           |

All of them are called on the WSI's owner thread and need no window.

```d
auto borrow = wsi.beginNativeIo();
if (borrow.hasError)
    return report(borrow.error);
// … surface queries, swapchain creation, acquire and present, given borrow.value …
auto ended = wsi.endNativeIo(borrow.value);
```

Code written for every backend asks `requiresBorrow(backend)` whether there is a
borrow to make.

## The value

- `ready` tells whether the connection may be used now, by this thread. It waits
  for nothing, and may be asked at any time, also after the WSI is gone.
- `id` is the `ConnectionId`, which stays the answer once the value is not ready.
  `NativeHandles.connection` is the id of the connection a window belongs to;
  `readyFor(id)` asks both at once. Ids are never reused.
- A value may be copied. Every copy stops being ready together, and none becomes
  ready again: the next borrow is another value.
- Only a backend makes one. `NativeConnection.init` is never ready.
- A WSI that has begun to close makes none. Its `close` can run callbacks of yours,
  and one that asks for a value there gets `WsiErrorKind.closed`.

## Making a borrow can wait, and runs other callbacks

On Wayland the event loop has a read of the display outstanding, which has to end
before a driver may read. `beginNativeIo` cancels it and drives the loop until the
kernel confirms that. This has no deadline, and callbacks of other operations that
complete meanwhile run inside the call. So:

- Do not call it from a completion callback.
- A callback that runs inside it is refused a second borrow, a `close`, and every
  command that touches the display, with `WsiErrorKind.reentrant`.
- A callback that runs inside it must not destroy the WSI: the call still uses it. This
  is an assertion failure.
- A callback that calls `EventLoop.stop` does not end the wait early. The borrow is
  made, and the stop is there for the next run of the loop.

AppKit has nothing to prepare: the pair neither waits nor runs a callback.

## Ending it

`endNativeIo` ends the borrow even when it fails to start the loop's read of the
display again. The error then says that the loop does not read the display; the next
window command, or the next pair of these calls, tries again. Given a value that is
not the borrow that is out, it changes nothing and fails with `invalidArgument`.

End the borrow before waiting for anything: while the display is lent nobody reads
the events of its windows.
