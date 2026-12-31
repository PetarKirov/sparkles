// JavaScript clients: undici `request()` on Node, or the runtime's own `fetch`
// (Bun, or Node with API=fetch), <concurrency> async loops.
//
// usage: node client.mjs <url> <requests> <concurrency> <warmup> <h1|h2>
import process from 'node:process';

const [url, requestsText, concurrencyText, warmupText, protocol] =
  process.argv.slice(2);
const requests = Number(requestsText);
const concurrency = Number(concurrencyText);
const warmup = Number(warmupText);
const h2 = protocol === 'h2';

let once;
if (process.env.API === 'fetch') {
  process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0';
  const options = url.startsWith('https')
    ? { tls: { rejectUnauthorized: false } }
    : {};
  once = async () => {
    const response = await fetch(url, options);
    const body = await response.arrayBuffer();
    return [response.status, body.byteLength];
  };
} else {
  const { Pool } = await import('undici');
  const target = new URL(url);
  const pool = new Pool(target.origin, {
    allowH2: h2,
    connect: { rejectUnauthorized: false },
    connections: h2 ? 1 : concurrency,
    pipelining: h2 ? concurrency : 1,
    maxConcurrentStreams: concurrency,
  });
  once = async () => {
    const { statusCode, body } = await pool.request({
      method: 'GET',
      path: target.pathname,
    });
    let bytes = 0;
    for await (const chunk of body) bytes += chunk.length;
    return [statusCode, bytes];
  };
}

const latency = new Float64Array(requests);
let errors = 0;
let bytes = 0;

async function run(count, measured) {
  let next = 0;
  const loop = async () => {
    while (next < count) {
      const i = next++;
      const start = performance.now();
      try {
        const [status, received] = await once();
        bytes += received;
        if (status !== 200) ++errors;
      } catch (error) {
        if (errors++ === 0) console.error(error);
      }
      if (measured) latency[i] = (performance.now() - start) * 1e3;
    }
  };
  await Promise.all(Array.from({ length: concurrency }, loop));
}

await run(warmup, false);
const before = process.resourceUsage();
const wallStart = performance.now();
await run(requests, true);
const wall = (performance.now() - wallStart) * 1e3;
const after = process.resourceUsage();
latency.sort();
console.log(
  JSON.stringify({
    requests,
    errors,
    bytes,
    wall_us: Math.round(wall),
    p50_us: latency[requests >> 1],
    p99_us: latency[Math.floor(requests * 0.99)],
    user_us: after.userCPUTime - before.userCPUTime,
    sys_us: after.systemCPUTime - before.systemCPUTime,
    rss_kb: after.maxRSS,
  }),
);
process.exit(0);
