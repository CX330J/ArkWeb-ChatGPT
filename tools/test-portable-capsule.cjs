'use strict';
// Exercise the shipped archive code with a second AES-GCM implementation.
// All data is synthetic and scoped to these calls.
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.ARKWEB_TYPESCRIPT || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript');
const read = n => fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/core/backup', n + '.ets'), 'utf8');
const source = read('PortableCapsule').replaceAll('import lazy ', 'import ');
const codec = read('CapsuleBackupCodec');
const format = codec.match(/CAPSULE_FORMAT: string = '([\w-]+)'/)[1];
const manifest = { CAPSULE_FORMAT: format, MAX_CAPSULE_BYTES: 64 * 1024 * 1024 };
let derives = 0, cleared = 0;
const calls = [], ivs = [];
const cryptoFramework = {
  createRandom: () => ({ async generateRandom(n) { return {data: new Uint8Array(crypto.randomBytes(n))}; } }),
  createKdf(algorithm) {
    assert.equal(algorithm,'PBKDF2|SHA256');
    return { async generateSecret(spec) {
      derives++;
      assert.equal(spec.iterations,600000);
      assert.equal(spec.keySize,32);
      return { data:new Uint8Array(crypto.pbkdf2Sync(spec.password,spec.salt,spec.iterations,spec.keySize,'sha256')) };
    }};
  },
  createSymKeyGenerator(algorithm) {
    assert.equal(algorithm,'AES256');
    return { async convertKey(raw) {
      return { key:Buffer.from(raw.data), clearMem() { cleared++; this.key.fill(0); } };
    }};
  },
  CryptoMode:{ ENCRYPT_MODE:1, DECRYPT_MODE:2 },
  createCipher(algorithm) {
    assert.equal(algorithm,'AES256|GCM|NoPadding');
    return {
      async init(mode, key, p) {
        assert.equal(p.iv.data.length,12);
        assert.equal(p.authTag.data.length,16);
        this.encrypt = mode === 1;
        const create = this.encrypt ? crypto.createCipheriv : crypto.createDecipheriv;
        this.c = create('aes-256-gcm',key.key,p.iv.data);
        this.c.setAAD(p.aad.data);
        if (this.encrypt) ivs.push(Buffer.from(p.iv.data).toString('hex'));
        else {
          this.c.setAuthTag(p.authTag.data);
          calls.push(new TextDecoder().decode(p.aad.data).split('/').at(-2));
        }
      },
      async doFinal({data}) {
        const values = [this.c.update(data),this.c.final()];
        if (this.encrypt) values.push(this.c.getAuthTag());
        return { data:new Uint8Array(Buffer.concat(values)) };
      }
    };
  }
};
class Base64Helper {
  encodeToStringSync(bytes) { return Buffer.from(bytes).toString('base64'); }
  async encodeToString(bytes) { return this.encodeToStringSync(bytes); }
  decodeSync(text) { return new Uint8Array(Buffer.from(text,'base64')); }
  async decode(text) { return this.decodeSync(text); }
}
const util = {
  Base64Helper,
  TextEncoder:class { encodeInto(t) { return new TextEncoder().encode(t); } },
  TextDecoder:{ create(enc, opts) { return { decodeToString: b=>new TextDecoder(enc,opts).decode(b) }; } }
};
const api = {};
const ownership = {};
Function('exports', ts.transpileModule(read('CapsuleAppPolicy'), {compilerOptions:{
  target:ts.ScriptTarget.ES2021, module:ts.ModuleKind.CommonJS
}}).outputText)(ownership);
const compiled = ts.transpileModule(source, {compilerOptions:{
  target:ts.ScriptTarget.ES2021, module:ts.ModuleKind.CommonJS
}}).outputText;
Function('exports','require',compiled)(api, id => {
  if(id === '@kit.ArkTS')return {util};
  if(id === '@kit.CryptoArchitectureKit')return {cryptoFramework};
  if(id === './CapsuleAppPolicy')return ownership;
  if(id === './CapsuleBackupCodec')return manifest;
  throw Error('unexpected import');
});
const pass='fixture passphrase only';
const proxy = JSON.stringify({ sample:'reserved.test', pad:'x'.repeat(65495)+'🌐'+'日本'.repeat(34500) });
const profiles = JSON.stringify({ value:'synthetic-profile-only', pad:'非敏感测试'.repeat(15100) });
async function rejected(raw, pwd=pass) {
  await assert.rejects(api.openPortableCapsule(raw,pwd,'omni'), /密码不正确或文件已损坏/);
  assert.equal(cleared,derives);
}
(async()=>{
  const apps=['chatgpt','muse','gemini','omni'];
  const bundle=['com.bowen.chatgpt','com.muse.arkweb','com.arkweb.gemini','com.arkweb.omni'];
  assert.deepEqual(bundle.map(api.capsuleApp),apps);
  assert.throws(()=>api.capsuleApp('com.unrelated.example'));
  assert.equal(api.canImportAccounts('foreign','omni'),false);
  for(const invalid of ['','1234567','        ','x'.repeat(257)]) {
    await assert.rejects(api.sealPortableCapsule('muse',invalid,proxy));
  }
  let fixture;
  for(const from of apps) {
    ivs.length=0;
    const raw=await api.sealPortableCapsule(from,pass,proxy,profiles);
    assert.equal(new Set(ivs).size,ivs.length,'all blocks have distinct IVs');
    assert.ok(ivs.length>=4);
    assert.ok(!raw.includes('synthetic-profile-only')&&!raw.includes('reserved.test')&&!raw.includes(pass));
    for(const to of apps) {
      calls.length=0;
      const data=await api.openPortableCapsule(raw,pass,to);
      const permitted=from===to||to==='omni';
      assert.equal(data.source,from);
      assert.ok(data.proxyJson===proxy);
      assert.ok(data.accountsJson===(permitted?profiles:undefined));
      assert.equal(data.skippedAccounts,!permitted);
      assert.equal(calls.includes('accounts'),permitted,'unrelated apps must never open the account section');
    }
    if(from==='chatgpt')fixture=raw;
  }
  const second=await api.sealPortableCapsule('chatgpt',pass,proxy,profiles);
  assert.notEqual(JSON.parse(fixture).salt,JSON.parse(second).salt);
  const proxyOnly=await api.sealPortableCapsule('muse',pass,proxy);
  const decoded=await api.openPortableCapsule(proxyOnly,pass,'omni');
  assert.ok(decoded.proxyJson===proxy);
  assert.equal(decoded.accountsJson,undefined);
  assert.equal(decoded.skippedAccounts,false);
  await rejected(fixture,'incorrect-password');
  for(const tamper of [
    e=>e.source='muse', e=>e.version=3, e=>e.nonce='A'.repeat(11)+'=', e=>e.salt='B'.repeat(22)+'==',
    e=>e.proxy.reverse(), e=>e.accounts.reverse(), e=>e.accounts.pop(), e=>delete e.accounts,
    e=>e.proxy.splice(1,1), e=>e.proxy[0]=e.accounts[0], e=>e.proxy[0]=e.proxy[0].slice(0,-4)+'AAAA',
    e=>e.accounts[0]=JSON.parse(second).accounts[0], e=>e.accounts[0]='!'.repeat(24),
    e=>e.accounts=null, e=>e.proxy=[], e=>e.proxy=Array(1200).fill('A'.repeat(24)),
    e=>e.proxy=[true], e=>e.source='other'
  ]) {
    const e=JSON.parse(fixture);
    tamper(e);
    await rejected(JSON.stringify(e));
  }
  const originalLimit=manifest.MAX_CAPSULE_BYTES;
  manifest.MAX_CAPSULE_BYTES=256;
  await assert.rejects(api.sealPortableCapsule('muse',pass,'x'.repeat(192)));
  await rejected(fixture);
  manifest.MAX_CAPSULE_BYTES=originalLimit;
  assert.equal(derives,cleared,'clear every derived key on success and failure');
  console.log('PASS portable v4: 16 app paths, proxy-only, 18 authenticated mutation/bounds cases, password, per-block IVs and key release');
})().catch(error=>{console.error(error.name, String(error.message).slice(0,150)); process.exitCode=1;});
