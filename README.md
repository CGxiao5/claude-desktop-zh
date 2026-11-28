# Claude Desktop 简体中文汉化

> **纯本地、离线、零常驻侵入的 Claude Desktop 简体中文全量汉化方案** —— 覆盖主界面、设置页、`frame-shell` 弹窗、Shell 菜单、内置 `.skill` 技能卡片，以及 `Claude Code`（`claude.exe`）内核斜杠命令与系统通知。
>
> 安装后**直接双击桌面原生 `Claude` 默认图标**即可打开简体中文版，同时保持微软商店原版包只读不受破坏，可随时一键还原英文。

<p align="center">
  <img src="https://img.shields.io/badge/Platform-Windows%2010%2F11%20x64-0078D4?style=flat-square" alt="Platform">
  <img src="https://img.shields.io/badge/Claude%20Desktop-MSIX%206.28899.6.0-D97757?style=flat-square" alt="Tested Version">
  <img src="https://img.shields.io/badge/%E5%89%8D%E7%AB%AF%E8%AF%8D%E8%A1%A8-45%2C841%20%2F%2046%2C448-2EA043?style=flat-square" alt="Frontend Coverage">
  <img src="https://img.shields.io/badge/%E8%AF%8D%E6%9D%A1%E4%BB%93%E5%BA%93-33%2C935%20%E6%9D%A1-6E40C9?style=flat-square" alt="Store Entries">
  <img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="License">
</p>

---

## 实际汉化效果预览

### 1. 主界面 & 导航栏
侧边栏导航（新建、项目、工件、计划任务、自定义）、欢迎语「你来了！」、模型与推荐操作全部为简体中文：
![主界面效果](docs/screenshots/screenshot-01-home.png)

### 2. 设置页面（外观、Claude Code、会话权限）
代码外观对比、界面字体、会话行为（如「允许绕过权限模式」「动态工作流」「归档不活跃会话」等详细说明）全面汉化：
![设置页面效果](docs/screenshots/screenshot-02-settings-appearance.png)

### 3. 功能界面与第三方推理配置（3P / 技能开关）
原生窗口与第三方推理设置弹窗（连接、技能、连接器、限制、插件等）完整中文呈现：
![功能配置效果](docs/screenshots/screenshot-03-settings-skills.png)

### 4. Claude Code 终端与 `/` 斜杠命令面板
`/` 命令菜单右侧提示、内置技能描述（`docx` / `pdf` / `pptx` / `xlsx` / `frontend-design` / `draft-design-system` 等）及底层 CLI 提示语汉化效果：
![斜杠命令效果](docs/screenshots/screenshot-04-slash-commands.png)

### 5. 语言切换器
语言列表中高亮「简体中文」选项，且自签版前端与主进程默认锁定输出中文：
![语言选择器效果](docs/screenshots/screenshot-05-language-picker.png)

---

## 核心特性

1. **保持桌面默认图标，直接点击即用中文**
   - 使用 Windows Shell `IShellLinkW` 原生 AppLink PIDL 生成桌面 `Claude.lnk`，完整保留官方默认名称与商店应用图标，不额外创建混乱的第二个图标。
   - 彻底防止误启动英文原版；卸载时按备份自动还原原有快捷方式。
2. **Store 自签槽位注入（零完整性崩溃 / 无需常驻服务）**
   - 官方 Microsoft Store 包（`AnthropicPBC.Claude`）在 `WindowsApps` 下为内核级只读。本项目以本地官方包为只读基线，离线镜像后进行**等长槽位注入**并重构为本地自签 MSIX（`ClaudeZhDesktop`）：
     - 自动同步 `ion-dist.asar` 与 `app.asar` 的两层 SHA256 `integrity` 链及 `Claude.exe` 内嵌 header 哈希。
     - 修复 3P 模式下 `app.asar` 内 `/i18n/*` 路由使用 `net.fetch("file://...")` 无法读取 `.asar` 的问题（改为 ASAR 感知的 `h.readFile` 直读）。
     - 锁定前端 `Pd()`、`spa:locale` 与主进程 `/api/bootstrap` 默认语言 `x-app-locale`，杜绝启动时悄然回退英文。
   - **Store 模式无需常驻后台进程**（所有汉化资产直接内嵌于汉化包内）。
3. **五层全链路覆盖，不留死角**
   - **渲染层（`ion-dist.asar/i18n/id-ID.json`）**：`45,841 / 46,448` 条中文（其余为纯 URL / 品牌名 / 占位符），含 `51 / 51` 动态词条（`i18n/dynamic`）。
   - **框体层（`app.asar/resources/frame/shell`）**：`1,901 / 1,901` 条全中文化，0 外语残余。
   - **Shell 层（`app.asar/resources/i18n`）**：`1,967 / 1,990` 条中文化（标题栏、系统菜单、窗口控制）。
   - **内置技能包（`app.asar/resources/bundled-skills/*.skill`）**：直接解包修改 `7` 个内置 `.skill` 归档中的 `SKILL.md` frontmatter 与 `manifest.json`，彻底解决重启时 `[SkillsPlugin]` 把本地技能覆盖回英文的问题；同时支持运行时 `skills-plugin` 同步汉化（外部备份不污染技能目录）。
   - **Claude Code 内核（`claude.exe`）**：字符串表（8→16 位转换，`170` 条）+ 源码字面量（等长替换，`236` 条），覆盖 CLI 斜杠命令描述与系统通知。
4. **自带精简离线 Python 3.15 运行时 + 增量跳过缓存**
   - `zh\python\` 内嵌裁剪版 CPython 3.15 与 `pywin32`（约 16 MB），无需系统预装 Python，不依赖网络下载。
   - 统一词条仓库 [zh-store.json](zh/resources/translations/zh-store.json) 具备脏检测（无变更跳过 5 MB 重写与备份）和内核快照时间戳检测，重复重装约 **20 秒**完成。

---

## 环境要求

- **系统**：Windows 10 / 11（64 位 `x64`）
- **前提**：已安装 **Claude Desktop（Microsoft Store / MSIX 版）**（需登录过至少一次或保留 Store 基线）
- **依赖**：需要 **[Node.js](https://nodejs.org/)**（`node` 命令用于 ASAR 解析与打包前注入）；无需预装 Python
- **权限**：需**右键 → 以管理员身份运行** `Claude汉化.cmd`（写入自签包与本地证书需要管理员权限，并会自动开启 Windows 开发人员模式）

---

## 快速开始

### 安装汉化
1. 下载或克隆本仓库：
   ```bash
   git clone https://github.com/CGxiao5/claude-desktop-zh.git
   ```
2. 在项目根目录右键 **`Claude汉化.cmd`** → **以管理员身份运行**。
3. 在菜单中输入 **`1`** 并回车，等待约 20~30 秒自动完成构建与自签安装。
4. 完成后**直接双击桌面原生 `Claude` 图标**即可启动中文版。

### 菜单功能说明

| 选项 | 功能 | 说明 |
| :---: | --- | --- |
| **`1`** | 安装 / 刷新 Claude 汉化 | 离线构建并安装自签汉化包 `ClaudeZhDesktop`，汉化 `skills-plugin` 与 `claude.exe` 内核；Claude 官方升级后重跑选项 `1` 即可 |
| **`2`** | 卸载 Claude 汉化 | 卸载自签包 `ClaudeZhDesktop`（或还原原地补丁），还原桌面快捷方式与 `locale`，保留官方本体与 `zh-store.json` 词库 |
| **`3`** | 彻底卸载 Claude | 先扫描展示清单 → 二次确认后彻底清理应用包、本地数据、快捷方式与注册表残留（**不删云端聊天记录**） |
| **`0`** | 退出 | 退出管理工具 |

> **可选配置**：如需配置官方第三方推理网关（3P 模式）跳过登录页，可在根目录创建 `gateway.json`（包含 `baseUrl`、`apiKey` 字段）后重装；`gateway.json` 已在 `.gitignore` 中排除，不会提交到仓库。

---

## 词库与覆盖统计（实测 `6.28899.6.0`）

| 模块 / 命名空间 | 实测规模 | 说明 |
| --- | --- | --- |
| **前端主词表** (`ion-dist.asar`) | **45,841 / 46,448** | 中文覆盖率 98.7%（其余仅纯占位/品牌/URL） |
| **动态词表** (`i18n/dynamic`) | **51 / 51** | 100% 全覆盖 |
| **Frame-Shell** (`frame/shell/i18n`) | **1,901 / 1,901** | 100% 中文化（0 英文/外语残余） |
| **Shell 层** (`resources/i18n`) | **1,967 / 1,990** | 标题栏 / 右键菜单 / 权限对话框 |
| **内置 `.skill` 归档** (`app.asar`) | **7 / 7** | `docx`, `pdf`, `pdf-reading`, `pptx`, `xlsx`, `frontend-design`, `draft-design-system` |
| **统一词条仓库** (`zh-store.json`) | **33,935 条** | `fe-key=33223`, `fe-val=161`, `shell-val=135`, `kernel-table=170`, `kernel-source=236`, `asar-source=12`, `skill=12` |

---

## 项目目录结构

```text
claude-desktop-zh/
├── Claude汉化.cmd                     # 唯一入口：一体化交互菜单（GBK/cp936 编码）
├── README.md
├── LICENSE
├── .gitattributes
├── .gitignore
├── docs/
│   └── screenshots/                   # README 效果展示截图（screenshot-01 ~ 05）
└── zh/
    ├── python/                        # 内置精简 Python 3.15 运行时（293 文件 / 约 15 MB，纯离线）
    ├── resources/
    │   ├── translations/
    │   │   └── zh-store.json          # ★ 统一词条仓库唯一真相源
    │   ├── custom-keys-zh.json        # 仓库构建的前端 key 增补表
    │   ├── shell-overlay-zh.json      # 仓库构建的 shell 覆盖表
    │   ├── dynamic-overlay-zh.json    # 仓库构建的 dynamic 覆盖表
    │   ├── custom-overlay-zh.json     # 值映射手工增补
    │   ├── frontend-zh-CN.json        # 基础前端词库（ldk-tokyo）
    │   ├── desktop-zh-CN.json         # 基础桌面词库（ldk-tokyo）
    │   └── dynamic-zh-CN.json         # 基础 dynamic 词库
    ├── scripts/
    │   ├── install-zh.ps1             # 安装主流程（Store 自签 / 原地补丁双模式）
    │   ├── uninstall-zh.ps1           # 卸载与还原流程
    │   ├── zhstore.py                 # 词条仓库读写与原子保存（脏检查）
    │   ├── translate-skills.py        # 运行时 skills-plugin 汉化与外部备份
    │   ├── translate-kernel.py        # Claude Code 内核字符串表补丁（8→16 位）
    │   ├── translate-kernel-source.py # Claude Code 内核源码等长字面量补丁
    │   ├── translate-asar-source.py   # app.asar 源码等长补丁（非 Store 模式）
    │   ├── apply-gateway-config.py    # 可选网关配置写入/还原
    │   ├── apply-onboarding-skip.py   # 跳过 CLI 初次确认
    │   ├── seed-store.py              # 词条迁移入库
    │   ├── write-state.py             # 原地模式自愈基线写入
    │   ├── zh_service.py              # 原地模式 Windows 常驻服务宿主
    │   ├── skills-watch.py            # 原地模式自愈循环
    │   └── zhpy.py                    # 内置 Python 相对路径定位器
    └── tools/
        ├── refresh_zh_package.ps1     # 离线镜像 → 槽位注入 → 自签安装全链路
        ├── create_zh_package.ps1      # AppxManifest 改写 + 自签 + 原生 AppLink 快捷方式
        ├── asar_slot_inject.js        # ASAR 等长/尾部重定位注入 + integrity 与 exe 同步
        ├── make_slot_manifest.js      # ion-dist.asar 注入清单与前端语言锁定
        ├── make_manifest_app.js       # app.asar 注入清单（shell/frame-shell/.skill/3P 路由）
        ├── build_zh_dict.js           # 合并仓库与基础词库生成目标词表
        ├── build_additions.py         # 由 zh-store.json 生成 resources 下三份构建产物
        ├── manual_extra.py / manual_fuzzy.py / shell_manual.py / audit_matched.json / shell_fe_ids.json
        ├── build_embedded_python.py / _probe_closure.py
        ├── asar_tool.js / asar_repack.js / asar_patch_wl.js
        ├── verify_state.py            # 23 项安装态 / 卸载态全量校验
        └── sync_check.py              # 仓库 ↔ 构建产物 ↔ 部署态四维一致性校验
```

---

## 开发者与核验命令

改动翻译词条推荐通过 `zhstore.py` 写入 [zh-store.json](zh/resources/translations/zh-store.json)，再重建并校验：

```powershell
# 查看词条仓库统计
python zh\scripts\zhstore.py --stats

# 从仓库重建构建产物
python zh\tools\build_additions.py

# 四维一致性校验（仓库 ↔ 产物 ↔ ASAR ↔ 可移植性）
python zh\tools\sync_check.py

# 23 项完整安装态核验
python zh\tools\verify_state.py installed
```

> **编码注意**：
> - `Claude汉化.cmd` 必须保持 **GBK（cp936）** 编码，切勿保存为 UTF-8。
> - `zh\` 下所有 `.ps1` 脚本必须保留 **UTF-8 with BOM**，以兼容 Windows PowerShell 5.1 解析中文字符。

---

## 常见问题

<details>
<summary><b>Q1. 为什么在 3P（gateway）模式下之前打开还是英文？</b></summary>

1. `app.asar` 主进程的 `/i18n/*` 路由原先调用 `net.fetch("file://...")`，无法读取 `.asar` 包内文件且前端默认静默回退；本项目已将其替换为支持 ASAR 的 `h.readFile` 直读。
2. 前端 `Pd()` 读取不到 `spa:locale` 时不会发送 `x-app-locale` 请求头，主进程会回退 `"en-US"`；现已双端锁定为槽位语言。
</details>

<details>
<summary><b>Q2. 为什么之前斜杠命令里的内置技能（docx/pdf/pptx 等）重启后变回英文？</b></summary>

Claude Desktop 每次启动会从 `app.asar/resources/bundled-skills/*.skill` 解压覆盖本地 `skills-plugin`。现已在重打包阶段直接替换这 7 个 `.skill` 压缩包内的 `SKILL.md`，重启后依然保持简体中文。
</details>

<details>
<summary><b>Q3. 安装报错提示需要管理员权限或找不到 Node.js？</b></summary>

请确认已安装 Node.js（命令行可执行 `node -v`），并**右键 `Claude汉化.cmd` 选择“以管理员身份运行”**。
</details>

<details>
<summary><b>Q4. Microsoft Store 里的 Claude 自动更新到新版后怎么办？</b></summary>

官方更新后桌面或开始菜单若出现新版入口，重新以管理员身份运行 `Claude汉化.cmd` 并输入 `1`，工具会自动抓取新版 Store 包重新打包自签。
</details>

---

## 免责声明与许可

- **内置运行时**：基于 CPython 3.15 与 `pywin32` 精简打包，各第三方组件遵循其各自上游协议（PSF-2.0 等）。
- **免责声明**：本项目为第三方本地化工具，**并非 Anthropic 官方产品**，不包含也不分发 Claude Desktop 本体文件。使用本工具修改本地应用前请自行妥善备份重要数据；选项 `3`（彻底卸载）将直接删除本地配置与缓存，操作前请仔细核对扫描清单。
- **开源许可**：本项目遵循 **MIT License**，详见根目录 [LICENSE](LICENSE)。
