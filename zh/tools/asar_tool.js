/*
 * asar_tool.js —— ion-dist.asar 处理工具（配合 install-zh.ps1）
 *
 * 子命令：
 *   check   <asar> <relPath>        检查 asar 内是否存在某文件
 *   list    <asar> [keyword]        列出 asar 内文件（可按关键字过滤）
 *   extract <asar> <relPath> <out>  从 asar 提取文件到磁盘
 *   deploy  <asar> <relPath> <src>  部署文件到 <asar>.unpacked/<relPath>（Electron 原生覆盖，不改 asar 本体）
 *   patchjs <asar> <relPath> <out>  提取 asar 内 JS，供外部补丁后回写 unpacked
 *   apply   <asar> <relPath> <src>  将已补丁的 JS 部署到 unpacked（等价 deploy，语义化）
 *
 * asar 头格式（对齐包内 translate-asar-source.py）：
 *   [0:4]  pickle size（忽略）
 *   [4:8]  header pickle size（忽略）
 *   [8:12] pickle payload size（忽略）
 *   [12:16] header JSON 长度 js_len（uint32 LE）
 *   [16:16+js_len] header JSON
 *   之后 4 字节对齐，文件数据按 header 中 offset/size 定位
 */
const fs = require('fs');
const path = require('path');

function parseAsar(file) {
  const data = fs.readFileSync(file);
  if (data.length < 16) throw new Error('asar 过小，不是合法文件');
  const jsLen = data.readUInt32LE(12);
  if (jsLen <= 0 || 16 + jsLen > data.length) throw new Error('header 长度异常: ' + jsLen);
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
  return { data, files, header, base };
}

function findFile(files, relPath) {
  return files.find(f => f.path === relPath || f.path.replace(/\\/g, '/') === relPath);
}

function unpackedPath(asar, relPath) {
  // <asar>.unpacked/<relPath>
  return asar.replace(/\.asar$/i, '.asar.unpacked') + path.sep + relPath.split('/').join(path.sep);
}

function cmdCheck(asar, relPath) {
  const { files } = parseAsar(asar);
  const f = findFile(files, relPath);
  console.log(f ? 'EXISTS' : 'MISSING');
  process.exit(f ? 0 : 1);
}

function cmdList(asar, keyword) {
  const { files } = parseAsar(asar);
  let n = 0;
  for (const f of files) {
    if (!keyword || f.path.toLowerCase().includes(keyword.toLowerCase())) {
      console.log(f.path + ' ' + f.size);
      n++;
    }
  }
  console.log('TOTAL:' + files.length + ' SHOWN:' + n);
}

function cmdExtract(asar, relPath, out) {
  const { data, files } = parseAsar(asar);
  const f = findFile(files, relPath);
  if (!f) { console.error('NOT FOUND: ' + relPath); process.exit(1); }
  fs.mkdirSync(path.dirname(out), { recursive: true });
  fs.writeFileSync(out, data.slice(f.start, f.end));
  console.log('EXTRACTED ' + relPath + ' -> ' + out + ' (' + f.size + ' bytes)');
}

function cmdDeploy(asar, relPath, src) {
  const dst = unpackedPath(asar, relPath);
  fs.mkdirSync(path.dirname(dst), { recursive: true });
  fs.copyFileSync(src, dst);
  console.log('DEPLOYED ' + relPath + ' -> ' + dst);
}

function cmdPatchjs(asar, relPath, out) {
  // 提取 asar 内 JS 到 out，供外部补丁
  cmdExtract(asar, relPath, out);
}

const [, , cmd, asar, a, b, c] = process.argv;
if (!cmd || !asar) {
  console.error('用法: node asar_tool.js <check|list|extract|deploy|patchjs|apply> <asar> [args]');
  process.exit(2);
}
try {
  switch (cmd) {
    case 'check':   cmdCheck(asar, a); break;
    case 'list':   cmdList(asar, a); break;
    case 'extract':cmdExtract(asar, a, b); break;
    case 'deploy':
    case 'apply':  cmdDeploy(asar, a, b); break;
    case 'patchjs':cmdPatchjs(asar, a, b); break;
    default: console.error('未知命令: ' + cmd); process.exit(2);
  }
} catch (e) {
  console.error('ERROR: ' + e.message);
  process.exit(1);
}
