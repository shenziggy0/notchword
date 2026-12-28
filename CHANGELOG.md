# 更新日志

本项目的所有显著变更都记录在此文件中。

格式依据 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [1.1.1] - 2026-12-28

本次仅更新 **macOS**。Windows 用户请继续使用 [v1.0.1](https://github.com/shenziggy0/notchword/releases/tag/v1.0.1)。

### 改进

- 优化短前缀英文搜索、单汉字中文搜词和同族词查询：新增内存核心词分桶、`dictionary.sqlite` 预计算 `zh_prefix_top8` 表及批量 `IN` 查询，显著降低高频查询耗时。
- 清理已废弃的商业化计划与死代码，同步架构文档与词库数据源说明，并补齐双端属性测试与免打包 Core 测试工作流（`core-tests.yml`）。

### 修复

- 修复 `forms` 2-hop 链（如 `begans → began → begin`）导致 21 个词丢失词素拆解的问题，词素查找支持有限多跳并防止成环。
- 修复 `DictionaryStore` 查询入口未做 NFC 归一化、`StarDictStore` 未闭合 `<script>`/`<style>` 标签正则二次回溯及 APFS 大小写扩展名 `.GZ`/`.DZ` 误判。
- 修复 `TextFilter.normalizeWord` 在尾随撇号（如 `Alice's'`）下不幂等的问题。
- 修复笔记本写入空词/空白/`\0` 会破坏后续备份导出、以及备份校验漏查 `lookups.id` / `reviews.word` / `examples` 主键唯一性的问题。
- 修复版本解析接受前导零（如 `01.02.03`）的问题，严格遵循 `x.y.z` 语义化版本格式。

### 下载与安装

- 支持 macOS 15 及以上的 Apple 芯片和 Intel Mac。下载 `Englishwords-1.1.1-universal.dmg` 或 `Englishwords-1.1.1-universal.pkg`，两者使用同一安装器，均附带 SHA-256 校验文件。
- 安装包采用临时签名，未经 Apple 公证。安装前请退出旧版，建议先备份笔记本。安装后首次启动会重置应用的隐私权限，请按需重新授权。
- 自有代码继续适用非商业使用许可，第三方组件和素材保留各自许可。

## [1.1.0] - 2026-12-22

本次仅更新 **macOS**。Windows 用户请继续使用 [v1.0.1](https://github.com/shenziggy0/notchword/releases/tag/v1.0.1)。

### 新增

- 按 `⌥⇧D` 打开「查词与翻译…」，输入 `look f` 可选择 `look forward to`。短语按启用顺序查询内置、StarDict 和系统词典，显示来源。未收录的短语可用 Apple 本地翻译生成词卡。
- 点击「文章」或粘贴多行、超过 300 字符的英文，可编辑原文并逐段对照翻译。文章只使用已安装的 Apple 语言包，支持取消、继续和重试失败段。替换文章前会提示，关闭窗口后不保留文章。
- 收藏和加入重点复习时保存当时的释义与来源。新版本可以恢复旧备份。旧客户端和 Windows 重新导出时可能丢失新增的释义字段，换机前请保留原始备份。

### 修复

- 单词和短语候选遵循词典优先级，保留拼写纠错和词形排序。调整顺序、启停或移除词典时会刷新候选，避免误提交旧选项。
- 修复数字、重音字母、撇号缩写和长组合字符的查询差异，以及缩写收藏与原词混淆的问题。
- 修复称谓、缩写、小数导致的原句截断，保留长文分片边界的连续数字和空白。
- 自动划词忽略含换行的选区，包括只在首尾出现换行的文本，避免进入普通翻译的联网降级流程。

### 下载与安装

- 支持 macOS 15 及以上的 Apple 芯片和 Intel Mac。下载 `Englishwords-1.1.0-universal.dmg` 或 `Englishwords-1.1.0-universal.pkg`，两者使用同一安装器，均附带 SHA-256 校验文件。
- 安装包采用临时签名，未经 Apple 公证。安装前请退出旧版，建议先备份笔记本。安装后首次启动会重置应用的隐私权限，请按需重新授权。
- 自有代码继续适用非商业使用许可，第三方组件和素材保留各自许可。

## [1.0.1] - 2026-12-20

### Added
- 新增项目根目录 `CHANGELOG.md`
- 推送 `v主.次.修订` 版本 tag 后自动触发双端打包，保留手动按 tag 补跑的入口

### Fixed
- 忽略运行/构建日志和常见本地临时产物，避免再次误提交
- Windows 客户端继续以 PerMonitorV2 启动，并消除 WinForms 分析器的 `WFAC010` 警告

### Changed
- 打包工作流若未从 tag 运行，或版本号无法解析为严格的 `x.y.z`，直接失败，不再回退到最近的 `v*` tag 继续构建
- 打包完成后将安装包上传到 Release 草稿。新建草稿时正文留空，由维护者在公开发布前补写。补跑时可更新已有草稿的同名附件，并保留已写的正文

## [1.0.0] - 2026-12-15

### 查词与学习

- macOS 和 Windows 共用 3,400 个离线短语，覆盖 13,386 种写法。直接查 `gave it up` 会归到 `give up`。从句中查词时可分别收藏单词和短语，支持系统语音点读、原句挖空复习。
- 再次查词时显示次数、上次时间和已收藏的原句。可加入重点或标记为已掌握。每组最多复习 3 项，根据「认识」「模糊」「忘记」安排下一次复习。
- 「AI 讲解」使用已配置的联网翻译服务。可先预览，再确认发送原文和目标词，查看语境词义、近义词辨析、句子结构和译文。服务商可能收费。

### 备份与安装

- Mac 笔记本的「数据」菜单和 Windows 的「备份与恢复」支持跨平台 JSON 备份。备份以明文保存收藏、原句、历史和复习进度，不含密钥。恢复前会显示条目数并在确认后备份原有非空数据。
- 升级旧笔记本前自动在数据目录保存旧格式 SQLite 副本。请先退出旧版本，新格式无法由旧版本直接打开。TXT 词书仍只导出单词。
- Mac 提供临时签名、未经公证的通用 PKG 和 DMG，需 macOS 15 及以上。安装后请按需重新授权。Windows x64 ZIP 未签名，内置 .NET 8，运行时许可和第三方声明在 `licenses` 目录。完整解压后运行 `Englishwords.Win.exe`。

## [0.9.1] - 2026-12-14

### 新增

- 在 macOS 和 Windows 的「笔记本 → 收藏」中点击「导出全部…」，即可将全部收藏保存为 UTF-8 的 `.txt` 文件。每行一个单词，忽略大小写去重，不含释义、例句和查词历史。搜索时也会导出全部收藏。
- 文件只保存在本机，可自行上传到不背单词的「自制词书」。实际收录以网站识别结果为准。

### 修复

- 在 Mac 上查 `caboclos` 等仅命中系统英文释义的词时，若目标语言为中文，应用会用已安装的 Apple 语言包补译，并在下方保留英文原文。已有中文释义时不再补译。缺少语言包或补译失败时仍显示英文，不会把系统词典释义发送给联网服务。

### 许可变更

- 自 v0.9.1 起，自有代码采用非商业使用许可，允许非商业学习、修改与二次开发。商用、出售或付费分发须事先取得书面许可。第三方代码、词库、字体、录音和其他素材保留各自许可，旧版本授权不变。

### 安装与升级

- macOS 15 及以上可下载通用版 PKG 或包含同一安装器的 DMG。安装包为临时签名，未经 Apple 公证。安装前请退出旧版，首次启动后按需重新授权。
- Windows x64 下载 ZIP 后解压运行，需要 .NET 8 Desktop Runtime（x64）。Windows 程序未签名。各安装包均附 SHA-256 校验文件。

## [0.9.0] - 2026-12-12

### 新增

- macOS 和 Windows 的离线词库扩充到 401,613 个英文词条。输入 `characterised` 可查到英式原形 `characterise`，输入 `finback` 或 `finbacks` 可查到「长须鲸」。
- 展开查词面板后，可以分别听到输入的词形和原形。点读 `read`、`lead` 等 19 个多读音词时，可以选择读法。
- 点读优先播放随包真人录音和已缓存的录音。缺少录音时，应用会尝试从 Wikimedia Commons 获取美式发音。断网、超时或找不到录音时，改用系统英语语音朗读。无需 API 密钥或付费订阅。

### 改进

- 保留原有的词形还原和常用词排序，补充 `glasses` 等词的独立释义。换词或关闭面板会停止此前的播放。
- 在「发音」设置中可以试听、关闭联网获取录音或清除缓存。联网点读默认开启，只在主动点读且本地缺少录音时请求当前单词，不发送上下文或查词历史。

### 安全更新

- Windows 随包的 SQLite 已升级到 3.54.0，修复 [CVE-2025-6965](https://github.com/advisories/GHSA-2m69-gcr7-jv3q)。

### 安装与升级

- macOS 15 及以上可下载 Universal DMG 或 PKG，支持 Apple Silicon 和 Intel。请先退出旧版。应用使用临时签名，未公证。
- Windows x64 请解压 ZIP 后运行 `Englishwords.Win.exe`，需要 .NET 8 Desktop Runtime（x64）。Windows 版本未签名。
- 三个安装包均提供 SHA-256 校验文件。可从应用菜单选择「检查更新…」打开发布页。使用系统朗读需要设备已安装英语声音。

## [0.8.0] - 2026-12-12

### 新增

- macOS 和 Windows 笔记本都可以按单词或来源搜索全部查词历史。每页显示 200 条，点击「加载更多」可查看更早的记录。

### 修复

- 同一秒内多次查词时，翻页不会重复显示已有记录。
- 单词详情会区分「词库暂时无法读取」和「词库暂无释义」。词库文件恢复后，点击「重试」即可重新读取。
- 复习优先使用已保存的例句。没有例句时用释义出题，跳过缺少有效提示的词。
- 近七天统计按本地日期汇总，正确处理夏令时切换日。

### 安装与升级

- macOS 提供 Universal DMG 和 PKG，适用于 Apple Silicon 和 Intel。安装前请退出旧版。应用使用临时签名，未公证。
- Windows x64 提供 ZIP，解压后运行 `Englishwords.Win.exe`，需要 .NET 8 Desktop Runtime（x64）。Windows 版本未签名。
- 三个安装包均附 SHA-256 校验文件。可从应用菜单选择「检查更新…」打开发布页。

## [0.7.1] - 2026-12-07

### 改进

- macOS 查词面板遇到本地翻译缺少语言包时，可以直接打开「翻译」设置。
- macOS 词根词缀默认显示为一行摘要，点击「查看同族词」可展开拆词明细和同族词列表。

### 安装与升级

- 本次提供 macOS Universal DMG 和 PKG，均附 SHA-256 校验文件。Windows 最新版本仍为 v0.7.0。

## [0.7.0] - 2026-12-05

### 新增

- macOS 和 Windows 的手动搜索支持英文前缀和常见拼写错误。候选适用于 1–32 个英文字母，带连字符或撇号的词仍可按原文查询。输入 `aplpe` 可用方向键选中 `apple`，直接回车查询原文。
- 两端共用 1,101 条离线美式真人录音。本次新增 189 条，覆盖内置词库词频前 1,000 词中的 964 个。

### 改进

- 重做双端搜索、词条详情、单词本、复习和设置。宽窗可同时看词表和详情，窄窗可从详情返回原列表。macOS 另更新了字幕与引导界面。
- 单词点读和设置试听使用同一个播放器。缺音、读法待区分或播放失败时，界面会显示对应提示。macOS 原合成音色和语速设置已从朗读页移除。

### 安装与升级

- macOS 15 及以上可下载 Universal DMG 或 PKG。Windows x64 用户解压 ZIP 后运行 `Englishwords.Win.exe`，需要 .NET 8 Desktop Runtime（x64）。
- v0.6.2 可通过菜单栏或托盘的「检查更新…」找到本次更新。macOS v0.6.1 和 Windows v0.6.0 的 GitHub 正式包需要手动下载。三个安装包均附同名 SHA-256 校验文件。

## [0.6.2] - 2026-12-03

### Added

- macOS 菜单栏和 Windows 托盘新增「检查更新…」。应用会在启动时及运行期间每隔 24 小时检查本平台的正式安装包，发现新版本后可打开对应发布页下载。

### Changed

- 调整查词面板、手动搜索、笔记本与设置窗口的明暗配色、文字层级和操作区。macOS 笔记本将搜索放在分类旁边，窄窗口可通过菜单选择设置分类。
- 两端手动搜索均可点击查询按钮或按回车提交，空白输入会禁用查询按钮。

### Fixed

- macOS 中文搜词的候选释义在浅色、深色和活动选区中更易辨认。焦点移到候选表后，输入框会撤下蓝色焦点环。
- Windows 笔记本为每个常查词提供包含单词和次数的读屏名称。离线演示页在淡出后收起面板，开启减少动态效果时立即收起。

### 安装与升级

- macOS 15 及以上可下载 Universal DMG 或 PKG。Windows x64 用户解压 ZIP 后运行 `Englishwords.Win.exe`，需要 .NET 8 Desktop Runtime（x64）。
- macOS v0.6.1 和 Windows v0.6.0 的 GitHub 正式包需手动下载本次更新。三种安装包均附同名 SHA-256 校验文件。

## [0.6.1] - 2026-11-30

本次发布 macOS Universal 版，支持 Apple 芯片和 Intel Mac，最低要求 macOS 15。

### Added

- 新增离线中文搜词。启用内置词库后，从「搜索单词…」输入“苹果”可找到 `apple`，输入“放弃”可从多个英文候选中选择。支持方向键、回车和鼠标选词，确认词条后记录一次查询历史。
- 随包加入 912 条美式英语真人录音，覆盖词频前 1,000 词中的 775 个。自动音色优先播放录音，其余词使用本机英语语音。用户选定的系统音色与语速继续生效。

### Changed

- 更新 README 的核心功能、许可与下载入口。Windows 用户可从 [v0.6.0 发布页](https://github.com/shenziggy0/notchword/releases/tag/v0.6.0) 获取对应 ZIP。
- macOS 安装包附项目 MIT 许可、ECDICT 许可原文及逐条录音来源。安装包比上一版增加约 8.1 MiB。

### 安装与验证

- 退出旧版后运行 PKG，或打开 DMG 并运行其中的 PKG。两种下载均附同名 SHA-256 校验文件。
- macOS 39 项测试通过，实测了离线中文搜词、键盘选词、语音切换和系统英语回退。

## [0.6.0] - 2026-11-29

### 手动搜索单词

- macOS 按 `⌥⇧D`，Windows 按 `Alt+Shift+D`，也可以从菜单栏或托盘打开「搜索单词…」。输入后回车查看释义，按 `Esc` 取消。
- 手动搜索沿用当前词典顺序。查词结果进入历史，跨日查询可进入近七天复习列表。原有选词查词仍用 `⌥D` 或 `Alt+D`。
- macOS 可以在「设置 → 取词」改绑搜索快捷键。默认组合被占用时，仍可从菜单打开搜索。

### 安装与验证

- **macOS（Apple 芯片和 Intel）**。退出旧版后运行 PKG，或打开 DMG 并运行里面的同一个 PKG。
- **Windows x64**。解压 ZIP 后运行 `Englishwords.Win.exe`，需要 .NET 8 Desktop Runtime（x64）。Windows 的托盘、全局快捷键和焦点恢复仍待桌面实机验收。
- 三种安装包均附带同名 SHA-256 校验文件。

## [0.5.2] - 2026-11-22

本次为双端（macOS + Windows）全量缺陷修复版本，同时修正共享词库与词素数据，并统一双端版本号为 0.5.2。

### Fixed
- 修复屈折还原错误：不再把 806 个常用词查成错词（如 `founded → find`、`roses → rise`、`wounds → wind`）
- 清洗词素数据：修正 440 条错误标签、合并 48 组重复语素、清理 34 条孤立语素，并重建 `wordparts.sqlite`
- macOS：普通鼠标拖拽不再误发 `⌘C`；收紧隐私拦截，避免在密码管理器等应用上悬停取词
- macOS：修复多屏框选、截屏时遮挡自身窗口等问题
- macOS：修复面板 Esc / 塌缩 / 字幕高度、词素折行，以及字幕、翻译、设置持久化与 Keychain 相关问题
- Windows：剪贴板降级取词与 `build.ps1` 自检真正生效
- Windows：修复 StarDict 导入、文本过滤、翻译与笔记本等问题

### Added
- macOS 新增 `.pkg` 安装包
- 打包工作流按 tag 版本将安装包挂到 GitHub Release（已有 Release 只覆盖同名附件）

### Changed
- 清理公开前敏感追踪文件、补充 LICENSE 并更新 README

> Windows 版仍需本机安装 **.NET 8 Desktop Runtime (x64)**；区域取词需启用英语（en-US）OCR 语言包。
> macOS 首次打开若提示无法验证开发者，可在「系统设置 → 隐私与安全性」中允许打开，并重新勾选「辅助功能」等授权。

## [0.1.1] - 2026-11-18

本次发布新增 Windows 10/11 客户端（MVP 预览版），并与 macOS 版共享同一套内置词库与词素拆解数据库。

### Added
- Windows 无焦点双形态面板：支持「顶部可避让模拟刘海」（窗口最大化且鼠标移入顶栏时自动穿透避让，不遮挡浏览器标签页）与「鼠标旁轻量悬浮窗」自由切换
- Windows 多入口取词：支持全局热键（`Alt+D` 查词、`Alt+T` 翻译、`Alt+R` 区域 OCR 截图取词）与鼠标拖选划词（优先 `UIAutomation` 读取，失败时安全降级剪贴板并在 150ms 内还原，自动跳过终端与密码管理器）
- Windows 多源查词与词素拆解：复用内置词库（43,329 词条 / 29,520 屈折形式）与词根词缀库（4,626 语素 / 7,757 拆分词，考纲词 100% 覆盖），支持三色词素展示与 StarDict（`.ifo/.idx(.gz)/.dict(.dz)`）导入排序
- Windows 联网翻译与笔记本：支持 OpenAI 兼容 / Anthropic 等 9 种翻译预设（API 密钥经 Windows DPAPI 加密保存），内置查词历史、收藏与近 7 天统计

### Changed
- macOS 维持 15+ Universal（`arm64` + `x86_64`）构建，同步 `v0.1.0` 以来的词素终审资源与取词稳定性修复

> Windows 版首次打包发布，需本机已安装 **.NET 8 Desktop Runtime (x64)**；区域取词需系统已启用英语（en-US）OCR 语言包。暂不包含鼠标悬停取词与视频双语字幕，后续版本逐步补齐。
> macOS 首次打开若提示无法验证开发者，可在「系统设置 → 隐私与安全性」中允许打开，并在「辅助功能 / 设备控制和数据访问」中重新勾选授权。

## [0.1.0] - 2026-11-18

macOS 应用首次发布。

### Added
- macOS「刘海查词 + 翻译」：菜单栏常驻、全局热键（`⌥D` 查词、`⌥T` 直接翻译）、悬停/划词取词、刘海面板
- 内置词库查词与屈折还原，词根词缀拆解，未命中时回落系统词典；Apple 本地翻译优先，可选联网降级
- M5.5 及后续能力：标识迁移、热键、词素、区域取词（默认 `⌥R`），以及字幕查询、笔记本、StarDict 导入、设置与引导
- GitHub Actions 手动打包工作流与安装说明

### Fixed
- 取词链路：`⌥T` 跳过词典直接翻译、选区复制兜底、取词诊断与日志
- 修复取词、翻译取消与密钥保存缺陷
- 修正自动化权限状态码类型，消除 `AXPicker.describe` 中 bounds 命名歧义

[Unreleased]: https://github.com/shenziggy0/notchword/compare/v1.1.1...HEAD
[1.1.1]: https://github.com/shenziggy0/notchword/compare/v1.1.0...v1.1.1
[1.1.0]: https://github.com/shenziggy0/notchword/compare/v1.0.1...v1.1.0
[1.0.1]: https://github.com/shenziggy0/notchword/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/shenziggy0/notchword/compare/v0.9.1...v1.0.0
[0.9.1]: https://github.com/shenziggy0/notchword/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/shenziggy0/notchword/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/shenziggy0/notchword/compare/v0.7.1...v0.8.0
[0.7.1]: https://github.com/shenziggy0/notchword/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/shenziggy0/notchword/compare/v0.6.2...v0.7.0
[0.6.2]: https://github.com/shenziggy0/notchword/compare/v0.6.1...v0.6.2
[0.6.1]: https://github.com/shenziggy0/notchword/compare/v0.6.0...v0.6.1
[0.6.0]: https://github.com/shenziggy0/notchword/compare/v0.5.6...v0.6.0
[0.5.2]: https://github.com/shenziggy0/notchword/compare/v0.1.1...v0.5.2
[0.1.1]: https://github.com/shenziggy0/notchword/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/shenziggy0/notchword/releases/tag/v0.1.0
