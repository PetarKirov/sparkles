# Shared brief: how do other stores let concurrent processes read, write and garbage-collect safely?

## Our store (sparkles build graph), for comparison

Spec: /home/zlx/code/repos/mine/sparkles-graph-canon/docs/specs/build-primitives/build-graph/SPEC.md, rules BGS1-BGS12 (around lines 920-1330). Code: libs/store/src/sparkles/store/store.d in that worktree. Read BGS2-BGS7 first.

- One store per user and machine (~/.cache/sparkles/build/v<N>/), shared by many concurrent `ci` processes and worktrees. No daemon, no global lock.
- Publish: write a private entry under staging/, fsync, then one rename to results/<key>. First rename wins; a losing producer adopts the winner. Published entries are never modified, only moved whole.
- Leases (GC roots): each process appends result keys to its own journal holders/<holder> (named by pid, start time, PID namespace). The journal's mtime is the result's recency (LRU).
- Eviction (GC): mark leases/<key>/.moving-<holder>, then read every live journal, skip held keys, write a digest record, rename the result into trash/, remove the mark. A lookup appends its lease, then checks for a mark, then that the entry exists. So one side always sees the other (like hazard pointers).
- Dead holders are detected by pid + start time + namespace. Corrupt entries are moved even while leased.
- Known gap: a read-only store (used by `ci cache explain`) cannot write its journal, so it reads without a lease and can race with eviction.
- Proposal under discussion: separate rights: Read / Hold (append to own journal only) / Publish / Collect; and "holding is not using" (a hold does not update LRU recency).

## Questions to answer for each system you study

1. Layout: what is stored, how it is addressed (content hash vs action key), and is a published object immutable?
2. Publication: how a new object becomes visible atomically; what happens when two producers make the same object.
3. Reader protection: how a reader is protected from an object being deleted while it reads: roots, leases, refcounts, file locks, a global GC lock, grace periods (mtime), daemons mediating access, or nothing.
4. Read rights vs keep-alive rights: can someone read without being able to write? Can they still keep things alive (e.g. read-only stores, unprivileged users, additional read-only image stores)? How?
5. Liveness of holders: how a dead process's roots/leases/locks are cleaned up (kernel-released locks, pid checks, TTLs, lease expiry).
6. Recency / eviction policy: LRU or other; where use is recorded; does merely reading or pinning count as use?
7. GC algorithm and concurrency: mark-sweep, refcount, TTL; stop-the-world, global lock, or lock-free; how roots added during GC are handled.
8. Corruption and crash recovery: half-written objects, verification, repair.
9. Known bugs/races: search issue trackers, comments, changelogs and tests for races between GC and readers/writers.
10. What should sparkles adopt or avoid, and why.

## Rules

- Prefer primary sources: the code itself. Cite file:line with the repo's commit SHA; quote short snippets. Mark anything from memory or secondary sources as such. Say plainly what you could not verify.
- Clone missing repos shallowly (`git clone --depth 1`) under /home/zlx/code/repos/<language>/<name> (e.g. /home/zlx/code/repos/go/containerd). Prefix every git network command with SSH_AUTH_SOCK="$XDG_RUNTIME_DIR/gcr/ssh". Do not modify existing clones except `git fetch` if needed. Do not modify anything in /home/zlx/code/repos/mine.
- Read-only research: do not build or run heavy things. Do not put the owner's name or email in any outside request.
- Write your full findings to the output file named in your task (Markdown, one section per system plus a final "Lessons for sparkles" section), then reply with a concise summary (under 600 words) of the most important mechanisms and recommendations.
