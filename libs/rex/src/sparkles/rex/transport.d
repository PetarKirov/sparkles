/**
The desktop transports under the Rex WebSocket client: POSIX TCP and Unix
sockets, and OpenSSL TLS. Android substitutes the framework's socket and
TLS stack in `sparkles.android.net`, so no TLS library is shipped in the APK.

The streams are blocking with a receive/send timeout; a worker thread drives
them and checks its command queue when a read times out.
*/
module sparkles.rex.transport;

import std.conv : to;
import std.string : toStringz;

import sparkles.rex.endpoint : RexEndpoint, RexScheme;
import sparkles.rex.errors : RexErrorKind, RexResult, rexFail;
import sparkles.rex.stream : RexStream;

version (Android)
{
    import sparkles.android.net : AndroidSocketStream;
}

/// Connects to `ep` with a timeout in milliseconds.
RexResult!RexStream connectEndpoint(const ref RexEndpoint ep, int timeoutMs = 8000)
{
    version (Android)
    {
        return AndroidSocketStream.connect(ep, timeoutMs);
    }
    else
    {
        final switch (ep.scheme)
        {
            case RexScheme.unix:
                return PosixStream.connectUnix(ep.socketPath, timeoutMs);
            case RexScheme.tcp:
                return PosixStream.connectTcp(ep.host, ep.port, timeoutMs);
            case RexScheme.tls:
            {
                auto tcp = PosixStream.connectTcp(ep.host, ep.port, timeoutMs);
                if (tcp.hasError)
                    return rexFail!RexStream(tcp.error.kind, tcp.error.message);
                return TlsStream.wrap(tcp.value, ep.host, timeoutMs);
            }
            case RexScheme.ssh:
                return rexFail!RexStream(RexErrorKind.unavailable,
                    "ssh:// endpoints are not implemented yet; forward the socket or use a ws(s):// endpoint");
        }
    }
}

version (Posix)
{
    import core.stdc.errno : EAGAIN, EINPROGRESS, EINTR, EWOULDBLOCK, errno;
    import core.stdc.string : memcpy, strerror;
    import core.sys.posix.fcntl : fcntl, F_GETFL, F_SETFL, O_NONBLOCK;
    import core.sys.posix.netdb : addrinfo, freeaddrinfo, gai_strerror, getaddrinfo;
    import core.sys.posix.poll : poll, pollfd, POLLERR, POLLHUP, POLLIN, POLLOUT;
    import core.sys.posix.sys.socket : AF_UNIX, AF_UNSPEC, connect, getsockopt,
        setsockopt, sockaddr, sockaddr_storage, socket, socklen_t, SOL_SOCKET,
        SO_ERROR, SO_KEEPALIVE, SO_RCVTIMEO, SO_SNDTIMEO, SOCK_STREAM;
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

        /// Opens a TCP connection to `host:port`.
        static RexResult!RexStream connectTcp(string host, ushort port, int timeoutMs)
        {
            addrinfo hints;
            hints.ai_family = AF_UNSPEC;
            hints.ai_socktype = SOCK_STREAM;
            addrinfo* res;
            auto hostZ = host.toStringz;
            auto portStr = port.to!string;
            auto portZ = portStr.toStringz;
            const rc = getaddrinfo(hostZ, portZ, &hints, &res);
            if (rc != 0)
            {
                const why = gai_strerror(rc);
                const whyText = why is null ? "unknown error" : why[0 .. cstrlen(why)].idup;
                return rexFail!RexStream(RexErrorKind.transport,
                    "resolve " ~ host ~ ": " ~ whyText);
            }
            scope (exit) freeaddrinfo(res);

            string last = "no address";
            for (auto p = res; p !is null; p = p.ai_next)
            {
                const fd = socket(p.ai_family, p.ai_socktype, p.ai_protocol);
                if (fd < 0)
                {
                    last = "socket: " ~ errnoText(errno);
                    continue;
                }
                // Connect with a deadline: non-blocking connect, then poll.
                const flags = fcntl(fd, F_GETFL, 0);
                fcntl(fd, F_SETFL, flags | O_NONBLOCK);
                int cr = connect(fd, p.ai_addr, p.ai_addrlen);
                if (cr != 0 && errno == EINPROGRESS)
                {
                    pollfd pfd = pollfd(fd, POLLOUT);
                    const pr = poll(&pfd, 1, timeoutMs > 0 ? timeoutMs : -1);
                    if (pr == 0)
                    {
                        unistd.close(fd);
                        last = "connection timed out";
                        continue;
                    }
                    if (pr < 0)
                    {
                        const why = errnoText(errno);
                        unistd.close(fd);
                        last = "poll: " ~ why;
                        continue;
                    }
                    int soErr = 0;
                    socklen_t soLen = cast(socklen_t) soErr.sizeof;
                    getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen);
                    if (soErr != 0)
                    {
                        unistd.close(fd);
                        last = "connect: " ~ errnoText(soErr);
                        continue;
                    }
                }
                else if (cr != 0)
                {
                    const why = errnoText(errno);
                    unistd.close(fd);
                    last = "connect: " ~ why;
                    continue;
                }
                fcntl(fd, F_SETFL, flags);
                int one = 1;
                setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, cast(socklen_t) one.sizeof);
                return RexResult!RexStream(new PosixStream(fd, timeoutMs));
            }
            return rexFail!RexStream(RexErrorKind.transport, "connect " ~ host ~ ":" ~ port.to!string ~ ": " ~ last);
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

version (Posix)
{
    version (Android) {} else {
    import sparkles.rex.openssl_bridge;

    /// TLS over a connected POSIX stream, using OpenSSL and the system trust store.
    class TlsStream : RexStream
    {
        private PosixStream base;
        private void* tls;
        private string host;
        private int timeoutMs;

        override void setTimeout(int ms) nothrow
        {
            timeoutMs = ms;
            if (base !is null)
                base.setTimeout(ms);
        }

        private this(PosixStream base, void* tls, string host, int timeoutMs)
        {
            this.base = base;
            this.tls = tls;
            this.host = host;
            this.timeoutMs = timeoutMs;
        }

        /// Wraps an already-connected TCP stream in TLS for `host`.
        static RexResult!RexStream wrap(RexStream stream, string host, int timeoutMs)
        {
            auto base = cast(PosixStream) stream;
            if (base is null)
                return rexFail!RexStream(RexErrorKind.transport, "TLS needs a POSIX stream");
            auto hostZ = host.toStringz;
            auto tls = sparkles_rex_tls_new(base.fd, hostZ);
            if (tls is null)
            {
                const why = tlsError();
                base.close();
                return rexFail!RexStream(RexErrorKind.transport, "TLS with " ~ host ~ ": " ~ why);
            }
            if (sparkles_rex_tls_connect(tls) != 1)
            {
                const why = tlsError();
                sparkles_rex_tls_free(tls);
                base.close();
                return rexFail!RexStream(RexErrorKind.transport, "TLS handshake with " ~ host ~ ": " ~ why);
            }
            return RexResult!RexStream(new TlsStream(base, tls, host, timeoutMs));
        }

        override RexResult!ptrdiff_t read(scope ubyte[] buf)
        {
            int errkind;
            const n = sparkles_rex_tls_read(tls, buf.ptr, buf.length, &errkind);
            if (n > 0)
                return RexResult!ptrdiff_t(cast(ptrdiff_t) n);
            if (n == 0)
                return RexResult!ptrdiff_t(0);
            if (errkind == 1)
                return rexFail!ptrdiff_t(RexErrorKind.timeout, tlsError());
            return rexFail!ptrdiff_t(RexErrorKind.transport, "TLS read: " ~ tlsError());
        }

        override RexResult!void write(scope const(ubyte)[] data)
        {
            int errkind;
            const n = sparkles_rex_tls_write(tls, data.ptr, data.length, &errkind);
            if (n < 0)
            {
                if (errkind == 1)
                    return rexFail!void(RexErrorKind.timeout, tlsError());
                return rexFail!void(RexErrorKind.transport, "TLS write: " ~ tlsError());
            }
            return RexResult!void();
        }

        override void close() nothrow
        {
            if (tls !is null)
            {
                sparkles_rex_tls_free(tls);
                tls = null;
            }
            if (base !is null)
            {
                base.close();
                base = null;
            }
        }

        private static string tlsError()
        {
            const p = sparkles_rex_tls_error();
            return p is null ? "TLS error" : p[0 .. cstrlen(p)].idup;
        }
    }
    }
}

/// Releases a Rex worker thread's platform attachment when it exits.
void rexThreadCleanup() nothrow @nogc
{
    version (Android)
    {
        import sparkles.android.net : detachCurrentThread;
        detachCurrentThread();
    }
}

// Tests: endpoint parsing is in endpoint.d; the socket transports are
// exercised by the mock server in tests/mock_server.d when linked.
