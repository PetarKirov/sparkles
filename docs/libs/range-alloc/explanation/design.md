# Extents, retirement and marks

## Why not `void[]`

Phobos's allocators keep their books in the memory they manage and hand out
`void[]`. GPU memory is not mapped, or is slow to read, and a descriptor heap's
slots are not bytes at all. So the currency here is an
[extent](../../../glossary.md#extent) that nothing can dereference, and the
books are ordinary host memory. Everything else is Phobos's: capability by
presence, composition by templates, no virtual calls.

## Why a free needs no tag

The C++ allocator this package started from returns a token with each range,
the index of its node, and frees by token. `TlsfHeap` needs the extent alone.
Only free ranges have nodes. A table with an entry a granule holds the node at
the first and last granule of each free range, and the length at the first
granule of each live extent. Freeing looks at the entry before the extent and
the entry after it, which name the free neighbours to merge with.

The entry at the extent's own start tells whether it is live. So a double free
is refused, in every build, at the cost of one comparison. One case remains: a
stale copy of an extent whose units were handed out again, at the same offset
with the same length, looks like the live one.

`TlsfHeap` makes the C++ allocator's choices in the C++ allocator's order, so
it places every request at the same offset. The package's tests replay four
recorded traces, 2.5 million operations, and compare digests of the offsets.

## Retirement is not deallocation

`Retiring` holds a freed extent until a timeline passes a point. Until then the
extent is _outstanding_: still live in the parent, and dead to the retiring
allocator. That difference catches a second retirement at once.

An extent comes back to the parent in the order of the points, not of the
allocations, so the parent must free in any order. A `BumpRange` cannot, and
says so by not declaring `freesInAnyOrder`. Use a `FrameRing` for it.

Collection proves that the host may reuse the units. It proves nothing to
another GPU queue, which has its own order of execution. `lastUsePoint` names
the point that queue must wait for. Zero means that no unit of the extent was
retired here. It does not mean that no wait is needed: a free made directly in
the parent leaves no point behind.

## Two retiring allocators never share a parent

If two queues of retired extents fed one parent, neither would know what the
other holds. One could retire an extent the other has already retired, and the
second return would free a later owner's units. A bulk reset has the same
problem: it would hand out units that a queue still holds.

So each allocator carries a _retirement mark_. Building a `Retiring` claims the
mark of every allocator it reaches, and halts if one is claimed already. The
mark counts the outstanding extents, and `deallocateAll` refuses while there
are any. An allocator without a mark, reached by pointer, could be shared
without anyone noticing, so `Retiring` over one does not compile.

## Hooks run while the books are in motion

A placement hook that allocates from its own binding can have its allocation
erased when the binding undoes a failed placement. A release hook that
allocates can be given the very extent whose object it is still destroying.
Each combinator therefore marks itself _busy_ for the length of a call, and a
call that arrives meanwhile halts before it changes anything. The mark is part
of a shared parent, so a call that comes through a sibling is caught too.

## What it costs

The package's benchmark (`libs/range-alloc/bench`) replays the recorded traces
through `TlsfHeap` and through the C++ original, and holds the heap to at most
0.95 times the original's instructions and at most its time. Its
[results](../../../../libs/range-alloc/bench/results/ral16.txt)
say how it did. Which physical pages a process is given changes its time by a
tenth or more, so the benchmark measures in 15 processes and judges the median.

The time and memory of `Retiring` depend on its segments. It merges what has
settled at granules that its parent's `goodAllocSize` names. An `AllocatorList`
answers the least of its live spaces' sizes, because it cannot know which
space an extent is in. So where the spaces' granules differ, extents in the
coarser ones may keep a segment each until their space is wholly retired.
