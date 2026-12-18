'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const entry = path.resolve(__dirname, '../entry');
const source = file => fs.readFileSync(path.join(entry, 'src/main', file), 'utf8');

function checkNative() {
  const cmake = source('cpp/CMakeLists.txt');
  assert.match(cmake, /target_compile_options\(mihomo PRIVATE -fvisibility=hidden -fvisibility-inlines-hidden\)/);
  assert.match(cmake, /target_link_options\(mihomo PRIVATE -Wl,--gc-sections -Wl,--exclude-libs,ALL/);
  assert.match(source('cpp/napi_init.cpp'), /constructor\)\) __attribute__\(\(visibility\("default"\)\)\) void RegisterMihomoModule/);
  const nm = path.join(process.env.DEVECO_SDK_HOME || '', 'default/openharmony/native/llvm/bin',
    process.platform === 'win32' ? 'llvm-nm.exe' : 'llvm-nm');
  const lib = path.join(entry, 'build/default/intermediates/stripped_native_libs/default/arm64-v8a/libmihomo.so');
  if (!fs.existsSync(nm) || !fs.existsSync(lib)) {
    console.log('SKIP dynamic symbols (requires SDK and assembled arm64 HAP)');
    return;
  }
  const symbols = execFileSync(nm, ['-D', '--defined-only', lib], { encoding: 'utf8' }).trim().split(/\r?\n/)
    .map(line => line.split(/\s+/).pop());
  assert.ok(symbols.includes('RegisterMihomoModule') && symbols.length <= 4, symbols.join(' '));
  for (const name of symbols) assert.match(name, /^(RegisterMihomoModule|_init|_fini)$/);
  console.log('PASS arm64 exports', symbols);
}

checkNative();
