# Review of the hermetic-link design

An independent review of [the hermetic-link design](./design-bgk9-hermetic-astra.md) by a Claude subagent given only the design, its prompt and the code. It ran probes in a scratch directory and edited nothing in the repository.

## Verdict

Adopt, with the changes below. The core idea holds. A pinned-LDC link under `bwrap --unshare-all --tmpfs /`, with only the 372-path toolchain closure bind-mounted read-only, no `/proc` and no `/dev`, produced output byte-identical to the unrestricted link. A DMD link also ran without `/proc`. Namespace setup with 372 bind mounts took about 18 ms per link and used no disk. `nix-store -qR` took about 36 ms. Unprivileged user namespaces work on this host, including inside the `sparkles-agents.slice` scope.

## Majors

- **M1. The invariant cannot be met as written.**
  - Bind mounts keep each input's real mtime, inode and device, so observable metadata differs between runs.
  - The gcc wrapper needs `/dev/fd` for `@file` arguments (`utils.bash` line 146, a process substitution), and LDC writes a response file when the host's stack rlimit says the command line won't fit (`driver/args.cpp:115,144`).
  - Change: restate the invariant over path-named content and existence. Exclude timestamps, inode, device and ownership. Pin a pseudo-filesystem set: a fresh PID-namespace `/proc` and a minimal `/dev`. Make output independence from these part of the toolchain determinism assumption, and test it.
- **M2. The admitted Nix closures are undefined.** If the view depends on anything outside the key preimage, the proof fails.
  - Change: define the view as the closure of every `/nix/store/<hash>-…` string in the key preimage, plus the producer projections. Any absolute non-store, non-placeholder path in argv or the environment is refused, by a byte scan that needs no flag grammar.
  - The closure follows from the path names, so drop `admitted-store-closures` from the key and run `nix-store -qR` only on a miss.
- **M3. Coverage gets worse against the owner's constraint.**
  - macOS links are keyed today and would become unkeyed, losing link reuse and BGS12 on macOS CI.
  - The wasm packages link with LTO and `wasm-ld`, which the design excludes, though its own filesystem argument covers them.
  - Darwin needs a mechanism, `sandbox-exec` deny-by-default reads, or a stated exception that keeps the predictor there: the owner's choice.
- **M4. Hosts without unprivileged user namespaces become unkeyed.** That includes GitHub's Ubuntu 24.04 runners, which restrict them through AppArmor, and Docker's default seccomp profile, which blocks `CLONE_NEWUSER`.
  - Landlock is no substitute: `stat` and `access` aren't restricted.
  - Change: CI sets `kernel.apparmor_restrict_unprivileged_userns=0`. Availability is probed once per run and is part of the policy. A failed setup runs unrestricted and unkeyed, never failing the build.
- **M5. The proposed tests would not go red on an escape.**
  - Oracle 9's scratch library directories are refused under Profile 1.
  - "Agrees with a fresh link under the same policy" cannot see a leak common to both runs.
  - Add:
    - an in-view probe that asserts the root and `/nix/store` listings equal the computed closure, and that `/etc/ld-nix.so.preload`, `$HOME`, the host `/tmp` and inherited descriptors are absent;
    - a test that adds a new store path at an admitted symlink's or script's target;
    - an mtime-perturbation test;
    - a gate on the number of keyed links in `ci test`.
- **M6. The manifests transition is misplaced.** On Linux Profile 1 every visible input is immutable, so a manifest adds little there. Manifests pay off on Darwin and Windows, where the design has no view. Rewrite §10 around those platforms.

## Minors

- **m1.** Bind-mount each declared output file to pin its inode, then hash it through the mount, at `/in/<outputsDigest>`.
- **m2.** The working directory must be an empty virtual directory, never the worktree.
- **m3.** Virtual `/in/…` paths can reach RUNPATH through the wrapper. Document this, or refuse `-L$IN`.
- **m4.** The launcher closes inherited descriptors (`close_range`) and dies with its parent, or a PID namespace ends the tree.
- **m5.** `pkg-config` evidence is a planning fact, already in argv: it does not belong in the link key.
- **m6.** The coordination hazard the design flags is fixed at `a781f3aea`.
- **m7.** Store immutability is trusted, as BGT2 already trusts it. State this for single-user installs.

## Confirmed

- The ld-wrapper reads only its own `nix-support` files and listings of `-L` directories.
- Link environments are complete and clean under BGA4.
- Every external library in this repository's Linux recipes is a store path; only the bench recipes would be refused.
- A hit needs no namespace.
- The design's code citations hold.

## Not verified

- GitHub's Ubuntu 24.04 AppArmor setting and Docker's seccomp profile.
- Whether `ci test` includes the wasm legs.
- Large real links: GUI apps, sanitizer and coverage builds.
- Nested namespaces inside a Nix build sandbox.
- macOS `sandbox-exec`.
