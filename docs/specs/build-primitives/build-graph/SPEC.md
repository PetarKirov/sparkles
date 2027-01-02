---
status: draft
owner: sparkles:build-primitives
reviewed: 2026-11-01
---

# `sparkles:build-primitives` build graph — Specification

## Abstract

The build graph compiles the packages of a dub monorepo directly, without
running dub. Each library is compiled once per distinct configuration, and the
result is reused by every package, test and application that needs it, across
every git worktree on a machine. The graph reads the packages' `dub.sdl` recipes
itself and turns each requested build into compile, archive, link, generator
and test actions. It keys every action by the content of what it reads,
including what it looked for and did not find. The same graph runs on a local
executor with a shared content-addressed cache, or lowers to Nix derivations so
that remote builders and binary caches can execute it.

## Introduction

A Sparkles CI run tests about sixty dub packages and builds a dozen
applications and many examples. Almost all of them depend on the same few
libraries: `sparkles:base`, `sparkles:wired`, `sparkles:event-horizon` and
`sparkles:ui`. A developer typically has several git worktrees of the
repository checked out at once, each holding a nearly identical tree.

dub cannot share that work:

- Its build identifier hashes the absolute paths of a package's sources, so the
  same library under a second worktree, or a second `DUB_HOME`, is compiled
  again.
- Its staleness check compares modification times only, so copied or restored
  trees rebuild needlessly or, worse, skip a needed rebuild.
- Several `dub test` processes sharing one `DUB_HOME` race on its package
  database.

The repository's workarounds show the cost. CI tasks were specified with a
private `DUB_HOME` each, which recompiles `sparkles:base` once per dependent.
The Nix example builder copies every source tree to one fixed path and
flattens every timestamp so that one cache bundle can be reused.

This library takes over the part of dub that decides _what_ to compile and
_whether_ it is already compiled. It resolves each package's recipe into
explicit compiler invocations. It identifies each library build by everything
that changes its object code, which this document calls its
[_variant_](#3-variants). For every compile, it records the exact set of files
the compiler read and the search paths it found empty. An action whose recorded
inputs are unchanged is never repeated, whichever worktree, directory or
machine asks for it. Recipes stay dub recipes: humans, editors and `dmd-lsp`
keep using dub on the same files, and dub itself is the oracle the resolver
must agree with.

The build graph does not download or resolve registry packages; their pinned
sources come from the repository's dub lockfiles. Which packages a command
selects, how tasks are reported and how many run at once belong to the
[task DAG](../task-dag/SPEC.md), whose executor runs this library's actions.
The graph declares test actions and the conditions under which a test result
may be reused, but owns no test policy. A per-module compilation mode, a
remote-execution protocol of its own, and a general workflow language are out
of scope. So are:

- **speculative execution:** the plan is static, so the graph has no
  unresolved discovery to speculate on;
- **a resident compiler process,** unless its state enters no key and
  removing it leaves every output identical;
- **build provenance,** which would record an action's terminal inputs beside
  its result, never inside its key.

Section 1 states the invariants. Sections 2–4 define recipe resolution,
variants and the action graph; §5 the action key and the input manifest; §6 the
shared store; §7 generators; §8 toolchain identity; §9 test actions and result
reuse; §10 the Nix backend; §11 the public surface; §12 file-system access.
Delivery order lives in
[PLAN.md](./PLAN.md), oracles and evidence in [testing.md](./testing.md), and
the choices behind each section in [decisions.md](./decisions.md).

## 1. Invariants

1. **An action is a pure function of its key.** Two actions with equal keys
   produce interchangeable outputs. Anything that can change an output is in
   the key, or the action is not cacheable.
2. **No ambient input.** An action runs with an explicit argument vector,
   working directory, environment and compiler configuration file. It inherits
   nothing its key does not cover.
3. **Outputs do not name their worktree.** No cached output embeds the
   absolute path of the worktree that built it, unless the action's key
   includes that path.
4. **dub agrees.** For every package and request in scope, the resolver's
   settings equal what dub resolves, except where [decisions.md](./decisions.md)
   records an intentional divergence.
5. **Reuse never changes a verdict.** For a deterministic action whose key
   covers everything it reads (§5), on storage that meets the store's
   assumptions ([memory model §5](../../store/memory-model.md)), a cache hit
   and a cold build of the same key report the same diagnostics, exit
   status and outputs, except for a failure whose cause left no trace `ci`
   can see (BGA9's one residue: an `ENOMEM` that killed nothing, an I/O
   error the compiler met itself, a shortage between two disk samples).
   Such a failure is cached, says it was replayed (BGS8), and `ci cache
remove --key` cures it. An action that is not deterministic is outside
   this invariant: two producers of one key that made different bytes are
   reported, and the winner is what hits return (BGS3), as is a result
   whose bytes changed before its publisher read them (store ST8).
6. **The source tree is read, never written.** Generated files live in action
   outputs.
7. **A result is keyed by its action's inputs, never by graph edges.** An edge
   decides whether an action runs, not what it produces. A fallback compile
   that runs only after another action failed shares its key with the same
   compile run unconditionally.

## 2. Recipe resolution

A **recipe** is a package's `dub.sdl`, read through `sparkles.wired.sdl`, or a
registry package's `dub.json`. Resolution turns a recipe, a selected
configuration, a build type and a platform into **resolved settings**: the
ordered source files, import paths, C import paths, string import paths,
versions, debug versions, dflags, lflags, libraries and target properties that
a compiler invocation needs.

The recipes **in scope** are the root recipe's sub-packages, the registry
packages they depend on, and the single-file packages that `apps/ci` builds
(BGR6). Any other recipe in the tree is out of scope until a consumer requests
it. The reference semantics are dub's, at the revision the flake pins.

**BGR1: Typed recipe reading.** The resolver **must** read recipes through the
repository's typed schema (`sparkles.build_primitives.dub_manifest`), from SDL
and from JSON. It **must** reject a directive the schema does not name, with a
diagnostic naming the file, line and directive. dub's `x:` extension tags are
the only directives that are read and ignored.

**BGR2: Supported directives.** Resolution **must** support every directive,
attribute and form the recipes in scope use. A directive outside the supported
set is a resolution error. The supported set is listed in
[testing.md](./testing.md#the-recipe-vocabulary), generated by scanning the
recipes in scope and checked by oracle 1. It includes at least:

- the package, dependency and sub-package forms: inline `subPackage` blocks,
  the `:name` shorthand, and `dependency` with its `path`, `version`,
  `repository`, `optional`, `default` and `platform` attributes;
- configurations, top-level `platforms`, build types resolved against the
  request's root recipe, and `toolchainRequirements`;
- every build setting, each with dub's platform matching (the `platform`
  attribute in SDL, the name suffix in JSON);
- an empty `sourcePaths`, and dub's glob forms in file lists;
- dub's variables (`$PACKAGE_DIR`, `$ROOT_PACKAGE_DIR`, `$<NAME>_PACKAGE_DIR`,
  `$ARCH`, `$PLATFORM`, `$PLATFORM_POSIX`, `$BUILD_TYPE`, `$DUB`, `$DUB_EXE`,
  `$DC`, `${…}` and `$$`), and environment references. An environment variable
  a value names is an input of every action whose settings contain it.

**BGR3: dub's configuration steps.** Resolution **must** reproduce the steps of
dub's `ProjectGenerator.configurePackages`, in dub's order:

1. **Collect targets.** A `sourceLibrary` dependency is folded into each
   consumer, merging all of its settings, and a non-executable target drops
   its `mainSourceFile` from its sources.
2. **Down:** from each dependent to every dependency, its versions and debug
   versions, the build options dub classes as inherited, and the dflags dub
   classes as ABI-critical (`filterABICriticalFlags`).
3. **Across:** a `Have_<package>` version, its name sanitized as dub does, for
   each package a target incorporates and each direct dependency.
4. **Up:** from each dependency to its dependents, dflags, versions (so
   `Have_` versions reach every transitive dependent), debug versions, version
   filters, import, C import and string import paths, injected source files,
   and, from library targets, libraries, frameworks, lflags and linker files.
5. **Override string imports** from dependents, as dub does.
6. **Build type:** add the build type's settings to every target, remove the
   `unittests` option from non-root targets, and extract build options from
   the dflags.

Downward versions are pruned per BGV1. A build option selects the divergent
mode of [D13](./decisions.md#d13-prune-downward-inherited-versions-accepted)
instead: a dependent's configuration-level versions and debug versions do not
pass down, and resolution rejects a dependency whose sources test one. Both
modes pass build-type options and ABI-critical flags down, and the mode is part
of every variant key.

**BGR4: Registry packages.** A dependency that is not an in-tree sub-package
**must** resolve to the source the repository's dub lockfiles
(`nix/dub-lock.json` and `nix/ci-dub-lock.json`) pin:

- **With Nix:** the source is a store path fetched by the lockfile's hash.
- **Without Nix:** it is fetched by the lockfile's URL into the build store
  (§6) and verified by the lockfile's hash. An archive is checked against its
  flat SHA-256, and a git checkout against its NAR hash, which the build graph
  computes itself.

A path dependency a package states at its top level stands for its package
below that package: a dependency below it that asks for the package by
version resolves to that path, and no lock is asked, as dub selects it. A dependency missing from the lockfiles is a resolution error, and so is a
locked source that a version range or repository pin naming it does not
admit: every one, from every package depending on it, at the top level or in
any configuration, whichever configuration the request builds. The resolver
never resolves a version against a registry. An `optional` dependency is used
exactly when the lockfiles pin it, or when it is a sub-package of its
dependent's own package, whether or not it is `default`
([D46](./decisions.md#d46-an-optional-dependency-follows-the-locks-proposed)).

**BGR5: Library resolution.** `libs` entries **must** resolve through
`pkg-config` at planning time, with dub's rules: the `lib<name>` fallback, the
split of the results into compiler and linker flags, and the `-P` prefixing of
preprocessor flags.

- **Executable and dynamic-library targets:** these receive the results, as
  dub gives them.
- **Library targets:** these also receive the `--cflags` results of their own
  `libs` for their compiles. dub gives them none, and the divergence is
  recorded in
  [decisions.md](./decisions.md#d17-library-targets-see-their-own-c-headers).
- **Separated operands:** a preprocessor option written apart from its
  operand (`-isystem /x`) keeps it, joined into one flag (`-P-isystem/x`).
  dub keeps the option and drops the operand, and the divergence is recorded
  in
  [decisions.md](./decisions.md#d45-a-preprocessor-option-keeps-its-separate-operand-proposed).

The resolved flags, the digests of the `.pc` files consulted, and the libraries
the link flags resolve to are inputs of the actions that use them. A library
that resolves to a store path may be identified by that path. BGK9 adds what
the searches did not find.

**BGR6: Single-file packages.** A D source file with an embedded `dub.sdl`
recipe (`/+ dub.sdl: … +/`) **must** resolve as a package whose recipe is the
embedded one and whose only source is the file. In-tree dependencies it names
by version, rather than by path, resolve to the in-tree package when the
requester asks for that rewrite, as documentation examples do.

**BGR7: The oracle.** Resolution **must** agree with dub on every resolved field,
for every package and request in scope (see
[testing.md](./testing.md#oracle-1-dub-agreement)). Fields before library
resolution are compared with `dub describe`. Fields after it, and anything else
`dub describe` does not expose, are compared with dub used as a library. A
disagreement fails the gate. Accepting one is a decision record, never a silent
exception.

_Rationale:_ an independent resolver is what removes dub's path-hashed and
mtime-based behaviour from the loop, and an oracle is what keeps it from
silently drifting into a different build system.

**BGR8: No hidden source edges.** A package in scope **must not** reach into
another package's directory through `importPaths`, `sourcePaths`, `sourceFiles`,
`stringImportPaths`, `cImportPaths` or `cSourcePaths` without a `dependency` on
it, in any configuration. Resolution reports each violation, naming the recipe
line and the package reached. There is no exception: the test runner runs out
of process, so a test binary links only its shim and no package
source-includes its implementation. TRD1, TRD9 and TRM8 in
`docs/specs/test-runner/` define that model.

## 3. Variants

A **variant** is one way of compiling one package. Two builds of a package are
the same variant exactly when they produce interchangeable object code.

**BGV1: The variant key.** A variant **must** be identified by:

- the package;
- its configuration, including one chosen by a consumer's `subConfiguration`;
- its role (BGV2);
- its resolved build options and flags, including coverage instrumentation,
  sanitizers and optimization, after inheritance (BGR3) and algebraic `dflags`
  canonicalization (BGA6, D64);
- its versions and debug versions after inheritance, pruned as below;
- the inheritance mode (BGR3);
- the toolchain identity (§8);
- the host platform (BGH3).

Two requests that resolve to equal variant keys **must** share one set of
actions.

A request **may** carry a profile (`RequestProfile`): flags every compile and
link of its variants takes after the recipe's, such as a sanitizer's, and,
for its root, the variables its tests run with and the legs they run in. The
flags are in each variant's key and every compile and link of it takes them
after the recipe's (a test runner's own probe compiles do not), so a
profiled request's variants, its dependency libraries' included, are keyed apart from an unprofiled
one's and share no action or stored result with them; the variables and legs
change only its tests' actions. Two requests whose roots resolve to one
variant with different variables or legs **must** fail planning.

**Pruning.** A downward-inherited version or debug identifier **must** be kept
only if a file the variant's compile can **reach** **mentions** it. Mentioned
means it appears in a `version (…)` or `debug (…)` condition, or in a
`version = …` or `debug = …` assignment:

- in a reachable D source file, read as D tokens;
- in any file under a string import root, whatever its extension, read as
  text.

The reachable D files are the variant's own source files and, transitively,
each module one of them imports, found under its import roots in the order
the compiler searches them. An import counts wherever it appears, under any
`version` branch and inside any function body. A reachable file with a
`mixin` whose string literals, joined, contain the word `import` makes every
D file under the import roots reachable.

The scan has these further rules:

- **Scanned at plan time:** the scan runs during planning, over the files
  present then, and the digest of the scanned file listing is part of the
  declared key (BGK1). A new file that mentions an identifier therefore
  re-plans the variant.
- **Generated roots:** a root filled by a generator (§7) is not scanned. A
  variant with such a root keeps every inherited identifier.
- **Conditions built as strings:** a variant **must** keep every inherited
  identifier if, in a reachable D file and outside a `unittest` block, the
  string literals of one `mixin`'s
  arguments, joined in order, or the string literals that initialize one
  manifest constant (`enum`), contain `version` or `debug` followed by `(`,
  with optional whitespace between them. Planning reports each such `mixin`
  or constant. The one exemption is the `mixin` in
  `sparkles.base.meta.isVersion`, whose arguments the next rule checks.
- **The `isVersion` lint:** planning **must** fail on a use of
  `sparkles.base.meta.isVersion`, outside a `unittest` block, whose argument is
  not a string literal naming one of D's predefined version identifiers. It
  names the file and line. A use is found by resolving the template's name
  through the module's imports, including selective and renamed imports and
  `sparkles.base`'s public import of `sparkles.base.meta`. A `unittest` block
  compiles only in its own package's test root, which inherits nothing.

_Rationale:_ dub passes a test root's versions down to every dependency, so
without pruning, any root with a configuration-local version forks its whole
dependency closure. Version identifiers are module-local in D, so an identifier
no file the compile can reach mentions cannot change the object code. A
`mixin` writes a condition that no file spells out, which
[D34](./decisions.md#d34-pruning-sees-string-imports-and-mixed-in-conditions-accepted)
handles.

**BGV2: Roles.** A variant has one of these roles:

- **Test root:** the variant a package's unittest binary compiles its own
  sources in, with `-unittest`, in the configuration dub's test runner copies:
  the one the request names, as `dub test -c` names it, else the package's
  `unittest` configuration, else its first library configuration, else its
  first executable one.
  - **Custom runner:** if that configuration is `unittest` and its target type is `executable`,
    the configuration is a custom test runner. Its `mainSourceFile` is kept and
    no test-root module is generated.
  - **Generated entry point:** otherwise its `mainSourceFile` is excluded, and
    a generated test-root module (§7) gives the binary its entry point. The
    module imports the package's own sources only, with no `sourceLibrary`
    files, skipping every `package.d` and the `mainSourceFile`. It names each
    module by its parsed `module` declaration, as dub does.
- **Dependency library:** the variant a dependent links against. It uses the
  package's library configuration under the requester's build type, with
  `-unittest` removed, as dub does for every non-root package.
- **Application:** a root compiled for shipping, with dependency libraries of
  the same build type: an executable, or a shared library (`dynamicLibrary`)
  that a program loads, such as an Android app's NativeActivity library. A
  shared library is linked `-shared`, its own code position independent,
  named as dub names it for its host (`lib<name>.so`), and given its file
  name as its `DT_SONAME` (on Darwin, `@rpath/<name>.dylib` as its install
  name) before the recipe's linker flags, as dub gives it. A Windows DLL is
  refused: its exports come from LDC's `-shared` compile defaults, which a
  graph that compiles before it links does not reproduce, so dub builds it.

A package that other selected packages depend on is therefore built at least
twice when its tests run: once as a test root and once as a dependency
library. A package nothing selected depends on is built only in its root role.

**BGV3: Source libraries are not compiled alone.** A `sourceLibrary` package
**must** never produce a compile action of its own. Its sources are part of
each consumer's compile and take that consumer's variant, so they compile with
`-unittest` inside a test root. It may own generate actions (§7).

**BGV4: The unittest layout rule.** In a package compiled as a dependency
library, `version (unittest)` **must not** change anything a dependent's
compile or link can observe, outside `unittest` blocks. That covers:

- a declaration visible outside its module (`public`, `package` or
  `protected`), at any level;
- an aggregate member of any visibility: a field, field initializer, virtual
  method, destructor, postblit or copy constructor;
- an `enum` member or value, or an `alias` target;
- any `version (unittest)` inside a template, or inside the body of a function
  whose body a dependent compiles: an `auto`-returning or attribute-inferred
  function, or one marked `pragma(inline, true)`;
- a module-scope import of a package that the library configuration does not
  depend on.

A `private`, non-template, module-level declaration that only the module's own
`unittest` blocks use is exempt. Without `-unittest` such a declaration does
not exist, so code outside the tests that used it would not compile as a
library: a `version (unittest)` with no `else` branch is how the lint tells
it. The rule also applies to a `sourceLibrary` compiled into both a test root
and a dependency library of one binary. A module that is `version (unittest)`
throughout belongs in the test root alone, outside the library configuration.

_Rationale:_ `-unittest` turns on `version (unittest)` in every module a test
root imports, including its dependencies' modules. A test root then sees a
different declaration, layout, mangled attribute set or template instance
than the dependency library it links against was compiled with. The linker
merges template instances across the two, so a template's test-only branch
also leaks into library code.

**BGV5: The layout lint.** Planning **must** report every violation of BGV4 in
the packages it plans, naming the file and line, and **must** fail the plan on
one in a package of the repository. A violation in a registry package, or in
a clone outside the tree or in a `.deps` directory that a single-file package
names by path, is reported and does not fail it: this repository cannot fix
it. The lint works on the parsed
module before conditional compilation is resolved, so it sees both branches of
every `version (unittest)` and every uninstantiated template body. Only the
import rule reads the variant's own versions: an import in a branch of a
user-defined `version` the variant does not compile is not the library's.
See [D58](./decisions.md#d58-the-layout-lint-gates-in-tree-packages-accepted).

## 4. The action graph

An **action** is one tool invocation with declared inputs and outputs.

**BGA1: Action kinds.** The graph **must** use exactly these kinds:

- `compile`: one compiler invocation over all of a variant's own modules;
- `archive`: a static library from compile outputs;
- `link`: an executable from objects and archives;
- `generate` (§7);
- `test` (§9).

A kind outside this list is an error.

**BGA2: One compile per variant.** A library or root variant **must** compile
its own modules in one compiler invocation. A dependent's compile reads its
dependencies' sources through import paths; it does not wait for their
archives. A link action waits for the archives it links.

**BGA3: Declared outputs.** Every action **must** declare the outputs it
produces, relative to an action-private output directory on the store's file
system. A declared output is a file or a directory tree; a generator whose
file names depend on its inputs declares its output directory. The action
**must** fail if it produced an output outside its declarations, or did not
produce a declared one. Files it writes into its measurement directory
([observability OBD8](../../ci/observability/SPEC.md#_11-run-records)) are not
outputs.

**BGA4: Explicit environment.** Every action **must** run with the environment
its key declares (invariant 2). That environment is complete, not a change to
the executor's own: an ambient `DFLAGS`, `CC`, `NIX_CFLAGS_COMPILE` or any
other variable is not inherited. A caller that wants extra compiler flags
requests them as variant options. The declared environment **must**:

- set `SOURCE_DATE_EPOCH` to a fixed value, so that `__DATE__`, `__TIME__` and
  `__TIMESTAMP__` do not follow the clock, in D and in ImportC sources;
- fix the variables that change diagnostics (`TERM`, `NO_COLOR`) and the
  target (`MACOSX_DEPLOYMENT_TARGET`);
- set `PATH` explicitly, empty for `compile`, `archive` and `link` actions.
- set `TMPDIR` to the action's own measurement directory, since the C driver
  an LDC link runs writes temporary files there
  ([D39](./decisions.md#d39-a-spike-on-write-and-network-isolation-accepted)).
- set `ZERO_AR_DATE=1` for a Darwin link, since ld64 otherwise records each
  object file's modification time in the debug map (its `N_OSO` entries),
  and an object written again with the same bytes would change the binary.

A compile or link **must** name its C compiler driver and its linker by
absolute path (`-gcc=` and `--linker=` on LDC). They are the files toolchain
identity covers (BGT1), so the compiler cannot pick another from a search
path. An action passes no `@file` response file, because LDC reads an
environment variable of the same name instead when one is set.

_Rationale:_ with a `PATH`, LDC finds `cc` by searching it, so toolchain
identity could hash one driver while the compiler runs another.

**BGA5: Relocatable invocation.**

- **Working directory:** a compile action **must** run in the repository root,
  passing sources and in-tree paths as root-relative paths.
- **Prefix map:** with a compiler that supports it, the action **must** map the
  absolute repository root, without a trailing separator, to `.` in debug
  information, `__FILE__`, `__FILE_FULL_PATH__`, coverage registration and the
  C preprocessor's output (`--ffile-prefix-map=<root>=.` on LDC,
  `-ffile-prefix-map=<root>=.` on the toolchain's DMD, D63). So every
  in-tree path the outputs record is relative to the root, such as
  `./libs/base/src/…`, and so is the debug information's compilation
  directory, which is the root itself. Store paths name no worktree, so this
  map leaves them alone; BGA11 maps the toolchain's for another reason.
- **Generated test root:** a test root's compile **must** map its generated
  module's directory, which lies in the run directory, to `generated`, and on
  LDC **must** pass that module before every other source. LDC names a single
  object's LLVM module after the last source it emits code for, and no prefix
  map reaches that name, which AddressSanitizer and ThinLTO store in the
  object. So the object is the same in every run. AddressSanitizer reports
  that one name, relative to the root, as the file of every global variable in
  the object, whichever file defines it. The exception is a root with no other
  source that LDC emits host code for (none, only `.di` files, or only
  `@compute` device modules): its object still names the run directory there.
- **Fallback:** with a compiler that cannot map them, the repository root's
  absolute path is part of the action key.

**BGA6: Argument normalization.** Every lowered `ProcessAction`'s argument
vector **must** pass through two deterministic normalizations before execution
and before entering its key (§5):

1. **Algebraic `execv` canonicalization ($\pi$):** for recognized toolchain
   executables (`ldc2`, `dmd`), `argv[1 .. $]` is reduced to its canonical normal
   form over `sparkles:core-cli`'s `ArgvSchema` (D64). Without a barrier, $\pi$
   maps `argv[1 .. $]` into $\text{Sets}(\text{commutative}) \times
   \text{LastWins}(\text{overrideGroup}) \times \text{Tail}$, where
   `firstWinsOrdered`, `ordered`, and positionals share one ordered tail (so
   `-I=a -L-lfoo` and `-L-lfoo -I=a` stay distinct). Specifically: alias/separator
   desugaring, deduplicated sorted `commutative` flags (`-lib`, `-c`, `-oq`,
   `-singleobj`, `-cleanup-obj`, `-linkonce-templates`, `-cov`, `-cov=ctfe`,
   `-fdmd-trace-functions`, `-v`, `-o-`, `-lowmem`, `-shared`, `-d-version=*`,
   `-d-debug=*`, `-fsanitize=*`, LDC `-preview=*`/`-revert=*`, DMD `-gs`,
   `-profile`, `-profile=gc`), `lastWins` override groups (`-O0`..`-O3`/`-Os`/`-Oz`,
   `-w`/`-wi`, `-d`/`-dw`/`-de`, `-g`/`-gc`/`--gline-tables-only`, `--linker=*`,
   `-checkaction=*`, `-boundscheck=*`, `-mcpu=*`, `-mtriple=*`, `-gcc=*`,
   `-of=*`, `-od=*`, `-fvisibility=*`, `-relocation-model=*`, `-flto=*`,
   `-mexec-model=*`, `--cov-increment=*`, `-enable-inlining`, `-enable-color`,
   DMD `-color`, and LDC
   `--makedeps=*`/`--makedeps-probes=*`/`--makedeps-absent=*`/`--makedeps-digests=*`),
   and the shared tail of `firstWinsOrdered` search paths (`-I=`, `-J=`,
   `-P-I`/`-P=-I`, `-L-L`) and exact-order `ordered` sequences
   (`--ffile-prefix-map=`, `--fdebug-prefix-map=`, `-mdcompute-targets=*`, DMD
   `-preview=*`/`-revert=*` and `-makedeps=*`, `-L-l`, `-L*`, `-P-D*`, `-P-U*`,
   `-Xcc`, `-conf`, positionals). Any unrecognized flag, response file (`@file`),
   `--`, or explicit `=val` on a non-`lastWins` boolean toggle acts as a
   soundness barrier, keeping itself and all subsequent tokens verbatim in
   order. Unrecognized executables keep their raw `argv` unchanged.

   **Laws and guarantee:** $\pi(\pi(x)) = \pi(x)$ holds for all $x$;
   $\pi(xy) = \pi(\pi(x)\pi(y))$ holds only when $x$ contains no barrier and the
   split falls between complete flags (with barriers, equal canonical form is
   not a congruence). Soundness is one-way: $\pi(x) = \pi(y) \implies
   \text{Outputs}(x) = \text{Outputs}(y)$ (the converse is not promised),
   except that a diagnostic the compiler would emit once per repeated flag may
   appear once instead of repeatedly (BGA7 counts diagnostics as outputs; since
   the build executes only $\pi(\text{argv})$, stored diagnostics always match
   what ran).

2. **Relocatable placeholders:** before an action's argument vector enters its
   key (§5), the absolute repository root **must** be replaced by a fixed
   placeholder, the action's private output directory by another, and its
   measurement directory by a third. So a prefix-map argument naming a worktree
   hashes equally in every worktree.

**BGA7: Diagnostics are outputs.** An action's standard output, standard error
and exit status **must** be recorded with its outputs and replayed on a cache
hit (invariant 5). That includes a hit on a failed action that BGA9 publishes.
They are the driver's, not the action's, so they **must** be kept outside
the action's output namespace: a result holds them in a `diagnostics` file
beside `record` and `out/`, its size and digest in the record (an empty
stream recorded as size 0), and a run puts them beside its output directory,
never in it. The record names them in one line,
`diagnostics <digest> <size>`, after its status; a run keeps them as `diagnostics/<id>/output.log`
beneath its run directory, beside `out/` and `measure/`, the process
driver's spill file beside them. A blob (BGS13) keeps none; every other
result the graph publishes keeps them, a success's too, and a record of a
graph result without the line is no result of this format. An action may
then declare any output name, `output.log` included.

- **The transcript:** a result's `diagnostics` holds each line the action
  printed, in order, as one record: a tag, `o` for standard output and `e`
  for standard error, upper case for a final line that did not end, a
  space, then the text with `\` written `\\`, a line feed `\n` and a
  carriage return `\r`, and a line feed. Nothing else is a record: a raw
  carriage return, or a `\` before anything but `\`, `n` or `r` or at the
  record's end, makes the bytes no transcript, so a transcript has one
  encoding. That is the process driver's
  spill format, so a replay says each line on the stream it came from and
  ends it only if it ended. A run's `output.log` is the plain text: each
  line's text, a line feed after each that ended. The transcript is format
  8's (BGS10): format 7 kept the plain text, and some bytes read as
  both, `e hello` a line on standard output in one and `hello` on standard
  error in the other. So a change to the transcript's encoding is a new
  format, which a key names (BGK1): a result of format 7 is another key's,
  and is never replayed as a transcript.
- **Capture:** publication takes them from the driver's spool: its memory,
  or its spill file read back only while it holds exactly the bytes the
  driver wrote, by length and digest, so a spill file the action shortened
  or altered publishes nothing. A spool that lost a line (none could be
  spilled), a write to its spill file that failed, a line cut at the
  framer's cap, and a spill file that does not read back leave the
  transcript partial: the action then publishes nothing, while its outputs
  are checked, digested and serve its consumers as any unpublished action's
  do. A result keeps at most 64 MiB of transcript (`maxDiagnosticsBytes`):
  a longer one is partial too, and a spilled one is not read back at all,
  so a longer output is never held whole. A record naming more is no
  record of result format 10, and every reader reads no more of a `diagnostics`
  file than its record names and one byte over, so a file grown in place
  is a mismatch found without holding it; publication's seal hashes the
  file as it reads it. A record file of format 10, a result's or a digest
  record, holds at most 256 MiB
  (`maxRecordBytes`), a digest record's copy of its diagnostics included:
  every publication of a record, a blob's included, refuses one that,
  with that copy, would be longer, and eviction writes no such digest
  record: a generation whose record and copy would be longer moves with
  none. So no reader refuses a record the store installed. A reader reads no more of a record file than that and one
  byte over, so a longer one is damaged, found without holding it, but
  for one whose version line names another format, which that format may
  allow, read by the one grammar every reader reads a version line by
  (`format`, any number of digits, a line feed): it is judged as any record of another format is
  ([store ST16](../../store/memory-model.md#_4-6-lookup-outcomes)), whole
  when its `end` line is the digest of its bytes, which the reader streams
  and never holds. A copy is judged by
  its length before it is decoded. The run's copy of a transcript
  not kept whole is what the spool still holds, its tail. A forced end of
  file, a descendant holding the action's pipe open past
  the driver's drain window ([event-horizon §13.7](../../event-horizon/SPEC.md#_13-7-timeout-cancellation-drain-and-reap-m19)),
  ends the capture at the window's expiry: every read of the pipe made
  before it, a final line that did not end included, is the transcript,
  and what the descendant writes after it is no output of the action,
  whose run has ended. A forced end of file that cannot know bytes it
  missed were written after it, a reader that stopped at it short of its
  stream's end (held by a full relay with bytes, owed a read of bytes or
  one to retry, or waiting to retry) or a read outstanding at it, or done
  too near it to order, that returned some
  ([§13.6](../../event-horizon/SPEC.md#_13-6-line-framing-and-stream-ordering-m19)),
  leaves the transcript partial. A digest-only producer remade for a consumer (BGS5) runs as its own
  run would: supervised, under its own memory limit
  ([task-DAG TDM20](../task-dag/SPEC.md)), its redacted environment values
  masked in every line before the line is kept, and its lines framed and
  spooled. What it uses is measured as no action's: neither its own task's,
  which was served, nor its consumer's. A remake killed at its limit is that
  verdict, whatever its leader's status: its consumer fails, saying the
  producer, its limit and its peak.
- **Replay:** every hit replays them as the action's output: an ordinary
  hit, a whole-run record's (BGS12), a digest record's (BGS5) and a failure
  BGA9 publishes, the same way; what the run shows of them is the
  reporter's policy. A run writes its `output.log` for every action that
  ran or was served and said anything, without a flush, since nothing rests
  on it after a crash, and whatever is published: from what it ran, from the hit,
  or from the winner it adopted (BGS3), an in-process handler that threw
  included. A failure to write it is said, but for such a handler, whose
  throw is what the run reports. The copy is written when the
  action ends and written again once a winner is adopted: a run stopped
  between the two, or whose second write failed, keeps the action's own
  transcript beside its link to the winner, so the copy says what the
  action printed, and the verdict is the linked result's, but for a loser
  that failed and adopted a success, whose own failure stands (BGS3). It
  and the spill file are made beneath the run's `diagnostics/` as the run
  opened it when it started, through its own run directory, without
  following a link at it or below it, so what is put at its name later
  takes neither elsewhere, a link put in place of an action's diagnostics
  directory refuses the copy, said, and takes nothing elsewhere, and a run
  that cannot open it spills nothing.
- **Validation:** a diagnostics file missing, of another kind, cut short or
  of another digest in a generation proven in place is corruption (BGS6);
  one whose stat, open or read fails is `unreadable`. Every reader, a
  lookup, a borrow, an inspection, an eviction and verification, reads
  them through their end, an empty file too, so a hit, on a failure above
  all, is served only when its diagnostics were read whole, and a read
  failure is never taken for an empty stream. Every result the graph takes is
  judged alike, before a line of it is replayed and before it serves a
  consumer: an ordinary hit, a whole-run record's (BGS12), a digest record's
  (BGS5) and a winner it would adopt (BGS3) each holds the action's declared
  key, its declared outputs (a failure only its key and status, as BGS6
  says), and diagnostics that decode whole as a transcript. A whole-run hit's
  run link may be made before that judgment, and is removed when the result
  is refused (BGS12).

Testable: a generator that declares `output.log` and
writes other text to standard error keeps both, on a hit and on a digest-only
producer's re-execution (BGS5); a cached failure whose diagnostics file is
missing is not replayed; a success's hit replays its lines on their streams,
an unended one unended, on an ordinary and a whole-run hit; a line cut at
the framer's cap publishes nothing; a remade producer's redacted value
appears in no diagnostics.

An action's measurements are recorded beside its diagnostics, outside every
key and every declared output
([observability OBD8](../../ci/observability/SPEC.md#_11-run-records)).

**BGA8: Graph exposure.** The build graph **must** expose its actions as task
nodes with stable ids, typed actions and resource claims, so that the task-DAG
executor can run them (see [task DAG](../task-dag/SPEC.md)). Their form is
the one [observability OBD2](../../ci/observability/SPEC.md#_11-run-records) states,
so that measurements line up across toolchain bumps; BGA8 adopts it at E2
(see [PLAN.md](./PLAN.md)). Edges between actions are ordinary `onSuccess`
task edges. Every action but a `test` looks its result up first (task-DAG
TDM7): it is charged its claim only when the lookup misses and it executes,
so the lookups of a run whose lookups hit run together, up to the run's
capacity at once, as their prerequisites and file claims allow. The default
weights are:

- `compile` 1, since one LDC compile runs one thread (task-DAG TDM10);
- `archive` 1;
- `link` 2;
- `generate` 1;
- `test` 2.

A `test` action **must** pass, as the test runner's maximum thread count, the
weight a run admits of its claim (the claim clamped to the run's capacity), or
the thread count its caller binds in its place, which may exceed the claim
(`ResourceClaim.threads`; ci CIC11), and a `link` action its claimed weight as the linker's thread count (`--threads`
on `ld.lld`). The plan names a test's thread count by a placeholder that the
run replaces as it lowers the action, so neither the action's key nor a kept
plan (BGP2) changes with the capacity, which follows the host's load. The
count selects no test: through the runner core every non-serial test runs on
a worker whatever the count, and a test that needs the process to itself is
`@serial`, run after the others whatever the count
([test-runner TRS2](../../test-runner/process-model.md#_5-scheduling-and-coverage)). A test's
key holds the placeholder, not the count: a verdict reused under BGX3 stands
for every count, as the tests it selects do.

A node's label is `<kind> <package>:<role>`, a test leg's name after the role,
and the first six digits of its variant key (`compile doc-view:test-root
48f533`), the name a transcript gives it ([task DAG TDO3](../task-dag/SPEC.md)).
A `test` node's output policy is `lastLineOnSuccess`, so a passing leg shows
its summary line; every other node's is `tailOnFailure`, so a build action's
output (deprecations, cache notes) shows only when it fails. What the build
graph reports of an action whatever its outcome is a notice
([task DAG TDM21](../task-dag/SPEC.md)), which every policy shows: a
publication that failed (BGS2), a nondeterministic result (BGS3, BGS5), a
corrupt entry a lookup discarded (BGS6), a replacement that waits for a lease
(BGS7), an input edited during a compile (BGK7). A line that explains a failure, such as a read outside the declared
roots (BGK8), stays among the action's lines, which the failure shows. So
does a cache note (a miss's explanation, a result a digest record serves),
which only explains an outcome; the run's statistics record both (BGS5,
BGS8).

**BGA9: Which results are published.** A result **must** be published only for
an action that ran to completion and exited on its own:

- **`compile`, `archive` and `link`:** with a zero exit status and its
  declared outputs (BGA3), or with a failure the allowlist below admits. A
  failed compile is keyed by the manifest its dependency output lists, as a
  successful one is, or conservatively (BGK6) when the compiler writes none.
  A hit on it replays the failure (BGA7), so a deterministic error is not
  compiled again.
- **`generate` and `test`:** with a zero exit status only. A test's result is
  published only when BGX3 allows it to be reused. A failed test is never
  replayed from the store: it runs again.

**The failure allowlist.** A failed `compile`, `archive` or `link` **must**
be published, and so served as a hit, only when all of these hold:

1. **It exited on its own with a nonzero status.** It was not ended by a
   signal, a cancellation or its time limit (BGA12). Nothing `ci` met itself
   running it failed: `ci` started its process, had the descriptors it
   needed (no `EMFILE` or `ENFILE`), and read, hashed, staged and flushed
   its outputs without an error (`EIO`, `EDQUOT`, `EROFS` and the like,
   BGS2). Any of those is a failure of the run, not the action's verdict.
2. **No resource condition was seen while it ran.** The file system of its
   output directory, and that of its temporary directory, were never below
   `ci`'s disk reserve (CIC23) at any of the run's samples from its start to
   right after its exit. No full-disk eviction (BGS5) ran meanwhile, since
   one frees space before the action exits. And the `oom_kill` count in the
   `memory.events` of the action's own cgroup (CIC23) did not go up between
   a first read, taken before any process of the action can run, and a
   last one, taken after its last process exited: a compiler driver whose
   child the OOM killer chose exits with a failure of its own. The count is
   the cgroup's whole subtree's, and counts a kill made under any limit,
   an ancestor's included; a kernel mounted with `memory_localevents`
   counts the cgroup's own processes only, which suffices while an action
   makes no cgroups of its own. Where the subtree's count is not available
   (such a kernel, and an action whose process made a cgroup beneath its
   own), the measurement is unknown. A read that fails, a cgroup with no
   `memory.events`, and an unknown measurement are each a condition seen:
   the failure is not cached.
3. **It is not a test.** (`generate` and `test` publish no failure at all,
   above.)

Every other failure **must not** be published. It is still reported as a
failure, from the run that met it; it is only not cached. The one residue is
a failure from a cause that leaves no trace in conditions 1 and 2 and still
ends in a normal nonzero exit: a shortage that came and went between two
disk samples, a quota or inodes that ran out while bytes remained, an I/O
error the compiler met itself, an `ENOMEM` that killed nothing, or any
shortage where `ci` takes no samples (CIC23 watches disks and gives each
action a cgroup on Linux only). Such a failure is cached; a replayed
failure says so (BGS8), and `ci cache remove --key <key>` cures one that
does not reproduce.

Testable: a fake file system reporting low space during a failed compile, a
full-disk eviction during it, or a fake cgroup whose `oom_kill` count rises
during it leaves the store without its result, and the next run builds the
action. A failed compile with none of those is cached and replayed. A failure
to start the process, and an `EIO` while hashing an output, publish
nothing. A failing test is never in the store, and runs again. An action
that fails on a shortage it frees before the next sample is cached, as the
residue says. This is the owner's decision
([D65](./decisions.md#d65-only-an-allowlisted-failure-is-cached-accepted)).
See [D30](./decisions.md#d30-deterministic-build-failures-are-cached-accepted).
Every failure is also recorded, cached or not (BGA13).

_Rationale:_ a compile killed by the kernel's out-of-memory killer, or by
fail-fast, failed for a reason its key does not cover. Replaying that failure
would report a verdict that no cold build of the key gives (invariant 5).
Admitting only what is known to be the action's own verdict keeps every
cause `ci` can see, and every cause added later, out of the store by
default.

**BGA10: Deterministic archives.** An `archive` action **must** produce a
non-thin archive whose member headers are deterministic: zero timestamps,
owner and group, and a fixed mode (`D` on `llvm-ar`). An archive's and a
link's outputs are then functions of the bytes they consume. So a compile
whose outputs are byte-identical to an earlier one leaves every archive, link
and test key downstream of it unchanged. That is the graph's early cutoff.

_Rationale:_ a thin archive records its members' paths, not their bytes, so a
changed member would leave the archive, and every link key that digests it,
unchanged.

**BGA11: Toolchain paths are remapped.** With a compiler that supports a prefix
map, a compile **must** map the store paths of the compiler's import
directories to a fixed prefix in debug information and `__FILE__`, with the
same mechanism BGA5 uses. Those directories hold the druntime and Phobos
sources. The toolchain's prebuilt druntime and Phobos **must** be built with
the same map. No debug information or `__FILE__` in an output then names a
druntime or Phobos source by its store path. A linked binary's interpreter and
run path still name the C library, which this requirement does not cover.

_Rationale:_ a Phobos `assert` records its source file's store path, so every
binary that links Phobos keeps the whole toolchain alive in its Nix closure
([D40](./decisions.md#d40-toolchain-store-paths-are-remapped-accepted)).

**BGA12: Every action has a time limit.** Each process action the graph runs
**must** carry a limit on its run time, after which the executor kills it and
reports it as timed out. By default a test's limit is 20 minutes and every
other action's is 30, so only a hang reaches one. A caller may set other
limits, or none. A limit is not part of any key: changing it rebuilds nothing,
and a timed-out action is never published (BGA9).

_Rationale:_ a test that waits forever on a connection its sandbox never
delivers held a whole-repository run for five and a half hours, with every
other action finished. A limit turns a hang into a failure that names the
action.

**BGA13: The failure history.** Every action that fails, and every test that
runs, pass or fail, **must** append one record to the failure history,
whether or not its result is published (BGA9). The record holds:

- the time, in nanoseconds since the epoch;
- the action's key (its result key, or its declared key where it has no
  other), or `-` for an action whose key could not be built: an unkeyed
  record, which `ci cache flaky` leaves out;
- the outcome: `pass`, `fail`, `signal`, `timeout` or `cancel`, with the
  exit status or the signal's number;
- the resource flags BGA9's condition 2 measured: `disk` (below the reserve
  at a sample), `evicted` (a full-disk eviction ran meanwhile), `oom` (the
  cgroup's `oom_kill` count rose) and `unknown` (a measurement that failed
  or was unavailable, so condition 2 could not be judged clean);
- the action's id.

The history lives beside the store, not in it:
`<cache home>/sparkles/history/failures-<YYYY-MM>.log`, one file a month
(UTC), each record one line of tab-separated fields beginning with the
record format's version, `h1`, and ending, before its newline, in a field
holding the BLAKE3 digest of the line's bytes before it. A record is
appended by a single write to a file opened for appending, so the bytes of
two successful appends never interleave. A write cut short is completed;
one that cannot be completed is ended with a newline before the writer
appends again. A short write in one run can still be followed by other
runs' appends, so a line can join pieces of several records, even into one
with the right version and number of fields (a record's head, another's
whole line, and the first's completion after a third's head). A reader
skips every line that does not begin with `h1`, has the wrong number of
fields, or whose last field is not the digest of the rest. The digest
detects accidental joins: a line that joins pieces of several records
fails it, short of a joined line whose last field happens to be a digest of
its own head, which pieces of other writers' legal fields could still form
under short writes. So the guarantee is detection of accidental joins, not
proof that every line a reader accepts was submitted whole: the history is
advisory (it changes no outcome), and a run that wants proof keeps its
appends whole, as every write the graph makes is unless cut short
(reviews 18 and 19, codex finding 21).
The directory holds a
`CACHEDIR.TAG` (BGS7). `ci cache gc`
removes the files of months more than 90 days past, and the oldest first
while the history exceeds 16 MiB. The history is never a store result:
no lookup reads it, no key covers it, and no hit, miss or publication
depends on it. A record that cannot be written is reported and changes no
outcome. `ci cache explain <task>` shows the action's latest records, and
`ci cache flaky` lists each key with both a `pass` and a `fail` record: a
test that both passed and failed with the same inputs.

Testable: a failed compile that BGA9 publishes, one it does not, a failed
test and a passing test each append one record with the flags their run
measured; a run whose history directory is read-only has the outcome it
would have had otherwise; a key whose test passed once and failed once is
listed as flaky, and one that only failed is not.

_Rationale:_ a failure that is not cached leaves nothing behind once its
run ends, and a flaky test shows only across runs. The history keeps both
for people and for `ci cache explain`, while the store stays exactly what
BGA9 admits. Where it is kept and for how long is a proposal
([D66](./decisions.md#d66-where-the-failure-history-is-kept-proposed)): the
location, the file per month and the retention above are provisional until
D66 is decided.

## 5. Keys and the input manifest

Each action has a **key**, a SHA-256 digest that identifies its result. A
compile cannot know its exact inputs until it has run, so compile keys are
computed in two steps, as ccache's direct mode does.

**BGK1: The declared key.** An action's declared key **must** cover:

- the action kind;
- its argument vector, normalized per BGA6;
- its declared environment, each value that names a producer's outputs
  (`$IN`) by their digest, as an argument names them. A generator that
  states no environment of its own runs in its caller's, finding its tools on
  that `PATH`, and has no declared key;
- the toolchain identity (§8);
- the content digests of its declared inputs. For a compile, these are the
  variant's own source files, the recipe files that resolved it, the generator
  outputs it reads, and the digest of the file listing that version pruning
  scanned (BGV1). For a link or archive, they are the outputs it consumes;
- the content digest of every regular file an argument names outside the Nix
  store, in the worktree (by a path relative to the working directory, by
  `$ROOT/…` or absolutely) or not: a plain operand (one with a `/`, or a
  bare linker input such as `libfoo.a` or `libfoo.so.1`), `-conf=`, and a
  linker's files through `-L` and `-Xcc=-Wl,` (an operand); but the program it runs, which the toolchain identity
  covers. A path with a `..` is resolved by the file system, never collapsed
  first. An argument whose inputs no key can establish leaves the action
  without a declared key: an option apart from its value (`-L` `-lfoo`) or
  spelled `-L=…` or `--L…`, a response file (`@file`), a linker script (`-T`,
  `--script`, `--default-script`, `-dT`), the linker's state stack, `-L` or
  `-l` split from its operand, `--library`, a symbol-ordering file,
  `-R`/`--just-symbols`, a version script or dynamic list (which lld also
  finds along `-L`), a separate `-conf` or `--conf`, a `-P` search or
  read option the C roots do not read (`-imacros`, `-iprefix`, `-F`,
  `--embed-dir` and the like) outside the store, and a C driver option
  through `-Xcc=` outside an allow-list (a target, machine, code, warning,
  macro, optimization, debug or standard flag, a search root in the store,
  `-B`, which names the toolchain's linker (§8), and `-Wl,` parts each
  checked as `-L` passes one). A library found outside the store that is no
  ELF or Mach-O object, archive or Darwin stub (a linker script, a thin
  archive) leaves the link without a declared key. A configuration
  outside the store that an argument names after the toolchain's (`-conf=`),
  whose import and library directories no key reads, leaves the action
  without a declared key. One that is there
  but cannot be read, or that a link leads to outside the worktree, leaves
  the action without a declared key: it runs every time. A file outside the
  worktree is read where its links lead, the link named in the key. A named
  file's absence, and a named directory's existence, are facts of the
  whole-run record (BGS12); a run whose argument is a special file, is read
  through a link, or holds a `..`, keeps no record;
- a format version. It changes with any change to this specification's key
  layout, to how a manifest is extracted from the compiler's dependency
  output, or to argument normalization (BGA6).

_Rationale:_ a fix to manifest extraction leaves every key's layout as it was,
yet results published before it may rest on incomplete manifests. Only a new
format version retires them.

**BGK2: The input manifest.** A compile **must** record a **manifest** of
everything the compiler resolved. It lists every file the compiler read, each
as a root-relative or store path with a content digest, BLAKE3 over the bytes
([D48](./decisions.md#d48-one-leaf-digest-blake3-accepted)):

- its own sources;
- the modules it imported;
- its string imports;
- the C headers its ImportC sources included.

It also lists every **absent candidate**: each path the compiler's D import or
string import search probed and found missing before the path it resolved to,
and every path probed by a lookup that failed. An absent candidate also stands
for each missing parent directory on its path. The C preprocessor cannot
report its failed lookups (`__has_include`, the includer's own directory,
`#include_next`), so a compile with ImportC sources also keys on the paths and
content digests of every file under its C include roots (`-P-I`, `-P=-I`, and
the `-isystem`, `-idirafter` and `-iquote` forms), its C sources' and forced
includes' directories and its D import roots, as BGK6 does, and on each forced
include (`-P-include`). It does so for a compile with C sources, and for one
with a C include root in the worktree, whose D modules may import C ones. A
root named absolutely beneath the worktree is a worktree root. Such a compile
with a root outside the worktree and the Nix store, or one whose walk could not
read every entry, has no declared key: it runs every time, and publishes
nothing.

The manifest comes from the compiler's dependency output. On LDC, that is
`--makedeps` plus the fork's extensions for C headers and absent candidates
([decisions.md](./decisions.md#d12-complete-dependency-output-in-the-ldc-fork)).

- **Compiler-reported digests:** where the compiler's dependency output
  carries the content digest of the bytes it read for each file, as the LDC
  fork's does, the manifest **must** record those digests rather than digests
  taken afterwards. A file's entry then describes what the compile read,
  whenever the file changed.
- **Search probes:** where the compiler reports its searches as their
  factors, as the LDC fork's `--makedeps-probes` does (the ordered import and
  string-import roots, the order a module's candidates are tried in, and where
  each lookup resolved), the manifest **must** record those factors instead
  of the expanded list. They stand for the same absent candidates: for a
  module, every candidate under each root before the one it resolved in, and
  those before its own in that root, or every candidate under every root when
  the lookup failed; for a string import, its name under each string-import
  root before the one it resolved in, or under every one when it failed; and
  each path the compiler lists alone. The format is read line by line on LF
  only, since a name may hold any other byte, a CR included. One compile's probes are a few thousand short
  lines where the expanded list is tens of thousands of long ones. The store
  keeps each set of probes once, under its digest, and a manifest names it by
  that digest, so the manifests of one declared key, and the compiles that
  search the same roots for the same modules, share it.
- **Immutable roots:** an absent candidate inside the Nix store is never
  recorded, and never checked. A store path's contents are fixed by its name,
  so no file can appear in one. A store object that holds a link to a mutable
  directory breaks that assumption, and is outside what a key covers, as it
  always was.
- **Checking absence:** on Linux, a lookup **may** decide that absent
  candidates are still absent from directory listings, rather than probing
  each path. A listing **must** be reused only while the directory's
  identity, modification time and status-change time are those it was read
  with, the directory lies on the file system whose clock the run read
  (BGK5's probe), and both times predate that clock reading, taken before the
  listing, by BGK5's two seconds; otherwise the directory is listed again.
  A run validates each directory once, after its parent, and a directory
  **may** be validated through a handle kept open since it was listed while
  its parent's listing is the one it was opened from: renaming a directory
  into place changes its parent's modification time. A directory **must** be
  opened from its parent's handle, entry by entry, and never through a
  symbolic link: a link on the way leaves the directory unknown, since a
  change beneath the link's target changes nothing the walk validates. A
  directory that its parent's current listing lacks is absent; any other
  missing directory **must** be looked up again by each run, and a
  directory gone or unknown vouches for nothing beneath it. Candidates are
  normalized first; one with a `..` component is looked up itself. A walk,
  open or listing that fails leaves the directory unknown, and each candidate
  in it is looked up itself, as is every path in the run directory or the
  cache, which the run's own actions write. On other systems, whose file systems may fold
  case, every candidate is looked up itself.
- **Once per run:** a run keeps its first observation. It decides whether a
  path exists, a lookup's candidates under one root and a set of probes at
  most once, and digests each root BGK6 reads at most once; every manifest
  and key that names them takes that answer, as each file's digest is taken
  once per run (BGK5). A change made after the run first observed a path is
  the next run's to see; BGK7's check of what a compiler read reads afresh.
  What the run's own actions may write is decided each time it is checked: a
  path in the run directory or the cache, named by a placeholder, absolutely
  or, with the cache inside the worktree, relative to it, a lookup whose
  candidates lie there, one that climbs with `..`, and a set of probes holding
  any of them. A file in the cache that a BGK6 root holds is read afresh too.

**BGK3: Several manifests per declared key.** The store **must** keep, under one
declared key, a bounded list of manifests. Each manifest leads to its own
**result key**: the digest of the declared key and the manifest's entries. A
lookup **must** take the most recently used manifest whose every file entry
matches the current digest and whose every absent candidate is still absent,
and reuse its result. The list's bound is 16 by default, with least recently
used manifests evicted first.

_Rationale:_ two worktrees on different revisions of `sparkles:base` produce the
same declared key for `sparkles:ui`'s compile but different manifests. Both
must stay reusable.

**BGK4: Precision.** Editing a file that no compile read **must not** change that
compile's result key. So editing a module of `sparkles:base` that
`sparkles:ui` never imports does not rebuild `sparkles:ui`'s variants. Creating
a file at an absent candidate's path **must** change the result key.

**BGK5: Digests are cached by identity.** File digests **may** be cached by the
tuple (device, inode, size, modification time, change time). A cached digest
**must not** be trusted when the file's modification or change time is not
older than the time the digest was recorded, minus two seconds; such a file is
rehashed. This is git's rule for racily clean index entries, with a margin
that covers coarse kernel timestamps. It is also the subtree cache's rule
([FSC2 and FSC3](../filesets/SPEC.md#_12-the-subtree-cache-fsc)): one
statement and one validator serve every reader of a file's digest, the
manifest, an input state's id (BGW9 of the
[fileset-native workspace](./fileset-native-workspace.md)) and a Nix source,
and a file's content is hashed at most once per run, whichever of them needs
it.

- **The clock:** the recording time **must** be read from the clock of the
  file system that holds the file: the modification time of a probe file the
  build graph has just written there, in the store or in the worktree's
  private git directory. Where it can write no probe on that file system, it
  **must not** cache digests of files there.
- **Future times:** a file whose modification time is later than the
  recording time **must** be rehashed whenever it is read, and reported.

_Rationale:_ the process clock and a file system's timestamps can disagree, on
a network file system most of all, and a racy check that compares the two
misses the edits it exists to catch.

**BGK7: Inputs edited during a compile.** A compile **must** detect that a file
it read changed while it ran, and a compile that detects one **must not**
publish
([D31](./decisions.md#d31-a-source-edited-during-a-compile-accepted)):

1. **Before the compile:** for every file the most recently used manifest of
   its declared key lists, it records a stat proxy (inode, size, modification
   and change times in nanoseconds) and the file's digest. It takes its start
   time from the file system's clock, as BGK5 does: the modification time of a
   probe file it writes and stats.
2. **After the compile:** it stats every file of the new manifest. A
   **conflict** is any of:
   - a file recorded before the compile whose stat proxy changed. When only
     the change time changed, as a new hard link makes it, the file is
     rehashed, and it conflicts only if its digest changed;
   - a file the compile read that no earlier manifest listed, whose
     modification or change time is at or after the start probe's;
   - with compiler-reported digests (BGK2), a reported digest that differs
     from the one recorded before the compile.
3. **On a conflict:** the outputs serve the current run, which reports the
   action as `unstable input`. Nothing from the action is written to the
   local store or to any other: no result, manifest or digest-cache entry. The
   next run therefore looks the action up afresh.
4. **No rerun loop:** the action **must not** be rerun until it is stable. A
   command in a watch mode **may** rerun it once.

The stat check has a residual gap: an edit that keeps a file's size and lands
within one timestamp tick of the read leaves the proxy unchanged. Only
compiler-reported digests (BGK2), or compiling from a snapshot (BGS11), close
it.

_Rationale:_ a manifest digests each file after the compiler read it. An editor
that saves a module mid-compile would pair the new digest with object code
built from the old content, and every worktree on the machine would reuse that
wrong result. Rerunning until stable can loop for as long as an editor
autosaves.

**BGK6: Incomplete dependency output.** If a compile's dependency output is
missing, unparseable, or comes from a compiler that cannot list C headers or
absent candidates, the action **must** key on its declared inputs plus the
paths and content digests of every file under every import, C import and
string import root it searches: the input state id of its declared read set
(BGW7 and BGW9 of the
[fileset-native workspace](./fileset-native-workspace.md)), which needs no
listing code of its own. Its roots are those `-I=`, `-I`, `-J=` and `-J` name,
one named absolutely beneath the worktree among them; a root that is a link,
and a link beneath a root, is read where it leads in the worktree, and a run
that walks a linked root keeps no whole-run record (BGS12). A root outside the worktree and the Nix
store, whose files the key would have to digest from elsewhere, or a walk that
could not read every entry (a link out of the worktree or to a directory, an
entry it could not list, stat or read), leaves the compile without a declared
key: it runs every time, and publishes nothing. A failure keyed so (BGA9) is
kept under the same conditions, and not kept otherwise. Otherwise its result
is published under that key and reported
as conservatively keyed: the run's statistics name the task, and a failed
compile keyed so because it wrote none of the dependency output it was asked
for says so among its lines (BGA8), and again when a hit replays them
(BGA7).

**BGK8: Reads outside the declared roots.** A compile whose manifest lists a
file outside all of the following **must** fail, and its result **must not**
be published. In the worktree, the test is membership in the action's
declared read set (BGW7 of the
[fileset-native workspace](./fileset-native-workspace.md)), whose roots these
are:

- the source, import, C import and string import roots of its variant and of
  its transitive dependencies, including the C import paths `pkg-config`
  resolved (BGR5);
- the outputs of the generators it depends on;
- the toolchain (§8).

The diagnostic names the file and the package whose directory holds it.

_Rationale:_ an ImportC `#include "../other/x.h"` reaches another package with
no recipe edge. BGR8 reads recipes, so it cannot see the reach, and selection
would not rebuild the package's consumers when the header's owner changes.

**BGK9: Library search inputs.** Library resolution and linking **must** key on
what their searches did not find, as compiles do (BGK2):

- **`pkg-config`:** the value of `PKG_CONFIG_PATH`, the directories searched,
  and each `.pc` path found absent before the one used are inputs of every
  action that uses the query's results.
- **The link:** a link's declared key covers its `-L` search order. For every
  library it links, including those that `pragma(lib)` names in its inputs,
  the key covers the path the library resolved to, the path its links lead
  to and the digest of its bytes when it lies outside the Nix store, and the
  candidates absent before it in that order. The candidates are the
  linker's: `lib<name>.so`, then `.a` (`.dylib`, `.tbd`, then `.a` on
  Darwin), only the archive for a `-l` after `-Bstatic` (or `-static`, `-dn`,
  `-non_shared`) and before the next `-Bdynamic`, and for a `pragma(lib)` name
  in the mode the arguments end in, or for every one under the driver's
  `-static`, and the file itself for `-l:<file>`. A
  library outside the store is read where its links lead, and a run that
  resolves one through a link keeps no whole-run record (BGS12), which holds
  no fact of a link. A library found where its bytes cannot be read, or
  a search directory that climbs out of the worktree, leaves the link without
  a declared key. Each library is resolved over the search order as
  the linker does: a `-l` library at planning, and a library that
  `pragma(lib)` names when the link is keyed, once the objects naming it
  exist. The names an object or archive carries are read from its bytes when
  it is published and kept in its result's record, with the version of the
  reader that read them, so a link reads them from the record, its digest
  record included, rather than from the file; names another version read are
  none it trusts. A link
  whose inputs' names cannot all be read whole (the bytes are absent; an
  ELF object is outside the form read, compressed or malformed; an archive is
  thin or malformed, its framing or a long name's table included; an object
  is LLVM bitcode or COFF, a Mach-O object other than a 64-bit
  little-endian one or one with a linker option other than `-l<name>`, or
  bytes of no format read, such as a linker script named `.o`) has no key: it runs, and
  nothing is looked up or published under it. So has a link with a
  `pragma(lib)` name the linker would search for as more than a library's
  base name (a file name such as `libfoo.a`, a path), or one the search does
  not resolve, or that `-l` also asks for in another mode; and one that
  resolves a library, an archive or an object, whose names (an archive's
  members') are any or cannot be read whole, in the Nix store too, whose
  path fixes its bytes but not where its names resolve: lld loads a searched
  file by its bytes, and what it loads brings names no producer's record
  lists. The model admits what it names rather than refusing what it knows
  to be outside it: a link whose linker flags include any but `-L<dir>`,
  `-l<name>`, `-l:<file>`, the mode switches, `-static`, the value flags
  `-soname`, `-install_name`, `-oso_prefix` and `-framework`, and a short
  list known to change no input and no search (`--export-dynamic`,
  `--gc-sections`, `--build-id`, `--as-needed`, the run paths (`-rpath`) and
  `--enable-new-dtags`, which neither `lld` nor `ld64` searches, `--wrap=`, `--export=`,
  `--threads=` and the like); the driver's `-static` with a mode switch; a
  file operand of no linker-input name or a response file (`@file`); each
  has no key. A Nix-store linker script is taken to name store paths. The
  toolchain's own library directories are covered by toolchain identity
  (§8).

_Rationale:_ a `.pc` file or a library created earlier on a search path changes
what an action uses without changing anything it read.

**BGK10: Bodies a compile never read.** A compile reads a module it imports
without compiling it in two ways: its parser reads every byte, and its
semantic analysis reads the declarations and only the function bodies it
needs. With a compiler that lists the others, a compile's manifest **must**
key such a module by its **masked text**, the module with each of those
bodies masked, rather than by its bytes
([D35](./decisions.md#d35-interface-cutoff-through-unread-bodies-proposed)):

- **The listing:** on LDC, `--makedeps-bodies` names, for each module the
  compile imported without compiling it, the outermost bodies it parsed but
  never read: never analysed in any copy of their declaration (a template
  instance, a `static foreach` iteration, a mixin template), so never
  evaluated at compile time, instantiated, inferred or compiled, and never
  inspected to decide whether to inline them; nor nested in a body read. It
  names each unittest of such a module too, which the parser skips by
  counting braces, and never a function literal's body, nor one after a
  `#line` directive. With it, the parser names the identifiers it generates
  by their location (and after `#line`, their byte offset), never by a
  process-wide count, so its objects' symbol names differ from those of a
  compile without it, whose declared key is another.
- **What is masked:** the lines strictly between a listed body's first line
  and its last, which hold nothing but the body; its first and last lines
  are kept whatever else they hold, as is every line outside it, so a
  diagnostic that shows a line shows it alike. A body is masked only when
  DMD's lexer finds it whole, a `{` and the `}` that closes it or a
  shortened function's `=>` and the `;` that ends it, with no lexical error
  or `__EOF__` inside; when none of its tokens, those of token and
  interpolated strings included, is an `invariant` or an identifier that
  starts with `__`; when no `:` follows the keyword of a type it
  declares, as an anonymous bit field has; when it spans three lines at least,
  and no token or comment crosses into or out of the masked lines, so its
  last line starts as code, at a depth of brackets the mask keeps;
  when its file starts with no byte order mark, is in UTF-8 and DMD's lexer
  finds no special token sequence (`#line`, however spelled) in it, token and
  interpolated strings included; and when
  planning's DMD parser
  ([D56](./decisions.md#d56-planning-reads-d-source-with-dmds-lexer-and-parser-accepted))
  takes it without an error, a warning, a deprecation or a message, under
  its strictest settings whatever the compile passes: `-preview=in`,
  `-transition=in` and the latest edition. A compile that names another
  identifier table (`-identifiers=`) asks for no listing. The masked lines
  are replaced by the body's kind, their number and that depth; every other
  byte is kept.
- **The key:** a masked entry enters the result key (BGK3) by its path and
  the BLAKE3 digest of the masked text, not by its bytes. The manifest list
  also keeps the file's digest and each mask's byte range, which a lookup
  starts from.
- **A lookup:** a masked entry holds while the file's digest is the one it
  records, or while the file as it now is masks to the same text, each body
  found where the text before it ends. A hit through the mask **must**
  record the file's digest and the bodies' ranges as they now are, as the
  manifest of that result key, and the run reports the compile as reused
  through unread bodies.
- **What stays keyed by bytes:** a module in the Nix store, which BGK2 never
  checks; a module that a string import also read; one with no body that
  can be masked; the compile's own sources, which its declared key covers;
  and every module of a compile whose compiler writes no listing or no
  search probes (BGK2), which alone tell a module from a string import, or
  that runs without a parse check.

The cutoff holds only for an edit between a body's first line and its last
that keeps their number: a body that gains or loses a line moves every later
declaration, whose lines reach debug information, `__LINE__`, assertion
messages and the names the compiler gives lambdas and unittests, and changes
the key. A function literal's body is never listed: it is part of an
expression, which `__traits(isSame)` compares without analysing it.

_Rationale:_ a compile is a deterministic function of the bytes it reads
(invariant 1). A masked body was parsed and nothing else, so the compile
depends on it only through whether it parses and what the parser says of it,
which the parse check covers; where the text after it lies, which the
number of its masked lines fixes, the lines around them kept whole; the
lines a diagnostic shows, all of which are kept; the state the parser leaves
behind, which the conditions exclude: `#line` and `__EOF__`; the count of generated
identifiers, which a copy of an `invariant` advances even where nothing
analyses it; and the table of identifiers that every file shares, whose first
entry of a name says whether it is anonymous, so a body that spells one of the
compiler's own names (all start with `__`) could make an anonymous bit field
a named one, and one that declares such a field enters its generated name. Everything else a body may hold (an import, a mixin, a `version`
or `debug` assignment, a `static if`, a `pragma`, a linkage, an `asm` label, a
nested type, unittest or module constructor, a `static` symbol) takes effect
only when the body is analysed, and is then a read; names made from a location
are the location's own, and locations are compared and hashed only for
equality; and the lexer, which reads it as a whole
body. A read is recorded by the function's declaration, which every copy of
it keeps, since analysis may wrap a body in another statement first (a
constructor's in a `try`). Everything a compile analyses (a template it instantiates, a function
it evaluates, an inferred return type, a body it inlines or considers
inlining) is a body it read, kept byte for byte, as is every declaration. Two
files that mask alike therefore compile alike, and a cold compile of the
edited file reads the same bodies, lists the same ones and keys the same
masked text: its result key is the one a lookup reused (invariant 5).

## 6. The shared store

The store's layout, and the protocol by which processes share it, belong to
the store ([memory model §3](../../store/memory-model.md#_3-layout)). The
build graph adds these records to it:

| Directory                  | Holds                                                                |
| -------------------------- | -------------------------------------------------------------------- |
| `<store>/results/<key>/`   | a published result: outputs, diagnostics, digests (or a blob, BGS13) |
| `<store>/manifests/<key>`  | the manifest list of a declared key                                  |
| `<store>/records/<key>`    | the digest record of an evicted result (BGS5)                        |
| `<store>/preimages/<task>` | the declared-key preimage a task last published (BGS8)               |
| `<store>/last-used`        | touched by every run that opens the store (BGS10)                    |
| `<store>/prune-token`      | replaced by each change that can make a manifest prunable            |
| `<store>/pruned`           | the prune token a complete scan of the lists started with            |
| `<store>/retiring/`        | changes under way that can make a manifest prunable                  |
| `<store>/probes/<digest>`  | a probe block (BGK2), shared by every manifest naming it             |
| `<store>/fast/<run key>`   | the whole-run record of a run that reused every keyed action (BGS12) |

**BGS1: One store per machine.** Results **must** live in one store per user and
machine, under `$XDG_CACHE_HOME/sparkles/build` (`~/.cache/sparkles/build` when
unset), shared by every worktree and process. `<store>` is that directory's
`v<N>/` subdirectory, where `<N>` is the store's layout version (BGS10).
Revisions with different layouts run at once, each in its own `v<N>/`.
Everything else `ci` keeps beneath `$XDG_CACHE_HOME/sparkles` is either
inside a layout directory or names its own format (the kept plans, whose
request digest names the `ci` binary; the kept toolchain identities, whose
key names it too (BGT5); the memory peaks; the last `ci test` run, whose name
also names the layout its keys are in), so no revision misreads or overwrites
another's.

Every published generation is read-only (store ST8): its files are `0444`
or `0555` and every directory beneath `results/<key>/` is `0555`. To delete
the store by hand, make it writable first, as for the Nix store:
`chmod -R u+w ~/.cache/sparkles/build && rm -rf ~/.cache/sparkles/build`.
`ci cache` never needs that: the store makes a tree writable again before
it deletes it.

**BGS2: Atomic publication.** A result **must** become visible only complete,
by the store's publication protocol
([ST7–ST10, ST30, ST31](../../store/memory-model.md#_4-3-publication)): staged
privately, flushed, and installed by one rename that never replaces an entry.
The build graph adds:

- **What is published:** an action's outputs, diagnostics and manifest, only
  after the action's process has exited. An action **must** leave no
  descendant that can still write its outputs once it exits; the graph
  cannot check this, and an action that breaks it breaks the store's
  immutability (ST8's precondition). An action **must** also fail when a
  write or flush of one of its outputs fails: the store's later flush may
  not see an error the action already saw (ST8), so an action that exits
  with success over a lost write breaks the store's durability. An error no
  one waited for can still be forgotten before the publisher reads the
  file, and the result then holds what the disk held; ST8 states that
  residue and what would close it. The graph forks only to run an action,
  whose child runs its program at once and waits on no inherited
  descriptor before it does, so no child consumes a publisher's error
  through a description it inherited (ST8).
- **Manifest lists:** a manifest list is replaced by writing a new list file and
  renaming it over the old one.
- **Failure:** a failure to stage or to publish **must not** change the
  action's outcome when its outputs are back where they were written: they
  serve the current run, and the failure is reported. When the store cannot
  return them, or cannot link the run to the published result, the action
  fails (ST9), and so it does when a flush of one of its output files
  failed: those bytes may never reach the disk (ST31), so they serve
  nothing that outlives the run. A failed flush of the record, which is
  the store's own file, or of a directory of the outputs, fails the
  publication only: no file's flush failed (those the sealing had not yet
  reached are as the action left them), so the outputs, given back, serve
  the run, and the failure is reported (a directory's also stops the owner,
  ST31). The run's statistics record the action's final verdict.

A reader never observes a partial entry.

**BGS3: Concurrent producers.** Two processes **may** compute the same result key
at once. Correctness **must not** depend on a lock: the first rename wins.

- **The loser adopts the winner:** the other producer **must** continue from
  the published entry's outputs and diagnostics, and so **must** every action
  that consumes its result. It adopts the winner only through a full lookup,
  made under the hold its publication already took, as part of that same
  acquisition (it starts no new one, so a release or own-hold removal
  waiting for that acquisition never waits on itself, ST14), re-listing
  `leases/<key>/` for marks and condemnations,
  and keeps its own staging entry until that lookup is a `hit` and the run's
  link to the winner is made; only then does it move its entry to `trash/`.
  A winner that lookup finds anything but a `hit` (`corrupt`, condemned,
  `busy`, `unreadable` or `other`) is not adopted, nor is one the graph
  would not take as a hit (BGA7's validation): the loser's outputs are
  returned from its staging entry and serve the run unpublished
  ([ST16, ST24](../../store/memory-model.md#_4-6-lookup-outcomes)).
- **Nondeterminism:** if the loser's output digests differ from the published
  entry's, it **must** report the action as nondeterministic, naming the
  result key and each differing output.
- **Status:** the effective result is the winner's, and so are the run's
  diagnostics (BGA7), with one exception each way. A loser that succeeded
  and adopts a failure fails: the run links to the failure, whose outputs
  serve nothing. A loser that failed and adopts a success also fails: its
  own failure stands, with its own diagnostics, and the run says that the
  result it adopted is a success's. In neither direction does a run report
  a success it did not observe. A loser that adopts a failure, whether it
  succeeded or failed itself, fails with the winner's status, and the
  winner's diagnostics, where they differ from its own, are replayed as its
  output after its own, as a hit replays them (BGA7): a reporter that shows
  a failure's lines shows the failure's after the action's own, and the
  action's own alone where the failure said nothing. Its run copy is the
  failure's.

Concurrent manifest-list updates **may** lose an entry, which costs only a
rebuild. A per-key advisory lock **may** suppress duplicate work.

_Rationale:_ archive and link keys digest the bytes they consume (BGK1). A loser
that kept its own outputs would key its dependents on bytes that no store
holds.

**BGS4: Leases.** A process **must** lease every result it looks up or
publishes, and **must** hold the lease of every result it is served or
publishes until its run ends; a lookup that misses after announcing its lease
withdraws it once it
has closed what it opened, unless the withdrawal fails, which leaves the
lease until the run ends. A lookup served by a digest record (BGS5) is
served copied digests, not a path, so it withdraws its lease as a miss does,
and dates nothing (ST26)
([ST11](../../store/memory-model.md#_4-4-holds)).

- **The protocol:** a lease is the store's hold
  ([ST11–ST14](../../store/memory-model.md#_4-4-holds)): announced in the
  owner's journal, then checked against marks, then used. Whether its owner
  still runs is decided by the owner's kernel lock
  ([ST3–ST6](../../store/memory-model.md#_4-2-owners-and-liveness)). A run
  ends its leases only once every action it started has exited (ST14).
- **Lookup:** an action's lookup happens when the executor admits it (TDM7),
  not when the graph is planned, so it sees what concurrent producers
  published meanwhile; a run its whole-run record serves decides every one
  when it starts instead (BGS12). A lookup whose outcome is anything but `hit`
  ([ST16](../../store/memory-model.md#_4-6-lookup-outcomes)) is a miss.
  Publication leases its key before it renames, and publishes nothing when
  its check finds a mark (a replacement's publication, whose lease was
  announced before its scan, is the one exception, BGS7, ST18); a collector
  that marks the key after that check
  sees the publisher's lease and leaves the result (ST11, ST17). The run
  then reads its own outputs (BGS2).
- **After the run:** a path into the store is good only while the run's
  leases last. A consumer that uses an output after the run has released
  them, as `ci build` placing an artifact and `ci run` running one do,
  **must** copy it out, or start it, while the run still holds it: `ci
build` places the artifact, and `ci run` runs a private copy, before the
  run ends its leases. A path `ci build --temp-build` reports names such a
  copy, never the run directory's link into the store.
- **Read only:** outputs are read in place, through the run's links, and no
  process modifies a published entry
  ([ST8](../../store/memory-model.md#_4-3-publication)). A store opened
  read-only, as `ci cache explain` opens it, leases nothing and reads only by
  borrowing ([ST15](../../store/memory-model.md#_4-5-borrowed-reads)).

**BGS5: Eviction.** The store **must** enforce two configured size bounds, each
by evicting its least recently used entries first:

- **Results:** output bytes and diagnostics bytes (BGA7), 20 GiB by default:
  a failure with no outputs is charged its diagnostics, and a reclaim counts
  the diagnostics it deletes. A digest record's copy of them is charged to
  the records' bound.
- **Records:** manifest lists, probe blocks, digest records and key
  preimages, 1 GiB by default. Large results therefore never evict the small records that later
  lookups need.

A result's recency is its last use, not its last lease
([ST26](../../store/memory-model.md#_4-9-recency)): a lookup whose result the
run is served, an action a whole-run record serves once it is reached and
served (BGS12), or a publication. Recency is an estimate: two folds at once may
lose one's times, which only reorders eviction. The store does not read access times
([D38](./decisions.md#d38-plain-lru-touched-at-lease-creation-accepted)). A
process that would leave more than 64 ended journals folds them first.
Eviction follows these rules:

- **Off the publish path:** eviction runs when a bound is exceeded, in a task
  of its own, and evicts down to 90 % of the bound. Publication never waits
  for it. `<store>/eviction-due` is made before and after a publication or a
  write of a probe block, a preimage or a manifest list, and after a
  condemnation
  ([ST10](../../store/memory-model.md#_4-3-publication)), and by an eviction
  that a live lease held over a bound, that left a held condemned result, or
  that skipped a key for another evictor's mark.
  An eviction claims it as it begins, renaming it `eviction-due.<owner>`,
  and removes the claim once it ends; a dead owner's claim it renames back
  to `eviction-due`. `ci` evicts after a run that published nothing only
  while the mark or a claim is there. The bound is kept eventually, not at
  every instant: one crash schedule loses the mark until the store next
  grows (ST10).
- **On a full disk:** a consumer that finds the store's file system under its
  reserve **may** evict the results down to a lower bound, as far as needed to
  restore it (`ci`'s CIC23); the same order and the same leases apply, and a
  result whose digest record cannot be written **may** go without one
  ([ST21](../../store/memory-model.md#_4-7-collection)). Such an eviction
  reclaims: each result it moved to `trash/` is removed, and it reports only
  the bytes it removed (ST22); another evictor's entries in `trash/` are left
  to it. `ci cache gc` reclaims the same way.
- **Leased overshoot:** a result with a live lease, its evictor's own
  included, is never evicted
  ([ST18](../../store/memory-model.md#_4-7-collection)), so the store **may**
  exceed its bound while leases hold it. The overshoot is reported, and
  eviction resumes when the leases end.
- **Digest records:** evicting a result removes its output bytes but keeps a
  record under its result key: its output digests and sizes, the library
  names its objects and archives carry (BGK9), its diagnostics and its exit
  status. The eviction copies the diagnostics from the generation's
  `diagnostics` file only after checking their size and digest against the
  generation's record: a mismatch makes its inspection `invalid` (no digest
  record), and a file it cannot read `inconclusive` (ST19), so a digest
  record never seals damaged diagnostics under a checksum of its own. The
  digest record is the generation's record with one more line after its
  `diagnostics` line, `diagnostics-copy <hex>`, their bytes in lowercase
  hexadecimal (empty for an empty stream), so it stays a record of lines
  (ST35); a copy that is not the bytes its `diagnostics` line names makes
  the record malformed, and one of a result with diagnostics but no copy
  serves nothing. A consumer whose key needs only those digests (BGK1)
  reads them from the record, and a lookup that needs the bytes is a miss. An
  action whose result is only recorded is executed only when an action that
  misses needs its bytes. If that execution's output digests differ from the
  record, the action is reported as nondeterministic, as BGS3 reports, and
  the action that needed its bytes, keyed on the recorded digests, runs and
  publishes nothing. A consumer keyed on a producer being executed so serves
  nothing, a hit or a digest record, until that execution has settled: it is
  then served only when every producer its key read still has the digest
  it read, checked at once immediately before it serves; one whose
  producer's execution failed fails, with its reason. An execution
  cancelled with the run (a signal, or another action's failure under
  fail-fast) is no failure: the consumer that ran it, and each that waits on
  it, is cancelled and says so. A consumer served
  before any such execution began read nothing of the producer's bytes in
  the run and keeps its result. The execution never rewrites the digest record: while
  a generation is published the record serves nothing, and the next move of
  the key settles it from the generation that won (ST21), so no producer's
  private bytes reach it. A digest record serves a success only, and only
  when one lookup of that key shows an instant at which the key had no
  generation and had that record (the record pinned, the key absent, the record unchanged)
  ([ST16](../../store/memory-model.md#_4-6-lookup-outcomes)), and only when
  the generation the record names as its source is not one this process
  refused ([ST23](../../store/memory-model.md#_4-8-corruption)): another
  process can evict a generation the finder could not condemn; a caller
  that turns to another manifest's key looks that key up anew. A condemned or
  invalid result leaves without one, and its eviction first removes any
  older digest record of its key (ST19, ST21). A store that cannot be opened (its
  directory a file, or refused) is no store: the run goes on without one.
- **Manifests:** a manifest whose result is neither present nor recorded is a
  miss, and is dropped from its list. A list left empty is removed. A list
  records each manifest's result key beside it, so dropping one and recording
  a used one compare keys and never rehash a manifest. A manifest can become
  droppable only when a result leaves without a digest record, or a digest
  record goes. Each of those announces itself in `<store>/retiring/` while
  it runs and replaces `<store>/prune-token` when it ends (ST21). A prune
  reads the token, scans every list, and writes the token into
  `<store>/pruned` only when it read and wrote each list, `retiring/` then
  lists nothing, and the token is still the one it read; it is skipped
  when, in ST21's order, `retiring/` lists nothing, then `pruned` is read,
  and then the token, read last, equals it,
  because it could drop nothing but a manifest a list writer put back after
  the last prune, or one a crash kept, which costs a miss, never a wrong hit
  (ST21). A prune flushes the lists it wrote and `manifests/` before it
  writes `pruned`. A change during a scan, one cut short by a
  crash or its owner's death, a crash in a scan, or a failed read leaves
  `pruned` behind, and the next prune runs. Eviction writes a result's digest record before it
  moves the result to `trash/`. A list already led by the manifest a hit used
  is not rewritten; the hit's use dates the list
  ([ST27](../../store/memory-model.md#_4-9-recency)).
- **Records' order:** over the records' bound, eviction drops, until it is
  at 90 % of it: the manifests no result serves; the probe blocks no list
  names; the least recently written preimages, which only explain misses;
  the least recently written digest records, then the manifests those left
  without a result; and last whole manifest lists, least recently used
  first (ST27), and the blocks those named. A compile whose list went misses
  once, and records its manifest again. A probe block goes only when no list
  names it and it was not written in the last hour: a list that names a block
  writes it again first, and a sweep whose scan of the lists could not read
  one removes nothing. A sweep **may** still remove a block rewritten between
  its check and its removal; a lookup through a manifest whose block is gone
  misses, and the compile writes the block again.

An eviction of a result follows the store's collection protocol
([ST17–ST22](../../store/memory-model.md#_4-7-collection)): it marks the key,
reads every live owner's leases, inspects the result again and writes its
digest record from that inspection (ST19), renames
the result into `trash/` under a unique name, and removes the mark. Condemned
results go first ([ST25](../../store/memory-model.md#_4-8-corruption)). The
store's handshake proof
([§5](../../store/memory-model.md#_5-the-handshake)) shows that no result a
live lease holds is moved, and that a lookup either is seen or misses.

Garbage collection removes `trash/`, stale `staging/` entries and the files
of owners that have ended
([ST6](../../store/memory-model.md#_4-2-owners-and-liveness)), folds ended
journals, and removes older layouts as BGS10 allows.

_Rationale:_ archive and link keys digest their inputs' outputs. Without the
record, evicting an archive whose link result survives would force the archive
to be rebuilt only to recompute a digest, and the link would then hit.

**BGS6: Corruption.** An entry whose recorded digests do not match its files
**must** be treated as a miss, and a diagnostic is reported. The store
condemns it in place: new lookups miss it, a run that already holds it keeps
its paths, and it moves to `trash/` once nobody holds it
([ST23–ST25](../../store/memory-model.md#_4-8-corruption)). Verification
leases each result it rehashes, as a lookup does (BGS4). Corruption is
detected at three points:

- **Every lookup** checks that each of the entry's declared outputs exists,
  with its recorded type, size and execute bit, that a success's record
  passes the declaration checks below, and that the entry is a directory whose
  record is a regular file that parses as its key's: its `task`, `declared`,
  `result` and `status` lines, through its last line, `end <digest>` (ST35). Every file the
  store reads it opens as a regular file only, so a FIFO never blocks a
  lookup. A digest record (BGS5) serves a success only, and only when the
  lookup found no entry (`absent`) and the record passes the
  **declaration checks**, which a published success's record must pass too
  (a published failure, BGA9, is checked for its key, its status and its
  diagnostics (BGA7), and its outputs serve nothing): its key is the action's and its status a
  success; every output it records
  is a declared file or lies inside a declared tree; every declared file
  is recorded, as a regular file; and every declared tree is recorded, as
  a directory entry, even when empty (a record therefore lists each
  declared tree itself and every directory inside it, empty ones included,
  besides the files in it; a directory entry has a kind and no digest, and
  every check below, a lookup's, an eviction's, the whole-run sampler's
  (BGS12) and verification's, opens it as a directory). A directory changes
  what a consumer sees, so it counts wherever outputs are compared or named:
  the **outputs digest** is the BLAKE3 digest of the concatenation, over the
  recorded entries sorted by the raw bytes of their relative paths, of each
  entry's encoding: one kind byte (`d`, 0x64, for a directory; `f`, 0x66, for
  a regular file); the path's length in bytes as an unsigned 64-bit
  little-endian integer, then the path's raw bytes; and, for a regular file
  only, one execute byte (0x00 or 0x01), its size as an unsigned 64-bit
  little-endian integer and its 32-byte BLAKE3 content digest. Every field
  has a fixed width or a fixed-width length before it, so the encoding is
  injective: a path may hold any byte but `/` and NUL, a line break
  included, and cannot imitate a boundary. A test vector: a declared tree
  `t` holding only the empty directory `t/a` encodes as `64 01 00 00 00 00
00 00 00 74 64 03 00 00 00 00 00 00 00 74 2f 61`. A consumer's key (BGK1), a losing
  producer's comparison and adoption (BGS3), a digest record (BGS5), the
  whole-run record (BGS12) and the determinism check name or compare
  outputs by it, so two productions that differ only by an empty directory
  differ. These are checks against
  the action's declarations (BGA3), and one check serves every path: a
  success's outputs must be exactly the declared ones (every declared file,
  nothing outside the declared files and trees) at its production, before
  it is published; at a lookup, where a hit that fails it is a corrupt
  candidate the action's publication repairs; at the adoption of another
  publication's winner, which is then not adopted, the loser's outputs
  serving the run unpublished (BGS3); at a digest record's service; and in `explain`, which reports what a
  run would do. Sizes, execute bits and digests are not
  checked against the action, which declares none. A lookup of a published
  entry checks each output's type, size and execute bit against its record,
  not its digest; an eviction's inspection (ST19) checks the same and
  copies the published record's digests into the digest record without
  rehashing them. Those are the digests publication took, of the bytes it
  hashed (ST8), so a same-size change the eviction did not see leaves the
  digest record naming the published content, not the changed bytes. Only a
  sampled hit and verification compare digests with bytes.
  Publication renames an entry in whole, its record written first, and every
  key names the record format (BGK1), so an entry or record of another kind,
  a record missing, malformed, cut short or another key's, and an output
  gone or of another size are corruption, when the entry is proven still in
  place ([ST16](../../store/memory-model.md#_4-6-lookup-outcomes)). A record
  in another format is another build's to judge (BGS10), and what exists but
  cannot be read, for a permission or an I/O error, says nothing wrong of the
  entry: each is only a miss, the entry stays, and the action's outputs serve
  the run unpublished. A condemned key takes a new publication once its
  condemned entry has moved. Verification takes an output it cannot read for
  no corruption, as a lookup does.
- **A sample of hits,** one in 64 by default and chosen at random, also has
  every recorded digest rehashed. The fraction is configurable, and a value of
  one rehashes every hit.
- **Verification** (BGS7) rehashes every entry it is asked to check.

**BGS7: Inspection and repair.** The store **must** provide operations to:

- report its size, and list entries by key, task and age;
- collect garbage;
- **verify** entries, by rehashing every recorded digest (BGS6), and name
  each one it could not read: a verification that left something unread
  fails, never reporting `0 corrupt` alone;
- **remove** the results of one result key, one task, one package, or one
  toolchain identity, by moving them to `trash/`, and the digest records the
  same selector matches, a key with no result included, reporting success
  only once those changes are durable (ST21);
- **replace** a result: execute its action with lookup bypassed, move the
  published entry to `trash/`, and publish the new one;
- run the determinism check (BGS9).

Removal and replacement **must** skip, and report, every entry a live lease of
another owner holds, by the store's collection protocol
([ST17–ST19](../../store/memory-model.md#_4-7-collection)); a
replacement leases the key before its scan and keeps its mark until its own
entry took
the published one's place, so no lookup under a lease reads the key in between (a borrow can find it `absent`, and its digest record is gone, ST21). A
replacement that skips leaves the published result and publishes nothing;
a notice reports it, and the run's statistics name the task, so that `ci cache
replace` fails, as it does when nothing took the published result's place.
The operating owner's own leases do not hold removal or replacement back
while none of its lookups of that key is in flight, and none handed the
result out after the caller's word was given, including a hand-off counted
before the word whose path had not yet reached its consumer (ST18); the
build graph removes or replaces a result only after every action of its
own that used it has exited. To know which, it registers a task as a
possible holder of a key's path at one point, before anything can hand the
path to that task: before each lookup of a candidate key, before each
publication (cold, adopting a winner, a materialized producer or a
replacement), and before the whole-run path links a hit. A replacement or
the determinism check gives its word for a key only while no other task of
the run is registered for it, and reads the store's hand-off count for the
word under the same lock as that check, so a task registered after the
read hands off after it and changes the count the store compares. This
registration is apart from ST26's journalled uses: a use is recorded once
served, a registration before any hand-off.

`apps/ci` exposes them as `ci cache` commands: `stats`, `list`, `gc`, `verify`,
`remove`, `replace`, `explain` and `prune-layouts` (BGS10). The store's top directory,
and the directory under which `ci` keeps its run directories, each hold a
`CACHEDIR.TAG` file, as the
[Cache Directory Tagging Specification](https://bford.info/cachedir/) defines,
so backup tools skip them.

_Rationale:_ a wrong result that passes every digest check, such as one keyed
on an incomplete manifest, is never evicted by age while it keeps being used.
Removal by toolchain identity retires every result a defective compiler
built.

**BGS8: Explaining a miss.** For every action it publishes, the store **must**
keep the preimage of its declared key under the action's task id (BGA8): each
component BGK1 lists, by name, with its value or digest. A task's newer
preimage replaces its older one. On a miss, the build graph **must** classify
it as one of:

1. **declared:** no manifest list exists for the declared key. The
   explanation names each component that differs from the task's recorded
   preimage, or says that none is recorded.
2. **manifest:** a list exists but no manifest matches. The explanation names,
   for the most recently used manifest, its first file entry whose digest
   differs, or its first absent candidate that now exists.
3. **evicted:** a manifest matches, but its result is gone and no record
   serves the lookup.
4. **unavailable:** a manifest matches, but the
   lookup's outcome was `busy`, `unreadable`, `corrupt` or `other`
   ([ST16](../../store/memory-model.md#_4-6-lookup-outcomes)); the
   explanation names that outcome.
5. **producer-changed:** the key was computed from a producer's digest that
   the run replaced while the action was looked up (BGS5): its lookup
   answers for bytes the run no longer holds. The explanation names that
   producer. No other classification is made, since the key's own result
   may still be stored.

Each miss is reported with its class and its explanation: in the run's
statistics, by class and per task, and as a cache note among the action's
lines (BGA8). A hit that replays a failure is reported as such, in the
action's cache note and by `ci cache explain`, which says that the failure
came from the cache and that `ci cache remove --key <key>` removes it (D65). `ci cache explain <task>` plans the
selection the last `ci test` beneath the store recorded (its packages, legs
and coverage, so that its task ids and keys are that run's), or every
package when none is recorded; it takes an id, a prefix of one, or a task's
handle (`compile:b70e70`, a key prefix with the kind and leg); and it plans the task
and prints the classification of its lookup against the current tree and
store, executing nothing. A value marked redacted (TDM4) **must** appear in a
preimage only as a digest keyed with a secret private to the store, so that
the preimage shows that the value changed without letting its value be
guessed and checked.

**BGS9: The determinism check.** The store **must** provide a check that
re-executes a given set of actions **cold and unshared**:

- **Cold:** each action runs with its own lookup bypassed, on the inputs its
  published result was keyed on. A compile reads its sources from the tree,
  which **must** still match the result's manifest; otherwise the action is
  reported as not checkable, and is not compared. An archive, link or test
  reads the outputs it consumes from the shared store.
- **Unshared:** its outputs go to a private store, created empty for the check
  and discarded after it, and never reach the shared store or a binary cache.

The check compares each action's output digests and executable bits, and its
exit status, with its published result. Where several published manifests hold,
it compares with the result it is told, and it **must not** change which of them
a later run takes. What a rerun reports reading **must not** flag or remove a
result. A difference **must** fail the check,
name the action, its result key and each differing item, and remove the
published result as BGS7's removal does. A result that a live lease keeps
**must** be reported as kept, so its caller can remove it once the lease ends.
The check **must** also say which published result each action was compared
with: an action that only ran again was not checked. It compares with no other
result than the one it is told, none for a task it is not told of, and it
removes none whose inputs, read again, changed while the action ran. A differing result it cannot remove is on record before
it is reported, so stopping the check loses none, and the run that leased it
removes it once its leases end, before any eviction, with the digest record an
eviction left. Diagnostics are not compared yet: they name each run's own
directories. BGS3's nondeterminism reports feed the same report.

Known gaps:

- **What a rerun read is not compared.** A compile that reads other files and
  writes the same outputs passes, so a result can be kept under a key that
  misses an input.
- **An output it cannot read counts as missing.** The rerun's unreadable file is
  left out of its outputs, so a good result is reported as differing, and removed.
- **Stored bytes are sampled.** The comparison uses the recorded digests, so a
  stored output altered at the same size passes unless the lookup rehashes it.
- **An input made from its digest record may differ.** The rerun then ran on
  other inputs (`keyStale`), and is compared all the same: it can pass, or a
  good result can be removed.
- **`--task` outside the recorded run.** With a record that holds no result
  keys, a task named by hand is compared with whatever its lookup finds, and a
  difference removes that result, though the record does not name it.
- **An empty sample passes.** With no keyed result recorded, `ci cache verify
--rerun` checks nothing and exits 0.

_Rationale:_ a determinism check must run cold and unshared, or it tests the
cache ([reproducibility](../../../research/build-systems/reproducibility.md)).
Which actions are checked, and when, is the consumer's policy; `ci` checks a
sample on every CI run
([CIC13](../../ci/pipeline/SPEC.md#_11-the-ci-pipeline-command)).

**BGS10: Format versions.** The store's layout version names its directory
(BGS1), so two revisions of the build graph with different layouts use
separate stores on one machine. Each entry, record and manifest list
**must** record the format version of its own encoding. An entry in a format
the reading process does not know is a miss, and is left in place for a
process that does, except that an eviction over a bound may move it, without
a digest record, ordered by its key's use and charged its size on disk
(ST19). A change to how a list is read, such as the
probe blocks and cached result keys of layout 2, takes a layout of its own,
so an older revision, which would read the new lists without them, never
reads or prunes them. A change to the protocol by which processes share an
entry, such as the marks of layout 3 (BGS5) and the lease journals of
layout 4 (BGS4), takes one too, so a revision that does not follow it never
shares a store with one that does.

Revisions take turns on one machine: worktrees and agents on different
revisions run at once, or one after another. Every run that opens a layout
writable makes a holder file (from layout 8 on, its owner file, ST3), which
it removes when it ends, and touches its `last-used` stamp; a read-only
opener, as `ci cache explain` is, writes nothing. A layout's last use is the latest
modification time of its directory and of each entry in it: the stamp, its
clock probe (BGK5), which every writable run writes as it opens the store, and its
`holders/` (`owners/` from layout 8), `leases/`, `staging/`, `results/` and other directories, which
every entry made or removed in them moves. So a revision that writes no
stamp or holder file dates its layout from its opening on. A run collects,
on its own, each older layout from 8 on unused for a week (configurable), so
revisions that alternate keep theirs; a run that published nothing looks
for them at most once an hour, by `build/layouts-checked`. A layout before 8
is never collected on its own
([ST29](../../store/memory-model.md#_4-10-layouts)): a run names one unused
for that long, and the command that removes it, once (`build/layouts-told`). `ci cache
prune-layouts [--older-than <age>]` collects the older layouts unused for
that long, those before 8 included, 0 meaning however recent, but never one
used within the last hour unless `--force` is given: a revision that writes
no holder file is in use before its first lease only through what it writes.
Running it states that no revision older than layout 8 runs on the
machine, or starts, until it ends, and the command says so before it starts. No collection removes a
layout with a live holder file, one without holder files whose clock probe
names a live process (the last to open it; a rule for layouts before 8,
whose holders are judged by process id), one in which a live process
leases or marks a key, or one whose holders or leases cannot be read. What
a collection set aside and never removed is unreachable from layout 8 on,
and any later collection may delete it (ST28); an aside of an older layout goes only by a later request (ST29).
From layout 8 on, openers and collections meet at the layout's lock file in
the top directory
([ST28](../../store/memory-model.md#_4-10-layouts)): a collection takes it
exclusively, reads the layout's holders and last use again while it holds
it, and renames the layout aside only then, so a run that opened it is never
left in a detached copy. For a layout before 8, the requested collection
renames it aside before it reads its holders and its last use again, and
renames it back when either says it is in use; an aside whose rename back
fails stays and is reported (ST29). A process of an older revision that
opened the layout in between can read through the aside while its compilers
read the recreated layout: that is why only a person, who knows no older
revision runs, asks for this collection. `ci cache stats` lists every layout with its size and last use.

**BGS11: Snapshots before sharing.** A result **must** be published to a store
or cache shared beyond its machine only if its action read a snapshot of its
inputs: the inputs ingested into content-addressed storage, hashed in the same
pass that copies them, and the action run on a view materialized from that
storage. Hard links into the tree are not a snapshot, because an editor that
writes in place changes the linked file. The Nix backend satisfies this
requirement (BGN2). The local backend's store is per machine (BGS1), and any
remote cache it gains **must** meet this requirement first.

_Rationale:_ a snapshot is the only design without a timestamp window, and a
wrong result in a shared cache reaches every machine that uses it.

**BGS12: The whole-run record.** A run that reused every keyed action from
the store **may** keep a record of it, `<store>/fast/<run key>`: each keyed
action's declared key, result key and outputs digest, and every fact its keys
and lookups rested on. A later run with the same run key **may** take each
keyed action's result from the record, building no key and looking nothing
up, only when every fact still holds; BGP7 says which actions it serves when
some do not, and looks the others up as a run without a record does. Where
the two differ, BGP7 holds.

- **The run key** names the run's actions: the plan's request, the kept
  plan's digest (BGP2), and the selection made from it (`--build-only`, the
  tasks a selection kept); BGP7 leaves the plan's digest out. A run whose plan
  was not kept, a determinism check (BGS9), an explanation (BGS8), a
  replacement (BGS7), a confined run, a run with the cache inside the worktree
  and one with `SPARKLES_CI_FAST_PATH=0` keep and read none. The record also
  names the toolchain identity with the in-process generators' code (BGT1),
  the worktree, the cache and the digest of the store's secret (BGS8), and is another run's record when any differs.
- **What the record is trusted for:** its writer checked each result it
  names, the declared key included, before writing it; the reader checks
  the framing, the format (11, so no record of an earlier predicate or of
  results of another store format is read: it changes whenever the store's
  record format does) and every fact, and judges each
  result it serves as a hit is judged, its declaration and its diagnostics
  included; one it would not serve is looked up instead, and a link made
  early for it removed. A run stopped between that link and the judgment
  leaves it in the run's directory, which no later run reads. A record that
  is well framed, of this format and names results its writer never checked
  is not one any writer of this format produces; the framing detects damage,
  not a record made to pass it, as the store trusts its own owners'
  writes (ST2).
- **Facts:** each worktree file a key or a manifest read, by its identity
  (device, inode, size, modification and status-change times) when both its
  times predate the store's clock by BGK5's two seconds, and otherwise by the
  digest of its content, read again; each absolute file by its content; each
  file that could not be read; each path whose existence a key or lookup
  asked, one in the Nix store, answered through no link, by whether its
  store path exists, since a store path's contents never change; each
  directory a listing answered from (BGK2) or a tree walk read (BGK6), by its
  identity when its times predate the clock by that margin on the clock's
  file system, and otherwise by its entries' names and kinds as the listing
  gave them or the walk statted them, listed again, so an entry that became
  a directory changes it; and each store path a lookup read
  or found missing: the result's entry, record, `diagnostics`, `out/` and
  outputs, the manifest list, the probe block, by identity, and the four a
  lookup parses or replays (the record, the diagnostics, checked against the
  record's size and digest, the list, the block) by their bytes too, read
  again, so a
  flipped bit the stat cannot see still falls back. A path checked by
  identity is read through a root that refuses every symbolic link, so a link
  anywhere on it falls back; a worktree file read through its links is resolved again
  and must lead where it did. A path in the run directory a key read must be
  an output the record of a reused producer holds, and one a lookup asked
  for must lie in such a producer's output directory: that producer's entry
  settles it.
- **What keeps no record:** a run that did not end cleanly (a task failed or
  was cancelled); one that reused no keyed action; one in which a keyed
  action it reached missed, replayed a failure, was served from a digest
  record or had no key (one it never reached, a fallback it did not need, is
  no part of the record); a lookup that met a mark, a lease it could not make
  or a corrupt entry; a path seen two ways in one run (one a run asks again
  each time); a link's key that could not read an archive; a key or lookup
  that read the run directory but as above, or a path the run writes; a file dated in the future (BGK5); a
  tree walk that could not list or stat an entry; and a path with a tab or a
  line break.
- **One decision per run:** a run the record serves decides every lookup
  when it starts, as a run keeps its first observation of each file (BGK5):
  what a concurrent process publishes, evicts or rewrites meanwhile is the
  next run's to see, and every result it serves stays leased (BGS4).
- **Leases and corruption:** a run the record serves leases every recorded
  result in one append, then checks that no live mark is on it, its own owner's included (ST11), and no
  condemnation names it (a condemned result makes the run fall back to
  ordinary lookups, ST24), before
  it checks any fact (BGS4). Once every fact holds it draws BGS6's sample of
  hits as a lookup would, and a few threads rehash the hits drawn while the
  run goes on, reading its record as a lookup would (its outputs digest the
  one recorded) and checking each recorded entry by its recorded kind: a
  regular file is opened as one and streamed, and its digest compared; a
  directory (a declared tree's own entry, empty or not, or one inside it)
  is opened as a directory and carries no digest; a sampled
  action waits for its rehash when it is reached, rehashing it itself when
  no thread has begun it, and keeps its verdict should it be looked up.
  A verdict is the lookup outcome of ST16 for what it read: `hit` (every
  digest matches), `corrupt` (a digest proven different on bytes read in
  full, or an output missing, of another size or another kind, the
  generation proven in place) or `unreadable`. A `corrupt` verdict is
  condemned at once,
  under the batch's hold, whether or not its action is ever reached, and
  the run waits for that condemnation to end (ST23) before it releases its
  holds, a cancelled run included; `unreadable` condemns nothing.
- **Links:** once every fact holds, each served action's output directory
  is linked to its result; a sampled one's only once its rehash matched. A
  link made for an action that is not served by the run's end goes. A served
  action's result counts as used once the action is reached and served
  through its link, once, a fall back later in the run included
  ([ST26](../../store/memory-model.md#_4-9-recency)); a record that is
  rejected dates nothing.
- **Falling back mid-run:** a sampled result that does not match its
  record, a link that cannot be made when its action is reached, and a keyed
  action the record does not name reached after all: that action and every
  later one are looked up as without a record, a link made for one first
  removed, and the record is dropped, so the next run looks up and records
  anew. A reached action whose verdict is `corrupt` or `unreadable` falls
  back too. After a `corrupt` verdict its lookup refuses that generation
  whether or not the condemnation could be created: the process keeps the
  generation as refused for its life (ST23), for every run and store value
  it has on that layout, a losing publisher's adoption (BGS3) included, so the action runs and no digest
  record serves it; after an `unreadable` one it reads that generation anew
  as any lookup does. A generation with another id, published since, is
  looked up as any other. The actions already served rested on facts that held; a looked-up
  action's consumers key on the recorded outputs digests, and its links on
  the library names its served producers' records hold (BGK9).
- **Bound:** the store keeps the 64 most recently written records.

_Rationale:_ a run with nothing changed spends almost all its time building
keys and looking up results it will reuse. The record's facts are the union
of what those keys and lookups read, so checking them is the same decision
made from one pass over the file system, and any doubt costs only the full
lookups.

**BGS13: Single-file blobs.** A store **may** publish and read single-file
blobs (`putBlob` / `readBlob`) alongside action results under `results/<key>/`:

- **What a blob is:** a result entry with no run directory or symlink,
  holding one output file `out/blob` and a `record` (status `0`,
  `declaredKey` and `resultKey` both equal to `key`, and `out/blob`'s size
  and BLAKE3 digest).
- **Caller-chosen key:** the caller chooses `key` (the store does not derive
  it from the payload bytes); it **must** be a canonical key
  ([ST1](../../store/memory-model.md#_4-1-keys-and-names)).
- **Digest check on read:** `readBlob` **must** recompute the BLAKE3 digest
  of `out/blob` and compare it against the digest in `record`, which is the
  digest of the caller's bytes: `putBlob` flushes `out/blob` through the
  description that wrote it before closing it, and never takes the digest
  from a rereading (ST8), so a write the disk lost is reported to `putBlob`
  or read back as `corrupt`, never recorded as the blob.
- **Leasing:** on a writable store `putBlob` and `readBlob` **must** lease
  `key` (BGS4) and honour marks (BGS5), eviction, and garbage collection as
  any other result. On a read-only store `readBlob` borrows
  ([ST15](../../store/memory-model.md#_4-5-borrowed-reads)) and checks the
  digest on the bytes it borrowed.
- **Replace:** `putBlob` with `replacing = true` replaces any existing entry
  not leased by another live owner, in ST18's order (its lease announced
  before its scan), moving it to `trash/` first, or sets `replaceWaits` and
  publishes nothing while another live owner leases it or marks it (BGS5,
  BGS7). An
  entry it cannot inspect (`inconclusive`) is left in place and nothing is
  published; a failure after the hand-off still reports the new blob as
  published, with the failure apart (ST18). Without
  `replacing`, a losing concurrent producer succeeds only if a valid blob is
  readable at `key` (a `hit`), and then moves its staging entry to `trash/`.
- **Which bytes won:** `putBlob` **must** tell its caller whether its own
  bytes were installed or another producer's were adopted. A caller that
  keeps the published value in memory keeps the bytes the store holds: its
  own when installed, the winner's (read through the lookup that adopted
  them) when adopted.
- **Corruption (`corrupt`):** `readBlob` sets `corrupt = true` and returns
  `false` exactly when its lookup's outcome is `corrupt`
  ([ST16](../../store/memory-model.md#_4-6-lookup-outcomes)) or the blob's
  BLAKE3 digest differs from `record`; a busy, absent or unreadable entry is
  a plain miss.

The store also reports each lookup's outcome and miss reason, and keeps a
bounded journal of evicted keys to tell an eviction from a first build
([observability §4.1](../../ci/observability/SPEC.md#_4-1-the-cache-family)).

## 7. Generators

A **generator** is a tool the graph runs to produce files that a compile
reads. There are three kinds:

- **The shader compiler**, run as `preGenerateCommands` declare.
- **A single-file D program** that a `preGenerateCommands` entry runs through
  dub: the `dmd` registry package's `config.d` is one.
- **The test-root module**, generated in-process (BGV2).

**BGG1: Typed generators.** Each generator **must** be a typed `generate`
action with declared inputs and declared outputs. Its tool is built by the
graph, except an in-process generator, which has none. A `preGenerateCommands`
entry that the resolver does not recognize as one of these kinds is a
resolution error, never a shell command. An entry is read in the directory of the
package that declares it, as dub runs it there, also when a source library
folds into a dependent.

**BGG2: Generated inputs replace in-tree paths.** A compile that reads generated
files **must** read them from the generator's output directory and **must**
depend on the generator action. Where the recipe names an in-tree output
directory (such as `stringImportPaths "generated/shaders"`), the generator's
output directory replaces that entry in the same position. The replacement is
a recorded divergence from dub
([decisions.md](./decisions.md#d8-generators-are-typed-nodes)).

**BGG3: Generators take explicit inputs.** A generator invoked by the graph
**must not** decide staleness itself; the cache decides. It receives its
sources, import paths, output directory and tool paths as arguments, and it
does not call dub or search `PATH`. The shader compiler gains a direct
invocation mode for this, and its own specification
([shaders build](../../shaders/build.md)) is amended with it. The device
configuration the graph writes for it names paths beneath the root as
`$ROOT/…`, and the tool resolves them against the root it runs in: the file,
and the result that holds it, is then the same in every worktree. A
single-file program that searches `PATH` anyway finds there only tools that
fail ([D60](./decisions.md#d60-a-single-file-generator-runs-where-git-fails)).

**BGG4: Generated sources have content-addressed paths.** A generated source
that a compile names as a source file, such as an extracted documentation
example, **must** live at a path derived from its content digest, so that its
path, and with it `__FILE__`, is the same in every run.

**BGG5: Generators that resolve imports.** A generator whose tool resolves
imports, such as the shader compiler running LDC over D shader modules,
**must** be keyed as a compile is: by a manifest of what its tool read and
probed (BGK2–BGK3), or conservatively (BGK6) when the tool reports none.

_Rationale:_ its declared inputs name the shader modules, not the modules they
import, so a declared key alone would miss an edit to an imported one.

**BGG6: Generator tools are build-platform variants.** A generator's tool
**must** be built as an application variant for the build platform (§8.1),
whatever the host platform of the variant that reads its outputs.

**BGG7: Commands the graph does not run.** Planning **must** refuse a variant
whose settings carry `postGenerateCommands`, `preBuildCommands`,
`postBuildCommands`, `preRunCommands` or `postRunCommands`, or `copyFiles`,
`frameworks`, `environments`, `buildEnvironments` or `runEnvironments`; a
target of type `object`; a root of type `none`; a dynamic library a dependent
links; and a target built with the `syntaxOnly` option (dub's `syntax`).
Its diagnostic names the package and the directive. dub runs such a command,
copies such files and sets such variables around a build or a run, and builds
no binary under `syntax` or for a `none` root: a graph that built past any of them would make an
artifact, or run a program, that dub does not.

## 8. Toolchain identity

**BGT1: Identity.** The toolchain identity **must** cover:

- the D compiler binary and the configuration file it uses, which the action
  passes explicitly (`-conf=` on LDC);
- the druntime and Phobos sources and libraries;
- the C compiler driver that the D compiler invokes for preprocessing and
  linking, the C library, startup objects and system headers;
- the linker;
- every generator tool, and for an in-process generator (§7), the code that
  runs it: the identity the caller gives (`RunLayout.handlers`), else that of
  the binary that holds it, its store path when it lies in the Nix store, else its path, size and modification time (and on
  POSIX its device, inode and status-change time),
  so a rebuilt binary runs its generators again while their consumers, keyed
  on the outputs' digest, still hit when the bytes are the same; an
  in-process action whose handler is a client's has no declared key unless
  the client keys it (`RunLayout.keyedHandlers`), answering for its key
  covering what it reads, as `ci`'s Markdown and standalone examples do under
  their reuse rule (ci CIC31); it is then keyed as a built-in generator's is;
- for a test action, the **runner core** that runs it: the identity of the
  `ci` build whose core drives the test binary. The test runner runs out of
  process, and this item follows TRM8 of its process model
  (`docs/specs/test-runner/process-model.md`).

**BGT2: Store toolchains.** When a component resolves into a Nix store path, its
identity **may** be that path's closure of store paths, without reading file
contents. A wrapper script's referenced store paths are part of its closure.

**BGT3: Host toolchains.** Otherwise, a component's identity **must** be the
digests of the files BGT1 lists, found through the compiler's own reported
configuration. It **may** be cached per BGK5.

**BGT4: The pinned test runner (superseded).** Superseded by the test runner's
out-of-process model, TRM8 and decision TRD9 in `docs/specs/test-runner/`:
test binaries link only the shim, never the runner's implementation, and
BGT1's runner-core item replaces this requirement. Its former text, not normative:

> Every test root must link the pinned test runner's prebuilt library and
> compile against its import directory. The test-runner shim,
> `sparkles:test-runner`, stays an in-tree `sourceLibrary` that every package
> depends on through an ordinary `dependency`. A change to the working tree's
> test-runner implementation affects only that package's own tests until the
> pin is bumped.

**BGT5: Store toolchains are identified once.** A toolchain **may** have its
identity, with the configuration file, source tree and dependency output its
compiler reports, kept and reused by later runs when every tool, the
configuration file as reported, every path that configuration names (quoted,
or on DMD's unquoted `DFLAGS=` lines, a switch's operand such as `-P-I/…`
included) and every component resolves into the Nix store, and every probe
that found them succeeded. The kept identity **must** be keyed by everything
those probes read that the store does not fix: the `ci` binary that ran them,
each tool as named and the store path it resolves to, the working directory,
`$HOME`, `$DFLAGS`, `$XDG_CONFIG_HOME` and `$XDG_CONFIG_DIRS`, and the identity
or absence of each configuration file the compiler searches outside the store,
the XDG configuration directories' included. Any other toolchain **must** be
identified anew by each run, and a dry run keeps no identity. A path the
configuration names only in a comment configures nothing: it is neither a
path the configuration names nor one of the toolchain's directories.

### 8.1 Platforms

The graph names platforms as Nix does
([nixpkgs, cross-compilation](https://nixos.org/manual/nixpkgs/stable/#chap-cross)):
an action runs on the **build platform**, the machine that plans and executes
the run, and a variant's output runs on its **host platform**. Native
compilation is the case where the two are equal, not a mode of its own. A
compiler's _target_ platform is not modelled: LDC emits for any platform its
`-mtriple` names, and its configuration chooses the runtime per triple.

**BGH1: Platform names.** A platform **must** be identified by its nixpkgs
`config`, the LLVM target triple (`x86_64-unknown-linux-gnu`,
`wasm32-unknown-wasip1`, `aarch64-unknown-linux-android`). Its Nix `system`
double, the triple the compiler takes, and the dub platform and architecture
identifiers a recipe's settings match **must** be derived from it, not
declared beside it.

**BGH2: The host is the request's.** A request **must** name its host platform,
the build platform when it names none, as `pkgsCross.<platform>.<package>`
names one in Nix. Every request **must** be planned through the same steps
whatever its host.

**BGH3: Hosts along edges.** A library dependency's variant **must** have the
host platform of the variant that depends on it. A generator's tool **must**
have the build platform as its host (BGG6), as a Nix build-time dependency's
host is its dependent's build platform. The variant key (BGV1) **must** cover
the host platform.

**BGH4: The toolchain table.** The toolchain of each host platform **must** come
from one table the environment provides, keyed by `config`, which the
repository's Nix shells generate from the same `pkgsCross` and toolchain
packages its Nix builds use. An entry **must** give the D compiler, whose
configuration the run asks the compiler for, and its archiver; another host's
entry **must** give its triple, the one target its compiles, links and
platform probe all name. It gives the C compiler driver where the host links
through one, the `pkg-config` search directory for that host's libraries when
it has one, and the emulator that runs the host's programs on the build
platform when one can: none for Android, whose programs need its own loader. A request
whose host has no entry **must** be refused, naming the host.

**BGH5: Lowering for a host.** Every compile, archive and link of a variant
**must** use its host's entry: the compile names the host's triple, the archive
is made by the host's compiler, and the link goes through the host's driver.
An action of a variant **must not** use another platform's linker, library
search path or `pkg-config` directory.

**BGH6: Libraries for a host.** A recipe's system libraries (`libs`) **must**
resolve through the host entry's `pkg-config` directory alone, so no library
of the build platform reaches a variant of another host. A variant that needs
what its host's entry does not provide **must** be refused with the missing
item named, so the caller can build it another way.

**BGH7: Keys per toolchain.** Every key **must** cover the identity (BGT1, BGT2)
of its action's own toolchain, the host entry's, so two actions of one run
with different hosts never share a key.

**BGH8: Tests on another host.** A test whose binary the build platform cannot
execute, and that no emulator of its host's entry runs, **must** be skipped
and reported as skipped, never as passed.

## 9. Test actions and result reuse

**BGX1: Test actions.** A test action runs a linked test binary with a declared
argument vector, environment and working directory.

- **Working directory:** the requesting worktree's repository root, whatever
  the recipe's `workingDirectory` says. That directive governs only the run
  actions of applications and examples.
- **Outcome:** the binary's exit status and output.
- **No dub:** a test binary **must not** run dub, and the test runner
  **must not** fall back to it. The import paths, string import paths, dflags
  and versions that its compile-time and extracted modes need are passed to it
  as arguments, from the variant's resolved settings, together with a working
  directory for its probe files inside the task's directory. The one
  exception is a test whose subject is dub: its package declares `dub` in
  `test-programs.json`, with a reason, and that test alone finds dub on its
  `PATH`
  ([D62](./decisions.md#d62-a-test-whose-subject-is-dub-declares-it-accepted)).

**BGX2: Runtime inputs.** A test action's declared runtime inputs **must**
include:

- the source closure the binary reads at run time, such as fixtures named
  through `__FILE_FULL_PATH__`;
- the toolchain, when the test compiles;
- the programs it runs that the graph builds, which its package declares in
  `test-programs.json`: each is linked by its own actions, and the test
  receives its path in the environment variable the file names
  ([D61](./decisions.md#d61-a-test-that-runs-a-program-it-builds-gets-it-from-the-graph-accepted));
- `dub`, when its package declares it (D62);
- the flake inputs it reads.

**BGX3: Result reuse.** A test action's result **must not** be reused unless one
of these holds, and otherwise every request runs it:

- **Sandboxed:** it ran in the Nix sandbox (§10). Its output records the
  machine it observed at run time: the kernel release, the CPU model and
  features, and the system type. A reuse **must** compare them with the
  machine the test would otherwise run on, and a mismatch is a miss: the
  test runs again, without reuse. That machine is the requesting one for its
  own system type, and for another system type any remote builder configured
  for it.
- **Declared:** the test declares every runtime input it reads, and the key
  covers them.

A test that needs the network is never reused.

_Rationale:_ tests in this repository read the network, the kernel, `/proc`
and flake inputs, and the Nix sandbox isolates none of the kernel's features. A
reused result for an undeclared input reports a pass that was never observed.
The machine facts are compared on reuse, not keyed, because Nix chooses the
builder after the derivation's hash is fixed
([D33](./decisions.md#d33-sandboxed-tests-record-the-machine-they-ran-on-accepted)).

**BGX4: Shared verdicts.** A test result that BGX3 allows to be reused, and
that BGS11 allows to leave its machine, **may** be published to a binary cache
as a **shared verdict**: a flat content-addressed path whose content is its
key, looked up by asking whether the path exists.

- **The key:** the test's result key, plus the kernel release, the CPU model
  and features, and the identity of the runner image, all as observed on the
  machine that ran it. A requester computes the key with its own machine's
  facts, so a verdict matches only a machine like the one it was observed on.
- **Publishing:** only a run holding the cache's push credential publishes,
  and only once every gating check of that run passed.
- **A missing verdict** costs a run of the test, never a failure.

A task skipped by a shared verdict carries the run-record id of the run that
published it, as
[observability OBD9](../../ci/observability/SPEC.md#_11-run-records) requires.

_Rationale:_ BGX3 compares machine facts on reuse, but an existence query
cannot compare anything, so the facts enter the key. The gate keeps a run whose
other checks failed from vouching for its tests
([D43](./decisions.md#d43-amendments-from-the-nix-generated-ci-pr-accepted)).

## 10. The Nix backend

The Nix backend lowers the same action graph to Nix derivations, so that
`/etc/nix/machines` remote builders, the Nix store and binary caches execute
and share it. It uses neither dynamic derivations, recursive Nix nor
import-from-derivation: every derivation is known before any builds.

**BGN1: Same graph.** The Nix backend **must** lower the actions §4 defines, with
the same declared keys, argument vectors and declared outputs as the local
backend, plus the separate measurement output
([observability OBD8](../../ci/observability/SPEC.md#_11-run-records)).

- **Staging helper:** each derivation's builder is a small, deterministic
  staging helper. It copies or hard-links each store input, never symlinks it,
  to its repository-relative path under a private root directory. It
  hard-links an input only when the input and the private root are on one
  mount, and copies it otherwise.
- **The input list:** the helper reads the list of inputs to stage from a file
  (`passAsFile`), never from an argument or an environment variable, which
  `MAX_ARG_STRLEN` bounds.
- **Other systems:** a derivation for another system type uses that system's
  toolchain, whose identity enters its keys (§8).
- **The argument vector:** the helper then runs the action's normalized
  argument vector there, with the private root in the root placeholder's place
  (BGA6), and that measurement output's directory in the measurement
  placeholder's place. So the recorded paths are root-relative, exactly as in
  the local backend.

**BGN2: Sources.** A compile derivation's source inputs **must** be its declared
inputs plus the complete file sets of the import, C import and string import
roots it searches: the tree of its declared read set's input state (BGW7 and
BGW9 of the [fileset-native workspace](./fileset-native-workspace.md)). Each
enters the store as a content-addressed path that the build graph computes
itself, hashing each file in the same pass that copies it,
so the derivation reads a snapshot (BGS11). Whole-repository source copies are
not used.

An edit to any file under a searched root therefore re-runs the compiles that
search it, unlike the local backend's manifest check (BGK4).

A backend **may** narrow the inputs to a manifest that the local store holds
for the same declared key, under these constraints
([D32](./decisions.md#d32-nix-input-narrowing-is-kept-constrained-accepted)):

- **Still absent:** it narrows only while every absent candidate of that
  manifest is still absent.
- **Checked afterwards:** the narrowed build's own dependency output **must**
  list only files among its inputs, and only absent candidates that are
  absent from the full roots too. Otherwise, or if the build fails, it is
  rerun with the full roots.
- **Never shared:** a narrowed derivation's outputs **must not** be pushed to
  a shared store or binary cache.

_Rationale:_ D searches import roots in order, so a file created earlier on the
search path shadows the one the manifest resolved instead of failing. A
narrowed build that omits it compiles the old module and succeeds. A narrowed
derivation's identity also depends on the local store's history, which no
other machine shares.

**BGN3: Derivations without evaluation.** Derivations **must** be created
directly from their description (`nix derivation add`). Nix expression
evaluation is not on the build path.

- **Lowering:** derivations are added in topological order and in batches,
  and one already in the store is not added again.
- **Dry run:** a dry run computes each derivation's store path in process,
  without the Nix daemon, so it writes nothing (TDY2).

**BGN4: Content addressing.** `compile`, `archive` and `link` derivations
**should** be content-addressed (`ca-derivations`), so that a compile whose
output is unchanged stops the rebuild of the archives and links that consume
it. Where that feature is unavailable, the backend **must** fall back to
input-addressed derivations and report it. That is the exception policy for
this recommendation. `test` and `generate` derivations are input-addressed.

_Rationale:_ a content-addressed derivation is a claim that equal inputs give
equal bytes. A test's output records an observation, not a function of its
inputs, and a generator tool's determinism is not checked by the graph.

**BGN5: Agreement.** For the same declared key and manifest, the local backend
and the Nix backend **must** produce interchangeable outputs. The measurement
output ([observability OBD8](../../ci/observability/SPEC.md#_11-run-records)) is not
compared. The agreement oracle in
[testing.md](./testing.md#oracle-6-backend-agreement) checks it.

**BGN6: Diagnostics in the output.** A derivation's output **must** hold the
action's standard output, standard error and exit status. A derivation whose
action failed in a way BGA9 publishes therefore succeeds, with the failure
recorded, and the backend replays it as BGA7 requires. A test derivation that
records a failure is never reused (BGA9).

- **Reruns:** a test the backend must not reuse, because its output records a
  failure or a machine that does not match (BGX3), is rerun by lowering it
  again with one more environment attribute, naming the output it replaces.
  The new derivation's path therefore differs, and Nix runs it instead of
  substituting the old output.

**BGN7: Garbage-collector roots.** A run **must** hold an indirect
garbage-collector root for every store path it looks up or realises, from the
lookup until the run ends. A concurrent `nix-collect-garbage` therefore cannot
delete a result between its lookup and its use, as BGS4's leases ensure
locally.

**BGN8: Infrastructure failures.** A failure of the Nix machinery **must not**
be recorded or reported as the action's result:

- **Infrastructure:** an unreachable or crashed builder, a failed substitution
  or copy, a lost connection, or a builder killed for memory. The backend
  retries it, on another builder or locally, up to a bound, and reports it as
  an infrastructure failure when the bound is reached.
- **The action's own ending:** the staging helper reports the action's
  timeout or termination by a signal distinctly. That is the action's outcome,
  which BGA9 does not publish and the backend does not retry.

An outcome recorded in an output by BGN6 is authoritative.

_Rationale:_ a remote builder that dies mid-compile says nothing about the
compile. Reporting it as a compile failure would fail a run, and publishing it
would replay a failure no cold build gives (invariant 5).

## 11. Public surface

The library exposes these operations, under `sparkles.build_primitives`:

- **resolve:** a recipe, configuration, build type and platform, to resolved
  settings (§2);
- **plan:** a set of requested roots and roles, to a validated action graph
  with variant dedup and the layout lint (§§3–4);
- **key:** an action, to its declared key, and a manifest, to its result key
  (§5);
- **store:** look up, lease, publish, inspect and collect garbage (§6);
- **lower:** an action graph, to task nodes (BGA8) or to Nix derivations
  (§10).

Each operation returns its errors as values. Planning and keying read recipes,
lex source files for version pruning and the layout lint, digest files and
query `pkg-config`. They reach files only through the capability VFS, on the
roots §12 names, and perform no other I/O.

**BGP1: Planning's read set.** Planning **must** record its **read set** and
report it with the plan:

- every file it read or listed, with its content digest or listing digest;
- every path it probed and found absent;
- every symbolic link a lookup crossed, with its target (BGF3);
- every environment variable it consulted, by its full name, with where its
  value came from: this process's environment, or the toolchain table, whose
  digest the request holds. A name says nothing of its source;
- every `pkg-config` query, with its arguments.

The read set is what a plan depends on. A consumer that decides when to plan
again, such as `ci`'s invalidator list
([CIC5](../../ci/task-dag/SPEC.md#_4-selection-policy)), is checked against it.
See [D37](./decisions.md#d37-planning-records-its-read-set-accepted).

**BGP2: A plan reused while its read set holds.** A driver **may** keep a plan
with its read set and take it, instead of planning, for a later request. It
**must** take it only when the request is the same and every entry of the read
set still holds:

- **The request:** every value planning reads that the read set does not hold:
  the arguments, the tools and their toolchain's identity (BGT2), the toolchain
  table's digest (BGH4), the store's layout and format versions, the driver's
  own program, and the environment it reads before planning, every variable
  `pkg-config` or its wrapper may read among it. The capacity a run admits is
  no part of it: a test's thread count is bound by the run (BGA8).
- **A file:** its identity (device, inode, size, modification and change times)
  is the one recorded, found through the tree planning reads through under its
  rules (BGF3); it lies on the file system whose clock was read as planning
  began, and neither time is within two seconds of that clock, as BGK5 holds a
  cached digest; otherwise it is read, and its digest compared. The identity
  recorded **must** be taken on the handle that read the file, unchanged across
  the read, from bytes whose digest is the one planning recorded. A file in the
  Nix store holds while it exists.
- **A listing:** held unlisted when every directory it rests on keeps the
  identity recorded: each directory it listed (device, inode, size,
  modification and change times), reached from the root that serves it through
  no link, on the file system whose clock was read as planning began, neither
  time within two seconds of that clock; and each directory on the way down to
  it, reached through no link, as the same directory (device and inode). A
  directory's identity changes when an entry is added to it, removed, renamed
  or replaced, and the listing rests on every directory it listed, so one whose
  directories all hold names the same files; a change to a file's contents
  moves no directory, and no listing depends on it. The identities **must** be
  taken as the listing is made again for the plan kept, each on the handle
  that lists the directory, before it is listed, from a listing whose digest is
  the one planning recorded. A listing that met a link, beneath it or on the
  way down to it, an entry whose kind its directory did not tell, or an entry
  it could not read, keeps no identities; one that keeps none, or whose
  directories do not all hold, is made again and compared. Identities are kept
  only when the cache lies on a file system known to move a directory's times
  with every change to its entries, to within a second, and to answer a stat
  afresh (ext2 to ext4, XFS, btrfs, ZFS, F2FS, bcachefs, tmpfs); on any other, a network file system
  that may answer from a cache among them, every listing is made again.
- **A probe or a link:** made again through that tree, and compared. A lookup
  the tree refuses plans again.
- **A variable:** read again, and compared; one a host's entry in the toolchain
  table supplies is held by the table's digest in the request.
- **A `pkg-config` query:** held unasked only when the program and every
  directory it searches (its path variables, and its compiled-in default for
  the build platform; the entry's directory for a host) lie in the Nix store,
  whose contents are fixed by their names (BGK2), and the request holds them;
  otherwise asked again, and its answer compared.

Any entry that cannot be checked plans again. A reused plan **must** be the one
planning would make: the same actions, edges and rendered plan. The reason a
kept plan was not taken is reported. A dry run **must not** keep a plan, and a
kept plan **must** be published whole, under a name no other writer uses
before it is renamed into place. A driver that keeps plans **must** keep the one a
run makes while creating the cache, so the run after it does not plan again.

**BGP3: Planning's summaries, kept in the store.** What planning extracts
from a D file it scans, its **planning summary**, **must** be a function of
the file's bytes and the scanner alone: the module name, the imports, the
version and debug mentions, the string-built conditions, the imports a
`mixin` may make, and the places `isVersion` may be instantiated (which stand
for the tokens the `isVersion` lint reads). The layout lint's verdict on a file
(BGV5) is a function of its worktree-relative path, its bytes, the versions it
is checked under, and the presence of each module it asks about. A driver
**may** keep summaries and verdicts in the store, keyed by the digest of the
bytes and named by the scanner's identity (`ci`'s program: its path, size and
modification time), so that worktrees share them. It **must** take a kept
verdict only while every module it asked about is present or absent as it was,
and **must** treat a summary or verdict that does not decode as absent. Summaries of another scanner that no run has used for a week are removed by a run that writes its own. A plan
made with kept summaries **must** be the plan made without them. A dry run
**must not** write any (CIC1). The build platform's `pkg-config` answers
**may** be kept the same way, keyed by the program, the `PKG_CONFIG*` and
`NIX_PKG_CONFIG*` variables and the query, only while the program, every
directory those variables name, and its compiled-in default lie in the Nix
store (BGP2's condition for holding a query unasked). So **may** what a
compiler answers to `--version`, keyed by its path and where that leads, while
both lie in the Nix store. What a plan asked for **may** be kept again as one
file per request, read whole, under a digest of it.

**BGP4: A fresh plan reads each thing once.** Within one plan, a tree
**must** look each path up, read each file and stat each entry at most once,
answering repeats from what it found and noting each repeat in the read set as
the first; a lookup that faulted is made again, so each repeat reports it.
Work that depends only on a package's recipe, its platform and configuration
(its settings before variables are substituted, the packages a project
declares, its hidden edges), or only on a set of files and roots (the files a
compile reaches and their facts), **must** be done once per plan. A fresh plan
of the repository's `ci test` selection, with the store's summaries and
`pkg-config` answers present and no kept plan, **should** take under one
second on a 32-core host (D37).

**BGP5: A kept plan holds across an edit that changes no summary.** The read
set **must** record each D file planning scans, read through no link, by what
planning took from it, not by its bytes: its planning summary, with every line
number zeroed, and the layout lint's verdict under each set of versions it was
checked with (whether it parsed and its findings' messages, without lines),
with the questions that verdict asked of other modules and their answers. A
file read through a link, or read otherwise (a single-file package's recipe,
a string import), is recorded by its bytes. Each such entry keeps the digest
of the bytes it was taken from, whose identity vouches for it as a file
entry's does. Checking it holds the entry unread by that identity, else by
those bytes; bytes that changed are summarized again (from the store, else by
a scan), and the lint run again answered by the recorded answers, and the
entry holds while each digest is the one recorded and the lint asks nothing
else. A plan that so held **must** be kept again on the new bytes, its reads
alone rewritten. Line numbers are diagnostics and **must not** reach the kept
plan.

**BGP6: A kept plan holds across an edit that cannot change it.** A plan
takes one thing from the D files a compile can reach, its closure: which of
the version and debug identifiers passed down to it any of them mentions. A
plan that is kept **must** therefore be kept with its parts: each closure, and
for each file in it the file whose import led to it; the modules beneath each
import root listed; and every identifier passed down anywhere in the plan. A
file whose summary changed (BGP5) leaves the plan as it was when all of these
hold:

- its module name, string-built conditions, public imports, and places
  `isVersion` may be instantiated are the same, and it imports by a `mixin`
  if and only if it did before;
- no identifier it began or ceased to mention is one that is passed down;
- each import it gained leads, in each closure the file is in, to no file or
  to one already there;
- each import it lost led to no file, or to one that another import led to,
  or still does.

A root that was not listed, parts that do not parse or are another plan's, a
summary the store no longer holds, and the divergent mode (D13) take the plan
whole for no edit. A text file beneath a string import root holds while it
mentions the same identifiers.

**A plan made in part.** When some reads of a kept plan do not hold (a file
that appears or is gone, an edit to a recipe, a summary that changed
otherwise) and every other read is known to, the planner **must** make again
only what read one of them:

- a request is resolved again unless each read its resolution made holds; the
  plan is kept with what each request resolved to and what that read, the
  request named by all of it (its directory, configuration, build type,
  platform, registry sources and variables);
- a closure is followed again unless each file in it, and each listing it was
  found by, holds; its facts (the identifiers it mentions, and why none may be
  pruned) are taken with it, and the `isVersion` lint is made, as a fresh plan
  makes it, over each of its files that may use one;
- a layout verdict is made again unless it found nothing, on bytes that hold,
  and each module it asked about answers as it did.

The rest of planning runs whole on those parts. A recipe a request reads only
to find a package by name **must** be recorded for that request by the name
alone (`recipe-name`), so another package's recipe resolves nothing again. The
requests of a planner ask for no hidden edges (BGR8), which read every recipe.
A changed variable, `pkg-config` answer, toolchain or request, a refused
lookup, and parts that do not parse or are another plan's take nothing. A plan
made in part that fails **must** be made again taking nothing, so it fails as
a fresh one does. An entry that held by its own identity keeps that identity in
the plan made from it; any other is identified anew. A plan may be kept while
the run it was made for goes on; its actions are named by the digest of its
contents (BGS12), taken before.

A plan taken back, whole or in part, **must** equal the one made afresh: its
actions, edges, text and artifacts; and it **must** say it read all that one
read. A plan made while
a `pkg-config` query got no answer (it could not be started, or was killed)
**must not** be kept. With `SPARKLES_CI_PLAN_SHADOW=1`
the driver **must** also plan afresh, compare, and fail the run on any
difference, writing both plans to the cache's `plan-shadow` directory; a
difference made by a file that changed in between, or met while a `pkg-config`
query got no answer, is none; so is one a second fresh plan does not show. The
value `independent` plans afresh without the store's summaries and answers. A dry run or an explanation, which writes
nothing, makes no check. Without the
variable it **must** do so for one run in fifty that took a kept plan, after
the run's work; `SPARKLES_CI_PLAN_SHADOW=0` turns that off. CI sets it to
`independent`: a summary or answer the store holds wrongly would be in both
plans otherwise.

**BGP7: The whole-run record degrades per action.** A record **must** be named
by the plan's request and selection, not by the plan, and **must** hold, for
each hit, the digest of its action as planned, the facts noted while its key
was built and its result looked up, and the groups of facts beneath each path
those consulted (a file, a tree's root), which a memo shared between actions
may have answered. Facts of existence and of listings, which memos above
them answer (probe blocks, candidates, an ancestor's listing), and every fact
noted outside an action's key and lookup **must** be held for every hit, and
carried into each later record. A run **must** check
every fact; a fact held for every hit, which the record
names, that no longer holds serves nothing, but a listing. A directory whose identity moved
holds while its entries' names and kinds are those recorded, and a probe block
or a list of manifests while its bytes are.
Otherwise each hit **must** be served while its action is planned as it was,
its facts and groups hold, and every keyed producer of its action is served;
every other action is looked up. A listing that changed (a file that
appeared, is gone, or changed kind) serves a hit whose lookup rested on a
probe block (BGK2) only while that block, decided again on the listings of
now, finds each of its candidates absent; one whose list of manifests did not
start with the manifest it was served through, or which rests on candidates
outside a block, is looked up; one that rests on no listing is served. The
listing is recorded as it is now. A run that served or looked up results
**must** keep a record of them, the served ones with the facts they rested
on, without any hit whose keyed producer it does not hold; a run that ran an
action keeps the rest; one whose key or lookup read the output of an action
that is not among its producers, nor theirs, is no hit of the record. BGS12's fail-closed rules
hold: a fact that cannot be
established reuses nothing that rests on it.

## 12. File-system access

The build graph reaches the file system only through the
[capability VFS](../../base/vfs/SPEC.md): a held directory handle and one name
beneath it, never a path resolved from the process's root. Its listings are
[fileset](../filesets/SPEC.md) resolutions answered through that VFS. The
processes an action starts are outside this section: a compiler, linker,
generator or test reads paths, and the manifest and BGK8 check what it read.

**BGF1: Every operation through the VFS.** Every file-system operation the
build graph performs itself **must** be a VFS operation on a handle
([VFO3](../../base/vfs/SPEC.md#vfo3-the-operation-set)), on a backend its
caller supplies ([VFB1](../../base/vfs/backends.md#vfb1-the-concept)):
`RingVfs` for operations the task-DAG executor runs on its event loop,
`BlockingVfs` for planning in a process without one, and `MemVfs` in tests.
This covers:

- reading recipes and lockfiles (§2), and lexing sources (BGV1, BGV5);
- digesting files and probing absent candidates (BGK2, BGK5, BGK9), and the
  stat proxies of BGK7;
- creating action output and measurement directories (BGA3);
- every store operation (§6).

No module of the build graph **may** call `std.file`, open a `std.stdio.File`,
or make a system call that names a path.

**BGF2: The roots.** The only directories the build graph opens with
`openRoot` ([VFH7](../../base/vfs/SPEC.md#vfh7-the-ambient-constructor))
**must** be these, each once per run:

| Root                                                          | Rights                          | Policy               |
| ------------------------------------------------------------- | ------------------------------- | -------------------- |
| the worktree                                                  | read-only                       | `symlinks = beneath` |
| the store, `<store>` (BGS1)                                   | all; entries created owner-only | the default          |
| the worktree's private git directory (BGK5)                   | create, write, remove           | the default          |
| each pinned registry source directory (BGR4)                  | read-only                       | the default          |
| each directory a `pkg-config` query or a link searches (BGK9) | read-only                       | the default          |
| each host toolchain directory (BGT3)                          | read-only                       | `symlinks = beneath` |

Every other access descends from one of them, and the read set (BGP1) names
each entry by its root and the path beneath it.

_Rationale:_ a read-only worktree makes invariant 6 a property of the types:
no planning or keying code holds a handle that can write the source tree. A
fixed set of roots makes everything the graph can reach enumerable, and every
escape from it findable by searching for `ambientAuthority(`.

**BGF3: Links in the worktree.** A committed relative link whose target stays
in the worktree **must** resolve
([VFP5](../../base/vfs/SPEC.md#vfp5-beneath)); `ui-app`'s link to its
resilience catalog is one
([D24](./decisions.md#d24-a-test-reads-a-specification-through-a-link-accepted)).
A link that is absolute or climbs above the worktree **must** fail planning
with the VFS's `escapesRoot`, naming the link. The read set records every link
a lookup crossed, with its target, so retargeting a link changes the plan.

**BGF4: Store operations.** The store **must** mutate itself with the VFS's
primitives on handles beneath `<store>`:

- **Publication** moves a staged entry into `results/` with `renameAt`, which
  cannot leave the store's root
  ([VFO8](../../base/vfs/SPEC.md#vfo8-rename-stays-in-one-root)).
- **Manifest lists, preimages and digest records** are written with
  `writeFileAtomic` ([VFO9](../../base/vfs/SPEC.md#vfo9-atomic-write)).
- **Eviction and discard** remove trees with `removeTree`, which never
  descends a link ([VFD2](../../base/vfs/SPEC.md#vfd2-never-descend-a-link)).

The store's root refuses links
([VFP4](../../base/vfs/SPEC.md#vfp4-no-symlinks)). A link planted in the
store fails the lookup that meets it with `symlinkRefused`, and BGS6 treats
its entry as corrupt.

**BGF5: Listings are filesets.** Every directory listing the build graph
makes, such as a source root's modules, the string import roots that pruning
scans (BGV1), and a generator's declared input directories (BGG3), **must** be
a fileset resolved by the fileset driver over the root that holds it
([FSD1](../filesets/SPEC.md#_11-drivers-fsd)). The graph walks no directory
itself, and the listing digests BGP1 records come from the resolution.

**BGF6: Identity for digest caching.** BGK5's cache tuple and BGK7's stat
proxies **must** come from the VFS's `Stat`, with the file identity and the
change time requested in its mask
([VFO6](../../base/vfs/SPEC.md#vfo6-stat)). The tuple is the subtree cache's
fingerprint ([FSC2](../filesets/SPEC.md#_12-the-subtree-cache-fsc)). A tuple
decides only whether a file is read again; it never stands in for a handle.

See [D44](./decisions.md#d44-the-build-graph-reaches-files-through-the-vfs-accepted).
