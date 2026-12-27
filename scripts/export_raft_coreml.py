#!/usr/bin/env python3
"""Export torchvision RAFT-Large (C_T_SKHT_V2, BSD 3-Clause) into 4 Core ML FP16 .mlmodelc modules.

Architecture (Hybrid Core ML ANE + Metal Correlation Lookup):
  - raft_features.mlmodelc : (1, 3, H, W) -> f (g0/16), g0, g1, g2, g3
  - raft_context.mlmodelc  : (1, 3, H, W) -> hidden (1, 128, H/8, W/8), context (1, 128, H/8, W/8)
  - raft_update.mlmodelc   : hidden, context, similar (1, 324, H/8, W/8), flow -> new_hidden, new_flow
  - raft_finish.mlmodelc   : hidden, flow -> full (1, 2, H, W) [Core ML friendly 4D/5D convex upsampling]

Default target: 768x768 fixed bucket (macOS 14+, mlprogram FP16, ~10.6 MB total).

Usage:
  python3 ViewStereo/scripts/export_raft_coreml.py \
      --width 768 --height 768 \
      --output ViewStereo/Sources/ViewStereo/Resources/RAFT768
"""

import argparse
import shutil
import subprocess
import tempfile
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
from torchvision.models.optical_flow import Raft_Large_Weights, raft_large
from torchvision.models.optical_flow._utils import upsample_flow


class RAFTFeaturesModule(nn.Module):
    def __init__(self, raft: nn.Module):
        super().__init__()
        self.features = raft.feature_encoder

    def forward(self, a: torch.Tensor):
        g0 = self.features(a)
        g1 = F.avg_pool2d(g0, 2, 2)
        g2 = F.avg_pool2d(g1, 2, 2)
        g3 = F.avg_pool2d(g2, 2, 2)
        return g0 / 16.0, g0, g1, g2, g3


class RAFTContextModule(nn.Module):
    def __init__(self, raft: nn.Module):
        super().__init__()
        self.context = raft.context_encoder

    def forward(self, a: torch.Tensor):
        c = self.context(a)
        return torch.tanh(c[:, :128]), torch.relu(c[:, 128:])


class RAFTUpdateModule(nn.Module):
    def __init__(self, raft: nn.Module):
        super().__init__()
        self.update = raft.update_block

    def forward(
        self,
        hidden: torch.Tensor,
        context: torch.Tensor,
        similar: torch.Tensor,
        flow: torch.Tensor,
    ):
        new_hidden, delta = self.update(hidden, context, similar, flow)
        return new_hidden, flow + delta


class RAFTFinishModule(nn.Module):
    """Mathematically identical 4D/5D Core ML friendly convex 8x flow upsampling."""

    def __init__(self, raft: nn.Module):
        super().__init__()
        self.mask = raft.mask_predictor
        kernel = torch.zeros(18, 1, 3, 3)
        idx = 0
        for _ in range(2):
            for r in range(3):
                for c in range(3):
                    kernel[idx, 0, r, c] = 1.0
                    idx += 1
        self.register_buffer("unfold_kernel", kernel)

    def forward(self, hidden: torch.Tensor, flow: torch.Tensor):
        up_mask = self.mask(hidden)
        up_mask = torch.unflatten(up_mask, 1, (9, 64))
        up_mask = torch.softmax(up_mask, dim=1)

        unfolded = F.conv2d(flow * 8.0, self.unfold_kernel, padding=1, groups=2)
        uf_x = unfolded[:, 0:9, :, :].unsqueeze(2)
        uf_y = unfolded[:, 9:18, :, :].unsqueeze(2)

        out_x = F.pixel_shuffle(torch.sum(up_mask * uf_x, dim=1), 8)
        out_y = F.pixel_shuffle(torch.sum(up_mask * uf_y, dim=1), 8)
        return torch.cat([out_x, out_y], dim=1)


def dir_size_bytes(path: Path) -> int:
    if path.is_file():
        return path.stat().st_size
    return sum(p.stat().st_size for p in path.rglob("*") if p.is_file())


def verify_finish_equivalence(raft: nn.Module, h8: int, w8: int) -> None:
    torch.manual_seed(0)
    hidden = torch.randn(1, 128, h8, w8)
    flow = torch.randn(1, 2, h8, w8) * 5.0
    fin = RAFTFinishModule(raft).eval()
    with torch.no_grad():
        ref = upsample_flow(flow, raft.mask_predictor(hidden))
        got = fin(hidden, flow)
    max_diff = (ref - got).abs().max().item()
    print(f"[Verify] RAFTFinishModule vs torchvision upsample_flow max_abs_diff = {max_diff:.2e}")
    if max_diff >= 1e-4:
        raise RuntimeError(f"RAFTFinishModule mismatch: {max_diff}")


def export_module(
    module: nn.Module,
    example_inputs: tuple,
    input_specs: list,
    output_names: list[str],
    output_dir: Path,
    name: str,
    tmp_dir: Path,
) -> Path:
    module.eval()
    with torch.no_grad():
        traced = torch.jit.trace(module, example_inputs)

    mlmodel = ct.convert(
        traced,
        inputs=input_specs,
        outputs=[ct.TensorType(name=n, dtype=np.float32) for n in output_names],
        minimum_deployment_target=ct.target.macOS14,
        compute_precision=ct.precision.FLOAT16,
        convert_to="mlprogram",
    )
    mlmodel.author = "torchvision (BSD 3-Clause) / StereoStudio Core ML Conversion"
    mlmodel.license = "BSD 3-Clause License (torchvision RAFT-Large C_T_SKHT_V2)"
    mlmodel.short_description = f"RAFT-Large optical flow sub-module: {name}"

    pkg_path = tmp_dir / f"{name}.mlpackage"
    if pkg_path.exists():
        shutil.rmtree(pkg_path)
    mlmodel.save(str(pkg_path))

    compiled_path = output_dir / f"{name}.mlmodelc"
    if compiled_path.exists():
        shutil.rmtree(compiled_path)

    subprocess.run(
        ["xcrun", "coremlcompiler", "compile", str(pkg_path), str(output_dir)],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    return compiled_path


def main() -> None:
    parser = argparse.ArgumentParser(description="Export torchvision raft_large to 4 Core ML FP16 .mlmodelc modules.")
    parser.add_argument("--width", type=int, default=768, help="Bucket width (multiple of 64, >= 128)")
    parser.add_argument("--height", type=int, default=768, help="Bucket height (multiple of 64, >= 128)")
    parser.add_argument(
        "--output",
        type=Path,
        default=Path(__file__).resolve().parent.parent / "Sources" / "ViewStereo" / "Resources" / "RAFT768",
        help="Output directory for compiled .mlmodelc modules",
    )
    args = parser.parse_args()

    width, height = args.width, args.height
    if width < 128 or height < 128 or (width % 64 != 0) or (height % 64 != 0):
        raise ValueError(f"width and height must be multiples of 64 and >= 128, got {width}x{height}")

    h8, w8 = height // 8, width // 8
    args.output.mkdir(parents=True, exist_ok=True)

    print(f"Loading torchvision raft_large (Raft_Large_Weights.C_T_SKHT_V2) for {width}x{height}...")
    raft = raft_large(weights=Raft_Large_Weights.C_T_SKHT_V2).eval()
    verify_finish_equivalence(raft, h8, w8)

    a_ex = torch.rand(1, 3, height, width) * 2.0 - 1.0
    hidden_ex = torch.randn(1, 128, h8, w8)
    context_ex = torch.randn(1, 128, h8, w8)
    similar_ex = torch.randn(1, 324, h8, w8)
    flow_ex = torch.zeros(1, 2, h8, w8)

    specs = [
        (
            "raft_features",
            RAFTFeaturesModule(raft),
            (a_ex,),
            [ct.TensorType(name="a", shape=a_ex.shape, dtype=np.float32)],
            ["f", "g0", "g1", "g2", "g3"],
        ),
        (
            "raft_context",
            RAFTContextModule(raft),
            (a_ex,),
            [ct.TensorType(name="a", shape=a_ex.shape, dtype=np.float32)],
            ["hidden", "context"],
        ),
        (
            "raft_update",
            RAFTUpdateModule(raft),
            (hidden_ex, context_ex, similar_ex, flow_ex),
            [
                ct.TensorType(name="hidden", shape=hidden_ex.shape, dtype=np.float32),
                ct.TensorType(name="context", shape=context_ex.shape, dtype=np.float32),
                ct.TensorType(name="similar", shape=similar_ex.shape, dtype=np.float32),
                ct.TensorType(name="flow", shape=flow_ex.shape, dtype=np.float32),
            ],
            ["new_hidden", "new_flow"],
        ),
        (
            "raft_finish",
            RAFTFinishModule(raft),
            (hidden_ex, flow_ex),
            [
                ct.TensorType(name="hidden", shape=hidden_ex.shape, dtype=np.float32),
                ct.TensorType(name="flow", shape=flow_ex.shape, dtype=np.float32),
            ],
            ["full"],
        ),
    ]

    total_bytes = 0
    with tempfile.TemporaryDirectory(prefix="raft_coreml_export_") as td:
        tmp_dir = Path(td)
        for name, mod, ex, ins, outs in specs:
            mlc = export_module(mod, ex, ins, outs, args.output, name, tmp_dir)
            sz = dir_size_bytes(mlc)
            total_bytes += sz
            print(f"  {name:15s}: {sz / 1e6:6.2f} MB -> {mlc}")

    print(f"[DONE] Total compiled size ({width}x{height}): {total_bytes / 1e6:.2f} MB ({total_bytes:,} bytes)")


if __name__ == "__main__":
    main()
