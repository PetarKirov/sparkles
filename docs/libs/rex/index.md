# `sparkles:rex`

`sparkles:rex` is the Rex control and terminal data client used by
`sparkles:terminal`. It parses and canonicalizes server endpoints, speaks the
RFC 6455 WebSocket client protocol, drives the control connection and its
revision-64 session API, and decodes the binary terminal data stream with
Ghostty snapshots, resume bookkeeping and Rex APCs. Desktop workers use
`sparkles:event-horizon` for Unix sockets and TCP and `sparkles:tls-event-horizon`
for TLS. Android uses the framework's socket and TLS stack through JNI.

The [shared WebSocket client](../../specs/websocket/SPEC.md) is intended to
replace Rex's upgrade and framing code. Rex needs one upgraded connection per
stream, including connections to Unix sockets. Session state, tickets and
RESUME belong to Rex.

The protocol is specified in [Rex remote terminals](../../specs/terminal/rex.md).
`sparkles.rex.mock_server` is the in-process control/data server the tests use;
the [testing ledger](../../specs/terminal/testing.md) records the oracle and
verification scope.

## Documentation

- [Reference: public API](./reference/api.md)
- [Specification: Rex remote terminals](../../specs/terminal/rex.md)
- [Testing: oracles and evidence ledger](../../specs/terminal/testing.md)
