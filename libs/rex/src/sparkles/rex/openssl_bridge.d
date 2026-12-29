/**
The C declarations of the OpenSSL bridge (`openssl_bridge.c`).
*/
module sparkles.rex.openssl_bridge;

extern(C) nothrow @nogc
{
    const(char)* sparkles_rex_tls_error();
    void* sparkles_rex_tls_new(int fd, const(char)* host);
    int sparkles_rex_tls_connect(void* handle);
    ptrdiff_t sparkles_rex_tls_read(void* handle, void* buf, size_t len, int* errkind);
    ptrdiff_t sparkles_rex_tls_write(void* handle, const(void)* buf, size_t len, int* errkind);
    void sparkles_rex_tls_free(void* handle);
}
