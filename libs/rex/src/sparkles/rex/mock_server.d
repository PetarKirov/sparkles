/**
A small in-process mock Rex control/data server for tests (`TRX`). It speaks
the control handshake, bootstrap and request/response subset and a terminal
data connection with snapshot/resume/reject behaviour.
 */
module sparkles.rex.mock_server;

import core.atomic : atomicOp, atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : MonoTime, msecs;
import std.base64 : Base64URLNoPadding;
import std.conv : to;
import std.json : JSONType, JSONValue, parseJSON;
import std.socket : InternetAddress, Socket, SocketOption, SocketOptionLevel, SocketSet,
    SocketShutdown, TcpSocket;
import std.array : replace;
import std.string : indexOf, strip, toLower;

import sparkles.base.sync.mutex : Mutex;

// The mock server parses with std.json and keeps its own field readers, so a
// shared Wired encoder mistake cannot make both sides of a fixture agree.
private JSONValue mockField(JSONValue v, string key) @safe
{
    if (v.type != JSONType.object)
        return JSONValue.init;
    auto p = key in v;
    return p is null ? JSONValue.init : *p;
}

private string acceptKey(string key) @safe
{
    import std.base64 : Base64;
    import std.digest.sha : sha1Of;

    return Base64.encode(sha1Of(key ~ "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")[]).idup;
}

private string mockString(JSONValue v, string key) @safe
{
    auto f = mockField(v, key);
    return f.type == JSONType.string ? f.str : null;
}

/// An answer that a test may change, and what the server sends around it.
struct MockReply
{
    string[] before;  /// Messages sent first, such as `mockEvent`'s.
    JSONValue payload; ///
    ulong seq;        /// The last event before the request.
    string errorCode; /// Refuses the request, when it is set.
    string[] after;   /// Messages sent behind the answer.
    bool isWithheld;  /// Sends no answer.
}

/// An event's message. One of a session comes inside a `session_event`.
string mockEvent(ulong seq, string type, string payload = "{}", string session = null) @safe
{
    const inner = `{"type":"` ~ type ~ `","payload":` ~ payload ~ "}";
    return `{"type":"event","seq":` ~ seq.to!string ~ `,"payload":` ~ (session.length
        ? `{"type":"session_event","payload":{"session_id":"` ~ session ~ `","event":` ~ inner ~ "}}"
        : inner) ~ "}";
}

/// A mock Rex server on an ephemeral loopback TCP port.
final class MockRexServer
{
    /// `tcp://127.0.0.1:<port>`, or the Unix socket, for a `RexEndpoint.parse`.
    string endpoint;
    /// Whether the bootstrap view contains a terminal block (`block:1`).
    bool withBlock;
    /// Whether a data RESUME is accepted; false rejects it so a fresh ticket is used.
    bool resumeAccepted = true;
    /// How many upcoming `data.connect` requests return an API error.
    int dataConnectFailures;
    /// When true, the control handshake answers with a wrong protocol.
    bool badControlWelcome;
    /// Sends a binary message ahead of the normal text WELCOME.
    bool binaryBeforeWelcome;
    /// When true, `session.list` streams events instead of answering.
    bool stallListWithEvents;
    /// When true, keys and pastes are recorded and not answered.
    bool withholdInputReplies;
    /// Changes the answers. It is called on the connection's thread; set it before a client connects.
    void delegate(string method, JSONValue payload, ref MockReply) @system script;
    /// How many upcoming fresh data handshakes are rejected after ticket issuance.
    int dataHandshakeFailures;

    private Socket listener;
    private Thread acceptThread;
    private shared int stopping;
    private shared bool controlStalls;
    private shared bool connectionsHeld;
    private Mutex lock;
    private Socket[] sockets;
    private Socket controlSocket;
    private Socket[] dataSockets;
    private string[] records, tokens;
    private int controlCount, dataCount, resumes, rejects;
    private MonoTime[] dataConnects;

    /// Listens at `socketPath` if there is one.
    this(bool withBlock = false, string socketPath = null) @system
    {
        this.withBlock = withBlock;
        if (socketPath.length)
            version (Posix)
            {
                import std.socket : AddressFamily, SocketType, UnixAddress;

                listener = new Socket(AddressFamily.UNIX, SocketType.STREAM);
                listener.bind(new UnixAddress(socketPath));
                endpoint = "unix://" ~ socketPath;
            }
            else
                assert(false, "no Unix sockets here");
        else
        {
            listener = new TcpSocket;
            listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
            listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
            endpoint = "tcp://127.0.0.1:" ~ (cast(InternetAddress) listener.localAddress).port.to!string;
        }
        listener.listen(16);
        acceptThread = new Thread(&acceptLoop);
        acceptThread.isDaemon = true;
        acceptThread.start();
    }

    /// Stops accepting and closes every client connection.
    void stop() @system
    {
        if (atomicLoad(stopping) != 0)
            return;
        atomicStore(stopping, 1);
        try { listener.close(); } catch (Exception) {}
        Socket[] all;
        {
            auto g = lock.guard();
            all = sockets.dup;
            sockets = null;
            controlSocket = null;
            dataSockets = null;
        }
        foreach (s; all)
            closeSocket(s);
        if (acceptThread !is null)
        {
            acceptThread.join(false);
            acceptThread = null;
        }
    }

    /// While `stalls`, nothing is read from the control connections.
    void stallControl(bool stalls) @system => atomicStore(controlStalls, stalls);

    /// While `held`, a new connection waits and is not accepted.
    void holdConnections(bool held) @system => atomicStore(connectionsHeld, held);

    /// Sends live output on every data connection.
    void sendData(string bytes) @system
    {
        Socket[] ds;
        {
            auto g = lock.guard();
            ds = dataSockets.dup;
        }
        foreach (s; ds)
            sendDataChunk(s, cast(const(ubyte)[]) bytes);
    }

    /// Drops the current control connection so the client reconnects.
    void dropControl() @system
    {
        Socket s;
        {
            auto g = lock.guard();
            s = controlSocket;
            controlSocket = null;
        }
        if (s !is null)
            closeSocket(s);
    }

    /// Drops every live data connection, leaving control healthy.
    void dropDataConnections() @system
    {
        Socket[] ds;
        {
            auto g = lock.guard();
            ds = dataSockets.dup;
            dataSockets = null;
        }
        foreach (s; ds)
            closeSocket(s);
    }

    /// Request records as `method payload` strings.
    string[] requestRecords() @system
    {
        auto g = lock.guard();
        return records.dup;
    }

    /// The reconnect token of each HELLO, null without one. The server gives the
    /// token `reconnect-1` with its first WELCOME, `reconnect-2` with its second.
    string[] reconnectTokens() @system
    {
        auto g = lock.guard();
        return tokens.dup;
    }

    /// Sends a message on the current control connection.
    void sendControl(string message) @system
    {
        auto g = lock.guard();
        if (controlSocket !is null)
            sendText(controlSocket, message);
    }

    void clearRequests() @system
    {
        auto g = lock.guard();
        records = null;
    }

    int controlConnectionCount() @system
    {
        auto g = lock.guard();
        return controlCount;
    }

    int dataConnectionCount() @system
    {
        auto g = lock.guard();
        return dataCount;
    }

    int resumeCount() @system
    {
        auto g = lock.guard();
        return resumes;
    }

    int rejectCount() @system
    {
        auto g = lock.guard();
        return rejects;
    }

    int dataConnectCount() @system
    {
        auto g = lock.guard();
        return cast(int) dataConnects.length;
    }

    /// When each `data.connect` request so far came.
    MonoTime[] dataConnectTimes() @system
    {
        auto g = lock.guard();
        return dataConnects.dup;
    }

    bool waitForControl(int count, int timeoutMs = 2000) @system
    {
        const deadline = MonoTime.currTime + timeoutMs.msecs;
        while (MonoTime.currTime < deadline)
        {
            if (controlConnectionCount() >= count)
                return true;
            Thread.sleep(10.msecs);
        }
        return controlConnectionCount() >= count;
    }

    bool waitForData(int count, int timeoutMs = 2000) @system
    {
        const deadline = MonoTime.currTime + timeoutMs.msecs;
        while (MonoTime.currTime < deadline)
        {
            if (dataConnectionCount() >= count)
                return true;
            Thread.sleep(10.msecs);
        }
        return dataConnectionCount() >= count;
    }

    private void acceptLoop() @system
    {
        while (atomicLoad(stopping) == 0)
        {
            try
            {
                auto set = new SocketSet;
                set.add(listener);
                if (Socket.select(set, null, null, 50.msecs) <= 0)
                    continue;
                while (atomicLoad(connectionsHeld) && atomicLoad(stopping) == 0)
                    Thread.sleep(1.msecs);
                if (atomicLoad(stopping) != 0)
                    break;
                auto conn = listener.accept();
                {
                    auto g = lock.guard();
                    sockets ~= conn;
                }
                serve(conn);
            }
            catch (Exception)
            {
                if (atomicLoad(stopping) != 0)
                    break;
            }
        }
    }

    // A function of its own, because closures in a loop would share one `conn`.
    private void serve(Socket conn) @system
    {
        auto t = new Thread(() { handleConnection(conn); });
        t.isDaemon = true;
        t.start();
    }

    private void handleConnection(Socket conn) @system
    {
        scope (exit) closeSocket(conn);
        try
        {
            const head = readHttpHead(conn);
            string path;
            string[string] headers;
            parseHttpHead(head, path, headers);
            string key, proto;
            if (auto p = "sec-websocket-key" in headers)
                key = *p;
            if (auto p = "sec-websocket-protocol" in headers)
                proto = *p;
            string response = "HTTP/1.1 101 Switching Protocols\r\n"
                ~ "Upgrade: websocket\r\nConnection: Upgrade\r\n"
                ~ "Sec-WebSocket-Accept: " ~ acceptKey(key) ~ "\r\n";
            if (proto.length)
                response ~= "Sec-WebSocket-Protocol: " ~ proto ~ "\r\n";
            response ~= "\r\n";
            sendAll(conn, cast(const(ubyte)[]) response);
            if (path == "/api/control")
                handleControl(conn);
            else if (path == "/api/data")
                handleData(conn);
        }
        catch (Exception)
        {
        }
    }

    private void handleControl(Socket conn) @system
    {
        int count;
        {
            auto g = lock.guard();
            count = ++controlCount;
            controlSocket = conn;
        }
        string welcome = badControlWelcome
            ? `{"type":"welcome","protocol":"wrong","api_revision":64,"api_server_revision":64,"api_min_revision":0,"limits":{"max_message_bytes":1048576},"client":{"id":"client:1","reconnect_token":"reconnect","resumed":false},"features":[]}`
            : `{"type":"welcome","protocol":"rex.control.v1","api_revision":64,"api_server_revision":64,"api_min_revision":0,"limits":{"max_message_bytes":1048576},"client":{"id":"client:1","reconnect_token":"reconnect","resumed":false},"features":[]}`;
        welcome = welcome.replace(`"reconnect"`, `"reconnect-` ~ count.to!string ~ `"`);
        if (binaryBeforeWelcome)
            sendFrame(conn, 0x2, [cast(ubyte) 1]);
        sendText(conn, welcome);
        WsFrame frame;
        ubyte[] message; // the pieces so far
        for (;;)
        {
            while (atomicLoad(controlStalls) && atomicLoad(stopping) == 0)
                Thread.sleep(1.msecs);
            if (!readFrame(conn, frame) || frame.opcode == 0x8)
                break;
            if (frame.opcode == 0x9)
            {
                sendFrame(conn, 0xa, frame.payload);
                continue;
            }
            if (frame.opcode != 0x1 && frame.opcode != 0x0)
                continue;
            message ~= frame.payload;
            if (!frame.fin)
                continue;
            handleControlText(conn, cast(string) message);
            message = null;
        }
        {
            auto g = lock.guard();
            if (controlSocket is conn)
                controlSocket = null;
        }
    }

    private void handleControlText(Socket conn, string text) @system
    {
        JSONValue root;
        try
            root = parseJSON(text);
        catch (Exception)
            return;
        if (mockString(root, "type") == "hello")
        {
            auto g = lock.guard();
            tokens ~= mockString(root, "reconnect_token");
        }
        if (mockString(root, "type") != "request")
            return;
        const id = mockString(root, "id");
        const method = mockString(root, "method");
        if (method == "test.pingBurst")
        {
            foreach (i; 0 .. 24)
            {
                sendFrame(conn, 0x9, null);
                Thread.sleep(25.msecs);
            }
        }
        if (method == "test.lateEvent")
        {
            Thread.sleep(60.msecs);
            sendText(conn, `{"type":"event","seq":5,"payload":{"type":"session_view_changed","payload":{"session_id":"s1","revision":2}}}`);
        }
        auto payload = mockField(root, "payload");
        bool failConnect = false;
        {
            auto g = lock.guard();
            records ~= method ~ " " ~ payload.toString();
            if (method == "data.connect")
            {
                dataConnects ~= MonoTime.currTime;
                if (dataConnectFailures > 0)
                {
                    dataConnectFailures--;
                    failConnect = true;
                }
            }
        }
        if (method == "block.event" && withholdInputReplies)
            return;
        if (method == "session.list" && stallListWithEvents)
        {
            foreach (i; 0 .. 60)
            {
                Thread.sleep(50.msecs);
                sendText(conn, `{"type":"event","seq":` ~ i.to!string
                    ~ `,"payload":{"type":"future_event","payload":{"session_id":"s1"}}}`);
            }
            return;
        }
        JSONValue reply = JSONValue.emptyObject;
        reply["type"] = JSONValue("response");
        reply["id"] = JSONValue(id);
        reply["seq"] = JSONValue(0);
        if (failConnect)
        {
            JSONValue error = JSONValue.emptyObject;
            error["code"] = JSONValue("conflict");
            error["message"] = JSONValue("try again");
            error["status"] = JSONValue(409);
            reply["error"] = error;
        }
        else
        {
            MockReply made = {payload: methodReply(method, payload)};
            if (script !is null)
                script(method, payload, made);
            foreach (message; made.before)
                sendText(conn, message);
            reply["seq"] = JSONValue(made.seq);
            if (made.errorCode.length)
                reply["error"] = JSONValue(["code": JSONValue(made.errorCode),
                    "message": JSONValue("the script says so"), "status": JSONValue(404)]);
            else
                reply["payload"] = made.payload;
            if (!made.isWithheld)
                sendText(conn, reply.toString());
            foreach (message; made.after)
                sendText(conn, message);
            return;
        }
        sendText(conn, reply.toString());
    }

    private JSONValue methodReply(string method, JSONValue payload) @system
    {
        switch (method)
        {
            case "session.bootstrap":
                return parseJSON(`{"client_id":"client:1","attach_all":{"sessions":[{"session_id":"s1","label":"one"}]},"selected_session":{"session":{"session_id":"s1","label":"one"},"view":` ~ viewJson() ~ `}}`);
            case "session.view":
                return parseJSON(viewJson());
            case "session.list":
                return parseJSON(`{"sessions":[{"session_id":"s1","label":"one"}]}`);
            case "session.attach":
                return parseJSON(`{"client_id":"client:1","view":` ~ viewJson() ~ `}`);
            case "session.create":
                return parseJSON(`{"session_id":"s1"}`);
            case "data.connect":
            {
                ubyte[16] ticket;
                foreach (ref b; ticket)
                    b = 0x11;
                const encoded = Base64URLNoPadding.encode(ticket[]).idup;
                return parseJSON(`{"ticket":"` ~ encoded ~ `"}`);
            }
            default:
                return JSONValue.emptyObject;
        }
    }

    private string viewJson() const @system
    {
        if (!withBlock)
            return `{"revision":1,"session_id":"s1","label":"one","active_window_id":"w1","windows":[]}`;
        return `{"revision":1,"session_id":"s1","label":"one","active_window_id":"w1","windows":[{"window_id":"w1","label":"shell","focused_block_id":"block:1","layers":[{"layer_id":"l1","kind":"tiled","bounds":[0,0,1,1],"layout":{"rect":[0,0,1,1],"block_id":"block:1"},"blocks":[{"block_id":"block:1","label":"zsh","creator_name":"com.superlogical.terminal","flavor":"com.superlogical.terminal.shell","ui":["terminal"]}]}]}]}`;
    }

    private void handleData(Socket conn) @system
    {
        {
            auto g = lock.guard();
            dataCount++;
            dataSockets ~= conn;
        }
        WsFrame frame;
        if (!readFrame(conn, frame) || frame.payload.length == 0)
            return;
        const kind = frame.payload[0];
        if (kind == 1)
        {
            bool rejectHandshake = false;
            {
                auto g = lock.guard();
                if (dataHandshakeFailures > 0)
                {
                    dataHandshakeFailures--;
                    rejectHandshake = true;
                }
            }
            if (rejectHandshake)
            {
                ubyte[2] reject = [0x82, 0x02];
                sendFrame(conn, 0x2, reject[]);
                return;
            }
            sendDataWelcome(conn, dataNonce);
            sendDataChunk(conn, snapshotChunk());
        }
        else if (kind == 2)
        {
            bool accepted = resumeAccepted;
            {
                auto g = lock.guard();
                if (accepted)
                    resumes++;
                else
                    rejects++;
            }
            if (!accepted)
            {
                ubyte[2] reject = [0x82, 0x01];
                sendFrame(conn, 0x2, reject[]);
                return;
            }
            sendDataWelcome(conn, dataNonce);
            sendDataChunk(conn, cast(const(ubyte)[]) "after-resume");
        }
        else
            return;
        while (readFrame(conn, frame))
        {
            if (frame.opcode == 0x8)
                break;
            if (frame.opcode == 0x9)
                sendFrame(conn, 0xa, frame.payload);
        }
    }

    private enum ulong dataNonce = 0x0102030405060708UL;

    private void sendDataWelcome(Socket conn, ulong nonce) @system
    {
        ubyte[32] w;
        w[0] = 0x81;
        foreach (i; 0 .. 16)
            w[1 + i] = cast(ubyte)(0xa0 + i);
        w[17 .. 20] = 0;
        uint retention = 60000;
        foreach (i; 0 .. 4)
            w[20 + i] = cast(ubyte)(retention >> (8 * i));
        foreach (i; 0 .. 8)
            w[24 + i] = cast(ubyte)(nonce >> (8 * i));
        sendFrame(conn, 0x2, w[]);
    }

    private void sendDataChunk(Socket conn, const(ubyte)[] data) @system
    {
        sendFrame(conn, 0x2, data);
    }

    private static ubyte[] snapshotChunk() @system
    {
        ubyte[] chunk;
        chunk ~= cast(const(ubyte)[]) "GHOSTSNP\x01\x00";
        chunk ~= [6, 0, 0, 0, 0, 0, 0, 0, 0, 0];
        return chunk;
    }

    private void sendText(Socket conn, string text) @system
    {
        sendFrame(conn, 0x1, cast(const(ubyte)[]) text);
    }

    private static void sendFrame(Socket conn, ubyte opcode, const(ubyte)[] payload,
        bool fin = true) @system
    {
        ubyte[] frame;
        frame ~= cast(ubyte)((fin ? 0x80 : 0) | opcode);
        if (payload.length <= 125)
            frame ~= cast(ubyte) payload.length;
        else if (payload.length <= 65535)
        {
            frame ~= 126;
            frame ~= cast(ubyte)(payload.length >> 8);
            frame ~= cast(ubyte) payload.length;
        }
        else
        {
            frame ~= 127;
            foreach (shift; [56, 48, 40, 32, 24, 16, 8, 0])
                frame ~= cast(ubyte)(payload.length >> shift);
        }
        frame ~= payload;
        sendAll(conn, frame);
    }

    private struct WsFrame
    {
        ubyte opcode;
        bool fin;
        ubyte[] payload;
    }

    private static bool readFrame(Socket conn, out WsFrame frame) @system
    {
        ubyte[2] hdr;
        if (!recvExact(conn, hdr[]))
            return false;
        frame.fin = (hdr[0] & 0x80) != 0;
        frame.opcode = hdr[0] & 0x0f;
        const masked = (hdr[1] & 0x80) != 0;
        ulong len = hdr[1] & 0x7f;
        if (len == 126)
        {
            ubyte[2] b;
            if (!recvExact(conn, b[]))
                return false;
            len = (cast(ulong) b[0] << 8) | b[1];
        }
        else if (len == 127)
        {
            ubyte[8] b;
            if (!recvExact(conn, b[]))
                return false;
            len = 0;
            foreach (i; 0 .. 8)
                len = (len << 8) | b[i];
        }
        ubyte[4] mask;
        if (masked && !recvExact(conn, mask[]))
            return false;
        frame.payload = new ubyte[cast(size_t) len];
        if (len && !recvExact(conn, frame.payload))
            return false;
        if (masked)
            foreach (i; 0 .. frame.payload.length)
                frame.payload[i] ^= mask[i & 3];
        return true;
    }

    private static bool recvExact(Socket conn, ubyte[] buf) @system
    {
        size_t got;
        while (got < buf.length)
        {
            ptrdiff_t n;
            try
                n = conn.receive(buf[got .. $]);
            catch (Exception)
                return false;
            if (n <= 0)
                return false;
            got += cast(size_t) n;
        }
        return true;
    }

    private static void sendAll(Socket conn, const(ubyte)[] data) @system
    {
        size_t sent;
        while (sent < data.length)
        {
            const n = conn.send(data[sent .. $]);
            if (n <= 0)
                throw new Exception("socket closed");
            sent += cast(size_t) n;
        }
    }

    private static string readHttpHead(Socket conn) @system
    {
        string head;
        while (head.indexOf("\r\n\r\n") == -1)
        {
            ubyte[1024] buf;
            const n = conn.receive(buf[]);
            if (n <= 0)
                throw new Exception("closed before the HTTP head");
            head ~= cast(string) buf[0 .. cast(size_t) n];
        }
        return head;
    }

    private static void parseHttpHead(string head, out string path, out string[string] headers) @system
    {
        headers = null;
        const endLine = head.indexOf("\r\n");
        const first = endLine >= 0 ? head[0 .. endLine] : head;
        const sp1 = first.indexOf(' ');
        if (sp1 >= 0)
        {
            const rest = first[sp1 + 1 .. $];
            const sp2 = rest.indexOf(' ');
            path = sp2 >= 0 ? rest[0 .. sp2] : rest;
        }
        size_t at = endLine >= 0 ? cast(size_t)(endLine + 2) : head.length;
        while (at < head.length)
        {
            const next = head[at .. $].indexOf("\r\n");
            const line = next >= 0 ? head[at .. at + next] : head[at .. $];
            if (line.length == 0)
                break;
            const colon = line.indexOf(':');
            if (colon > 0)
                headers[line[0 .. colon].strip.toLower] = line[colon + 1 .. $].strip;
            at = next >= 0 ? at + cast(size_t) next + 2 : head.length;
        }
    }

    private static void closeSocket(Socket s) @system
    {
        try { s.shutdown(SocketShutdown.BOTH); } catch (Exception) {}
        try { s.close(); } catch (Exception) {}
    }
}

@("rex.mock_server.servesConnectionsThatArriveTogether")
@system unittest
{
    import std.json : JSONValue;

    import sparkles.rex.control : RexControl;
    import sparkles.rex.endpoint : RexEndpoint;
    import sparkles.rex.loop : RexLoop, RexTask;

    auto server = new MockRexServer;
    scope (exit)
        server.stop();
    auto endpoint = RexEndpoint.parse(server.endpoint).value;
    shared int answered;
    RexTask[8] tasks;
    foreach (ref task; tasks)
        task = RexLoop.common.start((ref client) {
            auto control = RexControl.connect(client, endpoint);
            if (control.hasError)
                return;
            scope (exit)
                control.value.close();
            if (!control.value.request("session.list", JSONValue.emptyObject).hasError)
                atomicOp!"+="(answered, 1);
        });
    foreach (task; tasks)
        assert(task.wait);
    assert(atomicLoad(answered) == tasks.length, "a connection had no answer");
}
