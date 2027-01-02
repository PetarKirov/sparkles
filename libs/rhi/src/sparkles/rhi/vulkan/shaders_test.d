/**
The tests' shaders: what they read, their compiled modules, and the audit of
those against the interface of the heap path
($(LINK2 ../../../../../docs/specs/rhi/testing.md, testing), oracles 17 and 26).

The Slang sources are in `test/shaders`, with the SPIR-V beside them, so that
the tests need no shader compiler. `roots.slang` there is generated from the
structs below. After a change of either, write both anew, which needs `slangc`; a
new module starts as an empty file, since this file imports it:

---
SPARKLES_RHI_WRITE_SHADERS=1 dub test :rhi -- -i rhi.shaders.current
---

`sha256.txt` there names what each module was compiled from, and the module. It is
written with them, and `rhi.shaders.unchanged` holds the sources and the modules
to it without any tool, so that CI sees a source that moved on alone.
*/
module sparkles.rhi.vulkan.shaders_test;

version (unittest):

import std.conv : text;
import std.meta : AliasSeq;
import std.traits : Fields;

import sparkles.rhi.oracle_roots_test : BenchInstancedRoot, BenchQuadRoot, PainterRoot;
import sparkles.rhi.spirv : Instructions;
import sparkles.rhi.types : Uint32x3;
import sparkles.rhi.wire;
import sparkles.test_runner.skip : skipTest;

// ---------------------------------------------------------------------------
// What the shaders read

/// P1's.
struct RootData
{
    GpuPointer!uint output;
    uint outputIndex;
    uint seed;
    uint[60] values;
}

/// ditto
struct RootDataGenerate
{
    GpuPointer!RootData destination;
    GpuPointer!uint output;
    GpuPointer!uint dispatchArguments;
    uint firstIndex;
    uint seed;
}

/// ditto: one of each kind of field, packed
struct ShaderAbiData
{
    float scalar;
    float[3] vector;
    Float4 color;
    Float4[3] columns;
    float[3] transformed;
}

/// ditto
struct ShaderAbiRoot
{
    float scalar;
    float[3] vector;
    Float4 color;
    GpuPointer!ShaderAbiData output;
    GpuPointer!Float4 sampled;
    Float4[3] columns;
    uint textureBase;
    uint samplerBase;
    uint[2] padding;
}

/// A corner of a scene's triangle.
struct SceneVertex
{
    Float4 position; /// In clip space.
    Float4 color;
}

/// A scene's. Instance `i` starts at vertex `3 * i`.
struct SceneRoot
{
    GpuPointer!SceneVertex vertices;
    uint[2] padding;
    Float4 tint; /// Multiplies every colour.
}

/// What `slots` does with a slot of the texture heap.
enum SlotUse : uint
{
    load, /// Reads texel (0, 0) as sampled.
    sample, /// Samples half-way across.
    loadStorage, /// Reads texel (0, 0) as storage.
    store, /// Writes `value` there.
    loadWhole, /// Reads it as unsigned integers, and gives their bits.
    storeWhole, /// Writes the bits of `value`.
}

/// ditto
struct SlotsRoot
{
    GpuPointer!Float4 output;
    uint slot;
    uint sampler;
    uint use;
    uint[3] padding;
    Float4 value;
}

/// Where `atomics` works.
struct AtomicsRoot
{
    GpuPointer!uint words; /// One for each operation.
    GpuPointer!uint previous; /// For each operation, what each invocation got.
    uint invocations;
    uint padding;
}

/// Three floats, which a pointer steps by 12 bytes (RHI-D238).
struct Triple
{
    float[3] values;
}

/// What `steps` reads at an index, and where it puts it.
struct StepsRoot
{
    GpuPointer!uint words;
    GpuPointer!Triple triples;
    GpuPointer!float output;
    GpuPointer!uint word;
    uint index;
    uint padding;
}

/// A struct that points to one like itself (RHP3).
struct ChainLink
{
    GpuPointer!ChainLink next;
    uint value;
    uint padding;
}

/// What `chain` follows, and where it puts what it meets.
struct ChainRoot
{
    GpuPointer!ChainLink first;
    GpuPointer!uint output;
}

/// The corpus's, for all of its shaders.
struct CorpusRoot
{
    GpuPointer!uint source;
    GpuPointer!uint destination;
    uint count; /// Words, or invocations.
    uint seed;
    uint work; /// How long an invocation waits before its access.
    uint mode;
    uint width; /// Of a texture; of a pool of vertices.
    uint slot; /// A texture's.
}

/// Every root.
alias Roots = AliasSeq!(RootData, RootDataGenerate, ShaderAbiRoot, SceneRoot, SlotsRoot, AtomicsRoot, StepsRoot, ChainRoot,
    CorpusRoot, PainterRoot, BenchQuadRoot, BenchInstancedRoot);

static foreach (Root; Roots)
    mixin assertWire!Root;

// ---------------------------------------------------------------------------
// The modules

/// A compiled module, `name.spv`.
struct Module
{
    string name;
    string source;
    string entry;
    string stage; /// As `slangc` names it.
    Uint32x3 workgroupSize; /// As its source says; zero for other stages.
}

/// The modules compiled from Slang.
immutable Module[] modules = [
    Module("root_data.comp", "root_data", "computeMain", "compute", Uint32x3(64, 1, 1)),
    Module("root_data_storage.comp", "root_data_storage", "computeMain", "compute", Uint32x3(64, 1, 1)),
    Module("root_data_generate.comp", "root_data_generate", "computeMain", "compute", Uint32x3(1, 1, 1)),
    Module("shader_abi.comp", "shader_abi", "computeMain", "compute", Uint32x3(4, 1, 1)),
    Module("solid.vert", "solid", "vertexMain", "vertex"),
    Module("solid.frag", "solid", "fragmentMain", "fragment"),
    Module("mesh.task", "mesh", "taskMain", "amplification", Uint32x3(1, 1, 1)),
    Module("mesh.mesh", "mesh", "meshMain", "mesh", Uint32x3(1, 1, 1)),
    Module("mesh.frag", "mesh", "fragmentMain", "fragment"),
    Module("scene.vert", "scene", "vertexMain", "vertex"),
    Module("scene.frag", "scene", "fragmentMain", "fragment"),
    Module("scene_two.frag", "scene", "twoTargets", "fragment"),
    Module("scene_whole.frag", "scene", "wholeNumbers", "fragment"),
    Module("slots.comp", "slots", "computeMain", "compute", Uint32x3(1, 1, 1)),
    Module("atomics.comp", "atomics", "computeMain", "compute", Uint32x3(64, 1, 1)),
    Module("steps.comp", "steps", "stepMain", "compute", Uint32x3(1, 1, 1)),
    Module("steps_large.comp", "steps", "largeMain", "compute", Uint32x3(1, 1, 1)),
    Module("chain.comp", "chain", "chainMain", "compute", Uint32x3(1, 1, 1)),
    Module("corpus_fill.comp", "corpus", "fillMain", "compute", Uint32x3(64, 1, 1)),
    Module("corpus_copy.comp", "corpus", "copyMain", "compute", Uint32x3(64, 1, 1)),
    Module("corpus_mark.comp", "corpus", "markMain", "compute", Uint32x3(64, 1, 1)),
    Module("corpus_take.comp", "corpus", "takeMain", "compute", Uint32x3(64, 1, 1)),
    Module("corpus_sample.comp", "corpus", "sampleMain", "compute", Uint32x3(64, 1, 1)),
    Module("corpus_mark.vert", "corpus", "markVertex", "vertex"),
    Module("corpus_full.vert", "corpus", "fullVertex", "vertex"),
    Module("corpus_color.frag", "corpus", "colorFragment", "fragment"),
    Module("painter.vert", "painter", "vertexMain", "vertex"),
    Module("painter.frag", "painter", "fragmentMain", "fragment"),
    Module("bench_quad.vert", "bench_quad", "vertexMain", "vertex"),
    Module("bench_quad.frag", "bench_quad", "fragmentMain", "fragment"),
    Module("bench_instanced.vert", "bench_instanced", "vertexMain", "vertex"),
    Module("bench_instanced.frag", "bench_instanced", "fragmentMain", "fragment"),
];

/// The SPIR-V of `name`.
immutable(ubyte)[] binary(string name)() => cast(immutable(ubyte)[]) import(name ~ ".spv");

/// ditto: of each of `modules`
immutable(ubyte)[][modules.length] binaries = () {
    immutable(ubyte)[][modules.length] all;
    static foreach (i, m; modules)
        all[i] = binary!(m.name);
    return all;
}();

/// How `slangc` compiles each of them, but for its entry point and its files.
immutable string[] slangFlags = ["-target", "spirv", "-profile", "spirv_1_5", "-emit-spirv-directly",
    "-fvk-use-entrypoint-name", "-fvk-use-c-layout", "-matrix-layout-row-major", "-capability",
    "spvDescriptorHeapEXT"];

/// A line of `sha256.txt`: a module, all it was compiled from, and its SPIR-V.
private string lineOf(string name, scope const(char)[][] sources, scope const(ubyte)[] code)
{
    import std.digest : LetterCase, toHexString;
    import std.digest.sha : SHA256, sha256Of;

    SHA256 all;
    foreach (source; sources)
    {
        // Its length keeps two that follow each other apart.
        all.put(cast(const(ubyte)[]) text(source.length, " "));
        all.put(cast(const(ubyte)[]) source);
    }
    return text(name, " ", toHexString!(LetterCase.lower)(all.finish()), " ",
        toHexString!(LetterCase.lower)(sha256Of(code)), "\n");
}

/// What `sha256.txt` ought to say, of the sources and modules this was built
/// with.
private string linesNow()
{
    import std.array : join;

    string lines;
    static foreach (i, m; modules)
        lines ~= lineOf(m.name, [import(m.source ~ ".slang"), import("rhi.slang"), import("roots.slang"), m.entry,
            m.stage, slangFlags.join(" ")], binaries[i]);
    return lines ~ lineOf("root_data_d.comp", [import("root_data_d.d")], binary!"root_data_d.comp");
}

/// No source, no flag and no module changed since the modules were written. It
/// needs no compiler, and never skips.
@("rhi.shaders.unchanged")
@system unittest
{
    import std.algorithm.iteration : splitter;
    import std.process : environment;
    import std.range : zip, StoppingPolicy;

    if (environment.get("SPARKLES_RHI_WRITE_SHADERS") == "1")
        skipTest("they are being written");
    assert(import("roots.slang") == declarations, "roots.slang is stale; see shaders_test.d");
    foreach (now, then; zip(StoppingPolicy.longest, linesNow.splitter('\n'), import("sha256.txt").splitter('\n')))
        assert(now == then, text("stale; see shaders_test.d:\n", now, "\n", then));
}

/// Two sources that only share their joined text are told apart.
@("rhi.shaders.unchanged.sees")
@system unittest
{
    const line = lineOf("a", ["bc", "d"], [1]);
    assert(line.length == "a".length + 2 * 65 + 1);
    assert(line != lineOf("a", ["b", "cd"], [1]) && line != lineOf("a", ["bc", "e"], [1]));
    assert(line != lineOf("a", ["bc", "d"], [2]) && line != lineOf("b", ["bc", "d"], [1]));
}

/// The declarations of `roots.slang`.
private enum declarations = "// Generated by `shaders_test.d` from its structs.\n#pragma once\n\n" ~ slangOf!Roots;

/// The committed modules are what their sources compile to now.
@("rhi.shaders.current")
@system unittest
{
    import std.algorithm.searching : canFind;
    import std.array : join;
    import std.file : exists, mkdirRecurse, read, readText, rmdirRecurse, tempDir, write;
    import std.parallelism : parallel, TaskPool;
    import std.path : buildPath, dirName;
    import std.process : environment, execute, thisProcessID;

    const folder = __FILE_FULL_PATH__.dirName.buildPath("../../../../test/shaders");
    const update = environment.get("SPARKLES_RHI_WRITE_SHADERS") == "1";
    if (!folder.exists)
        skipTest("the sources are elsewhere");

    const roots = folder.buildPath("roots.slang");
    if (update)
        write(roots, declarations);
    assert(readText(roots) == declarations, "roots.slang is stale");

    try
        cast(void) execute(["slangc", "-v"]);
    catch (Exception)
        skipTest("needs slangc");
    const scratch = tempDir.buildPath(text("sparkles-rhi-shaders-", thisProcessID));
    mkdirRecurse(scratch);
    scope (exit)
        rmdirRecurse(scratch);
    auto stale = new string[modules.length];
    scope pool = new TaskPool(3);
    scope (exit)
        pool.finish(true);
    foreach (i, ref m; pool.parallel(modules, 1))
    {
        const output = (update ? folder : scratch).buildPath(m.name ~ ".spv");
        const made = execute(["slangc", folder.buildPath(m.source ~ ".slang"), "-entry", m.entry, "-stage", m.stage,
            "-I", folder, "-o", output] ~ slangFlags);
        const checked = made.status != 0 ? made
            : execute(["spirv-val", "--target-env", "vulkan1.4", "--scalar-block-layout", output]);
        if (checked.status != 0)
            stale[i] = m.name ~ ": " ~ checked.output;
        else if (!update && cast(const(ubyte)[]) read(output) != binaries[i])
            stale[i] = m.name ~ " is stale; see shaders_test.d";
    }
    foreach (why; stale)
        assert(why is null, why);
    if (!update)
        return;
    // This binary holds the old ones, so the files are read.
    string lines;
    foreach (ref m; modules)
        lines ~= lineOf(m.name, [readText(folder.buildPath(m.source ~ ".slang")), readText(folder.buildPath("rhi.slang")),
            declarations, m.entry, m.stage, slangFlags.join(" ")],
            cast(const(ubyte)[]) read(folder.buildPath(m.name ~ ".spv")));
    lines ~= lineOf("root_data_d.comp", [readText(folder.buildPath("root_data_d.d"))],
        cast(const(ubyte)[]) read(folder.buildPath("root_data_d.comp.spv")));
    write(folder.buildPath("sha256.txt"), lines);
}

// ---------------------------------------------------------------------------
// The audit

/// What a module declares, as far as the audit reads it.
private struct Declared
{
    uint[] capabilities;
    const(uint)[][uint] types; /// The instruction's operands after the result, its opcode first.
    uint[uint] constants, strides, typeOf;
    uint[uint][uint] offsets; /// By struct and member.
    uint[uint] sets, bindings, builtIns;
    bool[uint] readOnly;
    const(uint)[][] variables; /// Type, result, storage class.
    const(uint)[][] chains; /// The pointer arithmetic: type, result, base, element.
    bool[uint] signExtended; /// What was widened as a signed number.
    const(uint)[][] atomics; /// Type, result, pointer, scope, semantics.

    this(const(ubyte)[] code)
    {
        foreach (at; Instructions(cast(const(uint)[]) code))
        {
            const o = at.operands;
            switch (at.op)
            {
            case 17: capabilities ~= o[0]; break;
            case 19: .. case 33: types[o[0]] = at.op ~ o[1 .. $]; break;
            case 43: constants[o[1]] = o[2]; break;
            case 59, 4418: variables ~= o; break; // OpVariable, OpUntypedVariableKHR
            case 67, 70: chains ~= o; break; // OpPtrAccessChain, OpInBoundsPtrAccessChain
            case 114: signExtended[o[1]] = true; break; // OpSConvert
            case 229: .. case 242: atomics ~= o; break;
            case 71:
                if (o[1] == 6) strides[o[0]] = o[2];
                if (o[1] == 11) builtIns[o[0]] = o[2];
                if (o[1] == 24) readOnly[o[0]] = true;
                if (o[1] == 33) bindings[o[0]] = o[2];
                if (o[1] == 34) sets[o[0]] = o[2];
                break;
            case 72:
                if (o[2] == 35) offsets[o[0]][o[1]] = o[3];
                break;
            default:
            }
            // Every instruction the element operands below come from has a type first.
            if (o.length >= 2 && at.op >= 41 && at.op < 250 && (at.op < 62 || at.op > 63) && at.op != 71 && at.op != 72)
                typeOf[o[1]] = o[0];
        }
    }
}

private template RootSize(T)
{
    static if (is(T == void))
        enum size_t RootSize = 0;
    else
        enum size_t RootSize = T.sizeof;
}

/// Where the layout of `T` and of the SPIR-V type `id` differ, or null.
private string layoutError(T)(ref Declared m, uint id, ref bool[uint] done)
{
    const type = m.types.get(id, null);
    if (type is null)
        return text("no type ", id);
    static if (is(T == U[n], U, size_t n))
    {
        if (type[0] == 30) // Slang wraps an array in a struct.
            return type.length == 2 && m.offsets[id][0] == 0 ? layoutError!T(m, type[1], done) : "no wrapped array";
        if (type[0] != 28 || m.constants[type[2]] != n || m.strides.get(id, 0) != U.sizeof)
            return T.stringof ~ " differs in its length or stride";
        return layoutError!U(m, type[1], done);
    }
    else static if (is(T == GpuPointer!U, U))
    {
        if (type[0] != 32 || type[1] != 5349 || m.strides.get(id, U.sizeof) != U.sizeof)
            return T.stringof ~ " is no pointer of that stride";
        return layoutError!U(m, type[2], done);
    }
    else static if (is(T == Vector!(U, n), U, size_t n))
        return type[0] == 23 && type[2] == n ? layoutError!U(m, type[1], done) : T.stringof ~ " is no vector";
    else static if (is(T == struct))
    {
        if (type[0] != 30)
            return T.stringof ~ " is no struct";
        if (id in done)
            return null;
        done[id] = true;
        enum fields = T.tupleof.length;
        const last = T.tupleof[$ - 1].offsetof + T.tupleof[$ - 1].sizeof;
        if (type.length - 1 != fields + (last != T.sizeof))
            return T.stringof ~ " has other members";
        static foreach (i, F; Fields!T)
        {
            if (m.offsets[id][i] != T.tupleof[i].offsetof)
                return text(T.stringof, " differs at member ", i);
            if (const error = layoutError!F(m, type[1 + i], done))
                return error;
        }
        return null;
    }
    else
        return type[0] == (__traits(isFloating, T) ? 22 : 21) && type[1] == T.sizeof * 8 ? null : T.stringof ~ " differs";
}

/// Whether the pointer arithmetic of a module adds `index` times the stride, for
/// each pointer it steps: an element operand of 32 bits is a signed one, and so
/// is one widened as such (RHP11). `index` is one a shader computed.
private bool steps(ref Declared m, uint index)
{
    foreach (c; m.chains)
    {
        const type = m.types[m.typeOf[c[3]]];
        if (type[0] != 21 || type[1] < 32)
            return false;
        const ulong stride = m.strides[c[0]];
        const narrow = type[1] == 32 || c[3] in m.signExtended;
        const long element = narrow ? long(cast(int) index) : long(index);
        if (c[3] !in m.constants && element * stride != index * stride)
            return false;
    }
    return true;
}

/// Why `code` is no module of the heap path's interface, or one whose root is
/// not laid out as `Root`; `void` is the root of a module that reads none.
private string auditError(Root)(const(ubyte)[] code)
{
    import std.algorithm.searching : canFind;

    // Shader, Int64, DrawParameters, PhysicalStorageBufferAddresses, MeshShadingEXT,
    // ShaderNonUniform, the two DescriptorHeapEXT uses.
    // StorageImageRead- and -WriteWithoutFormat.
    static immutable uint[] allowed = [1, 11, 55, 56, 4427, 5347, 5283, 5301, 4473, 5128];
    auto m = Declared(code);
    foreach (c; m.capabilities)
        if (!allowed.canFind(c))
            return text("capability ", c);
    uint root;
    foreach (v; m.variables)
        switch (v[2])
        {
        case 1, 3, 4, 7, 5402: // Input, Output, Workgroup, Function, TaskPayloadWorkgroupEXT
            break;
        case 2:
            if (root != 0 || m.sets.get(v[1], 1) != 0 || m.bindings.get(v[1], 1) != 0)
                return "a uniform buffer that is not the root";
            root = m.types[v[0]][2];
            break;
        case 12: // A storage block: of roots, one behind the other, that nobody writes.
            if (root != 0 || m.sets.get(v[1], 1) != 0 || m.bindings.get(v[1], 1) != 0 || v[1] !in m.readOnly)
                return "a storage buffer that is not the root";
            const block = m.types[m.types[v[0]][2]];
            if (block[0] != 30 || block.length != 2 || m.types[block[1]][0] != 29
                    || m.strides.get(block[1], 0) != RootSize!Root)
                return "a storage block that is no root";
            root = m.types[block[1]][1];
            break;
        case 0: // A heap, by its built-in.
            if (![5122u, 5123u].canFind(m.builtIns.get(v[1], 0)) || v[1] in m.sets || v[1] in m.bindings)
                return "a descriptor that is in no heap";
            break;
        default:
            return text("storage class ", v[2]);
        }
    foreach (a; m.atomics) // device scope, relaxed (RHP12)
        if (m.constants[a[3]] != 1 || m.constants[a[4]] != 0)
            return "an atomic of another scope or order";
    // An index is a 32-bit unsigned one, and the element operand a signed one:
    // the portable range is where both agree with 64-bit arithmetic (RHM7).
    if (!m.steps(0x7fff_ffff))
        return "an index that does not reach the largest portable one";
    static if (is(Root == void))
        return root == 0 ? null : "a root nobody reads";
    else
    {
        bool[uint] done;
        return root == 0 ? "no root" : layoutError!Root(m, root, done);
    }
}

/// Each module declares the root at its place, descriptors through the heaps
/// alone and no capability of another path, and agrees with the D structs in
/// every offset and stride; a D shader's with the Slang shader it replaces.
@("rhi.shaders.interface")
@system unittest
{
    static foreach (test; AliasSeq!(["root_data.comp", "RootData"], ["root_data_d.comp", "RootData"],
            ["root_data_storage.comp", "RootData"],
            ["root_data_generate.comp", "RootDataGenerate"], ["shader_abi.comp", "ShaderAbiRoot"],
            ["solid.vert", "void"], ["solid.frag", "void"], ["mesh.task", "void"], ["mesh.mesh", "void"],
            ["mesh.frag", "void"], ["scene.vert", "SceneRoot"], ["scene.frag", "void"], ["scene_two.frag", "void"],
            ["scene_whole.frag", "void"], ["slots.comp", "SlotsRoot"], ["atomics.comp", "AtomicsRoot"],
            ["steps.comp", "StepsRoot"], ["steps_large.comp", "StepsRoot"], ["chain.comp", "ChainRoot"],
            ["corpus_fill.comp", "CorpusRoot"], ["corpus_copy.comp", "CorpusRoot"],
            ["corpus_mark.comp", "CorpusRoot"], ["corpus_take.comp", "CorpusRoot"],
            ["corpus_sample.comp", "CorpusRoot"], ["corpus_mark.vert", "CorpusRoot"], ["corpus_full.vert", "void"],
            ["corpus_color.frag", "CorpusRoot"], ["painter.vert", "PainterRoot"], ["painter.frag", "PainterRoot"],
            ["bench_quad.vert", "BenchQuadRoot"], ["bench_quad.frag", "BenchQuadRoot"],
            ["bench_instanced.vert", "BenchInstancedRoot"], ["bench_instanced.frag", "void"]))
        assert(auditError!(mixin(test[1]))(binary!(test[0])) is null,
            test[0] ~ ": " ~ auditError!(mixin(test[1]))(binary!(test[0])));
}

/// Past the portable range only the module compiled for it steps as the CPU
/// does (RHP11).
@("rhi.shaders.indices")
@system unittest
{
    auto portable = Declared(binary!"steps.comp"), large = Declared(binary!"steps_large.comp");
    assert(portable.chains.length != 0 && large.chains.length != 0);
    foreach (index; [0u, 1, 0x7fff_ffff])
        assert(portable.steps(index) && large.steps(index));
    foreach (index; [0x8000_0000, 0xffff_ffff])
        assert(!portable.steps(index) && large.steps(index));
    large.signExtended[large.chains[$ - 1][3]] = true;
    assert(!large.steps(0x8000_0000), "widened with its sign, it is no better");
}

/// The audit sees what it is for.
@("rhi.shaders.interface.sees")
@system unittest
{
    // Every offset, stride, set and binding moved in turn, where the root reaches it.
    static size_t missed(Root)(const(ubyte)[] code)
    {
        auto words = cast(uint[]) code.dup;
        size_t at = 5, count;
        while (at < words.length)
        {
            const op = words[at] & 0xffff, length = words[at] >> 16;
            const decoration = op == 71 ? words[at + 2] : op == 72 ? words[at + 3] : 0;
            if (decoration == 6 || decoration == 33 || decoration == 34 || decoration == 35)
            {
                words[at + length - 1] += 4;
                count += auditError!Root(cast(ubyte[]) words) is null;
                words[at + length - 1] -= 4;
            }
            at += length;
        }
        return count;
    }

    assert(missed!RootData(binary!"root_data.comp") == 0);
    assert(missed!RootData(binary!"root_data_d.comp") == 0);
    // A pointer into the storage block has a stride too, which nothing steps by.
    assert(auditError!RootDataGenerate(binary!"root_data_storage.comp") !is null);
    assert(auditError!RootDataGenerate(binary!"root_data.comp") !is null);
    assert(auditError!void(binary!"root_data.comp") !is null);
}
