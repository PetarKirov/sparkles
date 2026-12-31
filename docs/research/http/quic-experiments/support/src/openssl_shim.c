// The ImportC shim of the QUIC feasibility programs (docs/research/http/quic.md):
// the TLS programs' shim, included whole because two ImportC units over
// <openssl/ssl.h> would define its inline functions twice, plus
//
//  - the declarations of each library's TLS-for-QUIC interface, and
//  - a packet protection interface that is the same for both libraries.
//
// It has the same module name as the file it includes, so that the modules
// borrowed from tls-experiments/support compile against it.

#include "../../../tls-experiments/support/src/openssl_shim.c"

#include <stdlib.h>

#pragma attribute(push, nogc, nothrow)

// Suites by the low half of their TLS number: 0x1301, 0x1302, 0x1303.
enum { qx_aes128 = 0x1301, qx_aes256 = 0x1302, qx_chacha = 0x1303 };

#ifdef OPENSSL_IS_AWSLC
#include <openssl/aead.h>
#include <openssl/aes.h>
#include <openssl/chacha.h>
#include <openssl/mem.h>

enum { qx_openssl = 0 };

// What D cannot spell, or what has another name in OpenSSL.
int qx_early_accepted(const SSL *s) { return SSL_early_data_accepted(s); }
const SSL_CIPHER *qx_early_cipher(SSL *s) { return SSL_get_current_cipher(s); }

void *qx_aead_new(int suite, const uint8_t *key, int encrypt) {
    const EVP_AEAD *a = suite == qx_chacha ? EVP_aead_chacha20_poly1305()
        : suite == qx_aes256 ? EVP_aead_aes_256_gcm() : EVP_aead_aes_128_gcm();
    return EVP_AEAD_CTX_new(a, key, EVP_AEAD_key_length(a), 16);
}
void qx_aead_free(void *c) { EVP_AEAD_CTX_free((EVP_AEAD_CTX *)c); }
int qx_seal(void *c, uint8_t *out, const uint8_t *nonce, const uint8_t *aad, size_t aad_len,
    const uint8_t *in, size_t n) {
    size_t wrote;
    return EVP_AEAD_CTX_seal((EVP_AEAD_CTX *)c, out, &wrote, n + 16, nonce, 12, in, n, aad, aad_len);
}
int qx_open(void *c, uint8_t *out, const uint8_t *nonce, const uint8_t *aad, size_t aad_len,
    const uint8_t *in, size_t n) {
    size_t wrote;
    return EVP_AEAD_CTX_open((EVP_AEAD_CTX *)c, out, &wrote, n, nonce, 12, in, n + 16, aad, aad_len);
}

typedef struct { int chacha; uint8_t raw[32]; AES_KEY aes; } qx_hp;
void *qx_hp_new(int suite, const uint8_t *key) {
    qx_hp *h = (qx_hp *)OPENSSL_malloc(sizeof(qx_hp));
    if (!h) return NULL;
    h->chacha = suite == qx_chacha;
    if (h->chacha) for (int i = 0; i < 32; i++) h->raw[i] = key[i];
    else AES_set_encrypt_key(key, suite == qx_aes256 ? 256 : 128, &h->aes);
    return h;
}
void qx_hp_free(void *h) { OPENSSL_free(h); }
// Writes 16 bytes of mask per 16-byte sample; a packet uses the first five.
int qx_hp_mask(void *hp, uint8_t *out, const uint8_t *samples, size_t count) {
    qx_hp *h = (qx_hp *)hp;
    static const uint8_t zero[16];
    for (size_t i = 0; i < count; i++) {
        const uint8_t *s = samples + 16 * i;
        if (h->chacha) {
            uint32_t counter = s[0] | s[1] << 8 | s[2] << 16 | (uint32_t)s[3] << 24;
            CRYPTO_chacha_20(out + 16 * i, zero, 16, h->raw, s + 4, counter);
        } else {
            AES_encrypt(s, out + 16 * i, &h->aes);
        }
    }
    return 1;
}
#else
#include <openssl/core_dispatch.h>
#include <openssl/quic.h>

enum { qx_openssl = 1 };

int qx_early_accepted(const SSL *s) { return SSL_get_early_data_status(s) == SSL_EARLY_DATA_ACCEPTED; }
// yield_secret names no cipher suite. Before the ServerHello, the client's 0-RTT
// secret belongs to the suite of the ticket.
const SSL_CIPHER *qx_early_cipher(SSL *s) {
    const SSL_CIPHER *c = SSL_get_current_cipher(s);
    return c ? c : SSL_SESSION_get0_cipher(SSL_get0_session(s));
}
BIO_ADDR *qx_our_address(void) {
    static const uint8_t loopback[4] = {127, 0, 0, 1};
    BIO_ADDR *a = BIO_ADDR_new();
    return BIO_ADDR_rawmake(a, 2, loopback, 4, 0x1111) ? a : NULL;
}

// A pair of datagram queues in memory. Both ends carry addresses, which a QUIC
// listener insists on; the addresses themselves are made up. `theirs_at` is the
// address of the far end.
int qx_dgram_pair(BIO **ours, BIO **theirs, BIO_ADDR **theirs_at) {
    uint32_t caps = BIO_DGRAM_CAP_HANDLES_DST_ADDR | BIO_DGRAM_CAP_HANDLES_SRC_ADDR
        | BIO_DGRAM_CAP_PROVIDES_SRC_ADDR | BIO_DGRAM_CAP_PROVIDES_DST_ADDR;
    static const uint8_t loopback[4] = {127, 0, 0, 1};
    BIO_ADDR *a = BIO_ADDR_new(), *b = BIO_ADDR_new();
    *theirs_at = BIO_ADDR_new();
    return BIO_new_bio_dgram_pair(ours, 1 << 16, theirs, 1 << 16)
        && BIO_dgram_set_caps(*ours, caps) && BIO_dgram_set_caps(*theirs, caps)
        && BIO_ADDR_rawmake(a, 2 /* AF_INET */, loopback, 4, 0x1111)
        && BIO_ADDR_rawmake(b, 2, loopback, 4, 0x2222)
        && BIO_ADDR_rawmake(*theirs_at, 2, loopback, 4, 0x2222)
        && BIO_dgram_set0_local_addr(*ours, a) && BIO_dgram_set0_local_addr(*theirs, b);
}
int qx_dgram_send(BIO *b, uint8_t *data, size_t n, BIO_ADDR *peer) {
    BIO_MSG m = {data, n, peer, NULL, 0};
    size_t done = 0;
    return BIO_sendmmsg(b, &m, sizeof(m), 1, 0, &done) && done == 1;
}
size_t qx_dgram_receive(BIO *b, uint8_t *data, size_t room) {
    BIO_MSG m = {data, room, NULL, NULL, 0};
    size_t done = 0;
    return BIO_recvmmsg(b, &m, sizeof(m), 1, 0, &done) && done == 1 ? m.data_len : 0;
}

// One context per key and direction. The key schedule is set here; a packet
// only replaces the nonce.
void *qx_aead_new(int suite, const uint8_t *key, int encrypt) {
    const EVP_CIPHER *a = suite == qx_chacha ? EVP_chacha20_poly1305()
        : suite == qx_aes256 ? EVP_aes_256_gcm() : EVP_aes_128_gcm();
    EVP_CIPHER_CTX *c = EVP_CIPHER_CTX_new();
    if (!c || !EVP_CipherInit_ex2(c, a, key, NULL, encrypt, NULL)) return NULL;
    return c;
}
void qx_aead_free(void *c) { EVP_CIPHER_CTX_free((EVP_CIPHER_CTX *)c); }
int qx_seal(void *ctx, uint8_t *out, const uint8_t *nonce, const uint8_t *aad, size_t aad_len,
    const uint8_t *in, size_t n) {
    EVP_CIPHER_CTX *c = (EVP_CIPHER_CTX *)ctx;
    int len;
    return EVP_EncryptInit_ex2(c, NULL, NULL, nonce, NULL)
        && EVP_EncryptUpdate(c, NULL, &len, aad, (int)aad_len)
        && EVP_EncryptUpdate(c, out, &len, in, (int)n)
        && EVP_EncryptFinal_ex(c, out + n, &len)
        && EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_AEAD_GET_TAG, 16, out + n);
}
int qx_open(void *ctx, uint8_t *out, const uint8_t *nonce, const uint8_t *aad, size_t aad_len,
    const uint8_t *in, size_t n) {
    EVP_CIPHER_CTX *c = (EVP_CIPHER_CTX *)ctx;
    int len;
    return EVP_DecryptInit_ex2(c, NULL, NULL, nonce, NULL)
        && EVP_DecryptUpdate(c, NULL, &len, aad, (int)aad_len)
        && EVP_DecryptUpdate(c, out, &len, in, (int)n)
        && EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_AEAD_SET_TAG, 16, (void *)(in + n))
        && EVP_DecryptFinal_ex(c, out + n, &len) > 0;
}

typedef struct { int chacha; EVP_CIPHER_CTX *ctx; } qx_hp;
void *qx_hp_new(int suite, const uint8_t *key) {
    qx_hp *h = (qx_hp *)OPENSSL_malloc(sizeof(qx_hp));
    if (!h) return NULL;
    h->chacha = suite == qx_chacha;
    h->ctx = EVP_CIPHER_CTX_new();
    const EVP_CIPHER *a = h->chacha ? EVP_chacha20() : suite == qx_aes256 ? EVP_aes_256_ecb() : EVP_aes_128_ecb();
    if (!h->ctx || !EVP_EncryptInit_ex2(h->ctx, a, key, NULL, NULL)) return NULL;
    EVP_CIPHER_CTX_set_padding(h->ctx, 0);
    return h;
}
void qx_hp_free(void *hp) {
    qx_hp *h = (qx_hp *)hp;
    if (h) EVP_CIPHER_CTX_free(h->ctx);
    OPENSSL_free(h);
}
int qx_hp_mask(void *hp, uint8_t *out, const uint8_t *samples, size_t count) {
    qx_hp *h = (qx_hp *)hp;
    static const uint8_t zero[16];
    int len;
    if (!h->chacha) // independent blocks: any number of samples in one call
        return EVP_EncryptUpdate(h->ctx, out, &len, samples, (int)(16 * count));
    for (size_t i = 0; i < count; i++)
        if (!EVP_EncryptInit_ex2(h->ctx, NULL, NULL, samples + 16 * i, NULL)
            || !EVP_EncryptUpdate(h->ctx, out + 16 * i, &len, zero, 16)) return 0;
    return 1;
}
#endif

int qx_hmac(int sha384, const uint8_t *key, size_t key_len, const uint8_t *data, size_t n, uint8_t *out) {
    unsigned len;
    return HMAC(sha384 ? EVP_sha384() : EVP_sha256(), key, (int)key_len, data, n, out, &len) != NULL;
}

#pragma attribute(pop)
