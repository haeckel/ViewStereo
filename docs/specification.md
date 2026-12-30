# ViewStereo Technical Specification (v0.8.1)

## 1. System Overview
**ViewStereo** is a native **macOS 27.0+ (Apple Silicon)** SwiftUI / AppKit application designed for automated archival stereoview restoration, geometric rectification, stereo window optimization, 2-layer LDI soft-edge Color Unmixing & `highResTileMode` ROI LaMa Single-Eye AI 3D Salvage, optional WAFT-Stereo stereo depth estimation (with bundled RAFT768 fallback), 3-region front-face OCR, Verso (card back) pairing & dedicated 4-way/multi-column Vision OCR (`StereoCardVersoAnalyzer`), on-device multimodal Language AI archival structuring (Gemma 4 E2B Text ANE + Vision GPU via isolated XPC with zero-footprint Apple `FoundationModels` Tier 2 fallback), and modern spatial photo export. It builds upon `StereoStudioCore v1.1.0` and `StereoCore` (`stalign_src`) and leverages Apple Silicon Neural Engine (Core ML / Core AI), FoundationModels, Vision, Metal, and Accelerate (LAPACK). Distribution footprint: `ViewStereo-macOS27.dmg` (with on-demand shared AI models stored under `~/Library/Application Support/StereoStudio/Models/`).

---

## 2. Core Pipeline Architecture

### Stage 1: Input Ingestion & Pairing
- **Supported Inputs**:
  - Scanned stereoview cards (single image containing mount + L/R prints)
  - Side-by-Side (SBS) stereo images
  - Dual-file Left/Right image pairs (auto-paired in batch mode via filename suffix or consecutive ordering)
- **Supported Formats**: JPEG, PNG, HEIC, TIFF, WebP, MPO, etc. (via `ImageIO` / `NSImage`).

### Stage 2: Core ML Stereoview Card Segmentation (`StereoCardSegmenter` + `StereoCardMountAnalyzer`)
When `StereoCardMode` is `.cropInner` or `.keepArchBlack`:
1. **3-Stage Cascade Mount Analysis (`StereoCardMountAnalyzer`)**:
   - **Stage 0 (Scan Margin Removal & Deskewing)**: Uses 4-corner CIE Lab median/MAD outer-connected flood-fill to strip white/black scanner margins, RANSAC line fitting for card deskewing, and drop-shadow crossing (`refineShadowEdge`), guarded by 3-fold white-mount false-removal checks (separator penetration, mid-column split, aspect ratio).
   - **Stage 1 (Card-Specific CIE Lab Mount Color Barrier)**: Adaptive `step=1` outer rim sampling (`collectAdaptiveEdgeRim`) builds a covariance/Euclidean color gate supporting ultra-thin (5–10px) mount borders; generates an outer/center-connected `connectedBarrierMask` to protect dark photographic interiors (e.g., lunar/night skies) while guarding U-Net/SAM boundaries.
   - **Stage 2 (Coupled Parametric Twin-Window Fitting)**: SAT + Sobel gradient coordinate-descent optimization (`TwinWindowParams`) fits unified Left/Right print geometry (`.square` / `.rounded` / `.arch`).
2. **Primary Localization (`StereoCardSeg.mlmodelc`)**:
   - U-Net architecture operating at `512 × 256` input resolution via direct `CVPixelBufferCreate` rendering, masked by `connectedBarrierMask`.
   - Outputs left/right print probability masks, bounding boxes, arch-top curvature parameters (`ArchShapeParams`: `topRxRatio`, `topRyRatio`, `botRxRatio`, `botRyRatio`), card skew angle, and sampled mount RGB luminance.
3. **Mask Refinement (Selectable) & Guarded Trimming**:
   - **SAM 2.1 Tiny** (`SAM2_1TinyImageEncoderFLOAT16.mlmodelc` + `PromptEncoder` + `MaskDecoder`) with dark-background mask tolerance/candidate safeguards, or **U-Net Only** for maximum throughput.
   - Top-edge mount barrier hard-stops, bottom caption trimmer dark-rule streak guards, and arch apex synchronization.
4. **Original Card Mount Context (`OriginalCardMountContext`)**:
   - Captures source mount color, skew angle, print masks, and arch geometry for downstream Digital Remounting and OCR text extraction.

### Stage 3: 7-DoF Symmetric Homography Alignment (`StereoCore`)
- **Feature Matching & Motion Masking**:
  - Extracts robust correspondences across left and right views.
  - Optional **Vision Person Motion Mask** suppresses dynamic human subjects during Cha-Cha handheld stereo alignment.
- **Symmetric 7-DoF Solver**:
  - Solves symmetric scale, roll, horizontal/vertical keystoning, and vertical translation using Apple Accelerate **LAPACK `dposv_`** combined with **IRLS (Iteratively Reweighted Least Squares)** to reject outliers.
  - Eliminates vertical disparity to sub-pixel precision.
- **MAAIR (Maximum Area Axis-aligned Inscribed Rectangle)**:
  - Computes the largest valid interior rectangle within the warped L/R intersection, preventing black corner artifacts. Supports `keepOriginalAspectRatio` lock.

### Stage 4: Stereo Window Optimization & Restoration
- **Automatic Window Placement**:
  - Analyzes foreground disparity bounds and optionally weights by **Apple Vision Attention Saliency** (`useAttentionSaliency`) to place the stereo window cleanly in front of or at the primary subject, preventing frame-edge window violations.
- **Real-Time Shift**:
  - Interactive `windowShiftX` (`-300.0 ... +300.0 px`) with live drag preview.
- **Color, Dust & Vintage Photo Restoration**:
  - `StereoAutoColorMode`: `.off`, `.left` (Match to Left), `.right` (Match to Right) histogram/exposure harmonization.
  - `removeUnilateralNoise`: Detects and attenuates single-view dust, scratches, and emulsion defects with instant non-destructive preview updates.
  - **Vintage Photo Restoration (`VintageRestorationOptions` / `StereoDetailRestorationOptions`)**: Non-destructive print tone presets (`Original`, `Albumen Sepia (1860s)`, `Warm Silver (1890s)`, `Pure Monochrome`), Auto-Level (B/W Point %), Local Contrast (CLAHE %), and a real-time **Compare Before** toggle.
  - **Core ML Optical Deblur (`NAFNetDeblur.mlmodelc`)**: Bundled on-device NAFNet-GoPro model for optical deblurring and edge sharpness recovery, paired with `Foliage / Texture Protection (%)` to prevent stereoscopic retinal rivalry.
  - **Core ML AI Colorization & Hand-Tint (`DDColor-Large FP16` / `DDColor Tiny`)**: On-demand cross-app shared colorization models (`~/Library/Application Support/StereoStudio/Models/`, fetched from GitHub Releases `haeckel/StereoStudio-Models` / Hugging Face) supporting `1890s Hand-Tinted (Watercolor)` (transparent watercolor wash + 1890s-only `Tint Warmth (%)`), `Natural Full Color (AI)` (with dark-region chroma guard), and `Harmonize Existing Hand-Tint` with `Color Intensity (%)` (default/reset `70%`).

### Stage 5: Digital Remount & Letterpress OCR Engine
- **Era-Authentic Mount Presets (`StereoCardMountPreset`)**:
  - `originalRemount`, `autoSampleColor`, `keystoneDark` (1900s), `classicBuff` (1880s), `vividTerracotta` (1870s bicolor), `victorianGreen` (1870s bicolor), `chromeYellow` (1860s), `earlyIvory` (1850s).
- **Physical Geometry**:
  - 7-inch standard card dimensions: `Standard (7 × 3.5 in)`, `Cabinet (7 × 4.0 in)`, `Imperial (7 × 4.5 in)`.
  - Curved mount shading (post-1879 convex card simulation), rounded vs. square mount corners, print cut styles (`archTop`, `roundedCorners`, `square`), and center gap (`joined` vs. `separated` 3mm).
- **3-Region Front-Face Vision OCR Typography (Bottom Digest & Classic 3-Zone Letterpress)**:
  - Asynchronous OCR extracts bottom captions (tiled scan with white-text inner scan), and full-height left/right margin publisher credits (automatic `+90°` / `-90°` rotation selection), guarded against red-watermark false positives on warm-toned mounts (buff, salmon, ochre). Supports automatic OCR trigger on preview-cache loads, manual **Re-read OCR** in the Mount tab, and `CoreText` letterpress re-typesetting.

### Stage 6: On-Device Language AI Archival Structuring & Translation (`ViewStereoLLMService.xpc`)
- **OS Isolation & Runtime**:
  - Main app binary maintains `minos 14.0` with zero link dependency on LiteRT/Core AI.
  - Isolated XPC Service (`jp.p-media.ViewStereo.LLMService.xpc`, `LSMinimumSystemVersion = 27.0`) embeds `CLiteRTLM_mac.xcframework` v0.21.0 (`arm64` Apple Core AI + MLDrift Metal 3 Vision GPU dispatch) to run **Gemma 4 E2B (`gemma-4-E2B-it_coreai_4k_32k.litertlm`)** 100% offline, with automatic Tier 2 fallback to zero-footprint Apple `FoundationModels` and Tier 3 rule-based extraction.
- **Model Storage & ANE Lifecycle (`StudioLanguageModel` / `StudioLLMLifecycleController`)**:
  - On-demand Hugging Face download (~`3.20 GB`, Apache 2.0, resumable with SHA-256 verification) + persistent ANE cache (~`1.11 GB`, `>= 6 GB` free space pre-check) under `~/Library/Application Support/StereoStudio/Models/`.
  - First-run ANE optimization (~2–3 min, ~`1 GB` temporary disk auto-cleaned) with **Optimize Now** pre-warm button, idle auto-unload (default `180s`, configurable `30s` / `180s` / manual), automatic pre-inference eviction before high-memory workloads (Depth Pro 2 / SAM 3 / NAFNet / DDColor), and synchronous termination back to 0 MB.
- **2-Pass Archival Pipeline & 2-Layer Cache**:
  - **Pass 1 (1-shot Hybrid Structuring)**: Extracts `Original Title` (primary display), Japanese AI title draft, location, publisher, estimated date, summary, and tags into `.vslib`'s 2-layer cache (`auto/`, never overwriting user-confirmed `items/`), synced to the File Browser cross-search index.
  - **Pass 2 (On-Demand Japanese Translation Draft)**: Generates an editable Japanese translation draft with empty/noise input guards and unexpected-script detection.

### Stage 7: Display & Export
- **8 Real-Time Display Modes**: `StereoView`, `SBS`, `LR/RL`, `Dubois`, `Color Anaglyph`, `Gray Anaglyph`, `Polarized`, `2D`.
- **13 Export Layouts**: All 8 display layouts (JPEG/PNG) plus `Separate L/R`, `Spatial Photo (HEIC / MV-HEVC)` via `StereoStudioCore.SpatialPhotoExporter`, `MPO (3D Camera)`, `Depth Map (16-bit PNG)`, and `RGB+D (16-bit SBS PNG)`.
- **Batch Engine**: Asynchronous folder processing with `Auto (L/R Pairs + SBS)`, `SBS Images Only`, and `Consecutive L/R Pairs` modes, plus per-item `.txt` adjustment reports.
- **Scope Boundary**: Dedicated 2D-to-3D photo/video conversion and MV-HEVC Spatial Video generation were spun off to companion app **2DtoStereo** in v0.4.0; ViewStereo focuses exclusively on real-stereo restoration (retaining Single-Eye AI Depth salvage for unilaterally damaged stereo pairs).

### Stage 8: Memory Lifecycle & Hardened Symmetrical Localization
- **Buffer Lifecycle Management**:
  - Proactive cache clearance routines (`clearDepthSynthesisCache`, `clearStaticImageBuffers`, and XPC `StudioLLMLifecycleController` eviction/shutdown) invoked across document transitions, high-memory Core ML workloads, and reset actions to prevent memory leaks during long-running sessions.
- **Segmentation Bounds Safety**:
  - Strict lower-upper bound verification (`guard minX < maxX, minY < maxY`) on corner and border sampling scans preventing fatal runtime exceptions.
- **Symmetrical Localization**:
  - 100% parity across English and Japanese resource strings (`en.lproj` / `ja.lproj`) with unified programmatic keys (`String(localized: ...)`).

---

## 3. UI & Design System Compliance
- **Framework**: SwiftUI + AppKit (`NSApp.appearance = NSAppearance(named: .darkAqua)`).
- **Layout**: Anti-Jitter fixed-width inspector (`400pt` standard / `450pt` in Large Text Mode 1.2x), 3-piece studio controls (Slider + ResetButton + NumericInput).
- **Theme Color**: Amber Gold (`Color.brightAmber` / `#F5A623`) alongside StereoStudioCore semantic colors.
