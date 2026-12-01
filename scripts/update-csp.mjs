// The page allows only its own script, by hash, so injected script never runs.
// Run after any change to the script in index.html: node scripts/update-csp.mjs
// (tests/test_page.mjs fails while the hash is stale).
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';

const file = new URL('../index.html', import.meta.url);
const html = readFileSync(file, 'utf8');
export const scriptHash = h => "'sha256-" + createHash('sha256').update(h.slice(h.indexOf('<script>') + 8, h.lastIndexOf('</script>'))).digest('base64') + "'";
const out = html.replace(/script-src [^;]*;/, `script-src ${scriptHash(html)};`);
if (out !== html) { writeFileSync(file, out); console.log('index.html: script hash updated'); } else console.log('index.html: script hash already current');
