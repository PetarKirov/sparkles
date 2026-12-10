# Borrowing, checking once, and leniency

## Faces borrow

A `Face` holds a slice of the caller's bytes and a few integers. Opening
copies nothing, and every table, name or glyph name the library returns is a
slice of those bytes, of storage the caller passed in, or of a static
standard table. That makes a memory-mapped file or an Android asset usable
without a copy, and it puts the lifetime in one place: the buffer outlives
everything read from it. `-preview=dip1000` checks this in `@safe` code.

## Checking happens once, in a value

A face never caches. Anything whose checking costs time proportional to a
table — a character map, a glyph-name index — is a separate value built by
an explicit call. Building it checks the data; using it does not check
again. That keeps every operation's cost visible at the call site and the
face itself immutable, so several threads can share it.

The engine's `Shaper` retains its instance's parsed horizontal metric sources
for its lifetime. Advance callbacks still evaluate that instance's variation
deltas and return the same errors, but do not reopen `hmtx` and `HVAR` for
each glyph. This retains borrowed table views, not font bytes or a glyph cache.

`Shaper.reinstance` selects new coordinates or size for the same borrowed file
allocation and collection member. It updates both HarfBuzz fonts and the
advance source while retaining the objects and, once made, the 2.6 MiB point
workspace. A shaper makes that workspace the first time a run needs phantom
points (a varied face without `HVAR`, or vertical metrics), not at setup:
most faces never need it, and a text engine holds a shaper per face.
Different storage is refused even when its content is identical. The Vulkan
canvas retains a shaper only while its exact borrowed file remains bound in
an interface, specimen, or fallback context; replacing the last binding drops
it before the caller can release those bytes.

## Lenient where real fonts are wrong, never silent

Fonts in the wild are often slightly wrong, and HarfBuzz and FreeType
tolerate the common mistakes. So does this library: a `cmap` subtable runs to
the end of `cmap` whatever its `length` says, overlapping segments take
disjoint effective spans, and a broken subtable is skipped for the next
candidate. What it tolerates it reports: rejected subtables, mappings to
missing glyphs and unreadable list entries are counted or returned as errors,
because a font inspector exists to show exactly that damage.

## Hostile input

Every read is bounds-checked before it happens, and offset arithmetic cannot
wrap. A malformed font yields a `FontError`; it never reaches an assertion.
A seeded mutation corpus runs every public operation over thousands of
damaged fonts in the debug build and under AddressSanitizer.

## Independent checks

The library's answers are compared with HarfBuzz's over every bundled font by
the test-only `sparkles:font-oracle` package, which links HarfBuzz so that
`sparkles:font` itself never does. Where the library deliberately differs —
reading Mac Roman names that HarfBuzz reads as ASCII, for example — the
[parsing contracts](../../../specs/font/parsing.md#_7-oracles) list the
difference and what checks it instead.
