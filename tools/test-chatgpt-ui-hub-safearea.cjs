
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/app/ShellPanels.ets'), 'utf8');
const hostStart = source.indexOf('export struct ControlHubModalHost');
const hostEnd = source.indexOf('export struct FingerprintSheetHost', hostStart);
assert.ok(hostStart >= 0 && hostEnd > hostStart, 'ControlHubModalHost source exists');
const host = source.slice(hostStart, hostEnd);

assert.ok(host.includes("@StorageProp('insets.top')"), "top inset is observed reactively");
assert.ok(host.includes("@StorageProp('insets.bottom')"), "bottom inset is observed reactively");
assert.ok(host.includes("@StorageProp('win.widthPx')"), "window width is observed reactively");
assert.ok(host.includes("this.getUIContext().px2vp(this.windowWidthPx) <= this.surfaceWidthVp"),
  "safe-area padding is limited to docked tablet layouts");
assert.ok(host.includes("this.dockedSafeAreaInsetVp(this.insetsTopPx)"), "top inset is applied");
assert.ok(host.includes("this.dockedSafeAreaInsetVp(this.insetsBottomPx)"), "bottom inset is applied");

console.log("PASS tablet Control Hub top/bottom safe-area padding");
