// Token-gated read access to ONE R2 bucket for the FWFLASH image pipeline.
//
//   GET|HEAD /<object>   streams the object (Range and conditional requests supported, so downloads resume)
//
// Everything else is refused. The only secret is IMAGE_TOKEN (and optionally IMAGE_TOKEN_NEXT while rotating);
// the bucket itself is private and bound as IMAGES. Nothing is cached at the edge: the ISO is licensed to you.

const KEY_PATTERN = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const ENC = new TextEncoder();

function plain(status, text, extra = {}) {
  return new Response(text + '\n', {
    status,
    headers: { 'content-type': 'text/plain; charset=utf-8', 'cache-control': 'no-store', ...extra },
  });
}

// Constant-time comparison: hash both sides first so the length does not leak either.
async function sameSecret(a, b) {
  const [ha, hb] = await Promise.all([
    crypto.subtle.digest('SHA-256', ENC.encode(a)),
    crypto.subtle.digest('SHA-256', ENC.encode(b)),
  ]);
  // both digests are 32 bytes: XOR-accumulate so the loop never exits early
  const x = new Uint8Array(ha), y = new Uint8Array(hb);
  let diff = x.length ^ y.length;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}

export async function isAuthorized(request, env) {
  const m = /^Bearer ([A-Za-z0-9._~+/=-]{16,512})$/.exec(request.headers.get('authorization') || '');
  if (!m) return false;
  let ok = false;
  for (const secret of [env.IMAGE_TOKEN, env.IMAGE_TOKEN_NEXT]) {
    if (typeof secret === 'string' && secret.length >= 16 && (await sameSecret(m[1], secret))) ok = true;
  }
  return ok;
}

export default {
  async fetch(request, env) {
    if (request.method !== 'GET' && request.method !== 'HEAD') {
      return plain(405, 'Method not allowed', { allow: 'GET, HEAD' });
    }
    if (!(await isAuthorized(request, env))) {
      return plain(401, 'Unauthorized', { 'www-authenticate': 'Bearer' });
    }

    const key = decodeURIComponent(new URL(request.url).pathname.slice(1));
    if (!KEY_PATTERN.test(key)) return plain(404, 'Not found');

    let object;
    try {
      object = request.method === 'HEAD'
        ? await env.IMAGES.head(key)
        : await env.IMAGES.get(key, { onlyIf: request.headers, range: request.headers });
    } catch {
      return plain(416, 'Range not satisfiable');     // R2 rejects a malformed or unsatisfiable Range
    }
    if (object === null) return plain(404, 'Not found');

    const headers = new Headers();
    object.writeHttpMetadata(headers);
    headers.set('etag', object.httpEtag);
    headers.set('accept-ranges', 'bytes');
    headers.set('cache-control', 'private, no-store');
    headers.set('x-content-type-options', 'nosniff');

    if (request.method === 'HEAD') {
      headers.set('content-length', String(object.size));
      return new Response(null, { status: 200, headers });
    }

    const hasRange = request.headers.has('range') && object.range;
    if (hasRange) {
      const r = object.range;
      const start = r.suffix !== undefined ? object.size - r.suffix : (r.offset ?? 0);
      const length = r.suffix !== undefined ? r.suffix : (r.length ?? object.size - start);
      headers.set('content-range', `bytes ${start}-${start + length - 1}/${object.size}`);
      headers.set('content-length', String(length));
    } else if (object.body) {
      headers.set('content-length', String(object.size));
    }

    // R2 returns the object without a body when If-None-Match / If-Modified-Since say "unchanged" (or a
    // precondition failed): 304 for GET, mirrored from the request headers.
    if (!object.body) return new Response(null, { status: request.headers.has('if-none-match') || request.headers.has('if-modified-since') ? 304 : 412, headers });
    return new Response(object.body, { status: hasRange ? 206 : 200, headers });
  },
};
