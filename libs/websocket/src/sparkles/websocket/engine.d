/**
The protocol engine for one WebSocket, as a client or as a server (sections 4 and
5 of `docs/specs/websocket/SPEC.md`). It performs no I/O, reads no clock and asks
for no randomness: received bytes, random bytes and commands go in, events and
bytes to send come out.
*/
module sparkles.websocket.engine;

import sparkles.base.memory_source : MemorySource, SourcedArray;
import sparkles.base.text.utf8 : indexOfInvalidUtf8;
import sparkles.websocket.errors : callerErr, isSendable, WsCode, WsErrorKind, WsError, wsErr, wsOk, WsResult;
import sparkles.websocket.utf8 : Utf8Reader;

/// Which side this is. Only a client masks what it sends.
enum WsRole : ubyte
{
    client, ///
    server, ///
}

/// What a message holds.
enum WsType : ubyte
{
    text = 1,   /// UTF-8, which is checked
    binary = 2, ///
}

/// What a call of `receive` found. At most one thing per call.
enum WsEvent : ubyte
{
    needInput, /// nothing: call again with more bytes
    begin,     /// a message begins; `type` says which
    data,      /// bytes of it; a character of a text may be cut
    end,       /// it is complete
    ping,      /// `data` came with it, and the answer is queued
    pong,      /// ditto, without an answer
    closed,    /// the other side said goodbye: `closeCode` and `closeReason`
    truncated, /// the transport ended without that
    failed,    /// the other side broke the protocol or a limit: `error`
}

/// ditto
struct WsReceived
{
    WsEvent event;       ///
    size_t consumed;     /// bytes of the input that are done with
    const(ubyte)[] data; /// with `data`: a part of the input
}

/// The rows of WSF6 that the engine checks.
struct WsLimits
{
    ulong messageBytes = ulong.max; /// WSL2
    uint misbehaviour = 1000;       /// WSL3; `restoreBudget` gives it back
    uint frameBytes = 16 * 1024;    /// WSL5
}

/// ditto
alias WsClientEngine = WsEngine!(WsRole.client);
/// ditto
alias WsServerEngine = WsEngine!(WsRole.server);

/// Slices to send in one call, in this order.
struct WsPending
{
    private const(ubyte)[][2] _slices;
    private size_t _length;

@safe pure nothrow @nogc:
    ///
    const(ubyte[])[] opSlice() const return => _slices[0 .. _length];

    /// The bytes in all of them.
    size_t bytes() const scope => _slices[0].length + _slices[1].length;

    private void add(return scope const(ubyte)[] slice) scope @trusted
    {
        if (slice.length)
            _slices[_length++] = slice;
    }
}

private enum Opcode : ubyte
{
    continuation = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10,
}

private enum largestControl = 125;

/// ditto
struct WsEngine(WsRole role_)
{
    enum WsRole role = role_; ///
    private enum masksOutput = role == WsRole.client;

    private
    {
        WsLimits _limits;

        // The frame that is being received.
        ubyte[14] _head;
        ubyte _headLength;
        bool _inPayload, _isFinal;
        Opcode _opcode;
        ulong _left;          // of its payload
        ubyte _maskAt;
        ubyte[4] _mask;
        ubyte[largestControl] _control;
        ubyte _controlLength;

        // The message that it belongs to.
        bool _isOpen, _isBadText;
        WsType _type;
        ulong _messageBytes;
        Utf8Reader _text;

        uint _spent;
        WsEvent _ending; // or `needInput` while there is none
        WsError _error;
        WsCode _closeCode;

        // What is sent: a frame, and what becomes the next ones.
        ubyte[14] _frameHead;
        ubyte _frameHeadLength;
        const(ubyte)[] _framePayload;
        size_t _frameSent;
        bool _hasFrame;
        Opcode _frameOpcode;
        ubyte[largestControl] _frameControl;
        SourcedArray!ubyte _masked;

        bool _closing, _closeDue, _closeSent, _pongDue, _pingDue, _awaitsPong;
        ubyte[largestControl] _closePayload, _pongPayload, _pingPayload;
        ubyte _closeLength, _pongLength, _pingLength;

        const(ubyte)[] _piece; // lent by the program
        bool _hasPiece, _pieceEnds, _isCut;
        bool _sendsMessage, _sentBegin;
        WsType _sendType;
        Utf8Reader _sendText;

        static if (masksOutput)
        {
            ubyte[256] _random;
            ushort _randomLeft;
        }
    }

@safe pure nothrow @nogc:
    @disable this(this);

    ///
    this(WsLimits limits, return scope MemorySource memory = MemorySource.init)
    {
        _limits = limits;
        if (_limits.frameBytes == 0)
            _limits.frameBytes = 1;
        _masked = SourcedArray!ubyte(memory);
    }

    // ── receiving ───────────────────────────────────────────────────────────

    /**
    Takes received bytes, unmasks them where they are (WSF2), and returns what they
    mean. Present the bytes that were not consumed again, with later ones behind
    them, until the event is `needInput`. An event can come without input. After
    `closed`, `truncated` or `failed` every call returns the same.
    */
    WsReceived receive(return scope ubyte[] input)
    {
        if (_ending != WsEvent.needInput)
            return WsReceived(_ending);
        if (_isBadText)
            return WsReceived(violate(WsCode.invalidPayload, "a text is not UTF-8"));
        size_t used;
        for (;;)
        {
            if (!_inPayload)
            {
                if (used == input.length)
                    return WsReceived(WsEvent.needInput, used);
                _head[_headLength++] = input[used++];
                if (auto rule = readHead())
                    return WsReceived(violate(WsCode.protocolError, rule), used);
                if (!_inPayload)
                    continue;
                const event = beginFrame();
                if (event != WsEvent.needInput)
                    return WsReceived(event, used);
            }
            if (_left == 0)
            {
                _inPayload = false;
                _headLength = 0;
                const event = endFrame();
                if (event == WsEvent.ping || event == WsEvent.pong)
                    return WsReceived(event, used, controlPayload);
                if (event != WsEvent.needInput)
                    return WsReceived(event, used);
                continue;
            }
            const rest = input.length - used;
            if (rest == 0)
                return WsReceived(WsEvent.needInput, used);
            const n = rest < _left ? rest : cast(size_t) _left;
            auto part = input[used .. used + n];
            used += n;
            _left -= n;
            static if (role == WsRole.server)
                _maskAt = xor(part, part, _mask, _maskAt);
            if (_opcode >= Opcode.close)
            {
                _control[_controlLength .. _controlLength + n] = part;
                _controlLength += n;
                continue;
            }
            if (_closing) // WSC1
                continue;
            if (_type == WsType.text)
            {
                const good = _text.read(part);
                if (good < n)
                {
                    // The same bytes are reported however they were cut.
                    _isBadText = true;
                    if (good == 0)
                        return WsReceived(violate(WsCode.invalidPayload, "a text is not UTF-8"), used);
                    return WsReceived(WsEvent.data, used, part[0 .. good]);
                }
            }
            return WsReceived(WsEvent.data, used, part);
        }
    }

    /// The transport ended, in order or not. Returns how the conversation ended.
    WsEvent transportEnded()
    {
        if (_ending == WsEvent.needInput)
        {
            _ending = WsEvent.truncated;
            _error = WsError(WsErrorKind.truncated, rule: "the connection ended without a goodbye");
            dropOutput();
        }
        return _ending;
    }

    /// The type of the message that began last.
    WsType type() const scope => _type;

    /// Bytes of the current frame that are still to come.
    ulong frameBytesLeft() const scope => _inPayload && _opcode < Opcode.close ? _left : 0;

    /// The code of the other side's goodbye, or `none` if it gave none (WSC2).
    WsCode closeCode() const scope => _closeCode;

    /// Its reason, in UTF-8.
    const(char)[] closeReason() const return
        => _ending == WsEvent.closed && _controlLength > 2 ? cast(const(char)[]) _control[2 .. _controlLength] : null;

    /// The failure after an ending.
    WsError error() const scope => _error;

    /// WSL3 is a number per minute, and the engine has no clock: call this when a
    /// minute has passed.
    void restoreBudget()
    {
        _spent = 0;
    }

    /// Ends the conversation because of the other side, such as for a message that is
    /// larger than the program reads.
    void refuse(WsCode code, string rule)
    in (isSendable(code))
    {
        if (_ending == WsEvent.needInput)
            cast(void) violate(code, rule);
    }

    private const(ubyte)[] controlPayload() const return scope @trusted => _control[0 .. _controlLength];

    // WSF1, as early as the bytes allow. Sets `_inPayload` when the head is complete.
    private string readHead()
    {
        const n = _headLength;
        const first = _head[0];
        if (n == 1)
        {
            if (first & 0x70)
                return "a reserved bit is set";
            const opcode = first & 15;
            if (opcode > Opcode.binary && opcode < Opcode.close || opcode > Opcode.pong)
                return "a frame has an unknown type";
            _opcode = cast(Opcode) opcode;
            _isFinal = (first & 0x80) != 0;
            if (opcode >= Opcode.close)
                return _isFinal ? null : "a control frame is split";
            if (opcode == Opcode.continuation)
                return _isOpen ? null : "a frame continues no message";
            return _isOpen ? "a message begins inside another" : null;
        }
        const isMasked = (_head[1] & 0x80) != 0;
        const length = _head[1] & 0x7f;
        if (n == 2)
        {
            if (isMasked != (role == WsRole.server))
                return isMasked ? "a frame of a server is masked" : "a frame of a client is not masked";
            if (_opcode >= Opcode.close && length > largestControl)
                return "a control frame is longer than 125 bytes";
        }
        const lengthEnd = length < 126 ? 2 : length == 126 ? 4 : 10;
        if (n == lengthEnd)
        {
            _left = length < 126 ? length : 0;
            foreach (b; _head[2 .. lengthEnd])
                _left = _left << 8 | b;
            if (_left > long.max)
                return "a length has its highest bit set";
            if (length == 126 && _left < 126 || length == 127 && _left <= ushort.max)
                return "a length is not in its shortest form";
        }
        static if (role == WsRole.server)
        {
            if (n == lengthEnd + 4)
            {
                _mask = _head[lengthEnd .. lengthEnd + 4][0 .. 4];
                _maskAt = 0;
                _inPayload = true;
            }
        }
        else
            _inPayload = n == lengthEnd;
        return null;
    }

    private WsEvent beginFrame()
    {
        if (_opcode >= Opcode.close)
        {
            _controlLength = 0;
            return WsEvent.needInput;
        }
        const begins = _opcode != Opcode.continuation;
        if (begins)
        {
            _isOpen = true;
            _type = cast(WsType) _opcode;
            _messageBytes = 0;
            _text = Utf8Reader.init;
        }
        if (_closing)
            return WsEvent.needInput;
        if (!_isFinal && _left < 16 && !spend())
            return WsEvent.failed;
        if (_left > _limits.messageBytes - _messageBytes)
            return violate(WsCode.messageTooBig, "a message is too large");
        _messageBytes += _left;
        return begins ? WsEvent.begin : WsEvent.needInput;
    }

    private WsEvent endFrame()
    {
        switch (_opcode)
        {
            case Opcode.ping:
                if (!spend())
                    return WsEvent.failed;
                _pongDue = true; // WSF5: the latest
                _pongLength = _controlLength;
                _pongPayload[0 .. _controlLength] = _control[0 .. _controlLength];
                return WsEvent.ping;
            case Opcode.pong:
                if (!_awaitsPong && !spend())
                    return WsEvent.failed;
                _awaitsPong = false;
                return WsEvent.pong;
            case Opcode.close:
                return readClose();
            default:
                if (!_isFinal)
                    return WsEvent.needInput;
                _isOpen = false;
                if (_closing)
                    return WsEvent.needInput;
                if (_type == WsType.text && !_text.isComplete)
                    return violate(WsCode.invalidPayload, "a text ends inside a character");
                return WsEvent.end;
        }
    }

    private WsEvent readClose()
    {
        if (_controlLength == 1)
            return violate(WsCode.protocolError, "a close frame has half a code");
        if (_controlLength >= 2)
        {
            _closeCode = cast(WsCode)(_control[0] << 8 | _control[1]);
            if (!isSendable(_closeCode))
            {
                _closeCode = WsCode.none;
                return violate(WsCode.protocolError, "a close frame has a code that may not be sent");
            }
            const reason = cast(const(char)[]) _control[2 .. _controlLength];
            if (indexOfInvalidUtf8(reason) != reason.length)
            {
                _closeCode = WsCode.none;
                return violate(WsCode.invalidPayload, "the reason of a close frame is not UTF-8");
            }
        }
        queueClose(_closeCode, null);
        _error = WsError(WsErrorKind.closed, _closeCode, rule: "the other side closed");
        return _ending = WsEvent.closed;
    }

    // WSL3.
    private bool spend()
    {
        if (_spent++ < _limits.misbehaviour)
            return true;
        cast(void) violate(WsCode.policyViolation, "too many pings or tiny frames");
        return false;
    }

    private WsEvent violate(WsCode code, string rule)
    {
        queueClose(code, null);
        _error = WsError(WsErrorKind.failed, code, rule: rule);
        return _ending = WsEvent.failed;
    }

    // ── sending ─────────────────────────────────────────────────────────────

    /// Whether $(LREF send) takes a piece now.
    bool takesData() const scope => !_hasPiece && !isClosing;

    /// Whether this side has said goodbye, or has to.
    bool isClosing() const scope => _closing || _ending != WsEvent.needInput;

    /**
    Hands in a message, or a piece of one that `isEnd` completes. All pieces of a
    message have its type. The engine borrows the bytes until they are sent:
    $(LREF takesData) is true again then. It splits them into frames, between which
    pongs and pings find room.
    */
    WsResult!void send(WsType type, const(ubyte)[] piece, bool isEnd = true)
    {
        if (isClosing)
            return wsErr!void(_ending == WsEvent.needInput ? WsError(WsErrorKind.invalidCall, rule: "the WebSocket is closed")
                : _error);
        if (_hasPiece)
            return callerErr("the piece before is not sent yet");
        if (_sendsMessage && type != _sendType)
            return callerErr("the pieces of a message have one type");
        if (type == WsType.text)
        {
            auto text = _sendsMessage ? _sendText : Utf8Reader.init;
            if (text.read(piece) != piece.length || isEnd && !text.isComplete)
                return callerErr("the text is not UTF-8");
            _sendText = text;
        }
        static if (masksOutput)
        {
            const size_t wanted = piece.length < _limits.frameBytes ? piece.length : _limits.frameBytes;
            _masked.truncate(0);
            if (!_masked.reserve(wanted))
                return wsErr!void(WsError(WsErrorKind.outOfMemory));
        }
        if (!_sendsMessage)
        {
            _sendsMessage = true;
            _sentBegin = false;
            _sendType = type;
        }
        if (piece.length == 0 && !isEnd)
            return wsOk();
        _piece = piece;
        _pieceEnds = isEnd;
        _hasPiece = true;
        return wsOk();
    }

    /// Whether a piece that was handed in is not sent completely.
    bool holdsPiece() const scope => _hasPiece || _isCut;

    /**
    Takes a message back that was handed in whole, for a caller that gives up. False
    if a part of it has left: nothing that the other side understands can follow
    then, and the connection is of no use.
    */
    bool takeBack()
    {
        if (!_hasPiece)
            return true;
        const isFirst = _hasFrame && (_frameOpcode == Opcode.text || _frameOpcode == Opcode.binary);
        if (_sentBegin && !(isFirst && _frameSent == 0))
            return false;
        if (isFirst)
        {
            _hasFrame = false;
            _framePayload = null;
        }
        _piece = null;
        _hasPiece = _sendsMessage = _sentBegin = false;
        return true;
    }

    /// Asks the other side for a sign of life. One question can wait at a time.
    WsResult!void ping(scope const(ubyte)[] payload = null)
    {
        if (isClosing)
            return callerErr("the WebSocket is closed");
        if (payload.length > largestControl)
            return callerErr("a ping has more than 125 bytes");
        if (_pingDue)
            return callerErr("the ping before is not sent yet");
        _pingPayload[0 .. payload.length] = payload;
        _pingLength = cast(ubyte) payload.length;
        _pingDue = true;
        return wsOk();
    }

    /**
    Says goodbye (WSC1). Nothing else is sent after the frame that is on its way, and
    messages that still arrive are dropped. `receive` ends with the answer.
    */
    WsResult!void close(WsCode code = WsCode.normal, scope const(char)[] reason = null)
    {
        if (isClosing)
            return callerErr("the WebSocket is closed");
        if (!isSendable(code) && (code != WsCode.none || reason.length))
            return callerErr("the code may not be sent");
        if (reason.length > largestControl - 2 || indexOfInvalidUtf8(reason) != reason.length)
            return callerErr("the reason is longer than 123 bytes, or not UTF-8");
        queueClose(code, reason);
        return wsOk();
    }

    /**
    What can be sent now. The slices stay as they are until $(LREF sent) has covered
    them. A client that needs random bytes first gives nothing: see
    $(LREF needsRandom).
    */
    WsPending pending() return scope @trusted
    {
        WsPending all;
        if (!_hasFrame)
            prepareFrame();
        if (!_hasFrame)
            return all;
        if (_frameSent < _frameHeadLength)
        {
            all.add(_frameHead[_frameSent .. _frameHeadLength]);
            all.add(_framePayload);
        }
        else
            all.add(_framePayload[_frameSent - _frameHeadLength .. $]);
        return all;
    }

    /// Whether there is anything to send.
    bool hasPending() const scope => _hasFrame || _closeDue || !isClosing && (_pongDue || _pingDue || _hasPiece);

    /// The first `n` bytes of the slices have left.
    void sent(size_t n)
    {
        _frameSent += n;
        const length = _frameHeadLength + _framePayload.length;
        assert(_hasFrame && _frameSent <= length || n == 0, "more was sent than was pending");
        if (!_hasFrame || _frameSent < length)
            return;
        _hasFrame = false;
        _framePayload = null;
        _closeSent |= _frameOpcode == Opcode.close;
        if (_piece.length == 0 && _frameOpcode < Opcode.close)
            _hasPiece = false;
        else if (isClosing && _hasPiece)
            giveUpPiece();
    }

    /// Whether everything that this side has to say was sent, its goodbye included.
    bool isCloseSent() const scope => _closeSent;

    static if (masksOutput)
    {
        /// WSF4: whether nothing can be sent before $(LREF addRandom).
        bool needsRandom() const scope => _randomLeft < 4;

        /// Room for random bytes.
        size_t randomRoom() const scope => _random.length - _randomLeft;

        /// Gives bytes from the system's secure random source. Each is used once.
        void addRandom(scope const(ubyte)[] bytes)
        in (bytes.length <= randomRoom)
        {
            _random[_randomLeft .. _randomLeft + bytes.length] = bytes;
            _randomLeft += bytes.length;
        }
    }

    private void prepareFrame()
    {
        static if (masksOutput)
            if (_randomLeft < 4)
                return;
        if (_closeDue)
        {
            _closeDue = false;
            _pongDue = _pingDue = false;
            prepareControl(Opcode.close, _closePayload[0 .. _closeLength]);
        }
        else if (isClosing)
            return;
        else if (_pongDue)
        {
            _pongDue = false;
            prepareControl(Opcode.pong, _pongPayload[0 .. _pongLength]);
        }
        else if (_pingDue)
        {
            _pingDue = false;
            _awaitsPong = true;
            prepareControl(Opcode.ping, _pingPayload[0 .. _pingLength]);
        }
        else if (_hasPiece)
            prepareData();
    }

    private void prepareControl(Opcode opcode, scope const(ubyte)[] payload) @trusted
    {
        const mask = writeHead(opcode, true, payload.length);
        static if (masksOutput)
            cast(void) xor(_frameControl[0 .. payload.length], payload, mask, 0);
        else
            _frameControl[0 .. payload.length] = payload;
        _framePayload = _frameControl[0 .. payload.length];
    }

    private void prepareData() @trusted
    {
        const n = _piece.length < _limits.frameBytes ? _piece.length : _limits.frameBytes;
        const isLast = n == _piece.length;
        const mask = writeHead(_sentBegin ? Opcode.continuation : cast(Opcode) _sendType, isLast && _pieceEnds, n);
        static if (masksOutput)
        {
            _masked.truncate(0);
            cast(void) _masked.put(_piece[0 .. n]); // `send` made the room
            cast(void) xor(_masked[], _masked[], mask, 0);
            _framePayload = _masked[];
        }
        else
            _framePayload = _piece[0 .. n];
        _piece = _piece[n .. $];
        _sentBegin = true;
        if (isLast && _pieceEnds)
            _sendsMessage = false;
    }

    // Returns the mask, which a server has no use for.
    private ubyte[4] writeHead(Opcode opcode, bool isFinal, size_t length)
    {
        ubyte[4] mask;
        _hasFrame = true;
        _frameSent = 0;
        _frameOpcode = opcode;
        _frameHead[0] = cast(ubyte)(opcode | (isFinal ? 0x80 : 0));
        size_t n = 2;
        const bytes = length < 126 ? 0 : length <= ushort.max ? 2 : 8;
        _frameHead[1] = cast(ubyte)((bytes == 0 ? length : bytes == 2 ? 126 : 127) | (masksOutput ? 0x80 : 0));
        foreach_reverse (i; 0 .. bytes)
            _frameHead[n++] = cast(ubyte)(cast(ulong) length >> i * 8);
        static if (masksOutput)
        {
            _randomLeft -= 4;
            mask = _random[_randomLeft .. _randomLeft + 4][0 .. 4];
            _frameHead[n .. n + 4] = mask;
            n += 4;
        }
        _frameHeadLength = cast(ubyte) n;
        return mask;
    }

    private void queueClose(WsCode code, scope const(char)[] reason)
    {
        if (_closing)
            return;
        _closing = _closeDue = true;
        _closeLength = 0;
        if (code == WsCode.none)
            return;
        _closePayload[0] = cast(ubyte)(code >> 8);
        _closePayload[1] = code & 0xff;
        _closePayload[2 .. 2 + reason.length] = cast(const(ubyte)[]) reason;
        _closeLength = cast(ubyte)(2 + reason.length);
    }

    private void giveUpPiece()
    {
        _isCut |= _hasPiece;
        _hasPiece = false;
        _piece = null;
    }

    private void dropOutput()
    {
        giveUpPiece();
        _closeDue = _pongDue = _pingDue = _hasFrame = false;
        _framePayload = null;
    }
}

/// Combines bytes with a mask from its place `at` on, and returns the next place.
/// `to` may be `from`.
private ubyte xor(scope ubyte[] to, scope const(ubyte)[] from, in ubyte[4] mask, ubyte at) @trusted pure nothrow @nogc
in (to.length == from.length)
{
    import core.stdc.string : memcpy;

    ubyte[8] turned;
    foreach (i, ref b; turned)
        b = mask[(at + i) & 3];
    ulong word, key;
    memcpy(&key, turned.ptr, 8);
    size_t i;
    for (; i + 8 <= from.length; i += 8)
    {
        memcpy(&word, from.ptr + i, 8);
        word ^= key;
        memcpy(to.ptr + i, &word, 8);
    }
    for (; i < from.length; ++i)
        to[i] = from[i] ^ turned[i & 7];
    return (at + from.length) & 3;
}

/// The mask goes on where it was, at every length and place.
@("engine.xor")
@safe pure nothrow @nogc unittest
{
    static immutable ubyte[4] mask = [1, 2, 4, 8];
    ubyte[40] zero;
    foreach (length; 0 .. 40)
        foreach (cut; 0 .. length + 1)
        {
            ubyte[40] got;
            const at = xor(got[0 .. cut], zero[0 .. cut], mask, 0);
            cast(void) xor(got[cut .. length], zero[cut .. length], mask, at);
            foreach (i, b; got[0 .. length])
                assert(b == mask[i & 3]);
        }
}
