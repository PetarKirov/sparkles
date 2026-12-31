// Bun.serve over HTTP/1.1, cleartext and TLS.
//
// usage: bun bun.mjs <http-port> <https-port> <cert.pem> <key.pem>
const [plain, secure, cert, key] = process.argv.slice(2);
const bodies = {
  '/13': Buffer.from('Hello, World!'),
  '/1k': Buffer.alloc(1024, 'x'),
  '/1m': Buffer.alloc(1 << 20, 'x'),
};
const fetch = request =>
  new Response(bodies[new URL(request.url).pathname], {
    headers: { 'Content-Type': 'text/plain' },
  });
Bun.serve({ fetch, hostname: '127.0.0.1', port: Number(plain) });
Bun.serve({
  fetch,
  hostname: '127.0.0.1',
  port: Number(secure),
  tls: { cert: Bun.file(cert), key: Bun.file(key) },
});
