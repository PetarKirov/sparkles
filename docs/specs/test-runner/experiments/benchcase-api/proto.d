/+ Prototype of four `benchCase` API shapes against a mock deferred runner.

Each design registers cases from a "test body"; the mock runner then clobbers
the stack, collects garbage, and only then runs every case (setup → timed →
after → teardown), as the real runner does across the registration/measure
boundary. Run:
    dmd -preview=dip1000 -preview=in -unittest -main -run proto.d
    ldc2 -preview=dip1000 -preview=in -unittest -main -O -run proto.d
+/
module proto;

import core.memory : GC;
import std.conv : to;
import std.format : format;

// ─── the mock runner: deferred execution, as in the real worker ────────────

struct Erased
{
    string name;
    void delegate() setup, timed, after, teardown;
}

Erased[] registry;     // GC memory, like `Server.cases`
string[] journal;      // what the cases observed, in order

void clobberStack() @trusted
{
    ubyte[256 * 1024] junk = 0xAB;
    import core.volatile : volatileStore;
    volatileStore(&junk[$ - 1], cast(ubyte) 0xCD);
}

void churnHeap()
{
    foreach (_; 0 .. 8)
    {
        auto g = new ubyte[](16 << 20);
        g[$ - 1] = 1;
    }
    GC.collect();
    // Hand freed cells back out with garbage in them.
    foreach (_; 0 .. 20000)
    {
        auto g = new long[](8);
        g[] = 0x5A5A5A5A5A5A5A5A;
    }
}

void runDeferred(void function() body_)
{
    registry = null;
    journal = null;
    body_();
    clobberStack();
    churnHeap();
    foreach (c; registry)
    {
        if (c.setup) c.setup();
        c.timed();
        c.after();
        if (c.teardown) c.teardown();
    }
}

// A resource whose lifetime the tests check: live while the case runs, gone after.
struct Resource
{
    int value;
    bool live;
}

__gshared int liveResources;

Resource* acquire(int v) { ++liveResources; return new Resource(v, true); }
void release(Resource* r) { assert(r.live, "double release"); r.live = false; --liveResources; }

// ─── Design 0: today's API (closures registered, run later) ────────────────

void benchCase0(Timed, After)(string name, Timed timed, After after,
    void delegate() setup = null, void delegate() teardown = null)
{
    static if (is(typeof(timed()) == void))
        registry ~= Erased(name, setup, () { timed(); }, () { after(); }, teardown);
    else
    {
        typeof(timed()) last;
        registry ~= Erased(name, setup, () { last = timed(); }, () { after(last); }, teardown);
    }
}

// ─── Design A: the case is a value — a struct the runner owns ──────────────
//
// `benchCase(name, CaseStruct(args))`: the struct is moved into runner-owned GC
// memory and destroyed after teardown. It must not be nested (no frame
// pointer) and must hold no delegates, so it cannot reach the registering
// frame: varying state is a constructor argument, copied at the call.

import std.traits : Fields, isDelegate, isPointer, ReturnType;

template reachesFrame(T)
{
    static if (isDelegate!T)
        enum reachesFrame = true;
    else static if (is(T == struct) || is(T == union))
    {
        enum reachesFrame = __traits(isNested, T) || anyReaches!(Fields!T);
    }
    else static if (is(T == E[n], E, size_t n))
        enum reachesFrame = reachesFrame!E;
    else
        enum reachesFrame = false;
}

template anyReaches(Ts...)
{
    static if (Ts.length == 0)
        enum anyReaches = false;
    else
        enum anyReaches = reachesFrame!(Ts[0]) || anyReaches!(Ts[1 .. $]);
}

void benchCaseA(C)(string name, C c)
if (is(C == struct))
{
    import core.lifetime : move;

    static assert(!reachesFrame!C, C.stringof
        ~ ": a bench case must not reach the registering frame (a nested struct or a"
        ~ " delegate field); pass the state it needs to its constructor");
    auto p = new C[1];
    move(c, p[0]);
    auto self = &p[0];
    alias R = ReturnType!(C.timed);
    static if (is(R == void))
        registry ~= Erased(name,
            () { static if (__traits(hasMember, C, "setup")) self.setup(); },
            () { self.timed(); },
            () { static if (__traits(hasMember, C, "after")) self.after(); },
            () {
                static if (__traits(hasMember, C, "teardown")) self.teardown();
                destroy(*self);
            });
    else
    {
        auto last = new R[1];
        registry ~= Erased(name,
            () { static if (__traits(hasMember, C, "setup")) self.setup(); },
            () { last[0] = self.timed(); },
            () { static if (__traits(hasMember, C, "after")) self.after(last[0]); },
            () {
                static if (__traits(hasMember, C, "teardown")) self.teardown();
                destroy(*self);
            });
    }
}

// ─── Design B: state + non-capturing function literals ─────────────────────
//
// `benchCase!(timed, after)(name, state)`: `state` is moved into the runner;
// `timed`/`after`/`setup`/`teardown` receive it by `ref` and must be static
// (a lambda that captures anything from the frame is a delegate and is
// rejected at compile time).

template isStaticCallable(alias fn, Args...)
{
    // A literal that captures nothing instantiates to a static function.
    static if (__traits(isTemplate, fn))
        enum isStaticCallable = __traits(compiles, { alias f = fn!Args; static assert(__traits(isStaticFunction, f)); });
    else
        enum isStaticCallable = __traits(isStaticFunction, fn);
}

void benchCaseB(alias timed, alias after = (ref s, ref r) {},
    alias setup = (ref s) {}, alias teardown = (ref s) {}, S)(string name, S state)
{
    import core.lifetime : move;

    static assert(!reachesFrame!S, S.stringof ~ ": state must not reach the registering frame");
    static assert(isStaticCallable!(timed, S),
        "benchCase: `timed` captures the registering frame; pass what it needs in `state`");
    auto p = new S[1];
    move(state, p[0]);
    auto s = &p[0];
    alias R = typeof(timed(*s));
    static if (is(R == void))
        registry ~= Erased(name, () { setup(*s); }, () { timed(*s); }, () { after(*s); },
            () { teardown(*s); destroy(*s); });
    else
    {
        auto last = new R[1];
        registry ~= Erased(name, () { setup(*s); }, () { last[0] = timed(*s); },
            () { after(*s, last[0]); }, () { teardown(*s); destroy(*s); });
    }
}

// ─── Design C: the body re-runs per case (Catch2 sections) ─────────────────
//
// The runner runs the body once to list the cases, then once per case with
// that case selected. `benchCaseC` takes `scope` delegates and runs the
// selected one inline, while the frame — loop variable, RAII, setup around
// the call — is alive. Nothing outlives the call, so nothing can dangle.

struct Selection { bool listing; size_t want; size_t seen; string[] names; }
Selection* selection;

void benchCaseC(Timed, After)(string name, scope Timed timed, scope After after)
{
    auto sel = selection;
    const ordinal = sel.seen++;
    if (sel.listing) { sel.names ~= name; return; }
    if (ordinal != sel.want) return;
    static if (is(typeof(timed()) == void)) { timed(); after(); }
    else { auto r = timed(); after(r); }
}

void runReentrant(void function() body_)
{
    journal = null;
    auto sel = Selection(listing: true);
    selection = &sel;
    body_();
    const names = sel.names;
    foreach (k; 0 .. names.length)
    {
        clobberStack();
        churnHeap();
        auto run = Selection(want: k);
        selection = &run;
        body_();
        assert(run.seen == names.length, "the body registered a different case list on re-entry");
    }
    selection = null;
}

// ─── the failure modes ─────────────────────────────────────────────────────

// F1 foreach capture + F2 GC/frame liveness + F3 RAII bracketing + F4 after.

// Design 0, the documented trap: loop variable + RAII state around the call.
void body0Trap()
{
    foreach (k; 1 .. 4)
    {
        auto r = acquire(k);
        scope (exit) release(r);   // "setup around the call"
        benchCase0("k" ~ k.to!string,
            () => r.live ? r.value * 10 : -1,
            (ref int got) { journal ~= format("%s:%s", k, got); });
    }
}

// Design 0, the documented discipline: helper by value, setup/teardown params.
void register0(int k)
{
    Resource* r;
    benchCase0("k" ~ k.to!string,
        () => r.live ? r.value * 10 : -1,
        (ref int got) { journal ~= format("%s:%s", k, got); },
        setup: () { r = acquire(k); },
        teardown: () { release(r); });
}

void body0Helper() { foreach (k; 1 .. 4) register0(k); }

static struct CaseA
{
    int k;
    Resource* r;
    void setup() { r = acquire(k); }
    int timed() => r.live ? r.value * 10 : -1;
    void after(ref int got) { journal ~= format("%s:%s", k, got); }
    void teardown() { release(r); }
}

void bodyA() { foreach (k; 1 .. 4) benchCaseA("k" ~ k.to!string, CaseA(k)); }

static struct StateB { int k; Resource* r; }

void bodyB()
{
    foreach (k; 1 .. 4)
        benchCaseB!(
            (ref s) => s.r.live ? s.r.value * 10 : -1,
            (ref s, ref got) { journal ~= format("%s:%s", s.k, got); },
            (ref s) { s.r = acquire(s.k); },
            (ref s) { release(s.r); },
        )("k" ~ k.to!string, StateB(k));
}

void bodyC()
{
    foreach (k; 1 .. 4)
    {
        auto r = acquire(k);           // setup around the call is now correct
        scope (exit) release(r);
        benchCaseC("k" ~ k.to!string,
            () => r.live ? r.value * 10 : -1,
            (ref int got) { journal ~= format("%s:%s", k, got); });
    }
}

enum expected = ["1:10", "2:20", "3:30"];

version (Trap) @("design0.trap") unittest
{
    liveResources = 0;
    runDeferred(&body0Trap);
    // Every case sees the last loop value and a released resource.
    import std.stdio : writeln; writeln("design0.trap journal: ", journal);
    assert(journal != expected, "the trap did not reproduce");
    journal = null;
}

@("design0.discipline") unittest
{
    liveResources = 0;
    runDeferred(&body0Helper);
    assert(journal == expected, journal.to!string);
    assert(liveResources == 0);
}

@("designA") unittest
{
    liveResources = 0;
    runDeferred(&bodyA);
    assert(journal == expected, journal.to!string);
    assert(liveResources == 0);
}

@("designB") unittest
{
    liveResources = 0;
    runDeferred(&bodyB);
    assert(journal == expected, journal.to!string);
    assert(liveResources == 0);
}

@("designC") unittest
{
    liveResources = 0;
    runReentrant(&bodyC);
    assert(journal == expected, journal.to!string);
    assert(liveResources == 0);
}

// ─── compile-time rejection of the trap in A and B ─────────────────────────

@("designA.rejectsFrameCapture") unittest
{
    int local;
    struct Nested { int timed() => local; }                     // nested: has a frame pointer
    static struct HoldsDg { int delegate() dg; int timed() => dg(); }
    static assert(!__traits(compiles, benchCaseA("x", Nested())));
    static assert(!__traits(compiles, benchCaseA("x", HoldsDg(() => local))));
    static assert(__traits(compiles, benchCaseA("x", CaseA(1))));
}

@("designB.rejectsFrameCapture") unittest
{
    foreach (k; 0 .. 1)
    {
        static assert(!__traits(compiles,
            benchCaseB!((ref s) => s.k + k)("x", StateB(1))));     // captures the loop variable
        static assert(__traits(compiles,
            benchCaseB!((ref s) => s.k)("x", StateB(1))));
    }
}

// ─── Design B': O14 as specified — function-pointer hooks over a state block ─
//
// Same as B, but the hooks are runtime `function` pointers: a capturing
// lambda does not convert, so the type system rejects it without traits.

void benchCaseF(S)(string name, S state,
    void function(ref S) timed,
    void function(ref S) after = null,
    void function(ref S) setup = null,
    void function(ref S) teardown = null)
{
    import core.lifetime : move;

    static assert(!reachesFrame!S, S.stringof ~ ": state must not reach the registering frame");
    auto s = &(new S[1])[0];
    move(state, *s);
    registry ~= Erased(name,
        () { if (setup) setup(*s); },
        () { timed(*s); },
        () { if (after) after(*s); },
        () { if (teardown) teardown(*s); destroy(*s); });
}

static struct StateF { int k; Resource* r; int got; }

void bodyF()
{
    foreach (k; 1 .. 4)
        benchCaseF("k" ~ k.to!string, StateF(k),
            timed: (ref StateF s) { s.got = s.r.live ? s.r.value * 10 : -1; },
            after: (ref StateF s) { journal ~= format("%s:%s", s.k, s.got); },
            setup: (ref StateF s) { s.r = acquire(s.k); },
            teardown: (ref StateF s) { release(s.r); });
}

@("designF") unittest
{
    liveResources = 0;
    runDeferred(&bodyF);
    assert(journal == expected, journal.to!string);
    assert(liveResources == 0);
}

@("designF.rejectsFrameCapture") unittest
{
    foreach (k; 0 .. 1)
    {
        static assert(!__traits(compiles,
            benchCaseF("x", StateF(1), timed: (ref StateF s) { s.got = k; })));
        static assert(__traits(compiles,
            benchCaseF("x", StateF(1), timed: (ref StateF s) { s.got = s.k; })));
        // Con: an untyped `(ref s)` does not infer S through IFTI.
        static assert(!__traits(compiles,
            benchCaseF("x", StateF(1), timed: (ref s) { s.got = s.k; })));
    }
}
