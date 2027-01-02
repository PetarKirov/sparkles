/// The decoders against content that the reference tools coded.
module decoder_test;

version (unittest)  :

import core.memory : pureFree, pureMalloc;
import std.algorithm : max, min;
import std.conv : text;

import sparkles.base.memory_source : CountingSource, MemorySource;
import sparkles.content_coding;

private immutable(ubyte)[] coded(string file)() => cast(immutable(ubyte)[]) import(file);

private immutable(ubyte)[] textIn(Coding coding)
    => [coded!"text.gzip", coded!"text.br", coded!"text.zstd"][coding];

private immutable(ubyte)[] zerosIn(Coding coding)
    => [coded!"zeros.gzip", coded!"zeros.br", coded!"zeros.zstd"][coding];

private enum ulong zeros = 20 << 20;

private string plainText()
{
    string all;
    foreach (i; 1 .. 1001)
        all ~= text("line ", i, " of the content\n");
    return all;
}

private struct Outcome
{
    ubyte[] content;
    DecodeError error;
    bool isWhole;
}

// Decodes in pieces of `cut` bytes into `room` bytes.
private Outcome run(Coding coding, const(ubyte)[] input, size_t cut = size_t.max, size_t room = 4096,
    MemorySource memory = MemorySource.init)
{
    Outcome all;
    Decoder decoder;
    all.error = decoder.open(coding, memory);
    if (all.error != DecodeError.none)
        return all;
    auto output = new ubyte[](room);
    const(ubyte)[] piece;
    for (;;)
    {
        const step = decoder.decode(piece, output);
        assert(step.consumed <= piece.length && step.produced <= room);
        all.content ~= output[0 .. step.produced];
        piece = piece[step.consumed .. $];
        all.isWhole = step.isAtEnd;
        if (step.error != DecodeError.none)
        {
            all.error = step.error;
            assert(!step.isAtEnd);
            const again = decoder.decode(input, output);
            assert(again.error == step.error && again.consumed == 0 && again.produced == 0);
            return all;
        }
        if (!step.needsInput)
            continue;
        assert(piece.length == 0, "input was left although there was room");
        if (input.length == 0)
            return all;
        piece = input[0 .. min(cut, $)];
        input = input[piece.length .. $];
    }
}

private void eachCoding(scope void delegate(Coding) fn)
{
    foreach (coding; [Coding.gzip, Coding.br, Coding.zstd])
        if (isAvailable(coding))
            fn(coding);
}

/// Whatever the cuts and however little room there is, the content is the same.
@("decoder.cuts")
@system unittest
{
    const expected = cast(const(ubyte)[]) plainText;
    eachCoding((coding) {
        foreach (cut; [1, 2, 7, 1000, size_t.max])
            foreach (room; [1, 13, 4096, 100_000])
            {
                const got = run(coding, textIn(coding), cut, room);
                assert(got.error == DecodeError.none && got.isWhole, text(coding, got.error));
                assert(got.content == expected);
            }
    });
}

/// Data that ends early is no error of the decoder, and is never whole.
@("decoder.truncated")
@system unittest
{
    eachCoding((coding) {
        const whole = textIn(coding);
        foreach (n; 0 .. whole.length)
        {
            const got = run(coding, whole[0 .. n]);
            assert(got.error == DecodeError.none && !got.isWhole, text(coding, " ", n));
        }
    });
}

/// Several members or frames count as one; nothing else may follow the end.
@("decoder.trailing")
@system unittest
{
    const once = cast(const(ubyte)[]) plainText;
    eachCoding((coding) {
        const whole = textIn(coding);
        foreach (cut; [1, size_t.max])
        {
            const twice = run(coding, whole ~ whole, cut);
            if (coding == Coding.br)
                assert(twice.error == DecodeError.trailing && twice.content == once);
            else
                assert(twice.isWhole && twice.content == once ~ once);
            foreach (rest; [" ", "\0\0\0\0", "nothing that is coded"])
            {
                const got = run(coding, whole ~ cast(const(ubyte)[]) rest, cut);
                assert(!got.isWhole && got.content == once);
                assert(got.error == DecodeError.trailing || rest.length < 2, text(coding, got.error));
            }
        }
    });
}

/// A changed byte is found where the format has a checksum, and harms nothing elsewhere.
@("decoder.corrupt")
@system unittest
{
    const expected = cast(const(ubyte)[]) plainText;
    eachCoding((coding) {
        auto changed = textIn(coding).dup;
        size_t found;
        foreach (i; 0 .. changed.length)
            foreach (flip; [0x01, 0x80, 0xff])
            {
                changed[i] ^= flip;
                const got = run(coding, changed, size_t.max, 50_000);
                found += !got.isWhole;
                // The header of gzip has a time and a system that nothing protects.
                if (coding != Coding.br && !(coding == Coding.gzip && i < 10))
                    assert(!got.isWhole || got.content == expected, text(coding, " ", i));
                changed[i] ^= flip;
            }
        assert(found > changed.length);
    });
    foreach (input; ["", "x", "\x1f\x8b\x09", "plain text that no tool has coded"])
        assert(!run(Coding.gzip, cast(const(ubyte)[]) input).isWhole);
}

private struct Held
{
    size_t now, most;

    private static void* resize(void* context, void* block, size_t size) @system pure nothrow @nogc
    {
        auto self = cast(Held*) context;
        if (size == 0)
        {
            self.now -= *cast(size_t*)(block - 16);
            pureFree(block - 16);
            return null;
        }
        assert(block is null);
        auto made = pureMalloc(size + 16);
        *cast(size_t*) made = size;
        self.now += size;
        self.most = max(self.most, self.now);
        return made + 16;
    }
}

/// The largest windows fit into the limit, and larger ones are refused before there is
/// memory for them. No step gives more than it has room for.
@("decoder.memory")
@system unittest
{
    static Held held;
    auto memory = MemorySource(&Held.resize, &held);
    size_t[3] most;
    eachCoding((coding) {
        held = Held.init;
        {
            Decoder decoder;
            assert(decoder.open(coding, memory) == DecodeError.none);
            auto room = new ubyte[](32 * 1024);
            const(ubyte)[] input = zerosIn(coding);
            ulong all;
            for (;;)
            {
                const step = decoder.decode(input, room);
                assert(step.error == DecodeError.none, text(coding, step.error));
                input = input[step.consumed .. $];
                all += step.produced;
                if (step.needsInput)
                {
                    assert(step.isAtEnd && input.length == 0);
                    break;
                }
            }
            assert(all == zeros);
        }
        assert(held.now == 0);
        assert(held.most <= memoryLimit(coding) + 64 * 1024, text(coding, held.most));
        most[coding] = held.most;
    });
    assert(most[Coding.gzip] < 64 * 1024);

    void refused(Coding coding, const(ubyte)[] input)
    {
        if (!isAvailable(coding))
            return;
        held = Held.init;
        const got = run(coding, input, size_t.max, 4096, memory);
        assert(got.error != DecodeError.none && got.content.length == 0, text(got.error));
        assert(held.most < 200_000, text(held.most));
        if (coding == Coding.zstd)
            assert(got.error == DecodeError.window);
    }

    refused(Coding.zstd, coded!"zeros-w24.zstd");
    // The format has no window of this size; some tools write it nevertheless.
    refused(Coding.br, coded!"zeros-w25.br");
}

/// Whichever request for memory is refused, the error says so and nothing is lost.
@("decoder.noMemory")
@system unittest
{
    eachCoding((coding) {
        static CountingSource counted;
        size_t refusals;
        for (size_t from; ; ++from)
        {
            counted = CountingSource.init;
            counted.refuseFrom = from;
            const got = run(coding, textIn(coding), 500, 4096, counted.source);
            assert(counted.blocks == 0);
            if (got.isWhole)
                break;
            assert(got.error == DecodeError.outOfMemory, text(coding, " ", from, got.error));
            ++refusals;
        }
        assert(refusals >= 2 && refusals < 100);
    });
}

/// A decoder can be used again, and by name.
@("decoder.open")
@safe nothrow @nogc unittest
{
    static immutable ubyte[] input = coded!"text.gzip";
    Decoder decoder;
    ubyte[100] room = void;
    DecodeError error;
    assert(!decoder.open("identity", MemorySource.init, error) && !decoder.isOpen);
    foreach (_; 0 .. 2)
    {
        assert(decoder.open("x-gzip", MemorySource.init, error) && error == DecodeError.none);
        const step = decoder.decode(input, room[]);
        assert(step.produced == 100 && !step.needsInput && !step.isAtEnd);
        assert(room[0 .. 6] == cast(const(ubyte)[]) "line 1");
    }
    foreach (coding; [Coding.br, Coding.zstd])
        assert((decoder.open(coding) == DecodeError.unavailable) == !isAvailable(coding));
}
