// Signs one made-up app in to mcp.mjs, uses it, and lets its pass run out. Usage: node check_mcp.mjs
import {createHash} from 'node:crypto';
import {makeMcp} from './mcp.mjs';

let time = 1e9, failed = false;
const home = 'https://x.test', back = 'https://app.test/back', verifier = 'v'.repeat(43), handle = makeMcp({secret: 'test', now: () => time, log() {}});
const send = (path, body, headers) => handle(new Request(home + path, {method: 'POST', body, headers}));
function expect(what, got, want) { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed = true; console.log(ok ? 'pass ' : 'FAIL ', what, ok ? '' : `\n  got  ${JSON.stringify(got)}\n  want ${JSON.stringify(want)}`); }

const {client_id} = await (await send('/register', JSON.stringify({client_name: 'Test', redirect_uris: [back]}))).json();
const ask = uri => '/authorize?' + new URLSearchParams({response_type: 'code', client_id, redirect_uri: uri, code_challenge: createHash('sha256').update(verifier).digest('base64url'), code_challenge_method: 'S256', state: 's'});
expect('a code is never sent to an address the app didn’t register', (await send(ask('https://evil.test/'), '{"choice":"short"}')).status, 400);
const code = new URL((await (await send(ask(back), '{"choice":"short"}')).json()).to).searchParams.get('code');
const token = async o => { const r = await send('/token', new URLSearchParams({client_id, ...o})); return r.ok ? r.json() : r.status; };
expect('a stolen code is useless without its verifier', await token({grant_type: 'authorization_code', code, code_verifier: 'wrong'}), 400);
const first = await token({grant_type: 'authorization_code', code, code_verifier: verifier});
const call = pass => send('/api/mcp', JSON.stringify({jsonrpc: '2.0', id: 1, method: 'tools/call', params: {name: 'read_temperatures'}}), {authorization: `Bearer ${pass}`});
const read = async pass => { const r = await call(pass); return r.ok ? JSON.parse((await r.json()).result.content[0].text) : r.status; };
expect('the reading says it is made up', (await read(first.access_token)).made_up, true);
expect('a renewal note is not a pass', await read(first.refresh_token), 401);
time += 601;
expect('a pass runs out', await read(first.access_token), 401);
const {times_renewed, minutes_since_sign_in} = (await read((await token({grant_type: 'refresh_token', refresh_token: first.refresh_token})).access_token)).connection_test;
expect('a renewed pass works and remembers the sign-in', [times_renewed, minutes_since_sign_in], [1, 10]);
process.exit(failed ? 1 : 0);
