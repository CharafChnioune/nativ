"""The bundled chart libraries are the files the README names."""

import hashlib
import re
import unittest
from pathlib import Path

FOLDER = Path(__file__).resolve().parents[2] / "Sources/Nativ/Resources/DocumentStudio"


class DocumentStudioResourcesTest(unittest.TestCase):
    def test_libraries_match_the_table(self):
        rows = re.findall(r"^\| `([\w.]+\.js)` .*`([0-9a-f]{64})` \|$", (FOLDER / "README.md").read_text(), re.M)
        self.assertEqual([name for name, _ in rows], ["mermaid.min.js", "echarts.min.js"])
        for name, digest in rows:
            self.assertEqual(hashlib.sha256((FOLDER / name).read_bytes()).hexdigest(), digest, name)

    def test_the_page_loads_nothing_from_a_network(self):
        page = (FOLDER / "document.html").read_text()
        self.assertIn("default-src 'none'", page)
        self.assertIn("script-src 'self'", page)
        self.assertNotIn("unsafe-eval", page)
        self.assertNotRegex(page + (FOLDER / "document.js").read_text(), r"https?://")
        for name in ("LICENSE-mermaid.txt", "NOTICES-mermaid.txt", "LICENSE-echarts.txt", "NOTICE-echarts.txt"):
            self.assertTrue((FOLDER / name).is_file(), name)


if __name__ == "__main__":
    unittest.main()
