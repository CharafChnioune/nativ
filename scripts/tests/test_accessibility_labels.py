"""A name that lands on a text crashes the app as soon as an accessibility client reads it.

The app turns on text selection everywhere, so every Text is a platform text. A view-level
`.accessibilityLabel` on one makes SwiftUI ask that text for its label, which asks the name
again, until the stack overflows. The name is copied to every element of the view it is set on,
so it also lands on a text when it is set on a `Label` or `LabeledContent`, on a stack or group
with a loose text inside, or on any view that shows a text in an `overlay` or `background`. Making the view one
element first (`.accessibilityElement(children: .ignore)`) or replacing it
(`.accessibilityRepresentation`) avoids it. See "Names for VoiceOver" in the maintenance guide."""
import re
import unittest
from pathlib import Path

SOURCES = Path(__file__).resolve().parents[2] / "Sources" / "Nativ"
LABEL = re.compile(r"\.accessibilityLabel\(")
GUARD = re.compile(r"\.accessibilityElement\(children:|\.accessibilityRepresentation")
TEXT = re.compile(r"\b(Text|Label)\(")
STARTS_AT_TEXT = re.compile(r"(return |let \w+ = )?(Text|Label|LabeledContent)\(")
STARTS_AT_GROUP = re.compile(r"(return |let \w+ = )?(HStack|VStack|ZStack|Group|LazyHStack|LazyVStack)\b")
ADDS_VIEWS = re.compile(r"\.(overlay|background)\b")
HIDDEN = ".accessibilityHidden(true)"


def labels_on_text(source: str) -> list[int]:
    """Line numbers of names that reach a text: on a text, on a stack that holds one, or after an overlay that shows one."""
    lines = source.splitlines()
    found = []
    for index, line in enumerate(lines):
        match = LABEL.search(line)
        if not match:
            continue
        before = line[: match.start()]
        guarded = bool(GUARD.search(before))
        base = before.strip()
        own = before  # what the view itself holds
        added = before if ADDS_VIEWS.search(before) and HIDDEN not in before else ""  # what its overlays and backgrounds show
        if not base or base.startswith("."):
            indent = len(line) - len(line.lstrip())
            base, own, closure = "", "", []
            for previous in reversed(lines[:index]):
                text = previous.strip()
                depth = len(previous) - len(previous.lstrip())
                if not text or text.startswith("//"):
                    continue
                if depth > indent:
                    closure.append(text)
                    continue
                if depth == indent and (text.startswith(".") or text[0] in ")}]"):
                    guarded = guarded or bool(GUARD.search(text))
                    if ADDS_VIEWS.search(text) and HIDDEN not in " ".join(closure) + text:
                        added += " ".join(closure) + text
                    if text.startswith("."):
                        closure = []
                    continue
                base, own = text, text + " ".join(closure)
                break
        elif before.count("{") != before.count("}"):
            # A name inside a one-line stack belongs to the last view in it, not to the stack.
            base = own = re.split(r"[{;]", before)[-1].strip()
            added = base if ADDS_VIEWS.search(base) else ""
        if guarded:
            continue
        if STARTS_AT_TEXT.match(base) or (STARTS_AT_GROUP.match(base) and TEXT.search(own)) or TEXT.search(added):
            found.append(index + 1)
    return found


class AccessibilityLabelTests(unittest.TestCase):
    def test_scanner_finds_a_name_that_reaches_a_text(self):
        guard = "    // why\n    .accessibilityElement(children: .ignore)\n"
        text = 'Text(count)\n    .fixedSize()\n'
        label = 'Label("Granted", systemImage: "checkmark")\n    .fixedSize()\n'
        stack = 'HStack(spacing: 4) {\n    Image(systemName: "arrow.down")\n    Text(count)\n}\n.help(help)\n'
        bubble = 'shape\n    .fill(color)\n    .overlay(alignment: .top) {\n        if isHovered {\n            Text(help)\n        }\n    }\n'
        content = 'LabeledContent("Model", value: name)\n    .fixedSize()\n'
        for view, line in ((text, 3), (label, 3), (content, 3), (bubble, 8)):
            self.assertEqual(labels_on_text(view + '    .accessibilityLabel("Results")\n'), [line])
            self.assertEqual(labels_on_text(view + guard + '    .accessibilityLabel("Results")\n'), [])
        self.assertEqual(labels_on_text(stack + '.accessibilityLabel(help)\n'), [6])
        self.assertEqual(labels_on_text(stack + '.accessibilityElement(children: .ignore)\n.accessibilityLabel(help)\n'), [])
        self.assertEqual(labels_on_text('Text(a).help(b).accessibilityLabel(b)\n'), [1])
        self.assertEqual(labels_on_text('HStack { Image(a); Text(b) }.accessibilityLabel(c)\n'), [1])
        self.assertEqual(labels_on_text('Button("Run", action: run).overlay { Text(count) }.accessibilityLabel("Run")\n'), [1])

    def test_scanner_leaves_controls_and_pictures_alone(self):
        button = 'Button(action: run) {\n    Text("Run")\n}\n.overlay { Circle() }\n.accessibilityLabel("Run")\n'
        field = 'HStack { Text("Seed"); TextField("Random", text: $seed).frame(width: 140).accessibilityLabel("Seed") }\n'
        picture = 'ZStack {\n    Circle()\n    Image(systemName: "desktopcomputer")\n}\n.accessibilityLabel(name)\n'
        menu = 'Image(systemName: "ellipsis")\n    .contextMenu {\n        Button("Copy") {}\n        Text("Hint")\n    }\n    .accessibilityLabel("Actions")\n'
        placeholder = 'TextEditor(text: text)\n    .overlay {\n        Text(hint)\n            .accessibilityHidden(true)\n    }\n    .accessibilityLabel(title)\n'
        for view in (button, field, picture, menu, placeholder):
            self.assertEqual(labels_on_text(view), [])

    def test_no_name_lands_on_a_text(self):
        found = [f"{path.relative_to(SOURCES)}:{number}"
                 for path in sorted(SOURCES.rglob("*.swift"))
                 for number in labels_on_text(path.read_text(encoding="utf-8"))]
        self.assertEqual(found, [], "make the view one element first: .accessibilityElement(children: .ignore)")


if __name__ == "__main__":
    unittest.main()
