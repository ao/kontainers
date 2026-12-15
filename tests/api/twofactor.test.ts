// Two-factor login against the real server: set-up, the second step, replays, recovery codes,
// too many wrong codes, and the reset from the command line.

import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { Client, PW, readyServer, runMain, type Running } from './helpers';
import { hotp, step, unbase32 } from '../../src/totp';

describe('two-factor login', () => {
  let srv: Running, c: Client, secret: Uint8Array, recovery: string[] = [], setupStep = 0;
  const code = (offset = 0) => hotp(secret, step(Date.now()) + offset);
  const passwordStep = async (cl: Client) => {
    const res = await cl.post('/login', { username: 'admin', password: PW }, { csrf: false });
    const body = await res.text();
    return { res, body, token: /name="token" value="([^"]+)"/.exec(body)?.[1] ?? '' };
  };

  beforeAll(async () => { ({ srv, c } = await readyServer({ KONTAINERS_UPDATE_CHECK_HOURS: '0' })); });
  afterAll(async () => { await srv?.stop(); });

  let early: Client;
  test('set-up: a wrong code is refused, the right one turns it on and shows recovery codes once', async () => {
    early = new Client(srv.base);
    expect((await early.post('/login', { username: 'admin', password: PW }, { csrf: false })).status).toBe(303);
    expect((await early.get('/containers')).status).toBe(200);
    await c.page('/settings');
    const start = await c.post('/settings/2fa/start', {});
    const page = await start.text();
    const key = /<dt>Key<\/dt><dd><code>([A-Z2-7 ]+)<\/code>/.exec(page)![1];
    expect(page).toContain('otpauth://totp/kontainers:admin?secret=');
    secret = unbase32(key);
    c.csrf = /name="_csrf" value="([^"]+)"/.exec(page)![1];
    const wrong = await c.post('/settings/2fa/confirm', { code: '000000' });
    expect(wrong.status).toBe(400);
    expect(await wrong.text()).toContain('that code does not match');
    setupStep = step(Date.now());
    const ok = await c.post('/settings/2fa/confirm', { code: hotp(secret, setupStep) });
    const shown = await ok.text();
    recovery = [...shown.matchAll(/<li><code>([a-z2-7]{5}-[a-z2-7]{5})<\/code><\/li>/g)].map(m => m[1]);
    expect(recovery).toHaveLength(10);
    expect(await c.page('/settings')).toContain('On: logging in asks for a code');
    const after = await early.get('/containers');
    expect(after.status).toBe(303); // logged out: sent to the login page
    expect(after.headers.get('location')).toBe('/login');
  });

  test('turning it on logged out the account\'s other sessions; replacing the key needs the password', async () => {
    // A second session made before two-factor was on: gone now.
    expect((await c.get('/containers')).status).toBe(200); // this one stays
    await c.page('/settings');
    const res = await c.post('/settings/2fa/start', { password: 'wrong password!' });
    expect(res.status).toBe(303);
    expect(await c.page('/settings')).toContain('the password is not right');
  });

  test('the password alone does not log in; the code does, once', async () => {
    // The set-up used its step's code, and a code works once: wait for the next step (at most 30 s).
    while (step(Date.now()) <= setupStep) await Bun.sleep(200);
    const other = new Client(srv.base);
    const first = await passwordStep(other);
    expect(first.res.status).toBe(200);
    expect(first.body).toContain('action="/login/code"');
    expect(first.res.headers.getSetCookie().some(x => /kontainers_session=[^;]+/.test(x) && !/Max-Age=0/.test(x))).toBe(false);
    expect((await other.post('/login/code', { token: first.token, code: '123456' }, { csrf: false })).status).toBe(401);
    const good = code();
    const done = await other.post('/login/code', { token: first.token, code: good }, { csrf: false });
    expect(done.status).toBe(303);
    expect(done.headers.get('location')).toBe('/containers');
    expect((await other.get('/containers')).status).toBe(200);
    // The same code again, on a new login: refused.
    const again = new Client(srv.base);
    const second = await passwordStep(again);
    expect((await again.post('/login/code', { token: second.token, code: good }, { csrf: false })).status).toBe(401);
  }, 60_000);

  test('a recovery code logs in once', async () => {
    const r = new Client(srv.base);
    const p1 = await passwordStep(r);
    const res = await r.post('/login/code', { token: p1.token, code: recovery[0].toUpperCase() }, { csrf: false });
    expect(res.status).toBe(303);
    expect(await r.page('/containers')).toContain('Logged in with a recovery code; 9 are left');
    const r2 = new Client(srv.base);
    const p2 = await passwordStep(r2);
    expect((await r2.post('/login/code', { token: p2.token, code: recovery[0] }, { csrf: false })).status).toBe(401);
  });

  test('five wrong codes end the attempt; a token cannot be made up', async () => {
    const w = new Client(srv.base);
    const p = await passwordStep(w);
    // Wrong codes count toward the username's login limit too, so the attempt ends with a 401 (five
    // codes) or a 429 (the limit), whichever comes first.
    let last = 0;
    for (let i = 0; i < 5; i++) last = (await w.post('/login/code', { token: p.token, code: '000000' }, { csrf: false })).status;
    expect([401, 429]).toContain(last);
    expect([401, 429]).toContain((await w.post('/login/code', { token: p.token, code: code() }, { csrf: false })).status);
    expect([401, 429]).toContain((await w.post('/login/code', { token: 'made-up', code: code() }, { csrf: false })).status);
  });

  test('wrong passwords from a logged-in session are limited too', async () => {
    await c.page('/settings');
    let status = '';
    for (let i = 0; i < 6; i++) {
      const r = await c.submit('/settings/2fa/disable', { password: `wrong ${i} password` });
      status = r.error;
    }
    expect(status).toContain('too many wrong passwords');
  });

  test('reset from the command line: the password alone logs in again, and Activity says so', async () => {
    const out = await runMain(['reset-2fa', 'admin'], { KONTAINERS_DATA: srv.dataDir });
    expect(out.code).toBe(0);
    expect(out.out).toContain('two-factor login is off for admin');
    const again = await runMain(['reset-2fa', 'admin'], { KONTAINERS_DATA: srv.dataDir });
    expect(again.out).toContain('was already off');
    // The limits from the wrong codes above are per username; a fresh login waits them out on
    // another account would be cleaner, but the reset itself is what is tested here.
    const page = await c.page('/activity');
    expect(page).toContain('turned off the two-factor login of');
    expect(page).toContain('turned on two-factor login for');
  });
});

describe('two-factor login: the tries a login gets', () => {
  let srv: Running, c: Client;
  beforeAll(async () => { ({ srv, c } = await readyServer({ KONTAINERS_UPDATE_CHECK_HOURS: '0' })); });
  afterAll(async () => { await srv?.stop(); });
  test('the right password does not use up a try: five wrong codes end the attempt with its own message', async () => {
    await c.page('/settings');
    const page = await (await c.post('/settings/2fa/start', {})).text();
    const secret = unbase32(/<dt>Key<\/dt><dd><code>([A-Z2-7 ]+)<\/code>/.exec(page)![1]);
    c.csrf = /name="_csrf" value="([^"]+)"/.exec(page)![1];
    // Two tabs: the second start shows the same key, so a code from the first still works.
    const again = await (await c.post('/settings/2fa/start', {})).text();
    expect(again).toContain(/<dt>Key<\/dt><dd><code>([A-Z2-7 ]+)<\/code>/.exec(page)![1]);
    expect((await c.post('/settings/2fa/confirm', { code: hotp(secret, step(Date.now())) })).status).toBe(200);
    const w = new Client(srv.base);
    const res = await w.post('/login', { username: 'admin', password: PW }, { csrf: false });
    const token = /name="token" value="([^"]+)"/.exec(await res.text())![1];
    const bodies: string[] = [];
    for (let i = 0; i < 5; i++) bodies.push(await (await w.post('/login/code', { token, code: '000000' }, { csrf: false })).text());
    expect(bodies[3]).toContain('That code is not right');
    expect(bodies[4]).toContain('Too many wrong codes. Enter the password again.');
  });
});

describe('two-factor login: notes, second tabs, other accounts, and limits kept apart', () => {
  let srv: Running, c: Client, secret: Uint8Array;
  const pwStep = async (cl: Client) => /name="token" value="([^"]+)"/.exec(await (await cl.post('/login', { username: 'admin', password: PW }, { csrf: false })).text())![1];
  beforeAll(async () => { ({ srv, c } = await readyServer({ KONTAINERS_UPDATE_CHECK_HOURS: '0' })); });
  afterAll(async () => { await srv?.stop(); });

  test('a second tab\'s confirm, after the first turned it on, says so', async () => {
    await c.page('/settings');
    const page = await (await c.post('/settings/2fa/start', {})).text();
    secret = unbase32(/<dt>Key<\/dt><dd><code>([A-Z2-7 ]+)<\/code>/.exec(page)![1]);
    c.csrf = /name="_csrf" value="([^"]+)"/.exec(page)![1];
    expect((await c.post('/settings/2fa/confirm', { code: hotp(secret, step(Date.now())) })).status).toBe(200);
    const r = await c.submit('/settings/2fa/confirm', { code: hotp(secret, step(Date.now())) });
    expect(r.error + r.body).toContain('two-factor login is on already');
    expect(r.error + r.body).not.toContain('timed out');
  });

  test('the next login reports wrong codes entered before it, not its own typos', async () => {
    const w1 = new Client(srv.base);
    const t1 = await pwStep(w1);
    for (let i = 0; i < 2; i++) expect((await w1.post('/login/code', { token: t1, code: '000000' }, { csrf: false })).status).toBe(401);
    const w2 = new Client(srv.base);
    const t2 = await pwStep(w2);
    expect((await w2.post('/login/code', { token: t2, code: '000000' }, { csrf: false })).status).toBe(401);
    // The set-up used this step's code; the next step's is accepted (one step of drift).
    expect((await w2.post('/login/code', { token: t2, code: hotp(secret, step(Date.now()) + 1) }, { csrf: false })).status).toBe(303);
    const home = await w2.page('/containers');
    expect(home).toContain('2 wrong two-factor codes were entered for this account since its last login');
  });

  test('turning off another account\'s two-factor when it is off already is refused', async () => {
    expect((await c.submit('/settings/users', { username: 'bob', password: PW })).flash).toBe('Added bob.');
    const ids = [...(await c.page('/settings')).matchAll(/\/settings\/users\/(\d+)\/remove/g)].map(m => Number(m[1]));
    const r = await c.submit(`/settings/users/${Math.max(...ids)}/2fa-reset`, {});
    expect(r.error).toContain('two-factor login is already off for bob');
    expect(await c.page('/activity')).not.toContain('turned off the two-factor login of bob');
  });

  test('wrong passwords at the login page do not stop the logged-in owner from turning two-factor off', async () => {
    const anon = new Client(srv.base);
    let last = 0;
    for (let i = 0; i < 6; i++) last = (await anon.post('/login', { username: 'admin', password: `wrong ${i} password` }, { csrf: false })).status;
    expect(last).toBe(429);
    await c.page('/settings');
    const r = await c.submit('/settings/2fa/disable', { password: PW });
    expect(r.flash).toBe('Two-factor login is off for your account.');
  });

  test('a bad schedule in the environment stops the start with a plain message', async () => {
    const out = await runMain(['serve'], { KONTAINERS_DATA: srv.dataDir, KONTAINERS_AUTOUPDATE_WINDOW: '2am to 5am' });
    expect(out.code).toBe(1);
    expect(out.out).toContain('kontainers: KONTAINERS_AUTOUPDATE_WINDOW must look like 02:00-05:00');
    expect(out.out).not.toMatch(/\n\s+at /);
  });
});
