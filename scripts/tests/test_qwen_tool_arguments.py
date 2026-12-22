"""A diagram written with real line breaks in a tool argument must not fail the answer."""
import ast
import json
from pathlib import Path
from types import SimpleNamespace
import unittest


class QwenToolArgumentTests(unittest.TestCase):
    def test_line_breaks_inside_a_json_value_are_read_and_nonsense_still_fails(self):
        source = Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay/nativ_server.py"
        node = next(node for node in ast.parse(source.read_text()).body
                    if isinstance(node, ast.FunctionDef) and node.name == "install_multiline_tool_arguments")
        namespace = {"json": json, "SimpleNamespace": SimpleNamespace}
        exec(compile(ast.Module(body=[node], type_ignores=[]), str(source), "exec"), namespace)
        parser = SimpleNamespace(json=json)
        namespace["install_multiline_tool_arguments"](parser)
        self.assertEqual(parser.json.loads('[{"mermaid": "gantt\n  a"}]'), [{"mermaid": "gantt\n  a"}])
        with self.assertRaises(parser.json.JSONDecodeError):
            parser.json.loads("[{not json")


if __name__ == "__main__":
    unittest.main()
