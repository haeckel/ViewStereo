# `ViewStereoModels.swift` 分割設計書（v0.4 基盤リファクタリング仕様）

- **作成日**: 2026-12-19
- **対象バージョン**: ViewStereo v0.3.8 → v0.4.0 基盤整備（トラック①）
- **対象ファイル**: `Sources/ViewStereo/Models/ViewStereoModels.swift`（全 11,531 行）および関連参照ファイル
- **ステータス**: 設計レビュー待ち（コード未変更）

---

## 1. 現状の解剖と影響範囲（Blast Radius）調査結果

### 1.1 `ViewStereoModels.swift`（11,531 行）の行単位実測マップ

実コードの全関数・型定義を走査した結果、11,531 行のうち **474〜11,531 行（11,058 行）が単一の `@MainActor final class ViewStereoViewModel: ObservableObject`** に集中している。また、4820 行の `// MARK: - Video` セクションの後半（5323〜6763 行）には動画ではなく「ステレオウィンドウ最適化＆リアルタイムワープエンジン（1,441 行）」が同居していることが判明した。

| 行範囲 | 行数 | 現在の実際の責務 | 状態依存性 | 切り出し優先度 |
| :--- | ---: | :--- | :--- | :--- |
| `1 〜 470` | 470 | ドメイン Enum / Struct 群（表示・出力・3重モード・異常診断・`StereoBatchItem`）＋ `ViewStereoSettings` | 独立（型定義・UserDefaults） | **Phase A-1** |
| `474 〜 842` | 369 | `ViewStereoViewModel` の `@Published` プロパティ宣言・バッファ解放・`browserStore` 転送プロパティ | `@MainActor` UI 状態（Facade 残留） | **Facade 残留** |
| `843 〜 1450` | 608 | 台紙（Mount）適用・データセット出力・インタラクティブマスク反映・OCR・`StereoPreviewCache` 署名＆一括ビルド | UI 状態 ＋ 非同期 Task | 一部 **Phase A-4/A-6** |
| `1451 〜 1765` | 315 | ヴィンテージ退色復元・NAFNet デブラー・AI カラー化・赤スタンプ除去（`applyVintagePipeline` 含む） | 計算本体は `nonisolated static` | **Phase A-6** |
| `1766 〜 2324` | 559 | `init`・`resetToInitialState`・スライドショー連携・`browserStore` Combine バインディング | `@MainActor` UI コーディネーション | **Facade 残留** |
| `2325 〜 3098` | 774 | Drop / Open・`loadSingleSBSImage`・`loadSeparateImages`・左右スワップ・ネガ反転・リセット | 画像ロード分岐がバッチ側と重複 | **Phase B で Ingestor 統合** |
| `3099 〜 4314` | 1,216 | 7-DoF 自動整準・Dewarp 再整準・`executeAlignmentPipeline`・3大異常診断・擬似立体判定 | 計算本体（約 800 行）は `nonisolated static` | **Phase A-6** |
| `4315 〜 4819` | 505 | 単眼サルベージ 2D→3D・フルフレーム静止画 2D→3D・`detectIs2DPhoto`・`reapplyDepthSynthesis` | 深度キャッシュ ＋ `ViewStereoDepthSynthesizer` 委譲 | 一部 **Phase A-6** |
| `4820 〜 5322` | 503 | **Video 2D→3D 状態管理**（ロード・720p 再生ループ・Depth Pro 2 直前2フレームウォームアップ・書き出し起動） | `ViewStereoVideoProcessor` / `StudioVideoDepthSession` と密結合 | **Phase A-5** |
| `5323 〜 6763` | 1,441 | **Stereo Window 最適化計算 ＆ リアルタイムドラッグワープ**（`resolveWindowDecision`, `runNextPreviewWarp` 等） | 計算群（約 650 行）は `nonisolated static` | **Phase A-6** |
| `6764 〜 7033` | 270 | 自動色合わせ・円筒展開ヘルパー（`applyCylindricalDewarpRGB`）・`renderDisplayPreview` | 円筒展開は `nonisolated static` | **Phase A-2**（ヘルパー） |
| `7034 〜 7692` | 659 | **`.vstereo` サイドカー変換・統合・`ViewStereo_Settings.json` 読み書き・Recipe Undo/Redo** | ファイル I/O ＋ `FolderItemSettings` スナップショット | **Phase A-3** |
| `7693 〜 8206` | 514 | **`Send to Studio` ハンドオフ・単体書き出し・調整レポート出力・Spatial Delivery 準備** | 出力バッファ構築 ＋ ファイル保存 | **Phase A-4** |
| `8207 〜 9160` | 954 | ワークスペースフォルダ管理・**バックグラウンド差分初期検証**・Library/Edit 切替・View-Master アクション | 初期検証ワーカー（約 320 行）はバッチと同構造 | 一部 **Phase A-4** |
| `9161 〜 10218` | 1,058 | **Folder Batch Auto-Alignment**（`startBatchProcessing`, `extractCardPhotoPair`, `loadBatchPair`, `saveBatchOutput`） | ワーカー処理（約 550 行）は `nonisolated static` | **Phase A-4** |
| `10219 〜 11437` | 1,219 | **Static Image Processing & I/O Helpers**（MPO/空間HEIC読込、EXIF正規化RGB、SBS/Anaglyph/Polarized合成、MPO/HEIC保存） | **100% `nonisolated static`（状態ゼロ）** | **Phase A-2** |
| `11438 〜 11531` | 94 | **CLI Window Evaluation Runner**（`--eval-window-dir`） | **100% `nonisolated static`（状態ゼロ）** | **Phase A-2** |

### 1.2 ワークスペース全体の外部参照（Blast Radius）マップ

`ViewStereoViewModel` を参照している外部ファイルは全 **13 ファイル** であり、参照形態は以下の **2 種類** に綺麗に分かれる。

1. **インスタンス監視・操作（UI & セッション層：8 ファイル）**
   - `ViewStereoApp.swift`（`@StateObject private var vm` 生成、メニューコマンド呼び出し、CLI 起動 `runWindowEvalFromCLI`）
   - `ContentView.swift`（`@ObservedObject var vm`：メインキャンバス・ツールバー・5タブインスペクタ）
   - `WorkspaceFileBrowserView.swift`（`@ObservedObject var vm`：モード切替バー・バッチ起動・View-Master コンテキストメニュー）
   - `StereoCardWorkbenchView.swift` / `StereoWorkbenchSession.swift`（`vm` の `@Published` 10 プロパティを Combine 購読＋Dewarp 再整準呼び出し）
   - `StereoCardMaskEditorSheet.swift` / `SlideshowView.swift` / `SlideshowController.swift`（`weak var sourceViewModel`）
   - `Tests/ViewStereoTests/StereoWorkbenchPipelineTests.swift`（テスト内インスタンス生成 5 箇所）
2. **`ViewStereoViewModel.xxx` の Static 関数呼び出し（ワーカー・他モデル層：6 ファイル）**
   - `StereoWorkbenchSaveQueue.swift:133` → `executeAlignmentPipeline`
   - `StereoWorkbenchSession.swift:509, 518, 1269` & `StereoCardMaskEditorSheet.swift:1208` → `downsampleForPreview`
   - `StereoCardBatchDatasetBuilder.swift:130` & `StereoCardSegV3Gate.swift:964` → `loadNormalizedRGB`
   - `ViewStereoVideoProcessor.swift:450, 487〜506` → `applyVintagePipeline`, `combineSBS`, `combineLRRL`, `makeAnaglyph`, `makePolarized`
   - `SlideshowController.swift:631〜776` → `loadNormalizedRGB`, `loadStereoPairFromContainer`, `downsampleForPreview`, `combineSBS`, `makeNSImage`, `invertNegativeRGB`, `applyFrameStyleIfNeeded`, `trimToTightBoundingBox`, `renderPreviewNSImage`

> **安全移行上の重要事実**: 上記 2 の外部から呼ばれている Static メソッド群はすべてすでに `nonisolated static` な純粋関数である。したがって専用モジュール（`StereoImageIO` / `StereoImageComposer` 等）へ移動する際、`ViewStereoViewModel` 側に 1 行の転送ラッパー（または呼び出し元の機械的置換）を置くことで、**既存の挙動と型シグネチャを 100% 保ったまま無破壊で分離できる**。

---

## 2. SwiftUI 状態監視・Combine 同期の設計原則

分割作業中に「画面が更新されない（`@Published` 監視断絶）」や「スライダー操作が巻き戻る（Combine 再入ループ）」を絶対に起こさないため、以下の 3 原則を厳守する。

### 原則 1：Single UI Facade パターン（ネストした `ObservableObject` の禁止）
- **やってはいけない分割**: `ViewStereoViewModel` の中に `let videoVM = VideoSubViewModel()` のような子 `ObservableObject` を作り、View 側の参照を `vm.videoVM.isPlaying` に書き換えること。SwiftUI ではネストした `ObservableObject` の変更は親の `objectWillChange` に自動伝播せず、手動で `objectWillChange.send()` を中継すると Combine sink の二重発火・再入バグを誘発する。
- **採用する分割**:
  - `ViewStereoViewModel` は **`@MainActor` の単一 UI Facade（状態ホルダー兼コマンド窓口）** に徹し、View がバインドする `@Published` プロパティはそのまま `ViewStereoViewModel` 直下に維持する（すでに分離済みで独立動作している `WorkspaceBrowserStore` のみ現状維持）。
  - 切り出すエンジン・サービス群（`StereoImageIO`, `StereoImageComposer`, `StereoPersistenceCoordinator`, `StereoBatchProcessor`, `StereoVideoPlaybackCoordinator`, `StereoAlignmentEngine` 等）は **UI 状態（`@Published`）を持たない値型入出力エンジンまたは専用 Coordinator** として実装し、計算結果の `Sendable` な Struct を `ViewStereoViewModel` が受け取って `@MainActor` 上で 1 回だけ `@Published` プロパティへ反映する。

### 原則 2：`StereoWorkbenchSession` の Combine 購読契約の保護
`StereoWorkbenchSession.bindViewModel()`（`StereoWorkbenchSession.swift:270〜394`）は以下の **10 個の `$property` Publisher** を購読している。

| 購読対象 Publisher | ワークベンチ側の反応 | 分割時に守るべき不変条件 |
| :--- | :--- | :--- |
| `vm.$currentMountContext` | 新規カード検出時に `loadCurrentVMState()` を非同期起動 | **`vm.isProcessing = false` にするより前（または同一 MainActor ターン内で `isProcessing` 解除直前）に確定させること** |
| `vm.$isProcessing` | ローディング表示切替・未描画時の `loadCurrentVMState()` 補完 | バックグラウンド処理の途中で一瞬 `false → true` にバタつかせないこと |
| `vm.$leftURL` | 別画像切替時の未保存変更キュー投入＆ワークベンチ状態リセット | `leftURL` 更新は必ず旧アイテムの `captureActiveItemSettingsToFolderMap` 完了後に行うこと |
| `vm.$displayImage` | ワークベンチ右ペインの `renderedStereoImage` リアルタイム同期 | `isLoadingCard` / `isPipelineSyncSuppressed` ガードと干渉させないこと |
| `vm.$nearParallaxPercent`<br>`vm.$farParallaxPercent`<br>`vm.$hasWindowViolationRisk` | 視差コンフォートメーター・警告バッジ同期 | `applyAlignmentOutput` 等の単一 `@MainActor` トランザクション内で一括更新すること |
| `vm.$isSwapped`<br>`vm.$windowShiftX`<br>`vm.$autoOptimalShiftX` | ウィンドウシフト・左右スワップ双方向同期（`1e-4` イプシロン比較あり） | 再整準完了時に手動設定値を上書きしない（`preserveExistingWindowShift` 契約を維持） |

### 原則 3：`@Published` の `didSet` 副作用の段階的純粋化
- 現在 `displayMode.didSet` ↔ `exportLayout.didSet` ↔ `videoExportFormat.didSet`（`isSyncingLayoutAndMode` フラグで再入抑止）や、`workspaceMode.didSet`（`isSwitchingInteractionModeInternally` フラグで画像再ロード抑止）が存在する。
- **Phase A ではこの `didSet` 挙動を 1 ミリも変えない**（挙動不変の原則）。
- **Phase B（モード軸正規化）** にて、モード切替に伴う画像再ロードやブラウザ再構成は明示的な遷移メソッド（`switchPipelineMode(to:)`）へ集約し、`didSet` は `UserDefaults` 保存のみを行うクリーンな構造へ整理する。

---

## 3. 段階的移行ステップ（1 ステップ ＝ 挙動不変・1 コミット・全テスト通過）

`AGENTS.md` の「1修正1コミット」「コミット前の `swift test` 必須化」および Xcode / SwiftPM 両ビルド整合ルールに従い、以下の順序で進める。

### Step 0：安全網（分割着手前の回帰テストスイート追加）
既存の 4 テストファイル（19 件）は個別アルゴリズム（Realist 検出・View-Master 検出・スライドショー・Workbench Stage 1 状態遷移）を検証しているが、`ViewStereoViewModel` 本体の統合パイプラインに対するテストがまだ存在しない。分割前に `Tests/ViewStereoTests/ViewStereoCoreRegressionTests.swift` を追加し、以下の **6 カテゴリ** を自動検証可能にする。

> **決定論性・CI 実行性要件**: Core ML モデルのローカル配置有無や GPU 環境に依存せず高速かつ 100% 決定論的に実行できるよう、すべてのテストケースは **コード生成の合成画像 ＋ `useCoreMLCardSegmentation = false`（`useCoreML: false`）ベース** で構成する（Step 0 は本体コード未変更のまま、既存テスト＋新規テスト全件パスを確認して 1 コミットとする）。

1. **カード切替時の状態リセット・非汚染テスト**:
   - アイテム A で `isSwapped = true`, `isNegativeInverted = true`, `windowShiftX = -18.5`, `cardDewarpParams`（非恒等）, `stereoReconstructionMode = .singleEyeDepth(.left)` を設定した状態から、未調整のアイテム B をロードした際、これらすべての状態が初期値へ確実にリセットされ前画像のパラメータが一切漏れないこと。
2. **モード遷移（`Library ↔ Edit` / `Stereo Restore ↔ 2D→3D`）不変条件テスト**:
   - `enterLibraryMode()` → `enterEditMode(targetWorkspaceMode:)` の遷移で、`effectiveBrowserPairingMode` および入力解釈（`.force2D` vs `inputInterpretation`）が仕様通り切り替わること。
3. **永続化の後方互換＆優先順位テスト**:
   - レガシー `.vstereo`（`ViewStereoSidecarPayload` v1 JSON）、`FolderSettingsDocument`（v2 / v3 JSON）、集中ライブラリ `LibraryItemRecord`（v1 混在 → v2 分離マイグレーション）のデコードと、`FolderItemSettings.isSameValues(as:)` および Recipe Undo/Redo（`pushRecipeUndoSnapshot` → `undoRecipe` → `redoRecipe`）の完全往復一致。
4. **`StereoPreviewCache` 署名ゴールデンテスト**:
   - `currentPreviewCacheRecipeSignature()` が、通常設定・`keepArchBlack`・水平 Dewarp のみ・垂直 Dewarp 非ゼロ（`|v:...` 追記）・`maskGuideOverride` 有りの各ケースで既存キャッシュ署名文字列と 1 文字も違わず完全一致すること。
5. **メディアフォーマット別抽出＆バイパス経路テスト**:
   - 合成テスト画像を用い、① View-Master 抽出済みパス（カードセグメンテーションをバイパスし SBS 等分分割）、② Stereo Realist スライド（`preservedArch == false`, `ArchShapeParams == 0`）、③ `force2D` 指定時（カード検出をバイパスし `is2DPhoto == true`）、④ MPO / 2フレームコンテナ抽出 がそれぞれ意図した経路を通ること。
6. **単体読み込み経路 vs バッチ読み込み経路の一致テスト & Static 合成テスト**:
   - 同一入力に対して単体ロード処理と `loadBatchPair` が同一の左右画像サイズ・`preservedArch` フラグを返すこと。また `combineSBS`, `combineLRRL`, `makeAnaglyph`, `makePolarized`, `invertNegativeRGB`, `trimToTightBoundingBox`, MPO 書き出し→再読込ラウンドトリップがピクセル単位で一致すること。

---

### Phase A：無破壊の責務抽出（全 6 ステップ・各ステップ独立コミット）

> **各ステップ共通の完了条件**:
> 1. `Package.swift` 対象ディレクトリ（`Sources/ViewStereo/Models/`）への配置に加え、`ViewStereo.xcodeproj/project.pbxproj` の `Sources` ビルドフェーズへ同時登録。
> 2. `swift test`（Step 0 追加テスト含む全件パス）および `xcodebuild -scheme ViewStereo -configuration Release build` 成功。
> 3. 既存 UI の挙動・公開プロパティ名・保存 JSON フォーマットが **100% 不変** であること。

#### Phase A-1：共通ドメイン型定義 ＆ アプリ環境設定の分離（約 470 行削減）
- **新規ファイル**:
  - `Sources/ViewStereo/Models/ViewStereoDomainTypes.swift`（`1〜380行`：`AnaglyphType`, `StereoDisplayMode`, `StereoExportLayout`, `StereoExportImageFormat`, `StereoAutoColorMode`, `StereoBatchPairingMode`, `BatchWarningPolicy`, `StereoInputInterpretation`, モード Enum 群, `StereoReconstructionMode`, `StereoSalvageAdvisory`, `BatchCompletionSummary`, `StereoBatchItem`）
  - `Sources/ViewStereo/Models/ViewStereoSettings.swift`（`381〜470行`：`ViewStereoSettings` シングルトン）
- **リスク**: 極小（純粋な型・設定クラスのファイル移動のみ）。

#### Phase A-2：Static Image Processing & I/O Helpers ＆ CLI Runner の分離（約 1,410 行削減）
- **新規ファイル**:
  - `Sources/ViewStereo/Models/StereoImageIO.swift`（MPO / Spatial HEIC コンテナ読込 `loadStereoPairFromContainer`、EXIF Orientation 正規化デコード `loadNormalizedRGB`、JPEG / PNG / RGBA / MPO / Spatial HEIC 保存、EXIF/IPTC/TIFF メタデータ辞書生成 `buildImageMetadataProperties`）
  - `Sources/ViewStereo/Models/StereoImageComposer.swift`（`downsampleForPreview`, `resizeBilinearRGB`, `combineSBS`, `combineLRRL`, `makePolarized`, `makeAnaglyph`, `renderPreviewNSImage`, `applyFrameStyleIfNeeded`, `trimEdgeColorFringe`, `trimToTightBoundingBox`, `invertNegativeRGB`, `applyCylindricalDewarpRGB`）
  - `Sources/ViewStereo/Models/StereoWindowEvalCLI.swift`（`11438〜11531行`：`runWindowEvalFromCLI`）
- **互換維持**: 他ファイル（`SlideshowController`, `ViewStereoVideoProcessor` 等）からの呼び出しを新モジュールへ切り替えつつ、念のため `ViewStereoViewModel` にも薄い転送 static メソッドを残しビルド破壊をゼロにする。同時に `applyCylindricalDewarpRGB` の `@Sendable` ポインタ警告（後述 §6.1）を解消する。

#### Phase A-3：永続化（`.vstereo` / フォルダ設定）＆ Recipe Undo/Redo の分離（約 660 行削減）
- **新規ファイル**:
  - `Sources/ViewStereo/Models/StereoPersistenceCoordinator.swift`（`7034〜7370行` & `7492〜7692行`：`.vstereo` サイドカー読み書き・一括インポートマージ・レガシー移行・`FolderItemSettings` と ViewModel 間のスナップショット変換ロジック）
  - `Sources/ViewStereo/Models/StereoRecipeUndoController.swift`（`796〜842行` & `7371〜7491行`：`StudioSnapshotUndoStack<FolderItemSettings>` とスライダードラッグ開始/確定トランザクションのカプセル化）
- **設計ポイント**: `ViewStereoViewModel` は `undoController` の状態（`canUndo`, `canRedo`, `undoActionName`）を薄い計算プロパティ／同期フックで公開するのみとし、`StereoWorkbenchSession` 側の Undo 優先分岐（`isWorkbenchMode`）はそのまま維持する。同時に `.vstereo` スキーマ v2 エンベロープ基盤（後述 §6.2）をここへ集約する。

#### Phase A-4：Folder Batch Auto-Alignment・差分初期検証ワーカー・単体 Export/Handoff の分離（約 1,890 行削減）
- **新規ファイル**:
  - `Sources/ViewStereo/Models/StereoBatchProcessor.swift`（`9161〜10218行` ＋ `8449〜8772行` の差分初期検証バックグラウンド処理ワーカー。進捗コールバック `@Sendable (BatchProgressEvent) -> Void` を通じて `ViewStereoViewModel` の `@Published` 進捗値を `@MainActor` 更新）
  - `Sources/ViewStereo/Models/StereoExportCoordinator.swift`（`7693〜8206行`：`sendToStudioApp`, 単体書き出し `exportImage` / `quickExportToWorkspaceOutput`, 調整レポート `.txt` 出力, `SpatialDeliveryItem` 生成）

#### Phase A-5：Video 2D→3D パイプラインと既存 `ViewStereoVideoProcessor` の境界整理（約 500 行削減）
- **現状の問題点**:
  - すでに `ViewStereoVideoProcessor.swift`（680 行：AVAssetReader/Writer 書き出し、メタデータ取得、単一フレームデコード、`ViewStereoVideoDepthSession` エイリアス）が存在するにもかかわらず、`ViewStereoModels.swift`（`4820〜5322行`）側に **① 720p フレームスキップ再生タイマーループ、② Depth Pro 2 シーク確定時の直前 2 フレーム非同期ウォームアップ推論、③ 書き出し前ディスク空き容量計算＆NSAlert、④ 視差サンプルグリッド変換** がベタ書きされている。
- **新規ファイル / 再編**:
  - `Sources/ViewStereo/Models/StereoVideoPlaybackCoordinator.swift` を新設し、Stateful な `StudioVideoDepthSession` のライフサイクル管理・シーク推論・直前 2 フレームウォームアップ・再生ループをすべて移管する。
  - **責務境界の明確化**:
    - `ViewStereoVideoProcessor`: 純粋なオフラインメディア I/O（メタデータ読込・任意時刻フレームデコード・フル動画マルチフォーマット書き出し・ディスク容量試算）。
    - `StereoVideoPlaybackCoordinator`: インタラクティブ再生・シーク時の `StudioVideoDepthSession` 駆動とフレーム生成（完了フレームを値型 `VideoPreviewFrameOutput` として返却）。
    - `ViewStereoViewModel`: `@Published var isVideoLoaded / isVideoPlaying / videoCurrentTimeSeconds / isExportingVideo` 等の UI バインディング保持と `displayImage` への反映のみ（約 80 行の薄い委譲メソッドへ縮小）。
  - **メモリ解放・セッション破棄契約（必須）**: 動画→静止画切替・別動画切替・`resetToInitialState()` の全経路で、進行中の再生／シーク／直前 2 フレームウォームアップ Task の確実なキャンセルと、`MLState` および推論モデルの一括解放（`teardownSession(releaseModel:)`）が必ず呼ばれる契約を単体テスト含めて維持する。

#### Phase A-6：7-DoF 整準・ウィンドウ最適化・ヴィンテージ復元計算エンジンの分離（約 2,800 行削減）
- **新規ファイル**:
  - `Sources/ViewStereo/Models/StereoAlignmentEngine.swift`（`3100〜4268行` の `executeAlignmentPipeline`, `buildIntersectionMask`, `evaluateStereoQuality`, `detectPseudoscopicParallax`, `evaluateUnilateralDamage`）
  - `Sources/ViewStereo/Models/StereoWindowOptimizer.swift`（`5323〜6763行` の `probeDenseEdgeDisparitySamples`, `filterRobustDisparityOutliers`, `resolveWindowDecision`, `computeDepthWindowSetup`, `makeDepthDisparitySamples`, `evaluateWindowErgonomics`, 高速シフトプレビュー画像生成）
  - `Sources/ViewStereo/Models/StereoVintageRestorationEngine.swift`（`1451〜1680行` の `applyVintagePipeline`, Core ML `NAFNetDeblur` / `StereoColorizer` URL 解決と推論実行）
- **Phase A 完了時点の成果**: `ViewStereoModels.swift`（`ViewStereoViewModel.swift` へリネームまたは維持）は **11,531 行 → 約 2,900 行**（約 75% 削減）のクリーンな UI Facade へと整理される。

---

### Phase B：状態・モード軸の正規化とメディア Ingestor 統合（トラック②・③への接続）

Phase A で全ロジックが独立モジュール化され Step 0 の回帰テスト網が稼働している状態で、以下の 2 つの構造改善を行う。
1. **Phase B-1**: 単体画像ロード（`2648〜2736行`）とバッチ画像ロード（`9793〜9851行`）の重複分岐を単一の **`StereoMediaIngestor`**（§5 参照）へ統一。
2. **Phase B-2**: 3 重モード Enum を「表示画面軸」×「処理パイプライン軸」へ直交正規化（§4 参照）し、トラック②（2D → 3D 編 UI 整理）へ直結させる。

---

## 4. 3 重モード Enum の棚卸しと直交正規化案（トラック②への接続）

### 4.1 現在のモード関連プロパティの重複・矛盾マップ（全参照調査より）

現在、アプリの振る舞いを決めるモード変数が以下の **5 つ** 絡み合っている。

| 現在の型 / プロパティ | 定義値 | 主な参照箇所（件数） | 発生している構造的矛盾・UI上の問題 |
| :--- | :--- | :--- | :--- |
| `AppInteractionMode`<br>(`vm.interactionMode`) | `.library`<br>`.edit` | `ViewStereoModels` (18)<br>`ContentView` (14)<br>`WorkspaceFileBrowserView` (4)<br>`ViewStereoApp` (5)<br>`SlideshowController` (1) | 元画像閲覧（Library）か編集（Edit）かを表す「画面軸」だが、`effectiveBrowserPairingMode`（566行：`interactionMode == .edit && workspaceMode == .convert2DTo3D`）のようにファイルペアリング規則にまで干渉している。 |
| `ViewStereoWorkspaceMode`<br>(`vm.workspaceMode`) | `.stereoRestore`<br>`.convert2DTo3D` | `ViewStereoModels` (18)<br>`ContentView` (18)<br>`WorkspaceFileBrowserView` (10)<br>`ViewStereoApp` (5)<br>`WorkspaceBrowserModels` (3) | フォルダを開く際に選んだ作業モードであるにもかかわらず、左ブラウザ上部やメニューからいつでも無制限にトグルでき、**2D→3D 専用フォルダ作業中に誤って `Stereo Restore` へ切り替わり 2D 写真を無理やり中央で半分に SBS 切断してしまう**事故が起きる。 |
| `StereoRestoreTaskType`<br>(`vm.restoreTaskType`) | `.stereoCard`<br>`.stereoPhoto`<br>`.chaCha` | `ViewStereoModels` (4)<br>`ContentView` (9) | 本来 `.stereoRestore` 専用のサブプリセットだが、`ViewStereoViewModel` 直下の独立 `@Published` として常駐しており、`applyRestoreTaskType` が `stereoCardMode` / `usePersonMotionMask` 等を直接書き換える。 |
| `vm.isVideoLoaded` | `Bool` | `ContentView:1710, 1754` 等 | 動画をロードしても `workspaceMode` が `.stereoRestore` のまま残るケースがあり、`ContentView` 側で `let is2D3DMode = vm.workspaceMode == .convert2DTo3D || vm.isVideoLoaded` という場当たり的な OR 条件でインスペクタを切り替えている。 |
| `vm.isWorkbenchMode` | `Bool` | `ViewStereoModels` (8)<br>`ContentView` 等 | 実際は第 3 の表示サーフェス（カード切り抜き専用ワークベンチ）であるにもかかわらず `interactionMode` と別フラグになっており、Undo/Redo 先の分岐が散在している。 |

### 4.2 直交 2 軸モデルへの正規化案

これらを **「① どの画面（Surface）を見ているか」** と **「② どの処理パイプライン（Pipeline）で扱っているか」** の直交する 2 軸へ分解する。

```swift
/// 【軸 1：表示画面軸】現在アクティブな UI サーフェス（Undo/Redo やショートカットのルーティング先を一意に決定）
public enum StudioSurfaceMode: String, Equatable, Sendable {
    case library    // 元画像・メタデータ・初期検証ステータスの高速ブラウズ
    case editor     // メイン 5 タブ編集キャンバス
    case workbench  // ステレオカード幾何・マスク精密補正ワークベンチ（Stereo 復元パイプライン時のみ遷移可）
}

/// 【軸 2：処理パイプライン軸】ワークスペース／アイテムの処理系（相互排他）
public enum StudioPipelineMode: Equatable, Sendable {
    /// 2眼ステレオ素材の修復・7-DoF 整準・デジタルリマウント（旧 .stereoRestore）
    case stereoRestore(taskPreset: StereoRestoreTaskType)
    /// 単眼 2D 写真・動画からの AI 深度 3D 生成（旧 .convert2DTo3D）
    case monocular2DTo3D
}
```

#### 正規化によって解消される問題（トラック②への直結メリット）
1. **モード混在・残留の根絶（既定モード vs アイテム実効パイプラインの分離）**:
   - パイプライン状態は **「ワークスペース既定モード（`workspaceDefaultPipelineMode`）」** と **「現在アイテムの実効パイプライン（`effectiveItemPipelineMode`）」** を明確に分離して保持する。これにより、混在フォルダで 2D 動画を閲覧した直後にステレオカードへ戻っても `monocular2DTo3D` が残留せず、即座にワークスペース既定の `.stereoRestore` へ復帰する。
   - `monocular2DTo3D` パイプライン時は `StereoRestoreTaskType`（カード/ステレオ写真/Cha-Cha）や `workbench` サーフェスへ型レベルでアクセス不能になり、2D 専用フォルダでの誤操作が消滅する。
2. **動画ロード時の完全整合**: 2D 動画アイテムを Edit で開いた際は `effectiveItemPipelineMode` が明示的に `.monocular2DTo3D`（または将来 Phase 3 で追加する `.sbsVideoRestore`）へ自動解決されるため、`ContentView` 内の `workspaceMode == .convert2DTo3D || isVideoLoaded` のような場当たり分岐が不要になる。
3. **既存設定との 100% 後方互換**: `UserDefaults`（`"VS.workspaceMode"`, `"VS.restoreTaskType"`）への保存フォーマットは既存キーをそのまま維持し、Phase B では既存プロパティ（`workspaceMode`, `interactionMode`）を新 2 軸への Computed Property ブリッジとして段階移行できる。

---

## 5. メディアフォーマット・アダプタ層の差し込み口（トラック③ Vérascope への接続）

### 5.1 現在のフォーマット分岐の問題点
現在、メディア種別ごとの分岐が以下の **3 箇所に分散・重複** している。
1. **ディレクトリ走査・複数シーン展開**: `WorkspaceScanner`（`WorkspaceBrowserModels.swift:311, 727`）および Drop 処理（`ViewStereoModels.swift:2480, 2495`）に `ViewMasterReelProcessor` が直接ハードコードされている。
2. **単体画像ロード**: `loadSingleSBSImage`（`ViewStereoModels.swift:2649〜2736`）にて、`loadStereoPairFromContainer` → `!isViewMasterSBS` → `extractCardPhotoPair` → `applyDewarpAndFinalizePair` → `detectIs2DPhoto` → 半分 SBS 分割 の順で直書きされている。
3. **バッチ＆初期検証ロード**: `loadBatchPair`（`ViewStereoModels.swift:9793〜9851`）および `extractCardPhotoPair`（`9771〜9791`：`extractRealistSlidePair` → Core ML → Heuristic → Cropper）に、**上記 2 とほぼ同一の分岐ロジックが重複実装**されている。

このまま **Vérascope（ガラス乾板）** を追加すると、単体ロード・バッチロード・初期検証・ワークベンチの 4 箇所すべてに `if let verascope = ...` とネガ反転／鏡像分岐を書き足すことになり、回帰バグの温床となる。

### 5.2 提案インターフェース：`StereoMediaIngestor` ＋ 2 層アダプタ

`Sources/ViewStereo/Models/MediaAdapters/`（または `StereoMediaIngestor.swift`）を新設し、以下の **2 つのプロトコル境界** を設ける。

```swift
/// 検出された立体メディア種別（UI バッジ・ワークベンチ手動補正パネルの切替キーにも使用）
public enum StereoDetectedMediaKind: String, Codable, Sendable {
    case separateLRPair         // 2ファイル L/R ペア
    case stereoContainer        // MPO / Apple Spatial Photo HEIC
    case viewMasterScene        // View-Master リール展開済みシーン
    case stereoRealistSlide     // Stereo Realist (5P/7P) ポジスライドマウント
    case verascopeGlassPlate    // 【次期トラック③】Vérascope (45x107mm / 6x13cm) ガラス乾板
    case stereoviewCard         // 19〜20世紀 紙台紙ステレオカード（平面 / 湾曲）
    case rawSideBySide          // 切り出し済み SBS 画像
    case monocular2DPhoto       // 単眼 2D 写真
}

/// ガラス乾板やネガフィルム等の初期極性・向き推定ヒント（自動適用または手動トグル初期値に使用）
public struct StereoPolarityHint: Codable, Equatable, Sendable {
    public var isNegativeSuspected: Bool = false       // ネガ階調（白黒反転が必要）
    public var isPseudoscopicSuspected: Bool = false   // L/R 転置（未裁断ガラス乾板ネガ等）
    public var isPerEyeMirroredSuspected: Bool = false // 乳剤面裏スキャンによる各眼の水平鏡像
}

/// 遅延 RGB デコードを提供する入力コンテキスト（MPO / Spatial HEIC や 2 ファイル L/R での無駄な単一フレーム RGB デコードを回避）
public final class StereoIngestionContext {
    public let leftURL: URL
    public let rightURL: URL?
    public let isViewMasterScene: Bool
    private var cachedSingleRGB: (rgb: [UInt8], width: Int, height: Int)?
    /// 必要になったアダプタ（Realist / Vérascope / StereoviewCard / SBS 等）だけが初回 1 回だけ EXIF 正規化 RGB をデコードする
    public func decodedSingleRGB() -> (rgb: [UInt8], width: Int, height: Int)? { ... }
}

/// 2 段階入力（URL / コンテナ層 → 遅延デコード RGB 層）で左右ペアとマウント情報を抽出するプラガブル・アダプタ
public protocol StereoPairExtractorAdapter: Sendable {
    var kind: StereoDetectedMediaKind { get }
    /// 高速事前フィルタを含め、該当フォーマットであれば左右ペア＋コンテキストを返す（非該当なら nil）
    func tryExtract(
        context: StereoIngestionContext,
        cardMode: StereoCardMode,
        useCoreML: Bool,
        overrideSettings: FolderItemSettings?
    ) -> StereoIngestedMedia?
}
```

#### アダプタ登録チェーン（優先度順・Open-Closed Principle）
`StereoMediaIngestor` は単体ロード・バッチロード・バックグラウンド初期検証の**唯一の入り口**となり、以下の固定優先順でアダプタを評価する。

1. `SeparateLRPairAdapter`（`rightURL != nil` の場合）
2. `Force2DOverrideAdapter`（`monocular2DTo3D` パイプラインまたは `.force2D` 指定時）
3. `StereoContainerAdapter`（MPO / Spatial HEIC マルチイメージコンテナ）
4. `ViewMasterExtractedSceneAdapter`（リール展開済み SBS：後続のカード検出を確実にバイパス）
5. `StereoRealistSlideAdapter`（41×101mm 横長マウント専用高速幾何検出）
6. **`VerascopeGlassPlateAdapter`（【トラック③でここに 1 ファイル追加するだけ】45×107mm / 6×13cm ガラス乾板・中央ラベル窓・ネガ/ポジ＆転置/鏡像 4 パターン判定）**
7. `StereoviewCardAdapter`（`StereoCardSegmenter` 3段カスケード ＋ Stage 0.5 `StereoCardDewarper`）
8. `Auto2DOrRawSBSFallbackAdapter`（`detectIs2DPhoto` 判定 → 非 2D なら中央等分 SBS 分割）

> **効果**: トラック③で Vérascope を実装する際、既存の `StereoRealistSlideDetector` や `StereoCardSegmenter`、`loadSingleSBSImage`、`loadBatchPair` のコードを **1 行も書き換えることなく**、`VerascopeGlassPlateAdapter.swift` の追加とテスト登録だけで単体・バッチ・初期検証のすべてが同時に Vérascope 対応となる。

---

## 6. 副作用・既存コンパイラ警告の整理対象と `.vstereo` スキーマ v2 設計

### 6.1 切り出し領域に含まれる既存並行性警告・死蔵コードの整理メモ

実コード走査により、Phase A の切り出し対象領域内に以下の **3 点** を特定した。これらは各該当フェーズの移動時に最小差分でクリーン化する。

1. **`UnsafeMutablePointer<UInt8>` / `UnsafePointer<UInt8>` の `@Sendable` キャプチャ警告**
   - **箇所**: `ViewStereoModels.swift:6847〜6887`（`applyCylindricalDewarpRGB`）
   - **原因**: `guard let dst = dstPtr.baseAddress, let src = srcPtr.baseAddress` で取り出した生ポインタを `DispatchQueue.concurrentPerform(iterations: height)` の `@Sendable` クロージャ内で直接キャプチャしている。
   - **修正方針（Phase A-2）**: `StereoCardMountAnalyzer.swift:1504〜1508` で実証済みのパターン（`let dstAddr = UInt(bitPattern: dstBase)` / `let srcAddr = UInt(bitPattern: srcBase)` をキャプチャし、ループ内でポインタ復元）へ統一して警告を完全解消する。また、直下の `applyCylindricalDewarpNSImage`（`6892〜6935行`）はワークスペース全体から参照ゼロの未使用関数であるため、Phase A-2 で削除または `@available(*, deprecated)` 整理対象とする。
2. **`DispatchQueue.concurrentPerform` 内でのローカル `var` 並行書き換え**
   - **箇所**: `ViewStereoModels.swift:3939〜3958`（`executeAlignmentPipeline` 内、Metal 4 並列ワープ箇所）
   - **原因**: `var rawWarpedL: [UInt8]?` 等 4 つのローカル変数を `concurrentPerform` クロージャ内の `switch taskIdx` で直接ミューテートしており、Swift 6 厳格並行性チェックで Captured var mutation エラー／警告対象となる。
   - **修正方針（Phase A-6）**: 4 要素の `UnsafeMutableBufferPointer<[UInt8]?>` スロット（各 `taskIdx` が独立インデックス `slots[taskIdx]` のみに書き込む非競合構造）へ置き換え、並列速度を維持したままデータ競合警告を根絶する。
3. **`Xcode project.pbxproj` と `Package.swift` の同期漏れ防止**
   - SwiftPM（`swift test`）は `Sources/ViewStereo/` 配下の `.swift` を自動認識するが、Xcode プロジェクト（`ViewStereo.xcodeproj/project.pbxproj`）は明示登録しないと Release アプリビルド（`xcodebuild`）でリンクエラーになる。各 Phase A コミットで必ず両ビルドを通すことをチェックリスト化する。

### 6.2 `.vstereo` スキーマ・バージョニング導入の最適な差し込み箇所

調査の結果、現在の永続化データ構造には **重大なスキーマ乖離** があることが判明した。

- **`FolderItemSettings`**（`WorkspaceFolderSettings.swift:16`）：`cardDewarpParams`, `maskGuideOverride`, `isNegativeInverted`, `removeRedStamp`, 台紙組版 11 項目、退色・彩色 10 項目を含む **全 38 フィールド** を完全保持（`FolderSettingsDocument.version = 3`）。
- **`ViewStereoSidecarPayload`**（`ViewStereoModels.swift:7036`）：初期実装時の **11 フィールドのみ**（`version = 1`）で止まっており、湾曲補正・赤スタンプ・ネガ反転・マスク補正・台紙設定が `.vstereo` 単体ファイルには含まれていない。

#### 最適な差し込み箇所：**Phase A-3（`StereoPersistenceCoordinator.swift` 分離時）**
Phase A-3 でサイドカー関連コードを切り出す際、以下の 2 段構えのスキーマ v2 基盤を定義する（Phase A-3 時点では既存 v1 読込互換を 100% 維持し、次期 Phase 2 で v2 書き出しを有効化できるよう型を確定しておく）。

```swift
/// .vstereo スキーマ v2 エンベロープ（将来の v3 以降も schemaVersion で安全に分岐デコード可能）
public struct ViewStereoSidecarDocumentV2: Codable, Sendable {
    public static let currentSchemaVersion: Int = 2

    public var schemaVersion: Int = Self.currentSchemaVersion
    public var appVersion: String
    public var updatedAt: Date
    public var sourceFilename: String
    /// ViewStereo_Settings.json / .vslib と 100% 同一の単一真実ソース（Single Source of Truth）。
    /// 将来の Vérascope 極性オーバーライド（鏡像等）や Cross-Eye 修復設定も型安全かつ 3 経路自動同期のため、
    /// 自由辞書ではなく原則として FolderItemSettings のオプショナル型フィールドとして追加する。
    public var settings: FolderItemSettings
}
```

- **デコード時の自動マイグレーション戦略**:
  1. 先頭軽量ヘッダ（`schemaVersion: Int?`, `version: Int?`）を Peek デコード。
  2. `schemaVersion == 2` なら `ViewStereoSidecarDocumentV2` としてそのまま `FolderItemSettings` を復元。
  3. `version == 1`（旧 `ViewStereoSidecarPayload`）なら既存の `folderItemSettings(from:baseline:)` で `FolderItemSettings` へ透過マイグレーション。
- **メリット**: これにより、`.vslib`（集中ライブラリ）・`ViewStereo_Settings.json`（フォルダ設定）・`.vstereo`（ポータブルサイドカー）の **3 経路すべてが `FolderItemSettings` 単一スキーマに統一** され、今後の Vérascope や Cross-Eye Patching 追加時にスキーマ不整合が起きなくなる。

---

## 7. 実装着手順序チェックリスト（レビュー承認後の進行計画）

| ステップ | コミット単位 | 推定変更規模 | 検証ゲート |
| :--- | :--- | :--- | :--- |
| **Step 0** | `Tests/ViewStereoTests/ViewStereoCoreRegressionTests.swift` 追加 | 新規 +350〜450 行（本体コード変更ゼロ） | `swift test` 全件パス |
| **Phase A-1** | `ViewStereoDomainTypes.swift` & `ViewStereoSettings.swift` 分離 | `ViewStereoModels` -470 行 | `swift test` + `xcodebuild` |
| **Phase A-2** | `StereoImageIO.swift`, `StereoImageComposer.swift`, `StereoWindowEvalCLI.swift` 分離 ＋ `@Sendable` ポインタ警告解消 | `ViewStereoModels` -1,410 行 | `swift test` + `xcodebuild` |
| **Phase A-3** | `StereoPersistenceCoordinator.swift`（`.vstereo` v2 デコーダ準備含む）& `StereoRecipeUndoController.swift` 分離 | `ViewStereoModels` -660 行 | `swift test` + `xcodebuild` |
| **Phase A-4** | `StereoBatchProcessor.swift` & `StereoExportCoordinator.swift` 分離 | `ViewStereoModels` -1,890 行 | `swift test` + `xcodebuild` |
| **Phase A-5** | `StereoVideoPlaybackCoordinator.swift` 分離（`ViewStereoVideoProcessor` との境界整理） | `ViewStereoModels` -500 行 | `swift test` + `xcodebuild` |
| **Phase A-6** | `StereoAlignmentEngine.swift`, `StereoWindowOptimizer.swift`, `StereoVintageRestorationEngine.swift` 分離 ＋ `concurrentPerform` 競合解消 | `ViewStereoModels` -2,800 行（残 約2,900行） | `swift test` + `xcodebuild` + `.app` 署名反映 |
| **Phase B-1** | `StereoMediaIngestor` 導入（単体ロードとバッチロードの重複解消 ＋ Vérascope 差し込み口確立） | 重複約 120 行統合 + Adapter テスト追加 | `swift test` + `xcodebuild` |
| **Phase B-2** | `StudioSurfaceMode` × `StudioPipelineMode` 直交正規化（トラック② 2D→3D UI 整理へ接続） | ViewModel & View モード分岐整理 | `swift test` + `xcodebuild` + 実機 UI 検証 |
