/*
 * asar_patch_wl.js —— ion-dist.asar 内 JS 白名单/语言名/标题栏补丁工具
 *
 * 原理：Electron 加载 asar 时，若存在同名 <asar>.unpacked 目录，其中的文件
 * 会覆盖 asar 内同名文件（原生机制，不改 asar 本体、不触碰 integrity 链）。
 * 因此把补丁后的 JS 部署到 asar.unpacked，即可让前端加载到补丁版本，
 * 首次渲染即中文，无英文→中文切换闪烁。
 *
 * 用法：
 *   node asar_patch_wl.js <asar> apply    打补丁（幂等：已含 zh-Hans 则跳过）
 *   node asar_patch_wl.js <asar> check    仅检查命中情况
 *   node asar_patch_wl.js <asar> restore  还原（删除已部署的 unpacked 补丁文件）
 *
 * 补丁内容（与 install-zh.ps1 保持一致）：
 *   1. 语言白名单数组：["en-US","de-DE",...] 插入 "zh-Hans"
 *   2. 语言名映射：加入 "zh-Hans":{name:"Chinese (Simplified)",localName:"简体中文"}
 *   3. 标题栏标签：Chat→聊天、Cowork→协作、Code→代码
 */
const fs = require('fs');
const path = require('path');

function parseAsar(file) {
  const data = fs.readFileSync(file);
  const jsLen = data.readUInt32LE(12);
  const header = JSON.parse(data.slice(16, 16 + jsLen).toString('utf8'));
  let base = 16 + jsLen;
  if (base % 4) base += 4 - (base % 4);
  const files = [];
  function walk(node, p) {
    for (const name of Object.keys(node)) {
      const e = node[name];
      const fp = p ? p + '/' + name : name;
      if (e && typeof e === 'object' && e.files) walk(e.files, fp);
      else files.push({ path: fp, start: base + Number(e.offset || 0), end: base + Number(e.offset || 0) + Number(e.size || 0), size: Number(e.size || 0) });
    }
  }
  walk(header.files || {}, '');
  return { data, files };
}

const WL_OLD = '"en-US","de-DE","fr-FR","ko-KR","ja-JP","es-419","es-ES","it-IT","hi-IN","pt-BR","id-ID"';
const WL_NEW = '"en-US","zh-Hans","de-DE","fr-FR","ko-KR","ja-JP","es-419","es-ES","it-IT","hi-IN","pt-BR","id-ID"';
const NM_OLD = '{"en-US":{name:"English (United States)",localName:"English (United States)"},';
const NM_NEW = '{"en-US":{name:"English (United States)",localName:"English (United States)"},"zh-Hans":{name:"Chinese (Simplified)",localName:"\\u7B80\\u4F53\\u4E2D\\u6587"},';
// 标题栏标签（\uXXXX 转义，ASCII 安全）
const TABS = [
  ['chat:{mode:"chat",icon:"Chats",label:"Chat"}', 'chat:{mode:"chat",icon:"Chats",label:"\\u804A\\u5929"}'],
  ['cowork:{mode:"cowork",icon:"Tasks",label:"Cowork"},code:{mode:"code",icon:"Code",label:"Code"}', 'cowork:{mode:"cowork",icon:"Tasks",label:"\\u534F\\u4F5C"},code:{mode:"code",icon:"Code",label:"\\u4EE3\\u7801"}'],
  ['{key:"chat",label:"Chat"}', '{key:"chat",label:"\\u804A\\u5929"}'],
  ['{key:"task",label:"Cowork"}', '{key:"task",label:"\\u534F\\u4F5C"}'],
  ['{key:"code",label:"Code"}', '{key:"code",label:"\\u4EE3\\u7801"}'],
];

function unpackedDir(asar) {
  return asar.replace(/\.asar$/i, '.asar.unpacked');
}

function patchContent(s) {
  let patched = false;
  let cnt = 0;
  // 幂等：已含 zh-Hans 白名单则视为已补丁
  if (s.includes(WL_NEW)) {
    // 仍可能缺语言名映射或标题栏，继续检查
  }
  if (s.includes(WL_OLD) && !s.includes(WL_NEW)) {
    const n = s.split(WL_OLD).length - 1;
    s = s.split(WL_OLD).join(WL_NEW);
    cnt += n;
    patched = true;
  }
  if (s.includes(NM_OLD) && !s.includes('"zh-Hans":{name:"Chinese (Simplified)"')) {
    s = s.replace(NM_OLD, NM_NEW);
    cnt++;
    patched = true;
  }
  for (const [old, neu] of TABS) {
    if (s.includes(old)) {
      const n = s.split(old).length - 1;
      s = s.split(old).join(neu);
      cnt += n;
      patched = true;
    }
  }
  return { s, patched, cnt };
}

function main() {
  const asar = process.argv[2];
  const mode = process.argv[3];
  if (!asar || !mode) {
    console.error('用法: node asar_patch_wl.js <asar> <apply|check|restore>');
    process.exit(2);
  }
  const { data, files } = parseAsar(asar);
  const upDir = unpackedDir(asar);

  if (mode === 'restore') {
    // 删除已部署的补丁文件（仅删我们部署过的，按记录）
    const logPath = path.join(upDir, '.patch-log.json');
    let deployed = [];
    try { deployed = JSON.parse(fs.readFileSync(logPath, 'utf8')); } catch (e) { }
    for (const rel of deployed) {
      const p = path.join(upDir, rel.split('/').join(path.sep));
      try { fs.rmSync(p, { force: true }); console.log('已删除 ' + rel); } catch (e) { }
    }
    try { fs.rmSync(logPath, { force: true }); } catch (e) { }
    console.log('RESTORE_DONE');
    return;
  }

  // 收集命中白名单的 JS 文件
  const hitFiles = [];
  for (const f of files) {
    if (!f.path.endsWith('.js')) continue;
    const s = data.slice(f.start, f.end).toString('latin1');
    if (s.includes(WL_OLD) || s.includes(NM_OLD) || TABS.some(([o]) => s.includes(o))) {
      hitFiles.push(f);
    }
  }

  if (mode === 'check') {
    console.log('HITS:' + hitFiles.length);
    for (const f of hitFiles) console.log('  ' + f.path + ' (size=' + f.size + ')');
    return;
  }

  // apply
  const deployed = [];
  let totalPatches = 0;
  for (const f of hitFiles) {
    const s = data.slice(f.start, f.end).toString('latin1');
    const { s: ns, patched, cnt } = patchContent(s);
    if (!patched) continue;
    const dst = path.join(upDir, f.path.split('/').join(path.sep));
    fs.mkdirSync(path.dirname(dst), { recursive: true });
    // latin1 写回，保持字节级一致
    fs.writeFileSync(dst, Buffer.from(ns, 'latin1'));
    deployed.push(f.path);
    totalPatches += cnt;
    console.log('已补丁 ' + f.path + ' (' + cnt + ' 处) -> ' + dst);
  }
  // 记录部署清单，供还原
  fs.mkdirSync(upDir, { recursive: true });
  fs.writeFileSync(path.join(upDir, '.patch-log.json'), JSON.stringify(deployed, null, 2));
  console.log('PATCH_DONE:' + deployed.length + ' files, ' + totalPatches + ' replacements');
}

main();
