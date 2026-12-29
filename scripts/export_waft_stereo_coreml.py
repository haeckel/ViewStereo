#!/usr/bin/env python3
"""Reproducible Core ML FP16 exporter for WAFT-Stereo (SynLarge/DAv2S-4, BSD 3-Clause).

Converts princeton-vl/WAFT-Stereo (SynLarge/DAv2S-4.pth, Depth Anything V2 Small Apache 2.0 base)
into a clean, static-shape Core ML FP16 `.mlpackage` and GitHub Releases `.mlpackage.zip` archive
with verified SHA-256 digest.

Compliance notes:
  - Only `SynLarge/DAv2S-4.pth` (BSD 3-Clause, DAv2-Small Apache 2.0 base) is supported.
  - Non-commercial `DAv2B` / `DAv2L` (CC-BY-NC-4.0) and `WAFT-Stereo/demo/` (NVIDIA research-only)
    are intentionally excluded.

Usage:
  python3 ViewStereo/scripts/export_waft_stereo_coreml.py \
      --size 640 \
      --waft-src /tmp/waft-export/waft_src \
      --checkpoint /tmp/waft-export/DAv2S-4.pth \
      --output-dir /tmp/waft-stereo-release
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
import types
import urllib.request
from pathlib import Path
from typing import Tuple
from unittest.mock import patch

import coremltools as ct
import numpy as np
import timm
import torch
import torch.nn as nn
import torch.nn.functional as F

WAFT_GITHUB_API_TREE = "https://api.github.com/repos/princeton-vl/WAFT-Stereo/git/trees/main?recursive=1"
WAFT_GITHUB_RAW_BASE = "https://raw.githubusercontent.com/princeton-vl/WAFT-Stereo/main/"
WAFT_HF_DAV2S_URL = "https://huggingface.co/MemorySlices/WAFT-Stereo/resolve/main/SynLarge/DAv2S-4.pth"
ALLOWED_SOURCE_PREFIXES = (
    "algorithms/",
    "model/",
    "thirdparty/DepthAnythingV2/",
    "bridgedepth/config/",
    "configs/SynLarge/DAv2S-4.yaml",
)


def fetch_waft_sources_excluding_demo(dest_dir: Path) -> None:
    """Download only BSD-3-Clause model/config files from princeton-vl/WAFT-Stereo (never demo/)."""
    req = urllib.request.Request(WAFT_GITHUB_API_TREE, headers={"User-Agent": "StereoStudio-Exporter/1.0"})
    with urllib.request.urlopen(req) as resp:
        tree = json.load(resp)["tree"]
    files = [it["path"] for it in tree if it["type"] == "blob" and it["path"].startswith(ALLOWED_SOURCE_PREFIXES)]
    assert files and all(not f.startswith("demo/") for f in files)
    for rel in files:
        out_path = dest_dir / rel
        out_path.parent.mkdir(parents=True, exist_ok=True)
        urllib.request.urlretrieve(WAFT_GITHUB_RAW_BASE + rel, str(out_path))
    print(f"[Fetch] Downloaded {len(files)} WAFT-Stereo source files to {dest_dir} (demo/ excluded)")


def ensure_waft_src_on_path(waft_src_dir: Path) -> None:
    src = str(waft_src_dir.resolve())
    if src not in sys.path:
        sys.path.insert(0, src)
    if "cv2" not in sys.modules:
        sys.modules["cv2"] = types.SimpleNamespace(INTER_AREA=3, INTER_CUBIC=2, INTER_LINEAR=1, BORDER_CONSTANT=0)


class _PlainAdd(nn.Module):
    def add(self, a: torch.Tensor, b: torch.Tensor) -> torch.Tensor:
        return a + b


def _patch_coreml_ops(module: nn.Module) -> None:
    for child in module.modules():
        if hasattr(child, "skip_add") and isinstance(child.skip_add, nn.quantized.FloatFunctional):
            child.skip_add = _PlainAdd()
        if hasattr(child, "fused_attn"):
            child.fused_attn = False


class _StaticFeatureFusionBlock(nn.Module):
    def __init__(self, orig: nn.Module, out_h: int, out_w: int):
        super().__init__()
        self.out_h = out_h
        self.out_w = out_w
        self.align_corners = orig.align_corners
        self.resConfUnit1 = copy.deepcopy(orig.resConfUnit1)
        self.resConfUnit2 = copy.deepcopy(orig.resConfUnit2)
        self.out_conv = copy.deepcopy(orig.out_conv)
        _patch_coreml_ops(self)

    def forward(self, x0: torch.Tensor, x1: torch.Tensor | None = None) -> torch.Tensor:
        out = x0
        if x1 is not None:
            out = out + self.resConfUnit1(x1)
        out = self.resConfUnit2(out)
        out = F.interpolate(out, size=(self.out_h, self.out_w), mode="bilinear", align_corners=self.align_corners)
        return self.out_conv(out)


class _StaticUpsampleFeats(nn.Module):
    def __init__(self, orig: nn.Module, level_hw: list[Tuple[int, int]]):
        super().__init__()
        self.scratch = copy.deepcopy(orig.scratch)
        self.level_hw = level_hw
        self.refine = nn.ModuleList([
            _StaticFeatureFusionBlock(orig.refine[i], level_hw[i][0], level_hw[i][1])
            for i in range(len(orig.refine))
        ])

    def forward(self, feats: list[torch.Tensor]) -> torch.Tensor:
        out_rn = [self.scratch[i](feats[i]) for i in range(len(feats))]
        n = len(out_rn)
        cur = self.refine[n - 1](out_rn[n - 1], None)
        for i in range(n - 2, -1, -1):
            up_h, up_w = self.level_hw[i]
            up_feat = F.interpolate(cur, size=(up_h, up_w), mode="bilinear", align_corners=True)
            cur = self.refine[i](out_rn[i], up_feat)
        return cur


class _StaticDINOv2Block(nn.Module):
    def __init__(self, orig_blk: nn.Module, num_tokens: int, dim: int):
        super().__init__()
        self.num_tokens = num_tokens
        self.dim = dim
        self.num_heads = orig_blk.attn.num_heads
        self.head_dim = dim // self.num_heads
        self.scale = float(orig_blk.attn.scale)
        self.norm1 = copy.deepcopy(orig_blk.norm1)
        self.qkv = copy.deepcopy(orig_blk.attn.qkv)
        self.proj = copy.deepcopy(orig_blk.attn.proj)
        self.ls1 = copy.deepcopy(orig_blk.ls1)
        self.norm2 = copy.deepcopy(orig_blk.norm2)
        self.mlp = copy.deepcopy(orig_blk.mlp)
        self.ls2 = copy.deepcopy(orig_blk.ls2)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        y = self.norm1(x)
        qkv = self.qkv(y).reshape(2, self.num_tokens, 3, self.num_heads, self.head_dim).permute(2, 0, 3, 1, 4)
        attn = ((qkv[0] * self.scale) @ qkv[1].transpose(-2, -1)).softmax(dim=-1)
        y = (attn @ qkv[2]).transpose(1, 2).reshape(2, self.num_tokens, self.dim)
        x = x + self.ls1(self.proj(y))
        x = x + self.ls2(self.mlp(self.norm2(x)))
        return x


class _StaticTimmBlock(nn.Module):
    def __init__(self, orig_blk: nn.Module, num_tokens: int, dim: int):
        super().__init__()
        self.num_tokens = num_tokens
        self.dim = dim
        self.num_heads = orig_blk.attn.num_heads
        self.head_dim = dim // self.num_heads
        self.scale = float(orig_blk.attn.scale)
        self.norm1 = copy.deepcopy(orig_blk.norm1)
        self.qkv = copy.deepcopy(orig_blk.attn.qkv)
        self.q_norm = copy.deepcopy(orig_blk.attn.q_norm)
        self.k_norm = copy.deepcopy(orig_blk.attn.k_norm)
        self.proj = copy.deepcopy(orig_blk.attn.proj)
        self.ls1 = copy.deepcopy(orig_blk.ls1)
        self.norm2 = copy.deepcopy(orig_blk.norm2)
        self.mlp = copy.deepcopy(orig_blk.mlp)
        self.ls2 = copy.deepcopy(orig_blk.ls2)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        y = self.norm1(x)
        qkv = self.qkv(y).reshape(1, self.num_tokens, 3, self.num_heads, self.head_dim).permute(2, 0, 3, 1, 4)
        q = self.q_norm(qkv[0]) * self.scale
        k = self.k_norm(qkv[1])
        attn = (q @ k.transpose(-2, -1)).softmax(dim=-1)
        y = (attn @ qkv[2]).transpose(1, 2).reshape(1, self.num_tokens, self.dim)
        x = x + self.ls1(self.proj(y))
        x = x + self.ls2(self.mlp(self.norm2(x)))
        return x


class _StaticDAv2Encoder(nn.Module):
    def __init__(self, orig_enc: nn.Module, height: int, width: int):
        super().__init__()
        assert height % 16 == 0 and width % 16 == 0
        self.h16 = height // 16
        self.w16 = width // 16
        self.dino_h = self.h16 * 14
        self.dino_w = self.w16 * 14
        self.idx = list(orig_enc.idx)
        self.dim = int(orig_enc.dim)
        num_patches = self.h16 * self.w16

        from peft import PeftModel

        peft_copy = copy.deepcopy(orig_enc.encoder)
        dino = peft_copy.merge_and_unload() if isinstance(peft_copy, PeftModel) else peft_copy
        dino.eval()

        self.patch_proj = copy.deepcopy(dino.patch_embed.proj)
        self.patch_norm = copy.deepcopy(dino.patch_embed.norm)
        self.norm = copy.deepcopy(dino.norm)

        with torch.no_grad():
            dummy = torch.zeros(1, 1 + num_patches, self.dim, dtype=torch.float32)
            pos_fixed = dino.interpolate_pos_encoding(dummy, self.dino_h, self.dino_w)
            cls_tok = dino.cls_token.detach().clone().expand(2, 1, self.dim).contiguous()
        self.register_buffer("pos_embed_fixed", pos_fixed.detach().clone())
        self.register_buffer("cls_token_b2", cls_tok)

        self.blocks = nn.ModuleList([
            _StaticDINOv2Block(blk, num_tokens=1 + num_patches, dim=self.dim)
            for blk in dino.blocks
        ])

        level_hw = [
            (self.h16 * 8, self.w16 * 8),
            (self.h16 * 4, self.w16 * 4),
            (self.h16 * 2, self.w16 * 2),
            (self.h16 * 1, self.w16 * 1),
        ]
        self.fmap_proj = copy.deepcopy(orig_enc.fmap_proj)
        self.fmap_upsample = _StaticUpsampleFeats(orig_enc.fmap_upsample, level_hw)
        self.hidden_proj = copy.deepcopy(orig_enc.hidden_proj)
        self.hidden_upsample = _StaticUpsampleFeats(orig_enc.hidden_upsample, level_hw)

    def forward(self, img1: torch.Tensor, img2: torch.Tensor) -> Tuple[torch.Tensor, torch.Tensor, torch.Tensor]:
        imgs = torch.cat([img1, img2], dim=0)
        imgs = F.interpolate(imgs, size=(self.dino_h, self.dino_w), mode="bilinear", align_corners=True)
        x = self.patch_proj(imgs).reshape(2, self.dim, self.h16 * self.w16).transpose(1, 2)
        x = self.patch_norm(x)
        x = torch.cat([self.cls_token_b2, x], dim=1) + self.pos_embed_fixed

        inter = []
        for i, blk in enumerate(self.blocks):
            x = blk(x)
            if i in self.idx:
                normed = self.norm(x)[:, 1:, :]
                inter.append(normed.transpose(1, 2).reshape(2, self.dim, self.h16, self.w16))

        fmap_top = self.fmap_upsample(self.fmap_proj(inter))
        hidden_in = [torch.cat([t[0:1], t[1:2]], dim=1) for t in inter]
        net = self.hidden_upsample(self.hidden_proj(hidden_in))
        return fmap_top[0:1], fmap_top[1:2], net


class _StaticVitIter(nn.Module):
    def __init__(self, orig_vit: nn.Module, h2: int, w2: int):
        super().__init__()
        self.patch_size = int(orig_vit.patch_size)
        self.hp = h2 // self.patch_size
        self.wp = w2 // self.patch_size
        self.dim = int(orig_vit.dim)
        self.idx = list(orig_vit.idx)

        self.init = copy.deepcopy(orig_vit.init)
        self.patch_embed = copy.deepcopy(orig_vit.patch_embed)
        self.res_convs = copy.deepcopy(orig_vit.res_convs)
        self.final_mlp = copy.deepcopy(orig_vit.final_mlp)

        from peft import PeftModel

        blocks = []
        for blk in orig_vit.blks:
            bcopy = copy.deepcopy(blk)
            if isinstance(bcopy, PeftModel):
                bcopy = bcopy.merge_and_unload()
            blocks.append(_StaticTimmBlock(bcopy, num_tokens=self.hp * self.wp, dim=self.dim))
        self.blks = nn.ModuleList(blocks)

        n_idx = len(self.idx)
        level_hw = [
            (self.hp * (2 ** (n_idx - 1 - i)), self.wp * (2 ** (n_idx - 1 - i)))
            for i in range(n_idx)
        ]
        self.proj = copy.deepcopy(orig_vit.proj)
        self.upsample = _StaticUpsampleFeats(orig_vit.upsample, level_hw)

    def forward(self, inp: torch.Tensor) -> torch.Tensor:
        x = self.init(inp)
        vit_x = self.patch_embed(x).reshape(1, self.dim, self.hp * self.wp).transpose(1, 2)
        vit_feats = []
        for i, blk in enumerate(self.blks):
            vit_x = blk(vit_x)
            if i in self.idx:
                vit_feats.append(vit_x.transpose(1, 2).reshape(1, self.dim, self.hp, self.wp))
        vit_top = self.upsample(self.proj(vit_feats))
        res_x = self.res_convs(x)
        return self.final_mlp(torch.cat([vit_top, res_x, inp], dim=1))


class _ConvexUpsample2x(nn.Module):
    def __init__(self, channels: int, h2: int, w2: int):
        super().__init__()
        self.channels = channels
        self.h2 = h2
        self.w2 = w2
        kernel = torch.zeros(channels * 9, 1, 3, 3, dtype=torch.float32)
        idx = 0
        for _ in range(channels):
            for r in range(3):
                for c in range(3):
                    kernel[idx, 0, r, c] = 1.0
                    idx += 1
        self.register_buffer("unfold_kernel", kernel)

    def forward(self, info: torch.Tensor, mask: torch.Tensor) -> torch.Tensor:
        w_mask = mask.reshape(1, 9, 4, self.h2, self.w2).softmax(dim=1)
        unfolded = F.conv2d(info, self.unfold_kernel, padding=1, groups=self.channels)
        if self.channels == 1:
            return F.pixel_shuffle((w_mask * unfolded.reshape(1, 9, 1, self.h2, self.w2)).sum(dim=1), 2)
        outs = []
        for ch in range(self.channels):
            uf = unfolded[:, ch * 9 : (ch + 1) * 9, :, :].reshape(1, 9, 1, self.h2, self.w2)
            outs.append(F.pixel_shuffle((w_mask * uf).sum(dim=1), 2))
        return torch.cat(outs, dim=1)


class ExportableWAFTStereo(nn.Module):
    def __init__(self, orig_waft: nn.Module, height: int, width: int):
        super().__init__()
        self.height = height
        self.width = width
        self.h2 = height // 2
        self.w2 = width // 2
        self.iters = int(orig_waft.iters)
        self.n_bins = int(orig_waft.n_bins)
        self.max_disp = float(orig_waft.max_disp)

        self.encoder = _StaticDAv2Encoder(orig_waft.encoder, height, width)
        self.prop_proj = copy.deepcopy(orig_waft.prop_proj)
        self.prop_decoder = _StaticVitIter(orig_waft.prop_decoder, self.h2, self.w2)
        self.prop_bins_head = copy.deepcopy(orig_waft.prop_bins_head)
        self.delta_proj = copy.deepcopy(orig_waft.delta_proj)
        self.delta_decoder = _StaticVitIter(orig_waft.delta_decoder, self.h2, self.w2)
        self.delta_dist_head = copy.deepcopy(orig_waft.delta_dist_head)
        self.delta_disp_head = copy.deepcopy(orig_waft.delta_disp_head)
        self.delta_mask_head = copy.deepcopy(orig_waft.delta_mask_head)
        self.up_disp = _ConvexUpsample2x(1, self.h2, self.w2)
        self.up_info = _ConvexUpsample2x(4, self.h2, self.w2)

        mean = torch.tensor([0.485, 0.456, 0.406], dtype=torch.float32).view(1, 3, 1, 1) * 255.0
        inv_std = (1.0 / (torch.tensor([0.229, 0.224, 0.225], dtype=torch.float32) * 255.0)).view(1, 3, 1, 1)
        self.register_buffer("img_mean_255", mean)
        self.register_buffer("img_inv_std_255", inv_std)
        self.register_buffer(
            "idx_bins_2x",
            torch.linspace(0.0, self.max_disp / 2.0, self.n_bins, dtype=torch.float32).view(1, self.n_bins, 1, 1),
        )

        xs = torch.arange(self.w2, dtype=torch.float32).view(1, 1, 1, self.w2).expand(1, 1, self.h2, self.w2).contiguous()
        ys = torch.arange(self.h2, dtype=torch.float32).view(1, 1, self.h2, 1).expand(1, 1, self.h2, self.w2).contiguous()
        gy = 2.0 * (ys / float(self.h2 - 1)) - 1.0
        self.register_buffer("xs_grid", xs)
        self.register_buffer("gy_norm", gy)
        self.inv_w2_m1 = 2.0 / float(self.w2 - 1)

    def _warp_fmap2(self, fmap2: torch.Tensor, disp: torch.Tensor) -> torch.Tensor:
        gx = (self.xs_grid - disp) * self.inv_w2_m1 - 1.0
        grid = torch.cat([gx, self.gy_norm], dim=1).permute(0, 2, 3, 1)
        return F.grid_sample(fmap2, grid, mode="bilinear", padding_mode="zeros", align_corners=False)

    def forward(self, img1: torch.Tensor, img2: torch.Tensor) -> Tuple[torch.Tensor, torch.Tensor]:
        n1 = (img1 - self.img_mean_255) * self.img_inv_std_255
        n2 = (img2 - self.img_mean_255) * self.img_inv_std_255
        fmap1, fmap2, net = self.encoder(n1, n2)
        prop_hidden = self.prop_decoder(self.prop_proj(torch.cat([fmap1, fmap2], dim=1)))
        prob_bins = F.softmax(self.prop_bins_head(prop_hidden), dim=1)
        disp = torch.sum(prob_bins * self.idx_bins_2x, dim=1, keepdim=True)

        last_info = None
        last_mask = None
        for itr in range(self.iters):
            warped_fmap2 = self._warp_fmap2(fmap2, disp)
            net = self.delta_decoder(self.delta_proj(torch.cat([fmap1, warped_fmap2, net, disp], dim=1)))
            disp = disp + self.delta_disp_head(net)
            if itr == self.iters - 1:
                last_info = self.delta_dist_head(net)
                last_mask = 0.25 * self.delta_mask_head(net)
        return self.up_disp(disp * 2.0, last_mask), self.up_info(last_info, last_mask)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(1024 * 1024):
            h.update(chunk)
    return h.hexdigest()


def dir_size_bytes(path: Path) -> int:
    if path.is_file():
        return path.stat().st_size
    return sum(p.stat().st_size for p in path.rglob("*") if p.is_file())


def main() -> None:
    parser = argparse.ArgumentParser(description="Export WAFT-Stereo SynLarge/DAv2S-4 to Core ML FP16 .mlpackage.zip")
    parser.add_argument("--size", type=int, default=640, help="Square bucket size (multiple of 16, default 640)")
    parser.add_argument("--waft-src", type=Path, default=None, help="Existing WAFT-Stereo source directory (auto-fetched if omitted)")
    parser.add_argument("--checkpoint", type=Path, default=None, help="Existing SynLarge/DAv2S-4.pth (auto-downloaded if omitted)")
    parser.add_argument("--output-dir", type=Path, required=True, help="Output directory for .mlpackage and .mlpackage.zip")
    parser.add_argument("--skip-equivalence-check", action="store_true", help="Skip CPU equivalence verification")
    parser.add_argument("--keep-package", action="store_true", help="Keep unpacked .mlpackage alongside .mlpackage.zip")
    args = parser.parse_args()

    if args.size < 128 or args.size % 16 != 0:
        raise ValueError(f"--size must be a multiple of 16 and >= 128, got {args.size}")

    args.output_dir.mkdir(parents=True, exist_ok=True)
    package_name = f"WAFTStereo_DAv2S_{args.size}_fp16.mlpackage"

    with tempfile.TemporaryDirectory(prefix="waft_stereo_export_") as td:
        tmp_dir = Path(td)
        waft_src = args.waft_src if args.waft_src is not None else (tmp_dir / "waft_src")
        if not (waft_src / "algorithms" / "waft.py").exists():
            fetch_waft_sources_excluding_demo(waft_src)

        ckpt_path = args.checkpoint if args.checkpoint is not None else (tmp_dir / "DAv2S-4.pth")
        if not ckpt_path.exists():
            print(f"[Fetch] Downloading SynLarge/DAv2S-4.pth to {ckpt_path}...")
            subprocess.run(["curl", "-fL", "-o", str(ckpt_path), WAFT_HF_DAV2S_URL], check=True)

        ensure_waft_src_on_path(waft_src)
        from algorithms.waft import WAFT
        from bridgedepth.config import get_cfg

        cfg = get_cfg()
        cfg.merge_from_file(str(waft_src / "configs" / "SynLarge" / "DAv2S-4.yaml"))
        cfg.freeze()

        orig_create = timm.create_model
        with patch("timm.create_model", side_effect=lambda *a, **k: orig_create(*a, **{**k, "pretrained": False})):
            ref_model = WAFT(cfg)

        ckpt = torch.load(str(ckpt_path), map_location="cpu", weights_only=False)
        weights = ckpt["model"] if isinstance(ckpt, dict) and "model" in ckpt else ckpt
        missing, unexpected = ref_model.load_state_dict(weights, strict=False)
        if missing or unexpected:
            raise RuntimeError(f"Unexpected state_dict mismatch: missing={len(missing)}, unexpected={len(unexpected)}")
        ref_model.eval()

        export_model = ExportableWAFTStereo(ref_model, height=args.size, width=args.size).eval()
        param_count = sum(p.numel() for p in export_model.parameters())
        print(f"[Model] ExportableWAFTStereo ({args.size}x{args.size}): {param_count / 1e6:.2f}M params (LoRA merged)")

        # Rich multi-frequency correlated stereo pair (exact +16px disparity) for stable equivalence verification
        yy, xx = torch.meshgrid(
            torch.arange(args.size, dtype=torch.float32),
            torch.arange(args.size + 24, dtype=torch.float32),
            indexing="ij",
        )
        r_ch = 128.0 + 60.0 * torch.sin(xx * 0.07) * torch.cos(yy * 0.05) + 45.0 * torch.sin((xx + 0.7 * yy) * 0.19)
        g_ch = 128.0 + 55.0 * torch.cos(xx * 0.11 - yy * 0.08) + 40.0 * torch.sin((xx - 1.2 * yy) * 0.23)
        b_ch = 128.0 + 65.0 * torch.sin((0.5 * xx + yy) * 0.09) + 35.0 * torch.cos((1.3 * xx + yy) * 0.27)
        base_img = torch.stack([r_ch, g_ch, b_ch], dim=0).unsqueeze(0).clamp(0.0, 255.0)
        ex1 = base_img[:, :, :, 16 : 16 + args.size].contiguous()
        ex2 = base_img[:, :, :, 0 : args.size].contiguous()

        if not args.skip_equivalence_check:
            with torch.no_grad():
                ref_out = ref_model({"img1": ex1, "img2": ex2})
                got_disp, got_info = export_model(ex1, ex2)
            disp_mean = float((ref_out["disp_pred"][None] - got_disp).abs().mean().item())
            info_mean = float((ref_out["delta_info_preds"][-1] - got_info).abs().mean().item())
            print(f"[Verify] CPU equivalence mean_abs_diff: disp={disp_mean:.3e}, info={info_mean:.3e}")
            if disp_mean >= 1e-3:
                raise RuntimeError(f"Equivalence check failed: disp mean_abs_diff={disp_mean}")

        print(f"[Convert] Tracing and converting to Core ML FP16 mlprogram (macOS15+)...")
        with torch.no_grad():
            traced = torch.jit.trace(export_model, (ex1, ex2))

        mlmodel = ct.convert(
            traced,
            inputs=[
                ct.TensorType(name="img1", shape=ex1.shape, dtype=np.float32),
                ct.TensorType(name="img2", shape=ex2.shape, dtype=np.float32),
            ],
            outputs=[
                ct.TensorType(name="disp", dtype=np.float32),
                ct.TensorType(name="delta_info", dtype=np.float32),
            ],
            minimum_deployment_target=ct.target.macOS15,
            compute_precision=ct.precision.FLOAT16,
            convert_to="mlprogram",
        )
        mlmodel.author = "Princeton VL WAFT-Stereo (BSD 3-Clause) / StereoStudio Core ML Conversion"
        mlmodel.license = "BSD 3-Clause License (Depth Anything V2 Small base: Apache License 2.0)"
        mlmodel.short_description = (
            f"WAFT-Stereo SynLarge DAv2S-4 ({args.size}x{args.size} FP16) stereo disparity & MixLaplace uncertainty"
        )

        pkg_path = (args.output_dir if args.keep_package else tmp_dir) / package_name
        if pkg_path.exists():
            shutil.rmtree(pkg_path)
        mlmodel.save(str(pkg_path))
        pkg_bytes = dir_size_bytes(pkg_path)

        zip_path = args.output_dir / f"{package_name}.zip"
        if zip_path.exists():
            zip_path.unlink()
        subprocess.run(
            ["/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(pkg_path), str(zip_path)],
            check=True,
        )

        zip_bytes = zip_path.stat().st_size
        zip_sha = sha256_file(zip_path)
        manifest = {
            "package_name": package_name,
            "zip_name": zip_path.name,
            "size_bucket": args.size,
            "unpacked_bytes": pkg_bytes,
            "zip_bytes": zip_bytes,
            "zip_sha256": zip_sha,
        }
        (args.output_dir / f"{package_name}.manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")

        print("\n=== Export Complete ===")
        print(f"  Package : {package_name} ({pkg_bytes / 1e6:.2f} MB unpacked)")
        print(f"  Archive : {zip_path} ({zip_bytes / 1e6:.2f} MB / {zip_bytes:,} bytes)")
        print(f"  SHA-256 : {zip_sha}")


if __name__ == "__main__":
    main()
