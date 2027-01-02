# `sparkles:rex` reference

Every fallible operation returns `RexResult!T`, an `Expected` whose error is a
`RexError` with a `RexErrorKind` and a user-facing message. Server API errors
also carry the server's code and status. The public surface is re-exported by
`sparkles.rex`.

## Endpoints — `sparkles.rex.endpoint`

| Symbol                                    | Meaning                                                                                                       |
| ----------------------------------------- | ------------------------------------------------------------------------------------------------------------- |
| `RexEndpoint.parse(address)`              | Parses and canonicalizes a `unix://`, `ws://`, `wss://`, `http://`, `https://`, `tcp://` or `ssh://` endpoint |
| `RexEndpoint.discover()`                  | Finds the default local endpoint from `REX_SERVER` or the platform runtime directory                          |
| `RexEndpoint.wsUrl(path)`, `hostHeader()` | The WebSocket URL and HTTP `Host` header for an endpoint                                                      |
| `RexScheme`                               | `unix`, `tcp`, `tls` or `ssh`                                                                                 |

## The loop — `sparkles.rex.loop`

`RexLoop.common` is the process's one thread for Rex. Give it work from any
thread: the delegate runs in a fiber of the loop and receives the client that
opens connections. Connections are used only in the fibers of the task that
opened them.

```d
auto task = RexLoop.common.start((ref RexClient client) {
    auto control = RexControl.connect(client, endpoint, "my-app", "1.0");
    if (control.hasError)
        return;
    scope (exit)
        control.value.close();
    auto sessions = control.value.sessionList();
    // …
}, (RexError why) { /* the loop itself could not run */ });
// …
task.cancel(); // from any thread; returns at once
```

| Symbol                                   | Meaning                                                                                                  |
| ---------------------------------------- | -------------------------------------------------------------------------------------------------------- |
| `RexLoop.common()`                       | The loop of the process, started at the first call                                                       |
| `RexLoop.start(work, failed)`            | Runs the work as a task and returns it; `failed` is called when the loop or the work fails               |
| `RexLoop.run(work)`                      | The same, and waits; it rethrows what the work throws. For tests and command-line programs               |
| `RexLoop.finish(atMost)`                 | Ends the loop and its thread. Tasks that still run after this time are cancelled, and it returns `false` |
| `RexTask.cancel()`, `wait(atMost)`       | Ends the task at its next wait; waits for its end                                                        |
| `RexClient`                              | The HTTP client that opens a task's connections                                                          |
| `inScope(sched, work)`                   | Structured concurrency inside a task: returns when every fiber spawned in the scope has ended            |
| `openSocket`, `closeSocket`, `RexSocket` | In `sparkles.rex.socket`: one WebSocket to an endpoint, and a goodbye of at most 300 ms                  |

## Control connection — `sparkles.rex.control`

| Symbol                                                                                                                                    | Meaning                                                                                                                                                                                  |
| ----------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `rexApiRevision`, `rexMinApiRevision`                                                                                                     | The offered API revision (64) and minimum accepted revision (0)                                                                                                                          |
| `RexControlCore`                                                                                                                          | Pure state machine for HELLO/WELCOME, request ids, replies, events and sequence ordering                                                                                                 |
| `RexControl.connect(client, endpoint, ...)`                                                                                               | Opens `/api/control` with `rex.control.v1`, sends HELLO and accepts WELCOME                                                                                                              |
| `RexControl.request(method, args)`                                                                                                        | Sends a typed request and waits for its reply. Other fibers can send theirs meanwhile                                                                                                    |
| `RexControl.post(method, args)`                                                                                                           | Sends a request in order and does not wait for its reply; waits only while `rexMaxPosted` (64) are unanswered. That for `timeoutMs` ends the connection. `onRefused` learns of a refusal |
| `RexControl.sessionList()`, `sessionView(id)`                                                                                             | Shared typed `session.list` and `session.view` requests and replies                                                                                                                      |
| `RexControl.nextEvents(until)`, `hasEnded`, `close()`                                                                                     | Waits for events until a time; tells whether the connection has ended; says goodbye and closes                                                                                           |
| `RexWelcome`, `RexReply`, `RexEvent`, `RexHelloOptions`                                                                                   | Parsed control protocol values; variable payloads are owned `JSONValue`s                                                                                                                 |
| `RexSessionViewChangedPayload`, `RexBlockClosedPayload`, `RexSessionDestroyedPayload`, `RexSessionCreatedPayload`, `RexBlockEventPayload` | Typed event payloads decoded by `sparkles:wired`                                                                                                                                         |

## Terminal data stream — `sparkles.rex.data`

| Symbol                                                         | Meaning                                                                                                                                              |
| -------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| `RexDataStream.connect(client, endpoint, ticket)`              | Opens `/api/data` with `rex.data.terminal.v1` and performs the binary HELLO/WELCOME handshake                                                        |
| `RexDataStream.resume(client, endpoint, token, offset, nonce)` | Reopens a dropped stream with RESUME and verifies the channel nonce                                                                                  |
| `RexDataStream.readChunk()`, `disconnect()`, `close()`         | Waits for a binary chunk, which is valid until the next call; ends without a goodbye, so that the stream can be resumed; or says goodbye and closes  |
| `SnapshotBuffer.push(chunk)`                                   | Finds the `GHOSTSNP` snapshot's FINISH record across arbitrary chunk boundaries                                                                      |
| `RexApcParser.feed(chunk, sink)`                               | Splits nonce-matched Rex APCs from live VT output and decodes typed metadata                                                                         |
| `RexApcMetadata`, `RexResizeApc`, `RexThemeApc`                | Owned APC metadata; `parseResizeApc`, `parseThemeApc`, `parseChildExitApc` read it; `parseRexColor` and `parseRexPaletteEntry` read a theme's colors |
| `rexMaxDataChunk`, `rexSnapshotLimit`, `rexApcLimit`           | Framing limits: 64 KiB chunk, 128 MiB snapshot, 1 MiB APC                                                                                            |

## Session views — `sparkles.rex.view`

`parseView`, `parseSessionList`, `parseAttach` and `parseBootstrap` decode
Rex's server-authoritative layout into `RexSessionView`, `RexWindow`,
`RexLayer`, `RexLayoutNode`, `RexSplit` and `RexLayerBlock` through
`sparkles:wired` typed records. `RexSessionListRequest`, `RexSessionViewRequest`,
`RexSessionAttachRequest`, `RexBootstrapRequest`, `RexDataConnectRequest` and
`RexDataConnectReply` hold the shared request and reply spellings. Unknown
fields are ignored; `RexLayerBlock.isTerminal` recognizes API-64 `ui` blocks and
older servers' `com.superlogical.terminal` creator.

## Errors, JSON and the test server

| Module                     | Symbols                                                                                                                                                                                                                         |
| -------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `sparkles.rex.errors`      | `RexResult`, `RexError`, `RexErrorKind`, `rexFail`. The kind `cancelled` means that the task was cancelled, and is no fault to report                                                                                           |
| `sparkles.rex.json`        | `mayBeAbsent` (a field that the server leaves out or sends as `null`), `decodeWire`, `decodeWireView`, `encodeWire`, `ownJson`, `wireField`, `wireString`, `wireULong` over `sparkles:wired`                                    |
| `sparkles.rex.mock_server` | `MockRexServer`: loopback control/data server with handshake, bootstrap, request recording, control/data drops, resume/reject behavior, withheld replies and a control connection that stops reading                            |
| `sparkles.rex.live_server` | For tests only: `LiveRexServer`, a real server in a private directory, and `RexRelay`, which carries TCP and TLS to it and breaks connections on request ([how to run](../../../specs/terminal/testing.md#the-live-rex-server)) |
