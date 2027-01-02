/**
The protocol engine for one HTTP/1.1 connection, as a client or as a server
(`docs/specs/http/http1.md`). It performs no I/O: received bytes and commands go
in, events and bytes to send come out.

It handles one exchange at a time. The program pulls events with `receive`, sends
what `pending` gives, and reports with `sent` how much of it left.
*/
module sparkles.http.http1;

import sparkles.http.chunks : ChunkReader;
import sparkles.http.errors : callerErr, httpErr, HttpError, HttpErrorKind, HttpLimit, httpOk, HttpPhase,
    HttpResult, Processed;
import sparkles.http.fields : Fields, isDroppedFromTrailers, Span;
import sparkles.http.framing : bodyLength, BodyEnd, RequestKind, Role;
import sparkles.http.limits : ClientLimits, ServerLimits;
import sparkles.http.lines : LineReader, LineResult, LineRules, nextLine, readFields;
import sparkles.base.memory_source : MemorySource, SourcedArray;
import sparkles.http.states : SideEvent, SideState, step;
import sparkles.http.syntax : equalsIgnoringCase, isBlank, isDigit, isText, isToken, ListElements;
import sparkles.http.url : Host, HostKind, Origin, readAuthority;

/// What a call of `receive` found. At most one thing per call.
enum Http1Event : ubyte
{
    needInput,  /// nothing: call again with more bytes
    head,       /// the head of a request, or the final head of a response
    interim,    /// a response before the final one; its head is valid until more bytes are given
    data,       /// bytes of the body
    trailers,   /// fields behind the body: `trailers`
    end,        /// the message is complete
    paused,     /// the bytes belong to a later request, which waits for the response
    handedOver, /// the bytes belong to the other protocol, and so do all that follow
    closed,     /// the peer ended its direction, or sent what nobody asked for
    failed,     /// `error` says why; the connection has to be closed
}

/// ditto
struct Received
{
    Http1Event event;     ///
    size_t consumed;      /// bytes of the input that are done with
    const(ubyte)[] data;  /// with `data`: a part of the input
}

/// How long the body is that this side sends.
struct BodySize
{
    private enum Kind : ubyte { none, known, unknown }

    private Kind _kind;
    private ulong _length;

@safe pure nothrow @nogc:
    /// There is no body.
    enum BodySize none = BodySize.init;
    /// It ends when the program says so.
    enum BodySize unknown = BodySize(Kind.unknown);

    /// It has this many bytes.
    static BodySize of(ulong length) => BodySize(Kind.known, length);
}

/// How a request names its target.
enum TargetForm : ubyte
{
    path,     /// path and query, or an asterisk: to an origin server
    absolute, /// the whole URL: to a proxy
    tunnel,   /// host and port, with the method `CONNECT`: to a proxy
}

/// The first line of a request, and what the engine derives fields from.
struct RequestLine
{
    const(char)[] method = "GET"; ///
    const(char)[] target = "/";   /// path and query, as `Url.target` has them
    TargetForm form;              ///
    bool expectsContinue;         /// H1C6: ask before the body is sent
    bool closes;                  /// this is the last request on the connection
    const(char)[] upgrade;        /// H1U1: a protocol to change to, or null
}

/// ditto
alias Http1Client = Http1!(Role.client);
/// ditto
alias Http1Server = Http1!(Role.server);

/// Slices to send in one call, in this order.
struct Pending
{
    private const(ubyte)[][3] _slices;
    private size_t _length;

@safe pure nothrow @nogc:
    ///
    const(ubyte[])[] opSlice() const return => _slices[0 .. _length];

    /// The bytes in all of them.
    size_t bytes() const scope => _slices[0].length + _slices[1].length + _slices[2].length;

    private void add(return scope const(ubyte)[] slice) scope @trusted
    {
        if (slice.length)
            _slices[_length++] = slice;
    }
}

// Writing into the output of an engine, or into a `Measure`.

private @safe pure nothrow @nogc
{
    struct Measure
    {
        size_t length;

    @safe pure nothrow @nogc:
        bool put(scope const(ubyte)[] bytes)
        {
            length += bytes.length;
            return true;
        }
    }

    bool put(Sink)(ref Sink to, scope const(char)[] text) => to.put(cast(const(ubyte)[]) text);

    bool putNumber(Sink)(ref Sink to, ulong value, uint radix)
    {
        char[20] digits;
        size_t at = digits.length;
        do
            digits[--at] = "0123456789abcdef"[cast(size_t)(value % radix)];
        while ((value /= radix) != 0);
        return put(to, digits[at .. $]);
    }

    bool putField(Sink)(ref Sink to, scope const(char)[] name, scope const(char)[] value)
        => put(to, name) && put(to, ": ") && put(to, value) && put(to, "\r\n");

    bool putFields(Sink)(ref Sink to, scope ref const Fields fields)
    {
        foreach (i; 0 .. fields.length)
        {
            const field = fields[i];
            if (!putField(to, field.name, field.value))
                return false;
        }
        return true;
    }

    // H1S2.
    bool putFraming(Sink)(ref Sink to, BodySize size)
    {
        final switch (size._kind)
        {
            case BodySize.Kind.none:
                return true;
            case BodySize.Kind.known:
                return put(to, "Content-Length: ") && putNumber(to, size._length, 10) && put(to, "\r\n");
            case BodySize.Kind.unknown:
                return putField(to, "Transfer-Encoding", "chunked");
        }
    }
}

/// ditto
struct Http1(Role role_)
{
    enum Role role = role_; ///
    private enum isClient = role == Role.client;

    static if (isClient)
        alias Limits = ClientLimits; ///
    else
        alias Limits = ServerLimits; ///

    private
    {
        Limits _limits;

        // What this side receives.
        Fields _fields, _trailers;
        LineReader _lines;
        ChunkReader _chunks;
        SideState _theirs;
        BodyEnd _end;
        ulong _left; // of a body with a known length
        ushort _status;
        ubyte _minor;
        uint _interims;
        bool _headIsOld;       // the next bytes begin another head
        bool _inTrailers, _trailersDue;
        bool _peerCloses, _inputEnded;
        HttpError _error;

        // The request of this exchange, received or sent.
        RequestKind _request;
        Span _method, _target, _path, _query, _authority;
        Host _host;
        ushort _port;
        bool _hasOffer, _expects, _continued;
        char[32] _offer;
        ubyte _offerLength;

        // What this side sends.
        SideState _ours;
        BodySize _size;
        SourcedArray!ubyte _out; // heads and chunk lines
        const(ubyte)[] _data;
        string _tail;
        size_t _outSent;
        bool _lent;      // `pending` gave slices that are not all sent
        bool _bodiless;  // what the program writes as a body is not sent
        bool _weClose, _anySent;
        bool _offered;   // what `pending` gave may be on its way
    }

@safe pure nothrow @nogc:
    @disable this(this);

    ///
    this(Limits limits, return scope MemorySource memory = MemorySource.init)
    {
        _limits = limits;
        _fields = Fields(memory);
        _trailers = Fields(memory);
        _out = SourcedArray!ubyte(memory);
    }

    // ── what was received ───────────────────────────────────────────────────

    /// The fields of the head that was received last. Valid until the next head.
    ref const(Fields) fields() const return => _fields;

    /// The fields behind the body, without those that mean nothing there (HM7).
    ref const(Fields) trailers() const return => _trailers;

    /// Whether the peer's message has the version HTTP/1.1, and not HTTP/1.0.
    bool isHttp11() const scope => _minor == 1;

    /// The failure after the event `failed`.
    HttpError error() const scope => _error;

    /// Whether the peer may have acted on the request (HX19).
    Processed processed() const scope
    {
        if (isClient)
            return _status >= 200 ? Processed.yes
                : _anySent || _offered ? Processed.unknown : Processed.no;
        return Processed.unknown;
    }

    static if (isClient)
    {
        /// The status of the response.
        uint status() const scope => _status;
    }
    else
    {
        /// The method of the request.
        const(char)[] method() const return scope => _method.of(_fields.text[]);

        /// The target as it was sent.
        const(char)[] target() const return scope => _target.of(_fields.text[]);

        /// The path of the target as it was sent; `*` for a request about the whole
        /// server, and empty for `CONNECT`.
        const(char)[] path() const return scope
            => _path.length || _request.isConnect ? _path.of(_fields.text[]) : "/";

        /// What follows the question mark of the target, if there is one.
        const(char)[] query() const return scope => _query.of(_fields.text[]);

        /// The host that the request is for, from the target or else from `Host`;
        /// of no kind if an HTTP/1.0 request names none.
        ref const(Host) host() const return => _host;

        /// The port beside it, or 0.
        ushort port() const scope => _port;

        /// H1U3: the protocol that the request offers to change to, or null.
        const(char)[] offer() const return => _hasOffer ? _offer[0 .. _offerLength] : null;

        /// H1C6: whether the client waits for `interim(100)` before its body.
        bool expectsContinue() const scope => _expects && !_continued && _ours == SideState.head;
    }

    // ── the connection ──────────────────────────────────────────────────────

    /// The bytes of the peer's body that are still to come, or `ulong.max` while
    /// only its end will tell.
    ulong bodyLeft() const scope
        => _theirs != SideState.body_ ? 0 : _end == BodyEnd.length ? _left : ulong.max;

    /// The states of the two sides (H1C1).
    SideState ours() const scope => _ours;
    /// ditto
    SideState theirs() const scope => _theirs;

    /// Whether the next exchange can begin. On a server it begins with the first
    /// byte that it receives.
    bool isIdle() const scope => _ours == SideState.idle && _theirs == SideState.idle;

    /// The driver gave up: nothing more is received or sent.
    void fail(HttpErrorKind kind, string rule = null)
    {
        if (_theirs == SideState.handedOver)
            return;
        if (_theirs != SideState.failed)
            cast(void) failWith(HttpError(kind, rule: rule));
        dropOutput();
        cast(void) step(_ours, SideEvent.fails);
    }

    // ── receiving ───────────────────────────────────────────────────────────

    /**
    Takes received bytes and returns what they mean. Present the bytes that were
    not consumed again, with later ones behind them, until the event is
    `needInput`. An event can come without input.
    */
    Received receive(return scope const(ubyte)[] input)
    {
        final switch (_theirs)
        {
            case SideState.idle:
                if (input.length == 0)
                    return Received(Http1Event.needInput);
                static if (isClient)
                {
                    // H1C4: nobody asked for it.
                    cast(void) step(_theirs, SideEvent.closes);
                    cast(void) step(_ours, SideEvent.closes);
                    return Received(Http1Event.closed);
                }
                else
                {
                    beginExchange();
                    cast(void) step(_theirs, SideEvent.begins);
                    cast(void) step(_ours, SideEvent.begins);
                    return receiveHead(input);
                }
            case SideState.head:
                static if (isClient)
                    // H1C4: it came before the question, so it is no answer to it.
                    if (!_anySent && !_offered && input.length)
                        return Received(failWith(HttpError(HttpErrorKind.protocol,
                            rule: "the server sent something before the request")));
                return receiveHead(input);
            case SideState.body_:
                return receiveBody(input);
            case SideState.done:
            case SideState.mustClose:
                if (input.length == 0)
                    return Received(Http1Event.needInput);
                static if (isClient)
                {
                    _peerCloses = true; // H1C2: a byte is left
                    return Received(Http1Event.closed);
                }
                else
                    return Received(Http1Event.paused); // H1C3
            case SideState.closed:
                return Received(Http1Event.closed);
            case SideState.handedOver:
                return Received(Http1Event.handedOver);
            case SideState.failed:
                return Received(Http1Event.failed);
        }
    }

    /**
    The transport ended. `inOrder` is false when it broke, or when TLS ended
    without the peer's alert. Returns `end`, `closed`, `handedOver` or `failed`.
    */
    Http1Event transportEnded(bool inOrder)
    {
        _inputEnded = true;
        final switch (_theirs)
        {
            case SideState.idle:
            case SideState.done:
            case SideState.mustClose:
            case SideState.closed:
                cast(void) step(_theirs, SideEvent.closes);
                if (_ours == SideState.idle)
                    cast(void) step(_ours, SideEvent.closes);
                return Http1Event.closed;
            case SideState.head:
                static if (!isClient)
                    if (_fields.text.length == 0) // only empty lines came
                    {
                        _theirs = _ours = SideState.closed;
                        return Http1Event.closed;
                    }
                return failWith(HttpError(HttpErrorKind.truncated,
                    rule: isClient ? "the connection ended before a response" : "the connection ended in a head"));
            case SideState.body_:
                if (_trailersDue || _end == BodyEnd.length && _left == 0 || _end == BodyEnd.connection && inOrder)
                    return endBody();
                return failWith(HttpError(HttpErrorKind.truncated, rule: "the connection ended in a body"));
            case SideState.handedOver:
                return Http1Event.handedOver;
            case SideState.failed:
                return Http1Event.failed;
        }
    }

    private Received receiveHead(scope const(ubyte)[] input)
    {
        if (input.length == 0)
            return Received(Http1Event.needInput);
        if (_headIsOld)
        {
            _headIsOld = false;
            _fields.clear();
            _lines.next();
        }
        size_t used;
        const LineRules rules = {
            maxBytes: _limits.headBytes, maxFields: _limits.headFields, isStrict: !isClient,
            skippedEmpty: isClient ? 0 : 4, hasStartLine: true,
        };
        final switch (_lines.take(_fields.text, input, used, rules))
        {
            case LineResult.more:
                return Received(Http1Event.needInput, used);
            case LineResult.complete:
                return Received(readHead(), used);
            case LineResult.bareFeed:
                return refuse(400, "a line ends without a carriage return");
            case LineResult.emptyStart:
                return refuse(400, "an empty line in front of the message");
            case LineResult.noMemory:
                return noMemory();
            case LineResult.tooLarge:
                const inFirst = _lines.lines == 0;
                return refuse(inFirst ? 414 : 431, "the head is too large", HttpLimit.headBytes);
            case LineResult.tooMany:
                return refuse(431, "the head has too many fields", HttpLimit.headFields);
        }
    }

    private Http1Event readHead()
    {
        uint at;
        const first = nextLine(_fields.text[], at);
        static if (isClient)
            const wrong = readStatusLine(first);
        else
            const wrong = readRequestLine(first);
        if (wrong !is null)
            return refuse(_error.status ? _error.status : 400, wrong).event;
        bool outOfMemory;
        if (auto rule = readFields(_fields, at, isClient, outOfMemory))
            return outOfMemory ? noMemory().event : refuse(400, rule).event;

        static if (isClient)
        {
            if (_status < 200 && _status != 101)
            {
                if (++_interims > _limits.interimHeads)
                    return refuse(0, "too many interim responses", HttpLimit.interimHeads).event;
                _continued |= _status == 100;
                _headIsOld = true;
                return Http1Event.interim;
            }
            if (_status == 101)
            {
                if (auto rule = whyNotAccepted())
                    return refuse(0, rule).event;
                return handOver();
            }
        }
        else if (auto rule = readRouting())
            return refuse(400, rule).event;

        const framing = bodyLength(role, _request, _status, _minor, _fields);
        if (framing.end == BodyEnd.refused)
            return refuse(framing.status, framing.rule).event;
        static if (isClient)
            if (framing.end == BodyEnd.tunnel)
                return handOver();
        _end = framing.end == BodyEnd.none ? BodyEnd.length : framing.end;
        _left = framing.length;
        _peerCloses |= framing.closes || _minor == 0 || hasOption("Connection", "close");
        cast(void) step(_theirs, SideEvent.headEnds);

        static if (isClient)
        {
            // H1C5: the server has decided, so the rest of the body is useless.
            _continued = true;
            if (_status >= 300 && _ours == SideState.body_)
            {
                _weClose = true;
                _bodiless = true;
                dropOutput();
                cast(void) step(_ours, SideEvent.lastOne);
            }
        }
        else
        {
            const hasBody = _end != BodyEnd.length || _left != 0;
            _expects = hasBody && _minor == 1 && hasOption("Expect", "100-continue");
            readOffer(hasBody);
        }
        return Http1Event.head;
    }

    // H1U4: for both sides at once.
    private Http1Event handOver()
    {
        cast(void) step(_ours, SideEvent.handsOver);
        cast(void) step(_theirs, SideEvent.handsOver);
        return Http1Event.head;
    }

    // `HTTP/1.` and a digit.
    private string readVersion(scope const(char)[] text)
    {
        if (text.length != 8 || text[0 .. 5] != "HTTP/" || !isDigit(text[5]) || text[6] != '.' || !isDigit(text[7]))
            return "the version is not HTTP/ and two digits";
        if (text[5] != '1')
        {
            _error.status = 505;
            return "the version is not HTTP/1";
        }
        _minor = text[7] != '0';
        return null;
    }

    static if (isClient)
    {
        // P10 to P13 and P15.
        private string readStatusLine(Span line)
        {
            const text = line.of(_fields.text[]);
            if (text.length < 12 || text[8] != ' ')
                return "the status line is too short, or has no space behind the version";
            if (auto wrong = readVersion(text[0 .. 8]))
                return wrong;
            uint value;
            foreach (c; text[9 .. 12])
            {
                if (!isDigit(c))
                    return "the status is not three digits";
                value = value * 10 + (c - '0');
            }
            if (value < 100)
                return "the status is below 100";
            if (text.length > 12 && text[12] != ' ')
                return "the status is not three digits";
            if (!isText(text[12 .. $]))
                return "the reason has a control byte";
            _status = cast(ushort) value;
            return null;
        }

        // H1U2.
        private string whyNotAccepted() const
        {
            if (!_hasOffer)
                return "a status 101 that nobody asked for";
            if (!hasOption("Connection", "upgrade"))
                return "a status 101 without the option upgrade";
            const named = _fields.get("Upgrade");
            return named.isSingle && equalsIgnoringCase(named.value, _offer[0 .. _offerLength]) ? null
                : "a status 101 for another protocol";
        }
    }
    else
    {
        // P9 to P12.
        private string readRequestLine(Span line)
        {
            const text = line.of(_fields.text[]);
            uint end;
            while (end < text.length && text[end] != ' ')
                ++end;
            if (!isToken(text[0 .. end]))
                return "the method is empty or has a byte that methods cannot have";
            _method = Span(line.start, end);
            const from = end + 1;
            for (end = from; end < text.length && text[end] != ' ';)
                ++end;
            if (end <= from || end >= text.length)
                return "the request line does not have three parts";
            _target = Span(line.start + from, end - from);
            if (auto wrong = readVersion(text[end + 1 .. $]))
                return wrong;
            _request.isHead = method == "HEAD";
            _request.isConnect = method == "CONNECT";
            return readTarget();
        }

        // HM9.
        private string readTarget()
        {
            const text = target;
            foreach (c; text)
                if (c <= ' ' || c >= 0x7f || c == '#')
                    return "the target has a byte that targets cannot have";
            uint at;
            if (_request.isConnect)
            {
                _authority = _target;
                return null;
            }
            if (text == "*")
            {
                _path = _target;
                return method == "OPTIONS" ? null : "an asterisk as target of another method than OPTIONS";
            }
            if (text[0] != '/')
            {
                static immutable string[2] schemes = ["http://", "https://"];
                foreach (scheme; schemes)
                    if (text.length > scheme.length && equalsIgnoringCase(text[0 .. scheme.length], scheme))
                        at = cast(uint) scheme.length;
                if (at == 0)
                    return "the target is neither a path nor an http URL";
                const from = at;
                while (at < text.length && text[at] != '/' && text[at] != '?')
                    ++at;
                _authority = Span(_target.start + from, at - from);
                if (at == from)
                    return "the target names no host";
            }
            uint end = at;
            while (end < text.length && text[end] != '?')
                ++end;
            _path = Span(_target.start + at, end - at);
            if (end < text.length)
                _query = Span(_target.start + end + 1, cast(uint) text.length - end - 1);
            return null;
        }

        // P14, and the host of an absolute target.
        private string readRouting()
        {
            const field = _fields.get("Host");
            if (field.isRepeated)
                return "more than one Host";
            if (field.isMissing && _minor == 1)
                return "no Host";
            ushort unset;
            if (field.isSingle)
                if (auto wrong = readAuthority(field.value, _host, _port))
                    return wrong;
            if (_authority.length == 0)
                return null;
            _port = 0;
            if (auto wrong = readAuthority(_authority.of(_fields.text[]), _host, _port))
                return wrong;
            return _request.isConnect && _port == 0 ? "a tunnel without a port" : null;
        }

        // H1U3: anything else is answered as if there were no offer.
        private void readOffer(bool hasBody)
        {
            const named = _fields.get("Upgrade");
            _hasOffer = named.isSingle && !hasBody && _minor == 1 && method == "GET"
                && isProtocol(named.value) && named.value.length <= _offer.length
                && hasOption("Connection", "upgrade");
            if (_hasOffer)
            {
                _offerLength = cast(ubyte) named.value.length;
                _offer[0 .. _offerLength] = named.value;
            }
        }
    }

    private bool hasOption(string name, string wanted) const
    {
        foreach (value; _fields.all(name))
            foreach (option; ListElements(value))
                if (equalsIgnoringCase(option, wanted))
                    return true;
        return false;
    }

    private Received receiveBody(return scope const(ubyte)[] input)
    {
        if (_trailersDue)
            return Received(endBody());
        final switch (_end)
        {
            case BodyEnd.length:
                if (_left == 0)
                    return Received(endBody());
                if (input.length == 0)
                    return Received(Http1Event.needInput);
                const n = input.length < _left ? input.length : cast(size_t) _left;
                _left -= n;
                return Received(Http1Event.data, n, input[0 .. n]);
            case BodyEnd.connection:
                return input.length == 0 ? Received(Http1Event.needInput)
                    : Received(Http1Event.data, input.length, input);
            case BodyEnd.chunked:
                return receiveChunked(input);
            case BodyEnd.none:
            case BodyEnd.tunnel:
            case BodyEnd.refused:
                assert(false);
        }
    }

    private Received receiveChunked(return scope const(ubyte)[] input)
    {
        size_t used;
        if (!_inTrailers)
            final switch (_chunks.next(input, used, role, _limits.chunkLine, _limits.chunkOverhead))
            {
                case ChunkReader.Step.more:
                    return Received(Http1Event.needInput, used);
                case ChunkReader.Step.data:
                    size_t n = input.length - used;
                    if (n > _chunks.left)
                        n = cast(size_t) _chunks.left;
                    _chunks.took(n);
                    return Received(Http1Event.data, used + n, input[used .. used + n]);
                case ChunkReader.Step.refused:
                    return refuse(400, _chunks.rule, _chunks.limit);
                case ChunkReader.Step.last:
                    _inTrailers = true;
                    _lines = LineReader.init;
                    break;
            }

        const LineRules rules = {
            maxBytes: _limits.trailerBytes, maxFields: _limits.trailerFields, isStrict: true,
        };
        final switch (_lines.take(_trailers.text, input, used, rules))
        {
            case LineResult.more:
                return Received(Http1Event.needInput, used);
            case LineResult.complete:
                break;
            case LineResult.bareFeed:
                return refuse(400, "a line ends without a carriage return");
            case LineResult.emptyStart:
                assert(false);
            case LineResult.noMemory:
                return noMemory();
            case LineResult.tooLarge:
            case LineResult.tooMany:
                return refuse(431, "the trailers are too large", HttpLimit.trailers);
        }
        bool outOfMemory;
        if (auto rule = readFields(_trailers, 0, false, outOfMemory))
            return outOfMemory ? noMemory() : refuse(400, rule);
        _trailers.removeAll!isDroppedFromTrailers();
        _trailersDue = true;
        return _trailers.length ? Received(Http1Event.trailers, used) : Received(endBody(), used);
    }

    private Http1Event endBody()
    {
        cast(void) step(_theirs, SideEvent.bodyEnds);
        settle();
        return Http1Event.end;
    }

    // ── sending ─────────────────────────────────────────────────────────────

    /**
    What can be sent now, all in one call of the system (H1S4). The slices stay as
    they are until $(LREF sent) has covered them, and until then the engine takes
    no command that would need their place.
    */
    Pending pending() return scope @trusted
    {
        Pending all;
        all.add(_out[][_outSent .. $]);
        all.add(_data);
        all.add(cast(const(ubyte)[]) _tail);
        _lent = _offered = all._length != 0;
        return all;
    }

    /// Whether there is anything to send.
    bool hasPending() const scope => _out.length > _outSent || _data.length || _tail.length;

    /// The first `n` bytes of the slices have left, and nothing of the rest is on its
    /// way. Until this is called, the peer may have received any part of them.
    void sent(size_t n)
    {
        static size_t cover(size_t length, ref size_t n)
        {
            const covered = n < length ? n : length;
            n -= covered;
            return covered;
        }

        _offered = false;
        _anySent |= n != 0;
        _outSent += cover(_out.length - _outSent, n);
        _data = _data[cover(_data.length, n) .. $];
        _tail = _tail[cover(_tail.length, n) .. $];
        assert(n == 0 || _bodiless, "more was sent than was pending");
        if (hasPending)
            return;
        _lent = false;
        _out.truncate(0);
        _outSent = 0;
        settle();
    }

    static if (isClient)
    {
        /**
        What $(LREF request) would say about a request of these limits, without a
        connection: a driver asks before it looks for one.
        */
        static HttpResult!void checkRequest(in Limits limits, in RequestLine line, in Origin origin, BodySize size,
            ref const Fields fields, scope const(Fields)* more = null)
        {
            const isConnect = line.method == "CONNECT";
            if (!isToken(line.method))
                return callerErr!void("the method is empty or has a byte that methods cannot have");
            if (isConnect != (line.form == TargetForm.tunnel))
                return callerErr!void("CONNECT and a tunnel belong together");
            if (isConnect && size != BodySize.none)
                return callerErr!void("CONNECT has no body");
            foreach (c; line.target)
                if (c <= ' ' || c >= 0x7f || c == '#')
                    return callerErr!void("the target has a byte that targets cannot have");
            const asterisk = line.target == "*" && line.method == "OPTIONS" && line.form == TargetForm.path;
            if (!isConnect && !asterisk && (line.target.length == 0 || line.target[0] != '/'))
                return callerErr!void("the target does not begin with a slash");
            if (!origin.isSet)
                return callerErr!void("the origin names no host");
            if (line.upgrade !is null && (line.method != "GET" || size != BodySize.none
                || line.form != TargetForm.path || !isProtocol(line.upgrade) || line.upgrade.length > _offer.length))
                return callerErr!void("only a GET without a body can offer one protocol");

            Measure head;
            cast(void) putRequestHead(head, line, origin, size, fields, more);
            const count = fields.length + (more is null ? 0 : more.length);
            const isLarge = head.length + 32 * count > limits.headBytes;
            if (isLarge || count > limits.headFields)
                return httpErr!void(HttpError(HttpErrorKind.limit, HttpPhase.request, Processed.no,
                    isLarge ? HttpLimit.headBytes : HttpLimit.headFields,
                    rule: "the head of the request is too large"));
            return httpOk();
        }

        private static bool sendsExpect(in RequestLine line, BodySize size)
            => line.expectsContinue && size != BodySize.none && size != BodySize.of(0);

        private static bool putRequestHead(Sink)(ref Sink to, in RequestLine line, in Origin origin, BodySize size,
            ref const Fields fields, scope const(Fields)* more)
        {
            import sparkles.http.url : nameOf;

            Origin.AuthorityText room;
            bool fits = .put(to, line.method) && .put(to, " ");
            final switch (line.form)
            {
                case TargetForm.absolute:
                    fits = fits && .put(to, nameOf(origin.scheme)) && .put(to, "://")
                        && .put(to, origin.authority(room)) && .put(to, line.target);
                    break;
                case TargetForm.path:
                    fits = fits && .put(to, line.target);
                    break;
                case TargetForm.tunnel:
                    fits = fits && .put(to, origin.authority(room, alwaysPort: true));
                    break;
            }
            fits = fits && .put(to, " HTTP/1.1\r\n")
                && .putField(to, "Host", origin.authority(room, alwaysPort: line.form == TargetForm.tunnel))
                && .putFields(to, fields) && (more is null || .putFields(to, *more));
            const sendsLength = line.method == "POST" || line.method == "PUT" || line.method == "PATCH";
            fits = fits && .putFraming(to, size == BodySize.none && sendsLength ? BodySize.of(0) : size);
            if (sendsExpect(line, size))
                fits = fits && .putField(to, "Expect", "100-continue");
            if (line.upgrade !is null)
                fits = fits && .putField(to, "Connection", "Upgrade") && .putField(to, "Upgrade", line.upgrade);
            else if (line.closes)
                fits = fits && .putField(to, "Connection", "close");
            return fits && .put(to, "\r\n");
        }

        /**
        Sends the head of a request. The connection has to be idle.

        Params:
            line = the first line, and what the request asks of the connection
            origin = where the request goes; `Host` comes from here
            size = the length of the body
            fields = the program's fields
            more = fields that a driver adds behind them, or null
        */
        HttpResult!void request(in RequestLine line, in Origin origin, BodySize size, ref const Fields fields,
            scope const(Fields)* more = null)
        {
            if (!isIdle || _lent)
                return callerErr!void("the connection is busy or closed");
            const wrong = checkRequest(_limits, line, origin, size, fields, more);
            if (wrong.hasError)
                return wrong;

            beginExchange();
            Measure head;
            cast(void) putRequestHead(head, line, origin, size, fields, more);
            enum chunkLine = 32; // of the body's first piece, which waits behind the head
            if (!_out.reserve(head.length + chunkLine) || !putRequestHead(_out, line, origin, size, fields, more))
                return dropHead!void(0);

            const isConnect = line.method == "CONNECT";
            const expects = sendsExpect(line, size);
            _request = RequestKind(line.method == "HEAD", isConnect);
            _weClose = line.closes;
            _continued = !expects;
            _hasOffer = line.upgrade !is null;
            if (_hasOffer)
            {
                _offerLength = cast(ubyte) line.upgrade.length;
                _offer[0 .. _offerLength] = line.upgrade;
            }
            beginBody(size);
            cast(void) step(_theirs, SideEvent.begins);
            cast(void) step(_ours, SideEvent.begins);
            cast(void) step(_ours, SideEvent.headEnds);
            if (size == BodySize.none)
                cast(void) step(_ours, SideEvent.bodyEnds);
            return httpOk();
        }

        /// H1C6: whether the body has to wait for the server.
        bool waitsForContinue() const scope => !_continued && _ours == SideState.body_;

        /// The server was silent for long enough; the body may be sent.
        void stopWaiting()
        {
            _continued = true;
        }

        /// H1C5: whether the server has answered so that the rest of the body is not
        /// sent.
        bool isBodyStopped() const scope => _bodiless;
    }
    else
    {
        /**
        Sends the head of the final response. Of a response that cannot have a body,
        what the program writes as one is not sent (H1S5); for `HEAD` and status 304
        `size` is then the length that a `GET` would have.
        */
        HttpResult!void respond(uint status, BodySize size, ref const Fields fields, bool closes = false)
        {
            if (!canRespond)
                return callerErr!void("there is no request to answer, or it was answered");
            if (status < 200 || status > 999)
                return callerErr!void("the status of a final response is from 200 to 999");
            const never = status == 204;
            const lengthOnly = _request.isHead || status == 304;
            _weClose = closes || _peerCloses || _expects && !_continued;
            const untilClose = !never && !lengthOnly && size == BodySize.unknown && _minor == 0;
            _weClose |= untilClose;

            const mark = _out.length;
            bool fits = putStatusLine(status) && putFields(fields);
            if (never || lengthOnly)
                fits = fits && (never || size._kind != BodySize.Kind.known || putFraming(size));
            else if (!untilClose)
                fits = fits && putFraming(size == BodySize.none ? BodySize.of(0) : size);
            fits = fits && (!_weClose || putField("Connection", "close")) && put("\r\n");
            if (!fits)
                return dropHead!void(mark);
            beginBody(untilClose ? BodySize.none : size); // without a length to keep
            _bodiless = never || lengthOnly;
            cast(void) step(_ours, SideEvent.headEnds);
            if (size == BodySize.none)
                cast(void) step(_ours, SideEvent.bodyEnds);
            return httpOk();
        }

        /// Sends a response before the final one; 100 lets the client send its body.
        /// A client that speaks HTTP/1.0 gets none, which is no error.
        HttpResult!void interim(uint status, ref const Fields fields)
        {
            if (!canRespond)
                return callerErr!void("there is no request to answer, or it was answered");
            if (status < 100 || status > 199 || status == 101)
                return callerErr!void("the status of an interim response is from 100 to 199, and not 101");
            if (_minor == 0)
                return httpOk();
            const mark = _out.length;
            if (!(putStatusLine(status) && putFields(fields) && put("\r\n")))
                return dropHead!void(mark);
            _continued |= status == 100;
            return httpOk();
        }

        /// H1U3: accepts the offer of the request. When the answer has been sent, the
        /// connection belongs to the other protocol.
        HttpResult!void acceptOffer(ref const Fields fields)
        {
            if (!canRespond || !_hasOffer)
                return callerErr!void("there is no offer to accept");
            const mark = _out.length;
            if (!(putStatusLine(101) && putField("Connection", "Upgrade") && putField("Upgrade", offer)
                && putFields(fields) && put("\r\n")))
                return dropHead!void(mark);
            cast(void) handOver();
            return httpOk();
        }

        private bool canRespond() const scope
            => _ours == SideState.head && !_lent && _theirs != SideState.head && _theirs != SideState.failed;

        private bool putStatusLine(uint status)
            => put("HTTP/1.1 ") && putNumber(status) && put(" ") && put(reasonOf(status)) && put("\r\n");
    }

    /// Whether the next piece of the body can be handed in.
    bool takesData() const scope
        => _ours == SideState.body_ && !_data.length && !_tail.length && !_lent && (!isClient || _continued);

    /**
    Hands in a piece of the body. It is borrowed until $(LREF sent) has covered it.
    More bytes than were announced end the exchange, and none of them is sent.
    */
    HttpResult!void sendData(const(ubyte)[] piece)
    {
        if (_bodiless)
            return httpOk();
        if (!takesData)
            return callerErr!void("the body cannot take a piece now");
        if (piece.length == 0)
            return httpOk();
        if (_size._kind == BodySize.Kind.known)
        {
            if (piece.length > _size._length)
                return wrongLength("the body is longer than announced");
            _size._length -= piece.length;
        }
        else if (_size._kind == BodySize.Kind.unknown)
        {
            if (!(putNumber(piece.length, 16) && put("\r\n")))
            {
                fail(HttpErrorKind.outOfMemory);
                return httpErr!void(_error);
            }
            _tail = "\r\n";
        }
        _data = piece;
        return httpOk();
    }

    /// The body is complete. Fewer bytes than were announced end the exchange.
    HttpResult!void finish()
    {
        if (_ours == SideState.done || _ours == SideState.mustClose || _ours == SideState.idle && _bodiless)
            return httpOk();
        if (_ours != SideState.body_ || _lent && _size._kind == BodySize.Kind.unknown)
            return callerErr!void("there is no body to finish now");
        if (!_bodiless)
        {
            if (_size._kind == BodySize.Kind.known && _size._length != 0)
                return wrongLength("the body is shorter than announced");
            if (_size._kind == BodySize.Kind.unknown)
                _tail = _tail.length ? "\r\n0\r\n\r\n" : "0\r\n\r\n";
        }
        cast(void) step(_ours, SideEvent.bodyEnds);
        if (!hasPending)
            settle();
        return httpOk();
    }

    // ── the rest ────────────────────────────────────────────────────────────

    private bool put(scope const(char)[] text) => .put(_out, text);
    private bool putNumber(ulong value, uint radix = 10) => .putNumber(_out, value, radix);

    static if (!isClient)
    {
        private bool putField(scope const(char)[] name, scope const(char)[] value) => .putField(_out, name, value);
        private bool putFields(scope ref const Fields fields) => .putFields(_out, fields);
        private bool putFraming(BodySize size) => .putFraming(_out, size);
    }

    private HttpResult!T dropHead(T)(size_t mark,
        HttpError error = HttpError(HttpErrorKind.outOfMemory, HttpPhase.request, Processed.no))
    {
        _out.truncate(mark);
        return httpErr!T(error);
    }

    private void beginBody(BodySize size)
    {
        _size = size;
        _data = null;
        _tail = null;
        _bodiless = false;
    }

    private HttpResult!void wrongLength(string rule)
    {
        const error = HttpError(HttpErrorKind.body_, HttpPhase.sendBody, processed, rule: rule);
        fail(HttpErrorKind.body_, rule);
        return httpErr!void(error);
    }

    private void beginExchange()
    {
        _fields.clear();
        _trailers.clear();
        _lines = LineReader.init;
        _chunks = ChunkReader.init;
        _request = RequestKind.init;
        _method = _target = _path = _query = _authority = Span.init;
        _host = Host.init;
        _port = _status = 0;
        _left = 0;
        _interims = 0;
        _headIsOld = _inTrailers = _trailersDue = false;
        _peerCloses = _weClose = _anySent = _offered = false;
        _hasOffer = _expects = _continued = _bodiless = false;
    }

    // When both messages are complete and everything is sent: H1C2.
    private void settle()
    {
        const oursIsOver = _ours == SideState.done || _ours == SideState.mustClose;
        const theirsIsOver = _theirs == SideState.done || _theirs == SideState.mustClose
            || _theirs == SideState.closed;
        if (!oursIsOver || !theirsIsOver || hasPending)
            return;
        const reusable = _ours == SideState.done && _theirs == SideState.done && !_peerCloses && !_weClose
            && !_inputEnded;
        const event = reusable ? SideEvent.restarts : SideEvent.lastOne;
        cast(void) step(_ours, event);
        cast(void) step(_theirs, event);
    }

    private void dropOutput()
    {
        // What the kernel reads at this moment stays where it is; it is only not
        // offered again.
        _outSent = _out.length;
        _data = null;
        _tail = null;
    }

    private Http1Event failWith(HttpError error)
    {
        error.phase = _theirs == SideState.body_ ? HttpPhase.receiveBody
            : _theirs == SideState.idle ? HttpPhase.idle : HttpPhase.receiveHead;
        error.processed = processed;
        _error = error;
        cast(void) step(_theirs, SideEvent.fails);
        static if (isClient)
        {
            dropOutput();
            cast(void) step(_ours, SideEvent.fails);
        }
        return Http1Event.failed;
    }

    private Received noMemory() => Received(failWith(HttpError(HttpErrorKind.outOfMemory)));

    private Received refuse(ushort status, string rule, HttpLimit limit = HttpLimit.none)
    {
        const kind = limit == HttpLimit.none ? HttpErrorKind.protocol : HttpErrorKind.limit;
        cast(void) failWith(HttpError(kind, limit: limit, status: isClient ? 0 : status, rule: rule));
        static if (!isClient)
        {
            // H1C7: the answer, unless one has begun.
            if (_ours == SideState.head)
            {
                _tail = refusalText(status);
                cast(void) step(_ours, SideEvent.headEnds);
                cast(void) step(_ours, SideEvent.lastOne);
            }
            else if (_ours == SideState.body_)
                _weClose = true;
        }
        return Received(Http1Event.failed);
    }
}

/// A protocol's name, with a version or without.
private bool isProtocol(scope const(char)[] text) @safe pure nothrow @nogc
{
    foreach (i, c; text)
        if (c == '/')
            return isToken(text[0 .. i]) && isToken(text[i + 1 .. $]);
    return isToken(text);
}

private string refusalText(ushort status) @safe pure nothrow @nogc
{
    enum rest = "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    switch (status)
    {
        case 413:
            return "HTTP/1.1 413 Content Too Large" ~ rest;
        case 414:
            return "HTTP/1.1 414 URI Too Long" ~ rest;
        case 431:
            return "HTTP/1.1 431 Request Header Fields Too Large" ~ rest;
        case 501:
            return "HTTP/1.1 501 Not Implemented" ~ rest;
        case 505:
            return "HTTP/1.1 505 HTTP Version Not Supported" ~ rest;
        default:
            return "HTTP/1.1 400 Bad Request" ~ rest;
    }
}

/// The reason phrase that goes with a status; empty for one that is not registered.
string reasonOf(uint status) @safe pure nothrow @nogc
{
    static immutable struct Known { ushort status; string reason; }
    static immutable Known[] known = [
        {100, "Continue"}, {101, "Switching Protocols"}, {103, "Early Hints"}, {200, "OK"}, {201, "Created"},
        {202, "Accepted"}, {203, "Non-Authoritative Information"}, {204, "No Content"}, {205, "Reset Content"},
        {206, "Partial Content"}, {300, "Multiple Choices"}, {301, "Moved Permanently"}, {302, "Found"},
        {303, "See Other"}, {304, "Not Modified"}, {307, "Temporary Redirect"}, {308, "Permanent Redirect"},
        {400, "Bad Request"}, {401, "Unauthorized"}, {403, "Forbidden"}, {404, "Not Found"},
        {405, "Method Not Allowed"}, {406, "Not Acceptable"}, {407, "Proxy Authentication Required"},
        {408, "Request Timeout"}, {409, "Conflict"}, {410, "Gone"}, {411, "Length Required"},
        {412, "Precondition Failed"}, {413, "Content Too Large"}, {414, "URI Too Long"},
        {415, "Unsupported Media Type"}, {416, "Range Not Satisfiable"}, {417, "Expectation Failed"},
        {421, "Misdirected Request"}, {422, "Unprocessable Content"}, {426, "Upgrade Required"},
        {428, "Precondition Required"}, {429, "Too Many Requests"}, {431, "Request Header Fields Too Large"},
        {500, "Internal Server Error"}, {501, "Not Implemented"}, {502, "Bad Gateway"},
        {503, "Service Unavailable"}, {504, "Gateway Timeout"}, {505, "HTTP Version Not Supported"},
    ];
    foreach (ref one; known)
        if (one.status == status)
            return one.reason;
    return "";
}

/// HX8: however slowly a head arrives, each of its bytes is looked at once until
/// its end is found, and it is parsed once.
@("http1.head.linear")
@safe pure nothrow @nogc unittest
{
    Http1Server engine;
    enum start = "GET / HTTP/1.1\r\nHost: a\r\n";
    char[30_000] head = 'x';
    head[0 .. start.length] = start;
    foreach (i; 0 .. 200)
        head[start.length + 100 * i .. start.length + 100 * i + 2] = "A:";
    foreach (i; 1 .. 200)
        head[start.length + 100 * i - 2 .. start.length + 100 * i] = "\r\n";
    engine = Http1Server(ServerLimits(headBytes: 64 * 1024, headFields: 300));
    foreach (i; 0 .. head.length)
        assert(engine.receive(cast(const(ubyte)[]) head[i .. i + 1]).event == Http1Event.needInput);
    assert(engine._lines.examined == head.length);
    assert(engine.receive(cast(const(ubyte)[]) "\r\n\r\n").event == Http1Event.head);
    assert(engine.fields.length == 201 && engine._lines.examined == head.length + 4);
}

/// HX3: all operations can be called from code with these attributes.
@("http1.attributes")
@safe pure nothrow @nogc unittest
{
    import sparkles.http.url : parseUrl;

    Fields none;
    const origin = parseUrl("http://h/").value.origin;
    auto client = Http1Client(ClientLimits.init);
    auto server = Http1Server(ServerLimits.init);

    void move(From, To)(ref From from, ref To to)
    {
        foreach (slice; from.pending[])
        {
            const(ubyte)[] input = slice;
            while (input.length)
            {
                const got = to.receive(input);
                assert(got.event != Http1Event.failed);
                input = input[got.consumed .. $];
            }
        }
        cast(void) to.receive(null);
        from.sent(from.pending.bytes);
    }

    assert(!client.request(RequestLine("POST"), origin, BodySize.of(1), none).hasError);
    assert(!client.sendData(cast(const(ubyte)[]) "x").hasError && !client.finish.hasError);
    move(client, server);
    assert(!server.interim(103, none).hasError);
    assert(!server.respond(200, BodySize.unknown, none).hasError);
    assert(!server.sendData(cast(const(ubyte)[]) "y").hasError && !server.finish.hasError);
    move(server, client);
    assert(client.status == 200 && client.isIdle && server.isIdle);
    client.fail(HttpErrorKind.cancelled);
    assert(client.error.kind == HttpErrorKind.cancelled && client.transportEnded(true) == Http1Event.failed);
}
