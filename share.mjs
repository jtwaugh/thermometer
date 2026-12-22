// Shares a cook from the browser that has the thermometer: passes readings to other devices, passes their changes back,
// and sends alerts. SPEC.md step 3 says what it promises. api/share.mjs runs it on Vercel, web.mjs runs it locally.
//
// The browser with the thermometer is the `host`. Every other device joined with a code, which made it an `owner`
// (the cook's own phone) or a `viewer` (a friend). Codes and keys are stored only as hashes.
//
// Stored as files, in Cloudflare R2 or in memory. All but the push key are under temp/, which the bucket empties after two days
// in case nobody comes back to a cook that has ended:
//   temp/cook/<id>       host (key hash), view and mine (hashes of the friends' code and the phone's), until (when it ends),
//                        s (latest state), a (alerts already sent), lost, watch, devices, alerts (their push addresses),
//                        changes (waiting for the host), results, n (readings so far), tail (the newest of them)
//   temp/past/<id>/<i>   older readings, [time, probe 1, probe 2], in blocks
//   temp/code/<hash>     which cook a phone's code is for
//   temp/rate/<what>     how often one address has tried
//   push-key             this service's own push key
import {createCipheriv, createECDH, createHash, createPrivateKey, createPublicKey, generateKeyPairSync, hkdfSync, randomBytes, randomInt, sign, timingSafeEqual} from 'node:crypto';

const KEEP = 2 * 3600;      // seconds a cook is kept after the host was last heard from
const CODE_LIFE = 600;      // seconds a phone's code works
const CHANGE_LIFE = 30;     // seconds the host has to pick up a change before it's dropped
const GRACE = 60;           // seconds without contact before it's worth an alert, as in alerts.swift
const MAX = {devices: 20, past: 20000, batch: 1000, waiting: 5, body: 64 * 1024};
const BLOCK = 500;          // readings in one file of older ones

// What each role may do. Working out who is asking is separate, in who(), so that a sign-in can replace the codes.
const MAY = {
  host: ['push', 'invite', 'remove', 'stop'],
  owner: ['read', 'change', 'alerts', 'leave'],
  viewer: ['read', 'alerts', 'leave'],
};

export class Refused extends Error { constructor(status, message) { super(message); this.status = status; } }
const GONE = () => new Refused(410, 'This cook is no longer shared with this device');
export const hash = s => createHash('sha256').update(s).digest('base64url');
export const token = () => randomBytes(16).toString('base64url');
const LETTERS = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';  // no I, O, 0 or 1, which look alike
export const newCode = n => Array.from({length: n}, () => LETTERS[randomInt(32)]).join('');
const number = v => typeof v === 'number' && Number.isFinite(v) ? v : null;
export const deviceName = ua => /^ThermoScan/.test(ua) ? 'Mac app' : /iPhone/.test(ua) ? 'iPhone' : /iPad/.test(ua) ? 'iPad' : /Android/.test(ua) ? 'Android device' : /Mac/.test(ua) ? 'Mac or iPad' : /Windows/.test(ua) ? 'Windows computer' : 'Device';
export const text = (v, n) => typeof v === 'string' ? v.slice(0, n) : '';

// Only these fields are kept, whatever the host sends.
export function clean(s) {
  const r = s?.reading, connection = ['off', 'choosing', 'connecting', 'connected', 'lost', 'blocked'].includes(s?.connection) ? s.connection : 'off';
  return {
    connection, name: text(s?.name, 40), units: s?.units === 'F' ? 'F' : 'C', beeper: !!s?.beeper,
    reading: r && number(r.time) != null ? {time: r.time, age: number(r.age), battery: number(r.battery), ringing: [1, 2].filter(p => r.ringing?.includes?.(p)), probes: [0, 1].map(i => number(r.probes?.[i]))} : null,
    alarms: [1, 2].map(p => { const a = (Array.isArray(s?.alarms) ? s.alarms : []).find(a => a?.probe === p); return {probe: p, mode: ['off', 'target', 'range', 'other'].includes(a?.mode) ? a.mode : 'off', high: number(a?.high), low: number(a?.low), raw: text(a?.raw, 20)}; }),
  };
}
// A change that someone else asked this thermometer for, with nothing in it but what the change needs.
export function cleanChange(path, b) {
  if (path === 'units') return {units: b?.units === 'F' ? 'F' : 'C'};
  if (path === 'beeper') return {on: !!b?.on};
  if (path === 'backlight' || path === 'snooze') return {};
  if (path === 'alarm' && [1, 2].includes(b?.probe) && ['off', 'target', 'range'].includes(b.mode)) return {probe: b.probe, mode: b.mode, high: number(b.high), low: number(b.low)};
  throw new Refused(400, 'That change isn’t supported');
}
// Refuses once `ip` has tried `name` too often.
export const makeLimit = ({store, now, pause}) => async (name, ip, most, seconds) => {
  const file = `temp/rate/${name}-${hash(ip)}`, busy = new Refused(429, 'Too many tries. Wait a while and try again');
  for (let i = 1; i < 6; i++) {
    const old = await store.get(file);
    let r = old && JSON.parse(old.text);
    if (!r || r.until <= now()) r = {n: 0, until: now() + seconds};
    if (r.n >= most) throw busy;
    if (await store.put(file, JSON.stringify({...r, n: r.n + 1}), old?.tag ?? null)) return;
    await pause();
  }
  throw busy;
};

// ---- When to alert. The same rules as alerts.swift, which explains them; change both together. ----
// `a` is what was already told. Returns the new alerts and changes `a`.
export function newAlerts(a, {probes, battery}, alarms) {
  const alerts = [];
  a.targets ??= {}; a.warned ??= {}; a.reached ??= {};
  for (const p of [1, 2]) {
    const alarm = alarms.find(x => x.probe === p && x.mode === 'target' && x.high != null), target = alarm?.high ?? null;
    if (a.targets[p] !== target) { a.targets[p] = target; a.warned[p] = a.reached[p] = false; }
    const t = probes[p - 1];
    if (target == null || t == null) continue;
    if (t >= target) { if (!a.reached[p]) alerts.push({kind: 'target', probe: p}); a.reached[p] = a.warned[p] = true; }
    else if (t >= target - 5) { if (!a.warned[p]) alerts.push({kind: 'early', probe: p}); a.warned[p] = true; }
    else if (t < target - 15) a.warned[p] = a.reached[p] = false;
  }
  if (battery != null && battery <= 20 && !a.battery) { a.battery = true; alerts.push({kind: 'lowBattery'}); }
  if (battery >= 30) a.battery = false;
  return alerts;
}
function words({kind, probe}, s) {
  const c = s.reading?.probes[probe - 1], now = c == null ? '' : `It’s at ${s.units === 'F' ? (c * 9 / 5 + 32).toFixed(0) + ' °F' : c.toFixed(1) + ' °C'}.`;
  return {
    early: [`Probe ${probe} is nearly there`, now], target: [`Probe ${probe} reached its target`, now],
    lowBattery: ['Thermometer battery is low', `${s.reading?.battery}% left.`],
    lostContact: ['Lost contact with the thermometer', 'No contact for a minute. Check that the laptop is awake, online and near the thermometer.'],
  }[kind];
}
// When contact was lost, or null if there is contact or someone asked to disconnect. A silent host counts as lost.
const quietSince = s => s.connection === 'connected' ? s.seen : ['lost', 'blocked'].includes(s.connection) ? s.lostSince : null;

// ---- Web push, as in push.swift ----
const PUSH_HOSTS = ['.push.apple.com', 'fcm.googleapis.com', '.push.services.mozilla.com', '.notify.windows.com'];
function pushAddress(o) {  // only known push services, so that nobody can make this send requests anywhere else
  try {
    const url = new URL(o.endpoint), key = Buffer.from(o.keys.p256dh, 'base64url'), auth = Buffer.from(o.keys.auth, 'base64url');
    if (url.protocol === 'https:' && !url.port && !url.username && PUSH_HOSTS.some(h => h[0] === '.' ? url.hostname.endsWith(h) : url.hostname === h)
      && key.length === 65 && key[0] === 4 && auth.length === 16 && o.endpoint.length < 1000) return {endpoint: url.href, key: key.toString('base64url'), auth: auth.toString('base64url')};
  } catch {}
  throw new Refused(400, 'This browser’s alerts aren’t supported');
}
export function encrypt(message, key, auth, mine, salt) {  // RFC 8291; `mine` and `salt` must be new for every message
  const ours = mine.getPublicKey(), derive = (secret, salt, info, n) => Buffer.from(hkdfSync('sha256', secret, salt, info, n));
  const secret = derive(mine.computeSecret(key), auth, Buffer.concat([Buffer.from('WebPush: info\0'), key, ours]), 32);
  const box = createCipheriv('aes-128-gcm', derive(secret, salt, 'Content-Encoding: aes128gcm\0', 16), derive(secret, salt, 'Content-Encoding: nonce\0', 12));
  return Buffer.concat([salt, Buffer.from([0, 0, 16, 0, ours.length]), ours, box.update(message), box.update(Buffer.from([2])), box.final(), box.getAuthTag()]);
}

// `store` keeps the files, like memoryStore below. `later(promise)` keeps running after the reply.
export function makeShare({store, later, now = () => Date.now() / 1000, sleep = s => new Promise(r => setTimeout(r, s * 1000)), fetch = globalThis.fetch}) {
  async function vapid() {
    let file = await store.get('push-key');
    if (!file) {
      await store.put('push-key', JSON.stringify(generateKeyPairSync('ec', {namedCurve: 'P-256'}).privateKey.export({format: 'jwk'})), null);
      file = await store.get('push-key');  // someone else's, if they were first
    }
    const jwk = JSON.parse(file.text), point = createPublicKey({key: jwk, format: 'jwk'}).export({format: 'jwk'});
    return {key: createPrivateKey({key: jwk, format: 'jwk'}), pub: Buffer.concat([Buffer.from([4]), Buffer.from(point.x, 'base64url'), Buffer.from(point.y, 'base64url')]).toString('base64url')};
  }
  async function deliver(to, title, body, tag, tries = 1) {  // returns the push service's status, or 0 if it couldn't be reached
    const {key, pub} = await vapid(), part = o => Buffer.from(JSON.stringify(o)).toString('base64url');
    const claim = part({typ: 'JWT', alg: 'ES256'}) + '.' + part({aud: new URL(to.endpoint).origin, exp: Math.floor(now()) + 3600, sub: 'mailto:thermoscan@example.com'});
    const proof = sign('sha256', Buffer.from(claim), {key, dsaEncoding: 'ieee-p1363'}).toString('base64url');
    for (let i = 1; ; i++) {
      const mine = createECDH('prime256v1'); mine.generateKeys();
      const status = await fetch(to.endpoint, {
        method: 'POST', redirect: 'manual', signal: AbortSignal.timeout(10000),
        headers: {Authorization: `vapid t=${claim}.${proof}, k=${pub}`, 'Content-Encoding': 'aes128gcm', 'Content-Type': 'application/octet-stream', TTL: '3600', Urgency: 'high'},
        body: encrypt(Buffer.from(JSON.stringify({title, body, tag})), Buffer.from(to.key, 'base64url'), Buffer.from(to.auth, 'base64url'), mine, randomBytes(16)),
      }).then(r => r.status, () => 0);
      if ((status !== 0 && status !== 429 && status < 500) || i >= tries) return status;
      await sleep(5 * i);
    }
  }
  async function tell(id, cook, alerts) {
    const off = [];
    await Promise.all(alerts.flatMap(alert => Object.entries(cook.alerts).map(async ([device, to]) => {
      const status = await deliver(to, ...words(alert, cook.s), alert.kind + (alert.probe ?? 0), 3);
      if (status === 404 || status === 410) off.push([device, to.endpoint]);  // alerts were turned off on that device
      else if (status < 200 || status >= 300) console.error(`An alert was not delivered (${status})`);
    })));
    if (off.length) await update(id, null, cook => { for (const [d, endpoint] of off) if (cook.alerts[d]?.endpoint === endpoint) delete cook.alerts[d]; return true; });
  }

  const cookFile = id => `temp/cook/${id}`, codeFile = h => `temp/code/${h}`, pastFile = (id, i) => `temp/past/${id}/${i}`;
  const filed = cook => (cook.n - cook.tail.length) / BLOCK;  // how many blocks of readings have their own file
  const erase = (id, cook) => store.remove([cookFile(id), ...(cook.mine ? [codeFile(cook.mine.hash)] : []), ...Array.from({length: filed(cook) + 1}, (_, i) => pastFile(id, i))]);
  async function load(id) {
    const file = await store.get(cookFile(id));
    if (!file) return null;
    const cook = JSON.parse(file.text);
    if (cook.until > now()) return {cook, tag: file.tag};
    await erase(id, cook);
    return null;
  }
  const pause = () => sleep(0.5 + Math.random());  // R2 takes one write a second to the same file
  const limit = makeLimit({store, now, pause});
  // Changes a cook. `fn` runs again on a fresh copy if someone else changed it first, and returns undefined to leave it alone.
  async function update(id, was, fn) {
    for (let i = 1; ; i++) {
      was ??= await load(id);
      if (!was) throw GONE();
      const cook = structuredClone(was.cook), out = await fn(cook);
      if (out === undefined || await store.put(cookFile(id), JSON.stringify(cook), was.tag)) return out;
      if (i === 8) throw Error('A cook stayed busy');
      was = null; await pause();
    }
  }

  // Sends the lost-contact alert, once, when it's due. Returns the seconds until it could be, or null if it isn't coming.
  async function checkContact(id, was) {
    const wait = cook => { const since = cook.lost ? null : quietSince(cook.s); return since == null ? null : Math.max(0, GRACE - (now() - since)); };
    if (wait(was.cook) !== 0) return wait(was.cook);
    const cook = await update(id, was, cook => { if (wait(cook) === 0) { cook.lost = true; return cook; } });
    if (cook) await tell(id, cook, [{kind: 'lostContact'}]);
    return null;
  }
  // Stays behind after a push to notice silence. A later push starts the next watch, which ends this one.
  async function watch(id, mine) {
    for (let wait = GRACE; wait != null;) {
      await sleep(wait + 1);
      const was = await load(id);
      if (was?.cook.watch.id !== mine) return;
      wait = await checkContact(id, was);
    }
  }

  async function who({id, device, key}) {
    if (![id, device, key].every(x => typeof x === 'string' && /^[\w-]{1,40}$/.test(x))) throw GONE();
    const was = await load(id);
    if (!was) throw GONE();
    const known = device === 'host' ? {role: 'host', key: was.cook.host} : Object.hasOwn(was.cook.devices, device) && was.cook.devices[device];
    if (!known || !timingSafeEqual(Buffer.from(known.key), Buffer.from(hash(key)))) throw GONE();
    return {id, device, was, role: known.role};
  }
  // Friends' codes start with the cook's id, so they need no file. A phone's code is short, for typing, so a file says whose it is.
  const friendsCode = (id, cook) => { const code = id + newCode(10); cook.view = hash(code); return code; };
  const devices = cook => Object.entries(cook.devices).map(([id, {name, role, joined}]) => ({id, name, role, joined, alerts: id in cook.alerts})).sort((a, b) => a.joined - b.joined);
  const stillIn = (cook, device) => { if (!cook.devices[device]) throw GONE(); };  // it may have been removed a moment ago

  const actions = {
    async push({id, was}, b) {
      const at = now(), done = b.done && typeof b.done === 'object' ? b.done : {};
      const {cook, alerts, watching} = await update(id, was, async cook => {
        // Only readings that are already saved move to a file, so two pushes at once would write the same block.
        for (; cook.tail.length >= BLOCK; cook.tail = cook.tail.slice(BLOCK)) await store.put(pastFile(id, filed(cook)), JSON.stringify(cook.tail.slice(0, BLOCK)));
        const before = cook.s, s = cook.s = {...clean(b.state), seen: at};
        if (['lost', 'blocked'].includes(s.connection)) s.lostSince = before.connection === 'connected' ? at : before.lostSince ?? null;
        const past = (Array.isArray(b.readings) ? b.readings : []).filter(r => Array.isArray(r) && number(r[0]) > cook.last).slice(0, Math.min(MAX.batch, MAX.past - cook.n)).map(r => [r[0], number(r[1]), number(r[2])]);
        cook.tail.push(...past); cook.n += past.length; cook.last = past.at(-1)?.[0] ?? cook.last;
        const alerts = s.connection === 'connected' && s.reading && s.reading.time !== before.reading?.time ? newAlerts(cook.a, s.reading, s.alarms) : [];
        const watching = at - (cook.watch?.at ?? 0) < 25;
        if (!watching) cook.watch = {id: token(), at};
        if (cook.lost && quietSince(s) !== s.lostSince) cook.lost = false;  // in contact again, or disconnected on purpose
        for (const [change, result] of Object.entries(done)) if (Object.hasOwn(cook.changes, change)) { cook.results[change] = {at, error: text(result, 200)}; delete cook.changes[change]; }
        for (const r in cook.results) if (at - cook.results[r].at > 2 * CHANGE_LIFE) delete cook.results[r];
        for (const c in cook.changes) if (at - cook.changes[c].at > CHANGE_LIFE || !MAY[cook.devices[cook.changes[c].device]?.role]?.includes('change')) delete cook.changes[c];
        cook.until = at + KEEP;
        return {cook, alerts, watching};
      });
      if (!watching) later(watch(id, cook.watch.id));
      if (alerts.length) later(tell(id, cook, alerts));
      return {changes: Object.entries(cook.changes).sort(([, x], [, y]) => x.at - y.at).map(([id, {path, body}]) => ({id, path, body})), devices: devices(cook)};
    },
    async invite({id, was}, b) {
      if (b.role !== 'owner') return {code: await update(id, was, cook => friendsCode(id, cook)), seconds: null};
      const code = newCode(8), mine = {hash: hash(code), until: now() + CODE_LIFE};
      await store.put(codeFile(mine.hash), JSON.stringify({id}));
      const {old} = await update(id, was, cook => { const old = cook.mine; cook.mine = mine; return {old}; });  // replaces the last one
      if (old) await store.remove([codeFile(old.hash)]);
      return {code, seconds: CODE_LIFE};
    },
    async remove({id, was}, b) {
      return await update(id, was, cook => {
        if (!Object.hasOwn(cook.devices, b.device)) return;
        const {role} = cook.devices[b.device];
        delete cook.devices[b.device]; delete cook.alerts[b.device];
        return role === 'viewer' ? {view: friendsCode(id, cook)} : {};  // they still have the old link
      }) ?? {};
    },
    async stop({id, was}) { await erase(id, was.cook); return {}; },

    async read({id, was, role, device}, b) {
      const {cook} = was, {lostSince, seen, ...state} = cook.s, from = Number.isInteger(b.from) && b.from >= 0 ? Math.min(b.from, cook.n) : 0;
      const start = cook.n - cook.tail.length, first = Math.floor(from / BLOCK);
      const blocks = await Promise.all(Array.from({length: Math.max(0, filed(cook) - first)}, (_, i) => store.get(pastFile(id, first + i))));
      const readings = [...blocks.flatMap((f, i) => (f ? JSON.parse(f.text) : []).slice(i ? 0 : from % BLOCK)), ...cook.tail.slice(Math.max(0, from - start))];
      const results = Object.fromEntries((Array.isArray(b.changes) ? b.changes : []).slice(0, 5).filter(c => Object.hasOwn(cook.results, c)).map(c => [c, cook.results[c].error]));
      later(checkContact(id, was));  // in case the watch was cut short
      return {role, state, age: seen == null ? null : now() - seen, readings, next: cook.n, results, alerts: device in cook.alerts};
    },
    async change({id, was, device}, b) {
      const change = token(), body = cleanChange(b.path, b.body);
      return update(id, was, cook => {
        stillIn(cook, device);
        if (Object.keys(cook.changes).length >= MAX.waiting) throw new Refused(429, 'Other changes are still waiting for the laptop');
        cook.changes[change] = {device, at: now(), path: b.path, body};
        return {change};
      });
    },
    async alerts({id, was, device}, b) {
      const to = b.to ? pushAddress(b.to) : null;
      if (to && !b.quiet) {  // keep the device only if the push service takes a test alert
        const status = await deliver(to, 'Alerts are on', 'This is a test from the shared cook.', 'test');
        if (status < 200 || status >= 300) throw new Refused(502, status ? `The alert service refused the test alert (${status})` : 'The alert service couldn’t be reached');
      }
      await update(id, was, cook => {
        stillIn(cook, device);
        if (JSON.stringify(cook.alerts[device] ?? null) === JSON.stringify(to)) return;
        if (to) cook.alerts[device] = to; else delete cook.alerts[device];
        return true;
      });
      return {};
    },
    async leave({id, was, device}) { await update(id, was, cook => { delete cook.devices[device]; delete cook.alerts[device]; return true; }); return {}; },
  };

  async function start(ip) {
    await limit('start', ip, 10, 3600);
    const id = newCode(20), key = token(), cook = {host: hash(key), until: now() + KEEP, s: {}, a: {}, lost: false, devices: {}, alerts: {}, changes: {}, results: {}, n: 0, last: 0, tail: []};
    const view = friendsCode(id, cook);
    if (!await store.put(cookFile(id), JSON.stringify(cook), null)) throw Error('The new cook’s file exists');
    return {me: {id, device: 'host', key}, view};
  }
  async function join(b, ip, ua) {
    await limit('join', ip, 30, 600);
    const code = text(b.code, 100).toUpperCase().replace(/[^A-Z0-9]/g, ''), h = hash(code), bad = new Refused(404, 'That code doesn’t work. It may have expired, been used, or been replaced');
    const id = code.length === 30 ? code.slice(0, 20) : JSON.parse((await store.get(codeFile(h)))?.text ?? '{}').id;
    const was = id && await load(id);
    if (!was) throw bad;
    const device = token(), key = token();
    const role = await update(id, was, cook => {
      const role = cook.view === h ? 'viewer' : cook.mine?.hash === h && cook.mine.until > now() ? 'owner' : null;
      if (!role) throw bad;
      if (Object.keys(cook.devices).length >= MAX.devices) throw new Refused(409, 'Too many devices have joined this cook');
      if (role === 'owner') delete cook.mine;  // works once, even for two at the same moment
      cook.devices[device] = {key: hash(key), role, name: deviceName(ua), joined: now()};
      return role;
    });
    if (role === 'owner') await store.remove([codeFile(h)]);
    return {me: {id, device, key}, role};
  }

  return async function handle(request) {
    const reply = (body, status = 200) => Response.json(body, {status, headers: {'cache-control': 'no-store'}});
    try {
      if (request.method === 'GET') return reply({alertKey: (await vapid()).pub});
      if (request.method !== 'POST') throw new Refused(405, 'Not supported');
      const raw = await request.text();
      if (raw.length > MAX.body) throw new Refused(413, 'Too much at once');
      let b; try { b = JSON.parse(raw); } catch {}
      if (!b || typeof b !== 'object') throw new Refused(400, 'Not understood');
      const ip = request.headers.get('x-real-ip') ?? '';
      if (b.do === 'start') return reply(await start(ip));
      if (b.do === 'join') return reply(await join(b, ip, request.headers.get('user-agent') ?? ''));
      const me = await who(b.me ?? {});
      if (!MAY[me.role].includes(b.do)) throw new Refused(403, 'This device can only watch');
      return reply(await actions[b.do](me, b));
    } catch (e) {
      if (e instanceof Refused) return reply({error: e.message}, e.status);
      console.error(e);
      return reply({error: 'Sharing isn’t working right now'}, 500);
    }
  };
}

// Files in memory, for web.mjs and the check. R2 does the same in api/share.mjs. A file's `tag` changes with every write.
// put's tag says when to write: a tag for only that version, null for only a new file, none for always. It returns false if it didn't.
export function memoryStore() {
  const files = new Map();
  let writes = 0;
  return {
    files,
    get: async key => files.get(key) ?? null,
    put: async (key, text, tag) => { if (tag !== undefined && (files.get(key)?.tag ?? null) !== tag) return false; files.set(key, {text, tag: String(++writes)}); return true; },
    remove: async keys => { for (const k of keys) files.delete(k); },
  };
}
