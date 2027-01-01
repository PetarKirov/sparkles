# Who decides about trust

A certificate says "this key belongs to `example.org`", and somebody signed that. Two
questions follow: is it the right name, and is the one who signed it trustworthy? The
library answers the first itself on every system. The second one it leaves to whoever
knows what the user of the machine has decided.

| System                                  | Who judges                                                                                                   |
| --------------------------------------- | ------------------------------------------------------------------------------------------------------------ |
| Linux                                   | the TLS library, with the distribution's certificates, or those that `SSL_CERT_FILE` and `SSL_CERT_DIR` name |
| macOS                                   | the system                                                                                                   |
| Windows                                 | the system                                                                                                   |
| Android, in an app                      | the system's trust manager                                                                                   |
| Android, a program started from a shell | the TLS library, with the system's certificate directories                                                   |

## Why not read the roots everywhere

macOS, Windows and Android keep more than a list. A root may be limited to some purposes,
a user may have disabled one or added the company's, and Windows fetches some only when
they are needed. A copy of the list loses all of that. So on these systems the handshake
pauses, the system is asked on another thread, and the handshake goes on with its answer.
The event loop keeps running. The question took from 0.4 to about 6 milliseconds where we
measured it. A resumed session asks nothing.

## What is checked

- **The name.** A DNS name is compared with the DNS names in the certificate, and an
  address with its addresses. The old common name field does not count. A wildcard stands
  for one whole label. The library compares even where the system does so too, because
  Android's trust manager takes a name and does not compare it.
- **The dates,** at the time when the handshake starts. A test can name another time, except
  on Android, whose trust manager only knows the present.
- **The chain,** up to an authority that is trusted.

## What is not checked

**The library does not ask whether a certificate was revoked.** macOS and Windows may do so
in their own judgement. On Linux and Android nobody asks. The traditional ways no longer
work for a library: the largest public authority has switched off the service that answered
such questions, and the lists that browsers use are delivered with the browser.
[TLS-D5](../../../specs/tls/decisions.md#tls-d5-no-revocation-check-of-our-own-accepted)
records the choice. What limits the damage of a stolen key is the short life of today's
certificates.

It also does not check certificate transparency, and it does not pin keys.
