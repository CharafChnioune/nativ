"""A name that lands on a text crashes the app as soon as an accessibility client reads it.

The app turns on text selection everywhere, so every Text is a platform text. A view-level
`.accessibilityLabel` on one makes SwiftUI ask that text for its role to resolve the label, which
asks for the label again, until the stack overflows. The name also lands on a text when it is set
on a `Label`, or on a stack or group with a loose text inside. Making the view one element first
(`.accessibilityElement(children: .ignore)`) or replacing it (`.accessibilityRepresentation`)
avoids it. See "Names for VoiceOver" in the maintenance guide."""
import re
import unittest
from pathlib import Path

SOURCES = Path(__file__).resolve().parents[2] / "Sources" / "Nativ"
LABEL = re.compile(r"\.accessibilityLabel\(")
GUARD = re.compile(r"\.accessibilityElement\(children:|\.accessibilityRepresentation")
TEXT = re.compile(r"\b(Text|Label)\(")
STARTS_AT_TEXT = re.compile(r"(return |let \w+ = )?(Text|Label)\(")
STARTS_AT_GROUP = re.compile(r"(return |let \w+ = )?(HStack|VStack|ZStack|Group|LazyHStack|LazyVStack)\b")


def labels_on_text(source: str) -> list[int]:
    """Line numbers of names that reach a text: the modifier chain starts at one, or at a stack that holds one."""
    lines = source.splitlines()
    found = []
    for index, line in enumerate(lines):
        match = LABEL.search(line)
        if not match:
            continue
        before = line[: match.start()]
        guarded = bool(GUARD.search(before))
        base = before.strip()
        inside = before
        if not base or base.startswith("."):
            indent = len(line) - len(line.lstrip())
            base, body = "", []
            for previous in reversed(lines[:index]):
                text = previous.strip()
                depth = len(previous) - len(previous.lstrip())
                if not text or text.startswith("//"):
                    continue
                if depth > indent:
                    # Arguments and closures of the view; a text in a modifier's closure counts too, to stay simple.
                    body.append(text)
                    continue
                if depth == indent and text.startswith("."):
                    guarded = guarded or bool(GUARD.search(text))
                    continue
                if depth == indent and text[0] in ")}]":
                    continue
                base = text
                break
            inside = base + " ".join(body)
        elif before.count("{") != before.count("}"):
            # A name inside a one-line stack belongs to the last view in it, not to the stack.
            base = re.split(r"[{;]", before)[-1].strip()
            inside = base
        if guarded:
            continue
        if STARTS_AT_TEXT.match(base) or (STARTS_AT_GROUP.match(base) and TEXT.search(inside)):
            found.append(index + 1)
    return found


class AccessibilityLabelTests(unittest.TestCase):
    def test_scanner_tells_a_guarded_text_from_a_bare_one(self):
        guard = "    // why\n    .accessibilityElement(children: .ignore)\n"
        text = 'Text(count)\n    .fixedSize()\n'
        label = 'Label("Granted", systemImage: "checkmark")\n    .fixedSize()\n'
        stack = 'HStack(spacing: 4) {\n    Image(systemName: "arrow.down")\n    Text(count)\n}\n.help(help)\n'
        for view in (text, label):
            self.assertEqual(labels_on_text(view + '    .accessibilityLabel("Results")\n'), [3])
            self.assertEqual(labels_on_text(view + guard + '    .accessibilityLabel("Results")\n'), [])
        self.assertEqual(labels_on_text(stack + '.accessibilityLabel(help)\n'), [6])
        self.assertEqual(labels_on_text(stack + '.accessibilityElement(children: .ignore)\n.accessibilityLabel(help)\n'), [])
        self.assertEqual(labels_on_text('Text(a).help(b).accessibilityLabel(b)\n'), [1])
        self.assertEqual(labels_on_text('HStack { Image(a); Text(b) }.accessibilityLabel(c)\n'), [1])

    def test_scanner_leaves_controls_and_pictures_alone(self):
        button = 'Button(action: run) {\n    Text("Run")\n}\n.accessibilityLabel("Run")\n'
        field = 'HStack { Text("Seed"); TextField("Random", text: $seed).frame(width: 140).accessibilityLabel("Seed") }\n'
        picture = 'ZStack {\n    Circle()\n    Image(systemName: "desktopcomputer")\n}\n.accessibilityLabel(name)\n'
        for view in (button, field, picture):
            self.assertEqual(labels_on_text(view), [])

    def test_no_name_lands_on_a_text(self):
        found = [f"{path.relative_to(SOURCES)}:{number}"
                 for path in sorted(SOURCES.rglob("*.swift"))
                 for number in labels_on_text(path.read_text(encoding="utf-8"))]
        self.assertEqual(found, [], "make the view one element first: .accessibilityElement(children: .ignore)")


if __name__ == "__main__":
    unittest.main()
