// Tests what dashboard.html promises about Bluetooth, by running its script against a stand-in browser and thermometer.
// `node check_page.mjs` takes a few seconds. build.sh runs it, and so does the hosted build, which fails if a check does.
import {readFileSync, readdirSync} from 'node:fs';
import vm from 'node:vm';
import assert from 'node:assert/strict';
import * as server from './setups.mjs';

const read = name => readFileSync(new URL(name, import.meta.url), 'utf8');
const html = read('dashboard.html'), swift = readdirSync(new URL('.', import.meta.url)).filter(f => f.endsWith('.swift')).map(read).join('\n');
const script = html.match(/<script>([\s\S]*)<\/script>/)[1];
const SERVICE = '1086fff0-3343-4817-8bb2-b32206336ce8';
const NINE = [0x01, 0x02, 0x20, 0x21, 0x23, 0x24, 0x26, 0x27, 0x41];
const wait = ms => new Promise(r => setTimeout(r, ms));
async function until(ok, why) { for (let i = 0; i < 300; i++) { if (ok()) return; await wait(10); } assert.fail(why); }

class Element {
  constructor(tag) { this.tag = tag; this.kids = []; this.style = {setProperty() {}}; this.classList = {add() {}, remove() {}}; this.on = {}; this.open = false; this.textContent = ''; }
  append(...k) { this.kids.push(...k); }
  replaceChildren(...k) { this.kids = k; }
  get firstChild() { return this.kids[0] ??= new Element('span'); }
  querySelectorAll(tag) { return this.kids.flatMap(k => k instanceof Element ? [...(k.tag === tag ? [k] : []), ...k.querySelectorAll(tag)] : []); }
  addEventListener(type, f) { this.on[type] = f; }
  setAttribute() {}
  getBoundingClientRect() { return {left: 0}; }
  showModal() { this.open = true; }
  close() { this.open = false; }
}

// A thermometer that answers like the TP920 and records what it was sent.
function fakeThermometer(id) {
  const sent = [], alarms = {2: [2, 0, 0, 0, 0, 0], 4: [4, 0, 0, 0, 0, 0]}, status = [0x0c, 0x0c, 0];
  let heard;
  const notes = {async startNotifications() {}, set oncharacteristicvaluechanged(f) { heard = f; }};
  const writer = {async writeValueWithResponse(frame) {
    const cmd = frame[0], data = [...frame.slice(2, -1)];
    sent.push(cmd);
    if (cmd === 0x20) status[0] = data[0];
    if (cmd === 0x21) status[1] = data[0];
    if (cmd === 0x23) alarms[data[0]] = data;
    const d = cmd === 0x26 ? status : cmd === 0x24 || cmd === 0x23 ? alarms[data[0]] : [1];
    const b = [cmd, d.length, ...d]; b.push(b.reduce((a, x) => a + x, 0) & 255);
    setTimeout(() => heard({target: {value: new DataView(new Uint8Array(b).buffer)}}), 1);
  }};
  const service = {getCharacteristic: async c => c[7] === '1' ? writer : notes};
  const measure = () => { const b = [0x30, 15, 80, 0x0c, 0, 0, 0, 0x02, 0x15, 0, 0, 0xff, 0xff, 0, 0, 0, 0]; b.push(b.reduce((a, x) => a + x, 0) & 255); heard({target: {value: new DataView(new Uint8Array(b).buffer)}}); };  // 21.5 °C
  const device = {id, name: 'TP920', sent, measure, connects: 0, gatt: {connected: false,
    async connect() { device.connects++; this.connected = true; return {getPrimaryService: async s => { assert.equal(s, SERVICE); return service; }}; },
    disconnect() { if (this.connected) { this.connected = false; device.ongattserverdisconnected?.(); } }}};
  return device;
}

function load() {
  const time = {skip: 0}, nodes = {}, asked = [], device = fakeThermometer('one');
  const $ = id => nodes[id] ??= new Element(id);
  const context = vm.createContext({
    document: {getElementById: $, createElement: t => new Element(t), createElementNS: (_, t) => new Element(t)},
    navigator: {bluetooth: {requestDevice: async options => { asked.push(JSON.parse(JSON.stringify(options))); return device; }}},
    fetch: async () => { throw Error('no Mac app here'); },
    addEventListener() {}, console, Date: class extends Date { static now() { return Date.now() + time.skip; } }, DOMException, Uint8Array,
    // Run the page's own waits 20 times faster.
    setTimeout: (f, ms) => { const t = setTimeout(f, ms / 20); t.unref?.(); return t; }, clearTimeout,
    setInterval: (f, ms) => { const t = setInterval(f, ms / 20); t.unref?.(); return t; },
  });
  vm.runInContext(script + '\n;globalThis.page = {direct, CONNECTIONS, state: () => S, estimate, csv, readSetups, BUILT_IN, safeMinimum};', context);
  return {$, asked, device, time, page: context.page};
}

const checks = {
  async 'the chooser never opens without a click, and the explanation comes first'() {
    const {$, asked, page} = load();
    await until(() => page.state().connection === 'off', 'the page never settled');
    await wait(300);
    assert.equal(asked.length, 0, 'the chooser opened by itself');
    assert.equal($('radio').textContent, 'Bluetooth: off');
    $('connect').onclick();
    assert.ok($('panel').open, 'no explanation'); assert.equal(asked.length, 0, 'the chooser came before the explanation');
    $('notNow').onclick();
    assert.ok(!$('panel').open); assert.equal(asked.length, 0, '"Not now" opened the chooser');
    $('connect').onclick(); $('choose').onclick();
    assert.equal(asked.length, 1);
  },
  async 'the filter asks only for the thermometer’s service'() {
    const {$, asked, page} = load();
    await until(() => page.state().connection === 'off', 'the page never settled');
    $('choose').onclick();
    assert.deepEqual(asked, [{filters: [{services: [SERVICE]}]}]);
    assert.equal(script.match(/requestDevice\s*\(/g).length, 1, 'more than one place opens the chooser');
    assert.ok(!/requestLEScan|getDevices\s*\(/.test(script), 'another way of finding devices');
    assert.deepEqual(swift.match(/scanForPeripherals\([^,)]*/g), ['scanForPeripherals(withServices: [serviceID]'], 'the Mac app’s scan is wider');
  },
  async 'only the nine known commands are ever sent'() {
    const {device, $, page} = load();
    await until(() => page.state().connection === 'off', 'the page never settled');
    $('choose').onclick();
    await until(() => page.state().connection === 'connected', 'never connected');
    assert.equal($('radio').textContent, 'Bluetooth: this thermometer only');
    for (const [path, body] of [['units', {units: 'F'}], ['beeper', {on: false}], ['backlight', {}], ['snooze', {}], ['alarm', {probe: 1, mode: 'target', high: 60}]]) await page.direct.post(path, body);
    assert.deepEqual([...new Set(device.sent)].sort((a, b) => a - b), NINE);
    const before = device.sent.length;
    await assert.rejects(page.direct.post('raw', {cmd: 0x30}));
    assert.equal(device.sent.length, before, 'an unknown request reached the thermometer');
    const names = Object.fromEntries([...script.matchAll(/\b([A-Z_]+) = (0x[0-9a-f]{2})\b/g)].map(m => [m[1], +m[2]]));
    assert.deepEqual(script.match(/ALLOWED = \[([^\]]*)\]/)[1].split(',').map(n => names[n.trim()]).sort((a, b) => a - b), NINE);
    assert.equal(script.match(/writeValue\w*\(/g).length, 1, 'something writes without going through request()');
    assert.equal(swift.match(/\.writeValue\(/g).length, 1, 'something in the Mac app writes without going through MacRadio');
    assert.equal(swift.match(/radio\.send\(/g).length, 1, 'something in the Mac app sends without going through request()');
  },
  async 'an old reading turns grey, and Disconnect releases the thermometer and stays disconnected'() {
    const {device, $, page, time} = load();
    await until(() => page.state().connection === 'off', 'the page never settled');
    $('choose').onclick();
    await until(() => page.state().connection === 'connected', 'never connected');
    const temp = () => $('probes').querySelectorAll('p')[0];
    device.measure();
    await until(() => temp().textContent === '21.5°C' && temp().className === 'temp', 'the reading never showed');
    time.skip = 31000;
    await until(() => temp().textContent === '21.5°C' && temp().className === 'temp old' && !$('banner').hidden, 'a reading 31 seconds old didn’t turn grey with a reason');
    device.gatt.disconnect();  // out of range: this should reconnect
    await until(() => device.connects === 2 && device.gatt.connected, 'didn’t reconnect after losing contact');
    await until(() => page.state().connection === 'connected', 'never recovered');
    $('disconnect').onclick();
    assert.ok(!device.gatt.connected, 'still connected');
    const {connects} = device;
    await wait(500);  // ten seconds of the page's time
    assert.equal(device.connects, connects, 'reconnected by itself');
    assert.equal($('radio').textContent, 'Bluetooth: off');
    $('choose').onclick();
    await until(() => page.state().connection === 'connected', 'couldn’t connect again');
  },
  async 'Disconnect works while it is still connecting'() {
    const {device, $, page} = load();
    await until(() => page.state().connection === 'off', 'the page never settled');
    $('choose').onclick();
    await until(() => device.gatt.connected, 'never started');
    $('disconnect').onclick();
    await wait(500);
    assert.ok(!device.gatt.connected && page.state().connection === 'off', 'connected anyway');
    assert.equal(device.connects, 1);
  },
  async 'a cook with a stall has an estimate before it and none during it, and exports as CSV'() {
    const {page} = load(), rows = [];
    // Two hours from 5 to 65 °C, two hours of stall, then up again: a reading every 2 seconds, to 0.1 °C, slightly unsteady.
    for (let t = 0; t < 18000; t += 2) rows.push([1.8e9 + t, Math.round((t < 7200 ? 5 + t / 120 : t < 14400 ? 65 + (t - 7200) / 7200 : 66 + (t - 14400) / 300 + Math.sin(t) / 20) * 10) / 10, null]);
    const at = minute => page.estimate(rows.slice(0, minute * 30), 1, 93);
    assert.equal(at(4), null, 'an estimate from too few readings');
    const [soon, late] = at(100);  // 55 °C at 30 °C an hour is 76 minutes from 93
    assert.ok(soon < 76 * 60 && late > 76 * 60 && late < 3 * 3600, `an odd estimate before the stall: ${soon} to ${late}`);
    for (let m = 130; m <= 240; m++) assert.equal(at(m), null, `an estimate during the stall, at ${m} minutes`);
    assert.ok(at(290), 'no estimate after the stall');
    const lines = page.csv([{event: 'start', time: 0}, {event: 'targets', time: 0, targets: {1: 93}}, [1.8e9, 21.5, null], {event: 'targets', time: 0, targets: {}}, [1.8e9 + 2, 22, 80.1]]).split('\r\n');
    assert.deepEqual(lines.map(l => l.replace(/^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d,/, '')), ['Time,Probe 1 (C),Probe 1 target (C),Probe 2 (C),Probe 2 target (C)', '21.5,93,,', '22,,80.1,', '']);
  },
  async 'the page and the Mac app name the same connection states'() {
    const names = [...swift.match(/enum Connection\b[^{]*\{([\s\S]*?)\n\}/)[1].matchAll(/^\s*case (\w+)/gm)].map(m => m[1]);
    assert.deepEqual([...load().page.CONNECTIONS], names);
  },
  async 'the hosted page stays locked down'() {
    const h = Object.fromEntries(JSON.parse(read('vercel.json')).headers[0].headers.map(h => [h.key, h.value]));
    assert.equal(h['Permissions-Policy'], 'bluetooth=(self)');
    for (const rule of ["default-src 'none'", "script-src 'unsafe-inline'", "connect-src 'self'", "frame-ancestors 'none'"]) assert.ok(h['Content-Security-Policy'].split('; ').includes(rule), 'missing ' + rule);
    assert.ok(!/<script[^>]+src|<link|<iframe/i.test(html), 'the page loads something from elsewhere');
  },
  async 'AI apps get the same built-in setups and safe minimums as the page'() {
    const {page} = load();
    assert.equal(JSON.stringify(page.BUILT_IN), JSON.stringify(server.BUILT_IN));
    assert.equal(String(page.safeMinimum), String(server.safeMinimum));
    assert.ok(script.includes(String(server.notMeat).match(/\/.*\/i/)[0]), 'which probes aren’t in the meat');
  },
  async 'the starter file names its sources and is safe, and an import only ever adds'() {
    const {page} = load(), starter = readFileSync(new URL('web/starter.csv', import.meta.url), 'utf8'), read = (text, have = page.BUILT_IN) => page.readSetups(text, have);
    const {setups, skipped} = read(starter);
    assert.ok(setups.length >= 10 && !skipped.length && setups.every(s => /Source: https:/.test(s.version.notes) && !s.unsafe.length && s.setup === null), 'the starter file');
    const more = read('\uFEFFmeat;Probe 1 target (F);Rest (min)\r\nChicken;150;5\r\nBeef;abc;\r\nChicken;150;5\r\n');
    assert.equal(JSON.stringify([more.setups.map(s => [s.unsafe[0].low, s.already]), more.skipped.length]), '[[[true,false],[true,true]],1]', 'marking, repeats or skipped rows');
    const again = read('Meat,Cut,Probe 1 target (C)\nchicken,WHOLE,80');
    assert.ok(again.setups[0].setup === page.BUILT_IN[0].setup && again.setups[0].number === 2 && !again.setups[0].already, 'a setup of the same name didn’t get a new version');
  },
};
const results = await Promise.all(Object.entries(checks).map(async ([name, check]) => {
  try { await check(); console.log('pass ', name); return true; } catch (e) { console.log('FAIL ', name + ':', e.message); return false; }
}));
process.exit(results.every(Boolean) ? 0 : 1);
