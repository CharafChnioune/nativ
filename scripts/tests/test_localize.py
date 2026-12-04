import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import localize  # noqa: E402


def catalog(**entries):
    return {"sourceLanguage": "en", "strings": dict(entries), "version": "1.0"}


class LocalizeTests(unittest.TestCase):
    def test_missing_lists_only_untranslated_live_keys(self):
        data = catalog(**{
            "Summary": {},
            "Old": {"extractionState": "stale"},
            "Nativ": {"shouldTranslate": False},
            "Done": {"localizations": {"nl": {"stringUnit": {"state": "translated", "value": "Klaar"}}}},
            " ": {},
        })
        self.assertEqual(localize.missing(data, "nl"), {"Summary": ""})

    def test_apply_keeps_format_arguments_intact(self):
        data = catalog(**{"%lld of %lld": {}, "%1$@ by %2$@": {}, "Hello %@": {}})
        rejected = localize.apply(data, {
            "%lld of %lld": "%lld van %lld",
            "%1$@ by %2$@": "%2$@ door %1$@",   # positional arguments may be reordered
            "Hello %@": "Hallo %lld",            # a changed argument type would crash
            "Unknown": "Onbekend",
        }, "nl")
        self.assertEqual(sorted(rejected), ["Hello %@", "Unknown"])
        self.assertTrue(localize.is_translated(data["strings"]["%lld of %lld"], "nl"))
        self.assertTrue(localize.is_translated(data["strings"]["%1$@ by %2$@"], "nl"))
        self.assertFalse(localize.is_translated(data["strings"]["Hello %@"], "nl"))

    def test_apply_rejects_empty_translations(self):
        data = catalog(Save={})
        self.assertEqual(localize.apply(data, {"Save": "  "}, "nl"), ["Save"])


if __name__ == "__main__":
    unittest.main()
