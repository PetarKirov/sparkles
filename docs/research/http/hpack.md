# HPACK

The parts of HTTP/2 field compression that implementations get wrong, how seven libraries decode Huffman strings and store the dynamic table, what encoders choose to index, and what each choice costs.

| Field           | Value                                                                                                                                                                                                  |
| --------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Question        | Which rules of RFC 7541 are missed in practice; which data structures suit an allocation-bounded decoder; is a dynamic table worth having in a client                                                  |
| Normative text  | [RFC 7541][rfc7541] (HPACK), [RFC 9113][rfc9113] (its use in HTTP/2), [RFC 9204][rfc9204] (QPACK)                                                                                                      |
| Libraries read  | [nghttp2][nghttp2], [ls-hpack][ls-hpack], Rust [`h2`][h2], Go [`x/net/http2/hpack`][gonet], .NET ([`HttpClient`][dotnet-runtime], [Kestrel][aspnetcore]), [H2O][h2o], Haskell [`http2`][haskell-http2] |
| Experiment      | [`huffman-decode.d`](./codec-experiments/huffman-decode.d)                                                                                                                                             |
| Companion pages | [HPACK in brief](./concepts.md#hpack), [HTTP/2 frames and streams](./concepts.md#http2-frames-and-streams), [nghttp2](./nghttp2.md), [HTTP/1.1 parsing](./http1-parsing.md), [security](./security.md) |

**Last reviewed:** December 30, 2026

---

## Overview

### What it solves

HTTP repeats itself. A browser or API client sends nearly the same fields with every request on a connection. HPACK replaces a field seen before with an index into a table that both ends maintain, and codes the remaining strings with one fixed Huffman code. The table is updated by the field blocks themselves, so it is connection state: one block decoded differently, or not decoded, ruins every later block.

### What the evidence says, in short

- Most HPACK bugs are not in Huffman coding. They are in **table size updates**, in **integer limits**, and in **what counts against a limit**.
- One limit is not enough. A field of zero octets costs the sender one octet and the receiver a whole record. In June 2026 that asymmetry was published as an attack on Envoy, Apache httpd, nginx and IIS; its authors conclude that "Maximum decoded header size" and "maximum header count" "are two different limits, and a server needs both" ([Calif][bomb]).
- The fast Huffman decoders have moved from the 4-bit automaton to a 12-bit table that yields two symbols per lookup. In a benchmark loop that is twice as fast. With cold caches, as after waiting for the network, a 7.7 KiB table beats the 16 KiB one, and the 256 KiB tables lose their whole advantage. The full range is worth 200 to 400 ns per response.
- Of the compression that HPACK can give on the public test corpus, the static table and Huffman coding deliver more than half (from 1.10 to 0.65 octets sent per octet of field). The dynamic table delivers the rest (to 0.31), and it is also where the shared state, the attacks and most of the bugs are. .NET's `HttpClient` ships an encoder without one.

---

## The details that go wrong

### Table size updates

This is the rule with the most confirmed defects. The decoder announces a maximum; the encoder picks a size up to that maximum and announces it _inside the next field block_. If the maximum changed more than once since the last block, "the smallest maximum table size that occurs in that interval MUST be signaled in a dynamic table size update. The final maximum size is always signaled, resulting in at most two dynamic table size updates" ([RFC 7541 §4.2][r4.2]). The smallest value matters because it evicts entries that the final value would keep.

| Library                  | Behaviour                                                                                                                     | Reading                                                                                                       |
| ------------------------ | ----------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------- |
| nghttp2, encoder         | Tracks the minimum since the last block; emits it, then the final size ([source][ng-emit-size])                               | Correct                                                                                                       |
| nghttp2, decoder         | After lowering the maximum it _requires_ an update as the first instruction, no larger than the minimum ([source][ng-expect]) | Correct, strict                                                                                               |
| Rust `h2`, encoder       | Holds `One(size)` or `Two(min, final)` ([source][h2-two])                                                                     | Correct                                                                                                       |
| Rust `h2`, decoder       | Accepts updates before the first field, refuses later ones ([source][h2-update])                                              | Does not demand the update after a reduction                                                                  |
| Haskell `http2`          | "Signal the smallest dynamic table size limit and the final one" is an entry in the 5.5.1 change log ([source][hs-287])       | Was wrong until 5.5.1                                                                                         |
| Kestrel, encoder         | Keeps one flag and writes only the final size ([source][ks-size])                                                             | By reading: two settings changes between responses signal one update, which a strict decoder refuses          |
| Go, decoder              | Refuses an update after the first instruction while the table is non-empty ([source][go-update])                              | Rejects a legal pair, see below                                                                               |
| ls-hpack, decoder        | Consumes updates at the start of every call, and each call decodes one field ([source][ls-update])                            | By reading: accepts updates in the middle of a block. H2O's decoder has the same shape ([source][h2o-update]) |
| Haskell `http2`, decoder | Collects all leading updates and applies them "at once" ([source][hs-apply])                                                  | Each update used to rebuild the table, and "nothing stopped a peer from sending thousands"                    |
| .NET `HttpClient`        | Never uses the dynamic table and never emits an update; nothing in its sources calls the shared encoder's update function     | Safe by itself, but see the note on small tables                                                              |

We ran Go's decoder at the pinned commit. With one entry in the table, a block that starts with updates to 64 and then 4,096 fails with "dynamic table size update MUST occur at the beginning of a header block". The same block with 0 and then 4,096 is accepted, because the first update empties the table and the check is skipped. So the encoder that follows §4.2 to the letter can be refused by Go's decoder, while one that always clears the table first cannot.

Three rules follow for `sparkles:http`:

1. **Encoder.** Keep `(min, final)` since the last block. If `min` is below the current size, send **0** and then `final`. This is legal, because an encoder may always choose a smaller size than it is allowed. It loses the table, which the next blocks refill, and every decoder read here accepts the pair.
2. **Decoder.** Accept any number of updates before the first field (the RFC's "at most two" binds the encoder), none afterwards, none above the last _acknowledged_ setting ([§6.3][r6.3]). After acknowledgement of a reduction below the current size, demand one ([RFC 9113 §4.3.1][r9113-431]).
3. **Settings.** Do not advertise a table below 4,096 in order to save memory. RFC 9113 warns that this "is not widely interoperable" and that sending it in the connection preface is only "somewhat better supported" ([§4.3.1][r9113-431]). Peers that never send updates, like the .NET client, are the reason.

### Eviction

- **An entry larger than the table** is not an error. It "causes the table to be emptied of all existing entries and results in an empty table" ([§4.4][r4.4]). nghttp2 evicts first and compares afterwards, which gives this result with no special case ([source][ng-evict]). An encoder that skips such an entry on its own side must send it _without indexing_, or the two tables differ. `http2` fixed "Skip inserting entries that do not fit in the encoding table" ([change log][hs-changelog]).
- **A name taken from an entry that the insertion evicts.** §4.4 cautions implementers "to avoid deleting the referenced name if the referenced entry is evicted from the dynamic table prior to inserting the new entry". nghttp2 increments the name's reference count before it inserts ([source][ng-indname]). ls-hpack and .NET have copied the name out before they touch the table. In a decoder that copies fields to a per-block arena, the order "copy name and value to the arena, evict, insert from the arena" is safe without reference counts.
- **Size accounting** uses the length of name and value "without any Huffman encoding applied", plus 32 per entry ([§4.1][r4.1]). At the default 4,096 octets that bounds a table to 128 entries, so the index ring can be a fixed array.

### Integers and indices

Integers have no built-in bound. "Integer encodings that exceed implementation limits -- in value or octet length -- MUST be treated as decoding errors" ([§5.1][r5.1]). Both limits are needed: a run of `0x80` octets is an endless integer that never grows in value. The value limit belongs in a parameter: 30 bits are ample for HPACK, while [QPACK](./http3.md#sharing-code-with-hpack) uses the same encoding for numbers of up to 62 bits.

| Library         | Limit                                                                                   | Note                                 |
| --------------- | --------------------------------------------------------------------------------------- | ------------------------------------ |
| nghttp2         | 32 bits, checked before each shift and addition ([source][ng-int])                      |                                      |
| Rust `h2`       | 5 octets, prefix included ([source][h2-int])                                            | Bounds length, and the value follows |
| .NET            | 31 bits, and refuses overlong forms ([source][net-int])                                 | Stricter than the RFC asks           |
| H2O             | 63 bits, 9 octets after the prefix ([source][h2o-int])                                  |                                      |
| Go              | "TODO: proper overflow check. making this up." ([source][go-int])                       | Stops at a shift of 63               |
| Haskell `http2` | 1,073,741,823 (30 bits), checked without evaluating the product ([source][hs-int])      | Added as a security fix in 5.4.5     |
| ls-hpack        | "Avoid undefined behavior when decoding HPACK integers", 2.4.0 ([source][ls-changelog]) | Fixed on November 28, 2026           |

Five octets after the prefix and a cap of 30 bits are more than any legal index or length needs. Index 0 and any index above the sum of both table lengths MUST be decoding errors ([§6.1][r6.1], [§2.3.3][r2.3.3]).

### Huffman strings

Three inputs MUST be errors: padding strictly longer than seven bits, padding that is not all ones, and an encoded EOS symbol ([§5.2][r5.2]). An automaton gets this from an "accepting" flag on its states. A bit-buffer decoder has to write it down, and can forget: ls-hpack's fast decoder accepted a whole surplus octet of padding until 2.4.0, "Reject Huffman strings with more than seven bits of padding in the fast decoder" ([change log][ls-changelog]). A round trip through a correct encoder never produces that input, so it needs a test of its own; the experiment asserts each of the three cases for every decoder.

Two bounds are useful. The shortest code has 5 bits, so `n` coded octets decode to at most `8 * n / 5`; a decoder that always writes two or three octets needs that many plus a little slack ([`h2`][h2-reserve]). The longest code has 30 bits, so a 64-bit buffer holds at least one whole code after every refill.

### Never-indexed literals

A field can be marked "never indexed", which binds every hop: an intermediary "MUST NOT re-encode a value that uses the never-indexed literal representation with another representation that would index it" ([§7.1.3][r7.1.3]). The mark is therefore part of the field and has to survive the API. In `h2` the decoder still says `TODO: Track that this should never be indexed` ([source][h2-never]); .NET's decoder treats it as "not indexed" and drops the difference ([source][net-never]). nghttp2 and ls-hpack deliver a flag with the field ([nghttp2][ng-indname], [ls-hpack][ls-never]). For a client the decoding side is unimportant. For a library that a proxy could use, one bit per field is the cost of being correct.

### Cookies and field validation

An HTTP/2 sender may split `Cookie` at "; " so that unchanged crumbs stay in the table. The receiver MUST join them with "; " before handing them to a generic application or an HTTP/1.1 hop ([RFC 9113 §8.2.3][r9113-823]). Joining is where the crumbs escape limits: each crumb is a field that the application never sees as one. In the 2026 attack, Apache httpd and Envoy capped the number of fields but "weren't counting crumbs against the limit" ([Calif][bomb]). Count them before joining.

HPACK strings can contain any octet, so NUL, CR, LF and upper-case names must be refused after decoding, or they become header injection at the first HTTP/1.1 hop ([RFC 9113 §8.2.1][r9113-821]). H2O folds this check into Huffman decoding: each entry of its nibble automaton carries character-class flags that are ORed as symbols come out ([source][h2o-huff]). nghttp2 stores the verdict in the table entry, so an indexed field is validated once ([nghttp2](./nghttp2.md)). The second idea combines with any decoder and pays more, since most fields of a warm connection are indexed.

---

## Huffman decoder designs

The code is fixed, has 257 symbols and lengths from 5 to 30 bits, and is _canonical_: codes of one length are consecutive numbers in symbol order. We checked this against Appendix B. All decoders below can therefore be generated at compile time from 257 length bytes; no table needs to be copied from another project.

| Design                       | Used by                                                                                          | Table                                      | Per step                  |
| ---------------------------- | ------------------------------------------------------------------------------------------------ | ------------------------------------------ | ------------------------- |
| Binary tree                  | teaching code                                                                                    | 1 KiB                                      | 1 bit                     |
| 4-bit automaton              | nghttp2 for strings under 8 octets and for the tail ([source][ng-fsm]); H2O ([source][h2o-huff]) | 16 KiB ([type][ng-fsm-type])               | 4 bits, at most 1 symbol  |
| 8-bit automaton              | Haskell `http2` ([source][hs-huff])                                                              | 65,536 transitions; 256 KiB in our packing | 8 bits, at most 2 symbols |
| Chained 8-bit tables         | Go, as a pointer tree ([source][go-huff]); .NET, 15 × 256 `ushort` ([source][net-huff])          | 7.5 KiB flat                               | 1 symbol                  |
| 12-bit window, two symbols   | nghttp2 main loop ([source][ng-twlv]); `h2` ([source][h2-huff])                                  | 16 KiB, plus a path for long codes         | up to 2 symbols           |
| 16-bit window, three symbols | ls-hpack ([source][ls-huff])                                                                     | 256 KiB                                    | up to 3 symbols           |

Notes:

- Descriptions of nghttp2 and `h2` as "4-bit FSM decoders" are out of date. Both now use a 12-bit window. nghttp2's loop does four lookups per 64-bit refill, and keeps the automaton for short strings and for checking the end of the string.
- ls-hpack's comment speaks of "a 64 KB table indexed by two bytes of input". It has 65,536 entries of four octets, which is 256 KiB.
- `h2` builds its table in a `const fn`; D's CTFE does the same. Its comment "Inlining avoids a 35% performance regression on ASCII benchmarks" ([source][h2-inline]) is about the slow path that every string's tail takes.
- None of the libraries read here decodes Huffman with SIMD. The code is a serial bit stream with a data-dependent step, and the strings are short: 19.9 coded octets on average in our corpus.

---

## Measured

[`huffman-decode.d`](./codec-experiments/huffman-decode.d) implements eight decoders in D and runs them on the 14,939 Huffman-coded literals of 3,293 field blocks: the wire data nghttp2 produced for the public [hpack-test-case][tc] corpus (296,600 octets coded, 389,399 decoded).

Before timing it asserts that every decoder gives the same result on every literal, that each literal re-encodes to the same octets, that EOS, long padding and zero padding are refused, and that all decoders agree with the tree walk, accept or refuse, on 400,000 random and mutated inputs.

- Machine: AMD Ryzen 9 7940HX (Zen 4), 32 KiB L1d and 1 MiB L2 per core, Linux 6.18.26, `performance` governor, one pinned core of a shared host
- Compiler: LDC 1.43.0 (DMD 2.113.0 front end, LLVM 24), dub build type `checked` (`-O`, inlining, assertions on, baseline x86-64)
- _Warm_: the corpus in a loop, median of 31 runs. _Cold_: 4 MiB of other memory walked before each field block, median of 7

| Decoder                          | Table, octets | Warm, ns per string | Warm, GB/s decoded | Cold, ns per string |
| -------------------------------- | ------------: | ------------------: | -----------------: | ------------------: |
| Bit by bit, tree                 |         1,024 |               149.9 |               0.17 |               179.4 |
| Canonical, length by length      |           874 |                87.7 |               0.30 |               104.6 |
| 4-bit automaton                  |        16,384 |                78.1 |               0.33 |               130.8 |
| 8-bit automaton, up to 2 symbols |       262,144 |                36.4 |               0.72 |               155.1 |
| Chained 8-bit tables             |         7,680 |                71.7 |               0.36 |                73.3 |
| 10-bit window, up to 2 symbols   |         4,970 |                56.4 |               0.46 |                89.2 |
| 12-bit window, up to 2 symbols   |        17,258 |                41.5 |               0.63 |               108.7 |
| 16-bit window, up to 3 symbols   |       263,018 |                40.2 |               0.65 |               166.3 |

Warm results repeat within a few per cent. Cold results of the small tables repeat within about 10 %, those of the two 256 KiB tables do not: on a shared host the 16-bit table ranged from 114 to 166 ns and the 8-bit automaton from 133 to 155 ns. The conclusions below hold for every run, and for `-mcpu=native -O3`.

What to read from it:

- **The benchmark loop is the wrong model for a client.** Large tables win only while they stay cached. After a cache flush, which approximates waiting for a response while other work runs, the 256 KiB tables take 2.5 to 4 times their warm time and lose to a table of 7.7 KiB.
- **Three symbols per lookup buy nothing** over two (40.2 against 41.5 ns), at 15 times the table.
- **The 4-bit automaton is dominated** by the chained tables in both columns, with twice the memory.
- The code-length loop needs no table worth the name and is still within 35 ns of the best cold result.

### Is it worth it

A block in this corpus has about 4.5 Huffman literals. Between the best and the worst table design lies about 190 ns per block warm and 250 to 420 ns cold. On the same machine a trivial system call takes 280 ns, one loopback `send` plus `recv` about 7 µs, and AES-128-GCM over 1 KiB about 200 ns ([method](./http1-parsing.md#is-it-worth-it)). For a client doing real I/O the choice is **not meaningful**. For a server at a million requests per second and core-bound, 100 ns is a tenth of the budget, and its tables stay warm.

The recommendation is the 10-bit or the chained table: about 5 or 7.7 KiB of generated `immutable` data, never the worst in either column. Correct refusal of bad padding matters more than any row of the table.

---

## The dynamic table

### Layouts

| Library   | Index structure                                                     | Storage of strings                                                  | What the caller receives                                                                                |
| --------- | ------------------------------------------------------------------- | ------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------- |
| nghttp2   | Ring of entry pointers, a power of two, grows ([source][ng-ring])   | Reference-counted buffer per string                                 | Pointers valid until the next call; the decoder keeps a reference to the last field ([source][ng-keep]) |
| ls-hpack  | Array of pointers                                                   | One `malloc` per entry, name and value together ([source][ls-push]) | A copy in the caller's buffer ([source][ls-copy])                                                       |
| Rust `h2` | `VecDeque` of entries ([source][h2-table])                          | Reference-counted `Bytes`                                           | A clone: a reference, no copy                                                                           |
| Go        | Slice, shifted down by `copy` at eviction ([source][go-table])      | Garbage-collected strings                                           | Shared immutable strings                                                                                |
| .NET      | Ring of structs, doubles up to `maxSize / 32` ([source][net-table]) | New arrays per entry                                                | Spans valid during the callback                                                                         |

### Lifetime is the design question

A field returned from the table is a slice into memory that the next instruction can evict. The libraries answer in three ways: count references (nghttp2, `h2`), copy out (ls-hpack), or let the collector decide (Go, .NET). For `sparkles:http`, collection is excluded and reference counting per string means one allocation per inserted string and shared counters that make the decoder's result awkward to move between fibers.

**Copying suits D best**, in this form:

- One allocation per connection: a **byte ring** of 2·N octets plus a ring of N/32 entry records (offset, lengths, validity flags), where N is the advertised table size. At N = 4,096 that is 8 KiB and 128 records.
- An entry is stored contiguously. If it does not fit before the end of the ring, the rest is skipped and it starts at 0. Live content never exceeds N − 32, and a skipped tail is always shorter than the entry that caused the skip, so 2·N octets are enough for the newest entry never to overlap a live one. A simulation over 240,000 random insertions for each ring size confirmed it: overlaps occur with rings of 1.0, 1.5 and 1.9·N octets and none occur with 2·N.
- Decoded fields are copied to a **block arena** owned by the message. Its size is the field-list limit, so the memory for one block is bounded before the first octet is decoded. Slices live as long as the message, whatever the table does.

The price is one copy of each field per block, a few hundred octets; we estimate tens of nanoseconds and did not measure it. The gain is that no slice depends on table state, the decoder needs no `scope` gymnastics, and its state is one move-only value.

The copy has a consequence for limits. With shared references, an indexed 4 KB entry costs one record each time; with copies it costs 4 KB. The arena bound turns that from an attack into an error, provided that the limit is checked _before_ the copy.

---

## Encoder strategies

### What compression each part buys

We computed these from the published encodings in [hpack-test-case][tc], over the 32 stories that all of them encode: 3,384 blocks with 1,162,372 octets of names and values. The ratio is wire octets divided by name and value octets, so lower is better.

| Encoder                                                       | Ratio | Octets per block |
| ------------------------------------------------------------- | ----: | ---------------: |
| Literals, no table, no Huffman                                | 1.102 |              379 |
| Literals with Huffman                                         | 0.855 |              294 |
| Static table                                                  | 0.817 |              281 |
| Static table with Huffman                                     | 0.647 |              222 |
| Dynamic table, no Huffman                                     | 0.399 |              137 |
| Dynamic table with Huffman ([Haskell `http2`][haskell-http2]) | 0.317 |              109 |
| Dynamic table with Huffman ([nghttp2][nghttp2])               | 0.310 |              107 |

The encoders with a dynamic table and Huffman coding differ by 2 %, so cleverness in the choice of entries hardly matters. The stories are short, about 100 blocks each; a long-lived API connection with fixed fields should gain more. Cloudflare published an average reduction of 76 % for request headers and 69 % for response headers at its edge ([Cloudflare][cf-hpack]). It measured only 1.4 % of _total_ response traffic saved, against 53 % of total request traffic. That is the argument for a dynamic table in a **client's** encoder first, and a reason that a server's encoder can wait.

### What to index

nghttp2's rule is the reference, and `h2` says it borrowed it ([source][h2-skip]):

- Do **not** add `:path`, `age`, `content-length`, `etag`, `if-modified-since`, `if-none-match`, `location` or `set-cookie`, nor any entry larger than ¾ of the table ([source][ng-policy]). Their values rarely repeat and would evict ones that do.
- Send `authorization`, and `cookie` values under 20 octets, as **never indexed**: "it may contain low entropy secret data (e.g., id/password)", "the same criteria used in Firefox codebase" ([source][ng-never]).
- Index everything else.

The second item is a defence against probing. HPACK matches only whole values, so an attacker who can add fields to a request and see its length must guess a secret entirely, not octet by octet as with DEFLATE in CRIME ([§7.1][r7.1]). That protects a long random cookie and not a short password. Go's encoder has no list and indexes every field that fits and is not marked `Sensitive` ([source][go-encode]), which leaves the decision to the caller. ls-hpack can index a field only when it is seen for the second time, from a small ring of hashes ([source][ls-history]).

A static-table-only encoder has no such secrets to protect, no table to keep synchronous and no size updates to send. This is what .NET's `HttpClient` does: all fields are written as indexed static entries or "without indexing" ([source][net-client]).

### Lookup structures

nghttp2 hashes names into 128 buckets ([source][ng-map]), Kestrel uses 16 with the comment "Performance with different bucket counts hasn't been measured in detail" ([source][ks-buckets]), `h2` uses Robin Hood hashing ([source][h2-robin]) and ls-hpack an xxHash-indexed table for the static entries ([source][ls-static]). With at most 128 entries at the default size, comparing 32-bit hashes in a flat array of 512 octets is a small vector scan and needs no deletion logic. That is a proposal; we did not measure it.

Huffman-encode only when it makes the string shorter, which means counting first ([nghttp2][ng-emit-string]). The length prefix grows with the string, so encode the count before the octets, not in place. `http2` had two bugs there: "Fix encoding a Huffman-coded string of 16K or more" and "Decode a Huffman-coded field value longer than 4096 octets" ([change log][hs-changelog]).

---

## Limits and attacks

| Date | Incident                                                                                                                                                                       | Lesson                                                                                                                                                 |
| ---- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------ |
| 2016 | [CVE-2016-6581][bomb2016], "HPACK bomb": a 16 kB block that references one large entry thousands of times grows to 64 MB, a "ratio of 4,096 or better"                         | Limit the _decoded_ size, while decoding                                                                                                               |
| 2023 | [GO-2023-1571][go-vuln] (CVE-2022-41723): "excessive CPU consumption in the HPACK decoder" from "a small number of small requests"                                             | Do not decode a string again for every fragment. Go now defers decoding "until after the caller verifies all data is present" ([source][go-defer])     |
| 2026 | [HTTP/2 Bomb][bomb]: one-octet references to nearly empty fields; about 5,700:1 in Envoy 1.37.2, 4,000:1 in Apache httpd 2.4.67 ([CVE-2026-49975][bomb]), 70:1 in nginx 1.29.7 | Limit the _number_ of fields, crumbs included; bound the life of a stalled stream, since the attack holds the memory with a closed flow-control window |

The rule of [RFC 9113 §6.5.2][r9113-652], name plus value plus 32 per field, was meant to cover the bookkeeping. Implementations that leave out the 32 lose that. Kestrel says so in a comment, "so we can accept a little more than the advertised limit" ([source][ks-limit]), and H2O also adds only the string lengths ([source][h2o-limit]). Both have a separate limit on the count, which is why it is harmless there.

Defaults differ by orders of magnitude:

| Library   | Field list                                                                                                                    | Number of fields                                                      | After the limit                                                                        |
| --------- | ----------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------- | -------------------------------------------------------------------------------------- |
| Rust `h2` | 16 MB, "'sane default' taken from golang http2" ([source][h2-16mb])                                                           | left to the application                                               | Keeps decoding to keep the table right; gives up at 4 × the limit ([source][h2-abuse]) |
| Go client | 10 MiB ([source][go-10mb])                                                                                                    | left to the application                                               | not examined                                                                           |
| .NET      | A budget per response in `HttpClient` ([source][net-budget]); 64 KiB per string by default in the decoder ([source][net-max]) | left to the client                                                    | Error                                                                                  |
| nghttp2   | Unlimited unless the application sets it; one string at most 64 KiB ([source][ng-maxnv])                                      | left to the application                                               | Resets the stream and continues decoding ([source][ng-list])                           |
| H2O       | Its request-size limit                                                                                                        | 100, with a hard cap of 1,000 ([value][h2o-hard], [check][h2o-limit]) | Connection error at the hard cap                                                       |

Rules for `sparkles:http`:

1. **Two limits, both enforced during decoding**: the sum of name + value + 32, and the number of fields before cookies are joined. Advertise the first as `SETTINGS_MAX_HEADER_LIST_SIZE`, which is only advice to the peer.
2. **Over the limit is a stream error, not a connection error.** Continue to decode, update the table and drop the output, since a field block "MUST be processed to ensure a consistent connection state, unless the connection is closed" ([RFC 9113 §10.5.1][r9113-1051]). Close the connection when the _coded_ block passes a second bound.
3. **Bound the coded block and the number of CONTINUATION frames** before decoding. `h2` derives the frame limit from the list limit ([source][h2-cont]).
4. **Discarded blocks are decoded too**: responses to streams that were just reset, refused pushes and trailers nobody reads. Otherwise the connection must be closed with `COMPRESSION_ERROR` ([RFC 9113 §4.3][r9113-43]).
5. **Resume in the middle of a string, or collect the whole block first.** With a bounded block, collecting is simpler and keeps the decoder a plain function from octets and table to fields. It also rules out Go's 2023 problem. nghttp2 resumes at any octet, and pays with a 13-state machine and a carried Huffman state.
6. **Cap the encoder's own table**, whatever the peer allows. nghttp2 uses 4 KiB ([source][ng-enc-cap]); a peer that advertises 4 GiB must not decide our memory.

---

## QPACK

HTTP/3 delivers streams independently, so an HPACK table would make every request wait for the one before it. [QPACK][rfc9204] moves table updates to a separate unidirectional _encoder stream_ and lets each field section state how many insertions it needs, its Required Insert Count ([§2.1.2][q212]). A section that arrives before those insertions is blocked. The decoder limits how many streams may be at that risk with `SETTINGS_QPACK_BLOCKED_STREAMS`, and the table with `SETTINGS_QPACK_MAX_TABLE_CAPACITY`; both default to 0 ([§5][q5]), so a conforming implementation can start with the static table alone. The Huffman code, the prefixed integers and the 32-octet overhead carry over. The static table does not: it is a different list and counts from 0 ([§3.1][q31]). For the D code this means that integer and Huffman coding belong in a module of their own, and the table does not.

---

## Strengths

- Stateless parts are small, pure and exhaustively testable: integers, Huffman, static table. They fit `@safe pure nothrow @nogc` and CTFE without compromise.
- The table is bounded by a number that the receiver chooses, so an implementation can allocate once per connection.
- Whole-value matching removed the CRIME class of attack for values with enough entropy.
- Public corpora and an executable conformance suite exist ([hpack-test-case][tc], h2spec's HPACK section; see [conformance suites](./conformance-suites.md)).

## Weaknesses

- Shared mutable state per connection. Blocks must be decoded in order and in full, and encoded in the order in which they are sent.
- One octet can stand for 4 KB, so every limit has to be on output, not input.
- Size updates have two parties, an acknowledgement and a minimum rule, and are rarely exercised. Of the implementations above, one was wrong until 5.5.1 and one still refuses a sequence that the RFC demands.
- The encoder must run at the moment of sending. A block that was encoded and then dropped, because the stream was cancelled, leaves the peer with a different table.

---

## Key design decisions and trade-offs

| Decision                                                       | Rationale                                                    | Trade-off                                                                      |
| -------------------------------------------------------------- | ------------------------------------------------------------ | ------------------------------------------------------------------------------ |
| Generate all Huffman tables from 257 lengths by CTFE           | The code is canonical; one source of truth, no copied tables | Compile time; keep the window at 10 to 12 bits                                 |
| 10-bit window or chained 8-bit tables                          | Best behaviour with cold caches, at most 8 KiB               | Up to 35 ns per string slower than the best when hot                           |
| Collect a bounded block, then decode                           | No resumable states; no quadratic restart                    | One buffer of the maximum coded block per connection that is receiving headers |
| Byte ring of 2·N for the table; copy fields to a message arena | One allocation, no reference counts, slices outlive eviction | One copy per field; the list limit must be checked before copying              |
| Limit list size _and_ field count                              | The 2016 and 2026 attacks need one each                      | Two settings to document                                                       |
| Encoder with nghttp2's list of fields not to index             | Within 2 % of the best public encoders                       | Fixed list; a caller needs a way to mark a field sensitive                     |
| Signal 0 and then the final size after a reduction             | Accepted by every decoder read, Go's included                | Loses the table's content once                                                 |
| First client release: static table and Huffman only            | Correct by construction; .NET ships the same                 | About twice the octets per request of a full encoder                           |

## Open questions

1. Is a static-only encoder acceptable for the first client release? It costs roughly 115 octets per request in the corpus above. The decoder needs the dynamic table in any case, because servers use it unless the client advertises 0, and advertising 0 is poorly supported.
2. When should the encoder run? On the connection's writer fiber the order is right by construction, but one fiber does all the encoding. On the requesting fiber, encoding and enqueueing must be one step.
3. How does the API carry "never indexed"? A flag on the field covers proxies; a list of names on the client covers everyone else.
4. Should field validity be cached in the table entry, as nghttp2 does, or recomputed? This depends on the cost of the validator, which the [HTTP/1.1 page](./http1-parsing.md) measured for a scan with the same character class.
5. Is the 2·N ring better than a compacting buffer of N octets that moves its content when full? The second halves the memory per connection and has a worst case of one 4 KiB move.

---

## Sources

- Specifications: [RFC 7541][rfc7541], [RFC 9113][rfc9113], [RFC 9204][rfc9204].
- Source code at the pinned commits: [nghttp2][nghttp2], [ls-hpack][ls-hpack], [`h2`][h2], [golang/net][gonet], [dotnet/runtime][dotnet-runtime], [dotnet/aspnetcore][aspnetcore], [H2O][h2o], [kazu-yamamoto/http2][haskell-http2].
- Data: [hpack-test-case][tc], and its published [table of compression ratios][tc-wiki] from 2015, which our totals were computed independently of.
- Incidents: [CVE-2016-6581][bomb2016], [GO-2023-1571][go-vuln], [HTTP/2 Bomb][bomb].
- Measurements by others: [Cloudflare on HPACK][cf-hpack].
- "By reading" marks a statement that follows from the cited code and was not executed.

<!-- References -->

[rfc7541]: https://www.rfc-editor.org/rfc/rfc7541
[rfc9113]: https://www.rfc-editor.org/rfc/rfc9113
[rfc9204]: https://www.rfc-editor.org/rfc/rfc9204
[nghttp2]: https://github.com/nghttp2/nghttp2
[ls-hpack]: https://github.com/litespeedtech/ls-hpack
[h2]: https://github.com/hyperium/h2
[gonet]: https://github.com/golang/net
[dotnet-runtime]: https://github.com/dotnet/runtime
[aspnetcore]: https://github.com/dotnet/aspnetcore
[h2o]: https://github.com/h2o/h2o
[haskell-http2]: https://github.com/kazu-yamamoto/http2
[bomb]: https://calif.io/research/http2-bomb
[r4.2]: https://www.rfc-editor.org/rfc/rfc7541#section-4.2
[ng-emit-size]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.c#L1485-L1506
[ng-expect]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.c#L1306-L1324
[h2-two]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/encoder.rs#L65-L98
[h2-update]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/decoder.rs#L246-L278
[hs-287]: https://github.com/kazu-yamamoto/http2/blob/77a05b504beb720579e2ce222f50dbd36821a25a/ChangeLog.md#L38-L39
[ks-size]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Shared/Hpack/DynamicHPackEncoder.cs#L40-L66
[go-update]: https://github.com/golang/net/blob/763a1cdc5d04a9e38080f17a2b4886f59e39d8d7/http2/hpack/hpack.go#L411-L429
[ls-update]: https://github.com/litespeedtech/ls-hpack/blob/e3d2b4e2cb2f3f99360f8e55260cf52e572b63fc/lshpack.c#L1686-L1696
[h2o-update]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/hpack.c#L338-L377
[hs-apply]: https://github.com/kazu-yamamoto/http2/blob/77a05b504beb720579e2ce222f50dbd36821a25a/Network/HPACK/HeaderBlock/Decode.hs#L108-L122
[r6.3]: https://www.rfc-editor.org/rfc/rfc7541#section-6.3
[r9113-431]: https://www.rfc-editor.org/rfc/rfc9113#section-4.3.1
[r4.4]: https://www.rfc-editor.org/rfc/rfc7541#section-4.4
[ng-evict]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.c#L1147-L1171
[hs-changelog]: https://github.com/kazu-yamamoto/http2/blob/77a05b504beb720579e2ce222f50dbd36821a25a/ChangeLog.md
[ng-indname]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.c#L1857-L1890
[r4.1]: https://www.rfc-editor.org/rfc/rfc7541#section-4.1
[r5.1]: https://www.rfc-editor.org/rfc/rfc7541#section-5.1
[ng-int]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.c#L914-L939
[h2-int]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/decoder.rs#L400-L457
[net-int]: https://github.com/dotnet/runtime/blob/64088bdd2c4145c22a36d8532251b1095f795aa5/src/libraries/Common/src/System/Net/Http/aspnetcore/Http2/Hpack/IntegerDecoder.cs#L62-L100
[h2o-int]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/hpack.c#L52-L83
[go-int]: https://github.com/golang/net/blob/763a1cdc5d04a9e38080f17a2b4886f59e39d8d7/http2/hpack/hpack.go#L459-L471
[hs-int]: https://github.com/kazu-yamamoto/http2/blob/77a05b504beb720579e2ce222f50dbd36821a25a/Network/HPACK/HeaderBlock/Integer.hs#L132-L165
[ls-changelog]: https://github.com/litespeedtech/ls-hpack/blob/e3d2b4e2cb2f3f99360f8e55260cf52e572b63fc/CHANGELOG#L1-L15
[r6.1]: https://www.rfc-editor.org/rfc/rfc7541#section-6.1
[r2.3.3]: https://www.rfc-editor.org/rfc/rfc7541#section-2.3.3
[r5.2]: https://www.rfc-editor.org/rfc/rfc7541#section-5.2
[h2-reserve]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/huffman/decode.rs#L137-L141
[r7.1.3]: https://www.rfc-editor.org/rfc/rfc7541#section-7.1.3
[h2-never]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/decoder.rs#L234-L245
[net-never]: https://github.com/dotnet/runtime/blob/64088bdd2c4145c22a36d8532251b1095f795aa5/src/libraries/Common/src/System/Net/Http/aspnetcore/Http2/Hpack/HPackDecoder.cs#L359-L368
[ls-never]: https://github.com/litespeedtech/ls-hpack/blob/e3d2b4e2cb2f3f99360f8e55260cf52e572b63fc/lshpack.c#L1723-L1738
[r9113-823]: https://www.rfc-editor.org/rfc/rfc9113#section-8.2.3
[r9113-821]: https://www.rfc-editor.org/rfc/rfc9113#section-8.2.1
[h2o-huff]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/hpack.c#L85-L158
[ng-fsm]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd_huffman.c#L111-L141
[ng-fsm-type]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd_huffman.h#L39-L54
[hs-huff]: https://github.com/kazu-yamamoto/http2/blob/77a05b504beb720579e2ce222f50dbd36821a25a/Network/HPACK/Huffman/Decode.hs#L32-L104
[go-huff]: https://github.com/golang/net/blob/763a1cdc5d04a9e38080f17a2b4886f59e39d8d7/http2/hpack/huffman.go#L49-L106
[net-huff]: https://github.com/dotnet/runtime/blob/64088bdd2c4145c22a36d8532251b1095f795aa5/src/libraries/Common/src/System/Net/Http/aspnetcore/Http2/Hpack/Huffman.cs#L536-L804
[ng-twlv]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd_huffman.c#L169-L314
[h2-huff]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/huffman/decode.rs#L1-L60
[ls-huff]: https://github.com/litespeedtech/ls-hpack/blob/e3d2b4e2cb2f3f99360f8e55260cf52e572b63fc/lshpack.c#L1924-L1960
[h2-inline]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/huffman/decode.rs#L94-L105
[tc]: https://github.com/http2jp/hpack-test-case
[ng-ring]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.c#L617-L707
[ng-keep]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.c#L796-L802
[ls-push]: https://github.com/litespeedtech/ls-hpack/blob/e3d2b4e2cb2f3f99360f8e55260cf52e572b63fc/lshpack.c#L1592-L1614
[ls-copy]: https://github.com/litespeedtech/ls-hpack/blob/e3d2b4e2cb2f3f99360f8e55260cf52e572b63fc/lshpack.c#L1621-L1657
[h2-table]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/decoder.rs#L518-L562
[go-table]: https://github.com/golang/net/blob/763a1cdc5d04a9e38080f17a2b4886f59e39d8d7/http2/hpack/tables.go#L82-L107
[net-table]: https://github.com/dotnet/runtime/blob/64088bdd2c4145c22a36d8532251b1095f795aa5/src/libraries/Common/src/System/Net/Http/aspnetcore/Http2/Hpack/DynamicTable.cs#L58-L105
[cf-hpack]: https://blog.cloudflare.com/hpack-the-silent-killer-feature-of-http-2/
[h2-skip]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/table.rs#L133-L158
[ng-policy]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.c#L1364-L1377
[ng-never]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.c#L1401-L1409
[r7.1]: https://www.rfc-editor.org/rfc/rfc7541#section-7.1
[go-encode]: https://github.com/golang/net/blob/763a1cdc5d04a9e38080f17a2b4886f59e39d8d7/http2/hpack/encode.go#L138-L141
[ls-history]: https://github.com/litespeedtech/ls-hpack/blob/e3d2b4e2cb2f3f99360f8e55260cf52e572b63fc/lshpack.c#L1116-L1136
[net-client]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/Http2Connection.cs#L1407-L1465
[ng-map]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.h#L244-L248
[ks-buckets]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Shared/Hpack/DynamicHPackEncoder.cs#L33-L36
[h2-robin]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/table.rs#L11-L203
[ls-static]: https://github.com/litespeedtech/ls-hpack/blob/e3d2b4e2cb2f3f99360f8e55260cf52e572b63fc/lshpack.c#L420-L505
[ng-emit-string]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.c#L1007-L1050
[bomb2016]: https://hpack.readthedocs.io/en/stable/security/CVE-2016-6581.html
[go-vuln]: https://pkg.go.dev/vuln/GO-2023-1571
[go-defer]: https://github.com/golang/net/blob/763a1cdc5d04a9e38080f17a2b4886f59e39d8d7/http2/hpack/hpack.go#L474-L501
[r9113-652]: https://www.rfc-editor.org/rfc/rfc9113#section-6.5.2
[ks-limit]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http2/Http2Connection.cs#L1641-L1649
[h2o-limit]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/hpack.c#L546-L553
[h2-16mb]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/codec/framed_read.rs#L21-L22
[h2-abuse]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/frame/headers.rs#L888-L923
[go-10mb]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/transport.go#L74-L84
[net-budget]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/Http2Stream.cs#L604-L611
[net-max]: https://github.com/dotnet/runtime/blob/64088bdd2c4145c22a36d8532251b1095f795aa5/src/libraries/Common/src/System/Net/Http/aspnetcore/Http2/Hpack/HPackDecoder.cs#L37
[ng-maxnv]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.h#L42-L45
[ng-list]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L3683-L3694
[h2o-hard]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/include/h2o/hpack.h#L30-L36
[r9113-1051]: https://www.rfc-editor.org/rfc/rfc9113#section-10.5.1
[h2-cont]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/codec/framed_read.rs#L115-L122
[r9113-43]: https://www.rfc-editor.org/rfc/rfc9113#section-4.3
[ng-enc-cap]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.h#L47-L50
[q212]: https://www.rfc-editor.org/rfc/rfc9204#section-2.1.2
[q5]: https://www.rfc-editor.org/rfc/rfc9204#section-5
[q31]: https://www.rfc-editor.org/rfc/rfc9204#section-3.1
[tc-wiki]: https://github.com/http2jp/hpack-test-case/wiki/Compression-Ratio
