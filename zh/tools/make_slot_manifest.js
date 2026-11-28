/* make_slot_manifest.js —— 生成 ion-dist.asar 槽位注入清单（词表 + 语言名/日期格式等长字面量） */
const fs = require('fs');
const path = require('path');

const [asarArg, tmpArg] = process.argv.slice(2);
const T = tmpArg || path.join(process.env.TEMP || process.env.TMP || '.', 'claude-zh-slot');
const asarPath = asarArg || process.env.ION_ASAR;

function padTo(target, len) {
  const b = Buffer.from(target, 'latin1');
  if (b.length > len) throw new Error('literal 超出等长约束: ' + target);
  return Buffer.concat([b, Buffer.alloc(len - b.length, 0x20)]).toString('latin1');
}

function findJsLiterals(asar, specs) {
  if (!asar || !fs.existsSync(asar)) {
    throw new Error('缺少 ion-dist.asar 路径，无法扫描 JS 字面量');
  }
  const d = fs.readFileSync(asar);
  const l = d.readUInt32LE(12);
  const h = JSON.parse(d.slice(16, 16 + l).toString('utf8'));
  const base = 16 + l + ((4 - (l % 4)) % 4);
  const hits = [];

  function walk(node, prefix) {
    for (const k of Object.keys(node)) {
      const e = node[k];
      const fp = prefix ? prefix + '/' + k : k;
      if (e && e.files) {
        walk(e.files, fp);
      } else if (fp.endsWith('.js')) {
        const s = d.slice(base + Number(e.offset || 0), base + Number(e.offset || 0) + Number(e.size || 0)).toString('latin1');
        for (const sp of specs) {
          if (sp.find && s.includes(sp.find)) {
            hits.push({ entry: fp, find: sp.find, replace: sp.replace });
          } else if (sp.regex) {
            const m = s.match(sp.regex);
            if (m) {
              const find = m[0];
              const replace = sp.buildReplace(m);
              if (Buffer.byteLength(replace, 'latin1') !== Buffer.byteLength(find, 'latin1')) {
                throw new Error('regex literal 长度不一致: ' + fp + ' ' + find);
              }
              hits.push({ entry: fp, find, replace });
            }
          }
        }
      }
    }
  }
  walk(h.files || {}, '');
  return hits;
}

// 语言名条目（74 字节槽内等长）
const nmOld = '"id-ID":{name:"Indonesian (Indonesia)",localName:"Indonesia (Indonesia)"}';
const nmNewRaw = '"id-ID":{name:"\\u7B80\\u4F53\\u4E2D\\u6587",localName:"\\u4E2D\\u6587"}';
// 日期格式映射
const dtOld = '"id-ID":"id"';
const dtNew = '"id-ID":"en"';

const literals = findJsLiterals(asarPath, [
  { find: nmOld, replace: padTo(nmNewRaw, nmOld.length) },
  { find: dtOld, replace: dtNew },
  // 锁定前端启动默认语言为 id-ID（防止共用 Claude-3p 时被原版 spa:locale=en-US 或 zh-CN 回退洗成英文）
  {
    regex: /(var [A-Za-z0-9_$]+=)([A-Za-z0-9_$]+\("spa:locale"\))(,[A-Za-z0-9_$]+=)/,
    buildReplace: m => m[1] + padTo('"id-ID"', m[2].length) + m[3],
  },
  {
    regex: /(function [A-Za-z0-9_$]+\(\)\{let [a-z]=null;try\{[a-z]=)(localStorage\.getItem\("spa:locale"\))(\})/,
    buildReplace: m => m[1] + padTo('"id-ID"', m[2].length) + m[3],
  },
  {
    regex: /(if\([a-z](?:!==void 0)?\)return [a-z]\}return)"en-US"/,
    buildReplace: m => m[1] + '"id-ID"',
  },
  {
    regex: /(function [A-Za-z0-9_$]+\(\)\{try\{)(let [a-z]=localStorage\.getItem\("spa:locale"\);return [a-z]&&[A-Za-z0-9_$]+\.test\([a-z]\)\?[a-z]:void 0)(\}catch\{return\}\})/,
    buildReplace: m => m[1] + padTo('return"id-ID"', m[2].length) + m[3],
  },
]);

const man = {
  files: [
    { entry: 'i18n/id-ID.json', src: path.join(T, 'zh-main.json') },
    { entry: 'i18n/dynamic/id-ID.json', src: path.join(T, 'zh-dyn.json') },
  ],
  literals,
};

fs.mkdirSync(T, { recursive: true });
const out = path.join(T, 'manifest-full.json');
fs.writeFileSync(out, JSON.stringify(man, null, 1));
console.log('写出', out, '命中 JS literals:', literals.length);
