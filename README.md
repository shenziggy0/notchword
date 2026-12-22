<p align="center">
  <img src="docs/images/logo.png" width="96" alt="Englishwords Logo">
</p>

# Englishwords

**一款 macOS 刘海查词与翻译工具，也提供 Windows 版本。** 鼠标悬停、划词或快捷键即可查询单词；词根词缀拆解、上下文翻译和字幕查询帮助你在阅读与观看内容时理解英语。

<p align="center">
  <a href="https://github.com/shenziggy0/notchword/releases/latest">下载最新版</a>
  ·
  <a href="https://github.com/shenziggy0/notchword/issues">反馈问题</a>
  ·
  <a href="docs/ARCHITECTURE.md">架构说明</a>
</p>

项目参照 Dipword 0.8.3 的产品交互形态独立实现，**没有复用其代码或素材**。内置词典使用 ECDICT（MIT）；词根词缀数据由本项目整理（CC BY-SA 4.0）。

## 核心功能

| 能力 | 说明 |
| --- | --- |
| 刘海 / 桌面查词 | macOS 刘海面板；Windows 提供对应桌面查词体验 |
| 自动取词 | 鼠标悬停、拖选后查询；也可通过快捷键主动查词或翻译 |
| 词典查询 | 内置 401,613 个 ECDICT 英文词条，支持词形还原、StarDict 导入和词典排序 |
| 中文搜词（macOS） | 启用内置词库，在「查词与翻译…」输入中文释义并回车，再选择英文词条 |
| 短语查词 | 3,400 个常用短语，覆盖 13,386 种写法，可按原形收藏、用系统语音点读 |
| AI 讲解 | 先预览原文，确认后用已配置的联网翻译服务讲解词义、近义词差别和句子结构 |
| 词根词缀 | 拆解词素、展示词源，帮助理解单词构成 |
| 翻译 | macOS 优先使用 Apple 本地翻译；可选配置联网翻译服务 |
| 字幕与区域取词 | 字幕查询、上下句导航、双语显示；支持屏幕区域 OCR |
| 笔记本 | 收藏、原句复习、查词历史与统计、导出 TXT 词书、跨平台 JSON 备份和恢复 |

macOS 和 Windows 均使用同一份离线单词库。输入 `appl` 或 `aplpe` 可用方向键选择 `apple`，直接回车仍按原文查询。展开的查词面板提供输入词形和原形各自的点读按钮，`read` 等多读音词可以选择读法。

点读优先播放随包真人录音及有效缓存，再按需从 Wikimedia Commons 获取免费的美式英语录音。遇到缺音、解码失败、断网或约两秒联网超时，系统英语语音会接续播放。发音设置提供试听、关闭联网和清缓存。若系统没有可用英语语音，请在 macOS「系统设置 → 辅助功能 → 朗读内容」或 Windows「设置 → 时间和语言 → 语音」中安装英语语音。录音旁的「署名与许可」打开对应的 Commons 文件页。源文件的许可按文件页标示。[第三方来源与许可](macos-starter/Sources/Englishwords/Resources/THIRD-PARTY-NOTICES.md)

macOS 的翻译目标为中文时，如果系统词典只提供英文释义，查词面板会用已安装的 Apple 语言包补充中文，并保留英文原文。补译失败时仍显示原文，系统词典释义不会发送给联网翻译服务。

## Mac 上查短语和文章

- 按 `⌥⇧D` 打开「查词与翻译…」。输入 `look f` 后可用方向键选中 `look forward to`。回车默认查询原文。短语按已启用词典顺序查找，内置和 StarDict 支持前缀候选，系统词典补充完整词头。未命中的短语可使用 Apple 本地翻译，词卡会说明来源。带句末标点或明显主谓结构的未命中文本仍按句子处理。
- 搜索期间调整顺序、启停或增删词典，旧候选会清空并自动刷新。出现词典变更提示时，请重新选择候选，或编辑输入后再按回车查询原文，避免误将旧选项送去翻译。
- 点击「文章」或菜单栏「文章翻译…」可输入多段原文。向小搜索框粘贴多行或超过 300 字符的内容，会转入可编辑的文章窗口。点击「翻译全文」或按 `⌘↩` 开始。主动查询多行或超过 300 字符的英文选区可直接打开对照结果。自动划词和悬停会忽略这类文本，短于 300 字符的多行选区也一样。
- 文章仅使用已安装的 Apple 本地语言包。可以取消、继续、重试失败段或返回编辑。打开不同的文章时，选择「保留当前文章」可放弃本次替换。关闭窗口会丢弃当前文章，不保存到笔记本。
- Mac 新收藏与重点复习会保留当时的释义及来源。已有原句的复习卡优先显示原句。JSON 备份中新增可选的 `definitions` 字段，旧备份仍可恢复。旧客户端和 Windows 重新导出时可能丢失该字段。

## 用自己读过的句子复习

1. 在 Mac「查词与翻译…」或 Windows「搜索单词…」输入 `ran out of`，会查到 `run out of` 的中文释义。也可在 `I ran out of money.` 中查 `ran`。若原应用提供了句子和所选位置，面板会优先显示覆盖该位置的最长短语。无法取得原句时可直接选中整段短语。翻译快捷键仍按原文翻译。
2. 单词和短语可以分别收藏。在句中查单词且能获取上下文时，点「连同原句收藏」可保存整段短语及原句，复习时会挖空实际出现的词形。直接输入或选中整段短语时只显示短语词卡。短语点读只用系统英语语音。支持的变形和收录范围见[短语数据说明](macos-starter/data/SOURCES.md)。
3. 再查同一个词时可以看到查询次数、上次查询时间和最近主动收藏的原句。点「加入重点复习」即可参加下一组复习。点「已掌握」可暂停排程，再次加入重点即可恢复。
4. 在「笔记本 → 复习 3 个词」显示答案后选择反馈。选择「忘记」后 10 分钟再复习，「模糊」后次日再复习，连续选择「认识」依次间隔 3、7、14、30 天。每组优先选择到期的重点词和其他到期词，再从近七天跨日主动查过的词和新收藏的短语中补足。

### AI 讲解

在 Mac 的「设置 → 翻译」或 Windows 的「设置 → 翻译服务」开启联网翻译并配置模型和密钥。查词面板点「AI 讲解」可先预览，再点「发送并讲解」才会把本次原文和目标词交给配置的服务。讲解会单独请求模型，费用取决于服务商。没有原句时只讲常见词义和搭配。讲解结果不会写入笔记本，换词或关闭面板会取消等待，已发出的请求仍可能计费。

### 备份、换机和升级

在笔记本的「数据」（Mac）或「备份与恢复」（Windows）菜单中选择「备份笔记本…」。JSON 文件可在另一端恢复，包含收藏、原句、历史和复习进度，**明文保存**，最大 64 MiB，不含 API 密钥或应用设置。恢复会先显示条目数。确认后会自动备份当前非空笔记本，再整体替换，不合并。校验失败不会替换原数据。

升级前请先退出旧版。首次打开旧格式笔记本时，应用在原数据库旁保存 `user.before-v1-*.sqlite`，再升级数据库。新版数据库无法由旧版直接读取。Mac 数据目录为 `~/Library/Application Support/Englishwords/`，Windows 为 `%LOCALAPPDATA%\Englishwords\`。

## 把收藏导入不背单词

1. Mac 打开「笔记本 → 数据 → 导出收藏词书（TXT）…」，Windows 打开「笔记本 → 收藏 → 导出全部…」，选择保存位置。默认文件名为 Englishwords-收藏.txt。
2. 在电脑上登录[不背单词官网](https://www.bbdc.cn/)，进入「自制词书」，上传该文件，核对识别结果后创建词书。

导出范围是全部收藏，不受搜索条件影响。文件使用 UTF-8 编码，按收藏列表顺序每行写一个英文单词，忽略大小写去重，跳过短语、空行和非单词条目。文件不含释义、例句或查词历史。导出只在本机完成，实际收录的单词以不背单词的识别结果为准。

## 快捷键

| 操作 | macOS | Windows |
| --- | --- | --- |
| 查词 | `⌥D` | `Alt+D` |
| 翻译选中内容 | `⌥T` | `Alt+T` |
| 手动搜索单词 | `⌥⇧D` | `Alt+Shift+D` |
| 区域取词 | `⌥R` | 以应用设置为准 |

快捷键可在应用设置中调整。若某个应用不向 Accessibility 暴露选中文字，可使用主动快捷键走剪贴板兜底。

## 下载安装

前往 [GitHub Releases](https://github.com/shenziggy0/notchword/releases/latest) 获取最新安装包。

| 平台 | 安装包 | 备注 |
| --- | --- | --- |
| macOS（Apple Silicon / Intel） | Universal DMG 或 PKG | 安装前退出旧版；安装后首次启动可能需要重新授权 |
| Windows x64 | [v1.0.1 发布页 ZIP](https://github.com/shenziggy0/notchword/releases/tag/v1.0.1) | 解压后运行 `Englishwords.Win.exe`。已内置 .NET 8 运行时 |

安装包附带 SHA-256 校验文件。macOS 需要 **macOS 15+** 和 Xcode Command Line Tools 才能从源码构建；Windows 构建使用 .NET 8。

使用此前的 GitHub 正式版（macOS v0.6.1、Windows v0.6.0）时，请从发布页手动下载新版本。从 v0.6.2 起，普通安装包会在启动时、以及持续运行期间每隔 24 小时检查一次 GitHub Releases。打开 Mac 菜单栏或 Windows 托盘菜单，即可看到本平台可用的新版本，也可以点「检查更新…」立即查询。选择打开发布页后，下载对应安装包即可升级。已配置 Sparkle 的 Mac 构建使用 Sparkle 更新窗口。

## 取词安全策略

被动悬停和划词只通过 macOS Accessibility **只读**读取选区，不会在任意鼠标拖拽时注入模拟 `⌘C`。

部分 Electron、画布或其他不暴露选区的应用无法通过 Accessibility 读取文本。此时可使用 `⌥D` / `⌥T` 主动取词：应用会先备份剪贴板，再执行模拟复制，并在读取后还原剪贴板内容。

## 隐私与权限

- 悬停、划词和区域取词需要相应的辅助功能或屏幕录制权限。
- Apple 本地翻译需要系统语言包；联网翻译默认关闭，只有启用并配置服务后才会发送待翻译文本。
- Mac 将翻译服务密钥存入系统钥匙串，Windows 通过 DPAPI 按当前用户加密保存。备份不含密钥。
- 联网点读仅在主动点击发音后向 Wikimedia Commons 发送当前单词。该开关独立于联网翻译，默认开启。关闭后仍可播放随包录音、缓存和系统语音。应用只缓存录音文件，文件名是单词的散列值。
- 诊断日志记录来源和降级原因，不记录查询正文、翻译请求内容或密钥。
- Windows 版本的托盘、全局快捷键和焦点恢复仍需更多实机验收。

详细排查方式见项目内的设置与诊断功能，以及 [架构文档](docs/ARCHITECTURE.md)。

## 从源码构建

### macOS

需要 macOS 15+ 和 Xcode Command Line Tools：

```bash
cd macos-starter
./build.sh
open build/Englishwords.app
```

开发运行：

```bash
swift build --disable-sandbox
"$(swift build --disable-sandbox --show-bin-path)/Englishwords"
```

### Windows

需要 .NET 8 SDK：

```powershell
cd windows-starter
.\build.ps1 -SelfContained
```

脚本会运行单元测试、发布 win-x64、执行随包词库自检并生成 ZIP。去掉 `-SelfContained` 可生成依赖系统 .NET 8 Desktop Runtime 的精简包。

### 测试

macOS 核心逻辑：

```bash
cd macos-starter
./test.sh
```

已安装英译中文语言包的 Mac 可单独运行真实本地翻译回归（覆盖短语和 299、300、301、346、1,026 字符的文章）。

```bash
cd macos-starter
EW_TEST_LOCAL_TRANSLATION=1 ./test.sh --filter LocalTranslationTests
```

词素数据构建与检查：

```bash
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s scripts/tests -v
```

## 数据与许可

| 内容 | 来源 | 许可 |
| --- | --- | --- |
| 自有代码（自 v0.9.1 起） | 本项目 | [非商业使用许可](LICENSE) |
| 内置英语词典 | ECDICT | MIT |
| 词根词缀整理数据 | 本项目整理 | CC BY-SA 4.0 |
| 美式英语单词发音 | Wikimedia Commons、Lingua Libre | 按录音署名，见第三方声明 |

自 v0.9.1 起，自有代码允许非商业学习、修改和二次开发。商用、出售或付费分发须事先取得版权所有者的书面许可。旧版本按各自标签所附许可使用。

完整第三方组件与数据来源见 [THIRD-PARTY-NOTICES.md](macos-starter/Sources/Englishwords/Resources/THIRD-PARTY-NOTICES.md)。Dipword 为专有软件，其代码、图标和 UI 素材均未用于本项目。
