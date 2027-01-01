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

## Control connection — `sparkles.rex.control`

| Symbol                                                                                                        | Meaning                                                                                  |
| ------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------- |
| `rexApiRevision`, `rexMinApiRevision`                                                                         | The offered API revision (64) and minimum accepted revision (0)                          |
| `RexControlCore`                                                                                              | Pure state machine for HELLO/WELCOME, request ids, replies, events and sequence ordering |
| `RexControl.connect(endpoint, ...)`                                                                           | Opens `/api/control` with `rex.control.v1`, sends HELLO and accepts WELCOME              |
| `RexControl.request(method, args)`                                                                            | Sends a typed request, waits for its reply and queues interleaved events                 |
| `RexControl.sessionList()`, `sessionView(id)`                                                                 | Shared typed `session.list` and `session.view` requests and replies                      |
| `RexControl.pollEvents()`, `takeEvents()`, `close()`                                                          | Reads new text messages, drains queued events and closes the socket                      |
| `RexWelcome`, `RexReply`, `RexEvent`, `RexHelloOptions`                                                       | Parsed control protocol values; variable payloads are owned `JSONValue`s                 |
| `RexSessionViewChangedPayload`, `RexBlockClosedPayload`, `RexSessionDestroyedPayload`, `RexBlockEventPayload` | Typed event payloads decoded by `sparkles:wired`                                         |

## Terminal data stream — `sparkles.rex.data`

| Symbol                                                 | Meaning                                                                                       |
| ------------------------------------------------------ | --------------------------------------------------------------------------------------------- |
| `RexDataStream.connect(endpoint, ticket)`              | Opens `/api/data` with `rex.data.terminal.v1` and performs the binary HELLO/WELCOME handshake |
| `RexDataStream.resume(endpoint, token, offset, nonce)` | Reopens a dropped stream with RESUME and verifies the channel nonce                           |
| `RexDataStream.readChunk()`, `disconnect()`, `close()` | Reads a binary chunk, records resume state without a close frame, or closes                   |
| `SnapshotBuffer.push(chunk)`                           | Finds the `GHOSTSNP` snapshot's FINISH record across arbitrary chunk boundaries               |
| `RexApcParser.feed(chunk, sink)`                       | Splits nonce-matched Rex APCs from live VT output and decodes typed metadata                  |
| `RexApcMetadata`, `RexResizeApc`, `RexThemeApc`        | Owned APC metadata; `parseResizeApc`, `parseThemeApc`, `parseChildExitApc` read it            |
| `rexMaxDataChunk`, `rexSnapshotLimit`, `rexApcLimit`   | Framing limits: 64 KiB chunk, 128 MiB snapshot, 1 MiB APC                                     |

## Session views — `sparkles.rex.view`

`parseView`, `parseSessionList`, `parseAttach` and `parseBootstrap` decode
Rex's server-authoritative layout into `RexSessionView`, `RexWindow`,
`RexLayer`, `RexLayoutNode`, `RexSplit` and `RexLayerBlock` through
`sparkles:wired` typed records. `RexSessionListRequest`, `RexSessionViewRequest`,
`RexSessionAttachRequest`, `RexBootstrapRequest`, `RexDataConnectRequest` and
`RexDataConnectReply` hold the shared request and reply spellings. Unknown
fields are ignored; `RexLayerBlock.isTerminal` recognizes API-64 `ui` blocks and
older servers' `com.superlogical.terminal` creator.

## WebSocket and transports

Call `runRexWorker` on a background thread. Open, use and close the control
or data connection inside its delegate. On desktop the worker reuses the
current event-horizon scheduler or creates one for the duration of the call.
On Android it releases the thread's JNI attachment when the delegate returns.
Check the worker result for loop errors and the individual calls for Rex errors.

| Module                     | Symbols                                                                                                                                   |
| -------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------- |
| `sparkles.rex.websocket`   | `WebSocket.connect`, `sendText`, `sendBinary`, `recv`, `close`; `rexControlSubprotocol`, `rexTerminalSubprotocol`                         |
| `sparkles.rex.transport`   | `runRexWorker`, `connectEndpoint`, Android `AndroidSocketStream`                                                                          |
| `sparkles.rex.stream`      | `RexStream`, `MemoryStream`, `rexPollIntervalMs`                                                                                          |
| `sparkles.rex.errors`      | `RexResult`, `RexError`, `RexErrorKind`, `rexFail`                                                                                        |
| `sparkles.rex.json`        | `decodeWire`, `decodeWireView`, `encodeWire`, `ownJson`, `wireField`, `wireString`, `wireULong` over `sparkles:wired`                     |
| `sparkles.rex.mock_server` | `MockRexServer`: loopback control/data server with handshake, bootstrap, request recording, control/data drops and resume/reject behavior |
