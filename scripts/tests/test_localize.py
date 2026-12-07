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

    def test_apply_writes_plural_forms_that_keep_the_number(self):
        data = catalog(**{"%lld models": {}, "%lld tools": {}, "%lld chats": {}})
        rejected = localize.apply(data, {
            "%lld models": {"one": "%lld model", "other": "%lld modellen"},
            "%lld tools": {"one": "één tool", "other": "%lld tools"},   # a form without the number would crash
            "%lld chats": {"one": "%lld chat"},                         # every language needs "other"
        }, "nl")
        self.assertEqual(sorted(rejected), ["%lld chats", "%lld tools"])
        plural = data["strings"]["%lld models"]["localizations"]["nl"]["variations"]["plural"]
        self.assertEqual(plural["one"]["stringUnit"], {"state": "translated", "value": "%lld model"})
        self.assertEqual(plural["other"]["stringUnit"]["value"], "%lld modellen")
        self.assertTrue(localize.is_translated(data["strings"]["%lld models"], "nl"))

    def test_add_creates_manual_keys_and_never_changes_an_existing_key(self):
        done = {"localizations": {"nl": {"stringUnit": {"state": "translated", "value": "Openen"}}}}
        data = catalog(Open=dict(done))
        rejected, present = localize.add(data, {"Open": "Open", "Chats": "Chats", "Used %@": "Gebruikt"}, "nl")
        self.assertEqual((rejected, present), (["Used %@"], ["Open"]))
        self.assertEqual(data["strings"]["Open"], done)
        self.assertEqual(data["strings"]["Chats"]["extractionState"], "manual")
        self.assertTrue(localize.is_translated(data["strings"]["Chats"], "nl"))
        self.assertNotIn("Used %@", data["strings"], "a rejected key is not left behind untranslated")

    def test_the_catalog_has_no_untranslated_text(self):
        self.assertEqual(localize.missing(localize.load(), "nl"), {})


if __name__ == "__main__":
    unittest.main()
