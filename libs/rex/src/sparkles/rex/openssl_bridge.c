// The OpenSSL side of the desktop TLS transport, kept behind a small C API so
// ImportC only parses this declaration-only interface instead of OpenSSL's or
// libc's headers. The OpenSSL symbols are linked from -lssl/-lcrypto.
#pragma attribute(push, nogc, nothrow)

typedef unsigned long size_t;
typedef struct ssl_ctx_st SSL_CTX;
typedef struct ssl_st SSL;
typedef struct ssl_method_st SSL_METHOD;
typedef int (*SSL_verify_cb)(int, void *);

#ifndef NULL
#define NULL 0
#endif

void *calloc(size_t count, size_t size);
void free(void *ptr);
void ERR_error_string_n(unsigned long e, char *buf, size_t len);
unsigned long ERR_get_error(void);
const SSL_METHOD *TLS_client_method(void);
SSL_CTX *SSL_CTX_new(const SSL_METHOD *meth);
void SSL_CTX_free(SSL_CTX *ctx);
int SSL_CTX_set_default_verify_paths(SSL_CTX *ctx);
void SSL_CTX_set_verify(SSL_CTX *ctx, int mode, SSL_verify_cb callback);
SSL *SSL_new(SSL_CTX *ctx);
void SSL_free(SSL *ssl);
int SSL_set_fd(SSL *ssl, int fd);
long SSL_ctrl(SSL *ssl, int cmd, long larg, void *parg);
int SSL_set1_host(SSL *ssl, const char *host);
int SSL_connect(SSL *ssl);
int SSL_read(SSL *ssl, void *buf, int num);
int SSL_write(SSL *ssl, const void *buf, int num);
int SSL_get_error(const SSL *ssl, int ret_code);
int SSL_shutdown(SSL *ssl);

#if defined(__APPLE__) || defined(__FreeBSD__)
int *__error(void);
#define rex_errno (*__error())
#define REX_EAGAIN 35
#else
int *__errno_location(void);
#define rex_errno (*__errno_location())
#define REX_EAGAIN 11
#endif
#define REX_EINTR 4

#define SSL_CTRL_SET_TLSEXT_HOSTNAME 55
#define SSL_VERIFY_PEER 0x01
#define SSL_ERROR_WANT_READ 2
#define SSL_ERROR_WANT_WRITE 3
#define SSL_ERROR_SYSCALL 5
#define SSL_ERROR_ZERO_RETURN 6

struct SparklesRexTls {
    SSL_CTX *ctx;
    SSL *ssl;
    int fd;
};

static __thread char sparkles_rex_tls_err[256];

static void sparkles_rex_tls_copy(char *dst, size_t cap, const char *src) {
    size_t i = 0;
    if (cap == 0) return;
    if (src) {
        while (i + 1 < cap && src[i]) {
            dst[i] = src[i];
            i++;
        }
    }
    dst[i] = '\0';
}

static void sparkles_rex_tls_append(char *dst, size_t cap, const char *src) {
    size_t i = 0;
    if (!src || cap == 0) return;
    while (i + 1 < cap && dst[i]) i++;
    if (i + 1 >= cap) return;
    size_t j = 0;
    while (i + 1 < cap && src[j]) {
        dst[i++] = src[j++];
    }
    dst[i] = '\0';
}

static void sparkles_rex_tls_seterr(const char *prefix, unsigned long code) {
    char buf[192];
    buf[0] = '\0';
    if (code != 0) ERR_error_string_n(code, buf, sizeof buf);
    sparkles_rex_tls_err[0] = '\0';
    if (prefix && *prefix) {
        sparkles_rex_tls_copy(sparkles_rex_tls_err, sizeof sparkles_rex_tls_err, prefix);
        if (buf[0]) {
            sparkles_rex_tls_append(sparkles_rex_tls_err, sizeof sparkles_rex_tls_err, ": ");
            sparkles_rex_tls_append(sparkles_rex_tls_err, sizeof sparkles_rex_tls_err, buf);
        }
    } else {
        sparkles_rex_tls_copy(sparkles_rex_tls_err, sizeof sparkles_rex_tls_err, buf);
    }
}

const char *sparkles_rex_tls_error(void) {
    return sparkles_rex_tls_err;
}

void *sparkles_rex_tls_new(int fd, const char *host) {
    struct SparklesRexTls *t = calloc(1, sizeof *t);
    if (!t) {
        sparkles_rex_tls_seterr("out of memory", 0);
        return NULL;
    }
    t->fd = fd;
    t->ctx = SSL_CTX_new(TLS_client_method());
    if (!t->ctx) {
        sparkles_rex_tls_seterr("cannot create the TLS context", ERR_get_error());
        free(t);
        return NULL;
    }
    if (SSL_CTX_set_default_verify_paths(t->ctx) != 1) {
        sparkles_rex_tls_seterr("cannot load the system trust store", ERR_get_error());
        SSL_CTX_free(t->ctx);
        free(t);
        return NULL;
    }
    SSL_CTX_set_verify(t->ctx, SSL_VERIFY_PEER, (SSL_verify_cb) NULL);
    t->ssl = SSL_new(t->ctx);
    if (!t->ssl) {
        sparkles_rex_tls_seterr("cannot create the TLS session", ERR_get_error());
        SSL_CTX_free(t->ctx);
        free(t);
        return NULL;
    }
    SSL_ctrl(t->ssl, SSL_CTRL_SET_TLSEXT_HOSTNAME, 0, (void *) host);
    SSL_set1_host(t->ssl, host);
    if (SSL_set_fd(t->ssl, fd) != 1) {
        sparkles_rex_tls_seterr("cannot attach TLS to the socket", ERR_get_error());
        SSL_free(t->ssl);
        SSL_CTX_free(t->ctx);
        free(t);
        return NULL;
    }
    return t;
}

int sparkles_rex_tls_connect(void *handle) {
    struct SparklesRexTls *t = handle;
    if (!t) return 0;
    int rc;
    for (;;) {
        rc = SSL_connect(t->ssl);
        if (rc == 1) return 1;
        int err = SSL_get_error(t->ssl, rc);
        if (err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE) {
            if (rex_errno == REX_EAGAIN) {
                sparkles_rex_tls_seterr("TLS handshake timed out", 0);
                return 0;
            }
            continue;
        }
        sparkles_rex_tls_seterr("TLS handshake failed", ERR_get_error());
        return 0;
    }
}

// errkind: 0 ok/EOF, 1 timeout, 2 transport.
long sparkles_rex_tls_read(void *handle, void *buf, size_t len, int *errkind) {
    struct SparklesRexTls *t = handle;
    if (!t) { *errkind = 2; sparkles_rex_tls_seterr("closed", 0); return -1; }
    for (;;) {
        int n = SSL_read(t->ssl, buf, (int) len);
        if (n > 0) { *errkind = 0; return n; }
        int err = SSL_get_error(t->ssl, n);
        if (err == SSL_ERROR_ZERO_RETURN) { *errkind = 0; return 0; }
        if (err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE) {
            if (rex_errno == REX_EAGAIN) {
                *errkind = 1;
                sparkles_rex_tls_seterr("the TLS read timed out", 0);
                return -1;
            }
            continue;
        }
        if (err == SSL_ERROR_SYSCALL) {
            if (rex_errno == REX_EINTR) continue;
            if (rex_errno == REX_EAGAIN) {
                *errkind = 1;
                sparkles_rex_tls_seterr("the TLS read timed out", 0);
                return -1;
            }
            if (n == 0) { *errkind = 0; return 0; }
        }
        *errkind = 2;
        sparkles_rex_tls_seterr("TLS read failed", ERR_get_error());
        return -1;
    }
}

long sparkles_rex_tls_write(void *handle, const void *buf, size_t len, int *errkind) {
    struct SparklesRexTls *t = handle;
    if (!t) { *errkind = 2; sparkles_rex_tls_seterr("closed", 0); return -1; }
    size_t done = 0;
    while (done < len) {
        int n = SSL_write(t->ssl, (const char *) buf + done, (int) (len - done));
        if (n > 0) { done += (size_t) n; continue; }
        int err = SSL_get_error(t->ssl, n);
        if (err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE) {
            if (rex_errno == REX_EAGAIN) {
                *errkind = 1;
                sparkles_rex_tls_seterr("the TLS write timed out", 0);
                return -1;
            }
            continue;
        }
        if (err == SSL_ERROR_SYSCALL) {
            if (rex_errno == REX_EINTR) continue;
            if (rex_errno == REX_EAGAIN) {
                *errkind = 1;
                sparkles_rex_tls_seterr("the TLS write timed out", 0);
                return -1;
            }
        }
        *errkind = 2;
        sparkles_rex_tls_seterr("TLS write failed", ERR_get_error());
        return -1;
    }
    *errkind = 0;
    return (long) done;
}

void sparkles_rex_tls_free(void *handle) {
    struct SparklesRexTls *t = handle;
    if (!t) return;
    if (t->ssl) {
        SSL_shutdown(t->ssl);
        SSL_free(t->ssl);
    }
    if (t->ctx) SSL_CTX_free(t->ctx);
    free(t);
}

#pragma attribute(pop)
