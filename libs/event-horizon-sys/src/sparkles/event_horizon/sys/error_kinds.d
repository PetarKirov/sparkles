/**
The portable kind of a native error code.

A failure's `ErrorKind` is computed once, where the raw result first becomes
an `IoError` (the capability VFS's VFE2, event-horizon's §9.1). This module
holds the two tables that do it: $(LREF errnoKind) for the host's `errno`
values, which every POSIX path and the Windows C runtime use, and
$(LREF win32Kind) for the Win32 and Winsock codes `GetLastError` and
`WSAGetLastError` return.

Only the codes some caller branches on have a kind of their own; every other
code is `ErrorKind.other`, and `IoError.code` keeps it for diagnostics.
*/
module sparkles.event_horizon.sys.error_kinds;

import sparkles.base.io.errors : ErrorKind;

// druntime's macOS table lacks this one; the value is from `<sys/errno.h>`.
version (OSX)
    private enum EHOSTDOWN = 64;
else version (Posix)
    private import core.stdc.errno : EHOSTDOWN;

/**
The kind of a host `errno` value.

`ELOOP` is `symlinkLoop` here: too many links were followed. The capability
VFS's backends classify it as `symlinkRefused` instead where they asked the
kernel to follow none (VFN2), which only they know.
*/
ErrorKind errnoKind(int e) @safe pure nothrow @nogc
{
    import core.stdc.errno : EACCES, EAGAIN, EBUSY, ECHILD, EEXIST, EINVAL, EISDIR,
        ELOOP, ENAMETOOLONG, ENOENT, ENOTDIR, ENOTEMPTY, EPERM, EPIPE, ESRCH,
        ECANCELED, ECONNREFUSED, ECONNRESET, EWOULDBLOCK;
    import core.stdc.errno : EADDRINUSE, EADDRNOTAVAIL, EAFNOSUPPORT, ECONNABORTED,
        EHOSTUNREACH, EMFILE, ENETDOWN, ENETRESET, ENETUNREACH, ENFILE, ENOBUFS,
        ENOMEM, ENOPROTOOPT, EOPNOTSUPP, EPROTONOSUPPORT, ETIMEDOUT;

    switch (e)
    {
        case ENOENT: return ErrorKind.notFound;
        case EEXIST: return ErrorKind.exists;
        case ENOTDIR: return ErrorKind.notADirectory;
        case EISDIR: return ErrorKind.isADirectory;
        case ENOTEMPTY: return ErrorKind.notEmpty;
        case EACCES, EPERM: return ErrorKind.permission;
        case EBUSY: return ErrorKind.busy;
        case ENAMETOOLONG: return ErrorKind.nameTooLong;
        case ELOOP: return ErrorKind.symlinkLoop;
        case ECANCELED: return ErrorKind.cancelled;
        case EAGAIN: return ErrorKind.wouldBlock;
        static if (EWOULDBLOCK != EAGAIN)
        {
            case EWOULDBLOCK: return ErrorKind.wouldBlock;
        }
        case ECONNRESET, EPIPE, ECONNABORTED, ENETRESET: return ErrorKind.connectionReset;
        case ECONNREFUSED: return ErrorKind.connectionRefused;
        case EINVAL: return ErrorKind.invalidArgument;
        case ESRCH, ECHILD: return ErrorKind.noProcess;
        case EHOSTUNREACH, ENETUNREACH, ENETDOWN: return ErrorKind.unreachable;
        version (Posix)
        {
            case EHOSTDOWN: return ErrorKind.unreachable;
        }
        case ETIMEDOUT: return ErrorKind.timedOut;
        case EADDRINUSE: return ErrorKind.addressInUse;
        case EADDRNOTAVAIL: return ErrorKind.addressUnavailable;
        case EMFILE, ENFILE, ENOBUFS, ENOMEM: return ErrorKind.resourceExhausted;
        case EAFNOSUPPORT, EPROTONOSUPPORT, ENOPROTOOPT, EOPNOTSUPP:
            return ErrorKind.unsupported;
        default: return ErrorKind.other;
    }
}

///
@("sys.errorKinds.errno")
@safe pure nothrow @nogc unittest
{
    import core.stdc.errno : EAGAIN, ECANCELED, ECONNRESET, EIO, ENOENT, EPIPE, ESRCH;

    assert(errnoKind(ENOENT) == ErrorKind.notFound);
    assert(errnoKind(ECANCELED) == ErrorKind.cancelled);
    assert(errnoKind(EAGAIN) == ErrorKind.wouldBlock);
    // A broken pipe is the writer's view of a reset connection.
    assert(errnoKind(EPIPE) == ErrorKind.connectionReset);
    assert(errnoKind(ECONNRESET) == ErrorKind.connectionReset);
    assert(errnoKind(ESRCH) == ErrorKind.noProcess);
    // Codes nobody branches on stay unclassified.
    assert(errnoKind(EIO) == ErrorKind.other);
    assert(errnoKind(0) == ErrorKind.other);
}

@("sys.errorKinds.errno.network")
@safe pure nothrow @nogc unittest
{
    import core.stdc.errno;

    // The codes a connecting or listening socket reports (EHN14).
    assert(errnoKind(EHOSTUNREACH) == ErrorKind.unreachable);
    assert(errnoKind(ENETUNREACH) == ErrorKind.unreachable);
    assert(errnoKind(ENETDOWN) == ErrorKind.unreachable);
    version (Posix)
        assert(errnoKind(.EHOSTDOWN) == ErrorKind.unreachable);
    assert(errnoKind(ETIMEDOUT) == ErrorKind.timedOut);
    assert(errnoKind(EADDRINUSE) == ErrorKind.addressInUse);
    assert(errnoKind(EADDRNOTAVAIL) == ErrorKind.addressUnavailable);
    assert(errnoKind(ECONNREFUSED) == ErrorKind.connectionRefused);
    assert(errnoKind(ECONNABORTED) == ErrorKind.connectionReset);
    assert(errnoKind(EMFILE) == ErrorKind.resourceExhausted);
    assert(errnoKind(ENOBUFS) == ErrorKind.resourceExhausted);
    assert(errnoKind(EAFNOSUPPORT) == ErrorKind.unsupported);
}

/**
The kind of a Win32 error code (`GetLastError`) or a Winsock error code
(`WSAGetLastError`). The two ranges do not overlap, so one table serves both.
*/
ErrorKind win32Kind(uint code) @safe pure nothrow @nogc
{
    switch (code)
    {
        case 2, 3: return ErrorKind.notFound;           // FILE_ / PATH_NOT_FOUND
        case 5: return ErrorKind.permission;            // ACCESS_DENIED
        case 32, 33: return ErrorKind.busy;             // SHARING_ / LOCK_VIOLATION
        case 80, 183: return ErrorKind.exists;          // FILE_EXISTS, ALREADY_EXISTS
        case 87, 10_022: return ErrorKind.invalidArgument; // INVALID_PARAMETER, WSAEINVAL
        case 109, 232: return ErrorKind.connectionReset; // BROKEN_PIPE, NO_DATA
        case 145: return ErrorKind.notEmpty;            // DIR_NOT_EMPTY
        case 206: return ErrorKind.nameTooLong;         // FILENAME_EXCED_RANGE
        case 267: return ErrorKind.notADirectory;       // DIRECTORY
        case 995, 1223: return ErrorKind.cancelled;     // OPERATION_ABORTED, CANCELLED
        case 10_035: return ErrorKind.wouldBlock;       // WSAEWOULDBLOCK
        case 10_053, 10_054: return ErrorKind.connectionReset; // WSAECONNABORTED, WSAECONNRESET
        case 64, 1236, 10_052: return ErrorKind.connectionReset; // NETNAME_DELETED, CONNECTION_ABORTED, WSAENETRESET
        case 10_061, 1225: return ErrorKind.connectionRefused; // WSAECONNREFUSED, CONNECTION_REFUSED
        case 1231, 1232, 10_050, 10_051, 10_064, 10_065: // NETWORK_ / HOST_UNREACHABLE,
            return ErrorKind.unreachable; // WSAENETDOWN, -NETUNREACH, -HOSTDOWN, -HOSTUNREACH
        case 121, 1460, 10_060: return ErrorKind.timedOut; // SEM_TIMEOUT, TIMEOUT, WSAETIMEDOUT
        case 10_048: return ErrorKind.addressInUse;     // WSAEADDRINUSE
        case 10_049: return ErrorKind.addressUnavailable; // WSAEADDRNOTAVAIL
        case 4, 8, 14, 10_024, 10_055: // TOO_MANY_OPEN_FILES, NOT_ENOUGH_MEMORY,
            return ErrorKind.resourceExhausted; // OUTOFMEMORY, WSAEMFILE, WSAENOBUFS
        case 50, 10_042, 10_043, 10_045, 10_047: // NOT_SUPPORTED, WSAENOPROTOOPT,
            return ErrorKind.unsupported; // WSAEPROTONOSUPPORT, WSAEOPNOTSUPP, WSAEAFNOSUPPORT
        default: return ErrorKind.other;
    }
}

///
@("sys.errorKinds.win32")
@safe pure nothrow @nogc unittest
{
    assert(win32Kind(2) == ErrorKind.notFound);
    assert(win32Kind(995) == ErrorKind.cancelled);
    assert(win32Kind(10_054) == ErrorKind.connectionReset);
    assert(win32Kind(10_061) == ErrorKind.connectionRefused);
    assert(win32Kind(10_065) == ErrorKind.unreachable);
    assert(win32Kind(10_060) == ErrorKind.timedOut);
    assert(win32Kind(10_048) == ErrorKind.addressInUse);
    assert(win32Kind(10_049) == ErrorKind.addressUnavailable);
    assert(win32Kind(10_047) == ErrorKind.unsupported);
    assert(win32Kind(1) == ErrorKind.other); // INVALID_FUNCTION
}
