# -*- coding: utf-8 -*-
r"""
app.asar 内嵌技能描述汉化（等长源码字面量替换 + asar integrity 链修复）

背景：协作页「+ → 技能」菜单的 tooltip 读 app.asar 内嵌的技能注册表与
skillDescription 默认值，不走任何 i18n 词表，只能等长原地替换：
  新字节 = 中文 UTF-8 字节 + 尾部空格补齐到 原文 raw 字节数

难点：本版本 Electron 启用了 **asar integrity 校验**，链条两层：
  1. exe 内嵌资源 JSON 记录 header 的 SHA256：
       [{"file":"resources\\app.asar","alg":"SHA256","value":"<sha256(header JSON)>"}]
  2. header JSON 中每个文件条目记录内容哈希：
       "integrity":{"algorithm":"SHA256","hash":"<sha256(content)>",
                    "blocks":["<sha256(每 4MB 块)>",...],"blockSize":4194304}
任何一层不匹配，进程直接退出（ASAR Integrity Violation）。

修复策略（全程等长，不移动任何偏移）：
  a. 只改 *.js 内容（跳过 *.jsc 编译缓存——V8 源哈希不匹配会自然 cache miss，
     回退到从 .js 源码编译，功能不受影响）
  b. 重算受影响文件的 hash 与 blocks，等长（64 hex 字符）写回 header JSON
  c. 重算 sha256(header JSON)，等长写回 exe 资源中的 value
日志记录全部旧值（文件 offsets、各文件旧 hash/blocks、exe 旧 header 哈希），
--restore 精确逆向。幂等：每次运行先按日志还原，再重新应用。

词条来源：统一词条仓库（zhstore.py）的 asar-source 命名空间；
仓库不可用时使用内置 seed 表兜底。命中词条回写仓库（origin=kernel-scan）。

权限：app.asar 与 claude.exe 均位于 WindowsApps 下，需要管理员权限
（由 install-zh.ps1 保证；Claude 必须先退出）。
"""
import io
import json
import hashlib
import os
import re
import struct
import sys

# exe 内嵌 integrity 资源记录里 app.asar 那条的 value 字段前缀（见 find_exe_record）
REC_PREFIX = b'{"file":"resources\\\\app.asar","alg":"SHA256","value":"'
_HEXRE = re.compile(rb'[0-9a-f]{64}')

# ---------------- seed 兜底表（raw 形态：非 ASCII 写作 \uXXXX） ----------------
SEED_TRANSLATIONS = {
 # 与词条仓库 asar-source 命名空间同步（键为文件内原始字节形态）
 "Create or update a scheduled task that runs automatically. Use when the user says things like \"every day\", \"each morning\", \"remind me in an hour\", \"run this at noon\", or wants to reschedule an existing task.":
   "创建或更新自动运行的计划任务。当用户说“每天”“每天早上”“一小时后提醒我”“中午运行这个”，或想重新安排现有任务时使用。",
 "Explain where this session's tokens went, with one simple chart in plain language. Use when the user says things like \"explain my usage\", \"where did my tokens go\", or asks for a usage breakdown.":
   "用一张简单图表，以通俗语言说明本次会话的 token 去向。当用户说“解释我的用量”“我的 token 去哪了”，或要求用量明细时使用。",
 "Guidance for distinctive, intentional visual design when building new UI or reshaping an existing one. Helps with aesthetic direction, typography, and making choices that don't read as templated defaults.":
   "构建新 UI 或改造现有 UI 时的视觉设计指导：美学方向、排版，避免模板化默认效果。",
 "Guided setup \\u2014 install a matching plugin, try a skill, connect tools.":
   "引导式设置——安装匹配插件、试用技能、连接工具。",
 "Reflective pass over your memory files \\u2014 merge duplicates, fix stale facts, prune the index.":
   "对记忆文件做反思性整理——合并重复、修正过时、精简索引。",
 "Show what's using your context window":
   "显示上下文窗口的占用情况",
 "Use this skill any time a .pptx or .potx file is involved in any way — as input, output, or both. This includes: creating slide decks, pitch decks, or presentations as PowerPoint (.pptx) files; reading, parsing, or extracting text from any .pptx or .potx file (even if the extracted content will be used elsewhere, like in an email, summary, or creating a different type of slide deck); editing, modifying, or updating existing presentations; combining or splitting slide files; working with templates (.potx), layouts, speaker notes, or comments. Trigger whenever the user asks for a PowerPoint or .pptx file, or references a .pptx or .potx filename, regardless of what they plan to do with the content afterward. However, when the user asks for a deck, slides, a slide deck, or a presentation without naming a file format, default to using a dedicated slide-deck artifact type or a separate slides skill if this session offers one; otherwise, use this skill.":
   "任何时候涉及 .pptx/.potx 文件都用本技能——作输入、输出或两者。包括：创建幻灯片、路演稿或 PowerPoint（.pptx）演示；读取、解析或提取任何 .pptx/.potx 文本（即使内容另作他用，如邮件、摘要或另一类幻灯片）；编辑更新现有演示文稿；合并或拆分幻灯片文件；处理模板（.potx）、版式、演讲者备注或批注。只要用户要 PowerPoint/.pptx 或提到 .pptx/.potx 文件名即触发。但若只要幻灯片/演示而未指定格式，且会话提供专用幻灯片工件或 slides 技能，默认用那个；否则用本技能。",
 "Use this skill any time a spreadsheet file is the primary input or output. This means any task where the user wants to: open, read, edit, or fix an existing .xlsx, .xlsm, .xltx, .csv, or .tsv file (e.g., adding columns, computing formulas, formatting, charting, cleaning messy data); create a new spreadsheet from scratch or from other data sources; or convert between tabular file formats. Trigger especially when the user references a spreadsheet file by name or path — even casually (like \\\"the xlsx in my downloads\\\") — and wants something done to it or produced from it. Also trigger for cleaning or restructuring messy tabular data files (malformed rows, misplaced headers, junk data) into proper spreadsheets. The deliverable must be a spreadsheet file. Do NOT trigger when the primary deliverable is a Word document, HTML report, standalone Python script, database pipeline, or Google Sheets API integration, even if tabular data is involved.":
   "任何时候电子表格文件是主要输入或输出时用本技能：打开、读取、编辑或修复现有 .xlsx/.xlsm/.xltx/.csv/.tsv（加列、算公式、格式化、制图、清洗脏数据）；从零或从其他数据源新建表格；表格格式间互转。用户按名称或路径提到表格文件——哪怕随口一说（如“我下载里的那个 xlsx”）——并要处理或从中生成内容时必触发。清洗重构脏乱表格数据（行错位、表头错位、垃圾数据）为规范电子表格也触发。交付物必须是电子表格文件。主要交付物是 Word 文档、HTML 报告、独立 Python 脚本、数据库管线或 Google Sheets API 集成时，即使涉及表格数据也不要触发。",
 "Use this skill when you need to read, inspect, or extract content from PDF files — especially when file content is NOT in your context and you need to read it from disk. Covers content inventory, text extraction, page rasterization for visual inspection, embedded image/attachment/table/form-field extraction, and choosing the right reading strategy for different document types (text-heavy, scanned, slide-decks, forms, data-heavy). Do NOT use this skill for PDF creation, form filling, merging, splitting, watermarking, or encryption — use the pdf skill instead.":
   "当需要读取、检查或提取 PDF 内容时用本技能——尤其内容不在上下文、需从磁盘读取时。涵盖内容清点、文本提取、页面栅格化视觉检查、嵌入图片/附件/表格/表单字段提取，并为不同文档类型（文本密集、扫描件、幻灯片、表单、数据密集）选择读取策略。不要用于创建 PDF、填表、合并、拆分、水印或加密——改用 pdf 技能。",
 "Use this skill whenever the user wants to create, read, edit, or manipulate Word documents (.docx) or Word templates (.dotx). Triggers include: any mention of Microsoft Word Documents, such as 'Word doc', 'word document', '.docx', '.dotx', 'microsoft doc'. Also use when extracting or reorganizing content from .docx or .dotx files, inserting or replacing images in documents, find-and-replace in Word files, working with tracked changes or comments, or converting content into a polished Word document. If the user asks for a deliverable as a Word or .docx file (to download, email or print), use this skill. However, if they ask for a document, page, report, memo, or notes WITHOUT naming a file format and the session offers Claude's own dedicated document or page skill or connector, use that instead, even if they will email or print it. Do NOT use for PDFs, spreadsheets, Google Docs, or coding unrelated to document generation.":
   "当用户要创建、读取、编辑或处理 Word 文档（.docx）或 Word 模板（.dotx）时用本技能。触发：任何提及 Microsoft Word 文档的说法，如“Word 文档”“word document”“.docx”“.dotx”“microsoft doc”。也用于：从 .docx/.dotx 提取或重组内容、在文档中插入或替换图片、Word 查找替换、处理修订或批注、生成精美 Word 文档。用户要求交付 Word/.docx 文件（下载、发邮件或打印）时用本技能。但若只要文档、页面、报告、备忘录或笔记而未指定格式，且会话提供 Claude 专属文档/页面技能或连接器，改用那个。不要用于 PDF、表格、Google 文档或无关编码。",
 "Use this skill whenever the user wants to do anything with PDF files. This includes reading or extracting text/tables from PDFs, combining or merging multiple PDFs into one, splitting PDFs apart, rotating pages, adding watermarks, creating new PDFs, filling PDF forms, encrypting/decrypting PDFs, extracting images, and OCR on scanned PDFs to make them searchable. If the user mentions a .pdf file or asks to produce one, use this skill.":
   "当用户要对 PDF 文件做任何操作时用本技能：读取/提取文本表格、合并多个 PDF、拆分、旋转页面、加水印、新建 PDF、填表单、加解密、提取图片、OCR 扫描件使其可搜索。提到 .pdf 文件或要生成 PDF 时使用。",
 "Work with Claude Design (claude.ai/design): create, import, export, sync, login":
   "Claude Design（claude.ai/design）创建、导入、导出、同步与登录",
 "Draft a design system from a brand's own material, such as logos, fonts, colours, guidelines or a codebase, as a folder of plain files that can be added to this app. The folder holds a brand book, tokens, font files, and components and assets where the brand has them. Use when someone asks for a design system, brand kit, brand guidelines or style guide.":
   "根据品牌的自有素材（徽标、字体、配色、指南或代码库）起草可添加到本应用的设计系统文件夹（含品牌手册、设计令牌、字体、组件与资产）。当用户要求制定设计系统、品牌套件、品牌指南或样式规范时使用。",
}

ZH_HOME = os.path.join(os.environ.get('USERPROFILE', ''), '.claude', 'zh')
BAK_DIR = os.path.join(ZH_HOME, 'backup')
LOG = os.path.join(BAK_DIR, 'asar-source-patch-log.json')

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
try:
    import zhstore
except Exception:
    zhstore = None


# ---------------- 词条表读写 ----------------

def _load_table():
    if zhstore is not None:
        try:
            t = zhstore.get(zhstore.ASAR_SOURCE)
            if t:
                return dict(t)
        except Exception:
            pass
    return dict(SEED_TRANSLATIONS)


def _writeback(applied):
    if zhstore is None or not applied:
        return
    try:
        zhstore.upsert_many(zhstore.ASAR_SOURCE, applied, origin='kernel-scan')
        ok, bak, err = zhstore.save(silent=True)
        if ok:
            print('[asar-src] 仓库已回写 %d 条' % len(applied))
        else:
            print('[asar-src][警告] 仓库回写失败: %s' % err, file=sys.stderr)
    except Exception as e:
        print('[asar-src][警告] 仓库回写异常: %s' % e, file=sys.stderr)


# ---------------- 路径定位 ----------------

PKG_RE = re.compile(r'^(?:Claude|ClaudeZhDesktop|[A-Za-z0-9._-]+\.Claude)'
                    r'_(\d+(?:\.\d+){3})_')


def ctx_pkg_path():
    """install-context.json 里安装脚本选定的包目录（用户真正会启动的那一个）。"""
    try:
        c = json.load(io.open(os.path.join(ZH_HOME, 'install-context.json'),
                              encoding='utf-8'))
    except Exception:
        return None
    p = c.get('pkgPath')
    return p if p and os.path.isdir(p) else None


def _pkg_candidates(base):
    """按优先级产出包目录：安装上下文 > 目录扫描（版本高、mtime 新者优先）。"""
    seen = set()
    p = ctx_pkg_path()
    if p:
        seen.add(os.path.normcase(p))
        yield p
    rows = []
    if os.path.isdir(base):
        try:
            names = os.listdir(base)
        except OSError:
            names = []
        for d in names:
            m = PKG_RE.match(d)
            if not m:
                continue
            full = os.path.join(base, d)
            if os.path.normcase(full) in seen:
                continue
            try:
                mt = os.path.getmtime(full)
            except OSError:
                mt = 0
            rows.append((tuple(int(x) for x in m.group(1).split('.')), mt, full))
    for _ver, _mt, full in sorted(rows, reverse=True):
        yield full


def find_targets():
    """返回 (app.asar 路径, claude.exe 路径)。

    WindowsApps 下常同时存在带发布商前缀的官方包（AnthropicPBC.Claude_*）、汉化
    自签包（ClaudeZhDesktop_*）与只对 SYSTEM Staged 的 Claude_*。旧实现只匹配
    'Claude_'/'ClaudeZhDesktop_' 前缀并按 mtime 取最新，在本机会选中没人启动的
    Staged 包——补丁与 integrity 链全打在错误目录上，用户界面对其依旧是英文。
    因此以安装脚本写入的 install-context.json 为准，目录扫描只作兜底，且必须
    认带发布商前缀的包名。
    """
    base = r'C:\Program Files\WindowsApps'
    for pkg in _pkg_candidates(base):
        a = os.path.join(pkg, 'app', 'resources', 'app.asar')
        e = os.path.join(pkg, 'app', 'claude.exe')
        if os.path.isfile(a) and os.path.isfile(e):
            return a, e
    return None, None


# ---------------- asar 结构 ----------------

def parse_asar(data):
    """解析 header，返回 (js_len, hdr_raw(bytearray), files)。

    files: [{'path','start','end','integrity','size'}]，start/end 为绝对偏移。
    """
    # 文件被截断/损坏时，下面的切片解包会抛 struct.error 堆栈。这里先做长度
    # 校验，给出可读的失败原因，便于定位（安装中断时尤其重要）。
    if len(data) < 16:
        raise ValueError('app.asar 过小（%d 字节），不是合法的 asar 文件' % len(data))
    js_len = struct.unpack('<I', bytes(data[12:16]))[0]
    if js_len <= 0 or 16 + js_len > len(data):
        raise ValueError('app.asar header 长度异常（js_len=%d，文件 %d 字节）'
                         % (js_len, len(data)))
    hdr_raw = bytearray(data[16:16 + js_len])
    j = json.loads(bytes(hdr_raw).decode('utf-8'))
    base = 16 + js_len
    if base % 4:
        base += 4 - (base % 4)
    files = []

    def walk(node, path):
        for name, e in node.items():
            fp = path + '/' + name
            if 'files' in e:
                walk(e['files'], fp)
            else:
                off = int(e.get('offset', 0))
                size = e.get('size', 0)
                files.append({
                    'path': fp,
                    'start': base + off,
                    'end': base + off + size,
                    'size': size,
                    'integrity': e.get('integrity'),
                })
    walk(j.get('files', {}), '')
    return js_len, hdr_raw, files


# 除 .js 外允许补丁的成员：bundled-skills 注册表（斜杠菜单 anthropic-skills:*
# tooltip 的真实来源，2026-10-16 定位）。它是 UTF-8 JSON，键含原始非 ASCII
# 字符（— 等），与 .js 的 \uXXXX 转义形态不同。
EXTRA_PATCHABLE = ('/resources/bundled-skills/manifest.json',)


def file_at(files, off, suffix='.js'):
    """返回包含绝对偏移 off 且可补丁的文件条目（.js 或 EXTRA_PATCHABLE）。"""
    for f in files:
        if f['start'] <= off < f['end'] and (
                f['path'].endswith(suffix) or f['path'] in EXTRA_PATCHABLE):
            return f
    return None


def key_bytes(en):
    """键的字节形态：.js 源码是 ASCII（非 ASCII 为 \\uXXXX 转义）；
    manifest.json 是 UTF-8（非 ASCII 为原始多字节）。latin-1 可编码说明是
    纯 ASCII 键；否则按 UTF-8。"""
    try:
        return en.encode('latin-1')
    except UnicodeEncodeError:
        return en.encode('utf-8')


def _sha(b):
    return hashlib.sha256(bytes(b)).hexdigest()


# ---------------- 日志 ----------------

def load_log():
    try:
        return json.load(io.open(LOG, encoding='utf-8'))
    except Exception:
        return None


def save_log(d):
    os.makedirs(BAK_DIR, exist_ok=True)
    io.open(LOG, 'w', encoding='utf-8').write(
        json.dumps(d, ensure_ascii=False, indent=1))


# ---------------- 完整性链修复 ----------------

def _entries_by_path(tree):
    """header JSON 树 -> {path: 叶子条目}，path 形态与 parse_asar 一致。"""
    out = {}

    def walk(node, path):
        for name, e in node.items():
            fp = path + '/' + name
            if 'files' in e:
                walk(e['files'], fp)
            else:
                out[fp] = e
    walk(tree.get('files', {}), '')
    return out


def rewrite_integrity(hdr, updates):
    """按文件 path 结构化写回 integrity，updates: {path: {'hash','blocks'}}。

    取代原先「整条 header 字节流里 hash 字符串唯一」的替换方式。该假设在本包
    实测不成立：asar 允许内容完全相同的多个成员共存（实测 8 份相同字体、5 份
    相同 css、3 份相同 chunk），同一条 hash 会重复出现 8 次；而 app.asar 被官方
    更新或 shell repack 重写后，日志里记录的新值又可能一次都不出现。两种情形
    都会让旧断言崩掉（hash 记录不唯一 / 未找到 blocks 数组），把安装流程死锁在
    还原阶段——新日志永远写不出来，下次重装继续崩。
    按 path 直接写目标值，与出现次数无关，且重复执行结果相同（天然幂等）。

    hash 与 blocks 元素都是 64 位十六进制串，数量不变时必定等长。
    """
    tree = json.loads(bytes(hdr).decode('utf-8'))
    by_path = _entries_by_path(tree)
    changed = 0
    for path, rec in updates.items():
        e = by_path.get(path)
        if e is None:
            print('[asar-src][integrity] 条目已不在归档，跳过: %s' % path[:80])
            continue
        ig = e.get('integrity')
        if not ig:
            continue
        nh, nb = rec.get('hash'), rec.get('blocks')
        if nh is not None:
            if len(nh) != 64:
                raise ValueError('hash 非 64 位十六进制: %s %r' % (path[:60], nh[:16]))
            if ig.get('hash') != nh:
                ig['hash'] = nh
                changed += 1
        if nb is not None:
            cur = list(ig.get('blocks') or [])
            if len(cur) != len(nb):
                raise ValueError('blocks 数量变化（header %d -> 目标 %d），等长写回'
                                 '不成立: %s' % (len(cur), len(nb), path[:60]))
            if cur != nb:
                ig['blocks'] = list(nb)
                changed += 1
    if not changed:
        return hdr
    out = json.dumps(tree, separators=(',', ':'), ensure_ascii=False).encode('utf-8')
    if len(out) != len(hdr):
        raise ValueError('header 重序列化长度变化（%d -> %d），中止' % (len(hdr), len(out)))
    return out


def fix_integrity(asar_data, hdr_raw, files, touched_paths, exe_path, dry=False):
    """重算 touched 文件 integrity 并等长写回 header；重算 header 哈希写回 exe。

    返回 {'files': {path: {'hash': [old,new], 'blocks': [[old...],[new...]]}},
          'exe': {'offset': n, 'old': h, 'new': h}} 供日志与还原。
    """
    hdr = bytes(hdr_raw)
    report = {'files': {}, 'exe': None}
    updates = {}
    for f in files:
        if f['path'] not in touched_paths or not f.get('integrity'):
            continue
        integ = f['integrity']
        old_hash = integ.get('hash')
        old_blocks = list(integ.get('blocks', []))
        bs = integ.get('blockSize', 4194304)
        content = bytes(asar_data[f['start']:f['end']])
        new_hash = _sha(content)
        new_blocks = [_sha(content[i:i + bs]) for i in range(0, len(content), bs)]
        updates[f['path']] = {'hash': new_hash, 'blocks': new_blocks}
        report['files'][f['path']] = {'hash': [old_hash, new_hash],
                                      'blocks': [old_blocks, new_blocks]}
    # 写回 header（长度不变）
    if updates:
        hdr = rewrite_integrity(hdr, updates)
    assert len(hdr) == len(hdr_raw), 'header 长度变化，中止'
    if not dry:
        hdr_raw[:] = hdr

    # exe 资源中的 header 哈希（层 1）
    report['exe'] = sync_exe_header_hash(exe_path, hdr, dry)
    assert report['exe'] is not None, \
        '未在 exe 中找到 app.asar 的 asar integrity 资源记录'
    return report


def find_exe_record(exe_data, value_len=64):
    """返回 exe 内 app.asar integrity 记录 value 字段的起始偏移，找不到给 None。

    实现为「字节串字面量定位 + 64 hex 提取」而非整条 JSON 正则：
      1) 5.x 的 integrity 数组含多个条目，app.asar 记录的 value 后面跟的是
         "},{"file":... 而非旧版单条目时的 "}]，要求数组结尾的正则会漏配；
      2) JSON 里 resources 与 app.asar 之间是两个反斜杠字节（5C 5C），
         非 raw 字面量 b'\\\\' 恰好就是两个字节，无正则转义歧义。
    """
    i = bytes(exe_data).find(REC_PREFIX)
    if i < 0:
        return None
    j = i + len(REC_PREFIX)
    seg = bytes(exe_data)[j:j + value_len]
    if len(seg) < value_len or not _HEXRE.fullmatch(seg):
        return None
    return j


def sync_exe_header_hash(exe_path, hdr, dry=False):
    """把 exe 内 app.asar 的 integrity 记录同步为 sha256(hdr)（等长写回）。

    链的层 1 记的就是 sha256(header JSON)：header 任何一次改写（完整还原、部分
    还原、重新应用）之后都必须重算，写死日志里的旧值会让它在部分还原时与 header
    脱节，Electron 随即 ASAR Integrity Violation 直接退出。
    完全还原到原始态时本函数算出的值与日志旧值一致，两种写法等价。
    """
    new = _sha(hdr)
    exe_data = bytearray(open(exe_path, 'rb').read())
    off = find_exe_record(exe_data)
    if off is None:
        print('[asar-src][警告] exe 内未找到 app.asar integrity 记录，header 哈希未同步')
        return None
    old = bytes(exe_data[off:off + 64]).decode('ascii', 'replace')
    changed = old != new
    if changed:
        exe_data[off:off + 64] = new.encode('ascii')
        if not dry:
            open(exe_path, 'wb').write(bytes(exe_data))
    return {'offset': off, 'old': old, 'new': new, 'changed': changed}


def restore_header_hashes(hdr_raw, integ_log, only_paths=None):
    """把 header JSON 中各文件的 hash/blocks 写回旧值（结构化等长写回）。

    only_paths 给定时只还原其中出现过的条目——必须与内容级还原保持一致：只改
    header 不改内容（或反之）必定触发 ASAR Integrity Violation。
    返回 False 表示日志与归档不符、未能还原。"""
    if not integ_log:
        return True
    updates = {}
    for path, rec in (integ_log.get('files') or {}).items():
        if only_paths is not None and path not in only_paths:
            continue
        # 反向：日志中 [old, new]，还原即写 [0]
        updates[path] = {'hash': rec['hash'][0], 'blocks': rec['blocks'][0]}
    if not updates:
        return True
    try:
        out = rewrite_integrity(bytes(hdr_raw), updates)
    except (ValueError, KeyError) as e:
        print('[asar-src][警告] header integrity 还原中止: %s' % e)
        return False
    hdr_raw[:] = out
    return True


def plan_restore(data, files, log):
    """按「当前字节确实处于补丁态」列出可安全还原的位置。

    日志里的绝对偏移只当候选：归档被官方更新或被 shell 层 repack 重写后偏移会
    漂移，按旧偏移盲写会破坏无关字节；而只改内容不改 header（或反之）必定触发
    ASAR Integrity Violation。返回 ({path: [(off, orig_bytes)]}, 失效处数)。"""
    per_path = {}
    unknown = 0
    for en, info in (log.get('entries') or {}).items():
        nb = key_bytes(en)
        zraw = info['zh'].encode('utf-8')
        patched = zraw + b' ' * (len(nb) - len(zraw))
        for off in info.get('offsets') or []:
            f = file_at(files, off)
            if f is None:
                unknown += 1
                continue
            cur = bytes(data[off:off + len(nb)])
            if cur == nb:
                continue                       # 此处已是原文，无需还原
            if cur != patched:
                unknown += 1                   # 偏移漂移/内容变更：绝不盲写
                continue
            per_path.setdefault(f['path'], []).append((off, nb))
    return per_path, unknown


def log_matches_archive(files, integ_log):
    """补丁日志记录的"新值"是否仍对应当前 header。

    app.asar 被官方更新或被 shell 层 repack 重写后，日志里的绝对偏移与 hash
    记录一起失效；此时正确做法不是还原，而是以当前归档为基准重新打补丁。"""
    recs = (integ_log or {}).get('files') or {}
    if not recs:
        return True
    by_path = {f['path']: f for f in files}
    hit = checked = 0
    for path, rec in recs.items():
        f = by_path.get(path)
        if f is None or not f.get('integrity'):
            continue
        checked += 1
        if f['integrity'].get('hash') == rec['hash'][1]:
            hit += 1
    if checked and not hit:
        print('[asar-src] 补丁日志与当前 app.asar 不符（归档已被更新/重打包），'
              '跳过还原，按当前归档重新打补丁')
        return False
    return True


# ---------------- 主流程 ----------------

def assert_writable(*paths):
    """写盘前的可写性预检。integrity 链要同时改 app.asar 与 claude.exe：任一
    写入失败都会留下半破坏状态（层 1 与层 2 不再匹配，应用直接拒绝启动），
    所以必须提前一次性失败，而不是写到一半再抛。Claude 未退出时也会在这里
    因文件被占用而失败。"""
    for p in paths:
        with io.open(p, 'r+b'):
            pass


def apply():
    asar, exe = find_targets()
    if not asar:
        print('[asar-src] 未找到 app.asar，跳过')
        return 0
    try:
        assert_writable(asar, exe)
    except OSError as e:
        print('[asar-src][失败] 目标不可写（Claude 需完全退出，含托盘）: %s' % e,
              file=sys.stderr)
        return 1
    log = load_log()

    data = bytearray(open(asar, 'rb').read())
    js_len, hdr_raw, files = parse_asar(data)

    # 1) 幂等还原（内容 + header 记录 + exe 记录）
    #    内容级还原以「当前字节确实处于补丁态」为准（见 plan_restore）：日志里的
    #    绝对偏移在归档被官方更新或 shell 层 repack 后会漂移，按旧偏移盲写会破坏
    #    无关字节。header 与 exe 只跟随真正还原了的文件改写——三层必须同时到位，
    #    否则 Electron 直接 ASAR Integrity Violation 退出。
    restored = 0
    if log and log_matches_archive(files, log.get('integrity')):
        plan, unknown = plan_restore(data, files, log)
        if unknown:
            print('[asar-src][警告] %d 处日志偏移与当前归档不符，已跳过还原' % unknown)
        for items in plan.values():
            for off, nb in items:
                data[off:off + len(nb)] = nb
                restored += 1
        if restored:
            recs = log.get('integrity') or {}
            if restore_header_hashes(hdr_raw, recs, set(plan)):
                # 内容已还原，把 header 写回 asar，并同步层 1
                data[16:16 + js_len] = bytes(hdr_raw)
                sync_exe_header_hash(exe, bytes(hdr_raw))
            # 还原后必须重新解析 header：fix_integrity 按 path 取「当前内容」重算
            # hash，沿用还原前解析的 files 会让偏移基准错位，header 停留在原始哈希
            # 而内容已是补丁态——层 2 校验必挂（本 bug 曾在重装时实发）。
            js_len, hdr_raw, files = parse_asar(data)

    # 2) 应用新补丁（.js + EXTRA_PATCHABLE 成员，跳过 .jsc 等其他文件）
    table = _load_table()
    new_entries = {}
    touched = set()
    ok = miss = overflow = skipped_jsc = 0
    for en, zh in table.items():
        nb = key_bytes(en)
        b = zh.encode('utf-8')
        if len(b) > len(nb):
            print('[asar-src][超长] %r 译文 %d 字节 > 原文 %d 字节'
                  % (en[:40], len(b), len(nb)))
            overflow += 1
            continue
        new = b + b' ' * (len(nb) - len(b))
        offs = []
        i = 0
        while True:
            i = data.find(nb, i)
            if i < 0:
                break
            f = file_at(files, i, '.js')
            if f is not None:
                offs.append(i)
                touched.add(f['path'])
            else:
                skipped_jsc += 1
            i += 1
        if not offs:
            miss += 1
            continue
        for o in offs:
            data[o:o + len(nb)] = new
        new_entries[en] = {'offsets': offs, 'zh': zh}
        ok += 1

    # 3) 完整性链修复 + 写盘
    integ_report = None
    if ok or restored:
        integ_report = fix_integrity(data, hdr_raw, files, touched, exe)
        data[16:16 + js_len] = bytes(hdr_raw)
        open(asar, 'wb').write(bytes(data))
    save_log({'entries': new_entries, 'integrity': integ_report})
    print('[asar-src] %s | 替换 %d 条（共 %d 处），未命中 %d，超长 %d，跳过 .jsc %d 处'
          % ('已更新' if ok else '无需更改', ok,
             sum(len(v['offsets']) for v in new_entries.values()),
             miss, overflow, skipped_jsc))
    if integ_report:
        print('[asar-src] integrity 链已修复: %d 个文件 + exe header 哈希'
              % len(integ_report['files']))

    _writeback({en: v['zh'] for en, v in new_entries.items()})
    return 0


def restore():
    asar, exe = find_targets()
    log = load_log()
    if not asar or not log:
        print('[asar-src] 无补丁日志或 app.asar 不存在，跳过还原')
        return 0
    try:
        assert_writable(asar, exe)
    except OSError as e:
        print('[asar-src][失败] 目标不可写（Claude 需完全退出，含托盘）: %s' % e,
              file=sys.stderr)
        return 1
    data = bytearray(open(asar, 'rb').read())
    js_len, hdr_raw, files = parse_asar(data)
    n = 0
    plan, unknown = plan_restore(data, files, log)
    for items in plan.values():
        for off, nb in items:
            data[off:off + len(nb)] = nb
            n += 1
    if unknown:
        print('[asar-src][警告] %d 处日志偏移与当前归档不符，未还原' % unknown)
    recs = log.get('integrity') or {}
    if restore_header_hashes(hdr_raw, recs, set(plan)):
        data[16:16 + js_len] = bytes(hdr_raw)
        sync_exe_header_hash(exe, bytes(hdr_raw))
    open(asar, 'wb').write(bytes(data))
    try:
        os.remove(LOG)
    except OSError:
        pass
    print('[asar-src] 已还原 %d 处 + integrity 链（%s）' % (n, asar))
    return 0


def main():
    if '--restore' in sys.argv:
        return restore()
    return apply()


if __name__ == '__main__':
    sys.exit(main())
