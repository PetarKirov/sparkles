# BGK9 hermetic-link design prompt

The prompt given to `codex exec -m gpt-6.3-astra` (high) for [the design](./design-bgk9-hermetic-astra.md), verbatim.

---

Please give a principled design for one part of our own open-source build tool. This is an ordinary engineering design question; another engineer will review your design critically before anything is built, so be precise about guarantees, assumptions and what you leave out. Do not use web search; the repository and the local clones under /home/zlx/code/repos (LLVM's lld and LDC among them) are enough. Do not edit any file.

Repository: /home/zlx/code/tmp/store-design-bgk9b, a detached checkout of cef7c34bb.

The problem: a link action's cache key must cover every file the linker reads and every search result that could change (BGK9 in docs/specs/build-primitives/build-graph/SPEC.md). The current implementation predicts what lld will read: it parses objects and archives for dependent-library names (libs/build-graph/src/sparkles/build_graph/deplibs.d), replays lld's library search (`librarySearch` in libs/build-graph/src/sparkles/build_graph/execute.d), and leaves a link unkeyed when it meets a form it does not model, lately through an allowlist of linker flags and operands. Every review round finds another input route the prediction misses: C-driver forwarding (-Xcc=-Wl,...), '..' in search paths, Nix-store symlinks and linker scripts naming -l, archive-index dialects, Darwin's search order, re-exported dylibs, frameworks, stale records from older parsers. The review history is in docs/research/store-concurrency/grounding/ (review-27 to review-33, codex and agy, each with a response). A previous design recommendation, design-bgk9-astra.md there, proposed linker-reported manifests (an lld option reporting every file read and every candidate found absent); the owner adopted it as the long-term fix, but it needs an lld fork change and is not built yet.

Constraints:

- Keys must be decided before the link runs (a lookup decides hit or miss first); a stale hit is never acceptable; a miss is acceptable.
- Links are the most expensive actions, and the whole-run fast path (BGS12) keeps no record for a build with any unkeyed action, so leaving links unkeyed makes every warm build slow; the owner wants ordinary links in this repository cached.
- Targets are Linux (lld, ELF) first; macOS (ld64 or Mach-O lld) and Windows also build.
- The toolchain lives in /nix/store and is covered by toolchain identity.

Please design the principled interim (and, if you see it, a path into the long-term manifests) so that soundness holds by construction rather than by enumerating attacks: what the key is, what is trusted and why, which links are admitted at all, how each admitted input's influence is bounded, and what is refused. Consider, among others: sandboxing or restricting the link's view of the filesystem (only declared inputs visible), forcing the linker's inputs to an explicit closed list (e.g. --no-dependent-libraries plus explicit resolution, -nostdlib plus explicit toolchain libs, a response file the graph writes), running the link and verifying what it read afterwards (and how that interacts with deciding the key first), and keying on the closure of declared search directories. For your recommendation give: the invariant, why it is sound, what it costs (hit rate, per-platform), how it fits the existing manifest machinery (BGK2/BGK3/BGK8, store manifests), a migration from the current code, and the tests that would show it. Reference code and lld/LDC sources by file and line.
