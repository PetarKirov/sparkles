You are doing a rigorous correctness review of a concurrency design for a local build cache (a directory of cached compiler outputs shared by build processes on one machine). Look for correctness bugs, gaps and overstated claims; be skeptical and concrete.

Repository: /home/zlx/code/repos/mine/sparkles-graph-canon (branch feat/build-graph-canon-and-repo-stats). Review commit 239b1bd47. The working tree has someone else's uncommitted edits in store.d, execute.d and SPEC.md: ignore them and read committed code with `git show 239b1bd47:<path>`. Do not edit any file; this is review only.

The design under review: docs/specs/store/memory-model.md. It models the shared on-disk build store as a heap (results immutable, keys pointers, leases roots, eviction the collector), proposes four rights (Read/borrow, Hold, Publish, Collect), rules SMM1-SMM9, a hazard-pointer style proof of the lease/eviction handshake, and file-system assumptions. The existing normative rules are BGS1-BGS12 in docs/specs/build-primitives/build-graph/SPEC.md (around lines 920-1330). The implementation is libs/store/src/sparkles/store/store.d and the store use in libs/build-graph/src/sparkles/build_graph/execute.d.

Design reference points the proposal claims to follow:

- Eelco Dolstra's "file system as memory" model, as summarized in https://www.tweag.io/blog/2022-07-14-taming-unix-with-nix/
- Hazard pointers: Maged M. Michael, "Hazard Pointers: Safe Memory Reclamation for Lock-Free Objects", IEEE TPDS 2004.

Research grounding (read it, and check its claims against the code where it matters): docs/research/store-concurrency/grounding/ (brief.md, nix-family.md, containers.md, build-tools.md, git-and-theory.md). Each report cites code in local clones under /home/zlx/code/repos at fixed commits; the table at the end of memory-model.md lists them (nix/nix, cpp/lix, scheme/guix, snix/snix, go/containerd, go/container-libs, go/distribution, go/moby, java/bazel, rust/buck2, rust/cargo, cpp/ccache, rust/sccache, rust/turborepo, c/git). You may read those clones.

Check in particular:

1. The handshake proof: interleavings it misses (journal generations and moves to ended/, the fallback lease file leases/<key>/<holder>, leaseAll's single append, partial lines, a holder judged dead while alive, replacement and repair under marks, corruption moves while leased, two collectors, publication racing eviction, the no-replace rename fallback).
2. SMM1 borrowed reads: can a reader combine files from two different entries under one key, or read a half-deleted entry? Does "same device and inode" plus "no mark" really suffice? What about trash deletion order and open directory handles?
3. Whether SMM7 (holding is not using) breaks any existing rule that relies on lease time as recency (manifest lists dated by leases, probe-block age, BGS12 whole-run records).
4. The file-system assumptions (POSIX atomicity and ordering on one local FS, NFS, overlayfs/containers sharing ~/.cache, macOS APFS, Windows if relevant).
5. The rights split: can the four rights be expressed with the existing vfs handle types (libs/base/src/sparkles/base/vfs/handles.d), and does any current code path need rights the proposal does not grant?
6. Wrong or overstated claims about other systems in the grounding reports or in memory-model.md.
7. Anything missing that a production store needs (crash in the middle of each step, disk full, clock skew, pid reuse, multiple stores per process).

Output: a numbered list of findings, most severe first. For each: severity (blocker / major / minor), the claim or rule it breaks, a concrete failing scenario (step-by-step interleaving or input), evidence (file:line at the commit you read), and a proposed fix. Then a short list of claims you checked and found correct. Say plainly what you could not verify.

A previous run of this review was interrupted before it reported. In its notes it said it had found (a) a concrete way for a successful lease to be invisible to eviction, and (b) a race when a collector takes over a dead repair lock (`leases/<key>/.repair`, BGS6). Re-derive both from the code and report them with full detail, along with anything else you find. Do not use web search; the local clones and the repository are enough.
