# Third-Party Notices & Acknowledgments

ViewStereo incorporates and builds upon the following open-source libraries, AI models, and Apple system frameworks. We express our sincere gratitude to their authors and contributors.

---

## 1. StereoCore (`stalign_src`)
- **Role**: Core stereoscopic alignment, 7-DoF symmetric homography solver, MAAIR (Maximum Area Axis-aligned Inscribed Rectangle) cropping, optical deblurring (`StereoDetailRestorer`), AI/hand-tint colorization (`StereoColorizer`), and color harmonization.
- **Technology**: Utilizes Apple Accelerate / LAPACK (`dposv_`) with Iteratively Reweighted Least Squares (IRLS) for sub-pixel vertical disparity elimination and keystone rectification.

## 2. StereoStudioCore
- **Role**: Shared foundational Swift package for the StereoStudio Labs family (`ViewStereo`, `2DtoStereo`, `SplatStereo`, `DepthStereo`, `PanorStereo`), providing Dark-First studio UI components, cross-app AI model management (`StudioModelLocator` / `StudioDepthEngine` / `StudioAuxiliaryModel`), LaMa clean-plate Metal DIBR (`StudioCleanPlateGenerator`), Spatial Photo (MV-HEVC) export, ergonomic calculations, inter-app handoff (`StudioHandoff`), and About/Help views.

## 3. SAM 2.1 (Segment Anything Model 2.1 Tiny — Bundled)
- **Authors**: Meta AI (FAIR)
- **Role**: High-precision mask refiner (`SAM2_1TinyImageEncoderFLOAT16`, `SAM2_1TinyPromptEncoderFLOAT16`, `SAM2_1TinyMaskDecoderFLOAT16` Core ML models) for complex or deteriorated historical stereoview borders.
- **License**: Apache License 2.0
- **Repository**: [https://github.com/facebookresearch/sam2](https://github.com/facebookresearch/sam2)

## 4. StereoCardSeg (U-Net Card Segmentation Model — Bundled)
- **Role**: Custom-trained Core ML U-Net segmentation model (`StereoCardSeg.mlmodelc`) for rapid initial localization of left/right stereo print regions, card mount luminance, and arch-top geometry.

## 5. NAFNet (Nonlinear Activation Free Network — Bundled)
- **Authors**: Liangyu Chen, Xiaojie Chu, Xiangyu Zhang, Jian Sun (MEGVII Technology, ECCV 2022)
- **Role**: Structure-preserving, non-GAN optical deblurring and vintage focus restoration (`NAFNetDeblur.mlmodelc` / NAFNet-GoPro).
- **License**: MIT License ([https://opensource.org/licenses/MIT](https://opensource.org/licenses/MIT))
- **Repository**: [https://github.com/megvii-research/NAFNet](https://github.com/megvii-research/NAFNet)

## 5.5. torchvision RAFT-Large (`raft_large`, `Raft_Large_Weights.C_T_SKHT_V2` — Bundled)
- **Original Paper**: Zachary Teed, Jia Deng, *"RAFT: Recurrent All-Pairs Field Transforms for Optical Flow"*, ECCV 2020 (Princeton University).
- **Model Weights & Implementation**: PyTorch `torchvision` (`raft_large`, `C_T_SKHT_V2`), converted to 4 Core ML FP16 sub-modules (`Resources/RAFT768/raft_{features,context,update,finish}.mlmodelc`) via `scripts/export_raft_coreml.py`.
- **Role**: Dense stereo correspondence (optical flow) estimation for clean-room spatially-varying left/right color, exposure, and fading harmonization.
- **Repository**: [https://github.com/pytorch/vision](https://github.com/pytorch/vision)
- **License**: BSD 3-Clause License

```text
BSD 3-Clause License

Copyright (c) Soumith Chintala 2016,
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

* Redistributions of source code must retain the above copyright notice, this
  list of conditions and the following disclaimer.

* Redistributions in binary form must reproduce the above copyright notice,
  this list of conditions and the following disclaimer in the documentation
  and/or other materials provided with the distribution.

* Neither the name of the copyright holder nor the names of its
  contributors may be used to endorse or promote products derived from
  this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

## 6. On-Demand Shared AI Models (`~/Library/Application Support/StereoStudio/Models/`)

ViewStereo shares the following optional Core ML models across StereoStudio Labs apps on demand without bundling duplicate weights:

- **DDColor (Dual Decoders Colorization — `DDColor-Large Artistic FP16` / `DDColor-Tiny`)**
  - **Authors**: Xiaoyang Kang, Tao Yang, Wenqi Ouyang, Peiran Ren, Lingzhi Li, Xuansong Xie (DAMO Academy, Alibaba Group, ICCV 2023)
  - **Source**: [https://github.com/piddnad/DDColor](https://github.com/piddnad/DDColor)
  - **License**: Apache License, Version 2.0 ([http://www.apache.org/licenses/LICENSE-2.0](http://www.apache.org/licenses/LICENSE-2.0))
- **LaMa (Large Mask Inpainting)**
  - **Authors**: Roman Suvorov et al. (Samsung AI Center, WACV 2022); Core ML conversion by Daisuke Majima ([mlboydaisuke/LaMa-CoreML](https://huggingface.co/mlboydaisuke/LaMa-CoreML))
  - **License**: Apache License, Version 2.0 ([http://www.apache.org/licenses/LICENSE-2.0](http://www.apache.org/licenses/LICENSE-2.0))
- **Monocular Depth Estimation Models**:
  - **Apple Depth Pro / Depth Pro 2 (Small / Base / Large / H+ — `depthpro2-{s,b,l,h}_w4.mlpackage`, Multi-function `res_854x480` / `res_1280x720`)**: Apple Machine Learning Research Model License Agreement (Apple AMLR — Non-commercial / Research Purposes only; user-initiated on-demand download, not bundled)
  - **MoGe-2 (ViT-B / ViT-L Normal)**: Microsoft Research — MIT License
  - **Depth Anything 3 (`DA3Mono-Large`)**: ByteDance Seed — Apache License 2.0
  - **Depth Anything V2 (Small / Large)**: Small (Apache License 2.0), Large (CC-BY-NC-4.0)
- **WAFT-Stereo (`SynLarge/DAv2S-4`, `WAFTStereo_DAv2S_640_fp16.mlpackage` — On-Demand, macOS 27.0+ Apple Silicon)**
  - **Authors**: Princeton Vision & Learning Lab (`princeton-vl/WAFT-Stereo`, ECCV 2026)
  - **Role**: Optional stereo-specialized depth estimation engine (`640×640` FP16 Core ML `mlprogram`, converted via `scripts/export_waft_stereo_coreml.py` from Hugging Face `MemorySlices/WAFT-Stereo` `SynLarge/DAv2S-4.pth`) for high-precision 16-bit Depth Map, 16-bit RGB+D export, and `DepthStereo` / `SplatStereo` handoff (user-initiated on-demand download from `haeckel/StereoStudio-Models` with SHA-256 verification).
  - **Repository**: [https://github.com/princeton-vl/WAFT-Stereo](https://github.com/princeton-vl/WAFT-Stereo)
  - **Backbone Notice**: Initialized from **Depth Anything V2 Small** (`DAv2-S`), licensed under the **Apache License, Version 2.0** ([https://www.apache.org/licenses/LICENSE-2.0](https://www.apache.org/licenses/LICENSE-2.0)) (CC-BY-NC-4.0 Base/Large variants are not used).
  - **License**: BSD 3-Clause License

```text
BSD 3-Clause License

Copyright (c) 2026, Princeton Vision & Learning Lab

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
   contributors may be used to endorse or promote products derived from
   this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

- **Gemma 4 E2B (`gemma-4-E2B-it_coreai_4k_32k.litertlm` — On-Demand, macOS 27.0+ Apple Silicon)**
  - **Authors**: Google LLC (LiteRT Community distribution on Hugging Face: [litert-community/gemma-4-E2B-it-litert-lm](https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm))
  - **Role**: Optional 100% on-device (offline) archival OCR structuring, Japanese translation drafting, and on-demand multimodal **Vision GPU (MLDrift / Metal 3)** card inspection running via the isolated `jp.p-media.ViewStereo.LLMService.xpc` helper (Apple Neural Engine / Core AI for text + Metal GPU for Vision, user-initiated on-demand download from Hugging Face with SHA-256 verification).
  - **Copyright**: Copyright Google LLC.
  - **License**: Apache License, Version 2.0 ([https://www.apache.org/licenses/LICENSE-2.0](https://www.apache.org/licenses/LICENSE-2.0))
  - **Trademark Notice**: "Google" and "Gemma" are trademarks of Google LLC. ViewStereo is an independent application and is not affiliated with, endorsed by, or sponsored by Google LLC.

## 7. LiteRT-LM (`CLiteRTLM_mac.xcframework` v0.21.0 — Bundled in `ViewStereoLLMService.xpc`)
- **Authors**: Google AI Edge / LiteRT-LM Contributors
- **Role**: On-device LLM inference runtime (Apple Silicon `arm64` slice with built-in Apple Core AI dispatch) embedded exclusively inside the isolated `jp.p-media.ViewStereo.LLMService.xpc` helper (activated only on macOS 27.0+).
- **Copyright**: Copyright Google LLC.
- **License**: Apache License, Version 2.0 ([https://www.apache.org/licenses/LICENSE-2.0](https://www.apache.org/licenses/LICENSE-2.0))
- **Repository**: [https://github.com/google-ai-edge/LiteRT-LM](https://github.com/google-ai-edge/LiteRT-LM)

## 8. Apple Frameworks
- **Core ML & Apple Neural Engine**: Hardware-accelerated on-device inference for card segmentation, mask refinement, deblurring, colorization, monocular depth, and WAFT-Stereo depth estimation.
- **FoundationModels (Apple Intelligence — macOS 27.0+)**: Zero-footprint (0 MB) on-device system language model serving as the automatic Tier 2 fallback for archival OCR structuring when Gemma 4 E2B is not installed (gracefully degrading to rule-based extraction as Tier 3).
- **Vision Framework**: Optical Character Recognition (OCR) for historical mount typography extraction, attention-based saliency detection for stereo window placement, and person segmentation for Cha-Cha motion masking.
- **Accelerate (LAPACK / vImage)**: High-precision linear algebra (`dposv_`) and image processing.
- **ImageIO & AVFoundation**: Native MV-HEVC Spatial Photo encoding and MPO multi-picture stereo container generation.
- **SwiftUI & AppKit**: Native macOS 27.0+ Dark-First studio interface.
