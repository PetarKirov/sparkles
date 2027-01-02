/// What a program tells a client (`docs/specs/http/client.md`).
module sparkles.http.config;

import core.time : Duration;

import sparkles.base.memory_source : MemorySource;

import sparkles.event_horizon.address : isGloballyReachable, SockAddr;
import sparkles.event_horizon.connector : ConnectOptions;

import sparkles.http.credentials : Credential;
import sparkles.http.fields : Fields;
import sparkles.http.decoding : Decoding;
import sparkles.http.limits : ClientLimits;
import sparkles.http.proxy : ProxyRules;
import sparkles.http.retry : RetryPolicy;

import sparkles.tls.config : TlsCredentials;
import sparkles.tls.trust : TlsTrust;

/// HC40: the requests to one origin go to a Unix-domain socket.
struct UnixRoute
{
    const(char)[] origin; /// a URL, of which only the origin counts
    const(char)[] path;   /// of the socket
}

/// HL27: the client remembers each request of a chain.
enum uint mostRedirects = 50;

/// What all requests of a client have in common. What it refers to is borrowed for as
/// long as the client lives.
struct ClientConfig
{
    /// The limits, and with them the times for a head and for progress (HC20).
    ClientLimits limits;

    /// How connections are made. Its `race.deadline` is the time for connecting,
    /// the handshake included.
    ConnectOptions connect;

    /// Whose certificates are accepted. Left out, the system's authorities are.
    TlsTrust trust;

    /// What the client presents when a server asks who it is.
    TlsCredentials credentials;

    /// The time at which certificates have to be valid, in seconds since 1970; the
    /// system's clock is read if it is left out.
    long certificateTime = long.min;

    /// HC7. Null for none.
    const(char)[] userAgent = "sparkles-http";

    /// Origins that are reached through a file.
    const(UnixRoute)[] unixRoutes;

    /// Where the memory comes from. TLS uses its library's.
    MemorySource memory;

    /// HC30: the proxies, or null. `proxyFromEnvironment` reads what the user of the
    /// system has chosen.
    const(ProxyRules)* proxies;

    /// HC28: secrets that each go to one origin only.
    const(Credential)[] authorizations;

    /// HC26: how many redirects a request follows, up to $(LREF mostRedirects). Ten is a
    /// usual number.
    uint followRedirects;

    /// HC24: whether requests are repeated that the server, or the way to it, refused
    /// for now.
    RetryPolicy retry;

    /// HC33: how bodies are decoded; left out, they are not. See $(LREF decode).
    Decoding decoding;

    /// HC34: asks for the codings that `Decoder` knows, such as that of
    /// `sparkles:content-coding`, and decodes bodies up to `maximum` bytes.
    void decode(Decoder)(ulong maximum)
    {
        decoding = Decoding.with_!Decoder(maximum);
    }
}

/// Times of one request (HC20). Zero means the client's.
struct RequestTimes
{
    Duration connect;              /// resolution, connection and handshake
    Duration head;                 /// from the request's end to the response's head
    Duration bodyIdle;             /// without progress on a body
    /// of all attempts, up to the end of the response; pauses of the program count too
    Duration total = Duration.max;
}

/// What to ask for.
struct Request
{
    const(char)[] url;            ///
    const(char)[] method = "GET"; ///
    const(Fields)* fields;        /// more fields, or null
    const(char)[] unixSocket;     /// HC40: a path, or null
    bool expectsContinue;         /// H1C6: ask before the body is sent
    RequestTimes times;           ///

    /// HC28: secrets for this request, before those of the client.
    const(Credential)[] authorizations;

    /// HC23: sending it twice does no harm, whatever its method says.
    bool repeatable;
}

/// The filter of a client that only talks to the public internet (HC32).
struct PublicAddressesOnly
{
    ///
    bool opCall(in SockAddr address) const @safe pure nothrow @nogc => isGloballyReachable(address);
}
