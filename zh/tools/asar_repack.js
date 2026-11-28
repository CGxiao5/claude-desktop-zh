/*
 * asar_repack.js —— 把汉化产物真正写入 asar 归档（不依赖 unpacked 机制）
 *
 * 背景：Claude 5.x 自实现 app://localhost 协议处理器，按 ion-dist.asar header 的
 * offset/size 直读归档数据区，**不识别 "unpacked":true 标记**。因此补丁 JS 与中文
 * 词表必须物理写入归档。
 *
 * 布局策略（保证 translate-asar-source 等工具的旧偏移不失效、还原简单）：
 *   - 数据区 = 原数据区逐字节原样保留 + 末尾追加（补丁 JS 新版内容、新增词表）
 *   - header：被替换条目指向追加区新 offset/size 并重算 integrity；新增条目插入树中
 *   - 所有旧条目 offset 语义不变（相对各自文件基址的数据拷贝位置相同）
 *   - 重算 sha256(header JSON) 写回 exe 内 "resources\\<basename>" integrity 记录
 *
 * 子命令：
 *   repack <asar> <exe> <srcRoot>    srcRoot=已打好补丁的文件根（ion-dist.asar.unpacked），
 *                                    内含 .patch-log.json（JS 清单）与 i18n/ 词表；幂等
 *   restore <asar> <exe>             用备份还原：pristine header + 数据区截断到原长度
 *   status <asar> <exe>              header 是否含 zh 词表条目 + exe 记录自洽性
 *
 * 备份：<asar 父目录>\.claude-zh-backup\
 *   <name>.header.pristine.bin   原始 pickle 区（0..base）
 *   <name>.exerecord.json        {offset, old}
 *   <name>.datalen.json          原始数据区长度（repack 追加前）
 */
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

function sha256(buf) { return crypto.createHash('sha256').update(buf).digest('hex'); }

function readArchive(file) {
  const data = fs.readFileSync(file);
  const jsLen = data.readUInt32LE(12);
  if (jsLen <= 0 || 16 + jsLen > data.length) throw new Error('header 异常: ' + file);
  const jsonBuf = data.slice(16, 16 + jsLen);
  const header = JSON.parse(jsonBuf.toString('utf8'));
  const pad = (4 - (jsLen % 4)) % 4;
  const base = 16 + jsLen + pad;
  return { data, jsLen, jsonBuf, header, base, dataLen: data.length - base };
}

function integrityOf(content) {
  const BS = 4194304;
  const blocks = [];
  for (let i = 0; i < content.length; i += BS) blocks.push(sha256(content.slice(i, i + BS)));
  return { algorithm: 'SHA256', hash: sha256(content), blockSize: BS, blocks };
}

function findEntry(root, rel) {
  const parts = rel.split('/');
  let node = root;
  for (let i = 0; i < parts.length - 1; i++) {
    if (!node.files || !node.files[parts[i]]) return null;
    node = node.files[parts[i]];
  }
  const e = node.files && node.files[parts[parts.length - 1]];
  return e && !e.files ? e : null;
}

function ensureDirNode(root, relDir) {
  const parts = relDir.split('/');
  let node = root;
  for (const p of parts) {
    if (!node.files) node.files = {};
    if (!node.files[p]) node.files[p] = { files: {} };
    if (!node.files[p].files) node.files[p].files = {};
    node = node.files[p];
  }
  return node;
}

function backupDirFor(asar) { return path.join(path.dirname(asar), '.claude-zh-backup'); }

function patchExeValue(exe, asarBaseName, newHex) {
  const data = fs.readFileSync(exe);
  const key = '{"file":"resources\\\\' + asarBaseName + '","alg":"SHA256","value":"';
  const idx = data.toString('latin1').indexOf(key);
  if (idx < 0) throw new Error('exe 无 ' + asarBaseName + ' integrity 记录');
  const off = idx + key.length;
  const old = data.toString('latin1').slice(off, off + 64);
  if (!/^[0-9a-f]{64}$/.test(old)) throw new Error('exe 记录值格式异常');
  if (newHex === null) return { off, old };
  if (old !== newHex) {
    Buffer.from(newHex, 'latin1').copy(data, off);
    fs.writeFileSync(exe, data);
  }
  return { off, old };
}

function serializeAndWrite(asar, headerObj, oldData, oldBase, newDataBufs) {
  const jsonBuf = Buffer.from(JSON.stringify(headerObj), 'utf8');
  const pad = (4 - (jsonBuf.length % 4)) % 4;
  const paddedLen = jsonBuf.length + pad;
  const oldDataLen = oldData.length - oldBase;
  const appendLen = newDataBufs.reduce((a, b) => a + b.length, 0);
  const out = Buffer.alloc(16 + paddedLen + oldDataLen + appendLen);
  out.writeUInt32LE(4, 0);
  out.writeUInt32LE(paddedLen + 8, 4);
  out.writeUInt32LE(paddedLen + 4, 8);
  out.writeUInt32LE(jsonBuf.length, 12);
  jsonBuf.copy(out, 16);
  oldData.copy(out, 16 + paddedLen, oldBase, oldBase + oldDataLen);
  let p = 16 + paddedLen + oldDataLen;
  for (const b of newDataBufs) { b.copy(out, p); p += b.length; }
  fs.writeFileSync(asar, out);
  return jsonBuf;
}

const ADD_LIST = null; // 由 srcRoot 实际内容递归推导（见 cmdRepack），兼容不同归档根布局

function walkFiles(root, rel, out) {
  for (const name of fs.readdirSync(path.join(root, rel))) {
    const r = rel ? rel + '/' + name : name;
    const st = fs.statSync(path.join(root, r.split('/').join(path.sep)));
    if (st.isDirectory()) walkFiles(root, r, out);
    else if (name !== '.patch-log.json') out.push(r);
  }
}

function cmdRepack(asar, exe, srcRoot) {
  const bdir = backupDirFor(asar);
  const baseName = path.basename(asar);
  const { data, jsonBuf, header, base, dataLen } = readArchive(asar);
  // 备份：仅首次（已有备份说明当前 header 已含 repack 变更，不可覆盖 pristine）
  const hbak = path.join(bdir, baseName + '.header.pristine.bin');
  const ebak = path.join(bdir, baseName + '.exerecord.json');
  const dbak = path.join(bdir, baseName + '.datalen.json');
  const exeRec = patchExeValue(exe, baseName, null);
  fs.mkdirSync(bdir, { recursive: true });
  if (!fs.existsSync(hbak)) {
    fs.writeFileSync(hbak, data.slice(0, base));
    fs.writeFileSync(ebak, JSON.stringify({ offset: exeRec.off, old: exeRec.old }));
    fs.writeFileSync(dbak, String(dataLen));
  }

  // 补丁清单：JS 走 patch-log；其余 srcRoot 下文件全部按“新增/替换条目”处理
  const logFile = path.join(srcRoot, '.patch-log.json');
  const jsList = fs.existsSync(logFile) ? JSON.parse(fs.readFileSync(logFile, 'utf8')) : [];
  const allFiles = [];
  if (fs.existsSync(srcRoot)) walkFiles(srcRoot, '', allFiles);
  const addList = allFiles.filter(p => !jsList.includes(p));

  const appended = [];
  let cursor = dataLen; // 相对旧数据区末尾的追加游标（新条目 offset 仍相对最终 base，旧数据原样保留所以旧 offset 不变；新数据 offset = dataLen + 累计）
  let replaced = 0, added = 0, skipped = 0;

  for (const rel of jsList) {
    const disk = path.join(srcRoot, rel.split('/').join(path.sep));
    if (!fs.existsSync(disk)) { skipped++; continue; }
    const content = fs.readFileSync(disk);
    const e = findEntry(header, rel);
    if (!e) { console.log('WARN: 归档无条目 ' + rel + '，按新增处理'); ensureDirNode(header, rel.split('/').slice(0, -1).join('/')).files[rel.split('/').pop()] = { size: content.length, offset: String(cursor), integrity: integrityOf(content) }; appended.push(content); cursor += content.length; added++; continue; }
    delete e.unpacked;
    if (e.size === content.length && e.integrity && e.integrity.hash === sha256(content)) { skipped++; continue; }
    e.size = content.length;
    e.offset = String(cursor);
    e.integrity = integrityOf(content);
    appended.push(content);
    cursor += content.length;
    replaced++;
  }
  for (const rel of addList) {
    const content = fs.readFileSync(path.join(srcRoot, rel.split('/').join(path.sep)));
    const parts = rel.split('/');
    const parent = ensureDirNode(header, parts.slice(0, -1).join('/'));
    const name = parts[parts.length - 1];
    const cur = parent.files[name];
    if (cur && !cur.files && cur.size === content.length && cur.integrity && cur.integrity.hash === sha256(content)) { skipped++; continue; }
    parent.files[name] = { size: content.length, offset: String(cursor), integrity: integrityOf(content) };
    appended.push(content);
    cursor += content.length;
    added++;
  }

  if (!replaced && !added) {
    console.log('REPACK_SKIP already-applied replaced=0 added=0 skipped=' + skipped);
    return;
  }
  const newJson = serializeAndWrite(asar, header, data, base, appended);
  const newHeaderHex = sha256(newJson);
  patchExeValue(exe, baseName, newHeaderHex);
  console.log('REPACK_DONE replaced=' + replaced + ' added=' + added + ' skipped=' + skipped +
              ' appended=' + cursor + 'B header=' + newHeaderHex.slice(0, 16) + '...');
}

function cmdRestore(asar, exe) {
  const bdir = backupDirFor(asar);
  const baseName = path.basename(asar);
  const hbak = path.join(bdir, baseName + '.header.pristine.bin');
  const ebak = path.join(bdir, baseName + '.exerecord.json');
  const dbak = path.join(bdir, baseName + '.datalen.json');
  if (!fs.existsSync(hbak)) { console.log('RESTORE_SKIP 无 repack 备份'); return; }
  const pristine = fs.readFileSync(hbak);
  const pjLen = pristine.readUInt32LE(12);
  const pbase = 16 + pjLen + ((4 - (pjLen % 4)) % 4);
  if (pbase !== pristine.length) throw new Error('备份 header 不自洽');
  const { data, base } = readArchive(asar);
  const origDataLen = parseInt(fs.readFileSync(dbak, 'utf8'), 10);
  const jsonBuf = pristine.slice(16, 16 + pjLen);
  const out = Buffer.alloc(16 + pjLen + ((4 - (pjLen % 4)) % 4) + origDataLen);
  pristine.copy(out, 0); // pickle 头 + 原 header + pad
  data.copy(out, 16 + pjLen + ((4 - (pjLen % 4)) % 4), base, base + origDataLen);
  fs.writeFileSync(asar, out);
  const e = JSON.parse(fs.readFileSync(ebak, 'utf8'));
  patchExeValue(exe, baseName, e.old);
  fs.rmSync(hbak, { force: true });
  fs.rmSync(ebak, { force: true });
  fs.rmSync(dbak, { force: true });
  console.log('RESTORE_DONE');
}

function cmdStatus(asar, exe) {
  const { header, jsonBuf } = readArchive(asar);
  const zh = findEntry(header, 'i18n/zh-Hans.json');
  const dyn = findEntry(header, 'i18n/dynamic/zh-Hans.json');
  const logJs = ['i18n/zh-Hans.json', 'i18n/dynamic/zh-Hans.json'];
  let exeOk = 'n/a';
  if (exe) {
    const cur = patchExeValue(exe, path.basename(asar), null).old;
    exeOk = cur === sha256(jsonBuf) ? 'MATCH' : 'MISMATCH';
  }
  console.log('STATUS zh=' + (zh ? 'yes(' + zh.size + ')' : 'none') +
              ' dyn=' + (dyn ? 'yes' : 'none') + ' exe=' + exeOk);
}

const [, , cmd, asar, exe, srcRoot] = process.argv;
try {
  if (cmd === 'repack') cmdRepack(asar, exe, srcRoot || (asar.replace(/\.asar$/i, '.asar.unpacked')));
  else if (cmd === 'restore') cmdRestore(asar, exe);
  else if (cmd === 'status') cmdStatus(asar, exe);
  else { console.error('用法: node asar_repack.js <repack|restore|status> <asar> <exe> [srcRoot]'); process.exit(2); }
} catch (e) {
  console.error('ERROR: ' + e.message);
  process.exit(1);
}
