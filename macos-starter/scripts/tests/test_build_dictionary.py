from contextlib import closing
import sqlite3
import unittest
from pathlib import Path

RESOURCES = Path(__file__).resolve().parents[2] / "Sources/Englishwords/Resources"


class ProductionDictionaryTests(unittest.TestCase):
    def test_full_dictionary_retains_exact_words_and_one_step_forms(self):
        with closing(sqlite3.connect(f"file:{RESOURCES / 'dictionary.sqlite'}?mode=ro", uri=True)) as db:
            self.assertEqual(db.execute("PRAGMA quick_check").fetchone(), ("ok",))
            self.assertLess((RESOURCES / "dictionary.sqlite").stat().st_size, 100 * 1024**2)
            for word in ("characterise", "characterised", "characterized", "finback"):
                self.assertTrue(db.execute("SELECT translation FROM words WHERE word=?", (word,)).fetchone(), word)
            for form, lemma in {
                "characterised": "characterise", "characterized": "characterize",
                "characterises": "characterise", "characterising": "characterise",
                "founded": "found", "roses": "rose", "finbacks": "finback", "finlets": "finlet",
            }.items():
                self.assertEqual(db.execute("SELECT lemma FROM forms WHERE form=?", (form,)).fetchone(), (lemma,))
            for exact in ("foiled", "cas", "furnitures"):
                self.assertIsNone(db.execute("SELECT lemma FROM forms WHERE form=?", (exact,)).fetchone())
            self.assertIn("中国科学院", db.execute("SELECT translation FROM words WHERE word='cas'").fetchone()[0])
            self.assertIsNone(db.execute("SELECT 1 FROM form_readings WHERE form='cas' AND lemma='ca'").fetchone())
            self.assertIn("长须鲸", db.execute("SELECT translation FROM words WHERE word='finback'").fetchone()[0])
