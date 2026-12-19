const assert = require('node:assert/strict');
const fs = require('node:fs');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 }
  }).outputText, filename);
};

const { buildFingerprintDocumentStartScript } =
  require('../entry/src/main/ets/fingerprint/FingerprintScriptBuilder.ets');
const fingerprint = {
  presetId: 'test', deviceLabel: 'test', deviceModel: 'Pixel', androidVersion: '15', buildId: 'test',
  chromeMajor: 130, chromeFullVersion: '130.0.6723.58', isMobile: true,
  userAgent: 'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36',
  brands: [
    { brand: 'Chromium', majorVersion: '130', fullVersion: '130.0.6723.58' },
    { brand: 'Google Chrome', majorVersion: '130', fullVersion: '130.0.6723.58' }
  ],
  platform: 'Android', platformVersion: '15', screenWidth: 400, screenHeight: 800,
  devicePixelRatio: 2, hardwareConcurrency: 8, deviceMemory: 8, maxTouchPoints: 5,
  webglVendor: 'Google Inc.', webglRenderer: 'ANGLE', timezone: 'America/New_York',
  timezoneOffsetMinutes: 300, locale: 'en-US', languages: ['en-US', 'en'],
  acceptLanguage: 'en-US,en;q=0.9', seed: 12345, fingerprintHash: 'audit',
  canvasNoiseEnabled: true, webglNoiseEnabled: true, audioNoiseEnabled: true,
  clientRectsNoiseEnabled: true, webrtcProtectionEnabled: true, hideWebViewArtifacts: true
};

const script = buildFingerprintDocumentStartScript(fingerprint);
const byteCount = Buffer.byteLength(script, 'utf8');
assert.equal(byteCount, 35464, 'all-enabled audited script stays at the measured compact size');
for (const hook of [
  'def(NAV,"userAgent",CFG.ua);',
  'def(NAV,"platform","Linux armv8l");',
  'def(NAV,"language",CFG.locale);',
  'def(NAV,"languages",Object.freeze(CFG.languages));',
  'def(NAV,"hardwareConcurrency",CFG.hardwareConcurrency);',
  'def(NAV,"deviceMemory",CFG.deviceMemory);',
  'patchWebRtcOnWindow(window);'
]) {
  assert.ok(script.includes(hook), 'document-start retains synchronous hook: ' + hook);
}
assert.doesNotMatch(script, /setTimeout|requestIdleCallback|requestAnimationFrame/,
  'fingerprint and WebRTC protections do not defer installation');
for (const redundantConfigKey of [
  'brands', 'fullVersionList', 'platform', 'architecture', 'bitness', 'wow64', 'formFactors',
  'canvasNoiseEnabled', 'webglNoiseEnabled', 'audioNoiseEnabled', 'clientRectsNoiseEnabled',
  'webrtcProtectionEnabled'
]) {
  assert.ok(!script.includes('\\"' + redundantConfigKey + '\\":'),
    'generated JSON omits build-time-only config key: ' + redundantConfigKey);
}

console.log('PASS document-start script: 35464 UTF-8 bytes; synchronous fingerprint and WebRTC hooks retained');
