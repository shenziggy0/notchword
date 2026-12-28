#!/usr/bin/env python3
"""从 ECDICT CSV 生成随包 `dictionary.sqlite`。

输入（固定版本，MIT 许可）：
    ECDICT  https://github.com/skywind3000/ECDICT  ecdict.csv

用法：
    python3 scripts/build_dictionary.py \
        --input scripts/.cache/ecdict.csv \
        --output Sources/Englishwords/Resources/dictionary.sqlite

重建规则：
    - words 只保留有中文释义、且是单个英文词的条目
    - phrases 来自 data/phrases.tsv，phrase_forms 生成可索引的完整拼写
    - 完整保留有释义的单词，旧版常用词和查词映射享有兼容优先级
    - 词头统一小写；重复时优先保留带考试标签、词频更靠前的条目
    - forms 由 ECDICT 的 exchange 字段解析（p/i/d/3/r/t/s 等），只保留能回到词头的形式
    - zh_glosses 由中文译文生成，保留义项及其在原译文中的位置

任一校验失败时非零退出，并且不覆盖已经存在的输出文件。
"""
import argparse
import csv
import os
import re
import sqlite3
import sys
import tempfile

MAX_FRQ = 60000
WORD_PATTERN = re.compile(r"^[a-z][a-z'\-]*$")
FORM_PATTERN = WORD_PATTERN
HEADWORD_ALIASES = {"reservior": "reservoir"}
INFLECTIONS = frozenset("pdi3rts")
FORM_NOTE = re.compile(r"[（(]\s*([a-z][a-z'\-]*)\s*的[^）)]*(?:变形|形式|分词|过去式|复数|比较级|最高级)[^）)]*[）)]")
COUNTABLE_NOUN = re.compile(
    r"^n\. (?:a |an |any |one |(?:[\w-]+ )*(?:whale|beetle|bird|shark|moth|butterfly)\b)",
    re.IGNORECASE,
)
GLOSS_LABEL = r"\[[^\]\n]+\]|<[^>\n]+>|【[^】\n]+】|〈[^〉\n]+〉|＜[^＞\n]+＞"
GLOSS_PIECES = re.compile(rf"(?:{GLOSS_LABEL}|[^,，;；、])+")
GLOSS_PREFIX = re.compile(rf"^(?:(?:{GLOSS_LABEL}|(?:&\s*)?[a-z]+\.)\s*)+", re.IGNORECASE)
HAN = re.compile(r"[〇\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff"
                 r"\U00020000-\U0002ee5f\U0002f800-\U0002fa1f\U00030000-\U000323af]")


def exchange_forms(exchange):
    for piece in (exchange or "").split("/"):
        kind, separator, value = piece.partition(":")
        value = value.strip().lower()
        if separator and value and kind not in {"0", "1"}:
            yield kind, value


def is_core(row):
    return bool(row["tag"]) or 1 <= row["frq"] <= MAX_FRQ


def form_root(exchange):
    return next((value.strip().lower() for part in exchange.split("/")
                 for key, _, value in [part.partition(":")] if key == "0"), None)


def parse_exchange(exchange, word):
    """词头自身的屈折关系不受其在另一读法中的 0: 原形影响。"""
    return word, [form for _, form in exchange_forms(exchange)]


def normalized_glosses(translation):
    return {re.sub(r"\s+", "", gloss) for gloss, *_ in chinese_glosses([{
        "word": "", "translation": translation,
    }])}


def is_pure_form(row, base, kinds):
    """只把有词性、释义或明确屈折标记支持的条目视为纯词形。"""
    if not kinds or row["word"] == base["word"]:
        return False
    translation = row["translation"].lower()
    prefixes = set(re.findall(r"(?m)^([a-z]+)\.", translation))
    if "abbr" in prefixes or any(form != row["word"] for _, form in exchange_forms(row["exchange"])):
        return False
    notes = [match for match in FORM_NOTE.finditer(translation) if match[1] == base["word"]]
    # 如 characterises，首句标注屈折，后面逐字复用了词头的多个词性。
    if notes and notes[0].start() == 0:
        return normalized_glosses(translation[notes[0].end():]) <= normalized_glosses(base["translation"])
    if kinds <= set("pdi3") and prefixes and prefixes <= {"v", "vt", "vi"}:
        return bool(notes) or (
            bool(re.match(r"v[ .]", row["definition"])) and row["definition"] == base["definition"]
        )
    if kinds <= {"r", "t", "s"} and (notes or prefixes == {"n"}):
        without_note = FORM_NOTE.sub("", translation)
        glosses = normalized_glosses(without_note)
        return bool(glosses) and glosses <= normalized_glosses(base["translation"])
    return False


def regular_plural(row):
    """只有单一名词、释义有明确可数线索且上游无词形时，才推导常规复数。"""
    word = row["word"]
    if (not re.fullmatch(r"[a-z]{4,}", word) or row["exchange"].strip()
            or not re.fullmatch(r"n\. [^\n]+", row["translation"])
            or not COUNTABLE_NOUN.match(row["definition"])):
        return None
    # f/fe/o 以及复杂词尾经常有不规则形式，留给明确的上游词形关系。
    if word.endswith(("f", "fe", "o", "z", "ss", "s")):
        return None
    if re.search(r"[^aeiou]y$", word):
        return word[:-1] + "ies"
    if word.endswith(("ch", "sh", "x")):
        return word + "es"
    return word + "s"


def load_rows(path):
    csv.field_size_limit(10 ** 9)
    rows = []
    with open(path, newline="", encoding="utf-8") as handle:
        reader = csv.DictReader(handle)
        required = {"word", "phonetic", "translation", "pos", "tag", "frq", "exchange"}
        missing = required - set(reader.fieldnames or [])
        if missing:
            raise SystemExit(f"输入缺少列：{', '.join(sorted(missing))}")

        for raw in reader:
            word = (raw.get("word") or "").strip().lower()
            translation = (raw.get("translation") or "").strip()
            if not word or not translation or not WORD_PATTERN.fullmatch(word):
                continue

            try:
                frequency = int((raw.get("frq") or "0").strip() or 0)
            except ValueError:
                frequency = 0

            tag = " ".join((raw.get("tag") or "").split())

            rows.append({
                "word": word,
                "phonetic": (raw.get("phonetic") or "").strip(),
                "translation": translation.replace("\\n", "\n"),
                "pos": (raw.get("pos") or "").strip(),
                "tag": tag,
                "frq": frequency,
                "exchange": raw.get("exchange") or "",
                "definition": (raw.get("definition") or "").strip(),
            })
    return rows


def dedupe(rows):
    """同一个词头只留一条：优先带标签、再按词频靠前。"""
    best = {}
    for row in rows:
        current = best.get(row["word"])
        if current is None:
            best[row["word"]] = row
            continue
        candidate_rank = (0 if row["tag"] else 1, row["frq"] or 10 ** 9)
        current_rank = (0 if current["tag"] else 1, current["frq"] or 10 ** 9)
        if candidate_rank < current_rank:
            best[row["word"]] = row
    for alias, canonical in HEADWORD_ALIASES.items():
        if alias in best and canonical in best:
            tags = dict.fromkeys(best[canonical]["tag"].split() + best[alias]["tag"].split())
            best[canonical] = {**best[canonical], "tag": " ".join(tags)}
            del best[alias]
    return [best[key] for key in sorted(best)]


def chinese_glosses(rows):
    for row in rows:
        seen = set()
        sense_order = 0
        for line_no, line in enumerate(row["translation"].split("\n")):
            # 地域或领域标记里的顿号属于标签，例如 <美国、加拿大>。
            for piece in GLOSS_PIECES.findall(line):
                gloss = GLOSS_PREFIX.sub("", piece.strip()).strip()
                if not HAN.search(gloss):
                    continue
                if gloss not in seen:
                    yield gloss, row["word"], sense_order, line_no
                    seen.add(gloss)
                sense_order += 1


def build_phrases(connection, indexed):
    """只展开词表明确标记的变化，不对任意单词做去尾猜测。"""
    phrase_path = os.path.join(os.path.dirname(__file__), "../data/phrases.tsv")
    with open(phrase_path, encoding="utf-8", newline="") as source:
        phrases = list(csv.DictReader(source, delimiter="\t"))
    if not 3000 <= len(phrases) <= 5000:
        raise SystemExit(f"短语数量异常：{len(phrases)}")

    people = "me you him her us them someone somebody".split()
    forms = {}
    for row in phrases:
        pattern, gloss, mode = row["pattern"], row["gloss"], row["mode"]
        canonical = pattern.replace("{person}", "someone")
        if (not re.fullmatch(r"[a-z]+(?: [a-z]+){1,5}", canonical)
                or not HAN.search(gloss) or row["source"] not in {"ECDICT", "project"}
                or mode not in {"fixed", "verb", "split", "plural", "article"}):
            raise SystemExit(f"短语格式不合法：{pattern}")
        connection.execute("INSERT INTO phrases VALUES (?, ?, ?)", (pattern, gloss, canonical))
        first, *rest = pattern.split()
        heads = {first}
        if mode in {"verb", "split", "article"}:
            heads.update(form for kind, form in exchange_forms(indexed[first]["exchange"])
                         if kind in {"p", "d", "3", "i"} and form.isalpha())
            # ECDICT 的 be 和 get 词头只列了部分形式。
            if first == "be":
                heads.update(["am", "are", "were"])
            if first == "get":
                heads.add("gotten")

        tails = {tuple(rest)}
        if "{person}" in rest:
            tails = {tuple(person if part == "{person}" else part for part in rest) for person in people}
        if mode == "split":
            tails.update((obj, *rest) for obj in ["it", *people])
        if mode in {"article", "plural"}:
            # make a decision → made decisions；take notes 不做任意反向还原。
            nouns = rest[1:] if mode == "article" else rest
            plurals = {word for kind, word in exchange_forms(indexed[nouns[-1]]["exchange"]) if kind == "s"}
            if not plurals or (mode == "article" and rest[0] not in {"a", "an"}):
                raise SystemExit(f"缺少复数或冠词：{pattern}")
            tails.update((*nouns[:-1], plural) for plural in plurals)
        for head in heads:
            for tail in tails:
                form = " ".join((head, *tail))
                if not re.fullmatch(r"[a-z]+(?: [a-z]+){1,5}", form):
                    raise SystemExit(f"不合法的短语变体：{form}")
                # 原文精确匹配优先于另一短语的词形。
                if form == canonical or form not in forms:
                    forms[form] = pattern
    connection.executemany("INSERT INTO phrase_forms VALUES (?, ?)", sorted(forms.items()))
    if connection.execute("PRAGMA foreign_key_check(phrase_forms)").fetchone():
        raise SystemExit("短语索引引用了不存在的词组")
    print(f"phrases: {len(phrases)} 个词组, {len(forms)} 种拼写")


def _is_han_char(ch):
    code = ord(ch)
    return (
        code == 0x3007
        or 0x3400 <= code <= 0x4DBF
        or 0x4E00 <= code <= 0x9FFF
        or 0xF900 <= code <= 0xFAFF
        or 0x20000 <= code <= 0x2EE5F
        or 0x2F800 <= code <= 0x2FA1F
        or 0x30000 <= code <= 0x323AF
    )


def build_zh_prefix_top8(connection):
    """预计算所有单汉字前缀的前 8 条最优命中，避免高频单字触发数千行临时排序。"""
    connection.executescript("""
        DROP TABLE IF EXISTS zh_prefix_top8;
        CREATE TABLE zh_prefix_top8 (
            prefix     TEXT NOT NULL,
            rank_order INTEGER NOT NULL,
            word       TEXT NOT NULL REFERENCES words(word),
            gloss      TEXT NOT NULL,
            line_no    INTEGER NOT NULL,
            PRIMARY KEY (prefix, rank_order)
        ) WITHOUT ROWID;
    """)
    per_prefix = {}
    sql = """
        SELECT g.gloss, g.word, g.sense_order, g.line_no,
               CASE WHEN (w.frq BETWEEN 1 AND 60000 OR w.tag <> '') THEN 0 ELSE 1 END,
               CASE WHEN w.frq > 0 THEN w.frq ELSE 2147483647 END
        FROM zh_glosses g JOIN words w ON w.word = g.word
    """
    for gloss, word, sense_order, line_no, is_rare, frq in connection.execute(sql):
        if not gloss or not _is_han_char(gloss[0]):
            continue
        prefix = gloss[0]
        prefix_match = 0 if gloss == prefix else 1
        candidate = (prefix_match, sense_order, gloss, line_no, is_rare, frq)
        bucket = per_prefix.setdefault(prefix, {})
        prev = bucket.get(word)
        if prev is None or candidate[:3] < prev[:3]:
            bucket[word] = candidate

    rows = []
    for prefix in sorted(per_prefix):
        ranked = sorted(
            per_prefix[prefix].items(),
            key=lambda item: (item[1][4], item[1][0], item[1][1], item[1][5], item[0]),
        )[:8]
        for rank_order, (word, (_, _, gloss, line_no, _, _)) in enumerate(ranked):
            rows.append((prefix, rank_order, word, gloss, line_no))
    connection.executemany("INSERT INTO zh_prefix_top8 VALUES (?, ?, ?, ?, ?)", rows)
    if connection.execute("PRAGMA foreign_key_check(zh_prefix_top8)").fetchone():
        raise SystemExit("zh_prefix_top8 引用了不存在的词头")
    return len(per_prefix), len(rows)


def build(rows, output, core_rows=None):
    if len(rows) < 10000:
        raise SystemExit(f"词条数量异常：{len(rows)}")
    indexed = {row["word"]: row for row in rows}
    core = {row["word"] for row in core_rows} if core_rows is not None else {
        row["word"] for row in rows if is_core(row)
    }

    # 原有键先固定；后来的罕见同形词不能改变老版本的收藏和复习词头。
    form_map = {}
    readings = set()
    legacy_rows = core_rows if core_rows is not None else [row for row in rows if row["word"] in core]
    for row in legacy_rows:
        lemma, forms = parse_exchange(row["exchange"], row["word"])
        for form in forms:
            if form not in core and FORM_PATTERN.fullmatch(form):
                form_map.setdefault(form, lemma)
    legacy_forms = dict(form_map)

    abbreviations = {row["word"] for row in rows
                     if row["word"] not in core and row["word"] not in legacy_forms
                     and row["translation"].lower().startswith("abbr.")}
    reverse = {}
    for row in rows:
        lemma = row["word"]
        for kind, form in exchange_forms(row["exchange"]):
            if form == lemma or form in abbreviations or not FORM_PATTERN.fullmatch(form):
                continue
            if kind in INFLECTIONS:
                readings.add((form, lemma, kind))
                reverse.setdefault((form, lemma), set()).add(kind)
            if form not in indexed:
                form_map.setdefault(form, lemma)

    for row in rows:
        form = row["word"]
        lemma = form_root(row["exchange"])
        if not lemma or lemma not in indexed or form == lemma or form in abbreviations:
            continue
        kinds = reverse.get((form, lemma), set())
        if not kinds:
            kinds = set(next((piece[2:] for piece in row["exchange"].split("/")
                              if piece.startswith("1:")), "")) & INFLECTIONS
            if not kinds:
                continue
            readings.update((form, lemma, kind) for kind in kinds)
        if form not in core and form not in form_map and is_pure_form(row, indexed[lemma], kinds):
            form_map[form] = lemma

    # 当老版默认映射遮住了扩库后的独立词义，同时展示精确拼写的释义。
    for form, lemma in legacy_forms.items():
        if form not in indexed or form == lemma:
            continue
        exact = indexed[form]
        base = indexed[lemma]
        kinds = reverse.get((form, lemma), set())
        if not is_pure_form(exact, base, kinds) and normalized_glosses(exact["translation"]) - normalized_glosses(base["translation"]):
            readings.add((form, form, "x"))

    plural_candidates = {}
    for row in rows:
        form = regular_plural(row)
        if form and form not in indexed and form not in form_map:
            plural_candidates.setdefault(form, []).append(row["word"])
    for form, lemmas in plural_candidates.items():
        if len(lemmas) == 1:
            form_map[form] = lemmas[0]
    form_map.update({alias: canonical for alias, canonical in HEADWORD_ALIASES.items()
                     if canonical in indexed and alias not in indexed})

    handle, temp_path = tempfile.mkstemp(suffix=".sqlite", dir=os.path.dirname(output) or ".")
    os.close(handle)
    os.unlink(temp_path)

    connection = sqlite3.connect(temp_path)
    try:
        connection.executescript(
            """
            PRAGMA journal_mode=OFF;
            PRAGMA synchronous=OFF;
            CREATE TABLE words (
                word        TEXT PRIMARY KEY,
                phonetic    TEXT,
                translation TEXT NOT NULL,
                pos         TEXT,
                tag         TEXT,
                frq         INTEGER
            ) WITHOUT ROWID;
            CREATE TABLE forms (
                form  TEXT PRIMARY KEY,
                lemma TEXT NOT NULL
            ) WITHOUT ROWID;
            CREATE TABLE zh_glosses (
                gloss       TEXT NOT NULL,
                word        TEXT NOT NULL REFERENCES words(word),
                sense_order INTEGER NOT NULL,
                line_no     INTEGER NOT NULL,
                PRIMARY KEY (gloss, word)
            ) WITHOUT ROWID;
            """
        )
        connection.executemany(
            "INSERT INTO words (word, phonetic, translation, pos, tag, frq) VALUES (?, ?, ?, ?, ?, ?)",
            [(r["word"], r["phonetic"], r["translation"], r["pos"], r["tag"], r["frq"]) for r in rows],
        )
        connection.executemany(
            "INSERT INTO forms (form, lemma) VALUES (?, ?)",
            sorted(form_map.items()),
        )
        connection.executemany("INSERT INTO zh_glosses VALUES (?, ?, ?, ?)", chinese_glosses(rows))
        connection.executescript("""
            CREATE TABLE form_readings (
                form TEXT NOT NULL,
                lemma TEXT NOT NULL REFERENCES words(word),
                kind TEXT NOT NULL,
                short_gloss TEXT,
                PRIMARY KEY (form, lemma, kind)
            ) WITHOUT ROWID;
            CREATE TABLE phrases (
                pattern TEXT PRIMARY KEY, gloss TEXT NOT NULL, canonical TEXT NOT NULL UNIQUE
            ) WITHOUT ROWID;
            CREATE TABLE phrase_forms (
                form TEXT PRIMARY KEY, pattern TEXT NOT NULL REFERENCES phrases(pattern)
            ) WITHOUT ROWID;
        """)
        glosses = {("foiled", "foil"): "挫败、阻止"}
        connection.executemany(
            "INSERT INTO form_readings VALUES (?, ?, ?, ?)",
            [(form, lemma, kind, glosses.get((form, lemma)))
             for form, lemma, kind in sorted(readings)
             if form_map.get(form, form) != lemma],
        )
        build_phrases(connection, indexed)
        build_zh_prefix_top8(connection)
        connection.commit()
        connection.execute("VACUUM")
        if os.path.getsize(temp_path) >= 100 * 1024**2:
            raise SystemExit("词库达到 GitHub 单文件 100 MiB 上限")

        integrity = connection.execute("PRAGMA integrity_check").fetchone()[0]
        if integrity != "ok":
            raise SystemExit(f"integrity_check 失败：{integrity}")

        dangling = connection.execute(
            "SELECT COUNT(*) FROM forms WHERE lemma NOT IN (SELECT word FROM words)"
        ).fetchone()[0]
        if dangling:
            raise SystemExit(f"forms.lemma 有 {dangling} 条无法回到词头")

        invalid_gloss = connection.execute("PRAGMA foreign_key_check(zh_glosses)").fetchone()
        if invalid_gloss:
            raise SystemExit("中文义项索引引用了不存在的词头")

        word_count = connection.execute("SELECT COUNT(*) FROM words").fetchone()[0]
        form_count = connection.execute("SELECT COUNT(*) FROM forms").fetchone()[0]
        if word_count < 10000:
            raise SystemExit(f"词条数量异常：{word_count}")
    except BaseException:
        connection.close()
        if os.path.exists(temp_path):
            os.unlink(temp_path)
        raise

    connection.close()
    os.replace(temp_path, output)
    return word_count, form_count


def main():
    parser = argparse.ArgumentParser(description="生成 dictionary.sqlite")
    parser.add_argument("--input", required=True, help="ECDICT ecdict.csv")
    parser.add_argument("--output", required=True, help="输出 dictionary.sqlite")
    args = parser.parse_args()

    if not os.path.exists(args.input):
        raise SystemExit(f"输入不存在：{args.input}")

    raw_rows = load_rows(args.input)
    core_rows = dedupe(row for row in raw_rows if is_core(row))
    rows = dedupe(raw_rows)
    # 词头碰撞时保留旧版那条记录及释义，确保中文义项位置也不变。
    by_word = {row["word"]: row for row in core_rows}
    rows = [by_word.get(row["word"], row) for row in rows]
    if not rows:
        raise SystemExit("没有可用词条")

    words, forms = build(rows, args.output, core_rows)
    print(f"dictionary.sqlite: {words} 词条, {forms} 屈折形式 -> {args.output}")


if __name__ == "__main__":
    main()
