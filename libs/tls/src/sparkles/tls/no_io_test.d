/**
TLE1: the engine performs no I/O. The kernel's syscall user dispatch turns every
system call that this thread makes inside an engine call into a signal, whose
handler notes its number and performs it.
*/
module sparkles.tls.no_io_test;

version (unittest)  :
version (linux)  :
version (X86_64)  :

import core.stdc.errno : errno;
import core.sys.linux.sys.prctl : prctl;
import core.sys.posix.signal : SA_NODEFER, SA_SIGINFO, sigaction, sigaction_t, siginfo_t, SIGSYS;
import core.sys.posix.ucontext : REG_R10, REG_R8, REG_R9, REG_RAX, REG_RDI, REG_RDX, REG_RSI, ucontext_t;

import sparkles.test_runner.attributes : serial;
import sparkles.tls;
import sparkles.tls.testing : TestAuthority;

private extern (C) long syscall(long number, ...) nothrow @nogc;

private enum PR_SET_SYSCALL_USER_DISPATCH = 59;
private __gshared ubyte selector; // 0 allows system calls, 1 raises SIGSYS
private __gshared uint[512] seen; // how often each number was called

/// It disarms the trap, because its own return is a system call. So the first
/// call inside an engine call is seen, and the next engine call arms it again.
private extern (C) void onSystemCall(int, siginfo_t*, void* context) nothrow @nogc
{
    selector = 0;
    const saved = errno;
    auto r = (cast(ucontext_t*) context).uc_mcontext.gregs[];
    const number = r[REG_RAX];
    ++seen[number < seen.length ? number : seen.length - 1];
    const result = syscall(number, r[REG_RDI], r[REG_RSI], r[REG_RDX], r[REG_R10], r[REG_R8], r[REG_R9]);
    r[REG_RAX] = result == -1 ? -errno : result;
    errno = saved;
}

/// Calls the engine with the trap armed.
private T trapped(T)(scope T delegate() @safe nothrow @nogc call) nothrow @nogc
{
    selector = 1;
    const result = call();
    selector = 0;
    return result;
}

@("engine.io.none")
@serial
@system unittest
{
    import core.lifetime : move;
    import std.conv : text;
    import std.process : environment;

    import sparkles.test_runner.skip : skipTest;

    // TLE1 also with what makes other programs open files in a handshake.
    const former = environment.get("SSL_CERT_DIR");
    environment["SSL_CERT_DIR"] = "/tmp";
    scope (exit)
    {
        if (former is null)
            environment.remove("SSL_CERT_DIR");
        else
            environment["SSL_CERT_DIR"] = former;
    }

    auto authority = new TestAuthority;
    TlsCredentials[1] identity = [authority.issue("DNS:example.test").credentials];
    auto server = TlsServerConfig.create(identity[], ["h2"], keyLog: true).value;
    auto client = TlsClientConfig.create(authority.trust, ["h2"], keyLog: true).value;
    auto c = move(TlsEngine.client(client, PeerName.parse("example.test").value).value);
    auto s = move(TlsEngine.server(server).value);

    sigaction_t act, previous;
    act.sa_sigaction = &onSystemCall;
    act.sa_flags = SA_SIGINFO | SA_NODEFER;
    assert(sigaction(SIGSYS, &act, &previous) == 0);
    scope (exit) sigaction(SIGSYS, &previous, null);
    if (prctl(PR_SET_SYSCALL_USER_DISPATCH, 1, 0, 0, cast(size_t) &selector) != 0)
        skipTest("this kernel has no syscall user dispatch");
    scope (exit) prctl(PR_SET_SYSCALL_USER_DISPATCH, 0, 0, 0, 0);

    static ubyte[16_384] wire, plain;
    size_t calls;
    void carry(ref TlsEngine from, ref TlsEngine to)
    {
        while (trapped(() => from.pendingOutput) != 0)
        {
            const n = trapped(() => from.drain(wire[]));
            for (size_t at; at < n;)
            {
                at += trapped(() => to.feed(wire[at .. n]));
                if (!to.isEstablished)
                    trapped(() => to.handshake());
                size_t got;
                if (to.isEstablished)
                    while (trapped(() => to.read(plain[], got)) == TlsStep.done)
                        ++calls;
            }
        }
    }

    trapped(() => c.handshake());
    foreach (_; 0 .. 4)
    {
        carry(c, s);
        carry(s, c);
    }
    assert(c.isEstablished && s.isEstablished);
    for (size_t sent; sent < 4 << 20;)
    {
        size_t n;
        assert(trapped(() => c.write(plain[], n)) == TlsStep.done);
        sent += n;
        carry(c, s);
    }
    trapped(() => c.close());
    carry(c, s);
    assert(calls >= 256);

    // Memory, the process's own number, randomness and the time are no I/O.
    enum { mmap = 9, mprotect = 10, munmap = 11, brk = 12, mremap = 25, madvise = 28, getpid = 39,
        futex = 202, clockGettime = 228, getrandom = 318 }
    foreach (number, count; seen)
        switch (number)
        {
            case mmap, mprotect, munmap, brk, mremap, madvise, getpid, futex, clockGettime, getrandom:
                break;
            default:
                assert(count == 0, text("system call ", number, " was made ", count, " times"));
        }
}
