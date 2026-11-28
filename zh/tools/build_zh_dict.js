/*
 * build_zh_dict.js —— 新流水线词表构建（不经 install-zh.ps1，适配 asar/槽位方案）
 * 输入：en-US.json（归档提取）+ frontend-zh-CN(ldk) + custom-keys-zh(仓库产物) + overlay + zh-store(fe-key 权威)
 * 输出：TEMP/claude-zh-slot/zh-main.json 与 zh-dyn.json（供 slot inject）
 * 优先级：zh-store(fe-key) > custom-keys > ldk > 值级 overlay（对无 key 的原文匹配）
 * 用法: node build_zh_dict.js <enUsPath> <dynEnPath> <outMainPath> <outDynPath>
 */
const fs = require('fs');
const path = require('path');
const PKG = path.dirname(__dirname);

function jsonParse(f) { return JSON.parse(fs.readFileSync(f, 'utf8').replace(/^\uFEFF/, '')); }

const [enUs, dynEn, outMain, outDyn] = process.argv.slice(2);
for (const f of [enUs, dynEn]) if (!fs.existsSync(f)) { console.error('缺少输入: ' + f); process.exit(1); }

const en = jsonParse(enUs);
const dyn = jsonParse(dynEn);
const ldk = jsonParse(PKG + '/resources/frontend-zh-CN.json');
const ck = jsonParse(PKG + '/resources/custom-keys-zh.json');
const ov = jsonParse(PKG + '/resources/custom-overlay-zh.json');
const ldkDyn = jsonParse(PKG + '/resources/dynamic-zh-CN.json');
const dynOv = jsonParse(PKG + '/resources/dynamic-overlay-zh.json');
const store = jsonParse(PKG + '/resources/translations/zh-store.json');
const feKey = (store.namespaces && store.namespaces['fe-key']) || {};
function zhOf(nsObj, k) { const v = nsObj[k]; if (v === undefined) return undefined; return (typeof v === 'object' && v !== null) ? (v.zh || v.value) : v; }

let hitStore = 0, hitCk = 0, hitLdk = 0, hitOv = 0, keep = 0;
const outEn = {};
for (const k of Object.keys(en)) {
  const raw = en[k];
  let v, from;
  const s = zhOf(feKey, k);
  if (typeof s === 'string' && s.trim()) { v = s; from = 'store'; hitStore++; }
  else if (typeof ck[k] === 'string' && ck[k].trim()) { v = ck[k]; from = 'ck'; hitCk++; }
  else if (typeof ldk[k] === 'string' && ldk[k].trim()) { v = ldk[k]; from = 'ldk'; hitLdk++; }
  else {
    const inner = typeof raw === 'string' ? raw : null;
    if (inner && ov[inner]) {
      const cand = ov[inner];
      v = (typeof cand === 'string' && (cand.startsWith('"') || cand.startsWith('{') || cand.startsWith('['))) ? (() => { try { return JSON.parse(cand); } catch (e) { return cand; } })() : cand;
      from = 'ov'; hitOv++;
    }
    else { v = raw; keep++; }
  }
  outEn[k] = v;
}
fs.writeFileSync(outMain, JSON.stringify(outEn));

let dHit = 0, dKeep = 0;
const outDynObj = {};
for (const k of Object.keys(dyn)) {
  const raw = dyn[k];
  const v = (typeof dynOv[k] === 'string' && dynOv[k].trim()) ? dynOv[k]
    : (typeof ldkDyn[k] === 'string' && ldkDyn[k].trim()) ? ldkDyn[k] : raw;
  if (v !== raw) dHit++; else dKeep++;
  outDynObj[k] = v;
}
fs.writeFileSync(outDyn, JSON.stringify(outDynObj));
console.log(JSON.stringify({ main: { total: Object.keys(en).length, store: hitStore, custom: hitCk, ldk: hitLdk, valOverlay: hitOv, englishKept: keep }, dyn: { total: Object.keys(dyn).length, hit: dHit, kept: dKeep }, mainBytes: fs.statSync(outMain).size }));
