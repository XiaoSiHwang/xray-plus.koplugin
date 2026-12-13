# X-Ray Plus Plugin for KOReader (LLM-Wiki Edition)

![Platform](https://img.shields.io/badge/platform-KOReader-green.svg)
![License](https://img.shields.io/badge/license-MIT-yellow.svg)
![Status](https://img.shields.io/badge/status-active-brightgreen.svg)

为 KOReader 提供类 Kindle X-Ray 阅读辅助体验，并参考 [Karpathy LLM-Wiki](https://github.com/Astro-Han/karpathy-llm-wiki) 知识库范式彻底重构了 AI 分析引擎：**先将书籍自适应语义切块并沉淀为本地 Markdown 知识库（`.sdr/xray_wiki/`），再让 AI 通过本地 Tool-Calling 工具主动检索阅读 Wiki，深度综合分析角色、历史人物、剧情弧、时间线、地点与术语表**，最终发布到 X-Ray 缓存供离线阅读使用。

> 本项目基于 [ultimatejimmy/koreader-xray-plugin](https://github.com/ultimatejimmy/koreader-xray-plugin) 深度重构，已移除旧版采样与扁平逐章列表分析管线，统一为纯 **Wiki-First 两阶段架构**。

---

## 核心特性

### 1. 纯 Wiki-First 两阶段分析引擎（Karpathy LLM-Wiki）

```
书籍正文 (EPUB/PDF/...)
   │
   ▼  xray_wiki_chunker.lua（自适应语义切块，CJK 字节换算，尊重 TOC 与合集边界）
切块队列 (raw/chunks_manifest.json 仅保存轻量指针与断点状态)
   │
   ▼  Stage 1：构建 LLM-Wiki（波次并发，默认 3 路，严格按章序落盘）
本地 Markdown 知识库 (<book>.sdr/xray_wiki/)
   ├── index.md / log.md
   ├── wiki/characters/*.md
   ├── wiki/historical_figures/*.md
   ├── wiki/locations/*.md
   ├── wiki/terms/*.md
   ├── wiki/plot/arcs.md
   ├── wiki/timeline.md
   └── wiki/chunks/chunk_NNN.md
   │
   ▼  Stage 2：Tool-Calling 自主读取 Wiki 深度分析（不重新喂原始正文）
      AI 主动调用 list_wiki_index / read_wiki_pages / search_wiki / read_chunk_notes / read_raw_events
   │
   ▼  xray_wiki_compiler.lua（去重合并、保护用户手动编辑、保留防剧透门控与演进状态）
X-Ray 离线缓存 (<book>.sdr/xray_cache.lua) ──► 划词查询 / 脚注下划线 / 人物关系 / 时间线
```

- **Stage 1（构建 Wiki）**：按章节与自然段无损语义切块（自动识别中文/CJK 字符密度，默认逻辑目标 `16,000` 字符，大幅减少无效碎片请求），结合已有 `index.md` 与当前块命中的相关词条页，将新事实、演进状态、别名解锁位置与原始事件沉淀为结构化 Markdown 页面。**此阶段只写 `.sdr/xray_wiki/`，不污染最终 X-Ray 展示缓存。**
- **Stage 2（Tool-Calling 从 Wiki 分析）**：分析阶段不再读取全书原始正文，而是向 AI 暴露 5 个本地只读 Wiki 工具（兼容 OpenAI / DeepSeek / OpenRouter、Anthropic Claude、Google Gemini 原生 Function Calling，并对不支持原生 `tools` 的中转网关自动降级为纯 JSON 工具调用协议）。AI 自主按需翻阅目录与详情页，最多进行 8 轮工具调用，跨章节合并同名异称、消解矛盾、生成详实的人物弧光、剧情弧、时间线、地点与术语档案。
- **随时基于现有 Wiki 重新分析**：无需重新扫描书籍正文，可在 `X-Ray → 设置 → LLM-Wiki 知识库` 中直接点击**“从当前 Wiki 重新分析 X-Ray”**重跑 Stage 2。

### 2. 多章节波次并发与自定义并行数

- **默认 3 路并发，支持自定义 `1–16`**：在 `X-Ray → 设置 → LLM-Wiki 知识库 → 多章节并行分析数` 中可一键切换 `1 / 2 / 3 (默认) / 4 / 6 / 8`，或点击 **`自定义…`** 输入任意 `1–16` 整数。
- **顺序落盘保障**：每波并发发出多个切块请求，返回后严格按 `chunk.index` 升序写入 `.sdr/xray_wiki/`，确保剧情演进与防剧透页码门控不错乱。
- **Stage 2 双批并行**：长篇书籍触发分批分析（`characters_plot` + `world_timeline`）且并发数 `>= 2` 时，两批各自携带独立 `WikiTools` 执行器并行执行。
- **自适应限流退避与低内存保护**：
  - 遇到 HTTP `429` / `503` 或限流错误时自动将并发数减半（最低 `1`）并将失败块放回队头重试；
  - 检测到低内存设备（如 Kindle Paperwhite 1，256MB RAM）内存吃紧时自动降级为单路串行，且每块构造完 Prompt 后立即释放原文内存。

### 3. 本地 Wiki Tool-Calling 工具集

位于 [xray_wiki_tools.lua](xray.koplugin/xray_wiki_tools.lua)，所有工具均强制执行**防剧透页码上限（`max_page`）**与**合集故事边界（`story_id`）**隔离：

| 工具名 | 作用 |
| :--- | :--- |
| `list_wiki_index` | 列出 Wiki 实体目录索引，可按类别筛选（人物/历史人物/地点/术语/全部） |
| `read_wiki_pages` | 批量读取指定实体的完整 Wiki Markdown 页面（含防剧透裁剪后的历史事实与别名） |
| `search_wiki` | 按关键词全文检索 Wiki 词条、切块摘要与原始事件 |
| `read_chunk_notes` | 按切块区间阅读章节级剧情摘要，用于提炼多章连贯的剧情弧（Plot Arcs） |
| `read_raw_events` | 按页码区间读取原始事件日志，用于构建精准排序的时间线（Timeline） |

### 4. 防剧透、划词查询与阅读体验

- **严格防剧透（Horizon Spoiler Protection）**：在“防剧透”模式下，实体可见性、秘密别名、演化状态、Wiki 工具检索及单字划词均严格受限于当前阅读页码。
- **划词优先本地 Wiki 秒查**：划词点击 X-Ray 时优先检索本地 `.sdr/xray_wiki/`，零延迟、零 Token 消耗；未命中再按需调用 AI 单词查询。
- **完整 X-Ray 阅读能力**：支持人物/历史人物/地点/术语/剧情弧/时间线浏览、实体与单位下划线脚注弹窗、全文提及检索跳转、重复实体合并、手动编辑与删除保护、多卷系列上下文联动、合集（Anthology）故事隔离。
- **流式传输与静态前缀缓存**：Stage 1 / Stage 2 拆分静态系统指令（`system_prompt`）以提升服务端 Prompt Prefix Cache 命中率，并对自定义中转默认开启 SSE 流式接收，有效规避 502/504 网关超时。
- **多模型与多语言**：支持 Google Gemini、OpenAI、DeepSeek、Anthropic Claude 及双路自定义兼容接口（`custom1`/`custom2`，如 OpenRouter/本地路由网关）；支持 20 种界面语言与手机/PC 扫码免输入配置 API Key。

---

## 模块架构

插件严格遵循按领域拆分的模块化架构（参见 `.agents/rules/architecture.md`）：

| 模块 (`xray.koplugin/`) | 职责说明 |
| :--- | :--- |
| `xray_wiki_chunker.lua` | 自适应语义切块器：按 TOC 章节/自然段/句末无损切分，CJK 字节估算，尊重合集边界与无目录页窗兜底 |
| `xray_wiki_store.lua` | Karpathy 侧车存储层：管理 `<book>.sdr/xray_wiki/` Markdown 文件、`wiki_state.json`、`chunks_manifest.json`、`index.md`、`log.md` |
| `xray_wiki_compiler.lua` | 两阶段编译器：Stage 1 上下文挑选与增量落盘、Stage 2 分析分批与归并、保护用户手动编辑/删除记录、发布至 `xray_cache.lua`、本地划词检索 |
| `xray_wiki_tools.lua` | 本地只读 Wiki 工具执行器与 OpenAI / Anthropic / Gemini 三协议原生 Tool Schema 生成器 |
| `xray_wiki_engine.lua` | 纯 Wiki-First 两阶段编排引擎：多路波次并发调度、顺序落盘、429 降并发重试、Conductor 槽位协作与生命周期取消清理 |
| `xray_wiki_ui.lua` | LLM-Wiki 设置菜单（并行分析数选择/自定义、次级模型构建开关、手动重跑 Stage 2、Wiki 状态与 `index.md`/`log.md` 预览、一键重置） |
| `xray_aihelper.lua` | 多厂商 HTTP/SSE 客户端、多路并发异步子进程池（`_concurrent_children`）、子进程内多轮 Tool-Calling 调度循环与两阶段 Prompt 构造 |
| `xray_fetch.lua` | X-Ray 获取入口适配层（全部主扫描与预生成均路由至 `runWikiPipeline`），保留单字即时查询、作者信息与系列上下文 |
| `main.lua` / `xray_ui.lua` / `xray_menu_builder.lua` | 插件生命周期钩子、详情页与主菜单装配 |

### 书籍侧车目录结构

每本书的 LLM-Wiki 独立存储在同目录的 `.sdr` 侧车文件夹下，**不复制整书原文**，支持断点续传与外部 Markdown 工具直接查看：

```text
<BookName>.sdr/
├── xray_cache.lua                 # Stage 2 发布的最终 X-Ray 离线缓存
└── xray_wiki/
    ├── raw/
    │   └── chunks_manifest.json   # 切块页码边界指针与已完成状态（断点续传）
    ├── wiki_state.json            # 结构化 Wiki 状态（严格分离 Stage 1 notes 与 Stage 2 analyzed）
    ├── index.md                   # 全书实体与结构总索引
    ├── log.md                     # 构建与分析操作日志
    └── wiki/
        ├── characters/*.md        # 人物档案与时间演化事实
        ├── historical_figures/*.md
        ├── locations/*.md
        ├── terms/*.md
        ├── plot/arcs.md           # 剧情弧总览
        ├── timeline.md            # 全书时间线
        └── chunks/chunk_NNN.md    # 各切块剧情摘要
```

---

## 安装与使用

### 安装插件

1. 将本仓库中的 `xray.koplugin/` 目录复制到 KOReader 的插件目录：
   - 设备 / 模拟器：`<KOReader>/plugins/xray-plus.koplugin/`（或 `xray.koplugin/`）
2. 重启 KOReader，打开任意电子书，点击顶部菜单 **`工具 → X-Ray`**。

### 快速开始

1. **配置 AI 提供商**：在 `X-Ray → 设置 → API 密钥与模型` 中配置 Gemini / OpenAI / DeepSeek / Claude / Custom API（支持手机/PC 扫码配置）。
2. **调整 Wiki 并发与模型（可选）**：进入 `X-Ray → 设置 → LLM-Wiki 知识库`：
   - **多章节并行分析数**：默认 `3`，可按 API 速率与设备性能选择 `1 / 2 / 3 / 4 / 6 / 8` 或自定义 `1–16`；
   - **使用次级模型构建 Wiki 切块**：可将 Stage 1 切块构建交由更便宜快速的次级模型，Stage 2 综合分析仍使用主力模型。
3. **运行分析**：
   - 点击 **`获取 X-Ray 数据`**（默认按防剧透模式构建并分析至当前阅读进度）；
   - 或点击 **`预生成整本书`**（后台断点续传构建全书 Wiki 并周期性触发 Stage 2 分析）。
4. **查看与重分析**：在 `LLM-Wiki 知识库` 菜单中可随时预览 `index.md` / `log.md`，或点击 **`从当前 Wiki 重新分析 X-Ray`**（仅重跑 Stage 2，不重读原文）。

---

## 开发与测试

本仓库内置 LuaJIT 单元测试、架构契约测试与 20 语言翻译同步校验：

```bash
# 运行核心单元测试与架构契约测试（需指定含 dkjson/json 的 LUA_PATH）
LUA_PATH="/path/to/koreader/common/?.lua;;" luajit tools/spec_runner.lua spec/xray_wiki_spec.lua
LUA_PATH="/path/to/koreader/common/?.lua;;" luajit tools/spec_runner.lua spec/xray_aihelper_spec.lua
LUA_PATH="/path/to/koreader/common/?.lua;;" luajit tools/spec_runner.lua spec/xray_fetch_spec.lua
LUA_PATH="/path/to/koreader/common/?.lua;;" luajit tools/spec_runner.lua spec/xray_ui_spec.lua
LUA_PATH="/path/to/koreader/common/?.lua;;" luajit tools/spec_runner.lua spec/xray_architecture_contract_spec.lua

# 校验全部 20 种语言 .po 文件同步与占位符一致性
python3 tools/check_translations.py
```

---

## 致谢与上游文档

- 上游原项目：[ultimatejimmy/koreader-xray-plugin](https://github.com/ultimatejimmy/koreader-xray-plugin)（更多通用功能详见 [GitHub Wiki](https://github.com/ultimatejimmy/koreader-xray-plugin/wiki) 与 [外部数据格式说明](docs/EXTERNAL_DATA_FORMAT.md)）
- 知识库架构灵感：[karpathy-llm-wiki](https://github.com/Astro-Han/karpathy-llm-wiki)
