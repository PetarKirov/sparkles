// Declarations of OpenSSL's libssl and libcrypto, or AWS-LC's, for D
// (docs/guidelines/importc-c-libraries.md). The `stls_*` functions are the
// macros and the differences between the two libraries; `bridge.c` holds their
// bodies, so that importing this file emits no code.

// glibc's fortified inline wrappers use GCC builtins that ImportC does not
// implement, and the Nix compiler wrapper defines _FORTIFY_SOURCE.
#undef _FORTIFY_SOURCE

// System types stay outside the attribute scope, so that another ImportC unit
// sees the same declarations.
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

// On Windows OpenSSL's header for `struct timeval` takes it from <winsock2.h>,
// and with it all of <windows.h>, whose inline functions ImportC cannot
// compile. Nothing else of those headers is needed.
#if defined(_WIN32) && !defined(OPENSSL_E_OSTIME_H)
#define OPENSSL_E_OSTIME_H
struct timeval { long tv_sec; long tv_usec; };
#endif

#pragma attribute(push, nogc, nothrow)

#include <openssl/bio.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>

#ifdef OPENSSL_IS_AWSLC
enum { stls_is_awslc = 1, stls_want_verdict = SSL_ERROR_WANT_CERTIFICATE_VERIFY };
#else
enum { stls_is_awslc = 0, stls_want_verdict = SSL_ERROR_WANT_RETRY_VERIFY };
#endif

// ── contexts ────────────────────────────────────────────────────────────────

SSL_CTX *stls_ctx_new(int client);
int stls_ctx_set_chain(SSL_CTX *c, X509 *leaf, EVP_PKEY *key, STACK_OF(X509) *rest);
void stls_ctx_on_server_name(SSL_CTX *c, int (*callback)(SSL *, int *, void *), void *arg);
void stls_ctx_on_session(SSL_CTX *c, int (*callback)(SSL *, SSL_SESSION *));

// A verdict that comes from outside: `decide` returns 1 to accept, 0 to refuse
// (and sets `*alert`), or -1 to pause the handshake, which then reports
// `stls_want_verdict` until it is called again.
typedef int (*stls_decide)(SSL *s, int *alert);
void stls_ctx_set_decider(SSL_CTX *c, stls_decide decide);

// ── connections ─────────────────────────────────────────────────────────────

int stls_set_server_name(SSL *s, const char *host);
void stls_bio_retry(BIO *b, int read);
void stls_bio_no_retry(BIO *b);

// The peer's chain as it was sent, leaf first. `stls_chain_der` returns the
// length of certificate `i`, 0 when there is none, and copies it if it fits.
int stls_chain_length(SSL *s);
size_t stls_chain_der(SSL *s, int i, unsigned char *into, size_t room);
// 1 if the peer's certificate is for `name`, an address when `is_address`.
int stls_peer_matches(SSL *s, const char *name, size_t length, int is_address);

// The time at which certificates have to be valid, in seconds since 1970.
void stls_set_time(SSL *s, int64_t at);

int stls_error_library(unsigned long e);
int stls_error_reason(unsigned long e);
const char *stls_error_text(unsigned long e);

// ── certificates ────────────────────────────────────────────────────────────

int stls_is_address(const char *text);
// Adds the certificates in a PEM text to `store` and returns how many. `*bad`
// counts those that could not be read.
int stls_store_add_pem(X509_STORE *store, const char *pem, size_t length, int *bad);
// The same from a file; -1 when it cannot be opened.
int stls_store_add_file(X509_STORE *store, const char *path, int *bad);
int stls_store_add_der(X509_STORE *store, const unsigned char *der, size_t length);
// The certificates of a PEM text: the first, and the others in `*rest`. Null if
// there is none, or one that cannot be read.
X509 *stls_read_chain(const char *pem, size_t length, STACK_OF(X509) **rest);
EVP_PKEY *stls_read_key(const char *pem, size_t length);
void stls_free_chain(STACK_OF(X509) *chain);

// ── for tests ───────────────────────────────────────────────────────────────

typedef struct {
    const char *common_name;
    const char *alternative_names; // as in openssl.cnf, or null
    int64_t from, until;           // seconds since 1970
    int serial;
    int is_authority;
    const char *usages;            // as in openssl.cnf, or null
} stls_certificate;
EVP_PKEY *stls_new_key(void);
X509 *stls_issue(const stls_certificate *what, EVP_PKEY *key, X509 *issuer, EVP_PKEY *issuer_key);
// PEM of a certificate or a private key; returns its length, or 0 if it does not fit.
size_t stls_write_pem(X509 *certificate, EVP_PKEY *key, char *into, size_t room);
int stls_set_versions(SSL *s, int lowest, int highest);
void stls_allow_renegotiation(SSL *s);
X509 *stls_peer_certificate(SSL *s); // owned by the caller

#pragma attribute(pop)
