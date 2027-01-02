---
status: accepted
owner: sparkles:event-horizon
reviewed: 2026-12-31
---

# `sparkles:event-horizon` — Networking

## Abstract

`sparkles:event-horizon`, the Sparkles event loop, lets programs connect to a
network and accept connections over IPv4 and IPv6, and with programs on the same
machine over Unix-domain sockets. It resolves names within a
deadline, tries several addresses of a host and keeps the first that connects,
and sends and receives without extra copies. It behaves the same on Linux,
macOS, Android and Windows. A test can replace the network with a simulated one,
whose delays, packet sizes and failures it controls in virtual time.

## Introduction

A network client does the same work before its first protocol byte: turn a host
name into addresses, choose among them, open a socket, set its options, and set
deadlines, so that a silent peer cannot block it forever. A server has the same
work for the connections it accepts. Each step has platform differences and
failure modes that look like success in a quick test, such as an address that
never answers, a lookup that outlives its deadline, or a descriptor inherited by
a child process.

The [main specification](./SPEC.md) defines the loop, the buffers, the fiber
operations and the capability model. This page defines the network capability, a
value that a program must be given before it can use the network. The [platform
survey](../../research/http/platforms.md) measures how the systems differ.

The approach keeps policy out of the sockets. A stream owns a descriptor and
moves bytes. A resolver answers one question about one address family. The
choice of which address to try, and when, is made by a [state
machine](../../glossary.md#sans-io) that performs no I/O and reads no clock, so
its timing rules can be tested with a table of inputs and expected results. The
capabilities that do the I/O are values passed in, so the same connector runs
over a real network and a simulated one.

TLS, HTTP and QUIC are not here: they are consumers. Raw sockets and multicast
are out of scope because no HTTP program needs them. So are passing descriptors
and reading a peer's credentials over a Unix-domain socket. A DNS protocol
implementation is out of scope because the system's resolver knows the machine's
configuration. Proxies belong to the protocol that speaks them.

[Section 1](#_1-the-contract-at-a-glance) states the invariants. Section 2
covers addresses, section 3 streams and listeners, section 4 receiving, section
5 name resolution, section 6 connecting to a name, section 7 datagrams, and
section 8 sending and receiving without copies. [Section 9](#_9-simulation)
specifies the simulated network, [section 10](#_10-verification) names the check
for each requirement and records the evidence, and section 11 records the
decisions. Delivery order is in the [HTTP plan](../http/PLAN.md).

## 1. The contract at a glance

1. **A stream closes its socket exactly once.** It is move-only; dropping it
   closes it.
2. **A verb parks until its terminal completion.** Memory lent to a verb is
   free when the verb returns, whatever the outcome.
3. **Input from outside is parsed, never asserted.** A malformed address is an
   error value.
4. **A deadline bounds the wait, not the work.** A lookup the system library
   refuses to stop is abandoned, and its memory outlives the caller.
5. **Every address passes the filter before a socket exists.** That includes
   literal addresses.
6. **What a platform cannot do is reported,** as an error or a capability
   value, and never silently skipped.

## 2. Addresses

<a id="ehn1-parsing"></a>
**EHN1: Parsing.** `parseIpAddress(text, port)` **must** return a `SockAddr`
for an IPv4 address written as four decimal fields without leading zeros, and
for an IPv6 address in the text forms of
[RFC 4291 §2.2](https://www.rfc-editor.org/rfc/rfc4291#section-2.2). Every
other input, including octal, hexadecimal and one-part IPv4 forms, brackets
and a zone identifier, **must** fail with `invalidArgument`. The operation is
`@safe pure nothrow @nogc`.

_Rationale:_ The system's parser accepts `127.1` and `0177.0.0.1`. Two parsers
that disagree about a host are how an address filter is bypassed.

<a id="ehn2-layout"></a>
**EHN2: Layout.** A `SockAddr` built by this library **must** have the layout
of the platform's `sockaddr_in` or `sockaddr_in6`, including the leading length
byte on macOS. Accessors `family`, `port` and `ipBytes` **must** return the
values it was built from. Two addresses are equal when family, port, address
and scope are equal, regardless of padding.

<a id="ehn3-text"></a>
**EHN3: Text.** `writeSockAddr` **must** write IPv4 in dotted decimal and IPv6
in the canonical form of [RFC 5952](https://www.rfc-editor.org/rfc/rfc5952),
with brackets when a port follows. Parsing the address part returns an equal
address when the scope is zero; a scope is not written.

<a id="ehn4-reachability"></a>
**EHN4: Reachability class.** `isGloballyReachable(SockAddr)` **must** be true
exactly for addresses that the IANA special-purpose registries for
[IPv4](https://www.iana.org/assignments/iana-ipv4-special-registry) and
[IPv6](https://www.iana.org/assignments/iana-ipv6-special-registry) do not mark
as not globally reachable; where entries overlap, the most specific one decides.
Multicast and the deprecated site-local range `fec0::/10` are not globally
reachable. An IPv6 address that carries an IPv4 address (IPv4-mapped, the
deprecated IPv4-compatible `::/96`, NAT64's `64:ff9b::/96`, 6to4) **must** be
classified by the IPv4 address as well: it is reachable only if both are. An
entry for which the registry gives no answer counts as not reachable, 6to4
excepted. The source names the registry edition it was made from.

<a id="ehn46-unix-addresses"></a>
**EHN46: Unix-domain addresses.** `unixSocket(path)` **must** return a
`SockAddr` with the layout of the platform's `sockaddr_un`. It **must** fail with
`invalidArgument` for an empty path, a path with a NUL byte in it, and a path
that does not fit the structure with its closing NUL (107 bytes, on macOS 103).
On Linux and Android a path that begins with a NUL byte and has more behind it is
an abstract name, for which no file exists; elsewhere it fails. `unixPath`
returns what the address was built from, and nothing for a socket that is bound
to nothing. Two such addresses are equal when their paths are. `writeSockAddr`
**must** write `unix:` and the path, an abstract name as `@` and the name, with
control bytes and backslashes escaped. No such address is globally reachable.

_Rationale:_ A path that is cut short names another socket.

## 3. Streams and listeners

<a id="ehn5-ownership"></a>
**EHN5: Ownership.** `Stream`, `Listener` and `DgramSocket` **must** be
move-only, and their destructor **must** close the descriptor. `close()` closes
early and is idempotent. Destroying, closing or moving a socket while another
fiber has an operation outstanding on it is a programmer error, checked by an
assertion. So is a second operation in the same direction: one fiber at a time
accepts from a listener, one receives from a stream and one sends on it, while
receiving and sending go on side by side. A stream that a child fiber uses **must** be owned by that child
([EHN45](#ehn45-handing-over)) or by a frame outside the `withScope` call,
because the frame of a scope's body ends before the scope waits for its
children.

_Rationale:_ With copyable handles, a `race` that drops the loser's value
leaks its descriptor. Ownership turns every such path into a close. Two fibers
that receive from one stream would get its bytes in no known order, and kqueue
keeps one waiter per socket and direction: the first fiber would never wake.

<a id="ehn45-handing-over"></a>
**EHN45: Handing over.** `Scope.spawnWith(move(value), fn)` **must** move a
move-only value into the child before the child can run, pass it to `fn` by
reference, and destroy it when the child ends or when the spawn is refused. It
**must not** use the garbage collector.

_Rationale:_ A loop that accepts streams and spawns a fiber for each has no
other place to keep them: a delegate that captured the loop's variable would
find the stream closed.

<a id="ehn6-inheritance"></a>
**EHN6: No inheritance.** Every socket this library creates or accepts **must**
be closed in child processes and **must not** block the loop's thread, from the
moment it exists where the system offers that atomically.

<a id="ehn7-families"></a>
**EHN7: Families.** `connect` and `listen` **must** take the socket's family
from the address and work for IPv4 and IPv6 on every backend. A family the
system does not support fails with `unsupported`. A Unix-domain address works in
the same way, by [EHN47](#ehn47-unix-streams).

<a id="ehn47-unix-streams"></a>
**EHN47: Unix-domain streams.** On Linux, macOS and Android `connect` and
`listen` **must** accept the addresses of [EHN46](#ehn46-unix-addresses), and
their streams satisfy every requirement of sections 3 and 4, with these
differences. On Windows both fail with `unsupported`.

- **The file.** `listen` creates the socket's file and **must** fail with
  `addressInUse` when anything exists at the path. Closing the listener **must**
  remove the file, unless the path no longer leads to the file that `listen`
  made. Connecting to a path without a file fails with `notFound`, and to a file
  whose listener is gone with `connectionRefused`.
- **Options.** `keepAlive` and `sharePort` are `unsupported`. `noDelay`,
  `reuseAddress` and `v6Only` ask for nothing there and are accepted.
- **A full queue.** When as many connections wait as the listener allows,
  `connect` **must** go on waiting on Linux and Android, and stay cancellable.
  macOS refuses the connection.
- **Reset.** When a peer closes before it has read everything, the other end
  sees `connectionReset` on some systems and an orderly end on others. A protocol
  **must not** rely on either.

_Rationale:_ A file left by a program that crashed keeps the path. The library
does not remove it, because a connection attempt cannot tell a dead listener
from one that is about to start, and only the program knows whether the path is
its own. Who may connect is decided by the permissions of the file and of its
directory; a program that needs privacy puts the socket into a directory that
only its user can enter.

<a id="ehn8-options"></a>
**EHN8: Options.** Creation takes options as a value:

```d
struct StreamOptions
{
    bool noDelay = true;       // no waiting to fill a segment (TCP_NODELAY)
    Duration keepAlive;        // zero: off; else idle time before the first probe
}

struct ListenOptions
{
    uint backlog = 1024;
    bool reuseAddress = true;  // rebind while old connections linger (POSIX)
    bool v6Only = true;        // an IPv6 listener never accepts IPv4
    bool sharePort = false;    // several listeners share a port (SO_REUSEPORT)
    StreamOptions accepted;    // applied to every accepted stream
}
```

An option that the platform cannot honour **must** make creation fail with
`unsupported` rather than be ignored. On Windows `reuseAddress` is not applied,
because there it lets another program take the port, and the default behaviour
already allows the rebind. `keepAlive` is rounded up to whole seconds. After it
a probe is sent every 15 s, and the connection fails when four stay unanswered.

`accepted` **must** hold on every accepted stream, whether or not the system
passes a listener's options on. `listen` **must** fail for a value the system
refuses. A connection that its peer ended before its options were set **must
not** make `accept` fail: `accept` skips it or returns it.

_Rationale:_ macOS passes on every option but the idle time before the first
probe, and refuses each option of a connection that was reset. If that refusal
came out of `accept`, a client could end the accept loop of a server.

_Rationale:_ `noDelay` is on by default because request-response protocols
write a message and wait, which is the case Nagle's algorithm delays.

<a id="ehn9-local-address"></a>
**EHN9: Bound address.** After `listen` with port 0, `Listener.localAddress`
**must** return the port the system chose. `Stream.localAddress` and
`Stream.peerAddress` return the connection's ends.

<a id="ehn10-gathering-send"></a>
**EHN10: Gathering send.** `sendAll(segments)` **must** send up to 16 byte
slices in order as if they were one, continue after a short write, and return
only when every byte was accepted by the system or the stream failed. It returns
`SendResult { size_t accepted; IoResult!void status; }`, and `accepted` **must**
be exact after a failure and after a cancellation too. A peer that does not read
**must** hold the sender back: the system is given no more than the send buffer
of the socket and one bounded piece. The slices are borrowed for the call and
free when it returns.

<a id="ehn11-half-close"></a>
**EHN11: Half-close.** `shutdownSend` **must** end the sending direction after
all accepted bytes, leaving reception open. The peer then observes an orderly
end. It is not a cancellation point and does not wait for the peer.

<a id="ehn12-stream-end"></a>
**EHN12: Receiving, end and reset.** `recvInto(memory)` **must** park until at
least one byte is there and return the number received. It **must** return zero
exactly when the peer ended its direction in order, and fail with
`connectionReset` when the connection was reset. A platform failure is reported
with its own code and never as `wouldBlock` or as an end. Bytes or an end that had
arrived when the caller was cancelled **must** be returned, and not `cancelled`.

_Rationale:_ A client watches a connection that it may use again by receiving on it,
and cancels that when it needs the connection. The answer tells whether the peer is
still there.

<a id="ehn13-no-signal"></a>
**EHN13: No signal.** Sending on a stream whose peer is gone **must** return an
error and **must not** raise a signal in the process.

<a id="ehn14-kinds"></a>
**EHN14: Error kinds.** In addition to the kinds of
[SPEC §9.1](./SPEC.md#_9-1-ioerror-and-ioresult), failures **must** map to
these, because a caller branches on each:

| Kind                                 | Meaning                                                          |
| ------------------------------------ | ---------------------------------------------------------------- |
| `unreachable`                        | no route to the host or network                                  |
| `timedOut`                           | the peer or the path gave no answer in time                      |
| `addressInUse`, `addressUnavailable` | the local address is taken, or is not an address of this machine |
| `addressRefused`                     | the caller's [address filter](#ehn30-filter) allowed no address  |
| `unavailable`                        | a service this operation needs failed, and repeating may succeed |
| `resourceExhausted`                  | a limit of this library or a resource of the system is used up   |

## 4. Lent receiving

The owned-buffer `recv` of [SPEC §7.3](./SPEC.md#_7-3-the-await-seam-and-the-direct-style-verbs)
ties one buffer to every waiting connection. A `Receiver` lends received bytes
instead, so that an idle connection needs no buffer.

```d
struct Receiver
{
    @disable this(this);
    IoResult!(const(ubyte)[]) next() return; // parks; empty at the peer's end
    void release();                          // gives the last slice back early
    IoResult!uint into(scope ubyte[] memory); // receives into the caller's memory
}
```

<a id="ehn15-lent-slice"></a>
**EHN15: Lifetime of a slice.** The slice from `next` **must** stay valid and
unchanged until the next call of `next`, `release` or `into`, or the receiver's
destruction, whichever is first. At most one slice is lent per receiver. In
builds with debug checks the memory **must** be overwritten before it is
reused, so that a use after its end is visible. A slice is also a
[lent slice](../../glossary.md#lent-slice) in the type: storing it in a global
or returning it past the receiver does not compile under DIP1000.

<a id="ehn16-idle-memory"></a>
**EHN16: Idle memory.** While `next` is parked and no slice is lent, the
receiver **must** hold no receive buffer on Linux with buffer rings and on
`kqueue`. Where a platform needs a buffer at submission, the receiver **may**
hold one, and `Receiver.idleBytes` reports its size.

<a id="ehn17-ring-exhaustion"></a>
**EHN17: Exhaustion.** When the shared buffers run out, a receiver **must**
wait for one to return and then continue. It **must not** report an error or
lose bytes. A receiver that holds a slice therefore delays others only when
every buffer is lent; the number of buffers is a loop option.

<a id="ehn18-landing"></a>
**EHN18: Landing memory.** Where received bytes land — a buffer of the
connection, a shared buffer ring, or an area the network card writes to — is
chosen when the receiver is created. A backend that cannot do what was asked
**must** use connection-owned buffers and report that choice. The contract of
this section is the same for all three.

## 5. Name resolution

<a id="ehn19-resolver"></a>
**EHN19: The capability.** A resolver is a
[capability](./SPEC.md#_10-1-capabilities) named `resolver` with one operation:

```d
IoResult!void lookup(in char[] host, AddressFamily family, ref LookupResult result);

struct LookupResult
{
    InlineBuffer!(SockAddr, 16) addresses; // port 0; the source's order
    Duration ttl;                          // zero: unknown
    uint dropped;                          // answers that did not fit
}
```

One call asks for one family. An existing name without an address of that family
**must** succeed with no addresses. A name that does not exist fails with
`notFound`, except on a system whose resolver does not tell the two apart, such
as Android's: there both **must** succeed with no addresses. A server failure or
an unreachable server fails with `unavailable`, which is the only outcome worth
repeating.

<a id="ehn20-no-lookup"></a>
**EHN20: Names that need no lookup.** `resolveHost` **must** answer these
itself, before any resolver is asked: a literal address, parsed by
[EHN1](#ehn1-parsing); and `localhost` and every name under `.localhost`, with
the loopback address of the family. A literal of the other family succeeds with
no addresses. A name that is not a literal but contains `:` or `%`, or whose
last label is all digits or begins with `0x`, **must** fail with
`invalidArgument` and never reach a resolver, because the system's resolver
reads `127.1` and `2130706433` as addresses. One trailing dot is removed from
the name for comparison and for later use by TLS, and passed to the resolver,
where it suppresses the search list.

<a id="ehn21-system-resolver"></a>
**EHN21: The system resolver.** `SystemResolver` **must** use the platform's
`getaddrinfo` on worker threads of its own, at most 16, and never on the loop's
thread or the general blocking pool. When all workers are busy, at most 64
lookups wait; the next one fails with `resourceExhausted`. The worker threads
are of a kind that can be [abandoned](#ehn22-abandon), and other calls that may
take long, such as the system's verdict on a certificate, use the same kind.

_Rationale:_ The general pool has two to four workers. Four lookups against a
dead name server would stop every file operation of the process.

<a id="ehn22-abandon"></a>
**EHN22: Abandonment.** When a caller's scope is cancelled or its deadline
passes, `lookup` **must** return without waiting for the system library. The job
owns every byte it touches. A job that has not started leaves the queue at once.
A worker whose job was abandoned **must** touch nothing but the job, not even
the caller's scheduler, which may be gone; it discards the result and frees the
job. Program exit **must not** wait for an abandoned lookup.

<a id="ehn23-cache"></a>
**EHN23: Cache.** `CachingResolver!R` **must** return a stored answer that is
younger than its `ttl`, or than 10 s when the `ttl` is unknown, and never store
failures. Concurrent lookups of the same name and family **must** share one
lookup of `R`, and cancelling one of the waiters **must not** cancel it for the
others. The shared lookup runs in a scope given to the cache at its creation; it
is cancelled when its last waiter is, and when the cache is destroyed. What a
running lookup touches belongs to the lookup and not to the cache, because the
cache may end first. It holds at most 256 names and drops the oldest. It belongs
to one loop and takes no lock.

_Rationale:_ Ten seconds spares a burst of connections its repeated lookups,
and is shorter than the interval in which people expect a changed record to
take effect. Remembered failures would outlive the outage that caused them.

## 6. Connecting to a name

A host has several addresses and some of them do not work. The connector
starts one attempt, starts the next when the first is slow or fails, and keeps
the first that succeeds, following
[RFC 8305](https://www.rfc-editor.org/rfc/rfc8305). The rules are a state
machine, the [racer](../../glossary.md#connection-racer), and a driver that
carries out its actions.

<a id="ehn24-racer"></a>
**EHN24: The racer is a value.** `ConnectRacer` **must** take events with their
time and return actions, perform no I/O, read no clock and allocate nothing. Its
events are: a family answered with addresses, a family finished without any, an
attempt has its transport connection, an attempt failed, an attempt is ready,
time passed, the deadline passed. Its actions are: start an attempt on an
address, wait until a time, cancel an attempt, succeed, fail.

<a id="ehn25-start"></a>
**EHN25: First attempt.** IPv6 is the preferred family. The first attempt
**must** start as soon as an address is known and either the preferred family
has answered or finished, or 25 ms have passed since the first address of the
other family arrived.

<a id="ehn26-next"></a>
**EHN26: Next attempt.** The next attempt **must** start as soon as all of these
hold: an untried address is known; fewer than six attempts run; and either 250
ms have passed since the last start or the newest attempt has failed, however
long ago. Addresses alternate between the families. When the newest attempt gets
its transport connection and still has work to do, the 250 ms are counted again
from that moment, once per attempt; an older attempt's connection changes
nothing.

<a id="ehn27-late-answers"></a>
**EHN27: Late answers.** Addresses that arrive during the race **must** join
the untried ones and **must not** cancel a running attempt.

<a id="ehn28-winner"></a>
**EHN28: One winner.** The first attempt that is ready wins; of two that are
ready in one turn, the one started first. When an attempt is ready in the turn
in which the [connect deadline](#ehn31-connect-deadline) passes, it wins. A
deadline of the caller's own scope is not covered by this rule. Every other
attempt **must** be cancelled, and a connection that completed at the same time
**must** be closed. When `connectHost` returns, no attempt is running and no
descriptor of a loser is open.

<a id="ehn29-ready"></a>
**EHN29: Ready is the caller's.** `connectHost` takes a function that turns a
connected stream into the caller's connection, for example by a TLS handshake.
An attempt is ready when that function succeeds, and has failed when it
fails.

_Rationale:_ A path can complete TCP and then lose every larger packet. Waiting
for the handshake finds that while another address can still win.

<a id="ehn30-filter"></a>
**EHN30: Address filter.** The caller may pass a filter, `bool allow(in
SockAddr)`. It **must** see every address before a socket is created for it,
literal addresses included, and an address it refuses **must** never be
connected to. When it refused every address, the failure's kind **must** be
`addressRefused` and not `notFound`.

<a id="ehn31-connect-deadline"></a>
**EHN31: Deadline and report.** One deadline, an event of the racer, covers
lookups and all attempts; it is 10 s unless the caller chooses. The race fails
when the deadline passes, or when both families have finished, no untried
address is left and no attempt runs. The failure is a `ConnectFailure!E`, where
`E` is the error of the [ready function](#ehn29-ready). It **must** hold the
phase that failed (lookup, filter, connect or deadline), one error, and how many
addresses were tried, were refused by the peer, timed out, and were refused by
the filter. An attempt that the deadline ended counts as timed out.

The error is the first of these that applies: `cancelled`, when the caller was
interrupted; `addressRefused`, when the filter refused every address; the first
error of the ready function, of type `E`; the first error of an attempt; the error
of a lookup, any other before `notFound`; `timedOut`, when the deadline passed;
`notFound`. A defect of the caller's functions is not a failure of the race: it
**must** reach the caller as it was thrown, after every attempt has ended.

## 7. Datagrams

HTTP/3 is the consumer that sets these requirements. The
[UDP research](../../research/http/udp-io.md) gives the measurements.

<a id="ehn32-complete-datagrams"></a>
**EHN32: Complete datagrams.** A received datagram **must** carry its exact
length, including zero, and say whether bytes were cut off. A buffer's earlier
length is never reported.

<a id="ehn33-datagram-metadata"></a>
**EHN33: Metadata.** `sendDatagrams` and `recvDatagrams` **must** carry, on
every platform where the system offers them, the peer address, the local
address, the two ECN bits and the size of the datagrams that share a buffer.
`DatagramCaps` reports what a socket can do.

<a id="ehn34-segmentation"></a>
**EHN34: Segmentation.** A buffer of several equal datagrams and a shorter last
one **must** reach the network as those datagrams, by the system's segmentation
where it works and one by one where it does not. When segmentation fails at
run time the socket **must** fall back, send that buffer's datagrams one by
one, and change its `DatagramCaps`.

<a id="ehn35-datagram-socket"></a>
**EHN35: Socket preparation.** `openDatagram(config)` **must** forbid IP
fragmentation, enable the metadata of EHN33 and request the configured buffer
sizes, and report the sizes it got.

## 8. Zero-copy

Both operations are optional, and correct without support by the system. The
[measurements](../../research/http/zero-copy.md) show where they pay.

<a id="ehn36-zero-copy-send"></a>
**EHN36: Send without a copy.** With `SendOptions.zeroCopy`, `sendAll` **may**
let the kernel read the caller's memory directly, for a segment of at least 16
KiB. It **must** then return only when the kernel no longer reads that memory.
When such a send is cancelled, the verb **must** abort the connection so that
the kernel lets go of the memory, and the stream then fails with
`connectionReset`. When the kernel reports that it copied anyway, the stream
**must** use ordinary sends from then on.

<a id="ehn37-zero-copy-receive"></a>
**EHN37: Receive into a mapped area.** Where the kernel can place payload in a
registered area ([io_uring's zero-copy
receive](https://docs.kernel.org/networking/iou-zcrx.html)), a `Receiver`
created for that landing **must** keep [EHN15](#ehn15-lent-slice) and
[EHN17](#ehn17-ring-exhaustion). The area's size is fixed by configuration,
and every stream using it **must** have a bounded socket buffer, so that one
slow reader cannot take the whole area.

## 9. Simulation

A test that needs a real network cannot say when a packet arrives.
[`SimNet`](./SPEC.md#_10-3-blessed-capabilities-and-their-doubles) runs on a
virtual clock and lets a test say exactly that.

<a id="ehn38-pipes"></a>
**EHN38: Bounded pipes.** Each direction of a simulated connection **must**
have a capacity, a segment size and a latency. A send beyond the capacity
parks. A receive returns at most one segment. Bytes become readable one latency
after they were sent. Defaults are 64 KiB, unlimited and zero.

<a id="ehn39-behaviours"></a>
**EHN39: Scripted addresses.** Per address a test **must** be able to choose:
accept after a delay, refuse after a delay, never answer, be unreachable at
once, accept and never send or read, accept and close. A connect in progress
can be cancelled.

<a id="ehn40-ending"></a>
**EHN40: Endings.** A simulated peer **must** be able to end its direction in
order, reset the connection, or fall silent, and the three **must** be
distinguishable exactly as [EHN12](#ehn12-stream-end) requires of a real stream.
Whether bytes that arrived before a reset can still be read depends on the
system: the simulation **must** offer both, and no protocol may rely on either.

<a id="ehn41-observations"></a>
**EHN41: Observations.** The simulation **must** record each connection attempt
with its virtual time and outcome, and count open handles, lent slices and
parked fibers, so a test can assert that none are left.

<a id="ehn42-same-code"></a>
**EHN42: Same code.** Code generic over the network capability **must** compile
unchanged against `RingNet` and `SimNet`, and `SimNet`'s streams satisfy every
requirement of sections 3 and 4 that does not name the operating system. The
common operations are members, and the concepts require exactly these:

| Concept         | Operations                                                                                                                             |
| --------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| `isNet`         | `connect(SockAddr, StreamOptions)`, `listen(SockAddr, ListenOptions)`; the types `Stream`, `Listener`                                  |
| `isListener`    | `accept()`, `localAddress`, `close()`                                                                                                  |
| `isByteStream`  | `recvInto(scope ubyte[])`, `sendAll(scope const(ubyte)[][])`, `shutdownSend()`, `localAddress`, `peerAddress`, `close()`; not copyable |
| `isDatagramNet` | `openDatagram(config)`; the type `DgramSocket`                                                                                         |
| `isDatagram`    | `sendDatagrams`, `recvDatagrams`, `caps`, `localAddress`, `close()`; not copyable                                                      |

`SimResolver` holds, per name and family, an answer or an error and a delay.

<a id="ehn44-interruptible-park"></a>
**EHN44: Interruptible waits.** A wait on the virtual clock or the simulated
network **must** be interruptible: `park` of the [waker
seam](./SPEC.md#_10-3-blessed-capabilities-and-their-doubles) says whether it
was woken or interrupted, and an interrupted wait withdraws its handle from the
clock or the network before it returns. `TestSched` **must** offer deadlines
measured by its `TestClock`. The loser of a race in virtual time then ends at
the moment the winner does.

<a id="ehn43-datagram-link"></a>
**EHN43: Simulated datagrams.** A simulated datagram link **must** drop,
repeat, reorder, delay and mark datagrams by a script or by a seeded random
sequence, and replay the same sequence for the same seed.

## 10. Verification

A **loopback** check runs on every platform's test job against a real socket
on this machine. A **model** check runs on the simulated network or on the
state machine alone. A **table** check compares against values derived by hand
from the named standard.

Real systems validate the simulation: the loopback checks of EHN10 to EHN13
run the same scenario data against `SimNet`, so an assumption of the model that
a kernel does not share fails a test. No check here observes a real wide-area
network.

| Requirement  | Check that falsifies it                                                                                                                                                                                                                                                                                            |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| EHN1         | table: accepted and refused spellings, among them `127.1`, `0177.0.0.1`, `1.2.3.4.5`, `::1%lo`, `[::1]`, and every truncation of a valid address                                                                                                                                                                   |
| EHN2, EHN3   | table of RFC 5952's examples; the bytes compared with the platform's own `inet_pton` and structure; round trip                                                                                                                                                                                                     |
| EHN4         | table with the first, last and neighbouring address of each registry entry, and each embedded IPv4 form                                                                                                                                                                                                            |
| EHN5, EHN45  | model: open-handle count is zero after moves, early close, cancellation and `race`; ten streams accepted in one loop are each used by their own child after the loop has ended; a refused spawn closes its stream; compile-fail: copying a stream                                                                  |
| EHN46        | table: empty, one byte too long, NUL inside, an abstract name on each system, a line feed in the text; the bytes compared with the platform's own structure                                                                                                                                                        |
| EHN47        | the shared scenarios over a path on `SimNet` and on a real socket; a file that is no socket, a dead one, and one that another listener put in the place of the first; eight clients for a queue of one, and a cancelled ninth                                                                                      |
| EHN6         | loopback: the flag that keeps a descriptor out of child processes is read back from every socket; a large send on an accepted socket to a peer that does not read leaves the loop responsive                                                                                                                       |
| EHN7 to 9    | loopback over `127.0.0.1` and `::1`; each option read back from the system; a client that resets before `accept`; two listeners on one port                                                                                                                                                                        |
| EHN10        | model with segment sizes 1, 2 and 7 and a pipe that fills; loopback with 16 slices and 8 MiB to a slow reader; failure in the middle reports the accepted count                                                                                                                                                    |
| EHN11, EHN12 | loopback and model: half-close then receive; reset by an abortive close; the three endings give three results; bytes and an end that came before a cancellation                                                                                                                                                    |
| EHN13        | loopback: sends after the peer closed, while a handler counts the signal: none is raised                                                                                                                                                                                                                           |
| EHN14        | table of native codes per platform; loopback for a closed port and a port in use                                                                                                                                                                                                                                   |
| EHN15        | compile-fail for escaping slices; debug build reads the overwritten pattern after the lifetime ended                                                                                                                                                                                                               |
| EHN16, EHN17 | loopback with 1,000 idle receivers and 8 buffers: none is held; 9 receivers with all buffers lent make progress when one returns                                                                                                                                                                                   |
| EHN18        | loopback in each landing, one consumer, 4 MiB checked byte by byte                                                                                                                                                                                                                                                 |
| EHN19, EHN20 | model with `SimResolver`: literals, `localhost`, `127.1`, `0x7f000001` and `2130706433` never reach it; loopback: `localhost` and a name under `.invalid`                                                                                                                                                          |
| EHN21, EHN22 | a lookup function that blocks until released: a file operation completes meanwhile; the 81st lookup fails; a 100 ms deadline returns at 100 ms; release after return frees the memory, also when the scheduler is gone; abandoned jobs leave the queue; a child process exits within 1 s while a lookup is blocked |
| EHN23        | model in virtual time: hit at 9 s, miss at 11 s, a failure is asked again, one lookup for ten callers of which the one that started it is cancelled                                                                                                                                                                |
| EHN24 to 28  | the table of [scenarios with exact times](../../research/http/name-resolution.md#testing-without-a-network), on the racer alone and on the connector, and the rows below                                                                                                                                           |
| EHN29        | model: a peer that accepts and never completes the handshake loses to the next address                                                                                                                                                                                                                             |
| EHN30, EHN31 | model: a literal private address, a name with one private and one public address, and a name with private addresses only; the attempt log contains no refused address                                                                                                                                              |
| EHN32        | loopback: 0, 1, exactly the capacity and one byte more, into a buffer that held a longer datagram                                                                                                                                                                                                                  |
| EHN33 to 35  | loopback: numbered datagrams with ECN marks and sizes that do not divide the buffer; an injected failure of segmentation                                                                                                                                                                                           |
| EHN36, EHN37 | loopback: the memory is overwritten after return and the peer still receives the original; EHN37 in a virtual machine with a simulated card                                                                                                                                                                        |
| EHN38 to 43  | self-tests of the simulation with hand-computed times; the shared scenarios against loopback                                                                                                                                                                                                                       |
| EHN44        | a race of a 10 ms sleeper and a 30 s sleeper ends at 10 ms; one against a silent peer ends with no live fiber; a deadline of 1 s in virtual time                                                                                                                                                                   |

Further rows for the racer, with the delays of the research table:

| Scenario                                                                               | Attempts start at          | Result at                        |
| -------------------------------------------------------------------------------------- | -------------------------- | -------------------------------- |
| IPv6 connects at 10 ms and never becomes ready                                         | v6 at 0, v4 at 260         | 270 ms                           |
| two per family; the first connects at 300 ms and is never ready; the others are silent | 0, 250, 500, 750           | the deadline                     |
| A at 0, AAAA at 40 ms, IPv4 refuses at 26 ms                                           | v4 at 25, v6 at 40         | 50 ms                            |
| eight addresses, all silent, 10 s deadline                                             | 0, 250, … 1250, six in all | 10 s, six timed out              |
| eight addresses, silent but the second, which refuses at 1400 ms                       | 0, 250, … 1250, then 1500  | the deadline, seven tried        |
| both families have an address, all refuse at once                                      | 0, 0                       | 0 ms, `connect`, the first error |
| an attempt becomes ready in the turn in which the deadline passes                      | v6 at 0                    | the connection, not the deadline |

### Evidence ledger

The checks of implemented requirements ran on Linux with io_uring, and on macOS
with `kqueue`, and the socket scenarios on Windows as well.

An overlapped send on Windows cannot satisfy [EHN10](#ehn10-gathering-send). The
system accepted 32 MiB in one such call although the peer read nothing. A send
that waited for room reported zero bytes when it was cancelled, and the peer
received all of them. The Windows backend therefore sends pieces of at most
64 KiB with a call that does not block, and waits for room with a poll of the
socket.

| Requirement    | Status      | Evidence                                                                                                                                                                                                                                                                           |
| -------------- | ----------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| EHN1 to EHN4   | implemented | `parseIpAddress`, `writeSockAddr`, `isGloballyReachable`; tests `address.parseIpAddress.examples`, `address.layout.agreesWithThePlatform`, `address.isGloballyReachable.registryEdges`                                                                                             |
| EHN5, EHN45    | implemented | `SocketOwner`, `spawnWith`; tests `net.sim.scenarios`, `net.loopback.handedOver`, `net.loopback.oneFiberPerDirection`, `scope.spawnWith.ownsItsValue`                                                                                                                              |
| EHN6 to EHN9   | implemented | `openStream`, `openListener`; tests `net.loopback.notInherited`, `net.loopback.optionsReadBack`, `net.loopback.resetBeforeAccept`, `net.loopback.sharedPort`, `net.loopback.v6Only`, `net.loopback.noFamily`                                                                       |
| EHN10 to EHN13 | implemented | `sendAll`, `shutdownSend`, `recvInto`; tests `net.loopback.gatheredSend`, `net.loopback.cancelledSendIsExact`, `net.loopback.endings`, `net.loopback.halfClose`, `net.loopback.aSendToAGonePeerRaisesNoSignal`                                                                     |
| EHN14          | implemented | tests `sys.errorKinds.errno.network`, `sys.errorKinds.win32`, `net.loopback.refusedAndInUse`                                                                                                                                                                                       |
| EHN15          | implemented | `Receiver`; tests `net.loopback.lending`, `net.receiver.loanEnds`                                                                                                                                                                                                                  |
| EHN16 to EHN18 | not started | every receiver uses memory of its connection; lent slices tried in the [zero-copy research](../../research/http/zero-copy.md)                                                                                                                                                      |
| EHN19, EHN20   | implemented | `resolveHost`, `LookupResult`, `SimResolver`; tests `resolver.classifyHost`, `resolver.resolveHost.asksOnlyForNames`, `resolver.LookupResult.countsWhatDoesNotFit`, `systemResolver.lookup.localhost`                                                                              |
| EHN21, EHN22   | implemented | `SystemResolver`, `DetachedPool`; tests `systemResolver.outcomeOf`, `systemResolver.lookup.stuckNameService`, `detachedPool.abandon.aRunningJobOutlivesItsCallerAndTheScheduler`, `detachedPool.abandon.aWaitingJobLeavesTheQueue`, `detachedPool.exit.doesNotWaitForAStuckWorker` |
| EHN23          | implemented | `CachingResolver`; tests `resolver.cache.keepsAnswersAndNoFailures`, `resolver.cache.dropsTheOldest`, `resolver.cache.oneQuestionForManyCallers`, `resolver.cache.endsBeforeItsQuestion`                                                                                           |
| EHN24 to EHN28 | implemented | `ConnectRacer`, `connectHost`; tests `connectRacer.researchTable`, `connectRacer.specificationTable`, `connectRacer.randomScripts`, `connector.simulated.scenarios`, `connector.simulated.readyInTheTurnOfTheDeadlineWins`                                                         |
| EHN29          | implemented | test `connector.simulated.readyDecides`                                                                                                                                                                                                                                            |
| EHN30, EHN31   | implemented | `ConnectFailure`; tests `connector.simulated.filterSeesEveryAddress`, `connector.simulated.errorsOfLookups`, `connector.simulated.interruptedReturnsAtOnce`, `connector.simulated.defectOfReadyIsTheCallers`, `net.loopback.connectHost`                                           |
| EHN32 to EHN37 | not started | control messages, segmentation and zero-copy measured in [UDP](../../research/http/udp-io.md) and [zero-copy](../../research/http/zero-copy.md); no card for EHN37 was used                                                                                                        |
| EHN38 to EHN42 | implemented | `SimNet`, `SimLink`, `SimBehaviour`, `SimAttempt`; tests `net.sim.times.link`, `net.sim.times.scriptedAnswers`, `net.sim.bytesBeforeReset`, `net.sim.resetWhileSending`, `net.sim.scenarios.links`                                                                                 |
| EHN43          | not started | —                                                                                                                                                                                                                                                                                  |
| EHN44          | implemented | `ParkResult`; tests `testing.interrupt.loserEndsWithTheWinner`, `testing.deadline.virtualTime`, `net.sim.raceAgainstSilence`                                                                                                                                                       |
| EHN46          | implemented | `unixSocket`, `unixPath`; tests `address.unixSocket`, `address.unixSocket.agreesWithThePlatform`, `net.unix.abstractName`                                                                                                                                                          |
| EHN47          | implemented | `BoundPath`, `RingNet`, `SimNet`; tests `net.sim.scenarios`, `net.loopback.halfClose`, `net.loopback.endings`, `net.unix.fileOfAListener`, `net.unix.fullQueue`, the last also over libkqueue on Linux                                                                             |

## 11. Decisions

**EHN-D1: Streams own their descriptor (accepted).** The alternatives were a
separate owning wrapper beside a copyable stream, and closing by convention.
Two types would need two sets of verbs. The change breaks code that copies a
`Stream`, and that code is where the leaks are.

**EHN-D2: Resolver and connector live here (accepted).** Every network client
needs both, and neither mentions HTTP. The cost is that the general library
grows a worker pool for lookups, created on first use.

**EHN-D3: The system resolver, not a DNS library (accepted).** `getaddrinfo`
honours the machine's configuration: hosts file, search list, encrypted DNS,
VPN rules. Its cost is one thread per running lookup and no time to live. A
resolver that speaks DNS can be added behind the same capability; HTTPS records
would be the reason.

**EHN-D4: Fixed delays (accepted).** 25 ms and 250 ms instead of a delay
derived from earlier round trips. Revisit when the pool keeps such a history.

**EHN-D5: No sorting by [RFC 6724](https://www.rfc-editor.org/rfc/rfc6724)
(accepted).** A host with only a unique local IPv6 address pays up to 250 ms
per new connection to a global address. Revisit on the first report.

**EHN-D6: Unix-domain sockets are streams of this capability (accepted).** The
desktop bus, local services and terminal multiplexers listen on them. Opened by
each program they had no deadline, no simulation and no cancellation. The
alternative, a capability of its own, would double every protocol's code. On
Windows the system has such sockets too, but not with the operations that the
loop uses there; this is revisited when a program needs it.

This page settles [O19](./open-issues.md#o19-datagram-ops) and the
network part of
[O6](./open-issues.md#o6-zero-copy) for its consumers;
both entries leave the list when the requirements are verified.
