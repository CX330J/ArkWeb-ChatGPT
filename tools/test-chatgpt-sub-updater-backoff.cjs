'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
    'tools/ohpm/node_modules/typescript/lib/typescript.js'));

require.extensions['.ets'] = (loaded, file) => {
  loaded._compile(ts.transpileModule(fs.readFileSync(file, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, file);
};

const updaterPath = path.resolve(__dirname,
  '../entry/src/main/ets/proxy/subscription/SubscriptionUpdater.ets');
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  if (parent && parent.filename === updaterPath && name === '../../core/logging/SafeLogger') {
    return { appLogger: { warn() {} } };
  }
  if (parent && parent.filename === updaterPath && name === './Subscriptions') {
    return { redactUrlSecrets: value => value, Subscriptions: class {} };
  }
  return originalLoad.call(this, name, parent, main);
};
let SubscriptionUpdater;
try {
  ({ SubscriptionUpdater } = require(updaterPath));
} finally {
  Module._load = originalLoad;
}

const CHECK_THROTTLE_MS = 6 * 60 * 60 * 1000;
const RETRY_BACKOFF_MS = 10 * 60 * 1000;
const NOW = 1_900_000_000_000;
const retryTimestamp = NOW - CHECK_THROTTLE_MS + RETRY_BACKOFF_MS;

function fakeSubs(results, refreshable = true) {
  const resultList = Array.isArray(results) ? results : [results];
  const records = resultList.map((result, index) => ({
    id: 'sub-' + index,
    name: 'Subscription ' + index,
    updatedAt: 1,
    updateIntervalHours: 1
  }));
  let calls = 0;
  return {
    async init() {},
    list() { return records; },
    hasRefreshableSource() { return refreshable; },
    getActiveId() { return records.length > 0 ? records[0].id : ''; },
    async refreshSubscription() {
      const result = resultList[calls++];
      if (result instanceof Error) {
        throw result;
      }
      return result;
    },
    get refreshCalls() { return calls; }
  };
}

function reset() {
  SubscriptionUpdater.inFlight = null;
  SubscriptionUpdater.lastCheckAt = 0;
}

async function test(name, body) {
  await body();
  console.log('PASS ' + name);
}

(async () => {
  const originalNow = Date.now;
  Date.now = () => NOW;
  try {
    await test('fresh fetch stamps the full throttle and persists the same timestamp', async () => {
      reset();
      const persisted = [];
      const subs = fakeSubs({ ok: true });
      const outcome = await SubscriptionUpdater.maybeUpdate(subs, () => false, async () => true,
        { onCheckedAt: timestamp => persisted.push(timestamp) });
      assert.equal(outcome.updated, true);
      assert.equal(SubscriptionUpdater.lastCheckAt, NOW);
      assert.deepEqual(persisted, [NOW]);
    });

    await test('all failed fetches receive the 10-minute retry backoff', async () => {
      reset();
      const persisted = [];
      const subs = fakeSubs({ ok: false, error: 'offline' });
      await SubscriptionUpdater.maybeUpdate(subs, () => false, async () => true,
        { onCheckedAt: timestamp => persisted.push(timestamp) });
      assert.equal(SubscriptionUpdater.lastCheckAt, retryTimestamp);
      assert.deepEqual(persisted, [retryTimestamp]);
      assert.equal(subs.refreshCalls, 1);
    });

    await test('stale-cache fallback receives retry backoff unless another fetch is fresh', async () => {
      reset();
      const staleOnly = fakeSubs({ ok: true, error: 'using cached subscription' });
      await SubscriptionUpdater.maybeUpdate(staleOnly, () => false, async () => true);
      assert.equal(SubscriptionUpdater.lastCheckAt, retryTimestamp);

      reset();
      const mixed = fakeSubs([{ ok: true, error: 'using cached subscription' }, { ok: true }]);
      await SubscriptionUpdater.maybeUpdate(mixed, () => false, async () => true);
      assert.equal(SubscriptionUpdater.lastCheckAt, NOW);
      assert.equal(mixed.refreshCalls, 2);
    });

    await test('thrown fetch still stamps retry backoff in finally', async () => {
      reset();
      await SubscriptionUpdater.maybeUpdate(fakeSubs(new Error('network failure')),
        () => false, async () => true);
      assert.equal(SubscriptionUpdater.lastCheckAt, retryTimestamp);
      assert.equal(SubscriptionUpdater.inFlight, null);
    });

    await test('no-due path keeps the early full stamp and busy skip stays unstamped', async () => {
      reset();
      const noDue = fakeSubs([], false);
      assert.equal(await SubscriptionUpdater.maybeUpdate(noDue, () => false, async () => true), null);
      assert.equal(SubscriptionUpdater.lastCheckAt, NOW);

      reset();
      const busy = fakeSubs({ ok: true });
      assert.equal(await SubscriptionUpdater.maybeUpdate(busy, () => true, async () => true), null);
      assert.equal(SubscriptionUpdater.lastCheckAt, 0);
      assert.equal(busy.refreshCalls, 0);
    });
  } finally {
    Date.now = originalNow;
  }
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
