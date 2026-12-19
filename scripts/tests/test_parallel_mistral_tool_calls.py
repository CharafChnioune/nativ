"""Mistral 5 writes parallel tool calls on one line; the server must return each of them."""
import ast
import json
import re
import types
import unittest
from pathlib import Path


def vendored(text, tools=None):
    # The single-call rule of mlx_vlm/tools/parsers/mistral.py (0.8.4).
    match = re.search(r"\s*(\w+)\[ARGS\]\s*(\{.*\})", text, re.DOTALL)
    if match is None:
        raise ValueError("Could not parse tool call")
    return dict(name=match.group(1), arguments=json.loads(match.group(2)))


class ParallelMistralToolCallTests(unittest.TestCase):
    def setUp(self):
        source = Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay/nativ_server.py"
        node = next(n for n in ast.parse(source.read_text()).body
                    if isinstance(n, ast.FunctionDef) and n.name == "install_parallel_mistral_tool_calls")
        namespace = {}
        exec(compile(ast.Module(body=[node], type_ignores=[]), str(source), "exec"), namespace)
        self.parser = types.SimpleNamespace(tool_call_start="[TOOL_CALLS]", parse_tool_call=vendored)
        namespace["install_parallel_mistral_tool_calls"](self.parser)
        namespace["install_parallel_mistral_tool_calls"](self.parser)

    def test_two_calls_on_one_line_are_both_returned(self):
        # The text mlx-vlm hands over for the output that failed in OpenCode on 2026-12-19.
        text = 'glob[ARGS]{"pattern": "**/a*.yml"}[TOOL_CALLS]glob[ARGS]{"pattern": "**/a*.yaml"}'
        with self.assertRaises(ValueError):
            vendored(text)
        self.assertEqual(self.parser.parse_tool_call(text), [
            dict(name="glob", arguments={"pattern": "**/a*.yml"}),
            dict(name="glob", arguments={"pattern": "**/a*.yaml"})])

    def test_one_call_and_a_broken_call_keep_their_old_result(self):
        marker = 'write[ARGS]{"text": "keep [TOOL_CALLS] as text"}'
        self.assertEqual(self.parser.parse_tool_call(marker), dict(name="write", arguments={"text": "keep [TOOL_CALLS] as text"}))
        with self.assertRaises(ValueError):
            self.parser.parse_tool_call('glob[ARGS]{"pattern": ')


if __name__ == "__main__":
    unittest.main()
