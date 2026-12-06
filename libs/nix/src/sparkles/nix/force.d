/// Forcing many attributes of one value, each failure kept to its attribute.
///
/// A build planner asks one evaluator for the `drvPath` (and often the
/// `outPath`) of hundreds of attributes of a flake's outputs. One failing
/// attribute must not hide the others, and with a Nix that evaluates in
/// parallel (`sparkles.nix.library.parallelEvaluation`) the attributes are
/// forced on several threads of one `EvalState`. $(LREF forceAttrPaths) does
/// both: it returns one result per requested attribute, in a fixed order,
/// whatever the number of threads.
///
/// See $(LINK2 ../../../../docs/specs/nix/SPEC.md, SPEC §9.8).
module sparkles.nix.force;

import sparkles.test_runner.attributes : serial, ThreadAffinity;
import sparkles.nix.error;
import sparkles.nix.eval : EvalState;
import sparkles.nix.gc : GcThreadGuard;
import sparkles.nix.library : parallelEvaluation;
import sparkles.nix.value : Value;

/// How a target attribute becomes outputs.
enum Members
{
    /// The attribute itself is the one output.
    none,
    /// Each attribute of the target's `entries` attribute set is an output,
    /// in name order (the `"members": "entries"` of the CI pipeline).
    entries,
    /// Each attribute of the target's own attribute set is an output, in name
    /// order (the `"members": "attrs"` of the CI pipeline).
    attrs,
}

/// One target: an attribute path below the root value, and how it expands.
struct ForceTarget
{
    /// Attribute names from the root, outermost first; empty is the root.
    const(string)[] path;
    /// Whether the target is one output or its `entries`.
    Members members;
}

/// What $(LREF forceAttrPaths) forces and with how many threads.
struct ForceOptions
{
    /// The attributes read from each output, each forced to a string (its
    /// context dropped). Empty forces each output to weak head normal form
    /// and reports it as the empty string.
    const(string)[] leaves = ["drvPath"];
    /// Threads that force; 0 means one per item, at most 32. A Nix that
    /// cannot evaluate in parallel always uses the calling thread alone.
    uint threads = 1;
    /// Stack size of each forcing thread: deep Nix expressions recurse deeply.
    size_t stackSize = 64 * 1024 * 1024;
}

/// One forced attribute.
struct ForcedAttr
{
    /// The full attribute path: the output's path, then the leaf.
    string[] path;
    /// The leaf's string value, or why it could not be had.
    NixResult!string value;
}

/// Forces `options.leaves` of every output of `targets` below `root` and
/// returns one $(LREF ForcedAttr) per output and leaf.
///
/// Order: targets in the given order; within a target, its outputs (one, or
/// its `entries` by name); within an output, the leaves in the given order.
/// The order does not depend on the number of threads.
///
/// Errors stay with their attribute. A target that cannot be reached counts
/// as one output, at its path, and one whose `entries` cannot be listed as
/// one output at its path and `"entries"`: each leaf of such an output, and
/// of an output that fails to evaluate, carries that output's error. A leaf
/// that fails or is not a string fails alone. Every result therefore has a
/// leaf in its path, and the results of one target never hide another's.
///
/// The calling thread must be registered with Nix's collector (the thread
/// that ran `initNix`, or one holding a `GcThreadGuard`). Forcing threads
/// register themselves; one that cannot takes no work, and the calling
/// thread finishes what is left. While they run, D garbage collections are
/// disabled: the D and Nix collectors each stop the world with signals the
/// other's handler blocks, so a collection of each at once could deadlock.
ForcedAttr[] forceAttrPaths(ref EvalState es, in Value root,
    scope const ForceTarget[] targets, ForceOptions options = ForceOptions.init) @trusted
{
    const(Value)* rootp = &root;
    const(ForceTarget)[] ts = targets;

    // Phase 1: reach each target and list its outputs.
    auto reached = new Output[][ts.length];
    runParallel(es, ts.length, options, (ref EvalState state, size_t i) {
        reached[i] = expandTarget(state, *rootp, ts[i]);
    });
    Output[] outputs;
    foreach (r; reached)
        outputs ~= r;

    // Phase 2: force each leaf of each output.
    const leaves = options.leaves;
    const width = leaves.length ? leaves.length : 1;
    auto slots = new Slot[outputs.length * width];
    runParallel(es, outputs.length, options, (ref EvalState state, size_t i) {
        auto o = &outputs[i];
        foreach (l; 0 .. width)
        {
            auto slot = &slots[i * width + l];
            slot.path = leaves.length ? o.path ~ leaves[l] : o.path;
            if (o.error.code != NixErrCode.ok)
                slot.error = o.error;
            else if (!leaves.length)
            {
                auto f = state.force(o.value);
                if (f.hasError)
                    slot.error = f.error;
            }
            else
            {
                auto attr = state.requireAttr(o.value, leaves[l]);
                auto text = attr.hasError ? nixErr!string(attr.error) : state.requireString(attr.value);
                if (text.hasError)
                    slot.error = text.error;
                else
                    slot.text = text.value;
            }
        }
    });

    ForcedAttr[] results;
    results.reserve(slots.length);
    foreach (ref s; slots)
        results ~= ForcedAttr(s.path,
            s.error.code == NixErrCode.ok ? nixOk(s.text) : nixErr!string(s.error));
    return results;
}

/// A result while threads fill it: `NixResult` has no default value.
private struct Slot
{
    string[] path;
    string text;
    NixError error;
}

/// One output of a target: its path and value, or why it has none.
private struct Output
{
    string[] path;
    Value value;
    NixError error;
}

private Output[] expandTarget(ref EvalState es, in Value root, in ForceTarget target)
{
    string[] path = target.path.dup;

    Value current = Value.retain(root.raw);
    foreach (name; target.path)
    {
        auto next = es.requireAttr(current, name);
        if (next.hasError)
            return [Output(path, Value.init, next.error)];
        current = next.value;
    }

    final switch (target.members)
    {
    case Members.none:
        return [Output(path, current, NixError.init)];
    case Members.entries:
        auto entriesPath = path ~ "entries";
        auto entries = es.requireAttr(current, "entries");
        if (entries.hasError)
            return [Output(entriesPath, Value.init, entries.error)];
        return expandMembers(es, entries.value, entriesPath);
    case Members.attrs:
        return expandMembers(es, current, path);
    }
}

/// Each attribute of `set`, in name order, as an output below `prefix`.
private Output[] expandMembers(ref EvalState es, Value set, string[] prefix)
{
    auto names = es.attrNames(set);
    if (names.hasError)
        return [Output(prefix, Value.init, names.error)];
    Output[] outs;
    foreach (name; names.value)
    {
        auto member = es.requireAttr(set, name);
        outs ~= member.hasError
            ? Output(prefix ~ name, Value.init, member.error)
            : Output(prefix ~ name, member.value, NixError.init);
    }
    return outs;
}

/// Runs `work(state, i)` for every `i` below `n`, each exactly once, on up to
/// `options.threads` GC-registered threads, or on the calling thread alone.
private void runParallel(ref EvalState es, size_t n, in ForceOptions options,
    void delegate(ref EvalState, size_t) work) @system
{
    import core.atomic : atomicFetchAdd;
    import core.memory : GC;
    import core.thread : Thread;
    import std.algorithm.comparison : min;

    size_t threads = options.threads == 0 ? min(n, 32) : options.threads;
    if (!parallelEvaluation)
        threads = 1;
    threads = min(threads, n);

    shared size_t next;
    EvalState* state = &es;
    void drain()
    {
        for (size_t i = atomicFetchAdd(next, 1); i < n; i = atomicFetchAdd(next, 1))
            work(*state, i);
    }

    if (threads > 1)
    {
        GC.disable();
        scope (exit)
            GC.enable();

        auto pool = new Thread[threads];
        foreach (ref t; pool)
        {
            t = new Thread({
                auto guard = GcThreadGuard.enter();
                if (!guard.status.hasError)
                    drain();
            }, options.stackSize);
            t.start();
        }
        foreach (t; pool)
            t.join();
    }
    // Everything, with one thread; what unregistered threads left, otherwise.
    drain();
}

version (unittest)
{
    import std.format : format;
    import sparkles.nix.store : Store;
    import sparkles.nix.eval : EvalStateBuilder;

    /// An evaluator on the dummy store. With a Nix that evaluates in
    /// parallel it also runs 4 evaluation threads of its own.
    private EvalState testState()
    {
        auto store = Store.open("dummy://");
        assert(!store.hasError, store.hasError ? store.error.message : "");
        auto b = EvalStateBuilder.create(store.value);
        if (parallelEvaluation)
            b.setting("eval-cores", "4");
        auto es = b.build();
        assert(!es.hasError, es.hasError ? es.error.message : "");
        return es.value;
    }

    /// 100 targets `t0` … `t99`, each `{ drvPath; outPath; }` whose strings
    /// take allocation-heavy work to compute, so the collector runs while
    /// threads force them. `t13` and `t42` throw from `drvPath`, `t77`'s is
    /// null, and `t50.outPath` is not a string.
    private enum hundredTargets = `
        builtins.listToAttrs (builtins.genList (i: {
            name = "t${toString i}";
            value = {
                drvPath =
                    if i == 13 || i == 42 then throw "no drv for ${toString i}"
                    else builtins.hashString "sha256"
                        (builtins.concatStringsSep "," (map toString (builtins.genList (j: i * j) 2000)));
                outPath = if i == 50 then 50 else "/out/${toString i}";
            } // (if i == 77 then { drvPath = null; } else { });
        }) 100)
    `;

    private string expectedDrvPath(size_t i)
    {
        import std.algorithm : map;
        import std.array : join;
        import std.conv : to;
        import std.digest.sha : sha256Of;
        import std.digest : toHexString, LetterCase;
        import std.range : iota;

        const text = iota(2000).map!(j => (i * j).to!string).join(",");
        return sha256Of(text).toHexString!(LetterCase.lower).idup;
    }

    private void checkHundred(ForcedAttr[] r)
    {
        assert(r.length == 200, format!"%s results"(r.length));
        foreach (i; 0 .. 100)
        {
            const name = format!"t%s"(i);
            auto drv = r[2 * i], outp = r[2 * i + 1];
            assert(drv.path == [name, "drvPath"], format!"%s"(drv.path));
            assert(outp.path == [name, "outPath"], format!"%s"(outp.path));
            if (i == 13 || i == 42)
            {
                assert(drv.value.hasError && drv.value.error.code == NixErrCode.nixError);
                import std.algorithm.searching : canFind;
                assert(drv.value.error.message.canFind(format!"no drv for %s"(i)),
                    drv.value.error.message);
            }
            else if (i == 77)
                assert(drv.value.hasError && drv.value.error.code == NixErrCode.typeMismatch);
            else
                assert(drv.value.hasValue && drv.value.value == expectedDrvPath(i),
                    format!"t%s.drvPath: %s"(i, drv.value.hasError ? drv.value.error.message : drv.value.value));
            if (i == 50)
                assert(outp.value.hasError && outp.value.error.code == NixErrCode.typeMismatch);
            else
                assert(outp.value.hasValue && outp.value.value == format!"/out/%s"(i));
        }
    }

    private ForceTarget[] hundredTargetList()
    {
        ForceTarget[] ts;
        foreach (i; 0 .. 100)
            ts ~= ForceTarget([format!"t%s"(i)]);
        return ts;
    }
}

@("nix.force.forceAttrPaths.oneThread")
@serial(threadAffinity: ThreadAffinity.mainThread) @system
unittest
{
    auto es = testState();
    auto root = es.eval(hundredTargets);
    assert(!root.hasError, root.hasError ? root.error.message : "");
    ForceOptions o = { leaves: ["drvPath", "outPath"], threads: 1 };
    checkHundred(forceAttrPaths(es, root.value, hundredTargetList, o));
}

@("nix.force.forceAttrPaths.fourThreads")
@serial(threadAffinity: ThreadAffinity.mainThread) @system
unittest
{
    // With upstream Nix the helper falls back to the calling thread; the
    // results, and their order, are the same.
    auto es = testState();
    auto root = es.eval(hundredTargets);
    assert(!root.hasError, root.hasError ? root.error.message : "");
    ForceOptions o = { leaves: ["drvPath", "outPath"], threads: 4 };
    checkHundred(forceAttrPaths(es, root.value, hundredTargetList, o));
}

@("nix.force.forceAttrPaths.entriesAndMissing")
@serial(threadAffinity: ThreadAffinity.mainThread) @system
unittest
{
    import std.algorithm.searching : canFind;

    auto es = testState();
    auto root = es.eval(`
        {
            tests.entries = {
                b = { drvPath = "B"; };
                a = { drvPath = "A"; };
                c = throw "c fails";
            };
            broken = { entries = throw "no entries"; };
            plain = { drvPath = "P"; };
            set = { y = { drvPath = "Y"; }; x = { drvPath = "X"; }; };
        }
    `);
    assert(!root.hasError, root.hasError ? root.error.message : "");
    auto r = forceAttrPaths(es, root.value, [
        ForceTarget(["tests"], Members.entries),
        ForceTarget(["missing", "x"]),
        ForceTarget(["broken"], Members.entries),
        ForceTarget(["plain"]),
        ForceTarget(["set"], Members.attrs),
    ], ForceOptions(["drvPath"], 0));

    assert(r.length == 8, format!"%s"(r.length));
    assert(r[0].path == ["tests", "entries", "a", "drvPath"] && r[0].value.value == "A");
    assert(r[1].path == ["tests", "entries", "b", "drvPath"] && r[1].value.value == "B");
    assert(r[2].path == ["tests", "entries", "c", "drvPath"] && r[2].value.hasError);
    // Nix reports a missing attribute as an evaluation error, not NIX_ERR_KEY.
    assert(r[3].path == ["missing", "x", "drvPath"] && r[3].value.hasError
        && r[3].value.error.message.canFind("missing"), r[3].value.error.message);
    assert(r[4].path == ["broken", "entries", "drvPath"]
        && r[4].value.error.message.canFind("no entries"), r[4].value.error.message);
    assert(r[5].path == ["plain", "drvPath"] && r[5].value.value == "P");
    assert(r[6].path == ["set", "x", "drvPath"] && r[6].value.value == "X", "attrs: each member, in name order");
    assert(r[7].path == ["set", "y", "drvPath"] && r[7].value.value == "Y");
}

// Upstream Nix evaluates on one thread at a time, so its configuration has
// no such test; `nix.library.parallelEvaluation.matchesConfiguration` checks
// that every other configuration links a Nix that evaluates in parallel.
version (SparklesNixUpstream) {} else
@("nix.force.registeredThreads.hundredAttrsFourThreads")
@serial(threadAffinity: ThreadAffinity.mainThread) @system
unittest
{
    // The acceptance of pipeline milestone P13: 100 attributes of one value,
    // forced from 4 threads registered with the collector, on one EvalState.
    import core.atomic : atomicOp;
    import core.thread : Thread;

    auto es = testState();
    auto evaluated = es.eval(hundredTargets);
    assert(!evaluated.hasError, evaluated.hasError ? evaluated.error.message : "");
    Value root = evaluated.value;
    EvalState* state = &es;
    const(Value)* rootp = &root;

    auto got = new Slot[100];
    shared int registered;
    Thread[] pool;
    foreach (t; 0 .. 4)
    {
        pool ~= new Thread(((size_t first) => () {
            auto guard = GcThreadGuard.enter();
            assert(!guard.status.hasError, guard.status.error.message);
            assert(guard.ownsRegistration);
            atomicOp!"+="(registered, 1);
            for (size_t i = first; i < 100; i += 4)
            {
                auto attrs = state.requireAttr(*rootp, format!"t%s"(i));
                assert(!attrs.hasError, attrs.hasError ? attrs.error.message : "");
                auto drv = state.requireAttr(attrs.value, "drvPath");
                auto text = drv.hasError ? nixErr!string(drv.error) : state.requireString(drv.value);
                if (text.hasError)
                    got[i].error = text.error;
                else
                    got[i].text = text.value;
            }
        })(t), 64 * 1024 * 1024);
    }
    foreach (t; pool)
        t.start();
    foreach (t; pool)
        t.join();

    assert(registered == 4);
    foreach (i; 0 .. 100)
    {
        if (i == 13 || i == 42)
            assert(got[i].error.code == NixErrCode.nixError);
        else if (i == 77)
            assert(got[i].error.code == NixErrCode.typeMismatch);
        else
            assert(got[i].error.code == NixErrCode.ok && got[i].text == expectedDrvPath(i),
                format!"t%s: %s%s"(i, got[i].error.message, got[i].text));
    }
}
