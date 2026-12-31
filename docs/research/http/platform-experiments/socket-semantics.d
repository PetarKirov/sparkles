#!/usr/bin/env dub
/+ dub.sdl:
    name "http_platform_socket_semantics"
    targetType "executable"
    targetPath "build"
    dependency "sparkles:base" path="../../../.."
    dflags "-preview=in"
    libs "ws2_32" platform="windows"
    // Optimised, assertions live: see docs/guidelines/AGENTS.md, build types.
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * What the socket calls an HTTP library makes do differently on Linux, macOS
 * and Windows, asked of the system itself and not of `event-horizon`.
 *
 * It prints facts and judges none of them, so the exit status is 0. All traffic
 * stays on the loopback interface, between sockets of this process, on ports
 * the system picks. The two timeouts it waits for end within about ten seconds.
 *
 * Under Wine the Windows column describes Wine. docs/research/http/platforms.md
 * says which rows may be read as evidence about Windows.
 *
 * ---
 * ci run docs/research/http/platform-experiments/socket-semantics.d
 * ---
 */
module http_platform_socket_semantics;

import core.stdc.stdio : fflush, printf, snprintf, stdout;
import core.stdc.string : strerror;
import core.time : Duration, MonoTime, msecs, seconds;

version (Windows)
{
    import core.sys.windows.winsock2;
    import core.sys.windows.winbase : GetHandleInformation, HANDLE_FLAG_INHERIT;
    import core.sys.windows.windef : DWORD, HANDLE;

    alias Socket = SOCKET;
    alias Length = int;
    enum af6 = 23;
    enum ipv6Only = 27;
    enum shutWrite = SD_SEND;
    enum tcpKeepIdle = 3, tcpKeepCount = 16, tcpKeepInterval = 17;
    enum tcpMaxRt = 5, tcpMaxRtMs = 14;

    int lastError() => WSAGetLastError();
    void closeSocket(Socket s) => cast(void) closesocket(s);

    extern (Windows) nothrow @nogc
    {
        struct WsaBuf
        {
            uint len;
            void* buf;
        }

        int WSASend(SOCKET, WsaBuf*, uint, uint*, uint, void*, void*);
        SOCKET WSASocketW(int, int, int, void*, uint, uint);
    }
    enum wsaFlagOverlapped = 1, wsaFlagNoHandleInherit = 0x80;
}
else
{
    import core.stdc.errno : EAGAIN, errno;
    import core.sys.posix.fcntl : F_GETFD, F_GETFL, F_SETFL, fcntl, FD_CLOEXEC, O_NONBLOCK;
    import core.sys.posix.netdb : addrinfo, AI_NUMERICHOST, freeaddrinfo, getaddrinfo;
    import core.sys.posix.netinet.in_;
    import core.sys.posix.signal : signal, SIGPIPE;
    import core.sys.posix.sys.socket;
    import core.sys.posix.sys.uio : iovec, writev;
    import core.sys.posix.unistd : close, write;

    alias Socket = int;
    alias Length = socklen_t;
    enum af6 = AF_INET6;
    enum ipv6Only = IPV6_V6ONLY;
    enum shutWrite = SHUT_WR;

    int lastError() => errno;
    void closeSocket(Socket s) => cast(void) close(s);

    version (OSX)
    {
        enum noSignalFlag = 0x80000; // MSG_NOSIGNAL in the SDK's sys/socket.h
        enum noSigPipeOption = 0x1022; // SO_NOSIGPIPE
        enum tcpKeepIdle = 0x10, tcpKeepInterval = 0x101, tcpKeepCount = 0x102;
    }
    else
    {
        enum noSignalFlag = 0x4000;
        enum tcpKeepIdle = 4, tcpKeepInterval = 5, tcpKeepCount = 6;
    }
}

enum tcp = 6, tcpNoDelay = 1;

void heading(const(char)* text) => cast(void) printf("\n%s\n", text);

void fact(const(char)* what, const(char)* value)
{
    printf("  %-52s %s\n", what, value);
    fflush(stdout);
}

/// `printf` into one of a few rotating buffers, so a call can use two results.
const(char)* fmt(Args...)(const(char)* f, Args args)
{
    static char[160][4] buffers = 0;
    static uint next;
    auto b = &buffers[next++ % buffers.length];
    snprintf(b.ptr, b.length, f, args);
    return b.ptr;
}

const(char)* outcome(long rc)
{
    if (rc >= 0)
        return fmt("%lld", rc);
    const e = lastError();
    version (Windows)
        return fmt("error %d", e);
    else
        return fmt("errno %d, %s", e, strerror(e));
}

// ── sockets ─────────────────────────────────────────────────────────────────

struct Address
{
    align(8) ubyte[128] bytes;
    Length length;

    sockaddr* ptr() return => cast(sockaddr*) bytes.ptr;
    ushort port() const => cast(ushort)(bytes[2] << 8 | bytes[3]);
}

/// Family in the place this system reads it from.
Address loopback(bool v6, ushort port)
{
    Address a;
    a.length = v6 ? 28 : 16;
    const family = v6 ? af6 : AF_INET;
    version (OSX)
    {
        a.bytes[0] = cast(ubyte) a.length;
        a.bytes[1] = cast(ubyte) family;
    }
    else
        a.bytes[0] = cast(ubyte) family;
    a.bytes[2] = cast(ubyte)(port >> 8);
    a.bytes[3] = cast(ubyte) port;
    if (v6)
        a.bytes[23] = 1;
    else
    {
        a.bytes[4] = 127;
        a.bytes[7] = 1;
    }
    return a;
}

int option(Socket s, int level, int name)
{
    int value = -1;
    Length n = value.sizeof;
    return getsockopt(s, level, name, cast(void*)&value, &n) == 0 ? value : -1;
}

bool setOption(Socket s, int level, int name, int value)
    => setsockopt(s, level, name, cast(void*)&value, value.sizeof) == 0;

Address listenOn(Socket s, bool v6 = false)
{
    auto a = loopback(v6, 0);
    if (bind(s, a.ptr, a.length) != 0 || listen(s, 8) != 0)
        return Address.init;
    Address bound;
    bound.length = bound.bytes.length;
    getsockname(s, bound.ptr, &bound.length);
    return bound;
}

struct Pair
{
    Socket listener, client, server;

    static Pair make(scope void delegate(Socket) prepareListener = null)
    {
        Pair p;
        p.listener = socket(AF_INET, SOCK_STREAM, 0);
        if (prepareListener !is null)
            prepareListener(p.listener);
        auto at = listenOn(p.listener);
        p.client = socket(AF_INET, SOCK_STREAM, 0);
        const rc = connect(p.client, at.ptr, at.length);
        assert(rc == 0, "loopback connect");
        version (Posix) // the listener may be non-blocking
        {
            do
                p.server = accept(p.listener, null, null);
            while (p.server < 0 && lastError() == EAGAIN);
        }
        else
            p.server = accept(p.listener, null, null);
        assert(p.server != cast(Socket)-1, "loopback accept");
        return p;
    }

    void close()
    {
        closeSocket(client);
        closeSocket(server);
        closeSocket(listener);
    }
}

void pause(Duration d)
{
    import core.thread : Thread;

    Thread.sleep(d);
}

// ── SIGPIPE ─────────────────────────────────────────────────────────────────

version (Posix)
{
    __gshared int raised;
    extern (C) void onPipe(int) nothrow @nogc { ++raised; }

    /// Sends into a connection whose peer has closed, until an error comes back.
    const(char)* sendToGonePeer(scope long delegate(Socket) once, scope void delegate(Socket) prepare = null)
    {
        auto p = Pair.make();
        scope (exit) p.close();
        if (prepare !is null)
            prepare(p.client);
        closeSocket(p.server);
        p.server = -1;
        raised = 0;
        foreach (_; 0 .. 50)
        {
            if (once(p.client) < 0)
                return fmt("%s; SIGPIPE raised: %d", outcome(-1), raised);
            pause(5.msecs);
        }
        return "no error";
    }

    void brokenPipes()
    {
        heading("sending to a peer that has closed");
        auto previous = signal(SIGPIPE, &onPipe);
        scope (exit) signal(SIGPIPE, previous);

        fact("send, no flags", sendToGonePeer(s => send(s, "x".ptr, 1, 0)));
        fact("write", sendToGonePeer(s => write(s, "x".ptr, 1)));
        fact("send, MSG_NOSIGNAL", sendToGonePeer(s => send(s, "x".ptr, 1, noSignalFlag)));
        long vectored(Socket s, bool quiet)
        {
            iovec[2] v = [iovec(cast(void*) "a".ptr, 1), iovec(cast(void*) "b".ptr, 1)];
            msghdr m;
            m.msg_iov = v.ptr;
            m.msg_iovlen = v.length;
            return sendmsg(s, &m, quiet ? noSignalFlag : 0);
        }

        fact("sendmsg, no flags", sendToGonePeer(s => vectored(s, false)));
        fact("sendmsg, MSG_NOSIGNAL", sendToGonePeer(s => vectored(s, true)));
        version (OSX)
        {
            void quiet(Socket s) { assert(setOption(s, SOL_SOCKET, noSigPipeOption, 1)); }
            fact("send, SO_NOSIGPIPE on the socket", sendToGonePeer(s => send(s, "x".ptr, 1, 0), &quiet));
            fact("write, SO_NOSIGPIPE on the socket", sendToGonePeer(s => write(s, "x".ptr, 1), &quiet));
        }
    }
}

// ── what an accepted socket starts with ─────────────────────────────────────

void inheritance()
{
    heading("what an accepted socket takes from its listener");
    auto p = Pair.make((Socket l) {
        assert(setOption(l, tcp, tcpNoDelay, 1));
        version (OSX)
            assert(setOption(l, SOL_SOCKET, noSigPipeOption, 1));
        version (Posix)
            fcntl(l, F_SETFL, fcntl(l, F_GETFL, 0) | O_NONBLOCK);
    });
    scope (exit) p.close();
    fact("TCP_NODELAY on a new socket", option(p.client, tcp, tcpNoDelay) ? "on" : "off");
    fact("TCP_NODELAY, set on the listener", option(p.server, tcp, tcpNoDelay) ? "inherited" : "not inherited");
    version (Posix)
    {
        fact("O_NONBLOCK, set on the listener",
            fcntl(p.server, F_GETFL, 0) & O_NONBLOCK ? "inherited" : "not inherited");
        fact("FD_CLOEXEC on a plain socket()", fcntl(p.client, F_GETFD, 0) & FD_CLOEXEC ? "set" : "not set");
        const flagged = socket(AF_INET, SOCK_STREAM | 0x80000 /* SOCK_CLOEXEC on Linux */, 0);
        fact("socket(SOCK_STREAM | SOCK_CLOEXEC)", flagged < 0 ? outcome(-1) : "accepted");
        if (flagged >= 0)
            closeSocket(flagged);
    }
    version (OSX)
        fact("SO_NOSIGPIPE, set on the listener",
            option(p.server, SOL_SOCKET, noSigPipeOption) ? "inherited" : "not inherited");
    version (Windows)
    {
        static const(char)* inheritable(Socket s)
        {
            DWORD flags;
            GetHandleInformation(cast(HANDLE) s, &flags);
            return flags & HANDLE_FLAG_INHERIT ? "a child process inherits it" : "not inheritable";
        }

        fact("handle from socket()", inheritable(p.client));
        const quiet = WSASocketW(AF_INET, SOCK_STREAM, tcp, null, 0, wsaFlagOverlapped | wsaFlagNoHandleInherit);
        fact("handle from WSA_FLAG_NO_HANDLE_INHERIT", inheritable(quiet));
        closeSocket(quiet);
    }
}

// ── addresses ───────────────────────────────────────────────────────────────

void addresses()
{
    heading("socket addresses and IPv6");
    foreach (v6; [false, true])
    {
        auto l = socket(v6 ? af6 : AF_INET, SOCK_STREAM, 0);
        auto at = listenOn(l, v6);
        if (at.length == 0)
        {
            fact(v6 ? "::1" : "127.0.0.1", "not available on this host");
            closeSocket(l);
            continue;
        }
        fact(v6 ? "bytes 0 and 1 of an IPv6 address from the system" : "bytes 0 and 1 of an IPv4 address from the system",
            fmt("%d %d", int(at.bytes[0]), int(at.bytes[1])));

        // The layout `event-horizon`'s `ipv4()` writes: a 16-bit family.
        auto wide = at;
        wide.bytes[0] = v6 ? af6 : AF_INET;
        wide.bytes[1] = 0;
        auto c = socket(v6 ? af6 : AF_INET, SOCK_STREAM, 0);
        fact(v6 ? "connect with the family as a 16-bit integer, IPv6" : "connect with the family as a 16-bit integer, IPv4",
            connect(c, wide.ptr, wide.length) == 0 ? "works" : outcome(-1));
        closeSocket(c);
        closeSocket(l);
    }
    auto s = socket(af6, SOCK_STREAM, 0);
    fact("IPV6_V6ONLY on a new socket", option(s, 41, ipv6Only) ? "on" : "off");
    closeSocket(s);
}

// ── errors ──────────────────────────────────────────────────────────────────

void errorAfterClose()
{
    heading("the error of a failed bind, read after closing the socket");
    auto a = socket(AF_INET, SOCK_STREAM, 0);
    auto at = listenOn(a);
    auto b = socket(AF_INET, SOCK_STREAM, 0);
    const rc = bind(b, at.ptr, at.length);
    const before = lastError();
    closeSocket(b);
    const after = lastError();
    fact("bind to a port in use", rc == 0 ? "allowed" : fmt("%d before close, %d after", before, after));

    // close() itself may fail and overwrite it; a bad descriptor shows how.
    version (Posix)
    {
        errno = before;
        close(-1);
        fact("after a close that fails", fmt("%d", lastError()));
    }
    closeSocket(a);
}

void closeWithUnreadData()
{
    heading("closing with unread request bytes: does the answer arrive?");
    int whole;
    const(char)* last = "";
    foreach (_; 0 .. 20)
    {
        auto p = Pair.make();
        send(p.client, "unread".ptr, 6, 0);
        pause(1.msecs);
        send(p.server, "answer".ptr, 6, 0);
        closeSocket(p.server);
        pause(1.msecs);
        char[16] into;
        const n = recv(p.client, into.ptr, into.length, 0);
        if (n == 6)
            ++whole;
        last = n == 6 ? outcome(recv(p.client, into.ptr, into.length, 0)) : outcome(n);
        closeSocket(p.client);
        closeSocket(p.listener);
    }
    fact("the client could read the answer", fmt("%d of 20 times", whole));
    fact("its last read", last);
}

// ── gathering ───────────────────────────────────────────────────────────────

void gathering()
{
    heading("one call, two pieces of memory");
    auto p = Pair.make();
    scope (exit) p.close();
    long sent;
    version (Windows)
    {
        WsaBuf[2] v = [WsaBuf(4, cast(void*) "head".ptr), WsaBuf(4, cast(void*) "body".ptr)];
        uint n;
        sent = WSASend(p.client, v.ptr, v.length, &n, 0, null, null) == 0 ? n : -1;
        fact("WSASend with two WSABUF", outcome(sent));
    }
    else
    {
        iovec[2] v = [iovec(cast(void*) "head".ptr, 4), iovec(cast(void*) "body".ptr, 4)];
        msghdr m;
        m.msg_iov = v.ptr;
        m.msg_iovlen = v.length;
        sent = sendmsg(p.client, &m, noSignalFlag);
        fact("sendmsg with two iovec", outcome(sent));
    }
    char[16] into;
    pause(5.msecs);
    fact("bytes in the peer's first read", outcome(recv(p.server, into.ptr, into.length, 0)));
}

// ── dead peers ──────────────────────────────────────────────────────────────

/// Fills the peer's window, then waits for the system to give up on it.
const(char)* stalledPeer(int name, int value)
{
    auto p = Pair.make();
    scope (exit) p.close();
    if (!setOption(p.client, tcp, name, value))
        return outcome(-1);
    setOption(p.client, SOL_SOCKET, SO_SNDBUF, 16 << 10);
    setOption(p.server, SOL_SOCKET, SO_RCVBUF, 16 << 10);
    version (Posix)
        fcntl(p.client, F_SETFL, fcntl(p.client, F_GETFL, 0) | O_NONBLOCK);
    else
    {
        uint on = 1;
        ioctlsocket(p.client, FIONBIO, &on);
    }
    static immutable ubyte[4096] block = 0;
    version (Windows) enum quietFlag = 0; else enum quietFlag = noSignalFlag;
    version (Windows) enum wouldBlock = 10_035;
    else version (OSX) enum wouldBlock = 35;
    else enum wouldBlock = 11;
    const start = MonoTime.currTime;
    MonoTime stalled = start;
    while (MonoTime.currTime - start < 8.seconds)
    {
        if (send(p.client, block.ptr, block.length, quietFlag) > 0)
        {
            stalled = MonoTime.currTime;
            continue;
        }
        if (lastError() != wouldBlock)
        {
            const why = outcome(-1);
            return fmt("%s, %.1f s after the last byte", why,
                (MonoTime.currTime - stalled).total!"msecs" / 1000.0);
        }
        pause(20.msecs);
    }
    return "still connected after 8 s";
}

void timeouts()
{
    heading("options for dead peers, on a peer that stops reading");
    version (linux)
        fact("TCP_USER_TIMEOUT = 2000 (ms)", stalledPeer(18, 2000));
    version (OSX)
        fact("TCP_RXT_CONNDROPTIME = 2 (s)", stalledPeer(0x80, 2));
    version (Windows)
    {
        fact("TCP_MAXRT = 2 (s)", stalledPeer(tcpMaxRt, 2));
        auto t = socket(AF_INET, SOCK_STREAM, 0);
        fact("TCP_MAXRTMS = 2000 (ms) can be set", setOption(t, tcp, tcpMaxRtMs, 2000) ? "yes" : outcome(-1));
        closeSocket(t);
    }
    auto s = socket(AF_INET, SOCK_STREAM, 0);
    scope (exit) closeSocket(s);
    const set = setOption(s, SOL_SOCKET, SO_KEEPALIVE, 1) && setOption(s, tcp, tcpKeepIdle, 30)
        && setOption(s, tcp, tcpKeepInterval, 5) && setOption(s, tcp, tcpKeepCount, 3);
    fact("keepalive idle, interval, count", set
            ? fmt("%d %d %d", option(s, tcp, tcpKeepIdle), option(s, tcp, tcpKeepInterval), option(s, tcp, tcpKeepCount))
            : outcome(-1));
}

// ── names ───────────────────────────────────────────────────────────────────

version (Posix)
{
    const(char)* answers(const(char)* host, int socktype, int flags = 0)
    {
        addrinfo hints;
        hints.ai_socktype = socktype;
        hints.ai_flags = flags;
        addrinfo* list;
        const rc = getaddrinfo(host, "443", &hints, &list);
        if (rc != 0)
            return fmt("EAI %d", rc);
        scope (exit) freeaddrinfo(list);
        char[128] text = 0;
        size_t at;
        for (auto a = list; a !is null && at + 8 < text.length; a = a.ai_next)
            at += snprintf(text.ptr + at, text.length - at, "%s ", a.ai_family == af6 ? "v6".ptr : "v4".ptr);
        return fmt("%s", text.ptr);
    }

    void names()
    {
        heading("getaddrinfo");
        fact("localhost, SOCK_STREAM", answers("localhost", SOCK_STREAM));
        fact("localhost, any socket type", answers("localhost", 0));
        fact("not an address, AI_NUMERICHOST", answers("no such", SOCK_STREAM, AI_NUMERICHOST));
    }
}

version (OSX)
{
    // <dns_sd.h>: the system resolver without a thread, over a descriptor.
    alias Reply = extern (C) void function(void* service, uint flags, uint interface_, int error,
        const(char)* host, const(sockaddr)* address, uint ttl, void* context) nothrow @nogc;
    extern (C) nothrow @nogc
    {
        int DNSServiceGetAddrInfo(void**, uint flags, uint interface_, uint protocol, const(char)* host, Reply, void*);
        int DNSServiceRefSockFD(void*);
        int DNSServiceProcessResult(void*);
        void DNSServiceRefDeallocate(void*);
    }

    void systemResolver()
    {
        import core.sys.darwin.sys.event : EV_ADD, EV_SET, EVFILT_READ, kevent, kevent_t, kqueue;
        import core.sys.posix.signal : timespec;

        heading("DNSServiceGetAddrInfo");
        static extern (C) void onReply(void*, uint, uint, int error, const(char)*, const(sockaddr)* a, uint ttl,
            void* context) nothrow @nogc
        {
            auto count = cast(int*) context;
            if (error == 0 && a !is null)
                ++*count;
        }

        int found;
        void* service;
        const rc = DNSServiceGetAddrInfo(&service, 0, 0, 3 /* IPv4 and IPv6 */, "localhost", &onReply, &found);
        if (rc != 0)
            return fact("start a lookup of localhost", fmt("error %d", rc));
        const fd = DNSServiceRefSockFD(service);
        const kq = kqueue();
        kevent_t change, event;
        EV_SET(&change, cast(size_t) fd, EVFILT_READ, EV_ADD, 0, 0, null);
        const start = MonoTime.currTime;
        int rounds;
        while (found < 2 && MonoTime.currTime - start < 2.seconds)
        {
            auto wait = timespec(0, 200_000_000);
            if (kevent(kq, &change, 1, &event, 1, &wait) == 1)
            {
                DNSServiceProcessResult(service);
                ++rounds;
            }
        }
        fact("answers for localhost, driven by kqueue", fmt("%d in %d wake-ups, %.1f ms", found, rounds,
            (MonoTime.currTime - start).total!"usecs" / 1000.0));
        const before = MonoTime.currTime;
        DNSServiceRefDeallocate(service);
        fact("ending a lookup", fmt("%.2f ms, no thread to wait for",
            (MonoTime.currTime - before).total!"usecs" / 1000.0));
        close(kq);
    }
}

version (Windows)
{
    // <ws2tcpip.h>: name lookup with a completion and a cancel call.
    struct AddrInfoExW
    {
        int flags, family, socktype, protocol;
        size_t addrlen;
        wchar* canonname;
        sockaddr* addr;
        void* blob;
        size_t bloblen;
        void* provider;
        AddrInfoExW* next;
    }

    extern (Windows) nothrow @nogc
    {
        int GetAddrInfoExW(const(wchar)*, const(wchar)*, uint, void*, const(AddrInfoExW)*, AddrInfoExW**, timeval*,
            void* overlapped, void* completion, HANDLE* cancel);
        void FreeAddrInfoExW(AddrInfoExW*);
        int GetAddrInfoExCancel(HANDLE*);
        int GetAddrInfoExOverlappedResult(void*);
        HANDLE CreateEventW(void*, int, int, const(wchar)*);
        uint WaitForSingleObject(HANDLE, uint);
        int CloseHandle(HANDLE);
    }

    struct Overlapped
    {
        size_t internal, internalHigh;
        void* pointer;
        HANDLE event;
    }

    void names()
    {
        heading("GetAddrInfoExW");
        AddrInfoExW hints;
        hints.socktype = SOCK_STREAM;
        AddrInfoExW* list;
        Overlapped o;
        o.event = CreateEventW(null, true, false, null);
        HANDLE cancel;
        const rc = GetAddrInfoExW("localhost"w.ptr, "443"w.ptr, 12 /* NS_DNS */, null, &hints, &list, null, &o, null,
            &cancel);
        fact("overlapped lookup of localhost starts", fmt("%d%s", rc, rc == 997 ? " (WSA_IO_PENDING)".ptr : "".ptr));
        if (rc == 997)
        {
            const waited = WaitForSingleObject(o.event, 3000);
            fact("its event and result", fmt("%u, %d", waited, GetAddrInfoExOverlappedResult(&o)));
        }
        int count;
        for (auto a = list; a !is null; a = a.next)
            ++count;
        fact("addresses", fmt("%d", count));
        if (list !is null)
            FreeAddrInfoExW(list);
        CloseHandle(o.event);
    }
}

int main()
{
    version (Windows)
    {
        WSADATA data;
        WSAStartup(0x0202, &data);
    }
    printf("socket semantics on %s\n", {
        version (linux) return "Linux".ptr;
        else version (OSX) return "macOS".ptr;
        else version (Windows) return "Windows (or Wine)".ptr;
        else return "this system".ptr;
    }());

    version (Posix)
        brokenPipes();
    inheritance();
    addresses();
    errorAfterClose();
    closeWithUnreadData();
    gathering();
    names();
    version (OSX)
        systemResolver();
    timeouts();
    return 0;
}
