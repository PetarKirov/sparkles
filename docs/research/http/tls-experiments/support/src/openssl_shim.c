// ImportC shim over OpenSSL's libssl/libcrypto for the TLS feasibility programs
// (docs/research/http/tls.md). Conventions: docs/guidelines/importc-c-libraries.md.
//
// The `sk_*`/`SSL_CTX_set_*` conveniences are function-like macros over the
// generic `*_ctrl` entry points; ImportC does not import function-like macros,
// so the few these programs need are wrapped below as real functions.

// glibc's fortified inline wrappers use GCC builtins ImportC does not implement,
// and the Nix compiler wrapper defines _FORTIFY_SOURCE on the command line.
#undef _FORTIFY_SOURCE

// System types stay outside the attribute scope, so that another ImportC unit
// sees the same declarations.
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#pragma attribute(push, nogc, nothrow)

#include <openssl/bio.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>

// The programs are written for OpenSSL. What differs in AWS-LC is bridged
// here, so that the same handshakes can be measured on it.
#ifdef OPENSSL_IS_AWSLC
#include <openssl/ec_key.h>
#include <openssl/nid.h>
enum { tx_openssl = 0 };
SSL_CTX *tx_ctx_new(void *lib, const SSL_METHOD *m) { return SSL_CTX_new(m); }
EVP_PKEY *tx_gen_p256(void) {
    EC_KEY *ec = EC_KEY_new_by_curve_name(NID_X9_62_prime256v1);
    EVP_PKEY *key = EVP_PKEY_new();
    EC_KEY_generate_key(ec);
    EVP_PKEY_assign_EC_KEY(key, ec);
    return key;
}
const char *tx_group_name(SSL *s) { return SSL_get_group_name(SSL_get_group_id(s)); }
int tx_is_eof(unsigned long e) { return 0; } // it reports this as SSL_ERROR_SYSCALL
#else
enum { tx_openssl = 1 };
SSL_CTX *tx_ctx_new(void *lib, const SSL_METHOD *m) { return SSL_CTX_new_ex((OSSL_LIB_CTX *)lib, NULL, m); }
EVP_PKEY *tx_gen_p256(void) { return EVP_PKEY_Q_keygen(NULL, NULL, "EC", "P-256"); }
const char *tx_group_name(SSL *s) { return SSL_get0_group_name(s); }
int tx_is_eof(unsigned long e) {
    return ERR_GET_LIB(e) == ERR_LIB_SSL && ERR_GET_REASON(e) == SSL_R_UNEXPECTED_EOF_WHILE_READING;
}
#endif

// A verdict that comes from outside: `decide` returns 1 to accept, 0 to refuse
// (and sets `*alert`), or -1 to pause the handshake, which then reports
// `tx_want_verdict` until it is called again.
typedef int (*tx_decide)(SSL *s, int *alert);
#ifdef OPENSSL_IS_AWSLC
enum { tx_want_verdict = SSL_ERROR_WANT_CERTIFICATE_VERIFY };
static tx_decide tx_decider;
static enum ssl_verify_result_t tx_custom_verify(SSL *s, uint8_t *out_alert) {
    int alert = SSL_AD_CERTIFICATE_UNKNOWN;
    int said = tx_decider(s, &alert);
    *out_alert = (uint8_t)alert;
    return said < 0 ? ssl_verify_retry : said ? ssl_verify_ok : ssl_verify_invalid;
}
void tx_ctx_set_decider(SSL_CTX *c, tx_decide decide) {
    tx_decider = decide;
    SSL_CTX_set_custom_verify(c, SSL_VERIFY_PEER, tx_custom_verify);
}
#else
enum { tx_want_verdict = SSL_ERROR_WANT_RETRY_VERIFY };
static int tx_verify_alert(int alert) { // OpenSSL derives the alert from an X509 error
    switch (alert) {
    case SSL_AD_CERTIFICATE_EXPIRED: return X509_V_ERR_CERT_HAS_EXPIRED;
    case SSL_AD_UNKNOWN_CA: return X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY;
    case SSL_AD_BAD_CERTIFICATE: return X509_V_ERR_HOSTNAME_MISMATCH;
    case SSL_AD_CERTIFICATE_REVOKED: return X509_V_ERR_CERT_REVOKED;
    default: return X509_V_ERR_UNHANDLED_CRITICAL_EXTENSION; // no alert of its own: certificate_unknown
    }
}
static int tx_cert_verify(X509_STORE_CTX *c, void *decide) {
    SSL *s = X509_STORE_CTX_get_ex_data(c, SSL_get_ex_data_X509_STORE_CTX_idx());
    int alert = SSL_AD_CERTIFICATE_UNKNOWN;
    int said = ((tx_decide)decide)(s, &alert);
    if (said < 0) return SSL_set_retry_verify(s); // it pauses only if this returns 1
    X509_STORE_CTX_set_error(c, said ? X509_V_OK : tx_verify_alert(alert));
    return said;
}
void tx_ctx_set_decider(SSL_CTX *c, tx_decide decide) {
    SSL_CTX_set_verify(c, SSL_VERIFY_PEER, NULL);
    SSL_CTX_set_cert_verify_callback(c, tx_cert_verify, (void *)decide);
}
#endif
// The peer's chain as it was sent, leaf first: how many, and one of them as DER,
// copied into `into` when it has room. Returns the length, 0 when there is none.
int tx_chain_length(SSL *s) {
    STACK_OF(X509) *chain = SSL_get_peer_cert_chain(s);
    return chain ? (int)sk_X509_num(chain) : 0;
}
int tx_chain_der(SSL *s, int i, unsigned char *into, int room) {
    X509 *x = sk_X509_value(SSL_get_peer_cert_chain(s), i);
    int n = x ? i2d_X509(x, NULL) : 0;
    if (n <= 0 || n > room) return n;
    return i2d_X509(x, &into);
}

int tx_set_sni(SSL *s, const char *host) { return (int)SSL_set_tlsext_host_name(s, host); }
int tx_is_ip(const char *host) {
    ASN1_OCTET_STRING *ip = a2i_IPADDRESS(host);
    ASN1_OCTET_STRING_free(ip);
    return ip != NULL;
}
int tx_ctx_set_groups(SSL_CTX *c, const char *list) { return (int)SSL_CTX_set1_groups_list(c, list); }
int tx_ctx_set_min_version(SSL_CTX *c, int v) { return (int)SSL_CTX_set_min_proto_version(c, v); }
int tx_ctx_set_max_version(SSL_CTX *c, int v) { return (int)SSL_CTX_set_max_proto_version(c, v); }
long tx_ctx_set_mode(SSL_CTX *c, long m) { return SSL_CTX_set_mode(c, m); }
long tx_ctx_set_session_cache_mode(SSL_CTX *c, long m) { return SSL_CTX_set_session_cache_mode(c, m); }
void tx_bio_set_retry_read(BIO *b) {
    BIO_clear_flags(b, BIO_FLAGS_RWS | BIO_FLAGS_SHOULD_RETRY);
    BIO_set_flags(b, BIO_FLAGS_READ | BIO_FLAGS_SHOULD_RETRY);
}
void tx_bio_set_retry_write(BIO *b) {
    BIO_clear_flags(b, BIO_FLAGS_RWS | BIO_FLAGS_SHOULD_RETRY);
    BIO_set_flags(b, BIO_FLAGS_WRITE | BIO_FLAGS_SHOULD_RETRY);
}
void tx_bio_clear_retry(BIO *b) { BIO_clear_flags(b, BIO_FLAGS_RWS | BIO_FLAGS_SHOULD_RETRY); }
size_t tx_bio_pending(BIO *b) { return (size_t)BIO_ctrl(b, BIO_CTRL_PENDING, 0, NULL); }
int tx_err_reason(unsigned long e) { return ERR_GET_REASON(e); }

// Issues an end-entity or CA certificate, in memory, valid for one hour either side of now.
X509 *tx_issue(EVP_PKEY *subject_key, const char *cn, const char *san, X509 *issuer, EVP_PKEY *issuer_key,
    int is_ca, long serial) {
    X509 *x = X509_new();
    X509_NAME *name = X509_NAME_new();
    X509V3_CTX v3;
    int ok = x && name;
    ok = ok && X509_set_version(x, 2) /* v3 */;
    ok = ok && ASN1_INTEGER_set(X509_get_serialNumber(x), serial);
    ok = ok && X509_gmtime_adj(X509_getm_notBefore(x), -3600);
    ok = ok && X509_gmtime_adj(X509_getm_notAfter(x), 3600);
    ok = ok && X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, (const unsigned char *)cn, -1, -1, 0);
    ok = ok && X509_set_subject_name(x, name);
    ok = ok && X509_set_issuer_name(x, issuer ? X509_get_subject_name(issuer) : name);
    ok = ok && X509_set_pubkey(x, subject_key);
    X509V3_set_ctx(&v3, issuer ? issuer : x, x, NULL, NULL, 0);
    struct { int nid; const char *value; } ext[4] = {
        {NID_basic_constraints, is_ca ? "critical,CA:TRUE" : "critical,CA:FALSE"},
        {NID_key_usage, is_ca ? "critical,keyCertSign,cRLSign" : "critical,digitalSignature"},
        {NID_subject_key_identifier, "hash"},
        {NID_subject_alt_name, san},
    };
    for (int i = 0; ok && i < 4; i++) {
        if (!ext[i].value) continue;
        X509_EXTENSION *e = X509V3_EXT_conf_nid(NULL, &v3, ext[i].nid, (char *)ext[i].value);
        ok = e && X509_add_ext(x, e, -1);
        X509_EXTENSION_free(e);
    }
    ok = ok && X509_sign(x, issuer_key ? issuer_key : subject_key, EVP_sha256());
    X509_NAME_free(name);
    if (ok) return x;
    X509_free(x);
    return NULL;
}

#pragma attribute(pop)
