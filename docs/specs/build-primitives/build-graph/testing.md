---
status: draft
owner: sparkles:build-primitives
reviewed: 2026-11-01
---

# Build graph — Testing and evidence

This page names the oracle for each obligation in [SPEC.md](./SPEC.md), the
falsifying scenarios that check it, and the evidence recorded so far. An oracle
is the source of the expected result. Each one is chosen to be independent of
the code under test.

| Oracle                              | Covers                              |
| ----------------------------------- | ----------------------------------- |
| 1. dub agreement                    | BGR1–BGR7, BGV1–BGV2, invariant 4   |
| 2. build equivalence                | BGA1–BGA4, BGA7, BGV1–BGV3          |
| 3. manifest completeness            | BGK2–BGK4, BGK6, invariant 6        |
| 4. digest audit                     | BGK2, BGK5, BGK7, BGS6              |
| 5. relocation                       | BGA5–BGA6, BGA11, BGG4, invariant 3 |
| 6. backend agreement                | BGN1, BGN5–BGN6                     |
| 7. concurrency                      | BGS1–BGS4                           |
| 8. layout lint                      | BGV4–BGV5                           |
| 9. key sensitivity                  | BGK1, BGK9, BGA4, BGA10, BGT1–BGT3  |
| 10. generators                      | BGG1–BGG3, BGG5–BGG6                |
| 11. test actions                    | BGX1–BGX3                           |
| 12. Nix backend                     | BGN1–BGN4, BGN7–BGN8, BGS11         |
| 13. hidden edges                    | BGR8, BGK8                          |
| 14. task exposure                   | BGA8, invariant 7                   |
| 15. pinned test runner (superseded) | BGT4 (superseded)                   |
| 16. publication faults              | BGA7, BGA9, BGS2, BGS6              |
| 17. store lifecycle                 | BGS1, BGS5, BGS7, BGS10             |
| 18. miss explanation                | BGS8                                |
| 19. determinism check               | BGS9                                |
| 20. planning read set               | BGP1                                |
| BGP2. plan reuse                    | BGP2                                |
| 21. incremental equals clean        | invariant 5, BGK4, BGA10            |
| 22. shared verdicts                 | BGX4                                |
| 23. recorded test inputs            | D42                                 |
| 24. VFS confinement                 | BGF1–BGF6, invariant 6              |
| 25. interface cutoff                | BGK10, invariant 5                  |
| E7. package commands                | BGG7, BGV2; ci CIC24–CIC26          |

## Oracles

### Oracle 1: dub agreement

**Source of truth:** dub, at the revision the flake pins.

**Method:**

1. List every request the repository's commands make for every package in
   scope: test root, dependency library under the `unittest` and `checked`
   build types, application, and each `subConfiguration` a consumer selects.
   Under E7 also every configuration a package declares under `checked`, each
   `unittest-*` configuration as a test root, and the test root under each
   `bench*` and `unittest-debug` build type a package declares: what
   `ci build -c`, `ci test -c` and `ci test -b` request.
2. For each, run `dub describe` with the same root, configuration, build type
   and compiler. Where `dub describe` omits a field, obtain dub's resolved
   build settings for the same request by using dub as a library.
3. Compare every resolved field: source files, import, C import and string
   import paths, versions, debug versions, dflags, lflags, libs, target type and
   target name. Compare ordered lists in order and sets as sets. Fields before
   library resolution are compared with `dub describe`; fields after it, such as
   `pkg-config` results, with dub's own `prepareBuildSettings`, called as a
   library.
4. Remove from dub's side the downward-inherited versions that BGV1 prunes, and
   check separately that no source of the variant mentions any of them. Until
   pruning lands (E2), E1 compares unpruned, faithful settings, so this step
   removes nothing.

**Falsifying scenarios:**

- one fixture recipe per supported directive;
- a platform-suffixed setting that applies on one platform only;
- a `subConfiguration` chosen two levels down;
- a `sourceLibrary` folded into two consumers;
- a build type defined only in the root recipe;
- a root version mentioned by a dependency, which must survive pruning;
- a root version mentioned by no dependency, which must be pruned;
- a root version mentioned only in a `.txt` file under a dependency's string
  import root, which must survive pruning;
- a dependency with `mixin("version", " (", name, ")")` and an inherited
  identifier it never names, which must keep every inherited identifier and
  be reported, and the same with the literal in an `enum` that a `mixin`
  uses;
- a dependency that only passes `"version ("` to a function, which must
  still be pruned;
- `isVersion!"Apple"` and `isVersion!"unittest"`, which must pass the lint,
  and `isVersion!"SomeConfigVersion"` outside a `unittest` block, which must
  fail planning with its location;
- an ABI-critical dflag in a root's configuration, which must reach every
  dependency;
- an unsupported directive, which must fail with its location.

**Independence:** dub's resolver is a separate implementation. A shared defect
is possible only for behaviour copied from dub's source, and each such copy is
noted in [decisions.md](./decisions.md).

**Gate:** zero unaccepted disagreements across the repository.

### Oracle 2: build equivalence

**Source of truth:** a dub build of the same request.

**Method:** for each package, build its test root and run the test binary once
through the build graph and once through `dub test`. With `-c` or `-b`, both
runs take the same configuration and build type (E7).

**Expected:** the same test names, verdicts and exit status. Binary identity is
not required, because dub orders objects differently.

**Falsifying scenarios:**

- a test that inspects a dependency's version identifier;
- a test that reads a string import;
- a test whose dependency is a `sourceLibrary`;
- an application package whose `mainSourceFile` must be excluded from its test
  root.
- a test that passes only in the configuration `-c` names, and one that
  passes only under the build type `-b` names.

### Oracle 3: manifest completeness

**Source of truth:** the compiler's system call trace.

**Method:**

1. On Linux, run each compile under `strace -f -e trace=%file`.
2. Collect every file the compiler or its C preprocessor opened for reading,
   and every lookup that failed with `ENOENT` under an import, C import or
   string import root. A failed lookup of a missing directory is satisfied by
   any absent candidate beneath it.
3. The opened files, excluding the toolchain files BGT1 covers, must be a
   subset of the manifest's file entries. The failed lookups that precede a
   successful resolution must be a subset of its absent candidates.

**Mutation scenarios:**

- editing a file in the manifest changes the result key;
- editing a file of a dependency that the compile did not read does not;
- editing a string import, or an ImportC header two includes deep, changes it;
- creating `a/m.d` when `-Ia -Ib` resolved `m` to `b/m.d` changes it;
- creating a `.di` beside a `.d`, or a `package.d`, changes it;
- creating the module a failed `__traits(compiles, { import opt; })` probed
  changes it.

**Writes (invariant 6):** the same trace's writes, renames and deletions must
all fall inside the action's private output directory. A compile that writes
anywhere else fails the oracle.

**Gate:** zero opened files missing from manifests, zero preceding failed
lookups missing from absent candidates, and zero writes outside private output
directories, across the repository's compiles. The oracle reruns in full on
every change to the LDC pin, since a compiler that reports a read input as
unused makes incremental builds wrong without failing any of them.

### Oracle 4: digest audit

**Method:**

1. Rewrite a file while keeping its size and modification time, including a
   rewrite within the file system's timestamp granularity of its digest
   record. The next lookup must rehash it.
2. Force a digest cache hit, then audit it by rehashing.
3. Corrupt a store entry three ways: truncate a declared output, which the
   next lookup must detect by its size; delete one, which the next lookup must
   detect by its absence; and flip a byte without changing the size, which a
   lookup with the hash-sample fraction set to one, and `ci cache verify`,
   must detect. Each detected entry must be removed and rebuilt.
4. **The clock:** on a file system whose clock is set apart from the host's
   (a network mount, or a FUSE mount that adds an offset), repeat step 1. The
   rehash must still happen. Set a file's modification time in the future:
   every read must rehash it and report it.
5. **Mid-compile edits (BGK7):** a compiler wrapped to pause after reading a
   fixture module, with a manifest of an earlier compile in the store. During
   the pause:
   - **A predicted file changes:** rewrite a module the earlier manifest lists.
     The run must report `unstable input`, use the outputs, and leave no
     result, manifest or digest-cache entry in the store. The next run must
     compile again. Revert the module afterwards: no lookup may return the
     outputs built from the edit.
   - **Only its change time changes:** add a hard link to a predicted module.
     The file must be rehashed, and the result published, since its digest is
     unchanged.
   - **A newly read file changes:** rewrite a module that no earlier manifest
     listed, which the compile read before the pause. It must conflict through
     the start probe's time.
   - **The clock:** on a file system whose clock runs a few seconds behind the
     host's, the newly read case must still conflict, which shows the start
     time is the probe's and not the process clock's.
   - **Compiler digests:** with a wrapped compiler that reports a digest other
     than the one recorded before the compile, the action must conflict even
     though every stat proxy is unchanged.
   - **No loop:** with the module rewritten during every run, ordinary
     commands must run the action once per run; a watch-mode run, at most
     twice.

### Oracle 5: relocation

**Method:**

1. Build the same variant in two worktrees at different absolute paths.
2. With LDC, the declared and result keys must be equal and the outputs
   byte-identical. Neither worktree's absolute path may appear in the outputs,
   coverage registrations included.
3. Run the test binary built in worktree A from worktree B. It must pass, and
   every fixture it opens through `__FILE_FULL_PATH__` must be B's.
4. With a compiler that has no prefix map, the keys must differ by the root
   path.
5. Two builds of an unchanged example, a single-file package as `ci examples`
   plans it, from empty stores must produce equal result keys for every
   compile.
6. **Toolchain paths (BGA11):** no output of an LDC build, test binaries and
   applications included, may contain a store path of the toolchain's
   druntime or Phobos sources. Each shipped application's Nix closure is
   measured before and after the map, and recorded (D40).
7. **Run directories (LDC):** the object of a test root with another source,
   compiled in two run directories, must be byte-identical and name neither,
   plain, with debug information and coverage, under AddressSanitizer and with
   ThinLTO.

### Oracle 6: backend agreement

**Method:** build a set of variants through both backends, and compare the
outputs for each declared key and manifest.

**Expected:** byte-identical outputs where the action is deterministic. Where
it is not, test binaries that pass and fail identically, with each
nondeterministic action listed with its cause.

A compile that fails must fail through both backends with the same diagnostics
and exit status, and a hit on that failure must replay them (BGN6).

### Oracle 7: concurrency

**Method:**

1. Run N processes computing the same keys, with random delays before
   publication, from worktrees on different file systems.
2. Kill a producer between its write and its rename.
3. Run garbage collection concurrently with builds that hold leases, and kill
   a lease holder.
4. **The losing producer (BGS3):** two processes compute one compile key with
   a wrapped compiler that appends a counter to its object, so their outputs
   differ, and each links a test binary from it. The loser must report the
   action as nondeterministic, naming the key and the object. Both links must
   consume the winner's object, so both link keys are equal and name bytes
   the store holds.
5. **Lookup at admission (BGS4):** plan a graph, publish one of its compiles
   from another process before the executor admits it, then run. The compile
   must hit.

**Expected:**

- every reader sees either no entry or a complete one;
- no publication crosses a file system;
- the killed producer leaves only a staging entry, which garbage collection
  removes;
- eviction never removes an entry whose lease holder is alive, and reclaims the
  lease of a dead one;
- two worktrees alternating between two manifests of one declared key both
  keep hitting;
- the races were reached: at least one of step 1's verifications began with a
  publication in flight (a staging entry written and not yet renamed), and at
  least one of step 3's collection rounds began with one and one with a live
  lease. A run that never reached a race shows nothing about it, so it fails.

### Oracle 8: layout lint

**Method:** plant one instance of each BGV4 hazard in a fixture library:

- a field;
- a virtual method;
- a destructor;
- an `enum` value;
- a template with a `version (unittest)` branch;
- an import of a test-only package.

Each must fail planning with its location. Moving the same declaration inside
a `unittest` block must pass.

**Revert check:** with the lint disabled, the field fixture plans and links,
and its test binary misreads the aggregate.

### Oracle 9: key sensitivity

**Method:** for each component of the declared key (BGK1) and each component
BGT1 lists, substitute a variant of it: another argument, environment entry or
recipe file; another compiler build, configuration file, C driver wrapper,
linker or generator binary; for test actions, another build of the runner core
inside `ci` (BGT1). Every affected key must change, and no unaffected one may.

**Search inputs (BGK9):**

- Create a `.pc` file for a library in a `PKG_CONFIG_PATH` directory searched
  before the one that held it, and a library file in an `-L` directory
  searched before the one that held it. Each must change the keys of the
  actions using that query or link.
- A `pragma(lib, "z")` in a linked module: creating `libz` earlier on the
  search order must change the link key.

**The key audit:** every input that can change an action's output, and where
its key, or the check that reuses a result, covers it. Changing any one of
them alone must make the action run again. An input whose selection no key
can establish leaves the action **unkeyed** (it runs every time and publishes
nothing), or the run without a whole-run record: the code enforces each such
row, and the test named shows it. A row marked "by construction" names the
code that keeps the input out of the action instead.

| Action                                      | Input                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       | Where it enters                                                                                                                                       | Test                                                                                                             |
| ------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| compile                                     | its sources, imported modules, string imports, ImportC headers                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              | the manifest, each file by the digest the compiler reported (BGK2, BGK3)                                                                              | `build_graph.execute.fastPath.fallsBackOnEachChange`; oracles 3 and 4                                            |
| compile                                     | a module or string import created earlier on a search path                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  | the manifest's absent candidates and probe blocks (BGK2)                                                                                              | `build_graph.execute.probesOncePerRun`, `build_graph.execute.fastPath.fallsBackOnEachChange`                     |
| compile                                     | flags, versions, debug versions, import and string-import roots, `-cov`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     | the argument vector (BGK1), from the variant's settings, which the variant key covers (BGV1)                                                          | `build_graph.variants.planVariants.prunesAndDedupes`, `graph_driver.instrumentOnlyUnder`                         |
| every process action                        | a regular file an argument names: a plain operand (with a `/`, `$ROOT/…`, absolute, or a bare `libfoo.a`, `libfoo.so.1`), `-conf=`, a linker operand through `-L` or `-Xcc=-Wl,`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            | an `input` line with its digest (BGK1); outside the worktree, read where its links lead and the link named; its absence a whole-run fact              | `build_graph.execute.keys.coverEveryInput`, `build_graph.execute.fastPath.fallsBackOnEachChange`                 |
| every process action                        | a file there but unreadable, or behind a link out of the worktree, or a refused resolution                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  | unkeyed                                                                                                                                               | `build_graph.execute.keys.coverEveryInput`                                                                       |
| every process action                        | a path with `..`, an argument that is a special file, a file read through a link (a directory argument is kept by its existence)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            | no whole-run record; a `..` is resolved by the file system, never collapsed                                                                           | `build_graph.execute.keys.coverEveryInput`                                                                       |
| every process action                        | a bare `-L`, `-Xcc` or `-P` (its value apart), a `-P-Wp,` the driver forwards whole, `-L=…`, `--L…`, `--Xcc…`, `--P…`; a response file (`@file`, `-L@`, `-Xcc=@`, `-Wl,@`), a `-Wl,` part (through `-L` or `-Xcc=`) naming a library, search directory, script or mode; a linker script (`-T`, `--script`, `--default-script`, `-dT`), the state stack, split `-L` `-L` or `-L` `-l`, `--library`, a symbol-ordering file, `-R`/`--just-symbols`, a version script or dynamic list, other file-reading linker options (`--retain-symbols-file`, `--remap-inputs`, `-plugin`, `--sysroot`, `-rpath-link`, `-filelist`, `-order_file`, `-F`, `-needed-l` and the like), a separate `-conf` or `--conf`, a recipe `-conf=` outside the store after the toolchain's, a `-P` search or read option the C roots do not read outside the store, a `-Xcc=` option outside the allow-list (a target, machine, code flag naming no file or program, warning, macro, optimization, debug or standard flag; a search root in the store; `-B`, the toolchain's; `-Wl,` parts that pass as `-L` options, no library, search directory or mode among them) | unkeyed (`opaqueArgument`, `opaqueLinker`)                                                                                                            | `build_graph.execute.opaqueArgument`, `build_graph.execute.keys.coverEveryInput`                                 |
| compile, no dependency output               | every file beneath a worktree import or string-import root (`-I=`, `-I`, `-J=`, `-J`, absolute beneath the root included), a root that is a link and a link beneath a root read where they lead                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | a `root` line with the tree's digest (BGK6)                                                                                                           | `build_graph.execute.keys.coverEveryInput`, `build_graph.execute.fastPath.fallsBackOnEachChange`                 |
| compile, no dependency output               | a root outside the worktree and the store; a walk that could not read every entry                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           | unkeyed, and a failure is not kept (BGK6, BGA9)                                                                                                       | `build_graph.execute.keys.coverEveryInput`                                                                       |
| compile with C sources or a worktree C root | every file beneath its C include roots (`-P-I`, `-P=-I`, `-isystem`, `-idirafter`, `-iquote`), its C sources' and forced includes' directories and its D import roots; each forced include                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  | `c-root` lines with each tree's digest, `input` lines (BGK2)                                                                                          | `build_graph.execute.keys.coverEveryInput`; oracle 3                                                             |
| compile with C sources                      | a C include or import root outside the worktree and the store, in any of those spellings                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    | unkeyed (BGK2)                                                                                                                                        | `build_graph.execute.keys.coverEveryInput`                                                                       |
| compile, archive, link                      | environment variables                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       | the complete environment the action runs with, `PATH` empty, each entry an `env` line (BGA4); nothing ambient reaches it                              | `build_graph.execute.executionNodes`; oracle 9's environment probes                                              |
| compile, archive, link                      | `$HOME`, a compiler configuration found by search, the working directory                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    | by construction: no `HOME` in `buildEnvironment`, the configuration passed by `-conf=` (`compileArgv`); the working directory a `cwd` line            | —                                                                                                                |
| compile, link                               | the worktree's absolute path                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                | mapped to `.` by `-ffile-prefix-map`; a `root` line where it cannot be (BGA5)                                                                         | oracle 5                                                                                                         |
| every action                                | the compiler, its configuration, druntime and Phobos, the C driver, C library, startup objects, headers, linker, archiver                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   | the toolchain identity (§8), a `toolchain` line                                                                                                       | `graph_driver.identityListing.hostAndStore`                                                                      |
| compile, link                               | `pkg-config`'s `.pc` files and the ones absent before them                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  | `pc` lines with each file's digest outside the store, `pc-absent` lines (BGK9); a run plans with `pkg-config`'s answers of the moment                 | oracle 9's search inputs                                                                                         |
| link                                        | the objects and archives it consumes                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        | each `$IN(<id>)` as its producer's outputs digest (BGK1, BGA6)                                                                                        | `build_graph.execute.fastPath.fallsBackOnEachChange`                                                             |
| link                                        | each `-l`, `-l:<file>` and `pragma(lib)` library (from produced objects by their records, from the recipe's by their bytes): where it resolved in its mode (`-Bstatic`, `-static`, `-dn`, `-non_shared` up to `-Bdynamic`, `-dy`, `-call_shared`), the candidates before it, where its links lead and its bytes outside the store                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           | `library` lines (BGK9)                                                                                                                                | `build_graph.execute.keys.coverEveryInput`, `build_graph.execute.fastPath.fallsBackOnEachChange`                 |
| link                                        | a library unreadable, a linker script or thin archive, one in both modes, a search directory with `..` or climbing out of the worktree, a recipe's object or archive whose names cannot be read                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | unkeyed                                                                                                                                               | `build_graph.execute.keys.coverEveryInput`                                                                       |
| generate (a process)                        | its tool, built by the graph, and its declared inputs, a file its own option names (`--template=/x`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        | `$IN` digests and `input` lines; a shader compiler's manifest, or its roots, none outside the worktree and the store (BGG5)                           | oracle 10                                                                                                        |
| generate (a process)                        | its environment: the build environment under its own entries, `$IN` named by the outputs digest                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | `env` lines (BGK1, BGA4)                                                                                                                              | `build_graph.execute.keys.coverEveryInput`                                                                       |
| generate (a process)                        | none of its own: the caller's environment and the tools on its `PATH`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       | unkeyed                                                                                                                                               | `build_graph.execute.keys.coverEveryInput`                                                                       |
| generate (in process)                       | its arguments, the tested sources a test root names                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         | `arg` and `input` lines                                                                                                                               | `build_graph.execute.keys.coverEveryInput`                                                                       |
| generate (in process)                       | the built-in generator's code; a client's handler, unless keyed (`RunLayout.keyedHandlers`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 | a `handler-code` line, the binary's identity (BGT1); a client's handler unkeyed unless the client keys it, as `ci`'s example runs are (ci CIC31)      | `build_graph.execute.keys.coverEveryInput`                                                                       |
| test                                        | anything                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    | never reused (BGX3): each runs                                                                                                                        | `build_graph.execute.keys.coverEveryInput`                                                                       |
| toolchain identity (BGT5)                   | what the compiler's probes read: `ci`, each tool and its store path, the working directory, `$HOME`, `$DFLAGS`, the XDG variables, configuration files searched outside the store, every path the configuration names; a response file outside the store it names makes the identity the run's alone                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        | the key of `toolchains/<key>`, by construction (`toolchainKey`, `configDirectories`); anything outside the store identifies anew, its host files read | `graph_driver.toolchainKey.hostTools` (a host tool is never kept)                                                |
| plan reuse (BGP2)                           | recipes, listings, probes, `pkg-config` queries; a query naming a `.pc` file asked again; `ci`, the selection, the toolchain table, `PKG_CONFIG*` variables                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 | the kept plan's read set, and its request                                                                                                             | `plan_reuse.roundTripAndChecks`, `plan_reuse.queries`; oracle BGP2                                               |
| whole-run record (BGS12)                    | every fact a key or lookup read; the plan and selection; the toolchain with the in-process code, worktree, cache, secret                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    | the run key and the record's fields and facts                                                                                                         | `build_graph.execute.fastPath.fallsBackOnEachChange`, `build_graph.execute.fastPath.noRecordOverTheRunsOwnPaths` |

Residual gaps, which the code neither keys nor refuses: a result
whose directory or digest record becomes unsearchable while `forget-key` runs,
which it can call gone; a file a
generator opens that none of its arguments names, unless its tool reports what
it read (BGG5); a `pragma(lib)`
name lld resolves as an exact file after its search; an output of a hit this
process cannot read (its consumer fails reading it, never reads other bytes);
a library a
host toolchain's linker finds on its default search path (`library <name>
unresolved`), which only a store toolchain's identity covers; a recipe's
`-Xcc=-B`, taken for the toolchain's; a linker script the
linker finds implicitly (a bare operand or a `lib*.so` that is one, as
glibc's `libc.so`), keyed by its own bytes but not by the `INPUT` and `GROUP`
files it names; a relative operand of
an action that runs elsewhere than the root (a Darwin link in `$RUN`, whose
worktree operands are named by `$ROOT/` instead); Darwin's Mach-O linker
options, which name libraries the way `pragma(lib)` does on ELF; a D module
that imports a C one through an import root with no C root in the worktree,
whose failed `__has_include` lookups the compiler does not report; and a
recipe `-conf=` when the toolchain names no configuration of its own (a host
toolchain), which is taken as the toolchain's.

**Format version (BGK1):** change the manifest extraction's version alone. Every
compile's result key must change.

**Early cutoff (BGA10):** edit a comment in a `sparkles:base` module without
moving any line. The compiles that read it rerun; every archive, link and test
key downstream must be unchanged. `ar tv` on each archive must show zero
timestamps, owners and groups, and no archive may be thin.

**Environment probes (BGA4):**

- Put a recording `cc` and `ld` first on the executor's own `PATH`. No action
  may call them, and every compile and link must run the absolute driver and
  linker its toolchain identity names.
- Set `DFLAGS`, `CC` and `NIX_CFLAGS_COMPILE` in the executor's environment.
  No key and no output may change.
- Compile a D module and an ImportC source that embed `__DATE__`, `__TIME__`
  and `__TIMESTAMP__`, on two days with the fixture files' modification times
  changed. The outputs must be byte-identical.

### Oracle 10: generators

**Method:**

1. Edit a shader source. Its generate action and the compiles that read its
   outputs must rerun, and nothing else.
2. Leave stale files in the in-tree generated directory. The compile must
   read the generator's outputs instead.
3. Check the generator's invocation contains no staleness flag and no `dub`
   call.
4. **Imports (BGG5):** edit a D module that a shader module imports, without
   touching the shader module. The generate action must rerun; editing a
   module it does not import must not rerun it.
5. **Host tools (BGG6):** plan a WebAssembly variant that reads generated
   files. Its generator's tool must be planned as a host application
   variant.

### Oracle 11: test actions

**Method:**

1. Put a `dub` on the test binary's `PATH` that records any call and fails.
   No test binary may call it, and the compile-time-probe and extracted modes
   must still find their import paths and flags. A test whose package
   declares `dub` (D62) must run the real one instead; a declared tool other
   than `dub` must fail planning.
2. A test that declares no runtime inputs must run on every request.
3. With the Nix backend (E4), a sandboxed test's output must record the
   kernel release, CPU model and features, and system type it ran on. Reusing
   it from a machine whose kernel release or CPU model differs, faked through
   a builder that reports other values, must rerun the test; reusing it from a
   matching machine must not. A rerun must lower a derivation whose path
   differs from the reused one's (BGN6), and a test whose output records a
   failure must be rerun the same way on the next request.

### Oracle 12: Nix backend

**Method:**

1. A cold Nix build of a compile, with no prior manifest, must succeed.
2. After an edit adds a new import within the declared roots, the rebuilt
   derivation must still succeed.
3. A derivation's input set must not contain files outside its declared
   inputs and roots.
4. **Staging (BGN1):** a derivation with more inputs than `MAX_ARG_STRLEN`
   allows in one argument must stage them all from its `passAsFile` list. With
   the store and the build directory on two mounts, staging must copy, and on
   one mount it must hard-link.
5. **Lowering (BGN3):** lower the repository's graph twice. The second
   lowering must add no derivation, and a dry run must print the same store
   paths without contacting the daemon.
6. **Addressing (BGN4):** every compile, archive and link derivation must be
   content-addressed where the feature is enabled, and every test and generate
   derivation input-addressed.
7. **Garbage-collector roots (BGN7):** run `nix-collect-garbage` between a
   run's lookup of a result and its use. The result must survive, and must be
   collectable after the run ends.
8. **Infrastructure failures (BGN8):** kill a remote builder mid-compile, and
   make a substitution fail. The action must be retried, and must succeed on
   another builder or locally, with no failure recorded for it. A test that
   exceeds its own timeout in the sandbox must end as a timeout, not be
   retried, and not be published.
9. **Snapshots (BGS11):** rewrite a source while the backend copies it into the
   store. The ingested path's digest must match the bytes it holds, and the
   derivation must read only the store copy. The local backend must offer no
   way to publish a result beyond its machine.
10. **Narrowing (BGN2):** with a manifest that resolved `m` to `b/m.d` under
    `-Ia -Ib` in the local store, create `a/m.d`. The backend must not narrow,
    and the build must compile `a/m.d`. With an unchanged tree, a narrowed
    build that a fixture compiler makes report an absent candidate which the
    full roots hold, as a failed `__traits(compiles, { import opt; })` does,
    must be rebuilt with full roots. No narrowed derivation's output may reach the binary
    cache the run pushes to.

### Oracle 13: hidden edges

**Method:** a fixture recipe with `importPaths "../other/src"` and no
`dependency` must be reported, with its recipe line. The repository's own
recipes must report none, since BGR8 and D15 allow no exception.

**Execution-time reaches (BGK8):** a fixture package's ImportC source with
`#include "../other/include/x.h"`, where `other` is a package it does not
depend on, must fail the compile, naming the header and `other`, and leave no
result in the store. The same include through a declared dependency's C import
root must pass.

### Oracle 15: pinned test runner (superseded)

Superseded with BGT4. Oracle 9's substitution of the runner core checks the
key that replaces it. The former method, not run:

1. Change the working tree's test-runner implementation. Only that package's
   own test root may rebuild, and every other test binary must still link the
   pinned library.
2. Bump the pin. Every test root's key must change.

### Oracle 14: task exposure

**Method:** plan the same request twice. The task ids, claims and edges must be
identical. Every action edge must be `onSuccess`, and a link's argument vector
must carry its claimed thread count.

**Edges are not inputs (invariant 7):** plan a package's coverage fallback
(the plain compile behind an `onFailure` edge) and the same package's plain
test. The plain compile must have one key in both graphs, and one result
serves both.

### Oracle 16: publication faults

**Source of truth:** BGA9's table of which endings publish, applied to injected
endings whose cause the test controls.

**Method:**

1. A fixture module with a type error: the first compile must publish a
   failed result. A second run, and a run in a second worktree, must not
   execute the compile and must print the same diagnostics and exit status.
2. A failing test: its result must not be in the store, and the next request
   must run it.
3. End a compile by `SIGKILL`, by its timeout, and by a fail-fast
   cancellation. None may leave a result, and the next run must compile.
4. A wrapped compiler that exits zero without writing its object: the action
   must fail and publish nothing.
5. Make publication fail: a full file system (a small `tmpfs` store), a
   read-only `results/`, and a rename that fails. The action's outcome and the
   run's verdict must equal those of a run whose publication succeeded, and
   each failure must be reported. The full file system's run has no admission
   gate (ci task-DAG CIC23): its disk falls under its floor while the last
   action runs, which the gate, whenever it samples it then, answers by
   cancelling the run (task-DAG TDM19).
6. Cut power to a virtual machine between a publishing rename and the next
   write, then look the key up after reboot. The entry must be complete or
   absent.

### Oracle 17: store lifecycle

**Method:** run a store with small bounds, a few MiB of results and a few KiB
of records, against a scripted sequence of publications, lookups and leases.

1. **Recency:** publish A then B, create a lease on A, end it, and exceed the
   bound. B must be evicted before A. Changing A's access time must not change
   the order.
2. **Off the publish path:** a publication that crosses the bound must
   complete before eviction starts, and eviction must stop at 90 % of the
   bound.
3. **Leased overshoot:** hold leases on more than the bound. Nothing leased
   may be evicted, the overshoot must be reported, and eviction must resume
   when the leases end.
4. **Digest records:** evict an archive whose link result survives, then
   request the link. The link must hit without rebuilding the archive. Then
   request a test of a new binary that links the archive: the archive must
   rebuild, with the digests its record holds. With a wrapped archiver that
   makes the rebuild differ, the record must take the new digests and the
   action must be reported as nondeterministic.
5. **Separate bounds:** publish results until the results bound evicts. No
   manifest list or record may be evicted for it. Fill the records bound with
   manifest lists: lists whose results are gone must go first.
6. **Operations (BGS7):** remove by key, task, package and toolchain identity,
   each against a store holding entries of two packages and two toolchains.
   Exactly the named entries must move to `trash/`. Replace a result: the new
   entry must be published and the old one must be in `trash/`.
7. **`CACHEDIR.TAG`:** the store's top directory and `ci`'s `runs/` directory
   must each hold a tag file whose signature line the specification defines.
8. **Format versions (BGS10):** run two builds of the graph with different
   layout versions on one machine. Each must use its own `v<N>/` directory.
   Write an entry with an unknown format version: lookup must miss and leave it
   in place. Collection must remove an older layout's directory only when no
   holder file or lease in it is live, and on its own only once the layout has
   gone unused for the idle threshold.
9. **Odd states:** each must be a miss or ignored, never a wrong hit or a
   failed run (`build_graph.execute.storeEdgeCases`,
   `build_graph.execute.storeOnAnotherFileSystem`):
   - a result whose record is missing, malformed, cut short (after its key, or
     before its `end` line) or another key's, a directory or a FIFO for a
     record (which a read would block on), and a file for an entry: a miss,
     the entry moves to `trash/`, and the run publishes in its place;
   - a record in another format: a miss, left in place (step 8);
   - what a crashed run leaves: a staging entry, a journal ending in half a
     line, the mark of a process that is gone (removed by the next lookup),
     and a half-written older layout;
   - a worktree file dated in the future: rehashed on every read and
     reported, so an edit that keeps its size and times is seen (BGK5);
   - a record this process cannot read: a miss on every run, the entry kept
     as it is;
   - a store this process cannot write: the run goes on without it;
   - a store on another file system than the worktree: no worktree digest
     is cached by its clock (its `digests/` stays empty), a run that changed
     nothing reuses everything, and an edit is seen.

### Oracle 18: miss explanation

**Source of truth:** the substitution that oracle 9 made, which the test knows.

**Method:** for each substitution of oracle 9, look the affected action up
after a run that published it. The miss must be classed `declared` and must
name the substituted component, and only that one. Then:

- edit a file a manifest lists: the miss must be classed `manifest` and must
  name that file;
- create a file at an absent candidate: it must be classed `manifest` and must
  name that path;
- evict the result and its record: it must be classed `evicted`.

`ci cache explain <task>` must print the same classification and execute
nothing. A redacted environment value in a fixture action must appear in the
stored preimage only as a keyed digest: neither the value nor its plain
SHA-256 digest may occur in the store.

### Oracle 19: determinism check

**Source of truth:** fixture actions whose determinism the test controls.

**Method:**

1. A deterministic compile: the check must pass, and the private store must be
   gone afterwards. The shared store must hold no new entry, and the run must
   push nothing to a binary cache.
2. A compile through a wrapper that writes the time into its object: the check
   must fail, name the key and the object, and remove the published result.
3. A compile whose published result was planted with different bytes under
   the right key: the check must fail, which shows it executes the action
   rather than reading the store. With lookup re-enabled in the check, the
   same fixture passes, which is the revert check.
4. The sample (CIC13): for a fixed commit id and plan, the sampled actions
   must be the same on two runs, and must differ for another commit id.

### Oracle 20: planning read set

**Source of truth:** the system call trace of planning.

**Method:**

1. Plan the repository's test selection under
   `strace -f -e trace=%file`. Every file planning opened and every failed
   lookup must be in the read set, and so must every environment variable the
   planner's driver read.
2. Edit a sample of files outside the read set, one at a time, and re-plan.
   No such edit may change the plan.
3. **CIC5:** every path in the read set outside package directories must lie
   under one of `ci`'s invalidators. Remove an invalidator from the list: the
   check must fail, naming a path it covered.

### Oracle BGP2: plan reuse

**Source of truth:** a fresh plan of the same request.

**Method** (`bgp2` in `apps/ci/tools/graph-oracles.d`), every run required
to plan successfully, and each change made right after a run that took the
kept plan:

1. A dry run keeps no plan.
2. Plan a fixture twice: the second request takes the kept plan, equal to the
   fresh one in its actions, edges, counts and rendered text. The same against
   a cache directory that does not exist yet: the first request keeps its
   plan, and the second takes it. A request with test legs at another
   capacity takes the kept plan, whose test actions name no thread count.
3. Edit a module, add one to a listed directory, create a path planning found
   absent, and change `PKG_CONFIG_PATH`: each plans again.
4. Plan a fixture whose library `pkg-config` finds in a directory outside the
   Nix store: an unchanged answer is asked again and the plan reused; a
   changed `.pc` file plans again, and the new plan links the changed library.

### Oracle 21: incremental equals clean

**Source of truth:** a cold build of the same tree on an empty store, which
shares no state with the incremental one.

**Method:**

1. **Commit replay:** for each of the last N commits of `main`, build commit
   `k` incrementally on the store that commit `k-1` left, then cold. Every
   output, verdict and diagnostic of the incremental build must equal the cold
   build's.
2. **Precision:** in each incremental step, the actions that executed must be
   exactly those whose keys changed. A comment-only edit that moves no line
   must execute no archive, link or test downstream of the compiles it reran
   (BGA10).
3. **Edit sequences:** random sequences of edits drawn from: edit a module,
   create a file at an absent candidate, create a `.di` or `package.d` beside
   a module, edit a string import, delete a file, revert an edit (A→B→A), and
   switch to another worktree. The six scenarios of
   [`rebuild-behavior.d`](../../../research/build-systems/examples/rebuild-behavior.d)
   seed the generator. Each step is checked as in step 1, and a failing
   sequence is kept with its seed, minimized.

**Revert check:** with absent candidates dropped from manifests, step 3's
create-at-absent-candidate edit must fail the oracle.

### Oracle 22: shared verdicts

**Method:** run against a scratch binary cache.

1. A reusable test that passes in a run whose gating checks all pass, with the
   push credential: its verdict path must exist afterwards. The same run
   without the credential, or with another gating check failed, must publish
   nothing.
2. A requester whose kernel release, CPU model or runner image differs from
   the publisher's must find no verdict and run the test; a matching one must
   skip it, and the skipped task must carry the publisher's run-record id.
3. A test BGX3 does not allow to be reused, and one run from the live tree
   rather than a snapshot (BGS11), must never be published.
4. Delete a verdict from the cache: the next request must run the test and
   succeed.

### Oracle 23: recorded test inputs

**Source of truth:** two independent records of what a test reads: the runner
core's recording, and a static scan of the package's sources for string
literals and `buildPath` segments that name tracked paths (D42).

**Method:** for each package, compare the two with its declared inputs. A
statically named path in neither the declared inputs nor the recording is a
finding; a declared input that nothing names or reads is stale. Every file the
test opens under `strace` must be in the recording. Plant a fixture test that
reads a file through a string literal while the recording hook is disabled:
the oracle must report it.

### Oracle 24: VFS confinement

**Source of truth:** the source of the build graph's modules, and the system
call trace of its own process, excluding the processes its actions start.

**Method:**

1. **Source audit:** no build-graph module imports `std.file`, opens a
   `std.stdio.File` or declares a path-taking system call, and every
   `ambientAuthority()` call opens one of BGF2's roots.
2. **Planning:** plan the repository's test selection under
   `strace -e trace=%file` without `-f`. Every successful lookup that names a
   path from the process's root or current directory must open one of BGF2's
   roots; every other file operation must be relative to a held descriptor.
3. **Backends agree:** plan a fixture tree on `MemVfs`, and the same tree
   written to disk on `BlockingVfs` and `RingVfs`. The plans and read sets
   must be identical.
4. **Links:** in a fixture worktree, an in-tree relative link resolves and
   its read set lists the link and target; retargeting it changes the read
   set. An absolute link, and a relative one that climbs out, each fail
   planning naming the link.
5. **Store:** plant a link inside a published result. Its lookup must report
   the entry corrupt, and the trace must show no access outside `<store>`.
6. **Identity:** replace a file by a hard link to another with the same size
   and modification time. The digest cache must rehash it (BGF6).

### Oracle 25: interface cutoff

**Source of truth:** a cold build of the edited tree on an empty store, as in
oracle 21, and the kind of each edit: whether it reaches a body the test's
compile reads, a declaration, a position, or neither.

**Method:** a library module holds a body a test calls but never reads, one
with untyped lambdas, a function the test evaluates at compile time, a
template it instantiates, an `auto` function, a `pragma(inline, true)`
function, a signature, an enum's value and a struct; the test also reads a
string import, and a module it both imports and reads as a string. Build the
test, then for each edit below build it on the same store and cold on an
empty one, and undo the edit. Every result key, output (the test binary
included), test verdict and diagnostic must agree; the test's compile must
run again exactly for the edits marked so:

| Edit                                                            | Test's compile                     |
| --------------------------------------------------------------- | ---------------------------------- |
| an unread body, inside its first and last lines, on as many     | reused                             |
| an unread body gains untyped lambdas, as above                  | reused                             |
| a unittest of the library, as above                             | reused                             |
| an unread body gains a line                                     | runs                               |
| an unread body no longer parses                                 | runs, or both refuse to plan alike |
| an unread body gains a deprecated form, as above                | runs                               |
| an unread body gains `in ref`, which only `-preview=in` rejects | runs                               |
| an unread body gains a `#line` behind a comment                 | runs                               |
| an unread body spells an anonymous bit field's name             | runs, or both fail alike           |
| an unread body gains an `invariant`                             | runs                               |
| the body of a function evaluated at compile time                | runs                               |
| a template's body                                               | runs                               |
| an `auto` function's body                                       | runs                               |
| an inlined function's body                                      | runs                               |
| a signature, an enum's value, a struct's layout                 | runs                               |
| a string import                                                 | runs                               |
| an unread body of a module the test also reads as a string      | runs                               |

Then edit at random, with the compiler alone: a library whose eight bodies are
a free function's, a template instance's, a virtual method's, a constructor's,
a template's, a mixin template's (copied, and unread), an `extern (C)`
function's and a unittest's; and a consumer whose object names symbols by the
compiler's counters and by location, across two modules. Put each of 74 forms
in every body, then one or two at random (a fixed seed), until 1500 edits have
masked to the same text. Compile each of those afresh: its object, diagnostics
and masks must be those of the unedited compile, which a hit would reuse.

Then repeat a masked edit, an edit the compile reads, and the undoing of each,
on kept plans (BGP5) and whole-run records (BGP7). Each run must hold a cold
run's result keys, and the record must serve the unchanged run after it. Once
the result of the compile is removed (BGS9), the next run must make it again.

**Revert check:** without the rule on `__`, or the one on `invariant`, the
random edits and their steps fail. Without the rule on `#`, only
`d_source.bodies.maskableSpans.rejects` fails: each `#line` tried inside a
body is refused by another condition as well. The parse check that ignores the compile's flags (the
parser's defaults) must fail the `in ref` step, and the compiler that numbers
the parser's generated identifiers fails the fork's `makedeps_bodies_ids.d`
(its objects differ in a `synchronized` statement's mutex).

### Oracle E7: package commands

**Source of truth:** dub, at the revision the flake pins, building the same
request; and the process tree, traced.

**Method:** over fixture packages, through the `ci` the worktree builds,
against a scratch cache home, with every process creation traced
(`strace -f -e trace=execve`):

1. `ci build -c <configuration> -b <build type>` of an application, then
   `dub build` of the same request. Both binaries land at the recipe's
   target path and print the same output, which only that configuration and
   build type produce.
2. The same `ci build` again executes no action.
3. `ci build -c` of a library, then `dub build`: both archives land at the
   target path and define the same global symbols.
4. `ci run` of the application with `--output plain -- 'a b' --flag -- exit=7`
   prints the arguments unchanged and exits 7, and its standard output holds
   the program's output alone.
5. `ci run` of single-file programs, one with a `dub.sdl` and one with a
   `dub.json` recipe, beside the library they name by `path=`: their
   arguments and exit status pass through, and nothing is written beside a
   file whose recipe names no `targetPath`.
6. `ci test` of a fixture whose test passes only in a `-c` configuration or
   under a `-b` build type fails without them and passes with each, the package
   named positionally or by `--from`, and `-- -i <name>` runs exactly that
   test.
7. An unknown configuration, a `preBuildCommands`, another compiler and
   `-b syntax` are each refused, naming it, with exit status 2.
8. The matrix (`--only=e7-all`), read from the recipes: for each sub-package
   of the root recipe, its test root and each other test configuration (a
   `unittest-*` one, or one that names the test runner) under `unittest`;
   its test root under each other build type it declares that compiles the
   unittests, the `bench*` ones only where its sources hold benchmarks and
   not `unittest-cov-ctfe`, which nothing in the repository names;
   each other configuration under `checked` and `debug`, and under each
   other declared build type that compiles none (`wasm-lto`); the
   terminal's `application` under `release`, which its benchmarking guide
   builds; and every other tracked recipe, by its directory, under `debug`.
   Each request runs through the graph and through the pinned dub with the
   same compiler. A test request compares every test's verdict and the exit
   status, as oracle 2 does; a build request compares the artifact at the
   recipe's target path: an archive's defined global symbols; an
   executable's global symbols, every one of dub's among the graph's (the
   graph's may hold more archive members), and its `--help`, standard output
   and exit status, run without a display.
9. With the matrix's DMD leg (`ORACLE_E7_COMPILERS=dmd`), every test root
   and test configuration under `unittest` and `unittest-cov`, what the CI's
   DMD legs run.

**Expected:** every step as stated, and no traced process is dub. In the
matrix each verdict is of one kind, counted apart: a match; a build whose
behaviour was not compared, because the program prints no usage (a windowing
demo without a display ends at once); a package without tests; a request
neither tool builds; or a failure. Neither building passes only for a listed reason (another
platform's configuration, a GPU device build, a source library, a demo that
is a compile error on purpose, a C library the shell lacks); both failing the
same tests passes only under a `bench*` build type, which removes assertions
those tests rely on; and a failure of dub's alone fails. An executable's
flags and linked libraries are compared only through its symbols and `--help`.

## The recipe vocabulary

BGR2's supported set is the vocabulary of the recipes in scope. E0's directive
scan writes it here, one row per directive, attribute, form or variable
reference with the recipes that use each, and oracle 1 checks each row. The
recipes are the root `dub.sdl` and its sub-packages, the packages
`nix/dub-lock.json` and `nix/ci-dub-lock.json` pin, the single-file examples
`ci examples standalone` runs, and the single-file programs in tracked Markdown
files' `d` fences. A JSON key is listed under its SDL name, and a JSON platform
suffix as a platform specifier. A nested directive is written as its path
(`configuration/dflags`), an attribute as `directive@attribute`. Regenerate
the table from the repository root, in the dev shell:

```bash
dub run --single apps/ci/tools/scan-recipe-vocabulary.d
```

| Directive or form                                                               | Used by                                                                                                                                                                                                                                                                                             |
| ------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| DUB variable `$ARCH` (in `dflags`)                                              | in-repo: `sparkles:android`                                                                                                                                                                                                                                                                         |
| DUB variable `$DC` (in `preGenerateCommands`)                                   | registry: `dmd:lexer`                                                                                                                                                                                                                                                                               |
| DUB variable `$DUB_EXE` (in `preGenerateCommands`)                              | registry: `dmd:lexer`                                                                                                                                                                                                                                                                               |
| DUB variable `$DUB` (in `configuration/preGenerateCommands`)                    | in-repo: `sparkles:ui`, `sparkles:ui-vulkan`, `sparkles:vulkan-wsi`                                                                                                                                                                                                                                 |
| DUB variable `$PACKAGE_DIR` (in `configuration/preGenerateCommands`)            | in-repo: `sparkles:ui`, `sparkles:ui-vulkan`, `sparkles:vulkan-wsi`                                                                                                                                                                                                                                 |
| DUB variable `$PACKAGE_DIR` (in `dflags`)                                       | single-file example: `valgrind-attribution.d`, `valgrind-client-requests.d`, `valgrind-memcheck-catch.d`                                                                                                                                                                                            |
| DUB variable `${PACKAGE_DIR}` (in `preGenerateCommands`)                        | registry: `dmd:lexer`                                                                                                                                                                                                                                                                               |
| `authors`                                                                       | 65 in-repo: `sparkles`, `sparkles:android`, `sparkles:appearance`, …; 6 registry: `bolts`, `dmd`, `eve`, …                                                                                                                                                                                          |
| `buildType/buildOptions`                                                        | all 69 in-repo; registry: `optional`; 204 single-file example: `agent-tooling.d`, `batched-submission.d`, `binfmt-magic-match.d`, …; 45 Markdown example: `README.md:129`, `README.md:78`, `binary-formats/asn1.md:220`, …                                                                          |
| `buildType/buildOptions` value `coverageCTFE`                                   | all 69 in-repo                                                                                                                                                                                                                                                                                      |
| `buildType/buildOptions` value `coverage`                                       | all 69 in-repo                                                                                                                                                                                                                                                                                      |
| `buildType/buildOptions` value `debugInfo`                                      | all 69 in-repo; 204 single-file example: `agent-tooling.d`, `batched-submission.d`, `binfmt-magic-match.d`, …; 45 Markdown example: `README.md:129`, `README.md:78`, `binary-formats/asn1.md:220`, …                                                                                                |
| `buildType/buildOptions` value `debugMode`                                      | all 69 in-repo                                                                                                                                                                                                                                                                                      |
| `buildType/buildOptions` value `inline`                                         | all 69 in-repo; registry: `optional`; 204 single-file example: `agent-tooling.d`, `batched-submission.d`, `binfmt-magic-match.d`, …; 45 Markdown example: `README.md:129`, `README.md:78`, `binary-formats/asn1.md:220`, …                                                                          |
| `buildType/buildOptions` value `optimize`                                       | all 69 in-repo; registry: `optional`; 204 single-file example: `agent-tooling.d`, `batched-submission.d`, `binfmt-magic-match.d`, …; 45 Markdown example: `README.md:129`, `README.md:78`, `binary-formats/asn1.md:220`, …                                                                          |
| `buildType/buildOptions` value `releaseMode`                                    | all 69 in-repo; registry: `optional`; single-file example: `ratatui-colors-rgb.d`                                                                                                                                                                                                                   |
| `buildType/buildOptions` value `unittests`                                      | all 69 in-repo; registry: `optional`; single-file example: `ratatui-colors-rgb.d`                                                                                                                                                                                                                   |
| `buildType/dflags@platform`                                                     | all 69 in-repo; single-file example: `ratatui-colors-rgb.d`                                                                                                                                                                                                                                         |
| `buildType/dflags`                                                              | all 69 in-repo; single-file example: `ratatui-colors-rgb.d`                                                                                                                                                                                                                                         |
| `buildType/lflags@platform`                                                     | all 69 in-repo                                                                                                                                                                                                                                                                                      |
| `buildType/lflags`                                                              | all 69 in-repo                                                                                                                                                                                                                                                                                      |
| `buildType`                                                                     | all 69 in-repo; registry: `optional`; 204 single-file example: `agent-tooling.d`, `batched-submission.d`, `binfmt-magic-match.d`, …; 45 Markdown example: `README.md:129`, `README.md:78`, `binary-formats/asn1.md:220`, …                                                                          |
| `buildType` named `bench-static`                                                | all 69 in-repo                                                                                                                                                                                                                                                                                      |
| `buildType` named `bench-unchecked`                                             | all 69 in-repo                                                                                                                                                                                                                                                                                      |
| `buildType` named `bench`                                                       | all 69 in-repo; single-file example: `ratatui-colors-rgb.d`                                                                                                                                                                                                                                         |
| `buildType` named `checked`                                                     | all 69 in-repo; 204 single-file example: `agent-tooling.d`, `batched-submission.d`, `binfmt-magic-match.d`, …; 45 Markdown example: `README.md:129`, `README.md:78`, `binary-formats/asn1.md:220`, …                                                                                                |
| `buildType` named `unittest-checked`                                            | in-repo: `sparkles:dmd-fmt`                                                                                                                                                                                                                                                                         |
| `buildType` named `unittest-cov-ctfe`                                           | all 69 in-repo                                                                                                                                                                                                                                                                                      |
| `buildType` named `unittest-cov`                                                | all 69 in-repo                                                                                                                                                                                                                                                                                      |
| `buildType` named `unittest-debug`                                              | all 69 in-repo                                                                                                                                                                                                                                                                                      |
| `buildType` named `unittest-release`                                            | registry: `optional`                                                                                                                                                                                                                                                                                |
| `buildType` named `unittest`                                                    | all 69 in-repo                                                                                                                                                                                                                                                                                      |
| `buildType` named `wasm-lto`                                                    | in-repo: `sparkles:table-wasm`, `sparkles:text-wasm`                                                                                                                                                                                                                                                |
| `configuration/buildRequirements`                                               | in-repo: `sparkles:base`, `sparkles:event-horizon-sys`                                                                                                                                                                                                                                              |
| `configuration/buildRequirements` value `disallowDeprecations`                  | in-repo: `sparkles:base`, `sparkles:event-horizon-sys`                                                                                                                                                                                                                                              |
| `configuration/cImportPaths`                                                    | in-repo: `sparkles:profiling`                                                                                                                                                                                                                                                                       |
| `configuration/dependency@path`                                                 | 58 in-repo: `sparkles:android`, `sparkles:appearance`, `sparkles:build-primitives`, …; single-file example: `ratatui-colors-rgb.d`                                                                                                                                                                  |
| `configuration/dependency@version`                                              | in-repo: `sparkles:raylib-text`, `sparkles:terminal`, `sparkles:terminal-view`                                                                                                                                                                                                                      |
| `configuration/dependency`                                                      | 58 in-repo: `sparkles:android`, `sparkles:appearance`, `sparkles:build-primitives`, …; single-file example: `ratatui-colors-rgb.d`                                                                                                                                                                  |
| `configuration/dflags@platform`                                                 | in-repo: `sparkles:table-wasm`, `sparkles:text-conformance`, `sparkles:text-wasm`, `sparkles:wired`; single-file example: `ratatui-colors-rgb.d`                                                                                                                                                    |
| `configuration/dflags`                                                          | 64 in-repo: `sparkles:android`, `sparkles:appearance`, `sparkles:base`, …; registry: `optional`; single-file example: `ratatui-colors-rgb.d`                                                                                                                                                        |
| `configuration/excludedSourceFiles`                                             | 15 in-repo: `sparkles:build-primitives`, `sparkles:diagram`, `sparkles:hue`, …                                                                                                                                                                                                                      |
| `configuration/importPaths@platform`                                            | in-repo: `sparkles:android`                                                                                                                                                                                                                                                                         |
| `configuration/importPaths`                                                     | 22 in-repo: `sparkles:android`, `sparkles:base`, `sparkles:ci`, …; registry: `optional`                                                                                                                                                                                                             |
| `configuration/lflags@platform`                                                 | in-repo: `sparkles:base`, `sparkles:fuzzy`, `sparkles:table-wasm`, `sparkles:text-wasm`; single-file example: `ratatui-colors-rgb.d`                                                                                                                                                                |
| `configuration/lflags`                                                          | 5 in-repo: `sparkles:base`, `sparkles:fuzzy`, `sparkles:profiling`, …; registry: `raylib-d`; single-file example: `ratatui-colors-rgb.d`                                                                                                                                                            |
| `configuration/libs@platform`                                                   | in-repo: `sparkles:event-horizon`, `sparkles:wsi`                                                                                                                                                                                                                                                   |
| `configuration/libs`                                                            | 9 in-repo: `sparkles:event-horizon`, `sparkles:font`, `sparkles:font-oracle`, …; registry: `raylib-d`                                                                                                                                                                                               |
| `configuration/mainSourceFile`                                                  | in-repo: `sparkles:text-lab`                                                                                                                                                                                                                                                                        |
| `configuration/platforms`                                                       | in-repo: `sparkles:event-horizon`, `sparkles:terminal`, `sparkles:text-lab`, `sparkles:wsi`                                                                                                                                                                                                         |
| `configuration/platforms` value `android`                                       | in-repo: `sparkles:event-horizon`, `sparkles:terminal`, `sparkles:text-lab`, `sparkles:wsi`                                                                                                                                                                                                         |
| `configuration/preGenerateCommands`                                             | in-repo: `sparkles:ui`, `sparkles:ui-vulkan`, `sparkles:vulkan-wsi`                                                                                                                                                                                                                                 |
| `configuration/sourceFiles@platform`                                            | in-repo: `sparkles:android`, `sparkles:wsi`                                                                                                                                                                                                                                                         |
| `configuration/sourceFiles`                                                     | in-repo: `sparkles:android`, `sparkles:font-oracle`, `sparkles:raylib-text`, `sparkles:wsi`                                                                                                                                                                                                         |
| `configuration/sourcePaths`                                                     | 22 in-repo: `sparkles:base`, `sparkles:ci`, `sparkles:core-cli`, …; registry: `eve`, `optional`                                                                                                                                                                                                     |
| `configuration/stringImportPaths`                                               | in-repo: `sparkles:ui`, `sparkles:ui-app`, `sparkles:vulkan-wsi`                                                                                                                                                                                                                                    |
| `configuration/subConfiguration`                                                | 12 in-repo: `sparkles:ci`, `sparkles:diagram`, `sparkles:doc-view`, …; single-file example: `batched-submission.d`, `cross-thread-wake.d`, `cross-worker-channel.d`, `fiber-echo.d`                                                                                                                 |
| `configuration/targetName`                                                      | 5 in-repo: `sparkles:dmd-fmt`, `sparkles:table-wasm`, `sparkles:terminal`, …                                                                                                                                                                                                                        |
| `configuration/targetType`                                                      | 68 in-repo: `sparkles:android`, `sparkles:appearance`, `sparkles:base`, …; registry: `bolts`, `eve`, `optional`, `raylib-d`; 5 single-file example: `batched-submission.d`, `cross-thread-wake.d`, `cross-worker-channel.d`, …                                                                      |
| `configuration/targetType` value `dynamicLibrary`                               | in-repo: `sparkles:hue`, `sparkles:terminal`, `sparkles:text-lab`                                                                                                                                                                                                                                   |
| `configuration/targetType` value `executable`                                   | 15 in-repo: `sparkles:ci`, `sparkles:diagram`, `sparkles:dmd-fmt`, …; 5 single-file example: `batched-submission.d`, `cross-thread-wake.d`, `cross-worker-channel.d`, …                                                                                                                             |
| `configuration/targetType` value `library`                                      | 52 in-repo: `sparkles:appearance`, `sparkles:base`, `sparkles:build-primitives`, …; registry: `bolts`, `eve`, `optional`, `raylib-d`                                                                                                                                                                |
| `configuration/targetType` value `sourceLibrary`                                | 19 in-repo: `sparkles:android`, `sparkles:doc-view`, `sparkles:docs`, …                                                                                                                                                                                                                             |
| `configuration/versions`                                                        | 15 in-repo: `sparkles:base`, `sparkles:dmd-fmt`, `sparkles:event-horizon`, …; registry: `raylib-d`                                                                                                                                                                                                  |
| `configuration`                                                                 | 68 in-repo: `sparkles:android`, `sparkles:appearance`, `sparkles:base`, …; registry: `bolts`, `eve`, `optional`, `raylib-d`; 5 single-file example: `batched-submission.d`, `cross-thread-wake.d`, `cross-worker-channel.d`, …                                                                      |
| `configuration` named `unittest`                                                | 68 in-repo: `sparkles:android`, `sparkles:appearance`, `sparkles:base`, …; registry: `eve`, `optional`, `raylib-d`; single-file example: `ratatui-colors-rgb.d`                                                                                                                                     |
| `copyright`                                                                     | 55 in-repo: `sparkles`, `sparkles:appearance`, `sparkles:base`, …; 6 registry: `bolts`, `dmd`, `eve`, …                                                                                                                                                                                             |
| `debugVersions`                                                                 | single-file example: `valgrind-client-requests.d`                                                                                                                                                                                                                                                   |
| `dependency@path`                                                               | 54 in-repo: `sparkles:android`, `sparkles:appearance`, `sparkles:base`, …; 5 registry: `eve:bench`, `eve:dedis`, `eve:httpc`, …; 157 single-file example: `agent-tooling.d`, `async-cancel.d`, `batched-submission.d`, …; Markdown example: `goldens/code-tall.md:6`                                |
| `dependency@platform`                                                           | in-repo: `sparkles:appearance`; registry: `eve:tls`                                                                                                                                                                                                                                                 |
| `dependency@repository`                                                         | in-repo: `sparkles:dmd-fmt`, `sparkles:dmd-lsp`; 10 single-file example: `eve_channel.d`, `eve_concurrency.d`, `eve_deadline.d`, …                                                                                                                                                                  |
| `dependency@version`                                                            | in-repo: `sparkles:dmd-fmt`, `sparkles:dmd-lsp`, `sparkles:wired`; 5 registry: `dmd`, `dmd:frontend`, `dmd:lexer`, …; 70 single-file example: `ec_channel.d`, `ec_concurrency.d`, `ec_deadline.d`, …; 119 Markdown example: `README.md:129`, `README.md:179`, `README.md:221`, …                    |
| `dependency`                                                                    | 54 in-repo: `sparkles:android`, `sparkles:appearance`, `sparkles:base`, …; 11 registry: `dmd`, `dmd:frontend`, `dmd:lexer`, …; 217 single-file example: `agent-tooling.d`, `async-cancel.d`, `batched-submission.d`, …; 120 Markdown example: `README.md:129`, `README.md:179`, `README.md:221`, …  |
| `dependency` as a version string                                                | registry: `optional`, `raylib-d:install`                                                                                                                                                                                                                                                            |
| `description`                                                                   | 68 in-repo: `sparkles`, `sparkles:android`, `sparkles:appearance`, …; 11 registry: `bolts`, `dmd`, `eve`, …                                                                                                                                                                                         |
| `dflags@platform`                                                               | all 69 in-repo; registry: `dmd:compiler`; 9 single-file example: `asan-global-overflow.d`, `asan-heap-uaf.d`, `asan-report-capture.d`, …                                                                                                                                                            |
| `dflags`                                                                        | all 69 in-repo; registry: `dmd:compiler`; 52 single-file example: `app-probe.d`, `asan-global-overflow.d`, `asan-heap-uaf.d`, …; 5 Markdown example: `base/buffer.md:241`, `base/buffer.md:294`, `explanation/buffer.md:177`, …                                                                     |
| `excludedSourceFiles`                                                           | in-repo: `sparkles:font-oracle`, `sparkles:profiling`; registry: `dmd:frontend`, `raylib-d`                                                                                                                                                                                                         |
| `importPaths`                                                                   | 43 in-repo: `sparkles:appearance`, `sparkles:base`, `sparkles:build-primitives`, …; 13 registry: `bolts`, `dmd:compiler`, `dmd:frontend`, …                                                                                                                                                         |
| `lflags@platform`                                                               | in-repo: `sparkles:wsi`                                                                                                                                                                                                                                                                             |
| `lflags`                                                                        | in-repo: `sparkles:wsi`; single-file example: `elf-note-buildid.d`                                                                                                                                                                                                                                  |
| `libs@platform`                                                                 | in-repo: `sparkles:android`, `sparkles:wsi`; 6 registry: `eve`, `eve:bench`, `eve:dedis`, …                                                                                                                                                                                                         |
| `libs`                                                                          | 10 in-repo: `sparkles:android`, `sparkles:font-oracle`, `sparkles:ghostty`, …; 7 registry: `eve`, `eve:bench`, `eve:dedis`, …; 7 single-file example: `harfbuzz-shape-features.d`, `ligature-cells.d`, `outline-sink-raster.d`, …                                                                   |
| `license`                                                                       | all 69 in-repo; 6 registry: `bolts`, `dmd`, `eve`, …                                                                                                                                                                                                                                                |
| `mainSourceFile`                                                                | 6 in-repo: `sparkles:ci`, `sparkles:hue`, `sparkles:nix-eval`, …                                                                                                                                                                                                                                    |
| `name`                                                                          | all 69 in-repo; all 16 registry; all 290 single-file example; all 185 Markdown example                                                                                                                                                                                                              |
| `platforms`                                                                     | 201 single-file example: `agent-tooling.d`, `app-probe.d`, `asan-global-overflow.d`, …                                                                                                                                                                                                              |
| `platforms` value `linux`                                                       | 190 single-file example: `agent-tooling.d`, `app-probe.d`, `asan-global-overflow.d`, …                                                                                                                                                                                                              |
| `platforms` value `osx`                                                         | 11 single-file example: `batched-submission.d`, `contributor-probe.d`, `cross-thread-wake.d`, …                                                                                                                                                                                                     |
| `platforms` value `posix`                                                       | 5 single-file example: `color-scheme-probe.d`, `component-walk.d`, `fd-remove-tree.d`, …                                                                                                                                                                                                            |
| `preGenerateCommands@platform`                                                  | registry: `dmd:compiler`                                                                                                                                                                                                                                                                            |
| `preGenerateCommands`                                                           | registry: `dmd:compiler`, `dmd:lexer`                                                                                                                                                                                                                                                               |
| `sourceFiles`                                                                   | in-repo: `sparkles:ghostty`; registry: `dmd:lexer`, `dmd:parser`                                                                                                                                                                                                                                    |
| `sourcePaths`                                                                   | 10 in-repo: `sparkles:dql`, `sparkles:input`, `sparkles:metadata`, …; 14 registry: `bolts`, `dmd:compiler`, `dmd:frontend`, …                                                                                                                                                                       |
| `stringImportPaths`                                                             | 5 in-repo: `sparkles:hue`, `sparkles:twoslash`, `sparkles:ui-gallery`, …; registry: `dmd:compiler`, `dmd:frontend`, `dmd:lexer`                                                                                                                                                                     |
| `subConfiguration`                                                              | in-repo: `sparkles:ci`, `sparkles:hue`, `sparkles:ui-gallery`, `sparkles:ui-vulkan`                                                                                                                                                                                                                 |
| `subPackage` as a path                                                          | in-repo: `sparkles`; registry: `eve`, `raylib-d`                                                                                                                                                                                                                                                    |
| `subPackage` as an inline block                                                 | registry: `dmd`                                                                                                                                                                                                                                                                                     |
| `targetName`                                                                    | 9 in-repo: `sparkles:ci`, `sparkles:hue`, `sparkles:nix-eval`, …; 5 registry: `dmd:compiler`, `eve:bench`, `eve:dedis`, …                                                                                                                                                                           |
| `targetPath`                                                                    | all 69 in-repo; registry: `bolts`, `optional`; 174 single-file example: `affine-transform.d`, `agent-tooling.d`, `app-probe.d`, …; Markdown example: `goldens/code-tall.md:6`                                                                                                                       |
| `targetType`                                                                    | 31 in-repo: `sparkles:base`, `sparkles:ci`, `sparkles:code-instrumentation`, …; 13 registry: `dmd`, `dmd:compiler`, `dmd:frontend`, …                                                                                                                                                               |
| `targetType` value `executable`                                                 | 12 in-repo: `sparkles:ci`, `sparkles:diagram`, `sparkles:hue`, …; 5 registry: `dmd:compiler`, `eve:bench`, `eve:dedis`, …                                                                                                                                                                           |
| `targetType` value `library`                                                    | 15 in-repo: `sparkles:base`, `sparkles:code-instrumentation`, `sparkles:core-cli`, …; 7 registry: `dmd:frontend`, `dmd:lexer`, `dmd:parser`, …                                                                                                                                                      |
| `targetType` value `none`                                                       | registry: `dmd`                                                                                                                                                                                                                                                                                     |
| `targetType` value `sourceLibrary`                                              | in-repo: `sparkles:test-runner`, `sparkles:ui-raylib`, `sparkles:ui-vulkan`, `sparkles:vulkan-wsi`                                                                                                                                                                                                  |
| `toolchainRequirements@dub`                                                     | registry: `dmd`                                                                                                                                                                                                                                                                                     |
| `toolchainRequirements@frontend`                                                | 8 Markdown example: `move-semantics/index.md:158`, `move-semantics/index.md:274`, `move-semantics/index.md:333`, …                                                                                                                                                                                  |
| `toolchainRequirements`                                                         | registry: `dmd`; 8 Markdown example: `move-semantics/index.md:158`, `move-semantics/index.md:274`, `move-semantics/index.md:333`, …                                                                                                                                                                 |
| `version`                                                                       | registry: `bolts`, `optional`, `raylib-d`                                                                                                                                                                                                                                                           |
| `versions`                                                                      | registry: `dmd:frontend`, `dmd:lexer`, `dmd:parser`, `dmd:root`                                                                                                                                                                                                                                     |
| dependency on a sibling by `:name`                                              | registry: `dmd`                                                                                                                                                                                                                                                                                     |
| dependency on a sub-package by `pkg:name`                                       | 66 in-repo: `sparkles:android`, `sparkles:appearance`, `sparkles:base`, …; registry: `dmd:frontend`, `dmd:lexer`, `dmd:parser`; 137 single-file example: `agent-tooling.d`, `async-cancel.d`, `batched-submission.d`, …; 120 Markdown example: `README.md:129`, `README.md:179`, `README.md:221`, … |
| dependency version spec `*`                                                     | registry: `dmd`, `dmd:frontend`, `dmd:lexer`, `dmd:parser`; 119 Markdown example: `README.md:129`, `README.md:179`, `README.md:221`, …                                                                                                                                                              |
| dependency version spec `~>x`                                                   | in-repo: `sparkles:raylib-text`, `sparkles:terminal`, `sparkles:terminal-view`, `sparkles:wired`; registry: `eve:tls`, `optional`, `raylib-d:install`                                                                                                                                               |
| dependency version spec exact `x.y.z`                                           | in-repo: `sparkles:dmd-fmt`, `sparkles:dmd-lsp`; registry: `raylib-d:install`; 70 single-file example: `ec_channel.d`, `ec_concurrency.d`, `ec_deadline.d`, …                                                                                                                                       |
| empty `sourcePaths`                                                             | registry: `dmd:lexer`, `dmd:parser`                                                                                                                                                                                                                                                                 |
| environment variable `$SPARKLES_ANDROID_MIN_SDK` (in `dflags`)                  | in-repo: `sparkles:android`                                                                                                                                                                                                                                                                         |
| environment variable `$SPARKLES_TRACY_PREFIX` (in `configuration/cImportPaths`) | in-repo: `sparkles:profiling`                                                                                                                                                                                                                                                                       |
| environment variable `$SPARKLES_TRACY_PREFIX` (in `configuration/lflags`)       | in-repo: `sparkles:profiling`                                                                                                                                                                                                                                                                       |
| glob in `configuration/excludedSourceFiles`                                     | in-repo: `sparkles:hue`, `sparkles:terminal-view`, `sparkles:wsi`                                                                                                                                                                                                                                   |
| glob in `excludedSourceFiles`                                                   | registry: `dmd:frontend`                                                                                                                                                                                                                                                                            |
| platform as a JSON key suffix                                                   | registry: `optional`, `raylib-d`, `raylib-d:install`                                                                                                                                                                                                                                                |
| platform as an SDL `platform` attribute                                         | all 69 in-repo; 7 registry: `dmd:compiler`, `eve`, `eve:bench`, …; 10 single-file example: `asan-global-overflow.d`, `asan-heap-uaf.d`, `asan-report-capture.d`, …                                                                                                                                  |
| platform specifier `android`                                                    | 5 in-repo: `sparkles:android`, `sparkles:event-horizon`, `sparkles:terminal`, …                                                                                                                                                                                                                     |
| platform specifier `ldc`                                                        | all 69 in-repo; registry: `optional`; 10 single-file example: `asan-global-overflow.d`, `asan-heap-uaf.d`, `asan-report-capture.d`, …                                                                                                                                                               |
| platform specifier `linux,freebsd`                                              | registry: `eve:tls`                                                                                                                                                                                                                                                                                 |
| platform specifier `linux-dmd`                                                  | all 69 in-repo; single-file example: `ratatui-colors-rgb.d`                                                                                                                                                                                                                                         |
| platform specifier `linux-ldc`                                                  | all 69 in-repo; single-file example: `ratatui-colors-rgb.d`                                                                                                                                                                                                                                         |
| platform specifier `linux`                                                      | 5 in-repo: `sparkles:appearance`, `sparkles:base`, `sparkles:event-horizon`, …; registry: `raylib-d`; 190 single-file example: `agent-tooling.d`, `app-probe.d`, `asan-global-overflow.d`, …                                                                                                        |
| platform specifier `osx`                                                        | in-repo: `sparkles:wsi`; registry: `raylib-d`; 11 single-file example: `batched-submission.d`, `contributor-probe.d`, `cross-thread-wake.d`, …                                                                                                                                                      |
| platform specifier `posix`                                                      | registry: `dmd:compiler`, `raylib-d`, `raylib-d:install`; 5 single-file example: `color-scheme-probe.d`, `component-walk.d`, `fd-remove-tree.d`, …                                                                                                                                                  |
| platform specifier `wasi`                                                       | in-repo: `sparkles:table-wasm`, `sparkles:text-wasm`                                                                                                                                                                                                                                                |
| platform specifier `windows`                                                    | in-repo: `sparkles:wsi`; 7 registry: `dmd:compiler`, `eve`, `eve:bench`, …                                                                                                                                                                                                                          |
| recipe as `dub.json`                                                            | registry: `bolts`, `optional`, `raylib-d`, `raylib-d:install`                                                                                                                                                                                                                                       |
| variable escape `$$`                                                            | registry: `raylib-d`                                                                                                                                                                                                                                                                                |

## Evidence ledger

| Requirement | Status | Evidence |
| --------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --- | ------ | ------ | ---------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| BGR1 | verified | `parseDubManifest` and `parseDubJsonManifest` in `libs/dub-manifest/src/sparkles/build_primitives/dub_manifest.d`, whose tests decode every tracked recipe and every locked registry recipe strictly and reject unknown directives with their line |
| BGR2 | verified | oracle 1 over the 631 requests in scope (`apps/ci/tools/resolve-oracle.d`), zero unaccepted disagreements; the vocabulary table above, regenerated |
| BGR3 | verified | `resolve` in `libs/build-primitives/src/sparkles/build_primitives/resolve/configure.d` and its tests; oracle 1 on every target |
| BGR4 | verified | `readDubLocks` and `nixRegistrySources` in `libs/build-primitives/src/sparkles/build_primitives/resolve/registry.d`, and the lock-against-recipe check in `libs/build-primitives/src/sparkles/build_primitives/resolve/project.d`; without Nix, `fetchLockedSources` in `libs/build-graph/src/sparkles/build_graph/fetch.d` fetches each locked package into the store, verifies an archive by its flat SHA-256 and a checkout by its NAR hash (`narDigest`, equal to `nix-hash`'s), and publishes it by rename. `apps/ci/tools/plan-graph.d --fetch-sources --run=build-primitives` builds and tests from that tree, which is Nix's `dub-sources` tree but for dub's `.lock` files |
| BGR5 | verified | `resolveLibraries` in `libs/build-primitives/src/sparkles/build_primitives/resolve/libraries.d`; oracle 1's resolved libraries, lflags and dflags against dub's final step (D20) |
| BGR6 | verified | `loadSingleFileProject` in `libs/build-primitives/src/sparkles/build_primitives/resolve/project.d`; oracle 1 over the examples `ci examples standalone` runs and the fences `ci examples verify` runs, the comparison snippets apart (D25) |
| BGR7 | verified | `apps/ci/tools/resolve-oracle.d` and `apps/ci/tools/dub-resolve-probe.d`: 631 requests, 3974 targets, zero unaccepted disagreements, 2 accepted (D22), 94 refused by both, no hidden edge |
| BGR8 | verified | `hiddenEdges` in `libs/build-primitives/src/sparkles/build_primitives/resolve/hidden_edges.d`, which reports none in the repository; the `sparkles:math` dependencies, the DQL test moved into `libs/dql/test`, the counters' tests moved into `libs/test-harness/src/sparkles/test_runner/counters_test`, and `libs/ui-app/spec` (D24) |
| BGV1 | partial: keys, roles, pruning and dedup across requests; the toolchain identity is the caller's until §8 (E3), the scanned listing's digest joins the declared key with BGK1 (E3), and oracle 2 is E3's | `planVariants` in `libs/build-graph/src/sparkles/build_graph/variants.d` over `inheritedVersions` in `libs/build-primitives/src/sparkles/build_primitives/resolve/configure.d`, scanning with `scanSource` and `scanText` in `libs/d-source/src/sparkles/d_source/mentions.d` (D56): string import roots, string-built conditions (D34), the `isVersion` lint, and D13's divergent-mode lint. Over this repository's 75 test roots, 1,053 targets plan to 167 variants (393 without pruning) in about a second, scanning what each compile can reach (D57), and no `isVersion` use fails the lint. A request profile's flags key its variants apart, its dependency libraries' too, its tests running its own legs and variables (`build_graph.actions.planActions.profilesKeyVariantsApart`) |
| BGV2–BGV3 | partial: roles assigned, a test root in the configuration its request names (`dub test -c`), and source libraries compiled only inside their consumers; oracle 2 is E3's | `Role` and `planVariants` in `libs/build-graph/src/sparkles/build_graph/variants.d` |
| BGV4–BGV5 | partial: the lint and its planning gate; oracle 8's revert check is E3's, and its planning scenarios run at E2's gate | `checkLayout` in `libs/unittest-layout/src/sparkles/unittest_layout/lint.d`, with oracle 8's hazards in its tests; the gate in `planVariants` (`LayoutCheck`, `layoutFindings`) in `libs/build-graph/src/sparkles/build_graph/variants.d` (D58). The repository's 190 in-tree violations are fixed; four in registry packages are reported |
| BGA1–BGA3 | partial: the graph, without execution; the shader compiler's command is a `generate` declaring its package directory until its direct invocation (§7, E3), and oracle 2 is E3's | `planActions` and `ActionKind` in `libs/build-graph/src/sparkles/build_graph/actions.d`: one compile per variant, an archive per dependency library, a link and a test per test root, outputs declared under `$OUT`, compiles waiting on no archive |
| BGA4 | partial: compile, archive and link; a generator's and a test's environment is the caller's (BGX1) | `buildEnvironment` and `executionNodes` in `libs/build-graph/src/sparkles/build_graph/execute.d`: a complete environment with `SOURCE_DATE_EPOCH`, `TERM`, `NO_COLOR` and an empty `PATH` (`ProcessAction.completeEnvironment`); `-gcc=` and the linker named by absolute path (`Tools` in `libs/build-graph/src/sparkles/build_graph/actions.d`). `apps/ci/tools/plan-graph.d --run=versions` builds and tests `sparkles:versions` so |
| BGA5 | partial: oracle 5 steps 1 and 3 by hand, with no build-graph keys (step 2's keys, steps 4 and 5); step 7 | E0 spike 1 (D18): LDC `8d5c3c8887` with `--ffile-prefix-map=<root>=.`, the `unittest` build type plus `-g`, `-cov` and `-checkaction=context`; `sparkles:base`, `sparkles:event-horizon` and `sparkles:ui` byte-identical across two worktrees and naming neither; test binaries built in one run from the other after the fixes in `libs/base/src/sparkles/base/source_uri.d`, `libs/wired/src/sparkles/wired/sdl/conformance.d` and `apps/shader-compile/src/toolchain_tests.d`; DMD 2.112.1's outputs differed (D19); the toolchain's DMD maps the root too (D63); step 7 by `build_graph.actions.compileArgv.objectsNameNoRunDirectory` |
| BGA6 | verified (placeholders and algebraic `execv` canonicalization, including `--makedeps*`, completeness, seeded property tests, and real-compiler differential checks) | `canonicalizeToolArgv` and `canonicalizeDFlags` in `libs/build-graph/src/sparkles/build_graph/canonicalize.d` over `PreparedArgvSchema` (`libs/core-cli/src/sparkles/core_cli/args/canonicalize.d`), tested by `build_graph.canonicalize`, `build_graph.actions.canonicalize.completeness`, `build_graph.actions.canonicalize.hueDiamondCollapse`, seeded property tests, and the `@slow` differential test against `ldc2`/`dmd`; `expand` in `libs/build-graph/src/sparkles/build_graph/execute.d` preserves `$ROOT`, `$OUT`, `$MEASURE`, `$IN(<id>)`, `$RUN`, and `$OUTREL` in planned arguments until execution |
| BGA7 | partial: kept beside the run's output directory and in the result's `diagnostics` as a transcript whose lines keep their stream and ending, sealed and checked against the record by publication and read through their end by every lookup, inspection, verification and eviction; published only whole and at most 64 MiB, each reader reading no more than its record names; the spill file and the run's copy made beneath the run's `diagnostics/` without following a link, the spill file written only through the descriptor that made it and read back only as that file, by device and inode while it is linked, and by length and digest, which alone establish it once the spool has closed it; a transcript of one encoding, of format 10; copied into the digest record; replayed by every hit, a success's, a whole-run hit's and a digest record's included, the run's copy written from the effective result; a throwing in-process handler's run copy kept; a remade producer captured as its own run would be, redacted, under its own memory limit, saying a kill at it, and cancelled with the run, before its spawn too; a forced end of file keeping every read made before it, its window armed by the transition that opens it, and partial when its reader stopped at it short of its stream's end, a full relay holding it or a read owed to it, so bytes may be left unread; an in-process action's line, and a process's its redaction lengthened, kept and reported no longer than a framer keeps one, a dropped line let go of at once; no digest record written past the record bound; every result taken, an adopted winner included, judged as a hit. Open: the spill file's I/O runs on the scheduler's thread, and a failure an action adopts leaves the action's own lines in the reporter's failure tail, which needs a task event that replaces a task's output (codex review 29, finding 13). Verification names what it could not read (`store.BGS7.verifySaysWhatItLeft`) | `diagnosticsOf`, `captured`, `writeDiagnostics` and `replayDiagnostics` in `libs/build-graph/src/sparkles/build_graph/execute.d`, `encodeLine`, `decodeTranscript` and `OutputSpool` in `libs/build-primitives/src/sparkles/build_primitives/task/output.d`, `runApart` in `libs/build-primitives/src/sparkles/build_primitives/task/process.d`, `maxDiagnosticsBytes`, `keepDiagnostics`, `readDiagnostics`, `publishedDiagnostics` and `digestRecordText` in `libs/store/src/sparkles/store/store.d`, `sealDiagnostics` in `libs/store/src/sparkles/store/seal.d`; tests `build_graph.execute.BGA7.declaredOutputLogKeptApart`, `build_graph.execute.BGA7.failureWithoutDiagnosticsIsNotReplayed`, `build_graph.execute.BGA7.everyHitReplaysAsItRan`, `build_graph.execute.BGA7.remakeKeepsRedaction`, `build_graph.execute.BGA7.partialOrUnrecordedDiagnosticsServeNothing`, `build_graph.execute.BGS6.anAdoptedFailureFailsTheAction`, `store.BGA7.diagnosticsBesideTheOutputs`, `store.BGA7.diagnosticsReadAndCharged`, `build_primitives.task.output.OutputSpool.lossIsTracked`, `build_primitives.task.output.OutputSpool.alteredSpillReplaysNothing`, `build_primitives.task.output.OutputSpool.spillIsTheRegularFileItMade`, `build_primitives.task.output.encodeTranscript.roundTrips`, `build_primitives.task.process.run.aThrowingHandlerClosesItsSpill`, `supervise.residual.forcedEofKeepsTheFragmentAlreadyRead`, `build_graph.execute.BGA7.anOlderFormatsDiagnosticsAreNoTranscript`, `build_graph.execute.BGA7.aWholeRunHitIsJudgedAsAHit`, `build_graph.execute.BGS3.anIneligibleWinnerIsNotAdopted`, `build_graph.execute.BGS3.anAdoptedFailureIsTheVerdictWhole`, `build_graph.execute.BGS5.aCancelledRemakeCancelsItsConsumer`, `build_graph.execute.BGS5.aRemakeRunsUnderItsMemoryLimit`, `build_graph.execute.BGS5.aRemakeKilledAtItsLimitSaysSo`, `build_graph.execute.BGA7.theRunsCopyFollowsNoLink`, `build_graph.execute.BGA7.captured.boundsTheTranscript`, `build_graph.execute.BGA7.aTranscriptPastTheBoundIsNotPublished`, `build_graph.execute.BGA7.aThrowingHandlerKeepsItsRunCopy`, `store.BGA7.diagnosticsAreReadNoFurtherThanRecorded`, `build_primitives.task.output.OutputSpool.spillIsOnlyTheFileItMade`, `supervise.residual.forcedEofKeepsTheBytesQueuedBeforeIt`, `supervise.residual.aForcedEofBehindAFullRelayIsIncomplete`, `supervise.drain.anOwedReadOfBytesLeavesTheCaptureIncomplete`, `supervise.residual.aDrainWindowStartsAtItsTransition`, `build_primitives.task.process.run.aHandlersLongLineIsCut`, `build_primitives.task.process.run.aLineRedactionLengthensIsCut`, `build_primitives.task.output.OutputSpool.aDroppedLineIsLetGo`, `supervise.drain.aDrainWindowIsSweptFromItsTransition`, `build_graph.execute.BGS5.aRemakeCancelledBeforeItsSpawnIsCancelled`, `build_primitives.task.process.runApart.cancelledBeforeTheSpawnIsCancelled`, `store.BGA7.aStandInIsReadUnderAnyBound` and `store.BGA7.evictionWritesNoDigestRecordPastTheBound` |
| BGA8 | verified | the caller's binding of a test's threads: `build_graph.execute.executionNodes` (a caller that binds them gets `$JOBS`), ci's `run_resources.bindTestLegs`; `taskNodes` (every action but a test looks up first, task-DAG TDM7), `actionId`, `shortLabel` and `CoverageAttempt` in `libs/build-graph/src/sparkles/build_graph/actions.d`: OBD2's id form with the vendor for the toolchain, the label and output policy (`build_graph.actions.shortLabel.kindPackageRoleAndKey`), BGA8's weights, `onSuccess` edges and a coverage attempt's `onFailure` fallback (CIC7), the claimed weight as the linker's thread count and `$JOBS` as the test runner's; `executionNodes` in `libs/build-graph/src/sparkles/build_graph/execute.d` binds `$JOBS` to the claim clamped to the run's capacity (`build_graph.execute.executionNodes`); the task-DAG builder accepts the graph. Oracle 14's two scenarios pass in `apps/ci/tools/plan-graph.d` (`--check`) |
| BGA9 | partial: a compile, archive or link that exited on its own is published with its status and diagnostics (the failure allowlist's condition 1 holds, since only an exit status publishes and a publication that cannot hash or flush an output publishes nothing; condition 2 is not yet checked: a failure during a low disk, a full-disk eviction or an `oom_kill` rise still publishes), a failed compile without dependency output keyed conservatively, and a hit replays the failure; signals, timeouts and cancellations publish nothing, nor does an exit zero without a declared output; oracle 16's injected endings are E3's | `ActionDriver` in `libs/build-graph/src/sparkles/build_graph/execute.d`; a type error in `sparkles:versions` fails, and the second run compiles nothing and prints the same error and status (oracle 16 step 1) |
| BGA10 | partial: LDC writes each library's archive (`-lib`), byte-identical across run directories; the `ar tv` audit is oracle 9's, E3 | `archivesItself` in `libs/build-graph/src/sparkles/build_graph/actions.d` |
| BGA11 | partial: the compiler's own tree maps to `/ldc`, so a test binary names it only in its run path; oracle 5 step 6's closure measurement is E3's | `Tools` (`prefixMaps`) in `libs/build-graph/src/sparkles/build_graph/actions.d`, `toolchainOf` in `apps/ci/src/graph_driver.d` |
| BGA12 | partial: every planned process action carries its limit, 20 minutes for a test and 30 for the rest, `--test-timeout=` overriding the test's; oracle 7 step 3 ends a compile by its limit | `Tools` (`testLimit`, `actionLimit`) in `libs/build-graph/src/sparkles/build_graph/actions.d`, `parseLimit` in `apps/ci/src/graph_driver.d` |
| BGA13 | planned: the failure history is not yet written | none yet |
| BGK1 | partial: the kind, the argument vector with each consumed output by its digest, the declared environment with each consumed output it names by its digest, the working directory, the files the arguments name in the worktree and outside the store (a `-L<path>` linker input included) and a format version, each input changed alone in Oracle 9's key audit; the toolchain is its tools' store paths until §8, and recipe files and the pruning listing are covered through the plan | `declaredPreimage` in `libs/build-graph/src/sparkles/build_graph/execute.d`, `declaredKeyOf` in `libs/build-graph/src/sparkles/build_graph/store.d`; `build_graph.execute.keys.coverEveryInput` |
| BGK2 | partial: from the fork's `-makedeps`, `-makedeps-absent` and `-makedeps-digests`, the compiler-reported digests recorded; store paths are taken as immutable; `--makedeps-probes` recorded as a shared probe block, its expansion and the store-root filter tested, absence checked by directory listing, each lookup and set of probes decided once per run | `readManifest` in `libs/build-graph/src/sparkles/build_graph/execute.d`, `Manifest` in `libs/build-graph/src/sparkles/build_graph/store.d`; `Probes` in `libs/build-graph/src/sparkles/build_graph/probes.d`, `build_graph.probes.expand`, `build_graph.probes.withoutImmutableRoots`, `build_graph.probes.crInAName`, `build_graph.store.probeBlocks`, `build_graph.actions.compileArgv.probesWhenTheCompilerHasThem`, `build_graph.execute.probesOncePerRun`, `build_graph.execute.probesWithTheCacheInTheWorktree`, `build_graph.listings.currentOnly`, `graph_driver.dependencyOptions`; LDC `b4d4cc7c65` and its driver test (toolchain testing); LDC `7bee3fbdeb`, `-makedeps-digests`, and its tests (toolchain testing) |
| BGK3 | partial: manifest lists bounded at 16, most recently used first; oracle 7's alternating worktrees are E3's | `useManifest`, `manifests` and `resultKey` in `libs/build-graph/src/sparkles/build_graph/store.d`; `plan-graph --run=versions` twice against one store executes no compile the second time |
| BGK4 | unverified | — |
| BGK5 | partial: worktree files cached by device, inode, size and both times, trusted only when older than the recording minus two seconds, the recording time a probe file's in the store, a file on another file system never cached, and one dated in the future rehashed and reported; the subtree cache's shared statement (FSC2, FSC3) is E3's | `probeClock`, `cachedDigest` and `cacheDigest` of `Store` in `libs/build-graph/src/sparkles/build_graph/store.d`; `build_graph.execute.digestCache` |
| BGK6 | partial: a compile without dependency output keys on the digest of every file beneath each worktree import and string import root it searches, has no declared key with a root outside the worktree and the store, and is reported conservatively keyed, a failure so keyed saying so when it is replayed; the input state id of its declared read set (BGW9) is E3's | `declaredPreimage`, `withManifest`, `lookup` and `conservativeFailure` in `libs/build-graph/src/sparkles/build_graph/execute.d`; `build_graph.execute.conservativeFailure.replaysItsExplanation`; `plan-graph --run=versions --no-dependency-output` twice against one store reuses all 7 compiles |
| BGK7 | partial: a worktree file whose bytes differ, after the compile, from the digest the compiler reported is not published; the stat proxies and the start probe are E3's | `readManifest` in `libs/build-graph/src/sparkles/build_graph/execute.d` |
| BGK8 | partial: a compile whose manifest lists a file outside its import, string import and C include roots, its sources, its generators' outputs and the store fails, and publishes nothing; naming the package that holds the file, and the worktree's declared read set, are E3's | `outsideRoots` in `libs/build-graph/src/sparkles/build_graph/execute.d` |
| BGK9 | partial: a link keys on where each library resolved along its `-L` order, its bytes outside the store, and the candidates absent before it, its `-l` libraries and those its inputs name through `pragma(lib)` alike, and a compile or link on the `pkg-config` search behind its flags: each `.pc` file used, its `Requires` included, and each candidate absent before it; oracle 9's search-input scenarios are E3's | `librarySearch` in `libs/build-graph/src/sparkles/build_graph/execute.d`; `build_graph.execute.keys.coverEveryInput` |
| BGK10 | partial: the LDC fork's `--makedeps-bodies` lists the unread bodies, and a compile's manifest masks those that DMD's lexer and planning's parser take; a lookup masks the file as it now is, and a hit through the mask names the file afresh; oracle 25 passes on pc2-local and a development host | `maskUnread`, `masksAlike` and `holds` in `libs/build-graph/src/sparkles/build_graph/execute.d`, with `build_graph.execute.interfaceCutoff`; `maskBodies` and `maskableSpans` in `libs/d-source/src/sparkles/d_source/bodies.d`; `bodyParses` in `libs/unittest-layout/src/sparkles/unittest_layout/body_parse.d`; oracle 25 in `apps/ci/tools/graph-oracles.d`; the LDC fork's two `--makedeps-bodies` driver tests ([toolchain testing](../../toolchain/testing.md)) |
| BGS1–BGS4 | partial: one store beneath `$XDG_CACHE_HOME/sparkles/build/v<N>`, staging and one publishing rename, the loser adopting the winner's entry and naming what differs, a lease journal per holder (layout 4); crash recovery, garbage collection and lease reclamation are E3's | `Store` in `libs/build-graph/src/sparkles/build_graph/store.d`, `ActionDriver` in `libs/build-graph/src/sparkles/build_graph/execute.d` |
| BGS5 | partial: two bounds, least recently used first down to 90 %, recency from the lease journals and the folds of ended ones, leased overshoot reported, the key marked while its result moves so a lookup then misses, and the digest record kept, serving its consumers' keys until one that misses needs its bytes, when the producer runs from its concrete command and is checked against the record; manifest lists keyed, pruned only after a result or record left, and dropped least recently used last | `evict` and `collectGarbage` of `Store` in `libs/build-graph/src/sparkles/build_graph/store.d`; `build_graph.execute.storeLifecycle`; `build_graph.store.leaseRacesTheMove`; `build_graph.store.leaseJournalRacesTheMove`; `build_graph.store.evict.evictionDueMarker`; `build_graph.store.foldJournals.keepsTheirTimes`; `build_graph.store.evict.manifests`, `build_graph.store.evict.reviewCases` (an incomplete prune writes no marker, a hit restores a lost block, a failed block read is not remembered, the sweep keeps young and named blocks, a list a hit used outlives a later-written one, preimages go before digest records); after an eviction `plan-graph --run=versions` serves its 7 compiles from their records while the link hits, and with the link evicted too makes them for it |
| BGS6 | partial: the records hold regular files only, so a declared tree's own and its directories' entries, and the outputs digest's kinded encoding, are planned (milestone 10; codex review 24, blocker 5): today a declared tree is checked only for what is beneath it, and an output directory that cannot be read fails the action (`build_graph.execute.BGS6.anUnreadableOutputDirectoryFailsTheAction`). Delivered: every lookup checks each output's presence and size and that its record exists and parses as its key's (a missing, malformed or other key's record is corrupt; another format's or an unreadable one only a miss), a random sample of hits (one in 64, `RunLayout.hashSample`; one rehashes every hit) also has every digest rehashed, and verification rehashes every entry; a corrupt entry moves to `trash/` | `Store` (its `find`) in `libs/build-graph/src/sparkles/build_graph/store.d`; `build_graph.execute.storeEdgeCases` |
| BGS7 | partial: size, listing, garbage collection, verification, eviction and removal by key, task, package or toolchain, and replacement (`ci cache replace <task>`: the task executed with its lookup bypassed, the published result moved to `trash/` unless another process's live lease holds it (a lookup while it moves misses on the key's mark), which a notice reports and which fails the command), through `ci cache stats\|list\|gc\|verify\|remove\|replace` (and `plan-graph --cache-op`); the determinism check is BGS9's; oracle 17 is E3's | `entries`, `verify`, `remove` and `publish` (`replacing`) of `Store`, and `markPrefix`, in `libs/build-graph/src/sparkles/build_graph/store.d`, `storeOperation` in `libs/build-graph/src/sparkles/build_graph/execute.d`, `replaceTask` and `replaceVerdict` in `apps/ci/src/graph_driver.d`; `cacheDirTag` |
| BGS8 | partial: the preimage kept per task, and each miss classified and explained in the run's statistics and as a cache note among the action's lines, and by `ci cache explain <task>` with nothing executed; a redacted value is in a preimage only as a digest keyed with the store's secret; oracle 18 is E3's | `explainMiss`, `explainOnly` and `RunStats` (its `missExplained`) in `libs/build-graph/src/sparkles/build_graph/execute.d`, `explainTask` and `uniqueTask` in `apps/ci/src/graph_driver.d`, `preimageDifferences` in `libs/build-graph/src/sparkles/build_graph/store.d` |
| BGS9 | partial: every keyed action of a run re-executed with lookup bypassed and nothing published, compared with the result its key leads to, a differing one removed; choosing the sample and oracle 19's wrapped compiler are E3's | `RunLayout` (`check`) in `libs/build-graph/src/sparkles/build_graph/execute.d`; `build_graph.execute.check.theRunsOwnResultAlone`, `build_graph.store.differences.exitStatus`; `plan-graph --run=versions --check-determinism` finds its 9 keyed actions deterministic |
| BGS10 | partial: the layout version names the store's directory, every record and manifest list records its format, and an older layout's directory goes once no live lease or mark is in it, on its own only after a week unused (the latest time of its directory and of each entry in it) and never while a live holder file is in it, and by `ci cache prune-layouts --older-than` sooner, never within an hour of its last use without `--force`, and `ci cache stats` lists each layout's size and last use; oracle 17 step 8 is E3's | `layoutVersion`, `formatVersion`, `layouts`, `layoutStamp`, `collectOlderLayouts` and `Store` (its `close`) in `libs/build-graph/src/sparkles/build_graph/store.d`, `pruneLayoutsOp` in `apps/ci/src/graph_driver.d`; `build_graph.store.layouts.idle`, `store.BGS10.aVersionLineIsReadByOneGrammar`, `store.BGK9.theRecordGrammarIsTheWritersOnly` |
| BGS11 | planned | — |
| BGS12 | delivered: a run that reused every keyed action keeps the facts its keys and lookups rested on and its hits under its run key (the plan request, the kept plan's digest and the selection); the next run with every fact holding (checked on threads, a run of facts sorted by directory each) links each keyed action to its recorded result, with every result leased and unmarked first and BGS6's sample rehashed beside the run, a sampled action waiting for its own; otherwise it looks every action up; at most 64 records | `beginFastPath`, `serveFromRecord`, `checkFacts`, `linkServed`, `awaitSample` and `keepFastRecord` of `ActionDriver`, `FactChecker` and `Sampler` in `libs/build-graph/src/sparkles/build_graph/execute.d`; `FastRecord` and `parseFastRecord` in `libs/build-graph/src/sparkles/build_graph/fast_path.d`; `fastRecord`, `keepFastRecord` and `evidence` of `Store`; `fastPathKey` in `apps/ci/src/graph_driver.d`; `build_graph.execute.fastPath.fallsBackOnEachChange` (a worktree file, an absent candidate, a conservative root's tree, a library on the search path, a result gone, a result's output, the manifest list, the toolchain, the run key, the store's secret, a sampled result whose bytes no longer match its record, a manifest list whose bytes changed under its recorded identity, the record off, a record missing a reached action), `build_graph.execute.fastPath.noRecordOverTheRunsOwnPaths`, `build_graph.fast_path.roundTrips`, `build_graph.fast_path.entriesDigest` |
| BGG1–BGG3, BGG6 | partial: `dmd`'s single-file generator and the shader compiler, built and run; the shader compiler is keyed by its manifest (BGG5) | `recognizeGenerator` in `libs/build-graph/src/sparkles/build_graph/generators.d` reads a command in its declaring package's directory, which the resolver keeps per command (`preGenerateDirectories` in `libs/build-primitives/src/sparkles/build_primitives/resolve/settings.d`); `planActions` in `libs/build-graph/src/sparkles/build_graph/actions.d` builds the tool as an application variant, runs it with `$OUT` and failing tools on its `PATH` (D60), and gives the compile its output in the string import root's place. The shader compiler is planned from its own request and run in its direct invocation (`resolveTool` in `PlanOptions`, `describeDevice` in `libs/build-graph/src/sparkles/build_graph/variants.d`; shader build SHP11). `apps/ci/tools/plan-graph.d --run=build-primitives` builds and runs `dmd:config` and compiles `dmd:lexer` from its output, and `--run=ui-app` its shaders |
| BGG4 | unverified | — |
| BGG5 | partial: the shader compiler reports what its device compiles read (`--makedeps-digests` and `--makedeps-absent`, merged across the unit's compiles), and its action is keyed by that manifest as a compile is, with its device configuration's import roots and sources as its roots for BGK8; without dependency output it keys on every file beneath those roots (BGK6); oracle 10 is E3's | `shaderRoots` and `withManifest` in `libs/build-graph/src/sparkles/build_graph/execute.d`, `DependencyOutput` in `apps/shader-compile/src/app.d`; an edit to a `sparkles:ui` module the shaders do not import leaves the generator a hit, and one to a shader module misses it, naming the module |
| BGG7 | delivered: a variant carrying a build or run command, copied files, frameworks or environments, an object target, a dynamic-library dependency, or a root under a `syntaxOnly` build type, is refused with the package and the directive | `unmodelled` in `libs/build-graph/src/sparkles/build_graph/variants.d` |
| BGT1–BGT2 | partial: the store-path closure of the compiler, its configuration file (passed with `-conf=`), the C driver, the linker, the archiver and every generator tool, an in-process generator's code by the identity of the binary that runs it (`thisBinaryIdentity`, `RunLayout.handlers`, `build_graph.execute.keys.coverEveryInput`), the configuration's import and library directories, and the C compiler's startup objects, C library and system include directories, probed in a build action's cleared environment; the test runner's core, which keys only a test action and so none in E3 (BGX2), is not in it | `toolchainOf` in `apps/ci/src/graph_driver.d`; `RunLayout` (`toolchain`) in `libs/build-graph/src/sparkles/build_graph/execute.d` puts it in every declared key |
| BGT3 | partial: a component outside the store is named by its digest, a directory by its files' digests, and one that is not there by its absence; exercised by a fixture (no host toolchain here), uncached | `identityListing`, `configDirectories`, `cRuntimeFiles` and `cIncludeDirectories` in `apps/ci/src/graph_driver.d` |
| BGT4 | superseded (TRM8) | — |
| BGT5 | partial: a store toolchain's identity, configuration, source tree and dependency output are kept under `toolchains/` beside the plans, keyed by `ci`'s binary, each tool as named and resolved, the working directory, `$HOME`, `$DFLAGS` and the user and system configuration files LDC and DMD search; a toolchain with a host tool, component or configured path, or a failed probe, is identified each run, and a dry run keeps none; the kept record is checked against its own digest and key. Tested: the record's reading and a host tool's refusal; no oracle yet runs a warm hit, a changed configuration between two runs, a failed probe or a cold dry run | `identified`, `toolchainKey`, `graph_driver.identifiedText`, `graph_driver.parseIdentified.fields` and `graph_driver.toolchainKey.hostTools` in `apps/ci/src/graph_driver.d` |
| BGH1 | partial: a platform is named by its nixpkgs `config`, its `system` and `canExecute` from nixpkgs' elaboration, and dub's identifiers from compiling dub's `version` probe for its triple; wasip2, which this nixpkgs cannot elaborate, has its `system` stated | `Platform` and `parseToolchainTable` in `libs/build-graph/src/sparkles/build_graph/platforms.d`; `hostPlatform` and `parsePlatformProbe` in `apps/ci/src/graph_driver.d`; `nix/packages/toolchains.nix` |
| BGH2 | partial: `ci test --build-only --host` plans each selected package for each host, and `ci commits build-each` each WebAssembly module for each host the table lists; no fixture checks the plan beside the four modules | `RunOptions.hostApplications` and `planRepository` in `apps/ci/src/graph_driver.d`; `TestCommand.hosts` in `apps/ci/src/cli.d`; `unitsOf` in `apps/ci/src/each_commit.d` |
| BGH3 | partial: library dependencies on their dependent's host, generator tools on the build platform, and the host in the variant key; exercised by fixtures and the four WebAssembly modules | `build_graph.variants.hostPlatforms`, `build_graph.actions.planActions.hostPlatform` |
| BGH4 | partial: the default shell and `ci` carry the build platform and both WASI previews, the Android shell Android's too, each Android entry with a C driver that needs no `PATH` and the variables its recipes read; wasip2's `system` is stated | `nix/packages/toolchains.nix`; `build_graph.platforms.parseToolchainTable`, `build_graph.platforms.parseToolchainTable.refusals` |
| BGH5 | partial: compiles and links name the host's compiler, configuration and triple, archives use its archiver, and no build-platform linker or library path reaches it. text-wasm, table-wasm and wired-wasm build for wasip1 and wasip2, dub-manifest-nix-wasm for wasip1, each validating (`wasm-tools validate`), wasip2's as components. hue's and terminal's Android libraries link for aarch64 and x86_64 and, built `checked` (`-b`) against the Nix packages' dub builds (`libhue-android`, `libterminal-android`), need the same system libraries and export the same dynamic symbols, both builds mapping the source root to `.` (`--ffile-prefix-map`; `buildSparklesAndroidLib` through its compiler's), without which terminal's exported `sparkles.base.source_uri`'s 29 besides. Recorded by hand, no test | `Tools.of` and `HostTools` in `libs/build-graph/src/sparkles/build_graph/actions.d`; `build_graph.actions.planActions.hostPlatform`, `build_graph.actions.planActions.sharedLibrary` |
| BGH6 | partial: a host's `libs` through its entry's `pkg-config` directory alone, with nothing of the build platform's search path; a host with none refuses them, naming the library and the host | `SystemPkgConfig` in `libs/build-primitives/src/sparkles/build_primitives/resolve/libraries.d`; `build_graph.variants.hostPlatforms` |
| BGH7 | partial: each action's key and record name its variant's toolchain; the build platform's equals the run's, so native keys are unchanged; planning is tested, but no test runs `ActionDriver` with another host's toolchain | `Action.toolchain` in `libs/build-graph/src/sparkles/build_graph/actions.d`; `ActionDriver` in `libs/build-graph/src/sparkles/build_graph/execute.d`; `build_graph.actions.planActions.hostPlatform` |
| BGH8 | deferred: `--host` requires `--build-only`, so no test of another host is planned, and none can pass in place of a skip; E5's gate names none | `TestCommand.conflict` in `apps/ci/src/cli.d` |
| BGX1 | verified | `planActions` in `libs/build-graph/src/sparkles/build_graph/actions.d` runs each test in the repository root, with `testRunnerArguments` giving the runner `--no-dub`, the compiler, the variant's import and string import paths, versions and dflags, and a probe directory in the action's measurement directory. `apps/ci/tools/plan-graph.d --run` puts a recording, failing `dub` first on the tests' `PATH` (oracle 11 step 1): `--run=test-harness` runs its compile-time tests and calls it never |
| BGX2 | unverified | — |
| BGX3–BGX4 | planned | — |
| BGN1–BGN4 | planned | — |
| BGN5 | unverified | — |
| BGN6–BGN8 | planned | — |
| BGP1 | verified | `ResolveTree` in `libs/build-primitives/src/sparkles/build_primitives/resolve/tree.d` records files, probes, listings and the links a lookup crossed with their targets; `RecordingPkgConfig` in `libs/build-primitives/src/sparkles/build_primitives/resolve/libraries.d` records each `pkg-config` query and the variables `pkg-config` reads; `apps/ci/tools/plan-graph.d` records the environment it consults. Its `--check` passes oracle 20: the trace of a plan of this repository's test selection lies in its read set (D59), an edit to each of 20 files outside it leaves the plan as it was, and its 2,364 reads lie inside packages or `ci`'s invalidators (CIC5), which fail without one of them |
| BGP2 | partial: `ci test` keeps and takes plans through a fresh rooted tree, whose refusals plan again; a file holds unread by an identity taken on the handle that re-read its recorded digest, on the device of the cache's clock probe and not racily recent by it; a listing held unlisted while the directories it rests on keep their identities (each listed one whole, on the clock's device and not racily recent; each above it the same directory through no link), its identities taken on the handles that listed them again to the recorded digest, and listed again on any directory's change (a file added two levels down, removed, renamed, a hidden file, a directory replaced, a link beneath or on the way down) but not on a file's contents, and only on a cache on a known local file system; a walk that did not run to its end keeps no identities (by construction: `walkIdentified` requires the resolution's success); a file's identity found through no link in one pass per thread, else through the tree; links read through the tree; a host's table-supplied variables covered by the table's digest in the request; a `pkg-config` query unasked while program, search directories (variables, wrapper role variables, compiled-in default) lie in the Nix store, else asked again and compared; a run that creates the cache keeps its plan; the test legs' claim follows the processors, not their load, and the capacity is no part of the request; a dry run keeps nothing; the plan is kept in a binary form behind its BLAKE3 digest, and a damaged, truncated or out-of-range one plans again. Unexercised: replay of a host's (`<host>:`) query against a directory outside the store, and a link changed between planning and its identity being taken | `reusePlan`, `planBytes` in `apps/ci/src/plan_reuse.d`; `identify`, `readIdentified`, `linkTarget`, `walkIdentified`, `identifyDirectories`, `identifyEntries` in `libs/build-primitives/src/sparkles/build_primitives/resolve/tree.d`; `QueryCheck`, `planClock` in `apps/ci/src/graph_driver.d`; `nominalTestThreads` in `apps/ci/src/commands/toolchain.d`; `graph_driver.planClock.freshCache`, `ci.nominalTestThreads.loadFree`, `plan_reuse.roundTripAndChecks`, `plan_reuse.codec`, `plan_reuse.identityShortcut`, `plan_reuse.listingsByIdentity`, `build_primitives.resolve.tree.walkIdentified`, `build_primitives.resolve.tree.identifyEntries`, `graph_driver.localTimestamps`, `plan_reuse.links`, `plan_reuse.queries`; oracle `bgp2` |
| BGP3 | partial: scan summaries and layout verdicts kept beneath `<cache>/plan-summaries/<scanner>` and the build platform's store-bound `pkg-config` answers beneath `<cache>/pkg-config-answers`; a plan made with them renders as one made without (`ci test --dry-run`, the whole repository). the summaries of another scanner, untouched for a week, removed by a run that writes its own. Unexercised: that pruning | `summarize`, `encode`, `decode` in `libs/build-graph/src/sparkles/build_graph/summaries.d`; `isVersionCandidates` in `libs/d-source/src/sparkles/d_source/mentions.d`; `StoredPlanMemo`, `StoredPkgConfig` in `apps/ci/src/graph_driver.d`; `build_graph.summaries.roundTrip` |
| BGP4 | partial: each path looked up, file read and entry statted once per tree; dependency settings, declared packages, hidden edges, reached files and their facts once per plan. A fresh plan of `ci test` takes 0.87 s on pc2 and 0.76 s on an M4 Max, against 9 s before, its scan summaries and `pkg-config` answers in the store | `VfsTree` in `libs/build-primitives/src/sparkles/build_primitives/resolve/tree.d`; `ReadSet` in `libs/build-primitives/src/sparkles/build_primitives/workspace/discovery.d`; `SourceScans` in `libs/build-graph/src/sparkles/build_graph/variants.d` |
| BGP5 | partial: scanned D files recorded by planning summary and layout verdicts; an edit to a function body in `libs/versions` keeps the plan (`ci test --build-only`: 2 summaries taken again, the reads alone kept again). | `readSource`, `noteSummary` in `libs/build-primitives/src/sparkles/build_primitives/resolve/tree.d`; `summaryHolds`, `layoutVerdictOf`, `summaryOf` in `libs/build-graph/src/sparkles/build_graph/variants.d`; `planningDigest`, `verdictDigest` in `libs/build-graph/src/sparkles/build_graph/summaries.d`; `reusePlan` in `apps/ci/src/plan_reuse.d`; `build_primitives.resolve.tree.readSource`, `build_graph.variants.summaryHolds`, `build_graph.variants.layoutNames` |
| BGP6 | partial: after an edit that cannot change the plan, the kept plan is taken back; after a file added or removed, or a recipe edited, only the requests and closures that read it are made again. A change to the root recipe, a variable, a `pkg-config` answer or a link plans afresh whole. Oracle BGP6 runs 21 classes of edit, each with its revert, and sequences of them, for a whole run, a sanitized one, the pipeline's profiles with coverage, and a few packages; each plan taken back is compared with a fresh one, and covers its reads | `leavesPlan`, `PlanParts` in `libs/build-graph/src/sparkles/build_graph/cutoff.d`; `summaryLeavesPlan`, `textDigest` in `libs/build-graph/src/sparkles/build_graph/variants.d`; `HeldScans` in `libs/build-graph/src/sparkles/build_graph/variants.d`; `PartialPlan`, `planDifference` in `apps/ci/src/plan_reuse.d`; `shadowDifference` in `apps/ci/src/graph_driver.d`; `oracleBgp6` in `apps/ci/tools/graph-oracles.d`; `build_graph.cutoff.leavesPlan`, `build_graph.variants.summaryHolds.text`, `plan_reuse.planDifference`, `plan_reuse.partial`, `build_graph.variants.heldScans` |
| BGP7 | partial: a record named by request and selection, each hit with its action digest, its own facts and its groups; after an edit to `libs/versions` a run serves 499 of 751 actions and looks up the rest, and keeps a record the next run serves whole. Unexercised: the oracle matrix of edit classes | `FastHit`, `FastRecord` in `libs/build-graph/src/sparkles/build_graph/fast_path.d`; `fastPathKey` in `apps/ci/src/graph_driver.d`; `build_graph.fast_path.roundTrips`, `build_graph.execute.fastPath.partialRecords`, `build_graph.execute.fastPath.newFile`, `build_graph.execute.fastPath.fallsBackOnEachChange` |
| BGF1–BGF3, BGF5 | partial: planning's reads; BGF1's action directories and the store are E3's | `rootedTree`, `VfsTree` and `TreeFault` in `libs/build-primitives/src/sparkles/build_primitives/resolve/tree.d`, `readWorkspace` in `libs/build-primitives/src/sparkles/build_primitives/workspace/discovery.d`: every recipe read, probe and listing through the capability VFS on BGF2's roots, each opened once, a listing a fileset resolution from its root (D55), each link crossed recorded with its target and an escaping one failing the plan (D59). Oracle 24 steps 1–4 pass in `apps/ci/tools/plan-graph.d` |
| BGF4, BGF6 | partial: the store publishes by `renameAt` within the cache root, writes records, manifest lists, preimages and digest records with `writeFileAtomic`, and removes trees with `removeTree`; a link at an output or at any directory above it makes the entry corrupt, found without reading through it; the digest cache's tuple and BGK7's stat proxies come from `Stat` with identity and change time requested; oracle 24 steps 5 and 6 are E3's | `Store.find` and `linkIn` in `libs/build-graph/src/sparkles/build_graph/store.d`, `digestOf` in `libs/build-graph/src/sparkles/build_graph/execute.d` |
| Invariant 7 | partial: planning: a coverage fallback's plain compile has the plain test's id, arguments and outputs (oracle 14); one stored result serving both is E3's | `CoverageAttempt` and `planActions` in `libs/build-graph/src/sparkles/build_graph/actions.d`, checked by `apps/ci/tools/plan-graph.d` (`--check`) |
