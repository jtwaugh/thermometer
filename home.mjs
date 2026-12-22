// Homes: which browsers send a thermometer's readings, and which AI apps may read them. mcp.mjs answers the AI apps.
// The Mac app sends readings too (home.swift), and counts as a browser here.
//
// A home lasts until its owner turns it off, unlike a shared cook. It holds browsers, each with one named thermometer, and
// the AI apps that signed in. Every request looks the app up here, so removing it works at once.
//   home/<id>                 the home: its browsers and apps. Deleted when turned off. Unused for 180 days, it stops working.
//   home/<id>/setups         the owner's setups and those that AI apps saved, only while the owner shares them
//   temp/home/<id>/<browser>  that browser's latest readings, up to 12 hours. Unreadable after two quiet hours.
//   temp/home/<id>/<browser>/ask  what an AI app last asked that browser to do, and when
//   temp/home-code/<hash>     whose code this is
// The bucket empties temp/ after two days. Keys and codes are kept only as hashes.
import {timingSafeEqual} from 'node:crypto';
import {Refused, clean, cleanChange, deviceName, hash, makeLimit, newCode, text, token} from './share.mjs';
import {BUILT_IN, cleanVersion} from './setups.mjs';

const KEEP = 2 * 3600, UNUSED = 180 * 86400, PAIR_LIFE = 600, LINK_LIFE = 3600, SIGN_IN = 60;  // seconds
const ASK_LIFE = 25;  // seconds in which a browser may pick up what an AI app asked for. After that it's dropped
const PAST = 12 * 3600, MAX = {browsers: 10, apps: 10, past: 1500, batch: 1000, versions: 1000, body: 128 * 1024};

// The browser that made the home owns it. One that opened an AI app's link only sends readings, because the app has seen
// that link too, and mustn't be able to use it to let other apps in.
const MAY = {
  owner: ['push', 'list', 'rename', 'pair', 'control', 'setups', 'sync', 'remove', 'stop'],
  sender: ['push', 'list', 'rename', 'leave'],
};
// What an AI app may ask a browser to do: how long to wait for it to say that it did, and what to say if it couldn't.
// Alarms can be changed only while the owner allows it. Only the Mac app can connect without a person's click.
const ASKS = {
  backlight: {wait: 35, failed: 'The screen didn’t light up'},
  alarm: {wait: 35, failed: 'The alarm wasn’t changed', control: true},
  snooze: {wait: 35, failed: 'The alarm wasn’t silenced', control: true},
  cook: {wait: 50, failed: 'The cook didn’t start', control: true},
  connect: {wait: 50, failed: 'It isn’t connected'},
};
const GONE = () => new Refused(410, 'AI apps were turned off for this browser');
const NOT_SHARED = () => new Refused(403, 'The user hasn’t shared their setups with AI apps. They can do that on the page where they turned on AI apps: click AI apps, then “What apps may do”, then turn on “Let AI apps read and add setups”');
const ID = /^[\w-]{1,40}$/;
const plain = code => text(code, 100).toUpperCase().replace(/[^A-Z0-9]/g, '');
const named = name => text(name, 40).trim() || 'Kitchen';

export function makeHomes({store, now = () => Date.now() / 1000, sleep = s => new Promise(r => setTimeout(r, s * 1000))}) {
  const homeFile = id => `home/${id}`, setupsFile = id => `home/${id}/setups`, liveFile = (id, browser) => `temp/home/${id}/${browser}`, codeFile = h => `temp/home-code/${h}`;
  const askFile = (id, browser) => `${liveFile(id, browser)}/ask`, filesOf = (id, browser) => [liveFile(id, browser), askFile(id, browser)];
  const pause = () => sleep(0.5 + Math.random()), limit = makeLimit({store, now, pause});
  const erase = (id, home) => store.remove([homeFile(id), setupsFile(id), ...Object.keys(home.browsers).flatMap(b => filesOf(id, b)), ...[home.pair, home.link].filter(Boolean).map(c => codeFile(c.hash))]);
  async function load(id) {
    const file = typeof id === 'string' && ID.test(id) && await store.get(homeFile(id));
    if (!file) return null;
    const home = JSON.parse(file.text);
    if (now() - home.used < UNUSED) return {home, tag: file.tag};
    await erase(id, home);
    return null;
  }
  // Changes a home. `fn` runs again on a fresh copy if someone else changed it first, and returns undefined to leave it alone.
  async function update(id, was, fn) {
    for (let i = 1; ; i++) {
      was ??= await load(id);
      if (!was) throw GONE();
      const home = structuredClone(was.home), out = fn(home);
      if (out === undefined || await store.put(homeFile(id), JSON.stringify(home), was.tag)) return out;
      if (i === 8) throw Error('A home stayed busy');
      was = null; await pause();
    }
  }
  async function who({id, device, key}) {
    const was = await load(id), known = was && typeof device === 'string' && Object.hasOwn(was.home.browsers, device) && was.home.browsers[device];
    if (!known || typeof key !== 'string' || !timingSafeEqual(Buffer.from(known.key), Buffer.from(hash(key)))) throw GONE();
    return {id, device, was, role: known.role};
  }
  // `kind` is 'pair', typed on the sign-in page, or 'link', which an AI app hands out. Each new one replaces the last.
  async function makeCode(id, was, kind, length, life, more) {
    const code = newCode(length), made = {hash: hash(code), until: now() + life, ...more};
    await store.put(codeFile(made.hash), JSON.stringify({id}));
    const {old} = await update(id, was, home => { const old = home[kind]; home[kind] = made; return {old}; });
    if (old) await store.remove([codeFile(old.hash)]);
    return {code, seconds: life};
  }
  async function findCode(kind, given, ip) {
    await limit('home-code', ip, 30, 600);
    const h = hash(plain(given)), {id} = JSON.parse((await store.get(codeFile(h)))?.text ?? '{}'), was = await load(id);
    const good = home => home[kind]?.hash === h && home[kind].until > now(), bad = () => new Refused(404, 'That code doesn’t work. It may have expired, been used, or been replaced');
    if (!was || !good(was.home)) throw bad();
    return {id, was, use: home => { if (!good(home)) throw bad(); delete home[kind]; }, done: () => store.remove([codeFile(h)])};
  }
  const listed = (home, device) => ({
    role: home.browsers[device].role, name: home.browsers[device].name, control: !!home.control, setups: home.setups ?? null,
    apps: Object.entries(home.apps).filter(([, a]) => a.n).map(([id, {name, joined, used}]) => ({id, name, joined, used})).sort((a, b) => a.joined - b.joined),
    browsers: Object.entries(home.browsers).map(([id, {name, on, joined}]) => ({id, name, on, joined, here: id === device})).sort((a, b) => a.joined - b.joined),
  });

  // ---- Setups. Versions never change, so sharing them only ever adds the ones that are missing. ----
  const stored = async id => { const file = await store.get(setupsFile(id)); return {all: file ? JSON.parse(file.text) : [], tag: file?.tag ?? null}; };
  // Adds what `fn` returns, given the versions there are. Returns them all.
  async function add(id, fn) {
    for (let i = 1; ; i++) {
      const {all, tag} = await stored(id), known = new Set([...BUILT_IN, ...all].map(v => v.id)), more = fn(all).filter(v => !known.has(v.id) && known.add(v.id));
      const next = [...all, ...more].slice(0, MAX.versions);
      if (next.length === all.length || await store.put(setupsFile(id), JSON.stringify(next), tag)) {
        // Sharing may have been turned off meanwhile, and then nothing may stay behind.
        try { await update(id, null, home => { if (!home.setups) throw NOT_SHARED(); if (home.setups.n < next.length) { home.setups.n = next.length; return true; } }); }
        catch (e) { if (e instanceof Refused) await store.remove([setupsFile(id)]); throw e; }
        return next;
      }
      if (i === 8) throw Error('The setups stayed busy');
      await pause();
    }
  }

  const actions = {
    async push({id, was, device}, b) {
      const at = now(), file = liveFile(id, device), thing = text(b.state?.id, 100), old = JSON.parse((await store.get(file))?.text ?? 'null');
      const past = old && old.seen > at - KEEP && (!thing || !old.thing || old.thing === thing) ? old.past.filter(r => r[0] > at - PAST) : [];  // another thermometer, another history
      const sent = {...clean(b.state), seen: at, thing: thing || old?.thing || '', mac: b.mac === true, did: b.did && typeof b.did === 'object' ? {id: text(b.did.id, 40), error: text(b.did.error, 300)} : old?.did}, ok = v => typeof v === 'number' && Number.isFinite(v) ? v : null;
      for (const r of (Array.isArray(b.readings) ? b.readings : []).slice(0, MAX.batch)) if (Array.isArray(r) && ok(r[0]) > (past.at(-1)?.[0] ?? 0)) past.push([r[0], ok(r[1]), ok(r[2])]);
      await store.put(file, JSON.stringify({...sent, past: past.slice(-MAX.past)}));
      if (at - was.home.used > 86400) await update(id, was, home => { home.used = at; return true; });
      const ask = JSON.parse((await store.get(askFile(id, device)))?.text ?? 'null');
      const due = ask && at - ask.at < ASK_LIFE && sent.did?.id !== ask.id && (was.home.control || !ASKS[ask.path].control);
      return {...listed(was.home, device), ...due && {ask: {id: ask.id, path: ask.path, body: ask.body}}};
    },
    list: async ({was, device}) => listed(was.home, device),
    async rename({id, was, device}, b) { return update(id, was, home => { if (!home.browsers[device]) throw GONE(); home.browsers[device].name = named(b.name); return listed(home, device); }); },
    control: ({id, was, device}, b) => update(id, was, home => { home.control = b.on === true; return listed(home, device); }),
    // Lets AI apps read the owner's setups and save versions, or stops that and deletes the copy here.
    async setups({id, was, device}, b) {
      if (b.on !== true || !was.home.setups) await store.remove([setupsFile(id)]);
      const out = await update(id, was, home => { if (b.on === true) home.setups ??= {n: 0}; else delete home.setups; return listed(home, device); });
      if (b.on !== true) await store.remove([setupsFile(id)]);
      return out;
    },
    // The owner sends the ids it has, and versions that an earlier answer wanted. The answer has some of those it lacks. The
    // owner repeats this until neither side lacks any, and does it again when its own count or `setups.n` changes.
    async sync({id, was}, b) {
      if (!was.home.setups) throw NOT_SHARED();
      const sent = (Array.isArray(b.versions) ? b.versions : []).slice(0, 20).flatMap(v => { try { return [cleanVersion(v)]; } catch { return []; } });
      const have = new Set((Array.isArray(b.have) ? b.have : []).slice(0, MAX.versions)), all = await add(id, () => sent), known = new Set([...BUILT_IN, ...all].map(v => v.id));
      return {n: all.length, versions: all.filter(v => !have.has(v.id)).slice(0, 50), want: [...have].filter(v => typeof v === 'string' && !known.has(v)).slice(0, MAX.versions - all.length)};
    },
    pair: ({id, was}) => makeCode(id, was, 'pair', 8, PAIR_LIFE),
    async remove({id, was, device}, b) {
      const browser = typeof b.browser === 'string' && b.browser !== device && Object.hasOwn(was.home.browsers, b.browser) ? b.browser : null;
      const out = await update(id, was, home => { if (typeof b.app === 'string') delete home.apps[b.app]; if (browser) delete home.browsers[browser]; return listed(home, device); });
      if (browser) await store.remove(filesOf(id, browser));
      return out;
    },
    async leave({id, was, device}) { await update(id, was, home => { delete home.browsers[device]; return true; }); await store.remove(filesOf(id, device)); return {}; },
    async stop({id, was}) { await erase(id, was.home); return {}; },
  };
  const browser = (key, role, name, ua) => ({key: hash(key), role, name: named(name), on: deviceName(ua), joined: now()});
  async function start(b, ip, ua) {
    await limit('home', ip, 10, 3600);
    const id = token(), device = token(), key = token(), home = {used: now(), browsers: {[device]: browser(key, 'owner', b.name, ua)}, apps: {}};
    if (!await store.put(homeFile(id), JSON.stringify(home), null)) throw Error('The new home’s file exists');
    return {me: {id, device, key}, ...listed(home, device)};
  }
  // A browser opened an AI app's link. With `peek` this only says whose link it is, so that the page can ask first.
  async function join(b, ip, ua) {
    const {id, was, use, done} = await findCode('link', b.code, ip), {by} = was.home.link;
    if (b.me?.id === id && await who(b.me).catch(() => null)) return {by, already: true};
    if (b.peek) return {by};
    const device = token(), key = token(), out = await update(id, was, home => {
      if (Object.keys(home.browsers).length >= MAX.browsers) throw new Refused(409, 'Too many browsers already send readings to this AI app');
      use(home); home.browsers[device] = browser(key, 'sender', b.name, ua);
      return listed(home, device);
    });
    await done();
    return {me: {id, device, key}, ...out};
  }

  return {
    // The page's side, at /api/home.
    async handle(request) {
      const reply = (body, status = 200) => Response.json(body, {status, headers: {'cache-control': 'no-store'}});
      try {
        if (request.method !== 'POST') throw new Refused(405, 'Not supported');
        const raw = await request.text();
        if (raw.length > MAX.body) throw new Refused(413, 'Too much at once');
        let b; try { b = JSON.parse(raw); } catch {}
        if (!b || typeof b !== 'object') throw new Refused(400, 'Not understood');
        const ip = request.headers.get('x-real-ip') ?? '', ua = request.headers.get('user-agent') ?? '';
        if (b.do === 'start') return reply(await start(b, ip, ua));
        if (b.do === 'join') return reply(await join(b, ip, ua));
        const me = await who(b.me ?? {});
        if (!MAY[me.role].includes(b.do)) throw new Refused(403, 'Only the browser that turned on AI apps can do that');
        return reply(await actions[b.do](me, b));
      } catch (e) {
        if (e instanceof Refused) return reply({error: e.message}, e.status);
        console.error(e);
        return reply({error: 'This isn’t working right now'}, 500);
      }
    },

    // ---- The AI app's side, for mcp.mjs. `n` counts an app's renewals: 0 until its sign-in code is used. ----
    // Someone at the sign-in page said yes, with the owner's key or a code from the owner's page.
    async allow({me, code}, name, ip) {
      const found = me ? null : await findCode('pair', code, ip), {id, was, role} = me ? await who(me) : found, app = token();
      if (me && role !== 'owner') throw new Refused(403, 'Only the browser that turned on AI apps can do that');
      await update(id, was, home => {
        found?.use(home);
        for (const a in home.apps) if (!home.apps[a].n && now() - home.apps[a].joined > SIGN_IN) delete home.apps[a];
        if (Object.keys(home.apps).length >= MAX.apps) throw new Refused(409, 'Too many AI apps are signed in. Remove one first');
        home.apps[app] = {name, n: 0, joined: now(), used: now()};
        return true;
      });
      await found?.done();
      return {id, app};
    },
    // Uses up a sign-in code (n = 0) or a renewal note, and returns the next n. A note used twice may have been stolen, so
    // that signs the app out, unless it follows at once: then the app probably missed the answer.
    async renew(id, app, n) {
      return update(id, null, home => {
        const a = Object.hasOwn(home.apps, app) && home.apps[app];
        if (!a) return;
        if (a.n === n) { a.n++; a.renewed = a.used = home.used = now(); return a.n; }
        if (n > 0 && a.n === n + 1 && now() - a.renewed < SIGN_IN) return a.n;
        delete home.apps[app]; return 0;
      }).catch(e => { if (e instanceof Refused) return 0; throw e; });
    },
    // The app's home, or null if it's signed out.
    async look(id, app) {
      const was = await load(id), a = was && Object.hasOwn(was.home.apps, app) && was.home.apps[app];
      if (!a?.n) return null;
      if (now() - a.used > 600) await update(id, was, home => { if (home.apps[app]) { home.apps[app].used = home.used = now(); return true; } });
      return {name: a.name, home: was.home};
    },
    // Every thermometer whose browser was heard from in the last two hours.
    async thermometers(id, home) {
      const all = await Promise.all(Object.entries(home.browsers).map(async ([device, {name, on}]) => {
        const file = await store.get(liveFile(id, device)), live = file && JSON.parse(file.text);
        return live && now() - live.seen < KEEP ? {device, name, on, live, quiet: now() - live.seen} : null;
      }));
      const count = {};  // two may have the same name
      return all.filter(Boolean).map(t => { const n = count[t.name.toLowerCase()] = (count[t.name.toLowerCase()] ?? 0) + 1; return n > 1 ? {...t, name: `${t.name} (${n})`} : t; });
    },
    // Asks a browser to do one of ASKS, and waits until it says that it did. Returns what it sent then.
    async ask(id, device, path, body = {}) {
      const {wait, failed, control} = ASKS[path];
      if (control && !(await load(id))?.home.control) throw new Refused(403, 'The user hasn’t let AI apps change alarms. They can do that on the page where they turned on AI apps: click AI apps, then “What apps may do”, then turn on “Let AI apps change alarms”');
      await limit('home-ask', id, 30, 600);
      const file = askFile(id, device), before = await store.get(file), last = before && JSON.parse(before.text), live = async () => JSON.parse((await store.get(liveFile(id, device)))?.text ?? '{}');
      const ask = {id: token(), at: now(), path, body: path === 'connect' ? {which: text(body.which, 60)} : {...path === 'cook' ? {version: cleanVersion(body.version)} : cleanChange(path, body), ...body.by && {by: text(body.by, 80)}}};
      // One at a time, so that a second request can't replace one that's under way.
      const busy = last && now() - last.at < ASKS[last.path].wait && (await live()).did?.id !== last.id;
      if (busy || !await store.put(file, JSON.stringify(ask), before?.tag ?? null)) throw new Refused(409, 'The thermometer is still busy with the last request. Try again in a few seconds');
      while (now() - ask.at < wait) {
        await sleep(1);
        const sent = await live();
        if (sent.did?.id !== ask.id) continue;
        if (sent.did.error) throw new Refused(502, `${failed}. ${sent.did.error}`);
        return sent;
      }
      throw new Refused(504, `There was no answer in time, so it isn’t known whether this worked. Use find_thermometers or read_temperatures to check, and ask the user whether the ${(await live()).mac ? 'Mac is awake and online' : 'page is open and connected'}`);
    },
    // The user's own setups, oldest version first, or null if they aren't shared.
    async setups(id, home) { return home.setups ? (await stored(id)).all.sort((a, b) => a.made - b.made) : null; },
    // Saves the version that `make` returns, given the versions there are.
    async saveSetup(id, make) {
      if (!(await load(id))?.home.setups) throw NOT_SHARED();
      await limit('home-save', id, 60, 3600);
      let made;
      const all = await add(id, all => [made = cleanVersion(make(all))]);
      if (!all.some(v => v.id === made.id)) throw new Refused(409, 'There is no room for more setups');
      return all.sort((a, b) => a.made - b.made);
    },
    async link(id, by) { await limit('home-link', id, 20, 3600); return makeCode(id, null, 'link', 16, LINK_LIFE, {by}); },
  };
}
