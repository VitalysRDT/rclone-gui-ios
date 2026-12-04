// Unit tests of the website's hosting on Dokploy. Run: node --test web/
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, existsSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const read = (p) => readFileSync(join(root, p), 'utf8');
const nginx = read('web/nginx.conf');
const headers = new Map(
  [...nginx.matchAll(/^\s*add_header\s+([\w-]+)\s+"([^"]*)"\s+always;/gm)].map((m) => [m[1].toLowerCase(), m[2]]),
);

test('sends the headers Vercel sent, plus no-transform for Cloudflare', () => {
  assert.equal(headers.get('strict-transport-security'), 'max-age=63072000');
  assert.equal(headers.get('access-control-allow-origin'), '*');
  assert.equal(headers.get('cache-control'), 'public, max-age=0, must-revalidate, no-transform');
  assert.equal(headers.get('x-content-type-options'), 'nosniff');
});

test('declares headers at server level only, so no location drops them', () => {
  const start = nginx.search(/^\s*location\s/m);
  assert.ok(start > 0);
  assert.doesNotMatch(nginx.slice(start), /add_header/);
});

test('has no clean URLs and answers 404 for anything else, like Vercel', () => {
  assert.match(nginx, /try_files \$uri \$uri\/index\.html =404;/);
});

test('listens on the port Dokploy routes to', () => {
  assert.match(nginx, /listen 8080;/);
  assert.match(read('web/Dockerfile'), /EXPOSE 8080/);
});

test('keeps the iOS sources out of the build context', () => {
  const ignore = read('.dockerignore').split('\n').filter((l) => l && !l.startsWith('#'));
  assert.deepEqual(ignore, ['*', '!docs/', '!web/']);
});

test('every address of the sitemap is a file of docs/', () => {
  const locs = [...read('docs/sitemap.xml').matchAll(/<loc>https:\/\/rclone\.rougetet\.com\/([^<]*)<\/loc>/g)].map((m) => m[1]);
  assert.ok(locs.length >= 4);
  for (const loc of locs) assert.ok(existsSync(join(root, 'docs', loc || 'index.html')), loc);
});

test('the pages call their API on the same site, served under /api', () => {
  for (const [src, built, name] of [
    ['docs/app.src.jsx', 'docs/app.js', 'CLAIM_API'],
    ['docs/forum.src.jsx', 'docs/forum.js', 'API'],
  ]) {
    for (const file of [src, built]) {
      const value = read(file).match(new RegExp(`(?:const|var) ${name}\\s*=\\s*["']([^"']+)["']`))?.[1];
      assert.match(value ?? '', /^https:\/\/rclone\.rougetet\.com\/api\/(claim|forum)$/, `${file} ${name}`);
    }
  }
  assert.doesNotMatch(read('docs/app.js') + read('docs/forum.js'), /vercel\.app/);
});

test('the privacy policy names where the website is hosted now', () => {
  const privacy = read('docs/privacy.html');
  assert.doesNotMatch(privacy, /Supabase|serverless/i);
  assert.match(privacy, /serveur loué à OVH, en France/);
  assert.match(privacy, /server rented from OVH, in France/);
  assert.match(privacy, /Cloudflare, qui protège le site/);
});
