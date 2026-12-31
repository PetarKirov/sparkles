# Name resolution and connection establishment

How a completion-based HTTP client should turn a host name into a connected socket: who asks the resolver, what may be cached, which address is tried when, and how all of it is tested without a network.

| Field           | Value                                                                                                                                                                                          |
| --------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Question        | Resolver, cache, address racing and address policy for `sparkles:http`                                                                                                                         |
| Resolvers read  | `getaddrinfo` as used by [curl][curl], [Go][go], [.NET][dotnet], [hyper-util][hu]; [c-ares][cares]; [hickory-dns][hickory]; [systemd-resolved][resolved]                                       |
| Racers read     | curl, Go, [Chromium][chromium], hyper-util, .NET, [Node.js][node]                                                                                                                              |
| Normative text  | [RFC 8305][rfc8305] (Happy Eyeballs v2), [HEv3 draft -06][hev3], [RFC 6724][rfc6724] (address selection), [RFC 9460][rfc9460] (SVCB and HTTPS records), [RFC 2308][rfc2308] (negative caching) |
| Starting point  | `net.d`, `live.d`, `blocking_pool.d` and `schedule.d` of `sparkles:event-horizon` at [`64eedfcd`][sparkles]                                                                                    |
| Companion pages | [Client policy](./client-policy.md), [TLS](./tls.md), [curl](./curl.md), [Go](./go.md), [.NET](./dotnet.md), [the Go netpoller](../async-io/go-netpoller.md)                                   |

**Last reviewed:** December 30, 2026

---

## Overview

### The answer in short

1. **Call `getaddrinfo` on worker threads, once per address family.** It is the only resolver that agrees with the rest of the machine about `/etc/hosts`, search domains, mDNS, VPNs and containers. Two calls, one for `AF_INET6` and one for `AF_INET`, give the racer partial answers that one `AF_UNSPEC` call withholds.
2. **Do not run it on `BlockingPool` as it is.** A job there cannot be abandoned: the caller waits for it past its own deadline. Lookups need a pool of their own and jobs that own their memory.
3. **Put both behind a `resolver` capability**, so that tests script the answers and a DNS-speaking resolver can replace the default later.
4. **Race addresses with a small state machine without I/O**, using the constants of the third Happy Eyeballs draft: 25 ms resolution delay, 250 ms between attempts, next attempt at once after a failure.
5. **Run the address filter on every address immediately before `connect`**, including literal addresses.
6. **Leave HTTPS records, ECH and TCP Fast Open out of the first version.** For a client without HTTP/3 and without ECH, an HTTPS record offers little. HTTP/3 changes that: the record is the only way to know before the first connection that a host speaks it. See [reaching HTTP/3](./http3.md#reaching-http-3).

### What must come first in event-horizon

The client cannot connect to an IPv6 address today, whatever resolver it has. [What is missing](#what-is-missing-in-event-horizon) lists the gaps with their lines.

---

## Who asks the resolver

| Option                        | Agrees with the system       | TTL                      | HTTPS records | Partial answers        | Fits a completion loop                  | Cost                     |
| ----------------------------- | ---------------------------- | ------------------------ | ------------- | ---------------------- | --------------------------------------- | ------------------------ |
| `getaddrinfo` on a pool       | Yes, by definition           | No                       | No            | By one call per family | Blocks a thread; cannot be cancelled    | Thread pool              |
| [c-ares][cares]               | `files` and `dns` order only | Yes, `ai_ttl`            | Yes           | Per family             | Readiness-shaped: needs poll operations | C dependency, own heap   |
| Own stub resolver on the loop | As far as we write it        | Yes                      | Yes           | Natural                | Natural: datagram verbs exist           | Months of edge cases     |
| systemd-resolved over varlink | Yes, where it runs           | Only through raw records | Raw records   | Per family             | Natural: Unix stream socket and JSON    | Linux with resolved only |

### getaddrinfo on a pool

The interface is poor and the answers are right. The poor parts are known and each has a known remedy:

- **It blocks.** The usual bound comes from `resolv.conf`: Go's reader documents the same defaults, a [5 s timeout and 2 attempts][go-resolvconf], per server. Chromium allows [64 concurrent system lookups][cr-64]. From 2010 to 2020 the limit was 6, out of fear of home routers that failed under more; an experiment in 2020 found none left.
- **It cannot be cancelled.** Go runs the call in a goroutine and stops waiting. The comment on [`doBlockingWithCtx`][go-blocking] states the contract: "blocking func may still be running after this function finishes". Go also takes a slot from a thread limit first, so that abandoned calls cannot pile up without bound. curl [detaches][cu-detach] threads that are still busy when the pool is destroyed.
- **It loses the TTL.** See [caching](#caching).
- **It delays the good family for the bad one.** An `AF_UNSPEC` call returns when both answers are in. curl starts [separate AAAA and A queries][cu-two] on separate threads. The draft names this as the way out for a synchronous API: ["separate synchronous queries for each record type in parallel"][hev3-4].

curl sizes its pool at [0 to 20 threads, idle for 2 s][cu-pool] in a multi handle. Zero minimum is right: most programs that link an HTTP client resolve a handful of names.

### c-ares

c-ares parses `nsswitch.conf`, but keeps only [the words for files and DNS][ca-nss] and skips the rest. A machine whose hosts line has `mymachines`, `mdns4_minimal` or `resolve` gets different answers from c-ares and from `ping`. It does read the platform's configuration on Windows, macOS and Android, sorts by RFC 6724, and exposes [a TTL per address][ca-ttl].

Its I/O model does not match ours. The replaceable [socket functions][ca-sockfn] must be non-blocking and must fail with `EAGAIN`, and the library then asks for [readable and writable notifications][ca-statecb]. On a completion loop this means one poll operation per descriptor, and the actual sends and receives as system calls outside the ring. It allocates throughout, through hooks that are [process-wide and must be set before other threads start][ca-init]. Good for its purpose; wrong shape for this one.

### An own stub resolver

Go shows the price. Its pure resolver decides per name whether it can be trusted, and [hands the name to libc][go-order] when it sees an unknown `resolv.conf` option, an `nsswitch.conf` source it does not know, non-default criteria, `myhostname`, a `.local` name with an mDNS source, or a backslash or percent sign in the name. On Windows, macOS, iOS and Android it [prefers libc always][go-prefers]:

> Darwin pops up annoying dialog boxes if programs try to do their own DNS requests, so prefer cgo.

So a correct stub resolver on Linux still needs the `getaddrinfo` path beside it. The stub also has protocol duties of its own: TCP as well as UDP ([RFC 7766 §5][rfc7766]), unpredictable source ports and query identifiers ([RFC 5452 §9.2][rfc5452]), an EDNS size (Go uses [1232 bytes][go-edns]), search lists and `ndots`, re-reading configuration (Go checks [every 5 s][go-reload]).

The one thing it buys that libc cannot give is arbitrary record types, HTTPS records above all. curl arrived at the same place from the other side: with threaded `getaddrinfo` for addresses it can use [c-ares only for the HTTPS record][cu-httpsrr]. A small query-only stub, which asks one question of the configured server and is allowed to fail, is a sensible second step. It never decides an address on its own.

### systemd-resolved

The varlink socket at [`/run/systemd/resolve/io.systemd.Resolve`][sd-socket] is what glibc's own `nss-resolve` module uses. [`ResolveHostname`][sd-host] takes a name and one family and returns interface, family and address, without a TTL. [`ResolveRecord`][sd-record] returns records of any type in [wire form][sd-raw], where the TTL is. Connecting with a Unix stream socket and exchanging JSON is easy for the loop, cancellable, and correct wherever resolved is the system resolver. It exists on some Linux machines only, so it can be an optimisation of the capability and never the default.

---

## Caching

`getaddrinfo` gives no TTL, and everyone who uses it invents one. Chromium says so: ["System resolver results give no TTL, so an arbitrary caching time is needed."][cr-ttl]

| Client                                | Positive            | Negative                                  | Source of the number                                      |
| ------------------------------------- | ------------------- | ----------------------------------------- | --------------------------------------------------------- |
| [curl][cu-cache]                      | 60 s                | [30 s: entries age twice as fast][cu-neg] | Fixed                                                     |
| [Chromium][cr-cache], system resolver | 60 s                | 0 s                                       | Fixed                                                     |
| Chromium, own DNS                     | TTL, at least 60 s  | Not checked                               | Record                                                    |
| [Go][go-group]                        | None                | None                                      | Only merges lookups in flight; hosts file [5 s][go-hosts] |
| [undici's DNS interceptor][un-dns]    | At most 10 s        | None: a missing name deletes the entry    | Fixed cap                                                 |
| [hickory-dns][hi-cache]               | TTL, no minimum     | TTL, no minimum                           | Record; 8192 responses                                    |
| [c-ares][ca-cache]                    | TTL, at most 3600 s | Zone's SOA value, same cap                | Record                                                    |
| [systemd-resolved][sd-cache]          | TTL, at most 2 h    | Not checked                               | Record                                                    |

Three points decide the design.

**The pool does most of the work.** A pooled connection needs no name. A name cache matters when many connections open to one host, or when connections are short. On a machine with resolved or nscd there is a cache behind `getaddrinfo` already.

**Merging matters more than caching.** Go caches nothing and still avoids the stampede: concurrent lookups of one name [share one call][go-group].

**A failure is not a negative answer.** curl separates them in [`gai_negative`][cu-gaineg]: only "no such name" and "no data" are cached; "Transient failures like EAI_AGAIN and local troubles must not count as negative answers." RFC 2308 allows an hour or more for a real negative answer ([§5][rfc2308-5]) and at most five minutes for a server failure ([§7.1][rfc2308-71]). With no SOA in hand, a client has no basis for either.

Position: a bounded table keyed by name and family, 10 s for positive answers, none for negative ones, merging always, and a switch to turn it off. The 10 s is a judgement: it covers a burst of connections and follows a failover quickly. If the capability returns a real TTL, use the smaller of the TTL and a configured maximum.

A cached address that no longer connects must not stay. When every address of an entry has failed, drop the entry.

---

## Happy Eyeballs

### Three versions

|                               | [RFC 6555][rfc6555] (2012)   | [RFC 8305][rfc8305] (2017)         | [HEv3 draft -06][hev3] (November 2026)          |
| ----------------------------- | ---------------------------- | ---------------------------------- | ----------------------------------------------- |
| Shape                         | Two families, one head start | One list, staggered starts         | The same, plus protocol and service groups      |
| Wait for the other DNS answer | —                            | 50 ms, for AAAA after A            | [**25 ms**][hev3-4], for AAAA and HTTPS records |
| Delay between attempts        | 150–250 ms                   | 250 ms                             | 250 ms                                          |
| Lower bounds                  | —                            | 100 ms recommended, 10 ms absolute | The same                                        |
| Upper bound                   | —                            | 2 s                                | 2 s                                             |
| After a failure               | —                            | Next attempt at once               | The same                                        |
| Success means                 | TCP                          | TCP                                | [TLS, where TLS is used][hev3-61]               |

The draft is in working group last call, so its numbers can still move. It says they were found empirically on production devices. Two changes matter here. The resolution delay halved. And a winner is now declared after the TLS handshake:

> When TLS is used on top of TCP (such as for encrypted HTTP connections), clients SHOULD wait for the TLS handshake to successfully complete before cancelling other connection attempts.

The reason given is a middlebox that accepts TCP on behalf of a server that is not there.

### What clients do

| Client                          | Shape                                              | Delay                                        | Notes                                                             |
| ------------------------------- | -------------------------------------------------- | -------------------------------------------- | ----------------------------------------------------------------- |
| [curl][cu-he]                   | One list, alternating families, IPv6 first         | [200 ms][cu-het]                             | At most [6 attempts][cu-max]; the oldest is dropped for a new one |
| [Go][go-par]                    | Two racers, one per family; serial inside a family | [300 ms][go-300]                             | The first address's family is the primary one                     |
| Chromium                        | Two racers                                         | [300 ms][cr-300] in the class, but see below | v3 behind a [flag that is off][cr-v3]                             |
| [hyper-util][hu-300], default   | Two racers                                         | 300 ms                                       | RFC 6555                                                          |
| [hyper-util][hu-cad], optional  | One list                                           | Caller's, at least 10 ms                     | RFC 8305                                                          |
| [.NET][dn-parallel], `Parallel` | Two chains of lookup and connect                   | None: both start together                    | Off by default; the [HTTP handler](./dotnet.md) does not use it   |
| [Node.js][node]                 | One list, one attempt at a time                    | 500 ms per attempt                           | An attempt is abandoned, not raced                                |

Chromium's 300 ms is the number everyone quotes, curl's own [manual page][cu-hedoc] included. It is no longer what a desktop build uses. Two features, on by default outside Cronet, [replace it][cr-adjust]: 100 ms when nothing is known, otherwise 1.1 times the measured round-trip time, between 50 ms and 1500 ms. The delay is [computed][cr-rtt] from the destination's own history first and the network's average second. A fixed delay is a guess at one round trip, and a client with a connection pool has the measurements.

Two-racer designs have a weakness the staggered list lacks. With two dead IPv6 addresses and a live IPv6 third, Go waits for a [per-address timeout][go-partial] inside the family: the remaining time divided by the remaining addresses, but at least 2 s.

### The state machine

The racer needs no socket and no clock of its own. It is a value that takes events and returns actions, like the [sans-I/O](./concepts.md#sans-io) protocol cores.

| Event                       | Effect                                                                    |
| --------------------------- | ------------------------------------------------------------------------- |
| `answer(family, addresses)` | Filter, append, interleave the part not started yet                       |
| `noAnswer(family)`          | Mark the family finished                                                  |
| `attemptFailed(i, error)`   | Remember the error; if `i` was the newest attempt, the next may start now |
| `attemptReady(i)`           | Winner; every other attempt becomes a cancel action                       |
| `now(t)`                    | Let timers fire                                                           |

| Action                  | Condition                                                                                                          |
| ----------------------- | ------------------------------------------------------------------------------------------------------------------ |
| Start the first attempt | An address is known, **and** either the preferred family has finished or 25 ms have passed since the first address |
| Start the next attempt  | An address is left, **and** either 250 ms have passed since the last start or that attempt has failed              |
| Wait until `t`          | Neither holds and a timer is running                                                                               |
| Fail                    | All lookups are finished, no address is left, no attempt runs                                                      |

Bounds keep it allocation-free: 16 addresses per family, six attempts in flight as in curl. A name with more addresses than that loses the tail, which must be counted in a metric and not hidden.

Rules that implementations learned:

- **Accept a completed connection before looking at the deadline.** curl does so ["even if the application was late in calling us"][cu-late].
- **A late answer still counts.** Addresses that arrive during the race join the list. An attempt already running is never cancelled because of them ([§4.3][hev3-43]).
- **Report the first error and the count.** Go returns the [primary racer's first error][go-par]. "Connection refused by 2 addresses, 1 timed out" is what a person needs.
- **A second completion can arrive together with the first.** The loser's socket is connected and must be closed. Go does it in the [racer itself][go-par].
- **Each attempt has its own TLS state.** The draft forbids [sharing key shares][hev3-6] between attempts. One `SSL` object per attempt satisfies this. With OpenSSL each costs about 124 KiB while it lives ([measured](./tls.md)), so create it when TCP connects, not when the attempt starts.

### Waiting for TLS

A winner that is declared at TCP is simpler, and is what Go does: its [dialer][go-par] returns a connected socket and knows no TLS. Waiting for TLS costs a second handshake whenever the first is slow, and servers count those. The draft extends the timer: once TCP is up, the next start moves out by an estimate of the remaining handshake.

Position: make "ready" a function the caller passes. The HTTP connector passes TCP plus TLS for `https`, and TCP alone for `http`. After TCP completes, restart the 250 ms timer once.

### Address order

`getaddrinfo` returns addresses sorted by RFC 6724, but two calls lose the order between families. Mostly this does not matter: the racer interleaves families anyway. Two rules do matter:

- **Rule 1, avoid unusable destinations.** A host without an IPv6 route fails with `ENETUNREACH` as soon as `connect` is submitted. The racer starts the next attempt at once, so the cost is one system call and no waiting.
- **Rule 5, matching labels.** A host with only a unique local IPv6 address prefers IPv4 for a global destination. IPv6 first would cost 250 ms on every new connection there.

Go solves the second with [connected UDP sockets][go-src]: connecting one sends nothing and reveals the source address the kernel would pick. The comparison itself is short ([`compareByRFC6724`][go-cmp]). It is a pure function over addresses and sources, so it tests well. We need it if we keep two calls. The alternative is to remember the family that won last time for the host and start with it, which the draft allows as [historical data][hev3-53], provided it is dropped when the network changes.

### Deadlines per attempt

A staggered race needs no timeout per attempt, because a silent address no longer blocks the next. It needs one deadline for the whole connect step, since Linux itself gives up only after [131 s][lx-syn] by default. hyper-util's RFC 8305 mode [does exactly this][hu-race]; its older mode divides the timeout by the number of addresses. curl's limit for the step is [5 minutes][cu-ctimeout]. Ten seconds would be a better default for a library, and it must be shorter than any deadline of the request around it.

---

## HTTPS records

An HTTPS record ([RFC 9460][rfc9460]) can carry an ALPN list, address hints, a port, an alias target and an ECH configuration. For a client that speaks HTTP/1.1 and HTTP/2 over TCP:

| Content                | Use for us                                                                                                                    |
| ---------------------- | ----------------------------------------------------------------------------------------------------------------------------- |
| `alpn`                 | Small: TLS negotiates the protocol in the same round trip anyway                                                              |
| `ipv4hint`, `ipv6hint` | Small: they save a wait only when addresses come late. curl [ignores them][cu-httpsdoc] and Chromium has them [off][cr-hints] |
| `port`, alias target   | Correctness for the few sites that need it                                                                                    |
| Presence               | Upgrade `http` to `https`, "as if it has received an HTTP 307" ([§9.5][rfc9460-95])                                           |
| `ech`                  | The strong reason, once the TLS library offers ECH                                                                            |

ECH changes the ordering of the whole connect step. A client that supports ECH ["MUST NOT issue any TLS ClientHello until after SVCB resolution has completed"][rfc9848-53], and once every endpoint has an `ech` parameter it [must not fall back][rfc9848-51] to connecting without it. Without ECH, a client may start TCP early and hold back only what the record could change ([§5.1][rfc9460-51]). The default TLS library here, OpenSSL 3.5, has no ECH ([TLS page](./tls.md)). So the record is not needed at first, and the design has to leave three openings: an optional record in the resolver's answer, a hook between TCP and TLS, and a candidate that carries more than an address.

curl calls its own support [experimental][cu-httpsdoc]. Chromium [queries the record by default][cr-https] and bounds the extra wait to 50 ms.

---

## TCP Fast Open

Leave it out. The mechanism allows data in the first packet, and the standard warns that a server may see [that data twice][rfc7413-21]. A TLS ClientHello tolerates this ([§6.3.2][rfc7413-632]), so HTTPS would be safe in principle. In practice:

- Firefox [removed its support][ff-tfo] in version 87. The bug records no reason.
- Chromium's `net/` tree has no implementation left; a search finds the word in one comment.
- curl warns that it is ["known to be problematic on or across certain networks"][cu-tfo] and that its TLS session cache does not work with it.
- On Linux the server side is [off by default][lx-tfo].
- It saves one round trip on new connections only. The pool saves more on every reuse.

---

## Names that need no resolver

Handle these before the capability is asked:

- **Literal addresses.** Parse IPv4 and bracketed IPv6 strictly, by the [URL rules](./client-policy.md) and not by `getaddrinfo`, which accepts octal and one-part forms.
- **`localhost` and names under it.** They [should resolve to loopback][rfc6761] without a query. curl answers them [itself][cu-localhost].
- **A trailing dot.** `example.com.` skips the search list and is a different cache key, but the dot must go before SNI and before verification ([RFC 6066 §3][rfc6066]).
- **127.0.53.53.** This is ICANN's sign for a name collision. Chromium [fails the lookup][cr-icann].

## Address policy

DNS rebinding makes any check on names useless, because the second lookup can differ from the first. The check belongs on the address, after resolution and before `connect`. [Client policy](./client-policy.md#server-side-request-forgery) compares the hooks and proposes the filter; this page fixes its place in the machine.

Go's [`Dialer.Control`][go-control] is the best model: called for each attempt, after the socket exists, with the resolved address. curl's documentation ships an [example of the same][cu-blockip] through its socket callback. In our racer the filter runs in `answer`, so a refused address never becomes a candidate, and literal addresses pass through the same event. If the filter refuses everything, the error says so and is distinct from "no such name", or users will search their DNS for a fault in their policy.

---

## What is missing in event-horizon

All lines are at [`64eedfcd`][sparkles].

| Gap                                                                  | Evidence                                                               | Consequence                                                                                                                         |
| -------------------------------------------------------------------- | ---------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------- |
| No IPv6 address builder; the IPv4 one asserts on bad input           | [`net.d`][eh-ipv4]                                                     | It is for literals in code, not for text from outside                                                                               |
| Address family written as a little-endian 16-bit value               | [`net.d`][eh-ipv4family]                                               | macOS has [a length byte first][xn-sockaddr]. IPv4 [connects all the same](./platforms.md#ipv6-addresses); IPv6 fails with error 47 |
| `RingNet` creates `AF_INET` sockets only, on Windows too             | [`live.d` listen][eh-listen], [connect][eh-connect], [Windows][eh-win] | No IPv6 at all                                                                                                                      |
| No `SOCK_CLOEXEC`, and accept passes `AcceptFlags.NONE`              | same, [`uring.d`][eh-accept]                                           | Sockets leak into child processes                                                                                                   |
| No options: `TCP_NODELAY`, keep-alive, `IPV6_V6ONLY`, `SO_REUSEPORT` | [`live.d`][eh-ringnet]                                                 | `isNet` has [only `listen` and `connect`][eh-isnet]                                                                                 |
| `listen` reads `errno` after closing the socket                      | [`live.d`][eh-errno]                                                   | A risk only: a `close` that succeeds left `errno` alone on three systems                                                            |
| `send` with no flags on kqueue                                       | [`kqueue.d`][eh-kqsend]                                                | A closed peer raises `SIGPIPE` on macOS                                                                                             |
| No resolver capability                                               | —                                                                      | No name can be resolved                                                                                                             |
| A blocking job cannot be abandoned                                   | [`blocking_pool.d`][eh-pool]                                           | See below                                                                                                                           |
| `race` starts everything at once                                     | [`schedule.d`][eh-race]                                                | No delay, no "next after failure", number fixed at compile time                                                                     |
| `race` drops a second winner's value                                 | [`schedule.d`][eh-straggler]                                           | [`Stream`][eh-stream] has no destructor, so a dropped connection leaks its descriptor                                               |
| `SimNet` connects at once or refuses                                 | [`net.d`][eh-simnet]                                                   | No latency, no silent address: nothing to race against                                                                              |

### Why the blocking pool is not enough

`BlockingPool` treats entry as the only cancellation point. After that the caller waits under `protect`, since the job and its context [live on the caller's stack][eh-pool]. For a file operation this is right. For a lookup it means a 2 s deadline returns after 10 s or more, when libc gives up. The pool has [2 to 4 ordinary workers][eh-workers], so four lookups against a dead server also stop every other blocking operation of the process.

A lookup job must therefore own its memory: name, result and state in one heap block with two references, one for the caller and one for the worker. The caller waits interruptibly. On cancellation it marks the block abandoned and returns; the worker frees it when libc returns. The number of abandoned lookups is bounded by the pool's size, and a full pool answers with an error at once. One more consequence: joining the workers at process exit [waits for a stuck lookup][eh-exit], so this pool must detach busy threads as curl does.

The state machine's DNS part already covers what remains: it never waits for a lookup, only for an answer or a timer.

---

## Testing without a network

With the racer as a value, its rules are table tests: feed events with times, compare actions. The connector around it then needs a scripted resolver and a richer `SimNet`, both on `TestClock`.

Additions to `SimNet`:

- a behaviour per address: accept after _d_, refuse after _d_, never answer, unreachable at once, accept and stay silent, accept and close
- `connect` that parks on the clock, and that can be cancelled
- a log of attempts with virtual times, and a count of open handles

A `SimResolver` needs, per name and family, an answer or an error and a delay.

With 25 ms and 250 ms, and each accepting address taking 10 ms unless stated, the expected times are exact:

| Scenario                                             | Attempts start at  | Result at                               |
| ---------------------------------------------------- | ------------------ | --------------------------------------- |
| Both families answer at 0, IPv6 accepts              | v6 at 0            | 10 ms                                   |
| IPv6 silent, IPv4 accepts                            | v6 at 0, v4 at 250 | 260 ms, v6 cancelled                    |
| IPv6 refuses at 5 ms                                 | v6 at 0, v4 at 5   | 15 ms                                   |
| IPv6 unreachable at once                             | v6 at 0, v4 at 0   | 10 ms                                   |
| A at 0, AAAA at 20 ms                                | v6 at 20           | 30 ms                                   |
| A at 0, AAAA at 40 ms                                | v4 at 25           | 35 ms                                   |
| A at 0, AAAA empty at 5 ms                           | v4 at 5            | 15 ms                                   |
| Two addresses per family, all silent, 1 s deadline   | 0, 250, 500, 750   | 1000 ms, timeout naming four addresses  |
| IPv6 accepts at 255 ms, IPv4 at 5 ms after its start | v6 at 0, v4 at 250 | 255 ms, one winner, no open handle left |
| Filter refuses every address                         | none               | 0 ms, policy error                      |
| Lookup never returns, caller cancelled at 100 ms     | none               | 100 ms, and the job is freed later      |

The two completions at 255 ms and the lookup that never returns are the cases a real network almost never shows in a test. Real sockets still have a place: one loopback test per backend with IPv4, IPv6, a closed port, and a listener whose backlog is full, which behaves as a silent address.

---

## Recommendation candidates

| Decision         | First choice                                                         | Alternative                              | What would change our mind                 |
| ---------------- | -------------------------------------------------------------------- | ---------------------------------------- | ------------------------------------------ |
| Default resolver | `getaddrinfo`, one call per family                                   | c-ares                                   | A platform where libc cannot be called     |
| Where it runs    | Own pool, 0 to 16 threads, abandonable jobs                          | `BlockingPool` with a second lane        | The pool gains abandonable jobs in general |
| Interface        | `resolver` capability, one family per call, result with optional TTL | Function pointer in the client's options | —                                          |
| Cache            | 10 s positive, no negative, merged lookups                           | None at all, as in Go                    | Measurements of connection churn           |
| Racer            | Staggered list, 25 and 250 ms, state machine without I/O             | Two racers as in Go                      | The final text of HEv3                     |
| Delay            | Fixed at first                                                       | 1.1 × round trip, clamped as in Chromium | Round-trip history in the pool             |
| Winner           | After TLS for `https`                                                | After TCP                                | Too many wasted handshakes in practice     |
| Address filter   | In the racer, on every candidate                                     | Callback on socket creation              | —                                          |
| HTTPS records    | With or after HTTP/3, by a query-only stub on the loop               | c-ares for this record only              | ECH in the default TLS library             |
| Fast Open        | Never                                                                | —                                        | —                                          |

The capability, in outline:

```d
struct LookupResult
{
    InlineBuffer!(SockAddr, 16) addresses; // empty: the name has no address of this family
    Duration ttl;                          // Duration.zero: unknown
    bool truncated;                        // more addresses than fit
}

enum bool isResolver(C) = isCapability!C && C.capName == "resolver"
    && __traits(compiles, (ref C c, scope const(char)[] host) {
        IoResult!LookupResult r = c.lookup(host, AddressFamily.ipv6);
    });
```

`SockAddr` is [128 bytes and a length][eh-sockaddr], so one result is a little over 2 KiB. That is acceptable in a heap job and too much to copy through several fiber frames; pass it by reference.

### Open questions

1. Does the resolver pool belong to `sparkles:event-horizon`, next to `RingNet`, or to `sparkles:http`? Every network client needs it, which speaks for the former.
2. Should `race` close what it drops, or should `Stream` own its descriptor? The leak affects every user of `race` that returns a handle.
3. Is one cache per loop enough, or do all loops share one? Per loop needs no lock and repeats each lookup once per thread.
4. How does the client learn that the network changed, so that it can drop cached answers and history? Linux reports it through netlink; nothing in event-horizon listens.
5. Does IPv6 first cost 250 ms often enough on hosts with only unique local addresses to need RFC 6724 sorting on the first day?

## Not verified

- Nothing on this page was measured. Behaviour comes from reading source and standards; the event-horizon gaps come from reading, not from failing tests.
- Windows was run under Wine only, and macOS on one machine: see [platforms](./platforms.md).
- How often HTTPS records with a port or an alias occur in the wild.
- Why Firefox removed Fast Open.

## Sources

The code links pin the commits of the local clones. The HEv3 draft was read in version -06, dated November 27, 2026.

<!-- References -->

[curl]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/vdns/asyn-thrdd.c
[go]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/conf.go
[dotnet]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.NameResolution/src/System/Net/NameResolutionPal.Unix.cs#L18
[hu]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/connect/dns.rs#L121-L130
[cares]: https://github.com/c-ares/c-ares/blob/9ddf24d70e7e82bf32a7aedfd498b12eca1d908f/include/ares.h
[hickory]: https://github.com/hickory-dns/hickory-dns/blob/6cd05bbc600cee7bd98ea94a08c02ee84f1e4b66/crates/resolver/src/config.rs
[resolved]: https://github.com/systemd/systemd/blob/8ee4eb9a44f86e24e723e3d069b1916e7eeb95f6/src/shared/varlink-io.systemd.Resolve.c
[chromium]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/socket/tcp_connect_job.cc
[node]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/src/node_options.h#L191
[sparkles]: https://github.com/PetarKirov/sparkles/tree/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon
[hev3]: https://datatracker.ietf.org/doc/html/draft-ietf-happy-happyeyeballs-v3-06
[hev3-4]: https://datatracker.ietf.org/doc/html/draft-ietf-happy-happyeyeballs-v3-06#section-4
[hev3-43]: https://datatracker.ietf.org/doc/html/draft-ietf-happy-happyeyeballs-v3-06#section-4.3
[hev3-53]: https://datatracker.ietf.org/doc/html/draft-ietf-happy-happyeyeballs-v3-06#section-5.3
[hev3-6]: https://datatracker.ietf.org/doc/html/draft-ietf-happy-happyeyeballs-v3-06#section-6
[hev3-61]: https://datatracker.ietf.org/doc/html/draft-ietf-happy-happyeyeballs-v3-06#section-6.1
[rfc2308]: https://www.rfc-editor.org/rfc/rfc2308
[rfc2308-5]: https://www.rfc-editor.org/rfc/rfc2308#section-5
[rfc2308-71]: https://www.rfc-editor.org/rfc/rfc2308#section-7.1
[rfc5452]: https://www.rfc-editor.org/rfc/rfc5452#section-9.2
[rfc6066]: https://www.rfc-editor.org/rfc/rfc6066#section-3
[rfc6555]: https://www.rfc-editor.org/rfc/rfc6555
[rfc6724]: https://www.rfc-editor.org/rfc/rfc6724#section-6
[rfc6761]: https://www.rfc-editor.org/rfc/rfc6761#section-6.3
[rfc7413-21]: https://www.rfc-editor.org/rfc/rfc7413#section-2.1
[rfc7413-632]: https://www.rfc-editor.org/rfc/rfc7413#section-6.3.2
[rfc7766]: https://www.rfc-editor.org/rfc/rfc7766#section-5
[rfc8305]: https://www.rfc-editor.org/rfc/rfc8305
[rfc9460]: https://www.rfc-editor.org/rfc/rfc9460
[rfc9460-51]: https://www.rfc-editor.org/rfc/rfc9460#section-5.1
[rfc9460-95]: https://www.rfc-editor.org/rfc/rfc9460#section-9.5
[rfc9848-51]: https://www.rfc-editor.org/rfc/rfc9848#section-5.1
[rfc9848-53]: https://www.rfc-editor.org/rfc/rfc9848#section-5.3
[ff-tfo]: https://bugzilla.mozilla.org/show_bug.cgi?id=1689604
[cu-blockip]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/examples/block_ip.c#L328
[cu-cache]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L377
[cu-ctimeout]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/connect.h#L45
[cu-detach]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/thrdpool.c#L388-L397
[cu-gaineg]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/vdns/asyn-thrdd.c#L355-L373
[cu-he]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cf-ip-happy.c#L494-L520
[cu-hedoc]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/libcurl/opts/CURLOPT_HAPPY_EYEBALLS_TIMEOUT_MS.md?plain=1#L57
[cu-het]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/include/curl/curl.h#L979
[cu-httpsdoc]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/HTTPSRR.md?plain=1#L12-L19
[cu-httpsrr]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/HTTPSRR.md?plain=1#L28-L30
[cu-late]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cf-ip-happy.c#L440-L448
[cu-localhost]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/vdns/hostip.c#L578-L585
[cu-max]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cf-ip-happy.c#L740
[cu-neg]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/vdns/dnscache.c#L144-L155
[cu-pool]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/multi.c#L306-L314
[cu-tfo]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/libcurl/opts/CURLOPT_TCP_FASTOPEN.md?plain=1#L36-L37
[cu-two]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/vdns/asyn-thrdd.c#L670-L684
[go-300]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/dial.go#L295-L301
[go-blocking]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/cgo_unix.go#L42-L78
[go-cmp]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/addrselect.go#L86-L90
[go-control]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/dial.go#L206-L228
[go-edns]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/dnsclient_unix.go#L37-L39
[go-group]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/lookup.go#L164-L167
[go-hosts]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/hosts.go#L17
[go-order]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/conf.go#L241-L480
[go-par]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/dial.go#L668-L741
[go-partial]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/dial.go#L271-L293
[go-prefers]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/conf.go#L165-L190
[go-reload]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/dnsclient_unix.go#L430
[go-resolvconf]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/dnsconfig_unix.go#L18-L24
[go-src]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/addrselect.go#L44-L59
[cr-300]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/socket/tcp_connect_job.h#L102
[cr-64]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/dns/host_resolver_manager.cc#L197-L203
[cr-adjust]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/base/features.cc#L163-L206
[cr-cache]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/dns/host_resolver_manager_job.cc#L56-L63
[cr-hints]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/base/features.cc#L99
[cr-https]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/base/features.cc#L97-L124
[cr-icann]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/dns/host_resolver_manager_job.cc#L65-L74
[cr-rtt]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/socket/tcp_connect_job.cc#L495-L540
[cr-ttl]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/dns/host_resolver_system_task.h#L144-L149
[cr-v3]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/base/features.cc#L140
[hu-300]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/connect/http.rs#L236
[hu-cad]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/connect/http.rs#L399-L419
[hu-race]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/connect/http.rs#L888-L893
[dn-parallel]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Sockets/src/System/Net/Sockets/SocketAsyncEventArgs.cs#L711-L743
[un-dns]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/interceptor/dns.js#L539-L547
[hi-cache]: https://github.com/hickory-dns/hickory-dns/blob/6cd05bbc600cee7bd98ea94a08c02ee84f1e4b66/crates/resolver/src/config.rs#L359-L388
[ca-cache]: https://github.com/c-ares/c-ares/blob/9ddf24d70e7e82bf32a7aedfd498b12eca1d908f/src/lib/ares_options.c#L527-L535
[ca-init]: https://github.com/c-ares/c-ares/blob/9ddf24d70e7e82bf32a7aedfd498b12eca1d908f/docs/ares_library_init.3#L52-L58
[ca-nss]: https://github.com/c-ares/c-ares/blob/9ddf24d70e7e82bf32a7aedfd498b12eca1d908f/src/lib/ares_sysconfig_files.c#L386-L409
[ca-sockfn]: https://github.com/c-ares/c-ares/blob/9ddf24d70e7e82bf32a7aedfd498b12eca1d908f/include/ares.h#L660-L757
[ca-statecb]: https://github.com/c-ares/c-ares/blob/9ddf24d70e7e82bf32a7aedfd498b12eca1d908f/include/ares.h#L342-L343
[ca-ttl]: https://github.com/c-ares/c-ares/blob/9ddf24d70e7e82bf32a7aedfd498b12eca1d908f/include/ares.h#L1102-L1106
[sd-cache]: https://github.com/systemd/systemd/blob/8ee4eb9a44f86e24e723e3d069b1916e7eeb95f6/src/resolve/resolved-dns-cache.c#L21-L22
[sd-host]: https://github.com/systemd/systemd/blob/8ee4eb9a44f86e24e723e3d069b1916e7eeb95f6/src/shared/varlink-io.systemd.Resolve.c#L119-L140
[sd-raw]: https://github.com/systemd/systemd/blob/8ee4eb9a44f86e24e723e3d069b1916e7eeb95f6/src/shared/varlink-io.systemd.Resolve.c#L209-L213
[sd-record]: https://github.com/systemd/systemd/blob/8ee4eb9a44f86e24e723e3d069b1916e7eeb95f6/src/shared/varlink-io.systemd.Resolve.c#L292-L300
[sd-socket]: https://github.com/systemd/systemd/blob/8ee4eb9a44f86e24e723e3d069b1916e7eeb95f6/src/nss-resolve/nss-resolve.c#L56
[lx-syn]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/networking/ip-sysctl.rst?plain=1#L1039-L1045
[lx-tfo]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/networking/ip-sysctl.rst?plain=1#L977-L987
[xn-sockaddr]: https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/bsd/netinet/in.h#L385-L390
[eh-accept]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/uring.d#L291-L304
[eh-connect]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/live.d#L353-L357
[eh-errno]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/live.d#L342-L348
[eh-exit]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/blocking_pool.d#L341-L353
[eh-ipv4]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/net.d#L30-L52
[eh-ipv4family]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/net.d#L55-L58
[eh-isnet]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/net.d#L77-L83
[eh-kqsend]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/kqueue.d#L820-L821
[eh-listen]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/live.d#L330-L341
[eh-pool]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/blocking_pool.d#L137-L196
[eh-race]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/schedule.d#L412-L460
[eh-ringnet]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/live.d#L311-L384
[eh-simnet]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/net.d#L183-L202
[eh-sockaddr]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/net.d#L18-L27
[eh-straggler]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/schedule.d#L444-L447
[eh-stream]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/io.d#L45-L79
[eh-win]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/live_windows.d#L919-L921
[eh-workers]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/blocking_pool.d#L61-L64
