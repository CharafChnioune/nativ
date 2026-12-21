"""An expert layer that reads from disk must give DeepSeek V4.1 what its resident layer gives.

Runs with the app's Python (it needs mlx-vlm); skipped elsewhere.
"""
import ast
import importlib.util
import unittest
from pathlib import Path

HAVE_MLX_VLM = importlib.util.find_spec("mlx_vlm") is not None


@unittest.skipUnless(HAVE_MLX_VLM, "needs mlx-vlm")
class OffloadedRouteWeightTests(unittest.TestCase):
    EXPERTS, ROUTES_PER_TOKEN, HIDDEN, INNER = 32, 2, 64, 32

    def setUp(self):
        import mlx.core as mx
        import mlx.nn as nn
        from mlx_vlm import moe_offload
        from mlx_vlm.models import switch_layers
        from mlx_vlm.models.deepseek_v41.language import DeepseekV41SwiGLU, DeepseekV41SwitchGLU

        self.mx = mx
        source = Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay/nativ_server.py"
        node = next(n for n in ast.parse(source.read_text()).body
                    if isinstance(n, ast.FunctionDef) and n.name == "install_offloaded_route_weights")
        namespace = {}
        exec(compile(ast.Module(body=[node], type_ignores=[]), str(source), "exec"), namespace)

        mx.random.seed(4)
        resident = DeepseekV41SwitchGLU(self.HIDDEN, self.INNER, self.EXPERTS, activation=DeepseekV41SwiGLU(10.0))
        nn.quantize(resident, group_size=32, bits=4, mode="mxfp4")  # the packing of the model's experts
        self.resident = resident

        class Store:  # what mlx_vlm.moe_offload.ExpertStore hands out, from the resident layer's own tensors
            num_experts = self.EXPERTS

            def get_many(self, layer_id, needed):
                return {int(j): tuple((getattr(resident, p).weight[int(j)], getattr(resident, p).scales[int(j)], None)
                                      for p in ("gate_proj", "up_proj", "down_proj")) for j in needed}

            get_all = get_many

            def global_scale(self, layer_id, j, projection):
                return None, False

        quant = (32, 4, "mxfp4")
        holder = nn.Module()
        holder.switch_mlp = switch_layers.OffloadedSwitchGLU(Store(), 0, quant, quant, quant, activation=resident.activation)
        # Install around a stand-in for the library's patch_model, which needs a folder on disk.
        library, installed = moe_offload.patch_model, getattr(moe_offload, "_nativ_route_weights_installed", False)
        self.addCleanup(setattr, moe_offload, "patch_model", library)
        self.addCleanup(setattr, moe_offload, "_nativ_route_weights_installed", installed)
        moe_offload.patch_model, moe_offload._nativ_route_weights_installed = (lambda model, *a, **k: "store"), False
        for _ in range(2):
            namespace["install_offloaded_route_weights"](moe_offload, switch_layers)
        self.assertEqual(moe_offload.patch_model(holder), "store")
        self.offloaded = holder.switch_mlp
        self.plain = switch_layers.OffloadedSwitchGLU

    def routes(self, tokens, spread):
        mx = self.mx
        x = mx.random.normal((1, tokens, self.HIDDEN)).astype(mx.bfloat16)
        # Most routes go to the first experts, so later groups of experts get few and the library pads them.
        inds = (mx.random.randint(0, self.EXPERTS, (1, tokens, self.ROUTES_PER_TOKEN)) // spread).astype(mx.uint32)
        weights = mx.random.uniform(0.2, 3.0, (1, tokens, self.ROUTES_PER_TOKEN))
        return x, inds, weights

    def test_the_layer_is_swapped_and_equals_the_resident_layer(self):
        mx = self.mx
        self.assertIsNot(type(self.offloaded), self.plain)
        for tokens, spread in ((1, 1), (5, 1), (40, 1), (70, 1), (70, 3)):
            x, inds, weights = self.routes(tokens, spread)
            if spread > 1:
                inds = mx.where(mx.arange(tokens)[None, :, None] % 9 == 0, inds * spread, inds)
            want = self.resident(x, inds, weights).astype(mx.float32)
            got = self.offloaded(x, inds, weights).astype(mx.float32)
            unweighted = self.offloaded(x, inds, mx.ones_like(weights)).astype(mx.float32)
            scale = mx.abs(want).max().item()
            self.assertEqual(want.shape, got.shape)
            # Measured: exactly equal. An affine packing differs by a few percent through other kernels.
            self.assertLess(mx.abs(want - got).max().item(), 0.001 * scale, (tokens, spread))
            self.assertGreater(mx.abs(want - unweighted).max().item(), 0.1 * scale, (tokens, spread))

    def test_another_models_layer_is_left_alone(self):
        import mlx.nn as nn
        from mlx_vlm import moe_offload

        holder = nn.Module()
        holder.switch_mlp = self.plain(None, 0, None, None, None, activation=nn.SiLU())
        moe_offload.patch_model(holder)
        self.assertIs(type(holder.switch_mlp), self.plain)


if __name__ == "__main__":
    unittest.main()
