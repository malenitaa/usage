const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const Module = require('node:module');

// A throwaway home, set before the reader loads: it resolves its paths once,
// and the tests must never see the real ~/.claude.
const home = fs.mkdtempSync(path.join(os.tmpdir(), 'claude-usage-test-'));
process.env.HOME = home;
process.env.USERPROFILE = home;
const claudeDir = path.join(home, '.claude');
fs.mkdirSync(path.join(claudeDir, 'quota-status'), { recursive: true });
test.after(() => fs.rmSync(home, { recursive: true, force: true }));

// Outside Electron there is no app object; the reader only needs the locale.
const load = Module._load;
Module._load = function (request, ...rest) {
  return request === 'electron' ? { app: { getLocale: () => 'en' } } : load.call(this, request, ...rest);
};

const { readQuotaStatus, worstPct } = require('../src/quota-reader');

const now = Math.floor(Date.now() / 1000);
const win = (pct, resetsIn) => ({ pct, resets_at: now + resetsIn, captured_at: now, stale_suspect: false });
const entry = (account, age, five_hour, seven_day) =>
  ({ account, available: true, written_at: now - age, five_hour, seven_day });

function read(entries, config = {}) {
  fs.writeFileSync(path.join(claudeDir, 'usage-app-config.json'), JSON.stringify(config));
  fs.writeFileSync(path.join(claudeDir, 'quota-status', 'current.json'), JSON.stringify({
    schema: 2, written_at: now, accounts: Object.fromEntries(entries.map((e) => [e.account, e]))
  }));
  return readQuotaStatus();
}
const names = (status) => status.accounts.map((a) => a.account);

test('an expired window does not count, in the ring or in the panel', async () => {
  const status = await read([entry('a', 10, win(95, -60), win(20, 86400))]);
  assert.equal(worstPct(status), 20);
  assert.equal(status.accounts[0].five_hour.pct, null);
  assert.equal(status.accounts[0].five_hour.resets_at, now - 60);
  assert.equal(status.accounts[0].seven_day.pct, 20);
});

test('a live window still counts', async () => {
  const status = await read([entry('a', 10, win(95, 3600), win(20, 86400))]);
  assert.equal(worstPct(status), 95);
});

for (const [shared, b] of [
  ['5h', entry('b', 20, win(80, 3600), win(70, 200000))],
  ['7d', entry('b', 20, win(80, 7200), win(70, 86400))]
]) {
  test(`two accounts sharing only the ${shared} reset stay separate`, async () => {
    const status = await read([entry('a', 10, win(30, 3600), win(20, 86400)), b]);
    assert.deepEqual(names(status), ['a', 'b']);
    assert.equal(worstPct(status), 80);
  });
}

test('entries sharing both resets are one account, newest name wins', async () => {
  const status = await read([
    entry('old', 20, win(30, 3600), win(20, 86400)),
    entry('new', 10, win(31, 3600), win(21, 86400))
  ]);
  assert.deepEqual(names(status), ['new']);
});

test('staleMinutes 0 skips the cutoff but not accounts whose windows all ended', async () => {
  const config = { staleMinutes: 0 };
  const old = await read([entry('a', 90000, win(30, -800), win(20, 1000))], config);
  assert.deepEqual(names(old), ['a']);
  const ended = await read([entry('a', 900000, win(30, -800000), win(20, -1000))], config);
  assert.equal(ended.available, false);
});
