// Setups on the server's side: what a version may hold, the built-in ones, and the US safe minimums.
// home.mjs keeps the user's own while they share them, and mcp.mjs shows them to AI apps. Temperatures are in °C, rest in minutes.
import {Refused, text} from './share.mjs';

const UUID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
const between = (v, least, most) => typeof v === 'number' && v >= least && v <= most;

// A version with nothing in it but what a version has. Refuses one that the page's form wouldn't save.
export function cleanVersion(v) {
  const no = why => { throw new Refused(400, why); }, meat = text(v?.meat, 60).trim();
  if (!UUID.test(v?.id) || !UUID.test(v.setup)) no('A version and its setup need ids');
  if (!meat) no('Say which meat or food it is for');
  if (!between(v.rest ?? 0, 0, 1440)) no('Rest must be between 0 and 1440 minutes');
  const alarms = [0, 1].map(i => {
    const {mode = 'off', high, low} = v.alarms?.[i] ?? {};
    if (!['off', 'target', 'range'].includes(mode)) no(`Probe ${i + 1}’s alarm must be off, target or range`);
    if (mode !== 'off' && !between(high, 0, 300)) no(`Probe ${i + 1} needs a high temperature between 0 and 300 °C`);
    if (mode === 'range' && !(between(low, 0, 300) && low < high)) no(`Probe ${i + 1} needs a low temperature below the high one`);
    return {mode, ...mode !== 'off' && {high}, ...mode === 'range' && {low}};
  });
  return {id: v.id, setup: v.setup, ...between(v.made, 0, 1e11) && {made: v.made}, meat, cut: text(v.cut, 60).trim(), roles: [0, 1].map(i => text(v.roles?.[i], 40).trim()),
    alarms, rest: v.rest ?? 0, notes: text(v.notes, 5000).trim(), ...text(v.by, 80) && {by: text(v.by, 80)}};
}

// ---- The rest is also in dashboard.html, which has to work without this file. check_page.mjs checks that they match. ----
export const BUILT_IN = [
  ['Chicken', 'Whole', ['Breast', 'Thigh'], [73.9, 73.9], 0, 'US safe minimum: 165 °F (73.9 °C). Keep the probes off the bone.'],
  ['Turkey', 'Whole', ['Breast', 'Thigh'], [73.9, 73.9], 0, 'US safe minimum: 165 °F (73.9 °C). Keep the probes off the bone.'],
  ['Beef', 'Steak or roast', ['Center', ''], [62.8], 3, 'US safe minimum: 145 °F (62.8 °C), then 3 minutes of rest.'],
  ['Pork', 'Chop or roast', ['Center', ''], [62.8], 3, 'US safe minimum: 145 °F (62.8 °C), then 3 minutes of rest.'],
  ['Lamb', 'Chop or roast', ['Center', ''], [62.8], 3, 'US safe minimum: 145 °F (62.8 °C), then 3 minutes of rest.'],
  ['Ground meat', 'Beef, pork or lamb', ['Center', ''], [71.1], 0, 'US safe minimum: 160 °F (71.1 °C). Ground poultry needs 165 °F (73.9 °C).'],
  ['Fish', 'Fillet or whole', ['Thickest part', ''], [62.8], 0, 'US safe minimum: 145 °F (62.8 °C).'],
].map(([meat, cut, roles, temps, rest, notes], i) => {
  const id = n => `7e3b1c00-5a1e-4c00-8${n}00-0000000000${String(i + 1).padStart(2, '0')}`;
  return {id: id(1), setup: id(0), meat, cut, roles, alarms: [0, 1].map(p => temps[p] ? {mode: 'target', high: temps[p]} : {mode: 'off'}), rest, notes};
});
export function safeMinimum(...words) {
  const name = words.join(' ').toLowerCase();
  return /stuff|casserole|leftover|reheat|chicken|turkey|duck|goose|poultry|quail|pheasant|\bhens?\b/.test(name) ? 73.9
    : /ground|minced?\b|sausage|burger|meatball|meatloaf|bratwurst|rabbit|venison|\beggs?\b/.test(name) ? 71.1
    : /beef|pork|lamb|veal|goat|bison|\bham\b|steak|brisket|\bribs?\b|\broast\b|\bchops?\b|fish|salmon|tuna|trout|\bcod\b|halibut/.test(name) ? 62.8 : null;
}
export const notMeat = role => /smoker|\bpit\b|oven|grill|\bair\b|water/i.test(role ?? '');
