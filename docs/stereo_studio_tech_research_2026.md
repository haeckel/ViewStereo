# StereoStudio Labs 今後の機能向上に向けた最新技術調査レポート（2026年12月 改訂統合版）

- **初版作成日**: 2026-12-29
- **改訂統合日**: 2026-12-29（v2.1：全 5 アプリ一斉パッチリリース `0.7.2 / 0.2.3 / 0.4.2 / 0.5.2 / 2.3.2` ベースライン同期、`Gemma 4 E2B` Vision CPU/GPU 制約・独立スパイク要件、および並列トラック棲み分けを反映）
- **対象スイート**: `StereoStudioCore` v1.0.0 / `ViewStereo` v0.7.2 / `2DtoStereo` v0.2.3 / `DepthStereo` v0.4.2 / `PanorStereo` v0.5.2 / `SplatStereo` v2.3.2
- **検証環境基準**: macOS 14.0+ 後方互換維持 ＋ macOS 27.x / visionOS 27.x / Apple Silicon（M1〜M5）拡張

---

## 1. エグゼクティブサマリー（現在地と次のブレークスルー）

StereoStudio Labs は 2026 年 12 月末の一斉パッチリリース（`ViewStereo v0.7.2` / `2DtoStereo v0.2.3` / `DepthStereo v0.4.2` / `PanorStereo v0.5.2` / `SplatStereo v2.3.2`）時点で、全 5 アプリ共通のモデルハブ（`StereoStudioCore v1.0.0`）、**全 5 アプリ実運用 16-bit RGB+D 開通（ColorSync バイパス復号統一）・`.cropInner` 内接矩形化・`sendToStudioApp` 復元パイプライン統一**、深度 9 エンジン（Depth Pro 2 / Depth Pro / MoGe-2 / DA3 Mono / DAv2）、DAP 360° 深度 ＆ `PanorStereo` での **MV-HEVC + APMP（Apple Projected Media Profile）360° 空間動画出力**、Apple SHARP ＋ InfiniSplat 3DGS、LaMa 2-Layer LDI、RAFT-Large 空間カラーマッチ・Cross-Eye Patching、そして macOS 27+ 向け Gemma 4 E2B（LiteRT-LM / Core AI ANE XPC）まで、極めて高い技術水準に到達しています。

2025 年後半〜2026 年（WWDC25〜26・CVPR 2026・ECCV 2026・ICLR 2026・SIGGRAPH Asia 等）の最新動向と現行実コードを突き合わせた結果、StereoStudio の設計思想（**オリジナル画素忠実・100% オンデバイス・5 アプリ連携**）を次のステージへ押し上げるフロンティアは以下の 5 領域に集約されます。

```mermaid
flowchart TD
    Core["StereoStudioCore v1.x<br/>macOS 14+ 互換 / macOS 27+ 拡張"]
    Core --> A["① Apple 次世代空間・推論基盤<br/>Spatial Preview / RealityKit 3DGS<br/>Core AI (.aimodel) / Metal 4 / MLX Swift"]
    Core --> B["② 次世代ステレオ・深度・360°動画<br/>WAFT-Stereo / Fast-FoundationStereo<br/>DA3-Streaming / Video Depth Anything / DA²・PVDepth"]
    Core --> C["③ 3DGS 次世代生成・立体描画・標準化<br/>InfiniSplat v2・AnySplat（2視点）<br/>StopThePop・3DGUT / glTF + SPZ v4"]
    Core --> D["④ 画素忠実な LDI・復元・整準・将来枠<br/>2層LDI Color Unmixing＋タイルLaMa<br/>RETHINED・Moebius / XFeat / RealPLKSR・RCOD / StereoSpace"]
    Core --> E["⑤ アーカイブ OCR・VLM 構造化<br/>Apple Foundation Models（0MBフォールバック）<br/>Gemma 4 E2B Vision解放 / GLM-OCR (0.9B)＋Diplomatic制約"]

    A --> All["全5アプリ: Vision Pro ライブ検品"]
    A --> Splat1["SplatStereo: RealityKit 3DGS & Python脱却"]
    B --> View1["ViewStereo: 1D実ステレオ高精度RGB+D"]
    B --> Panor["PanorStereo: 既存APMP基盤×PVDepth 360°動画立体化"]
    C --> Splat2["SplatStereo: 実ステレオ2視点3DGS & StopThePop"]
    D --> Core4["4アプリ共通: ソフト境界合成＆難関カード整準"]
    E --> View2["ViewStereo: 0MB構造化＆手書き裏面VLM解読"]
```

> [!IMPORTANT]
> **実コード照合サマリー（2026-12-29 時点）**
> - **実装済みを確認**：`PanorStereo` の `MV-HEVC + APMP equirectangular360` 書き出し（`PanorStereo/SHARP/MetalRender/Scene/MetalSceneView.swift` L1271 等）。
> - **受け皿のみ予約済み（即効改善ポイント）**：`StudioCleanPlateGenerator.swift` の `highResTileMode: Bool`（L17/L294 は定義済み、タイル分割実行本体は未実装）、および `StudioMetalDIBR.swift` の前景エッジ Color Unmixing / Premultiplied Alpha 合成（現状は背景側フリンジフェザーのみ）。
> - **完全未着手（次期フロンティア）**：`Spatial Preview`、`GaussianSplatResource`、`WAFT-Stereo` / `Fast-FoundationStereo`、`Apple Foundation Models` バックエンド、`Gemma 4 E2B` Vision 解放（現行 `vision=nil`）、`GLM-OCR` 等の特化 OCR-VLM、`StopThePop` / `3DGUT` / `KHR_gaussian_splatting`・`SPZ v4`、`InfiniSplat v2` / `AnySplat`、`XFeat` / `LightGlue`、`StereoSpace` / `StereoWorld`。

---

## 2. 分野別 最新技術トレンドと実コード照合考察

### カテゴリ A：Apple 次世代プラットフォーム基盤（WWDC 2025 / WWDC 2026）

既存の `macOS 14.0+` 最小要件を一切壊さず、Weak Link ＋ `#available(macOS 27.0, *)` の段階分岐で最大差別化できる領域です。

#### A-1. Apple Vision Pro ライブ検品：`Spatial Preview` フレームワーク（WWDC26, macOS 27 / visionOS 27）
- **技術概要**: **visionOS 側のコンパニオンアプリ開発を一切不要**とし、Mac アプリから Mac Virtual Display 経由または同一 iCloud 上の Apple Vision Pro（`SpatialPreviewDevicePicker`）の Quick Look へ空間メディアを直接送信・ライブ同期する公式フレームワーク。
  - `DocumentPreviewSession`：Spatial Photo（MV-HEVC HEIC）、Apple Immersive Video、画像、PDF 等を `updateContents(url:)` で即時更新。
  - `USDPreviewSession`：`USDKit` の `USDStage` を介した双方向ライブ編集・空間アノテーション対応。
- **ViewStereo ＆ 全 5 アプリでの活用**：
  - Mac 上のアナグリフや平行法で行っている `windowShiftX` 微調整、視差量調整（Re-baselining）、Cross-Eye Patching の検品を、**Vision Pro で実寸の立体写真を見ながらリアルタイム確認**できるワークフローを確立。
  - `StereoStudioCore` の `SpatialDeliveryService` 隣接モジュールとして実装すれば、`ViewStereo` / `2DtoStereo` / `DepthStereo` / `PanorStereo` / `SplatStereo` の全 5 アプリへ横展開可能。
- **実コード照合による実装上の必須対策**：
  1. **2 段階プログレッシブ同期（HEIC 生成レイテンシ対策）**：現行の [SpatialPhotoExporter.swift](../../StereoStudioCore/Sources/StereoStudioCore/Export/SpatialPhotoExporter.swift#L16-L157) は毎回 `CGContext` 描き直し＋2 ストリーム HEIC エンコードを行うため、4K〜8K 原寸でスライダードラッグごとに書き出すと数百 ms〜数秒の遅延が生じる。**操作中は `ViewStereo` が既に保持する軽量プレビューバッファ（`prevWarpedL` / `prevWarpedR`）から 120〜200 ms デバウンスで一時 HEIC を送信し、ドラッグ確定時のみフル解像度（IPTC/EXIF 付き）へ昇格更新**する設計が最適。
  2. **ステレオウィンドウ二重シフトの防止**：`windowShiftX` 反映済み L/R 画像を書き出す場合、メタデータ側の `disparityAdjustment` を `0.0` 基準と厳密に整合させ、Vision Pro 側レンダラによる二重シフトを防ぐ。

#### A-2. `APMP`（Apple Projected Media Profile）の現在地と次段階展開
- **現在地（実装済み）**：`PanorStereo` では `MV-HEVC + APMP (equirectangular360)` 書き出しが既に実装済み（`PanorStereo/SHARP/AppSettings.swift` L168、`MetalSceneView.swift` L1271、`ContentView.swift` L2823）。
- **次段階の伸びしろ**：
  1. `PVDepth`（後述）と組み合わせた **「360° 動画の立体化 → APMP MV-HEVC 書き出し」** へのカテゴリ拡張。
  2. 180° VR180（Half-Equirectangular）プロファイルのサポートおよび、`StereoStudioCore` への APMP エンコード基盤の共通化。
  3. `Spatial Preview`（`DocumentPreviewSession`）との連携による Vision Pro 上での 360° ライブ確認。

#### A-3. RealityKit ネイティブ 3DGS（`GaussianSplatResource` / `GaussianSplatComponent`）
- **技術概要**: WWDC26 で RealityKit（macOS 27 / visionOS 27 / iOS 27 / iPadOS 27、Apple7 GPU 以降）にネイティブ 3DGS API が追加。ファイル形式非依存の低レベルバッファ（位置・スケール・回転・不透明度・球面調和 SH）から `GaussianSplatResource` を構築でき、`GroundingShadowComponent` / `ManipulationComponent` / `LevelOfDetailComponent`（自動 LOD）にも対応。
- **活用先（`SplatStereo`）**：`USDPreviewSession` や RealityKit プレビューと組み合わせ、Vision Pro での 3DGS ライブ空間検品・将来の visionOS ネイティブ連携基盤として活用。

#### A-4. `Core AI`（`.aimodel`）、`Metal 4`（TensorOps / M5 Neural Accelerators）、`MLX Swift`
- **`Core AI`（macOS 27+、Core ML 後継）**：`torch.export.ExportedProgram` → `coreai-torch` → `.aimodel`（MLIR ベース IR）。Xcode での AOT コンパイル、`AIModelCache`、KV キャッシュ等のミュータブルステート、ゼロコピー Swift API を提供。macOS 14〜26 向け `.mlpackage` を維持しつつ、新規導入モデルから段階検証。
- **`Metal 4`（macOS 26〜27）**：`MTLTensor` と `MTL4MachineLearningCommandEncoder` により Metal Shading Language から直接テンソル演算・インライン NN 推論を実行可能。macOS 27 では **FP4 / FP8 / INT2 量子化テンソル**、**M5 世代 GPU 内蔵 Neural Accelerators**、**MetalFX Denoising / Frame Interpolation** がサポートされ、MLX も Metal 4 対応を完了。長期枠として 3DGS / 2D→3D の高フレームレート補間やインライン軽量オクルージョン補完に大きな伸びしろあり。
- **`MLX Swift`（ファーストクラス統合）**：`SplatStereo` で現在隔離 Python サブプロセス（PyTorch MPS）として動かしている `InfiniSplat` 等を、将来的に **Python 環境不要のネイティブ Swift** へ置き換える有力な道筋。

---

### カテゴリ B：次世代 ステレオマッチング・深度推定・360° パノラマモデル

#### B-1. 実写ステレオ特化マッチング：`WAFT-Stereo`（最有力）vs `Fast-FoundationStereo`

| モデル | 発表・出典 | アーキテクチャ特徴 | 性能・ライセンス | ViewStereo 適用評価 |
| :--- | :--- | :--- | :--- | :--- |
| **`WAFT-Stereo`**<br>（兄モデル：`WAFT` 光フロー） | **ECCV 2026**<br>（`WAFT`: ICLR 2026 Oral）<br>Princeton VL（RAFT 開発元） | 計算・メモリ負荷の元凶だった **4D コストボリュームを完全撤廃**し、高解像度特徴空間ワープのみ（Warping-Alone）へ刷新。 | ETH3D・Middlebury・KITTI で最高精度を更新しつつ **1.8〜6.7 倍高速**。<br>**BSD 3-Clause License**（商用完全自由）。 | **★最有力本命**。4D コストボリュームがないため、Core ML / Core AI（ANE）変換難度が圧倒的に低い。 |
| **`Fast-FoundationStereo`**<br>（商用版：`C-Fast-FoundationStereo`） | **CVPR 2026**<br>NVIDIA (NVlabs) | ゼロショット精度に定評のある FoundationStereo（DAv2 事前知識＋コストボリューム解析）を蒸留・NAS・枝刈りで約 **10 倍高速化**。モノクロ画像動作も検証済み。 | 研究版は NVIDIA NC。<br>商用版 `nvidia/c-fast-foundationstereo` は **NVIDIA Open Model Agreement**。 | モノクロ古写真の低テクスチャ耐性は魅力だが、コストボリューム＋GRU の Core ML 変換コストが高い。`WAFT-Stereo` 先行検証後の比較対象が妥当。 |

- **実コード照合による 2 つの核心的知見**：
  1. **現行 `StudioRAFTFlowEngine` との構造的対比**：[StudioRAFTFlowEngine.swift](../../StereoStudioCore/Sources/StereoStudioCore/OpticalFlow/StudioRAFTFlowEngine.swift#L5-L150) は、RAFT-Large の 4D コストボリュームが Core ML / ANE で破綻するのを避けるため、4 モジュール（`raft_features`, `raft_context`, `raft_update`, `raft_finish`）への手動分割と自前 Metal ゼロコピーカーネル（`StudioRAFTMetalCorrelation`）という高難度ハイブリッドで実現している。4D コストボリュームを原理的に撤廃した **`WAFT-Stereo`（および光フロー版 `WAFT`）は、この制約を根本から取り払える**ため、変換・保守・速度・ライセンスのすべてで優位に立つ。
  2. **重要：「2D 光フロー」と「1D ステレオマッチング」は置き換えではなく役割分担すべき**：
     - 19 世紀ステレオカードは 7-DoF 整準後でも印画紙の伸縮や湾曲残差で ±1〜3 px の微小垂直ズレ（`dy ≠ 0`）が残るため、[StereoCrossEyePatcher.swift](../Sources/ViewStereo/Models/StereoCrossEyePatcher.swift#L103-L115) や空間カラーマッチングには **2D 密フロー（`dx, dy` 両方）** が不可欠。
     - 一方、[StudioRAFTDepthMapGenerator.swift](../../StereoStudioCore/Sources/StereoStudioCore/OpticalFlow/StudioRAFTDepthMapGenerator.swift#L57-L108) の 16-bit 深度マップ生成、リベースライン、`DepthStereo` / `SplatStereo` ハンドオフ用 RGB+D では、**1D エピポーラ制約の強い `WAFT-Stereo`** が空や壁など低テクスチャ領域の誤対応を劇的に減らせる。
     - → **結論**：「軽量常駐の `RAFT-Large`（将来的に光フロー版 `WAFT` へ刷新）＝色合わせ＆Cross-Eye Patching」「オンデマンド導入の `WAFT-Stereo`＝高精度 16-bit ステレオ深度エンジン」の **2 層分担** が最適解。

#### B-2. 長尺動画深度・360° パノラマ次世代モデル

| モデル | 発表・世代 | 主なブレークスルー | 対象アプリ | ライセンス・導入ポイント |
| :--- | :--- | :--- | :--- | :--- |
| **`Depth Anything 3 (DA3)` フル機能 ＆ `DA3-Streaming`** | 2025年末〜2026（ByteDance-Seed） | 現行導入済み `DA3 Mono-Large` に加え、Any-View（マルチビュー入力）とスライディングウィンドウによる超長尺動画ストリーミング（`<12 GB VRAM`）。 | `2DtoStereo`<br>`ViewStereo` | Apache 2.0 系（バリアント確認要）。Depth Pro 2（854×480）の解像度・長尺ドリフトの弱点を補完。 |
| **`Video Depth Anything`** | CVPR 2025 | Depth Anything V2 ベースの時空間ヘッドにより、光フロー・カメラ姿勢なしで数分以上の長尺動画の深度チラつき・ドリフトを抑制。 | `2DtoStereo` | 既存 DAv2 Core ML 資産と親和性が高い。 |
| **`DA²` (Depth Anything in Any Direction)** | ICLR 2026 | 球面座標を内蔵した **SphereViT**＋60万ペア学習。キューブマップ分割の継ぎ目なしで球面整合性を維持。 | `PanorStereo` | 現行 DAP（CVPR 2026, DINOv3-L）と並ぶ第 2 の 360° 専用エンジン候補。 |
| **`PVDepth`** | 2026 | 360° ERP **動画**向けの幾何認識・時空間深度推定。 | `PanorStereo` | 既存の **APMP 書き出し基盤**と直結し、「360° 動画立体化」を実現する鍵。 |

---

### カテゴリ C：3D Gaussian Splatting 次世代生成・立体視レンダリング・圧縮標準

#### C-1. ステレオペア（2視点）＆ マルチビューからのフィードフォワード 3DGS
現在の `SplatStereo` は単一画像入力（`SHARP` / `InfiniSplat v1`）が中心ですが、**`ViewStereo` で整準した実写 L+R ステレオペアをそのまま 2 視点入力して 3DGS 化する**ことで、単眼 AI 推測を超えた歴史的実写の立体空間化が可能になります。

| モデル | 特徴 | 対象ワークフロー | ライセンス |
| :--- | :--- | :--- | :--- |
| **`InfiniSplat v2`**（ZJU3DV, 2026） | 幾何ブランチ（DA3 等）と属性予測を分離し、**単一画像・ステレオペア・マルチビュー・360° パノラマ**まで統一対応。大角度視点移動の破綻を大幅軽減。 | `SplatStereo` 刷新<br>`ViewStereo → SplatStereo` 2視点連携 | **PRL v1.0**（個人・学術無償、商用・組織利用も事前登録で無償） |
| **`AnySplat`**（SIGGRAPH Asia） | 未較正の複数画像から 1 回の順伝播でカメラパラメータ・深度・3DGS を同時推定。 | 実写 L+R ペアや複数アングル写真からの 3DGS 化 | **MIT License**（商用制限なし・最も導入しやすい） |
| **`DepthSplat`**（ETH Zurich / CVPR） | 単眼深度特徴とマルチビュー深度を統合し、オクルージョン・無テクスチャ面の破綻を低減。 | ステレオペアからの高速高精細 3DGS | **CC BY 4.0**（帰属表示で商用可） |

#### C-2. 立体視 3DGS の画質・快適性を引き上げるレンダリング革新
- **`StopThePop`（階層的ビュー一貫ラスタライズ）**：標準 3DGS の視点中心ソートでは、左右眼の視差差やカメラ回転時にガウシアンの前後関係が急に反転する **ポッピング（立体視では網膜闘争・眼精疲労の原因）** が発生します。階層的タイル単位リソートを現行 3-Pass LSD Radix Sort パイプラインへ統合することで、立体視 3DGS の快適性を劇的に向上できます。
- **`3DGUT`（3D Gaussian Unscented Transform, NVIDIA）**：EWA 線形近似を Unscented Transform へ置き換え、魚眼・広角・球面（360° ERP / Little Planet）投影を歪みなく描画。`PanorStereo` × `SplatStereo` 融合（360° 3DGS）の基盤技術。
- **`Mip-Splatting` ＆ `2DGS`**：`Mip-Splatting` で最大 100x ズーム時のエイリアシングを抑制し、`2DGS`（サーフェル表現）で表面法線・Half-Lambert シェーディング・ピボット深度の精度を向上。

#### C-3. 業界標準フォーマット：`glTF 2.0` (`KHR_gaussian_splatting`) ＋ `SPZ v4` ＋ `SOG`
- Khronos Group が glTF 2.0 の公式 3DGS 拡張 **`KHR_gaussian_splatting`** と、Niantic 発・MIT ライセンスの圧縮形式 **`SPZ`（v4、非圧縮 PLY 比約 90% 削減・視覚劣化ほぼゼロ）** を標準化。PlayCanvas の **`SOG`** も Web プログレッシブ配信で普及。
- **`SplatStereo` への即効メリット**：`.spz` / `.glb` 入出力対応により `.ssplat` プロジェクトや配布データの容量を約 **1/10** に削減でき、PlayCanvas / SuperSplat / WebXR との完全互換を獲得。

---

### カテゴリ D：2層 LDI 即効改善・インペインティング・復元・特徴点・Depth-Free 拡散（将来枠）

#### D-1. 【最優先・追加モデル 0 MB】現行 `StereoStudioCore` の 2 層 LDI ソフト境界合成 ＆ タイル高解像度 LaMa
実コード照合で判明した、**4K オリジナル画素忠実度を 100% 維持したまま即座に画質を伸ばせる最有力改善**です。
1. **Premultiplied Alpha ＋ Color Unmixing（ソフト境界合成）**：
   - 現行の [StudioMetalDIBR.swift](../../StereoStudioCore/Sources/StereoStudioCore/Export/StudioMetalDIBR.swift#L569-L591)（`dibr_composite_cleanplate`）は、穴の背景側フリンジ（`dOut <= dBg + 0.055f`）をクリーンプレートへフェザーする実装にとどまり、前景エッジ（髪の毛・枝葉・微細構造）に混入した元背景色を分離する Color Unmixing は未実装。
   - 軽量な Metal パス追加のみで前景フリンジのハローを大幅低減可能。
2. **タイル高解像度 LaMa（`highResTileMode` の本実装）**：
   - [StudioCleanPlateGenerator.swift](../../StereoStudioCore/Sources/StereoStudioCore/Export/StudioCleanPlateGenerator.swift#L17-L36) には `highResTileMode: Bool` プロパティとキャッシュキー組み込み（L294）が既に予約済みだが、[StudioMetalDIBR.swift](../../StereoStudioCore/Sources/StereoStudioCore/Export/StudioMetalDIBR.swift#L119) では `false` 固定・単一 512×512 推論のまま。
   - 最終書き出し時の ROI タイル高解像度 LaMa を本実装すれば、**`ViewStereo`（Single-Eye Salvage）・`2DtoStereo`・`DepthStereo`・`PanorStereo` の 4 アプリすべてのオクルージョン画質が一斉向上**。

#### D-2. LaMa 次世代インペインティング・次世代復元・彩色・難関カード整準
- **LaMa 次世代インペインター**：
  - **`RETHINED`**：軽量 CNN＋解像度非依存パッチ置換により **30 ms 以下（リアルタイム）・高解像度テクスチャ保持**。LaMa 特有の FFC（FFT）を使わないため Core ML / Core AI（ANE）変換適性が高く、`2DtoStereo` の動画 2D→3D フレーム補完の最有力候補。
  - **`Moebius`（ECCV）**：約 0.2B で 10B 級拡散インペインター（FLUX.1-Fill 級）に迫る品質かつ 15 倍以上高速。静止画 2 層 LDI クリーンプレートや両眼欠損修復の次世代候補。
- **NAFNet-GoPro 後継の復元・超解像**：
  - **`RealPLKSR` / `MambaIRv2`（非拡散 SOTA）**：ランダム性・幻覚ゼロで高速・構造忠実。左右眼で独立適用しても **網膜闘争が起きにくい**ため、ステレオ写真・動画向けの最有力後継。
  - **`RCOD`（Realism Controlled One-step Diffusion, 2025–2026）**（`OSEDiff` / `HYPIR` / `TSD-SR` 系）：1 ステップ拡散ながら「忠実度 ↔ リアリズム」を推論時に連続制御でき、極度ピンボケ救済オプションとして魅力的。
- **DDColor 次世代彩色**：**`ColorFLUX`（CVPR 2026）**（Structure-Color Decoupling で古写真の退色ドメインギャップを克服）、**`Color-Turbo` / `DA-CoLoR`**（動画一貫彩色）。重いため上位 Mac 向け高品質オプション枠。
- **難関カード整準の学習ベース特徴点マッチング**：
  - **`XFeat`（CVPR 2024, Apache 2.0）** / **`LightGlue + ALIKED`**（2026 年の再評価研究でも軽量・高速な実用性を再確認）。
  - 現行 [StereoAlignmentEngine.swift](../Sources/ViewStereo/Models/StereoAlignmentEngine.swift) の全処理を置換する必要はなく、**通常マッチング失敗（`notEnoughMatches`・高残差・極度退色・印刷網点・低コントラスト）時の自動フォールバック**として組み込むのが最も安全・低リスク。

#### D-3. 将来枠（長期調査）：Depth-Free 拡散ステレオ生成（`StereoSpace` / `StereoWorld`, CVPR 2026）
- **技術概要**：
  - **`StereoSpace`**（ETH Zurich / University of Bologna / Huawei Bayer Lab, CVPR 2026）：Canonical Rectified Space 上での視点条件付き拡散により、深度推定・ワープ・インペイントの多段工程を廃してステレオ画像を直接生成。ガラスの鏡面反射・半透明など非ランバート面まで物理的に自然に描画し、評価指標 `iSQoE`（知覚的立体快適度）・`MEt3R`（幾何整合性）を提案。
  - **`StereoWorld`**（CVPR 2026）：Unified Camera-Frame RoPE ＋水平エピポーラ行アテンション分解により、単眼動画からステレオ動画をエンドツーエンド生成。
- **StereoStudio での位置付け（明確な境界設定）**：
  - 現時点では出力解像度が 480〜1024 px 帯にとどまり、拡散モデル特有の微細な顔・文字改変が起きやすいため、**オリジナル画素忠実を掲げる `ViewStereo` 本体には不向き**であり、**将来の `2DtoStereo`（動画・単眼変換）向けウォッチ対象**として位置付けるのが妥当。
  - 将来的に高解像度化・1-step 蒸留が進んだ段階での現実解は全面置換ではなく、**「左眼＝元画質 4K を 100% 保持、右眼＝基本 DIBR 合成＋鏡面反射・ガラス・大オクルージョン領域のみ Depth-Free 拡散出力を局所ブレンドするハイブリッド方式」**。
  - なお `iSQoE` / `MEt3R` の評価思想は、モデル導入を待たずとも現行 `2DtoStereo` / `ViewStereo` の回帰ベンチマーク指標として先行参照できる。

---

### カテゴリ E：アーカイブ OCR・VLM 構造化の 3 層戦略 ＆ Diplomatic Transcription 厳守

現行の `ViewStereo` は、Vision OCR（表 3 領域＋裏面 4 方向回転）→ [StudioLLMServing.swift](../../StereoStudioCore/Sources/StereoStudioCore/LLM/StudioLLMServing.swift) → `Gemma 4 E2B`（[ViewStereoLLMServiceMain.swift](../XPCServices/ViewStereoLLMService/ViewStereoLLMServiceMain.swift#L67-L68)、Core AI ANE XPC、`vision=nil` テキスト専用）という堅牢な基盤を持ちます。ここに 2026 年の最新技術を **3 層構成** で組み合わせます。

#### E-1. 第 1 層（追加 0 MB フォールバック）：Apple `Foundation Models` framework（macOS 26〜27）
- **強み**：OS 標準オンデバイス LLM を Swift の型安全な構造化出力（`@Generable` / Constrained Generation）・ツール呼び出し・マルチモーダルプロンプト・`fm` CLI 付きで無料利用可能。`Gemma 4 E2B`（3.20 GB）未導入ユーザー向けに、**追加容量 0 MB・即時動作する軽量構造化フォールバック**として `StudioLLMServing` へ疎結合追加できる。
- **歴史資料ならではの必須ガード設計（`guardrailViolation` 罠への対策）**：
  - 19 世紀ステレオカードには戦争（南北戦争・日露戦争等）、植民地時代の旧民族呼称、古典裸体彫刻、医療・災害写真が高頻度で登場する。Apple Foundation Models の厳格なシステム安全ガードレールはローカル実行でも意図せず `LanguageModelError.guardrailViolation` を返す事例が報告されている。
  - **必須実装**：`FoundationModelsLLMServer` は `guardrailViolation` およびコンテキスト長超過（`model.contextSize` / `tokenCount(for:)` で事前確認）を捕捉した際、**即座に既存の `RuleBasedArchivalOCRParser` へフォールバック**し、「安全フィルタにより簡易抽出へ切替（歴史資料の完全解析には Gemma 4 E2B を推奨）」と控えめに案内する設計とする。これにより「0 MB 即時体験」と「無検閲・完全アーカイブ解析（Gemma 4 E2B）」の棲み分けが完成する。

#### E-2. 第 2 層（追加 DL 0 GB で VLM 解放）：導入済み `Gemma 4 E2B` の Vision オンデマンド有効化
- 既にダウンロード済みの `gemma-4-E2B-it_coreai_4k_32k.litertlm` 自体は **150M ViT（可変アスペクト比・動的 70〜1,120 トークン）** を内蔵している。
- 通常の高速テキスト処理は現行どおり `vision=nil` を維持しつつ、ユーザーが「画像から詳細解析（VLM）」を実行したときだけオンデマンドで Vision を有効化すれば、**追加ダウンロード 0 GB** で以下が実現可能：
  1. Vision OCR の信頼度が低い **手書き裏面メモ・筆記体・装飾活字** の直接 VLM-OCR 補完。
  2. 無銘カードやガラス乾板（Vérascope）の **写真内容からの自動タグ付け（被写体・建築・服装・推定年代/地域）＆ 検索索引化**。
- **実装前の必須検証（ANE / GPU 実行制約への注意）**：
  - Core AI 版 `Gemma 4 E2B` は **テキスト処理部のみが ANE（NPU）実行**され、**Vision エンコーダ（ViT）実行時は CPU / GPU（XNNPACK 等）側へ回る**特性がある（現行 [ViewStereoLLMServiceMain.swift](../XPCServices/ViewStereoLLMService/ViewStereoLLMServiceMain.swift#L67) でも不要な XNNPACK キャッシュ生成と起動遅延を避けるため `vision=nil` としている）。
  - したがって Phase 1 の PoC では、本組み込み前に必ず独立スパイクで **① 推論速度・初回キャッシュ生成時間、② ピーク RAM、③ Metal 描画および `ViewStereoLLMService.evictSharedForHeavyWorkloadIfNeeded(estimatedBytes:)`（高負荷推論前退避）との競合・共存挙動** を実測したうえで導入可否と XPC ライフサイクルを確定すること。

#### E-3. 第 3 層（特化オプション枠）：超軽量 OCR-VLM（0.9B〜3B）
- **`GLM-OCR`（0.9B, MIT/Apache 2.0）**、**`PaddleOCR-VL-1.5`（0.9B, Apache 2.0）**、**`DeepSeek-OCR 2`（3B, DeepEncoder V2）** が OmniDocBench 94% 超を達成し、多段組の読み順推定やスタンプ・印鑑（seal）認識まで単一モデルで処理可能。
- **導入判断基準**：アプリ依存（MLX Swift 追加）とモデル重複を避けるため、まず第 1 層（Foundation Models 画像入力）と第 2 層（Gemma 4 E2B Vision 解放）で実カードをベンチマークし、**Keystone/Underwood の多段組カタログ一覧や複雑スタンプで精度不足が残る場合のみ、最軽量かつ MIT/Apache 2.0 の `GLM-OCR (0.9B)` をオンデマンド特化オプションとして追加**する段階判断を推奨。

#### E-4. 歴史文書 HTR の罠：「無断現代語化（Silent Normalization）」防止と Diplomatic Transcription
- 2026 年の歴史文書 HTR 検証では、汎用 VLM が古い綴りを無断で現代語化（例：`"Antient" → "Ancient"`、`"Shew" → "Show"`、`"Publick" → "Public"`、`ſ` の置換）してしまう問題が指摘されている。
- 現行の [ArchivalOCRMetadata.swift](../../StereoStudioCore/Sources/StereoStudioCore/LLM/ArchivalOCRMetadata.swift#L215) が採る「LLM に原文丸コピーさせず Swift 側で決定論的に復元し、原本と現代語訳を分離保持する」設計は、最新のデジタルヒューマニティーズ標準（**Dual-Layer：Diplomatic Layer ＋ Normalized/Translated Layer**）に完全に合致している。
- 今後 VLM 直接 OCR を導入する際も、プロンプトへ **Diplomatic Transcription 制約（「原本の旧綴り・旧字・大文字表記・略語・句読点を絶対に現代化せず文字通り翻刻すること」）** を明示し、原本テキストと現代語訳・検索用正規化エイリアスを厳密分離する原則を徹底する。

---

## 3. アプリ別 機能向上マトリクス ＆ 投資対効果整理

| アプリ / 基盤 | 最優先で効く最新技術 | 狙えるユーザー価値 | 実装難度 | ライセンス・OS 要件・実コード状況 |
| :--- | :--- | :--- | :---: | :--- |
| **`StereoStudioCore`**<br>（全 5 アプリ共通） | ① **2 層 LDI ソフト境界合成（Color Unmixing）＋ `highResTileMode` 本実装**<br>② **`Spatial Preview` フレームワーク（2 段階同期）**<br>③ **Apple `Foundation Models` フォールバック（ガードレール保護付）**<br>④ **`RETHINED` / `Moebius` ＆ `Core AI (.aimodel)` 段階対応** | 4 アプリ同時オクルージョン画質向上、Vision Pro 実寸ライブ検品、0 MB 即時 OCR 構造化、M5 世代推論最適化。 | 低〜中 | ①はモデル追加 0 MB・受け皿既存。②③④は `#available(macOS 27.0, *)` で macOS 14+ 互換完全維持。 |
| **`ViewStereo`**<br>（歴史的立体修復・整準） | ① **`Spatial Preview` ライブ検品（`windowShiftX` / Cross-Eye）**<br>② **Apple `Foundation Models` ＋ 既存 `Gemma 4 E2B` Vision 解放**<br>③ **`WAFT-Stereo`（BSD-3-Clause）16-bit 実写ステレオ深度**<br>④ **`XFeat`（Apache 2.0）難関カード自動フォールバック整準**<br>⑤ **`GLM-OCR (0.9B)`（必要時）＆ `RealPLKSR` 復元** | Vision Pro での実寸検品、0 MB 構造化＆手書き裏面 VLM-OCR（Diplomatic 厳守）、空・壁など低テクスチャ古写真の 16-bit RGB+D 品質飛躍、極度退色カードの整準突破。 | 低〜中 | `WAFT-Stereo` は 4D コストボリューム無し＋BSD-3-Clause。RAFT（2D）と役割分担。`Gemma 4` Vision は追加 DL 0 GB。 |
| **`2DtoStereo`**<br>（2D→3D 写真・動画） | ① **2 層 LDI ソフト境界合成 ＋ `highResTileMode`**<br>② **`Video Depth Anything` / `DA3-Streaming`**<br>③ **`RETHINED`（リアルタイム動画補完）＆ MetalFX Frame Interpolation**<br>④ **将来枠：`StereoSpace` / `StereoWorld` 局所ハイブリッド** | 2D→3D 境界ハロー低減、数分超の長尺動画深度安定化、動画オクルージョンゴースト解消、将来の鏡面反射・半透明対応。 | 中〜高 | ①は `StereoStudioCore` 更新で自動反映。④は解像度・1-step 化を見極めて長期投入。 |
| **`DepthStereo`**<br>（2.5D 空間演出） | ① **2 層 LDI ソフト境界合成 ＋ `highResTileMode`**<br>② **`Spatial Preview` ライブ調整**<br>③ **`WAFT-Stereo` 由来 RGB+D の `ViewStereo` 連携強化** | Vision Pro で飛び出し感を見ながらリアルタイム演出調整、拡大・大カメラ移動時の背景引き伸ばし徹底解消。 | 低〜中 | `StereoStudioCore` 側アップデートの恩恵をそのまま享受。 |
| **`PanorStereo`**<br>（360° パノラマ立体） | ① **既存 APMP 基盤 × `PVDepth` による 360° 動画立体化**<br>② **`DA²`（SphereViT）第 2 360° 深度エンジン**<br>③ **2 層 LDI ソフト境界合成 ＋ `Spatial Preview` 連携**<br>④ **将来枠：`3DGUT` / `360-GS`（6-DoF 360° 空間化）** | 既存 `MV-HEVC + APMP` 資産を静止画から **360° 動画立体化**へ拡張、屋内外・極地の歪み低減。 | 中〜高 | `MV-HEVC + APMP` 書き出しは既に実装済み。`PVDepth` 統合で新カテゴリ開拓。 |
| **`SplatStereo`**<br>（3D Gaussian Splatting） | ① **`SPZ v4` ＋ `glTF (KHR_gaussian_splatting)` 入出力**<br>② **`StopThePop`（立体視ポッピング根絶）＆ `Mip-Splatting`**<br>③ **`InfiniSplat v2` / `AnySplat`（実ステレオ 2 視点 3DGS）**<br>④ **RealityKit `GaussianSplatResource` / `USDPreviewSession` ＆ `MLX Swift` 化** | ファイル容量 **約 90% 削減**＆Web/他ツール互換、立体視時の眼精疲労原因（ソート反転）解消、`ViewStereo` からの実ステレオ 2 視点 3DGS 生成、Python サブプロセス脱却。 | 中〜高 | `SPZ` / `AnySplat` は MIT、`DepthSplat` は CC BY 4.0、`InfiniSplat v2` は PRL v1.0（事前登録で商用無償）。 |

---

## 4. 実コード基準の推奨実装ロードマップ

### Phase 1：短期・即効フェーズ（ハイインパクト × 低リスク）
1. **`StereoStudioCore`：2 層 LDI ソフト境界合成（Premultiplied Alpha ＋ Color Unmixing）＆ `highResTileMode` 本実装**
   - 追加モデル 0 MB。既存受け皿を完成させるだけで `ViewStereo` / `2DtoStereo` / `DepthStereo` / `PanorStereo` の 4 アプリが一斉に高画質化。
2. **`StereoStudioCore` ＋ `ViewStereo`：`Spatial Preview`（`DocumentPreviewSession` 2 段階同期）最小実装**
   - `#available(macOS 27.0, *)` ＋ Weak Link で macOS 14.0 互換を維持。操作中プレビュー HEIC（デバウンス）→ 確定時フル解像度 HEIC 送信で Vision Pro ライブ検品を実現。
3. **`SplatStereo`：`.spz`（SPZ v4）＆ `glTF (KHR_gaussian_splatting)` 入出力対応**
   - MIT ライセンス仕様に基づき実装し、容量約 1/10 化と標準互換を先行獲得。
4. **`StereoStudioCore` ＋ `ViewStereo`：Apple `Foundation Models` フォールバック（`guardrailViolation` 保護付）＆ 既存 `Gemma 4 E2B` Vision 解放独立スパイク**
   - 追加 DL 0 MB でライト層向け OCR 構造化を提供しつつ、導入済み Gemma 4 E2B の ViT（CPU/GPU 実行）について推論速度・ピーク RAM・`evictSharedForHeavyWorkloadIfNeeded` 退避整合・手書き裏面 VLM-OCR（Diplomatic Transcription 制約付）を独立スパイクで実測検証。

### Phase 2：中期・コア品質飛躍フェーズ
5. **`ViewStereo`：`WAFT-Stereo`（BSD-3-Clause）Core ML / Core AI 変換検証 ＆ オンデマンド高精度ステレオ深度エンジン追加**
   - 現行 RAFT-Large（2D：色合わせ＆Cross-Eye Patching）と役割分担し、空・壁など低テクスチャ古写真の 16-bit RGB+D 品質と `SplatStereo` / `DepthStereo` ハンドオフ精度を刷新（必要に応じて `C-Fast-FoundationStereo` とモノクロ比較評価）。
6. **`ViewStereo`：`XFeat`（Apache 2.0）Core ML 難関カード自動フォールバック整準**
   - 通常マッチング失敗・極度退色・網点カード限定で自動発動させ、通常カードの速度を維持したまま整準成功率を底上げ。
7. **`SplatStereo`：`StopThePop` ＋ `Mip-Splatting` レンダラ導入 ＆ `ViewStereo → SplatStereo` 実ステレオ 2 視点 3DGS（`AnySplat` / `InfiniSplat v2`）**
   - 立体視 3DGS のポッピング解消と、歴史的ステレオ写真 2 視点からの実写ベース 3DGS 生成を確立。
8. **`2DtoStereo`：`Video Depth Anything` / `DA3-Streaming` ＆ `RETHINED` リアルタイム補完検証**
   - 長尺動画 2D→3D の時間的一貫性とオクルージョン境界品質を次世代水準へ。
9. **`ViewStereo`（条件付き）：`GLM-OCR (0.9B)` オプション検討**
   - Phase 1 の Gemma 4 E2B Vision 検証で多段組一覧表・スタンプ・装飾活字に不足が残る場合のみ追加。

### Phase 3：長期・次世代プラットフォーム統合フェーズ
10. **`Core AI`（`.aimodel`）＆ `MLX Swift` による Python サブプロセス脱却・AOT 高速化**（`SplatStereo` の完全ネイティブ Swift 化）
11. **RealityKit `GaussianSplatResource` ＋ `USDPreviewSession`**（`SplatStereo` の Vision Pro ライブ 3DGS 検品）
12. **`PanorStereo`：既存 APMP 基盤 × `PVDepth` による 360° 動画立体化 ＆ `3DGUT` 球面 3DGS 検討**
13. **`Metal 4` TensorOps / M5 Neural Accelerators / MetalFX Frame Interpolation** ＆ **`2DtoStereo` 向け `StereoSpace` / `StereoWorld` 局所ハイブリッド**（鏡面反射・半透明領域の補完）＆ **`RealPLKSR` / `RCOD` / `ColorFLUX`** 次世代復元・彩色オプション

### 4.5 本レポート外の並列トラックとの棲み分け（全体ロードマップ運用指針）

本レポートは **「外部 AI モデル・Apple 基盤技術トラック」** にスコープを絞った技術指針です。実際の開発運用では、以下のプロダクト固有トラックと並列管理し、リファクタリング・回帰防衛を挟みながら段階投入することで手戻りを防ぎます。

| トラック | 主な対象テーマ | 本レポート（外部技術トラック）との関係 |
| :--- | :--- | :--- |
| **構造防衛トラック（P1）** | ・`ViewStereoModels.swift`（8,962 行）の責務別物理分割<br>・兄弟 3 アプリ（`DepthStereo` / `PanorStereo` / `SplatStereo`）の最小スモークテスト新設 | Phase 1 #2（`Spatial Preview`）や Phase 2（`WAFT-Stereo` / `XFeat`）など大型機能を積む前の結合度低減・回帰防止土台。 |
| **独自ドメイン資産トラック（P2）** | ・`splitana_src` アナグリフ分解・復元<br>・実寸（7×3.5 in）トンボ＆裏面付き両面印刷 PDF・スタンドアロン HTML ギャラリー<br>・Vérascope（ガラス乾板）対応<br>・`MAGE` 公開待ちウォッチ | ViewStereo 固有の歴史アーカイブ価値を差別化する縦掘り領域。外部技術トラックと並行して優先度を調停。 |

---

## 5. 参考・主要出典キーワード一覧（2025–2026）

- **Apple Platforms（WWDC25 / WWDC26）**: `Spatial Preview` Framework (`DocumentPreviewSession`, `USDPreviewSession`, `SpatialPreviewDevicePicker` — WWDC26 *Discover the Spatial Preview framework*), `Apple Projected Media Profile (APMP)`, RealityKit `GaussianSplatResource` & `GaussianSplatComponent`, `Core AI` (`coreai-torch`, `.aimodel`), `Metal 4` (`MTLTensor`, `MTL4MachineLearningCommandEncoder`, FP4/FP8/INT2, M5 Neural Accelerators, MetalFX Denoising & Frame Interpolation), `MLX Swift`, `Foundation Models` Framework (`@Generable`, multimodal, `fm` CLI, `guardrailViolation`)
- **Stereo / Depth / Panorama**: `WAFT-Stereo` (ECCV 2026, Princeton VL, BSD-3-Clause) & `WAFT` (ICLR 2026 Oral), `Fast-FoundationStereo` & `C-Fast-FoundationStereo` (CVPR 2026, NVIDIA), `Depth Anything 3` / `DA3-Streaming` (ByteDance-Seed), `Video Depth Anything` (CVPR 2025), `DAP` (CVPR 2026), `DA²` (SphereViT, ICLR 2026), `PVDepth`
- **3DGS & Standards**: `InfiniSplat v2` (ZJU3DV, PRL v1.0), `AnySplat` (SIGGRAPH Asia, MIT), `DepthSplat` (CVPR, CC BY 4.0), `StopThePop`, `Mip-Splatting`, `3DGUT`, `2DGS`, Khronos `KHR_gaussian_splatting` & `KHR_gaussian_splatting_compression_spz` (`SPZ v4`, MIT), PlayCanvas `SOG`
- **OCR / VLM / Restoration / Matching / Future NVS**: `Gemma 4 E2B` (LiteRT-LM + Apple Core AI ANE), `GLM-OCR` (0.9B, MIT/Apache 2.0), `PaddleOCR-VL-1.5` (Apache 2.0), `DeepSeek-OCR 2` (3B), Historical HTR Diplomatic Transcription vs. Silent Normalization, `Moebius` (ECCV), `RETHINED`, `RealPLKSR`, `MambaIRv2`, `RCOD` / `OSEDiff` / `HYPIR` / `TSD-SR`, `ColorFLUX` (CVPR 2026), `DA-CoLoR`, `XFeat` (CVPR 2024, Apache 2.0), `LightGlue + ALIKED`, `StereoSpace` & `StereoWorld` (CVPR 2026, `iSQoE` / `MEt3R`)
