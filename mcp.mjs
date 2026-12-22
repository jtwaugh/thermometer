// MCP over the internet: lets an AI app such as Muse read a thermometer that a browser tab or the Mac app is connected to,
// and light up its screen. It can change alarms only while the user allows that, and it can't change other settings.
// api/mcp.mjs runs it on Vercel, web.mjs runs it locally. home.mjs keeps the readings and the list of apps that signed in.
//
// Codes and passes are signed notes that name an app in a home. The home is looked up on every request, so removing the app
// there ends its passes at once. A sign-in code and each renewal note work once.
//
// Follows https://modelcontextprotocol.io/specification/2026-07-28, and answers older apps that open with `initialize`.
import {createHash, createHmac, timingSafeEqual} from 'node:crypto';
import {Refused as Unwelcome} from './share.mjs';

const MODERN = '2026-07-28', VERSIONS = [MODERN, '2025-11-25', '2025-06-18', '2025-03-26'];
const CODE_LIFE = 60, PASS_LIFE = 30 * 86400, RENEW_LIFE = 180 * 86400;  // seconds. A pass can be long because it is looked up each time, and some apps may never renew
const STALE = 30;  // seconds, as on the page
const MAX_BODY = 64 * 1024, SCOPE = 'read';
const META = 'io.modelcontextprotocol/';
const INFO = {name: 'thermometer', title: 'ThermoScan', version: '1.0'};
const INSTRUCTIONS = `Reads kitchen thermometers with two probes, through a browser tab or the Mac app ThermoScan, which stays connected to each one over Bluetooth.
Start with find_thermometers. If the one the user means isn't there, say which ones are and ask; don't pick another. If it's there but not connected, and it is on a Mac, use connect_thermometer. If there are none, use start_session and give the user the link.
Always say how old a reading is when it is over ${STALE} seconds, and never call an old one current. You can light up the thermometer's screen. You can set or snooze alarms only if the user has turned that on, and only do it when they ask. Other settings can't be changed here.`;
const WHICH = {thermometer: {type: 'string', maxLength: 60, description: 'Its name from find_thermometers, such as "Kitchen". May be left out if there is only one.'}};
const celsius = what => ({type: 'number', minimum: 0, maximum: 300, description: `${what}, in °C`});
const tool = (name, title, description, properties = {}, readOnlyHint = true, required) => ({name, title, description, inputSchema: {type: 'object', properties, ...required && {required}, additionalProperties: false}, annotations: {readOnlyHint, destructiveHint: false, openWorldHint: false}});
const TOOLS = [
  tool('find_thermometers', 'Find thermometers', 'Lists the user’s thermometers by name, and whether each is connected right now.'),
  tool('read_temperatures', 'Read temperatures', 'The latest temperature of both probes, with their alarms, the battery and the connection. Check reading_age_seconds before calling a temperature current.', WHICH),
  tool('read_history', 'Read temperature history', 'Past temperatures of both probes, oldest first, from the last 12 hours at most. A long period is thinned out to about 120 readings.', {...WHICH, minutes: {type: 'number', exclusiveMinimum: 0, maximum: 720, description: 'How far back to go. The default is 60.'}}),
  tool('light_screen', 'Light up the screen', 'Lights up the thermometer’s own screen for a moment, so that it can be read in the dark or found. It can take about 15 seconds.', WHICH, false),
  tool('set_alarm', 'Set an alarm', 'Sets or turns off one probe’s alarm on the thermometer. It replaces that probe’s alarm, and is read back from the thermometer before this answers. A target rings at or above high_c. A range rings when the temperature leaves low_c to high_c. It works only if the user has let AI apps change alarms. It can take about 15 seconds.',
    {...WHICH, probe: {type: 'integer', enum: [1, 2]}, mode: {type: 'string', enum: ['off', 'target', 'range']}, high_c: celsius('The target, or the top of the range'), low_c: celsius('The bottom of the range')}, false, ['probe', 'mode']),
  tool('snooze', 'Snooze', 'Silences the alarm that is ringing on the thermometer. The alarm stays set. It works only if the user has let AI apps change alarms.', WHICH, false),
  tool('connect_thermometer', 'Connect a thermometer', 'Asks the user’s Mac to connect to its thermometer, or to look for one nearby if it has none. If several are in range, it lists them: ask the user which one, then call this again with which. It can take 45 seconds. Works only for a thermometer that find_thermometers shows on a Mac.',
    {...WHICH, which: {type: 'string', maxLength: 60, description: 'The thermometer to connect to, as an earlier answer named it. Leave it out at first.'}}, false),
  tool('start_session', 'Get a link to connect a thermometer', 'Makes a link that the user opens on a computer or Android phone near the thermometer, to connect it. Only a person can do that part. Use it when find_thermometers doesn’t show the one they want. Each link replaces the last.', {}, false),
];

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

export function makeMcp({secret, homes, now = () => Date.now() / 1000, fetch = globalThis.fetch, log = o => console.log(JSON.stringify(o))}) {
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
  async function authorize(request, url, site) {
    const q = Object.fromEntries(url.searchParams), a = await app(q.client_id);
    if (!allowed(a.uris, q.redirect_uri)) throw new Refused(400, 'invalid_request', 'This app asked to be answered at an address it didn’t register');
    if (q.response_type !== 'code') throw new Refused(400, 'unsupported_response_type', 'This app asked for a kind of sign-in that isn’t offered here');
    if (q.code_challenge_method !== 'S256' || !/^[\w-]{43}$/.test(q.code_challenge ?? '')) throw new Refused(400, 'invalid_request', 'This app didn’t protect its sign-in (PKCE with S256 is needed)');
    if (q.resource && address(q.resource)?.origin !== site) throw new Refused(400, 'invalid_target', 'This app is signing in for a different service');
    const back = new URL(q.redirect_uri);
    if (request.method === 'GET') {
      log({mcp: 'asked to sign in', app: a.name, by: check('app', q.client_id) ? 'registration' : 'description', scope: q.scope, resource: q.resource});
      return new Response(page(a.name, back), {headers: {'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store', 'referrer-policy': 'no-referrer'}});
    }
    const {choice, me, code} = parse(await body(request)) ?? {};
    if (choice === 'allow') {
      const {id, app} = await homes.allow({me, code}, a.name, request.headers.get('x-real-ip') ?? '');
      back.searchParams.set('code', sign('code', {id, app, client: sha(q.client_id), uri: q.redirect_uri, challenge: q.code_challenge, site, until: now() + CODE_LIFE}));
    }
    else back.searchParams.set('error', 'access_denied');
    if (q.state !== undefined) back.searchParams.set('state', q.state);
    back.searchParams.set('iss', site);
    log({mcp: 'answered', app: a.name, choice});
    return json({to: back.href});
  }
  async function token(request, site) {
    const q = Object.fromEntries(new URLSearchParams(await body(request))), bad = why => new Refused(400, 'invalid_grant', why);
    const code = q.grant_type === 'authorization_code';
    if (!code && q.grant_type !== 'refresh_token') throw new Refused(400, 'unsupported_grant_type', 'Use authorization_code or refresh_token');
    const c = code ? check('code', q.code) : check('renew', q.refresh_token);
    if (!c || c.site !== site || c.client !== sha(q.client_id ?? '')) throw bad('Sign in again');
    if (code && q.redirect_uri !== undefined && q.redirect_uri !== c.uri) throw bad('The redirect address changed');
    if (code && sha(q.code_verifier ?? '') !== c.challenge) throw bad('The code verifier is wrong');
    const n = await homes.renew(c.id, c.app, code ? 0 : c.n);
    if (!n) throw bad('Sign in again');
    log({mcp: code ? 'signed in' : 'renewed', n});
    const pass = {site, id: c.id, app: c.app, client: c.client};
    return json({access_token: sign('pass', {...pass, until: now() + PASS_LIFE}), token_type: 'Bearer', expires_in: PASS_LIFE, scope: SCOPE, refresh_token: sign('renew', {...pass, n, until: now() + RENEW_LIFE})});
  }

  // ---- MCP itself ----
  const f = c => c == null ? null : +(c * 9 / 5 + 32).toFixed(1);
  const SAID = {off: 'The page is open but not connected to the thermometer. The user needs to click Connect thermometer there', blocked: 'That browser can’t use Bluetooth right now', choosing: 'The user is choosing the thermometer on the page', connecting: 'The page is connecting to the thermometer', lost: 'The page lost contact with the thermometer. It may be off or out of range'};
  const SAID_MAC = {off: 'The Mac app is running but not connected to a thermometer. Use connect_thermometer', blocked: 'That Mac can’t use Bluetooth right now', choosing: 'The user is choosing the thermometer on the Mac', connecting: 'The Mac is looking for the thermometer. It may be off or out of range', lost: 'The Mac lost contact with the thermometer. It may be off or out of range'};
  const alarmOf = a => a.mode === 'off' ? {mode: 'off'} : {mode: a.mode, high_c: a.high, high_f: f(a.high), ...a.mode === 'range' && {low_c: a.low, low_f: f(a.low)}};
  function status({live, quiet}) {  // what is wrong, if anything, and how old the reading is by this service's clock
    const r = live.reading, away = quiet > 90, age = r && Math.round(quiet + (r.age ?? 0));
    const problem = away ? live.mac ? 'The Mac connected to this thermometer has gone quiet. It may be asleep, offline, or not running ThermoScan' : 'The browser connected to this thermometer has gone quiet. It may be asleep, offline, closed, or waiting to be connected to the thermometer again' : (live.mac ? SAID_MAC : SAID)[live.connection];
    return {connection: away ? 'lost' : live.connection, ...problem && {problem}, reading_age_seconds: age, ...!r ? {warning: 'There is no reading yet'} : age > STALE && {warning: 'The latest reading is old, so the temperatures may have changed since'}};
  }
  async function use(name, args, {id}, {home, name: by}, site) {
    if (name === 'start_session') {
      const {code, seconds} = await homes.link(id, by);
      return {link: `${site}/#ai-${code}`, works_for_minutes: seconds / 60, works_once: true,
        tell_the_user: 'Open the link in Chrome or Edge, on a computer or Android phone within Bluetooth range of the thermometer. Click Allow, then Choose thermometer, and pick it in the browser’s list. Keep that page open. Then ask me again.'};
    }
    const all = await homes.thermometers(id, home);
    if (name === 'find_thermometers') return {thermometers: all.map(t => ({name: t.name, model: t.live.name || null, through: t.on, ...status(t)})), ...!all.length && {next: 'Nothing has sent readings in the last two hours. Use start_session to get a link, or ask the user to open the page and connect, or to wake the Mac that runs ThermoScan.'}};
    const same = s => s.trim().toLowerCase(), names = all.map(t => t.name).join(', ');
    if (args.thermometer !== undefined && typeof args.thermometer !== 'string') throw new Unwelcome(400, 'thermometer must be a name');
    const t = args.thermometer ? all.find(t => same(t.name) === same(args.thermometer)) : all.length === 1 ? all[0] : null;
    if (!all.length) throw new Unwelcome(404, 'No thermometer has been connected in the last two hours. Use start_session to get a link for the user to open');
    if (!t) throw new Unwelcome(404, args.thermometer ? `There is no thermometer with that name. There is: ${names}. Ask the user which one they mean` : `There are several: ${names}. Say which one`);
    const {live, quiet} = t, r = live.reading, out = {thermometer: t.name, ...status(t)};
    if (name === 'connect_thermometer') {
      if (args.which !== undefined && typeof args.which !== 'string') throw new Unwelcome(400, 'which must be a name');
      if (!live.mac) throw new Unwelcome(409, out.connection === 'connected' ? 'It is already connected' : 'Only a person can connect this one, because browsers ask for a click. The user needs to click Connect thermometer on the page');
      if (quiet > 90) throw new Unwelcome(409, `It can’t be connected now. ${out.problem}`);
      const sent = await homes.ask(id, t.device, 'connect', {which: args.which});
      return {thermometer: t.name, model: sent.name || null, result: 'It is connected. The first reading can take a few seconds'};
    }
    if (['light_screen', 'set_alarm', 'snooze'].includes(name)) {
      if (out.connection !== 'connected') throw new Unwelcome(409, `That can’t be done now. ${out.problem ?? 'The thermometer isn’t connected'}`);
      if (name === 'light_screen') { await homes.ask(id, t.device, 'backlight'); return {thermometer: t.name, result: 'The screen lit up'}; }
      if (name === 'snooze') { await homes.ask(id, t.device, 'snooze', {by}); return {thermometer: t.name, result: 'The alarm was silenced. It stays set'}; }
      const {probe, mode, high_c: high, low_c: low} = args, temp = v => typeof v === 'number' && v >= 0 && v <= 300;
      if (![1, 2].includes(probe)) throw new Unwelcome(400, 'probe must be 1 or 2');
      if (!['off', 'target', 'range'].includes(mode)) throw new Unwelcome(400, 'mode must be off, target or range');
      if (mode !== 'off' && !temp(high) || mode === 'range' && !(temp(low) && low < high)) throw new Unwelcome(400, 'Give high_c between 0 and 300, and for a range a low_c below it');
      const sent = await homes.ask(id, t.device, 'alarm', {probe, mode, high, low, by});
      return {thermometer: t.name, probe, alarm: alarmOf(sent.alarms[probe - 1]), result: 'The thermometer confirmed the alarm'};
    }
    if (name === 'read_history') {
      const minutes = args.minutes ?? 60;
      if (!(typeof minutes === 'number' && minutes > 0 && minutes <= 720)) throw new Unwelcome(400, 'minutes must be above 0 and at most 720');
      const ahead = r ? r.time + quiet + (r.age ?? 0) - now() : 0;  // how far that computer's clock is from this one
      const rows = live.past.map(([t, a, b]) => [t - ahead, a, b]).filter(p => p[0] > now() - minutes * 60), step = Math.ceil(rows.length / 120) || 1;
      return {...out, readings: rows.filter((_, i) => (rows.length - 1 - i) % step === 0).map(([t, a, b]) => ({time: new Date(t * 1000).toISOString(), probe_1_c: a, probe_1_f: f(a), probe_2_c: b, probe_2_f: f(b)}))};
    }
    return {...out, battery_percent: r?.battery ?? null, display_units: live.units, probes: [1, 2].map(p => {
      const c = r?.probes[p - 1] ?? null, a = live.alarms[p - 1];
      return {probe: p, temperature_c: c, temperature_f: f(c), ringing: !!r?.ringing.includes(p), ...r && c == null && {note: 'Not plugged in'},
        ...live.connection === 'connected' && {alarm: alarmOf(a)}};
    })};
  }
  async function mcp(request, site) {
    const origin = request.headers.get('origin'), given = request.headers.get('authorization') ?? '';
    // A web page that pretends to be this address can't have a certificate for it, so only a plain http page is suspect.
    if (origin && origin !== site && address(origin)?.protocol !== 'https:') return json({error: 'Not from this page'}, 403);
    const pass = check('pass', /^Bearer (\S+)$/i.exec(given)?.[1]), me = pass?.site === site && await homes.look(pass.id, pass.app);
    if (!me) {
      log({mcp: 'turned away', why: given ? 'pass wrong, expired or removed' : 'no pass', method: request.method, agent: request.headers.get('user-agent')});
      return json({error: given ? 'invalid_token' : 'Sign in first'}, 401, {'www-authenticate': `Bearer ${given ? 'error="invalid_token", ' : ''}resource_metadata="${site}/.well-known/oauth-protected-resource/api/mcp", scope="${SCOPE}"`});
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
    log({mcp: method, version: params?.protocolVersion ?? asked ?? header, from: params?.clientInfo ?? params?._meta?.[META + 'clientInfo'], tool: TOOLS.find(t => t.name === params?.name)?.name});
    const done = (o, cached) => json({jsonrpc: '2.0', id, result: modern ? {resultType: 'complete', ...o, ...cached && {ttlMs: 300000, cacheScope: 'public'}} : o});
    if (method === 'initialize') return done({protocolVersion: params?.protocolVersion !== MODERN && VERSIONS.includes(params?.protocolVersion) ? params.protocolVersion : VERSIONS[1], capabilities: {tools: {}}, serverInfo: INFO, instructions: INSTRUCTIONS});
    if (method === 'server/discover') return done({supportedVersions: VERSIONS, capabilities: {tools: {}}, instructions: INSTRUCTIONS, _meta: {[META + 'serverInfo']: INFO}}, true);
    if (method === 'ping') return done({});
    if (method === 'tools/list') return done({tools: TOOLS}, true);
    if (method === 'tools/call') {
      if (!TOOLS.some(t => t.name === params?.name)) return fail(-32602, 'There is no such tool');
      const say = (o, isError) => done({content: [{type: 'text', text: JSON.stringify(o)}], isError});
      try { return say(await use(params.name, params.arguments ?? {}, pass, me, site), false); }
      catch (e) { if (e instanceof Unwelcome) return say({error: e.message}, true); throw e; }
    }
    return fail(-32601, 'Method not found', modern ? 404 : 200);
  }

  return async function handle(request) {
    const url = new URL(request.url), site = url.origin, path = url.pathname.replace(/\/$/, '');
    const only = method => { if (request.method !== method) throw new Refused(405, 'invalid_request', `Use ${method}`); };
    try {
      if (path === '/api/mcp') return await mcp(request, site);
      if (path.startsWith('/.well-known/oauth-protected-resource')) return json({resource: `${site}/api/mcp`, authorization_servers: [site], scopes_supported: [SCOPE], bearer_methods_supported: ['header'], resource_name: INFO.title});
      if (path.startsWith('/.well-known/oauth-authorization-server')) return json({
        issuer: site, authorization_endpoint: `${site}/authorize`, token_endpoint: `${site}/token`, registration_endpoint: `${site}/register`,
        response_types_supported: ['code'], grant_types_supported: ['authorization_code', 'refresh_token'], code_challenge_methods_supported: ['S256'],
        token_endpoint_auth_methods_supported: ['none'], scopes_supported: [SCOPE], client_id_metadata_document_supported: true, authorization_response_iss_parameter_supported: true,
      });
      if (path === '/authorize') { if (request.method !== 'POST') only('GET'); return await authorize(request, url, site); }
      if (path === '/register') { only('POST'); return await register(request); }
      if (path === '/token') { only('POST'); return await token(request, site); }
      return json({error: 'Not found'}, 404);
    } catch (e) {
      if (e instanceof Unwelcome) return json({error: 'access_denied', error_description: e.message}, e.status);  // from home.mjs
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
h2 { font-size: 16px; font-weight: 600; margin: 18px 0 0; } h2 + p { margin-top: 4px; } [hidden] { display: none !important; } ul { margin: 4px 0 0; padding-left: 22px; }
input { width: 100%; font: inherit; font-size: 19px; padding: 7px 10px; margin-top: 8px; color: var(--ink); background: transparent; border: 1.5px solid var(--soft); border-radius: 9px; }
button { font: inherit; padding: 9px 18px; margin: 18px 8px 0 0; border: 1.5px solid var(--rim); border-radius: 9px; background: transparent; color: var(--ink); cursor: pointer; } .main { background: var(--rim); color: #fff; }
</style><main>${inside}</main></html>`;
const page = (name, back) => shell(`<h1>Let “${escape(name)}” read your thermometer?</h1>
<p>It can read:</p>
<ul><li>Temperatures, including the last 12 hours</li><li>Alarms, battery level, and the thermometer’s name and model</li></ul>
<p>It can also light up the thermometer’s screen, and ask your Mac to connect to it. It can change alarms only while you allow that under <b>AI apps</b>, and it can’t change other settings. What it reads goes to the company behind the app. You can remove it there at any time.</p>
<p class="quiet">The app chose its own name. Your answer goes to <b>${escape(back.host)}</b>${loopback(back) ? ', which is a program on this computer. Allow it only if you just started this from an app here' : ''}.</p>
<div id="known" hidden><button class="main" id="allow">Allow</button></div>
<div id="stranger" hidden>
<h2>Already use AI apps with your thermometer?</h2>
<p>On the browser where you turned them on, open <b>AI apps</b> and click <b>Get a code</b>.</p>
<input id="code" aria-label="Code" placeholder="ABCD-EFGH" autocomplete="off" autocapitalize="characters" spellcheck="false">
<button class="main" id="withCode">Allow with this code</button>
<h2>First time?</h2>
<p>Turn on AI apps in this browser. You manage them from here, and the app gives you a link to connect the thermometer.</p>
<button id="fresh">Turn on and allow</button>
</div>
<button id="deny">Don’t allow</button><p id="said" role="status"></p>
<script>
const $ = id => document.getElementById(id);
let mine = null; try { mine = JSON.parse(localStorage.getItem('home')); } catch {}
const show = known => { $('known').hidden = !known; $('stranger').hidden = known; };
show(mine?.role === 'owner');
async function send(to, body) {
  const r = await fetch(to, {method: 'POST', body: JSON.stringify(body)}), o = await r.json();
  if (!r.ok) throw Object.assign(Error(o.error_description ?? o.error), {status: r.status});
  return o;
}
async function answer(more) {
  for (const b of document.querySelectorAll('button')) b.disabled = true;
  $('said').textContent = 'One moment…';
  try { location.href = (await send(location.pathname + location.search, typeof more === 'function' ? await more() : more)).to; }
  catch (e) {
    if (e.status === 410) show(false);
    $('said').textContent = e.status ? e.message + '.' : 'That didn’t work. Check the internet connection and try again.';
    for (const b of document.querySelectorAll('button')) b.disabled = false;
  }
}
$('allow').onclick = () => answer({choice: 'allow', me: mine.me});
$('withCode').onclick = () => answer({choice: 'allow', code: $('code').value});
$('fresh').onclick = () => answer(async () => {
  if (mine?.role === 'sender') throw Object.assign(Error('This browser already sends readings to AI apps that were allowed elsewhere. Use a code from there'), {status: 409});
  const {me, role} = await send('/api/home', {do: 'start'});
  mine = {me, role}; localStorage.setItem('home', JSON.stringify(mine)); show(true);
  return {choice: 'allow', me};
});
$('deny').onclick = () => answer({choice: 'deny'});
</script>`);
