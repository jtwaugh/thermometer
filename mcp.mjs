// A test of MCP over the internet: can an AI app such as Muse sign in here, and does it stay signed in? It has one tool, and its
// reading is MADE UP. Nothing here can reach a real thermometer. api/mcp.mjs runs it on Vercel, web.mjs runs it locally.
//
// Nothing is stored. Codes and passes are signed notes that this service hands out and later checks, so a pass can't be taken back,
// and a code works more than once in its one minute (only for the app that holds its PKCE secret). Fine for a made-up reading;
// real readings need passes that are stored and can be revoked.
//
// Follows https://modelcontextprotocol.io/specification/2026-07-28, and answers older apps that open with `initialize`.
import {createHash, createHmac, timingSafeEqual} from 'node:crypto';

const MODERN = '2026-07-28', VERSIONS = [MODERN, '2025-11-25', '2025-06-18', '2025-03-26'];
const CODE_LIFE = 60, SHORT = 600, LONG = 30 * 86400;  // seconds
const MAX_BODY = 64 * 1024, SCOPE = 'read';
const META = 'io.modelcontextprotocol/';
const INFO = {name: 'thermometer-test', title: 'ThermoScan connection test', version: '0.1'};
const INSTRUCTIONS = 'A connection test for a kitchen thermometer. Its reading is made up, so always say so. Never use it to judge whether food is safe or done.';
const TOOL = {
  name: 'read_temperatures', title: 'Read the test thermometer',
  description: 'Returns a MADE-UP reading, not a real thermometer, and how long this app has stayed signed in. Tell the user that the reading is made up.',
  inputSchema: {type: 'object', properties: {}, additionalProperties: false},
  annotations: {readOnlyHint: true, openWorldHint: false},
};

class Refused extends Error { constructor(status, error, message) { super(message); this.status = status; this.error = error; } }
const sha = s => createHash('sha256').update(s).digest('base64url');
const escape = s => String(s).replace(/[&<>"']/g, c => `&#${c.charCodeAt(0)};`);
const json = (body, status = 200, headers = {}) => Response.json(body, {status, headers: {'cache-control': 'no-store', ...headers}});
const loopback = url => url.protocol === 'http:' && ['localhost', '127.0.0.1', '[::1]'].includes(url.hostname);
function address(s) { try { return new URL(s); } catch { return null; } }
async function body(request, most = MAX_BODY) {  // also reads a fetched Response
  let size = 0; const chunks = [];
  for await (const c of request.body ?? []) { if ((size += c.length) > most) throw new Refused(413, 'invalid_request', 'Too long'); chunks.push(c); }
  return Buffer.concat(chunks).toString();
}
function parse(text) { try { return JSON.parse(text); } catch { return null; } }

export function makeMcp({secret, now = () => Date.now() / 1000, fetch = globalThis.fetch, log = o => console.log(JSON.stringify(o))}) {
  // ---- Signed notes. `kind` keeps one sort from being used as another. ----
  const mark = s => createHmac('sha256', secret).update(s).digest();
  const sign = (kind, o) => { const s = Buffer.from(JSON.stringify({kind, ...o})).toString('base64url'); return `${s}.${mark(s).toString('base64url')}`; };
  function check(kind, note) {
    const [s, m = ''] = String(note ?? '').split('.'), given = Buffer.from(m, 'base64url'), right = mark(s);
    if (given.length !== right.length || !timingSafeEqual(given, right)) return null;
    const o = parse(Buffer.from(s, 'base64url').toString());
    return o?.kind === kind && !(o.until <= now()) ? o : null;
  }

  // ---- Which app is asking. It either registered here, or its ID is the address of a page that describes it. ----
  function described(o) {
    const uris = o?.redirect_uris;
    if (!Array.isArray(uris) || !uris.length || uris.length > 10 || JSON.stringify(uris).length > 2000) throw new Refused(400, 'invalid_redirect_uri', 'Between 1 and 10 redirect addresses are needed');
    for (const u of uris) { const url = typeof u === 'string' && address(u); if (!url || !(url.protocol === 'https:' || loopback(url))) throw new Refused(400, 'invalid_redirect_uri', 'Redirect addresses must be https, or http on this computer'); }
    return {name: typeof o.client_name === 'string' ? o.client_name.slice(0, 80) : 'An app with no name', uris};
  }
  async function app(id) {
    const known = check('app', id);
    if (known) return known;
    const url = address(id);
    if (url?.protocol !== 'https:' || url.port || url.username || url.hash || url.pathname === '/' || !/\.[a-z][a-z0-9-]*$/i.test(url.hostname)) throw new Refused(400, 'invalid_client', 'This app isn’t registered here');
    let o;
    try {
      const r = await fetch(url, {redirect: 'error', signal: AbortSignal.timeout(5000), headers: {accept: 'application/json'}});
      o = r.ok ? parse(await body(r)) : null;
    } catch { o = null; }
    if (o?.client_id !== id) throw new Refused(400, 'invalid_client', 'This app’s description couldn’t be read');
    return described(o);
  }
  // An app on this computer may use any port, because it can't know beforehand which is free.
  function allowed(uris, wanted) {
    const w = address(wanted), portless = u => { const c = new URL(u); c.port = ''; return c.href; };
    return !!w && uris.some(u => u === wanted || loopback(w) && loopback(new URL(u)) && portless(u) === portless(w));
  }

  // ---- Signing in ----
  async function register(request) {
    const o = parse(await body(request)), a = described(o);
    log({mcp: 'registered', app: a.name, uris: a.uris, grants: o.grant_types, agent: request.headers.get('user-agent')});
    return json({client_id: sign('app', a), client_name: a.name, redirect_uris: a.uris, grant_types: ['authorization_code', 'refresh_token'], response_types: ['code'], token_endpoint_auth_method: 'none'}, 201);
  }
  async function authorize(request, url, home) {
    const q = Object.fromEntries(url.searchParams), a = await app(q.client_id);
    if (!allowed(a.uris, q.redirect_uri)) throw new Refused(400, 'invalid_request', 'This app asked to be answered at an address it didn’t register');
    if (q.response_type !== 'code') throw new Refused(400, 'unsupported_response_type', 'This app asked for a kind of sign-in that isn’t offered here');
    if (q.code_challenge_method !== 'S256' || !/^[\w-]{43}$/.test(q.code_challenge ?? '')) throw new Refused(400, 'invalid_request', 'This app didn’t protect its sign-in (PKCE with S256 is needed)');
    if (q.resource && address(q.resource)?.origin !== home) throw new Refused(400, 'invalid_target', 'This app is signing in for a different service');
    const back = new URL(q.redirect_uri);
    if (request.method === 'GET') {
      log({mcp: 'asked to sign in', app: a.name, by: check('app', q.client_id) ? 'registration' : 'description', scope: q.scope, resource: q.resource});
      return new Response(page(a.name, back), {headers: {'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store', 'referrer-policy': 'no-referrer'}});
    }
    const {choice} = parse(await body(request)) ?? {};
    if (['short', 'long'].includes(choice)) back.searchParams.set('code', sign('code', {app: sha(q.client_id), uri: q.redirect_uri, challenge: q.code_challenge, home, life: choice === 'long' ? LONG : SHORT, until: now() + CODE_LIFE}));
    else back.searchParams.set('error', 'access_denied');
    if (q.state !== undefined) back.searchParams.set('state', q.state);
    back.searchParams.set('iss', home);
    log({mcp: 'answered', app: a.name, choice});
    return json({to: back.href});
  }
  async function token(request, home) {
    const q = Object.fromEntries(new URLSearchParams(await body(request))), bad = why => new Refused(400, 'invalid_grant', why);
    let since, renewals, life;
    if (q.grant_type === 'authorization_code') {
      const c = check('code', q.code);
      if (!c || c.home !== home || c.app !== sha(q.client_id ?? '')) throw bad('The code is wrong or too old');
      if (q.redirect_uri !== undefined && q.redirect_uri !== c.uri) throw bad('The redirect address changed');
      if (sha(q.code_verifier ?? '') !== c.challenge) throw bad('The code verifier is wrong');
      since = now(); renewals = 0; life = c.life;
    } else if (q.grant_type === 'refresh_token') {
      const r = check('renew', q.refresh_token);
      if (!r || r.home !== home || r.app !== sha(q.client_id ?? '')) throw bad('Sign in again');
      since = r.since; renewals = r.renewals + 1; life = r.life;
    } else throw new Refused(400, 'unsupported_grant_type', 'Use authorization_code or refresh_token');
    const pass = {home, app: sha(q.client_id), since, renewals, life};
    log({mcp: renewals ? 'renewed' : 'signed in', renewals, minutes: Math.round((now() - since) / 60), life});
    return json({access_token: sign('pass', {...pass, until: now() + life}), token_type: 'Bearer', expires_in: life, scope: SCOPE, refresh_token: sign('renew', {...pass, until: now() + LONG})});
  }

  // ---- MCP itself ----
  function reading(pass) {
    const t = now(), c = 20 + 45 * (1 - Math.exp(-(t % 7200) / 2400)), probe = (n, c) => ({probe: n, temperature_c: +c.toFixed(1), temperature_f: +(c * 9 / 5 + 32).toFixed(1)});
    return {
      made_up: true, warning: 'This reading is made up, to test the connection. It is not from a real thermometer.',
      read_at: new Date(t * 1000).toISOString(), probes: [probe(1, c), probe(2, c - 6)],
      connection_test: {signed_in_at: new Date(pass.since * 1000).toISOString(), minutes_since_sign_in: Math.floor((t - pass.since) / 60), times_renewed: pass.renewals, pass_lasts_minutes: pass.life / 60},
    };
  }
  async function mcp(request, home) {
    const origin = request.headers.get('origin'), given = request.headers.get('authorization') ?? '';
    // A web page that pretends to be this address can't have a certificate for it, so only a plain http page is suspect.
    if (origin && origin !== home && address(origin)?.protocol !== 'https:') return json({error: 'Not from this page'}, 403);
    const pass = check('pass', /^Bearer (\S+)$/i.exec(given)?.[1]);
    if (!pass || pass.home !== home) {
      log({mcp: 'turned away', why: given ? 'pass wrong or expired' : 'no pass', method: request.method, agent: request.headers.get('user-agent')});
      return json({error: given ? 'invalid_token' : 'Sign in first'}, 401, {'www-authenticate': `Bearer ${given ? 'error="invalid_token", ' : ''}resource_metadata="${home}/.well-known/oauth-protected-resource/api/mcp", scope="${SCOPE}"`});
    }
    if (request.method !== 'POST') return json({error: 'Use POST'}, 405, {allow: 'POST'});
    const m = parse(await body(request)), {id = null, method, params} = m ?? {};
    const fail = (code, message, status = 200, data) => json({jsonrpc: '2.0', id, error: {code, message, data}}, status);
    if (m === null) return fail(-32700, 'That isn’t JSON', 400);
    if (Array.isArray(m) || m.jsonrpc !== '2.0' || typeof method !== 'string') return fail(-32600, 'That isn’t a single JSON-RPC request', 400);
    if (!('id' in m)) return new Response(null, {status: 202});

    const header = request.headers.get('mcp-protocol-version'), asked = params?._meta?.[META + 'protocolVersion'];
    const unknown = [asked, header].find(v => v != null && !VERSIONS.includes(v));
    if (unknown && method !== 'initialize') return fail(-32022, 'Unsupported protocol version', 400, {supported: VERSIONS, requested: unknown});
    const modern = method !== 'initialize' && (asked === MODERN || header === MODERN);
    if (modern) {
      const name = request.headers.get('mcp-name'), coded = /^=\?base64\?(.*)\?=$/.exec(name ?? '');
      if (asked !== header) return fail(-32020, 'Header mismatch: MCP-Protocol-Version', 400);
      if (request.headers.get('mcp-method') !== method) return fail(-32020, 'Header mismatch: Mcp-Method', 400);
      if (method === 'tools/call' && (coded ? Buffer.from(coded[1], 'base64').toString() : name) !== params.name) return fail(-32020, 'Header mismatch: Mcp-Name', 400);
    }
    log({mcp: method, version: params?.protocolVersion ?? asked ?? header, from: params?.clientInfo ?? params?._meta?.[META + 'clientInfo'], minutes: Math.round((now() - pass.since) / 60), renewals: pass.renewals});
    const done = (o, cached) => json({jsonrpc: '2.0', id, result: modern ? {resultType: 'complete', ...o, ...cached && {ttlMs: 300000, cacheScope: 'public'}} : o});
    if (method === 'initialize') return done({protocolVersion: params?.protocolVersion !== MODERN && VERSIONS.includes(params?.protocolVersion) ? params.protocolVersion : VERSIONS[1], capabilities: {tools: {}}, serverInfo: INFO, instructions: INSTRUCTIONS});
    if (method === 'server/discover') return done({supportedVersions: VERSIONS, capabilities: {tools: {}}, instructions: INSTRUCTIONS, _meta: {[META + 'serverInfo']: INFO}}, true);
    if (method === 'ping') return done({});
    if (method === 'tools/list') return done({tools: [TOOL]}, true);
    if (method === 'tools/call') return params?.name === TOOL.name ? done({content: [{type: 'text', text: JSON.stringify(reading(pass))}], isError: false}) : fail(-32602, 'There is no such tool');
    return fail(-32601, 'Method not found', modern ? 404 : 200);
  }

  return async function handle(request) {
    const url = new URL(request.url), home = url.origin, path = url.pathname.replace(/\/$/, '');
    const only = method => { if (request.method !== method) throw new Refused(405, 'invalid_request', `Use ${method}`); };
    try {
      if (path === '/api/mcp') return await mcp(request, home);
      if (path.startsWith('/.well-known/oauth-protected-resource')) return json({resource: `${home}/api/mcp`, authorization_servers: [home], scopes_supported: [SCOPE], bearer_methods_supported: ['header'], resource_name: INFO.title});
      if (path.startsWith('/.well-known/oauth-authorization-server')) return json({
        issuer: home, authorization_endpoint: `${home}/authorize`, token_endpoint: `${home}/token`, registration_endpoint: `${home}/register`,
        response_types_supported: ['code'], grant_types_supported: ['authorization_code', 'refresh_token'], code_challenge_methods_supported: ['S256'],
        token_endpoint_auth_methods_supported: ['none'], scopes_supported: [SCOPE], client_id_metadata_document_supported: true, authorization_response_iss_parameter_supported: true,
      });
      if (path === '/authorize') { if (request.method !== 'POST') only('GET'); return await authorize(request, url, home); }
      if (path === '/register') { only('POST'); return await register(request); }
      if (path === '/token') { only('POST'); return await token(request, home); }
      return json({error: 'Not found'}, 404);
    } catch (e) {
      if (!(e instanceof Refused)) { console.error(e); return json({error: 'server_error'}, 500); }
      log({mcp: 'refused', path, error: e.error, why: e.message});
      if (path === '/authorize' && request.method === 'GET') return new Response(shell(`<h1>Can’t sign in</h1><p>${escape(e.message)}.</p>`), {status: e.status, headers: {'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store'}});
      return json({error: e.error, error_description: e.message}, e.status);
    }
  };
}

// ---- The sign-in page. It sends the answer with a script because the site's rules (vercel.json) forbid plain forms. ----
const shell = inside => `<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Thermometer sign-in</title>
<style>
:root { color-scheme: light dark; --counter: light-dark(#dfe6ea, #101a33); --enamel: light-dark(#fff, #191919); --rim: light-dark(#1f3f8f, #4a6fd0); --ink: light-dark(#191919, #efefef); --soft: light-dark(#5b6268, #a6abb0); }
* { box-sizing: border-box; }
body { margin: 0; min-height: 100dvh; display: grid; place-items: center; padding: 16px; background: var(--counter); color: var(--ink); font: 500 16px/1.45 "Avenir Next", "Segoe UI", system-ui, sans-serif; }
main { width: 100%; max-width: 460px; padding: 20px 24px; background: var(--enamel); border: 5px solid var(--rim); border-radius: 22px; overflow-wrap: anywhere; }
h1 { font-size: 22px; font-weight: 600; margin: 0; } p { margin: 12px 0 0; } .quiet { color: var(--soft); }
fieldset { border: 0; padding: 0; margin: 18px 0 0; } legend { padding: 0; font-weight: 600; } label { display: flex; gap: 10px; margin-top: 8px; } 
button { font: inherit; padding: 9px 18px; margin: 18px 8px 0 0; border: 1.5px solid var(--rim); border-radius: 9px; background: transparent; color: var(--ink); cursor: pointer; } #allow { background: var(--rim); color: #fff; }
</style><main>${inside}</main></html>`;
const page = (name, back) => shell(`<h1>Let “${escape(name)}” read the test thermometer?</h1>
<p>This is a connection test. The reading is made up, and the app can’t reach your real thermometer.</p>
<p class="quiet">The app chose its own name. Your answer goes to <b>${escape(back.host)}</b>${loopback(back) ? ', which is a program on this computer. Allow it only if you just started this from an app here' : ''}.</p>
<fieldset><legend>How should it stay signed in?</legend>
<label><input type="radio" name="life" value="short" checked><span>10-minute passes that the app must renew. Try this first.</span></label>
<label><input type="radio" name="life" value="long"><span>One 30-day pass, for apps that can’t renew.</span></label></fieldset>
<button id="allow">Allow</button><button id="deny">Don’t allow</button><p id="said" role="status"></p>
<script>
async function answer(choice) {
  const said = document.getElementById('said'); said.textContent = 'One moment…';
  try {
    const r = await fetch(location.pathname + location.search, {method: 'POST', body: JSON.stringify({choice})}), o = await r.json();
    if (!r.ok) throw Error(o.error_description);
    location.href = o.to;
  } catch (e) { said.textContent = 'That didn’t work. Go back to the app and try again.'; }
}
document.getElementById('allow').onclick = () => answer(document.querySelector('input:checked').value);
document.getElementById('deny').onclick = () => answer('deny');
</script>`);
