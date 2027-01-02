# BGK9 interim design — cache links over a closed filesystem

**I recommend making the filesystem visible to a cacheable link a function of its key.** Start with Linux, the pinned LDC toolchain, and ELF lld. Preserve the existing driver invocation and ordinary library-resolution semantics within that filesystem.

This removes the requirement for Sparkles to understand object formats, archive extraction, linker scripts, dependent-library metadata, or the complete linker argument language.

There is one important qualification. This design defines a hermetic link as the build graph's execution semantics. It cannot promise equivalence to an unrestricted invocation that can discover undeclared files anywhere on the host. If that equivalence is required, I would retain unkeyed execution for those links until complete observation is available.

I inspected `cef7c34bbbceb732ea3795af172ff8a8ddcb4daf` and the local clones. I made no edits, ran no builds and used no web search.

## 1. Why the current approach keeps failing

The review history is evidence of a structural problem.

| Review | What the graph had to learn                                                      |
| ------ | -------------------------------------------------------------------------------- |
| 27–28  | Unknown and partially read library names must invalidate the key                 |
| 29     | ELF extended numbering, compression and archive dialects                         |
| 30     | lld's dependent-library resolution and recursive discovery                       |
| 31     | Searched objects, extracted members and linker state                             |
| 32     | Flag admission and versioning of previously extracted information                |
| 33     | Driver forwarding, path semantics, store scripts and symlinks, Darwin resolution |

The underlying issue is that the graph is implementing a second, incomplete linker to decide whether it can avoid invoking the first.

The following source references use these local revisions.

| Source                                   | Revision        |
| ---------------------------------------- | --------------- |
| `/home/zlx/code/repos/cpp/llvm-project`  | `98f448db17118` |
| `/home/zlx/code/repos/mine/ldc-sparkles` | `f3093152b63e`  |
| `/home/zlx/code/repos/nix/nixpkgs`       | `b23987819326`  |

In particular:

- LDC embeds dependent-library names in ELF and linker options in Mach-O and COFF. See `gen/declarations.cpp:440–512` and `driver/codegenerator.cpp:102–107`.
- LDC adds runtime directories and libraries, combines linker and C-driver switches in their original relative order, and delegates to another executable. See `driver/linker-gcc.cpp:584–617,665–699,843–861`.
- lld interprets an unrecognised input as a linker script, constructs lazy archive members and parses them on extraction. See `lld/ELF/Driver.cpp:232–255,2160–2174` and `lld/ELF/Symbols.cpp:282–286`.
- A dependent-library specifier can resolve through a basename search, an exact filename search or a direct filesystem path. Both ELF sections and LLVM bitcode can supply one. See `lld/ELF/InputFiles.cpp:419–433,680–697,1984–1985`.
- Thin archive members are opened separately by LLVM's archive implementation. See `llvm/lib/Object/Archive.cpp:721–740`.

Consequently, even complete parsing of every direct object is insufficient. Some of the inputs that determine which other inputs are read are themselves discovered during linking.

There is also a dependency **outside lld** that matters for both the interim and long-term designs. The Nix bintools wrapper examines directories and matches library filenames to construct RUNPATH entries. See the local nixpkgs `pkgs/build-support/bintools-wrapper/ld-wrapper.sh:203–238` and Sparkles' `nix/d-toolchain.nix:188–201`. A complete lld report alone would not establish completeness for that wrapper.

## 2. The invariant

Let:

- \(A\) be the complete invocation, including environment, working directory and target.
- \(T\) be the immutable toolchain closure and its identity.
- \(V\) be a description of the filesystem presented to the action.
- \(P\) be the versioned execution and isolation policy.

Define the interim key as:

\[
K = H(\text{link-format}, A, T, V, P)
\]

The required invariant is:

> For two admitted link executions with the same key, every filesystem observation available to the link and its descendants has the same answer, except for observations of their own private, initially empty working state.

This includes successful opens, unsuccessful searches, directory listings, symbolic-link resolution, and observable file metadata.

The second part of the contract is that the supported toolchain produces interchangeable results given those inputs and private working state.

The first part is the build system's responsibility. The second is a toolchain determinism assumption, subject to BGS9 testing.

This is a conservative implementation of the repository's existing invariant that an action is a pure function of its key, in `docs/specs/build-primitives/build-graph/SPEC.md:79–110`.

### Why this is sound

Suppose an lld invocation processes an archive member that Sparkles has never recognised and encounters a library name encoded in a previously unsupported section.

It can search for that name however it likes.

- If it finds a file, that file belongs to the keyed view.
- If it finds nothing, the absence follows from the same view.
- If it follows a symlink, the symlink and its reachable destination are part of that view.
- If it processes another script, the same argument applies recursively.

An earlier candidate cannot appear without changing the view. A file outside the view cannot become visible because somebody created it on the host.

Thus the proof does not depend on enumerating the mechanisms by which lld discovers inputs.

## 3. Admission policy

I would implement two Linux profiles, with the first as the initial delivery.

| Input                                                  | Profile 1 — ordinary Nix links          | Profile 2 — declared mutable libraries  |
| ------------------------------------------------------ | --------------------------------------- | --------------------------------------- |
| Compiler, configuration, C driver, linker and wrappers | Pinned Nix closure                      | Same                                    |
| Compiler runtimes, startup files, libc                 | Pinned Nix closure                      | Same                                    |
| Objects and archives from graph producers              | Verified immutable outputs              | Same                                    |
| External Nix libraries                                 | Explicitly admitted Nix output closures | Same                                    |
| Worktree library directories                           | Refused                                 | Complete snapshots                      |
| Other mutable directories                              | Refused                                 | Only explicitly declared snapshot roots |
| Undeclared host files                                  | Invisible                               | Invisible                               |

### Profile 1

This is the useful small case.

Admit the ordinary, graph-generated Linux link of an executable or shared library using the pinned toolchain when all its declared file operands and library directories can be supplied from:

1. The toolchain closure.
2. Additional explicitly named Nix output closures.
3. Its graph producers' outputs.

That includes normal `-l` searches, `pragma(lib)`, shared Phobos, static archives, the repository's usual `--export-dynamic` and `--wrap` options, and Nix linker scripts.

The existing lowering is already a reasonable starting point. See:

- `libs/build-graph/src/sparkles/build_graph/actions.d:985–1053`, `linkArgv`.
- `apps/ci/src/graph_driver.d:4134–4169`, particularly `LIBRARY_PATH` and `NIX_LDFLAGS`.
- `libs/base/dub.sdl:75–105` and `apps/ci/dub.sdl:93–120` for typical Linux configurations.

I would establish the eligible invocation from typed plan fields and graph-generated options. Arbitrary recipe-supplied driver replacements, executable extensions, unknown process-producing options, arbitrary response files and unclassified filesystem roots initially go through the unsupported path.

This admission policy controls which execution contracts Sparkles promises to support. **Its completeness is not what proves filesystem soundness.** An overlooked filename-bearing option still cannot read outside the keyed view.

I would initially exclude LTO, plugins, unusual profile instrumentation and cross-toolchain invocations until their determinism, output contract and required runtime facilities are established. The filesystem argument itself works for them.

### Profile 2

Admit a declared worktree library directory by snapshotting its entire tree, including entries whose filenames do not resemble libraries.

This supports, for example:

```text
-Learly -Llate -lfoo
```

Both directories enter the key, even when `early` is empty. Creating `early/libfoo.so`, replacing `late/libfoo.a`, changing a script included by either, or changing the kind of an entry changes the snapshot.

I would initially refuse mutable-root symlinks, special files, inaccessible entries, ambiguous overlapping mappings, and roots that escape their declared ownership. Supporting symlinks later requires preserving their targets and bounding resolution within the admitted view.

An absent declared directory is representable as an explicit absent root, provided the absence is established reliably. An I/O error is never evidence of absence.

### Unsupported profiles

Execute unrestricted and unkeyed when the request is outside the supported profiles. Perform no cache lookup, publication, failure reuse or whole-run reuse for that link.

Keep the reason available to `ci cache explain`.

## 4. Constructing the view

On Linux I would use a separate mount namespace with a new filesystem root, constructed by a small, versioned launcher.

A schematic view:

```text
/
├── nix/store/
│   ├── <compiler closure>
│   ├── <C driver and linker closure>
│   └── <declared external library closures>
├── work/
│   └── <declared mutable snapshots, if admitted>
├── inputs/
│   ├── 0/main.o
│   ├── 1/libbase.a
│   └── 2/libwired.a
├── output/               private, initially empty
├── tmp/                  private, initially empty
└── dev/null              controlled implementation
```

The precise mount layout is part of \(P\).

The launcher must establish the view **before starting LDC**. Every descendant inherits it.

Required properties include:

- Read-only input mounts.
- A disconnected old root and no inherited directory descriptors reaching the host.
- No host worktree, host `/tmp`, general `/dev`, host `/proc`, host `/sys` or general `/nix/store` mount.
- No network or ambient service endpoints.
- Only private output and temporary directories writable.
- Fixed, keyed locations for the working directory and all inputs.
- A complete explicit environment under BGA4.
- No ability for descendants to add host mounts or otherwise expand the view.

Any additional facility the toolchain needs must receive an explicit contract. For example, LDC obtains its executable path through LLVM's `getMainExecutable` in `driver/exe_path.cpp:22–31`. LLVM has a fallback when `/proc/self/exe` is unavailable at `llvm/lib/Support/Unix/Path.inc:245–278`. I would test that fallback with the actual pinned wrappers before deciding that a proc filesystem is necessary.

The existing `apps/ci/tools/confine.d:1–15,99–114` is useful precedent for a launcher, but explicitly leaves reads unrestricted. Its existing Landlock policy does not supply this invariant. In particular, a write restriction does not establish that existence and directory queries are independent of the host.

### Nix is an immutable component, not a pathname test

The initial root must contain exactly the admitted store outputs and their requisite closures.

Sparkles already has a closure query in `apps/ci/src/graph_driver.d:3374–3385` and toolchain identity machinery in `graph_driver.d:3096–3150`. Reuse that machinery, retaining the actual closure membership needed by the launcher.

For the additional store inputs:

- Resolve them through trusted Nix store metadata.
- Include the admitted output identities and mapping in the key.
- Ensure the closure is realised and held against collection through execution.
- Preserve the original absolute store paths inside the namespace.

Trust Nix's immutability and closure identities under BGK2 and BGT2. Do not trust a string prefix, a lexical normalization, or an arbitrary symlink whose target happens to begin with `/nix/store/`.

A symlink from a store output to `/tmp/libfoo.a` reaches the private view's `/tmp`. It cannot reach the host's file. A store script containing `GROUP(... -lmd)` is free to perform the search, whose result is determined by the view.

This removes the assumption currently documented in `SPEC.md:1194–1196` and implemented around `execute.d:5413–5428` that a Nix-store script names only store paths.

### Why mounting the whole store is insufficient

The contents of an individual immutable output are fixed. The set of outputs installed under `/nix/store` changes continuously.

Mounting the whole store would expose mutable membership, additional paths discoverable through scripts and symlinks, and potentially observable directory listings.

A keyed list of admitted closures avoids that dependency.

## 5. Exact key construction

Use the existing declared-key infrastructure, with a new link-specific domain and policy version.

Conceptually:

```text
link-key-v1
    execution-policy-version
    launcher-identity
    target-and-abi
    toolchain-identity
    ordered-effective-argv
    explicit-environment
    virtual-working-directory
    output-contract
    ordered-input-mappings
    admitted-store-closures
    mutable-root-snapshots
    pkg-config-evidence
```

Use unambiguous length-framed or otherwise injective serialization. Preserve the argument ordering, repeated options and path spellings the action actually receives.

The mappings should identify:

| Entry                  | Key contribution                                                 |
| ---------------------- | ---------------------------------------------------------------- |
| Producer output        | Virtual path, byte digest, size and relevant mode                |
| Immutable store output | Original absolute path and trusted closure identity              |
| Mutable regular file   | Virtual path, bytes and relevant normalized metadata             |
| Directory              | Virtual path and complete child-name/kind mapping                |
| Supported symlink      | Virtual path and exact link text, with bounded target resolution |
| Absent root            | Virtual path and absence                                         |
| Private scratch        | Fixed initial-state policy                                       |

For mutable trees, a recursive Merkle digest is a convenient implementation. Empty directories, entry kinds and their names matter. Hashing only the contents of regular files loses search information.

For producer outputs, the existing `ResultRecord.outputsDigest` already covers path, digest, size and executable bit in `libs/store/src/sparkles/store/store.d:735–745`. It is suitable when the mounted projection is exactly the recorded output set and the remaining metadata is normalized.

The graph should use fixed virtual input names, for example by argument position and declared output path. It must not expose arbitrary run-directory names or producer siblings. An output can depend on the pathname through which an object or library was presented.

In particular, review the existing `$IN` normalization in `execute.d:4657–4709` when constructing virtual paths. Equal content digests do not justify substituting different observable pathnames.

### Mutable input stability

Content hashing followed by a read-only bind mount of the original mutable directory is insufficient. Another process can still change its contents.

Use the BGS11 approach:

1. Ingest mutable contents into private immutable storage while hashing.
2. Construct the namespace from those exact contents.
3. Execute only against that snapshot.

See `SPEC.md:1867–1877`.

Reflinks or another storage snapshot facility can reduce copying where they provide genuine isolation. Plain hard links to mutable files do not.

For mutable directories, the simplest strong implementation is a complete private tree snapshot. I would avoid claiming a coherent instant across an actively changing host tree unless the underlying snapshot facility actually provides one. The key must describe exactly the captured view.

## 6. Lookup and publication

The interim design meets the strict pre-execution key requirement directly.

```text
prepare action and immutable input description
    |
    +-- unsupported --> execute unkeyed
    |
compute K
    |
lookup K
    |
    +-- hit --> validate and serve
    |
    +-- miss
          |
          materialize missing producer outputs
          verify materialized inputs against K
          construct the exact keyed view
          execute inside that view
          validate outputs and execution
          publish under K
```

There is no discovery link on the hit path. There is no need to run LDC or lld to find the key.

For Profile 1, the existence of trusted producer records and installed immutable closures is sufficient to compute the key. Neither the object files nor the namespace need to be materialized on a hit.

### Digest-only producers

This is especially important for Sparkles.

The cache can use the producer digest record to decide whether a link result exists before recreating an evicted archive. On a miss, the recreated archive must match the identity used to build the link key.

The current execution flow is already approximately in the right order:

- `execute.d:3232–3255` constructs the declared key.
- `execute.d:3282–3287` performs lookup.
- `execute.d:3475–3497` admits execution and materializes inputs.

There is a relevant correctness hazard at this checkout. `coordination.d:142–150` compares `effective` with `served` after calling `setDigest`, while `execute.d:4217–4237` can remove the settled digest during that call.

The new link path must require a **positive verification that every settled producer still has the identity used in the key**. Missing identity is a mismatch. Propagate it through concurrent waiters and nested remakes.

This should be fixed independently of BGK9. Otherwise even a perfect link input model can publish under an obsolete producer digest.

### Failure handling

Initially, I would publish successful links only, with the corresponding explicit amendment to BGA9.

Never publish after a launcher setup failure, incomplete input snapshot, failed verification, resource failure, missing output, or incomplete diagnostic capture.

A deterministic failed link in a successfully established closed view can eventually be cached under the same key, subject to the existing BGA9 conditions at `SPEC.md:708–743`.

Never retry a failed hermetic link unrestricted and publish the unrestricted result under the hermetic key.

## 7. The semantic boundary

This is the largest design decision.

Suppose a recipe supplies an archive with a dependent-library reference to `/opt/vendor/libfoo.a`, without declaring that path.

The unrestricted invocation might find it. The closed invocation cannot.

There is an even subtler case. An undeclared earlier candidate might be invisible, allowing a later declared library to satisfy the search successfully. The resulting executable can differ without producing an error.

A successful sandboxed link therefore **does not prove equivalence to an unrestricted link**.

I would make this explicit in the specification:

- A graph-managed, hermetic link resolves libraries in its declared view.
- Requests that require ambient host resolution use the unkeyed compatibility path.
- The view is used on every actual execution of that admitted action, including cache-disabled and determinism-check runs.
- The transition of ordinary repository links to the hermetic contract is gated by differential tests against existing builds.

The last point is a compatibility check. It is not the soundness proof.

If preserving unrestricted host resolution for all possible inputs is a non-negotiable requirement, this particular interim solution cannot establish it. Complete observation of the original execution environment would then be necessary.

## 8. Comparison with the alternatives

| Approach                                    | Soundness condition                                                             | Assessment                                  |
| ------------------------------------------- | ------------------------------------------------------------------------------- | ------------------------------------------- |
| Continue predicting lld                     | Complete model of all resolution mechanisms                                     | Poor interim investment                     |
| Disable dependent libraries                 | Every remaining input route bounded, autolinking semantics deliberately changed | Useful for a new restricted link mode       |
| Explicit absolute libraries and `-nostdlib` | Complete runtime specification and bounded transitive reads                     | Substantial compatibility work              |
| Graph-generated response file               | All reads induced by its contents otherwise bounded                             | Useful transport mechanism                  |
| Verify reads after execution                | Complete observations, including negatives, revalidated before future hits      | Good eventual architecture                  |
| Hash declared directories                   | Every mutable observation confined to those directories                         | Sound when paired with enforced confinement |
| Closed filesystem with complete input key   | Enforced view and deterministic toolchain                                       | **Recommended interim**                     |

### Explicit resolution and `--no-dependent-libraries`

lld's option is genuine. See `lld/ELF/Options.td:122–124` and `InputFiles.cpp:419–422`.

Disabling the mechanism removes one source of implicit reads. It also removes a language feature the compilation pipeline currently relies on. Restoring it by extracting and adding names explicitly returns Sparkles to interpreting embedded metadata, including archive members whose extraction depends on symbol resolution.

Likewise, replacing every `-l` with an absolute path can affect archive selection, library naming, driver treatment and runtime search paths. `-nostdlib` makes Sparkles responsible for startup files, runtime libraries and target-specific ordering.

A response file only serializes arguments. lld expands it before interpreting the resulting options in `lld/ELF/DriverUtils.cpp:102–111`.

These techniques can simplify a deliberately different restricted linker interface. They do not independently close the filesystem.

### Post-execution verification

A post-execution verifier can decide whether a newly executed action is publishable. It cannot establish that an existing result is safe to return unless the existing result already carries sufficient evidence, checked against the current environment.

For example, consider:

```text
-Learly -Llate -lfoo
```

The first invocation selects `late/libfoo.a`. A report of successful reads contains that archive. Creating `early/libfoo.a` changes a subsequent link while every recorded byte digest still matches.

Stock ELF lld's dependency file does not solve this. The search uses `fs::exists` at `lld/ELF/DriverUtils.cpp:206–249`. The regular read path inserts into `dependencyFiles` at `InputFiles.cpp:247–251`, and `Driver.cpp:2648–2659` emits that collection.

A complete syscall-observation system could in principle supply stronger evidence. It would have to cover descendants, lookups, failures, listings, aliases, metadata and concurrent changes. I would not introduce such a second observation implementation as an interim project while also planning a linker fork.

## 9. Integration with BGK2, BGK3, BGK8 and BGS12

### Interim store representation

Use the declared key itself as the result key.

This already exists for actions without compiler manifests in `execute.d:3899–3902,5699–5700`.

The input-view description is a conservative manifest in the conceptual sense, but it does not need to use the store's existing compile-manifest grammar. Store its digest in the declared preimage and retain enough component information for explanations.

Keep `pkg-config` planning evidence independently. A hermetic execution does not correct a stale plan that supplied the wrong flags. The relevant existing code is `actions.d:349–351` and `execute.d:4842–4855`.

### BGK8

Extend the notion of declared read roots to links.

For the initial link profile these are the declared producer files, toolchain closure and additional admitted Nix closures. Profile 2 adds explicitly declared snapshot roots.

The namespace enforces their visibility. Sparkles' own snapshotting and validation operations should use the capability VFS, as required by `SPEC.md:2666–2706`.

BGK8 currently concerns compile manifests, with an explicit failure for undeclared reads at `SPEC.md:1125–1142`. Enforcing invisibility alone cannot report every attempted undeclared lookup. If the owner also wants a diagnostic for such attempts, that requires separate observation support.

### BGS12

The ordinary Nix profile should be particularly favourable to whole-run reuse.

Its facts consist primarily of:

- Plan and execution-policy identities.
- Toolchain and additional immutable closure identities and availability.
- Producer result identities.
- Existing planning evidence.
- Store entry and diagnostic validation.

No library-name extraction or search replay is needed.

For mutable profiles, retain the evidence needed to prove that each snapshot would be unchanged. Reuse the existing directory and content facts where their semantics match the new snapshot contract. See `fast_path.d:38–100` and `execute.d:2060–2089`.

Where an existing fact cannot represent a dependency, decline whole-run reuse or introduce a new versioned fact. Never silently omit the dependency.

One implementation detail matters here. `apps/ci/src/graph_driver.d:2589–2597` excludes the existing experimental confinement mode from BGS12. The proposed link isolation should be a normal, keyed execution policy, rather than enabling that experimental mode. Its identity must be covered by both normal and fast-path validation, including BGP7's per-action reuse.

## 10. Transition to linker-reported manifests

I agree with the long-term direction adopted in `docs/research/store-concurrency/grounding/review-30-response.md:12–22`.

I would retain the closed view when the reporting linker arrives. The report then improves precision by identifying which parts of an admitted mutable view influenced the result.

Split the key into:

\[
D = H(A,T,P,\text{producer identities},\text{declared root mappings})
\]

\[
R = H(D,\text{manifest format},M)
\]

Here \(M\) contains the observations made during the previous execution.

For every lookup:

1. Construct \(D\) before executing the link.
2. Read the bounded list of manifests under \(D\).
3. Revalidate each candidate's observations against the current view.
4. Calculate its result key and attempt the normal store lookup.
5. Execute only when no admissible candidate yields a hit.

On a miss, the new report determines which result key can be published.

That is exactly the distinction BGK3 makes at `SPEC.md:1024–1034`. The existing list machinery is visible in `execute.d:5701–5734` and publication in `execute.d:3869–3902,4026–4027`.

**There is a terminology distinction worth specifying.** A first-ever execution cannot know its exact dynamically discovered manifest before it runs. The lookup decision and all candidate keys are known beforehand. The publication key for a new manifest is computed afterwards. If the requirement literally prohibits even that latter computation, retain the full-view interim key for publication.

### What the reporting contract must cover

A trustworthy report needs more than successful file reads and failed `-l` candidates.

| Observation                    | Evidence                                                         |
| ------------------------------ | ---------------------------------------------------------------- |
| Successful file read           | Logical path, resolution and consumed content identity           |
| Failed candidate               | Path and established absence                                     |
| Directory enumeration          | Relevant listing or complete directory digest                    |
| Symlink traversal              | Resolution evidence, including intermediate links where relevant |
| File-kind or metadata decision | The observed fact                                                |
| Non-absence error              | Incomplete evidence                                              |
| Unsupported input mechanism    | Explicitly incomplete report                                     |

Thin members, scripts, response expansion, LTO auxiliary inputs and resolution before normal `readFile` must be covered.

Reports also require versioned completeness, fresh per-action output, integrity checking, and stable input bytes. A truncated report must never be treated as a smaller complete one.

The existing store representation in `libs/store/src/sparkles/store/store.d:605–647` provides files, absent candidates and probe blocks. Extend it where necessary. Do not reuse the compile validator's unconditional store-path shortcut at `execute.d:5840–5848` for an unresolved logical path that might traverse outside its immutable closure.

Finally, retain a conservative dependency on any mutable filesystem region observed by LDC, GCC or the Nix wrapper but outside lld's reporting coverage. The alternative is to give those components equivalent reporting or an independently immutable view.

## 11. Migration

I would deliver this in the following order.

1. **Introduce a hard cache boundary.** Give the new link policy its own key domain. Prevent old predicted links and fast records from authorizing hits.
2. **Implement and test the Linux launcher.** Run it against real repository link commands with caching disabled. Establish the minimal runtime view required by the pinned toolchain.
3. **Enable Profile 1.** Build the key from producer records and immutable closures. Keep the existing predictor only for optional comparisons during rollout.
4. **Integrate BGS12 and digest-only remakes.** Verify that a hit never materializes an otherwise unnecessary producer and that a mismatched remake cannot publish a link.
5. **Add Profile 2 if measured demand justifies it.** Avoid imposing mutable-tree hashing on the ordinary store-only case.
6. **Remove parser-based authority.** Retire `librarySearch`, `noteLibraries`, `librariesKnown`, `libraryReaderVersion` and eventually `deplibs.d` from the caching path.
7. **Add the reporting linker.** Introduce precise manifests behind another explicitly versioned capability and retain the full-view fallback.

The current relevant versions are store layout 9 and record format 10 in `libs/store/src/sparkles/store/store.d:132,162`, fast-record format 11 in `fast_path.d:36`, and manifest extraction 3 in `store.d:1137`.

A separate link key domain does not by itself require a new layout. An incompatible change to manifest-list parsing does, under BGS10 at `SPEC.md:1812–1825`. Advance fast-record compatibility whenever the trusted predicate changes.

## 12. Costs and platform policy

| Platform                          | Initial policy                      | Expected cost                                                  |
| --------------------------------- | ----------------------------------- | -------------------------------------------------------------- |
| Linux, pinned Nix LDC and ELF lld | Profile 1 cached                    | Closure validation on lookup, namespace construction on misses |
| Linux, declared mutable libraries | Profile 2 when implemented          | Tree inspection, snapshot storage and conservative misses      |
| Linux without supported isolation | Unkeyed                             | Lost link and whole-run reuse                                  |
| macOS                             | Existing native invocation, unkeyed | Lost link and whole-run reuse                                  |
| Windows                           | Existing invocation, unkeyed        | Lost link and whole-run reuse                                  |

Profile 1 has a promising hit-rate argument because an unrelated worktree edit cannot alter its view. Namespace setup is paid on execution, not on ordinary hits. Cache immutable closure descriptions by their trusted identities and share validated descriptions across actions within a run.

Profile 2 sacrifices precision. Changing an unused archive anywhere within a declared tree invalidates the link. That is an acceptable interim cost if measured and bounded.

I would not promise a numerical hit rate or overhead before measuring the repository's actual lowered actions and closure sizes.

For Darwin, LLVM's `lld/MachO/Driver.cpp:94–177,209–217` handles different search orders, frameworks and directory filtering. `lld/MachO/InputFiles.cpp:1932–1940,2061–2066,2237–2244` follows re-exports. LDC may also invoke `dsymutil` after linking at `driver/linker-gcc.cpp:863–871`. Native Apple ld64 needs its own validated contract.

For Windows, `lld/COFF/Driver.cpp:645–648,772–801,964–973` demonstrates the independent default-library and environment search machinery.

Neither platform should inherit ELF eligibility by analogy.

## 13. Acceptance tests

The essential oracle is that **every served result agrees with an independently executed fresh link under the same execution policy**.

I would separate three test suites.

### A. Soundness of the filesystem boundary

- Create and remove undeclared host libraries while retaining the same declared view. Both cold and cached hermetic results remain identical.
- Exercise absolute paths, `..`, symlink chains, missing parents and symbolic links originating in immutable store outputs.
- Verify that a descendant launched by the driver sees the same view.
- Verify that unavailable isolation, incomplete closure realization and snapshot errors cannot publish.
- Modify a mutable source after snapshot capture and demonstrate that the link consumes the captured bytes.
- Verify that a changed producer during materialization prevents publication under its old key.

### B. Historical BGK9 regressions

Replay all review 27–33 fixtures, including:

- `-Xcc=-Wl,...` and interleaved value-taking options.
- Direct, exact-name and basename dependent-library requests.
- Static and dynamic search modes.
- Thin archives, nested autolinking, unused members and archive-index dialects.
- Nix scripts naming libraries through `-l`.
- Earlier library creation and symlink retargeting.
- Additional library discovery by the wrapper.

For each fixture, require either demonstrably correct reuse or explicit refusal.

Extend Oracle 9 at `apps/ci/tools/graph-oracles.d:2790–2804`. Under the interim design, creation in an admitted earlier directory changes the declared link key. Under precise manifests it should invalidate the selected manifest while allowing the declared key to remain stable.

### C. Store integration and compatibility

- Warm links with producers evicted to digest-only records.
- Concurrent remakes, publication adoption and missing settled digests.
- Cross-worktree reuse with identical projected inputs.
- Old parser-era results, old fast records and incompatible manifest formats.
- Whole-run reuse with an unchanged view and invalidation when a fact changes.
- Fresh hermetic versus existing unrestricted builds of `:base`, `:ci`, representative native dependencies, GUI applications and test roots. Compare executable bytes where deterministic, ELF dependencies, RUNPATH, diagnostics and runtime behaviour.
- Measure eligible-link fraction, cold overhead, warm lookup time, namespace construction time and BGS12 reuse.

I would make ordinary Linux repository coverage and successful whole-run reuse delivery gates, alongside the correctness tests.

## Conclusion

The interim design should buy correctness by bounding the inputs that can influence the action. The long-term linker work should buy precision by describing which of those inputs actually mattered.

That gives the two mechanisms distinct responsibilities:

- **The execution environment establishes completeness.**
- **The manifest establishes precision.**
- **The store establishes safe reuse.**

The remaining substantial engineering question is whether the pinned Linux toolchain runs compatibly and cheaply in the proposed closed view. That requires an implementation spike and measurements. The correctness argument itself does not require another round of archive parsing or linker-option enumeration.
