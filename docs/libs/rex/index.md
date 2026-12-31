# `sparkles:rex`

`sparkles:rex` is the Rex control and terminal data client used by
`sparkles:terminal`. It parses and canonicalizes server endpoints, speaks the
RFC 6455 WebSocket client protocol, drives the control connection and its
revision-64 session API, and decodes the binary terminal data stream with
Ghostty snapshots, resume bookkeeping and Rex APCs. Desktop transports cover
Unix sockets, TCP and OpenSSL TLS; Android uses the framework's socket and TLS
stack through JNI.

The protocol is specified in [Rex remote terminals](../../specs/terminal/rex.md).
`sparkles.rex.mock_server` is the in-process control/data server the tests use;
the [testing ledger](../../specs/terminal/testing.md) records the oracle and
verification scope.

## Documentation

- [Reference: public API](./reference/api.md)
- [Specification: Rex remote terminals](../../specs/terminal/rex.md)
- [Testing: oracles and evidence ledger](../../specs/terminal/testing.md)
