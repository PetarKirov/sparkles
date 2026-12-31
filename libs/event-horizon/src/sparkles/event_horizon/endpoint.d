/// Native endpoint queries, usable from callbacks without a fiber runtime.
module sparkles.event_horizon.endpoint;

version (Posix):

import core.stdc.errno : errno;
import core.sys.posix.sys.socket : getsockname, sockaddr, socklen_t;
import sparkles.event_horizon.net : SockAddr;
import sparkles.event_horizon.io : Stream, Listener, DgramSocket;
import sparkles.event_horizon.errors : IoResult, OpKind, IoErrorStage, ioOk, ioErr;

/// Returns the native local address, including the ephemeral port assigned by
/// bind. The socket is borrowed; no ownership transfer or scheduler is needed.
IoResult!SockAddr localAddress(H)(ref H handle)
if (is(H == Stream) || is(H == Listener) || is(H == DgramSocket))
{
    SockAddr address;
    socklen_t size = cast(socklen_t) address.storage.length;
    const result = (() @trusted => getsockname(handle.fd,
        cast(sockaddr*) address.storage.ptr, &size))();
    if (result != 0)
        return ioErr!SockAddr(errno, OpKind.none, IoErrorStage.completion, "getsockname");
    address.len = size;
    return ioOk(address);
}

@("endpoint.localAddress.invalidDescriptor")
@safe nothrow @nogc
unittest
{
    Listener invalid;
    assert(localAddress(invalid).hasError);
}
