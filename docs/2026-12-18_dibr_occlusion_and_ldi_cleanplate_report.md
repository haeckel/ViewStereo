# 2D→3D オクルージョン処理刷新・LaMa クリーンプレート 2層 LDI 共通化レポート

- **作成日**: 2026-12-18
- **対象モジュール / アプリ**:
  - `StereoStudioCore`（共通コア）
  - `ViewStereo`（2D→3D 静止画・動画変換）
  - `DepthStereo`（リアルタイム 120fps 2.5D デプスメッシュ LDI）
  - `PanorStereo`（360° 全天球パノラマ / 平面 2層 LDI・フレーム毎 3D 書き出し）

---

## 1. 背景と課題（根本原因）

ViewStereo の 2D→3D 変換機能において、人物や細い木などの前景オブジェクト周辺で**深刻な二重像（分身ゴースト）**が発生し、実用域に達していない問題が報告されました。

### 従来の実装の根本欠陥
従来の `StudioMetalDIBR.swift` および CPU フォールバック（`StudioVideoDepthSynthesizer.swift`）は、**出力画像の座標 $x$ で元画像の深度マップ $d(x)$ を直接参照する 1パス逆ワープ近似** を採用していました。

- **前景が移動した先の背景位置**: 元画像では背景深度のため背景が描画され、前景の端が切り落とされる。
- **前景が移動して空いたオクルージョン位置**: 元画像では前景深度のため前景画素を再度サンプリングしてしまい、前景のシルエット位置に**分身ゴースト**が張り付く。
- さらに、GPU / CPU 間で `depthGamma` / `depthContrast` の計算式に食い違いが存在していた。

---

## 2. アーキテクチャ刷新の経緯と到達点

実写検証（`2 (3).jpeg` / 4032×2268）および `DepthMakerMac.app` との比較検証を通じて、以下の段階的改善を実施し、最終的に**ソース空間 LaMa クリーンプレート＋非破壊 Z-Buffer（2層 LDI）**へ到達しました。

| フェーズ | 採用方式 | 改善された点 | 残った課題 |
|---|---|---|---|
| **従来** | 1パス逆ワープ近似 | 高速 | 人物の分身ゴースト、輪郭欠け |
| **試作 1** | 単層 4パス Z-Buffer ＋ 視点別 1D パッチ穴埋め | 人物の分身ゴースト解消 | 低解像度深度斜面による横筋、水面の縦継ぎ目、細い木の枝葉が横縞モザイク化 |
| **試作 2** | ソース空間 Push-Pull クリーンプレート ＋ 非破壊 Z-Buffer | 細い木の枝葉 100% 保護、横縞ゼロ、左右整合 | Push-Pull 特有の低周波ボケ（のっぺりした霧） |
| **最終版** | **ソース空間 `LaMa.mlmodelc` クリーンプレート ＋ 非破壊 Z-Buffer ＋ 自動エッジクロップ** | **分身ゼロ・細い枝完全保護・写真レベルの背景補完・左右 100% 整合（視野闘争ゼロ）・画面端の横引き伸ばし完全解消** | 4K 等倍時の解像感・半透明境界（髪の毛等）は今後の発展課題 |

### DepthMakerMac.app との比較考察
- **オクルージョン背景補完**: DepthMakerMac では細い木の枝の背後や帽子付近に 1D 水平補完特有の横引き伸ばしスジが見られたのに対し、新 ViewStereo（LaMa クリーンプレート方式）では横縞ゼロで水面・柵・木々・空が自然に繋がることを確認。
- **エッジ解像度**: 静止画では動画向け 854×480 モデル（Depth Pro 2 L）ではなく **Apple Depth Pro（1536×1536）** を使用することで、枝 1 本 1 本・帽子のつば・股の間まで DepthMakerMac 同等以上のシャープな輪郭と、それを上回る背景自然さを両立。

---

## 3. 実装内容の詳細

### 3.1 `StereoStudioCore`：共通 Clean-Plate API と DIBR エンジン刷新

1. **`StudioCleanPlateGenerator` 新設**（`StereoStudioCore/Sources/StereoStudioCore/Export/StudioCleanPlateGenerator.swift`）
   - 公開型:
     - `StudioDepthConvention`（既存の `StudioHandoff.swift` 定義に `Sendable` と `.nearIsOne` / `.nearIsZero` エイリアスを追加し、ViewStereo 系 `0.0=奥〜1.0=手前` と DepthStereo/PanorStereo 系 `0.0=手前〜1.0=奥` の規約逆転を型レベルで吸収）
     - `StudioCleanPlateOptions`（`useLaMa`, `depthConvention`, `isEquirectangular`, `highResTileMode`, `preferredAppFolder`, `halfBaselinePx`, `depthGamma`, `depthContrast`）
     - `StudioCleanPlateResult`（作業解像度 `width × height`、`backgroundRGB`、`backgroundDepth`、`holeMask`、`foregroundMask`、`usedLaMa`）
   - **多層前景自動検出**: 深度段差伝播（左→右・右→左の 2 パス）＋局所最小深度補助により、太い人物胴体から細い木の枝葉まで幅制限なく前景を自動抽出（連続的な地面や壁は保持）。
   - **LaMa CoreML 統合＋フォールバック**:
     - `StudioModelLocator` で共有配置済みの `LaMa.mlmodelc` / `LaMa.mlpackage` を横断検出し、`computeUnits = .cpuAndGPU` でソース空間 1 回のみ推論。
     - 未導入環境や `useLaMa: false` 時はエラーにせず 2D マルチスケール Push-Pull へ透過フォールバック（`usedLaMa == false`）。
   - **メモリ保護**: 不要な 4K CPU 配列確保を避け作業解像度（LaMa 最大 800px / Push-Pull 最大 512px）で返却。内部キャッシュは直近最大 2 件の LRU 上限を設定。
   - **360° Equirectangular 対応（`isEquirectangular: true`）**:
     - 左右 12% の水平循環パディング（Horizontal Wrap-around Padding）を付与した拡張キャンバスで多層前景検出・ダイレーション・Push-Pull・LaMa を一貫実行。
     - 中央 360° を切り戻す際、左右境界帯（`blendW`）を `smoothstep` で対称フェザリング（経度 ±180° の両端が `0.5 : 0.5` で連続一致）し、縦の継ぎ目を完全に解消。

2. **`StudioMetalDIBR` / `StudioVideoDepthSynthesizer` 刷新**
   - `StudioCleanPlateGenerator` へクリーンプレート生成を委譲し単一ソース化。
   - Metal 4 パス構成:
     - **Pass 0 (`dibr_refine_depth`)**: RGB エッジガイド付き 3×3 Joint Bilateral Upsampling + 統一ガンマ/コントラスト
     - **Pass 1 (`dibr_forward_splat`)**: 細い枝も消さない非破壊 1D 水平スパン Z-Buffer スプラッティング
     - **Pass 2 (`dibr_composite_cleanplate`)**: クリーンプレート背景の左右幾何学整合ワープ ＋ 4K 有効画素の厳密逆算合成（背景側ハローのみ穏やかにフェザー）
     - **Pass 3 (`dibr_crop_zoom`)**: 最大背景シフト量 `ceil(max(focusVal, 1 - focusVal) * halfBaseline) + 2` px 分の等倍アスペクト自動エッジクロップ（Catmull-Rom バイキュービック補間で 4K 鮮鋭度維持）
   - CPU フォールバックも同仕様へ刷新。
   - `useLaMaCleanPlate` / `autoCropBorders` デフォルト引数を追加し、静止画（LaMa）と動画（高速・チラつきゼロの Push-Pull）を安全に分離。

### 3.2 `ViewStereo` への適用
- `ViewStereoDepthSynthesizer.swift`: 新規引数（`useLaMaCleanPlate`, `autoCropBorders`）を透過委譲。
- `ViewStereoVideoProcessor.swift`: 動画 2D→3D パイプラインでは `useLaMaCleanPlate: false, autoCropBorders: true` を指定し、高速かつフレーム間チラつきのない出力を保証。

### 3.3 `DepthStereo` への 2段プログレッシブ LDI 接続（Step 1）
- `DepthMeshRenderer.swift`:
  - ロード直後は従来の即時 Push-Pull で 120fps 表示を開始し、`enableAILDIInpainting` が ON の場合のみバックグラウンド `Task.detached` で `StudioCleanPlateGenerator.generate(..., depthConvention: .nearIsZero)` を非同期実行。
  - 単調増加の `ldiGenerationID` と `aiLDITask?.cancel()`（`destroy()` / シーン切替 / トグル OFF 時）で Stale Update を完全に遮断。
  - `ldiLock` 下の `LDISnapshot` により、`backgroundTexture`・`backgroundDepthTexture`・`usesMultiLayerFGMask` を描画フレーム間で一括アトミック差し替え。
  - Metal シェーダー `layerPass == 1` に `bgDepthTex [[texture(3)]]` を追加し、多層 LDI 時は `smoothstep(0.018f, 0.055f, bgD - sampledRawD)` でハードカットなしのソフト遷移を実現。
- `MetalSceneRenderer.swift` / `MetalSceneView.swift` / `ContentView.swift`:
  - 既存の `DepthInspectorView` トグル（「LaMa AI背景インペイント2層分離」＝ `settings.enableAILDIInpainting`）を `DepthMeshRenderer` へ完全接続。

### 3.4 `PanorStereo` への 360° ラップアラウンド LDI 接続（Step 2）
- `PanorStereoPerFrame3DExporter.swift`: ビューポート透視投影フレーム書き出しであることを事前確認のうえ、`useLaMaCleanPlate: false, autoCropBorders: true` を適用。
- `DepthMeshRenderer.swift` / `MetalSceneRenderer.swift` / `MetalSceneView.swift` / `DepthInspectorView.swift` / `ContentView.swift`:
  - `DepthStereo` と同等の 2段プログレッシブ LDI（世代管理・アトミック切替・`smoothstep` ソフト遷移）を **360° パノラマパス（`panoSampler`）と平面展開パス（`colorSampler`）の両方** に実装。
  - パノラマ表示／2:1 ERP 判定に応じて `isEquirectangular` を自動連動させ、`DepthInspectorView` にも「LaMa AI背景インペイント2層分離」トグルを追加。

---

## 4. 検証・テスト・ビルド結果

### 自動テスト（`swift test`）
- **`StereoStudioCoreTests`（全 25 件パス）**:
  - `testDIBRForwardZBufferEliminatesGhostingAndFillsOcclusionWithBackgroundGPUAndCPU`（GPU/CPU 両経路・フル解像度/低解像度深度でのゴーストゼロ検証）
  - `testDIBRAutoCropBordersEliminatesEdgeStretchArtifacts`（GPU/CPU 両経路での画面左右端引き伸ばし帯除去検証）
  - `testCleanPlateGeneratorDepthConventionsAndFallback`（`.nearIsOne` / `.nearIsZero` 深度規約整合・透過フォールバック・作業解像度上限検証）
  - `testCleanPlateGeneratorEquirectangularSeamContinuity`（経度 ±180° を跨ぐ被写体の前景検出・背景補完・両端シーム連続性検証）
- **`ViewStereoTests`（全 19 件パス）**: 既存機能へのデグレードなし。

### Release ビルド・アプリ反映（`AGENTS.md` 準拠）
- `ViewStereo.app`：Release ビルド成功・配置・`codesign --force --deep --sign -` 済み。
- `DepthStereo.app`：Release ビルド成功・配置・`codesign --force --deep --sign -` 済み。
- `PanorStereo.app`：Release ビルド成功・配置・`codesign --force --deep --sign -` 済み。

---

## 5. 今後の発展課題（バックログ）

2025〜2026 年の最新研究動向を踏まえ、さらなる品質向上に向けた発展候補を以下の優先度で整理しました（今回は見送り・将来課題として記録）。

1. **【優先度 1】ROI タイル高解像度 LaMa ＋ Premultiplied Alpha ソフト境界合成**
   - 4K 等倍時のオクルージョン帯解像感を 2〜3 倍向上させると同時に、髪の毛・ボケ境界の半透明領域（$C = \alpha F + (1-\alpha)B$）を色分離＋乗算済みアルファでハローゼロ化。
   - `StudioCleanPlateOptions.highResTileMode` をすでに予約フィールドとして確保済み。
2. **【優先度 2】Apple SHARP（`sharp.mlpackage`）のハイブリッド統合**
   - 共有フォルダに導入済みの Feed-Forward 3DGS モデルを静止画 2D→3D の上位オプションとして選択可能にし、大視差・複雑な重なりに対応。
3. **【優先度 3】Depth-Free 拡散ステレオ生成（StereoSpace / StereoWorld 系）の蒸留モデル**
   - ガラス・鏡面反射など単一深度マップの物理限界を超える次世代エンジン候補（Apple Silicon ローカル高速化・4K 忠実度確保が整い次第検討）。
