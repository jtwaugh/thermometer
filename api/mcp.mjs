// mcp.mjs on Vercel. It signs its passes with a key made from the bucket's secret, so there is nothing more to set up.
import {createHmac} from 'node:crypto';
import {makeHomes} from '../home.mjs';
import {makeMcp} from '../mcp.mjs';
import {ready, store} from '../r2.mjs';

const secret = process.env.R2_SECRET_ACCESS_KEY;
// The words here must stay as they are, or every app has to be added again.
const handle = ready && makeMcp({homes: makeHomes({store}), secret: createHmac('sha256', secret).update('mcp connection test').digest()});
// vercel.json sends the sign-in addresses here too, with the original path in `path` in case Vercel doesn't keep it.
export default {fetch(request) {
  if (!handle) return Response.json({error: 'AI apps can’t connect here'}, {status: 503});
  const url = new URL(request.url), path = url.searchParams.get('path');
  if (path === null) return handle(request);
  url.searchParams.delete('path'); url.pathname = path;
  return handle(new Request(url, request));
}};
