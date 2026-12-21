// Runs one shared cook through share.mjs, with a laptop, a phone, a friend, and a fake clock and push service. Usage: node check_share.mjs
import {createECDH} from 'node:crypto';
import {encrypt, makeShare, memoryStore} from './share.mjs';

let time = 1e9, sleepers = [], sent = 0, failed = false;
const settle = () => new Promise(r => setTimeout(r, 20)), store = memoryStore();
async function pass(seconds) { for (const end = time + seconds; time < end;) { time++; const due = sleepers.filter(s => s.at <= time); sleepers = sleepers.filter(s => s.at > time); due.forEach(s => s.wake()); if (due.length) await settle(); } }
const share = makeShare({store, later: p => p.catch(e => { failed = true; console.error(e); }), now: () => time, sleep: s => new Promise(wake => sleepers.push({at: time + s, wake})), fetch: async () => { sent++; return {status: 201}; }});
async function ask(what, me, more) {
  const r = await share(new Request('http://x/api/share', {method: 'POST', body: JSON.stringify({do: what, me, ...more})})), o = await r.json();
  return r.ok ? o : r.status;
}
function expect(what, got, want) { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed = true; console.log(ok ? 'pass ' : 'FAIL ', what, ok ? '' : `\n  got  ${JSON.stringify(got)}\n  want ${JSON.stringify(want)}`); }

const {me: laptop, view} = await ask('start'), {code} = await ask('invite', laptop, {role: 'owner'});
const phone = (await ask('join', undefined, {code: code.toLowerCase()})).me, friend = (await ask('join', undefined, {code: view})).me;
expect('a phone’s code works once', await ask('join', undefined, {code}), 404);
expect('a friend can only watch', await ask('change', friend, {path: 'snooze'}), 403);

let n = 0;
const push = (probe, more) => ask('push', laptop, {state: {connection: 'connected', reading: {time, battery: 90, probes: [probe, null]}, alarms: [{probe: 1, mode: 'target', high: 60}]}, readings: Array.from({length: 400}, () => [++n, probe, null]), ...more});
const ecdh = createECDH('prime256v1'); ecdh.generateKeys();
await ask('alerts', phone, {to: {endpoint: 'https://web.push.apple.com/x', keys: {p256dh: ecdh.getPublicKey('base64url'), auth: Buffer.alloc(16).toString('base64url')}}});
const counts = [sent];
for (const probe of [40, 56, 57, 60, 61]) { await pass(5); await push(probe); await settle(); counts.push(sent); }
await pass(95); counts.push(sent);
expect('alerts are sent once each: test, early, target, lost contact', counts, [1, 1, 2, 2, 3, 3, 4]);
expect('a device that joins late gets every reading in order', (await ask('read', friend, {from: 450})).readings.map(r => r[0]), Array.from({length: 1550}, (_, i) => i + 451));

const {change} = await ask('change', phone, {path: 'units', body: {units: 'F'}}), [asked] = (await push(50)).changes;
const early = (await ask('read', phone, {changes: [change]})).results;
await push(50, {done: {[asked.id]: ''}});
expect('a change counts only once the laptop confirms it', [early, (await ask('read', phone, {changes: [change]})).results], [{}, {[change]: ''}]);
await ask('change', phone, {path: 'snooze'}); await pass(31);
expect('a change isn’t applied late', (await push(50)).changes, []);

await ask('remove', laptop, {device: friend.device});
expect('a removed friend is out, and so is the old link', [await ask('read', friend), await ask('join', undefined, {code: view})], [410, 404]);
await ask('stop', laptop);
expect('stopping deletes everything', [await ask('read', phone), [...store.files.keys()].filter(k => !/^temp\/rate|^push-key/.test(k))], [410, []]);

const key = s => Buffer.from(s, 'base64url'), mine = createECDH('prime256v1'); mine.setPrivateKey(key('yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw'));  // the example in RFC 8291, as in check.swift
expect('encrypts alerts the way phones expect', encrypt(Buffer.from('When I grow up, I want to be a watermelon'), key('BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4'), key('BTBZMqHH6r4Tts7J_aSIgg'), mine, key('DGv6ra1nlYgDCS1FRnbzlw')).toString('base64url'),
  'DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN');
process.exit(failed ? 1 : 0);
