/**
What a SPIR-V module says of itself, as far as the library must know before a
driver parses it ($(LINK2 ../../../../docs/specs/rhi/pipelines.md, pipelines),
RHP1 and RHP4): that it is whole, that it declares no capability whose feature
the path leaves off, and the workgroup size of an entry point. A module built for
emulated descriptor heaps that declares none passes: nothing here tells it from
one for descriptor heaps.

Drivers trust their input: a truncated module has crashed one. The checks here
are those of a container, the header, the instructions' lengths and the presence
of the functions it calls, and do not replace `spirv-val`.
*/
module sparkles.rhi.spirv;

import sparkles.rhi.types : Uint32x3;

package(sparkles.rhi) @safe pure nothrow:

/// The stage an entry point is for, by SPIR-V's numbers.
enum ExecutionModel : uint
{
    vertex = 0,
    fragment = 4,
    compute = 5,
    task = 5364,
    mesh = 5365,
}

private enum uint magic = 0x07230203;
private enum size_t headerWords = 5;

/// The instructions looked at.
private enum Op : uint
{
    entryPoint = 15,
    executionMode = 16,
    capability = 17,
    constant = 43,
    constantComposite = 44,
    specConstant = 50,
    specConstantComposite = 51,
    specConstantOp = 52,
    function_ = 54,
    functionEnd = 56,
    functionCall = 57,
    decorate = 71,
    executionModeId = 331,
}

private enum uint modeLocalSize = 17, modeLocalSizeId = 38, decorationBuiltIn = 11, builtInWorkgroupSize = 25;

/// Why the path forbids a capability, or null. All three it does are of descriptor
/// arrays, which the emulated path's interface is made of (RHP9); a module for
/// descriptor heaps needs none, and the device leaves their features off (RHP1).
private string refusalOf(uint capability) @nogc
{
    enum rest = ", which the Vulkan heap path forbids: the device leaves off ";
    switch (capability)
    {
    case 5302:
        return "the module declares RuntimeDescriptorArray" ~ rest ~ "runtimeDescriptorArray";
    case 5307:
        return "the module declares SampledImageArrayNonUniformIndexing" ~ rest
            ~ "shaderSampledImageArrayNonUniformIndexing";
    case 5309:
        return "the module declares StorageImageArrayNonUniformIndexing" ~ rest
            ~ "shaderStorageImageArrayNonUniformIndexing";
    default:
        return null;
    }
}

/// More than SPIR-V lets any module use.
private enum uint maxBound = 0x40_0000;

/// One instruction.
struct Instruction
{
    uint op;
    const(uint)[] operands;
}

/// The instructions of `words`, up to the first that does not fit.
struct Instructions
{
    private const(uint)[] rest;

@safe pure nothrow @nogc:
    this(return scope const(uint)[] words)
    {
        rest = words.length < headerWords ? null : words[headerWords .. $];
    }

    /// The input range primitives.
    bool empty() scope const => rest.length == 0 || length == 0 || length > rest.length;
    Instruction front() return scope const => Instruction(rest[0] & 0xffff, rest[1 .. length]); /// ditto
    void popFront() scope { rest = rest[length .. $]; } /// ditto

    /// Whether what is left is no instruction.
    bool broken() scope const => rest.length != 0;

    private size_t length() scope const => rest[0] >> 16;
}

/// The characters of a literal string, which ends with a zero byte.
private bool literalIs(scope const(uint)[] words, scope const(char)[] text) @nogc
{
    static char at(scope const(uint)[] words, size_t i) @nogc => cast(char)(words[i / 4] >> (i % 4 * 8));
    if (words.length * 4 <= text.length)
        return false;
    foreach (i, c; text)
        if (at(words, i) != c)
            return false;
    return at(words, text.length) == 0;
}

/// What an entry point is.
struct EntryPoint
{
    string error; /// Why there is none to use, or null.
    /// As the module records it; zero where it does not, and for a stage that has
    /// none.
    Uint32x3 workgroupSize;
}

/// How many identifiers a module that may be whole uses; zero for no module.
uint boundOf(scope const(uint)[] words) @nogc
    => words.length > headerWords && words[0] == magic && words[3] <= maxBound ? words[3] : 0;

/**
Checks `words` and finds the entry point `name` for `model`. `defined` has a zero
byte for each of `boundOf(words)` identifiers, and is used up.
*/
EntryPoint inspect(scope const(uint)[] words, scope const(char)[] name, ExecutionModel model, scope ubyte[] defined) @nogc
{
    if (boundOf(words) == 0)
        return EntryPoint("the binary is no SPIR-V module");
    assert(defined.length >= words[3]);
    bool inFunction;
    uint entry, entries;
    auto all = Instructions(words);
    for (; !all.empty; all.popFront())
    {
        const at = all.front;
        switch (at.op)
        {
        case Op.capability:
            if (at.operands.length == 1)
                if (const why = refusalOf(at.operands[0]))
                    return EntryPoint(why);
            break;
        case Op.entryPoint:
            if (at.operands.length < 3)
                return EntryPoint("the module is malformed");
            if (at.operands[0] == model && literalIs(at.operands[2 .. $], name))
            {
                entry = at.operands[1];
                ++entries;
            }
            break;
        case Op.function_:
            if (at.operands.length != 4 || inFunction || at.operands[1] >= defined.length)
                return EntryPoint("the module is malformed");
            inFunction = true;
            defined[at.operands[1]] = 1;
            break;
        case Op.functionEnd:
            if (!inFunction)
                return EntryPoint("the module is malformed");
            inFunction = false;
            break;
        default:
        }
    }
    if (all.broken || inFunction)
        return EntryPoint("the module is truncated or malformed");
    if (entries == 0)
        return EntryPoint("the module has no such entry point for the stage");
    if (entry >= defined.length || !defined[entry])
        return EntryPoint("the module is truncated: it lacks the entry point's function");
    foreach (at; Instructions(words))
        if (at.op == Op.functionCall && (at.operands.length < 3 || at.operands[2] >= defined.length
                || !defined[at.operands[2]]))
            return EntryPoint("the module is truncated: it lacks a function it calls");
    return hasWorkgroups(model) ? workgroupSizeOf(words, entry) : EntryPoint();
}

/// Whether a stage runs in workgroups, and so has a size to read.
bool hasWorkgroups(ExecutionModel model) @nogc
    => model != ExecutionModel.vertex && model != ExecutionModel.fragment;

/// The workgroup size that `words` records for `entry`. One that a specialization
/// constant gives is refused, whatever its default: the program could not say it
/// where the library evaluates none (RHP4).
private EntryPoint workgroupSizeOf(scope const(uint)[] words, uint entry) @nogc
{
    Uint32x3 size;
    uint[3] ids; // of the constants that are the size
    bool named;
    uint builtIn;
    foreach (at; Instructions(words))
    {
        const o = at.operands;
        if (at.op == Op.executionMode && o.length == 5 && o[0] == entry && o[1] == modeLocalSize)
            size = Uint32x3(o[2], o[3], o[4]);
        else if (at.op == Op.executionModeId && o.length == 5 && o[0] == entry && o[1] == modeLocalSizeId)
        {
            ids = o[2 .. 5];
            named = true;
        }
        else if (at.op == Op.decorate && o.length == 3 && o[1] == decorationBuiltIn && o[2] == builtInWorkgroupSize)
            builtIn = o[0];
    }
    // The decorated constant wins over the mode.
    if (builtIn != 0)
        foreach (at; Instructions(words))
            if ((at.op == Op.constantComposite || at.op == Op.specConstantComposite) && at.operands.length == 5
                    && at.operands[1] == builtIn)
            {
                ids = at.operands[2 .. 5];
                named = true;
            }
    if (!named)
        return EntryPoint(null, size);
    // Once for all, however often the module repeats what names them.
    uint[3] values;
    bool[3] found;
    foreach (at; Instructions(words))
        foreach (i, id; ids)
        {
            if (at.operands.length < 2 || at.operands[1] != id)
                continue;
            if (at.op == Op.specConstant || at.op == Op.specConstantOp)
                return EntryPoint("the workgroup size is a specialization constant, which is not supported");
            if (at.op == Op.constant && at.operands.length >= 3)
            {
                values[i] = at.operands[2];
                found[i] = true;
            }
        }
    if (!found[0] || !found[1] || !found[2])
        return EntryPoint("the module is malformed: its workgroup size is no constant");
    return EntryPoint(null, Uint32x3(values[0], values[1], values[2]));
}

version (unittest)
{
    /// A module put together by hand.
    private uint[] moduleOf(const(uint)[][] instructions...)
    {
        uint[] words = [magic, 0x0001_0500, 0, 100, 0];
        foreach (i; instructions)
            words ~= i;
        return words;
    }

    /// An instruction.
    private uint[] make(Op op, const(uint)[] operands...)
        => [cast(uint)((operands.length + 1) << 16 | op)] ~ operands;

    private EntryPoint look(const(uint)[] words, const(char)[] name = "main",
        ExecutionModel model = ExecutionModel.compute)
        => inspect(words, name, model, new ubyte[boundOf(words)]);

    // "main" and a zero byte.
    private immutable uint[2] mainName = [0x6e69616d, 0];

    /// A whole module: the entry point is function 4, which calls function 7.
    private uint[] sample(const(uint)[][] more...)
        => moduleOf(make(Op.capability, 1) ~ make(Op.entryPoint, 5, 4, mainName[0], mainName[1]), moduleBody(more));

    private uint[] moduleBody(scope const(uint)[][] more)
    {
        uint[] words;
        foreach (m; more)
            words ~= m;
        return words ~ make(Op.function_, 2, 4, 0, 3) ~ make(Op.functionCall, 2, 9, 7) ~ make(Op.functionEnd)
            ~ make(Op.function_, 2, 7, 0, 3) ~ make(Op.functionEnd);
    }
}

/// A whole module is taken, and every shorter one refused, wherever it ends.
@("rhi.spirv.inspect.truncated")
@safe pure nothrow unittest
{
    const whole = sample;
    assert(look(whole).error is null);
    foreach (length; 0 .. whole.length)
        assert(look(whole[0 .. length]).error !is null);
}

/// What is no module, or none for this stage or path, is refused (RHP1).
@("rhi.spirv.inspect.refusals")
@safe pure nothrow unittest
{
    auto swapped = sample;
    swapped[0] = 0x03022307;
    assert(look(swapped).error !is null);
    auto wide = sample;
    wide[3] = uint.max;
    assert(boundOf(wide) == 0, "nobody takes memory for that many");
    assert(look(wide).error !is null);
    assert(look(sample, "mai").error !is null && look(sample, "main2").error !is null && look(sample, "").error !is null);
    assert(look(sample, "main", ExecutionModel.vertex).error !is null);
    // A forbidden capability: by its name, the path's and the feature's, whether
    // the module is for descriptor heaps or not, and for two either.
    static immutable uint[3] forbidden = [5302, 5307, 5309];
    static immutable string[3] names = ["RuntimeDescriptorArray", "SampledImageArrayNonUniformIndexing",
        "StorageImageArrayNonUniformIndexing"];
    enum path = ", which the Vulkan heap path forbids: the device leaves off ";
    foreach (i, capability; forbidden)
    {
        const one = make(Op.capability, capability), heaps = make(Op.capability, 5128);
        const feature = i == 0 ? "runtimeDescriptorArray" : "shader" ~ names[i];
        foreach (module_; [one, heaps ~ one, one ~ heaps, one ~ make(Op.capability, forbidden[(i + 1) % 3])])
            assert(look(sample(module_)).error == "the module declares " ~ names[i] ~ path ~ feature);
    }
    assert(look(sample(make(Op.capability, 5301))).error is null, "both paths mark divergent indices");
    // An instruction of no length would never end.
    assert(look(sample([cast(uint) Op.capability])).error !is null);
    // A function inside another, and identifiers past the bound.
    assert(look(sample(make(Op.function_, 2, 8, 0, 3))).error !is null);
    assert(look(sample(make(Op.function_, 2, 100, 0, 3), make(Op.functionEnd))).error !is null);
    assert(look(sample(make(Op.functionEnd))).error !is null);
    assert(look(sample(make(Op.functionCall, 2, 9, 200))).error !is null);
}

/// The workgroup size, in each of the three ways a module can record it (RHP4).
@("rhi.spirv.inspect.workgroupSize")
@safe pure nothrow unittest
{
    assert(look(sample).workgroupSize == Uint32x3(0, 0, 0));
    const mode = make(Op.executionMode, 4, modeLocalSize, 8, 4, 2);
    assert(look(sample(mode)).workgroupSize == Uint32x3(8, 4, 2));
    // Another entry point's is not this one's.
    assert(look(sample(make(Op.executionMode, 5, modeLocalSize, 1, 1, 1))).workgroupSize == Uint32x3(0, 0, 0));
    const constants = make(Op.constant, 1, 20, 16) ~ make(Op.constant, 1, 21, 3) ~ make(Op.constant, 1, 22, 5);
    // ditto
    assert(look(sample(make(Op.executionModeId, 5, modeLocalSizeId, 20, 21, 22), constants)).workgroupSize
        == Uint32x3(0, 0, 0));
    assert(look(sample(make(Op.executionModeId, 4, modeLocalSizeId, 20, 21, 22), constants)).workgroupSize
        == Uint32x3(16, 3, 5));
    const decorated = make(Op.decorate, 30, decorationBuiltIn, builtInWorkgroupSize);
    assert(look(sample(mode, decorated, constants, make(Op.constantComposite, 2, 30, 22, 20, 21))).workgroupSize
        == Uint32x3(5, 16, 3));
    // One that a specialization constant is or computes is refused, and so is one
    // that is no constant: none is ever read as zero.
    const computed = make(Op.specConstantOp, 1, 23, 128, 20, 21) ~ make(Op.specConstant, 1, 25, 3);
    foreach (i; 0 .. 3)
        foreach (uint id; [23, 24, 25])
        {
            uint[3] ids = [20, 21, 22];
            ids[i] = id;
            foreach (size; [make(Op.executionModeId, [4u, modeLocalSizeId] ~ ids),
                    decorated ~ make(Op.specConstantComposite, [2u, 30] ~ ids)])
            {
                const entry = look(sample(size, constants, computed));
                assert(entry.error !is null && entry.workgroupSize == Uint32x3(0, 0, 0));
            }
        }
    // A module may hold stages without workgroups beside one whose size is
    // computed: theirs is not looked for.
    const size = decorated ~ make(Op.specConstantComposite, 2, 30, 23, 20, 21);
    foreach (model; [ExecutionModel.vertex, ExecutionModel.fragment, ExecutionModel.compute, ExecutionModel.task,
            ExecutionModel.mesh])
    {
        const other = moduleOf(make(Op.entryPoint, model, 4, mainName[0], mainName[1]),
            moduleBody([size, constants, computed]));
        const without = model == ExecutionModel.vertex || model == ExecutionModel.fragment;
        assert((look(other, "main", model).error is null) == without);
    }
}
