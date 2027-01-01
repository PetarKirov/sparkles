/**
WebSocket (RFC 6455) as a protocol, without I/O: the rules of the handshake, and
an engine that takes bytes and returns bytes. `docs/specs/websocket/SPEC.md` is
its contract.
*/
module sparkles.websocket;

public import sparkles.base.memory_source : MemorySource;
public import sparkles.websocket.engine;
public import sparkles.websocket.errors;
public import sparkles.websocket.handshake;
