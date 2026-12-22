'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio', 'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const stagePath = path.join(__dirname, '../entry/src/main/ets/application/MyAbilityStage.ets');
const stageSource = fs.readFileSync(stagePath, 'utf8');
const failures = [];
let checks = 0;

function test(name, run) {
  checks++;
  try {
    run();
    console.log('PASS ' + name);
  } catch (error) {
    failures.push({ name, error });
    console.error('FAIL ' + name + ': ' + error.message);
  }
}
function stageFixture(options = {}) {
  const calls = [];
  const preferences = new Map(Object.entries(options.preferences || {}));
  const preferenceRequests = [];
  const timers = new Map();
  let nextTimer = 1;
  const controller = new Proxy({}, {
    get(_target, name) {
      return (...args) => {
        calls.push({ name: String(name), args });
        if (name === 'setAutoPreconnect' && options.autoPreconnectDisableThrows) {
          throw new Error('fixture failure');
        }
        if (name === 'prepareForPageLoad' && options.preconnectThrows) {
          throw new Error('fixture failure');
        }
      };
    }
  });
  const compiled = ts.transpileModule(stageSource, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const sandbox = {
    exports: {},
    Date,
    setTimeout(callback, delay) {
      const timerId = nextTimer++;
      timers.set(timerId, { callback, delay });
      return timerId;
    },
    AppStorage: {
      setOrCreate: () => {},
      get: () => undefined
    },
    require(name) {
      if (name === '@kit.AbilityKit') return { AbilityStage: class {
        constructor() {
          this.context = { bundleCodeDir: '/bundle', filesDir: '/files' };
        }
      }, AbilityConstant: { MemoryLevel: {
        MEMORY_LEVEL_MODERATE: 0, MEMORY_LEVEL_LOW: 1, MEMORY_LEVEL_CRITICAL: 2,
        MEMORY_LEVEL_UI_HIDDEN: 3, MEMORY_LEVEL_BACKGROUND_MODERATE: 4,
        MEMORY_LEVEL_BACKGROUND_LOW: 5, MEMORY_LEVEL_BACKGROUND_CRITICAL: 6
      } } };
      if (name === '@kit.ArkData') return { preferences: {
        getPreferencesSync: (_context, options) => {
          preferenceRequests.push(options);
          return { getSync: (key, fallback) => preferences.get(key) ?? fallback };
        }
      } };
      if (name === '@kit.BasicServicesKit') return { deviceInfo: { abiList: 'x86_64' } };
      if (name === '@kit.ArkWeb') return { webview: {
        WebviewController: controller,
        BackForwardCacheSupportedFeatures: class {},
        RenderProcessMode: { MULTIPLE: 1 },
        SiteIsolationMode: { STRICT: 1 }
      } };
      if (name === '@ohos.app.ability.appRecovery') return { default: {
        enableAppRecovery() {}, RestartFlag: { RESTART_WHEN_JS_CRASH: 1 },
        SaveOccasionFlag: { SAVE_WHEN_ERROR: 1, SAVE_WHEN_BACKGROUND: 2 },
        SaveModeFlag: { SAVE_WITH_SHARED_MEMORY: 1 }
      } };
      if (name.endsWith('/StorageKeys')) return {
        STAGE_STARTED_AT_MS: 'stage',
        LAST_PROXY_MODE: 'chatgpt.prefs.lastProxyMode',
        LAST_PROXY_NETWORK_KEY: 'chatgpt.prefs.lastProxyNetworkKey'
      };
      if (name.endsWith('/AppConfig')) return {
        WEB_CONNECTION_TIMEOUT_S: 15, WEB_SOCKET_IDLE_TIMEOUT_S: 90
      };
      if (name.endsWith('/CoreServices')) return { CoreServices: { init: async () => {} } };
      if (name.endsWith('/SafeLogger')) return { appLogger: {
        info() {}, warn() {}, errorObject() {}
      } };
      if (name.endsWith('/MihomoCore')) return { MihomoCore: {
        isAvailable: () => true, loadAsync: async () => ({ ok: true })
      } };
      if (name.endsWith('/WebEgressGate')) return { WebEgressGate: {
        setAdvancedSecurityReady() {}
      } };
      if (name.endsWith('/Wave3Telemetry')) return {
        Wave3Telemetry: { phase() {} }, monotonicNowMs: () => 0
      };
      if (name.endsWith('/MemoryPressureBridge')) return { MemoryPressureBridge: {
        dispatch() {}
      } };
      if (name.endsWith('/NetworkAutomationContracts')) return {
        NetworkTransportType: { WIFI: 'wifi' }
      };
      if (name.endsWith('/LastExitMemory')) return {
        networkKeysEqual: (left, right) => left.trim().toLowerCase() === right.trim().toLowerCase()
      };
      if (name.endsWith('/NetworkWatcher')) return { NetworkWatcher: {
        queryCurrentEnvironment: () => options.network || {
          online: true, transport: 'wifi', ssid: 'home', networkKey: 'wifi:home'
        }
      } };
      throw new Error('Unexpected import ' + name);
    }
  };
  vm.runInNewContext(compiled, sandbox);
  return {
    Stage: sandbox.exports.default,
    calls,
    preferenceRequests,
    timers,
    runTimers() {
      const scheduled = [...timers.values()];
      timers.clear();
      for (const timer of scheduled) timer.callback();
    }
  };
}

test('preconnect is deferred until after initializeWebEngine', () => {
  const fixture = stageFixture({ preferences: {
    'chatgpt.prefs.lastProxyMode': 'direct',
    'chatgpt.prefs.lastProxyNetworkKey': 'wifi:home'
  } });
  new fixture.Stage().onCreate();
  const initializeIndex = fixture.calls.findIndex(call => call.name === 'initializeWebEngine');
  assert.ok(initializeIndex >= 0, 'engine initialization ran');
  assert.equal(fixture.calls.some(call => call.name === 'prepareForPageLoad'), false,
    'preconnect is not called synchronously');
  fixture.runTimers();
  const preconnectIndex = fixture.calls.findIndex(call => call.name === 'prepareForPageLoad');
  assert.ok(preconnectIndex > initializeIndex, 'preconnect follows engine initialization');
});

test('matching persisted DIRECT Wi-Fi preconnects chatgpt.com with two sockets', () => {
  const fixture = stageFixture({ preferences: {
    'chatgpt.prefs.lastProxyMode': 'direct',
    'chatgpt.prefs.lastProxyNetworkKey': 'wifi:home'
  } });
  new fixture.Stage().onCreate();
  fixture.runTimers();
  const preconnect = fixture.calls.find(call => call.name === 'prepareForPageLoad');
  assert.ok(preconnect, 'matching direct Wi-Fi route preconnects');
  assert.deepEqual(preconnect.args, ['https://chatgpt.com', true, 2]);
  assert.equal(fixture.preferenceRequests.length, 1);
  assert.equal(fixture.preferenceRequests[0].name, 'arkweb_chatgpt_prefs');
});

for (const route of [
  { label: 'missing mode', mode: '', networkKey: 'wifi:home' },
  { label: 'standard proxy mode', mode: 'standard', networkKey: 'wifi:home' },
  { label: 'chained proxy mode', mode: 'chained', networkKey: 'wifi:home' },
  { label: 'cellular network', mode: 'direct', networkKey: 'cellular',
    network: { online: true, transport: 'cellular', ssid: '', networkKey: 'cellular' } },
  { label: 'different Wi-Fi network', mode: 'direct', networkKey: 'wifi:old',
    network: { online: true, transport: 'wifi', ssid: 'home', networkKey: 'wifi:home' } },
  { label: 'unknown persisted Wi-Fi', mode: 'direct', networkKey: 'wifi:<unknown>' },
  { label: 'unknown current Wi-Fi', mode: 'direct', networkKey: 'wifi:home',
    network: { online: true, transport: 'wifi', ssid: '<unknown ssid>', networkKey: 'wifi:<unknown ssid>' } },
  { label: 'offline route', mode: 'direct', networkKey: 'wifi:home',
    network: { online: false, transport: 'offline', ssid: '', networkKey: 'offline' } }
]) {
  test(route.label + ' never triggers direct preconnect', () => {
    const fixture = stageFixture({ preferences: {
      'chatgpt.prefs.lastProxyMode': route.mode,
      'chatgpt.prefs.lastProxyNetworkKey': route.networkKey
    }, network: route.network });
    new fixture.Stage().onCreate();
    fixture.runTimers();
    assert.equal(fixture.calls.filter(call => call.name === 'prepareForPageLoad').length, 0,
      route.label + ' must remain fail-closed');
  });
}

test('automatic-preconnect disable failure suppresses direct preconnect', () => {
  const fixture = stageFixture({
    autoPreconnectDisableThrows: true,
    preferences: {
      'chatgpt.prefs.lastProxyMode': 'direct',
      'chatgpt.prefs.lastProxyNetworkKey': 'wifi:home'
    }
  });
  new fixture.Stage().onCreate();
  fixture.runTimers();
  assert.equal(fixture.calls.filter(call => call.name === 'prepareForPageLoad').length, 0);
});

test('deferred prepareForPageLoad failure cannot abort stage creation', () => {
  const fixture = stageFixture({
    preconnectThrows: true,
    preferences: {
      'chatgpt.prefs.lastProxyMode': 'direct',
      'chatgpt.prefs.lastProxyNetworkKey': 'wifi:home'
    }
  });
  assert.doesNotThrow(() => new fixture.Stage().onCreate());
  assert.doesNotThrow(() => fixture.runTimers());
  assert.equal(fixture.calls.filter(call => call.name === 'prepareForPageLoad').length, 1);
});

test('repeated stage creation issues at most one direct preconnect', () => {
  const fixture = stageFixture({ preferences: {
    'chatgpt.prefs.lastProxyMode': 'direct',
    'chatgpt.prefs.lastProxyNetworkKey': 'wifi:home'
  } });
  new fixture.Stage().onCreate();
  new fixture.Stage().onCreate();
  fixture.runTimers();
  assert.equal(fixture.calls.filter(call => call.name === 'prepareForPageLoad').length, 1);
});

if (failures.length > 0) {
  console.error('Failed ' + failures.length + ' of ' + checks + ' ChatGPT preconnect checks.');
  process.exitCode = 1;
} else {
  console.log('Passed ' + checks + ' ChatGPT preconnect checks.');
}


