# ViewStereo 🎞️✨

[![Version](https://img.shields.io/badge/version-0.8.2-brightgreen.svg)](https://viewstereo.p-media.jp/)
[![Status](https://img.shields.io/badge/status-Early%20Development-amber.svg)](#development-status)
[![Platform](https://img.shields.io/badge/platform-macOS%2027.0+-lightgrey.svg)](https://apple.co/macos)
[![Technology](https://img.shields.io/badge/tech-Card%20Segmentation%20%7C%207--DoF%20Homography%20%7C%20WAFT--Stereo%20%7C%20Gemma%204%20Vision-orange.svg)](https://viewstereo.p-media.jp/)

**ViewStereo** is a professional macOS studio application for automatically detecting, geometrically rectifying, and restoring 19th-century historical stereoview cards (stereographs / stereo cards) and modern stereo photographs into pristine digital 3D media—including Apple Vision Pro Spatial Photos (MV-HEVC), Side-by-Side (SBS), Anaglyph, MPO, and digitally remounted archival stereoview cards.

> [!WARNING]
> **Early Development Status & User Participation / 開発初期段階のお知らせ**
> **ViewStereo** is currently under **active development** and in an **early stage of development** (現在開発中・特に開発初期段階). Users who download and use this application are participating in **improving the app's specifications and debugging** (アプリの仕様向上およびデバッグ作業へのご協力). Please expect potential instability, unexpected bugs, and breaking changes to features or UI as development evolves.

Designed as the archival restoration and geometric alignment flagship in the **Stereo Creative Studio** family (alongside **2DtoStereo**, **SplatStereo**, **DepthStereo**, and **PanorStereo**), **ViewStereo** focuses exclusively on real stereoscopic photography—combining Core ML segmentation (`StereoCardSeg` + `SAM 2.1 Tiny` / `SAM 3`), 7-DoF symmetric homography optimization, intelligent stereo window placement, Single-Eye AI 3D Salvage (2-layer LDI soft-edge Color Unmixing & `highResTileMode` ROI LaMa), optional WAFT-Stereo stereo depth estimation, 3-region front-face & Verso Vision OCR, Cross-Eye Patching, on-device multimodal Language AI (Gemma 4 E2B Text ANE + Vision GPU via isolated XPC with zero-footprint Apple `FoundationModels` fallback), and historical digital remounting in a native Dark-First **macOS 27.0+** Apple Silicon workflow (with on-demand shared AI models). For dedicated 2D-to-3D photo and video conversion, use our companion app **2DtoStereo**.

---

## 🚀 Key Features

### ⚡ v0.8.2 New: Phased Archival Pre-Pass for Batch (Front/Verso OCR + Gemma Text Pass 1 → Single XPC Shutdown → Depth/Export)
- **バッチ前にカード表裏 OCR・AI メタデータを先行一括抽出（Phase 1/2 → Phase 2/2）**: 新トグル「バッチ前にカード表裏 OCR・AI メタデータを先行一括抽出」を追加。Phase 1/2 で対象カードの表裏 OCR 読取と Gemma 4 Text Pass 1 AI メタデータ抽出を先に一括完了し、深度推論前に Gemma XPC を 1 回だけ解放してから、Phase 2/2 で深度推論・修復・書き出しバッチをクリーンなメモリ状態で連続実行します（都度の XPC ロード／アンロードの繰り返しを解消）。

### 🎞️ v0.8.1 New: WAFT-Stereo 2-Pass LRC Re-baselining, Disparity Analysis & Multiview Export
- **WAFT-Stereo 2-Pass LRC リベースライン ＆ 高密度視差解析統合**: `StereoStudioCore` の WAFT-Stereo 2-pass Left-Right Consistency（LRC）を視差量調整（Re-baselining）および高密度視差解析へ統合し、遮蔽境界の破綻を抑えた安定した視差再構築を実現しました。
- **多視点出力（WAFT-Stereo）新搭載**: 左右 2 視点から中間視点を補間合成する「多視点出力（WAFT-Stereo）」を追加。滑らかなウィグル GIF（`6視点` / `10視点`）、Looking Glass Quilt PNG、およびレンチキュラー印刷向け `12視点 PNG 連番...` の直接書き出しに対応しました。

### 🌟 v0.8.0 New: macOS 27.0+ Native Foundation, WAFT-Stereo Depth, Gemma 4 Vision GPU + FoundationModels 3-Tier Fallback & 2-Layer LDI ROI LaMa
- **`macOS 27.0+` ネイティブ基盤統一（`Edition: 2026.12 · macOS 27 Native`）**: 最小システム要件を `macOS 27.0+`（Apple Silicon）へ統一し、OS 要件ガード付きの専用自動アップデートチャネル（`update-macos27.json`）へ移行しました（`macOS 14〜26` 環境向けには最終互換版 `v0.7.2` を公式サイト・GitHub Releases でアーカイブ維持します）。
- **WAFT-Stereo 次世代ステレオ深度エンジン統合（オンデマンド・RAFT768 自動フォールバック付き）**: 設定画面から `WAFT-Stereo DAv2S-4`（640×640 FP16 Core ML、BSD 3-Clause / DAv2-S Apache 2.0、SHA-256 検証付き）をオンデマンド導入でき、実写ステレオペアからの高精度 16-bit 深度マップ・16-bit RGB+D 書き出し・`DepthStereo` / `SplatStereo` Handoff に対応しました（未導入時は同梱 RAFT768 へ自動フォールバック）。
- **Gemma 4 E2B Vision（GPU オンデマンド VLM）＋ Apple `FoundationModels` 3 段フォールバック**: 独立 XPC Service（`jp.p-media.ViewStereo.LLMService.xpc`）上で画像と OCR を直接理解する Gemma 4 E2B Vision GPU モード（MLDrift / Metal 3 キャッシュ分離管理・XPC 競合修正）を統合。Gemma 4 未導入時は追加容量 0 MB の Apple Intelligence（`FoundationModels`）へ自動フォールバックし、さらに利用不可環境ではルールベース抽出へ安全に縮退する 3 段構成を採用しました。
- **片眼 AI 3D サルベージ高品位化（2 層 LDI ソフト境界 Color Unmixing ＆ `highResTileMode` ROI LaMa）**: `StereoStudioCore v1.1.0` のソフト境界 Color Unmixing と高解像度 ROI LaMa インペインティングを有効化し、片眼救済 3D 合成時の輪郭ハローや遮蔽領域の破綻を大幅に低減しました。
- **内部アーキテクチャ整理**: `ViewStereoModels` の 5 ドメイン分割と `StereoCardSegmenter` の Keep Arch 状態分離を実施し、将来のマルチウィンドウ・保守性を強化しました。

### 🎯 v0.7.2 New: Inscribed Crop Inner, Unified WYSIWYG/Restored Handoff & Cross-Eye Export Parity
- **矩形クロップ (`.cropInner`) の最大面積・軸平行内接矩形クロップ実装 ＆ アーチマスク整理**: 左右実マスク交差（高アルファ閾値＋解像度適応安全インセット）から最大面積・軸平行内接矩形を厳密算出し、四隅丸角・アーチ台紙角を完全除去（自動抽出および `maskGuideOverride` / Dewarp 両経路で一貫適用）。`.cropInner` 時の不要なアーチマスク残留も遮断しました。
- **再整準順序 ＆ 保存キューのバグ修正**: `applyRecipeAndRealign()` のキャッシュ無効化・設定確定順序をリロード前へ是正してフォルダ設定／`.vstereo` サイドカーによる設定巻き戻しを遮断し、`StereoWorkbenchSaveQueue` の文字列比較バグを修正しました。
- **Send to Studio (Handoff) の復元パイプライン統一 ＆ WYSIWYG 追従**: `sendToStudioApp` を通常 RGB+D 書き出しと同一の `preparePhysicalStereoBuffersForExport`（トーン・デブラー・AI 彩色・赤スタンプ除去・Cross-Eye Patching）および WYSIWYG アーチマスク追従へ統一しました。
- **Cross-Eye Patching 書き出し整合 ＆ 品質改善**: Separate L/R・バッチ・Quick Export における物理 L/R 不変条件と `isSwapped` 適用位置を統一し、重複ローカライズキー解消・SwiftPM 未宣言警告解消・書き出し 13 形式ドキュメント同期を実施しました。

### 🩹 v0.7.1 New: Cross-Eye Patching: Automated Candidate Overlay, Guardrails & Manual Brush Editor
- **片側破損の相互補完 (Cross-Eye Patching · Step 1)**: 共有 RAFT 密オプティカルフローによる対応点照合とオクルージョン除外ガードレールを用いて、左右どちらか一方のみに存在する赤透かし・シミ・カビ・物理的欠損を自動検出し、反対側の健常な眼から補完します。「自動候補オーバーレイを表示」、対象眼切替（`Auto` / `左 → 右` / `右 → 左`）、`適用` / `リセット` に対応し、プレビューキャッシュ・一括処理・書き出し・`.vstereo` 永続化へ統合しました。
- **手動ブラシ補正 ＆ コンテキストフォールバック (Step 2)**: `手動ブラシ...` から専用エディタ（`Cross-Eye ブラシ`）を開き、左眼・右眼それぞれへ `修復対象 (Include)` / `保護除外 (Exclude)` ストロークを解像度非依存の正規化座標で描画できます（優先順位：`Exclude > Include > Auto`、ブラシ半径・1手戻す・全消去対応）。

### 🏛️ v0.7.0 New: Archival Bottom Digest Remount, Classic 3-Zone Letterpress & Spatial Photo (MV-HEVC HEIC) IPTC/EXIF Metadata
- **台紙「下部ダイジェスト (AI / OCR)」新デフォルト ＆ クラシック 3 面活版刷新**:
  - 写真内部の看板文字誤採取を起こしていた「中央上番号」を UI・OCR・描画すべてから廃止しました。
  - 下部余白 1 ヶ所へ 1〜2 行の書誌ダイジェスト（タイトル＋日本語訳＋出版社／撮影地／年代）を活版印字する **`下部ダイジェスト (AI / OCR)`** を新デフォルト化（日本語起動時は `原文 + 日本語`、他言語は `原文` を自動選択）。狭余白時の自動縮小＆1 行フォールバック・`·` 区切り末尾からの省略優先・印画紙領域非侵入・複数行折返し入力欄・旧キャッシュの Stale 後方互換判定を実装しています。
  - 従来の 3 面配置（中央上なし）も **`クラシック 3 面活版`** として任意選択でき、文字サイズ・視認性を実物活版に近づけて強化しました。
- **Spatial Photo (MV-HEVC HEIC) への IPTC/EXIF アーカイブメタデータ埋め込み（Track 2）**:
  - `SpatialPhotoExporter` へ非破壊ホワイトリスト 2 階層マージを追加し、`kCGImagePropertyGroups` / `kCGImagePropertyHEIFDictionary`（空間写真コンテナ構造）を完全保護しつつ左目（index 0・Primary Image）へ IPTC/EXIF/TIFF を付与。
  - 確定年（`circa: false` かつ `1840...1960`）では `IPTC DateCreated` に加えて `EXIF DateTimeOriginal` も併記し、macOS「写真」アプリ・Apple Vision Pro での撮影日表示とキーワード検索に対応（`circa: true` は日付フィールド非記録）。単枚・Quick Export・Photos/Share・バッチ書き出しの全経路で `cardConfig`・`archivalMetadata`・`embedArchivalMetadataOnExport` トグルを統一しました。

### 📜 v0.6.0 New: Verso (Card Back) Pairing, Dedicated Verso Vision OCR, Gemma 4 E2B `[CARD SIDE: VERSO_BODY]` Integration & 2D Verso Overlay
- **英語標準の裏面（Verso）自動ペアリング ＆ 手動紐付け（`.vslib` 2 層保存・`itemHash` 不変）**:
  - 同一フォルダ内の表面・裏面を拡張子違い（例：`.tif`＋`_verso.jpg`）も含めて自動ペアリング（公式推奨 `<base>_back` / `<base>_verso`、明示 `<base>_front`/`_back`・`_recto`/`_verso`、L/R 分離 3 ファイル `<base>_L` + `_R` + `_back`/`_verso`、厳格 1 文字 `_f`/`_a`/`_b`）。既存の `_L`/`_R`・`consecutiveLR`・バッチ処理と競合しない前段分離 3 段階構造を採用し、相方不在の孤立裏面は隠さず通常一覧へ残置します。
  - 左ファイルブラウザの `Verso` バッジおよび右クリックメニュー（「裏面画像を紐付け…」「裏面を表示」「裏面画像を変更…」「裏面の紐付けを解除」）から、サブフォルダを含む任意画像の手動紐付け・解除（自動復活防止）に対応。表面基準の `itemHash` は不変で、既存の整準・マスク・`.vstereo` v2 と完全両立します。
- **裏面専用 Vision OCR（`StereoCardVersoAnalyzer`）＆ 左ブラウザ全文検索統合**:
  - 長辺 1024px 縮小画像での 4 方向自動正立プローブ（0°/90°/180°/270°、4 頂点進行ベクトル評価）→ 元解像度マルチパス本 OCR の 2 段構成を実装。暖色（黄・ピンク・オレンジ）台紙セーフな前処理を表面 OCR と共有し、1〜3 段組の自動検出およびガター跨ぎ時のカラム別物理クロップ再 OCR により 2 段組の左右混入を根絶します。
  - 裏面 OCR はオンデマンド実行＋指紋キャッシュ（`auto/<itemHash>.json`）で管理し、抽出本文を左ブラウザ検索インデックスへ自動統合します。
- **Gemma 4 E2B `[CARD SIDE: VERSO_BODY]` 統合 ＆ 品質ガード強化**:
  - Pass 1 投入前処理により、Keystone / Underwood の 6 ヶ国語タイトル帯（キリル文字含む）分離、美術館アクセッション番号（`84.XC.*` 等）・現代図書館スタンプ（`Glencoe Public Library` 等）の事前除去、シリーズ全点一覧表（番号付き／番号なし 3 段組・ditto 記号）の誤タイトル抽出ガード＆圧縮、長文 1,400 文字安全トリムを実現。表面キャプションが空のカードでも単独解説・紙ラベルの裏面からタイトル抽出が可能です。
  - Pass 2 は最大出力トークンを `2048` へ拡張し、2,200 文字超の長文を空行区切り 2 チャンク分割翻訳＋結合後 Unicode スクリプト検証へ対応しました。
- **立体視状態非破壊の軽量 2D 裏面オーバーレイ ＆ 表裏切替 UI**:
  - キャンバス上部の `[ 表面 | 裏面 ]` 切替で、`cachedRAFTFlow`・7-DoF 整準・Workbench 状態を一切破棄・再計算せずに裏面を 2D オーバーレイ表示（ズーム・パン・左/右 90° 手動回転＆再 OCR・一覧表チップ・インスペクタ内 OCR 折りたたみプレビュー＆コピー）。

### 🌈 v0.5.3 New: RAFT AI Spatial Color Matching, Depth Scale (Re-baseline), 16-bit Depth/RGB+D Export & IPTC Archival Metadata
- **RAFT AI 空間カラーマッチング**: カラーマッチング方式に「RAFT AI（空間変動・高精度）」を追加（従来の「高速ヒストグラム」と選択式・補正強度スライダー／対称モード付き）。同梱の RAFT-Large（768×768 Core ML、BSD-3-Clause）による密オプティカルフローで左右の対応点を抽出し、片側だけのカビやシミを除外しながら露光差・退色・日焼けムラを空間的に統一します（単眼 2D→3D モードではスキップ）。
- **視差量調整（立体感・リベースライン）**: ステレオウィンドウ面を固定したまま実写ステレオの視差量を 50%〜150% で調整するスライダーを追加。100% 時は完全バイパスでオリジナル無劣化を維持し、設定はプレビューキャッシュ・一括処理・保存に連動します。
- **16-bit 深度マップ / RGB+D 書き出し**: RAFT フローを共有した高密度視差解析により、書き出し形式に「深度マップ (16-bit PNG)」「RGB+D (16-bit 左右結合 PNG)」を追加。
- **アーカイブメタデータ (IPTC) 埋め込み**: 「書き出し時にアーカイブメタデータ (IPTC) を埋め込む」設定を追加し、全書き出し経路で IPTC/EXIF メタデータを付与できるようにしました。

### 🧠 v0.5.2 New: On-Device Language AI Archival OCR Structuring (Gemma 4 E2B ANE XPC) & Overhauled 4-Region Vision OCR
- **ローカル言語 AI（Gemma 4 E2B Core AI 4K–32K）によるアーカイブ OCR 構造化＆日本語訳ドラフト**:
  - `ViewStereo` 本体は **`macOS 14.0+` 維持**のまま、言語 AI（Apple Neural Engine / Core AI）のみ **`macOS 27.0+`** で独立 XPC Service（`jp.p-media.ViewStereo.LLMService.xpc` / `CLiteRTLM_mac.xcframework` v0.21.0）上で 100% オフライン実行（`macOS 14〜26` ではルールベース簡易抽出＋案内表示で安全動作）。
  - モデル本体（約 `3.20 GB`、Apache 2.0、Hugging Face からオンデマンド取得・レジューム・SHA-256 検証）＋永続 ANE キャッシュ（約 `1.11 GB`、事前空き容量 `6 GB` 以上、共有フォルダ `~/Library/Application Support/StereoStudio/Models/` 保存）。初回最適化（約 2〜3 分・一時約 `1 GB` 自動削除）と「今すぐ最適化」導線、アイドル自動停止（既定 `180 秒`）・高メモリ推論（Depth Pro 2 / SAM 3 / NAFNet・DDColor）前自動退避・同期終了による 0 MB リセットに対応。
  - **1-shot ハイブリッド Pass 1 構造化抽出**（`Original Title` 主表示＋日本語タイトル AI ドラフト、`.vslib` 既存 2 層キャッシュ `auto/` 保存＆手動設定 `items/` 非上書き保護、ファイルブラウザ横断検索索引連携）および**オンデマンド Pass 2 日本語訳ドラフト生成**（空/ノイズ入力ガード・想定外文字種検出）を搭載。
- **19 世紀ステレオカード表面 4 領域 Vision OCR の抜本改善**:
  - バフ・サーモン・黄土色など暖色台紙での赤透かし除去誤爆を修正し、下部キャプションのタイル分割＆白抜き内側スキャン、左右マージン全高拡張＆`+90°`/`-90°` 両回転自動選択を実装。
  - プレビューキャッシュ経由時の自動 OCR 起動に対応し、台紙タブに「OCR 再読み取り」ボタンを追加。

### 📖 v0.5.1 New: Bilingual In-App Help Switcher & Documentation Sync (`StudioDocumentationSupport`)
- **アプリ内ヘルプの日英言語ピッカー ＆ 言語連動オンラインマニュアル**: `StereoStudioCore` の `StudioDocumentationSupport` により、ヘルプウィンドウ内の日英切替ピッカー・オンラインマニュアルボタン・ヘルプメニュー導線を統一。
- **ドキュメント最新化 ＆ 分離済み機能の旧記述削除**: `docs/manual_ja.md`・`docs/specification.md`・オンラインマニュアル（日英）から v0.4.0 で `2DtoStereo` へ独立分離した 2D 動画・空間ビデオの旧記述を削除し、現行のリアルステレオ修復仕様へ完全同期。

### ✨ v0.5.0 New: 2026.12 Shared Model Hub Milestone (`StereoStudioCore v1.0.0`)
- **全 5 アプリ共通 AI モデルハブ完全統合**: 共通保存先 `~/Library/Application Support/StereoStudio/Models/`（深度 9 種＋補助 3 種）および `StereoStudioCore v1.0.0` マイルストーン基盤へ完全統合。
- **リアルステレオ修復スタジオの集大成**: v0.4.0 のリアルステレオ純化と v0.4.1 の超軽量化（176 MB）・AI 彩色 2 モード刷新・Swift 警告 0 件化を正式マイナーマイルストーンとして統合し、About 画面に共通エディション名（`2026.12 · Shared Model Hub`）を表示。

### 📦 v0.4.1 New: Ultra-Light Bundle (~1.0 GB → 176 MB), Shared AI Model Manager & Revamped 2-Mode AI Colorization
- **アプリ容量の大幅削減 & 補助 AI モデル共有管理**: 同梱していた `DDColor-Large` を実機検証済み FP16 版（サイズ半減・約 1.35〜1.46 倍高速・知覚無劣化）へ移行し、GitHub Releases（`haeckel/StereoStudio-Models`）からのオンデマンド導入に変更。深度 9 種＋補助 3 種（`DDColor-Large FP16` / `DDColor Tiny` / `LaMa`）の 1 クリック取得／削除・一括メモリ解放・バッチ未導入ガードを追加。
- **AI 彩色 2 モード刷新 & 仕上げ**: `Natural Full Color (AI)` に暗部クロマガードを追加し、`1890s Hand-Tinted (Watercolor)` を透明水彩ウォッシュへ刷新（`Warmth` は 1890s 専用化）。既定／リセット強度を `70%` へ統一し、Swift コンパイラ警告 0 件化を達成。

### 🥽 v0.4.0 New: Purified Real-Stereo Restoration Studio & UI Polish
- **リアルステレオ修復専用スタジオへ純化**: 2D→3D 専用ワークスペースモードおよび 2D 動画パイプラインを姉妹アプリ **2DtoStereo** へ独立分離し、動画ドロップ時の 2DtoStereo 案内導線を新設。
- **ネガポジ反転の完全伝播 & サイドバー／Library 堅牢化**: ネガポジ反転（`isNegativeInverted`）の書き出し・バッチ・空間配信・Handoff 伝播を修正し、Library プレビューの世代ガード、サイドバー選択範囲・バッチ件数・ハイライト同期、出力フォルダ除外、ウェルカム画面・ツールバースライドショー UI を統一・強化。

### 🥽 v0.3.9 New: 14-Module Core Architecture & Per-Folder Processing Mode
- **コアアーキテクチャの全面モジュール刷新**: アライメント（`StereoAlignmentEngine`）・ステレオ窓最適化（`StereoWindowOptimizer`）・ヴィンテージ修復（`StereoVintageRestorationEngine`）・動画再生（`StereoVideoPlaybackCoordinator`）・バッチ処理（`StereoBatchProcessor`）・書き出し（`StereoExportCoordinator`）・永続化（`StereoPersistenceCoordinator`）・メディア読込（`StereoMediaIngestor`）など14の独立モジュールへ再設計し、全62件の自動テスト（コア回帰テスト37件含む）を整備。
- **2D→3D UI 洗練 & フォルダ別処理モード記憶**: 2D→3D 写真／動画 UI と動画フォールバック保護を強化し、「最近使ったフォルダ」切替時にフォルダごとの処理モード（Stereo復元 / 2D→3D）を永続化・自動復元。

### 🥽 v0.3.5–v0.3.8 Highlights: Slideshow, View-Master Reels, Stereo Realist & LaMa Clean-Plate DIBR
- **ステレオスライドショー (`SlideshowController`)**: フルスクリーン＆外部ディスプレイ／3D TV 出力（Full-SBS / Half-SBS / 物理偏光インターレース・トランジション・シャッフル＆プリフェッチ・ブラウザ連動切替）を新搭載。
- **View-Master リール展開 & Stereo Realist スライド対応**: View-Master リールを「親コンテナ＋7子シーン」として展開し、リール単位の手動オーバーライド永続化・マルチリールスキャンに対応。黒枠・白紙枠の 35mm Stereo Realist スライドマウント専用検出器（`StereoRealistSlideDetector`）も搭載。
- **LaMa AI クリーンプレート補完 & 前方 Z バッファ DIBR**: 最新の `StereoStudioCore` と連携し、2D→3D 変換時のゴースト・オクルージョン破綻および画面端引き伸ばし（`autoCropBorders`）を大幅に軽減。HEIF / AVIF / JPEG XL 読み込みおよびカスタムホバーツールチップにも対応。

### 🥽 v0.3.0–v0.3.4 Highlights: Curved Mount Dewarp, Centralized Library & Card Tilt
- **湾曲マウント・経年反りの非破壊平面化 (`StereoWorkbenchPipelineModel`)**: 湾曲台紙（Curved Mount）および短辺湾曲（Aging Warp）を 3D 円筒面等弧長モデルで非破壊展開し、カード傾き補正（Card Tilt）にも対応。
- **集中ライブラリ管理 (`.vslib`) & ZIP バックアップ**: フォルダハッシュ単位で設定とプレビューキャッシュを一元管理し、ZIP バックアップ／復元およびアプリ内ヘルプ（日英）を搭載。

### 🥽 v0.2.12 New: Red Stamp Auto-Restoration & Single-Eye AI 3D Reconstruction
- **赤スタンプ・検印の自動検出＆非破壊修復 (`StereoRedStampRemover`)**: 歴史的ステレオ写真の右下等に押された赤いスタンプ印・透かしを自動検出し、反対側の実写テクスチャから非破壊で自然に修復。
- **片目からの AI 3D 再生成 (`Single-Eye AI 3D Reconstruction`)**: 片側の写真のみが破損・欠損している場合でも、左画像または右画像の単眼から AI 深度推定を用いて高品質な立体ペアを再生成可能に。
- **インスペクター＆マスク補正 UI の洗練**: 元カードの左右写真切り抜き領域の手動補正導線、StereoView 表示へのワンクリック切り替え、ステレオベース／ステレオウィンドウの日本語表記を改善。

### 🥽 v0.2.11 New: DDColor-Large Core ML Export Tooling
- **DDColor-Large Core ML 変換スクリプト追加 (`tools/export_ddcolor_large_coreml.py`)**: `StereoColorizer.swift` と完全互換の I/O（512×512 Lab L→ab）で DDColor-Large（ConvNeXt-Large）モデルを `.mlpackage` / `.mlmodelc` へ変換する開発ツールを追加。

### 🥽 v0.2.10 New: Differential Background Verification, 2-Pass Ensemble Vision OCR & EXIF Captioning
- **バックグラウンド差分初期検証 & OCR全文検索インデックス**: フォルダを開くと未検証のステレオカードのみをバックグラウンドで静かに自動検証し、`ViewStereo_Settings.json` へ保存。抽出テキストをブラウザ全文検索へ即時同期。
- **2パス・アンサンブル高精細 Vision OCR**: 最大3倍アップサンプリング＋「輝度正規化パス」「色差強調パス」の2パス構成により、暗い台紙や青緑スタンプインク文字の認識精度を大幅向上。
- **書き出し画像への EXIF / IPTC / TIFF メタデータ埋め込み**: OCR 抽出キャプションを書き出しファイルのメタデータへ自動保存。
- **StereoCard Workbench UI・ショートカット強化**: 上下分割 / カード枠表示切替、ガイド重ね / 白背景切り抜き切替、キーボードショートカットガイド、自動保存ステータス表示を追加。

### 🥽 v0.2.9 New: Real-Time Workbench Synchronization & Shift Preservation
- **StereoCard Workbench リアルタイム双方向同期**: メイン画面のステレオ表示画像・視差解析情報（近景・遠景視差%、ウィンドウ違反警告）をワークベンチへリアルタイム同期。プレビューモードやウィンドウシフト操作も即時反映。
- **手動ウィンドウシフト・左右入替状態の厳格な保持**: 再整準処理時にユーザーが手動設定したウィンドウシフト値（`windowShiftX`）および左右入替状態が自動推定値で上書きされないよう改善。
- **アーチ・角丸ガイドスライダーの操作性最適化**: スライダードラッグ中は軽量プレビューを行い、操作完了時に確定・Undo履歴記録を実行することで滑らかな応答性を実現。

### 🥽 v0.2.8 New: 1-Click Mask Editor & SAM 2.1 Interactive Masking, Stereo Workbench Window & Folder Settings
- **1-Click Mask Editor (SAM 2.1 連動)**: 抽出マスクの微小な欠落や誤認識領域を、1クリック（ポジティブ/ネガティブポイント）または矩形指定で直感的に追加・除外補正。
- **StereoCard Workbench（ワークベンチウィンドウ）**: カードの抽出結果、左右の写真境界、マスク補正、幾何補正をリアルタイムプレビューしながら調整可能な新UI。
- **フォルダ単位の一括設定管理 (`ViewStereo_Settings.json`)**: 各作業フォルダごとの設定やパラメータを保持・自動復元。
- **StereoCardSeg v3 セグメンテーションモデル統合**: マウントカード認識精度の大幅向上と左右写真抽出の安定化。

### 🥽 v0.2.7 New: Unmasked Original Photo Warp & Arch Masking Edge Optimization
- **Unmasked Source Warping (`unmaskedLeftRGB` / `unmaskedRightRGB`)**: Preserves pristine photographic pixels outside arch cutouts prior to rectification warping, preventing black edge bleed and seam artifacts during stereo window adjustment and homography transformation.
- **Robust Arch Detection & Scan Margin Filtering**: Added high-luma/low-chroma filtering to ignore scanning whitespace outside stereoview cards, paired with texture variance checks to prevent premature arch apex cutoff.
- **Arch Frame Margin & Black Border Removal**: Enhanced `StereoCardMountRenderer` with automatic edge darkness detection to cleanly eliminate stray black scanner lines along rounded arch borders.

### 🥽 v0.2.6: Unified 5-Tab Inspector Architecture & Toolbar Synchronization
- **Unified 5-Tab Inspector Integration**: Consolidated multiple disparate disclosure sections into a dedicated 5-tab inspector panel (`0: 基本・整準/2D→3D`, `1: 台紙`, `2: 退色復元`, `3: 彩色`, `4: 出力`).
- **1-to-1 Toolbar & Keyboard Synchronization**: Main toolbar tab buttons and shortcuts (⌥⌘1〜⌥⌘5) are now perfectly mapped to the active inspector tab index with clean animated transitions, eliminating redundant expansion state toggling.
- **Export & Batch Master Panel**: Grouped single image export, spatial photo, and batch directory output into a unified Tab 4 (`EXPORT & BATCH OUTPUT`).

### 🥽 v0.2.5: Real-time Video 2D→3D Disparity Sampling & Zero-Latency Drag Following
- **Automatic Disparity Sampling Grid (`makeDepthDisparitySamples`)**: Generates an optimized 16x12 disparity sample grid from depth maps upon AI inference, persisting `lastDisparitySamples` for smooth downstream operations.
- **Zero-Latency Drag Following**: Enables smooth, instant preview updates when dragging parallax or focus sliders without re-running heavy GPU/Metal pipelines.

### 🥽 v0.2.4: StereoStudioCore Engine Integration & Spatial Delivery Hub
- **StereoStudioCore Native Engine Unification**: Refactored monolithic DIBR, video depth, and multi-model AI pipelines to delegate directly to `StereoStudioCore` (`StudioVideoDepthSynthesizer`, `StudioMetalDIBR`, and `StudioVideoDepthSession`), slashing codebase footprint while enhancing parity and execution stability.
- **Unified Spatial Delivery Pipeline**: Integrated `SpatialDeliveryMenuButton` across photo and video master toolbars, enabling one-click spatial export into Apple Photos library (`PHPhotoLibrary`) and native macOS Share Sheet for instant Apple Vision Pro Spatial Media viewing.
- **Stereo Depth Budget Visual Metering**: Embedded `StereoDepthBudgetMeterView` in both Stereo Window (⌥⌘2) and AI 2D→3D (⌥⌘7) panels, displaying real-time near/far parallax percentages, window violation warnings, and 1-click auto-optimization.
- **Polished High-Contrast Mode Navigation**: Redesigned top workspace mode bar with deep contrast gradients, dynamic mode badges, and illuminated edge bars for effortless context switching between Stereo Archival Restoration and AI 2D→3D conversion.

### 🔄 v0.2.3: .vstereo Non-Destructive Sidecar, Studio Handoff & 3D Bakelite Icon
- **.vstereo Non-Destructive Hybrid Sidecar Storage**: Introduced `.vstereo` JSON sidecars (`StudioSidecarStore`) with `⌘S` shortcut. Seamlessly saves and restores alignment, stereo window shifts, card segmentation modes, and color settings alongside source files (or within fallback Application Support cache) without touching original media.
- **Cross-App Studio Handoff (`Send to Studio`)**: Deep integration with the StereoStudio suite. Export and handoff rectified stereoscopic images directly into **SplatStereo** (3DGS generation), **DepthStereo** (2.5D depth/spatial photos), and **PanorStereo** (360° VR) with zero-disparity plane alignment and automatic app launching.
- **Unified 3D Bakelite App Icon**: Upgraded app icons and welcome illustrations to the new 19th-century Amber Gold 3D Bakelite physical button aesthetic across all resolutions (16px to 1024px).

### 🏛️ v0.2.2: Deep Dome Arch Fitting & Keep Arch Precision Alignment
- **Deep Dome Arch Fitting & Superellipse Exponent Optimization**: Enhanced `StereoCardMountAnalyzer` with parametric deep dome arch curve modeling (supporting $r_y \le 0.45$ drop ratios, variable superellipse exponents $p \in [1.6, 2.6]$, and Sobel edge attraction scoring), accurately capturing steep-domed 19th-century stereoviews without truncating upper architectural motifs.
- **Shoulder Barrier Verification**: Introduced outer-connected mount barrier validation (`shoulderBarrierRatio` across 14% × 14% triangular corner zones) to safeguard rectangular/square cards from being falsely classified as arched frames.
- **Sub-Pixel Keep Arch Inner Mask Offset & Anti-Aliased Blending**: Re-engineered Keep Arch masking in both `StereoCardSegmenter` and `StereoCardMountRenderer` with sub-pixel margin insetting and smooth signed-distance normal blending (`printAlphaAt`), completely eliminating dark fringes, border bleed, and residual scanner artifacts.

### 📐 v0.2.1: 3-Stage Cascade Mount Analysis & Precision Crop Pipeline
- **3-Stage Cascade Mount Analyzer (`StereoCardMountAnalyzer`)**: Completely overhauled card segmentation with a 3-stage cascade pipeline—Stage 0 (outer-connected CIE Lab flood-fill scan margin removal, RANSAC deskewing, and drop-shadow crossing with 3-fold white-mount safety guards), Stage 1 (adaptive `step=1` rim sampling CIE Lab mount color barrier with outer-connected protection), and Stage 2 (SAT + Sobel coordinate-descent twin-window parametric fitting for `.square` / `.rounded` / `.arch` frames).
- **Dark-Background & Arch/Caption Overcrop Prevention**: Refined SAM 2.1 Tiny mask tolerance and candidate selection to prevent overcropping dark-background photographs (e.g., lunar/night scenes), fixed bottom caption trimmer false positives from dark rule streaks, and synchronized arch apex detection with Stage 2 window geometry.
- **Hardened Core ML PixelBuffer Input**: Switched `StereoCardSeg` and `SAM2_1TinyImageEncoder` inputs from `MLFeatureValue(cgImage:)` to direct `CVPixelBufferCreate` rendering, eliminating environment-dependent `Failed to create CVPixelBuffer` errors.

### 🛡️ v0.2.0: Symmetrical Localization, Memory Hardening & Crash Prevention
- **100% Symmetrical English & Japanese Localization**: Completely eliminated hardcoded strings across advisory banners, interactive tooltips, and welcome guide cards. All 493 localization keys are synchronized with zero parity gaps.
- **Hardened State Transitions & Memory Management**: Fixed state persistence bugs where manual swaps (`X`) or single-eye depth modes leaked into subsequent images. Introduced proactive buffer reclamation (`clearDepthSynthesisCache` / `clearStaticImageBuffers`) to eliminate memory growth during extended sessions and batch jobs.
- **Robustness & Crash Elimination**: Added strict range bounds checking in `StereoCardSegmenter` corner detection and border sampling, permanently resolving edge-case fatal errors on unusual card aspect ratios and small crops.
- **Unified Shortcut Navigation**: Added `Toggle Batch Processing Panel` (`⌥⌘6`) under the Panels menu, fully synchronizing the inspector's batch section expansion state with keyboard shortcuts and menu items.

### 🎬 v0.1.9 New: Video 2D-to-3D Conversion & Spatial Video (MV-HEVC) Pipeline
- **Video 2D-to-3D Conversion for Spatial Media**: Transform 2D videos (`.mp4`, `.mov`, `.m4v`) into Apple Vision Pro-ready Spatial Video (MV-HEVC `.mov` with spatial metadata), Full/Half SBS 3D, and Dubois Anaglyph 3D video.
- **Stateful Video Depth Inference via Apple Depth Pro 2**: Leverages Core ML `MLState` (macOS 15+) for cross-frame hidden state propagation, automatic scene cut detection with blackout recovery, temporal EMA smoothing, and depth range locking to eliminate depth flickering.
- **Metal GPU-Accelerated DIBR & Optimized AVFoundation Engine**: Integrates Metal compute shader zero-copy warping, auto-rotation handling (`preferredTransform`), SDR Rec.709 tone mapping, `CVPixelBufferPool` buffer recycling, AAC 256kbps audio re-encoding, and pre-export disk space validation.
- **SBS 3D Video Salvage & Re-synthesis**: Extract single-eye video streams (Left or Right) from existing SBS 3D footage and re-synthesize violation-free, comfortable 3D stereoscopic videos within Percival's zone.

### 🪟 v0.1.8 New: Intelligent DIBR Stereo Window Optimization & High-Res 2D-to-3D Export
- **Intelligent Zero-Parallax Plane Alignment for 2D-to-3D Synthesis**: Coupled depth disparity distributions and Apple Vision Attention Saliency into `computeDepthWindowSetup`, automatically setting the optimal zero-parallax focal plane (`focusRatio`) to structurally eliminate frame-edge stereoscopic window violations while maintaining natural Percival comfort-zone depth.
- **High-Resolution Export & Batch 2D-to-3D Synthesis**: Introduced full-resolution synthesis caching (`cachedSynthFullLeftRGB`/`RightRGB`), ensuring flawless Spatial Photo, SBS, and Anaglyph exports with dynamic zero-parallax window placement during both single-item and folder batch runs.
- **Unified Normalized Disparity Sampling**: Standardized bilinear disparity map sampling with gamma and contrast curve transformations across preview warping, interactive parameter adjustments, and offline rendering.

### 🗂️ v0.1.7: 3-Pane Studio Workflow & 9-Engine AI Depth Model Manager
- **3-Pane Studio Workspace & Tree-Style File Browser**: Redesigned workflow around a workspace directory with a persistent left tree browser (`⌥⌘L`). Features initial launch folder selection sheet (`NSOpenPanel`), automatic L/R pair grouping (`_L`/`_R`, `-L`/`-R`), per-item processing status badges (`✓`/`⚠️`/`✕`), and output directory protection (`ViewStereo_Output`).
- **AI Depth Model Manager (StereoStudioCore Integration)**: Unified model management supporting 9 Core ML depth engines—Apple Depth Pro, Depth Pro 2 (Small/Base/Large), Depth Anything V2/V3, and MoGe-2 (ViT-B/L). Features on-demand Hugging Face downloading directly within Preferences and zero-duplicate shared model storage across the Stereo Studio app family.
- **Production-Grade Single-Eye Depth 3D Salvage**: Fully wired the Single-Eye Depth 3D pipeline to the user's preferred Core ML depth engine, delivering pristine 2D-to-3D stereoscopic conversion with automatic peak memory reclamation.

### 🛟 v0.1.6: Single-Eye Depth 3D Salvage & Anomaly Diagnostics
- **Automated Stereoscopic Anomaly Diagnostics**: Automatically diagnoses mismatched pairs (different takes/misplaced prints), unilateral damage/scratches, and excessive stereoscopic disparity during 7-DoF alignment.
- **Human-in-the-Loop Single-Eye Depth 3D Salvage**: Provides 1-click action buttons directly under the status alert banner to convert the undamaged left or right image into a pristine AI Depth 3D stereo pair, complete with smart recommendation hints (✨ Recommended) based on defect rates and sharpness scores.
- **Stereo Source Controls in Stereo Window (⌥⌘2)**: Adds persistent Stereo Source selection (Original L+R / Left Depth 3D / Right Depth 3D), virtual stereo base slider (0.5% - 6.0%), and depth curve gamma controls for real-time 60fps adjustment.
- **Top-Edge Gradient Protection & Overcrop Recovery**: Enhances `StereoCardSegmenter` with sky/mountain gradient safety guards and top-border recovery to eliminate edge clipping on bright horizon prints.

### 🔄 v0.1.5: Pseudoscopic Stereo Auto-Swap & Enhanced SAM 2.1 Tiny
- **Intelligent Pseudoscopic (Reversed L/R) Detection & Auto-Swap**: Automatically detects reversed stereoscopic pairs (cross-eyed cards, mislabeled scans, inverted depth cues) upon ingestion. Safely auto-swaps to orthoscopic stereo with instant telemetry alerts (`⚠️ Reversed (Swapped)` / `⚠️ Reversed (Pseudoscopic)`), togglable in Preferences.
- **Dynamic Stereo Window Recalculation on Manual Swap (`X`)**: Instantly recomputes foreground disparities and optimal window positioning when toggling `X` to eliminate window violation risks caused by disparity sign reversal.
- **Refined SAM 2.1 Tiny Upper-Boundary Prompting**: Elevated the upper prompt point to `bh * 0.10` and implemented U-Net expected-height arbitration to prevent clipped top borders and false exclusions.
- **Batch Processing State Isolation**: Guarantees independent auto-swap evaluation per image without leaking swap state across batch runs.

### 🎛️ v0.1.4: Workflow Palette Architecture & Corner Segmentation Engine
- **Optimized Right Inspector Hierarchy**: Placed **Basic Settings (Auto Recipe)** at the very top of the inspector panel. By default on startup / standby drop mode, only Basic Settings is expanded while downstream adjustment panels remain collapsed, establishing a clean, logical workflow order.
- **Top-Down Shortcut & Toolbar Alignment**: Keyboard shortcuts (⌥⌘1: Recipe, ⌥⌘2: Window, ⌥⌘3: Mount, ⌥⌘4: Restore, ⌥⌘5: Colorize, ⌥⌘6: Batch) and toolbar icons now strictly mirror the vertical palette structure.
- **Multi-Corner Independent Geometric Measurement**: Upgraded `StereoCardSegmenter` to independently measure and determine square, rounded, and arched corners from background corner samples (supporting white/black backings), with full-healing protection for notch numbering and historic imprints.
- **Integrated Standby Hero Background**: Integrated high-resolution archival sample hero artwork for initial drop guidance.

### 🎨 v0.1.3: AI Colorization & Hand-Tint Harmonization (`StereoColorizer`)
- **On-Device AI & Hand-Tint Colorization**: On-demand cross-app shared Core ML models (`DDColor-Large FP16` / `DDColor Tiny`, downloaded from GitHub Releases `haeckel/StereoStudio-Models` to `~/Library/Application Support/StereoStudio/Models/`) transform monochrome stereoviews into **Natural Full Color (AI)** (with dark-region chroma guard) or **1890s Hand-Tinted (Watercolor)** (transparent watercolor wash & albumen-paper `Warmth`), or **Harmonize Existing Hand-Tint** across left and right views (default/reset strength `70%`).
- **Streamlined Toolbar & SAM 2.1 Tiny Pipeline**: Added dedicated toolbar toggles for Restore, Colorize, Window, Mount, Recipe, and Batch panels, and standardized segmentation on `StereoCardSeg + SAM 2.1 Tiny`.

### 🎞️ v0.1.2 New: Vintage Photo Restoration & Core ML AI Optical Deblur
- **Vintage Print Tone & Contrast Recovery**: Non-destructive 1860s Albumen Sepia, 1890s Warm Silver, and Pure Monochrome tone presets paired with Auto-Level (B/W Point) and Local Contrast (CLAHE) restoration plus a real-time **Compare Before** toggle.
- **On-Device NAFNet-GoPro Optical Deblur**: Bundled `NAFNetDeblur.mlmodelc` restores lens softness and archival edge detail 100% offline, with **Foliage / Texture Protection** to prevent stereoscopic retinal rivalry.

### ✨ v0.1.1 Enhancements: Full-Composition Remount & StereoView Workflow
- **100% Aspect Ratio Preservation on Card Remount**: Uses Aspect Fit bilinear resampling with symmetric slot centering so remounted stereoview cards preserve the exact full-frame composition of the aligned SBS view, plus automatic joined-gap detection for gapless source cards.
- **Refined Arch-Top Shift Bounds & Shortcuts**: Caps horizontal window shift to prevent arch-top clipping (`2.0%` auto / `3.5%` manual limit) and promotes `StereoView` card display to `⌘1` (with `2D` at `⌘8`).

### 🧩 Core ML Stereoview Card Segmentation
- **Automatic Card & Arch-Top Detection**: Drop scanned 19th-century stereoview cards directly onto the canvas. `StereoCardSeg` (U-Net) paired with selectable **SAM 2.1 Tiny** or **SAM 3** refinement accurately isolates left/right photographic prints and authentic arch-top frames.
- **Flexible Extraction Modes**: Choose between **Crop Inner** (clean rectangular extraction), **Keep Arch (Black)** (preserving original arched borders), or **Off** (for modern L/R pairs and SBS images).

### 📐 7-DoF Symmetric Homography & MAAIR Crop
- **Zero Vertical Disparity**: Powered by `StereoCore` and Apple Accelerate LAPACK (`dposv_` + IRLS robust optimization), ViewStereo resolves hand-mounted print rotation, scale differences, horizontal/vertical keystoning, and vertical disparity down to sub-pixel precision.
- **Vision Person Motion Mask**: Optional Cha-Cha stereo support that masks moving human subjects during alignment.
- **MAAIR (Maximum Area Axis-aligned Inscribed Rectangle)**: Automatically computes and crops to the largest valid common rectangle with zero black borders, with an optional aspect-ratio lock.

### 🪟 Intelligent Stereo Window & Saliency Alignment
- **Window Violation Prevention**: Automatically calculates optimal horizontal stereo window shift based on the nearest foreground subject—with optional **Vision Attention Saliency** prioritization—to eliminate retinal rivalry and uncomfortable frame-edge violations.
- **Real-Time Fine-Tuning**: Precision 3-piece studio controls (slider, reset, numeric input) for manual stereo window calibration.

### 🏛️ Digital Remount & Letterpress OCR Typography
- **8 Era-Authentic Mount Presets**: Reconstruct damaged or cropped stereoviews onto historically accurate mounts: *Original Mount (Remount)*, *Auto Sample Source Color*, *1900s Keystone Dark*, *1880s Classic Buff*, *1870s Cabinet Terracotta*, *1870s Victorian Green*, *1860s Chrome Yellow*, and *1850s Early Ivory*.
- **Authentic Physical Details**: Supports 7-inch standard card specs (*Standard 7×3.5 in*, *Cabinet 7×4.0 in*, *Imperial 7×4.5 in*), curved mount shading, 1870s bicolor edges, print cut styles (*Arched Top*, *Rounded Corners*, *Square*), and center division styles.
- **Vision OCR Letterpress**: Automatically reads titles, catalog numbers, and vertical side-margin publisher imprints from original cards and re-typesets them onto the remounted card.

### 🎨 Vintage Restoration & Multi-Format Export
- **Color Harmonization & Dust Removal**: Automatic Left/Right exposure and color matching (`Match to Left` / `Match to Right`) plus unilateral dust and scratch suppression.
- **8 Real-Time Display Modes**: `2D`, `SBS`, `LR/RL`, `Dubois`, `Color Anaglyph`, `Gray Anaglyph`, `Polarized`, and `Stereoview Card`.
- **13 Export Layouts**: Export to `Spatial Photo (HEIC / MV-HEVC)`, `MPO (3D Camera)`, `Separate L/R`, `Stereoview Card`, `SBS`, `LR/RL (4-Way)`, `Dubois`, `Color Anaglyph`, `Gray Anaglyph`, `Polarized`, `2D` (JPEG/PNG), `Depth Map (16-bit PNG)`, and `RGB+D (16-bit SBS PNG)`.
- **Batch Folder Processing**: Process entire archives of stereoview cards or L/R pairs automatically (`Auto`, `SBS Only`, `Consecutive L/R Pairs`) with optional adjustment reports (`.txt`).

---

## 🛠️ Architecture

```mermaid
flowchart LR
    A["Stereoview Card / L+R / SBS"] --> B["Stage 1: Core ML Segmentation<br/>StereoCardSeg + SAM 2.1 Tiny / SAM 3"]
    B --> C["Stage 2: 7-DoF Homography<br/>StereoCore + LAPACK dposv_ + IRLS"]
    C --> D["Stage 3: Window & Restoration<br/>Foreground / Saliency + MAAIR + Color Match"]
    D --> E1["Interactive Preview<br/>8 Stereo Modes & Live Shift"]
    D --> E2["Digital Remount Engine<br/>Era Presets + Vision OCR Letterpress"]
    D --> E3["Multi-Format & Batch Export<br/>MV-HEVC Spatial Photo / SBS / MPO / Card"]
```

---

## 📦 System Requirements

- **Operating System**: **macOS 27.0 or later** (Apple Silicon Required)
  - *For macOS 14 (Sonoma) – macOS 26 (Tahoe) users, the frozen final compatible release **`v0.7.2`** remains available on the [Official Website](https://viewstereo.p-media.jp/#download) and GitHub Releases.*
- **Hardware**: Apple Silicon Mac (M1 / M2 / M3 / M4, Pro / Max / Ultra)
- **Memory**: 8 GB RAM minimum (16 GB+ recommended for high-resolution 4K–8K archival scans, WAFT-Stereo, Gemma 4 E2B Vision, and batch processing)

---

## 🚀 Getting Started

1. **Launch ViewStereo**: Open `ViewStereo.app`.
2. **Import**: Drag and drop a scanned stereoview card, a pair of Left/Right images, a Side-by-Side (SBS) image, or an entire folder for batch processing.
3. **Auto Align & Window**: ViewStereo automatically segments the card, rectifies 7-DoF geometry, matches colors, and sets an optimal stereo window.
4. **Fine-Tune or Remount**: Adjust the Stereo Window shift if desired, or switch to **Card** view (`⌘8`) to customize Digital Remount presets and OCR typography.
5. **Export**: Export directly to Apple Vision Pro **Spatial Photo (HEIC)**, **SBS**, **Anaglyph**, **MPO**, or a restored **Stereoview Card** (`⌘E`).

---

## 📖 Documentation & Support

- [**Official Website**](https://viewstereo.p-media.jp/)
- [**Online Documentation (日本語)**](https://viewstereo.p-media.jp/docs.html)
- [**Online Documentation (English)**](https://viewstereo.p-media.jp/docs_en.html)
- [**User Manual (Markdown - 日本語)**](docs/manual_ja.md)
- [**Technical Specification**](docs/specification.md)
- [**Third-Party Notices**](THIRD_PARTY_NOTICES.md)

---

## 🎨 Stereo Creative Studio Series

ViewStereo is the core archival hub of the 5-app StereoStudio Labs suite built on `StereoStudioCore`:

| Studio | Theme Color | Focus & Pipeline | Official Website |
| :--- | :--- | :--- | :--- |
| **SplatStereo** | 🔴 Red | 3D Gaussian Splatting & Free-viewpoint Synthesis | [https://splatstereo.p-media.jp/](https://splatstereo.p-media.jp/) |
| **DepthStereo** | 🟢 Green | 2.5D Monocular AI Metric Depth & Spatial Video | [https://depthstereo.p-media.jp/](https://depthstereo.p-media.jp/) |
| **PanorStereo** | ⚪️ White | 360° Equirectangular Panoramic AI Depth & ODS Stereo | [https://panorstereo.p-media.jp/](https://panorstereo.p-media.jp/) |
| **ViewStereo** | 🟠 Amber Gold | 19th-Century Stereoview Restoration, 7-DoF Alignment, Single-Eye Salvage & Remount | [https://viewstereo.p-media.jp/](https://viewstereo.p-media.jp/) |
| **2DtoStereo** | 🔵 Sky Blue | Dedicated AI 2D-to-3D Photo & Video Spatial Conversion (MV-HEVC / SBS / Restoration) | [https://2dtostereo.p-media.jp/](https://2dtostereo.p-media.jp/) |

---

## 🤝 License

© 2026 ViewStereo Project. All rights reserved.
Inspired by 19th-century stereoview craftsmanship and modern computational stereoscopy.
