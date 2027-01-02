/**
Decoding of `gzip`, `br` and `zstd` (RFC 1952, 7932 and 8878), the content codings of
HTTP, for data that nobody trusts.

    Decoder decoder;
    const error = decoder.open(Coding.gzip);
    ubyte[32 * 1024] room = void;
    for (;;)
    {
        const step = decoder.decode(input, room[]);
        ...
    }

A step writes no more than it has room for, whatever the input says about its size, and a
decoder uses no more than $(LREF memoryLimit). Who calls decides how much output is
enough.
*/
module sparkles.content_coding.decoder;

import etc.c.zlib;

import sparkles.base.memory_source : MemorySource;
import sparkles.content_coding.c;

/// How content is coded.
enum Coding : ubyte
{
    gzip, ///
    br,   ///
    zstd, ///
}

/// The codings that this build can decode, as a list for `Accept-Encoding`.
version (ContentCodingBrotli)
    version (ContentCodingZstd)
        enum string availableCodings = "gzip, br, zstd";
    else
        enum string availableCodings = "gzip, br";
else version (ContentCodingZstd)
    enum string availableCodings = "gzip, zstd";
else
    enum string availableCodings = "gzip";

/// Whether this build can decode `coding`.
bool isAvailable(Coding coding) @safe pure nothrow @nogc
{
    version (ContentCodingBrotli)
        enum bool hasBrotli = true;
    else
        enum bool hasBrotli = false;
    version (ContentCodingZstd)
        enum bool hasZstd = true;
    else
        enum bool hasZstd = false;
    return coding == Coding.gzip || coding == Coding.br && hasBrotli || coding == Coding.zstd && hasZstd;
}

/// Finds a coding by its registered name, in any case; `x-gzip` is `gzip`. False for one
/// that this build cannot decode.
bool codingOf(scope const(char)[] name, out Coding coding) @safe pure nothrow @nogc
{
    static bool isSame(scope const(char)[] a, string b)
    {
        if (a.length != b.length)
            return false;
        foreach (i, c; a)
            if ((c >= 'A' && c <= 'Z' ? c | 0x20 : c) != b[i])
                return false;
        return true;
    }

    if (isSame(name, "gzip") || isSame(name, "x-gzip"))
        coding = Coding.gzip;
    else if (isSame(name, "br"))
        coding = Coding.br;
    else if (isSame(name, "zstd"))
        coding = Coding.zstd;
    else
        return false;
    return isAvailable(coding);
}

/// The most memory that a decoder takes, in bytes. It has to hold the largest window that a
/// peer may use: 32 KiB for gzip, 8 MiB for zstd (RFC 9659) and 16 MiB for brotli.
size_t memoryLimit(Coding coding) @safe pure nothrow @nogc
    => (coding == Coding.br ? 17 : 9) * 1024 * 1024;

/// Why data cannot be decoded.
enum DecodeError : ubyte
{
    none,        ///
    corrupt,     /// it breaks its format, or a checksum does not match
    trailing,    /// something follows the end
    window,      /// it asks for a larger window than $(LREF memoryLimit) allows
    outOfMemory, /// the source of memory refused
    unavailable, /// this build has no decoder for the coding
}

/// ditto, as a sentence; null for none
string describe(DecodeError error) @safe pure nothrow @nogc
{
    final switch (error)
    {
        case DecodeError.none:
            return null;
        case DecodeError.corrupt:
            return "the coded data is corrupt";
        case DecodeError.trailing:
            return "something follows the end of the coded data";
        case DecodeError.window:
            return "the coded data needs more memory than a decoder may use";
        case DecodeError.outOfMemory:
            return "no memory to decode with";
        case DecodeError.unavailable:
            return "this build cannot decode the coding";
    }
}

/// What one step did.
struct DecodeStep
{
    size_t consumed;   /// bytes of the input
    size_t produced;   /// bytes of the output
    DecodeError error; /// after an error every step returns the same one
    /// The data is complete here, if the input ends after what was consumed.
    bool isAtEnd;
    /// All that can be told from the input so far was written.
    bool needsInput;
}


/**
Decodes one piece of content. It takes its memory from the source that it was made with,
and has to end before that.
*/
struct Decoder
{
    /// What this build can decode, for `Accept-Encoding`.
    enum string accepted = availableCodings;

    private State* _state;

@safe nothrow @nogc:
    /// As the function of the same name.
    static string describe(DecodeError error) pure => .describe(error);

    @disable this(this);

    ~this()
    {
        close();
    }

    /// Prepares for content with this coding, and drops what was there.
    DecodeError open(Coding coding, MemorySource memory = MemorySource.init) @trusted
    {
        import core.lifetime : emplace;

        close();
        if (!isAvailable(coding))
            return DecodeError.unavailable;
        auto block = memory(null, State.sizeof);
        if (block is null)
            return DecodeError.outOfMemory;
        _state = emplace(cast(State*) block, memory, coding);
        if (_state.start())
            return DecodeError.none;
        close();
        return DecodeError.outOfMemory;
    }

    /// ditto, by name. False if the name is none that this build can decode.
    bool open(scope const(char)[] name, MemorySource memory, out DecodeError error)
    {
        Coding coding;
        if (!codingOf(name, coding))
            return false;
        error = open(coding, memory);
        return true;
    }

    ///
    bool isOpen() const => _state !is null;

    /// Frees the memory.
    void close() @trusted
    {
        if (_state is null)
            return;
        auto memory = _state.memory;
        _state.stop();
        assert(_state.held == 0, "a library kept memory");
        memory(_state, 0);
        _state = null;
    }

    /**
    Decodes from `input` into `output`, until one of them is used up.

    gzip and zstd allow several pieces of coded data behind each other, which count as
    one.
    */
    DecodeStep decode(scope const(ubyte)[] input, scope ubyte[] output) @trusted
    in (isOpen && output.length != 0)
    {
        DecodeStep step;
        auto state = _state;
        if (state.error == DecodeError.none)
            final switch (state.coding)
            {
                case Coding.gzip:
                    state.gunzip(input, output, step);
                    break;
                case Coding.br:
                    version (ContentCodingBrotli)
                        state.unbrotli(input, output, step);
                    break;
                case Coding.zstd:
                    version (ContentCodingZstd)
                        state.unzstd(input, output, step);
                    break;
            }
        step.error = state.error;
        step.isAtEnd = state.isAtEnd && state.error == DecodeError.none;
        step.needsInput = step.produced < output.length;
        return step;
    }
}

/// The libraries know where this is, so that it has to stay there.
private struct State
{
    MemorySource memory;
    Coding coding;
    DecodeError error;
    bool isAtEnd;
    bool isTooMuch, isRefused; // what happened to a request for memory
    size_t held;
    union
    {
        z_stream gzip;
        version (ContentCodingBrotli) BrotliDecoderState* brotli;
        version (ContentCodingZstd) ZSTD_DCtx* zstd;
    }

    @disable this(this);

@system nothrow @nogc:
    this(MemorySource memory, Coding coding)
    {
        this.memory = memory;
        this.coding = coding;
    }

    // ── memory ──────────────────────────────────────────────────────────────

    // Keeps the size of a block in front of it, and what follows aligned.
    private enum size_t header = 16;

    private extern (C) static void* allocate(void* opaque, size_t size)
    {
        auto self = cast(State*) opaque;
        if (size > memoryLimit(self.coding) - self.held)
        {
            self.isTooMuch = true;
            return null;
        }
        auto block = self.memory(null, header + size);
        if (block is null)
        {
            self.isRefused = true;
            return null;
        }
        *cast(size_t*) block = size;
        self.held += size;
        return block + header;
    }

    private extern (C) static void release(void* opaque, void* address)
    {
        if (address is null)
            return;
        auto self = cast(State*) opaque;
        auto block = address - header;
        self.held -= *cast(size_t*) block;
        self.memory(block, 0);
    }

    private extern (C) static void* allocateItems(void* opaque, uint items, uint size)
        => allocate(opaque, size_t(items) * size);

    private DecodeError failure()
        => isTooMuch ? DecodeError.window : isRefused ? DecodeError.outOfMemory : DecodeError.corrupt;

    // ── the libraries ───────────────────────────────────────────────────────

    bool start()
    {
        final switch (coding)
        {
            case Coding.gzip:
                gzip = z_stream.init;
                gzip.zalloc = cast(typeof(gzip.zalloc)) &allocateItems;
                gzip.zfree = cast(typeof(gzip.zfree)) &release;
                gzip.opaque = &this;
                enum gzipOnly = 16;
                return inflateInit2(&gzip, 15 + gzipOnly) == Z_OK;
            case Coding.br:
                version (ContentCodingBrotli)
                {
                    brotli = BrotliDecoderCreateInstance(&allocate, &release, &this);
                    return brotli !is null;
                }
                else
                    return false;
            case Coding.zstd:
                version (ContentCodingZstd)
                {
                    zstd = ZSTD_createDCtx_advanced(ZSTD_customMem(&allocate, &release, &this));
                    enum largestWindow = 23;
                    return zstd !is null
                        && !ZSTD_isError(ZSTD_DCtx_setParameter(zstd, ZSTD_d_windowLogMax, largestWindow));
                }
                else
                    return false;
        }
    }

    void stop()
    {
        final switch (coding)
        {
            case Coding.gzip:
                if (gzip.state !is null)
                    cast(void) inflateEnd(&gzip);
                break;
            case Coding.br:
                version (ContentCodingBrotli)
                    if (brotli !is null)
                        BrotliDecoderDestroyInstance(brotli);
                break;
            case Coding.zstd:
                version (ContentCodingZstd)
                    cast(void) ZSTD_freeDCtx(zstd);
                break;
        }
    }

    void gunzip(scope const(ubyte)[] input, scope ubyte[] output, ref DecodeStep step)
    {
        static uint part(size_t n) => n < uint.max ? cast(uint) n : uint.max;

        while (step.produced < output.length)
        {
            if (isAtEnd)
            {
                if (step.consumed == input.length)
                    return;
                // Another member, or something that is none.
                if (inflateReset(&gzip) != Z_OK)
                {
                    error = DecodeError.corrupt;
                    return;
                }
                isAtEnd = false;
                isFurther = true;
            }
            const given = part(input.length - step.consumed), room = part(output.length - step.produced);
            gzip.next_in = cast(ubyte*) input.ptr + step.consumed;
            gzip.avail_in = given;
            gzip.next_out = output.ptr + step.produced;
            gzip.avail_out = room;
            const result = inflate(&gzip, Z_NO_FLUSH);
            step.consumed += given - gzip.avail_in;
            step.produced += room - gzip.avail_out;
            if (result == Z_STREAM_END)
                isAtEnd = true;
            else if (result == Z_BUF_ERROR || result == Z_OK && gzip.avail_in == 0 && gzip.avail_out != 0)
                return; // it has nothing to go on with
            else if (result != Z_OK)
            {
                error = result == Z_MEM_ERROR ? failure : isFurther && gzip.total_out == 0
                    ? DecodeError.trailing : DecodeError.corrupt;
                return;
            }
        }
    }

    bool isFurther; // not the first member or frame

    version (ContentCodingBrotli)
    void unbrotli(scope const(ubyte)[] input, scope ubyte[] output, ref DecodeStep step)
    {
        if (!hasBegun && input.length)
        {
            hasBegun = true;
            // The largest window fits only if it does not grow into its size by copying.
            if (windowBits(input[0]) == 24)
                cast(void) BrotliDecoderSetParameter(brotli,
                    BROTLI_DECODER_PARAM_DISABLE_RING_BUFFER_REALLOCATION, 1);
        }
        size_t given = input.length, room = output.length;
        const(ubyte)* from = input.ptr;
        ubyte* to = output.ptr;
        if (!isAtEnd)
        {
            const result = BrotliDecoderDecompressStream(brotli, &given, &from, &room, &to, null);
            if (result == BROTLI_DECODER_RESULT_ERROR)
                error = failure;
            isAtEnd = result == BROTLI_DECODER_RESULT_SUCCESS;
        }
        step.consumed = input.length - given;
        step.produced = output.length - room;
        if (isAtEnd && given != 0)
            error = DecodeError.trailing;
    }

    bool hasBegun;

    version (ContentCodingZstd)
    void unzstd(scope const(ubyte)[] input, scope ubyte[] output, ref DecodeStep step)
    {
        auto from = ZSTD_inBuffer(input.ptr, input.length), to = ZSTD_outBuffer(output.ptr, output.length);
        while (to.pos < to.size && !(from.pos == from.size && isAtEnd))
        {
            if (isAtEnd)
                frameStart = written + to.pos;
            isFurther |= isAtEnd;
            const before = from.pos + to.pos;
            const result = ZSTD_decompressStream(zstd, &to, &from);
            if (ZSTD_isError(result))
            {
                const code = ZSTD_getErrorCode(result);
                error = code == ZSTD_error_frameParameter_windowTooLarge ? DecodeError.window
                    : code == ZSTD_error_memory_allocation ? failure
                    : isFurther && written + to.pos == frameStart ? DecodeError.trailing : DecodeError.corrupt;
                break;
            }
            isAtEnd = result == 0;
            if (from.pos + to.pos == before)
                break;
        }
        step.consumed = from.pos;
        step.produced = to.pos;
        written += to.pos;
    }

    ulong written, frameStart;
}

/// RFC 7932 §9.1: the size of the window, as a power of two, from the first byte. 0 for
/// one that the format reserves.
private uint windowBits(ubyte first) @safe pure nothrow @nogc
{
    if ((first & 1) == 0)
        return 16;
    const high = first >> 1 & 7, low = first >> 4 & 7;
    if (high != 0)
        return 17 + high;
    return low == 0 ? 17 : low == 1 ? 0 : 8 + low;
}

@("decoder.windowBits")
@safe pure nothrow @nogc unittest
{
    assert(windowBits(0x00) == 16 && windowBits(0x01) == 17 && windowBits(0x0f) == 24 && windowBits(0x0d) == 23);
    assert(windowBits(0x21) == 10 && windowBits(0x71) == 15 && windowBits(0x11) == 0);
}

@("decoder.codingOf")
@safe pure nothrow @nogc unittest
{
    Coding coding;
    assert(codingOf("gzip", coding) && coding == Coding.gzip && codingOf("X-GZip", coding));
    assert(codingOf("BR", coding) == isAvailable(Coding.br));
    assert(codingOf("zstd", coding) == isAvailable(Coding.zstd));
    foreach (name; ["", "deflate", "compress", "identity", "gzi", "gzip ", "dcb"])
        assert(!codingOf(name, coding));
}
