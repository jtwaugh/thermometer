// share.mjs on Vercel, keeping its files in a Cloudflare R2 bucket. README.md says how to set the bucket up.
import {createHash, createHmac} from 'node:crypto';
import {makeShare} from '../share.mjs';

const {R2_ACCOUNT_ID: account, R2_BUCKET: bucket, R2_ACCESS_KEY_ID: keyId, R2_SECRET_ACCESS_KEY: secret, R2_ENDPOINT: endpoint = `https://${account}.r2.cloudflarestorage.com`} = process.env;

// One signed request to R2, which speaks Amazon S3's language (AWS Signature Version 4).
async function r2(method, key, body = '', headers = {}) {
  const url = new URL(`${endpoint}/${bucket}/${key}`), time = new Date().toISOString().replace(/[-:]|\.\d+/g, ''), day = time.slice(0, 8);
  const sha = s => createHash('sha256').update(s).digest('hex'), mac = (k, s) => createHmac('sha256', k).update(s).digest();
  const scope = `${day}/auto/s3/aws4_request`, signed = 'host;x-amz-content-sha256;x-amz-date';
  const what = [method, url.pathname, '', `host:${url.host}`, `x-amz-content-sha256:${sha(body)}`, `x-amz-date:${time}`, '', signed, sha(body)].join('\n');
  const signature = createHmac('sha256', ['auto', 's3', 'aws4_request'].reduce(mac, mac('AWS4' + secret, day))).update(['AWS4-HMAC-SHA256', time, scope, sha(what)].join('\n')).digest('hex');
  return fetch(url, {
    method, body: method === 'PUT' ? body : undefined, signal: AbortSignal.timeout(8000),
    headers: {...headers, 'accept-encoding': 'identity', 'x-amz-content-sha256': sha(body), 'x-amz-date': time, authorization: `AWS4-HMAC-SHA256 Credential=${keyId}/${scope}, SignedHeaders=${signed}, Signature=${signature}`},
  });
}
const store = {
  async get(key) {
    const r = await r2('GET', key);
    if (r.status === 404) return null;
    if (!r.ok) throw Error(`R2 couldn’t read (${r.status})`);
    return {text: await r.text(), tag: r.headers.get('etag').replace(/^W\//, '')};
  },
  async put(key, text, tag) {
    const r = await r2('PUT', key, text, tag === undefined ? {} : tag === null ? {'if-none-match': '*'} : {'if-match': tag});
    if (r.ok) return true;
    if (tag !== undefined && [404, 409, 412, 429].includes(r.status)) return false;  // changed, deleted or busy, so look again
    throw Error(`R2 couldn’t write (${r.status})`);
  },
  async remove(keys) {
    const bad = (await Promise.all(keys.map(k => r2('DELETE', k)))).find(r => !r.ok && r.status !== 404);
    if (bad) throw Error(`R2 couldn’t delete (${bad.status})`);
  },
};
// Vercel's waitUntil, reached the way its own @vercel/functions package does, so that there is nothing to install.
function later(promise) {
  const settled = promise.catch(e => console.error(e)), context = globalThis[Symbol.for('@vercel/request-context')]?.get?.();
  if (context?.waitUntil) context.waitUntil(settled); else console.error('waitUntil is missing, so alerts may not be sent');
}
const handle = makeShare({store, later}), ready = account && bucket && keyId && secret;
export default {fetch: request => ready ? handle(request) : Response.json({error: 'Sharing isn’t set up here'}, {status: 503})};
