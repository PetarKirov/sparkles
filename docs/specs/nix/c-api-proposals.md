---
status: draft
owner: sparkles:nix
---

# Nix C API proposals

## Abstract

Three additions to the Nix C API that `sparkles:nix` works around today:
registering a thread with the evaluator's garbage collector, forcing a value
deeply on the evaluator's own threads with errors reported per attribute,
and, in Determinate Nix, setting one evaluator's settings from its builder.
Each proposal states the gap, the proposed declarations and their contract,
and what `sparkles:nix` does until it lands. They are drafts for the owner
to file with [NixOS/nix](https://github.com/NixOS/nix) and
[DeterminateSystems/nix-src](https://github.com/DeterminateSystems/nix-src);
none has been filed.

## Introduction

An embedder of the Nix evaluator in another language reaches it only
through the C API: the libraries `libnixexprc` and its siblings, whose
headers `sparkles:nix` compiles with ImportC
([specification](./SPEC.md#_3-the-raw-bindings-layer)). Determinate Nix
3.24.5 (based on Nix 2.35.6) evaluates one `EvalState` on many threads, and
its C API is the same as upstream's. Three things an embedder needs to use
those threads are missing from it. Each workaround below depends on
internals the C API does not promise: symbols of `libgc`, the
`NIX_CONFIG` environment variable, or a C++ symbol.

The proposals follow the C API's conventions: a `nix_c_context *` first
parameter, a `nix_err` result, and `NIX_ERR_KEY` for a missing name. They
are independent; each can be accepted alone. Proposal 1 applies to both
upstream and Determinate Nix, proposal 2 mainly to Determinate (upstream
can implement it sequentially), and proposal 3 asks Determinate to adopt a
function upstream already has.

## Proposal 1: Thread registration

**Gap.** The evaluator allocates values on the Boehm collector, which scans
and stops only registered threads. `nix_libexpr_init` registers the calling
thread and allows registration (`GC_allow_register_threads`), but no C API
function registers another thread, so a C API user who evaluates on a second
thread must link `libgc` and call `GC_register_my_thread` itself. That ties
it to `<gc/gc.h>`, to the build option `NIX_USE_BOEHMGC`, and to the exact
`libgc` the Nix build uses: Determinate links a patched one, and linking
another copy is undefined behavior. `nix-bindings-rust` and `sparkles:nix`
both reach into `libgc` for this.

**Proposal.** In `nix_api_expr.h`:

```c
/**
 * @brief Register the calling thread with the evaluator's garbage collector.
 *
 * A thread must be registered while it evaluates, forces, reads, creates or
 * releases values. The thread that called nix_libexpr_init() is registered.
 * Registering a registered thread succeeds and is counted: the thread stays
 * registered until as many nix_gc_unregister_thread() calls.
 *
 * @param[out] context Optional, stores error information
 * @return NIX_OK, or NIX_ERR_UNKNOWN if the collector cannot register threads.
 *         A Nix built without a garbage collector returns NIX_OK.
 */
nix_err nix_gc_register_thread(nix_c_context * context);

/**
 * @brief Undo one nix_gc_register_thread() of the calling thread.
 *
 * The thread must hold no value that only its stack refers to.
 */
nix_err nix_gc_unregister_thread(nix_c_context * context);
```

The implementation is `GC_get_stack_base` and `GC_register_my_thread`
(counting nested calls in a thread-local), as Determinate's executor already
does for its own workers (`src/libexpr/parallel-eval.cc`).

**Until then.** `sparkles.nix.gc.GcThreadGuard` resolves
`GC_register_my_thread`, `GC_unregister_my_thread`, `GC_get_stack_base` and
`GC_thread_is_registered` from the process's global symbol scope, so it uses
whichever `libgc` `libnixexpr` loaded (SPEC NX7).

## Proposal 2: Parallel deep force with errors per attribute

**Gap.** `nix_value_force_deep` forces a value on the calling thread and
stops at the first error. Determinate Nix has
`EvalState::forceValueDeepParallel`, which spreads the same walk over its
`eval-cores` workers and is what `nix eval --json` uses, but the C API does
not reach it. A planner that needs the `drvPath` of hundreds of outputs
needs, besides the parallelism, every answer that exists: one failing
attribute must not hide the rest.

**Proposal.** In `nix_api_expr.h`:

```c
/**
 * @brief Called once for each attribute path that failed while forcing.
 *
 * @param[in] userdata The userdata passed to nix_value_force_deep_parallel().
 * @param[in] path The attribute path from the forced value, as
 *            n_path NUL-terminated names; list elements by their decimal index.
 * @param[in] error A context holding the error (code and message), valid
 *            only during the call.
 */
typedef void (*nix_force_error_callback)(
    void * userdata, const char * const * path, size_t n_path, nix_c_context * error);

/**
 * @brief Force a value deeply, on the evaluator's own threads.
 *
 * Forces `value` and, recursively, its list elements and attributes; for an
 * attribute set coercible to a string through `outPath` (a derivation), only
 * `outPath`, which instantiates it. With `eval-cores` 1, or a Nix without
 * parallel evaluation, the work runs on the calling thread.
 *
 * If `on_error` is NULL, the first error is returned as from
 * nix_value_force_deep(). Otherwise each failing attribute is reported to
 * `on_error`, from any thread and possibly concurrently, its subtree is not
 * walked further, the other attributes are forced, and the call returns
 * NIX_OK.
 */
nix_err nix_value_force_deep_parallel(
    nix_c_context * context, EvalState * state, nix_value * value,
    nix_force_error_callback on_error, void * userdata);
```

The implementation wraps `forceValueDeepParallel`, catching each work
item's exception into a context for `on_error` instead of failing the
future; upstream Nix can implement it with `forceValueDeep` and the same
per-attribute catch.

**Until then.** `sparkles.nix.force.forceAttrPaths` forces named attribute
paths from threads of its own, each registered with proposal 1's workaround,
and catches each failure into that attribute's result (SPEC §9.8). It forces
only the attributes it is asked for, which proposal 2 would not replace; it
would let a caller force whole subtrees with the same isolation.

## Proposal 3: Per-evaluator settings in Determinate Nix

**Gap.** Evaluator settings (`eval-cores`, `pure-eval`, `restrict-eval`)
are copied into each `EvalState` from its builder, and
`nix_setting_set` never reaches them. Upstream Nix added
`nix_eval_state_builder_set_setting` (NixOS/nix commit `f1828b59c`, in
2.36); Determinate Nix 3.24.5, based on 2.35, does not have it. The one way
to set `eval-cores` for one evaluator is to put it in `NIX_CONFIG` while
`nix_eval_state_builder_load` reads the environment, which races any thread
reading the environment and ignores unknown names silently.

**Proposal.** Adopt upstream's declaration unchanged:

```c
/**
 * @brief Set an evaluator setting on the builder
 *
 * @param[out] context Optional, stores error information
 * @param[in] builder The builder to modify.
 * @param[in] key The setting name.
 * @param[in] value The setting value.
 * @return NIX_OK if successful, NIX_ERR_KEY if the setting does not exist,
 *         an error code otherwise.
 */
nix_err nix_eval_state_builder_set_setting(
    nix_c_context * context, nix_eval_state_builder * builder, const char * key, const char * value);
```

Determinate's evaluator settings include `eval-cores` and `eval-max-fibers`,
which the function must accept too.

**Until then.** `EvalStateBuilder.setting` uses the function when the
compiled headers declare it and `NIX_CONFIG` otherwise (SPEC NX5), so it
switches to the function with no change to callers.
