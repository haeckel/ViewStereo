#!/usr/bin/env python3
"""
DDColor-Large (ConvNeXt-Large, artistic / modelscope) -> Core ML (.mlpackage / .mlmodelc) 変換スクリプト。
ViewStereo の StereoColorizer.swift と完全互換の I/O:
  - 入力: input_luma [1, 1, 512, 512] Float32 (Lab L / 100.0 in [0, 1])
  - 出力: output_ab  [1, 2, 512, 512] Float32 (Lab a, b / 110.0 in [-1, 1])
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
import types

import coremltools as ct
import numpy as np
import torch
import torch.nn as nn

# cv2 依存を回避しつつ basicsr.archs.ddcolor_arch をロード
sys.path.insert(0, "/tmp/DDColor")


class _DummyRegistry:
    def register(self):
        return lambda cls: cls


basicsr_pkg = types.ModuleType("basicsr")
basicsr_pkg.__path__ = ["/tmp/DDColor/basicsr"]
basicsr_archs = types.ModuleType("basicsr.archs")
basicsr_archs.__path__ = ["/tmp/DDColor/basicsr/archs"]
basicsr_utils = types.ModuleType("basicsr.utils")
basicsr_utils.__path__ = ["/tmp/DDColor/basicsr/utils"]
basicsr_reg = types.ModuleType("basicsr.utils.registry")
basicsr_reg.ARCH_REGISTRY = _DummyRegistry()
sys.modules["basicsr"] = basicsr_pkg
sys.modules["basicsr.archs"] = basicsr_archs
sys.modules["basicsr.utils"] = basicsr_utils
sys.modules["basicsr.utils.registry"] = basicsr_reg

from basicsr.archs.ddcolor_arch import DDColor


class TraceableMultiheadAttention(nn.Module):
    """Core ML 変換互換の純粋な MultiheadAttention (nn.MultiheadAttention から重みを完全継承)"""

    def __init__(self, orig: nn.MultiheadAttention):
        super().__init__()
        self.embed_dim = orig.embed_dim
        self.num_heads = orig.num_heads
        self.head_dim = self.embed_dim // self.num_heads
        self.scale = float(self.head_dim) ** -0.5
        self.batch_first = orig.batch_first

        self.in_proj_weight = nn.Parameter(orig.in_proj_weight.detach().clone())
        self.in_proj_bias = nn.Parameter(orig.in_proj_bias.detach().clone()) if orig.in_proj_bias is not None else None
        self.out_proj = nn.Linear(self.embed_dim, self.embed_dim, bias=(orig.out_proj.bias is not None))
        self.out_proj.weight = nn.Parameter(orig.out_proj.weight.detach().clone())
        if orig.out_proj.bias is not None:
            self.out_proj.bias = nn.Parameter(orig.out_proj.bias.detach().clone())

    def forward(self, query, key, value, key_padding_mask=None, need_weights=True, attn_mask=None, average_attn_weights=True, is_causal=False):
        if self.batch_first:
            q_in, k_in, v_in = query, key, value
        else:
            q_in = query.transpose(0, 1)
            k_in = key.transpose(0, 1)
            v_in = value.transpose(0, 1)

        B, L, E = q_in.shape
        S = k_in.shape[1]
        H = self.num_heads
        D = self.head_dim

        w_q, w_k, w_v = self.in_proj_weight.chunk(3, dim=0)
        if self.in_proj_bias is not None:
            b_q, b_k, b_v = self.in_proj_bias.chunk(3, dim=0)
        else:
            b_q = b_k = b_v = None

        q = nn.functional.linear(q_in, w_q, b_q).reshape(B, L, H, D).permute(0, 2, 1, 3)
        k = nn.functional.linear(k_in, w_k, b_k).reshape(B, S, H, D).permute(0, 2, 1, 3)
        v = nn.functional.linear(v_in, w_v, b_v).reshape(B, S, H, D).permute(0, 2, 1, 3)

        scores = torch.matmul(q, k.transpose(-2, -1)) * self.scale
        if attn_mask is not None:
            if attn_mask.dtype == torch.bool:
                scores = scores.masked_fill(attn_mask, float("-1e9"))
            else:
                scores = scores + attn_mask
        attn = torch.softmax(scores, dim=-1)
        out = torch.matmul(attn, v).permute(0, 2, 1, 3).reshape(B, L, E)
        out = self.out_proj(out)
        if not self.batch_first:
            out = out.transpose(0, 1)
        return out, None


def replace_multihead_attention(module: nn.Module) -> None:
    for name, child in list(module.named_children()):
        if isinstance(child, nn.MultiheadAttention):
            setattr(module, name, TraceableMultiheadAttention(child))
        else:
            replace_multihead_attention(child)


class DDColorLumaToABWrapper(nn.Module):
    """Lab L/100 [0,1] (1ch) -> Lab(L,0,0) sRGB (3ch) -> DDColor -> ab/110 [-1,1] (2ch)"""

    def __init__(self, core: DDColor):
        super().__init__()
        self.core = core

    def forward(self, input_luma: torch.Tensor) -> torch.Tensor:
        # L in [0, 100]
        L = torch.clamp(input_luma, 0.0, 1.0) * 100.0
        # Lab (L, 0, 0) -> linear Y (D65)
        fy = (L + 16.0) / 116.0
        y_lin = torch.where(L > 7.9996248, fy * fy * fy, L / 903.3)
        y_lin = torch.clamp(y_lin, 0.0, 1.0)
        # linear Y -> sRGB [0, 1]
        srgb = torch.where(
            y_lin <= 0.0031308,
            12.92 * y_lin,
            1.055 * torch.pow(torch.clamp(y_lin, min=1e-6), 1.0 / 2.4) - 0.055,
        )
        srgb = torch.clamp(srgb, 0.0, 1.0)
        rgb3 = srgb.repeat(1, 3, 1, 1)
        out_ab = self.core(rgb3)  # [1, 2, H, W] in ~[-110, 110]
        return torch.clamp(out_ab / 110.0, -1.0, 1.0)


def load_ddcolor(snapshot_dir: str) -> DDColor:
    with open(os.path.join(snapshot_dir, "config.json")) as f:
        cfg = json.load(f)
    model = DDColor(
        encoder_name=cfg["encoder_name"],
        decoder_name=cfg["decoder_name"],
        input_size=tuple(cfg["input_size"]),
        num_output_channels=cfg["num_output_channels"],
        last_norm=cfg["last_norm"],
        do_normalize=cfg["do_normalize"],
        num_queries=cfg["num_queries"],
        num_scales=cfg["num_scales"],
        dec_layers=cfg["dec_layers"],
        encoder_from_pretrain=False,
    )
    state = torch.load(os.path.join(snapshot_dir, "pytorch_model.bin"), map_location="cpu", weights_only=False)
    if "params" in state:
        state = state["params"]
    model.load_state_dict(state, strict=False)
    model.eval()
    return model


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--snapshot-dir",
        default="/Users/okano/.cache/huggingface/hub/models--piddnad--ddcolor_artistic/snapshots/aa10f72fffc89a6658e37b48556050b4d9a26f63",
    )
    parser.add_argument("--size", type=int, default=512)
    parser.add_argument("--precision", choices=["fp16", "fp32"], default="fp16")
    parser.add_argument(
        "--output",
        default="/Users/okano/マイドライブ/DEV/ViewStereo/tools/StereoColorizer.mlpackage",
    )
    parser.add_argument(
        "--compile-to",
        default="/Users/okano/マイドライブ/DEV/ViewStereo/Sources/ViewStereo/Resources",
    )
    args = parser.parse_args()

    print(f"Loading DDColor-Large from {args.snapshot_dir} ...")
    core = load_ddcolor(args.snapshot_dir)
    replace_multihead_attention(core)
    wrapper = DDColorLumaToABWrapper(core).eval()

    example = torch.rand(1, 1, args.size, args.size, dtype=torch.float32)
    print("Tracing TorchScript...")
    with torch.no_grad():
        pt_out = wrapper(example).numpy()
        traced = torch.jit.trace(wrapper, example, check_trace=False)

    print(f"Converting to Core ML ({args.precision})...")
    compute_prec = ct.precision.FLOAT16 if args.precision == "fp16" else ct.precision.FLOAT32
    mlmodel = ct.convert(
        traced,
        inputs=[ct.TensorType(name="input_luma", shape=(1, 1, args.size, args.size), dtype=np.float32)],
        outputs=[ct.TensorType(name="output_ab", dtype=np.float32)],
        minimum_deployment_target=ct.target.macOS14,
        compute_precision=compute_prec,
    )
    mlmodel.author = "ViewStereo (DDColor-Large Artistic ICCV2023)"
    mlmodel.short_description = (
        f"DDColor ConvNeXt-Large Artistic Lab chrominance prediction model ({args.precision.upper()}) "
        "for archival stereoview colorization."
    )

    if os.path.exists(args.output):
        shutil.rmtree(args.output)
    mlmodel.save(args.output)
    print(f"Saved mlpackage: {args.output}")

    # 数値一致検証
    print("Verifying Core ML vs PyTorch output...")
    cm_out = mlmodel.predict({"input_luma": example.numpy()})["output_ab"]
    diff = np.abs(pt_out - cm_out)
    print(f"  max_abs_diff={diff.max():.5f}, mean_abs_diff={diff.mean():.5f}")

    # コンパイル (.mlmodelc)
    if args.compile_to:
        out_mlmodelc = os.path.join(args.compile_to, "StereoColorizer.mlmodelc")
        if os.path.exists(out_mlmodelc):
            shutil.rmtree(out_mlmodelc)
        print(f"Compiling to {out_mlmodelc} ...")
        subprocess.run(
            ["xcrun", "coremlcompiler", "compile", args.output, args.compile_to],
            check=True,
        )
        print("Compiled successfully!")


if __name__ == "__main__":
    main()
