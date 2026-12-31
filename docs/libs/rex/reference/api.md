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

| Symbol                                                  | Meaning                                                                                  |
| ------------------------------------------------------- | ---------------------------------------------------------------------------------------- |
| `rexApiRevision`, `rexMinApiRevision`                   | The offered API revision (64) and minimum accepted revision (0)                          |
| `RexControlCore`                                        | Pure state machine for HELLO/WELCOME, request ids, replies, events and sequence ordering |
| `RexControl.connect(endpoint, ...)`                     | Opens `/api/control` with `rex.control.v1`, sends HELLO and accepts WELCOME              |
| `RexControl.request(method, payload)`                   | Sends a request, waits for its matching reply and queues interleaved events              |
| `RexControl.pollEvents()`, `takeEvents()`, `close()`    | Reads new text messages, drains queued events and closes the socket                      |
| `RexWelcome`, `RexReply`, `RexEvent`, `RexHelloOptions` | Parsed control protocol values                                                           |

## Terminal data stream — `sparkles.rex.data`

| Symbol                                                 | Meaning                                                                                       |
| ------------------------------------------------------ | --------------------------------------------------------------------------------------------- |
| `RexDataStream.connect(endpoint, ticket)`              | Opens `/api/data` with `rex.data.terminal.v1` and performs the binary HELLO/WELCOME handshake |
| `RexDataStream.resume(endpoint, token, offset, nonce)` | Reopens a dropped stream with RESUME and verifies the channel nonce                           |
| `RexDataStream.readChunk()`, `disconnect()`, `close()` | Reads a binary chunk, records resume state without a close frame, or closes                   |
| `SnapshotBuffer.push(chunk)`                           | Finds the `GHOSTSNP` snapshot's FINISH record across arbitrary chunk boundaries               |
| `RexApcParser.feed(chunk, sink)`                       | Splits nonce-matched Rex APCs from live VT output                                             |
| `parseResizeApc`, `parseThemeApc`, `parseChildExitApc` | Typed Rex APC metadata                                                                        |
| `rexMaxDataChunk`, `rexSnapshotLimit`, `rexApcLimit`   | Framing limits: 64 KiB chunk, 128 MiB snapshot, 1 MiB APC                                     |

## Session views — `sparkles.rex.view`

`parseView`, `parseSessionList`, `parseAttach` and `parseBootstrap` decode
Rex's server-authoritative layout into `RexSessionView`, `RexWindow`,
`RexLayer`, `RexLayoutNode`, `RexSplit` and `RexLayerBlock`. Unknown fields are
ignored; `RexLayerBlock.isTerminal` recognizes API-64 `ui` blocks and older
servers' `com.superlogical.terminal` creator.

## WebSocket and transports

| Module                     | Symbols                                                                                                                                   |
| -------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------- |
| `sparkles.rex.websocket`   | `WebSocket.connect`, `sendText`, `sendBinary`, `recv`, `close`; `rexControlSubprotocol`, `rexTerminalSubprotocol`                         |
| `sparkles.rex.transport`   | `connectEndpoint`; desktop `PosixStream` and `TlsStream`; Android `AndroidSocketStream`; `rexThreadCleanup`                               |
| `sparkles.rex.stream`      | `RexStream`, `MemoryStream`, `rexPollIntervalMs`                                                                                          |
| `sparkles.rex.errors`      | `RexResult`, `RexError`, `RexErrorKind`, `rexFail`                                                                                        |
| `sparkles.rex.json`        | `parseJson`, `jsonField`, `jsonString`, `jsonBool`, `jsonStrings`, `jsonULong`                                                            |
| `sparkles.rex.mock_server` | `MockRexServer`: loopback control/data server with handshake, bootstrap, request recording, control/data drops and resume/reject behavior |
