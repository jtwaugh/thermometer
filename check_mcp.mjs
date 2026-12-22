// Signs one made-up app in to a home, reads a made-up browser's thermometer, and removes the app. Usage: node check_mcp.mjs
import {createHash} from 'node:crypto';
import {makeHomes} from './home.mjs';
import {makeMcp} from './mcp.mjs';
import {memoryStore} from './share.mjs';

let time = 1e9, failed = false, meanwhile = () => {};
const now = () => time, store = memoryStore(), homes = makeHomes({store, now, sleep: async () => meanwhile()});
const site = 'https://x.test', back = 'https://app.test/back', verifier = 'v'.repeat(43), handle = makeMcp({secret: 'test', homes, now, log() {}});
const send = (path, body, headers) => handle(new Request(site + path, {method: 'POST', body, headers}));
const ask = async (what, me, more) => { const r = await homes.handle(new Request(site + '/api/home', {method: 'POST', body: JSON.stringify({do: what, me, ...more})})); return r.ok ? r.json() : r.status; };
function expect(what, got, want) { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed = true; console.log(ok ? 'pass ' : 'FAIL ', what, ok ? '' : `\n  got  ${JSON.stringify(got)}\n  want ${JSON.stringify(want)}`); }

const {client_id} = await (await send('/register', JSON.stringify({client_name: 'Test', redirect_uris: [back]}))).json();
const page = uri => '/authorize?' + new URLSearchParams({response_type: 'code', client_id, redirect_uri: uri, code_challenge: createHash('sha256').update(verifier).digest('base64url'), code_challenge_method: 'S256', state: 's'});
const allow = async (more, uri = back) => { const r = await send(page(uri), JSON.stringify({choice: 'allow', ...more})); return r.ok ? new URL((await r.json()).to).searchParams.get('code') : r.status; };
const token = async o => { const r = await send('/token', new URLSearchParams({client_id, ...o})); return r.ok ? r.json() : r.status; };
const use = async (pass, name, args) => { const r = await send('/api/mcp', JSON.stringify({jsonrpc: '2.0', id: 1, method: 'tools/call', params: {name, arguments: args}}), {authorization: `Bearer ${pass}`}); return r.ok ? JSON.parse((await r.json()).result.content[0].text) : r.status; };

const {me} = await ask('start', undefined, {name: 'Kitchen'}), pair = (await ask('pair', me)).code;
expect('a code is never sent to an address the app didn’t register', await allow({me}, 'https://evil.test/'), 400);
expect('nobody gets in without a code from the owner', [await allow({}), await allow({code: 'AAAABBBB'})], [404, 404]);
const code = await allow({code: pair.toLowerCase()});
expect('the owner’s code works once', await allow({code: pair}), 404);
expect('a stolen sign-in is useless without its verifier', await token({grant_type: 'authorization_code', code, code_verifier: 'wrong'}), 400);
const first = await token({grant_type: 'authorization_code', code, code_verifier: verifier});

const sender = await ask('join', undefined, {code: (await use(first.access_token, 'start_session')).link.split('#ai-')[1], name: 'Smoker'});
const push = more => ask('push', sender.me, {state: {connection: 'connected', reading: {time: 5, age: 2, battery: 90, probes: [60, null]}}, readings: [[5, 60, null]], ...more});
await push();
let asked = [];
meanwhile = async () => { const {ask: a} = await push(); asked.push(a?.path, a?.body.by); if (a) await push({did: {id: a.id, error: ''}}); };
const lit = await use(first.access_token, 'light_screen');
expect('an app lights the screen once, and hears that it lit', [lit.result, asked, !!(await push()).ask], ['The screen lit up', ['backlight', undefined], false]);
asked = [];
const alarm = () => use(first.access_token, 'set_alarm', {probe: 1, mode: 'target', high_c: 60}), refusal = await alarm();
await ask('control', me, {on: true});
const set = await alarm();
expect('an app changes alarms only once the owner allows it', [/hasn’t let/.test(JSON.stringify(refusal)), await ask('control', sender.me, {on: true}), set.result, asked], [true, 403, 'The thermometer confirmed the alarm', ['alarm', 'Test']]);
const app = (name, args) => use(first.access_token, name, args), pork = {food: 'Pork', cut: 'Shoulder', probe_1: {place: 'Center', alarm: 'target', high_c: 93}};
const before = await app('save_setup', pork), mine = {id: crypto.randomUUID(), setup: crypto.randomUUID(), made: time + 50, meat: 'Pork', cut: 'Belly', roles: ['Center', ''], alarms: [{mode: 'target', high: 90}, {mode: 'off'}], rest: 10, notes: 'Mine'};
const {setups: on} = await ask('setups', me, {on: true}), {want} = await ask('sync', me, {have: [mine.id]}), {n} = await ask('sync', me, {have: [mine.id], versions: [mine]});
const next = await app('save_setup', {from_version: mine.id, probe_1: {place: 'Center', alarm: 'target', high_c: 60}, notes: 'Lower'}), back2 = await ask('sync', me, {have: [mine.id]});
expect('an app adds a version only once the owner shares setups, and the owner gets it', [/hasn’t shared/.test(before.error), on, want, n, next.version, next.warnings.length, next.rest_minutes, back2.versions.map(v => [v.setup === mine.setup, v.alarms[0].high, v.by]), await ask('sync', sender.me, {have: []})],
  [true, {n: 0}, [mine.id], 1, 2, 1, 10, [[true, 60, 'Test']], 403]);
expect('it finds every version', [(await app('read_setups', {search: 'pork belly'})).setups.map(s => s.versions), (await app('read_setups', {setup_id: mine.setup})).versions.map(v => v.notes)], [[2], ['Mine', 'Lower']]);
asked = [];
let sentCook;
meanwhile = async () => { const {ask: a} = await push(); if (a) { sentCook = [a.path, a.body.version.id === next.version_id]; await push({did: {id: a.id, error: ''}}); } };
expect('it starts a cook from one', [/recorded/.test((await app('start_cook', {version_id: next.version_id})).result), sentCook], [true, ['cook', true]]);
meanwhile = () => {};
time += 40;
const seen = await use(first.access_token, 'read_temperatures', {thermometer: 'smoker'});
expect('an app reads the thermometer, and hears that the reading is old', [seen.probes[0].temperature_f, seen.reading_age_seconds, !!seen.warning], [140, 42, true]);
expect('a browser that opened the app’s link can’t let others in', [await ask('pair', sender.me), await allow({me: sender.me})], [403, 403]);

const renew = note => token({grant_type: 'refresh_token', refresh_token: note}), second = await renew(first.refresh_token);
time += 61;
expect('a renewal note used again later signs the app out', [await renew(first.refresh_token), await use(second.access_token, 'find_thermometers')], [400, 401]);
const third = await token({grant_type: 'authorization_code', code: await allow({me}), code_verifier: verifier}), {apps} = await ask('list', me);
await ask('remove', me, {app: apps[0].id});
expect('a removed app is out at once', [apps.length, await use(third.access_token, 'find_thermometers'), await renew(third.refresh_token)], [1, 401, 400]);
expect('unsharing setups deletes them', [(await ask('setups', me, {on: false})).setups, [...store.files.keys()].filter(k => k.endsWith('/setups'))], [null, []]);
await ask('stop', me);
expect('turning it off deletes everything', [...store.files.keys()].filter(k => !k.startsWith('temp/rate/')), []);
process.exit(failed ? 1 : 0);
