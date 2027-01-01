// The bodies of the `stls_*` functions that `c.c` declares.
#include "c.c"

#pragma attribute(push, nogc, nothrow)

#ifdef OPENSSL_IS_AWSLC
#include <openssl/ec_key.h>
#include <openssl/nid.h>
#endif

// ── contexts ────────────────────────────────────────────────────────────────

SSL_CTX *stls_ctx_new(int client) {
    SSL_CTX *c = SSL_CTX_new(client ? TLS_client_method() : TLS_server_method());
    if (!c) return NULL;
    if (!SSL_CTX_set_min_proto_version(c, TLS1_2_VERSION)) {
        SSL_CTX_free(c);
        return NULL;
    }
    // A write may take part of the plaintext, and may be retried from another
    // address. An idle connection keeps no record buffers.
    SSL_CTX_set_mode(c, SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER
        | SSL_MODE_RELEASE_BUFFERS);
    SSL_CTX_set_options(c, SSL_OP_NO_RENEGOTIATION | SSL_OP_NO_COMPRESSION);
    // A server resumes from tickets and keeps nothing itself.
    SSL_CTX_set_session_cache_mode(c, SSL_SESS_CACHE_OFF);
    return c;
}

int stls_ctx_set_chain(SSL_CTX *c, X509 *leaf, EVP_PKEY *key, STACK_OF(X509) *rest) {
    return SSL_CTX_use_certificate(c, leaf) == 1 && SSL_CTX_use_PrivateKey(c, key) == 1
        && SSL_CTX_check_private_key(c) == 1 && (!rest || SSL_CTX_set1_chain(c, rest) == 1);
}

void stls_ctx_on_server_name(SSL_CTX *c, int (*callback)(SSL *, int *, void *), void *arg) {
    SSL_CTX_set_tlsext_servername_callback(c, callback);
    SSL_CTX_set_tlsext_servername_arg(c, arg);
}

void stls_ctx_on_session(SSL_CTX *c, int (*callback)(SSL *, SSL_SESSION *)) {
    SSL_CTX_set_session_cache_mode(c, SSL_SESS_CACHE_CLIENT | SSL_SESS_CACHE_NO_INTERNAL);
    SSL_CTX_sess_set_new_cb(c, callback);
}

#ifdef OPENSSL_IS_AWSLC
static stls_decide stls_decider; // the one the engine has; the callback takes no argument
static enum ssl_verify_result_t stls_custom_verify(SSL *s, uint8_t *out_alert) {
    int alert = SSL_AD_CERTIFICATE_UNKNOWN;
    int said = stls_decider(s, &alert);
    *out_alert = (uint8_t)alert;
    return said < 0 ? ssl_verify_retry : said ? ssl_verify_ok : ssl_verify_invalid;
}
#else
static int stls_verify_error(int alert) { // OpenSSL derives the alert from an X.509 error
    switch (alert) {
    case SSL_AD_CERTIFICATE_EXPIRED: return X509_V_ERR_CERT_HAS_EXPIRED;
    case SSL_AD_UNKNOWN_CA: return X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY;
    case SSL_AD_BAD_CERTIFICATE: return X509_V_ERR_HOSTNAME_MISMATCH;
    case SSL_AD_CERTIFICATE_REVOKED: return X509_V_ERR_CERT_REVOKED;
    default: return X509_V_ERR_UNHANDLED_CRITICAL_EXTENSION; // has no alert of its own: certificate_unknown
    }
}
static int stls_cert_verify(X509_STORE_CTX *c, void *decide) {
    SSL *s = X509_STORE_CTX_get_ex_data(c, SSL_get_ex_data_X509_STORE_CTX_idx());
    int alert = SSL_AD_CERTIFICATE_UNKNOWN;
    int said = ((stls_decide)decide)(s, &alert);
    if (said < 0) return SSL_set_retry_verify(s); // it pauses only if this returns 1
    X509_STORE_CTX_set_error(c, said ? X509_V_OK : stls_verify_error(alert));
    return said;
}
#endif

void stls_ctx_set_decider(SSL_CTX *c, stls_decide decide) {
#ifdef OPENSSL_IS_AWSLC
    stls_decider = decide;
    SSL_CTX_set_custom_verify(c, SSL_VERIFY_PEER, stls_custom_verify);
#else
    SSL_CTX_set_verify(c, SSL_VERIFY_PEER, NULL);
    SSL_CTX_set_cert_verify_callback(c, stls_cert_verify, (void *)decide);
#endif
}

// ── connections ─────────────────────────────────────────────────────────────

int stls_set_server_name(SSL *s, const char *host) { return (int)SSL_set_tlsext_host_name(s, host); }

void stls_bio_retry(BIO *b, int read) {
    BIO_clear_flags(b, BIO_FLAGS_RWS | BIO_FLAGS_SHOULD_RETRY);
    BIO_set_flags(b, (read ? BIO_FLAGS_READ : BIO_FLAGS_WRITE) | BIO_FLAGS_SHOULD_RETRY);
}
void stls_bio_no_retry(BIO *b) { BIO_clear_flags(b, BIO_FLAGS_RWS | BIO_FLAGS_SHOULD_RETRY); }

int stls_chain_length(SSL *s) {
    STACK_OF(X509) *chain = SSL_get_peer_cert_chain(s);
    return chain ? (int)sk_X509_num(chain) : 0;
}
size_t stls_chain_der(SSL *s, int i, unsigned char *into, size_t room) {
    if (i < 0 || i >= stls_chain_length(s)) return 0;
    X509 *x = sk_X509_value(SSL_get_peer_cert_chain(s), i);
    int n = i2d_X509(x, NULL);
    if (n <= 0) return 0;
    if ((size_t)n <= room) i2d_X509(x, &into);
    return (size_t)n;
}

enum { stls_name_rules = X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS | X509_CHECK_FLAG_NEVER_CHECK_SUBJECT };

int stls_peer_matches(SSL *s, const char *name, size_t length, int is_address) {
    if (stls_chain_length(s) == 0) return 0;
    X509 *leaf = sk_X509_value(SSL_get_peer_cert_chain(s), 0);
    return (is_address ? X509_check_ip_asc(leaf, name, 0)
        : X509_check_host(leaf, name, length, stls_name_rules, NULL)) == 1;
}

void stls_set_time(SSL *s, int64_t at) { X509_VERIFY_PARAM_set_time(SSL_get0_param(s), (time_t)at); }

int stls_error_library(unsigned long e) { return ERR_GET_LIB(e); }
int stls_error_reason(unsigned long e) { return ERR_GET_REASON(e); }
const char *stls_error_text(unsigned long e) { return ERR_reason_error_string(e); }

// ── certificates ────────────────────────────────────────────────────────────

int stls_is_address(const char *text) {
    ASN1_OCTET_STRING *address = a2i_IPADDRESS(text);
    ASN1_OCTET_STRING_free(address);
    return address != NULL;
}

// The library's default would ask on the terminal.
static int stls_no_password(char *into, int room, int writing, void *arg) { return -1; }

// The next certificate of a PEM text, or null at its end. What cannot be read
// is passed over and counted.
static X509 *stls_next(BIO *b, int *bad) {
    enum { enough = 1000 };
    while (*bad < enough) {
        X509 *x = PEM_read_bio_X509(b, NULL, stls_no_password, NULL);
        if (x) return x;
        unsigned long e = ERR_peek_last_error();
        ERR_clear_error();
        if (ERR_GET_LIB(e) == ERR_LIB_PEM && ERR_GET_REASON(e) == PEM_R_NO_START_LINE) break;
        ++*bad;
    }
    return NULL;
}

static int stls_store_add_bio(X509_STORE *store, BIO *b, int *bad) {
    int added = 0;
    *bad = 0;
    if (!b) return -1;
    for (X509 *x; (x = stls_next(b, bad)) != NULL; X509_free(x))
        if (X509_STORE_add_cert(store, x) == 1) ++added;
    BIO_free(b);
    return added;
}
int stls_store_add_pem(X509_STORE *store, const char *pem, size_t length, int *bad) {
    return stls_store_add_bio(store, BIO_new_mem_buf(pem, (int)length), bad);
}
int stls_store_add_file(X509_STORE *store, const char *path, int *bad) {
    return stls_store_add_bio(store, BIO_new_file(path, "rb"), bad);
}
int stls_store_add_der(X509_STORE *store, const unsigned char *der, size_t length) {
    const unsigned char *at = der;
    X509 *x = d2i_X509(NULL, &at, (long)length);
    int added = x && at == der + length && X509_STORE_add_cert(store, x) == 1;
    X509_free(x);
    return added;
}

X509 *stls_read_chain(const char *pem, size_t length, STACK_OF(X509) **rest) {
    int bad = 0;
    BIO *b = BIO_new_mem_buf(pem, (int)length);
    X509 *leaf = b ? stls_next(b, &bad) : NULL;
    STACK_OF(X509) *others = leaf ? sk_X509_new_null() : NULL;
    int ok = others != NULL;
    for (X509 *x; ok && (x = stls_next(b, &bad)) != NULL;)
        if (!sk_X509_push(others, x)) {
            X509_free(x);
            ok = 0;
        }
    BIO_free(b);
    if (ok && !bad) {
        *rest = others;
        return leaf;
    }
    X509_free(leaf);
    stls_free_chain(others);
    *rest = NULL;
    return NULL;
}
EVP_PKEY *stls_read_key(const char *pem, size_t length) {
    BIO *b = BIO_new_mem_buf(pem, (int)length);
    EVP_PKEY *key = b ? PEM_read_bio_PrivateKey(b, NULL, stls_no_password, NULL) : NULL;
    BIO_free(b);
    return key;
}
void stls_free_chain(STACK_OF(X509) *chain) { sk_X509_pop_free(chain, X509_free); }

// ── for tests ───────────────────────────────────────────────────────────────

#ifdef OPENSSL_IS_AWSLC
EVP_PKEY *stls_new_key(void) {
    EC_KEY *ec = EC_KEY_new_by_curve_name(NID_X9_62_prime256v1);
    EVP_PKEY *key = EVP_PKEY_new();
    EC_KEY_generate_key(ec);
    EVP_PKEY_assign_EC_KEY(key, ec);
    return key;
}
#else
EVP_PKEY *stls_new_key(void) { return EVP_PKEY_Q_keygen(NULL, NULL, "EC", "P-256"); }
#endif

X509 *stls_issue(const stls_certificate *what, EVP_PKEY *key, X509 *issuer, EVP_PKEY *issuer_key) {
    X509 *x = X509_new();
    X509_NAME *name = X509_NAME_new();
    X509V3_CTX v3;
    int ok = x && name;
    ok = ok && X509_set_version(x, 2) /* v3 */;
    ok = ok && ASN1_INTEGER_set(X509_get_serialNumber(x), what->serial);
    ok = ok && ASN1_TIME_set(X509_getm_notBefore(x), (time_t)what->from);
    ok = ok && ASN1_TIME_set(X509_getm_notAfter(x), (time_t)what->until);
    ok = ok && X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC,
        (const unsigned char *)what->common_name, -1, -1, 0);
    ok = ok && X509_set_subject_name(x, name);
    ok = ok && X509_set_issuer_name(x, issuer ? X509_get_subject_name(issuer) : name);
    ok = ok && X509_set_pubkey(x, key);
    X509V3_set_ctx(&v3, issuer ? issuer : x, x, NULL, NULL, 0);
    struct { int nid; const char *value; } ext[5] = {
        {NID_basic_constraints, what->is_authority ? "critical,CA:TRUE" : "critical,CA:FALSE"},
        {NID_key_usage, what->is_authority ? "critical,keyCertSign,cRLSign" : "critical,digitalSignature"},
        {NID_ext_key_usage, what->usages},
        {NID_subject_key_identifier, "hash"},
        {NID_subject_alt_name, what->alternative_names},
    };
    for (int i = 0; ok && i < 5; i++) {
        if (!ext[i].value) continue;
        X509_EXTENSION *e = X509V3_EXT_conf_nid(NULL, &v3, ext[i].nid, (char *)ext[i].value);
        ok = e && X509_add_ext(x, e, -1);
        X509_EXTENSION_free(e);
    }
    ok = ok && X509_sign(x, issuer_key ? issuer_key : key, EVP_sha256());
    X509_NAME_free(name);
    if (ok) return x;
    X509_free(x);
    return NULL;
}

size_t stls_write_pem(X509 *certificate, EVP_PKEY *key, char *into, size_t room) {
    BIO *b = BIO_new(BIO_s_mem());
    int ok = b && (certificate ? PEM_write_bio_X509(b, certificate)
        : PEM_write_bio_PrivateKey(b, key, NULL, NULL, 0, NULL, NULL));
    size_t n = ok ? (size_t)BIO_ctrl(b, BIO_CTRL_PENDING, 0, NULL) : 0;
    if (n > room) n = 0;
    if (n) n = (size_t)BIO_read(b, into, (int)n);
    BIO_free(b);
    return n;
}
int stls_set_versions(SSL *s, int lowest, int highest) {
    return SSL_set_min_proto_version(s, lowest) && SSL_set_max_proto_version(s, highest);
}
void stls_allow_renegotiation(SSL *s) { SSL_clear_options(s, SSL_OP_NO_RENEGOTIATION); }
X509 *stls_peer_certificate(SSL *s) { return SSL_get_peer_certificate(s); }

#pragma attribute(pop)
