## Recommendation

**Choose D — linker-reported input manifests, including negative search probes, with an unkeyed fallback when the linker cannot provide sufficient evidence.**

This is a strengthened version of B. I would implement it in the LLVM fork you already maintain, starting with ELF lld. I would retire `deplibs.d` as a source of cache-key correctness.

The important distinction is that the linker knows **both what it selected and what it tried before selecting it**. Its existing dependency-file option exports only part of that knowledge.

| Approach                         | Correctness                                        | Cache reuse                    | Maintenance                              |
| -------------------------------- | -------------------------------------------------- | ------------------------------ | ---------------------------------------- |
| A. Model the linker              | Depends on faithfully reproducing linker semantics | Good for supported forms       | High and recurring                       |
| B. Stock dependency output       | Unsound without additional search evidence         | High, including incorrect hits | Moderate                                 |
| C. Decline autolinking inputs    | Safe only if their presence is detected reliably   | Potentially poor               | Still requires format recognition        |
| **D. Complete linker manifests** | Sound with complete observations and stable inputs | High for supported toolchains  | Upfront linker work, simpler build graph |

## 1. Why I would stop extending the parser

The review history suggests a structural problem. Even a perfect ELF and archive parser would leave the build graph responsible for reproducing which inputs the linker processes.

There is another concrete case at `9102a1e74` worth adding to the review fixtures.

Suppose:

- The command line contains `-Llibs -lfoo`.
- `libs/libfoo.a` contains a member that satisfies an undefined symbol.
- That member contains `.deplibs` requesting `bar`.
- `libs/libbar.a` changes between builds.

The graph reads dependent-library names from direct object and archive arguments, but a library discovered through `-lfoo` receives a format check and a digest. Its members' dependent libraries are not recursively discovered.

See [execute.d:5019–5124](libs/build-graph/src/sparkles/build_graph/execute.d#L5019) and [execute.d:5174–5208](libs/build-graph/src/sparkles/build_graph/execute.d#L5174).

Meanwhile, lld creates lazy archive members, extracts them as required, and processes their dependent libraries when parsing them.

The following LLVM references are relative to `/home/zlx/code/repos/cpp/llvm-project`, revision `98f448db17118`. The checkout is sparse, so I inspected the locally available Git objects.

| LLVM source                              | Relevant behavior                                                                                  |
| ---------------------------------------- | -------------------------------------------------------------------------------------------------- |
| `lld/ELF/Driver.cpp:2160–2174`           | Constructs lazy archive members, including bitcode members.                                        |
| `lld/ELF/Symbols.cpp:282–286`            | Extraction makes a lazy member non-lazy and parses it.                                             |
| `lld/ELF/InputFiles.cpp:628–640,680–697` | Parsing processes `SHT_LLVM_DEPENDENT_LIBRARIES`.                                                  |
| `lld/ELF/InputFiles.cpp:419–433`         | Tries a library basename, the exact specifier in search directories, then the specifier as a path. |
| `lld/ELF/InputFiles.cpp:1984–1985`       | Bitcode supplies dependent libraries through its own metadata.                                     |

Extending A would eventually require modelling recursive discovery, archive extraction, symbol resolution and linker state. Conservatively reading every member would avoid some of that complexity, at the price of dependencies on libraries the linker never requested.

That is a poor division of responsibility between the build graph and the linker.

## 2. Why stock B is insufficient

Consider this ordinary link:

```text
-Learly -Llate -lfoo
```

Initially, only `late/libfoo.a` exists.

The dependency file records `late/libfoo.a`. Now create `early/libfoo.a`, changing no previously recorded file.

Every recorded digest still matches. A fresh link selects the new archive. A cache lookup based on the dependency file alone serves the wrong executable.

This is precisely the case BGK9 was written to prevent.

### What ELF lld actually provides

| Option                     | What it provides                                         | Local LLVM reference                                 |
| -------------------------- | -------------------------------------------------------- | ---------------------------------------------------- |
| `--dependency-file=<path>` | Make-compatible input dependencies                       | `lld/ELF/Options.td:180–181`, `Driver.cpp:2592–2660` |
| `--trace`                  | Names of processed input files                           | `lld/ELF/Options.td:508`, `InputFiles.cpp:304–320`   |
| `-Map=<path>`              | Output sections, contributing input sections and symbols | `lld/ELF/MapFile.cpp:9–19`                           |
| `--no-dependent-libraries` | Disables processing dependent-library specifiers         | `lld/ELF/Options.td:122–124`                         |

The decisive implementation detail is `lld/ELF/InputFiles.cpp:247–255`. `readFile` inserts the path into `ctx.arg.dependencyFiles` just before opening it. The dependency writer subsequently enumerates that collection at `Driver.cpp:2648–2659`.

The unsuccessful search candidates are missing.

There are two further limitations:

- The writer performs lexical path normalization, including removal of `..`, at `Driver.cpp:2629–2633`. That can lose information BGK1 explicitly preserves when symlinks are involved.
- Thin archive members are obtained through `Archive::Child::getMemoryBufferRef()` at `Driver.cpp:197–215`. Instrumenting `readFile` alone does not establish coverage of those external reads.

I would keep `--dependency-file` useful as a development cross-check. I would not make it the authority for cache reuse.

## 3. The proposed design

### Give the linker a dependency-reporting contract

Add an opt-in extension to the fork, provisionally named `--sparkles-link-manifest=<path>`. This is a proposed option, not an existing lld flag.

Have it report four kinds of evidence:

| Evidence               | Contents                                                                            |
| ---------------------- | ----------------------------------------------------------------------------------- |
| File read              | Logical path, resolved path and digest of the bytes consumed                        |
| Failed candidate       | Exact path tested and found absent                                                  |
| Filesystem observation | Relevant directory existence, symlink resolution or other selection-affecting facts |
| Completion             | Protocol version, capability set, complete/incomplete status and integrity check    |

Record observations at the linker's actual search and input-reading operations. This covers explicit libraries, autolinking, extracted archive members and recursively discovered libraries through the same mechanism.

For example, the manifest might represent the following:

```text
absent  early/libfoo.so
absent  early/libfoo.a
absent  late/libfoo.so
file    late/libfoo.a       <digest>
absent  early/libbar.so
file    early/libbar.a      <digest>
complete
```

The actual encoding should be length-delimited or equivalently unambiguous. Arbitrary filename bytes must survive serialization.

I would initially instrument a deliberately bounded set of linker features. An unsupported operation, such as an uninstrumented external thin-archive read, marks the report incomplete. That link executes normally and publishes nothing.

This mirrors the repository's existing decision to extend LDC for complete dependency output in [BGK2](docs/specs/build-primitives/build-graph/SPEC.md#L922).

### Use the existing two-stage lookup

There is one specification change I would make explicitly. BGK9 currently puts resolved libraries in the **declared key**. Move those observations into a link's **input manifest**, retaining the search configuration in the declared key.

```text
D = hash(
    action kind,
    normalized argv,
    declared environment,
    toolchain identity,
    producer output digests,
    explicit input digests,
    pkg-config evidence,
    link-manifest protocol version
)

R = hash(D, canonical link manifest)
```

`D` is the declared key. `R` is the result key.

The execution sequence becomes:

1. Compute `D` before running the linker.
2. Retrieve the bounded manifest list for `D`.
3. Check each candidate manifest against the current filesystem, most recently used first.
4. For a matching manifest, compute `R` and perform the ordinary store lookup.
5. On a miss, run the link once, collect its manifest, validate it and publish under its resulting `R`.

**No linker invocation is needed to decide a hit.** The cold link discovers the manifest that subsequent lookups can validate, exactly as a compile does.

If the terminology of BGK9 must remain unchanged, an equivalent design can call `D` a preliminary lookup key and `R` the complete link key. I prefer aligning the specification with BGK3's existing vocabulary.

### What changes in the store

Most of the required machinery already exists.

| Existing implementation                                                                           | Proposed use                                                                               |
| ------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------ |
| [store.d:597–628](libs/store/src/sparkles/store/store.d#L597) — `Manifest`                        | Reuse `files` and `absent`. Extend it for resolved-path and other filesystem observations. |
| [store.d:1104–1112](libs/store/src/sparkles/store/store.d#L1104) — `resultKey`                    | Reuse the declared-key-plus-manifest construction with versioned link extraction.          |
| [execute.d:4272–4278](libs/build-graph/src/sparkles/build_graph/execute.d#L4272) — `withManifest` | Admit link actions with a supported reporting contract.                                    |
| [execute.d:5474–5508](libs/build-graph/src/sparkles/build_graph/execute.d#L5474) — lookup         | Use the existing BGK3 manifest selection and result lookup.                                |
| [execute.d:5615–5649](libs/build-graph/src/sparkles/build_graph/execute.d#L5615) — `holds`        | Validate file digests and absent candidates, plus the new path observations.               |
| [execute.d:3812–3845](libs/build-graph/src/sparkles/build_graph/execute.d#L3812) — publication    | Dispatch to a link-specific manifest reader and validator.                                 |

The existing bound of 16 manifests per declared key is appropriate. Two worktrees with different versions of a mutable library can retain independently reusable results under the same declaration.

There is a particularly valuable consequence for BGS5. **An evicted producer needs only its output digest to participate in a link lookup.** The link manifest already describes what that particular object caused the linker to resolve. If the link hits, nobody needs the object bytes or its extracted library names.

Keep the existing producer-settlement checks at [execute.d:3306–3323](libs/build-graph/src/sparkles/build_graph/execute.d#L3306). A producer remade with different bytes still invalidates the pending lookup.

### BGK8, BGS8 and the fast path

**BGK8.** Extend the declared-read policy to link actions. Permitted inputs include producer outputs, explicit recipe inputs, declared library and framework roots, configured SDK roots and the toolchain. A positive read outside that set is a hidden dependency. Report it and refuse publication, with the corresponding contract failure once the policy is enforced. An absent probe outside a root is a separate matter and can still be recorded.

**BGS8.** The current miss classifications fit naturally:

- `declared` when arguments, producer digests or toolchain change.
- `manifest` when `early/libfoo.a appeared`, `late/libfoo.a changed` or a library symlink resolves elsewhere.
- `evicted`, `unavailable` and `producer-changed` retain their existing meanings.

The explanation code already handles the first two ordinary manifest differences at [execute.d:4865–4900](libs/build-graph/src/sparkles/build_graph/execute.d#L4865).

**BGS12.** Initially decline whole-run recording wherever a new link observation cannot be represented faithfully. In particular, preserve the current refusal for symlink-dependent resolutions. Later extend the fast-path facts to cover those observations.

## 4. Platform support

### Linux — implement first

This is the best initial target. Sparkles already provides its own LLVM linkers, and [nix/d-toolchain.nix:188–209](nix/d-toolchain.nix#L188) explicitly selects the fork's lld and the Linux bintools wrapper.

Instrument these boundaries:

- The search helpers `searchLibraryBaseName`, `findFromSearchPaths` and `searchLibrary`, declared in `lld/ELF/Driver.h:39–42`.
- The direct-path fallback in `InputFiles.cpp:427`.
- Successful file consumption in `InputFiles.cpp:247–262`.
- Archive member access in `Driver.cpp:197–215`.
- Other input mechanisms as they are admitted to the supported feature set.

Coverage must include the compiler driver and wrapper's mutable search decisions too. An lld report cannot describe an alternative input that the driver selected before lld started. Keep those decisions covered by the declared key, immutable toolchain identity or separate observations.

For experimentation, LDC can pass the existing ELF option as `-L--dependency-file=<path>`. Its forwarding logic is in `/home/zlx/code/repos/mine/ldc-sparkles/driver/linker-gcc.cpp:665–693`.

### macOS — investigate `-dependency_info` before adding anything

Darwin already has a much closer interface:

```text
-dependency_info <path>
```

The local LLVM clone's `lld/MachO/Options.td:230–233` identifies its compatibility option table as compiled from Apple's ld manual and cross-checked against ld64 source. Lines 723–726 define `-dependency_info`. Lines 326–338 cover sysroots, framework search and the two library search modes.

LLVM's implementation of this interface is particularly instructive:

| Record         | Opcode |
| -------------- | -----: |
| Linker version | `0x00` |
| Input          | `0x10` |
| Not found      | `0x11` |
| Output         | `0x40` |

See `lld/MachO/Driver.h:104–113` and `DriverUtils.cpp:404–430`. Records consist of an opcode and a NUL-terminated string.

`DriverUtils.cpp:198–218,326–343` records failed library candidates. `lld/test/MachO/dependency-info.s:10–24` exercises both inputs and missing files.

This makes Darwin a promising candidate for a native manifest adapter. There are still coverage questions. For example, LLVM's Mach-O driver filters nonexistent search directories at `Driver.cpp:157–177`, and the dependency output includes archive member names as well as archive paths.

**I could verify the LLVM implementation and compatibility option table locally, but did not find Apple's own ld64 source checkout.** I would require conformance tests against the actual Apple linker versions before trusting their reports. LLVM's implementation alone cannot establish Apple's coverage.

Keep native ld64 as the default. Where its report is insufficient, use a conservative bound on mutable search roots or leave the link unkeyed.

### Windows — extend lld-link separately

COFF has a different autolinking mechanism. Its `.drectve` processing handles `/DEFAULTLIB:` in `lld/COFF/Driver.cpp:645–648`. Library resolution and suppression occur at lines 709–733 and 772–801.

The search includes the current directory, `/LIBPATH:`, compiler runtime paths and potentially the `LIB` environment and discovered SDK paths. See `Driver.cpp:1788–1806,964–973`.

The available diagnostic options include:

- `/linkreprofullpathrsp:<directory>` — full-path response file.
- `/linkrepro:<directory>` and `/reproduce:<filename>` — reproduction archives.
- `/verbose`, `/map`, `/lldmap` and `/print-search-paths`.

See `lld/COFF/Options.td:74–83,175–184,376–381` and `Driver.cpp:2470–2482`.

None provides the complete negative-probe contract required here. I would implement the same reporting protocol in the COFF driver, sharing serialization and validation with ELF while instrumenting COFF's own resolution routines.

Windows deserves actual support eventually. The repository already contains `pragma(lib)` for `ntdll`, `ws2_32`, `advapi32` and other system libraries. A blanket C policy could affect a substantial fraction of Windows links.

## 5. Costs and new failure modes

### Performance

The expected warm lookup cost is approximately:

```text
O(mutable files consumed + mutable candidate probes)
```

BGK2's per-run digest and directory-listing caches should make repeated searches inexpensive. Immutable Nix toolchain inputs require no repeated content hashing.

The proposed approach also removes some existing work:

- Parsing every produced object and archive for dependent-library names.
- Storing those names in producer results and digest records.
- Accounting for unused archive members' library requests.
- Repeating the graph's library-resolution simulation.

The cold link acquires reporting overhead, particularly if it hashes large mutable inputs. Existing producer digests should be used for known immutable producer outputs.

I would expect good Linux hit rates once coverage is complete, but would measure them before making a numerical claim.

### Correctness risks

| Failure mode                                                  | Required response                                                                                          |
| ------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| Linker omits a search or read mechanism                       | Versioned capability contract. Unsupported mechanisms force incomplete reporting.                          |
| A dependency report is truncated, missing or malformed        | Never publish from it. Require a fresh per-action report with a completion marker and integrity check.     |
| A library changes while linking                               | Hash the bytes actually consumed or use a snapshot. Apply a BGK7-style stability check before publication. |
| A symlink changes target without changing the resulting bytes | Record and validate the logical path and resolved target separately.                                       |
| An existence check fails due to permissions or I/O errors     | Treat it as unknown, never as evidence of absence.                                                         |
| A linker failure occurs before reporting finishes             | Do not cache that failure unless its input evidence is complete.                                           |
| Concurrent publications find different library states         | Different manifests produce different result keys. Retain the normal BGS3 publication and lease protocol.  |
| An older reporting implementation omitted dependencies        | Change the extraction or format version so old evidence cannot authorize a hit.                            |

The input-stability issue deserves particular attention. Hashing a library after the link can associate an old executable with new library bytes. Even hashing an mmap-backed buffer requires stability while the linker consumes it. For the strongest guarantee, use a snapshot of mutable inputs or a stable private copy shared by hashing and linking. BGK7 already documents the residual limitations of timestamp-based checks.

## 6. Migration path

I would implement this in five increments.

### Phase 1 — Contain the current risk

Keep the conservative refusals introduced through review 30. Stop treating unfamiliar object formats as proven empty.

Add integration fixtures for recursive autolinking through a resolved archive, alongside the exact-name and direct-path cases. Do not spend another round implementing general object-format support in D.

### Phase 2 — Introduce link manifests

Extend the store manifest representation and the executor's manifest dispatch.

Keep `librarySearch` temporarily as a comparison mechanism. Teach `ci cache explain` to describe link-manifest differences.

Update BGK9 and the relevant BGS5/BGS12 wording. The current [Oracle 9](apps/ci/tools/graph-oracles.d#L2790) explicitly expects a library appearing earlier on `-L` to change the **declared** key. Under this design, it should expect the declared key to remain stable, the result key to change and only the link to execute.

### Phase 3 — Implement ELF reporting in the fork

Run it initially in parallel with the existing evidence collection on links that actually execute. Compare against fresh links and deliberately mutated fixtures.

The acceptance suite should include:

- Earlier library creation and selected library replacement.
- Exact filenames and path-valued `.deplibs` entries.
- Static and dynamic search modes, including the same name requested in different modes.
- Extracted and unused archive members.
- Recursively discovered libraries.
- Bitcode, thin archives and linker scripts, each either covered or explicitly refused.
- Symlink retargeting and previously nonexistent search directories.
- Digest-only producers, concurrent remakes and publication adoption.
- Failed links followed by creation of the missing dependency.
- Cross-worktree reuse and upgrades from old records.

Every supported scenario should compare the cached execution with a fresh link.

### Phase 4 — Cut over with a format boundary

The current store is at layout 9 and record format 9, with fast-record format 9. See [store.d:119–158](libs/store/src/sparkles/store/store.d#L119) and [fast_path.d:25–31](libs/build-graph/src/sparkles/build_graph/fast_path.d#L25).

Use a new layout if extending the manifest-list grammar, as BGS10 requires for incompatible list readers. Advance the relevant key, record and fast-path versions together.

Then remove the producer `libraries` metadata, `librariesKnown`, `noteLibraries`, the dependent-library map and the object parser from authoritative cache decisions.

### Phase 5 — Bring up Darwin and COFF

Validate native Darwin dependency output against the same behavioral contract. Add the COFF reporting implementation to the fork.

For unsupported toolchains, a useful intermediate fallback is a BGK6-style digest of the **entire bounded mutable search space**, provided every possible read and search can be confined to that space. Hashing only explicit `-L` directories is insufficient because dependent-library specifiers can name paths directly.

Where no complete bound exists, run unkeyed.

---

**My design decision would be to make the linker responsible for reporting resolution, the build graph responsible for validating observations, and the store responsible for retaining and selecting manifests.**

That gives BGK9 the same architectural foundation as BGK2. It also makes future linker changes primarily the responsibility of the component that implements those semantics, while preserving the valuable property that a cache hit requires no link execution.

This assessment is based on static inspection of the specified checkout and local clones. I made no edits, ran no builds and used no web search.
