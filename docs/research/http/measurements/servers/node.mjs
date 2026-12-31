// node:http, node:https and node:http2 (ALPN with HTTP/1.1 fallback).
//
// usage: node node.mjs <http-port> <https-port> <cert.pem> <key.pem>
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { createSecureServer } from 'node:http2';
import process from 'node:process';

const [plain, secure, cert, key] = process.argv.slice(2);
const bodies = {
  '/13': Buffer.from('Hello, World!'),
  '/1k': Buffer.alloc(1024, 'x'),
  '/1m': Buffer.alloc(1 << 20, 'x'),
};
const handler = (request, response) => {
  const body = bodies[request.url];
  response.writeHead(200, {
    'Content-Type': 'text/plain',
    'Content-Length': body.length,
  });
  response.end(body);
};
createServer(handler).listen(plain, '127.0.0.1');
createSecureServer(
  { allowHTTP1: true, cert: readFileSync(cert), key: readFileSync(key) },
  handler,
).listen(secure, '127.0.0.1');
