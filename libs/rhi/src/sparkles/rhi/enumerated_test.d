/**
RHS1 a second time: what the contract says of an access, some barriers and a
later access on one queue, found by trying every chain of them
($(LINK2 ../../../../docs/specs/rhi/testing.md, testing), oracle 23).

The model of `sparkles.rhi.hazard_test` carries what it knows forward from
barrier to barrier. This one is written from RHS1's text and has nothing of that
model's or the library's in it but the names: a chain is a subset of the
barriers, in order, and a chain either orders the pair or does not. It can only
be asked about small programs, and the two must agree on each.
*/
module sparkles.rhi.enumerated_test;

version (unittest):

import std.conv : text;
import std.random : Random, uniform;

import sparkles.rhi.hazard_test : Command, Job, Model, order, Point, touch;
import sparkles.rhi.stages : Access, Stage;
import sparkles.rhi.types : GpuRange;

private:

/// The stages a program here uses, and the kinds valid in each.
struct At
{
    Stage stage;
    Access read, write;
    ulong earlier; /// The stages logically earlier, and itself: section 3's order, written out.
}

immutable At[] places = [
    At(Stage.indirect, Access.indirectRead, Access.none, Stage.indirect),
    At(Stage.indexInput, Access.indexRead, Access.none, Stage.indirect | Stage.indexInput),
    At(Stage.vertex, Access.shaderRead, Access.shaderWrite, Stage.indirect | Stage.indexInput | Stage.vertex),
    At(Stage.task, Access.shaderRead, Access.shaderWrite, Stage.indirect | Stage.task),
    At(Stage.mesh, Access.shaderRead, Access.shaderWrite, Stage.indirect | Stage.task | Stage.mesh),
    At(Stage.depthStencilTests, Access.depthStencilRead, Access.depthStencilWrite, beforeColor),
    At(Stage.fragment, Access.shaderRead, Access.shaderWrite, beforeColor),
    At(Stage.colorOutput, Access.colorRead, Access.colorWrite, beforeColor | Stage.colorOutput),
    At(Stage.compute, Access.shaderRead, Access.shaderWrite, Stage.indirect | Stage.compute),
    At(Stage.transfer, Access.transferRead, Access.transferWrite, Stage.transfer),
];

/// Everything of a draw up to the fragment shader and the late tests.
enum ulong beforeColor = Stage.indirect | Stage.indexInput | Stage.vertex | Stage.task | Stage.mesh
    | Stage.depthStencilTests | Stage.fragment;

enum ulong writing = Access.transferWrite | Access.shaderWrite | Access.colorWrite | Access.depthStencilWrite;

/// `stages` and every logically earlier one.
ulong upTo(ulong stages) @safe pure nothrow @nogc
{
    ulong all;
    foreach (ref place; places)
        if (stages & place.stage)
            all |= place.earlier;
    return all;
}

/// `stages` and every logically later one.
ulong onFrom(ulong stages) @safe pure nothrow @nogc
{
    ulong all;
    foreach (ref place; places)
        if (stages & place.earlier)
            all |= place.stage;
    return all;
}

/// Whether `barriers` order `later` after `earlier`. One that reads and writes is
/// two accesses, and a chain may serve each.
bool ordered(Command earlier, const(Command)[] barriers, Command later) @safe pure nothrow
{
    foreach (kind; [later.access & writing, later.access & ~writing])
        if (kind && ((earlier.access | kind) & writing) && !chained(earlier, barriers, later.stage, kind))
            return false;
    return true;
}

/// Whether some chain of `barriers` orders an access of `kind` by `stage` after
/// `earlier` and, where that one writes, shows it what was written.
bool chained(Command earlier, const(Command)[] barriers, Stage stage, ulong kind) @safe pure nothrow
{
    foreach (chosen; 1 .. 1 << barriers.length)
    {
        const(Command)[] chain;
        foreach (i, ref barrier; barriers)
            if (chosen >> i & 1)
                chain ~= barrier;

        bool holds = (upTo(chain[0].stage) & earlier.stage) && (onFrom(chain[$ - 1].after) & stage);
        foreach (i; 1 .. chain.length)
            holds = holds && (onFrom(chain[i - 1].after) & upTo(chain[i].stage));
        if (!holds)
            continue;
        if (!(earlier.access & writing))
            return true; // a read needs the order alone
        ulong shown;
        foreach (i, ref names; chain)
            if (names.stage & earlier.stage && names.access & earlier.access & writing)
                foreach (ref shows; chain[i .. $])
                    if (shows.after & stage)
                        shown |= shows.afterAccess;
        if ((kind & ~shown) == 0)
            return true;
    }
    return false;
}

/// A random access: it reads, writes, or does both.
Command someAccess(ref Random random) @safe
{
    enum GpuRange bytes = { address: 4096, size: 256 };
    const at = places[uniform(0, places.length, random)];
    const how = uniform(1, 4, random);
    const access = (how & 1 ? at.read : Access.none) | (how & 2 ? at.write : Access.none);
    return touch(bytes, at.stage, access ? access : at.read);
}

/// A random barrier, which as often as not starts from a stage of `from` and ends
/// in one of `to`: few others would order anything.
Command someBarrier(ref Random random, Stage from, Stage to) @safe
{
    void side(Stage wanted, out Stage stages, out Access accesses)
    {
        foreach (ref at; places)
            if (uniform(0, 6, random) == 0 || at.stage == wanted && uniform(0, 2, random))
            {
                stages |= at.stage;
                accesses |= uniform(0, 2, random) ? at.read : Access.none;
                accesses |= uniform(0, 2, random) ? at.write : Access.none;
            }
    }

    Stage before, after;
    Access beforeAccess, afterAccess;
    side(from, before, beforeAccess);
    side(to, after, afterAccess);
    return order(before, beforeAccess, after, afterAccess);
}

/// The two say the same of every program, in one submission or cut in two.
@("rhi.hazard.enumerated")
@safe unittest
{
    enum size_t programs = 150_000;
    auto random = Random(2026);
    size_t conflicts, clean;
    foreach (_; 0 .. programs)
    {
        const earlier = someAccess(random), later = someAccess(random);
        if (!((earlier.access | later.access) & writing))
            continue;
        Command[] barriers;
        foreach (b; 0 .. uniform(1, 5, random))
            barriers ~= someBarrier(random, earlier.stage, later.stage);

        const all = earlier ~ barriers ~ later;
        const cut = uniform(0, all.length, random);
        Model model;
        size_t found = cut ? model.submit(Job(0, Point(0, 1), null, all[0 .. cut].dup)) : 0;
        found += model.submit(Job(0, Point(0, 2), null, all[cut .. $].dup));
        const want = ordered(earlier, barriers, later);
        assert(found == !want, text(found, " hazards, where the chains order it: ", want, "\n", all));
        ++conflicts;
        clean += want;
    }
    // Neither answer is rare, or agreeing would mean little.
    assert(conflicts > programs / 2 && clean > conflicts / 10 && clean < conflicts * 9 / 10,
        text(clean, " of ", conflicts));
}
