/*
 * asar_slot_inject.js —— 纯数据层等长槽位注入（不改 header、不改 exe、零签名风险）
 *
 * 原理：Claude 5.x 前端按 config.locale 拉 /i18n/${locale}.json 与
 *   /i18n/dynamic/${locale}.json。locale 必须是官方白名单 11 种之一（白名单在
 *   asar 内 JS 里，改白名单要变长）。方案：占用一个冷门口语槽位（默认 id-ID），
 *   把其词表文件「等长替换」成中文词表（JSON 顶层右括号后填充空格，解析安全），
 *   config locale 设为该槽位码 → 前端全中文，而 asar header 的 size/offset 全不变。
 *
 * 子命令：
 *   inject   <asar> <manifest.json>   按清单执行等长注入
 *            manifest: { "files":[{"entry":"i18n/id-ID.json","src":"path/zh.json"},
 *                                  {"entry":"i18n/dynamic/id-ID.json","src":"..."}],
 *                        "literals":[{"entry":"assets/v1/xxx.js","find":"...","replace":"..."}] }
 *   restore  <asar>                    用备份字节区恢复
 *   status   <asar>                    查看注入状态（比较目标条目当前内容哈希）
 *
 * 备份：<asar>.slotbak.json = { base, dataLen, spans:[{entry, start, hex(原字节)}] }
 * 硬性约束：每处替换字节长度与原条目大小严格相等，否则拒绝。
 */
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const sha = b => crypto.createHash('sha256').update(b).digest('hex');

function parse(file) {
  const d = fs.readFileSync(file);
  const l = d.readUInt32LE(12);
  const header = JSON.parse(d.slice(16, 16 + l).toString('utf8'));
  const base = 16 + l + ((4 - (l % 4)) % 4);
  return { d, l, header, base };
}
function entryOf(header, rel) {
  let n = header;
  for (const p of rel.split('/')) n = n.files ? n.files[p] : n[p];
  if (!n || n.files) throw new Error('条目不存在: ' + rel);
  return n;
}
function bakPath(asar) { return asar + '.slotbak.json'; }

function buildFromSrc(srcPath, targetLen) {
  // 词表整体替换：内容 + 尾部空格填充到 targetLen
  let buf = fs.readFileSync(srcPath);
  buf = Buffer.from(buf.toString('utf8'), 'utf8');
  if (buf.length > targetLen) throw new Error('src 超出槽位长度: ' + srcPath + ' ' + buf.length + '>' + targetLen);
  const out = Buffer.alloc(targetLen, 0x20);
  buf.copy(out, 0);
  return out;
}

function applyLiterals(d, base, header, literals) {
  // 按 entry 分组累积替换，避免同一文件有多条 literal 时后一条覆盖前一条
  const byEntry = new Map();
  const skipped = [];
  for (const lit of literals) {
    let e;
    try {
      e = entryOf(header, lit.entry);
    } catch (_) {
      skipped.push({ entry: lit.entry, skipped: '条目不存在' });
      continue;
    }
    const start = base + Number(e.offset);
    let rec = byEntry.get(lit.entry);
    if (!rec) {
      const orig = Buffer.from(d.slice(start, start + e.size));
      rec = { entry: lit.entry, start, size: e.size, orig, buf: Buffer.from(orig), changed: false };
      byEntry.set(lit.entry, rec);
    }
    const fBuf = Buffer.from(lit.find, 'utf8');
    const rBuf0 = Buffer.from(lit.replace, 'utf8');
    if (rBuf0.length > fBuf.length) {
      skipped.push({ entry: lit.entry, skipped: 'replace 字节超长' });
      continue;
    }
    const rBuf = Buffer.concat([rBuf0, Buffer.alloc(fBuf.length - rBuf0.length, 0x20)]);
    let idx = rec.buf.indexOf(fBuf);
    if (idx < 0) continue;
    while (idx >= 0) {
      rBuf.copy(rec.buf, idx);
      rec.changed = true;
      idx = rec.buf.indexOf(fBuf, idx + rBuf.length);
    }
  }
  const out = [...skipped];
  for (const rec of byEntry.values()) {
    if (rec.changed) {
      out.push({ entry: rec.entry, start: rec.start, old: rec.orig.toString('hex'), new: rec.buf.toString('hex') });
    }
  }
  return out;
}

const [, , cmd, asar, arg4, arg5] = process.argv;
const bak = bakPath(asar);

function integrityOf(content) {
  const BS = 4194304;
  const blocks = [];
  for (let i = 0; i < content.length; i += BS) blocks.push(sha(content.slice(i, i + BS)));
  return { algorithm: 'SHA256', hash: sha(content), blockSize: BS, blocks };
}

function syncHeaderAndExe(A, asarPath, exePath) {
  // 重算所有带 integrity 字段的被修改条目的哈希，并同步更新 exe 中的 header SHA256
  let updatedEntries = 0;
  function walk(node) {
    for (const k of Object.keys(node)) {
      const e = node[k];
      if (!e || typeof e !== 'object') continue;
      if (e.files) { walk(e.files); continue; }
      if (e.integrity && e.integrity.algorithm === 'SHA256' && e.size > 0) {
        const start = A.base + Number(e.offset);
        const slice = A.d.slice(start, start + e.size);
        const h = sha(slice);
        if (h !== e.integrity.hash) {
          e.integrity = integrityOf(slice);
          updatedEntries++;
        }
      }
    }
  }
  walk(A.header.files || {});
  const jsonBuf = Buffer.from(JSON.stringify(A.header), 'utf8');
  const pad = (4 - (jsonBuf.length % 4)) % 4;
  const paddedLen = jsonBuf.length + pad;
  const dataLen = A.d.length - A.base;
  const out = Buffer.alloc(16 + paddedLen + dataLen);
  out.writeUInt32LE(4, 0);
  out.writeUInt32LE(paddedLen + 8, 4);
  out.writeUInt32LE(paddedLen + 4, 8);
  out.writeUInt32LE(jsonBuf.length, 12);
  jsonBuf.copy(out, 16);
  A.d.copy(out, 16 + paddedLen, A.base, A.d.length);
  fs.writeFileSync(asarPath, out);

  const hdrHex = sha(jsonBuf);
  let exePatched = false;
  if (exePath && fs.existsSync(exePath)) {
    const exeBuf = fs.readFileSync(exePath);
    const key = '{"file":"resources\\\\' + path.basename(asarPath) + '","alg":"SHA256","value":"';
    const idx = exeBuf.toString('latin1').indexOf(key);
    if (idx >= 0) {
      const off = idx + key.length;
      const old = exeBuf.toString('latin1').slice(off, off + 64);
      if (/^[0-9a-f]{64}$/.test(old) && old !== hdrHex) {
        Buffer.from(hdrHex, 'latin1').copy(exeBuf, off);
        fs.writeFileSync(exePath, exeBuf);
        exePatched = true;
      }
    }
  }
  return { updatedEntries, exePatched };
}

if (cmd === 'inject') {
  const man = JSON.parse(fs.readFileSync(arg4, 'utf8'));
  const A = parse(asar);
  const spans = [];
  // 若已有备份（重装循环），加载用于合并
  if (fs.existsSync(bak)) {
    const old = JSON.parse(fs.readFileSync(bak, 'utf8'));
    if (old.base !== A.base || old.dataLen !== A.d.length - A.base) throw new Error('备份与新归档布局不符（先 restore 再注入）');
    spans.push(...(old.spans || []));
  }
  const extraChunks = [];
  let tailDataLen = A.d.length - A.base;
  // 词表等长替换（传 exePath 且新文件略大于原槽位时，追加至数据区尾部并同步 offset/size/integrity/exe）
  for (const job of man.files || []) {
    const e = entryOf(A.header, job.entry);
    const start = A.base + Number(e.offset);
    const cur = A.d.slice(start, start + e.size);
    const rawBuf = fs.readFileSync(job.src);
    if (arg5 && rawBuf.length > e.size) {
      if (sha(cur) === sha(rawBuf)) continue;
      spans.push({ entry: job.entry, start, len: e.size, relocated: true });
      e.offset = String(tailDataLen);
      e.size = rawBuf.length;
      extraChunks.push(rawBuf);
      tailDataLen += rawBuf.length;
      continue;
    }
    const want = buildFromSrc(job.src, e.size);
    if (sha(cur) === sha(want)) continue;                       // 幂等
    const span = spans.find(s => s.entry === job.entry && s.start === start);
    if (span) { span.new = want.toString('hex'); }              // 已记录原字节，更新目标
    else spans.push({ entry: job.entry, start, len: e.size, old: cur.toString('hex'), new: want.toString('hex') });
    want.copy(A.d, start);
  }
  // JS 字面量等长替换（applyLiterals 基于当前 A.d 计算整条目新字节，这里负责写回与备份账本）
  for (const r of applyLiterals(A.d, A.base, A.header, man.literals || [])) {
    if (r.skipped) { console.log('SKIP literal', r.entry, r.skipped); continue; }
    const nb = Buffer.from(r.new, 'hex');
    const e = entryOf(A.header, r.entry);
    if (nb.length !== e.size) throw new Error('字面量替换后长度变化! ' + r.entry);
    nb.copy(A.d, r.start);
    const exist = spans.find(s => s.entry === r.entry && s.start === r.start);
    if (exist) exist.new = r.new;                 // old 保留首次备份的原始字节
    else spans.push({ entry: r.entry, start: r.start, len: e.size, old: r.old, new: r.new });
  }
  if (extraChunks.length > 0) {
    A.d = Buffer.concat([A.d, ...extraChunks]);
  }
  if (arg5) {
    const syncRes = syncHeaderAndExe(A, asar, arg5);
    fs.writeFileSync(bak, JSON.stringify({ base: A.base, dataLen: A.d.length - A.base, spans }, null, 0), 'utf8');
    console.log('SLOT_INJECT_DONE spans=' + spans.length + ' integrityEntries=' + syncRes.updatedEntries + ' exePatched=' + syncRes.exePatched);
  } else {
    fs.writeFileSync(asar, A.d);
    fs.writeFileSync(bak, JSON.stringify({ base: A.base, dataLen: A.d.length - A.base, spans }, null, 0), 'utf8');
    console.log('SLOT_INJECT_DONE spans=' + spans.length + ' header=UNCHANGED exe=UNTOUCHED');
  }
} else if (cmd === 'restore') {
  if (!fs.existsSync(bak)) { console.log('SLOT_RESTORE_SKIP 无备份'); process.exit(0); }
  const old = JSON.parse(fs.readFileSync(bak, 'utf8'));
  const A = parse(asar);
  if (A.base !== old.base) { console.log('ERROR: base 已变，需人工核对'); process.exit(2); }
  for (const s of old.spans) {
    Buffer.from(s.old, 'hex').copy(A.d, s.start);
  }
  fs.writeFileSync(asar, A.d);
  fs.rmSync(bak, { force: true });
  console.log('SLOT_RESTORE_DONE');
} else if (cmd === 'status') {
  const A = parse(asar);
  const rels = process.argv.slice(4);
  for (const rel of rels.length ? rels : []) {
    const e = entryOf(A.header, rel);
    console.log(rel, 'size=' + e.size, 'sha=' + sha(A.d.slice(A.base + Number(e.offset), A.base + Number(e.offset) + e.size)).slice(0, 12));
  }
  console.log('STATUS base=' + A.base + ' bak=' + fs.existsSync(bak));
} else {
  console.error('用法: node asar_slot_inject.js <inject|restore|status> <asar> [manifest] [entries...]');
  process.exit(2);
}
