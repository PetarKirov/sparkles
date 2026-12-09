// Strips pretext's TypeScript sources to JavaScript (Node's built-in type
// stripping), keeping file names, so a browser can import them as modules.
// Usage: node strip.mjs OUT_DIR PRETEXT_SRC
import { stripTypeScriptTypes } from 'node:module';
import { readdirSync, readFileSync, writeFileSync, mkdirSync } from 'node:fs';
const src = process.argv[3] ?? process.env.PRETEXT + '/src';
function walk(d, out) {
  for (const e of readdirSync(d, { withFileTypes: true })) {
    const p = d + '/' + e.name,
      rel = p.slice(src.length + 1);
    if (e.isDirectory()) {
      mkdirSync(out + '/' + rel, { recursive: true });
      walk(p, out);
    } else if (e.name.endsWith('.ts') && !e.name.endsWith('.test.ts')) {
      const js = stripTypeScriptTypes(readFileSync(p, 'utf8'), {
        mode: 'transform',
      });
      writeFileSync(out + '/' + rel.replace(/\.ts$/, '.js'), js);
    }
  }
}
walk(src, process.argv[2]);
