/// Rex's WebSockets: how they are opened, and what their failures mean to Rex.
module sparkles.rex.socket;

import core.lifetime : move;
import core.time : Duration, msecs;
import std.conv : text;

import sparkles.event_horizon.errors : ErrorKind;
import sparkles.event_horizon.scope_ : checkCancellation, withDeadline, withGrace;
import sparkles.http.errors : HttpErrorKind;
import sparkles.websocket.client : connectWebSocket, WebSocket, WebSocketError, WebSocketOptions, WsCode, WsErrorKind;
import sparkles.websocket.engine : WsRole;

import sparkles.rex.endpoint : RexEndpoint, RexScheme;
import sparkles.rex.errors : RexError, RexErrorKind;
import sparkles.rex.loop : RexClient;
import sparkles.rex.ssh : forwardedSocket;

/// The control protocol's subprotocol name.
enum string rexControlSubprotocol = "rex.control.v1";
/// The terminal data subprotocol name.
enum string rexTerminalSubprotocol = "rex.data.terminal.v1";

/// A connection to a Rex server.
alias RexSocket = WebSocket!(WsRole.client, RexClient);

/// How long a side that closes waits for the other.
private enum Duration goodbyeTime = 300.msecs;

/// Opens `path` of the server at `endpoint` with `subprotocol`. Returns what is wrong,
/// or `RexError.init`.
RexError openSocket(ref RexClient client, const ref RexEndpoint endpoint, string path, string subprotocol,
    ref RexSocket socket) @system
{
    const(char[])[1] protocols = [subprotocol];
    WebSocketOptions options = {protocols: protocols[]};
    if (endpoint.scheme == RexScheme.unix)
        options.unixSocket = endpoint.socketPath;
    else if (endpoint.scheme == RexScheme.ssh)
    {
        // `RexControl.connect` has made the SSH connection.
        options.unixSocket = forwardedSocket(endpoint);
        if (!options.unixSocket.length)
            return RexError(RexErrorKind.transport, "the SSH connection has ended");
    }
    auto made = connectWebSocket(client, endpoint.wsUrl(path), options);
    if (made.hasError)
        return rexErrorOf(made.error);
    socket = move(made.value);
    return RexError.init;
}

/// Says goodbye, also for a fiber that was cancelled, and drops the connection.
void closeSocket(ref RexClient client, ref RexSocket socket) @system
{
    cast(void) withGrace!((ref sc) { cast(void) socket.close(); })(client.executor, goodbyeTime);
}

/// Runs `operation` for at most `time`. False when it was cut short, which a cancelled
/// caller sees too.
bool within(ref RexClient client, Duration time, scope void delegate() operation) @system
{
    bool isComplete;
    auto outcome = withDeadline!((ref sc) {
        operation();
        isComplete = !checkCancellation(client.executor).hasError;
    })(client.executor, time);
    if (outcome.hasError && outcome.error.defect !is null)
        throw outcome.error.defect;
    return isComplete;
}

/// What a failure of a WebSocket is to Rex.
RexError rexErrorOf(in WebSocketError error) @safe
{
    final switch (error.kind)
    {
        case WsErrorKind.none:
            return RexError.init;
        case WsErrorKind.invalidCall:
            return RexError(RexErrorKind.invalidEndpoint, text(error));
        case WsErrorKind.refused:
            return RexError(RexErrorKind.protocol,
                text("the server answered with status ", error.status, " and not with a WebSocket"));
        case WsErrorKind.badAnswer:
            return RexError(RexErrorKind.protocol, text(error));
        case WsErrorKind.failed:
            return RexError(error.code == WsCode.messageTooBig ? RexErrorKind.tooLarge : RexErrorKind.protocol,
                text(error));
        case WsErrorKind.closed:
            return RexError(RexErrorKind.closed,
                text("the server closed the connection (", cast(uint) error.code, ")"));
        case WsErrorKind.cancelled:
            return RexError(RexErrorKind.cancelled, "the operation was given up");
        case WsErrorKind.truncated:
        case WsErrorKind.outOfMemory:
            return RexError(RexErrorKind.transport, text(error));
        case WsErrorKind.noConnection:
            break;
    }
    const message = error.cause.kind == HttpErrorKind.none ? text(error.ws) : text(error.cause);
    if (error.cause.kind == HttpErrorKind.cancelled)
        return RexError(RexErrorKind.cancelled, message);
    return RexError(error.cause.kind == HttpErrorKind.timeout || error.cause.io.kind == ErrorKind.timedOut
        ? RexErrorKind.timeout : RexErrorKind.transport, message);
}

version (Posix)
{
    @("rex.socket.reachesAUnixSocketAndExplainsARefusal")
    @system unittest
    {
        import std.file : tempDir;
        import std.path : buildPath;
        import std.process : thisProcessID;

        import sparkles.event_horizon.address : unixSocket;
        import sparkles.event_horizon.socket : RingNet;

        import sparkles.rex.loop : RexLoop;
        import sparkles.test_runner.skip : skipTest;

        const path = buildPath(tempDir, text("rex-", thisProcessID, ".sock"));
        RexLoop.common.run((ref client) {
            auto net = RingNet(&client.executor());
            auto listener = net.listen(unixSocket(path).value);
            if (listener.hasError)
            {
                version (Android)
                    skipTest("the shell's user may not create socket files");
                assert(false, listener.error.context);
            }
            string head;
            void serve()
            {
                auto peer = listener.value.accept();
                ubyte[1024] room;
                auto got = peer.value.recvInto(room[]);
                head = cast(string) room[0 .. got.value].idup;
                cast(void) peer.value.sendAll(
                    cast(const(ubyte)[]) "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n");
            }

            assert(client.lifetime.trySpawn(&serve));
            auto endpoint = RexEndpoint.parse(path).value;
            RexSocket socket;
            const why = openSocket(client, endpoint, "/api/control", rexControlSubprotocol, socket);
            assert(why.kind == RexErrorKind.protocol, why.toString);
            assert(why.message == "the server answered with status 404 and not with a WebSocket", why.message);

            import std.algorithm.searching : canFind, startsWith;

            assert(head.startsWith("GET /api/control HTTP/1.1\r\n"), head);
            assert(head.canFind("Host: localhost\r\n") && head.canFind("rex.control.v1"), head);
        });
    }
}
