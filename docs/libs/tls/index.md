# `sparkles:tls`

`sparkles:tls` gives a program encrypted, authenticated connections over any
byte stream. It drives an established TLS library, OpenSSL by default or AWS-LC,
as an engine that takes bytes and returns bytes. `sparkles:tls-event-horizon`
puts that engine on the connections of
[`sparkles:event-horizon`](../event-horizon/index.md), and is what most programs
want.

Use it when a program talks to another machine and somebody in between must not
read or change what is said. The library checks the other side's certificate
against what the operating system trusts, and there is no way to forget the
name: a client connection cannot be created without one.

```d
auto name = PeerName.parse("example.org");      // refuses an empty or odd name
auto trust = awaitSystemTrust();                // whom this system trusts
auto config = TlsClientConfig.create(trust.value, ["http/1.1"]);
auto secure = connectTls(sched, move(stream), config.value, name.value);
if (secure.hasError)
    return report(secure.error);                // what failed, and in whose words
secure.value.sendAll(request);
```

Everything is `@safe nothrow @nogc`. Errors are values that keep their text.

## Pages

| Page                                                       | For                                                                   |
| ---------------------------------------------------------- | --------------------------------------------------------------------- |
| [Encrypt a stream](./how-to/encrypt-a-stream.md)           | connecting, serving, a private authority, resumption, tests, key logs |
| [Build for each system](./how-to/build-for-each-system.md) | where the TLS library comes from on Linux, macOS, Android and Windows |
| [Who decides about trust](./explanation/trust.md)          | what is checked, by whom, and what is not checked                     |
| [Specification](../../specs/tls/SPEC.md)                   | the contract, requirement by requirement                              |
| [TLS research](../../research/http/tls.md)                 | how the two TLS libraries behave, with measurements                   |

A complete client is
[`https-head.d`](../../../libs/tls-event-horizon/examples/https-head.d): it
resolves a name, races the addresses, does the handshake and prints the answer to
one request.

## The engine on its own

`TlsEngine` performs no I/O, so it works over anything that carries bytes. The
program moves ciphertext in and out, and the engine says what it needs next:

| Step          | Meaning                                                                        |
| ------------- | ------------------------------------------------------------------------------ |
| `done`        | the operation did its work                                                     |
| `wantInput`   | feed more received bytes, then call again                                      |
| `wantOutput`  | send what `drain` gives, then call again                                       |
| `wantVerdict` | the operating system has to judge the certificate; answer with `supplyVerdict` |
| `closed`      | the peer said that it is finished                                              |
| `truncated`   | the transport ended without that: what was received may be incomplete          |
| `failed`      | the connection is over; `error` says why                                       |

Two engines talk to each other here without a socket. The certificate is made in
memory by `sparkles.tls.testing`:

```d
#!/usr/bin/env dub
/+ dub.sdl:
    name "tls_two_engines"
    dependency "sparkles:tls" path="../../.."
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/

import core.lifetime : move;
import std.stdio : writeln;

import sparkles.tls;
import sparkles.tls.testing : TestAuthority;

/// Carries what one engine wants to send to the other one.
void carry(ref TlsEngine from, ref TlsEngine to)
{
    ubyte[4096] buffer;
    while (const n = from.drain(buffer[]))
        to.feed(buffer[0 .. n]);
}

void main()
{
    auto authority = new TestAuthority;
    auto trust = TlsTrust.fromPem(authority.pem).value;
    auto forClients = TlsClientConfig.create(trust, ["greeting/1"]).value;
    auto forServer = TlsServerConfig.create(
        [authority.issue("DNS:example.test").credentials], ["greeting/1"]).value;

    auto dialled = TlsEngine.client(forClients, PeerName.parse("example.test").value);
    auto answered = TlsEngine.server(forServer);
    auto client = move(dialled.value), server = move(answered.value);

    while (!client.isEstablished || !server.isEstablished)
    {
        cast(void) client.handshake();
        carry(client, server);
        cast(void) server.handshake();
        carry(server, client);
    }
    writeln(client.protocolVersion, ", ", client.protocol);

    size_t n;
    client.write(cast(const(ubyte)[]) "hello", n);
    client.close();
    carry(client, server);

    ubyte[64] plain;
    writeln(server.read(plain[], n), ": ", cast(const(char)[]) plain[0 .. n]);
    writeln(server.read(plain[], n));
}
```

```ansi
TLSv1.3, greeting/1
done: hello
closed
```
