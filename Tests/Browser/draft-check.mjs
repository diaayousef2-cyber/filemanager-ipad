// The production isolated-world script against two independent synthetic documents.
// Never provide or export a real form value.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';

const source = readFileSync(new URL('../../App/Browser/PageTouch.swift', import.meta.url), 'utf8');
const script = source.match(/enum PageTouch[\s\S]*?WKUserScript\(source: #"""([\s\S]*?)"""#/)[1];
class Element { isConnected = true; }
class HTMLElement extends Element {}
class HTMLTextAreaElement extends HTMLElement { value = ''; }
class HTMLInputElement extends HTMLElement { type = 'text'; value = ''; }
function document() {
  const hooks = new Map(), reports = [], window = { webkit: {messageHandlers: {formDraft: {postMessage: data => reports.push(data)}}} };
  runInNewContext(script, { window, document: { addEventListener: (type, listener) => hooks.set(type, listener) }, Element, HTMLElement, HTMLInputElement, HTMLTextAreaElement, WeakRef, queueMicrotask,
    addEventListener: (type, listener) => hooks.set(type, listener) });
  const send = (event, data = {}) => hooks.get(event)(data);
  const type = (field, value, isTrusted = true) => { field.value = value; send('input', {isTrusted, composedPath: () => [field]}); };
  return {reports, type, send, draft: window.__fmTouch.draft};
}
const a = document(), b = document(), first = new HTMLTextAreaElement(), second = new HTMLInputElement();
first.form = {}; second.form = {}; second.type = 'search';
a.type(first, 'x', false);
assert.equal(a.draft(), false);
for (let i=0; i<160; i++) a.type(first, 'x'); // no duplicate references or repeated bridge calls
a.type(second, 'z'); a.type(first, '');
assert.equal(a.draft(), true); assert.deepEqual(a.reports.map(x => x.present), [true]);
a.send('submit', {target:first.form, defaultPrevented:false}); await Promise.resolve();
assert.equal(a.draft(), true); // unrelated form submission is not a global clear
a.send('submit', {target:second.form, defaultPrevented:true}); await Promise.resolve();
assert.equal(a.draft(), true);
a.send('reset', {target:second.form, defaultPrevented:false}); await Promise.resolve();
assert.equal(a.draft(), false); assert.deepEqual(a.reports.map(x => x.present), [true,false]);
const password = new HTMLInputElement(); password.type='password';
b.type(password, 'sensitive fixture'); b.send('pagehide'); b.send('pageshow');
assert.deepEqual(b.reports.map(x => x.present), [true,false,true]);
// A chat empties its field by itself once the message is sent: the page is no draft any more when its tab is left.
password.value = ''; b.send('visibilitychange');
assert.deepEqual(b.reports.map(x => x.present), [true,false,true,false]);
assert.notEqual(a.reports[0].frame,b.reports[0].frame);
assert.ok(a.reports.concat(b.reports).every(r=>Object.keys(r).sort().join(',')==='frame,present'));
console.log('Draft bridge: one-character/multiple forms, 160 repeated edits, trusted events, restored frame and value-free reports passed.');
