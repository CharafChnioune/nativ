"""DeepSeek V4.1 writes its tool calls as `<｜DSML｜ calls>`; the server must return them as tool calls."""
import ast
import dataclasses
import importlib
import json
import sys
import types
import unittest
from pathlib import Path

DSML = "｜DSML｜"


@dataclasses.dataclass(frozen=True)
class ParserSpec:
    name: str
    template_markers: tuple
    priority: int = 100


def decode(value, is_string):
    # The rule of mlx_vlm/tools/parsers/deepseek_v4.py (0.8.5 and 0.8.6).
    if is_string == "true":
        return value
    try:
        return json.loads(value)
    except ValueError:
        return value


class DeepseekV41ToolCallTests(unittest.TestCase):
    def setUp(self):
        source = Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay/nativ_server.py"
        node = next(n for n in ast.parse(source.read_text()).body
                    if isinstance(n, ast.FunctionDef) and n.name == "install_deepseek_v41_tool_parser")
        namespace = {}
        exec(compile(ast.Module(body=[node], type_ignores=[]), str(source), "exec"), namespace)
        v4 = ParserSpec("deepseek_v4", ((f"<{DSML}tool_calls>",),))
        self.registry = types.SimpleNamespace(ParserSpec=ParserSpec, SPECS=(v4,), _BY_NAME={v4.name: v4})
        self.addCleanup(sys.modules.pop, "mlx_vlm.tools.parsers.deepseek_v41", None)
        for _ in range(2):
            namespace["install_deepseek_v41_tool_parser"](self.registry, types.SimpleNamespace(DSML=DSML, _decode_value=decode))
        self.parser = sys.modules["mlx_vlm.tools.parsers.deepseek_v41"]

    def test_the_call_the_model_wrote_is_parsed(self):
        # What the model answered on the test server on 2026-12-21, returned then as plain text.
        text = f'<{DSML} calls>\n<{DSML} invoke name="list_files">\n\n</{DSML} invoke>\n</{DSML} calls>'
        self.assertEqual(self.parser.parse_tool_call(text), [dict(name="list_files", arguments={})])

    def test_string_and_json_parameters_and_two_calls(self):
        text = (f'<{DSML} calls>\n<{DSML} invoke name="read_file">\n'
                f'<{DSML} parameter name="name" string="true">facturen.csv</{DSML} parameter>\n'
                f'<{DSML} parameter name="lines" string="false">3</{DSML} parameter>\n</{DSML} invoke>\n'
                f'<{DSML} invoke name="save_total">\n<{DSML} parameter name="amount" string="false">500.0</{DSML} parameter>\n'
                f'</{DSML} invoke>\n</{DSML} calls>')
        self.assertEqual(self.parser.parse_tool_call(text), [
            dict(name="read_file", arguments={"name": "facturen.csv", "lines": 3}),
            dict(name="save_total", arguments={"amount": 500.0})])

    def test_text_without_a_call_and_a_repeated_parameter_are_refused(self):
        with self.assertRaises(ValueError):
            self.parser.parse_tool_call("Het totaal is 500.")
        twice = f'<{DSML} parameter name="a" string="true">1</{DSML} parameter>'
        with self.assertRaises(ValueError):
            self.parser.parse_tool_call(f'<{DSML} invoke name="f">{twice}{twice}</{DSML} invoke>')

    def test_the_registry_finds_it_once_and_keeps_v4(self):
        self.assertEqual([spec.name for spec in self.registry.SPECS], ["deepseek_v4", "deepseek_v41"])
        self.assertEqual(self.registry._BY_NAME["deepseek_v41"].template_markers, ((f"<{DSML} calls>",),))
        self.assertEqual((self.parser.tool_call_start, self.parser.tool_call_end), (f"<{DSML} calls>", f"</{DSML} calls>"))
        # The registry loads a parser with import_module: it must find this one.
        self.assertIs(importlib.import_module("mlx_vlm.tools.parsers.deepseek_v41"), self.parser) if "mlx_vlm" in sys.modules else None


if __name__ == "__main__":
    unittest.main()
