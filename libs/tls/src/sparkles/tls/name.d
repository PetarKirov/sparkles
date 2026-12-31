/**
The name that a peer's certificate has to be for (TLV1 of
`docs/specs/tls/SPEC.md`).
*/
module sparkles.tls.name;

import sparkles.tls.c : stls_is_address;
import sparkles.tls.errors : TlsErrorKind, TlsResult, tlsErr, tlsOk;

/**
A DNS name or an IP address, checked for its form. A default-made value names
nothing, and no connection can be created with it.
*/
struct PeerName
{
@safe nothrow @nogc:
    /// The longest DNS name in its written form.
    enum size_t maxLength = 253;

    private char[maxLength + 1] _text = 0; // ends in NUL
    private ubyte _length;
    private bool _isAddress;

    /**
    Reads a host as a URL has it: a DNS name, an IPv4 address, or an IPv6
    address with or without brackets. A name is kept in lower case and without
    its trailing dot. Fails for an empty name, an empty label (so also for a
    leading dot), and for characters that no host name has; a name beyond ASCII
    has to be in its `xn--` form.
    */
    static TlsResult!PeerName parse(scope const(char)[] host)
    {
        PeerName name;
        const bracketed = host.length >= 2 && host[0] == '[' && host[$ - 1] == ']';
        if (bracketed)
            host = host[1 .. $ - 1];
        else if (host.length > 1 && host[$ - 1] == '.')
            host = host[0 .. $ - 1];
        if (host.length == 0)
            return tlsErr!PeerName(TlsErrorKind.configuration, "the peer's name is empty");
        if (host.length > maxLength)
            return tlsErr!PeerName(TlsErrorKind.configuration, "the peer's name is too long");

        bool colon;
        size_t label;
        foreach (i, c; host)
        {
            colon |= c == ':';
            const lower = c >= 'A' && c <= 'Z' ? cast(char)(c + ('a' - 'A')) : c;
            const known = (lower >= 'a' && lower <= 'z') || (c >= '0' && c <= '9')
                || c == '-' || c == '_' || c == '.' || c == ':';
            if (!known)
                return tlsErr!PeerName(TlsErrorKind.configuration,
                    "the peer's name has a character that host names do not have");
            label = c == '.' ? 0 : label + 1;
            if ((c == '.' && (i == 0 || host[i - 1] == '.')) || (label > 63 && !colon))
                return tlsErr!PeerName(TlsErrorKind.configuration,
                    "the peer's name has an empty or too long label");
            name._text[i] = lower;
        }
        name._length = cast(ubyte) host.length;
        name._isAddress = (() @trusted => stls_is_address(name._text.ptr) != 0)();
        if ((bracketed || colon) && !(name._isAddress && colon))
            return tlsErr!PeerName(TlsErrorKind.configuration, "the peer's name is no IPv6 address");
        if (host[$ - 1] == '.')
            return tlsErr!PeerName(TlsErrorKind.configuration,
                "the peer's name has an empty or too long label");
        return tlsOk(name);
    }

pure:
    /// False only for a value that was not made by $(LREF parse).
    bool isSet() const => _length != 0;

    /// Whether this is an IP address, which is matched and sent differently.
    bool isAddress() const => _isAddress;

    /// The name, in lower case.
    const(char)[] text() const return => _text[0 .. _length];

    /// The same with a terminating NUL, for the TLS library.
    package const(char)* ptr() const return @trusted => _text.ptr;
}

///
@("name.PeerName.parse")
@safe nothrow @nogc
unittest
{
    static bool isName(scope const(char)[] host, scope const(char)[] kept, bool address = false)
    {
        auto name = PeerName.parse(host);
        return name.hasValue && name.value.text == kept && name.value.isAddress == address;
    }

    assert(isName("example.org", "example.org"));
    assert(isName("EXAMPLE.org.", "example.org"));
    assert(isName("xn--bcher-kva.example", "xn--bcher-kva.example"));
    assert(isName("_service.example", "_service.example"));
    assert(isName("localhost", "localhost"));
    assert(isName("192.0.2.7", "192.0.2.7", true));
    assert(isName("[2001:DB8::7]", "2001:db8::7", true));
    assert(isName("2001:db8::7", "2001:db8::7", true));
}

/// TLV1: these would turn the check off, or loosen it, inside the TLS library.
@("name.PeerName.refused")
@safe nothrow @nogc
unittest
{
    static immutable string[] refused = [
        "", ".", "..", ".example.org", "example..org", "example.org..", "example.org\0.evil.test",
        "\0", "*.example.org", "bücher.example", "a b", "[]", "[example.org]", "[192.0.2.7]",
        "example.org:443", "2001:db8::7::", "user@example.org",
    ];
    foreach (host; refused)
    {
        auto name = PeerName.parse(host);
        assert(name.hasError, host);
        assert(name.error.kind == TlsErrorKind.configuration);
    }
    char[64] label = 'a';
    assert(PeerName.parse(label[]).hasError);
    assert(PeerName.parse(label[0 .. 63]).hasValue);
    char[254] long_ = 'a';
    foreach (i, ref c; long_)
        if (i % 50 == 49)
            c = '.';
    assert(PeerName.parse(long_[]).hasError);
    assert(PeerName.parse(long_[0 .. 253]).hasValue);
    assert(!PeerName.init.isSet);
}
