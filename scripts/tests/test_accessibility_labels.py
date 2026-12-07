"""A label or value straight on a Text crashes the app as soon as an accessibility client reads it.

The app turns on text selection everywhere, so every Text is a platform text. SwiftUI then asks that
text for its role to resolve the label, which asks for the label again, until the stack overflows.
Making the text one element first (`.accessibilityElement(children: .ignore)`) or replacing it
(`.accessibilityRepresentation`) avoids it. See "Names for VoiceOver" in the maintenance guide."""
import re
import unittest
from pathlib import Path

SOURCES = Path(__file__).resolve().parents[2] / "Sources" / "Nativ"
LABEL = re.compile(r"\.accessibility(Label|Value)\(")
GUARD = re.compile(r"\.accessibilityElement\(children:|\.accessibilityRepresentation")


def labels_on_text(source: str) -> list[int]:
    """Line numbers of labels whose modifier chain starts at a Text, with no guard earlier in that chain."""
    lines = source.splitlines()
    found = []
    for index, line in enumerate(lines):
        match = LABEL.search(line)
        if not match:
            continue
        before = line[: match.start()]
        guarded = bool(GUARD.search(before))
        base = before.strip()
        if not base or base.startswith("."):
            indent = len(line) - len(line.lstrip())
            base = ""
            for previous in reversed(lines[:index]):
                text = previous.strip()
                depth = len(previous) - len(previous.lstrip())
                # Deeper lines are arguments or closures; comments and closing brackets are not the view.
                if not text or depth > indent or text.startswith("//") or (depth == indent and text[0] in ")}]"):
                    continue
                if depth == indent and text.startswith("."):
                    guarded = guarded or bool(GUARD.search(text))
                    continue
                base = text
                break
        if re.match(r"(return |let \w+ = )?Text\(", base) and not guarded:
            found.append(index + 1)
    return found


class AccessibilityLabelTests(unittest.TestCase):
    def test_scanner_tells_a_guarded_text_from_a_bare_one(self):
        bare = 'Text(count)\n    .monospacedDigit()\n    .accessibilityLabel("Results")\n'
        guarded = 'Text(count)\n    // why\n    .accessibilityElement(children: .ignore)\n    .accessibilityLabel("Results")\n'
        button = 'Button(action: run) {\n    Text("Run")\n}\n.accessibilityLabel("Run")\n'
        self.assertEqual(labels_on_text(bare), [3])
        self.assertEqual(labels_on_text('Text(a).help(b).accessibilityLabel(b)\n'), [1])
        self.assertEqual(labels_on_text(guarded), [])
        self.assertEqual(labels_on_text(button), [])

    def test_no_label_lands_on_a_text(self):
        found = [f"{path.relative_to(SOURCES)}:{number}"
                 for path in sorted(SOURCES.rglob("*.swift"))
                 for number in labels_on_text(path.read_text(encoding="utf-8"))]
        self.assertEqual(found, [], "make the text one element first: .accessibilityElement(children: .ignore)")


if __name__ == "__main__":
    unittest.main()
