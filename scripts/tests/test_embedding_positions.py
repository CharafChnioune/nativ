"""A text embedded after a picture must not inherit the picture's positions (mlx-vlm 0.8.3)."""
import ast
from pathlib import Path
from types import SimpleNamespace
import unittest


class EmbeddingPositionsTests(unittest.TestCase):
    def setUp(self):
        source = Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay/nativ_server.py"
        node = next(node for node in ast.parse(source.read_text()).body
                    if isinstance(node, ast.FunctionDef) and node.name == "install_fresh_embedding_positions")
        namespace = {}
        exec(compile(ast.Module(body=[node], type_ignores=[]), str(source), "exec"), namespace)
        self.install = namespace["install_fresh_embedding_positions"]

    def test_every_embedding_call_starts_without_cached_positions(self):
        seen = []

        def embed(model, processor, texts):
            seen.append(("text", model.language_model._position_ids, model.language_model._rope_deltas))
            model.language_model._position_ids = "text positions"
            return texts

        def embed_images(model, processor, urls):
            seen.append(("picture", model.language_model._position_ids, model.language_model._rope_deltas))
            model.language_model._position_ids = "picture grid"
            model.language_model._rope_deltas = "picture deltas"
            return urls

        embeddings = SimpleNamespace(_embed=embed, _embed_images=embed_images)
        model = SimpleNamespace(language_model=SimpleNamespace(_position_ids=None, _rope_deltas=None))

        self.install(embeddings)
        wrapped = embeddings._embed
        self.install(embeddings)
        self.assertIs(embeddings._embed, wrapped, "installing twice must not wrap twice")

        self.assertEqual(embeddings._embed_images(model, None, ["picture"]), ["picture"])
        self.assertEqual(embeddings._embed(model, None, ["question"]), ["question"])
        self.assertEqual(seen, [("picture", None, None), ("text", None, None)])

    def test_models_without_a_position_cache_are_left_alone(self):
        embeddings = SimpleNamespace(_embed=lambda model, processor, texts: model,
                                     _embed_images=lambda model, processor, urls: model)
        self.install(embeddings)
        plain = SimpleNamespace()
        self.assertIs(embeddings._embed(plain, None, []), plain)
        dual_encoder = SimpleNamespace(language_model=SimpleNamespace())
        embeddings._embed_images(dual_encoder, None, [])
        self.assertFalse(hasattr(dual_encoder.language_model, "_position_ids"))

    def test_a_runtime_without_these_functions_is_reported_not_patched(self):
        with self.assertRaises(AttributeError):
            self.install(SimpleNamespace())


if __name__ == "__main__":
    unittest.main()
