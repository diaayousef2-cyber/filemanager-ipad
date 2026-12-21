// Exercise the actual isolated-world script in successive documents sharing
// an in-memory Web Storage object. The Apple suite also drives real WebKit.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
const require = createRequire(new URL('../../.tools/node-shield/package.json', import.meta.url));
const {JSDOM} = require('jsdom');
const swift = readFileSync(new URL('../../App/Browser/BrowserModel.swift', import.meta.url),'utf8');
const literal = swift.split('static func makeScript(_ json: String, generation: UInt64, hosts: String) -> String {')[1].split('#"""')[1].split('"""#')[0];
const domain = 'https://storage.example', another = 'https://other.example';
const original = Object.fromEntries([['theme','amber'],['__proto__','real key'],['kind','a site value'],['generation','another site value']]);
const seeds = {[domain]:original, [another]:{colour:'blue'}};
const events = [];
function storage() {
  const map = new Map();
  return { get length() { return map.size; }, key(i){ return [...map.keys()][i] ?? null; },
    setItem(k,v){map.set(k,String(v));}, getItem(k){return map.get(k) ?? null;}, clear(){map.clear();}};
}
function load(url,shared,seeding,epoch=3,hosts={}) {
  const dom = new JSDOM('<!doctype html>',{url,runScripts:'outside-only',pretendToBeVisual:true});
  const w=dom.window;
  Object.defineProperty(w,'localStorage',{value:shared});
  w.webkit = {messageHandlers:{vaultStorage:{postMessage(packet){
    events.push(JSON.parse(JSON.stringify(packet)));
    if(packet.kind==='seed') delete seeding[packet.origin];
  }}}};
  const source = literal.replaceAll('\\#(generation)',()=>String(epoch)).replace('\\#(hosts)',()=>JSON.stringify(JSON.stringify(hosts))).replace('\\#(json)',()=>JSON.stringify(JSON.stringify(seeding)));
  w.eval(source);
  return dom;
}
const first=storage(); let page=load(domain+'/one',first,seeds);
assert.deepEqual(events.map(x=>x.kind),['seed']); assert.equal(first.getItem('__proto__'),'real key');
assert.equal(first.getItem('theme'),'amber'); assert.equal(seeds[domain],undefined);
first.clear(); page.window.dispatchEvent(new page.window.Event('pagehide'));
assert.deepEqual(events.at(-1),{kind:'snapshot',values:{},origin:domain,generation:'3'});
page.window.close();
page=load(domain+'/two',first,seeds); assert.equal(first.length,0);
first.setItem('kind','seed'); first.setItem('other','new'); page.window.dispatchEvent(new page.window.Event('pagehide'));
assert.equal(events.at(-1).kind,'snapshot'); assert.equal(events.at(-1).values.kind,'seed');
page.window.close();
const second=storage(); second.setItem('theme','newer');
page=load(another+'/',second,seeds); assert.equal(second.getItem('theme'),'newer'); assert.equal(second.getItem('colour'),null);
assert.equal(Object.keys(seeds).length,0); assert.equal(events.at(-1).kind,'seed'); page.window.close();
console.log('Vault storage: restored each origin once; cleared values stayed cleared; active data and reserved site keys preserved.');

// Site deletion is domain-scoped (including subdomains), never profile-wide. Existing live
// documents change epoch only after WebKit completes the matching origin's erasure, never backwards.
const overrides={'storage.example':'8', 'sub.storage.example':'10'};
for (const [url,expected] of [[domain,'8'],['https://sub.storage.example','10'],[another,'3'],['https://notstorage.example','3']]) {
  const live=load(url,storage(),{},3,overrides), w=live.window;
  assert.equal(w.fmVaultStorage().generation,expected);
  assert.equal(w.fmVaultStorageRearm(another===url?domain:another,'14'),false);
  assert.equal(w.fmVaultStorageRearm(url,'19'),true);
  assert.equal(w.fmVaultStorageRearm(url,'4'),false);
  assert.equal(w.fmVaultStorage().generation,'19');
  w.close();
}
console.log('Vault storage: per-site generation, subdomain scope, and ordered re-arm passed.');
