/* make_manifest_app.js —— app.asar 注入清单：shell 层 id-ID 槽 + frame-shell 槽 + 技能描述等长字面量 */
const fs = require('fs');
const path = require('path');
const zlib = require('zlib');

const PKG = path.dirname(__dirname);
const [appArg, tmpArg] = process.argv.slice(2);
const T = tmpArg || path.join(process.env.TEMP || process.env.TMP || '.', 'claude-zh-slot');
const APP = appArg || process.env.APP_ASAR;
if (!APP || !fs.existsSync(APP)) {
  console.error('缺少 app.asar 路径: ' + APP);
  process.exit(1);
}

function jread(f) { return JSON.parse(fs.readFileSync(f, 'utf8').replace(/^\uFEFF/, '')); }

fs.mkdirSync(T, { recursive: true });

// 1. 解析 app.asar 并合并 shell 词表（官方 zh-Hans + overlay，若超槽位则优先保留 app.asar en-US 存在键）
const d = fs.readFileSync(APP);
const l = d.readUInt32LE(12);
const h = JSON.parse(d.slice(16, 16 + l).toString('utf8'));
const b = 16 + l + ((4 - (l % 4)) % 4);
function entry(rel) {
  let n = h;
  for (const p of rel.split('/')) {
    if (!n || !n.files) return null;
    n = n.files[p];
  }
  return n && !n.files ? n : null;
}

const slot = entry('resources/i18n/id-ID.json');
if (!slot) { console.error('app.asar 缺少 resources/i18n/id-ID.json'); process.exit(1); }

const shellBase = jread(path.join(T, 'shell-zh-Hans.json'));
const shellOv = jread(PKG + '/resources/shell-overlay-zh.json');
function parseOvVal(v) {
  return (typeof v === 'string' && v.startsWith('"')) ? (() => { try { return JSON.parse(v); } catch (_) { return v; } })() : v;
}
const mergedShell = Object.assign({}, shellBase);
for (const k of Object.keys(shellOv)) mergedShell[k] = parseOvVal(shellOv[k]);

const shellPath = path.join(T, 'zh-shell.json');
let shellBuf = Buffer.from(JSON.stringify(mergedShell), 'utf8');
if (shellBuf.length > slot.size) {
  const seEntry = entry('resources/i18n/en-US.json');
  const shellEn = seEntry ? JSON.parse(d.slice(b + Number(seEntry.offset), b + Number(seEntry.offset) + seEntry.size).toString('utf8')) : {};
  const trimmed = Object.assign({}, shellBase);
  const extraKeys = [];
  for (const k of Object.keys(shellOv)) {
    if (k in shellEn || k in shellBase) trimmed[k] = parseOvVal(shellOv[k]);
    else extraKeys.push(k);
  }
  for (const k of extraKeys) {
    const prev = trimmed[k];
    trimmed[k] = parseOvVal(shellOv[k]);
    if (Buffer.byteLength(JSON.stringify(trimmed), 'utf8') > slot.size) {
      if (prev === undefined) delete trimmed[k]; else trimmed[k] = prev;
      break;
    }
  }
  shellBuf = Buffer.from(JSON.stringify(trimmed), 'utf8');
  Object.assign(mergedShell, trimmed);
}
fs.writeFileSync(shellPath, shellBuf);

const files = [];
const need = shellBuf.length;
console.log('shell id-ID 槽位:', slot.size, '合并词表:', need, need <= slot.size ? 'OK' : '溢出!');
if (need > slot.size) process.exit(1);
files.push({ entry: 'resources/i18n/id-ID.json', src: shellPath });

// 2b. frame-shell 词表（Claude 6.x 新增，仅含 id-ID 等外语，无 zh-Hans）
const fsSlot = entry('resources/frame/shell/i18n/frame-shell/id-ID.json');
if (fsSlot) {
  const fsOrig = JSON.parse(d.slice(b + Number(fsSlot.offset), b + Number(fsSlot.offset) + fsSlot.size).toString('utf8'));
  const zhMain = fs.existsSync(path.join(T, 'zh-main.json')) ? jread(path.join(T, 'zh-main.json')) : {};
  const ckAll = fs.existsSync(path.join(PKG, 'resources', 'custom-keys-zh.json')) ? jread(path.join(PKG, 'resources', 'custom-keys-zh.json')) : {};
  const enUs = fs.existsSync(path.join(T, 'en-US.json')) ? jread(path.join(T, 'en-US.json')) : {};
  const fsOut = {};
  let fsZh = 0, fsEn = 0, fsKeep = 0;
  for (const k of Object.keys(fsOrig)) {
    if (typeof zhMain[k] === 'string') { fsOut[k] = zhMain[k]; fsZh++; }
    else if (typeof ckAll[k] === 'string') { fsOut[k] = ckAll[k]; fsZh++; }
    else if (typeof mergedShell[k] === 'string') { fsOut[k] = mergedShell[k]; fsZh++; }
    else if (typeof enUs[k] === 'string') { fsOut[k] = enUs[k]; fsEn++; }
    else { fsOut[k] = fsOrig[k]; fsKeep++; }
  }
  const fsPath = path.join(T, 'zh-frame-shell.json');
  fs.writeFileSync(fsPath, JSON.stringify(fsOut));
  const fsNeed = fs.statSync(fsPath).size;
  console.log('frame-shell id-ID 槽位:', fsSlot.size, '生成:', fsNeed, '中文:', fsZh, '英文兜底:', fsEn, '保留:', fsKeep);
  if (fsNeed <= fsSlot.size) {
    files.push({ entry: 'resources/frame/shell/i18n/frame-shell/id-ID.json', src: fsPath });
  } else {
    console.warn('frame-shell 词表超出槽位，跳过');
  }
}

// 3. 技能描述等长字面量（zh-store asar-source 命名空间，覆盖 manifest.json 与 app.asar 内嵌 .js）
const store = jread(path.join(PKG, 'resources', 'translations', 'zh-store.json'));
const asarNs = (store.namespaces && store.namespaces['asar-source']) || {};
const literals = [];
const allEntries = [];
(function walk(node, prefix) {
  for (const k of Object.keys(node)) {
    const e = node[k];
    const fp = prefix ? prefix + '/' + k : k;
    if (e && e.files) walk(e.files, fp);
    else if (fp === 'resources/bundled-skills/manifest.json' || (fp.endsWith('.js') && !fp.includes('node_modules/'))) {
      allEntries.push({ path: fp, e });
    }
  }
})(h.files || {}, '');

let miss = 0;
for (const [en, info] of Object.entries(asarNs)) {
  const zh = (typeof info === 'object') ? (info.zh || info.value) : info;
  if (typeof zh !== 'string') { miss++; continue; }
  const nb = Buffer.from(en, 'utf8').length;
  const zb = Buffer.from(zh, 'utf8').length;
  if (zb > nb) { miss++; continue; }
  const findBuf = Buffer.from(en, 'utf8');
  let matchedAny = false;
  for (const item of allEntries) {
    const start = b + Number(item.e.offset);
    const slice = d.slice(start, start + item.e.size);
    if (slice.includes(findBuf)) {
      literals.push({ entry: item.path, find: en, replace: zh });
      matchedAny = true;
    }
  }
  if (!matchedAny) miss++;
}
console.log('技能字面量:', literals.length, '未命中/超长:', miss);

// 4. 锁定主进程启动语言为 id-ID（等长替换，避免共用 Claude-3p\config.json 时受原版 en-US 污染）
function padAscii(target, len) {
  if (Buffer.byteLength(target, 'latin1') > len) throw new Error('literal 超出等长约束: ' + target);
  return target + ' '.repeat(len - Buffer.byteLength(target, 'latin1'));
}
let appLocaleHits = 0;
const appLocaleRx1 = /(let [a-z]=[a-zA-Z0-9_$]+\.get\("locale"\);[a-zA-Z0-9_$]+=[a-z],[a-zA-Z0-9_$]+\()([a-z]!==void 0&&[a-zA-Z0-9_$]+\(\)\.includes\([a-z]\)\?[a-z]:[a-zA-Z0-9_$]+\(\))(\))/;
const appLocaleRx2 = /(=[a-zA-Z0-9_$]+\(\),[a-zA-Z0-9_$]+=)"en-US"(,[a-zA-Z0-9_$]+,[a-zA-Z0-9_$]+,[a-zA-Z0-9_$]+,[a-zA-Z0-9_$]+;)/;
const i18nFetchRx = /(\{match:[a-z]=>[a-z]\.startsWith\("\/i18n\/"\),response:async\([a-z],[a-z]\)=>\{let ([a-zA-Z0-9_$]+)=[a-zA-Z0-9_$]+\.default\.resolve\([a-z],"\."\+[a-z]\);return \2\.startsWith\([^)]+\)&&await\(0,([a-zA-Z0-9_$]+)\.stat\)\(\2\)\.then\([\s\S]{1,80}?\)\?)([a-zA-Z0-9_$]+\.net\.fetch\(\(0,[a-zA-Z0-9_$]+\.pathToFileURL\)\(\2\)\.href\))(:new Response\("\{\}",([a-zA-Z0-9_$]+)\)\}\})/;
const bootstrapLocaleRx = /(headers\.get\("x-app-locale"\),[\s\S]{1,420}?[a-zA-Z0-9_$]+\|\|[a-zA-Z0-9_$]+\|\|)"en-US"(\))/;
for (const item of allEntries) {
  if (!item.path.endsWith('.js')) continue;
  const start = b + Number(item.e.offset);
  const s = d.slice(start, start + item.e.size).toString('latin1');
  const m1 = s.match(appLocaleRx1);
  if (m1) {
    literals.push({ entry: item.path, find: m1[0], replace: m1[1] + padAscii('"id-ID"', m1[2].length) + m1[3] });
    appLocaleHits++;
  }
  const m2 = s.match(appLocaleRx2);
  if (m2) {
    literals.push({ entry: item.path, find: m2[0], replace: m2[1] + '"id-ID"' + m2[2] });
    appLocaleHits++;
  }
  const m3 = s.match(i18nFetchRx);
  if (m3) {
    const replExpr = `new Response(await(0,${m3[3]}.readFile)(${m3[2]}),${m3[6]})`;
    if (replExpr.length <= m3[4].length) {
      literals.push({ entry: item.path, find: m3[0], replace: m3[1] + padAscii(replExpr, m3[4].length) + m3[5] });
      appLocaleHits++;
    }
  }
  const m4 = s.match(bootstrapLocaleRx);
  if (m4) {
    literals.push({ entry: item.path, find: m4[0], replace: m4[1] + '"id-ID"' + m4[2] });
    appLocaleHits++;
  }
}
console.log('主进程语言锁定:', appLocaleHits);

// 5. 汉化 app.asar 内嵌 bundled-skills/*.skill 中的 SKILL.md frontmatter（防止重启后 [SkillsPlugin] 解压覆盖回英文）
const CRC_TABLE = (() => {
  const t = new Uint32Array(256);
  for (let i = 0; i < 256; i++) {
    let c = i;
    for (let k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    t[i] = c >>> 0;
  }
  return t;
})();
function crc32(buf) {
  let c = 0xFFFFFFFF;
  for (let i = 0; i < buf.length; i++) c = CRC_TABLE[(c ^ buf[i]) & 0xFF] ^ (c >>> 8);
  return (c ^ 0xFFFFFFFF) >>> 0;
}
const SKILL_DESC_RX = /^(description:\s*)(?:"(?:[^"\\]|\\.)*"|[>|][+-]?\r?\n(?:[ \t]+[^\r\n]*(?:\r\n|$))+|[^\r\n"]+)/m;
function patchSkillZip(zipBuf, zhDesc) {
  let eocdOff = -1;
  for (let i = zipBuf.length - 22; i >= Math.max(0, zipBuf.length - 65557); i--) {
    if (zipBuf.readUInt32LE(i) === 0x06054B50) { eocdOff = i; break; }
  }
  if (eocdOff < 0) return null;
  const cdCount = zipBuf.readUInt16LE(eocdOff + 10);
  const cdOff = zipBuf.readUInt32LE(eocdOff + 16);
  const entries = [];
  let p = cdOff, changed = false;
  for (let idx = 0; idx < cdCount; idx++) {
    if (zipBuf.readUInt32LE(p) !== 0x02014B50) return null;
    const flags = zipBuf.readUInt16LE(p + 8), method = zipBuf.readUInt16LE(p + 10);
    const mtime = zipBuf.readUInt16LE(p + 12), mdate = zipBuf.readUInt16LE(p + 14);
    let crc = zipBuf.readUInt32LE(p + 16), compSize = zipBuf.readUInt32LE(p + 20), uncompSize = zipBuf.readUInt32LE(p + 24);
    const fnLen = zipBuf.readUInt16LE(p + 28), exLen = zipBuf.readUInt16LE(p + 30), cmLen = zipBuf.readUInt16LE(p + 32);
    const extAttr = zipBuf.readUInt32LE(p + 38), lfhOff = zipBuf.readUInt32LE(p + 42);
    const nameBuf = zipBuf.slice(p + 46, p + 46 + fnLen);
    const name = nameBuf.toString('utf8');
    p += 46 + fnLen + exLen + cmLen;
    if (zipBuf.readUInt32LE(lfhOff) !== 0x04034B50) return null;
    const dataStart = lfhOff + 30 + zipBuf.readUInt16LE(lfhOff + 26) + zipBuf.readUInt16LE(lfhOff + 28);
    let compData = zipBuf.slice(dataStart, dataStart + compSize);
    let newMethod = method, newFlags = flags & ~0x0008;
    if (name === 'SKILL.md' || name.endsWith('/SKILL.md')) {
      const raw = method === 0 ? compData : method === 8 ? zlib.inflateRawSync(compData) : null;
      if (raw) {
        const txt = raw.toString('utf8');
        const fmM = txt.match(/^---\r?\n([\s\S]*?\r?\n)---/);
        if (fmM) {
          const fm = fmM[1], m = fm.match(SKILL_DESC_RX);
          if (m && !/[\u4e00-\u9fff]/.test(m[0])) {
            const esc = zhDesc.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
            const newFm = fm.slice(0, m.index) + m[1] + `"${esc}"` + fm.slice(m.index + m[0].length);
            const sIdx = fmM[0].indexOf(fm);
            const outRaw = Buffer.from(txt.slice(0, fmM.index + sIdx) + newFm + txt.slice(fmM.index + sIdx + fm.length), 'utf8');
            uncompSize = outRaw.length;
            crc = crc32(outRaw);
            newMethod = 8;
            compData = zlib.deflateRawSync(outRaw, { level: 9 });
            compSize = compData.length;
            newFlags = (flags & ~0x0008) | 0x0800;
            changed = true;
          }
        }
      }
    }
    entries.push({ nameBuf, flags: newFlags, method: newMethod, mtime, mdate, crc, compSize, uncompSize, extAttr, compData });
  }
  if (!changed) return null;
  const parts = [], cdParts = [];
  let offset = 0;
  for (const e of entries) {
    const lfh = Buffer.alloc(30);
    lfh.writeUInt32LE(0x04034B50, 0); lfh.writeUInt16LE(20, 4); lfh.writeUInt16LE(e.flags, 6);
    lfh.writeUInt16LE(e.method, 8); lfh.writeUInt16LE(e.mtime, 10); lfh.writeUInt16LE(e.mdate, 12);
    lfh.writeUInt32LE(e.crc >>> 0, 14); lfh.writeUInt32LE(e.compSize >>> 0, 18); lfh.writeUInt32LE(e.uncompSize >>> 0, 22);
    lfh.writeUInt16LE(e.nameBuf.length, 26); lfh.writeUInt16LE(0, 28);
    parts.push(lfh, e.nameBuf, e.compData);
    const cdh = Buffer.alloc(46);
    cdh.writeUInt32LE(0x02014B50, 0); cdh.writeUInt16LE(20, 4); cdh.writeUInt16LE(20, 6);
    cdh.writeUInt16LE(e.flags, 8); cdh.writeUInt16LE(e.method, 10); cdh.writeUInt16LE(e.mtime, 12);
    cdh.writeUInt16LE(e.mdate, 14); cdh.writeUInt32LE(e.crc >>> 0, 16); cdh.writeUInt32LE(e.compSize >>> 0, 20);
    cdh.writeUInt32LE(e.uncompSize >>> 0, 24); cdh.writeUInt16LE(e.nameBuf.length, 28);
    cdh.writeUInt32LE(e.extAttr >>> 0, 38); cdh.writeUInt32LE(offset >>> 0, 42);
    cdParts.push(cdh, e.nameBuf);
    offset += 30 + e.nameBuf.length + e.compData.length;
  }
  const cdBuf = Buffer.concat(cdParts);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054B50, 0); eocd.writeUInt16LE(entries.length, 8); eocd.writeUInt16LE(entries.length, 10);
  eocd.writeUInt32LE(cdBuf.length >>> 0, 12); eocd.writeUInt32LE(offset >>> 0, 16);
  return Buffer.concat([...parts, cdBuf, eocd]);
}

const skillNs = (store.namespaces && store.namespaces.skill) || {};
const bsNode = entry('resources/bundled-skills') ? null : (h.files?.resources?.files?.['bundled-skills']?.files || {});
let skillZipCount = 0;
if (bsNode) {
  const skillTmpDir = path.join(T, 'bundled-skills');
  fs.mkdirSync(skillTmpDir, { recursive: true });
  for (const [fn, node] of Object.entries(bsNode)) {
    if (!fn.endsWith('.skill') || !node || node.files) continue;
    const skName = fn.slice(0, -6);
    const zh = (typeof skillNs[skName] === 'object') ? (skillNs[skName].zh || skillNs[skName].value) : skillNs[skName];
    if (typeof zh !== 'string' || !zh) continue;
    const rawZip = d.slice(b + Number(node.offset), b + Number(node.offset) + node.size);
    const patchedZip = patchSkillZip(rawZip, zh);
    if (patchedZip) {
      const outSkill = path.join(skillTmpDir, fn);
      fs.writeFileSync(outSkill, patchedZip);
      files.push({ entry: 'resources/bundled-skills/' + fn, src: outSkill });
      skillZipCount++;
    }
  }
}
console.log('内嵌 .skill 包 SKILL.md 汉化:', skillZipCount);

const man = { files, literals };
const out = path.join(T, 'manifest-app.json');
fs.writeFileSync(out, JSON.stringify(man, null, 1));
console.log('写出', out);
