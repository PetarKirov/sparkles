/**
The bytes beneath HTTP: a stream that is plain or encrypted, and the connection
that an upgrade hands to its caller.
*/
module sparkles.http.stream;

import core.lifetime : move;

import sparkles.base.memory_source : SourcedArray;
import sparkles.event_horizon.address : SockAddr;
import sparkles.event_horizon.errors : ioOk, IoResult;
import sparkles.event_horizon.net : SendResult;
import sparkles.http.signal : Signal;
import sparkles.tls.errors : TlsError;
import sparkles.tls.stream : TlsStream;

/// A stream of the network `N`, with or without TLS. Which one is known when it runs.
struct HttpStream(N, X)
{
    private alias Plain = N.Stream;
    private alias Secure = TlsStream!(N.Stream, X);

    private Plain _plain;
    private Secure _secure;
    private bool _isSecure;

    @disable this(this);

    ///
    this(Plain stream)
    {
        _plain = move(stream);
    }

    /// ditto
    this(Secure stream)
    {
        _secure = move(stream);
        _isSecure = true;
    }

    /// Whether the bytes are encrypted.
    bool isSecure() const => _isSecure;

    /// Parks until at least one byte is there. Zero is the peer's end.
    IoResult!uint recvInto(scope ubyte[] memory)
        => _isSecure ? _secure.recvInto(memory) : _plain.recvInto(memory);

    /// Sends the segments in order as if they were one.
    SendResult sendAll(scope const(ubyte)[][] segments...)
        => _isSecure ? _secure.sendAll(segments) : _plain.sendAll(segments);

    /// Ends the sending direction after everything sent.
    IoResult!void shutdownSend() => _isSecure ? _secure.shutdownSend() : _plain.shutdownSend();

    ///
    IoResult!SockAddr localAddress() const => _isSecure ? _secure.localAddress() : _plain.localAddress();

    ///
    IoResult!SockAddr peerAddress() const => _isSecure ? _secure.peerAddress() : _plain.peerAddress();

    /// Closes, after a goodbye with TLS; idempotent.
    void close()
    {
        if (_isSecure)
            _secure.close();
        else
            _plain.close();
    }

    /// Closes at once. With TLS the peer sees that the connection was cut.
    package void drop()
    {
        destroy(_secure);
        _plain.close();
    }

    /// Why TLS failed; of the kind `none` if it did not.
    TlsError tlsError() const => _isSecure ? _secure.error : TlsError.init;

    /// Whether the transport ended before the peer said with TLS that it was finished.
    bool isTruncated() const => _isSecure && _secure.isTruncated;
}

/// Where the connections are counted that their owners close themselves.
package struct Account
{
    Signal* news; /// told when one is closed
    private uint _returned;

@safe nothrow @nogc:
    void giveBack()
    {
        ++_returned;
        news.tell();
    }

    uint takeReturned()
    {
        const n = _returned;
        _returned = 0;
        return n;
    }
}

/**
A connection that the server of an [upgrade](docs/specs/http/client.md) handed over.
It is a byte stream of its caller, and the first bytes that it receives are those
that came behind the head of the response. No limit or deadline of HTTP applies.
Until it is closed it is one of the connections that its client may have, and it must not
outlive that client.
*/
struct HttpConnection(N, X)
{
    private HttpStream!(N, X) _stream;
    private SourcedArray!ubyte _early;
    private size_t _taken;
    private Account* _account;

    @disable this(this);

    package this(HttpStream!(N, X) stream, SourcedArray!ubyte early, Account* account)
    {
        _stream = move(stream);
        _early = move(early);
        _account = account;
    }

    ~this()
    {
        if (_account is null)
            return;
        _stream.drop();
        _account.giveBack();
        _account = null;
    }

    /// Parks until at least one byte is there. Zero is the peer's end.
    IoResult!uint recvInto(scope ubyte[] memory)
    in (memory.length > 0, "zero bytes received would mean the end of the stream")
    {
        const rest = _early.length - _taken;
        if (rest == 0)
            return _stream.recvInto(memory);
        const n = rest < memory.length ? rest : memory.length;
        memory[0 .. n] = _early[][_taken .. _taken + n];
        _taken += n;
        if (_taken == _early.length)
            destroy(_early);
        if (_early.length == 0)
            _taken = 0;
        return ioOk(cast(uint) n);
    }

    /// As those of $(LREF HttpStream).
    SendResult sendAll(scope const(ubyte)[][] segments...) => _stream.sendAll(segments);
    /// ditto
    IoResult!void shutdownSend() => _stream.shutdownSend();
    /// ditto
    IoResult!SockAddr localAddress() const => _stream.localAddress();
    /// ditto
    IoResult!SockAddr peerAddress() const => _stream.peerAddress();
    /// ditto
    bool isSecure() const => _stream.isSecure;
    /// ditto
    bool isTruncated() const => _stream.isTruncated;
    /// ditto
    TlsError tlsError() const => _stream.tlsError;

    /// Closes; idempotent.
    void close()
    {
        if (_account is null)
            return;
        _stream.close();
        destroy(_early);
        _taken = 0;
        _account.giveBack();
        _account = null;
    }
}
