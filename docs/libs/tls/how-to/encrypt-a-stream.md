# Encrypt a stream

These recipes use `sparkles:tls-event-horizon`. They run in a fiber of an event
loop, here `sched`, and `stream` is a connected stream of
[`sparkles:event-horizon`](../../event-horizon/index.md).

```d
import sparkles.tls;
import sparkles.tls.stream;
```

## Connect to a server

```d
auto trust = awaitSystemTrust();
if (trust.hasError)
    return complain(trust.error.tried.text);    // every place that was looked at
auto config = TlsClientConfig.create(trust.value, ["http/1.1"]);
auto name = PeerName.parse(host);               // a DNS name or an IP address

auto secure = connectTls(sched, move(stream), config.value, name.value);
```

Make the trust and the configuration once and keep them: copies share one value, and
reading the system's certificates takes milliseconds. `awaitSystemTrust` reads them on
another thread. Outside an event loop call `systemTrust`.

`connectTls` ends at the deadline or the cancellation of the caller's scope. When it
fails, the stream is closed and nothing remains of the attempt. `secure.error.tls.kind`
says what happened: `untrusted`, `wrongName`, `expired`, `noCommonProtocol`,
`peerAlert` and some others. When it is `none`, the connection itself failed, and
`secure.error.io` says how.

The result has the operations of any stream: `recvInto`, `sendAll`, `shutdownSend`,
`close`. One fiber may receive while another sends.

## Tell a finished answer from a cut one

A receive of zero bytes means that the peer said it was finished. When the connection
merely ended, the receive fails and `isTruncated` is set. Somebody on the way can cause
that, so treat what was received until then as incomplete, unless the protocol above
says otherwise.

## Trust a private authority

```d
auto trust = TlsTrust.fromPem(readText("authority.pem"));
```

It replaces the system's authorities and is not added to them.
`TlsClientConfig.dangerouslyAcceptAnyCertificate` switches the check off. Such a
connection reports `certificateUnchecked`.

## Serve

```d
auto credentials = TlsCredentials.fromPem(chain, key);
if (credentials.hasError)
    return complain(credentials.error.text);    // also when the two do not belong together
auto config = TlsServerConfig.create([credentials.value], ["http/1.1"]);

auto secure = acceptTls(sched, move(accepted), config.value);
```

With several credentials, a client gets the first whose certificate is for the name it
asks for. To change certificates, create a new configuration and use it from then on.
Connections that exist keep the old one.

## Resume sessions

A store lets a second connection to the same server skip a part of the handshake. It
belongs to one event loop:

```d
TlsSessionStore sessions;
TlsConnectOptions options = {sessions: &sessions, service: 443};
auto secure = connectTls(sched, move(stream), config, name, options);
```

## Test without files or a network

`sparkles.tls.testing` makes an authority and certificates in memory, with the names and
dates that a test needs:

```d
auto authority = new TestAuthority;
auto issued = authority.issue("DNS:example.test,IP:127.0.0.1");
auto trust = TlsTrust.fromPem(authority.pem).value;
auto server = TlsServerConfig.create([issued.credentials]).value;
```

## Read the traffic in a packet analyser

Create the configuration with `keyLog: true` and write the lines that `takeKeyLog` gives
to a file. The `SSLKEYLOGFILE` variable of other programs has no effect here. Whoever has
the lines can read the recorded connections.
