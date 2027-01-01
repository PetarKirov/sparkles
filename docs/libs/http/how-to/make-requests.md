# Make requests

These recipes use `sparkles:http-event-horizon` in a fiber of an event loop,
here `sched`, inside the block of a client:

```d
import sparkles.http.client;

auto done = withHttpClient!((ref client) {
    // the recipes
})(sched, config); // `config` is a `ClientConfig`, and can be left out
```

Make one client and use it for everything that shares its settings. It closes
all its connections when the block ends. Fibers of the same loop can share it.

## Read a body

```d
auto got = client.get(url);
if (got.hasError)
    return report(got.error);
for (;;)
{
    auto piece = got.value.read();
    if (piece.hasError)
        return report(piece.error);             // the body is incomplete
    if (piece.value.length == 0)
        break;                                  // it is complete
    consume(piece.value);                       // valid until the next `read`
}
```

When the whole body has to be in memory, give the most that it may take.
`readAll` fails for a longer one, and `to` is any output range of bytes:

```d
auto read = got.value.readAll(to, maximum: 1 << 20);
```

Dropping the response without reading the rest is fine.

## Send a body

Bytes in memory are a `BytesBody`:

```d
auto source = BytesBody(json);
auto got = client.send(Request(url, method: "POST", fields: &fields), source);
```

Anything with `length` and `next` can be a source, such as a file that is read
piece by piece ([`isBodySource`](../../../specs/http/client.md)). To write the body
yourself, `open` the request with its size, or `BodySize.unknown`:

```d
auto sending = client.open(Request(url, method: "PUT"), BodySize.unknown);
auto sent = sending.value.write(piece);         // as often as needed
sent = sending.value.finish();
sent = sending.value.receive();                 // now `sending.value.response` has the head
```

## Add fields

```d
auto fields = Fields(client.memory);
auto added = fields.add("Accept", "application/json");
added = fields.add("Authorization", token, sensitive: true);
auto got = client.send(Request(url, fields: &fields));
```

Names and values that could end the line early are refused. The client writes
`Host`, `Content-Length` and the other fields that frame the message itself.

## Limit the time

By default connecting may take 10 seconds, the head of the response 30, and a
body may stand still for 30. There is no limit for the whole, because nobody
knows how long a download may take. Change them for a client in `ClientConfig`,
or for one request:

```d
Request request = {url: url};
request.times.head = 2.seconds;
request.times.total = 1.minutes;
```

A request also ends when the scope that it runs in is cancelled, or the scope's
deadline passes.

## Talk to a service on this machine

Some services, Docker for example, listen on a file, a Unix-domain socket. Name it
beside the URL, whose host then only says what the service is called:

```d
Request request = {url: "http://localhost/containers/json", unixSocket: "/var/run/docker.sock"};
```

`ClientConfig.unixRoutes` does the same for all requests to one origin.

## Keep requests out of the private network

When somebody else chooses the URL, they can make the program ask services that
only it can reach. Pass a filter that sees each address after the name is
resolved and before a connection is made:

```d
auto done = withHttpClient!((ref client) { /* … */ })(sched, system, config, PublicAddressesOnly());
```

Here `system` is `systemRow(sched)`: the network, clock and resolver of the
operating system.

## Trust a private authority

```d
auto trust = TlsTrust.fromPem(pem);             // of sparkles.tls
auto config = ClientConfig(trust: trust.value);
```

It replaces the authorities of the system. [Who decides about
trust](../../tls/explanation/trust.md) explains what is checked.

## Understand an error

A `ClientError` tells three things apart:

| Member         | Meaning                                                                                                  |
| -------------- | -------------------------------------------------------------------------------------------------------- |
| `kind`         | what failed: `resolve`, `connect`, `tls`, `timeout`, `truncated`, `limit` and others                     |
| `phase`        | when: while connecting, sending, waiting for the head, or reading the body                               |
| `processed`    | whether the server may have acted on the request. With `no`, sending it again is safe even for a payment |
| `io` and `tls` | what the operating system or the TLS library said                                                        |

`text(error)` puts it all in one line, which contains no URL, field or content, so it
can go to a log.
