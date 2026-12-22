'use strict';

// Source-level ArkUI contract. No device, emulator, or DevEco runtime required.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ui = path.resolve(__dirname, '../entry/src/main/ets/ui');
const read = file => fs.readFileSync(path.join(ui, file), 'utf8').replace(/\r/g, '')
  .replace(/\/\*[\s\S]*?\*\/|^[ \t]*\/\/.*$/gm, comment => comment.replace(/[^\n]/g, ''));
const theme = read('theme/DesignTokens.ets');
const tokens = Object.fromEntries([...theme.matchAll(/export const (\w+): number = ([\d.]+);/g)]
  .map(([, name, value]) => [name, Number(value)]));
const expected = {
  SPACE_XS: 4, SPACE_SM: 8, SPACE_LG: 16,
  TITLE_SHEET: 18, TITLE_SECTION: 15, TITLE_ROW: 14, BODY: 13, BUTTON_PRIMARY: 14,
  BUTTON_COMPACT: 12, CAPTION: 12, BADGE: 11, SEGMENT_LABEL: 13, FONT_ICON: 16,
  WEIGHT_REGULAR: 400, WEIGHT_MEDIUM: 500, WEIGHT_SEMI: 600, WEIGHT_BOLD: 700,
  BUTTON_PRIMARY_HEIGHT: 40, BUTTON_PRIMARY_RADIUS: 11, BUTTON_PRIMARY_PADDING: 14,
  BUTTON_COMPACT_HEIGHT: 32, BUTTON_COMPACT_RADIUS: 9, BUTTON_COMPACT_PADDING: 8,
  CARD_PADDING: 12, CARD_GAP: 10, CARD_RADIUS: 14, CARD_BORDER: 0.5,
  CONTROL_RADIUS: 10, FIELD_HEIGHT: 40, SEGMENT_BAR_HEIGHT: 38
};
for (const [name, value] of Object.entries(expected)) assert.equal(tokens[name], value, name);
assert.match(theme, /FIELD_PLACEHOLDER: Font = \{ size: BODY, weight: WEIGHT_REGULAR \}/);
for (const kind of ['PRIMARY', 'COMPACT']) {
  assert.match(theme, new RegExp(`${kind}_INSETS: Padding = \\{ left: BUTTON_${kind}_PADDING, right: BUTTON_${kind}_PADDING \\}`));
}

const pages = [
  'accounts/AccountCard', 'accounts/AccountTabView', 'accounts/FingerprintDetailSheet',
  'advanced/AdvancedProxyTabView', 'advanced/AutoSelectScoreCard', 'advanced/ChainedProxyCard',
  'advanced/PoolTargetCard', 'advanced/SmartFilterPanel', 'hub/CapsuleBackupPanel',
  'hub/ControlHubSheet', 'proxy/NetworkAutomationCard', 'proxy/NodeExplorerView',
  'proxy/ProxyTabView', 'proxy/ProxyUiWidgets', 'proxy/SubscriptionSheet', 'shell/EdgeControlPill'
];
const sources = new Map(pages.map(page => [page, read(page + '.ets')]));
// Include newly added capsule components. StartupLoadingView belongs to the web shell.
for (const folder of ['accounts', 'advanced', 'hub', 'proxy', 'shell']) {
  for (const file of fs.readdirSync(path.join(ui, folder))) {
    if (!file.endsWith('.ets') || file === 'StartupLoadingView.ets') continue;
    const source = read(`${folder}/${file}`);
    if (/@Component(?:V2)?\b|@Builder\b/.test(source)) sources.set(`${folder}/${file.slice(0, -4)}`, source);
  }
}

// A label must own its modifiers. Stop at the next sibling so a compliant
// neighbour cannot mask a missing font, weight, or geometry on this button.
function components(source) {
  const lines = source.split('\n');
  const result = [];
  for (let i = 0; i < lines.length; i++) {
    const match = lines[i].match(/^( *)(Button|Text|TextInput|TextArea|SymbolGlyph)\(/);
    if (!match) continue;
    const [, indent, type] = match;
    const custom = type === 'Button' && lines[i].endsWith('{');
    let end = i + 1;
    if (custom) {
      while (end < lines.length && lines[end] !== indent + '}') end++;
      assert.ok(end < lines.length, `unclosed custom button at ${i + 1}`);
      end++;
    }
    const start = end;
    while (end < lines.length && (!lines[end].trim() || lines[end].startsWith(indent + ' ') ||
      (custom && lines[end].startsWith(indent + '.')))) end++;
    result.push({ type, custom, line: i + 1, text: lines.slice(i, end).join('\n'),
      attrs: lines.slice(custom ? start : i, end).join('\n') });
  }
  return result;
}

const weights = {
  TITLE_SHEET: 'WEIGHT_BOLD', TITLE_SECTION: 'WEIGHT_SEMI', TITLE_ROW: 'WEIGHT_MEDIUM',
  BODY: 'WEIGHT_REGULAR', BUTTON_PRIMARY: 'WEIGHT_MEDIUM', BUTTON_COMPACT: 'WEIGHT_MEDIUM',
  CAPTION: 'WEIGHT_REGULAR', BADGE: 'WEIGHT_MEDIUM', FONT_ICON: 'WEIGHT_MEDIUM',
  SEGMENT_LABEL: 'tab === this.currentTab ? WEIGHT_SEMI : WEIGHT_MEDIUM',
  'this.segmentFontSize': 'this.effectiveSelected() === option.value ? WEIGHT_SEMI : WEIGHT_MEDIUM'
};
const buttons = [];
let labels = 0;
let fields = 0;
for (const [page, source] of sources) {
  assert.match(source, /from '\.\.\/theme\/DesignTokens'/, page);
  assert.doesNotMatch(source, /\.bypassVsyncCondition\s*\(|\.(?:font|fontSize|fontWeight|minFontSize|maxFontSize)\(\s*['"]?\d/, page);
  assert.doesNotMatch(source, /button(?:Height|Radius):/, page);
  for (const [, value] of source.matchAll(/\bsegmentFontSize:\s*(?:number = )?(\w+)/g)) {
    assert.ok(['BUTTON_COMPACT', 'SEGMENT_LABEL'].includes(value), `${page} segment ${value}`);
  }
  if (page !== 'hub/CapsuleBackupPanel') assert.doesNotMatch(source, /本地诊断日志/, page);
  const controls = components(source);
  for (const { type, custom, line, text, attrs } of controls) {
    const at = `${page}:${line}`;
    const values = key => [...attrs.matchAll(new RegExp(`\\.${key}\\((.*)\\)`, 'g'))].map(m => m[1]);
    const only = (key, value) => assert.deepEqual(values(key), [value], `${at} ${key}`);
    if (type === 'SymbolGlyph') {
      assert.match(text, /\.fontSize\((?:BUTTON_PRIMARY|BUTTON_COMPACT|FONT_ICON|this\.glyphSize)\)/, at);
      continue;
    }
    let role = values('fontSize')[0];
    if (custom) {
      const label = text.match(/^\s*Text\(.+?\)\s*\.fontSize\((\w+)\)/m);
      if (!label) {
        assert.equal(page, 'hub/CapsuleBackupPanel', at);
        assert.match(text, /sys\.symbol\.chevron_left/, at);
        continue;
      }
      role = label[1];
      assert.match(text, /\.maxLines\(1\)\s*\.textOverflow\(\{ overflow: TextOverflow\.Ellipsis \}\)/, at);
      assert.deepEqual(values('fontSize'), [], at);
    } else {
      assert.ok(Object.hasOwn(weights, role), `${at} unexpected font ${role}`);
      only('fontSize', role);
      only('fontWeight', weights[role]);
      labels++;
    }
    if (type === 'TextInput' || type === 'TextArea') {
      assert.equal(role, 'BODY', at);
      only('placeholderFont', 'FIELD_PLACEHOLDER');
      only('borderRadius', 'CONTROL_RADIUS');
      if (type === 'TextInput') only('height', 'FIELD_HEIGHT');
      fields++;
    }
    if (type === 'Text' && attrs.includes('.onClick(') &&
        !/Text\((?:rule\.pattern|option\.label|'⋯'|'✕')\)/.test(text)) {
      assert.equal(role, 'BUTTON_COMPACT', at);
      only('height', 'BUTTON_COMPACT_HEIGHT');
      only('borderRadius', 'BUTTON_COMPACT_RADIUS');
      only('maxLines', '1');
    }
    if (type !== 'Button') continue;
    assert.ok(['BUTTON_PRIMARY', 'BUTTON_COMPACT'].includes(role), `${at} button uses ${role}`);
    assert.match(text, /type: ButtonType\.Normal/, at);
    if (!custom) {
      only('labelStyle', '{ maxLines: 1, overflow: TextOverflow.Ellipsis }');
      assert.ok(attrs.indexOf('.labelStyle(') < attrs.indexOf('.fontSize('), `${at} label overrides font`);
    }
    only('height', `${role}_HEIGHT`);
    only('borderRadius', `${role}_RADIUS`);
    const heroAction = page === 'proxy/ProxyTabView' && /Text\((?:this\.)?model\.(toggleLabel|autoSelectLabel|batchLabel)\)/.test(text);
    only('padding', heroAction ? 'HERO_ACTION_INSETS' : role === 'BUTTON_PRIMARY' ? 'PRIMARY_INSETS' : 'COMPACT_INSETS');
    buttons.push({ page, role, text, attrs });
  }
}

function button(page, label) {
  const found = buttons.filter(b => b.page === page && b.text.includes(label));
  assert.equal(found.length, 1, `${page} ${label}`);
  return found[0];
}
const chain = 'advanced/ChainedProxyCard';
for (const label of ["'保存配置'", "'链路检测'", "'保存并启用链式出口'"]) {
  const action = button(chain, label);
  assert.equal(action.role, 'BUTTON_PRIMARY', label);
  assert.match(action.attrs, /\.fontWeight\(WEIGHT_MEDIUM\)/);
  assert.match(action.attrs, /\.height\(BUTTON_PRIMARY_HEIGHT\)/);
  if (label !== "'保存并启用链式出口'") assert.match(action.attrs, /\.layoutWeight\(1\)/);
}
assert.match(button(chain, "'保存配置'").attrs, /\.onClick\(\(\) => this\.saveNow\(\)\)/);
assert.equal(button(chain, "'解析'").role, 'BUTTON_COMPACT');
const proxy = 'proxy/ProxyTabView';
assert.equal(button(proxy, 'Text(this.model.toggleLabel)').role, 'BUTTON_PRIMARY');
assert.match(sources.get(proxy), /Row\(\{ space: SPACE_XS \}\) \{\s*Button\(\{ type: ButtonType.Normal/);
assert.match(sources.get(proxy), /toggleInk: running \? readableForegroundOn\(ProxyUiColors\.danger\(dark\)\)/);
for (const label of ['autoSelectLabel', 'batchLabel']) {
  assert.equal(button(proxy, `Text(this.model.${label})`).role, 'BUTTON_PRIMARY');
}
assert.match(sources.get('proxy/ProxyUiWidgets'), /struct PrimaryButton \{[\s\S]+?Button\(this\.label,[^}]+}\)\s*\.labelStyle\([^)]+\)\s*\.fontSize\(BUTTON_PRIMARY\)/);
assert.match(sources.get('proxy/SubscriptionSheet'), /PrimaryButton\(\{\s*label: .*'添加订阅'/);
assert.match(sources.get('hub/CapsuleBackupPanel'), /Text\('通用设置'\)[\s\S]*this\.diagnosticsCard\(\)/);
assert.match(sources.get('hub/CapsuleBackupPanel'), /Text\('本地诊断日志'\)/);
assert.match(sources.get('accounts/AccountTabView'), /if \(this\.generalSettingsOpen\) \{\s*CapsuleBackupPanel\(/);
assert.match(sources.get('shell/EdgeControlPill'), /this\.disposed \|\| epoch !== this\.lifecycleEpoch/);
assert.match(sources.get(proxy), /ProxyHeroCard\(\{\s*model: this\.heroCardModel\(\)/);
const explorer = sources.get('proxy/NodeExplorerView');
// f3e057b inlined the nodeRow builder: both windows construct the observed row component directly.
assert.doesNotMatch(explorer, /this\.nodeRow\(/);
assert.equal(explorer.match(/ForEach\(this\.(?:visibleRowsState|visibleTimedOutRowsState), \(model: NodeExplorerRowModel\) => \{\s*NodeExplorerLazyRow\(\{\s*model: model, darkMode: this\.darkMode,/g)?.length, 2);
assert.match(explorer, /struct NodeExplorerLazyRow \{\s*@ObjectLink model: NodeExplorerRowModel/);
assert.match(explorer, /model: model, darkMode: this\.darkMode/);
assert.match(explorer, /\}, \(model: NodeExplorerRowModel\) => model\.nodeName\)/);
assert.match(explorer, /\}, \(model: NodeExplorerRowModel\) => 't_' \+ model\.nodeName\)/);

// Conservative full-width CJK advances at 1.2x. These are layout budgets,
// not screenshots or a substitute for a device font-shaping test.
for (const width of [360, 390, 420]) {
  const inner = width - 2 * (tokens.SPACE_LG + tokens.CARD_PADDING + tokens.CARD_BORDER);
  const paired = (inner - tokens.SPACE_SM) / 2 - 2 * tokens.BUTTON_PRIMARY_PADDING;
  assert.ok(paired >= '保存配置'.length * tokens.BUTTON_PRIMARY * 1.2, `chain at ${width}`);
  const hero = ['toggleLabel', 'autoSelectLabel', 'batchLabel'].map(key => button(proxy, `Text(this.model.${key})`));
  const shares = hero.map(b => Number(b.attrs.match(/\.layoutWeight\((\d+)\)/)[1]));
  assert.deepEqual(shares, [1,1,1]);
  const sum = shares.reduce((a, b) => a + b);
  hero.forEach(({ role }, i) => {
    const available = (inner - 2 * tokens.SPACE_XS) * shares[i] / sum - 2 * tokens.SPACE_XS;
    const glyphs = ['关闭代理', '立即选优', '测速中'][i].length + 1;
    assert.equal(role, 'BUTTON_PRIMARY');
    assert.match(hero[i].text, /\.minFontSize\(BADGE\)/);
    assert.match(hero[i].attrs, /\.height\(BUTTON_PRIMARY_HEIGHT\)/);
    assert.ok(available >= (glyphs - 1) * tokens.BADGE * 1.2 + tokens[role] + 3, `hero button ${i} at ${width}`);
  });
}
console.log(`Cycle 23 passed across ${sources.size} components, ${labels} labels/fields, ${fields} inputs and ${buttons.length} text buttons.`);
