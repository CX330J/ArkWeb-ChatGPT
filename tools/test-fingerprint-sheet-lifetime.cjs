'use strict';

// Exercise the real component, including its Watch callback, without an ArkUI device.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const sourcePath = process.env.ARKWEB_FINGERPRINT_SHEET_SOURCE_FILE ||
  path.join(__dirname, '../entry/src/main/ets/app/ShellPanels.ets');
const source = fs.readFileSync(sourcePath, 'utf8').replace(/\r\n/g, '\n');
const start = source.indexOf('export struct FingerprintSheetHost {');
const end = source.indexOf('\n}\n', start);
assert.ok(start >= 0 && end > start, 'Find the complete production FingerprintSheetHost');
const { outputText, diagnostics } = ts.transpileModule(
  source.slice(start, end + 3).replace('export struct', 'class'), {
    reportDiagnostics: true,
    compilerOptions: {
      target: ts.ScriptTarget.ES2021,
      experimentalDecorators: true
    }
  });
assert.deepEqual(diagnostics.map(diagnostic => diagnostic.messageText), []);

const actions = [
  { name: 'save', callback: 'onSave', method: 'saveEditedFingerprint' },
  { name: 'randomize', callback: 'onRandomize', method: 'regenerateFingerprint' }
];
const outcomes = ['resolve', 'reject'];
const tick = () => new Promise(resolve => setImmediate(resolve));

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((resolvePromise, rejectPromise) => {
    resolve = resolvePromise;
    reject = rejectPromise;
  });
  return { promise, resolve, reject };
}

function fixture() {
  const profiles = [{ id: 'profile_A' }, { id: 'profile_B' }];
  const snapshot = { profiles, activeProfile: profiles[0] };
  const watchers = [];
  let rendered;
  const Host = new Function(
    'State', 'Prop', 'Watch', 'buildDefaultAppUiSnapshot',
    'FingerprintDetailSheet', 'US_MOBILE_DEVICE_PRESETS',
    outputText + '\nreturn FingerprintSheetHost;'
  )(
    () => {}, () => {},
    method => (_prototype, property) => { watchers.push({ property, method }); },
    () => snapshot,
    props => { rendered = props; },
    []
  );
  const screen = { visible: false, doneCalls: [] };
  const calls = [];
  const subscriptions = new Set();
  let unsubscribed = 0;
  const coordinator = {
    subscribe(listener) {
      subscriptions.add(listener);
      listener(snapshot);
      return () => {
        assert.equal(subscriptions.delete(listener), true, 'Unsubscribe each listener once');
        unsubscribed++;
      };
    },
    saveEditedFingerprint(profileId, updated) {
      const operation = { ...deferred(), method: 'saveEditedFingerprint', profileId, updated };
      calls.push(operation);
      return operation.promise;
    },
    regenerateFingerprint(profileId) {
      const operation = { ...deferred(), method: 'regenerateFingerprint', profileId };
      calls.push(operation);
      return operation.promise;
    }
  };

  function sheet(name, profileId = 'profile_A') {
    const host = new Host();
    host.profileId = profileId;
    host.coordinator = coordinator;
    host.onDone = () => {
      screen.doneCalls.push(name);
      screen.visible = false;
    };
    screen.visible = true;
    host.aboutToAppear();
    return host;
  }

  function render(host) {
    rendered = undefined;
    host.build();
    assert.ok(rendered, 'Run the real build callback');
    assert.equal(rendered.profile.id, host.profileId, 'Build the currently selected profile');
    return rendered;
  }

  function changeProfile(host, profileId) {
    if (host.profileId === profileId) return;
    host.profileId = profileId;
    // ArkUI invokes the decorated production watcher when a Prop changes.
    for (const watcher of watchers) {
      if (watcher.property === 'profileId') {
        assert.equal(typeof host[watcher.method], 'function', 'Invoke the real Watch method');
        host[watcher.method]();
      }
    }
    render(host);
  }

  function begin(host, action) {
    const props = render(host);
    const count = calls.length;
    const updated = { marker: 'synthetic-fingerprint-draft' };
    props[action.callback](updated);
    assert.equal(calls.length, count + 1, 'Start exactly one coordinator operation');
    const operation = calls[count];
    assert.equal(operation.method, action.method);
    assert.equal(operation.profileId, host.profileId, 'Capture the intended target at invocation');
    if (action.name === 'save') {
      assert.equal(operation.updated, updated, 'Pass the actual draft to the coordinator');
    }
    return operation;
  }

  async function settle(operation, outcome) {
    operation[outcome](outcome === 'reject' ? new Error('Synthetic fingerprint edit failure') : undefined);
    await tick();
  }

  function assertOpen() {
    assert.equal(screen.visible, true, 'A stale operation must leave the visible sheet open');
    assert.deepEqual(screen.doneCalls, [], 'A stale operation must not call onDone');
  }

  function assertClosed(name) {
    assert.equal(screen.visible, false, 'The current operation closes its sheet');
    assert.deepEqual(screen.doneCalls, [name], 'Close the current sheet exactly once');
  }

  return {
    screen, calls, subscriptions, sheet, render, changeProfile, begin, settle, assertOpen, assertClosed,
    get unsubscribed() { return unsubscribed; }
  };
}

for (const action of actions) {
  for (const outcome of outcomes) {
    const label = `${action.name} / ${outcome}`;

    test(`${label}: a current edit closes its sheet exactly once`, async () => {
      const f = fixture();
      const host = f.sheet('current');
      const operation = f.begin(host, action);
      f.assertOpen();
      await f.settle(operation, outcome);
      f.assertClosed('current');
      host.aboutToDisappear();
      assert.equal(f.subscriptions.size, 0);
    });

    test(`${label}: a destroyed host cannot close its replacement`, async () => {
      const f = fixture();
      const oldHost = f.sheet('old');
      const oldOperation = f.begin(oldHost, action);
      oldHost.aboutToDisappear();
      assert.equal(f.unsubscribed, 1);
      const newHost = f.sheet('replacement', 'profile_B');
      await f.settle(oldOperation, outcome);
      f.assertOpen();
      assert.equal(f.subscriptions.size, 1, 'Keep only the replacement subscribed');
      await f.settle(f.begin(newHost, action), outcome);
      f.assertClosed('replacement');
      newHost.aboutToDisappear();
    });

    test(`${label}: disappearing and reappearing invalidates an earlier edit`, async () => {
      const f = fixture();
      const host = f.sheet('reappeared');
      const oldOperation = f.begin(host, action);
      host.aboutToDisappear();
      host.aboutToAppear();
      assert.equal(f.unsubscribed, 1);
      assert.equal(f.subscriptions.size, 1, 'Subscribe the reappeared lifetime once');
      await f.settle(oldOperation, outcome);
      f.assertOpen();
      await f.settle(f.begin(host, action), outcome);
      f.assertClosed('reappeared');
      host.aboutToDisappear();
    });

    test(`${label}: an earlier edit cannot close a different profile`, async () => {
      const f = fixture();
      const host = f.sheet('new-profile');
      const oldOperation = f.begin(host, action);
      f.changeProfile(host, 'profile_B');
      assert.equal(oldOperation.profileId, 'profile_A', 'Preserve the operation target');
      await f.settle(oldOperation, outcome);
      f.assertOpen();
      await f.settle(f.begin(host, action), outcome);
      f.assertClosed('new-profile');
      host.aboutToDisappear();
    });

    test(`${label}: changing profiles away and back invalidates the original edit`, async () => {
      const f = fixture();
      const host = f.sheet('returned-profile');
      const oldOperation = f.begin(host, action);
      f.changeProfile(host, 'profile_B');
      f.changeProfile(host, 'profile_A');
      await f.settle(oldOperation, outcome);
      f.assertOpen();
      await f.settle(f.begin(host, action), outcome);
      f.assertClosed('returned-profile');
      host.aboutToDisappear();
    });
  }

  test(`${action.name}: a retained callback does nothing after the host disappears`, () => {
    const f = fixture();
    const host = f.sheet('old');
    const retainedCallback = f.render(host)[action.callback];
    host.aboutToDisappear();
    const replacement = f.sheet('replacement', 'profile_B');
    retainedCallback({ marker: 'synthetic-fingerprint-draft' });
    assert.equal(f.calls.length, 0, 'Do not edit through a disposed host');
    f.assertOpen();
    replacement.aboutToDisappear();
  });
}
