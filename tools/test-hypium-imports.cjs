'use strict';

// Validate both Hypium trees even when only the normal debug entry is built.
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src');
const cache = new Map();
const read = f => {
  if (!cache.has(f)) cache.set(f, fs.readFileSync(f, 'utf8'));
  return cache.get(f);
};
let imports = 0, names = 0, suites = 0;
for (const tree of ['test', 'ohosTest/ets/test']) {
  const dir = path.join(root, tree);
  const list = read(path.join(dir, 'List.test.ets'));
  for (const file of fs.readdirSync(dir).filter(f => f.endsWith('.test.ets'))) {
    const source = read(path.join(dir, file));
    if (file !== 'List.test.ets') {
      const spec = './' + file.slice(0, -4);
      const registration = list.split('\n').find(line => line.trim().startsWith('import ') &&
        (line.includes("'" + spec + "'") || line.includes('"' + spec + '"')));
      assert.ok(registration, tree + '/' + file + ' is missing from List.test.ets');
      const imported = registration.match(/import\s+([\w$]+)\s+from/);
      assert.ok(imported && list.includes(imported[1] + '()'), 'uninvoked test suite ' + file);
      suites++;
    }
    const ast = ts.createSourceFile(file, source, ts.ScriptTarget.Latest, true, ts.ScriptKind.TS);
    for (const node of ast.statements.filter(ts.isImportDeclaration)) {
      const spec = node.moduleSpecifier.text;
      if (!spec.startsWith('.') && spec !== 'libmihomo.so') continue;
      const resolved = spec === 'libmihomo.so' ? path.join(root, 'main/cpp/types/libmihomo/index.d.ts') :
        ['', '.ets', '.ts', '.d.ts', '/index.ets'].map(suffix => path.resolve(dir, spec + suffix))
          .find(p => fs.existsSync(p) && fs.statSync(p).isFile());
      assert.ok(resolved && fs.existsSync(resolved), tree + '/' + file + ' cannot import ' + spec);
      imports++;
      const bindings = node.importClause?.namedBindings;
      if (!bindings || !ts.isNamedImports(bindings)) continue;
      for (const item of bindings.elements) {
        const name = (item.propertyName || item.name).text;
        const exported = new RegExp('\\bexport\\s+(?:(?:default|declare|abstract|async|const)\\s+)*' +
          '(?:class|function|enum|interface|type|const|let|struct)\\s+' + name + '\\b|\\bexport\\s*\\{[^}]*\\b' + name + '\\b');
        assert.match(read(resolved).match(exported)?.[0] || '', exported, file + ' missing export ' + name + ' from ' + spec);
        names++;
      }
    }
  }
}
assert.ok(imports > 0 && suites > 0);
console.log('PASS Hypium imports=' + imports + ' named exports=' + names + ' registered suites=' + suites);
