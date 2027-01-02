---
status: draft
owner: sparkles:rhi
reviewed: 2026-12-19
---

# `sparkles:rhi` — Range allocators

## Introduction

The RHI hands a program three kinds of space that only the GPU reads: GPU
heaps, divided into addresses; texture heaps, divided into offsets for
textures; and descriptor heaps, divided into slots. Something must decide
where each allocation goes, and free it again once the GPU is done with it.
D's `std.experimental.allocator` already offers composable building blocks
for that job — regions, bitmaps, free lists, segregators, lists of
allocators — but each of them stores its bookkeeping inside the memory it
manages, and hands out `void[]` that the caller may dereference. GPU memory
is either not mapped at all or too slow to read.

A [range allocator](../../glossary.md#range-allocator) keeps Phobos's protocol
and changes its currency. It hands out an
[extent](../../glossary.md#extent): an offset and a length in a space of bytes
or of slots, holding no pointer. Its bookkeeping lives in host memory from an
ordinary Phobos allocator, and its algorithms are pure. Optional primitives,
combinators and capability checks follow the [allocator
guide](../../guidelines/allocators/index.md) and Design by Introspection, so
range allocators compose as Phobos's do. Two combinators are new: one defers
frees until a timeline point is reached, and names the points a user on
another queue waits for, and one binds an extent to the RHI
object it backs.

The algorithms know nothing of the RHI, and `sparkles:vulkan`'s device-memory
allocator needs the same ones, so they form a package of their own,
`sparkles:range-alloc`, which depends on Phobos alone
([RHI-D8](./decisions.md#rhi-d8-the-range-allocators-are-the-package-sparkles-range-alloc)).
They must be at least as fast as the C++ original's allocator on its own
workloads, without a tag in the extent
([RHI-D7](./decisions.md#rhi-d7-range-allocators-as-fast-as-the-c-one-and-extents-without-a-tag)).

## 1. The protocol

**RAL1: The extent.** An extent **must** be an offset and a length, both
64-bit, in a unit that is part of its type (bytes or slots), and **must**
hold no pointer. The empty extent **must** have length zero. Passing an
extent of one unit to an allocator of another **must not** compile.

**RAL2: The concept.** A type **must** count as a range allocator when it
has an `alignment` and an `allocate(n)` returning its extent type, and
**must not** if it defines `reallocate`. The primitives are those of
the table below, with Phobos's meaning unless the table says otherwise. `E`
is the allocator's extent type, `Extent!U` for its unit `U`; for a parent
whose currency is not an extent (RAL3), it is that currency. Only the first
two are required.

| Prototype                             | Meaning                                                                                                                    |
| ------------------------------------- | -------------------------------------------------------------------------------------------------------------------------- |
| `ulong alignment`                     | required: every extent's offset is a multiple of it; an `enum`, a field or a property                                      |
| `E allocate(ulong n)`                 | required: `n` units, or the empty extent                                                                                   |
| `E alignedAllocate(ulong n, ulong a)` | an extent whose offset is a multiple of `a`, a power of two                                                                |
| `ulong goodAllocSize(ulong n)`        | the units a request of `n` occupies; an allocator list's is a lower bound (RAL12)                                          |
| `bool deallocate(E e)`                | returns an extent; the empty extent succeeds and changes nothing                                                           |
| `bool deallocateAll()`                | returns every extent                                                                                                       |
| `Ternary owns(E e)`                   | whether an extent lies in the space this allocator hands out                                                               |
| `bool expand(ref E e, ulong delta)`   | grows an extent in place by `delta` units                                                                                  |
| `Ternary empty()`                     | whether nothing is allocated                                                                                               |
| `E allocateAll()`                     | the whole space, if nothing is allocated                                                                                   |
| `ulong available()`                   | the free units in all free ranges together                                                                                 |
| `E space()`                           | the extent of the whole space this allocator hands out within (RAL17)                                                      |
| `bool isLive(E e)`                    | whether no unit of an extent, as handed out, is free or retired (RAL17)                                                    |
| `bool freesInAnyOrder()`              | a declaration, always `true`: it frees any live extent in any order (RAL10); an allocator that does not must not define it |
| `ref RetirementMark retirementMark()` | the library's retirement mark (RAL10)                                                                                      |
| `ref BusyMark busyMark()`             | the library's busy mark (RAL18)                                                                                            |
| `bool deallocateAllAt(ulong point)`   | a retiring allocator's bulk reset at a point (RAL10)                                                                       |
| `ulong lastUsePoint()`                | the point a user on another queue waits for before touching the extent last handed out or grown (RAL10); zero means none   |

The last two are not Phobos's: only a retiring allocator with a clock defines
them, and no combinator forwards them; a retiring allocator without a clock is
no exception, since it is its parent (RAL10). Their points are values of
its clock's one timeline, where zero is never signalled
([RHQ3](./submission.md#_1-queues-and-submissions)). `lastUsePoint` speaks of
the last `allocate`, `alignedAllocate`, `allocateAll` or `expand` of this
allocator that succeeded with a nonempty extent, and is read before the next
one.

_Rationale:_ Moving GPU data is a GPU copy the caller records, so no
allocator may pretend to reallocate.

**RAL3: Capability by presence.** A range allocator **must** define an
optional primitive only if it can perform it, and a combinator **must**
define a primitive exactly when its parents' primitives let it. For every row
of the table that is a function, a capability check **must** count a primitive
only when the type has a non-template
member function overload of the primitive's name whose signature, read by
introspection, is exactly the protocol's: its parameter types (a value
parameter may be `const` or `in`; none `ref`, `out` or `lazy`, except
`expand`'s extent, by mutable `ref`), its result type (not by `ref`, except
`retirementMark`'s and `busyMark`'s, which **must** be by mutable `ref`), not
`@disable`d, not variadic, not an `immutable` or `shared` method; and when
a call of it on a mutable allocator with arguments of the protocol's types
compiles to exactly that result. Templates **must not** count: a forwarding
combinator declares exact forwarders. `alignment`, the one row that is not a
function, counts as RAL2 says: an `enum`, a field or a property. So an `owns`
returning `bool`, a count
narrower than 64 bits, a `double` or `ref` request, or an `expand` taking
its extent by value or by `const` reference does not pass. Every type the
concept (RAL2) accepts **must** have a usable extent type. A combinator
**must** detect its parents' primitives only through these checks (for a
parent whose currency is not an extent, the same check in that currency),
never by whether a call compiles or a member of the name exists, so that no
composition advertises a primitive its parent lacks. The declarations
`freesInAnyOrder`, `retirementMark` and RAL18's busy mark, `busyMark`, are
detected the same way, by the exact signatures of RAL2's table. Attributes are
no part of the match: a `const` or a `@safe` method counts. The checks cover
member functions only: an allocator whose primitive is an alias to a free
function, or reached through `alias this`, is not recognized.

**RAL4: Never touching the space.** A range allocator **must** keep its
bookkeeping in host memory obtained from a host allocator parameter, and
**must not** read or write the space it manages. No `@safe` code **may**
obtain a slice, a typed pointer or a reference into that bookkeeping, by
the public interface or through `.tupleof`, nor write a field whose value
`@trusted` code relies on, nor replace or swap an allocator's bookkeeping
or its stateful host allocator, nor return bookkeeping to an allocator it
did not come from; the prototype meets this with `@system` fields, which
needs `-preview=systemVariables` (without it, such access is only
deprecated), and `@system` disposal. A constructor called again on an
allocator that holds bookkeeping **must** halt, so that no bookkeeping is
paired with another host, and so **must** one whose host allocator refuses its
bookkeeping, since a constructor returns no failure. Bookkeeping elements, a
binding's handles that a
retiring allocator queues, and a stateful host allocator **must** be plain
values — no destructor, postblit, copy constructor or assignment operator —
and anything else **must not** compile, so that no user-supplied code runs
where the allocators copy, overwrite or free them as bytes; more generally
no element, handle, host, space, clock or factory code **may** run inside
`@trusted` code. A queue that holds pointers **must** keep what they point
to alive. The building blocks
(RAL7–RAL9, RAL15) and the combinators that only compute (RAL12–RAL14, and RAL10
without its clock) **must** be `@safe pure nothrow @nogc` given a host
allocator that is. The binding allocator's space hooks and the retiring
allocator's and frame ring's clocks call the RHI and are exempt; a combinator
over them infers its attributes from them.

**RAL5: Failure acquires nothing.** `allocate(0)` **must** return the empty
extent. A request that cannot be met **must** return the empty extent,
acquire no units, place no object, and leave every live extent as it was.
A request whose placement throws is a failed request too. A failed request
**may** still return what a retiring allocator had due (RAL10), destroy
a space an earlier `deallocate` emptied (RAL12), and update statistics (RAL14)
and diagnostics. A free, a retirement, a bulk reset or an `expand` that this
page says is refused, or fails, **must** return `false`.

**RAL17: Ownership.** Every live extent **must** have exactly one owner
among the allocators of a composition. A combinator that routes frees by
ownership (a segregator, a fallback allocator) **must** require that its
parents report their `space`, and **must** refuse to be built, with an
assertion that holds in every build mode, when the two spaces overlap. A
free **must** go to the parent whose space contains the extent, and one
that neither contains **must** be refused. A free or a retirement **must** name an extent exactly as it was handed
out; any other extent is a programmer error. A free of an extent that is not
live **must** be refused and change nothing as long as no unit of it has
been handed out again since it was freed: a double free is detected,
exactly and in every build mode, wherever the extent lies, inside a range
that has since merged with its free neighbours included. A retiring
allocator (RAL10) **must** make the same check when an extent is retired,
not only when its point is reached, so that a second retirement is refused
whether the first is still queued or has already reached the parent; two
retiring allocators with a clock never share a parent (RAL10). A free
of an extent whose units were handed out again since (a stale copy) is a
programmer error the allocators need not detect. Every allocator that frees any live
extent in any order (the bitmap blocks, the offset heap and the tagless
heap) **must** define `isLive`, and a combinator **must** define it whenever
its parents do.

_Rationale:_ Two bump ranges over the same coordinates, joined by a
fallback, handed out the same extent twice, and freeing the second copy
freed the first. With no tag in the extent (RHI-D7), only disjoint spaces
keep the owner computable, and only a free before reuse is distinguishable
from a valid one.

**RAL6: Placement properties.** Every extent an allocator hands out **must**
lie within its space, **must** satisfy its alignment, and **must not**
overlap another live extent, for every request size, alignment and
expansion, those near 2^64 included. After any sequence of operations,
`available` **must** equal the space minus the live extents' occupied units
and minus the units the allocator's own contract keeps in use without an
extent: for a bump range, everything below its top (RAL7), which counts the
padding it retains; for a retiring allocator, its outstanding retired extents
(RAL10); for a combinator whose `space` spans several spaces, every offset it
covers outside them: outside a list's live spaces (RAL12), a router's two
parents' (RAL14) and a frame ring's arenas' (RAL13).

## 2. Building blocks

**RAL7: Bump range.** A bump range **must** hand out extents in increasing
offset order, and free only the extent its last allocation handed out, once
and before any other allocation or free, or everything at once. Returning
that extent **must** restore the top from before the allocation, its
alignment padding included, so that an allocation undone at once (RAL5,
RAL11) leaves the range as it was; any other individual free **must** be
refused and change nothing (RAL17). The last allocation is the last
`allocate`, `alignedAllocate` or `allocateAll` that succeeded with a
nonempty extent: a failed request, and `allocate(0)`, which returns the
empty extent, change nothing (RAL5), an `expand` of that extent keeps it the
last one, grown, and an `expand` of any other nonempty extent fails, one by no
units included.

_Rationale:_ A bump range that freed any newest extent could not tell a live
extent from the padding it retains. With A at [0, 1) and B at [1, 8), B
freed, C aligned to 8 at [8, 9) and D at [9, 10), then D and C returned, the
top is 8 again and a second free of B looks like the newest extent: an
independent review on 2026-12-20 saw P7's binding release B's object twice.
Remembering the last allocation alone keeps the check exact for live extents in constant
state (a free of an extent handed out again since stays outside the contract, RAL17); an allocator that must free in any order is a heap (RAL8, RAL9,
RAL15), and a bump arena is reused whole through a frame ring (RAL13).

**RAL8: Bitmap blocks.** A bitmap allocator **must** divide its space into
blocks of a fixed size, keep one bit per block in host memory, and place each
request at the lowest-offset run of free blocks that fits it and its
alignment. It **must** fail only when no such run exists.

**RAL9: Offset heap.** An offset heap **must** place each request in a free
range from size-segregated bins, as the C++ No Graphics API utility's
allocator does, and **must** produce the same placements as that allocator
for the same sequence of requests and frees. `deallocate` **must** report a
double free as failure. Its `alignedAllocate` **must** fail only when no free
range holds `n` units at a multiple of the alignment, or the configured number
of live extents is reached. Since its entries have 32 bits too, it **may**
refuse a configuration as RAL15 lets a tagless heap do, above 2^32 − 2
granules or 2^30 − 1 live extents.

**RAL15: Tagless heap.** A tagless heap **must** free an extent given the
extent alone, with no tag and no search that grows with the number of live
extents, and **must** coalesce a freed range with free neighbours at once.
With the C++ allocator's size classes, it **must** produce that allocator's
placements for the same sequence of requests and frees. Its `allocate` and
`alignedAllocate` **must** fail only when no free range holds the request,
the configured number of live extents is reached, or, with a paged table,
the host allocator refuses a leaf the extent's boundaries need; a failure
changes nothing (RAL5). Its `deallocate` **must** refuse every extent
that is not live (RAL17), and define `isLive`. With a paged table, it **must**
refuse an extent whose first or last granule lies in a leaf it never made
(no extent it handed out does), and no path **may** write through a leaf
it has not made. With `m` the configured
number of live extents, `g` the number of granules, `p(x)` the least power
of two at least `x`, and a pointer of `w` bytes, its bookkeeping **must not**
exceed `16 × p(m + 1) + 4 × p(g)` bytes when its boundary table is dense,
and `16 × p(m + 1) + w × p(⌈g / 2^k⌉) + 4 × 2^k × l` bytes when it is paged
in leaves of `2^k` granules, `l` of them in use. Since its table's entries
have 32 bits, a heap **may** require `g + m` to be below 2^31 − 1, `m` being
the number configured and not the extents live; its documentation then says
so, the check does not overflow, and asking its constructor for more is a
programmer error
([RHI-D166](./decisions.md#rhi-d166-the-readings-r1-s-implementation-needed)).
The node pool holds `m + 1`
nodes because there are never more free ranges than live extents plus one,
so a power-of-two `m` doubles it.

_Rationale:_ The extent already carries its length, so a used range needs no
record; the free ranges' boundaries are all a free has to find.

## 3. Combinators

**RAL10: Retirement.** A retiring allocator over a parent and a clock
**must** defer each free until the clock reports that the given timeline
point is reached, and then free it in the parent. With a clock, retiring an
extent that is not live in the parent (`isLive`), or that overlaps an
outstanding one, queued or abandoned, **must** be refused and leave the queue as it was (RAL17),
so a free counts as made when it is retired; a retiring allocator with a
clock over a parent without `isLive` **must not** compile. Two retiring
allocators with a clock **must not** share a parent: a parent is _shared by
reference_ when a combinator holds it through a pointer, a class reference
or a handle type, which its member's type shows; such a parent **must**
carry a retirement mark: a member `retirementMark`, declared as
`freesInAnyOrder` is, returning by `ref` the library's mark type, which counts
the retiring allocators with a clock claiming the parent and their
outstanding extents, detected as RAL3 detects a primitive, by its exact
signature, and consulted by the parent's own `deallocateAll`. Building a second retiring allocator with a clock over a marked
parent **must** be refused, with an assertion that holds in every build
mode, and while the mark counts an outstanding retired extent the parent's
own bulk operations (`deallocateAll`) **must** be refused, returning
`false` with no change; one over a parent shared by reference without the
mark **must not** compile. A combinator between them can hide the sharing:
a retiring allocator may hold by value a combinator, such as a statistics
collector, that points to the parent. Two rules close it. A combinator
over a marked parent, directly or through other combinators, **must**
define `retirementMark` itself, by the same exact signature (RAL3),
returning a mark that claims every marked parent below it and counts the
outstanding extents at each: a segregator over two marked parents claims
both. And a retiring allocator with a clock **must** follow its members
recursively through those held by value: every range allocator (RAL2) it
reaches through a pointer, a class reference or a handle type **must**
define `retirementMark`, or the retiring allocator **must not** compile;
the search continues through a marked allocator held by reference, into
its members as it follows its own, so an unmarked range allocator below
one is still found and refuses the build. At every pointer, class
reference or handle it reaches, the search checks the mark first, so an
unmarked range allocator reached by reference refuses the build however
often its type was seen before, by value or by reference; whether a type
was seen decides only whether the search enters its members, which it
does once for each allocator type, so a type that refers to its own type,
directly or through others, compiles and its members are searched once
(RHI-D94, RHI-D98). And it claims each marked parent it reaches, by its own
search or through a combinator's mark, exactly once, counting its outstanding
extents there once, each at every such parent whichever it came from, so that
the refusal needs no combinator's cooperation and a retiring
allocator never refuses its own claim; a claim is made for each parent
reached, not for each type, so two parents of one marked type are two
claims. The claims follow values, not types: they pass through the
members of every value the retiring allocator holds, a type seen before
included, so two members of one combinator type, each over its own
marked parent held by reference, are two claims too. The claims pass
into no parent this search has already claimed; since what is held by
value is finite, a cycle runs only through references, and that rule ends
it (RHI-D98). A second claim on any marked parent is refused as above. An
allocator list's bookkeeping pointer to its own spaces, which it alone
creates and destroys, is not a parent shared by reference: the search does not
follow it, so a list of
plain bitmaps stays legal, and the spaces behind it are RAL12's. The search
sees only what exists when the retiring allocator is built, so a space an
allocator list creates later through its factory **must not** reach a
marked parent by reference, nor, under a retiring allocator with a clock,
any range allocator by reference (RAL12). A host allocator (RAL4) is not a
range allocator, so a handle to a shared host pool is no parent and
refuses nothing. A retired extent stays live in the parent,
and is _outstanding_, until its collection frees it, or for good once
`abandonAll` drops it; the retiring allocator's own `isLive` reports it as
not live, so a second retirement is refused (RAL17), its `available`
excludes it and its `empty` is false. While any retired extent is
outstanding, a bulk operation on the parent — the retiring allocator's
bulk reset, or `deallocateAll` on the marked parent — **must** be refused
and change nothing, after `abandonAll` too, since the abandoned storage
must stay unavailable. A refused bulk reset **must** change nothing at any
level of a composition: a combinator's `deallocateAll`, and a retiring
allocator's `deallocateAllAt`, **must** first consult the mark of every
marked parent below it, and when any of them would refuse, return `false`
with no parent reset and no statistics changed, beyond the collection
`deallocateAllAt` makes first. A retiring allocator with a clock **must not**
define RAL2's `deallocate` or `deallocateAll`, which name no point and so
could not be deferred: its free takes the point beside the extent, and its
bulk reset is `deallocateAllAt(point)`, a
point of its clock's timeline that every use of the units it frees
happens before. It **must** first return what is due, and **must** be
refused, returning `false` with nothing changed beyond that collection,
while a retired extent is outstanding or unless its clock reports the point reached; otherwise it
frees every unit at once and records the point for each as its last-use
point. A free of a retired extent other than by its collection
is a programmer error that the allocators need not detect (RAL17), and an extent allocated from the parent
other than through the retiring allocator comes with no last-use point:
the waits its user needs are the program's (RHS5).
A free the parent still refuses — at a collection, or at once because its
point was already reached — is a double free the admission check missed: it
**must** be counted, reported and dropped, never offered again, so that it
cannot free an extent handed out since, and a free refused at once returns
`false` too; a collection **must** report how
many it dropped, and **must** take an entry out of the queue before its
parent sees it, so that a parent that throws cannot have it returned twice.
With a clock, its parent **must** declare that it frees any live extent in
any order (`freesInAnyOrder`); a retiring allocator over a parent that does not,
a bump range among them, **must not** compile, and such a
parent is reused through a frame ring (RAL13) instead. A deferred free the
queue cannot hold, because its host allocator refuses, **must** fail and
leave the extent live and the caller's.
Its `allocate`, `alignedAllocate`, `allocateAll` and `expand` **must** first
return what is due. Points passed to one retiring allocator, by
retirement or by `deallocateAllAt`, **must** be nondecreasing. With a clock, it **must** also provide `collect`, which
returns what is due and allocates nothing, and `abandonAll`, which takes
every queued entry out and drops it, never offering it to the parent, so
that its extents stay unavailable and no native object is released; over a
binding it hands each dropped entry's handle to the space's abandon hook
(RAL11), and it changes nothing else; a second call finds nothing. Without a
clock it **must** behave exactly as its parent, in the parent's currency and
with each of the parent's primitives, a binding allocator's included, and
**may** be an alias of the parent's type.

With a clock, a retiring allocator is also the optional cross-queue layer
above the RHI. It retires at points of one timeline, so uses of an extent
on several queues retire at the point of a join submission that waits for
them ([RHQ2](./submission.md#_1-queues-and-submissions)). Its retirement
certifies the units to the host only
([RHQ4](./submission.md#_1-queues-and-submissions)), so it **must** return
with each extent it hands out, and with each `expand` that grows one, the
point a later user on another queue waits for before touching those
units: one point of its timeline, at or after the last-use point of any
of those units, recorded by a retirement or a bulk reset
([RHS5](./commands.md#_2-synchronization)), or none if no unit has one.
Any answer, a point or none, covers only the uses that ended here, in a
retirement or a bulk reset (`deallocateAllAt`) at this allocator: none
means only that no unit was retired or reset here, not that no wait is
needed, and a point can be older than a unit's last use. Where anyone else
frees into the parent — a user without a clock that allocates, uses and
frees there directly, a direct free in the parent of an extent this
allocator handed out, the parent's owner resetting it, or an earlier
retiring allocator over the parent, since destroyed — the waits a reuse
needs are the program's. A last-use point covers a unit only while the
unit names the same bytes: over an allocator list whose factory makes a
space again at an index on other memory, or on memory something else
used while the space was gone, the units keep the points of the memory
before, and the waits a reuse needs are the program's (RAL12). It reports the
point through the optional primitive `lastUsePoint` (RAL2), and `allocate` and
`expand` keep Phobos's signatures. Over a parent
nobody else frees into, whose units name the same bytes for as long as
they carry their points, a returned point proves the
coverage the reuse needs, not that a wait for it is valid natively: RHQ3's
distance rule applies when the submission that waits for it is made,
against the timeline's current value and pending values and against that
submission's own signals. The allocator **may** replace a point it holds,
and the program one it was handed, by any later point of the same timeline
that is reached or that an accepted submission signals, which keeps the
wait within `maxTimelineStep` (RHQ3). The timeline is long-lived and
**must** stay alive while the allocator holds points on it, and from the
handing back of a point until the `submit` that waits for it has returned,
a handoff of the point between threads included, which the host orders
(RHQ4): the program, which supplies the clock, keeps it alive, and the
RHI's retiring texture allocator (RHM10) keeps its own for as long as it
exists.

**RAL11: Binding.** A binding allocator over a parent and a space **must**
turn each extent into the object the space places there — a GPU address, a
texture, a slot — named by a handle that is a plain value (RAL4), and release
the object, through the space's explicit release hook, when the parent takes the extent
back, before any later allocation can hand that extent out again. When the
parent refuses the extent it **must not** release the object, so a retried
free releases each object once. A parent beneath it **must not** destroy
what backs the extent within the `deallocate` that took it back, so that the
object is released before its memory goes. It **must not** ask the space to
place anything when the parent returned no extent, and it **must** undo the
allocation of an extent it could not place (RAL5). A parent that is copyable
and holds no indirection — no pointer, slice, class reference, associative
array or delegate in any field, at any depth — **must** be restored exactly,
from a copy taken before the allocation; any other parent **must** take the
extent back through `deallocate`, which restores its free units and live
extents (not necessarily the order of its free lists), and a refusal **must**
halt. A binding over a parent that can do neither **must not** compile. RAL4's
plain values are not enough for the copy: a plain value may hold a pointer,
and a copy of a parent whose state lies behind one restores nothing. An
allocator that holds no indirection **must** keep its whole allocation state
within itself, none of it in a global or behind an index, since no type shows
that and a copy would not restore it
([RHI-D103](./decisions.md#rhi-d103-only-a-parent-without-indirections-is-restored-from-a-copy)).
It **must not** define `deallocateAll` unless it can release every object it
placed. A space **may** define an abandon hook, `void abandon(Handle)`, which
destroys an object's host-side state and releases no native object; a binding
over a space
without one gives a retiring allocator over it no `abandonAll` (RAL10).

**RAL12: Lists of spaces.** An allocator list **must** create spaces on
demand through a factory, up to a configured cap, give space `i` the offsets
from `i` times a fixed stride, route a free to its space in constant time,
and never hand out or grow an extent so that it crosses two spaces. A
configuration whose spaces' offsets do not all fit in 64 bits **must not**
compile. A space whose reported size is below the request it was made for,
or above the stride, **must not** be used. Spaces **may** have unequal
granules. A list's `goodAllocSize`, which is not told the space, **must**
return the least of its live spaces' answers, and `n` while it has none, so
that it never covers a unit past those an extent of any of them occupies. It
**must** keep one empty space when another one empties, and destroy the rest
through
the factory, never within the `deallocate` that emptied them (RAL11): at
the start of its next `allocate` or `alignedAllocate`, its next successful
`deallocate` of a nonempty extent, `deallocateAll`, an explicit trim, or
its destructor. `deallocate` of the empty extent, a refused `deallocate`,
`expand` and its queries **must not** destroy a space. A space the factory
creates **must not** reach a range allocator that carries
`retirementMark` by reference: a list whose space type, followed recursively through its
members held by value as RAL10 follows a retiring allocator's, every
reference checked however often its type was seen (RHI-D98), reaches
such an allocator through a pointer, a class reference or a handle type
**must not** compile, since a retiring allocator built before the space
exists cannot claim what it reaches (RAL10). When a retiring allocator
with a clock is over a list, however it reaches it, by value, through
combinators or by reference, the list's spaces **must not** reach any
range allocator (RAL2) by reference, marked or not: such a retiring allocator **must not** compile, since an
unmarked parent a later space reaches is one RAL10's search never saw.
The last-use points a retiring allocator over a list returns hold only
while each unit names the same bytes (RAL10), so a list that destroys a
space and later makes one again at an index **must** have its factory give
each space memory of its own, such as a new native heap, or the same bytes
each time for the same index, which nothing else uses between, for the
points to cover a reuse; with any other factory, such as one that carves
spaces from regions of a longer-lived heap and hands a remade space
another space's region, or one that gives index `i` of two lists the same
region `i`, the waits a reuse needs are the program's.

**RAL18: Hooks do not reenter.** A hook a combinator calls — a space's
placement, release and abandon hooks, a list's factory, a clock — **must not**
call, directly or through code it calls, queries included, the allocator that called it,
an allocator that allocator is part of, any of its parents, or an allocator
that shares a parent with it, and this holds while a failure unwinds too.
Such a call is a programmer error. Every combinator **must** mark itself
busy for the whole of each of its public calls, and halt, in every build
mode and before anything changes, on any call into it while the mark is
set; so a hook that calls into any allocator of the composition that
called it is caught by the outermost one. A parent shared by reference
(RAL10) between allocators **must** carry that mark itself, as a member
`busyMark` returning by `ref` the library's busy-mark type, detected by its
exact signature (RAL3), and every combinator
over it **must** set and check the parent's mark for the whole of each of
its own public calls, so that a call through a sibling is caught; a combinator over a shared parent without
it **must not** compile. Every allocator that carries the mark **must** check
it on a direct call as well, an allocation, a free, a reset or a query, and
halt while it is set. An `alignment` that is a compile-time constant (RAL2) is
no call, and the members that return a mark check nothing. A binding whose
release or abandon hook can throw **must
not** compile: once
the parent has taken an extent back, or the queue has dropped it, its
object's release cannot fail.

_Rationale:_ An independent review ran two witnesses against P7 on
2026-12-19. A placement hook that allocated through its own binding, then
failed, had its allocation erased by the rollback, and the slot was handed
out twice; a release hook that allocated was handed the extent whose object
it was still releasing. Undoing by snapshot and releasing after the parent
took the extent back are both sound only while no hook reenters.

**RAL13: Frame rings.** A frame ring **must** hold one arena per frame in
flight, hand out extents from the current frame's arena, and reset an arena
for reuse only once the timeline point of the frame that last used it is
reached. A frame ring serves one queue: the arena's next user there needs
only a barrier against the old frame's accesses, and a user on another
queue waits for that point ([RHS5](./commands.md#_2-synchronization)).

**RAL14: Routing and statistics.** A segregator **must** route each request
by size to one of two parents and each free by the same rule, and refuse a
free whose size and whose space (RAL17) name different parents; a fallback
allocator **must** try its second parent when the first fails and route frees
by RAL17; a statistics collector **must** count calls and units without
changing results, an extent's units being its own length, not what its parent
rounds it to.

## 4. Performance

**RAL16: Faster than the C++ allocator.** On each of the four recorded
traces of the range-allocator prototype (textures, roots, slots and mixed),
replayed in processes pinned to one CPU, the default tagless heap (RAL15,
dense table) **must** take at most 0.95 times the C++ `RangeAllocator`'s net
user-space instructions per operation in every process, and at most 1.0 times
its net time per operation at the median over the processes' ratios
([RHI-D165](./decisions.md#rhi-d165-time-is-judged-over-processes)). There
**must** be at least 15 processes, a number fixed before the first, each
started afresh on the same CPU and after the one before has ended, the ratios
of each reported, and each takes its figures as medians of 7 replays, both
allocators built optimized and the D
build with assertions live and the double-free detection of RAL17 on, as
in every build. A net figure is the replay's median less the
median of the same language's replay loop run over no allocator. The two
loops **must** do the same work per operation (the same trace, unchecked
indexed stores of each handle and offset, a failure count), and their
empty costs and the gross figures **must** be reported beside the net
figures. On every trace the heap **must not** fail more requests than the
C++ allocator. The benchmark **must** check these bounds and the placements
of RAL15 itself, and exit unsuccessfully when one fails. It **must** report
RAL16 as holding only when it measured all four traces in 15 processes or
more, 7 replays in each language, with the instruction counter started,
stopped and read in every
replay of both languages and every net baseline positive; a run filtered or
shortened **must** end with a verdict and an exit status of its own. Both
replays **must** refuse a trace whose ids would index past their unchecked
arrays: an id allocated twice, or freed before its allocation or twice.

_Rationale:_ Instructions per operation do not change with the machine's
load, so they hold the bound where a loaded machine blurs the time.
Subtracting each language's own loop compares the allocators, not the loops.
The replays of one process share its physical pages, which move their time by
several percent together, so only other processes show the spread.
