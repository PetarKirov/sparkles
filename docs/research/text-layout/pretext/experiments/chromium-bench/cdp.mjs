// Opens the bench page in a running headless Chromium (DevTools protocol on
// PORT) and polls #out until it reads DONE. Usage: node cdp.mjs PORT URL
// Exits 0 with the rows on DONE; 1 when the page reports an error, the
// browser closes the socket, a request goes unanswered, the page cannot be
// opened and reached within the startup deadline, or 10 minutes pass.
const [port, url] = process.argv.slice(2);
const requestMs = 10_000;
// One deadline for the whole startup: the request for a new target, its
// answer's body, and the WebSocket's opening handshake. A browser that
// accepts a connection and then stalls either step ends the run.
// (`CDP_STARTUP_MS` shortens it, to try that.)
const startupMs = Number(process.env.CDP_STARTUP_MS) || 30_000;
const fail = message => {
  console.error(message);
  process.exit(1);
};
const startup = setTimeout(
  () => fail(`cannot open the page within ${startupMs} ms`),
  startupMs,
);
const startupAbort = AbortSignal.timeout(startupMs);
const targets = await fetch(`http://127.0.0.1:${port}/json/new?${url}`, {
  method: 'PUT',
  signal: startupAbort,
})
  .then(r => r.json())
  .catch(e => fail(`cannot open the page: ${e.message}`));
const ws = new WebSocket(targets.webSocketDebuggerUrl);
await new Promise((resolve, reject) => {
  ws.onopen = resolve;
  ws.onerror = () => reject(new Error('cannot reach the page'));
}).catch(e => fail(e.message));
clearTimeout(startup);
let id = 0;
const pending = new Map();
ws.onmessage = m => {
  const d = JSON.parse(m.data);
  const p = pending.get(d.id);
  if (p) {
    pending.delete(d.id);
    clearTimeout(p.timer);
    if (d.error) p.reject(new Error(`${p.method}: ${d.error.message}`));
    else p.resolve(d);
  }
};
// A closed socket answers nothing more: fail every request still waiting.
ws.onclose = () => {
  for (const p of pending.values()) {
    clearTimeout(p.timer);
    p.reject(new Error('the browser closed the DevTools socket'));
  }
  pending.clear();
};
const send = (method, params = {}) =>
  new Promise((resolve, reject) => {
    if (ws.readyState !== WebSocket.OPEN)
      return reject(new Error('the browser closed the DevTools socket'));
    const i = ++id;
    const timer = setTimeout(() => {
      pending.delete(i);
      reject(new Error(`${method}: no answer in ${requestMs} ms`));
    }, requestMs);
    pending.set(i, { method, resolve, reject, timer });
    ws.send(JSON.stringify({ id: i, method, params }));
  });
try {
  for (let i = 0; i < 600; i++) {
    await new Promise(r => setTimeout(r, 1000));
    const r = await send('Runtime.evaluate', {
      expression: "document.getElementById('out')?.textContent ?? ''",
      returnByValue: true,
    });
    const v = r.result?.result?.value ?? '';
    if (v.startsWith('Error')) fail(v);
    if (v.includes('DONE')) {
      console.log(v);
      process.exit(0);
    }
  }
} catch (e) {
  fail(e.message);
}
fail('timeout');
