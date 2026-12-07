import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';

const TOKEN = 'tok-0123456789abcdef0123456789abcdef';
const NEXT = 'next-0123456789abcdef0123456789abcd';
const DATA = new Uint8Array(1000).map((_, i) => i % 251);

// Minimal R2 stand-in: get() honours Range / If-None-Match given as Headers, like the real binding.
function fakeBucket(objects) {
  const mk = (key, range, withBody) => {
    const data = objects[key];
    const o = {
      size: data.length,
      httpEtag: '"abc"',
      writeHttpMetadata(h) { h.set('content-type', 'application/octet-stream'); },
    };
    if (range) o.range = range;
    if (withBody) {
      const slice = range ? data.slice(range.offset, range.offset + range.length) : data;
      o.body = new ReadableStream({ start(c) { c.enqueue(slice); c.close(); } });
    }
    return o;
  };
  return {
    async head(key) { return key in objects ? mk(key, null, false) : null; },
    async get(key, opts) {
      if (!(key in objects)) return null;
      const h = opts.onlyIf;
      if (h && h.get('if-none-match') === '"abc"') return mk(key, null, false);
      const m = /^bytes=(\d+)-(\d*)$/.exec((opts.range && opts.range.get('range')) || '');
      if (m) {
        const offset = Number(m[1]);
        if (offset >= objects[key].length) throw new Error('range');
        const end = m[2] === '' ? objects[key].length - 1 : Number(m[2]);
        return mk(key, { offset, length: end - offset + 1 }, true);
      }
      return mk(key, null, true);
    },
  };
}

const env = () => ({ IMAGE_TOKEN: TOKEN, IMAGES: fakeBucket({ 'windows.iso': DATA, 'windows.iso.json': new Uint8Array([123, 125]) }) });
const call = (path, { method = 'GET', headers = {}, token = TOKEN, e = env() } = {}) =>
  worker.fetch(new Request('https://img.example.com' + path, {
    method,
    headers: { ...(token ? { authorization: `Bearer ${token}` } : {}), ...headers },
  }), e);

test('rejects a missing, wrong or malformed token with 401', async () => {
  assert.equal((await call('/windows.iso', { token: null })).status, 401);
  assert.equal((await call('/windows.iso', { token: 'wrong-token-0123456789abcdef' })).status, 401);
  assert.equal((await call('/windows.iso', { token: 'short' })).status, 401);
  const r = await call('/windows.iso', { token: null });
  assert.equal(r.headers.get('www-authenticate'), 'Bearer');
});

test('accepts the next token during rotation, and no token when none is configured', async () => {
  const e = { ...env(), IMAGE_TOKEN_NEXT: NEXT };
  assert.equal((await call('/windows.iso', { token: NEXT, e })).status, 200);
  assert.equal((await call('/windows.iso', { token: TOKEN, e })).status, 200);
  assert.equal((await call('/windows.iso', { e: { IMAGES: env().IMAGES } })).status, 401);
});

test('only GET and HEAD', async () => {
  const r = await call('/windows.iso', { method: 'PUT' });
  assert.equal(r.status, 405);
  assert.equal((await call('/windows.iso', { method: 'DELETE' })).status, 405);
});

test('serves the whole object with length, etag and accept-ranges', async () => {
  const r = await call('/windows.iso');
  assert.equal(r.status, 200);
  assert.equal(r.headers.get('content-length'), '1000');
  assert.equal(r.headers.get('etag'), '"abc"');
  assert.equal(r.headers.get('accept-ranges'), 'bytes');
  assert.match(r.headers.get('cache-control'), /no-store/);
  assert.deepEqual(new Uint8Array(await r.arrayBuffer()), DATA);
});

test('Range: resumes from an offset with 206 and Content-Range', async () => {
  const r = await call('/windows.iso', { headers: { range: 'bytes=900-' } });
  assert.equal(r.status, 206);
  assert.equal(r.headers.get('content-range'), 'bytes 900-999/1000');
  assert.equal(r.headers.get('content-length'), '100');
  assert.deepEqual(new Uint8Array(await r.arrayBuffer()), DATA.slice(900));
});

test('unsatisfiable Range gives 416', async () => {
  assert.equal((await call('/windows.iso', { headers: { range: 'bytes=5000-' } })).status, 416);
});

test('HEAD returns size without a body', async () => {
  const r = await call('/windows.iso', { method: 'HEAD' });
  assert.equal(r.status, 200);
  assert.equal(r.headers.get('content-length'), '1000');
  assert.equal(await r.text(), '');
});

test('If-None-Match with the current etag gives 304', async () => {
  assert.equal((await call('/windows.iso', { headers: { 'if-none-match': '"abc"' } })).status, 304);
});

test('serves the manifest', async () => {
  assert.equal((await call('/windows.iso.json')).status, 200);
});

test('404 for a missing object and for keys outside the allowed pattern', async () => {
  assert.equal((await call('/nope.iso')).status, 404);
  assert.equal((await call('/')).status, 404);
  assert.equal((await call('/..%2Fsecret')).status, 404);
  assert.equal((await call('/a%2Fb')).status, 404);
  assert.equal((await call('/.hidden')).status, 404);
});
