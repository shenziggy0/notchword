# 数据源与重建步骤

随包的两个 SQLite 全部可从固定版本的公开输入重建。生成脚本失败时非零退出，且不覆盖已有文件。

## 1. 输入版本

| 文件 | 来源 | 版本 / 校验 |
|---|---|---|
| `ecdict.csv` | <https://github.com/skywind3000/ECDICT> | 2026-11-03 获取，SHA-256 `d1ecbdf9ee2b920afb6f430ca6b6bb9f559588cf0dff86e04bd255f9390843cc` |
| `phrases.tsv` | 同一版 ECDICT（MIT）及项目整理 | 3,400 条，逐行记录来源与允许的词形变化 |
| `morphemes.tsv` | 本项目整理 | 见文件本身；许可 CC BY-SA 4.0 |
| `wordparts.tsv` | 本项目整理 | 见文件本身；许可 CC BY-SA 4.0 |

`ecdict.csv` 体积约 63 MB，不进入仓库，放在 `scripts/.cache/`（已 gitignore）。

### 离线短语

`phrases.tsv` 是随仓库维护的构建输入。ECDICT 的多词条目没有可用的短语频次。筛选时参考各组成单词的词频和考试标签，优先常见动词搭配、介词短语、连词和日常表达，排除带专业领域标签的释义。该清单没有按短语出现频次排名，也未逐条人工审校。

- `source=ECDICT` 共 3,068 条，取自上述 CSV。取首行中文释义，统一分隔符和省略号，最多保留前三项。许可原文见 [第三方数据与许可](../Sources/Englishwords/Resources/THIRD-PARTY-NOTICES.md)。
- `source=project` 共 332 条，包含原有短语、项目新增搭配及重写的释义。词形仍取自 ECDICT 的 `exchange` 字段，另补 `be` 和 `get` 未列全的词形。
- `mode=fixed` 只接受原文。`verb` 展开首词的动词形式，`split` 另允许在动词后插入指定代词，如 `gave it up`。`{person}` 是必填人称槽，规范写法为 `someone`，不接受任意单词。
- `plural` 展开末尾名词复数，如 `credit cards`。`article` 同时处理首词动词变形和去掉不定冠词后的复数，如 `made decisions` 归入 `make a decision`。

两端只读同一个 SQLite。当前 `phrase_forms` 包含原形在内共有 13,386 条拼写，按完整短语主键检索。每次只查覆盖选区的二至六词窗口，优先较长的窗口。直接查询必须完整匹配输入。

## 2. 重建

```bash
cd macos-starter

# 主词库（ECDICT，MIT）
curl -L -o scripts/.cache/ecdict.csv \
  https://raw.githubusercontent.com/skywind3000/ECDICT/master/ecdict.csv
python3 scripts/build_dictionary.py \
  --input scripts/.cache/ecdict.csv \
  --output Sources/Englishwords/Resources/dictionary.sqlite

# 词根词缀
python3 scripts/build_wordparts.py \
  --morphemes data/morphemes.tsv \
  --words data/wordparts.tsv \
  --coverage-db Sources/Englishwords/Resources/dictionary.sqlite \
  --simplex data/simplex.txt \
  --extra data/wordlist-extra.txt \
  --output Sources/Englishwords/Resources/wordparts.sqlite
```

`--coverage-db`、`--simplex`、`--extra` 缺一不可：没有它们脚本不会校验 11,444 目标词的覆盖，也不会写入 `coverage_target` / `simplex_count`。

## 3. 校验点

`build_dictionary.py`

- 收录有中文释义且拼写合规的单个英文词。保留旧词头和屈折默认映射，并优先展示常用词候选。
- 词头小写去重，重复时优先带标签、词频靠前的条目
- `PRAGMA integrity_check` 必须为 `ok`
- `forms.lemma` 必须全部能回到 `words`。独立义项和原形只解析一层，旧默认映射下另行显示新增独立义项。
- 原数据未提供屈折时，仅对词库中可数证据明确、没有其他精确匹配的名词补充常规复数。
- 压实后数据库必须小于 GitHub 单文件 100 MiB 的限制。
- `zh_glosses` 的中文义项从现有译文生成，词头全部能回到 `words`
- `phrases` 收录 3,000 至 5,000 个规范短语，校验拼写、来源、中文释义及模式。`phrase_forms` 的每个索引项都要能回到短语。运行 `python3 -m unittest discover -s scripts/tests -p test_phrase_index.py` 校验正式库与清单一致、所有规范写法均可直接查回，并确认走索引查找。
- 词条数低于 10000 视为输入异常

`build_wordparts.py`

- `role` 只能是 prefix / root / suffix
- 同一拼写可对应多个语素（通过 `拼写@语素key` 消歧，无歧义且符合 `manual-form-bindings.tsv` 的原有 147 条人工条目保持兼容）
- `segments` 每个片段都能解析，且拼起来正好等于 `word`
- 生成后逐条检查 `segments` 编码与语素引用
- `meta` 表写入版本、来源、许可与条目数

## 4. 覆盖率的真实情况

`wordparts.sqlite` 当前已实现七类考试标签与小学补充目标词（合计 **11,444** 词）**100% 覆盖**，无未判定缺口：
- 语素库共 **4,550** 个语素；
- 拆分词库共 **7,757** 词（其中 `manual=147`、`wiktionary=1,832`、`ai=5,778`）；
- 单纯词清单 `simplex.txt` 共 **3,698** 词（单纯词不写入空拆分 SQLite 行，界面只展示释义而不杜撰拆分）。

语素与拆分在入库前统一清洗：`parts.label` 必须是词典形态（`-able` 而非中文注释、纯语言码或下划线 key），
同形同义语素合并成一条 key 并保留显式绑定；无法拼回原词或只出现一次的孤立语素不保留。
入库后由 `build_wordparts.py` 重算 `source_counts` 与 `coverage_target`，不使用缓存数字。

## 5. M5.5 数据生产

考纲目标词为随包词库中七类考试标签的并集。小学补充采用 Wiktionary
[基础英语词表固定修订](https://en.wiktionary.org/wiki/Special:PermanentLink/78256317)（贡献者按 CC BY-SA 4.0 授权）。
从该页抽出 996 个符合词库格式的去重单词，与考试目标词相减后得到 4 个新增词。
2026-11-15 获取的 HTML SHA-256 为 `6b9888bd6efe1bca0efd7f076a8757fe332bbe60f53473533b7e0b518875d1d8`。
新增词仅作为目标进入 `wordlist-extra.txt`，覆盖以实际词素判定为准。
重建 ECDICT 时会把来源里重复的误拼 `reservior` 的 CET-4 标签合入 `reservoir`，
并保留误拼作为查词别名。覆盖按纠正后的词头统计。

词源输入使用 [Kaikki 的 Wiktextract JSONL](https://kaikki.org/dictionary/rawdata.html)。
试验使用 2026-10-01 的英文 Wiktionary 转储所衍生的 5 个词条 JSONL，
按 `unbelievable, believable, playable, washable, readable` 顺序拼接所得 SHA-256 为
`7ec44f2243986fe865817965b3fda38ee8c9e2bc25dfbd40344436010473fc69`。
抽取已从该样本得到 `un believ able`、`play able` 和 `wash able` 等候选。
全量输入为 2026-11-16 取得的 [Kaikki 英语词条快照](https://kaikki.org/dictionary/English/index.html)，
源自 2026-10-01 英文 Wiktionary 转储，2026-10-30 抽取及后处理。
gzip 文件共 534,186,395 字节，完整性校验通过，SHA-256 为
`4d03b6cba283744756c57ff661c2c6cbfe34fcf8ff513a966576cf7d97e91a99`。

在 `macos-starter/` 下执行：

```bash
python3 scripts/extract_wiktionary.py \
  --input scripts/.cache/enwiktionary-english-20261001.jsonl.gz \
  --output scripts/.cache/wiktionary_candidates.tsv \
  --evidence-output scripts/.cache/wiktionary_etymologies.tsv

python3 scripts/draft_morphology.py \
  --candidates scripts/.cache/wiktionary_candidates.tsv \
  --evidence scripts/.cache/wiktionary_etymologies.tsv \
  --run-dir scripts/.cache/morphology-run \
  --budget-usd 10 --previous-spend-usd 0.021174 \
  --budget-ledger scripts/.cache/morphology-budget-20261116.json
```

起草脚本通过本机 Pi CLI 调用 deepseek-flash，使用 high 思考强度。单批试跑可加 `--max-batches 1`。
同一批工作跨暂存目录时共用费用账本，续跑保留相同的前序费用。脚本按峰值费率核算 Pi 会话用量，
每次调用或重试前预留该模型单次调用上限。余额不足或上一笔用量无法核实时停止发起新请求。
取消支出上限时，可在已结束当前批次后将 `--budget-usd` 替换为 `--no-budget-limit`，
保持原账本、前序费用和运行目录。
脚本将有效批次保存在运行目录内，同一输入和配置可以续跑，待人工确认的词会写入
`draft_failures.tsv`。小批试跑和未覆盖完成均保留暂存数据；覆盖完整才在运行目录生成数据库。
处理同形语素造成的缺项时，可用上一轮暂存的三个词表作为输入，并加
`--manual-form-bindings data/manual-form-bindings.tsv`。绑定表从原 147 条人工拆分中生成，
保留其未标 key 的词形所指语素。新拆分用显式 key 消歧，原 TSV 行无需改写。
使用默认 `data/wordparts.tsv` 构建时会自动读取绑定表，使用暂存词表可显式传入同一参数。

```bash
python3 scripts/sample_wordparts.py \
  --words scripts/.cache/morphology-run/wordparts.tsv \
  --simplex scripts/.cache/morphology-run/simplex.txt \
  --output ../docs/review/wordparts-sample-200.md
```

抽查合格后，成套更新通过验收的 TSV、单纯词清单及数据库，
并补充全量快照、模型版本、批次大小、失败统计和署名。

## 6. 美式英语单词发音

RFC 0014 的首批素材来自 Dvortygirl 的美式单词录音。以 Commons 单文件页核对署名及 CC BY-SA 3.0 许可，逐条来源记录在 `Sources/Englishwords/Resources/Pronunciations/manifest.json`。[发音资源分类](https://commons.wikimedia.org/wiki/Category:U.S._English_pronunciation)

批量输入为 Shtooka 的 `eng-wcp-us_flac.tar.xz`，SHA-256 为 `ded8442282f60855cb0b09a3a5e7693d13c288cbe0b3fe0c950eb9379e5753a1`。按文件标签核对词头、英语地区和录音作者。档案缺少的少数音频从清单所列 Commons 页面取得。[Shtooka 档案索引](https://www.yojik.eu/audiocollections/audiocollections.html#eng-wcp-us)

RFC 0015 从 Commons 和 Lingua Libre 补充高频缺词。以 Commons 文件名、单文件页的描述和音频作者为依据核对词形与美式读音；在 Lingua Libre 的素材中选用已确认美式口音的说话者。新增资源逐条记录作者、许可、原始页面和转换方式。需依词义或词性区分发音的词记在 `ambiguousWords`，应用显示“需区分读音”。[Lingua Libre 的美式录音示例](https://commons.wikimedia.org/wiki/File:LL-Q1860_(eng)-Wodencafe-onto.wav)

随包录音使用单声道 64 kbps AAC。多声道原件先解码成 PCM，并以各声道均值混成单声道，再编码为 M4A。转换后复查声道数、可解码时长及有效信号。替换录音时同步更新清单，按 `frq > 0 ORDER BY frq, word LIMIT 1000` 选出前 1,000 个词头，只统计可正确点读的交集。

本批新增 189 条。资源合计 1,101 条，覆盖前 1,000 个高频词中的 964 个。AAC 文件合计增加 2,149,631 字节。

- 19 个词需区分读音。address、affect、close、house、impact、increase、lead、live、minute、mouth、present、produce、project、read、record、research、subject、use、wind。
- 17 个词暂无录音。`n't`、story、technology、involve、fund、environmental、strategy、democratic、contain、conference、pattern、skin、consumer、scientist、customer、participant、eventually。

```bash
afconvert -f m4af -d aac -c 1 -b 64000 -q 127 input.flac apple.m4a
```

### 按需真人录音

双端仅在主动点读时使用 Commons 的 `En-us-<word>.ogg` 对应 MP3 转码。请求带 Englishwords User-Agent，发送当前英文单词，禁用重定向，限制响应体为 256 KiB 和约两秒联网等待。缓存上限 32 MiB 和 512 条，结果界面能打开对应文件页查看作者与许可。Commons 对单个文件分别标示许可。随包的 `readings.json` 记录 19 个多读音词的美式 IPA，选定读法交由平台系统英语语音合成。[Commons 复用说明](https://commons.wikimedia.org/wiki/Commons:Reusing_content_outside_Wikimedia) · [Wikimedia User-Agent 规则](https://foundation.wikimedia.org/wiki/Policy:Wikimedia_Foundation_User-Agent_Policy)
