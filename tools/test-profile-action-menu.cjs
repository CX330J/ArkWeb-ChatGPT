'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source = path.join(__dirname, '../entry/src/main/ets/ui/accounts/AccountTabView.ets');
const accountTab = fs.readFileSync(source, 'utf8');
function loadHarness(text) {
  return Function(ts.transpileModule(text, {compilerOptions: {target: ts.ScriptTarget.ES2021}}).outputText)();
}

test('Account menu targets one profile and ignores canceled or stale picks', async () => {
  const start = accountTab.indexOf('  private async openQuickMenu(');
  assert.ok(start >= 0);
  const body = accountTab.slice(start, accountTab.indexOf('\n  }', start) + 4);
  const Menu = loadHarness('const DROPDOWN_ANIM_MS = 180; class View { ' + body + ' } return View;');
  const profile = { id: 'second', name: 'Second' };
  const calls = [];
  let pending;
  const view = Object.assign(new Menu(), {
    disposed: false, lifecycleEpoch: 1, profiles: [profile], isSwitchInProgress: () => false,
    palette: () => ({ textPrimary: 'ink', danger: 'warn' }),
    getUIContext: () => ({ getPromptAction: () => ({ showActionMenu: spec => {
      assert.equal(spec.title, 'Second');
      assert.deepEqual(spec.buttons.map(b => b.color), ['ink', 'ink', 'ink', 'warn', 'warn']);
      return new Promise((resolve, reject) => { pending = { resolve, reject }; });
    } }) }),
    animateGuarded: (_, fn) => fn(), animateState: (_, fn) => fn(),
    setRenamingProfileId(id) { this.renamingProfileId = id; },
    setRenameDraftText(name) { this.renameDraftText = name; },
    revealRenameBar() { calls.push('rename:' + this.renamingProfileId); },
    onEditFingerprint: id => calls.push('edit:' + id),
    onRegenerateFingerprint: id => calls.push('random:' + id),
    confirmClearSession: p => calls.push('confirm-clear:' + p.id),
    confirmDeleteProfile: p => calls.push('confirm-delete:' + p.id)
  });
  for (const index of [0, 1, 2, 3, 4, -1, 6]) {
    const done = view.openQuickMenu(profile);
    pending.resolve({ index });
    await done;
  }
  assert.deepEqual(calls, ['rename:second', 'edit:second', 'random:second',
    'confirm-clear:second', 'confirm-delete:second']);
  const canceled = view.openQuickMenu(profile);
  pending.reject(new Error('cancel'));
  await canceled;
  for (const invalidate of [() => view.lifecycleEpoch++, () => { view.profiles = []; }]) {
    const late = view.openQuickMenu(profile);
    invalidate();
    pending.resolve({ index: 4 });
    await late;
  }
  assert.equal(calls.length, 5);
});
