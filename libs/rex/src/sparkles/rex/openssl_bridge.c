// The OpenSSL side of the desktop TLS transport, kept behind a small C API so
// ImportC only parses this header instead of OpenSSL's own.
#pragma attribute(push, nogc, nothrow)
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <openssl/ssl.h>
#include <openssl/err.h>
#pragma attribute(pop)

struct SparklesRexTls {
    SSL_CTX *ctx;
    SSL *ssl;
    int fd;
};

static __thread char sparkles_rex_tls_err[256];

static void sparkles_rex_tls_seterr(const char *prefix, unsigned long code) {
    char buf[192];
    if (code != 0) {
        ERR_error_string_n(code, buf, sizeof buf);
    } else {
        buf[0] = '\0';
    }
    if (prefix && *prefix) {
        if (buf[0]) {
            snprintf(sparkles_rex_tls_err, sizeof sparkles_rex_tls_err, "%s: %s", prefix, buf);
        } else {
            snprintf(sparkles_rex_tls_err, sizeof sparkles_rex_tls_err, "%s", prefix);
        }
    } else {
        snprintf(sparkles_rex_tls_err, sizeof sparkles_rex_tls_err, "%s", buf);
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
    SSL_CTX_set_verify(t->ctx, SSL_VERIFY_PEER, NULL);
    t->ssl = SSL_new(t->ctx);
    if (!t->ssl) {
        sparkles_rex_tls_seterr("cannot create the TLS session", ERR_get_error());
        SSL_CTX_free(t->ctx);
        free(t);
        return NULL;
    }
    SSL_set_tlsext_host_name(t->ssl, host);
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
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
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
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                *errkind = 1;
                sparkles_rex_tls_seterr("the TLS read timed out", 0);
                return -1;
            }
            continue;
        }
        if (err == SSL_ERROR_SYSCALL) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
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
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                *errkind = 1;
                sparkles_rex_tls_seterr("the TLS write timed out", 0);
                return -1;
            }
            continue;
        }
        if (err == SSL_ERROR_SYSCALL) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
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
