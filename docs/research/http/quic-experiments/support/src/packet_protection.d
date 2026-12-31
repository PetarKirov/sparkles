/**
 * QUIC packet protection (RFC 9001, section 5) over libcrypto: key derivation,
 * the AEAD, header protection, and packet number coding (RFC 9000, appendix A).
 *
 * The caller owns every buffer; sealing and opening work in place. The only heap
 * memory is what libcrypto keeps per key.
 *
 * Shared by the programs in `docs/research/http/quic-experiments/`.
 */
module packet_protection;

import openssl_shim : qx_aead_free, qx_aead_new, qx_hmac, qx_hp_free, qx_hp_mask, qx_hp_new, qx_open, qx_seal;

@nogc nothrow:

/// A TLS 1.3 cipher suite, by its number.
enum Suite : ushort
{
    aes128 = 0x1301,
    aes256 = 0x1302,
    chacha = 0x1303,
}

size_t keyLength(Suite s) @safe pure => s == Suite.aes128 ? 16 : 32;
size_t hashLength(Suite s) @safe pure => s == Suite.aes256 ? 48 : 32;

enum size_t tagLength = 16, sampleLength = 16, ivLength = 12;

/// HKDF-Expand-Label for the lengths QUIC asks for. None exceeds one hash
/// output, so the expansion is a single HMAC over info and 0x01.
bool expandLabel(Suite suite, scope const(ubyte)[] secret, string label, scope ubyte[] into) @trusted
{
    ubyte[64] info = void;
    assert(into.length <= hashLength(suite) && label.length < 32);
    size_t n;
    info[n++] = 0;
    info[n++] = cast(ubyte) into.length;
    info[n++] = cast(ubyte)(6 + label.length);
    info[n .. n + 6] = cast(immutable(ubyte)[]) "tls13 ";
    n += 6;
    info[n .. n + label.length] = cast(immutable(ubyte)[]) label;
    n += label.length;
    info[n++] = 0; // no context
    info[n++] = 1; // the block counter of HKDF-Expand
    ubyte[48] block = void;
    if (!qx_hmac(suite == Suite.aes256, secret.ptr, secret.length, info.ptr, n, block.ptr))
        return false;
    into[] = block[0 .. into.length];
    return true;
}

/// The two secrets of the Initial space, derived from the client's first
/// destination connection ID.
bool initialSecrets(scope const(ubyte)[] dcid, out ubyte[32] client, out ubyte[32] server) @trusted
{
    static immutable ubyte[20] saltV1 = [
        0x38, 0x76, 0x2c, 0xf7, 0xf5, 0x59, 0x34, 0xb3, 0x4d, 0x17,
        0x9a, 0xe6, 0xa4, 0xc8, 0x0c, 0xad, 0xcc, 0xbb, 0x7f, 0x0a,
    ];
    ubyte[48] root = void;
    return qx_hmac(0, saltV1.ptr, saltV1.length, dcid.ptr, dcid.length, root.ptr)
        && expandLabel(Suite.aes128, root[0 .. 32], "client in", client[])
        && expandLabel(Suite.aes128, root[0 .. 32], "server in", server[]);
}

/// The key material of one direction at one level.
struct Material
{
@nogc nothrow:
    ubyte[32] key, hp;
    ubyte[ivLength] iv;

    static bool derive(Suite s, scope const(ubyte)[] secret, out Material m)
        => expandLabel(s, secret, "quic key", m.key[0 .. keyLength(s)])
        && expandLabel(s, secret, "quic iv", m.iv[])
        && expandLabel(s, secret, "quic hp", m.hp[0 .. keyLength(s)]);
}

/// Keys of one direction at one level, ready for packets.
struct PacketKeys
{
@nogc nothrow:
    private void* aead, hp;
    private ubyte[ivLength] iv;

    @disable this(this);

    bool ready() const => aead !is null;

    bool install(Suite suite, scope const(ubyte)[] secret, bool sealing)
    {
        Material m;
        release();
        if (!Material.derive(suite, secret, m))
            return false;
        iv = m.iv;
        aead = qx_aead_new(suite, m.key.ptr, sealing);
        hp = qx_hp_new(suite, m.hp.ptr);
        return aead !is null && hp !is null;
    }

    void release()
    {
        if (aead !is null)
            qx_aead_free(aead);
        if (hp !is null)
            qx_hp_free(hp);
        aead = hp = null;
    }

    private void nonce(ulong pn, out ubyte[ivLength] n) const
    {
        n = iv;
        foreach (i; 0 .. 8)
            n[ivLength - 1 - i] ^= cast(ubyte)(pn >> (8 * i));
    }

    /// Seals `packet` in place: `header` octets of header, payload, and room for
    /// the tag at the end. Header protection is a separate step.
    bool seal(scope ubyte[] packet, size_t header, ulong pn)
    {
        ubyte[ivLength] n = void;
        nonce(pn, n);
        return qx_seal(aead, packet.ptr + header, n.ptr, packet.ptr, header,
            packet.ptr + header, packet.length - header - tagLength) == 1;
    }

    /// Opens `packet` in place; false when it is not authentic.
    bool open(scope ubyte[] packet, size_t header, ulong pn)
    {
        ubyte[ivLength] n = void;
        nonce(pn, n);
        return qx_open(aead, packet.ptr + header, n.ptr, packet.ptr, header,
            packet.ptr + header, packet.length - header - tagLength) == 1;
    }

    /// Masks for `samples.length / 16` packets in one call.
    bool masks(scope const(ubyte)[] samples, scope ubyte[] into)
        => qx_hp_mask(hp, into.ptr, samples.ptr, samples.length / sampleLength) == 1;

    /// Applies header protection to a sealed packet whose number starts at `pnAt`.
    bool protect(scope ubyte[] packet, size_t pnAt)
    {
        ubyte[16] mask = void;
        if (!masks(packet[pnAt + 4 .. pnAt + 4 + sampleLength], mask[]))
            return false;
        const pnLength = (packet[0] & 3) + 1; // before the first octet is masked
        packet[0] ^= mask[0] & (packet[0] & 0x80 ? 0x0f : 0x1f);
        foreach (i; 0 .. pnLength)
            packet[pnAt + i] ^= mask[1 + i];
        return true;
    }

    /// Removes header protection. Returns the packet number's length, 0 on failure.
    size_t unprotect(scope ubyte[] packet, size_t pnAt)
    {
        ubyte[16] mask = void;
        if (packet.length < pnAt + 4 + sampleLength
            || !masks(packet[pnAt + 4 .. pnAt + 4 + sampleLength], mask[]))
            return 0;
        packet[0] ^= mask[0] & (packet[0] & 0x80 ? 0x0f : 0x1f);
        const pnLength = (packet[0] & 3) + 1;
        foreach (i; 0 .. pnLength)
            packet[pnAt + i] ^= mask[1 + i];
        return pnLength;
    }
}

/// Recovers a packet number from its last `bytes` octets (RFC 9000, A.3).
ulong decodePacketNumber(ulong expected, ulong truncated, size_t bytes) @safe pure
{
    const window = 1UL << (8 * bytes), half = window / 2, mask = window - 1;
    const candidate = (expected & ~mask) | truncated;
    if (candidate + half <= expected && candidate < (1UL << 62) - window)
        return candidate + window;
    if (candidate > expected + half && candidate >= window)
        return candidate - window;
    return candidate;
}
