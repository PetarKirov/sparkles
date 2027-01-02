/// What one connection can make a client hold (HX13 of `docs/specs/http/SPEC.md`).
module sparkles.http.connection_memory;

import sparkles.http.chain : Visited;
import sparkles.http.config : mostRedirects;
import sparkles.http.fields : Fields;
import sparkles.http.limits : ClientLimits;
import sparkles.http.loop_memory : LoopMemory;

/// More than a client takes for a connection, its exchange and its origin, whatever they
/// receive. A network of the program's own can need more.
package enum size_t fixedBytes = 8 * 1024;

/**
The largest amount of memory, in bytes, that one HTTP/1.1 connection of a client with
these limits can make this library take from the source of the client, whatever the
server sends. This includes blocks that the client keeps for the next connection.

It does not include the TLS library, the stacks of fibers, what the program allocates
itself, fields of the program that are too large for a request, or a decoder.
*/
size_t maxConnectionMemory(ClientLimits limits) @safe pure nothrow @nogc
{
    alias grown = LoopMemory.bytesOfGrowing, single = LoopMemory.bytesOf;
    enum chunkLine = 32;

    size_t head = limits.headBytes, fields = limits.headFields * Fields.bytesPerEntry;
    return fixedBytes
        + grown(head) + grown(fields) // the head of a response
        + grown(limits.trailerBytes) + grown(limits.trailerFields * Fields.bytesPerEntry)
        + single(limits.receiveBuffer)
        + grown(head) + grown(fields) // the fields that the client adds or keeps
        + single(head) + single(head + chunkLine) // a request, and the start of its body
        // The URLs of a request and of the next one, and a reference between them.
        + 2 * single(head) + single(2 * head + chunkLine + 256)
        + grown(requestsOfChain * Visited.sizeof);
}

private enum size_t requestsOfChain = mostRedirects + 1;

/// HX13: for the defaults the sum made by hand.
@("connection_memory.defaults")
@safe pure nothrow @nogc unittest
{
    static assert(Fields.bytesPerEntry == 20);
    enum kib = 1024, header = 16;
    // 64, 128 … 64 KiB: 11 blocks. Entries: 256 * 20 is 5 KiB, to 8 KiB in 8 blocks.
    enum head = 128 * kib - 64 + 11 * header + 16 * kib - 64 + 8 * header;
    // 8 KiB, and 32 * 20 bytes in up to 1 KiB.
    enum trailers = 16 * kib - 64 + 8 * header + 2 * kib - 64 + 5 * header;
    enum received = 32 * kib + header;
    enum request = head + 64 * kib + header + 128 * kib + header;
    enum urls = 2 * (64 * kib + header) + 256 * kib + header;
    // 51 times 16 bytes, in 1 KiB.
    enum chain = 2 * kib - 64 + 5 * header;
    static assert(maxConnectionMemory(ClientLimits.init)
        == 8 * kib + head + trailers + received + request + urls + chain);
}

/// It grows with every limit that it depends on.
@("connection_memory.limits")
@safe pure nothrow @nogc unittest
{
    static size_t with_(string name)(uint factor)
    {
        ClientLimits limits;
        __traits(getMember, limits, name) *= factor;
        return maxConnectionMemory(limits);
    }

    static foreach (name; ["headBytes", "headFields", "trailerBytes", "trailerFields", "receiveBuffer"])
        assert(with_!name(1) < with_!name(4) && with_!name(4) < with_!name(64));
}
