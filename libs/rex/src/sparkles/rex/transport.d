/**
Rex workers own their connections. On desktop they run on an event-horizon
scheduler independent of the window host. Android keeps the framework's
socket and trust stack, with no TLS library in the APK.
*/
module sparkles.rex.transport;

import std.conv : text, to;

import sparkles.rex.endpoint : RexEndpoint, RexScheme;
import sparkles.rex.errors : RexErrorKind, RexResult, rexFail;
import sparkles.rex.stream : RexStream;

/// Runs a worker on its calling thread. Open, use and close its connections
/// inside the body, including on failure. An existing scheduler can be reused.
RexResult!void runRexWorker(scope void delegate() body) @system
{
    version (Android)
    {
        import sparkles.android.net : detachCurrentThread;

        scope (exit) detachCurrentThread();
        body();
    }
    else
    {
        if (onScheduler())
            body();
        else
        {
            Sched sched;
            // Allocate stacks as the connector starts its attempts.
            auto made = Sched.create(sched, SchedOptions(stackSize: 512 * 1024, prefill: 1));
            if (made.hasError)
                return ioFailure!void("start Rex worker", made.error);
            auto ran = sched.run(body);
            if (ran.hasError)
                return ioFailure!void("run Rex worker", ran.error);
        }
    }
    return RexResult!void();
}

/// Connects inside a worker. One deadline covers lookup, attempts and TLS.
RexResult!RexStream connectEndpoint(const ref RexEndpoint ep, int timeoutMs = 8000) @system
{
    if (ep.scheme == RexScheme.ssh)
        return rexFail!RexStream(RexErrorKind.unavailable,
            "ssh:// endpoints are not implemented yet; forward the socket or use a ws(s):// endpoint");
    version (Android)
    {
        import sparkles.android.net : AndroidSocketStream;

        return AndroidSocketStream.connect(ep, timeoutMs);
    }
    else
    {
        if (!onScheduler())
            return rexFail!RexStream(RexErrorKind.unavailable, "connect inside runRexWorker");
        auto result = rexFail!RexStream(RexErrorKind.timeout, "the connection timed out");
        auto ran = withDeadline!((ref sc) {
            result = dial(ep, timeoutMs);
        })(currentScheduler(), limit(timeoutMs));
        if (ran.hasError && result.hasError)
            return rexFail!RexStream(RexErrorKind.timeout, "the connection timed out");
        return result;
    }
}

version (Android)
{
    import core.stdc.errno : EAGAIN, EINTR, EWOULDBLOCK, errno;
    import core.stdc.string : memcpy, strerror;
    import core.sys.posix.sys.socket : AF_UNIX, connect,
        setsockopt, sockaddr, socket, socklen_t, SOL_SOCKET,
        SO_RCVTIMEO, SO_SNDTIMEO, SOCK_STREAM;
    import core.sys.posix.sys.time : timeval;
    import core.sys.posix.sys.un : sockaddr_un;
    import unistd = core.sys.posix.unistd;

    /// A blocking POSIX socket with send/receive timeouts.
    class PosixStream : RexStream
    {
        int fd = -1;
        int timeoutMs;

        override void setTimeout(int ms) nothrow
        {
            timeoutMs = ms;
            applyTimeouts();
        }

        private this(int fd, int timeoutMs)
        {
            this.fd = fd;
            this.timeoutMs = timeoutMs;
            applyTimeouts();
        }

        /// Opens a Unix-domain socket.
        static RexResult!RexStream connectUnix(string path, int timeoutMs)
        {
            const fd = socket(AF_UNIX, SOCK_STREAM, 0);
            if (fd < 0)
                return rexFail!RexStream(RexErrorKind.transport, "socket: " ~ errnoText(errno));
            sockaddr_un addr;
            addr.sun_family = AF_UNIX;
            if (path.length >= addr.sun_path.length)
            {
                unistd.close(fd);
                return rexFail!RexStream(RexErrorKind.invalidEndpoint, "the Unix socket path is too long");
            }
            memcpy(addr.sun_path.ptr, path.ptr, path.length);
            addr.sun_path[path.length] = '\0';
            if (connect(fd, cast(sockaddr*) &addr, cast(socklen_t) addr.sizeof) != 0)
            {
                const why = errnoText(errno);
                unistd.close(fd);
                return rexFail!RexStream(RexErrorKind.transport, "connect Unix socket: " ~ why);
            }
            return RexResult!RexStream(new PosixStream(fd, timeoutMs));
        }

        private void applyTimeouts() nothrow
        {
            if (fd < 0 || timeoutMs <= 0)
                return;
            timeval tv;
            tv.tv_sec = timeoutMs / 1000;
            tv.tv_usec = (timeoutMs % 1000) * 1000;
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, cast(socklen_t) tv.sizeof);
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, cast(socklen_t) tv.sizeof);
        }

        override RexResult!ptrdiff_t read(scope ubyte[] buf)
        {
            if (fd < 0)
                return rexFail!ptrdiff_t(RexErrorKind.closed, "the socket is closed");
            while (true)
            {
                const n = unistd.read(fd, buf.ptr, buf.length);
                if (n >= 0)
                    return RexResult!ptrdiff_t(cast(ptrdiff_t) n);
                if (errno == EINTR)
                    continue;
                if (errno == EAGAIN || errno == EWOULDBLOCK)
                    return rexFail!ptrdiff_t(RexErrorKind.timeout, "the socket read timed out");
                return rexFail!ptrdiff_t(RexErrorKind.transport, "read: " ~ errnoText(errno));
            }
        }

        override RexResult!void write(scope const(ubyte)[] data)
        {
            if (fd < 0)
                return rexFail!void(RexErrorKind.closed, "the socket is closed");
            size_t done;
            while (done < data.length)
            {
                const n = unistd.write(fd, data.ptr + done, data.length - done);
                if (n > 0)
                {
                    done += cast(size_t) n;
                    continue;
                }
                if (n < 0 && errno == EINTR)
                    continue;
                if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
                    return rexFail!void(RexErrorKind.timeout, "the socket write timed out");
                return rexFail!void(RexErrorKind.transport, "write: " ~ errnoText(errno));
            }
            return RexResult!void();
        }

        override void close() nothrow
        {
            if (fd >= 0)
            {
                unistd.close(fd);
                fd = -1;
            }
        }
    }

    private string errnoText(int e)
    {
        const p = strerror(e);
        return p is null ? "error " ~ e.to!string : p[0 .. cstrlen(p)].idup;
    }

    private size_t cstrlen(const(char)* p)
    {
        size_t n;
        while (p[n])
            ++n;
        return n;
    }
}
else
{
    import core.lifetime : move;
    import core.time : Duration, msecs, seconds;

    import sparkles.event_horizon.address : unixSocket;
    import sparkles.event_horizon.connector : AnyAddress, ConnectOptions, connectHost;
    import sparkles.event_horizon.errors : ErrorKind, IoError;
    import sparkles.event_horizon.live : RingClock;
    import sparkles.event_horizon.sched : currentScheduler, onScheduler, Sched, SchedOptions;
    import sparkles.event_horizon.scope_ : withDeadline;
    import sparkles.event_horizon.socket : RingNet;
    import sparkles.event_horizon.system_resolver : SystemResolver;
    import sparkles.tls : PeerName, TlsClientConfig;
    import sparkles.tls.stream : awaitSystemTrust, connectTls, TlsStreamResult;

    private Duration limit(int ms) @safe pure nothrow @nogc
        => ms > 0 ? ms.msecs : Duration.max;

    private RexResult!T ioFailure(T)(string operation, IoError error)
        => rexFail!T(error.kind == ErrorKind.timedOut ? RexErrorKind.timeout : RexErrorKind.transport,
            text(operation, ": ", error.kind, " (", error.code, ") ", error.context));

    // An address only wins the race once it has completed the TLS handshake.
    private struct Handshake
    {
        TlsClientConfig config;
        PeerName name;

        TlsStreamResult!(RingNet.Stream, Sched) opCall(RingNet.Stream stream) @system
            => connectTls(currentScheduler(), move(stream), config, name);
    }

    private RexResult!RexStream dial(const ref RexEndpoint ep, int timeoutMs) @system
    {
        ref Sched sched = currentScheduler();
        auto net = RingNet(&sched);
        if (ep.scheme == RexScheme.unix)
        {
            auto address = unixSocket(ep.socketPath);
            if (address.hasError)
                return rexFail!RexStream(RexErrorKind.invalidEndpoint, "invalid Unix socket path");
            auto made = net.connect(address.value);
            if (made.hasError)
                return ioFailure!RexStream(ep.socketPath, made.error);
            return wrap(made.value, timeoutMs);
        }

        auto clock = RingClock(&sched);
        SystemResolver resolver;
        ConnectOptions options;
        if (timeoutMs > 0)
            options.race.deadline = timeoutMs.msecs;
        options.stream.keepAlive = 60.seconds;
        if (ep.scheme == RexScheme.tcp)
        {
            auto made = connectHost(sched, net, resolver, clock, ep.host, ep.port, options);
            if (made.hasError)
                return ioFailure!RexStream(ep.host, made.error.error);
            return wrap(made.value, timeoutMs);
        }

        auto name = PeerName.parse(ep.host);
        if (name.hasError)
            return rexFail!RexStream(RexErrorKind.invalidEndpoint, name.error.text.idup);
        auto trust = awaitSystemTrust();
        if (trust.hasError)
            return rexFail!RexStream(RexErrorKind.transport,
                text("cannot load system trust: ", trust.error.tried.text));
        auto config = TlsClientConfig.create(trust.value, ["http/1.1"]);
        if (config.hasError)
            return rexFail!RexStream(RexErrorKind.transport, config.error.text.idup);
        auto handshake = Handshake(config.value, name.value);
        auto made = connectHost(sched, net, resolver, clock, ep.host, ep.port,
            handshake, AnyAddress.init, options);
        if (made.hasError)
        {
            if (made.error.fromReady)
                return rexFail!RexStream(RexErrorKind.transport,
                    text("TLS with ", ep.host, ": ", made.error.readyError));
            return ioFailure!RexStream(ep.host, made.error.error);
        }
        return wrap(made.value, timeoutMs);
    }

    private RexResult!RexStream wrap(S)(ref S stream, int timeoutMs)
        => RexResult!RexStream(new WorkerStream!S(move(stream), timeoutMs));

    // Keep ownership of the move-only stream here until the shared WebSocket
    // client takes over the HTTP upgrade and framing.
    private final class WorkerStream(S) : RexStream
    {
        private S stream;
        private int timeoutMs;
        private bool closed;

        this(S stream, int timeoutMs)
        {
            this.stream = move(stream);
            this.timeoutMs = timeoutMs;
        }

        override void setTimeout(int ms) nothrow
        {
            timeoutMs = ms;
        }

        override RexResult!ptrdiff_t read(scope ubyte[] buf)
        {
            if (closed)
                return rexFail!ptrdiff_t(RexErrorKind.closed, "the socket is closed");
            if (!buf.length)
                return RexResult!ptrdiff_t(0);
            auto result = rexFail!ptrdiff_t(RexErrorKind.timeout, "the socket read timed out");
            auto ran = withDeadline!((ref sc) {
                auto got = stream.recvInto(buf);
                result = got.hasError ? ioFailure!ptrdiff_t("read", got.error)
                    : RexResult!ptrdiff_t(cast(ptrdiff_t) got.value);
            })(currentScheduler(), limit(timeoutMs));
            // Completion can coincide with expiry. Never discard received bytes.
            if (ran.hasError && result.hasError)
                return rexFail!ptrdiff_t(RexErrorKind.timeout, "the socket read timed out");
            return result;
        }

        override RexResult!void write(scope const(ubyte)[] data)
        {
            if (closed)
                return rexFail!void(RexErrorKind.closed, "the socket is closed");
            auto result = withDeadline!((ref sc) => stream.sendAll(data))(
                currentScheduler(), limit(timeoutMs));
            if (result.hasValue && !result.value.hasError)
                return RexResult!void();
            // The peer may have a prefix of a frame. Never send another on it.
            abort();
            if (result.hasError)
                return rexFail!void(RexErrorKind.timeout, "the socket write timed out");
            return ioFailure!void("write", result.value.status.error);
        }

        override void close() nothrow
        {
            if (closed)
                return;
            closed = true;
            stream.close();
        }

        override void abort() nothrow
        {
            if (closed)
                return;
            closed = true;
            destroy(stream);
        }
    }
}

version (Android) {} else version (Posix)
{
    @("rex.transport.unixSocketResumesAfterReadTimeout")
    @system unittest
    {
        import std.file : tempDir;
        import std.path : buildPath;
        import std.process : thisProcessID;

        const path = buildPath(tempDir, text("rex-", thisProcessID, ".sock"));
        auto ran = runRexWorker(() {
            auto net = RingNet(&currentScheduler());
            auto listener = net.listen(unixSocket(path).value);
            assert(listener.hasValue);
            auto endpoint = RexEndpoint.parse(path);
            assert(endpoint.hasValue);
            auto client = connectEndpoint(endpoint.value);
            assert(client.hasValue, client.error.toString);
            scope (exit) client.value.close();
            auto peer = listener.value.accept();
            assert(peer.hasValue);
            ubyte[1] byteIn;
            client.value.setTimeout(10);
            auto idle = client.value.read(byteIn[]);
            assert(idle.hasError && idle.error.kind == RexErrorKind.timeout);
            client.value.setTimeout(1000);
            assert(!peer.value.sendAll(cast(const(ubyte)[]) "x").hasError);
            assert(client.value.read(byteIn[]).value == 1 && byteIn[0] == 'x');
            assert(!client.value.write(byteIn[]).hasError);
            assert(peer.value.recvInto(byteIn[]).value == 1 && byteIn[0] == 'x');
            client.value.close();
            assert(peer.value.recvInto(byteIn[]).value == 0);
        });
        assert(!ran.hasError, ran.error.toString);
    }
}
