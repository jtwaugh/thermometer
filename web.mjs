// The hosted version on this computer, for ./dashboard.sh web. Shared cooks and AI apps’ sign-ins are kept in memory, so ending this ends them.
import {createServer} from 'node:http';
import {readFileSync} from 'node:fs';
import {randomBytes} from 'node:crypto';
import {makeHomes} from './home.mjs';
import {makeMcp} from './mcp.mjs';
import {makeShare, memoryStore} from './share.mjs';

const read = name => readFileSync(new URL(name, import.meta.url));
const headers = Object.fromEntries(JSON.parse(read('vercel.json')).headers[0].headers.map(h => [h.key, h.value]));  // as strict as the real one
const files = {'/': ['dashboard.html', 'text/html'], '/sw.js': ['web/sw.js', 'text/javascript'], '/manifest.json': ['web/manifest.json', 'application/json'], '/starter.csv': ['web/starter.csv', 'text/csv']};
const store = memoryStore(), homes = makeHomes({store});
const share = makeShare({store, later: promise => { promise.catch(console.error); }});
const mcp = makeMcp({secret: randomBytes(32), homes}), mcpPaths = /^\/(api\/mcp|authorize|token|register|\.well-known\/oauth-.*)$/;
const port = Number(process.argv[2] ?? 8921);

createServer(async (q, s) => {
  const path = q.url.split('?')[0], file = files[path];
  if (path === '/api/share' || path === '/api/home') {
    const chunks = []; for await (const c of q) chunks.push(c);
    const r = await (path === '/api/share' ? share : homes.handle)(new Request('http://localhost' + path, {method: q.method, headers: {'x-real-ip': 'local', 'user-agent': q.headers['user-agent'] ?? ''}, body: q.method === 'POST' ? Buffer.concat(chunks) : undefined}));
    s.writeHead(r.status, {...headers, ...Object.fromEntries(r.headers)}).end(await r.text());
  } else if (mcpPaths.test(path)) {
    const chunks = []; for await (const c of q) chunks.push(c);
    const r = await mcp(new Request(`http://localhost:${port}${q.url}`, {method: q.method, headers: q.headers, body: q.method === 'POST' ? Buffer.concat(chunks) : undefined}));
    s.writeHead(r.status, {...headers, ...Object.fromEntries(r.headers)}).end(await r.text());
  } else if (file) s.writeHead(200, {...headers, 'content-type': file[1]}).end(read(file[0]));
  else s.writeHead(404, headers).end('Not found');
}).listen(port, '127.0.0.1', () => console.log(`Hosted version: http://localhost:${port}`));
