import Foundation
import WebKit

// uBlock for WebKit's page engine (hark/mv2-support): what a content rule
// list can't do, run in the page at document start, in every frame.
//
// - Procedural cosmetic filters: :has-text, :upward, :remove, :style,
//   :min-text-length, :matches-css(-before/-after), :xpath, :matches-attr,
//   :matches-path, :if/:if-not, :remove-attr, :remove-class, re-run as the
//   page changes.
// - Scriptlets (+js): a first set of uBO's most used ones, written to behave
//   as uBO's documented ones do (https://github.com/gorhill/uBlock/wiki/Resources-Library).
//   Not yet uBO's own scriptlets.js: see RESUME.md, next steps.
//
// The filters for every site are in the script (one copy per process; WebKit
// caches it). A page picks its own by hostname and its parent domains.

@MainActor
final class UBlockPage {
    static let shared = UBlockPage()
    private var script: WKUserScript?
    private let given = NSHashTable<WKUserContentController>.weakObjects()

    func update(_ compiled: UBlockCompiled) {
        let data: [String: Any] = [
            "p": compiled.procedural, "s": compiled.scriptlets, "off": Array(compiled.scriptletOff),
            "paused": Array(Shield.shared.paused),
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: data),
              let text = String(data: json, encoding: .utf8) else { return }
        script = WKUserScript(source: "(function(D){" + UBlockPage.engine + "})(" + text + ");",
                              injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
        // Pages opened from now on get the new filters; open ones keep what
        // they had until they are made again (WebKit can't take one script back).
        for controller in given.allObjects { add(to: controller) }
    }

    func attach(_ controller: WKUserContentController) {
        guard UBlock.on else { return }
        add(to: controller)
    }

    private func add(to controller: WKUserContentController) {
        guard let script, !given.contains(controller) else { return }
        controller.addUserScript(script)
        given.add(controller)
    }

    static let engine = #"""
'use strict';
const host = location.hostname.toLowerCase();
const parts = host.split('.');
const hosts = [''];
for (let i = 0; i < parts.length - 1; i++) hosts.push(parts.slice(i).join('.'));
if (D.paused.some((h) => host === h || host.endsWith('.' + h))) return;
const pick = (m) => hosts.flatMap((h) => m[h] || []);

// ---- scriptlets ----
const off = D.off.some((h) => host === h || host.endsWith('.' + h));
const toRe = (s) => {
  if (!s) return null;
  const m = /^\/(.+)\/([gimsu]*)$/.exec(s);
  if (m) { try { return new RegExp(m[1], m[2]); } catch (e) { return null; } }
  return new RegExp(s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'));
};
const args = (body) => {
  const inner = body.slice(4, -1);
  const out = []; let cur = ''; let q = false;
  for (let i = 0; i < inner.length; i++) {
    const c = inner[i];
    if (c === '\\' && inner[i + 1] === ',') { cur += ','; i++; continue; }
    if (c === ',' && !q) { out.push(cur.trim()); cur = ''; continue; }
    cur += c;
  }
  if (cur.trim() || out.length) out.push(cur.trim());
  return out.map((a) => a.replace(/^(['"])(.*)\1$/, '$2'));
};
const constant = (v) => {
  switch (v) {
    case 'undefined': return undefined; case 'null': return null; case 'true': return true; case 'false': return false;
    case 'noopFunc': return function () {}; case 'trueFunc': return () => true; case 'falseFunc': return () => false;
    case '': case 'emptyStr': return ''; case '[]': case 'emptyArr': return []; case '{}': case 'emptyObj': return {};
    case 'noopPromiseResolve': return () => Promise.resolve(); case 'throwFunc': return () => { throw new Error(); };
  }
  if (/^-?\d+(\.\d+)?$/.test(v)) return Number(v);
  return undefined;
};
const chainSet = (chain, value, mode) => {
  const owner = (path) => { let o = window; for (const k of path) { if (o == null) return null; o = o[k]; } return o; };
  const keys = chain.split('.');
  const last = keys.pop();
  const trap = (o) => {
    try {
      Object.defineProperty(o, last, mode === 'read'
        ? { get() { throw new ReferenceError('ublock'); }, set() {}, configurable: true }
        : mode === 'write'
          ? { get() { return undefined; }, set() { throw new ReferenceError('ublock'); }, configurable: true }
          : { get() { return value; }, set() {}, configurable: true });
    } catch (e) {}
  };
  const o = owner(keys);
  if (o != null) { trap(o); return; }
  // The owner isn't there yet: wait for it to be made.
  let parent = window; const path = [...keys];
  while (path.length > 1 && parent[path[0]] != null) parent = parent[path.shift()];
  const name = path[0]; let held;
  try {
    Object.defineProperty(parent, name, { configurable: true, get() { return held; },
      set(v) { held = v; if (v != null && path.length === 1) trap(v); } });
  } catch (e) {}
};
const scriptlets = {
  'set-constant'(a) { chainSet(a[0], constant(a[1] ?? 'undefined')); },
  'abort-on-property-read'(a) { chainSet(a[0], undefined, 'read'); },
  'abort-on-property-write'(a) { chainSet(a[0], undefined, 'write'); },
  'abort-current-script'(a) {
    const [chain, needle] = a; const re = toRe(needle);
    const keys = chain.split('.'); const last = keys.pop();
    let o = window; for (const k of keys) { o = o?.[k]; }
    if (o == null) return;
    const desc = Object.getOwnPropertyDescriptor(o, last); let v = o[last];
    const check = () => { const s = document.currentScript; if (s && (!re || re.test(s.src || s.textContent))) throw new ReferenceError('ublock'); };
    try { Object.defineProperty(o, last, { configurable: true, get() { check(); return desc?.get ? desc.get.call(o) : v; }, set(n) { check(); if (desc?.set) desc.set.call(o, n); else v = n; } }); } catch (e) {}
  },
  'no-setTimeout-if'(a) {
    const [needle, delay] = a; const re = toRe(needle?.replace(/^!/, '')); const not = needle?.startsWith('!');
    const real = window.setTimeout;
    window.setTimeout = new Proxy(real, { apply(t, s, x) {
      const text = String(x[0]); const hit = (!re || re.test(text)) !== not && (!delay || String(x[1]) === delay.replace(/^!/, ''));
      return hit ? real(() => {}, 1) : Reflect.apply(t, s, x); } });
  },
  'no-setInterval-if'(a) {
    const [needle, delay] = a; const re = toRe(needle?.replace(/^!/, '')); const not = needle?.startsWith('!');
    const real = window.setInterval;
    window.setInterval = new Proxy(real, { apply(t, s, x) {
      const hit = (!re || re.test(String(x[0]))) !== not && (!delay || String(x[1]) === delay);
      return hit ? real(() => {}, 1e9) : Reflect.apply(t, s, x); } });
  },
  'prevent-fetch'(a) {
    const re = toRe(a[0]); const real = window.fetch;
    window.fetch = new Proxy(real, { apply(t, s, x) {
      const url = x[0] instanceof Request ? x[0].url : String(x[0]);
      if (!a[0] || a[0] === '*' || (re && re.test(url))) return Promise.resolve(new Response(a[1] === 'emptyArr' ? '[]' : a[1] === 'emptyObj' ? '{}' : ''));
      return Reflect.apply(t, s, x); } });
  },
  'prevent-xhr'(a) {
    const re = toRe(a[0]); const open = XMLHttpRequest.prototype.open; const send = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = function (m, u, ...r) { this.__ub = !a[0] || (re && re.test(String(u))); return open.call(this, m, u, ...r); };
    XMLHttpRequest.prototype.send = function (...r) {
      if (!this.__ub) return send.apply(this, r);
      Object.defineProperty(this, 'readyState', { value: 4 }); Object.defineProperty(this, 'status', { value: 200 });
      Object.defineProperty(this, 'responseText', { value: '' }); Object.defineProperty(this, 'response', { value: '' });
      setTimeout(() => { this.dispatchEvent(new Event('readystatechange')); this.dispatchEvent(new Event('load')); this.dispatchEvent(new Event('loadend')); }, 1);
    };
  },
  'json-prune'(a) {
    const paths = (a[0] || '').split(/ +/).filter(Boolean); const need = (a[1] || '').split(/ +/).filter(Boolean);
    const has = (o, p) => p.split('.').reduce((x, k) => (x == null ? undefined : x[k]), o) !== undefined;
    const prune = (o) => {
      if (o == null || typeof o !== 'object') return o;
      if (need.length && !need.every((p) => has(o, p))) return o;
      for (const p of paths) { const ks = p.split('.'); const l = ks.pop(); const t = ks.reduce((x, k) => (x == null ? undefined : x[k]), o); if (t && typeof t === 'object') delete t[l]; }
      return o;
    };
    const parse = JSON.parse; JSON.parse = new Proxy(parse, { apply(t, s, x) { return prune(Reflect.apply(t, s, x)); } });
    const json = Response.prototype.json; Response.prototype.json = function () { return json.call(this).then(prune); };
  },
  'remove-attr'(a) { domTask(() => { for (const e of document.querySelectorAll(a[1] || `[${a[0].split('|').join('],[')}]`)) for (const n of a[0].split('|')) e.removeAttribute(n); }); },
  'remove-class'(a) { domTask(() => { for (const n of a[0].split('|')) for (const e of document.querySelectorAll(a[1] || '.' + n)) e.classList.remove(n); }); },
  'addEventListener-defuser'(a) {
    const [type, needle] = a; const tre = toRe(type); const re = toRe(needle); const real = EventTarget.prototype.addEventListener;
    EventTarget.prototype.addEventListener = function (t, f, ...r) {
      if ((!type || tre.test(t)) && (!needle || re.test(String(f)))) return;
      return real.call(this, t, f, ...r);
    };
  },
  'nowebrtc'() { for (const k of ['RTCPeerConnection', 'webkitRTCPeerConnection']) if (window[k]) window[k] = function () { throw new Error('ublock'); }; },
  'prevent-window-open'(a) {
    const re = toRe(a[0]?.replace(/^!/, '')); const not = a[0]?.startsWith('!'); const real = window.open;
    window.open = new Proxy(real, { apply(t, s, x) { if ((!re || re.test(String(x[0]))) !== not) return null; return Reflect.apply(t, s, x); } });
  },
  'noeval-if'(a) { const re = toRe(a[0]); const real = window.eval; window.eval = new Proxy(real, { apply(t, s, x) { if (!re || re.test(String(x[0]))) return; return Reflect.apply(t, s, x); } }); },
  'set-local-storage-item'(a) { try { localStorage.setItem(a[0], String(constant(a[1]) ?? a[1])); } catch (e) {} },
  'set-cookie'(a) { document.cookie = `${encodeURIComponent(a[0])}=${encodeURIComponent(a[1] ?? '')}; path=/`; },
  'remove-node-text'(a) { domTask(() => { const re = toRe(a[1]); for (const e of document.querySelectorAll(a[0] === '#text' ? 'body *' : a[0])) if (re.test(e.textContent)) e.textContent = ''; }); },
};
const alias = { 'set': 'set-constant', 'aopr': 'abort-on-property-read', 'aopw': 'abort-on-property-write',
  'acs': 'abort-current-script', 'acis': 'abort-current-script', 'abort-current-inline-script': 'abort-current-script',
  'nostif': 'no-setTimeout-if', 'setTimeout-defuser': 'no-setTimeout-if', 'nosiif': 'no-setInterval-if', 'setInterval-defuser': 'no-setInterval-if',
  'no-fetch-if': 'prevent-fetch', 'no-xhr-if': 'prevent-xhr', 'ra': 'remove-attr', 'rc': 'remove-class',
  'aeld': 'addEventListener-defuser', 'nowoif': 'prevent-window-open', 'window.open-defuser': 'prevent-window-open',
  'set-local-storage-item': 'set-local-storage-item', 'rmnt': 'remove-node-text' };
const tasks = [];
function domTask(f) { tasks.push(f); }
if (!off) {
  for (const body of pick(D.s)) {
    const a = args(body); let name = (a.shift() || '').replace(/\.js$/, '');
    name = alias[name] || name;
    const f = scriptlets[name];
    if (f) { try { f(a); } catch (e) {} }
  }
}

// ---- procedural cosmetic filters ----
const procs = pick(D.p);
if (!procs.length && !tasks.length) return;
const OPS = ['has-text', 'upward', 'remove', 'style', 'min-text-length', 'matches-css', 'matches-css-before', 'matches-css-after',
  'xpath', 'matches-attr', 'matches-path', 'if', 'if-not', 'remove-attr', 'remove-class', 'others', 'watch-attr', 'contains', '-abp-contains', '-abp-has', 'has', 'not', 'shadow', 'spath', 'matches-media', 'matches-prop'];
const parseProc = (s) => {
  // base css, then a list of [op, arg]; arguments may hold parentheses.
  const steps = []; let base = ''; let i = 0;
  const opAt = (j) => { if (s[j] !== ':') return null; for (const op of OPS) if (s.startsWith(op + '(', j + 1)) return op; return null; };
  let first = -1;
  for (let j = 0; j < s.length; j++) { const op = opAt(j); if (op && !['has', 'not'].includes(op)) { first = j; break; } }
  if (first < 0) return { base: s, steps };
  base = s.slice(0, first).trim(); i = first;
  while (i < s.length) {
    const op = opAt(i);
    if (!op) { const rest = s.slice(i).trim(); if (rest) steps.push(['css', rest]); break; }
    let depth = 0; let j = i + op.length + 1;
    for (; j < s.length; j++) { if (s[j] === '(') depth++; else if (s[j] === ')') { depth--; if (depth === 0) break; } }
    steps.push([op, s.slice(i + op.length + 2, j)]); i = j + 1;
  }
  return { base, steps };
};
const textRe = (a) => toRe(a) || /$^/;
const run = (sel, root) => {
  const q = root ? (sel.base.startsWith(':scope') ? sel.base : ':scope ' + sel.base) : sel.base;
  let nodes = sel.base ? [...(root || document).querySelectorAll(q)] : [root || document.documentElement];
  let action = null;
  for (const [op, a] of sel.steps) {
    switch (op) {
      case 'has-text': case 'contains': case '-abp-contains': { const re = textRe(a); nodes = nodes.filter((n) => re.test(n.textContent)); break; }
      case 'upward': { const n = Number(a); nodes = nodes.map((e) => { if (n > 0) { let p = e; for (let k = 0; k < n && p; k++) p = p.parentElement; return p; } return e.parentElement?.closest(a); }).filter(Boolean); break; }
      case 'min-text-length': nodes = nodes.filter((n) => n.textContent.length >= Number(a)); break;
      case 'matches-css': case 'matches-css-before': case 'matches-css-after': {
        const pseudo = op.endsWith('before') ? '::before' : op.endsWith('after') ? '::after' : null;
        const k = a.indexOf(':'); const prop = a.slice(0, k).trim(); const re = textRe(a.slice(k + 1).trim());
        nodes = nodes.filter((n) => re.test(getComputedStyle(n, pseudo).getPropertyValue(prop))); break; }
      case 'xpath': { const out = []; for (const n of nodes) { const r = document.evaluate(a, n, null, 7, null); for (let k = 0; k < r.snapshotLength; k++) out.push(r.snapshotItem(k)); } nodes = out.filter((x) => x.nodeType === 1); break; }
      case 'matches-attr': { const m = /^"?([^"=]+)"?(?:="?(.*?)"?)?$/.exec(a) || []; const nre = textRe(m[1]); const vre = m[2] ? textRe(m[2]) : null;
        nodes = nodes.filter((n) => [...n.attributes].some((at) => nre.test(at.name) && (!vre || vre.test(at.value)))); break; }
      case 'matches-path': { const re = textRe(a); if (!re.test(location.pathname + location.search)) nodes = []; break; }
      case 'if': case '-abp-has': case 'has': { const sub = parseProc(a.trim().startsWith('>') ? ':scope ' + a : a); nodes = nodes.filter((n) => (run(sub, n)[0] || []).length > 0); break; }
      case 'if-not': case 'not': { const sub = parseProc(a.trim().startsWith('>') ? ':scope ' + a : a); nodes = nodes.filter((n) => (run(sub, n)[0] || []).length === 0); break; }
      case 'css': nodes = nodes.flatMap((n) => [...n.querySelectorAll(':scope' + (a.startsWith(' ') || a.startsWith('>') ? '' : ' ') + a)]); break;
      case 'remove': case 'style': case 'remove-attr': case 'remove-class': action = [op, a]; break;
      default: return [null];
    }
  }
  return [nodes, action];
};
const parsed = procs.map(parseProc);
const apply = () => {
  for (const sel of parsed) {
    let r; try { r = run(sel); } catch (e) { continue; }
    const [nodes, action] = r; if (!nodes) continue;
    for (const n of nodes) {
      if (!action) { n.style.setProperty('display', 'none', 'important'); continue; }
      if (action[0] === 'remove') n.remove();
      else if (action[0] === 'style') n.setAttribute('style', (n.getAttribute('style') || '') + ';' + action[1].replace(/!important/g, '') .split(';').map((x) => x.trim() ? x + ' !important' : '').join(';'));
      else if (action[0] === 'remove-attr') n.removeAttribute(action[1]);
      else if (action[0] === 'remove-class') n.classList.remove(action[1]);
    }
  }
  for (const t of tasks) { try { t(); } catch (e) {} }
};
let queued = false;
const later = () => { if (queued) return; queued = true; setTimeout(() => { queued = false; apply(); }, 100); };
const begin = () => { apply(); new MutationObserver(later).observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['class', 'id', 'style'] }); };
if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', begin); else begin();
"""#
}
