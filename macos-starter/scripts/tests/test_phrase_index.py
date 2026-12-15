"""校验两端共用的正式短语数据、原形回查和索引查询路径。"""
import csv
import sqlite3
import unittest
from contextlib import closing
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DB = ROOT / "Sources/Englishwords/Resources/dictionary.sqlite"


class ProductionPhraseTests(unittest.TestCase):
    def test_every_pattern_has_a_source_and_can_be_looked_up_by_canonical_text(self):
        with (ROOT / "data/phrases.tsv").open(encoding="utf-8") as source:
            rows = list(csv.DictReader(source, delimiter="\t"))
        self.assertEqual(len(rows), 3400)
        self.assertEqual({row["source"] for row in rows}, {"ECDICT", "project"})
        expected = sorted((row["pattern"], row["gloss"], row["pattern"].replace("{person}", "someone"))
                          for row in rows)
        with closing(sqlite3.connect(f"file:{DB}?mode=ro", uri=True)) as db:
            self.assertEqual(db.execute("SELECT pattern, gloss, canonical FROM phrases ORDER BY pattern").fetchall(),
                             expected)
            self.assertEqual(db.execute("""
                SELECT count(*) FROM phrases p JOIN phrase_forms f
                  ON p.canonical = f.form AND p.pattern = f.pattern
            """).fetchone()[0], len(rows))
            self.assertFalse(db.execute("PRAGMA foreign_key_check(phrase_forms)").fetchall())

    def test_forms_are_indexed_and_not_arbitrary_wildcards(self):
        query = """
            SELECT p.canonical, p.gloss FROM phrase_forms f JOIN phrases p ON p.pattern = f.pattern
            WHERE f.form = ?
        """
        with closing(sqlite3.connect(f"file:{DB}?mode=ro", uri=True)) as db:
            plan = db.execute("EXPLAIN QUERY PLAN " + query, ("ran out of",)).fetchall()
            self.assertTrue(all("SEARCH" in row[3] for row in plan), plan)
            for form, canonical in {
                "ran out of": "run out of", "giving it up": "give up", "walked you through": "walk someone through",
                "made mistakes": "make a mistake", "credit cards": "credit card", "taken off": "take off",
            }.items():
                self.assertEqual(db.execute(query, (form,)).fetchone()[0], canonical)
            for impossible in ("walk it through", "look it forward to", "give arbitrary up", "takes a breaks"):
                self.assertIsNone(db.execute(query, (impossible,)).fetchone())
