# `sparkles:rex`

`sparkles:rex` is the Rex control and terminal data client used by
`sparkles:terminal`. It parses and canonicalizes server endpoints, drives the
control connection and its revision-64 session API, and decodes the binary
terminal data stream with Ghostty snapshots, resume bookkeeping and Rex APCs.

Its connections are WebSockets of
[`sparkles:websocket-event-horizon`](../../specs/websocket/SPEC.md), over Unix
sockets, TCP or TLS, on Linux, macOS and Android alike. All of them run on one
thread with one event loop, `RexLoop`, where each piece of work has a fiber of
its own. Waiting for a server therefore costs no thread, and nothing wakes up
to look for work.

The protocol is specified in [Rex remote terminals](../../specs/terminal/rex.md).
`sparkles.rex.mock_server` is the in-process control/data server the tests use;
the [testing ledger](../../specs/terminal/testing.md) records the oracle and
verification scope.

## Documentation

- [Reference: public API](./reference/api.md)
- [Specification: Rex remote terminals](../../specs/terminal/rex.md)
- [Testing: oracles and evidence ledger](../../specs/terminal/testing.md)
