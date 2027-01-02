/**
The few functions of the C libraries that decoding needs, with the numbers that their
interfaces keep stable. They are declared here so that building needs no headers. zlib's
are `etc.c.zlib` of Phobos.
*/
module sparkles.content_coding.c;

package extern (C) @system nothrow @nogc:

version (ContentCodingBrotli)
{
    // brotli/decode.h of brotli 1.
    struct BrotliDecoderState;

    alias BrotliAlloc = void* function(void* opaque, size_t size);
    alias BrotliFree = void function(void* opaque, void* address);

    enum uint BROTLI_DECODER_PARAM_DISABLE_RING_BUFFER_REALLOCATION = 0;
    enum int BROTLI_DECODER_RESULT_ERROR = 0;
    enum int BROTLI_DECODER_RESULT_SUCCESS = 1;

    BrotliDecoderState* BrotliDecoderCreateInstance(BrotliAlloc, BrotliFree, void* opaque);
    void BrotliDecoderDestroyInstance(BrotliDecoderState*);
    int BrotliDecoderSetParameter(BrotliDecoderState*, uint parameter, uint value);
    int BrotliDecoderDecompressStream(BrotliDecoderState*, size_t* availableIn, const(ubyte)** nextIn,
        size_t* availableOut, ubyte** nextOut, size_t* totalOut);
}

version (ContentCodingZstd)
{
    // zstd.h and zstd_errors.h of Zstandard 1.
    struct ZSTD_DCtx;

    struct ZSTD_customMem
    {
        void* function(void* opaque, size_t size) nothrow @nogc customAlloc;
        void function(void* opaque, void* address) nothrow @nogc customFree;
        void* opaque;
    }

    struct ZSTD_inBuffer
    {
        const(void)* src;
        size_t size, pos;
    }

    struct ZSTD_outBuffer
    {
        void* dst;
        size_t size, pos;
    }

    enum int ZSTD_d_windowLogMax = 100;
    enum int ZSTD_error_frameParameter_windowTooLarge = 16;
    enum int ZSTD_error_memory_allocation = 64;

    ZSTD_DCtx* ZSTD_createDCtx_advanced(ZSTD_customMem);
    size_t ZSTD_freeDCtx(ZSTD_DCtx*);
    size_t ZSTD_DCtx_setParameter(ZSTD_DCtx*, int parameter, int value);
    size_t ZSTD_decompressStream(ZSTD_DCtx*, ZSTD_outBuffer*, ZSTD_inBuffer*);
    uint ZSTD_isError(size_t code);
    int ZSTD_getErrorCode(size_t code);
}
