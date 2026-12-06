---
status: draft
owner: sparkles:nix
---

# `sparkles:nix` — Specification

## Abstract

`sparkles:nix` embeds the Nix evaluator in D programs. Through it a program
opens a Nix store, evaluates Nix expressions and flakes, builds derivations,
and reads the results back as typed D values, all in-process rather than by
running the Nix command-line tool and parsing its output. It binds Nix's C
API in two layers: a raw layer compiled from the C headers themselves, so it
cannot drift from the Nix it links against, and a memory-safe layer that owns
every handle and returns each ordinary failure as a value. Linked against
Determinate Nix, whose evaluator is thread-safe, it lets several threads
evaluate in one evaluator at once, and forces many attributes in one call
with each failure kept to its own attribute.

## Introduction

Tools that work with Nix need the values a Nix expression produces: the
outputs of a [flake](https://nix.dev/manual/nix/latest/command-ref/new-cli/nix3-flake),
a package's version, the derivation of every output a build planner may
schedule. The usual route runs the `nix` command and parses its JSON output.
That costs a process and a fresh evaluation per question, forces everything
it prints, and reports errors as text on standard error. A planner that needs
the derivation paths of several hundred outputs for three systems pays it
again on every run: one `nix eval` of Sparkles' CI targets took 38 seconds
([CPD12](../ci/pipeline/decisions.md#cpd12-evaluate-on-determinate-nix-in-process-in-parallel)).
Nix also ships a [C API](https://nix.dev/manual/nix/latest/c-api) for
embedding its evaluator, and the Rust
[`nix-bindings-rust`](https://github.com/nixops4/nix-bindings-rust)
workspace, on which nixops4 and devenv build, shows that real tools can rely
on it.

The C API is not usable as-is from safe code, and not at all from several
threads. Each call reports failure through a separate error context rather
than its return value; each handle must be released by hand; strings arrive
through callbacks. The evaluator allocates on its own
[Boehm garbage collector](https://www.hboehm.info/gc/), which scans and
stops only the threads registered with it, yet the C API has no call that
registers a thread. Upstream Nix's evaluator is single-threaded in any case.
[Determinate Nix](https://github.com/DeterminateSystems/nix-src), a
distribution of Nix with the same C API, runs one evaluator on many threads
(its `eval-cores` setting). Each evaluator copies such settings from the
ambient configuration when it is built, and Determinate's C API has no call
that sets one for a single evaluator.

The library collapses `nix-bindings-rust`'s split between raw and safe
crates into one package. The raw layer is
[ImportC](../../guidelines/importc-c-libraries.md) compiling the installed
Nix headers, so every C declaration is callable from D with exactly the
layout of the linked Nix. The wrapper layer turns each C convention into a
D one: the error context becomes a returned result, manual release becomes
handles that free their resource exactly once, string callbacks become
output ranges. It fills what the C API leaves out: a guard that registers a
thread by calling the collector's own registration functions, found in
the `libgc` Nix loaded; settings passed to one evaluator's builder; and a helper that forces many attributes of one
value, on several threads when the linked Nix allows it, returning one
result per attribute. The library links Determinate Nix by default and
upstream Nix in a second, equally tested configuration. Only Determinate
lets several threads evaluate at once; which Nix a process loaded is
observable at run time.

The library binds Nix; it does not change it. Parallelism inside one
evaluation (`eval-cores`, `builtins.parallel`) is Determinate's, enabled
through its settings; the library adds threads of its own only for the
many-attribute helper and lets callers add theirs. It does not make upstream
Nix's evaluator thread-safe, cache evaluations across runs (the CI pipeline's
[CPD13](../ci/pipeline/decisions.md#cpd13-an-evaluation-cache-keyed-on-traced-reads)
does that in a Nix fork), implement Nix functions with D callbacks, or model
packages and SBOMs. The three additions to the C API that would make its own
workarounds unnecessary are drafted in [C API proposals](./c-api-proposals.md).
The wrapper layer allocates on D's garbage-collected heap, because an
evaluator that runs its own collector cannot be allocation-free.

§1 restates the layers and rules as the contract at a glance, §2 lays out the
modules, and §3 the raw bindings and the two Nixes they link. §4 and §5 define
error handling and string bridging, and §6 the library lifecycle, settings,
and the threading and collector model. §7–§10 specify the store, evaluation,
values (including §9.8, forcing many attributes) and flakes, §11 the facade,
§12 the safety conventions, §13 the example application and §14 the
non-goals. Delivery order, milestones and the evidence for each requirement
live in [PLAN.md](./PLAN.md); the binding workflow in
[Integrating C Libraries](../../guidelines/importc-c-libraries.md).

## 1. Overview

`sparkles:nix` lets D programs **embed the Nix evaluator**: open a store,
evaluate Nix expressions and flakes, and extract typed values — by binding
Nix's C API (`libnixutil-c`, `libnixstore-c`, `libnixexpr-c`,
`libnixfetchers-c`, `libnixflake-c`, `libnixmain-c`).

It has two layers, in the same spirit as `nix-bindings-rust`'s `*-sys` +
safe-wrapper split:

1. **Raw bindings** (`sparkles.nix.c`) — an [ImportC](../../guidelines/importc-c-libraries.md)
   shim that `#include`s the real Nix C headers, so every C declaration is
   a callable D symbol whose layout can never drift from upstream. This is
   the analogue of `libs/ghostty` and the `*-sys` crates.
2. **High-level wrappers** (`sparkles.nix.*` D modules) — idiomatic,
   memory-safe D over the raw layer: RAII handles, `Expected`-based errors,
   output-range string bridging, and lazy/strict value extraction. This is
   the analogue of the safe `nix-bindings-{util,store,expr,fetchers,flake}`
   crates, collapsed into one dub package.

Core rules:

- The raw layer is a faithful, attribute-stamped (`nothrow @nogc`) view of
  the C ABI; it adds nothing. All ergonomics live in the wrapper layer.
- Every fallible wrapper operation returns
  [`NixResult!T`](#_4-error-handling) (`Expected!(T, NixError)`) — no
  exceptions cross the API for ordinary failures (bad expression, type
  mismatch, missing attribute, build failure). Programmer/contract
  violations (a C function returning `null` _without_ setting an error,
  context-allocation failure) are asserts/`Error`s, not `NixResult`.
- Resource handles (`Store`, `StorePath`, `EvalState`, `Value`, the flake
  types) are RAII structs that free/decref exactly once. Shared handles are
  reference-counted; value handles participate in Nix's GC refcount.
- A thread touches Nix values only while registered with Nix's collector
  (§6.3). Several registered threads evaluate in one `EvalState` at once
  only when the linked Nix evaluates in parallel (Determinate Nix).

A consumer who only wants to evaluate an expression touches four names:

```d
import sparkles.nix;

auto nix = NixSession.open().value;            // init + GC + dummy store + eval state
auto v   = nix.eval("1 + 2").value;            // NixResult!Value
assert(nix.requireInt(v).value == 3);
```

## 2. Package and module layout

| Identifier      | Value                        |
| --------------- | ---------------------------- |
| Dub sub-package | `sparkles:nix`               |
| Source root     | `libs/nix/src/sparkles/nix/` |
| Package module  | `sparkles.nix`               |

`libs/nix` is **one** dub package with internal modules mirroring the Nix C
library layering (util → store → expr → fetchers → flake), not a package
per layer.

| Module                 | Contents                                                                                                           |
| ---------------------- | ------------------------------------------------------------------------------------------------------------------ |
| `sparkles.nix`         | Public re-exports (`package.d`) + the `NixSession` convenience facade                                              |
| `sparkles.nix.c`       | Raw ImportC bindings (generated by compiling `c.c`) — `import sparkles.nix.c;` for the raw ABI                     |
| `sparkles.nix.error`   | `NixErrCode`, `NixError`, `NixResult!T`, `NixContext`, `checkCall`                                                 |
| `sparkles.nix.strings` | `nix_get_string_callback` ↔ output-range bridge (`StringSink`, `collectString`)                                    |
| `sparkles.nix.library` | `initNix`, `nixVersion`, `parallelEvaluation`, `getSetting`/`setSetting`                                           |
| `sparkles.nix.gc`      | `GcThreadGuard`, `isGcRegisteredThread`: thread registration with Nix's collector (§6.3)                           |
| `sparkles.nix.store`   | `Store`, `StorePath`                                                                                               |
| `sparkles.nix.eval`    | `EvalState`, `EvalStateBuilder`; the `require*`/`mk*`/`call*` value operations (they need a state)                 |
| `sparkles.nix.value`   | `ValueType`, `Value` (refcounted handle), the `package`-visible adopt/retain factories                             |
| `sparkles.nix.force`   | `forceAttrPaths`, `ForceTarget`, `ForceOptions`, `ForcedAttr`: many attributes at once (§9.8)                      |
| `sparkles.nix.flake`   | `FetchersSettings`, `FlakeSettings`, `FlakeReference`, `FlakeReferenceParseFlags`, `FlakeLockFlags`, `LockedFlake` |

Module-dependency direction matches the C layering and the Rust crates:
`error`/`strings` are the base; `library` and `store` build on them; `gc`
builds on `library`; `value` is standalone (just the handle); `eval` depends
on `store` + `value`; `force` and `flake` depend on `eval`. `package.d`
re-exports all and adds `NixSession`.

`libs/nix/src/sparkles/nix/c.c` is the ImportC shim; it includes the whole
public C surface (the flake header transitively pulls in fetchers/store/util/
expr; value + external + main are included explicitly):

```c
// The Nix C API is stateful (it mutates global settings, opens stores, runs
// a GC) so `pure` is omitted; `nothrow @nogc` is accurate — the C functions
// neither throw D exceptions nor use the D GC. See importc-c-libraries.md.
#pragma attribute(push, nogc, nothrow)
#include <nix_api_util.h>
#include <nix_api_main.h>
#include <nix_api_store.h>
#include <nix_api_value.h>
#include <nix_api_external.h>
#include <nix_api_expr.h>
#include <nix_api_fetchers.h>
#include <nix_api_flake.h>
#pragma attribute(pop)
```

## 3. The raw bindings layer

`sparkles.nix.c` exposes the Nix C ABI verbatim. Rules:

- It is `targetType "sourceLibrary"` so dub's pkg-config `--cflags` reach
  ImportC (the [`sourceLibrary` gotcha](../../guidelines/importc-c-libraries.md#the-sourcelibrary-gotcha-read-this)).
- `dub.sdl` lists the link libraries by their **pkg-config package names**
  (which match the `.pc` files, so dub resolves both `--cflags` and
  `--libs`), per configuration (§3.1). Each `.pc` `Libs:` field emits the
  real link flag (`-lnixstorec`, …); transitive deps come via the `.pc`
  `Requires:` field.
- ImportC enum members are enum-scoped in D: write `nix_err.NIX_OK`,
  `ValueType.NIX_TYPE_INT`. The wrapper layer defines clean D enums
  (`NixErrCode`, `ValueType`) so consumers never touch the raw names.
- Function-like and non-trivial macros do not import: `NIX_VALUE_CALL`
  (variadic) and `NIX_DEPRECATED` are re-expressed in D (the former as
  `EvalState.callMulti`, the latter ignored — bind `nix_value`, not the
  deprecated `Value` alias).
- Three distinct C callback shapes exist and must be kept as separate
  `extern(C)` function-pointer aliases (the wrapper layer does this): the
  generic string sink `(const char* start, uint n, void* user_data)`; the
  realise output `(void* userdata, const char* outname, const StorePath* out)`;
  and the fs-closure `(nix_c_context* ctx, void* userdata, const StorePath* sp)`.

Consumers needing an unbound corner of the API can `import sparkles.nix.c;`
and call the raw symbols directly; this is supported but unsafe.

LDC's ImportC rejects the C23 attribute on the deprecated `Value` alias
(`[[deprecated("use nix_value instead")]] typedef nix_value Value;`), so the
headers the shells provide have every `[[…]]` attribute stripped
(`nix/shells/nix-c-api.nix`).

### 3.1 The two Nixes

**NX1: Determinate Nix by default.** The `library` and `unittest`
configurations **must** link the C API of Determinate Nix, at the release
the flake input `determinate-nix-src` pins, through the `.pc` names
`nix-util-c` … `nix-main-c`.

**NX2: Upstream Nix as a tested second.** The `upstream` and
`unittest-upstream` configurations **must** link upstream Nix's C API
(nixpkgs' `nixVersions.latest`) through the same names with an `-upstream`
suffix (`nix-expr-c-upstream`, …), and define the version identifier
`SparklesNixUpstream`. Every library test that holds for both Nixes **must**
run in both test configurations, and CI **must** run both.

_Rationale:_ upstream Nix is what most hosts have and what the C API is
specified against; Determinate's is a superset whose parallel evaluator the
library relies on. Testing both keeps the library from depending on
Determinate where it does not mean to.

**NX3: One Nix per process, the configured one.** A process **must** load
exactly one Nix's libraries. Each test configuration **must** check, at run
time, that the Nix it loaded is the one it names
(`parallelEvaluation` is true exactly when `SparklesNixUpstream` is not
defined).

_Rationale:_ both Nixes name their libraries `libnix*c.so` and Determinate's
`libnixexpr` needs its own patched collector, so whichever directory a link
searches first wins, silently. The development shells therefore provide both
only through their `.pc` files, never as packages whose library directories
every link searches first.

## 4. Error handling

Every Nix C function reports failure through an out-of-band
`nix_c_context*` (first argument), not its return value. The wrapper layer
captures both the **code** and the **message** into a value-type error.

```d
/// Mirror of the C `nix_err` enum, as a clean D enum.
enum NixErrCode : int
{
    ok          =  0,   /// NIX_OK
    unknown     = -1,   /// NIX_ERR_UNKNOWN — non-nix C++ exception
    overflow    = -2,   /// NIX_ERR_OVERFLOW
    key         = -3,   /// NIX_ERR_KEY — unknown setting / out-of-bounds index
    nixError    = -4,   /// NIX_ERR_NIX_ERROR — a nix::Error (eval/build failure)
    recoverable = -5,   /// NIX_ERR_RECOVERABLE — transient primop failure

    // Wrapper-synthetic codes (positive, never returned by the C API):
    typeMismatch = 1,   /// a value had a type other than the one requested
    unsupported  = 2,   /// the linked Nix lacks what the operation needs
}

/// A captured Nix error: the code plus a copy of the borrowed message
/// (the C `nix_err_msg` pointer is only valid until the next call, so it
/// is copied out immediately). `message` is a GC string — the high-level
/// layer is GC-using by design (§12), so this is consistent.
struct NixError
{
    NixErrCode code;
    string message;
    void toString(W)(ref W w) const;   // "<code>: <message>"
}

/// The result type of every fallible wrapper operation.
alias NixResult(T) = Expected!(T, NixError);
```

A missing attribute is reported by Nix as an evaluation error
(`NixErrCode.nixError`, message "attribute … missing"), not as `key`;
`requireAttrOpt` (§9.4) tells absence apart by `nix_get_attr_byname`'s own
code.

The two construction helpers (cf. `parseOk`/`parseErr` in `versions`):

```d
NixResult!T nixOk(T)(T value);          // success
NixResult!T nixErr(T)(NixError e);      // failure
NixResult!void nixOk();                 // success, no payload
```

`NixContext` is the RAII wrapper over `nix_c_context*` plus the call helper.
A context carries no meaningful state between calls (every C function clears
it on entry and `checkCall` clears it on error). The wrapper operations
create one per call, so no context is ever shared between threads.

```d
struct NixContext               // move-only
{
    @disable this(this);
    static NixContext create();          // nix_c_context_create; asserts non-null
    ~this();                             // nix_c_context_free
    nix_c_context* ptr() return;
    NixResult!void check();              // read nix_err_code; on !ok copy nix_err_msg → NixError; clear
}
```

`checkCall` is the workhorse: it splices the context pointer in as the C
function's first argument, invokes it, then checks. It returns
`NixResult!void` for `nix_err`-returning calls (the code is redundant with
the context) and `NixResult!R` for value/pointer-returning calls.

```d
/// `checkCall!nix_store_open(ctx, uri, params)` → NixResult!(Store*)
/// `checkCall!nix_value_force(ctx, state, v)`   → NixResult!void
template checkCall(alias fn)
{
    auto checkCall(Args...)(ref NixContext ctx, auto ref Args args);
}
```

`checkCallOptKey` is the variant that maps `NIX_ERR_KEY` to a "not found"
rather than an error — its result is `NixResult!(Nullable!T)`, yielding a
null `Nullable` when the key is absent. This backs `requireAttrOpt` (§9.4).

## 5. String bridging

Nix returns strings by invoking a caller-supplied callback with a
**borrowed, possibly non-NUL-terminated** `(start, n)` buffer, never by
handing out ownership. The wrapper bridges this to a D **output range** —
the same move `core_cli` makes everywhere (cf. `prettyPrint`'s `Writer`).

```d
/// `extern(C)` trampoline: recovers the output range from `userData` and
/// `put`s the borrowed slice. One instantiation per writer type `W`.
extern(C) void stringSinkCallback(W)(const(char)* start, uint n, void* userData) nothrow;

/// Drive a string-returning C function into `writer`. `call` is a delegate
/// that invokes the C function with the supplied callback + user_data, e.g.
///   collectStringInto(ctx, w, (cb, ud) => nix_get_string(ctx.ptr, v, cb, ud));
NixResult!void collectStringInto(W, Call)(ref NixContext ctx, ref W writer, scope Call call);

/// Convenience: collect into a fresh GC string.
NixResult!string collectString(Call)(ref NixContext ctx, scope Call call);
```

Invariants carried over from the Rust bridge: a `null start` with `n == 0`
yields the empty string; the sink is written exactly once. The `@nogc`
`collectStringInto` form lets callers sink into a `SmallBuffer`; the
`collectString` form is the GC convenience used by most of the API.

## 6. Library lifecycle, settings, threading & GC

### 6.1 Initialization

```d
/// Idempotent, process-global, run-once. Chains nix_libutil_init →
/// nix_libstore_init → nix_libexpr_init (which initializes the Boehm GC,
/// allows thread registration and registers the calling thread). Caches a
/// value-type NixError so repeat calls return the same result cheaply.
/// Must run before opening a Store or building an EvalState.
NixResult!void initNix();

/// The linked libnix version (`nix_version_get`), e.g. "2.35.6". Determinate
/// Nix reports the upstream version it is based on.
string nixVersion();

/// Whether the loaded Nix evaluates one EvalState on several threads at once.
bool parallelEvaluation();
```

**NX4: Parallel evaluation is detected, not assumed.** `parallelEvaluation`
**must** return true exactly when the loaded `libnixstore` exports
Determinate Nix's version string (`nix::determinateNixVersion`), and
**must not** require `initNix`.

_Rationale:_ the C API has no capability query, and the version both Nixes
report through `nix_version_get` is the upstream one. The exported string is
what `nix --version` prints as "Determinate Nix".

### 6.2 Settings

Nix has two kinds of settings. Process-global ones (`experimental-features`,
store and fetcher defaults) live in Nix's global configuration, mutable with
no internal locking: `getSetting`/`setSetting` are serialized by a library
mutex and meant for start-up configuration. Evaluator settings
(`eval-cores`, `pure-eval`, `restrict-eval`, …) are copied into each
`EvalState` when it is built and **ignore** `setSetting`: Nix's global copy
is never read by an evaluator the C API builds.

```d
NixResult!void   setSetting(in char[] key, in char[] value);   // nix_setting_set
NixResult!string getSetting(in char[] key);                    // nix_setting_get (string sink)

/// Enabling flakes is the common case (an experimental feature):
///   setSetting("experimental-features", "flakes");

/// One evaluator's settings (§8):
///   EvalStateBuilder.create(store).setting("eval-cores", "0").build();
```

**NX5: Per-evaluator settings.** `EvalStateBuilder.setting(key, value)`
**must** apply `key = value` to the evaluator that builder builds and to no
other, overriding the ambient value, with later calls for one key winning.
With a Nix that has `nix_eval_state_builder_set_setting` (upstream 2.36 and
later; `perStateSettingSetter`, decided from the compiled headers), it
**must** use it, and an unknown key **must** fail `build` with `key`.
Otherwise it **must** pass the settings through `NIX_CONFIG` while
`nix_eval_state_builder_load` reads the ambient configuration, restoring
`NIX_CONFIG` before `build` returns; a key or value containing a newline, or
a key containing `=`, **must** fail `build` with `key`, and settings with
`loadAmbientSettings(false)` **must** fail it with `unsupported`.

_Rationale:_ `NIX_CONFIG` is the one channel Determinate 3.24's C API reads
into a builder. Changing the environment races a concurrent `getenv` on
another thread, so evaluators that need settings are built before such
threads start; [C API proposal 3](./c-api-proposals.md#proposal-3-per-evaluator-settings-in-determinate-nix)
removes the workaround.

### 6.3 Threading & GC model

Nix allocates every value on a Boehm–Demers–Weiser collector. The collector
scans the stacks and registers of the threads registered with it, and stops
exactly those threads while it collects. A thread it does not know may hold
the only reference to a value it then frees, or keep mutating the heap while
it marks. `initNix` registers the thread that calls it and allows further
registration (`GC_allow_register_threads`); the C API offers nothing more.

**NX6: A registered thread for every value.** A thread **must** be
registered with Nix's collector while it evaluates, forces, reads, creates or
releases values in memory the collector scans. The thread that called
`initNix` is registered for the life of the process; any other thread
registers by holding a `GcThreadGuard`.

**NX7: The thread guard.** `GcThreadGuard.enter()` **must** register the
calling thread with the collector the loaded `libnixexpr` uses, with the
stack base the collector computes for it (`GC_get_stack_base`), unless the
thread is registered already. The guard **must** unregister the thread on
destruction exactly when it registered it (`ownsRegistration`), so guards
nest and the `initNix` thread keeps its registration. A guard that cannot
register (no Boehm collector, a collector without threads) **must** say why
through `status`, own nothing, and leave the thread unregistered. The guard
is move-only and is destroyed on the thread that made it.

_Rationale:_ the collector's functions (`GC_get_stack_base`,
`GC_register_my_thread`, `GC_unregister_my_thread`,
`GC_thread_is_registered`) are found at run time in the process's global
symbol scope, not linked: the collector that answers is then the one
`libnixexpr` loaded. Linking `-lgc` could add a second copy of `libgc`,
and Determinate's `libnixexpr` needs its own patched one.
`GC_allow_register_threads` is not called: `initNix` already did, on the
thread that initialized the collector, as the collector requires.

**NX8: Parallel evaluation in one evaluator.** With a Nix for which
`parallelEvaluation` is true, any number of registered threads **may** force
and read values of one `EvalState` at once; a thunk one thread is forcing is
awaited by another, not forced twice. With upstream Nix, at most one thread
**must** evaluate in an `EvalState` at any time, and the caller **must**
order those evaluations (a mutex, or handing the state between threads).

**NX9: Handles across threads.** `Value` copy and destruction
(`nix_value_incref`/`decref`) **may** run on any registered thread; the
reference count is the collector root that keeps a value alive while only
D memory, which the collector does not scan, refers to it. An `EvalState`
handle **must not** be copied concurrently from several threads (its count
is not atomic): threads share one by reference.

**NX10: Two collectors.** While threads of the library's own run, D garbage
collection **must** be disabled. D's collector and Nix's each stop the
world with signals whose handlers block the other's, so a collection of each
at once deadlocks. A caller that runs its own registered threads **should**
do the same, unless it knows that none of them allocates on D's heap while
another collects.

Deep Nix expressions recurse deeply. Evaluation threads **should** have
large stacks; the library's own have 64 MiB, the size nixops4 and devenv
use.

## 7. Store

`Store` is a reference-counted handle (so an `EvalState` can hold a copy
that keeps the store alive for its whole lifetime — the C `EvalState` owns a
reference to the store internally). The free call (`nix_store_free`) runs
once, when the last `Store` copy drops.

```d
struct Store
{
    /// Open a store. `uri` null/empty → the default store; "dummy://" → an
    /// in-memory store needing no daemon (ideal for pure evaluation).
    /// `params` is an optional set of key=value backend parameters.
    static NixResult!Store open(in char[] uri = null,
                                in string[string] params = null);

    string uri();          // nix_store_get_uri        (string sink)
    string storeDir();     // nix_store_get_storedir   (string sink)
    string version_();     // nix_store_get_version    (may be empty)

    NixResult!StorePath parsePath(in char[] path);   // nix_store_parse_path
    NixResult!bool      isValidPath(in StorePath p); // nix_store_is_valid_path

    /// Build/realise a derivation path; returns output-name → realised path.
    /// Bridges the C (outname, outpath) callback into the map; borrowed
    /// StorePaths are cloned before being stored.
    NixResult!(StorePath[string]) realise(in StorePath drvPath);
}

struct StorePath               // single-owner; deep-clones on copy via nix_store_path_clone
{
    string name();             // nix_store_path_name (string sink)
    StorePath dup();           // nix_store_path_clone
    ~this();                   // nix_store_path_free
}
```

Derivation handling (`nix_derivation_*`), closure queries
(`nix_store_get_fs_closure`), and `copyClosure` are part of the C surface
and exposed thinly when needed; the core deliverable is store-open +
parse/valid/realise.

## 8. Evaluation

`EvalState` is a reference-counted handle holding the C `EvalState*` and the
`Store` (kept alive). It is built through a fluent builder.

```d
struct EvalStateBuilder
{
    static EvalStateBuilder create(Store store);                // nix_eval_state_builder_new
    ref EvalStateBuilder lookupPath(scope const(char[])[] entries) return;  // NIX_PATH entries
    ref EvalStateBuilder loadAmbientSettings(bool on = true) return;        // nix.conf/env
    ref EvalStateBuilder setting(in char[] key, in char[] value) return;    // one evaluator's (NX5)
    ref EvalStateBuilder flakes(ref FlakeSettings settings) return;         // see §10
    NixResult!EvalState build();                              // nix_eval_state_build (+ _load, _set_lookup_path)
}

struct EvalState
{
    /// Convenience: builder with the given lookup paths and ambient settings on.
    static NixResult!EvalState create(Store store, scope const(char[])[] lookupPath = null);

    /// Parse + evaluate an expression to WHNF (it forces the top value).
    /// `path` is the base dir for relative paths in `expr` (e.g. "<string>").
    NixResult!Value eval(in char[] expr, in char[] path = "<string>");  // nix_expr_eval_from_string
}
```

The builder is move-only, so `create` returns it directly and records any
failure, which `build` returns. With Determinate Nix, an evaluator built with
`eval-cores` other than 1 runs that many evaluation threads of its own
(0: one per core, at most 32); they parallelize work inside one evaluation,
such as `builtins.parallel` and the instantiation of a derivation's inputs.

Value **operations** that require the state (forcing, list/attr access,
construction, calls) are methods on `EvalState` (§9), matching the C API
where these take an `EvalState*` and matching `nix-bindings-rust`.

## 9. Values

### 9.1 The handle

`Value` is a thin, GC-refcounted handle over `nix_value*`. Copying a
`Value` increfs (retain); destroying it decrefs (release) — so it behaves
like Rust's `Clone` and a `shared_ptr`. Refcount errors are swallowed (the
only failure mode is a leak), keeping copy/destruction `nothrow`.

```d
struct Value
{
    ValueType type() const;        // discriminant of the *forced* value (THUNK before forcing)
    bool isNull() const;           // handle is empty (no underlying value)
    this(this);                    // nix_value_incref (retain)
    ~this();                       // nix_value_decref (release)

    // package-visible factories used across the library:
    package static Value adopt(nix_value* p);   // take a +1 ref (no incref); decref on drop
    package static Value retain(nix_value* p);   // incref now; decref on drop
}

enum ValueType   // clean mirror of the C ValueType (NIX_TYPE_*)
{
    thunk, integer, float_, boolean, string_, path, null_,
    attrs, list, function_, external, failed,
}
```

The eval-state lifetime is **not** encoded in the type (the GC keeps values
alive while a `Value` holds a ref); the invariant — don't use a `Value`
after its `EvalState` is gone — is documented, not type-enforced. (Same
choice as `nix-bindings-rust`.)

### 9.2 Forcing

```d
NixResult!void      force(in Value v);        // nix_value_force (to WHNF)
NixResult!void      forceDeep(in Value v);    // nix_value_force_deep (⚠ stack overflow on cycles)
NixResult!ValueType valueType(in Value v);    // forces if needed, returns the resolved type
```

### 9.3 Typed extraction

Each `require*` forces the value to WHNF, type-checks (returning a
`NixError` describing the mismatch on failure), then reads. `*Strict`
additionally forces returned children.

```d
NixResult!long    requireInt(in Value v);     // nix_get_int
NixResult!double  requireFloat(in Value v);   // nix_get_float   (fills a gap nix-bindings-rust lacks)
NixResult!bool    requireBool(in Value v);    // nix_get_bool
NixResult!string  requireString(in Value v);  // nix_get_string  (string sink → GC string)
NixResult!void    requireStringInto(W)(in Value v, ref W writer);   // @nogc sink overload
NixResult!string  requirePath(in Value v);    // nix_get_path_string
```

### 9.4 Lists and attribute sets

```d
NixResult!uint        listSize(in Value v);                  // nix_get_list_size
NixResult!(Value[])   requireList(in Value v);              // strict: forces every element
NixResult!(Nullable!Value) listAt(in Value v, uint i);      // forces element i, null if OOB

NixResult!uint        attrCount(in Value v);                 // nix_get_attrs_size
NixResult!Value       requireAttr(in Value v, in char[] name);          // get_attr_byname (required)
NixResult!(Nullable!Value) requireAttrOpt(in Value v, in char[] name);  // NIX_ERR_KEY → null
NixResult!(string[])  attrNames(in Value v);                // sorted (Nix order is unspecified; we sort)
```

### 9.5 Construction

Mirrors the allocate-uninitialized → init → adopt pattern; fills the
creators `nix-bindings-rust` omits (bool/float/null/path/list).

```d
NixResult!Value mkInt(long i);
NixResult!Value mkFloat(double d);
NixResult!Value mkBool(bool b);
NixResult!Value mkNull();
NixResult!Value mkString(in char[] s);
NixResult!Value mkPath(in char[] s);
NixResult!Value mkList(scope Value[] items);        // via ListBuilder
NixResult!Value mkAttrs(scope Tuple!(string, Value)[] entries);  // via BindingsBuilder
```

### 9.6 Application

```d
NixResult!Value call(Value fn, Value arg);              // nix_value_call (eager, forces result)
NixResult!Value callMulti(in Value fn, scope Value[] args);  // nix_value_call_multi (currying)
NixResult!Value applyLazy(in Value fn, in Value arg);   // nix_init_apply (thunk; no force)
```

PrimOps (`nix_alloc_primop`/`nix_init_primop`) — building Nix functions
from D delegates — are out of scope (§14).

### 9.7 Realised strings

```d
struct RealisedString { string text; StorePath[] paths; }

/// Realise the store paths in a string's context and substitute placeholders.
/// Copies everything out then frees the C handle.
NixResult!RealisedString realiseString(in Value v, bool importFromDerivation = false);
```

### 9.8 Forcing many attributes

A build planner asks one evaluator for a few attributes, usually `drvPath`,
of each of hundreds of outputs, some of them listed under an attribute set
(the pipeline's `"members": "entries"`,
[CIP8](../ci/pipeline/SPEC.md#_4-nix-targets)). It needs every answer that
exists even when some attributes fail, and it wants them from several
threads.

```d
enum Members { none, entries }
struct ForceTarget  { const(string)[] path; Members members; }
struct ForceOptions { const(string)[] leaves = ["drvPath"]; uint threads = 1; size_t stackSize = 64 MiB; }
struct ForcedAttr   { string[] path; NixResult!string value; }

ForcedAttr[] forceAttrPaths(ref EvalState es, in Value root,
                            scope const ForceTarget[] targets, ForceOptions options = ForceOptions.init);
```

A target is an attribute path below `root`. With `Members.none` it is one
_output_; with `Members.entries`, each attribute of its `entries` attribute
set is one, named `path ~ "entries" ~ name`. Each _leaf_ of an output is an
attribute forced to a string (its context dropped); with no leaves the output
itself is forced to weak head normal form and reported as the empty string.

**NX11: One result per leaf, in a fixed order.** `forceAttrPaths` **must**
return one `ForcedAttr` per output and leaf, whose `path` is the output's
path followed by the leaf: targets in the given order, a target's `entries`
outputs in name order, an output's leaves in the given order. The results,
and their order, **must not** depend on `threads`.

**NX12: Errors stay with their attribute.** A target that cannot be reached
**must** count as one output at its path, and a target whose `entries`
cannot be listed as one output at its path and `"entries"`; every leaf of
such an output, and of an output that fails to evaluate, **must** carry that
output's error. A leaf that fails, or is not a string (`typeMismatch`),
**must** fail alone. No failure **may** stop the evaluation of another
target.

**NX13: Threads.** With `parallelEvaluation` true, `forceAttrPaths` **must**
use `threads` threads (0: one per item, at most 32), each registered with a
`GcThreadGuard` and running the work of both phases, reaching targets and
forcing leaves; a thread that fails to register **must** take no work, and
the calling thread **must** finish what is left. With upstream Nix it
**must** run everything on the calling thread. The calling thread **must**
be registered (NX6), and D collections are disabled while the threads run
(NX10).

_Rationale:_ the work items are independent attribute paths, so distributing
them over threads needs nothing from Nix but NX8. Determinate's own
`eval-cores` threads parallelize inside each item; the two compose.

## 10. Flakes

Flake support layers on `EvalState`. The flow mirrors `nix-bindings-flake`:
configure settings → parse a flake reference → lock it → evaluate its
output attrset to a `Value` (then extract with §9). Each type is a
move-only RAII handle around its C pointer.

```d
struct FetchersSettings { static NixResult!FetchersSettings create(); ~this(); }
struct FlakeSettings    { static NixResult!FlakeSettings create();    ~this(); }

struct FlakeReferenceParseFlags
{
    static NixResult!FlakeReferenceParseFlags create(ref FlakeSettings s);
    ref FlakeReferenceParseFlags baseDirectory(in char[] dir) return;
}

struct FlakeReference
{
    /// Parse "<flakeref>[#<fragment>]" → (reference, fragment).
    static NixResult!(Tuple!(FlakeReference, string)) parse(
        ref FetchersSettings fetch, ref FlakeSettings flake,
        ref FlakeReferenceParseFlags flags, in char[] reference);
}

struct FlakeLockFlags
{
    static NixResult!FlakeLockFlags create(ref FlakeSettings s);
    NixResult!void modeWriteAsNeeded();   // update lockfile if needed
    NixResult!void modeCheck();           // error if out of date
    NixResult!void modeVirtual();         // compute, never write
}

struct LockedFlake
{
    static NixResult!LockedFlake lock(
        ref FetchersSettings fetch, ref FlakeSettings flake,
        ref EvalState state, ref FlakeLockFlags flags, ref FlakeReference ref_);

    /// The result of evaluating the flake's `outputs` — an attrset Value.
    NixResult!Value outputs(ref FlakeSettings flake, ref EvalState state);
}
```

Flakes require the `flakes` experimental feature (enable via
`setSetting("experimental-features", "flakes")`) **and** wiring the
`FlakeSettings` into the eval-state builder via `EvalStateBuilder.flakes`.

## 11. The `NixSession` facade

For the common "evaluate some expressions" path, `package.d` provides a
batteries-included facade bundling init + GC + store + eval state:

```d
struct NixSession
{
    /// initNix + (dummy or given) Store + EvalState on the calling thread.
    static NixResult!NixSession open(in char[] storeUri = "dummy://",
                                     scope const(char[])[] lookupPath = null);

    NixResult!Value eval(in char[] expr, in char[] path = "<string>");
    // forwards the §9 value operations to the inner EvalState:
    NixResult!long   requireInt(in Value v);
    NixResult!string requireString(in Value v);
    // … etc.

    ref EvalState evalState() return;   // escape hatch to the full API
    Store         store();
}
```

## 12. Safety attributes & conventions

- **Raw layer** (`sparkles.nix.c`): `nothrow @nogc` via the `#pragma`
  (not `pure` — Nix is stateful). `@system` to call (it is C FFI).
- **Wrapper layer**: the wrappers are GC-using by design — they return GC
  `string`s, build `Value[]`/`string[]`, and the underlying C library runs
  its own (Boehm) GC and allocates. This is a deliberate departure from the
  repo's `@nogc` lean: a Nix evaluator cannot be `@nogc`. Wrappers are
  `@safe` where the FFI allows (unsafe pointer work is confined to small
  `@trusted` blocks per [AGENTS.md](../../guidelines/AGENTS.md), never a
  `@trusted` template), and offer `@nogc` sink overloads (`requireStringInto`)
  for hot paths.
- **Errors**: `NixResult!T` for all expected failures; `assert`/`Error` only
  for C contract violations. Use the `expected` combinators (`map`,
  `andThen`, `orElse`) per the
  [Expected idioms](../../guidelines/idioms/expected/index.md).
- **Named arguments / fluent builders** per the repo style; move-only RAII
  structs use `@disable this(this)`; refcounted handles incref on copy.
- **Capabilities by introspection**: a C function only some Nix versions
  have is detected from the headers ImportC compiled
  (`is(typeof(&nc.nix_eval_state_builder_set_setting))`), so the decision
  always matches the linked library; a property no header shows, such as a
  thread-safe evaluator, is detected at run time (NX4). Configuration-level
  facts use the version identifier of NX2.

## 13. Example application

`apps/nix-eval` — a CLI demonstrating the library end to end:

```
nix-eval '1 + 2'                     # → 3
nix-eval '[ 1 2 3 ]'                 # → [ 1, 2, 3 ]
nix-eval '{ x = 1; y = "hi"; }'      # → { x = 1; y = "hi"; }
nix-eval --flake 'path:.#someAttr'   # locks the flake and evaluates an output
```

It opens a `NixSession`, evaluates the argument, and recursively renders the
resulting `Value` by dispatching on `ValueType` (int/float/bool/string/path/
null/list/attrs), exercising `requireList`/`attrNames`/`requireAttr`. The
recursive renderer is the centerpiece of the demo and doubles as an
integration test of the extraction API.

## 14. Non-goals

- Making upstream Nix's evaluator thread-safe, or a parallel evaluator of
  the library's own: parallel evaluation is Determinate Nix's (NX8).
- Thread registration with a Nix built without the Boehm collector, or on
  Windows (`GcThreadGuard` reports `unsupported`).
- Building Nix functions from D delegates (PrimOps; §9.6).
- External values (`nix_api_external.h` vtable), XML/JSON external printers.
- An evaluation cache across runs (devenv-style memoization, or the CI
  pipeline's traced-read cache of
  [CPD13](../ci/pipeline/decisions.md#cpd13-an-evaluation-cache-keyed-on-traced-reads)).
- pURL/SBOM-style higher abstractions — out of scope for a binding library.
- Filing the [C API proposals](./c-api-proposals.md) is the owner's step;
  the library works without them.

---

→ [PLAN.md](./PLAN.md) — delivery milestones and evidence
→ [C API proposals](./c-api-proposals.md) — thread registration, parallel deep force, per-evaluator settings
→ [Integrating C Libraries (ImportC)](../../guidelines/importc-c-libraries.md) — the binding workflow
→ [Expected Error Handling Idioms](../../guidelines/idioms/expected/index.md) — `NixResult` patterns
