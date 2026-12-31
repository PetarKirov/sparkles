/**
The system calls that create, configure and query a TCP socket, for the systems
the loop runs on. They never wait: what waits is an operation of the loop.

A failure is an `errno` value and the name of the call that reported it.
`socket` builds the handles and `RingNet` on top of this.
*/
module sparkles.event_horizon.socket_calls;

version (Posix) version = EhSocketCalls;
version (Windows) version = EhSocketCalls;
version (EhSocketCalls)  :

import core.stdc.errno : ECONNRESET, EAFNOSUPPORT, EINVAL, ENOPROTOOPT, ENOTCONN, EOPNOTSUPP;
import core.time : Duration, msecs, seconds;

import sparkles.event_horizon.address : AddressFamily, SockAddr;
import sparkles.event_horizon.backend.select : DefaultBackend;
import sparkles.event_horizon.errors : IoErrorStage, IoResult, OpKind, ioErr, ioOk;
import sparkles.event_horizon.net : ListenOptions, StreamOptions;

version (Windows)
{
    import core.sys.windows.winsock2 : AF_INET, AF_INET6, IPPROTO_IPV6, IPPROTO_TCP,
        SO_KEEPALIVE, SOCK_STREAM, SOL_SOCKET, bind, closesocket, getpeername, getsockname,
        listen, setsockopt, shutdown, sockaddr, socklen_t, WSAGetLastError;

    import sparkles.event_horizon.backend.iocp : winErrno;

    // Signature as in `backend.iocp`: one C symbol cannot have two types.
    private extern (Windows) size_t WSASocketW(int family, int type, int protocol,
        void* protocolInfo, uint group, uint flags) nothrow @nogc;
    private enum uint overlapped = 0x01, noHandleInherit = 0x80;

    private enum int SHUT_WR = 1; // SD_SEND
    private enum int IPV6_V6ONLY = 27;
    private enum int TCP_NODELAY = 1;
    private enum int TCP_KEEPIDLE = 3, TCP_KEEPCNT = 16, TCP_KEEPINTVL = 17;
}
else
{
    import core.stdc.errno : errno;
    import core.sys.posix.netinet.in_ : IPPROTO_IPV6, IPPROTO_TCP, IPV6_V6ONLY;
    import core.sys.posix.sys.socket : AF_INET, AF_INET6, bind, getpeername, getsockname,
        listen, setsockopt, SHUT_WR, shutdown, SO_KEEPALIVE, SO_REUSEADDR, SOCK_STREAM,
        sockaddr, socket, socklen_t, SOL_SOCKET;
    import core.sys.posix.unistd : close;

    private enum int TCP_NODELAY = 1;
    version (linux)
    {
        private enum int SO_REUSEPORT = 15;
        private enum int TCP_KEEPIDLE = 4, TCP_KEEPINTVL = 5, TCP_KEEPCNT = 6;
        private enum int SOCK_CLOEXEC = 0x8_0000, SOCK_NONBLOCK = 0x800;
    }
    else version (OSX)
    {
        private enum int SO_REUSEPORT = 0x200;
        private enum int TCP_KEEPIDLE = 0x10; // TCP_KEEPALIVE
        private enum int TCP_KEEPINTVL = 0x101, TCP_KEEPCNT = 0x102;
    }
}

/// Whether a socket must be non-blocking for the loop's backend: one that makes
/// the call itself once the socket is ready must never wait in it, and one that
/// hands the call to the system needs the system to wait.
private enum bool nonBlocking = __traits(hasMember, DefaultBackend, "needsNonBlocking");

/// Whether an accepted connection takes every option from its listener. macOS
/// passes on all but the idle time before the first probe, and on Windows
/// nothing says what is passed on: there `setAcceptedOptions` completes them.
version (linux)
    package enum bool acceptedInherits = true;
else
    package enum bool acceptedInherits = false;

/// Seconds between two unanswered probes of a silent peer, and how many
/// probes it may leave unanswered (EHN8).
private enum int probeInterval = 15, probeCount = 4;

package(sparkles.event_horizon) @safe nothrow @nogc:

/// The reason the last call failed, as an `errno` value.
private int lastError()
{
    version (Windows)
        return winErrno((() @trusted => WSAGetLastError())());
    else
        return errno;
}

private IoResult!T failure(T)(int code, string call)
    => ioErr!T(code, OpKind.none, IoErrorStage.setup, call);

/// Creates an unconnected TCP socket for `family` with `options`. The caller
/// owns the descriptor. No child process inherits it.
IoResult!int openStream(AddressFamily family, in StreamOptions options)
{
    auto made = openSocket(family);
    if (made.hasError)
        return made;
    auto set = setStreamOptions(made.value, options);
    if (set.hasError)
    {
        closeSocket(made.value);
        return ioErr!int(set.error);
    }
    return made;
}

/// Creates a TCP socket that listens at `at`. The caller owns the descriptor.
IoResult!int openListener(in SockAddr at, in ListenOptions options)
{
    auto made = openSocket(at.family);
    if (made.hasError)
        return made;
    const fd = made.value;
    auto ready = prepareListener(fd, at, options);
    if (ready.hasError)
    {
        closeSocket(fd);
        return ioErr!int(ready.error);
    }
    return made;
}

private IoResult!void prepareListener(int fd, in SockAddr at, in ListenOptions options)
{
    if (at.family == AddressFamily.ipv6)
    {
        auto only = setOption(fd, IPPROTO_IPV6, IPV6_V6ONLY, options.v6Only, "IPV6_V6ONLY");
        if (only.hasError)
            return only;
    }
    version (Windows)
    {
        // `reuseAddress` is not applied (EHN8): the option of that name lets
        // another program take the port here.
        if (options.sharePort)
            return failure!void(EOPNOTSUPP, "SO_REUSEPORT");
    }
    else
    {
        if (options.reuseAddress)
        {
            auto reuse = setOption(fd, SOL_SOCKET, SO_REUSEADDR, 1, "SO_REUSEADDR");
            if (reuse.hasError)
                return reuse;
        }
        if (options.sharePort)
        {
            auto share = setOption(fd, SOL_SOCKET, SO_REUSEPORT, 1, "SO_REUSEPORT");
            if (share.hasError)
                return share;
        }
    }
    // Also where they are not inherited: a value the system refuses fails here,
    // so a refusal on an accepted connection speaks of that connection.
    auto accepted = setStreamOptions(fd, options.accepted);
    if (accepted.hasError)
        return accepted;
    if ((() @trusted => bind(fd, cast(const(sockaddr)*) at.storage.ptr, at.len))() != 0)
        return failure!void(lastError(), "bind");
    const backlog = options.backlog > int.max ? int.max : cast(int) options.backlog;
    if ((() @trusted => listen(fd, backlog))() != 0)
        return failure!void(lastError(), "listen");
    return ioOk();
}

private IoResult!int openSocket(AddressFamily family)
{
    int native;
    switch (family)
    {
        case AddressFamily.ipv4: native = AF_INET; break;
        case AddressFamily.ipv6: native = AF_INET6; break;
        default: return failure!int(EAFNOSUPPORT, "socket");
    }
    version (Windows)
    {
        const made = (() @trusted => WSASocketW(native, SOCK_STREAM, IPPROTO_TCP, null, 0,
            overlapped | noHandleInherit))();
        if (made == size_t.max)
            return failure!int(lastError(), "socket");
        // `Stream` holds an `int`; Windows socket values are small.
        assert(made <= int.max, "a socket value beyond the range of a handle");
        return ioOk(cast(int) made);
    }
    else version (linux)
    {
        const fd = (() @trusted => socket(native,
            SOCK_STREAM | SOCK_CLOEXEC | (nonBlocking ? SOCK_NONBLOCK : 0), 0))();
        return fd < 0 ? failure!int(lastError(), "socket") : ioOk(fd);
    }
    else
    {
        import core.sys.posix.fcntl : F_GETFL, F_SETFD, F_SETFL, FD_CLOEXEC, O_NONBLOCK, fcntl;

        const fd = (() @trusted => socket(native, SOCK_STREAM, 0))();
        if (fd < 0)
            return failure!int(lastError(), "socket");
        // No atomic form here: a process started by another thread between
        // these calls still inherits the socket.
        (() @trusted {
            cast(void) fcntl(fd, F_SETFD, FD_CLOEXEC);
            static if (nonBlocking)
                cast(void) fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
        })();
        return ioOk(fd);
    }
}

/// Sets the options of a stream; one that the system refuses is `unsupported`.
IoResult!void setStreamOptions(int fd, in StreamOptions options)
{
    if (options.noDelay)
    {
        auto set = setOption(fd, IPPROTO_TCP, TCP_NODELAY, 1, "TCP_NODELAY");
        if (set.hasError)
            return set;
    }
    if (options.keepAlive <= Duration.zero)
        return ioOk();

    auto on = setOption(fd, SOL_SOCKET, SO_KEEPALIVE, 1, "SO_KEEPALIVE");
    if (on.hasError)
        return on;
    const idle = (options.keepAlive + 999.msecs).total!"seconds";
    auto first = setOption(fd, IPPROTO_TCP, TCP_KEEPIDLE,
        idle > int.max ? int.max : cast(int) idle, "TCP_KEEPIDLE");
    if (first.hasError)
        return first;
    auto next = setOption(fd, IPPROTO_TCP, TCP_KEEPINTVL, probeInterval, "TCP_KEEPINTVL");
    if (next.hasError)
        return next;
    return setOption(fd, IPPROTO_TCP, TCP_KEEPCNT, probeCount, "TCP_KEEPCNT");
}

/// Sets on an accepted connection the options it did not take from its
/// listener. Returns false if the system refuses: the listener has taken the
/// same values, so the connection is already over. macOS refuses every option
/// of a connection that its peer has reset.
bool setAcceptedOptions(int fd, in StreamOptions options)
{
    static if (acceptedInherits)
        return true;
    else
        return !setStreamOptions(fd, options).hasError;
}

private IoResult!void setOption(int fd, int level, int name, int value, string call)
{
    const rc = (() @trusted => setsockopt(fd, level, name, &value, value.sizeof))();
    if (rc == 0)
        return ioOk();
    // The codes for an option or a value that the system does not know.
    const code = lastError();
    return failure!void(code == ENOPROTOOPT || code == EINVAL ? EOPNOTSUPP : code, call);
}

/// The address `fd` is bound to.
IoResult!SockAddr localAddressOf(int fd)
{
    SockAddr address;
    socklen_t size = cast(socklen_t) address.storage.length;
    if ((() @trusted => getsockname(fd, cast(sockaddr*) address.storage.ptr, &size))() != 0)
        return failure!SockAddr(lastError(), "getsockname");
    address.len = size;
    return ioOk(address);
}

/// The address of the peer of `fd`.
IoResult!SockAddr peerAddressOf(int fd)
{
    SockAddr address;
    socklen_t size = cast(socklen_t) address.storage.length;
    if ((() @trusted => getpeername(fd, cast(sockaddr*) address.storage.ptr, &size))() != 0)
        return failure!SockAddr(lastError(), "getpeername");
    address.len = size;
    return ioOk(address);
}

/// Ends the sending direction, after the bytes the system has accepted.
IoResult!void endSending(int fd)
{
    if ((() @trusted => shutdown(fd, SHUT_WR))() == 0)
        return ioOk();
    // A connection that a reset has ended counts as not connected.
    const code = lastError();
    return failure!void(code == ENOTCONN ? ECONNRESET : code, "shutdown");
}

/// Closes a socket.
void closeSocket(int fd)
{
    version (Windows)
        cast(void) (() @trusted => closesocket(fd))();
    else
        cast(void) (() @trusted => close(fd))();
}
