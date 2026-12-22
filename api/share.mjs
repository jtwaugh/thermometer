// share.mjs on Vercel, keeping its files in a Cloudflare R2 bucket.
import {ready, store} from '../r2.mjs';
import {makeShare} from '../share.mjs';

// Vercel's waitUntil, reached the way its own @vercel/functions package does, so that there is nothing to install.
function later(promise) {
  const settled = promise.catch(e => console.error(e)), context = globalThis[Symbol.for('@vercel/request-context')]?.get?.();
  if (context?.waitUntil) context.waitUntil(settled); else console.error('waitUntil is missing, so alerts may not be sent');
}
const handle = makeShare({store, later});
export default {fetch: request => ready ? handle(request) : Response.json({error: 'Sharing isn’t set up here'}, {status: 503})};
