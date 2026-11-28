module repro;

import core.memory : GC;
import std.conv : to;
import sparkles.test_runner.attributes : benchmark;
import sparkles.test_runner.bench : benchCase, blackBox;

struct Payload { long[64] words; }

// The prototype's shape: a helper whose `after` lambda closes over the helper's
// frame (`p`, `expected`), passed to `benchCase` from an `@system` body.
private void register(int k)
{
    auto p = new Payload;
    p.words[] = k;
    const expected = k * 64L;
    auto after = (ref long got) {
        if (got != expected)
            throw new Exception("frame lost: got " ~ got.to!string ~ " want " ~ expected.to!string);
    };
    benchCase(
        name: "case",
        labels: ["k": k == 1 ? "1" : k == 2 ? "2" : "3"],
        timed: () { long s; foreach (w; p.words) s += w; return blackBox(s); },
        after: after,
    );
}

// Clobbers the stack below the caller, as later registration/measurement does.
private void clobber() { ubyte[64 * 1024] junk = 0xAB; blackBox(junk.ptr); }

@("repro.frameClosure") @benchmark @system
unittest
{
    foreach (k; 1 .. 4)
        register(k);
    clobber();
    foreach (_; 0 .. 4)
    {
        auto garbage = new ubyte[](64 << 20);
        blackBox(garbage.ptr);
        GC.collect();
    }
}
