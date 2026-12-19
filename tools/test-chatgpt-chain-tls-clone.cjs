'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const source = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/app/AppCoordinator.ets'), 'utf8');
const ast = ts.createSourceFile('AppCoordinator.ets', source, ts.ScriptTarget.Latest, true);
let landingInitializer;
for (const statement of ast.statements) {
  if (!ts.isClassDeclaration(statement)) continue;
  const method = statement.members.find(member => ts.isMethodDeclaration(member) &&
    member.name.getText(ast) === 'cloneChainConfig');
  if (!method || !method.body) continue;
  for (const memberStatement of method.body.statements) {
    if (!ts.isVariableStatement(memberStatement)) continue;
    for (const declaration of memberStatement.declarationList.declarations) {
      if (declaration.name.getText(ast) === 'landing') landingInitializer = declaration.initializer;
    }
  }
}
assert.ok(landingInitializer && ts.isObjectLiteralExpression(landingInitializer),
  'cloneChainConfig landing copy is present');

const compiled = ts.transpileModule(
  'function cloneLanding(config) { return ' + landingInitializer.getText(ast) + '; }',
  { compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS } }).outputText;
const cloneLanding = new Function(compiled + '\nreturn cloneLanding;')();
const config = { landing: {
  enabled: true, name: 'landing', protocol: 'socks5', server: 'proxy.example.test', port: 443,
  username: '', passwordEncrypted: '', uuidOrSecretEncrypted: '', sni: '', skipCertVerify: false,
  tls: true
} };
assert.equal(cloneLanding(config).tls, true, 'TLS enabled survives the landing config clone');
config.landing.tls = false;
assert.equal(cloneLanding(config).tls, false, 'TLS disabled survives the landing config clone');
console.log('PASS ChatGPT chain landing TLS clone true/false');
