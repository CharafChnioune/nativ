"""The picture page's "Auto" shows a model folder's own steps and guidance before mlx-vlm's family default."""
import ast
from pathlib import Path
from types import SimpleNamespace
import unittest


class FolderImageDefaultsTests(unittest.TestCase):
    def test_a_folder_with_its_own_defaults_wins_and_any_other_model_keeps_the_library_answer(self):
        source = Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay/nativ_server.py"
        node = next(node for node in ast.parse(source.read_text()).body
                    if isinstance(node, ast.FunctionDef) and node.name == "install_folder_image_defaults")
        namespace = {}
        exec(compile(ast.Module(body=[node], type_ignores=[]), str(source), "exec"), namespace)
        asked = []
        app = SimpleNamespace(ImageSamplingDefaults=lambda steps, guidance: ("own", steps, guidance),
                              resolve_image_defaults=lambda model, task="generate": asked.append((model, task)) or ("library", 30, 1.0))
        own = lambda model: (8, 1.0) if model == "/models/turbo" else None
        namespace["install_folder_image_defaults"](app, own)
        namespace["install_folder_image_defaults"](app, own)  # a second install must not wrap twice
        self.assertEqual(app.resolve_image_defaults("/models/turbo"), ("own", 8, 1.0))
        self.assertEqual(app.resolve_image_defaults("org/name", task="edit"), ("library", 30, 1.0))
        self.assertEqual(asked, [("org/name", "edit")])


if __name__ == "__main__":
    unittest.main()
