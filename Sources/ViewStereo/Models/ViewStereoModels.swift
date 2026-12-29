import AppKit
import Combine
import CoreGraphics
import ImageIO
import StereoCore
import StereoStudioCore
import SwiftUI
import UniformTypeIdentifiers
import simd

/// ViewStereo メイン ViewModel
@MainActor
final class ViewStereoViewModel: ObservableObject {
    // 画像データ
    @Published var displayImage: NSImage? = nil
    @Published var isProcessing: Bool = false
    @Published var statusMessage: String = ""
    @Published var isRestoringPreview: Bool = false
    @Published var restorationProgress: Double = 0.0
    @Published var restorationProgressMessage: String = ""

    // プレビュー・UI状態（初回起動・未復元時は両パネル閉じた全面ウェルカム画面で開始）
    @Published var isShowingFileBrowser: Bool = false
    @Published var fileBrowserWidth: CGFloat = 260

    /// 左ファイルブラウザ専用ストア（ViewStereoViewModel.objectWillChange を発火させず選択等を独立更新）
    let browserStore = WorkspaceBrowserStore()
    private var browserPreviewCancellables = Set<AnyCancellable>()
    private var browserSelectionPreviewTask: Task<Void, Never>? = nil
    private var pendingForceAutoAlignOnLoad: Bool = false
    private var currentImageLoadTask: Task<Void, Never>? = nil
    private var imageLoadGeneration: Int = 0
    private var currentOriginalSourceTask: Task<Void, Never>? = nil
    private var originalSourceLoadGeneration: Int = 0

    /// 一覧（Library）プレビュー画像の帰属対象（URL 正規化済み・単一画像時の right==left を吸収）
    struct OriginalSourceIdentity: Equatable, Sendable {
        let leftURL: URL
        let rightURL: URL?

        init(leftURL: URL, rightURL: URL?) {
            let stdLeft = leftURL.standardizedFileURL
            self.leftURL = stdLeft
            if let r = rightURL {
                let stdRight = r.standardizedFileURL
                self.rightURL = (stdRight == stdLeft) ? nil : stdRight
            } else {
                self.rightURL = nil
            }
        }
    }

    typealias OriginalSourceLoader = @Sendable (_ left: URL, _ right: URL?) async -> (NSImage?, String)?
    /// テスト差し替え用フック（nil の場合は通常の StereoImageIO デコードを使用）
    var originalSourceLoaderOverride: OriginalSourceLoader? = nil

    /// 動画ファイルがドロップされた際に兄弟アプリ 2DtoStereo へ案内するためのアラートメッセージ
    @Published var unsupportedVideoAlertMessage: String? = nil

    var browserViewMode: WorkspaceBrowserViewMode {
        get { browserStore.viewMode }
        set { browserStore.viewMode = newValue }
    }
    var browserSearchText: String {
        get { browserStore.searchText }
        set { browserStore.searchText = newValue }
    }
    var browserShowWarningsOnly: Bool {
        get { browserStore.showWarningsOnly }
        set { browserStore.showWarningsOnly = newValue }
    }
    var workspaceRootFolder: URL? {
        browserStore.rootFolder
    }
    var workspaceSelectedNodeIDs: Set<String> {
        get { browserStore.selectedNodeIDs }
        set { browserStore.updateSelection(newValue) }
    }
    var workspaceSelectedBatchCount: Int {
        browserStore.selectedBatchCount
    }
    var workspaceActiveItemID: String? {
        get { browserStore.activeItemID }
        set { browserStore.activeItemID = newValue }
    }
    var workspaceItemStatuses: [String: WorkspaceItemStatus] {
        get { browserStore.itemStatuses }
        set { browserStore.itemStatuses = newValue }
    }

    @Published private(set) var hasWorkspaceFolder: Bool = false

    @Published var hasHandledStartupWorkspacePrompt: Bool = false
    @Published var isShowingStartupFolderSheet: Bool = false

    /// テスト差し替え用フック（nil の場合は通常の openWorkspaceFolderPanel を使用）
    var startupFolderPanelPresenter: ((NSWindow?) -> Void)? = nil

    /// 起動時フォルダ動作の解決結果（決定論テスト可能）
    enum StartupLaunchResolution: Equatable {
        case showWelcome
        case reopenFolder(URL)
        case promptFolderSheet
    }

    static func resolveStartupLaunchAction(
        action: StartupFolderAction,
        lastWorkspaceFolderPath: String?,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> StartupLaunchResolution {
        switch action {
        case .doNothing:
            return .showWelcome
        case .reopenLastFolder:
            if let lastPath = lastWorkspaceFolderPath,
               !lastPath.isEmpty,
               fileExists(lastPath) {
                return .reopenFolder(URL(fileURLWithPath: lastPath, isDirectory: true))
            }
            // 初回起動（履歴なし）または記録フォルダ不在時は強制シートを出さずウェルカム画面を維持
            return .showWelcome
        case .showSheet:
            return .promptFolderSheet
        }
    }

    // MARK: - 上部バー表示・ファイルメニュー有効条件（単一真実ソース）

    /// 上部 2 段目モードバーを表示すべきか（フォルダ未選択かつ画像未ロードの初期状態では非表示）
    var shouldShowTopWorkspaceModeBar: Bool {
        hasWorkspaceFolder || hasLoadedImages || leftURL != nil || isProcessing || isBatchRunning
    }

    /// キャンバス上部ストリップ（表示方式・前後ナビ等）を表示すべきか
    var shouldShowCanvasTopStrip: Bool {
        shouldShowTopWorkspaceModeBar
    }

    /// 単体編集モード（作業フォルダ・出力先フォルダともに未設定）でクイック書き出しを NSSavePanel へフォールバックすべきか
    var shouldFallbackQuickExportToSavePanel: Bool {
        workspaceRootFolder == nil && batchOutputFolder == nil && !browserStore.isVirtualSelection
    }

    var canStartNewSessionFromMenu: Bool {
        (hasLoadedImages || batchCompletionSummary != nil || hasWorkspaceFolder) && !isProcessing && !isBatchRunning
    }

    var canRunBatchExportFromMenu: Bool {
        hasWorkspaceFolder && !isBatchRunning && !isProcessing
    }

    var canRunPreAnalyzeFromMenu: Bool {
        hasWorkspaceFolder && !isBatchRunning && !isProcessing
    }

    var canSelectAllBrowserFilesFromMenu: Bool {
        hasWorkspaceFolder && !isBatchRunning
    }

    var canDeselectAllBrowserNodesFromMenu: Bool {
        hasWorkspaceFolder && !isBatchRunning
    }

    var canImportSidecarFromMenu: Bool {
        workspaceRootFolder != nil && !browserStore.isVirtualSelection && !isBatchRunning && !isProcessing
    }

    var canSaveAdjustmentsFromMenu: Bool {
        (hasLoadedImages || (workspaceRootFolder != nil && !browserStore.isVirtualSelection)) && !isBatchRunning
    }

    var canSendToStudioFromMenu: Bool {
        hasLoadedImages && !isProcessing && !isBatchRunning
    }

    var fileMenuBatchExportTitle: String {
        String(localized: "Batch Process Selection / Folder")
    }

    // MARK: - サーフェス ＆ 実写ステレオ復元パイプライン状態

    /// 【軸 1：表示画面軸】起動時は必ずライブラリーモード（元画像表示）をデフォルトにする
    @Published private(set) var surfaceMode: StudioSurfaceMode = .library

    /// 【軸 2：処理パイプライン軸】実写ステレオ復元パイプライン（作業プリセット保持）
    @Published private(set) var workspaceDefaultPipelineMode: StudioPipelineMode = StudioModePersistence.load().pipelineMode

    /// Stereo 復元パイプラインの作業プリセット
    private var lastSelectedRestoreTaskPreset: StereoRestoreTaskType = StudioModePersistence.load().lastRestoreTaskPreset

    /// 現在アイテムに対する実効パイプライン（常に実写ステレオ復元）
    var effectiveItemPipelineMode: StudioPipelineMode {
        workspaceDefaultPipelineMode
    }

    /// 現在アイテムを StereoMediaIngestor 等へ渡す際の入力解釈
    var effectiveInputInterpretation: StereoInputInterpretation {
        inputInterpretation
    }

    /// フォルダ一括処理・初期検証・プリキャッシュ用のワークスペース既定入力解釈
    var workspaceDefaultInputInterpretation: StereoInputInterpretation {
        inputInterpretation
    }

    /// 現在アイテムで Workbench サーフェスへ遷移可能か
    var canEnterWorkbench: Bool {
        true
    }

    /// 後方互換ブリッジ：ワークスペース既定モード（常に `.stereoRestore`）
    var workspaceMode: ViewStereoWorkspaceMode {
        get { .stereoRestore }
        set {
            switchPipelineMode(
                to: .stereoRestore(taskPreset: lastSelectedRestoreTaskPreset),
                reloadCurrentItemIfNeeded: false
            )
        }
    }

    /// 後方互換ブリッジ：ライブラリー / 編集（`surfaceMode` へ委譲）
    var interactionMode: AppInteractionMode {
        get { surfaceMode.interactionMode }
        set {
            switch newValue {
            case .library:
                _ = setSurfaceMode(.library)
            case .edit:
                if surfaceMode == .library {
                    surfaceMode = .editor
                }
            }
        }
    }

    /// 後方互換ブリッジ：ワークベンチ表示状態（`setSurfaceMode` を経由）
    var isWorkbenchMode: Bool {
        get { surfaceMode == .workbench }
        set {
            if newValue {
                _ = setSurfaceMode(.workbench)
            } else if surfaceMode == .workbench {
                _ = setSurfaceMode(.editor)
            }
        }
    }

    @Published var originalSourceImage: NSImage? = nil
    @Published var originalSourceInfoText: String = ""
    @Published private(set) var originalSourceIdentity: OriginalSourceIdentity? = nil
    @Published var pendingPairRenameFiles: (left: URL, right: URL)? = nil
    private var hasPreparedEditPipelineForCurrentItem: Bool = false
    @Published var lastDepthEngineLabel: String = ""
    @Published var lastDepthInferenceMs: Double = 0.0

    var effectiveBrowserPairingMode: StereoBatchPairingMode {
        batchPairingMode
    }

    @Published var isShowingInspector: Bool = false
    @Published var selectedInspectorTab: Int = 0
    @Published var isRecipeSectionExpanded: Bool = true
    @Published var isWindowSectionExpanded: Bool = false
    @Published var isCardMountSectionExpanded: Bool = false
    @Published var isRestorationSectionExpanded: Bool = false
    @Published var isColorizationSectionExpanded: Bool = false
    @Published var isBatchSectionExpanded: Bool = false
    @Published var isSwapped: Bool = false {
        didSet {
            if oldValue != isSwapped && !isAligned {
                renderDisplayPreview()
            }
        }
    }
    @Published var isNegativeInverted: Bool = false {
        didSet {
            if oldValue != isNegativeInverted {
                renderDisplayPreview()
            }
        }
    }
    @Published var isPseudoscopicSuspected: Bool = false
    @Published var isStereoMismatchSuspected: Bool = false
    @Published var stereoQualityWarning: String? = nil
    @Published var stereoReportText: String = "Normal"
    @Published var salvageAdvisory: StereoSalvageAdvisory? = nil
    @Published var stereoReconstructionMode: StereoReconstructionMode = .trueStereo
    @Published var virtualDepthBasePercent: Double = 3.0 {
        didSet {
            if stereoReconstructionMode.isDepthSynthesized, oldValue != virtualDepthBasePercent {
                reapplyDepthSynthesis()
            }
        }
    }
    @Published var depthGamma: Double = 1.0 {
        didSet {
            if stereoReconstructionMode.isDepthSynthesized, oldValue != depthGamma {
                reapplyDepthSynthesis()
            }
        }
    }

    // バックアップ用（元ペアに戻せるように保存）
    private var originalTrueStereoAlignedL: [UInt8]? = nil
    private var originalTrueStereoAlignedR: [UInt8]? = nil
    private var originalTrueStereoCW: Int = 0
    private var originalTrueStereoCH: Int = 0
    private var originalTrueStereoPrevWarpedL: [UInt8]? = nil
    private var originalTrueStereoPrevWarpedR: [UInt8]? = nil
    private var originalTrueStereoPrevCW: Int = 0
    private var originalTrueStereoPrevCH: Int = 0
    private var originalTrueStereoWindowShiftX: Double = 0.0
    private var originalTrueStereoMaxDisparityPercent: Double = 0.0
    private var cachedBaseSideRGB: [UInt8]? = nil
    private var cachedBaseW: Int = 0
    private var cachedBaseH: Int = 0
    private var cachedDisparityMap: [Float]? = nil
    private var cachedDepthW: Int = 0
    private var cachedDepthH: Int = 0
    private var cachedSynthFullLeftRGB: [UInt8]? = nil
    private var cachedSynthFullRightRGB: [UInt8]? = nil

    /// 深度合成および高解像度ワープ用の中間キャッシュを完全解放
    private func clearDepthSynthesisCache() {
        cachedBaseSideRGB = nil
        cachedBaseW = 0
        cachedBaseH = 0
        cachedDisparityMap = nil
        cachedDepthW = 0
        cachedDepthH = 0
        cachedSynthFullLeftRGB = nil
        cachedSynthFullRightRGB = nil
    }

    /// 静止画像（RAW・整準・プレビュー）の全バッファを完全クリア
    private func clearStaticImageBuffers() {
        rawLeftRGB = nil
        rawRightRGB = nil
        alignedLeftRGB = nil
        alignedRightRGB = nil
        alignedCardMask = nil
        previewRawLeftRGB = nil
        previewRawRightRGB = nil
        previewAlignedLeftRGB = nil
        previewAlignedRightRGB = nil
        previewAlignedCardMask = nil
        rectifiedPreviewLeftRGB = nil
        rectifiedPreviewRightRGB = nil
        rectifiedPreviewAlphaL = nil
        rectifiedPreviewAlphaR = nil
        originalTrueStereoAlignedL = nil
        originalTrueStereoAlignedR = nil
        clearDepthSynthesisCache()
        clearColorCorrectionCache()
    }

    private var isSyncingLayoutAndMode = false
    @Published var displayMode: StereoDisplayMode = .stereoviewCard {
        didSet {
            if !isSyncingLayoutAndMode {
                isSyncingLayoutAndMode = true
                if let layout = displayMode.correspondingExportLayout, exportLayout != layout {
                    exportLayout = layout
                }
                isSyncingLayoutAndMode = false
            }
            renderDisplayPreview()
        }
    }

    // ステレオカード（台紙）再構築・書き出し設定
    @Published var cardMountPreset: StereoCardMountPreset = .autoSampleColor {
        didSet {
            UserDefaults.standard.set(cardMountPreset.rawValue, forKey: "VS.cardMountPreset")
        }
    }
    @Published var cardSizeSpec: StereoCardSizeSpec = .standard {
        didSet {
            UserDefaults.standard.set(cardSizeSpec.rawValue, forKey: "VS.cardSizeSpec")
        }
    }
    @Published var cardPrintCutStyle: StereoCardPrintCutStyle = .autoFromPreset {
        didSet {
            UserDefaults.standard.set(cardPrintCutStyle.rawValue, forKey: "VS.cardPrintCutStyle")
        }
    }
    @Published var cardCenterGapStyle: StereoCardCenterGapStyle = .autoFromPreset {
        didSet {
            UserDefaults.standard.set(cardCenterGapStyle.rawValue, forKey: "VS.cardCenterGapStyle")
        }
    }
    @Published var cardUniformSlotFill: Bool = false {
        didSet {
            UserDefaults.standard.set(cardUniformSlotFill, forKey: "VS.cardUniformSlotFill")
        }
    }
    @Published var cardTextMode: StereoCardTextMode = .bottomDigest {
        didSet {
            UserDefaults.standard.set(cardTextMode.rawValue, forKey: "VS.cardTextMode")
            if cardTextMode != .none, oldValue == .none, hasCardMountForOCR,
               cardBottomCaption.isEmpty, cardLeftMarginText.isEmpty, cardRightMarginText.isEmpty {
                extractTextsFromOriginalCardMount()
            }
        }
    }
    @Published var cardDigestLanguage: CardDigestLanguage = CardDigestLanguage.defaultForLaunchLanguage() {
        didSet {
            UserDefaults.standard.set(cardDigestLanguage.rawValue, forKey: "VS.cardDigestLanguage")
        }
    }
    @Published var cardDigestManualPrimary: String = ""
    @Published var cardDigestManualSecondary: String = ""
    @Published var cardBottomCaption: String = ""
    @Published var cardLeftMarginText: String = ""
    @Published var cardRightMarginText: String = ""
    @Published var cardUseFilenameAsCaption: Bool = false {
        didSet {
            UserDefaults.standard.set(cardUseFilenameAsCaption, forKey: "VS.cardUseFilenameAsCaption")
        }
    }
    @Published var isRunningCardOCR: Bool = false
    @Published var currentMountContext: StereoCardSegmenter.OriginalCardMountContext? = nil
    @Published var cachedMountHint: StereoCardMountRenderer.MountAppearanceHint? = nil
    @Published var isShowingMaskEditor: Bool = false
    var onOpenWorkbenchRequested: (() -> Void)? = nil
    @Published var autoExportTrainingDatasetOnMaskApply: Bool = false {
        didSet {
            UserDefaults.standard.set(autoExportTrainingDatasetOnMaskApply, forKey: "VS.autoExportTrainingDatasetOnMaskApply")
        }
    }
    @Published var trainingDatasetDirectoryPath: String = StereoCardDatasetExporter.defaultDatasetDirectoryURL.path {
        didSet {
            UserDefaults.standard.set(trainingDatasetDirectoryPath, forKey: "VS.trainingDatasetDirectoryPath")
        }
    }
    private var ocrGeneration: Int = 0

    // フォルダ単位の個別設定（ViewStereo_Settings.json）
    @Published var folderSettingsMap: [String: FolderItemSettings] = [:]
    @Published var initialVerificationsMap: [String: InitialStereoVerificationRecord] = [:]
    /// AI 言語モデル自動抽出キャッシュ（`auto/<itemHash>.json`、手動確定値とは厳格分離）
    @Published var archivalLLMMap: [String: ArchivalLLMCacheRecord] = [:]
    @Published var activeArchivalMetadataOverride: VersoArchivalMetadata? = nil
    @Published var activeArchivalTranslationJa: String = ""
    @Published var isRunningArchivalLLM: Bool = false
    @Published var isRunningArchivalTranslation: Bool = false
    @Published var archivalLLMWarningMessage: String? = nil
    @Published var archivalTranslationScriptWarnings: [String] = []
    /// 現在開いているカードに紐づく裏面（Verso）画像 URL（表裏 2 枚ドロップ・手動/自動ペアリングで設定）
    @Published var activeVersoURL: URL? = nil
    /// フォルダ内の裏面 OCR 自動キャッシュ（`auto/<itemHash>.json`）
    @Published var versoOCRMap: [String: VersoOCRCacheRecord] = [:]
    /// 現在開いているカードの裏面 OCR 本文テキスト
    @Published var activeVersoOCRText: String = ""
    /// 裏面 OCR で自動検出された正立回転角（0 / 90 / 180 / 270）
    @Published var activeVersoDetectedRotationDeg: Int = 0
    /// 実際に適用されている裏面回転角（手動上書き反映後）
    @Published var activeVersoAppliedRotationDeg: Int = 0
    /// 裏面がシリーズ全点一覧表と判定されたか
    @Published var activeVersoIsCatalogList: Bool = false
    /// 裏面 OCR のオンデマンド実行中フラグ
    @Published var isAnalyzingVersoOCR: Bool = false
    /// メインキャンバス上に軽量 2D 裏面オーバーレイを表示中か（立体視状態・cachedRAFTFlow 非破壊）
    @Published var isShowingVersoOverlay: Bool = false
    @Published var isRunningInitialVerification: Bool = false
    @Published var initialVerificationCompletedCount: Int = 0
    @Published var initialVerificationTotalCount: Int = 0
    @Published var initialVerificationCurrentFile: String = ""
    @Published var isBlockingInitialVerification: Bool = false
    @Published var initialVerificationProgressText: String = ""
    private var initialVerificationTask: Task<Void, Never>? = nil
    private var activeInitialVerificationRunID: UUID? = nil
    @Published var hasUnsavedFolderSettings: Bool = false
    private var currentItemBaselineSettings: FolderItemSettings? = nil

    // MARK: - Recipe Undo / Redo
    private let recipeUndoController = StereoRecipeUndoController(maxDepth: 50)
    @Published private(set) var canUndoRecipe: Bool = false
    @Published private(set) var canRedoRecipe: Bool = false
    @Published private(set) var undoRecipeActionName: String? = nil
    @Published private(set) var redoRecipeActionName: String? = nil
    weak var activeWorkbenchSession: StereoWorkbenchSession? = nil

    var canPerformUndo: Bool {
        switch surfaceMode {
        case .workbench:
            return activeWorkbenchSession?.canUndo ?? false
        case .editor:
            return canUndoRecipe
        case .library:
            return false
        }
    }

    var canPerformRedo: Bool {
        switch surfaceMode {
        case .workbench:
            return activeWorkbenchSession?.canRedo ?? false
        case .editor:
            return canRedoRecipe
        case .library:
            return false
        }
    }

    var undoMenuTitle: String {
        let name: String?
        switch surfaceMode {
        case .workbench:
            name = activeWorkbenchSession?.undoActionName
        case .editor:
            name = undoRecipeActionName
        case .library:
            name = nil
        }
        if let name, !name.isEmpty {
            return "\(String(localized: "Undo")) \(name)"
        }
        return String(localized: "Undo")
    }

    var redoMenuTitle: String {
        let name: String?
        switch surfaceMode {
        case .workbench:
            name = activeWorkbenchSession?.redoActionName
        case .editor:
            name = redoRecipeActionName
        case .library:
            name = nil
        }
        if let name, !name.isEmpty {
            return "\(String(localized: "Redo")) \(name)"
        }
        return String(localized: "Redo")
    }
    var currentMaskGuideOverride: FolderMaskGuideOverride? = nil
    private var pendingRestoredWindowShiftX: Double? = nil
    private var pendingRestoredIsSwapped: Bool? = nil
    private var pendingRestoredMaskGuideOverride: FolderMaskGuideOverride? = nil
    private var pendingPreservedUserWindowDelta: Double? = nil

    @Published private(set) var appliedCardMountConfig: StereoCardMountConfig = StereoCardMountConfig()

    var hasPendingCardMountChanges: Bool {
        guard hasLoadedImages else { return false }
        return makeCardMountConfig() != appliedCardMountConfig
    }

    func applyCardMountConfig() {
        appliedCardMountConfig = makeCardMountConfig()
        renderDisplayPreview()
        if currentMountContext == nil && cachedMountHint == nil && isLoadedFromPreviewCache && cardMountPreset == .autoSampleColor {
            hydrateMountContextForCardMountIfNeeded()
        }
        captureActiveItemSettingsToFolderMap(force: true)
        saveWorkspaceFolderSettings(silent: true)
        statusMessage = "Applied stereoview card mount settings."
    }

    private func hydrateMountContextForCardMountIfNeeded() {
        let needsMaskUpgrade = hasPreservedArch && previewAlignedCardMask == nil
        guard isLoadedFromPreviewCache,
              currentMountContext == nil || needsMaskUpgrade,
              let targetURL = leftURL else { return }
        Task {
            _ = await ensureFullResAlignedSynced()
            guard self.leftURL == targetURL else { return }
            if self.currentMountContext != nil {
                self.renderDisplayPreview()
            }
        }
    }

    var hasOriginalCardMount: Bool {
        if currentMountContext != nil || hasPreservedArch || currentMaskGuideOverride != nil {
            return true
        }
        return isLoadedFromPreviewCache && stereoCardMode != .off && isSingleSBSInput
    }

    /// 補正シートを閉じずに現在の左右マスクを GPU 仕上げして 3クラス教師データ (PNG) のみ書き出す
    func exportTrainingDatasetOnly(
        maskL: [Bool],
        softProbL: [Float],
        maskR: [Bool],
        softProbR: [Float],
        maskW: Int,
        maskH: Int,
        points: [InteractivePromptPoint],
        wasManuallyEdited: Bool,
        overrideArchParams: StereoCardSegmenter.ArchShapeParams? = nil,
        overrideBoxes: (left: InteractivePromptBox, right: InteractivePromptBox)? = nil
    ) async -> Result<StereoCardDatasetExportResult, Error> {
        guard let ctx = currentMountContext else {
            return .failure(StereoCardDatasetExporterError.invalidDimensions)
        }
        let sourceURL = leftURL
        let rootURL = URL(fileURLWithPath: trainingDatasetDirectoryPath, isDirectory: true)
        return await Task.detached(priority: .userInitiated) {
            guard let refined = StereoCardSegmenter.shared.renderFullCardAlphaMasks(
                cardRGB: ctx.cardRGB,
                cardWidth: ctx.cardWidth,
                cardHeight: ctx.cardHeight,
                maskL: maskL,
                softProbL: softProbL,
                maskR: maskR,
                softProbR: softProbR,
                maskW: maskW,
                maskH: maskH,
                skewAngleRad: ctx.skewAngleRad,
                overrideArchParams: overrideArchParams,
                overrideBoxes: overrideBoxes
            ) else {
                return .failure(StereoCardDatasetExporterError.invalidDimensions)
            }
            do {
                let exported = try StereoCardDatasetExporter.export(
                    cardRGB: ctx.cardRGB,
                    width: ctx.cardWidth,
                    height: ctx.cardHeight,
                    fullAlphaL: refined.alphaL,
                    fullAlphaR: refined.alphaR,
                    sourceFileURL: sourceURL,
                    outputRootURL: rootURL,
                    points: points,
                    wasManuallyEdited: wasManuallyEdited
                )
                return .success(exported)
            } catch {
                return .failure(error)
            }
        }.value
    }

    /// 1クリック正負点補正で確定したマスクを GPU 仕上げ・切り出しし、Step 1 の再ワープ＋交差マスクパイプラインへ反映する
    func applyInteractiveMaskCorrection(
        maskL: [Bool],
        softProbL: [Float],
        maskR: [Bool],
        softProbR: [Float],
        maskW: Int,
        maskH: Int,
        points: [InteractivePromptPoint],
        exportTrainingData: Bool,
        overrideArchParams: StereoCardSegmenter.ArchShapeParams? = nil,
        overrideBoxes: (left: InteractivePromptBox, right: InteractivePromptBox)? = nil,
        overrideInsetRatio: Double? = nil,
        overrideSkewAngleDeg: Double? = nil,
        sourceMountContext: StereoCardSegmenter.OriginalCardMountContext? = nil,
        explicitWindowShiftX: Double? = nil,
        explicitIsSwapped: Bool? = nil
    ) async -> Bool {
        guard let ctx = sourceMountContext ?? currentMountContext else { return false }
        let extMode: StereoCardCropper.ExtractionMode = (stereoCardMode == .keepArchBlack) ? .keepArchBlack : .cropInner
        let sourceURL = leftURL
        let rootURL = URL(fileURLWithPath: trainingDatasetDirectoryPath, isDirectory: true)
        let wasEdited = !points.isEmpty || overrideBoxes != nil || overrideArchParams != nil

        let workerTask = Task.detached(priority: .userInitiated) { () -> (InteractiveFinalizedOutput, ([UInt8], Int, Int), ([UInt8], Int, Int), StereoCardDatasetExportResult?)? in
            guard let finalized = StereoCardSegmenter.shared.finalizeInteractiveMasks(
                mountContext: ctx,
                maskL: maskL,
                softProbL: softProbL,
                maskR: maskR,
                softProbR: softProbR,
                maskW: maskW,
                maskH: maskH,
                mode: extMode,
                overrideArchParams: overrideArchParams,
                overrideBoxes: overrideBoxes,
                overrideInsetRatio: overrideInsetRatio
            ) else {
                return nil
            }
            let prevL = StereoImageComposer.downsampleForPreview(finalized.cropResult.leftRGB, width: finalized.cropResult.width, height: finalized.cropResult.height, maxDim: Self.previewMaxDimension)
            let prevR = StereoImageComposer.downsampleForPreview(finalized.cropResult.rightRGB, width: finalized.cropResult.width, height: finalized.cropResult.height, maxDim: Self.previewMaxDimension)

            var exported: StereoCardDatasetExportResult? = nil
            if exportTrainingData {
                exported = try? StereoCardDatasetExporter.export(
                    cardRGB: ctx.cardRGB,
                    width: ctx.cardWidth,
                    height: ctx.cardHeight,
                    fullAlphaL: finalized.fullAlphaL,
                    fullAlphaR: finalized.fullAlphaR,
                    sourceFileURL: sourceURL,
                    outputRootURL: rootURL,
                    points: points,
                    wasManuallyEdited: wasEdited
                )
            }
            return (finalized, prevL, prevR, exported)
        }
        let processed = await workerTask.value

        guard self.leftURL == sourceURL else {
            return false
        }
        guard let (finalized, prevL, prevR, exported) = processed else {
            return false
        }

        let crop = finalized.cropResult
        currentMountContext = finalized.mountContext
        hasPreservedArch = crop.preservedArch
        rawLeftRGB = crop.leftRGB
        rawRightRGB = crop.rightRGB
        alignedLeftRGB = nil
        alignedRightRGB = nil
        alignedCardMask = nil
        previewRawLeftRGB = prevL.0
        previewRawRightRGB = prevR.0
        previewAlignedLeftRGB = nil
        previewAlignedRightRGB = nil
        previewAlignedCardMask = nil
        rectifiedPreviewLeftRGB = nil
        rectifiedPreviewRightRGB = nil
        rectifiedPreviewAlphaL = nil
        rectifiedPreviewAlphaR = nil
        originalTrueStereoAlignedL = nil
        originalTrueStereoAlignedR = nil
        clearDepthSynthesisCache()
        clearColorCorrectionCache()

        imageWidth = crop.width
        imageHeight = crop.height
        croppedWidth = crop.width
        croppedHeight = crop.height
        previewWidth = prevL.1
        previewHeight = prevL.2
        previewCroppedWidth = prevL.1
        previewCroppedHeight = prevL.2
        isAligned = false
        appliedCardMountConfig = makeCardMountConfig()

        if let ovBoxes = overrideBoxes {
            let normSkew = overrideSkewAngleDeg.flatMap { abs($0) >= 0.01 ? $0 : nil }
            currentMaskGuideOverride = FolderMaskGuideOverride(
                boxL: ovBoxes.left,
                boxR: ovBoxes.right,
                topArchRatio: overrideArchParams?.topRyRatio ?? 0.0,
                botRoundRatio: overrideArchParams?.botRyRatio ?? 0.0,
                insetRatio: overrideInsetRatio,
                skewAngleDeg: normSkew
            )
        } else {
            currentMaskGuideOverride = nil
        }
        if autoAlignOnLoad {
            let userDelta = (explicitWindowShiftX ?? windowShiftX) - autoOptimalShiftX
            pendingPreservedUserWindowDelta = userDelta
            pendingRestoredWindowShiftX = nil
            if let sw = explicitIsSwapped {
                isSwapped = sw
                pendingRestoredIsSwapped = sw
            }

            if let exported {
                statusMessage = "Updated mask & saved 3-class PNG: \(exported.maskURL.lastPathComponent)"
            } else {
                statusMessage = "Updated stereoview extraction mask (\(crop.width)×\(crop.height))."
            }
            runAutoAlignment(preserveExistingWindowShift: true)
        } else {
            if let sX = explicitWindowShiftX {
                windowShiftX = sX
                pendingRestoredWindowShiftX = sX
            }
            if let sw = explicitIsSwapped {
                isSwapped = sw
                pendingRestoredIsSwapped = sw
            }
            captureActiveItemSettingsToFolderMap(force: true)
            saveWorkspaceFolderSettings()

            if let exported {
                statusMessage = "Updated mask & saved 3-class PNG: \(exported.maskURL.lastPathComponent)"
            } else {
                statusMessage = "Updated stereoview extraction mask (\(crop.width)×\(crop.height))."
            }
            renderDisplayPreview()
        }
        return true
    }

    var resolvedAutoCardDigest: StereoCardDigestResolver.ResolvedDigest {
        let key = currentFolderItemKey()
        let cache = key.flatMap { archivalLLMMap[$0] }
        let overrideMeta = activeArchivalMetadataOverride ?? key.flatMap { folderSettingsMap[$0]?.archivalMetadataOverride }
        return StereoCardDigestResolver.resolveAuto(
            language: cardDigestLanguage,
            archivalMetadataOverride: overrideMeta,
            archivalLLMCache: cache,
            frontBottomCaption: cardBottomCaption,
            frontLeftMargin: cardLeftMarginText,
            useFilenameAsCaption: cardUseFilenameAsCaption,
            sourceFilename: leftURL?.lastPathComponent ?? ""
        )
    }

    var resolvedCardDigest: StereoCardDigestResolver.ResolvedDigest {
        let key = currentFolderItemKey()
        let cache = key.flatMap { archivalLLMMap[$0] }
        let overrideMeta = activeArchivalMetadataOverride ?? key.flatMap { folderSettingsMap[$0]?.archivalMetadataOverride }
        return StereoCardDigestResolver.resolve(
            language: cardDigestLanguage,
            manualPrimary: cardDigestManualPrimary,
            manualSecondary: cardDigestManualSecondary,
            archivalMetadataOverride: overrideMeta,
            archivalLLMCache: cache,
            frontBottomCaption: cardBottomCaption,
            frontLeftMargin: cardLeftMarginText,
            useFilenameAsCaption: cardUseFilenameAsCaption,
            sourceFilename: leftURL?.lastPathComponent ?? ""
        )
    }

    func resetCardDigestManualEdits() {
        cardDigestManualPrimary = ""
        cardDigestManualSecondary = ""
        appliedCardMountConfig = makeCardMountConfig()
        if hasLoadedImages {
            captureActiveItemSettingsToFolderMap()
            renderDisplayPreview()
        }
    }

    func makeCardMountConfig(filename: String? = nil, preservedArch: Bool? = nil) -> StereoCardMountConfig {
        let effectiveFilename = filename ?? (leftURL?.lastPathComponent ?? "")
        let key = currentFolderItemKey()
        let cache = key.flatMap { archivalLLMMap[$0] }
        let overrideMeta = activeArchivalMetadataOverride ?? key.flatMap { folderSettingsMap[$0]?.archivalMetadataOverride }
        let digest = StereoCardDigestResolver.resolve(
            language: cardDigestLanguage,
            manualPrimary: cardDigestManualPrimary,
            manualSecondary: cardDigestManualSecondary,
            archivalMetadataOverride: overrideMeta,
            archivalLLMCache: cache,
            frontBottomCaption: cardBottomCaption,
            frontLeftMargin: cardLeftMarginText,
            useFilenameAsCaption: cardUseFilenameAsCaption,
            sourceFilename: effectiveFilename
        )
        return StereoCardMountConfig(
            preset: cardMountPreset,
            sizeSpec: cardSizeSpec,
            printCutStyle: cardPrintCutStyle,
            centerGapStyle: cardCenterGapStyle,
            textMode: cardTextMode,
            digestLanguage: cardDigestLanguage,
            digestPrimaryText: digest.primaryLine,
            digestSecondaryText: digest.secondaryLine,
            bottomCaption: cardBottomCaption,
            leftMarginText: cardLeftMarginText,
            rightMarginText: cardRightMarginText,
            useFilenameAsCaption: cardUseFilenameAsCaption,
            sourceFilename: effectiveFilename,
            preservedArchFromAI: preservedArch ?? hasPreservedArch,
            uniformSlotFill: cardUniformSlotFill
        )
    }

    func clearCardMountTexts() {
        ocrGeneration += 1
        isRunningCardOCR = false
        cardDigestManualPrimary = ""
        cardDigestManualSecondary = ""
        cardBottomCaption = ""
        cardLeftMarginText = ""
        cardRightMarginText = ""
    }

    /// プレビューキャッシュから開いた直後（`currentMountContext == nil` かつ `cachedMountHint != nil`）も含め、
    /// 元ステレオカード台紙から OCR 読み取りが可能かどうか
    var hasCardMountForOCR: Bool {
        currentMountContext != nil || (cachedMountHint != nil && leftURL != nil)
    }

    func extractTextsFromOriginalCardMount() {
        let existingCtx = currentMountContext
        let targetURL = leftURL
        guard existingCtx != nil || (cachedMountHint != nil && targetURL != nil) else { return }

        ocrGeneration += 1
        let gen = ocrGeneration
        isRunningCardOCR = true
        statusMessage = "Recognizing text on original stereoview mount (Vision OCR)..."
        let cardMode = stereoCardMode
        let useCoreML = useCoreMLCardSegmentation
        let maskOverride = currentMaskGuideOverride
        let activeDewarp = cardDewarpParams.normalizedForPersistence

        Task {
            var resolvedCtx = existingCtx
            if resolvedCtx == nil, let url = targetURL {
                resolvedCtx = await Task.detached(priority: .userInitiated) {
                    let ingCtx = StereoIngestionContext(leftURL: url, rightURL: nil)
                    let overrides = StereoIngestionOverrides(
                        maskGuideOverride: maskOverride,
                        dewarpParams: activeDewarp
                    )
                    let ingested = StereoviewCardAdapter().tryExtract(
                        context: ingCtx,
                        cardMode: cardMode,
                        useCoreML: useCoreML,
                        overrides: overrides
                    )
                    return ingested?.mountContext ?? ingested?.rawMountContext
                }.value
                guard gen == self.ocrGeneration, self.leftURL == targetURL else { return }
                if let resolvedCtx {
                    self.currentMountContext = resolvedCtx
                }
            }

            guard let ctx = resolvedCtx else {
                guard gen == self.ocrGeneration else { return }
                self.isRunningCardOCR = false
                self.statusMessage = "No readable text detected on card mount."
                return
            }

            let recognized = await StereoCardMountRenderer.recognizeTextsFromOriginalMount(ctx: ctx)
            guard gen == self.ocrGeneration else { return }
            isRunningCardOCR = false
            cardBottomCaption = recognized.bottomCaption
            cardLeftMarginText = recognized.leftMargin
            cardRightMarginText = recognized.rightMargin
            let foundCount = [recognized.bottomCaption, recognized.leftMargin, recognized.rightMargin].filter { !$0.isEmpty }.count
            statusMessage = foundCount > 0
                ? "OCR extracted \(foundCount) text zone(s) from card mount."
                : "No readable text detected on card mount."

            // 初期検証レコードの OCR キャッシュおよび検索索引も最新結果へ同期する
            if let key = currentFolderItemKey(), var ver = initialVerificationsMap[key] {
                ver.ocrBottomCaption = recognized.bottomCaption
                ver.ocrTopCenter = ""
                ver.ocrLeftMargin = recognized.leftMargin
                ver.ocrRightMargin = recognized.rightMargin
                initialVerificationsMap[key] = ver
                if let folder = currentFolderRootURL() {
                    saveWorkspaceFolderItem(relKey: key, in: folder, silent: true)
                }
            }
            syncBrowserOCRSearchIndex()
            appliedCardMountConfig = makeCardMountConfig()
            renderDisplayPreview()
            if foundCount > 0 && ViewStereoSettings.shared.llmAutoExtractOnOCR {
                runArchivalLLMExtraction(forceRefresh: false)
            }
        }
    }

    /// 自動処理基本レシピの設定一式
    struct StereoRecipeConfig: Equatable, Sendable {
        var stereoCardMode: StereoCardMode = .cropInner
        var useCoreMLCardSegmentation: Bool = true
        var frameStyle: StereoFrameStyle = .off
        var autoAlignOnLoad: Bool = true
        var autoColorMode: StereoAutoColorMode = .symmetric
        var keepOriginalAspectRatio: Bool = false
        var usePersonMotionMask: Bool = true
        var useAttentionSaliency: Bool = true
        var removeUnilateralNoise: Bool = true
    }

    // 位置合わせ・基本設定（手動適用 & 永続化）
    @Published var autoAlignOnLoad: Bool = true {
        didSet { UserDefaults.standard.set(autoAlignOnLoad, forKey: "VS.autoAlignOnLoad") }
    }
    @Published var autoColorMode: StereoAutoColorMode = .symmetric {
        didSet { UserDefaults.standard.set(autoColorMode.rawValue, forKey: "VS.autoColorMode") }
    }
    @Published var autoColorStrength: Double = 1.0 {
        didSet {
            let clamped = min(max(autoColorStrength, 0.0), 1.0)
            if abs(clamped - autoColorStrength) > 1e-9 {
                autoColorStrength = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: "VS.autoColorStrength")
        }
    }
    /// 実写ステレオ視差量調整倍率（0.50...1.50、既定 1.00 = 完全バイパスでオリジナル無劣化）
    @Published var stereoBaselineScale: Double = 1.0 {
        didSet {
            let clamped = min(max(stereoBaselineScale, 0.50), 1.50)
            if abs(clamped - stereoBaselineScale) > 1e-9 {
                stereoBaselineScale = clamped
            }
        }
    }
    /// アイテム個別のカラーマッチング方式オーバーライド（未設定時は設定ウィンドウ「全般」タブの既定に従う）
    var itemAutoColorEngineOverride: StereoAutoColorEngine? = nil
    var effectiveAutoColorEngine: StereoAutoColorEngine {
        itemAutoColorEngineOverride ?? ViewStereoSettings.shared.defaultAutoColorEngine
    }
    @Published var keepOriginalAspectRatio: Bool = false {
        didSet { UserDefaults.standard.set(keepOriginalAspectRatio, forKey: "VS.keepOriginalAspectRatio") }
    }
    @Published var usePersonMotionMask: Bool = true {
        didSet { UserDefaults.standard.set(usePersonMotionMask, forKey: "VS.usePersonMotionMask") }
    }
    @Published var useAttentionSaliency: Bool = true {
        didSet { UserDefaults.standard.set(useAttentionSaliency, forKey: "VS.useAttentionSaliency") }
    }
    @Published var removeUnilateralNoise: Bool = true {
        didSet {
            UserDefaults.standard.set(removeUnilateralNoise, forKey: "VS.removeUnilateralNoise")
        }
    }
    /// Stereo 復元プリセット（`workspaceDefaultPipelineMode` / `lastSelectedRestoreTaskPreset` と同期）
    var restoreTaskType: StereoRestoreTaskType {
        get { workspaceDefaultPipelineMode.restoreTaskPreset }
        set {
            lastSelectedRestoreTaskPreset = newValue
            StudioModePersistence.saveRestoreTaskPreset(newValue)
            workspaceDefaultPipelineMode = .stereoRestore(taskPreset: newValue)
        }
    }
    @Published var stereoCardMode: StereoCardMode = .cropInner {
        didSet {
            UserDefaults.standard.set(stereoCardMode.rawValue, forKey: "VS.stereoCardMode")
        }
    }
    @Published var useCoreMLCardSegmentation: Bool = true {
        didSet {
            UserDefaults.standard.set(useCoreMLCardSegmentation, forKey: "VS.useCoreMLCardSegmentation")
        }
    }
    @Published var latestCardSegReport: SegV3GateReport? = nil
    @Published var frameStyle: StereoFrameStyle = .off {
        didSet {
            UserDefaults.standard.set(frameStyle.rawValue, forKey: "VS.frameStyle")
        }
    }

    /// 作業タイプに応じた最適な基本設定を適用する
    @discardableResult
    func applyRestoreTaskType(_ type: StereoRestoreTaskType) -> Bool {
        restoreTaskType = type
        switch type {
        case .stereoCard:
            inputInterpretation = .forceStereo
            if stereoCardMode == .off {
                stereoCardMode = .keepArchBlack
            }
            useCoreMLCardSegmentation = true
            autoAlignOnLoad = true
            usePersonMotionMask = false
        case .stereoPhoto:
            inputInterpretation = .forceStereo
            stereoCardMode = .off
            autoAlignOnLoad = true
            usePersonMotionMask = false
            keepOriginalAspectRatio = true
        case .chaCha:
            inputInterpretation = .forceStereo
            stereoCardMode = .off
            autoAlignOnLoad = true
            usePersonMotionMask = true
            useAttentionSaliency = true
        }
        return true
    }

    @Published private(set) var appliedRecipeConfig: StereoRecipeConfig = StereoRecipeConfig()

    var currentRecipeConfig: StereoRecipeConfig {
        StereoRecipeConfig(
            stereoCardMode: stereoCardMode,
            useCoreMLCardSegmentation: useCoreMLCardSegmentation,
            frameStyle: frameStyle,
            autoAlignOnLoad: autoAlignOnLoad,
            autoColorMode: autoColorMode,
            keepOriginalAspectRatio: keepOriginalAspectRatio,
            usePersonMotionMask: usePersonMotionMask,
            useAttentionSaliency: useAttentionSaliency,
            removeUnilateralNoise: removeUnilateralNoise
        )
    }

    var hasPendingRecipeChanges: Bool {
        guard hasLoadedImages else { return false }
        return currentRecipeConfig != appliedRecipeConfig
    }

    private func restoreBasicRecipeConfig(_ config: StereoRecipeConfig) {
        stereoCardMode = config.stereoCardMode
        useCoreMLCardSegmentation = config.useCoreMLCardSegmentation
        frameStyle = config.frameStyle
        autoAlignOnLoad = config.autoAlignOnLoad
        autoColorMode = config.autoColorMode
        keepOriginalAspectRatio = config.keepOriginalAspectRatio
        usePersonMotionMask = config.usePersonMotionMask
        useAttentionSaliency = config.useAttentionSaliency
        removeUnilateralNoise = config.removeUnilateralNoise
    }

    func applyRecipeAndRealign() {
        guard hasLoadedImages, !isProcessing else { return }
        let prev = appliedRecipeConfig
        let next = currentRecipeConfig
        appliedRecipeConfig = next

        // 先にプレビューキャッシュ無効化と現在設定の確定を行い、非同期リロードとの競合・旧設定巻き戻しを防ぐ
        applyRecipeAndRealignInvalidateCache()
        captureActiveItemSettingsToFolderMap(force: true)
        saveWorkspaceFolderSettings(silent: true)

        let cardModeMismatchWithLoadedState =
            (next.stereoCardMode == .keepArchBlack && !hasPreservedArch && currentMountContext != nil) ||
            (next.stereoCardMode == .cropInner && hasPreservedArch)

        if isSingleSBSInput && (prev.stereoCardMode != next.stereoCardMode || prev.useCoreMLCardSegmentation != next.useCoreMLCardSegmentation || cardModeMismatchWithLoadedState) {
            reloadCurrentSBSIfNeeded()
        } else if prev.frameStyle != next.frameStyle && prev.autoAlignOnLoad == next.autoAlignOnLoad && prev.keepOriginalAspectRatio == next.keepOriginalAspectRatio && prev.usePersonMotionMask == next.usePersonMotionMask && prev.autoColorMode == next.autoColorMode && prev.removeUnilateralNoise == next.removeUnilateralNoise {
            renderDisplayPreview()
        } else {
            runAutoAlignment()
        }
        statusMessage = "Applied basic recipe & realigned stereo pair."
    }

    @Published private(set) var isLoadedFromPreviewCache: Bool = false

    func currentPreviewCacheRecipeSignature() -> String {
        StereoPreviewCache.makeRecipeSignature(
            cardModeRaw: stereoCardMode.rawValue,
            useCoreML: useCoreMLCardSegmentation,
            colorModeRaw: autoColorMode.rawValue,
            colorEngineRaw: effectiveAutoColorEngine.rawValue,
            colorStrength: autoColorStrength,
            keepAR: keepOriginalAspectRatio,
            useMask: usePersonMotionMask,
            useSaliency: useAttentionSaliency,
            removeNoise: effectiveRemoveUnilateralNoise,
            reconstructionKey: stereoReconstructionMode.storageKey,
            maskGuideOverride: currentMaskGuideOverride,
            cardDewarpParams: cardDewarpParams.normalizedForPersistence,
            baselineScale: stereoReconstructionMode.isDepthSynthesized ? 1.0 : stereoBaselineScale,
            crossEyeOptions: effectiveCrossEyePatchOptions(ignorePreviewToggle: true)
        )
    }

    private func applyRecipeAndRealignInvalidateCache() {
        invalidatePreviewCacheForCurrentItem()
    }

    private func invalidatePreviewCacheForCurrentItem() {
        guard let root = workspaceRootFolder,
              let url = leftURL,
              let key = WorkspaceFolderSettingsStore.relativeKey(for: url, in: root) else {
            return
        }
        StereoPreviewCache.invalidate(folderURL: root, relKey: key)
    }

    /// 選択中（またはフォルダ全体）の未キャッシュ画像に対してプレビューキャッシュを一括生成する
    func cancelPreviewCacheBuild() {
        activeInitialVerificationRunID = nil
        initialVerificationTask?.cancel()
        initialVerificationTask = nil
        isRunningInitialVerification = false
        isBlockingInitialVerification = false
        initialVerificationProgressText = ""
        initialVerificationCurrentFile = ""
        statusMessage = String(localized: "Preview cache build cancelled.")
    }

    func buildPreviewCacheForWorkspace(forceRebuild: Bool = false) {
        guard !isBatchRunning, !isProcessing, !isRunningInitialVerification,
              let root = workspaceRootFolder?.standardizedFileURL else {
            return
        }
        let items = browserStore.allFlattenedItems()
        let imageItems = items
        guard !imageItems.isEmpty else { return }

        isRunningInitialVerification = true
        isBlockingInitialVerification = false
        initialVerificationCompletedCount = 0
        initialVerificationTotalCount = imageItems.count
        initialVerificationCurrentFile = ""
        initialVerificationProgressText = forceRebuild
            ? String(localized: "Rebuilding preview cache...")
            : String(localized: "Generating preview cache...")

        let cardMode = stereoCardMode
        let useCoreML = useCoreMLCardSegmentation
        let interp: StereoInputInterpretation = workspaceDefaultInputInterpretation
        let useMask = usePersonMotionMask
        let useSaliency = useAttentionSaliency
        let keepAR = keepOriginalAspectRatio
        let colorMode = autoColorMode
        let defaultColorEngine = effectiveAutoColorEngine
        let defaultColorStrength = autoColorStrength
        let releaseAfterBuild = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
        let removeNoise = effectiveRemoveUnilateralNoise
        let reconKey = stereoReconstructionMode.storageKey
        let renderer = metalRenderer
        let settingsSnapshot = folderSettingsMap

        let runID = UUID()
        activeInitialVerificationRunID = runID
        initialVerificationTask = Task { [weak self] in
            guard let self else { return }
            var generatedCount = 0
            var skippedCount = 0

            for (idx, item) in imageItems.enumerated() {
                if Task.isCancelled || self.activeInitialVerificationRunID != runID || self.workspaceRootFolder?.standardizedFileURL != root { break }
                self.initialVerificationCurrentFile = item.displayLabel
                self.initialVerificationCompletedCount = idx
                self.initialVerificationProgressText = String(
                    format: String(localized: "Preview Cache: %lld / %lld (%@)"),
                    idx + 1, imageItems.count, item.displayLabel
                )

                guard let relKey = WorkspaceFolderSettingsStore.relativeKey(for: item.leftURL, in: root) else {
                    continue
                }
                let itemSetting = settingsSnapshot[relKey]
                let itemColorEngine = itemSetting?.autoColorEngineRaw.flatMap { StereoAutoColorEngine(rawValue: $0) } ?? defaultColorEngine
                let itemColorStrength = itemSetting?.autoColorStrength ?? defaultColorStrength
                let itemBaselineScale = itemSetting?.resolvedStereoBaselineScale ?? 1.0
                let expectedSig = StereoPreviewCache.makeRecipeSignature(
                    cardModeRaw: cardMode.rawValue,
                    useCoreML: useCoreML,
                    colorModeRaw: colorMode.rawValue,
                    colorEngineRaw: itemColorEngine.rawValue,
                    colorStrength: itemColorStrength,
                    keepAR: keepAR,
                    useMask: useMask,
                    useSaliency: useSaliency,
                    removeNoise: removeNoise,
                    reconstructionKey: reconKey,
                    maskGuideOverride: itemSetting?.maskGuideOverride,
                    cardDewarpParams: itemSetting?.cardDewarpParams,
                    baselineScale: itemBaselineScale,
                    crossEyeOptions: itemSetting?.resolvedCrossEyePatchOptions
                )
                if !forceRebuild,
                   let cached = StereoPreviewCache.load(folderURL: root, relKey: relKey),
                   cached.metadata.matches(
                       expectedSignature: expectedSig,
                       expectedWindowShiftX: itemSetting?.windowShiftX,
                       expectedIsSwapped: itemSetting?.isSwapped
                   ) {
                    skippedCount += 1
                    continue
                }

                let maskOverride = itemSetting?.maskGuideOverride
                let itemDewarp = itemSetting?.cardDewarpParams
                let saved = await Task.detached(priority: .utility) { () -> Bool in
                    guard let loaded = StereoBatchProcessor.loadBatchPair(
                        item: item,
                        cardMode: cardMode,
                        useCoreML: useCoreML,
                        interpretation: interp,
                        maskGuideOverride: maskOverride,
                        dewarpParams: itemDewarp
                    ), !loaded.is2DPhoto else {
                        return false
                    }
                    let res = StereoAlignmentEngine.executeAlignmentPipeline(
                        lRGB: loaded.left,
                        rRGB: loaded.right,
                        width: loaded.width,
                        height: loaded.height,
                        useMask: useMask,
                        useSaliency: useSaliency,
                        keepAR: keepAR,
                        colorMode: colorMode,
                        colorEngine: itemColorEngine,
                        colorStrength: itemColorStrength,
                        baselineScale: itemBaselineScale,
                        releaseRAFTAfterInference: false,
                        removeNoise: removeNoise,
                        preserveArch: loaded.preservedArch,
                        isCardSource: loaded.preservedArch || (loaded.mountContext != nil),
                        mountContext: loaded.mountContext,
                        renderer: renderer,
                        explicitShiftX: itemSetting?.windowShiftX
                    )
                    guard case .success(let out) = res else { return false }
                    let shiftX = itemSetting?.windowShiftX ?? out.windowDecision.optimalShiftX
                    let swapped = itemSetting?.isSwapped ?? (out.isPseudoscopicSuspected && ViewStereoSettings.shared.autoSwapPseudoscopic)
                    var meta = StereoPreviewCache.Metadata(
                        width: out.prevCW,
                        height: out.prevCH,
                        windowShiftX: shiftX,
                        isSwapped: swapped,
                        preservedArch: loaded.preservedArch,
                        verticalRMSE: out.rectRes.verticalRMSEPixels,
                        disparityRangePercent: out.dispRangePct,
                        nearParallaxPercent: out.nearPct,
                        farParallaxPercent: out.farPct,
                        hasWindowViolationRisk: out.windowDecision.hasWindowViolationRisk,
                        savedAt: Date(),
                        recipeSignature: expectedSig
                    )
                    meta.applyMountContext(loaded.mountContext)
                    StereoPreviewCache.save(
                        folderURL: root,
                        relKey: relKey,
                        leftRGB: out.prevWarpedL,
                        rightRGB: out.prevWarpedR,
                        cardMask: out.prevWarpedCardMask,
                        metadata: meta
                    )
                    return true
                }.value

                if saved { generatedCount += 1 }
            }

            if releaseAfterBuild {
                ViewStereoDepthSynthesizer.shared.releaseCachedModels()
            }

            await MainActor.run {
                guard self.activeInitialVerificationRunID == runID else { return }
                self.activeInitialVerificationRunID = nil
                self.initialVerificationTask = nil
                self.isRunningInitialVerification = false
                self.isBlockingInitialVerification = false
                self.initialVerificationCompletedCount = imageItems.count
                self.initialVerificationProgressText = ""
                self.initialVerificationCurrentFile = ""
                self.statusMessage = String(
                    format: String(localized: "Preview cache complete: %lld generated, %lld skipped."),
                    generatedCount, skippedCount
                )
            }
        }
    }

    // 19世紀古写真・退色＆階調復元設定（画像ごとにリセットされる非破壊ポストプロセス）
    @Published var isRestorationEnabled: Bool = true {
        didSet {
            if oldValue != isRestorationEnabled && !isApplyingRestorationBatch {
                applyUnilateralNoiseToggle()
                renderDisplayPreview()
            }
        }
    }
    var effectiveRemoveUnilateralNoise: Bool {
        isRestorationEnabled && removeUnilateralNoise
    }
    var workspaceDefaultRemoveUnilateralNoise: Bool {
        isRestorationEnabled && removeUnilateralNoise
    }
    @Published var removeRedStamp: Bool = false {
        didSet {
            UserDefaults.standard.set(removeRedStamp, forKey: "VS.removeRedStamp")
            if oldValue != removeRedStamp && !isApplyingRestorationBatch {
                renderDisplayPreview()
            }
        }
    }
    func effectiveRemoveRedStamp(ignorePreviewToggle: Bool = false) -> Bool {
        if !isRestorationEnabled || (!ignorePreviewToggle && isShowingBeforeRestoration) {
            return false
        }
        return removeRedStamp
    }

    // Cross-Eye Patching（片側破損の相互補完）
    @Published var maskEditorInitialToolMode: MaskEditorToolMode = .adjustGuides
    @Published var crossEyePatchEnabled: Bool = false
    @Published var crossEyePatchTargetEye: StereoCrossEyeTargetEye = .auto {
        didSet {
            if oldValue != crossEyePatchTargetEye && !isApplyingRestorationBatch {
                if showCrossEyeCandidateOverlay || crossEyePatchEnabled {
                    renderDisplayPreview()
                }
            }
        }
    }
    @Published var crossEyePatchStrokes: [StereoCrossEyeStroke] = []
    @Published var showCrossEyeCandidateOverlay: Bool = false {
        didSet {
            if oldValue != showCrossEyeCandidateOverlay && !isApplyingRestorationBatch {
                if showCrossEyeCandidateOverlay {
                    if stereoReconstructionMode.isDepthSynthesized {
                        crossEyeCandidateStatusText = String(localized: "Requires stereo pair")
                    } else if cachedRAFTFlow == nil || isLoadedFromPreviewCache {
                        triggerOnDemandRAFTFlowForCrossEye()
                    } else {
                        renderDisplayPreview()
                    }
                } else {
                    crossEyeFlowTask?.cancel()
                    isAnalyzingCrossEyeFlow = false
                    crossEyeCandidateStatusText = ""
                    renderDisplayPreview()
                }
            }
        }
    }
    @Published private(set) var isAnalyzingCrossEyeFlow: Bool = false
    @Published private(set) var crossEyeCandidateStatusText: String = ""
    private var crossEyeFlowTask: Task<Void, Never>? = nil

    func effectiveCrossEyePatchOptions(ignorePreviewToggle: Bool = false) -> StereoCrossEyePatchOptions {
        if !isRestorationEnabled || (!ignorePreviewToggle && isShowingBeforeRestoration) {
            return StereoCrossEyePatchOptions(isEnabled: false, targetEye: crossEyePatchTargetEye, manualStrokes: crossEyePatchStrokes)
        }
        return StereoCrossEyePatchOptions(
            isEnabled: crossEyePatchEnabled,
            targetEye: crossEyePatchTargetEye,
            manualStrokes: crossEyePatchStrokes
        )
    }

    private func updateCrossEyeCandidateStatus(leftCount: Int, rightCount: Int) {
        guard showCrossEyeCandidateOverlay else { return }
        if leftCount == 0 && rightCount == 0 {
            crossEyeCandidateStatusText = String(localized: "No candidates found (0 px)")
        } else {
            let fmt = String(localized: "Candidates: L %d px / R %d px")
            crossEyeCandidateStatusText = String(format: fmt, leftCount, rightCount)
        }
    }

    private func triggerOnDemandRAFTFlowForCrossEye() {
        crossEyeFlowTask?.cancel()
        let snapshotURL = leftURL
        let releaseRAFT = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
        isAnalyzingCrossEyeFlow = true
        crossEyeCandidateStatusText = String(localized: "Analyzing flow...")
        crossEyeFlowTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isAnalyzingCrossEyeFlow = false }
            if self.isLoadedFromPreviewCache {
                _ = await self.ensureFullResAlignedSynced()
            }
            guard !Task.isCancelled, self.leftURL == snapshotURL else { return }
            if self.cachedRAFTFlow == nil {
                _ = await self.resolveOrEstimateRAFTFlowForCurrentAlignedPair(releaseAfterInference: releaseRAFT)
            }
            guard !Task.isCancelled, self.leftURL == snapshotURL else { return }
            if self.cachedRAFTFlow == nil {
                self.crossEyeCandidateStatusText = String(localized: "Flow unavailable")
            } else if !self.showCrossEyeCandidateOverlay {
                if !self.crossEyePatchStrokes.isEmpty {
                    let fmt = String(localized: "Manual brush strokes: %d")
                    self.crossEyeCandidateStatusText = String(format: fmt, self.crossEyePatchStrokes.count)
                } else {
                    self.crossEyeCandidateStatusText = ""
                }
            }
            self.renderDisplayPreview()
        }
    }

    /// Cross-Eye Patching の手動ブラシ編集シートを開く
    func openCrossEyeBrushEditor() {
        guard hasLoadedImages, !isProcessing else { return }
        maskEditorInitialToolMode = .crossEyeBrush
        isShowingMaskEditor = true
    }

    /// 手動ブラシストロークを確定して Cross-Eye Patching に適用・永続化・キャッシュ無効化
    func commitCrossEyeManualStrokes(_ strokes: [StereoCrossEyeStroke]) {
        guard hasLoadedImages else { return }
        pushRecipeUndoSnapshot(actionName: String(localized: "Apply Cross-Eye Brush"))
        crossEyePatchStrokes = strokes
        if !strokes.isEmpty {
            isRestorationEnabled = true
            crossEyePatchEnabled = true
            showCrossEyeCandidateOverlay = false
            let fmt = String(localized: "Manual brush strokes: %d")
            crossEyeCandidateStatusText = String(format: fmt, strokes.count)
        } else {
            crossEyeCandidateStatusText = ""
        }
        captureActiveItemSettingsToFolderMap(force: true)
        saveWorkspaceFolderSettings(silent: true)
        invalidatePreviewCacheForCurrentItem()
        if crossEyePatchEnabled && (cachedRAFTFlow == nil || isLoadedFromPreviewCache) && !stereoReconstructionMode.isDepthSynthesized {
            triggerOnDemandRAFTFlowForCrossEye()
        } else {
            renderDisplayPreview()
        }
    }

    /// Cross-Eye Patching を適用（RAFT フロー未キャッシュ時は世代ガード付きでオンデマンド推論）
    func applyCrossEyePatching() {
        guard hasLoadedImages, !isProcessing else { return }
        pushRecipeUndoSnapshot(actionName: String(localized: "Apply Cross-Eye Patching"))
        isRestorationEnabled = true
        crossEyePatchEnabled = true
        showCrossEyeCandidateOverlay = false
        captureActiveItemSettingsToFolderMap(force: true)
        saveWorkspaceFolderSettings(silent: true)
        invalidatePreviewCacheForCurrentItem()
        if cachedRAFTFlow == nil && !stereoReconstructionMode.isDepthSynthesized {
            triggerOnDemandRAFTFlowForCrossEye()
        } else {
            renderDisplayPreview()
        }
    }

    /// Cross-Eye Patching 設定をリセット
    func resetCrossEyePatching() {
        crossEyeFlowTask?.cancel()
        guard crossEyePatchEnabled || showCrossEyeCandidateOverlay || crossEyePatchTargetEye != .auto || !crossEyePatchStrokes.isEmpty else {
            return
        }
        pushRecipeUndoSnapshot(actionName: String(localized: "Reset Cross-Eye Patching"))
        isApplyingRestorationBatch = true
        crossEyePatchEnabled = false
        crossEyePatchTargetEye = .auto
        crossEyePatchStrokes = []
        showCrossEyeCandidateOverlay = false
        isAnalyzingCrossEyeFlow = false
        crossEyeCandidateStatusText = ""
        isApplyingRestorationBatch = false
        captureActiveItemSettingsToFolderMap(force: true)
        saveWorkspaceFolderSettings(silent: true)
        invalidatePreviewCacheForCurrentItem()
        renderDisplayPreview()
    }
    private var isApplyingRestorationBatch: Bool = false
    @Published var restorationPrintTone: VintagePrintTone = .original
    @Published var restorationAutoLevel: Double = 0.0
    @Published var restorationLocalContrast: Double = 0.0
    @Published var restorationDeblurStrength: Double = 0.0
    @Published var restorationTextureProtection: Double = 60.0
    nonisolated static let defaultRestorationColorStrength: Double = 70.0
    nonisolated static let defaultColorizationOptions = StereoColorizationOptions(
        mode: .off,
        colorStrength: defaultRestorationColorStrength / 100.0,
        paperWarmth: 0.30
    )

    @Published var restorationColorizationMode: StereoColorizationMode = .off
    @Published var restorationColorStrength: Double = defaultRestorationColorStrength
    @Published var restorationPaperWarmth: Double = 30.0

    @Published private(set) var appliedRestorationOptions: VintageRestorationOptions = VintageRestorationOptions()
    @Published private(set) var appliedDetailOptions: StereoDetailRestorationOptions = StereoDetailRestorationOptions(deblurStrength: 0.0, textureProtection: 0.60)
    @Published private(set) var appliedColorizationOptions: StereoColorizationOptions = defaultColorizationOptions

    @Published var isShowingBeforeRestoration: Bool = false {
        didSet {
            if oldValue != isShowingBeforeRestoration && !isApplyingRestorationBatch {
                renderDisplayPreview()
            }
        }
    }

    var isCoreMLDeblurAvailable: Bool {
        StereoVintageRestorationEngine.isCoreMLDeblurAvailable
    }

    var isCoreMLColorizerAvailable: Bool {
        StereoVintageRestorationEngine.isCoreMLColorizerAvailable
    }

    var hasActiveColorization: Bool {
        !appliedColorizationOptions.isIdentity
    }

    var hasActiveVintageRestoration: Bool {
        let restorationActive = isRestorationEnabled && (
            !appliedRestorationOptions.isIdentity
            || !appliedDetailOptions.isIdentity
            || removeRedStamp
            || crossEyePatchEnabled
            || removeUnilateralNoise
        )
        return restorationActive || hasActiveColorization
    }

    private func buildPendingVintageRestorationOptions() -> VintageRestorationOptions {
        VintageRestorationOptions(
            autoLevelStrength: min(1.0, max(0.0, restorationAutoLevel / 100.0)),
            localContrastStrength: min(1.0, max(0.0, restorationLocalContrast / 100.0)),
            printTone: restorationPrintTone
        )
    }

    private func buildPendingDetailRestorationOptions() -> StereoDetailRestorationOptions {
        StereoDetailRestorationOptions(
            deblurStrength: min(1.0, max(0.0, restorationDeblurStrength / 100.0)),
            textureProtection: min(1.0, max(0.0, restorationTextureProtection / 100.0))
        )
    }

    private func buildPendingColorizationOptions() -> StereoColorizationOptions {
        StereoColorizationOptions(
            mode: restorationColorizationMode,
            colorStrength: min(1.0, max(0.0, restorationColorStrength / 100.0)),
            paperWarmth: min(1.0, max(0.0, restorationPaperWarmth / 100.0))
        )
    }

    var hasPendingRestorationChanges: Bool {
        guard hasLoadedImages else { return false }
        let pendingRest = buildPendingVintageRestorationOptions()
        let pendingDetail = buildPendingDetailRestorationOptions()
        return abs(pendingRest.autoLevelStrength - appliedRestorationOptions.autoLevelStrength) > 0.001
            || abs(pendingRest.localContrastStrength - appliedRestorationOptions.localContrastStrength) > 0.001
            || pendingRest.printTone != appliedRestorationOptions.printTone
            || abs(pendingDetail.deblurStrength - appliedDetailOptions.deblurStrength) > 0.001
            || abs(pendingDetail.textureProtection - appliedDetailOptions.textureProtection) > 0.001
    }

    var hasPendingColorizationChanges: Bool {
        guard hasLoadedImages else { return false }
        let pending = buildPendingColorizationOptions()
        return pending.mode != appliedColorizationOptions.mode
            || abs(pending.colorStrength - appliedColorizationOptions.colorStrength) > 0.001
            || abs(pending.paperWarmth - appliedColorizationOptions.paperWarmth) > 0.001
    }

    func makeVintageRestorationOptions(ignorePreviewToggle: Bool = false) -> VintageRestorationOptions {
        if !isRestorationEnabled || (!ignorePreviewToggle && isShowingBeforeRestoration) {
            return VintageRestorationOptions()
        }
        return appliedRestorationOptions
    }

    func makeDetailRestorationOptions(ignorePreviewToggle: Bool = false) -> StereoDetailRestorationOptions {
        if !isRestorationEnabled || (!ignorePreviewToggle && isShowingBeforeRestoration) {
            return StereoDetailRestorationOptions(deblurStrength: 0.0, textureProtection: appliedDetailOptions.textureProtection)
        }
        return appliedDetailOptions
    }

    func makeColorizationOptions(ignorePreviewToggle: Bool = false) -> StereoColorizationOptions {
        if !ignorePreviewToggle && isShowingBeforeRestoration {
            return StereoColorizationOptions()
        }
        return appliedColorizationOptions
    }

    func applyVintageRestoration() {
        isApplyingRestorationBatch = true
        isRestorationEnabled = true
        isShowingBeforeRestoration = false
        appliedRestorationOptions = buildPendingVintageRestorationOptions()
        appliedDetailOptions = buildPendingDetailRestorationOptions()
        isApplyingRestorationBatch = false
        applyUnilateralNoiseToggle()
        captureActiveItemSettingsToFolderMap(force: true)
        saveWorkspaceFolderSettings(silent: true)
        statusMessage = "Applied vintage restoration."
        renderDisplayPreview()
    }

    func applyColorization() {
        isApplyingRestorationBatch = true
        isShowingBeforeRestoration = false
        if restorationColorizationMode == .off && !hasActiveColorization {
            restorationColorizationMode = .handTinted1890s
        }
        appliedColorizationOptions = buildPendingColorizationOptions()
        isApplyingRestorationBatch = false
        captureActiveItemSettingsToFolderMap(force: true)
        saveWorkspaceFolderSettings(silent: true)
        statusMessage = restorationColorizationMode == .off ? "Cleared colorization." : "Applied colorization."
        renderDisplayPreview()
    }

    func applyVintage19thCenturyPreset() {
        isApplyingRestorationBatch = true
        restorationPrintTone = .albumenSepia
        restorationAutoLevel = 80.0
        restorationLocalContrast = 45.0
        restorationDeblurStrength = 35.0
        restorationTextureProtection = 65.0
        isApplyingRestorationBatch = false
        statusMessage = "Loaded 1860s Albumen preset. Click Apply Restoration to run."
    }

    func apply1890sHandTintedPreset() {
        isApplyingRestorationBatch = true
        restorationPrintTone = .original
        restorationAutoLevel = 70.0
        restorationLocalContrast = 35.0
        restorationDeblurStrength = 25.0
        restorationTextureProtection = 65.0
        restorationColorizationMode = .handTinted1890s
        restorationColorStrength = Self.defaultRestorationColorStrength
        restorationPaperWarmth = 30.0
        isApplyingRestorationBatch = false
        statusMessage = "Loaded 1890s Hand-Tinted preset."
    }

    func resetVintageRestoration(renderPreview: Bool = true) {
        isApplyingRestorationBatch = true
        isShowingBeforeRestoration = false
        restorationPrintTone = .original
        restorationAutoLevel = 0.0
        restorationLocalContrast = 0.0
        restorationDeblurStrength = 0.0
        restorationTextureProtection = 60.0
        appliedRestorationOptions = VintageRestorationOptions()
        appliedDetailOptions = StereoDetailRestorationOptions(deblurStrength: 0.0, textureProtection: 0.60)
        isApplyingRestorationBatch = false
        if renderPreview {
            statusMessage = "Reset vintage restoration settings."
            renderDisplayPreview()
        }
    }

    func resetColorization(renderPreview: Bool = true) {
        isApplyingRestorationBatch = true
        restorationColorizationMode = .off
        restorationColorStrength = Self.defaultRestorationColorStrength
        restorationPaperWarmth = 30.0
        appliedColorizationOptions = Self.defaultColorizationOptions
        isApplyingRestorationBatch = false
        if renderPreview {
            statusMessage = "Reset colorization settings."
            renderDisplayPreview()
        }
    }

    /// アプリ起動時の初期状態（ランディング画面）へリセットする
    func resetToInitialState() {
        guard !isProcessing && !isBatchRunning else { return }
        clearRecipeUndoHistory()
        if surfaceMode != .library {
            surfaceMode = .library
        }
        isShowingFileBrowser = false
        isShowingInspector = false
        previewRenderGeneration += 1

        rawLeftRGB = nil
        rawRightRGB = nil
        alignedLeftRGB = nil
        alignedRightRGB = nil
        alignedCardMask = nil
        previewRawLeftRGB = nil
        previewRawRightRGB = nil
        previewAlignedLeftRGB = nil
        previewAlignedRightRGB = nil
        previewAlignedCardMask = nil
        rectifiedPreviewLeftRGB = nil
        rectifiedPreviewRightRGB = nil
        rectifiedPreviewAlphaL = nil
        rectifiedPreviewAlphaR = nil
        clearColorCorrectionCache()
        itemAutoColorEngineOverride = nil

        leftURL = nil
        rightURL = nil
        workspaceActiveItemID = nil
        batchInputFolder = nil
        batchOutputFolder = nil
        browserStore.clearFolder()
        hasWorkspaceFolder = false
        isSingleSBSInput = false
        hasPreservedArch = false
        currentMountContext = nil
        cachedMountHint = nil
        currentItemBaselineSettings = nil
        currentMaskGuideOverride = nil
        cardDewarpParams = CardDewarpParams()
        print("[DewarpPersist] reset(reason=resetToInitialState)")
        pendingRestoredWindowShiftX = nil
        pendingRestoredIsSwapped = nil
        pendingRestoredMaskGuideOverride = nil
        pendingPreservedUserWindowDelta = nil
        clearCardMountTexts()
        isRunningCardOCR = false
        activeArchivalMetadataOverride = nil
        activeArchivalTranslationJa = ""
        archivalLLMWarningMessage = nil
        archivalTranslationScriptWarnings = []

        imageWidth = 0
        imageHeight = 0
        croppedWidth = 0
        croppedHeight = 0
        previewWidth = 0
        previewHeight = 0
        previewCroppedWidth = 0
        previewCroppedHeight = 0
        rectifiedPreviewWidth = 0
        rectifiedPreviewHeight = 0

        isAligned = false
        processingTimeMs = 0.0
        verticalRMSE = 0.0
        matchCount = 0
        inlierCount = 0
        lastMatches = []
        lastRectResult = nil
        lastCommonPolygon = []
        lastDisparitySamples = []
        lastDenseEdgeSamples = []
        lastRawSaliencyMap = nil

        windowShiftX = 0.0
        autoOptimalShiftX = 0.0
        stereoBaselineScale = 1.0
        baseNearParallaxPercent = 0.0
        baseFarParallaxPercent = 0.0
        baseMaxDisparityPercent = 0.0
        hasWindowViolationRisk = false
        requiresFloatingWindow = false
        maxDisparityPercent = 0.0
        nearParallaxPercent = 0.0
        farParallaxPercent = 0.0
        lastFullResShiftX = 0.0
        isPseudoscopicSuspected = false
        isStereoMismatchSuspected = false
        stereoQualityWarning = nil
        stereoReportText = "Normal"
        salvageAdvisory = nil
        stereoReconstructionMode = .trueStereo
        originalTrueStereoAlignedL = nil
        originalTrueStereoAlignedR = nil
        clearDepthSynthesisCache()

        isSwapped = false
        resetVintageRestoration(renderPreview: false)
        resetColorization(renderPreview: false)

        batchCompletionSummary = nil
        batchProgress = 0.0
        batchTotalCount = 0
        batchCompletedCount = 0
        batchFailedCount = 0
        batchCurrentFile = ""
        batchQueueItems = []
        isBatchQueueActive = false

        isRestoringPreview = false
        restorationProgress = 0.0
        restorationProgressMessage = ""
        statusMessage = ""
        displayImage = nil
        clearOriginalSourcePreview()
        hasPreparedEditPipelineForCurrentItem = false
    }

    // ステレオウィンドウ設定（px単位）
    @Published var windowShiftX: Double = 0.0
    @Published var mountCurvature: Double = 0.0  // 湾曲台紙（Curved Mount）補正: -1.0 ... 1.0
    @Published var mountKeystone: Double = 0.0   // 台形（パースペクティブ）補正: -1.0 ... 1.0
    @Published var cardDewarpParams: CardDewarpParams = CardDewarpParams() // 3D円筒面＋4隅ホモグラフィ Dewarp
    @Published var autoOptimalShiftX: Double = 0.0
    @Published var hasWindowViolationRisk: Bool = false
    @Published var requiresFloatingWindow: Bool = false
    @Published var maxDisparityPercent: Double = 0.0
    @Published var nearParallaxPercent: Double = 0.0
    @Published var farParallaxPercent: Double = 0.0

    // テレメトリー
    @Published var processingTimeMs: Double = 0.0
    @Published var verticalRMSE: Double = 0.0
    @Published var matchCount: Int = 0
    @Published var inlierCount: Int = 0
    @Published var imageWidth: Int = 0
    @Published var imageHeight: Int = 0
    @Published var croppedWidth: Int = 0
    @Published var croppedHeight: Int = 0
    @Published var isAligned: Bool = false

    // 書き出し設定（立体視方式 × 画像フォーマット）
    @Published var exportLayout: StereoExportLayout = .stereoviewCard {
        didSet {
            UserDefaults.standard.set(exportLayout.rawValue, forKey: "VS.exportLayout")
            if !isSyncingLayoutAndMode, let mode = exportLayout.correspondingDisplayMode {
                isSyncingLayoutAndMode = true
                if displayMode != mode {
                    displayMode = mode
                }
                isSyncingLayoutAndMode = false
            }
        }
    }
    @Published var exportImageFormat: StereoExportImageFormat = .jpeg {
        didSet { UserDefaults.standard.set(exportImageFormat.rawValue, forKey: "VS.exportImageFormat") }
    }

    // バッチ処理状態
    @Published var batchInputFolder: URL? = nil
    @Published var batchOutputFolder: URL? = nil {
        didSet {
            browserStore.configureOptions(
                pairingMode: effectiveBrowserPairingMode,
                includeSubfolders: batchIncludeSubfolders,
                outputFolder: batchOutputFolder
            )
        }
    }
    @Published var batchPairingMode: StereoBatchPairingMode = .auto {
        didSet {
            UserDefaults.standard.set(batchPairingMode.rawValue, forKey: "VS.batchPairingMode")
            browserStore.configureOptions(
                pairingMode: effectiveBrowserPairingMode,
                includeSubfolders: batchIncludeSubfolders,
                outputFolder: batchOutputFolder
            )
            if isBatchQueueActive, let dir = batchInputFolder {
                batchQueueItems = StereoBatchProcessor.discoverBatchItems(in: dir, mode: batchPairingMode)
            }
        }
    }
    @Published var batchIncludeSubfolders: Bool = UserDefaults.standard.object(forKey: "VS.batchIncludeSubfolders") as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(batchIncludeSubfolders, forKey: "VS.batchIncludeSubfolders")
            browserStore.configureOptions(
                pairingMode: effectiveBrowserPairingMode,
                includeSubfolders: batchIncludeSubfolders,
                outputFolder: batchOutputFolder
            )
        }
    }
    @Published var batchWarningPolicy: BatchWarningPolicy = {
        if let raw = UserDefaults.standard.string(forKey: "VS.batchWarningPolicy"),
           let p = BatchWarningPolicy(rawValue: raw) {
            return p
        }
        return .exportAll
    }() {
        didSet {
            UserDefaults.standard.set(batchWarningPolicy.rawValue, forKey: "VS.batchWarningPolicy")
        }
    }
    @Published var inputInterpretation: StereoInputInterpretation = .auto
    @Published var batchSaveReport: Bool = UserDefaults.standard.object(forKey: "VS.batchSaveReport") as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(batchSaveReport, forKey: "VS.batchSaveReport")
        }
    }
    @Published var isBatchRunning: Bool = false
    @Published var isBatchVerifyOnly: Bool = false
    @Published var batchProgress: Double = 0.0
    @Published var batchTotalCount: Int = 0
    @Published var batchCompletedCount: Int = 0
    @Published var batchFailedCount: Int = 0
    @Published var verifyWarningCount: Int = 0
    @Published var batchCurrentFile: String = ""
    @Published var batchCompletionSummary: BatchCompletionSummary? = nil
    @Published var batchQueueItems: [StereoBatchItem] = []
    @Published var isBatchQueueActive: Bool = false
    private var batchTask: Task<Void, Never>? = nil
    private var activeBatchRunID: UUID? = nil

    func prepareBatchQueue(folder: URL) {
        batchInputFolder = folder
        batchOutputFolder = folder.appendingPathComponent("ViewStereo_Output", isDirectory: true)
        batchQueueItems = StereoBatchProcessor.discoverBatchItems(in: folder, mode: batchPairingMode)
        isBatchQueueActive = true
        batchCompletionSummary = nil
        isBatchSectionExpanded = true
        statusMessage = "Batch queue: \(batchQueueItems.count) image(s) found in \(folder.lastPathComponent)."
    }

    func dismissBatchQueue() {
        isBatchQueueActive = false
    }

    // 内部バッファ（元画像・補正後画像・左右交差カードマスク）
    private var rawLeftRGB: [UInt8]? = nil
    private var rawRightRGB: [UInt8]? = nil
    private var alignedLeftRGB: [UInt8]? = nil
    private var alignedRightRGB: [UInt8]? = nil
    private var alignedCardMask: [UInt8]? = nil

    // プレビュー用軽量バッファ（長辺最大 1440px）
    nonisolated static let previewMaxDimension = 1440
    nonisolated static let realtimeDragMaxDimension = 1024
    private var previewRawLeftRGB: [UInt8]? = nil
    private var previewRawRightRGB: [UInt8]? = nil
    private var previewAlignedLeftRGB: [UInt8]? = nil
    private var previewAlignedRightRGB: [UInt8]? = nil
    private var previewAlignedCardMask: [UInt8]? = nil
    private var previewWidth: Int = 0
    private var previewHeight: Int = 0
    private var previewCroppedWidth: Int = 0
    private var previewCroppedHeight: Int = 0

    // ドラッグ中 60fps 追従用の平行化済み（tx=0）軽量バッファ
    private var rectifiedPreviewLeftRGB: [UInt8]? = nil
    private var rectifiedPreviewRightRGB: [UInt8]? = nil
    private var rectifiedPreviewAlphaL: [UInt8]? = nil
    private var rectifiedPreviewAlphaR: [UInt8]? = nil
    private var rectifiedPreviewWidth: Int = 0
    private var rectifiedPreviewHeight: Int = 0

    // リアルタイムプレビュー用コアレッシング制御
    private var isPreviewWarping: Bool = false
    private var needsAnotherPreviewWarp: Bool = false
    private var previewRenderGeneration: Int = 0
    private var lastFullResShiftX: Double = 0.0
    private var lastFullResRemoveNoise: Bool = true
    private var lastFullResColorMode: StereoAutoColorMode = .symmetric
    private var lastFullResColorEngine: StereoAutoColorEngine = .raftSpatial
    private var lastFullResColorStrength: Double = 1.0
    private var lastFullResBaselineScale: Double = 1.0
    private var baseNearParallaxPercent: Double = 0.0
    private var baseFarParallaxPercent: Double = 0.0
    private var baseMaxDisparityPercent: Double = 0.0
    private var hasPreservedArch: Bool = false

    /// 現在編集中の 1 枚に対する共通 RAFT 双方向フローキャッシュ（色合わせ・視差解析・16-bit 深度/RGB+D・Re-baselining 共用）
    struct CachedStereoRAFTFlow: Sendable {
        let flow: StudioRAFTFlowResult
        let refWidth: Int
        let refHeight: Int
        let refWindowShiftX: Double
        let sourceGeneration: Int
    }

    // 共通 RAFT フロー＆色合わせ・Re-baselining キャッシュ（現在編集中の 1 枚のみ保持し、画像切替・単眼2D→3D切替時に即解放）
    private(set) var cachedRAFTFlow: CachedStereoRAFTFlow? = nil
    private(set) var latestRAFTDisparityAnalysis: StudioRAFTDisparityAnalysis? = nil
    private var raftFlowGeneration: Int = 0
    var cachedRAFTFlowForColor: StudioRAFTFlowResult? { cachedRAFTFlow?.flow }
    private(set) var cachedColorCorrectionModel: StereoColorCorrectionModel? = nil
    private(set) var cachedColorCorrectionRefShiftX: Double = 0.0
    private(set) var alignedPreColorLeftRGB: [UInt8]? = nil
    private(set) var alignedPreColorRightRGB: [UInt8]? = nil
    private(set) var previewPreColorLeftRGB: [UInt8]? = nil
    private(set) var previewPreColorRightRGB: [UInt8]? = nil
    private(set) var alignedPreBaselineLeftRGB: [UInt8]? = nil
    private(set) var alignedPreBaselineRightRGB: [UInt8]? = nil
    private(set) var previewPreBaselineLeftRGB: [UInt8]? = nil
    private(set) var previewPreBaselineRightRGB: [UInt8]? = nil
    private var cachedPreviewRebaselineField: StudioRAFTRebaselineField? = nil
    private var isFetchingOnDemandFlowForRebaseline: Bool = false

    func storeCachedRAFTFlow(
        _ flow: StudioRAFTFlowResult?,
        refWidth: Int,
        refHeight: Int,
        refWindowShiftX: Double
    ) {
        if let flow {
            raftFlowGeneration += 1
            cachedRAFTFlow = CachedStereoRAFTFlow(
                flow: flow,
                refWidth: refWidth,
                refHeight: refHeight,
                refWindowShiftX: refWindowShiftX,
                sourceGeneration: raftFlowGeneration
            )
            cachedPreviewRebaselineField = nil
        } else {
            cachedRAFTFlow = nil
            latestRAFTDisparityAnalysis = nil
            cachedPreviewRebaselineField = nil
        }
    }

    func clearColorCorrectionCache() {
        raftFlowGeneration += 1
        cachedRAFTFlow = nil
        latestRAFTDisparityAnalysis = nil
        cachedColorCorrectionModel = nil
        cachedColorCorrectionRefShiftX = 0.0
        alignedPreColorLeftRGB = nil
        alignedPreColorRightRGB = nil
        previewPreColorLeftRGB = nil
        previewPreColorRightRGB = nil
        alignedPreBaselineLeftRGB = nil
        alignedPreBaselineRightRGB = nil
        previewPreBaselineLeftRGB = nil
        previewPreBaselineRightRGB = nil
        cachedPreviewRebaselineField = nil
        lastFullResBaselineScale = 1.0
    }

    private func applyDisplayedParallaxMetricsFromBase() {
        let effScale = stereoReconstructionMode.isDepthSynthesized ? 1.0 : stereoBaselineScale
        nearParallaxPercent = baseNearParallaxPercent * effScale
        farParallaxPercent = baseFarParallaxPercent * effScale
        maxDisparityPercent = baseMaxDisparityPercent * effScale
    }

    /// キャッシュ済み共通 RAFT フローから現在の `isSwapped` / `windowShiftX` に対応する精密視差レンジを再評価し、
    /// 信頼できる場合（インライア >= 10%）は `StereoDepthBudgetMeterView` 向けメトリクスを更新する（追加推論 0ms）。
    @discardableResult
    func refreshRAFTDisparityMetricsIfAvailable() -> Bool {
        guard isAligned,
              !stereoReconstructionMode.isDepthSynthesized,
              let cached = cachedRAFTFlow,
              croppedWidth > 0, croppedHeight > 0 else {
            return false
        }
        let analysis = StudioRAFTDisparityAnalyzer.analyze(
            flow: cached.flow,
            cardMask: alignedCardMask,
            cardMaskWidth: croppedWidth,
            cardMaskHeight: croppedHeight,
            isSwapped: isSwapped,
            shiftDeltaX: windowShiftX - cached.refWindowShiftX
        )
        latestRAFTDisparityAnalysis = analysis
        guard analysis.isReliable else { return false }
        baseNearParallaxPercent = analysis.nearPercent
        baseFarParallaxPercent = analysis.farPercent
        baseMaxDisparityPercent = analysis.totalRangePercent
        applyDisplayedParallaxMetricsFromBase()
        hasWindowViolationRisk = analysis.hasWindowViolationRisk
        let effScale = stereoBaselineScale
        requiresFloatingWindow = analysis.hasWindowViolationRisk || ((analysis.farParallaxPx * effScale) > 0.04 * Double(croppedWidth) + 0.5)
        return true
    }

    /// 実写ステレオ視差量スライダー変更時にキャッシュ済みプレビュー視差フィールドで Metal 3 パス即時追従（目標 < 15ms/frame）
    func reapplyBaselineScaleToPreview() {
        guard isAligned, !isProcessing else { return }
        if stereoReconstructionMode.isDepthSynthesized {
            return
        }
        let scale = min(1.50, max(0.50, stereoBaselineScale))
        applyDisplayedParallaxMetricsFromBase()

        guard let preL = previewPreBaselineLeftRGB ?? previewAlignedLeftRGB,
              let preR = previewPreBaselineRightRGB ?? previewAlignedRightRGB,
              previewCroppedWidth >= 16, previewCroppedHeight >= 16 else {
            return
        }
        if previewPreBaselineLeftRGB == nil {
            previewPreBaselineLeftRGB = preL
            previewPreBaselineRightRGB = preR
        }

        // s == 1.0: 完全バイパスでオリジナル無劣化を即復元
        if abs(scale - 1.0) < 1e-4 {
            previewAlignedLeftRGB = preL
            previewAlignedRightRGB = preR
            renderDisplayPreview()
            return
        }

        guard let cached = cachedRAFTFlow else {
            // 色合わせ OFF / Fast Histogram / プレビューキャッシュ直後等は 1 回だけオンデマンド推論してキャッシュ
            guard !isFetchingOnDemandFlowForRebaseline else { return }
            isFetchingOnDemandFlowForRebaseline = true
            let releaseRAFT = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.isFetchingOnDemandFlowForRebaseline = false }
                if self.isLoadedFromPreviewCache {
                    _ = await self.ensureFullResAlignedSynced()
                } else {
                    _ = await self.resolveOrEstimateRAFTFlowForCurrentAlignedPair(releaseAfterInference: releaseRAFT)
                }
                if self.cachedRAFTFlow != nil {
                    self.reapplyBaselineScaleToPreview()
                }
            }
            return
        }

        let pw = previewCroppedWidth
        let ph = previewCroppedHeight
        let dtx = windowShiftX - cached.refWindowShiftX
        let swapped = isSwapped

        let field: StudioRAFTRebaselineField
        if let existing = cachedPreviewRebaselineField,
           existing.width == pw, existing.height == ph,
           existing.isSwapped == swapped,
           abs(existing.shiftDeltaX - dtx) <= 1e-4 {
            field = existing
        } else {
            let built = StudioRAFTRebaseliner.prepareField(
                flow: cached.flow,
                width: pw,
                height: ph,
                isSwapped: swapped,
                shiftDeltaX: dtx,
                cardMask: previewAlignedCardMask
            )
            cachedPreviewRebaselineField = built
            field = built
        }

        let res = StudioRAFTRebaseliner.synthesize(
            leftRGB: preL,
            rightRGB: preR,
            field: field,
            scale: scale
        )
        if !res.wasBypassed {
            previewAlignedLeftRGB = res.leftRGB
            previewAlignedRightRGB = res.rightRGB
        } else {
            previewAlignedLeftRGB = preL
            previewAlignedRightRGB = preR
            if let reason = res.bypassReason {
                NSLog("[ViewStereo] Preview Re-baselining bypassed: %@", reason)
            }
        }
        renderDisplayPreview()
    }

    /// 視差量スライダー確定時にプレビュー反映＋フォルダ設定へ保存・プレビューキャッシュ無効化
    func commitBaselineScaleAndSave() {
        reapplyBaselineScaleToPreview()
        guard hasLoadedImages, !isProcessing, isAligned, !stereoReconstructionMode.isDepthSynthesized else { return }
        captureActiveItemSettingsToFolderMap(force: true)
        saveWorkspaceFolderSettings(silent: true)
        if let url = leftURL,
           let root = currentFolderRootURL(),
           let relKey = WorkspaceFolderSettingsStore.relativeKey(for: url, in: root) {
            browserStore.adjustedItemKeys.insert(relKey)
        }
        invalidatePreviewCacheForCurrentItem()
    }

    /// 共通 1 枚 RAFT フローキャッシュを返す（未キャッシュ時は現在の物理整準済み L/R ペアから 1 回だけオンデマンド推論してキャッシュ）。
    /// 単眼 2D→3D モード時は常に `nil` を返す。
    func resolveOrEstimateRAFTFlowForCurrentAlignedPair(
        releaseAfterInference: Bool
    ) async -> CachedStereoRAFTFlow? {
        guard !stereoReconstructionMode.isDepthSynthesized else { return nil }
        if let cached = cachedRAFTFlow {
            return cached
        }
        let physL = isAligned ? (alignedPreColorLeftRGB ?? alignedLeftRGB) : rawLeftRGB
        let physR = isAligned ? (alignedPreColorRightRGB ?? alignedRightRGB) : rawRightRGB
        let w = activeWidth
        let h = activeHeight
        guard let l = physL, let r = physR, w >= 16, h >= 16,
              l.count == w * h * 3, r.count == w * h * 3,
              let modelsDir = StereoRAFTColorMatcher.resolveRAFTModelsDirectory() else {
            return nil
        }
        let refTx = windowShiftX
        let estimatedFlow: StudioRAFTFlowResult? = await Task.detached(priority: .userInitiated) {
            ViewStereoLLMService.evictSharedForHeavyWorkloadIfNeeded(estimatedBytes: 600 * 1024 * 1024)
            return try? StudioRAFTFlowEngine.shared.estimateFlow(
                leftRGB: l,
                rightRGB: r,
                width: w,
                height: h,
                modelsDirectory: modelsDir,
                options: StudioRAFTFlowOptions(
                    iterations: 12,
                    computeUnits: .all,
                    bidirectional: true,
                    releaseAfterInference: releaseAfterInference
                )
            )
        }.value
        guard let estimatedFlow else { return nil }
        storeCachedRAFTFlow(estimatedFlow, refWidth: w, refHeight: h, refWindowShiftX: refTx)
        _ = refreshRAFTDisparityMetricsIfAvailable()
        return cachedRAFTFlow
    }

    /// テスト用: プレビューキャッシュ経由直後相当の整準済み状態（モデル未キャッシュ）を構築する
    func configureAlignedStateForColorTesting(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width: Int,
        height: Int,
        reconstructionMode: StereoReconstructionMode = .trueStereo,
        lastColorMode: StereoAutoColorMode = .off
    ) {
        self.isAligned = true
        self.isLoadedFromPreviewCache = false
        self.stereoReconstructionMode = reconstructionMode
        self.alignedLeftRGB = leftRGB
        self.alignedRightRGB = rightRGB
        self.alignedPreColorLeftRGB = nil
        self.alignedPreColorRightRGB = nil
        self.alignedCardMask = nil
        self.croppedWidth = width
        self.croppedHeight = height
        self.windowShiftX = 0.0
        self.lastFullResShiftX = 0.0
        self.lastFullResRemoveNoise = effectiveRemoveUnilateralNoise
        self.lastFullResColorMode = lastColorMode
        self.cachedRAFTFlow = nil
        self.latestRAFTDisparityAnalysis = nil
        self.cachedColorCorrectionModel = nil
        self.cachedColorCorrectionRefShiftX = 0.0
        self.alignedPreBaselineLeftRGB = nil
        self.alignedPreBaselineRightRGB = nil
        self.previewPreBaselineLeftRGB = nil
        self.previewPreBaselineRightRGB = nil
        self.cachedPreviewRebaselineField = nil
        self.lastFullResBaselineScale = 1.0
        if reconstructionMode.isDepthSynthesized {
            self.cachedSynthFullLeftRGB = leftRGB
            self.cachedSynthFullRightRGB = rightRGB
            self.cachedBaseW = width
            self.cachedBaseH = height
        }
    }

    private var lastMatches: [StereoMatchPoint] = []
    private var lastRectResult: RectificationResult? = nil
    private var lastCommonPolygon: [SIMD2<Double>] = []
    private(set) var lastDisparitySamples: [DisparitySample] = []
    private var lastDenseEdgeSamples: [DisparitySample] = []
    private var lastRawSaliencyMap: NormalizedFloatMap? = nil

    @Published var leftURL: URL? = nil
    @Published var rightURL: URL? = nil
    var isSingleSBSInput: Bool = false

    let metalRenderer: MetalWarpRenderer?
    let slideshowController = SlideshowController()
    @Published private(set) var isSlideshowActive: Bool = false
    @Published private(set) var isExternalSlideshowActive: Bool = false
    private var slideshowCancellables = Set<AnyCancellable>()

    var canStartSlideshow: Bool {
        guard !isBatchRunning && !isProcessing else { return false }
        if !browserStore.allVisibleItems().isEmpty {
            return true
        }
        return leftURL != nil
    }

    func startSlideshow(
        scope: SlideshowScope = .allInWorkspace,
        target: SlideshowTargetDisplay? = nil,
        displayModeOverride: StereoDisplayMode? = nil
    ) {
        guard canStartSlideshow else { return }
        slideshowController.start(
            from: self,
            scope: scope,
            target: target,
            displayModeOverride: displayModeOverride
        )
    }

    /// 複数選択時に静止画が 1 枚以上含まれていれば `.selectedOnly`、それ以外は `.allInWorkspace` へフォールバックする
    func preferredSlideshowScopeForCurrentSelection() -> SlideshowScope {
        guard browserStore.selectedNodeIDs.count > 1 else {
            return .allInWorkspace
        }
        let hasSelectedStill = !browserStore.resolveBatchItems().isEmpty
        return hasSelectedStill ? .selectedOnly : .allInWorkspace
    }

    func toggleSlideshow() {
        if slideshowController.isActive {
            slideshowController.stop(syncMainSelection: true)
        } else {
            startSlideshow(scope: preferredSlideshowScopeForCurrentSelection())
        }
    }

    private func setupSlideshowBindings() {
        slideshowController.$isActive
            .removeDuplicates()
            .sink { [weak self] active in
                self?.isSlideshowActive = active
            }
            .store(in: &slideshowCancellables)

        slideshowController.$isActive
            .combineLatest(slideshowController.$isExternalDisplayMode)
            .map { $0 && $1 }
            .removeDuplicates()
            .sink { [weak self] extActive in
                self?.isExternalSlideshowActive = extActive
            }
            .store(in: &slideshowCancellables)

        slideshowController.onDidStop = { [weak self] lastSlide in
            guard let self, let slide = lastSlide else { return }
            let targetID = slide.batchItemID ?? slide.id
            let items = self.browserStore.allVisibleItems()
            if let matched = items.first(where: { $0.id == targetID }),
               self.workspaceActiveItemID != matched.id {
                self.openBrowserItem(matched)
            }
        }
    }

    init() {
        self.metalRenderer = try? MetalWarpRenderer()
        let ud = UserDefaults.standard
        if ud.object(forKey: "VS.autoAlignOnLoad") != nil {
            self.autoAlignOnLoad = ud.bool(forKey: "VS.autoAlignOnLoad")
        }
        if let cm = ud.string(forKey: "VS.autoColorMode"), let mode = StereoAutoColorMode(rawValue: cm) {
            self.autoColorMode = mode
        }
        if ud.object(forKey: "VS.autoColorStrength") != nil {
            self.autoColorStrength = min(max(ud.double(forKey: "VS.autoColorStrength"), 0.0), 1.0)
        }
        if ud.object(forKey: "VS.keepOriginalAspectRatio") != nil {
            self.keepOriginalAspectRatio = ud.bool(forKey: "VS.keepOriginalAspectRatio")
        }
        if ud.object(forKey: "VS.usePersonMotionMask") != nil {
            self.usePersonMotionMask = ud.bool(forKey: "VS.usePersonMotionMask")
        }
        if ud.object(forKey: "VS.useAttentionSaliency") != nil {
            self.useAttentionSaliency = ud.bool(forKey: "VS.useAttentionSaliency")
        }
        if ud.object(forKey: "VS.removeUnilateralNoise") != nil {
            self.removeUnilateralNoise = ud.bool(forKey: "VS.removeUnilateralNoise")
        }
        if ud.object(forKey: "VS.removeRedStamp") != nil {
            self.removeRedStamp = ud.bool(forKey: "VS.removeRedStamp")
        }
        let persistedModes = StudioModePersistence.load(from: ud)
        self.lastSelectedRestoreTaskPreset = persistedModes.lastRestoreTaskPreset
        self.workspaceDefaultPipelineMode = persistedModes.pipelineMode
        if let cm = ud.string(forKey: "VS.stereoCardMode"), let cardMode = StereoCardMode(rawValue: cm) {
            self.stereoCardMode = cardMode
        }
        if ud.object(forKey: "VS.useCoreMLCardSegmentation") != nil {
            self.useCoreMLCardSegmentation = ud.bool(forKey: "VS.useCoreMLCardSegmentation")
        }
        if let fs = ud.string(forKey: "VS.frameStyle"), let style = StereoFrameStyle(rawValue: fs) {
            self.frameStyle = style
        }
        self.isSyncingLayoutAndMode = true
        if let el = ud.string(forKey: "VS.exportLayout"), let layout = StereoExportLayout(rawValue: el) {
            self.exportLayout = layout
            if let mode = layout.correspondingDisplayMode {
                self.displayMode = mode
            }
        } else if let legacy = ud.string(forKey: "VS.exportFormat") {
            switch legacy {
            case "SBS (JPEG)":
                self.exportLayout = .sbs; self.exportImageFormat = .jpeg
            case "SBS (PNG)":
                self.exportLayout = .sbs; self.exportImageFormat = .png
            case "Separate L/R (PNG)":
                self.exportLayout = .separateLR; self.exportImageFormat = .png
            case "Anaglyph (PNG)":
                self.exportLayout = .grayAnaglyph; self.exportImageFormat = .png
            case "Spatial Photo (HEIC)":
                self.exportLayout = .spatialPhoto
            case "MPO (3D Camera)":
                self.exportLayout = .mpo
            default:
                break
            }
            if let mode = self.exportLayout.correspondingDisplayMode {
                self.displayMode = mode
            }
        }
        self.isSyncingLayoutAndMode = false
        if let eif = ud.string(forKey: "VS.exportImageFormat"), let imgFmt = StereoExportImageFormat(rawValue: eif) {
            self.exportImageFormat = imgFmt
        }
        if let cmp = ud.string(forKey: "VS.cardMountPreset"), let preset = StereoCardMountPreset(rawValue: cmp) {
            self.cardMountPreset = preset
        }
        if let css = ud.string(forKey: "VS.cardSizeSpec"), let sizeSpec = StereoCardSizeSpec(rawValue: css) {
            self.cardSizeSpec = sizeSpec
        }
        if let cpc = ud.string(forKey: "VS.cardPrintCutStyle"), let cut = StereoCardPrintCutStyle(rawValue: cpc) {
            self.cardPrintCutStyle = cut
        }
        if let ccg = ud.string(forKey: "VS.cardCenterGapStyle"), let gap = StereoCardCenterGapStyle(rawValue: ccg) {
            self.cardCenterGapStyle = gap
        }
        if ud.object(forKey: "VS.cardUniformSlotFill") != nil {
            self.cardUniformSlotFill = ud.bool(forKey: "VS.cardUniformSlotFill")
        }
        if let ctm = ud.string(forKey: "VS.cardTextMode") {
            self.cardTextMode = StereoCardTextMode.fromPersistedRaw(ctm)
        }
        if let cdl = ud.string(forKey: "VS.cardDigestLanguage"),
           let lang = CardDigestLanguage(rawValue: cdl) {
            self.cardDigestLanguage = lang
        } else {
            self.cardDigestLanguage = CardDigestLanguage.defaultForLaunchLanguage()
        }
        if ud.object(forKey: "VS.cardUseFilenameAsCaption") != nil {
            self.cardUseFilenameAsCaption = ud.bool(forKey: "VS.cardUseFilenameAsCaption")
        }
        if ud.object(forKey: "VS.autoExportTrainingDatasetOnMaskApply") != nil {
            self.autoExportTrainingDatasetOnMaskApply = ud.bool(forKey: "VS.autoExportTrainingDatasetOnMaskApply")
        }
        if let dsPath = ud.string(forKey: "VS.trainingDatasetDirectoryPath"), !dsPath.isEmpty {
            self.trainingDatasetDirectoryPath = dsPath
        }
        if let bpm = ud.string(forKey: "VS.batchPairingMode"), let mode = StereoBatchPairingMode(rawValue: bpm) {
            self.batchPairingMode = mode
        }
        browserStore.configureOptions(
            pairingMode: effectiveBrowserPairingMode,
            includeSubfolders: batchIncludeSubfolders,
            outputFolder: batchOutputFolder
        )
        setupBrowserSelectionPreviewBinding()
        setupSlideshowBindings()
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isWorkbenchMode, let session = self.activeWorkbenchSession, session.isDirty {
                    session.saveCurrentChangesToQueue()
                }
                self.captureActiveItemSettingsToFolderMap(force: false)
                if self.hasUnsavedFolderSettings {
                    self.saveWorkspaceFolderSettings(silent: true)
                }
            }
        }
    }

    private func setupBrowserSelectionPreviewBinding() {
        Publishers.CombineLatest(browserStore.$rootFolder, browserStore.$isVirtualSelection)
            .map { $0 != nil || $1 }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hasFolder in
                guard let self, self.hasWorkspaceFolder != hasFolder else { return }
                self.hasWorkspaceFolder = hasFolder
            }
            .store(in: &browserPreviewCancellables)

        browserStore.$selectedNodeIDs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self,
                      !self.isBatchRunning,
                      let item = self.browserStore.selectedSingleFileItem() else {
                    return
                }
                let itemIdentity = OriginalSourceIdentity(leftURL: item.leftURL, rightURL: item.rightURL)
                let currentIdentity: OriginalSourceIdentity? = self.leftURL.map {
                    OriginalSourceIdentity(leftURL: $0, rightURL: self.rightURL)
                }
                if self.interactionMode == .library {
                    if currentIdentity == itemIdentity,
                       self.originalSourceIdentity == itemIdentity,
                       self.originalSourceImage != nil {
                        return
                    }
                } else if (currentIdentity == itemIdentity &&
                    (self.hasLoadedImages || self.isProcessing)) ||
                   (self.workspaceActiveItemID == item.id && self.isProcessing) {
                    return
                }
                self.browserSelectionPreviewTask?.cancel()
                self.browserSelectionPreviewTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    guard !Task.isCancelled, let self else { return }
                    guard !self.isBatchRunning else { return }
                    self.openBrowserItem(item)
                }
            }
            .store(in: &browserPreviewCancellables)

        browserStore.$treeRevision
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self,
                      !self.isBatchRunning,
                      !self.hasLoadedImages else {
                    return
                }
                if let item = self.browserStore.selectedSingleFileItem() {
                    self.openBrowserItem(item)
                } else if self.browserStore.selectedNodeIDs.isEmpty,
                          let firstNode = self.browserStore.firstVisibleFileNode() {
                    self.browserStore.updateSelection([firstNode.id])
                }
            }
            .store(in: &browserPreviewCancellables)
    }

    var currentSourceName: String {
        if let l = leftURL {
            if let r = rightURL, r != l {
                return "\(l.lastPathComponent) + \(r.lastPathComponent)"
            }
            return l.lastPathComponent
        }
        return ""
    }

    var currentDisplayTitle: String {
        if let l = leftURL {
            let leftStem = l.deletingPathExtension().lastPathComponent
            if let r = rightURL, r != l {
                let rightStem = r.deletingPathExtension().lastPathComponent
                return "\(leftStem) + \(rightStem)"
            }
            return leftStem
        }
        return String(localized: "New Stereoview")
    }

    var hasLoadedImages: Bool {
        rawLeftRGB != nil && rawRightRGB != nil
    }

    var activeLeftRGB: [UInt8]? { alignedLeftRGB ?? rawLeftRGB }
    var activeRightRGB: [UInt8]? { alignedRightRGB ?? rawRightRGB }
    var activeCardMask: [UInt8]? { (isAligned && hasPreservedArch) ? alignedCardMask : nil }
    var activeWidth: Int { isAligned ? croppedWidth : imageWidth }
    var activeHeight: Int { isAligned ? croppedHeight : imageHeight }

    var activePreviewLeftRGB: [UInt8]? { previewAlignedLeftRGB ?? previewRawLeftRGB }
    var activePreviewRightRGB: [UInt8]? { previewAlignedRightRGB ?? previewRawRightRGB }
    private var activePreviewCardMask: [UInt8]? { (isAligned && hasPreservedArch) ? previewAlignedCardMask : nil }
    var activePreviewWidth: Int { isAligned ? previewCroppedWidth : previewWidth }
    var activePreviewHeight: Int { isAligned ? previewCroppedHeight : previewHeight }

    // MARK: - Image Loading (EXIF Orientation Normalized)

    nonisolated private static let supportedImageExtensions: Set<String> = WorkspaceScanner.supportedImageExtensions

    func openImagesPanel() {
        let panel = NSOpenPanel()
        var types: [UTType] = [.jpeg, .png, .tiff, .bmp, .heic, .webP, .rawImage]
        for ext in ["mpo", "avif", "heif", "jxl"] {
            if let t = UTType(filenameExtension: ext) {
                types.append(t)
            }
        }
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK {
            handleDroppedURLs(panel.urls)
        }
    }

    private func isTemporaryLocation(_ url: URL) -> Bool {
        let p = url.standardizedFileURL.path
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL.path
        return p.hasPrefix("/var/folders/") || p.hasPrefix("/private/var/folders/") || p.hasPrefix(tmp)
    }

    @discardableResult
    func promptOutputFolderForSelection() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Select Output Folder")
        panel.message = String(localized: "Choose a destination folder for processed images.")
        if let existing = batchOutputFolder, !isTemporaryLocation(existing),
           FileManager.default.fileExists(atPath: existing.path) {
            panel.directoryURL = existing
        } else if let pics = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first {
            panel.directoryURL = pics
        }
        if panel.runModal() == .OK, let dir = panel.url {
            batchOutputFolder = dir
            return dir
        }
        return nil
    }

    func setVirtualWorkspaceSelection(urls: [URL]) {
        batchInputFolder = nil
        if let out = batchOutputFolder, isTemporaryLocation(out) {
            batchOutputFolder = nil
        }
        // 写真アプリ等からの複数選択時は、出力先ダイアログで出力先を指定させる
        if batchOutputFolder == nil {
            _ = promptOutputFolderForSelection()
        }
        browserStore.setVirtualSelection(
            urls: urls,
            pairingMode: effectiveBrowserPairingMode,
            outputFolder: batchOutputFolder,
            includeSubfolders: batchIncludeSubfolders
        )
        hasWorkspaceFolder = true
        isShowingFileBrowser = true
        statusMessage = browserStore.displayTitle ?? "Selected Photos"
        if let firstItem = browserStore.rootNodes().compactMap(\.item).first {
            openBrowserItem(firstItem)
        }
    }

    private func isURLInsideCurrentWorkspace(_ url: URL) -> Bool {
        guard let root = workspaceRootFolder?.standardizedFileURL else { return false }
        let target = url.standardizedFileURL.path
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return target == root.path || target.hasPrefix(rootPath)
    }

    private func prepareStandaloneSingleMediaSessionIfNeeded(for fileURL: URL) {
        if isURLInsideCurrentWorkspace(fileURL) {
            return
        }
        if workspaceRootFolder != nil || browserStore.isVirtualSelection || hasWorkspaceFolder {
            cancelInitialVerification()
            browserStore.clearFolder()
            hasWorkspaceFolder = false
            batchInputFolder = nil
            batchOutputFolder = nil
            folderSettingsMap.removeAll()
            initialVerificationsMap.removeAll()
            hasUnsavedFolderSettings = false
        } else if let out = batchOutputFolder, isTemporaryLocation(out) {
            batchOutputFolder = nil
        }
    }

    private func enterEditorSurfaceForDirectSingleMedia() {
        if surfaceMode != .editor {
            surfaceMode = .editor
        }
        isShowingInspector = true
        browserStore.configureOptions(
            pairingMode: effectiveBrowserPairingMode,
            includeSubfolders: batchIncludeSubfolders,
            outputFolder: batchOutputFolder
        )
    }

    private func syncWorkspaceRootIfNeeded(for fileURL: URL) {
        if !isTemporaryLocation(fileURL) && !isURLInsideCurrentWorkspace(fileURL) {
            setWorkspaceRootFolder(fileURL.deletingLastPathComponent())
            isShowingFileBrowser = true
        } else if isTemporaryLocation(fileURL), let out = batchOutputFolder, isTemporaryLocation(out) {
            batchOutputFolder = nil
        }
    }

    func switchLibraryPackage(to url: URL) {
        ViewStereoLibraryManager.shared.useCentralLibrary = true
        let switched = ViewStereoLibraryManager.shared.switchLibrary(to: url)
        if let root = workspaceRootFolder {
            setWorkspaceRootFolder(root)
        }
        let isJapanese = Locale.preferredLanguages.first?.hasPrefix("ja") ?? true
        statusMessage = isJapanese
            ? "ライブラリを切り替えました: \(switched.lastPathComponent)"
            : "Switched library to: \(switched.lastPathComponent)"
    }

    func handleDroppedURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        hasHandledStartupWorkspacePrompt = true

        // 1. .vslib ライブラリパッケージ（ディレクトリでもあるためフォルダより先に判定）
        if let vslibURL = urls.first(where: { $0.pathExtension.lowercased() == "vslib" }) {
            switchLibraryPackage(to: vslibURL)
            return
        }

        // 2. .vstereo サイドカーファイル
        let sidecarURLs = urls.filter { $0.pathExtension.lowercased() == "vstereo" }
        if !sidecarURLs.isEmpty {
            if currentFolderRootURL() != nil {
                let count = importAndMergeSidecarFiles(urls: sidecarURLs)
                if count == 0 {
                    statusMessage = String(localized: "No valid .vstereo files were found to import.")
                }
            } else if let firstSidecar = sidecarURLs.first {
                let parentDir = firstSidecar.deletingLastPathComponent()
                setWorkspaceRootFolder(parentDir)
                isShowingFileBrowser = true
                _ = importAndMergeSidecarFiles(urls: sidecarURLs)
            }
            return
        }

        // 3. フォルダ
        if let dir = urls.first(where: { $0.hasDirectoryPath }) {
            setWorkspaceRootFolder(dir)
            isShowingFileBrowser = true
            return
        }

        // 4. 動画ファイル（ViewStereo は静止画ステレオ専用：兄弟アプリ 2DtoStereo を案内）
        let videoURLs = urls.filter { WorkspaceScanner.isUnsupportedVideoFile($0) }
        if !videoURLs.isEmpty {
            let notice = String(localized: "Unsupported Video 2DtoStereo Message")
            unsupportedVideoAlertMessage = notice
            statusMessage = notice
        }

        // 5. 画像ファイル（複数 / ペア / 単一 / View-Master リール）
        let filtered = urls.filter { Self.supportedImageExtensions.contains($0.pathExtension.lowercased()) }
        guard !filtered.isEmpty else { return }
        let vmCacheRoot = ViewStereoLibraryManager.shared.viewMasterCacheRootURL()
        let allowMultiReel = UserDefaults.standard.bool(forKey: "VS.viewMasterMultiReelScan")

        if filtered.count >= 3 {
            setVirtualWorkspaceSelection(urls: filtered)
        } else if filtered.count == 2 {
            // 2 枚選択時でも View-Master リールが含まれる場合は L/R ペア誤処理を回避し仮想ワークスペースへ展開
            let containsReel = filtered.contains { url in
                let ov = ViewMasterReelOverrideStore.override(for: url)
                return ov?.disabled != true && !ViewMasterReelProcessor.detectReelsFast(fileURL: url, allowMultiReel: allowMultiReel).isEmpty
            }
            if containsReel {
                setVirtualWorkspaceSelection(urls: filtered)
            } else if let versoMatch = VersoPairMatcher.matchTwoDroppedFiles(filtered[0], filtered[1]) {
                // 表裏ペア（規則 1〜4）成立時は L/R 別画像として誤結合せず、表面を単体ロードしつつ裏面 URL を保持
                prepareStandaloneSingleMediaSessionIfNeeded(for: versoMatch.front)
                enterEditorSurfaceForDirectSingleMedia()
                activeVersoURL = versoMatch.verso
                pendingForceAutoAlignOnLoad = shouldForceAutoAlignForURL(versoMatch.front)
                loadSingleSBSImage(url: versoMatch.front)
            } else {
                syncWorkspaceRootIfNeeded(for: filtered[0])
                activeVersoURL = nil
                if interactionMode == .library {
                    loadOriginalSourceForLibrary(left: filtered[0], right: filtered[1])
                } else {
                    loadSeparateImages(left: filtered[0], right: filtered[1])
                }
            }
        } else if let single = filtered.first {
            let ov = ViewMasterReelOverrideStore.override(for: single)
            if ov?.disabled != true,
               let expandedReels = ViewMasterReelProcessor.expandReels(
                   fileURL: single,
                   cacheRoot: vmCacheRoot,
                   allowMultiReel: allowMultiReel,
                   override: ov
               ),
               let firstSceneURL = expandedReels.first?.pairs.first?.url {
                // 単一 View-Master リールを開いた場合は元円盤ではなく Scene 1 を開き、一時ファイルなら仮想ワークスペース化
                if isTemporaryLocation(single) {
                    setVirtualWorkspaceSelection(urls: [single])
                } else {
                    prepareStandaloneSingleMediaSessionIfNeeded(for: single)
                    enterEditorSurfaceForDirectSingleMedia()
                    pendingForceAutoAlignOnLoad = shouldForceAutoAlignForURL(firstSceneURL)
                    loadSingleSBSImage(url: firstSceneURL)
                }
            } else {
                // 単一静止画は親フォルダを勝手に展開せず即編集へ直行（自動整準／2D→3D 自動判定を実行）
                prepareStandaloneSingleMediaSessionIfNeeded(for: single)
                enterEditorSurfaceForDirectSingleMedia()
                pendingForceAutoAlignOnLoad = shouldForceAutoAlignForURL(single)
                loadSingleSBSImage(url: single)
            }
        }
    }

    func reloadCurrentSBSIfNeeded() {
        guard !isProcessing, isSingleSBSInput, let url = leftURL else { return }
        loadSingleSBSImage(url: url, resetRestoration: false, preserveCurrentBasicRecipe: true)
    }

    func loadSingleSBSImage(
        url: URL,
        resetRestoration: Bool = true,
        interpretationOverride: StereoInputInterpretation? = nil,
        preserveCurrentBasicRecipe: Bool = false
    ) {
        currentImageLoadTask?.cancel()
        if isWorkbenchMode, let session = activeWorkbenchSession, session.isDirty {
            session.saveCurrentChangesToQueue(applyToMainVM: false)
        }
        let preservedBasicRecipe: StereoRecipeConfig? = preserveCurrentBasicRecipe ? currentRecipeConfig : nil
        captureActiveItemSettingsToFolderMap(force: false)
        if hasUnsavedFolderSettings {
            saveWorkspaceFolderSettings(silent: true)
        }
        imageLoadGeneration += 1
        let gen = imageLoadGeneration

        if let prevID = workspaceActiveItemID,
           prevID != url.path,
           workspaceItemStatuses[prevID] == .processing {
            workspaceItemStatuses[prevID] = .idle
        }

        isBatchQueueActive = false
        batchCompletionSummary = nil
        if resetRestoration && !ViewStereoSettings.shared.keepRecipeAcrossImages {
            resetVintageRestoration(renderPreview: false)
            resetColorization(renderPreview: false)
        }
        clearCardMountTexts()
        workspaceActiveItemID = url.path
        workspaceItemStatuses[url.path] = .processing
        leftURL = url
        rightURL = url
        invalidateOriginalSourcePreviewIfNeeded(for: OriginalSourceIdentity(leftURL: url, rightURL: nil))
        isAligned = false
        windowShiftX = 0
        autoOptimalShiftX = 0
        stereoBaselineScale = 1.0
        cardDewarpParams = CardDewarpParams()
        print("[DewarpPersist] reset(reason=loadSingleSBSImage:\(url.lastPathComponent))")
        clearRecipeUndoHistory()
        itemAutoColorEngineOverride = nil
        clearColorCorrectionCache()
        let restoredFolderSettings = applyFolderItemSettingsBeforeLoad(for: url)
        if restoredFolderSettings == nil {
            applySidecarIfPresent(for: url)
        }
        if let preservedBasicRecipe {
            restoreBasicRecipeConfig(preservedBasicRecipe)
            appliedRecipeConfig = preservedBasicRecipe
        }
        currentMaskGuideOverride = restoredFolderSettings?.maskGuideOverride
        let pendingMaskOverride = pendingRestoredMaskGuideOverride
        let activeDewarpForLoad = cardDewarpParams.normalizedForPersistence
        isSingleSBSInput = true
        hasPreparedEditPipelineForCurrentItem = true
        isProcessing = true
        let cardMode = stereoCardMode
        let useCoreML = useCoreMLCardSegmentation
        let interp = interpretationOverride ?? effectiveInputInterpretation
        statusMessage = "Loading image..."

        let cacheRootFolder = (!preserveCurrentBasicRecipe && !isWorkbenchMode && !stereoReconstructionMode.isSingleEyeDepth) ? workspaceRootFolder : nil
        let cacheRelKey = cacheRootFolder.flatMap { WorkspaceFolderSettingsStore.relativeKey(for: url, in: $0) }
        let expectedCacheSig = currentPreviewCacheRecipeSignature()
        let expectedPendingShiftX = pendingRestoredWindowShiftX
        let expectedPendingIsSwapped = pendingRestoredIsSwapped

        currentImageLoadTask = Task {
            struct LoadedSingleResult: Sendable {
                let left: [UInt8]
                let right: [UInt8]
                let width: Int
                let height: Int
                let prevL: [UInt8]
                let prevR: [UInt8]
                let prevW: Int
                let prevH: Int
                let isContainerStereo: Bool
                let preservedArch: Bool
                let mountCtx: StereoCardSegmenter.OriginalCardMountContext?
                let is2DPhoto: Bool
                let cardMask: [UInt8]?
                let cachedMeta: StereoPreviewCache.Metadata?
            }

            let loaded = await Task.detached(priority: .userInitiated) { () -> LoadedSingleResult? in
                if Task.isCancelled { return nil }
                if let cRoot = cacheRootFolder,
                   let cKey = cacheRelKey,
                   let cached = StereoPreviewCache.load(folderURL: cRoot, relKey: cKey) {
                    let isLegacyCropInnerCache = (!cached.metadata.preservedArch && cached.cardMask != nil)
                    let matched = !isLegacyCropInnerCache && cached.metadata.matches(
                        expectedSignature: expectedCacheSig,
                        expectedWindowShiftX: expectedPendingShiftX,
                        expectedIsSwapped: expectedPendingIsSwapped
                    )
                    if matched {
                        NSLog("[PreviewCache] HIT: %@", cKey)
                        return LoadedSingleResult(
                            left: cached.leftRGB,
                            right: cached.rightRGB,
                            width: cached.metadata.width,
                            height: cached.metadata.height,
                            prevL: cached.leftRGB,
                            prevR: cached.rightRGB,
                            prevW: cached.metadata.width,
                            prevH: cached.metadata.height,
                            isContainerStereo: false,
                            preservedArch: cached.metadata.preservedArch,
                            mountCtx: nil,
                            is2DPhoto: false,
                            cardMask: cached.cardMask,
                            cachedMeta: cached.metadata
                        )
                    } else {
                        NSLog("[PreviewCache] MISS (%@): cachedSig=%@ expected=%@ cachedShift=%.2f expectedShift=%@ cachedSwap=%d",
                              cKey, cached.metadata.recipeSignature ?? "nil", expectedCacheSig,
                              cached.metadata.windowShiftX, expectedPendingShiftX.map { String(format: "%.2f", $0) } ?? "nil",
                              cached.metadata.isSwapped ? 1 : 0)
                    }
                } else {
                    NSLog("[PreviewCache] NOT_FOUND: root=%@ key=%@", cacheRootFolder?.path ?? "nil", cacheRelKey ?? "nil")
                }
                // 統一メディア入口（StereoMediaIngestor）による 2 段階入力・アダプタ評価
                guard let ingested = StereoMediaIngestor.shared.ingest(
                    leftURL: url,
                    rightURL: nil,
                    cardMode: cardMode,
                    useCoreML: useCoreML,
                    interpretation: interp,
                    overrides: StereoIngestionOverrides(
                        maskGuideOverride: pendingMaskOverride,
                        dewarpParams: activeDewarpForLoad
                    )
                ) else {
                    return nil
                }
                if let segReport = ingested.segGateReport {
                    Task { @MainActor in
                        self.latestCardSegReport = segReport
                    }
                }
                if Task.isCancelled { return nil }
                if ingested.is2DPhoto {
                    let (p2D, pw, ph) = StereoImageComposer.downsampleForPreview(
                        ingested.leftRGB,
                        width: ingested.width,
                        height: ingested.height,
                        maxDim: Self.previewMaxDimension
                    )
                    return LoadedSingleResult(
                        left: ingested.leftRGB,
                        right: ingested.rightRGB,
                        width: ingested.width,
                        height: ingested.height,
                        prevL: p2D,
                        prevR: p2D,
                        prevW: pw,
                        prevH: ph,
                        isContainerStereo: false,
                        preservedArch: false,
                        mountCtx: nil,
                        is2DPhoto: true,
                        cardMask: nil,
                        cachedMeta: nil
                    )
                }
                let (pL, pw, ph) = StereoImageComposer.downsampleForPreview(
                    ingested.leftRGB,
                    width: ingested.width,
                    height: ingested.height,
                    maxDim: Self.previewMaxDimension
                )
                let (pR, _, _) = StereoImageComposer.downsampleForPreview(
                    ingested.rightRGB,
                    width: ingested.width,
                    height: ingested.height,
                    maxDim: Self.previewMaxDimension
                )
                return LoadedSingleResult(
                    left: ingested.leftRGB,
                    right: ingested.rightRGB,
                    width: ingested.width,
                    height: ingested.height,
                    prevL: pL,
                    prevR: pR,
                    prevW: pw,
                    prevH: ph,
                    isContainerStereo: ingested.isContainerStereo,
                    preservedArch: ingested.preservedArch,
                    mountCtx: ingested.mountContext,
                    is2DPhoto: false,
                    cardMask: nil,
                    cachedMeta: nil
                )
            }.value

            guard !Task.isCancelled, self.imageLoadGeneration == gen else { return }

            guard let res = loaded else {
                isProcessing = false
                statusMessage = "Failed to load image."
                workspaceItemStatuses[url.path] = .failed("Failed to load image")
                return
            }

            isSingleSBSInput = !res.isContainerStereo && !res.is2DPhoto
            hasPreservedArch = res.preservedArch
            currentMountContext = res.mountCtx
            cachedMountHint = res.cachedMeta?.mountAppearanceHint
            pendingRestoredMaskGuideOverride = nil
            if cardTextMode != .none && restoredFolderSettings == nil {
                clearCardMountTexts()
            }
            rawLeftRGB = res.left
            rawRightRGB = res.right
            alignedLeftRGB = nil
            alignedRightRGB = nil
            alignedCardMask = nil
            previewRawLeftRGB = res.prevL
            previewRawRightRGB = res.prevR
            previewAlignedLeftRGB = nil
            previewAlignedRightRGB = nil
            previewAlignedCardMask = nil
            rectifiedPreviewLeftRGB = nil
            rectifiedPreviewRightRGB = nil
            rectifiedPreviewAlphaL = nil
            rectifiedPreviewAlphaR = nil
            previewWidth = res.prevW
            previewHeight = res.prevH
            previewCroppedWidth = res.prevW
            previewCroppedHeight = res.prevH
            imageWidth = res.width
            imageHeight = res.height
            croppedWidth = res.width
            croppedHeight = res.height
            isAligned = false
            lastMatches = []
            lastRectResult = nil
            lastDisparitySamples = []
            lastRawSaliencyMap = nil
            windowShiftX = 0
            autoOptimalShiftX = 0
            lastFullResShiftX = 0
            salvageAdvisory = nil
            isStereoMismatchSuspected = false
            isPseudoscopicSuspected = false
            stereoQualityWarning = nil
            isSwapped = false
            if restoredFolderSettings == nil {
                stereoReconstructionMode = .trueStereo
            }
            originalTrueStereoAlignedL = nil
            originalTrueStereoAlignedR = nil
            clearDepthSynthesisCache()
            appliedCardMountConfig = makeCardMountConfig()
            appliedRecipeConfig = currentRecipeConfig

            if res.is2DPhoto {
                statusMessage = "2D photo detected (\(res.width)×\(res.height)). Converting to 3D..."
                convertFullFrame2DToDepth3D(rgb: res.left, width: res.width, height: res.height)
                return
            }

            statusMessage = res.isContainerStereo ? "Loaded Stereo Container (\(res.width)×\(res.height))" : "Loaded SBS (\(res.width)×\(res.height))"
            let hasCardMount = (res.mountCtx != nil || res.cachedMeta?.mountAppearanceHint != nil)
            if cardTextMode != .none, hasCardMount, restoredFolderSettings == nil {
                if let root = currentFolderRootURL(),
                   let relKey = WorkspaceFolderSettingsStore.relativeKey(for: url, in: root),
                   let cached = initialVerificationsMap[relKey],
                   ![cached.ocrBottomCaption, cached.ocrLeftMargin, cached.ocrRightMargin]
                    .compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) })
                    .filter({ !$0.isEmpty })
                    .isEmpty {
                    cardBottomCaption = cached.ocrBottomCaption ?? ""
                    cardLeftMarginText = cached.ocrLeftMargin ?? ""
                    cardRightMarginText = cached.ocrRightMargin ?? ""
                    appliedCardMountConfig = makeCardMountConfig()
                } else {
                    extractTextsFromOriginalCardMount()
                }
            }
            let forceAutoAlign = pendingForceAutoAlignOnLoad
            pendingForceAutoAlignOnLoad = false
            if let loadedUnwrapped = loaded, let cMeta = loadedUnwrapped.cachedMeta {
                isProcessing = false
                isLoadedFromPreviewCache = true
                alignedLeftRGB = loadedUnwrapped.left
                alignedRightRGB = loadedUnwrapped.right
                croppedWidth = cMeta.width
                croppedHeight = cMeta.height
                previewAlignedLeftRGB = loadedUnwrapped.prevL
                previewAlignedRightRGB = loadedUnwrapped.prevR
                previewAlignedCardMask = loadedUnwrapped.cardMask
                previewCroppedWidth = loadedUnwrapped.prevW
                previewCroppedHeight = loadedUnwrapped.prevH
                windowShiftX = pendingRestoredWindowShiftX ?? cMeta.windowShiftX
                pendingRestoredWindowShiftX = nil
                isSwapped = pendingRestoredIsSwapped ?? cMeta.isSwapped
                pendingRestoredIsSwapped = nil
                verticalRMSE = cMeta.verticalRMSE
                maxDisparityPercent = cMeta.disparityRangePercent
                if let nearPct = cMeta.nearParallaxPercent, let farPct = cMeta.farParallaxPercent {
                    nearParallaxPercent = nearPct
                    farParallaxPercent = farPct
                }
                if let wvRisk = cMeta.hasWindowViolationRisk {
                    hasWindowViolationRisk = wvRisk
                }
                if let root = currentFolderRootURL(),
                   let relKey = WorkspaceFolderSettingsStore.relativeKey(for: url, in: root),
                   let ver = initialVerificationsMap[relKey] {
                    autoOptimalShiftX = ver.autoWindowShiftX
                } else if pendingRestoredWindowShiftX == nil {
                    autoOptimalShiftX = cMeta.windowShiftX
                }
                isAligned = true
                isProcessing = false
                workspaceItemStatuses[url.path] = .completed
                statusMessage = String(format: "Cached preview (%dx%d)", cMeta.width, cMeta.height)
                currentItemBaselineSettings = snapshotCurrentItemSettings()
                renderDisplayPreview()
                if ((currentMountContext == nil && cachedMountHint == nil) || (hasPreservedArch && previewAlignedCardMask == nil)) && stereoCardMode != .off && isSingleSBSInput && effectiveItemPipelineMode.isStereoRestore {
                    hydrateMountContextForCardMountIfNeeded()
                }
            } else if autoAlignOnLoad || forceAutoAlign {
                isLoadedFromPreviewCache = false
                runAutoAlignment()
            } else {
                isProcessing = false
                isLoadedFromPreviewCache = false
                if let savedShift = pendingRestoredWindowShiftX {
                    windowShiftX = savedShift
                    pendingRestoredWindowShiftX = nil
                }
                if let savedSwapped = pendingRestoredIsSwapped {
                    isSwapped = savedSwapped
                    pendingRestoredIsSwapped = nil
                }
                currentItemBaselineSettings = snapshotCurrentItemSettings()
                renderDisplayPreview()
                if ((currentMountContext == nil && cachedMountHint == nil) || (hasPreservedArch && previewAlignedCardMask == nil)) && stereoCardMode != .off && isSingleSBSInput && effectiveItemPipelineMode.isStereoRestore {
                    hydrateMountContextForCardMountIfNeeded()
                }
            }
        }
    }

    func loadSeparateImages(left: URL, right: URL) {
        currentImageLoadTask?.cancel()
        if isWorkbenchMode, let session = activeWorkbenchSession, session.isDirty {
            session.saveCurrentChangesToQueue(applyToMainVM: false)
        }
        captureActiveItemSettingsToFolderMap(force: false)
        if hasUnsavedFolderSettings {
            saveWorkspaceFolderSettings(silent: true)
        }
        imageLoadGeneration += 1
        let gen = imageLoadGeneration

        let activeID = left.path + right.path
        if let prevID = workspaceActiveItemID,
           prevID != activeID,
           workspaceItemStatuses[prevID] == .processing {
            workspaceItemStatuses[prevID] = .idle
        }

        batchCompletionSummary = nil
        if !ViewStereoSettings.shared.keepRecipeAcrossImages {
            resetVintageRestoration(renderPreview: false)
            resetColorization(renderPreview: false)
        }
        clearCardMountTexts()
        workspaceActiveItemID = activeID
        workspaceItemStatuses[activeID] = .processing
        leftURL = left
        rightURL = right
        invalidateOriginalSourcePreviewIfNeeded(for: OriginalSourceIdentity(leftURL: left, rightURL: right))
        isAligned = false
        windowShiftX = 0
        autoOptimalShiftX = 0
        stereoBaselineScale = 1.0
        cardDewarpParams = CardDewarpParams()
        print("[DewarpPersist] reset(reason=loadSeparateImages:\(left.lastPathComponent))")
        clearRecipeUndoHistory()
        itemAutoColorEngineOverride = nil
        clearColorCorrectionCache()
        let restoredFolderSettings = applyFolderItemSettingsBeforeLoad(for: left)
        if restoredFolderSettings == nil {
            applySidecarIfPresent(for: left)
        }
        currentMaskGuideOverride = nil
        pendingRestoredMaskGuideOverride = nil
        isSingleSBSInput = false
        hasPreparedEditPipelineForCurrentItem = true
        isProcessing = true
        statusMessage = "Loading L/R images..."

        currentImageLoadTask = Task {
            let loaded = await Task.detached(priority: .userInitiated) { () -> ([UInt8], [UInt8], Int, Int, [UInt8], [UInt8], Int, Int)? in
                if Task.isCancelled { return nil }
                guard let ingested = StereoMediaIngestor.shared.ingest(
                    leftURL: left,
                    rightURL: right,
                    cardMode: .off,
                    useCoreML: false,
                    interpretation: .forceStereo
                ) else {
                    return nil
                }
                if Task.isCancelled { return nil }
                let (pL, pw, ph) = StereoImageComposer.downsampleForPreview(ingested.leftRGB, width: ingested.width, height: ingested.height, maxDim: Self.previewMaxDimension)
                let (pR, _, _) = StereoImageComposer.downsampleForPreview(ingested.rightRGB, width: ingested.width, height: ingested.height, maxDim: Self.previewMaxDimension)
                return (ingested.leftRGB, ingested.rightRGB, ingested.width, ingested.height, pL, pR, pw, ph)
            }.value

            guard !Task.isCancelled, self.imageLoadGeneration == gen else { return }

            guard let (lRGB, rRGB, lw, lh, pL, pR, pw, ph) = loaded else {
                isProcessing = false
                statusMessage = "Failed to load images."
                return
            }

            rawLeftRGB = lRGB
            rawRightRGB = rRGB
            hasPreservedArch = false
            currentMountContext = nil
        cachedMountHint = nil
            if cardTextMode != .none {
                clearCardMountTexts()
            }
            alignedLeftRGB = nil
            alignedRightRGB = nil
            alignedCardMask = nil
            previewRawLeftRGB = pL
            previewRawRightRGB = pR
            previewAlignedLeftRGB = nil
            previewAlignedRightRGB = nil
            previewAlignedCardMask = nil
            rectifiedPreviewLeftRGB = nil
            rectifiedPreviewRightRGB = nil
            rectifiedPreviewAlphaL = nil
            rectifiedPreviewAlphaR = nil
            previewWidth = pw
            previewHeight = ph
            previewCroppedWidth = pw
            previewCroppedHeight = ph
            imageWidth = lw
            imageHeight = lh
            croppedWidth = lw
            croppedHeight = lh
            isAligned = false
            lastMatches = []
            lastRectResult = nil
            lastDisparitySamples = []
            lastRawSaliencyMap = nil
            windowShiftX = 0
            autoOptimalShiftX = 0
            lastFullResShiftX = 0
            isSwapped = false
            if restoredFolderSettings == nil {
                stereoReconstructionMode = .trueStereo
            }
            originalTrueStereoAlignedL = nil
            originalTrueStereoAlignedR = nil
            clearDepthSynthesisCache()
            statusMessage = "Loaded L/R (\(lw)×\(lh))"
            appliedCardMountConfig = makeCardMountConfig()
            appliedRecipeConfig = currentRecipeConfig
            let forceAutoAlign = pendingForceAutoAlignOnLoad
            pendingForceAutoAlignOnLoad = false
            if autoAlignOnLoad || forceAutoAlign {
                runAutoAlignment()
            } else {
                isProcessing = false
                if let savedShift = pendingRestoredWindowShiftX {
                    windowShiftX = savedShift
                    pendingRestoredWindowShiftX = nil
                }
                if let savedSwapped = pendingRestoredIsSwapped {
                    isSwapped = savedSwapped
                    pendingRestoredIsSwapped = nil
                }
                currentItemBaselineSettings = snapshotCurrentItemSettings()
                renderDisplayPreview()
                if ((currentMountContext == nil && cachedMountHint == nil) || (hasPreservedArch && previewAlignedCardMask == nil)) && stereoCardMode != .off && isSingleSBSInput && effectiveItemPipelineMode.isStereoRestore {
                    hydrateMountContextForCardMountIfNeeded()
                }
            }
        }
    }

    func swapLeftRight() {
        guard !isProcessing else { return }
        pushRecipeUndoSnapshot(actionName: String(localized: "Swap Left / Right"))
        isSwapped.toggle()
        // 左右入れ替えで視差の符号が反転するため、ウィンドウ最適シフトを再計算してバイオレーションを防ぐ
        if isAligned {
            recalculateOptimalWindow()
        } else {
            renderDisplayPreview()
        }
        captureActiveItemSettingsToFolderMap(force: true)
        saveWorkspaceFolderSettings()
        invalidatePreviewCacheForCurrentItem()
        statusMessage = isSwapped ? "Swapped Left/Right" : "Restored Original Left/Right"
    }

    func toggleNegativeInvert() {
        guard !isProcessing else { return }
        pushRecipeUndoSnapshot(actionName: String(localized: "Invert Negative"))
        isNegativeInverted.toggle()
        renderDisplayPreview()
        captureActiveItemSettingsToFolderMap(force: true)
        saveWorkspaceFolderSettings()
        invalidatePreviewCacheForCurrentItem()
        statusMessage = isNegativeInverted ? "Inverted Negative/Positive" : "Restored Original Polarity"
    }

    func resetAlignment() {
        alignedLeftRGB = nil
        alignedRightRGB = nil
        previewAlignedLeftRGB = nil
        previewAlignedRightRGB = nil
        rectifiedPreviewLeftRGB = nil
        rectifiedPreviewRightRGB = nil
        previewCroppedWidth = previewWidth
        previewCroppedHeight = previewHeight
        croppedWidth = imageWidth
        croppedHeight = imageHeight
        isAligned = false
        lastRectResult = nil
        lastDisparitySamples = []
        lastRawSaliencyMap = nil
        windowShiftX = 0
        autoOptimalShiftX = 0
        lastFullResShiftX = 0
        hasWindowViolationRisk = false
        requiresFloatingWindow = false
        maxDisparityPercent = 0
        nearParallaxPercent = 0.0
        farParallaxPercent = 0.0
        verticalRMSE = 0
        inlierCount = 0
        isPseudoscopicSuspected = false
        isStereoMismatchSuspected = false
        stereoQualityWarning = nil
        stereoReportText = "Normal"
        salvageAdvisory = nil
        stereoReconstructionMode = .trueStereo
        originalTrueStereoAlignedL = nil
        originalTrueStereoAlignedR = nil
        clearDepthSynthesisCache()
        statusMessage = "Reset to original images."
        renderDisplayPreview()
    }

    // MARK: - Auto Alignment + Intelligent Window Pipeline

    typealias AlignmentPipelineOutput = StereoAlignmentEngine.Output
    typealias AlignmentPipelineError = StereoAlignmentEngine.PipelineError

    func runAutoAlignment(preserveExistingWindowShift: Bool = false) {
        guard let lRGB = rawLeftRGB, let rRGB = rawRightRGB else {
            isProcessing = false
            return
        }
        let w = imageWidth, h = imageHeight
        let useMask = usePersonMotionMask
        let useSaliency = useAttentionSaliency
        let keepAR = keepOriginalAspectRatio
        let colorMode: StereoAutoColorMode = stereoReconstructionMode.isSingleEyeDepth ? .off : autoColorMode
        let colorEngine = effectiveAutoColorEngine
        let colorStrength = autoColorStrength
        let baselineScale = stereoReconstructionMode.isDepthSynthesized ? 1.0 : stereoBaselineScale
        let releaseRAFT = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
        let removeNoise = effectiveRemoveUnilateralNoise
        let preserveArch = hasPreservedArch
        let mountCtx = currentMountContext
        let isCardSource = preserveArch || (mountCtx != nil)
        let renderer = metalRenderer
        let preserveShift = preserveExistingWindowShift
        let preservedSingleEyeSide = stereoReconstructionMode.activeSide

        isProcessing = true
        statusMessage = "Aligning & analyzing stereo window..."

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                StereoAlignmentEngine.executeAlignmentPipeline(
                    lRGB: lRGB,
                    rRGB: rRGB,
                    width: w,
                    height: h,
                    useMask: useMask,
                    useSaliency: useSaliency,
                    keepAR: keepAR,
                    colorMode: colorMode,
                    colorEngine: colorEngine,
                    colorStrength: colorStrength,
                    baselineScale: baselineScale,
                    releaseRAFTAfterInference: releaseRAFT,
                    removeNoise: removeNoise,
                    preserveArch: preserveArch,
                    isCardSource: isCardSource,
                    mountContext: mountCtx,
                    renderer: renderer
                )
            }.value

            switch result {
            case .failure(let err):
                isProcessing = false
                let errMsg: String
                switch err {
                case .notEnoughMatches(let count):
                    errMsg = "Not enough feature matches (\(count))."
                case .rectificationFailed:
                    errMsg = "Rectification failed to converge."
                case .projectionFailed:
                    errMsg = "Failed to project bounding corners."
                case .noValidInteriorRect:
                    errMsg = "No valid interior rectangle found."
                case .metalWarpFailed:
                    errMsg = "Metal warp failed."
                }
                statusMessage = errMsg
                if let activeID = workspaceActiveItemID {
                    workspaceItemStatuses[activeID] = .failed(errMsg)
                }
            case .success(let out):
                applyAlignmentOutput(
                    out,
                    preserveExistingWindowShift: preserveShift,
                    preservedSingleEyeSide: preservedSingleEyeSide
                )
            }
        }
    }

    struct DewarpRealignOutcome {
        let dewarpedContext: StereoCardSegmenter.OriginalCardMountContext
        let preservedBaseContext: StereoCardSegmenter.OriginalCardMountContext
        let dewarpedMaskL: [Bool]
        let dewarpedProbL: [Float]
        let dewarpedMaskR: [Bool]
        let dewarpedProbR: [Float]
        let dewarpedMaskW: Int
        let dewarpedMaskH: Int
        let outWidth: Int
        let outHeight: Int
        let verticalRMSE: Double
        let nearPct: Double
        let farPct: Double
    }

    /// ワークベンチから Stage 0.5（Dewarp）を非破壊適用して左右印画紙を再切り出し＋7-DoF 再整準まで完了待機する
    func applyDewarpAndRealign(
        baseContext: StereoCardSegmenter.OriginalCardMountContext,
        dewarpParams: CardDewarpParams,
        maskGuideOverride: FolderMaskGuideOverride? = nil,
        preferredArchParams: StereoCardSegmenter.ArchShapeParams? = nil,
        preferredInsetRatio: Double = 0.006,
        preserveExistingWindowShift: Bool = false
    ) async -> DewarpRealignOutcome? {
        let extMode: StereoCardCropper.ExtractionMode = (stereoCardMode == .keepArchBlack) ? .keepArchBlack : .cropInner
        let activeDewarp = dewarpParams.normalizedForPersistence
        let sourceURL = leftURL
        let useMask = usePersonMotionMask
        let useSaliency = useAttentionSaliency
        let keepAR = keepOriginalAspectRatio
        let colorMode: StereoAutoColorMode = stereoReconstructionMode.isSingleEyeDepth ? .off : autoColorMode
        let colorEngine = effectiveAutoColorEngine
        let colorStrength = autoColorStrength
        let baselineScale = stereoReconstructionMode.isDepthSynthesized ? 1.0 : stereoBaselineScale
        let releaseRAFT = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
        let removeNoise = effectiveRemoveUnilateralNoise
        let renderer = metalRenderer
        let preservedSingleEyeSide = stereoReconstructionMode.activeSide

        isProcessing = true
        statusMessage = activeDewarp != nil ? "Applying Dewarp & re-aligning..." : "Restoring original card & re-aligning..."

        let processed = await Task.detached(priority: .userInitiated) { () -> (
            crop: StereoCardCropper.CropResult,
            dewarpedCtx: StereoCardSegmenter.OriginalCardMountContext,
            preservedCtx: StereoCardSegmenter.OriginalCardMountContext,
            maskL: [Bool], probL: [Float], maskR: [Bool], probR: [Float], mw: Int, mh: Int,
            prevL: ([UInt8], Int, Int), prevR: ([UInt8], Int, Int),
            alignRes: Result<AlignmentPipelineOutput, AlignmentPipelineError>
        )? in
            guard let resDew = StereoCardSegmenter.shared.applyDewarpAndFinalizePair(
                baseContext: baseContext,
                dewarpParams: activeDewarp,
                maskGuideOverride: maskGuideOverride,
                preferredArchParams: preferredArchParams,
                preferredInsetRatio: preferredInsetRatio,
                mode: extMode
            ) else {
                return nil
            }
            let crop = resDew.cropResult
            let prevL = StereoImageComposer.downsampleForPreview(crop.leftRGB, width: crop.width, height: crop.height, maxDim: Self.previewMaxDimension)
            let prevR = StereoImageComposer.downsampleForPreview(crop.rightRGB, width: crop.width, height: crop.height, maxDim: Self.previewMaxDimension)
            let alignRes = StereoAlignmentEngine.executeAlignmentPipeline(
                lRGB: crop.leftRGB,
                rRGB: crop.rightRGB,
                width: crop.width,
                height: crop.height,
                useMask: useMask,
                useSaliency: useSaliency,
                keepAR: keepAR,
                colorMode: colorMode,
                colorEngine: colorEngine,
                colorStrength: colorStrength,
                baselineScale: baselineScale,
                releaseRAFTAfterInference: releaseRAFT,
                removeNoise: removeNoise,
                preserveArch: crop.preservedArch,
                isCardSource: true,
                mountContext: resDew.preservedBaseContext,
                renderer: renderer
            )
            return (
                crop,
                resDew.dewarpedContext,
                resDew.preservedBaseContext,
                resDew.dewarpedMaskL, resDew.dewarpedProbL,
                resDew.dewarpedMaskR, resDew.dewarpedProbR,
                resDew.dewarpedMaskW, resDew.dewarpedMaskH,
                prevL, prevR, alignRes
            )
        }.value

        guard self.leftURL == sourceURL, let processed else {
            isProcessing = false
            return nil
        }

        let crop = processed.crop
        currentMountContext = processed.preservedCtx
        hasPreservedArch = crop.preservedArch
        rawLeftRGB = crop.leftRGB
        rawRightRGB = crop.rightRGB
        imageWidth = crop.width
        imageHeight = crop.height
        previewRawLeftRGB = processed.prevL.0
        previewRawRightRGB = processed.prevR.0
        previewWidth = processed.prevL.1
        previewHeight = processed.prevL.2
        alignedLeftRGB = nil
        alignedRightRGB = nil
        alignedCardMask = nil
        previewAlignedLeftRGB = nil
        previewAlignedRightRGB = nil
        previewAlignedCardMask = nil
        rectifiedPreviewLeftRGB = nil
        rectifiedPreviewRightRGB = nil
        rectifiedPreviewAlphaL = nil
        rectifiedPreviewAlphaR = nil
        originalTrueStereoAlignedL = nil
        originalTrueStereoAlignedR = nil
        clearDepthSynthesisCache()
        clearColorCorrectionCache()

        switch processed.alignRes {
        case .failure:
            isProcessing = false
            return nil
        case .success(let out):
            applyAlignmentOutput(
                out,
                preserveExistingWindowShift: preserveExistingWindowShift,
                preservedSingleEyeSide: preservedSingleEyeSide
            )
            invalidatePreviewCacheForCurrentItem()
            let alignedAR = Double(out.cw) / Double(max(1, out.ch))
            let rp = out.rectRes.params
            print(String(
                format: "[DewarpApply] 7dof aligned=(%dx%d ar=%.3f) params=(rollL=%.4f, rollR=%.4f, logScale=%.4f, kxL=%.4f, kxR=%.4f, ky=%.4f) vRMSE=%.3fpx optShiftX=%.1fpx appliedShiftX=%.1fpx parallax=(%+.2f%% ~ %+.2f%%, total=%.2f%%)",
                out.cw, out.ch, alignedAR,
                rp.rollL, rp.rollR, rp.logScale, rp.keystoneXL, rp.keystoneXR, rp.keystoneY,
                out.rectRes.verticalRMSEPixels,
                out.windowDecision.optimalShiftX,
                windowShiftX,
                out.nearPct, out.farPct, out.dispRangePct
            ))
            return DewarpRealignOutcome(
                dewarpedContext: processed.dewarpedCtx,
                preservedBaseContext: processed.preservedCtx,
                dewarpedMaskL: processed.maskL,
                dewarpedProbL: processed.probL,
                dewarpedMaskR: processed.maskR,
                dewarpedProbR: processed.probR,
                dewarpedMaskW: processed.mw,
                dewarpedMaskH: processed.mh,
                outWidth: out.cw,
                outHeight: out.ch,
                verticalRMSE: out.rectRes.verticalRMSEPixels,
                nearPct: out.nearPct,
                farPct: out.farPct
            )
        }
    }

    private func applyAlignmentOutput(
        _ out: AlignmentPipelineOutput,
        preserveExistingWindowShift: Bool = false,
        preservedSingleEyeSide: StereoSingleEyeSide? = nil
    ) {
        alignedLeftRGB = out.warpedL
        alignedRightRGB = out.warpedR
        alignedCardMask = out.warpedCardMask
        alignedPreColorLeftRGB = out.preColorWarpedL
        alignedPreColorRightRGB = out.preColorWarpedR
        alignedPreBaselineLeftRGB = out.preBaselineWarpedL
        alignedPreBaselineRightRGB = out.preBaselineWarpedR
        croppedWidth = out.cw
        croppedHeight = out.ch
        previewAlignedLeftRGB = out.prevWarpedL
        previewAlignedRightRGB = out.prevWarpedR
        previewAlignedCardMask = out.prevWarpedCardMask
        previewPreColorLeftRGB = out.preColorPrevL
        previewPreColorRightRGB = out.preColorPrevR
        previewPreBaselineLeftRGB = out.preBaselinePrevL
        previewPreBaselineRightRGB = out.preBaselinePrevR
        previewCroppedWidth = out.prevCW
        previewCroppedHeight = out.prevCH
        storeCachedRAFTFlow(out.raftFlowForColor, refWidth: out.cw, refHeight: out.ch, refWindowShiftX: out.colorCorrectionRefShiftX)
        latestRAFTDisparityAnalysis = out.raftDisparityAnalysis
        cachedColorCorrectionModel = out.colorCorrectionModel
        cachedColorCorrectionRefShiftX = out.colorCorrectionRefShiftX
        lastFullResColorMode = (preservedSingleEyeSide != nil) ? .off : autoColorMode
        lastFullResColorEngine = effectiveAutoColorEngine
        lastFullResColorStrength = autoColorStrength
        lastFullResBaselineScale = out.appliedBaselineScale
        rectifiedPreviewLeftRGB = out.rectPrevL
        rectifiedPreviewRightRGB = out.rectPrevR
        rectifiedPreviewAlphaL = out.rectPrevAlphaL
        rectifiedPreviewAlphaR = out.rectPrevAlphaR
        rectifiedPreviewWidth = out.rectPrevW
        rectifiedPreviewHeight = out.rectPrevH
        isAligned = true
        lastMatches = out.matches
        lastRectResult = out.rectRes
        lastCommonPolygon = out.commonPoly
        lastDisparitySamples = out.samples
        lastDenseEdgeSamples = out.denseEdgeSamples
        lastRawSaliencyMap = out.saliencyMap
        matchCount = out.matches.count
        inlierCount = out.rectRes.inlierCount
        verticalRMSE = out.rectRes.verticalRMSEPixels
        processingTimeMs = out.elapsedMs
        autoOptimalShiftX = out.windowDecision.optimalShiftX
        var shouldPersistAdjustedShift = false
        let didRestoreCustomShift: Bool
        if let userDelta = pendingPreservedUserWindowDelta {
            pendingPreservedUserWindowDelta = nil
            let adjusted = max(-300.0, min(300.0, out.windowDecision.optimalShiftX + userDelta))
            windowShiftX = adjusted
            didRestoreCustomShift = abs(adjusted - out.windowDecision.optimalShiftX) > 1e-4
            shouldPersistAdjustedShift = true
        } else if let savedShift = pendingRestoredWindowShiftX {
            windowShiftX = savedShift
            pendingRestoredWindowShiftX = nil
            didRestoreCustomShift = abs(savedShift - out.windowDecision.optimalShiftX) > 1e-4
        } else if preserveExistingWindowShift {
            // 既存の手動シフト値を厳格に維持（自動推定 optTx で勝手に上書きしない）
            didRestoreCustomShift = true
        } else {
            windowShiftX = out.windowDecision.optimalShiftX
            didRestoreCustomShift = false
        }
        lastFullResShiftX = out.windowDecision.optimalShiftX
        lastFullResRemoveNoise = effectiveRemoveUnilateralNoise
        hasWindowViolationRisk = out.windowDecision.hasWindowViolationRisk
        requiresFloatingWindow = out.windowDecision.requiresFloatingWindow
        let appliedDiv = max(0.50, out.appliedBaselineScale)
        baseMaxDisparityPercent = out.dispRangePct / appliedDiv
        baseNearParallaxPercent = out.nearPct / appliedDiv
        baseFarParallaxPercent = out.farPct / appliedDiv
        maxDisparityPercent = out.dispRangePct
        nearParallaxPercent = out.nearPct
        farParallaxPercent = out.farPct
        isPseudoscopicSuspected = out.isPseudoscopicSuspected
        isStereoMismatchSuspected = out.isStereoMismatchSuspected
        stereoQualityWarning = out.stereoQualityWarning
        stereoReportText = out.stereoReportText
        salvageAdvisory = out.salvageAdvisory
        stereoReconstructionMode = .trueStereo
        if let savedSwapped = pendingRestoredIsSwapped {
            isSwapped = savedSwapped
            pendingRestoredIsSwapped = nil
        } else if !preserveExistingWindowShift && out.isPseudoscopicSuspected && ViewStereoSettings.shared.autoSwapPseudoscopic {
            isSwapped = true
        }
        if let disp = out.raftDisparityAnalysis, disp.isSwapped != isSwapped {
            _ = refreshRAFTDisparityMetricsIfAvailable()
        }
        isProcessing = false
        if let warn = out.stereoQualityWarning {
            statusMessage = String(format: "Aligned in %.1f ms | vRMSE: %.3f px  %@", out.elapsedMs, out.rectRes.verticalRMSEPixels, warn)
            if let activeID = workspaceActiveItemID {
                workspaceItemStatuses[activeID] = .warning(warn)
            }
        } else {
            statusMessage = String(format: "Aligned in %.1f ms | vRMSE: %.3f px", out.elapsedMs, out.rectRes.verticalRMSEPixels)
            if let activeID = workspaceActiveItemID {
                workspaceItemStatuses[activeID] = .completed
            }
        }
        currentItemBaselineSettings = snapshotCurrentItemSettings()
        if shouldPersistAdjustedShift {
            captureActiveItemSettingsToFolderMap(force: true)
            saveWorkspaceFolderSettings(silent: true)
        }
        if let side = preservedSingleEyeSide {
            convertSingleEyeToDepth3D(side: side)
            return
        }
        if didRestoreCustomShift {
            applyManualWindowShift()
        } else {
            renderDisplayPreview()
        }

        if !didRestoreCustomShift,
           !isWorkbenchMode,
           !stereoReconstructionMode.isSingleEyeDepth,
           let root = workspaceRootFolder,
           let url = leftURL,
           let relKey = WorkspaceFolderSettingsStore.relativeKey(for: url, in: root) {
            var meta = StereoPreviewCache.Metadata(
                width: out.prevCW,
                height: out.prevCH,
                windowShiftX: windowShiftX,
                isSwapped: isSwapped,
                preservedArch: hasPreservedArch,
                verticalRMSE: out.rectRes.verticalRMSEPixels,
                disparityRangePercent: out.dispRangePct,
                nearParallaxPercent: out.nearPct,
                farParallaxPercent: out.farPct,
                hasWindowViolationRisk: out.windowDecision.hasWindowViolationRisk,
                savedAt: Date(),
                recipeSignature: currentPreviewCacheRecipeSignature()
            )
            meta.applyMountContext(currentMountContext)
            let pL = out.prevWarpedL
            let pR = out.prevWarpedR
            Task.detached(priority: .utility) {
                StereoPreviewCache.save(folderURL: root, relKey: relKey, leftRGB: pL, rightRGB: pR, cardMask: out.prevWarpedCardMask, metadata: meta)
            }
        }
    }

    /// Vision Saliency Subject Priority トグル変更時にウィンドウ最適値を再計算・適用
    func recalculateOptimalWindow() {
        if stereoReconstructionMode.isDepthSynthesized {
            reapplyDepthSynthesis()
            return
        }
        guard isAligned, let rectRes = lastRectResult, !lastMatches.isEmpty else { return }
        let w = Double(imageWidth), h = Double(imageHeight)
        let useSaliency = useAttentionSaliency
        let salMap = lastRawSaliencyMap

        var updatedSamples: [DisparitySample] = []
        updatedSamples.reserveCapacity(rectRes.inlierCount)
        for m in lastMatches where m.isInlier {
            if let qL = HomographyGeometry.project(SIMD2(m.x1, m.y1), by: rectRes.homographyLeftPixel),
               let qR = HomographyGeometry.project(SIMD2(m.x2, m.y2), by: rectRes.homographyRightPixel) {
                let parallax = qR.x - qL.x
                let rawSal = salMap?.sample(atPixelX: m.x1, pixelY: m.y1, imageWidth: w, imageHeight: h) ?? 0.5
                let sal = useSaliency ? max(0.05, rawSal) : 0.5
                updatedSamples.append(DisparitySample(x: qL.x, y: qL.y, parallax: parallax, saliency: sal, foregroundWeight: 0.7))
            }
        }
        lastDisparitySamples = updatedSamples + lastDenseEdgeSamples
        let isCardSource = hasPreservedArch || (currentMountContext != nil)
        let winOpts = StereoWindowOptimizer.makeWindowOptimizationOptions(preserveArch: hasPreservedArch || isCardSource)
        // スワップ中はユーザーが見る視差が符号反転 (-p) になるため、反転視差で最適化し、実シフトは符号を戻す
        let solveSamples = isSwapped
            ? lastDisparitySamples.map { DisparitySample(x: $0.x, y: $0.y, parallax: -$0.parallax, saliency: $0.saliency, foregroundWeight: $0.foregroundWeight) }
            : lastDisparitySamples
        let solved = StereoWindowOptimizer.resolveWindowDecision(samples: solveSamples, width: w, height: h, preserveArch: hasPreservedArch, isCardSource: isCardSource, options: winOpts)
        let optTx = isSwapped ? -solved.optimalShiftX : solved.optimalShiftX
        hasWindowViolationRisk = solved.hasWindowViolationRisk
        requiresFloatingWindow = solved.requiresFloatingWindow
        autoOptimalShiftX = optTx
        if let savedShift = pendingRestoredWindowShiftX {
            windowShiftX = savedShift
            pendingRestoredWindowShiftX = nil
        } else {
            windowShiftX = optTx
        }
        if let savedSwapped = pendingRestoredIsSwapped {
            isSwapped = savedSwapped
            pendingRestoredIsSwapped = nil
        }
        applyManualWindowShift()
    }

    // MARK: - Single-Eye 2D-3D Depth Conversion (救済 3D コンバージョン)

    /// 選択された片側画像から AI 深度推定 ＆ DIBR により高品質な 3D ステレオペアを生成・適用
    func convertSingleEyeToDepth3D(side: StereoSingleEyeSide) {
        guard isAligned || hasLoadedImages else { return }
        clearColorCorrectionCache()

        // 1. 初回変換時、元の True Stereo ペアをバックアップ
        if !stereoReconstructionMode.isSingleEyeDepth {
            originalTrueStereoAlignedL = alignedLeftRGB
            originalTrueStereoAlignedR = alignedRightRGB
            originalTrueStereoCW = croppedWidth
            originalTrueStereoCH = croppedHeight
            originalTrueStereoPrevWarpedL = previewAlignedLeftRGB
            originalTrueStereoPrevWarpedR = previewAlignedRightRGB
            originalTrueStereoPrevCW = previewCroppedWidth
            originalTrueStereoPrevCH = previewCroppedHeight
            originalTrueStereoWindowShiftX = windowShiftX
            originalTrueStereoMaxDisparityPercent = maxDisparityPercent
        }

        // 2. ソース画像の決定: 台紙から切り出された無歪み 100% 画角 (rawLeftRGB / rawRightRGB) を最優先
        // なければ整準済み画像 (alignedLeftRGB / alignedRightRGB) を使用
        let sourceRGB: [UInt8]
        let srcW: Int
        let srcH: Int
        if side == .left {
            if let rawL = rawLeftRGB, imageWidth > 0, imageHeight > 0 {
                sourceRGB = rawL; srcW = imageWidth; srcH = imageHeight
            } else if let alL = alignedLeftRGB, croppedWidth > 0, croppedHeight > 0 {
                sourceRGB = alL; srcW = croppedWidth; srcH = croppedHeight
            } else { return }
        } else {
            if let rawR = rawRightRGB, imageWidth > 0, imageHeight > 0 {
                sourceRGB = rawR; srcW = imageWidth; srcH = imageHeight
            } else if let alR = alignedRightRGB, croppedWidth > 0, croppedHeight > 0 {
                sourceRGB = alR; srcW = croppedWidth; srcH = croppedHeight
            } else { return }
        }

        isProcessing = true
        statusMessage = String(localized: "Estimating Depth & Generating 3D Stereo Pair...")

        let samples = lastDisparitySamples
        let targetDispPct = virtualDepthBasePercent
        let gamma = depthGamma
        let useSaliency = useAttentionSaliency
        let preserveArch = hasPreservedArch
        let existingSalMap = lastRawSaliencyMap
        let preferredEngine = ViewStereoSettings.shared.preferredDepthEngine
        let releaseAfter = ViewStereoSettings.shared.releaseAIModelsAfterGeneration

        Task {
            let synth = ViewStereoDepthSynthesizer.shared
            // AI 深度推論（優先エンジン＋自動メモリ解放設定を適用）
            guard let depthRes = synth.estimateDisparity(
                rgb: sourceRGB,
                width: srcW,
                height: srcH,
                preferredEngine: preferredEngine,
                releaseAfterInference: releaseAfter
            ) else {
                await MainActor.run {
                    self.isProcessing = false
                    self.statusMessage = String(localized: "Depth estimation failed.")
                }
                return
            }

            // 実測視差サンプルによる較正（サンプルが十分あれば）
            var dispMap = depthRes.disparity
            if !samples.isEmpty {
                dispMap = ViewStereoDepthSynthesizer.calibrateWithSparseStereo(
                    disparityMap: dispMap,
                    depthW: depthRes.width,
                    depthH: depthRes.height,
                    sparseSamples: samples,
                    imageWidth: Double(srcW),
                    imageHeight: Double(srcH)
                )
            }

            var salMap = existingSalMap
            if salMap == nil && useSaliency,
               let cgImg = ViewStereoDepthSynthesizer.createCGImage(from: sourceRGB, width: srcW, height: srcH) {
                salMap = try? VisionAnalyzer.extractAttentionSaliency(from: cgImg)
            }

            // ステレオウィンドウ自動最適化（エッジ飛び出し防止）
            let winSetup = StereoWindowOptimizer.computeDepthWindowSetup(
                disparityMap: dispMap,
                depthW: depthRes.width,
                depthH: depthRes.height,
                imageWidth: srcW,
                imageHeight: srcH,
                targetDisparityPercent: targetDispPct,
                depthGamma: gamma,
                saliencyMap: salMap,
                useSaliency: useSaliency,
                preserveArch: preserveArch
            )

            // DIBR 対称ワーピングによるフル解像度ステレオペア合成（ROI タイル高解像度 LaMa ＋ Color Unmixing 有効）
            let (fullL, fullR) = synth.synthesizeStereoPair(
                baseRGB: sourceRGB,
                width: srcW,
                height: srcH,
                disparityMap: dispMap,
                depthW: depthRes.width,
                depthH: depthRes.height,
                targetDisparityPercent: targetDispPct,
                depthGamma: gamma,
                focusRatio: winSetup.focusRatio,
                highResCleanPlate: true
            )
            if releaseAfter {
                synth.releaseCachedModels()
            }

            // プレビュー用軽量バッファ（最大長辺 previewMaxDimension = 1440）の生成
            let prevScale = min(1.0, Double(Self.previewMaxDimension) / Double(max(srcW, srcH)))
            let prevW = max(1, Int(Double(srcW) * prevScale))
            let prevH = max(1, Int(Double(srcH) * prevScale))
            let prevL = ViewStereoDepthSynthesizer.resizeRGB(fullL, width: srcW, height: srcH, targetWidth: prevW, targetHeight: prevH)
            let prevR = ViewStereoDepthSynthesizer.resizeRGB(fullR, width: srcW, height: srcH, targetWidth: prevW, targetHeight: prevH)

            await MainActor.run {
                self.cachedBaseSideRGB = sourceRGB
                self.cachedBaseW = srcW
                self.cachedBaseH = srcH
                self.cachedDisparityMap = dispMap
                self.cachedDepthW = depthRes.width
                self.cachedDepthH = depthRes.height
                self.cachedSynthFullLeftRGB = fullL
                self.cachedSynthFullRightRGB = fullR
                if let salMap {
                    self.lastRawSaliencyMap = salMap
                }

                self.alignedLeftRGB = fullL
                self.alignedRightRGB = fullR
                self.croppedWidth = srcW
                self.croppedHeight = srcH
                self.previewAlignedLeftRGB = prevL
                self.previewAlignedRightRGB = prevR
                self.previewCroppedWidth = prevW
                self.previewCroppedHeight = prevH
                self.rectifiedPreviewLeftRGB = prevL
                self.rectifiedPreviewRightRGB = prevR
                self.rectifiedPreviewWidth = prevW
                self.rectifiedPreviewHeight = prevH

                self.stereoReconstructionMode = .singleEyeDepth(side)
                if let url = self.leftURL, let key = self.currentFolderItemKey(for: url) {
                    self.browserStore.itemReconstructionModes[key] = .singleEyeDepth(side)
                }
                self.isSwapped = false
                self.lastDisparitySamples = winSetup.samples
                self.windowShiftX = 0.0
                self.autoOptimalShiftX = 0.0
                self.lastFullResShiftX = 0.0
                self.hasWindowViolationRisk = winSetup.hasWindowViolationRisk
                self.requiresFloatingWindow = winSetup.requiresFloatingWindow
                self.maxDisparityPercent = winSetup.dispRangePct
                self.nearParallaxPercent = winSetup.nearPct
                self.farParallaxPercent = winSetup.farPct
                self.isProcessing = false
                self.statusMessage = String(format: String(localized: "3D Conversion Done (%@) | Disp: %.1f%% | %.0f ms"), depthRes.engineName, targetDispPct, depthRes.elapsedMs)
                self.renderDisplayPreview()
            }
        }
    }

    /// 2D 写真（フル画角）から AI 深度推定 + DIBR により 3D ステレオペアを生成する
    func convertFullFrame2DToDepth3D(rgb sourceRGB: [UInt8], width srcW: Int, height srcH: Int) {
        isProcessing = true
        statusMessage = String(localized: "2D photo detected — Estimating depth & converting to 3D...")

        let targetDispPct = virtualDepthBasePercent
        let gamma = depthGamma
        let useSaliency = useAttentionSaliency
        let preserveArch = hasPreservedArch
        let preferredEngine = ViewStereoSettings.shared.preferredDepthEngine
        let releaseAfter = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
        let activeID = workspaceActiveItemID

        Task {
            let synth = ViewStereoDepthSynthesizer.shared
            guard let depthRes = synth.estimateDisparity(
                rgb: sourceRGB,
                width: srcW,
                height: srcH,
                preferredEngine: preferredEngine,
                releaseAfterInference: releaseAfter
            ) else {
                await MainActor.run {
                    self.isProcessing = false
                    self.statusMessage = String(localized: "Depth estimation failed.")
                    if let activeID {
                        self.workspaceItemStatuses[activeID] = .failed("Depth estimation failed")
                    }
                }
                return
            }

            var salMap: NormalizedFloatMap? = nil
            if useSaliency,
               let cgImg = ViewStereoDepthSynthesizer.createCGImage(from: sourceRGB, width: srcW, height: srcH) {
                salMap = try? VisionAnalyzer.extractAttentionSaliency(from: cgImg)
            }

            let winSetup = StereoWindowOptimizer.computeDepthWindowSetup(
                disparityMap: depthRes.disparity,
                depthW: depthRes.width,
                depthH: depthRes.height,
                imageWidth: srcW,
                imageHeight: srcH,
                targetDisparityPercent: targetDispPct,
                depthGamma: gamma,
                saliencyMap: salMap,
                useSaliency: useSaliency,
                preserveArch: preserveArch
            )

            let (fullL, fullR) = synth.synthesizeStereoPair(
                baseRGB: sourceRGB,
                width: srcW,
                height: srcH,
                disparityMap: depthRes.disparity,
                depthW: depthRes.width,
                depthH: depthRes.height,
                targetDisparityPercent: targetDispPct,
                depthGamma: gamma,
                focusRatio: winSetup.focusRatio,
                highResCleanPlate: true
            )
            if releaseAfter {
                synth.releaseCachedModels()
            }

            let prevScale = min(1.0, Double(Self.previewMaxDimension) / Double(max(srcW, srcH)))
            let prevW = max(1, Int(Double(srcW) * prevScale))
            let prevH = max(1, Int(Double(srcH) * prevScale))
            let prevL = ViewStereoDepthSynthesizer.resizeRGB(fullL, width: srcW, height: srcH, targetWidth: prevW, targetHeight: prevH)
            let prevR = ViewStereoDepthSynthesizer.resizeRGB(fullR, width: srcW, height: srcH, targetWidth: prevW, targetHeight: prevH)

            await MainActor.run {
                self.cachedBaseSideRGB = sourceRGB
                self.cachedBaseW = srcW
                self.cachedBaseH = srcH
                self.cachedDisparityMap = depthRes.disparity
                self.cachedDepthW = depthRes.width
                self.cachedDepthH = depthRes.height
                self.cachedSynthFullLeftRGB = fullL
                self.cachedSynthFullRightRGB = fullR
                self.lastRawSaliencyMap = salMap

                self.alignedLeftRGB = fullL
                self.alignedRightRGB = fullR
                self.croppedWidth = srcW
                self.croppedHeight = srcH
                self.previewAlignedLeftRGB = prevL
                self.previewAlignedRightRGB = prevR
                self.previewCroppedWidth = prevW
                self.previewCroppedHeight = prevH
                self.rectifiedPreviewLeftRGB = prevL
                self.rectifiedPreviewRightRGB = prevR
                self.rectifiedPreviewWidth = prevW
                self.rectifiedPreviewHeight = prevH

                self.isAligned = true
                self.stereoReconstructionMode = .fullFrame2DDepth
                if let savedSwapped = self.pendingRestoredIsSwapped {
                    self.isSwapped = savedSwapped
                    self.pendingRestoredIsSwapped = nil
                } else {
                    self.isSwapped = false
                }
                self.lastDisparitySamples = winSetup.samples
                let didRestoreShift: Bool
                if let savedShift = self.pendingRestoredWindowShiftX {
                    self.windowShiftX = savedShift
                    self.pendingRestoredWindowShiftX = nil
                    didRestoreShift = abs(savedShift) > 1e-4
                } else {
                    self.windowShiftX = 0.0
                    didRestoreShift = false
                }
                self.autoOptimalShiftX = 0.0
                self.lastFullResShiftX = 0.0
                self.hasWindowViolationRisk = winSetup.hasWindowViolationRisk
                self.requiresFloatingWindow = winSetup.requiresFloatingWindow
                self.maxDisparityPercent = winSetup.dispRangePct
                self.nearParallaxPercent = winSetup.nearPct
                self.farParallaxPercent = winSetup.farPct
                self.verticalRMSE = 0.0
                self.lastDepthEngineLabel = depthRes.engineName
                self.lastDepthInferenceMs = depthRes.elapsedMs
                self.isProcessing = false
                self.statusMessage = String(format: String(localized: "2D→3D Conversion Done (%@) | Disp: %.1f%% | %.0f ms"), depthRes.engineName, targetDispPct, depthRes.elapsedMs)
                if let activeID {
                    self.workspaceItemStatuses[activeID] = .aiConverted("2D→3D")
                }
                self.currentItemBaselineSettings = self.snapshotCurrentItemSettings()
                if didRestoreShift {
                    self.applyManualWindowShift()
                } else {
                    self.renderDisplayPreview()
                }
            }
        }
    }

    /// 単一画像が SBS ステレオ画像ではなく通常の 2D 写真であるかを多段階で自動判定する
    nonisolated static func detectIs2DPhoto(rgb: [UInt8], width fw: Int, height fh: Int) -> Bool {
        guard fw >= 64, fh >= 32, rgb.count >= fw * fh * 3 else { return true }
        let aspect = Double(fw) / Double(fh)
        // 縦長・正方形（< 1.15）は SBS の可能性がないため即 2D 判定
        if aspect < 1.15 {
            return true
        }

        let halfW = fw / 2
        var leftHalf = [UInt8](repeating: 0, count: halfW * fh * 3)
        var rightHalf = [UInt8](repeating: 0, count: halfW * fh * 3)
        for y in 0..<fh {
            let srcRow = y * fw * 3
            let dstRow = y * halfW * 3
            leftHalf[dstRow..<(dstRow + halfW * 3)] = rgb[srcRow..<(srcRow + halfW * 3)]
            rightHalf[dstRow..<(dstRow + halfW * 3)] = rgb[(srcRow + halfW * 3)..<(srcRow + halfW * 6)]
        }

        // 1. 左右半分の低解像度 SIFT 特徴点一致を評価（SBS / ハーフSBS なら水平一致が多数発生）
        let (sL, sw, sh) = StereoImageComposer.downsampleForPreview(leftHalf, width: halfW, height: fh, maxDim: 320)
        let (sR, _, _) = StereoImageComposer.downsampleForPreview(rightHalf, width: halfW, height: fh, maxDim: 320)
        let matches = SiftFeatureMatcher.detectAndMatch(leftRGB: sL, rightRGB: sR, width: sw, height: sh)
        let dyTol = max(12.0, Double(sh) * 0.08)
        let dxTol = max(24.0, Double(sw) * 0.28)
        let horizMatches = matches.filter {
            abs($0.y2 - $0.y1) <= dyTol && abs($0.x2 - $0.x1) <= dxTol
        }
        if horizMatches.count >= 10 {
            return false // SBS と判定
        }

        // 2. 低テクスチャ時の補助判定：中央境界 (x = halfW) の垂直スパイク + 左右 NCC 相関
        let midX = halfW
        let stepY = max(1, fh / 128)
        var seamDiff = 0.0
        var neighborDiff = 0.0
        var seamSamples = 0
        let offset = max(4, min(16, fw / 60))

        func lumaAt(_ x: Int, _ y: Int) -> Double {
            let idx = (y * fw + x) * 3
            return Double(rgb[idx]) * 0.299 + Double(rgb[idx + 1]) * 0.587 + Double(rgb[idx + 2]) * 0.114
        }

        var y = 0
        while y < fh {
            if midX - 2 >= 0 && midX + 2 < fw {
                seamDiff += abs(lumaAt(midX - 1, y) - lumaAt(midX + 1, y))
                let lX = max(1, midX - offset)
                let rX = min(fw - 2, midX + offset)
                neighborDiff += 0.5 * (abs(lumaAt(lX - 1, y) - lumaAt(lX + 1, y)) + abs(lumaAt(rX - 1, y) - lumaAt(rX + 1, y)))
                seamSamples += 1
            }
            y += stepY
        }

        let avgSeam = seamSamples > 0 ? seamDiff / Double(seamSamples) : 0.0
        let avgNeigh = seamSamples > 0 ? max(1.0, neighborDiff / Double(seamSamples)) : 1.0
        let spikeRatio = avgSeam / avgNeigh

        // 左右低解像度 NCC
        let n = sw * sh
        var sumL = 0.0, sumR = 0.0
        for i in 0..<n {
            let idx = i * 3
            sumL += Double(sL[idx]) * 0.299 + Double(sL[idx + 1]) * 0.587 + Double(sL[idx + 2]) * 0.114
            sumR += Double(sR[idx]) * 0.299 + Double(sR[idx + 1]) * 0.587 + Double(sR[idx + 2]) * 0.114
        }
        let meanL = sumL / Double(max(1, n))
        let meanR = sumR / Double(max(1, n))
        var cov = 0.0, varL = 0.0, varR = 0.0
        for i in 0..<n {
            let idx = i * 3
            let l = (Double(sL[idx]) * 0.299 + Double(sL[idx + 1]) * 0.587 + Double(sL[idx + 2]) * 0.114) - meanL
            let r = (Double(sR[idx]) * 0.299 + Double(sR[idx + 1]) * 0.587 + Double(sR[idx + 2]) * 0.114) - meanR
            cov += l * r
            varL += l * l
            varR += r * r
        }
        let ncc = (varL > 0 && varR > 0) ? (cov / sqrt(varL * varR)) : 0.0

        if spikeRatio >= 2.2 && ncc >= 0.35 {
            return false // ハーフSBS等の境界ありステレオと判定
        }

        return true
    }

    /// 深度マップキャッシュを用いたリアルタイム高速再ワーピング（スライダー操作時）
    func reapplyDepthSynthesis() {
        guard stereoReconstructionMode.isDepthSynthesized,
              let dispMap = cachedDisparityMap,
              let baseRGB = cachedBaseSideRGB,
              cachedBaseW > 0, cachedBaseH > 0 else { return }

        let srcW = cachedBaseW
        let srcH = cachedBaseH
        let depthW = cachedDepthW
        let depthH = cachedDepthH
        let targetDispPct = virtualDepthBasePercent
        let gamma = depthGamma
        let useSaliency = useAttentionSaliency
        let preserveArch = hasPreservedArch
        let salMap = lastRawSaliencyMap

        Task {
            let winSetup = StereoWindowOptimizer.computeDepthWindowSetup(
                disparityMap: dispMap,
                depthW: depthW,
                depthH: depthH,
                imageWidth: srcW,
                imageHeight: srcH,
                targetDisparityPercent: targetDispPct,
                depthGamma: gamma,
                saliencyMap: salMap,
                useSaliency: useSaliency,
                preserveArch: preserveArch
            )

            let synth = ViewStereoDepthSynthesizer.shared
            let (fullL, fullR) = synth.synthesizeStereoPair(
                baseRGB: baseRGB,
                width: srcW,
                height: srcH,
                disparityMap: dispMap,
                depthW: depthW,
                depthH: depthH,
                targetDisparityPercent: targetDispPct,
                depthGamma: gamma,
                focusRatio: winSetup.focusRatio,
                highResCleanPlate: true
            )

            let prevScale = min(1.0, Double(Self.previewMaxDimension) / Double(max(srcW, srcH)))
            let prevW = max(1, Int(Double(srcW) * prevScale))
            let prevH = max(1, Int(Double(srcH) * prevScale))
            let prevL = ViewStereoDepthSynthesizer.resizeRGB(fullL, width: srcW, height: srcH, targetWidth: prevW, targetHeight: prevH)
            let prevR = ViewStereoDepthSynthesizer.resizeRGB(fullR, width: srcW, height: srcH, targetWidth: prevW, targetHeight: prevH)

            await MainActor.run {
                self.cachedSynthFullLeftRGB = fullL
                self.cachedSynthFullRightRGB = fullR
                self.alignedLeftRGB = fullL
                self.alignedRightRGB = fullR
                self.croppedWidth = srcW
                self.croppedHeight = srcH
                self.previewAlignedLeftRGB = prevL
                self.previewAlignedRightRGB = prevR
                self.previewCroppedWidth = prevW
                self.previewCroppedHeight = prevH
                self.rectifiedPreviewLeftRGB = prevL
                self.rectifiedPreviewRightRGB = prevR
                self.rectifiedPreviewWidth = prevW
                self.rectifiedPreviewHeight = prevH
                self.lastDisparitySamples = winSetup.samples
                self.lastFullResShiftX = 0.0

                if abs(self.windowShiftX) > 0.05 {
                    self.scheduleRealtimeWindowPreview()
                } else {
                    self.hasWindowViolationRisk = winSetup.hasWindowViolationRisk
                    self.requiresFloatingWindow = winSetup.requiresFloatingWindow
                    self.maxDisparityPercent = winSetup.dispRangePct
                    self.nearParallaxPercent = winSetup.nearPct
                    self.farParallaxPercent = winSetup.farPct
                    self.renderDisplayPreview()
                }
            }
        }
    }

    /// 変換前のオリジナル真ステレオペアに非破壊復元
    func revertToOriginalStereoPair() {
        guard stereoReconstructionMode.isSingleEyeDepth,
              let l = originalTrueStereoAlignedL,
              let r = originalTrueStereoAlignedR else { return }

        alignedLeftRGB = l
        alignedRightRGB = r
        croppedWidth = originalTrueStereoCW
        croppedHeight = originalTrueStereoCH
        previewAlignedLeftRGB = originalTrueStereoPrevWarpedL
        previewAlignedRightRGB = originalTrueStereoPrevWarpedR
        previewCroppedWidth = originalTrueStereoPrevCW
        previewCroppedHeight = originalTrueStereoPrevCH
        rectifiedPreviewLeftRGB = originalTrueStereoPrevWarpedL
        rectifiedPreviewRightRGB = originalTrueStereoPrevWarpedR
        rectifiedPreviewWidth = originalTrueStereoPrevCW
        rectifiedPreviewHeight = originalTrueStereoPrevCH

        windowShiftX = originalTrueStereoWindowShiftX
        autoOptimalShiftX = originalTrueStereoWindowShiftX
        maxDisparityPercent = originalTrueStereoMaxDisparityPercent
        stereoReconstructionMode = .trueStereo
        if let url = leftURL, let key = currentFolderItemKey(for: url) {
            browserStore.itemReconstructionModes.removeValue(forKey: key)
        }
        statusMessage = String(localized: "Restored to original stereo pair.")
        renderDisplayPreview()
    }

    /// スライダードラッグ中のゼロレイテンシ追従プレビュー（Metal 呼び出しなし・1パス RGBA 合成）
    func updateRealtimeDragPreview() {
        guard isAligned,
              let rL = rectifiedPreviewLeftRGB,
              let rR = rectifiedPreviewRightRGB,
              rectifiedPreviewWidth > 0,
              rectifiedPreviewHeight > 0,
              imageWidth > 0 else {
            return
        }

        let tx = windowShiftX
        let baseW = (stereoReconstructionMode.isDepthSynthesized && cachedBaseW > 0) ? cachedBaseW : imageWidth
        guard let result = StereoWindowOptimizer.renderFastDragPreview(
            rectLeftRGB: rL,
            rectRightRGB: rR,
            rectAlphaL: rectifiedPreviewAlphaL,
            rectAlphaR: rectifiedPreviewAlphaR,
            rectWidth: rectifiedPreviewWidth,
            rectHeight: rectifiedPreviewHeight,
            baseWidth: baseW,
            fullImageWidth: imageWidth,
            fullImageHeight: imageHeight,
            shiftX: tx,
            displayMode: displayMode,
            frameStyle: frameStyle,
            isSwapped: isSwapped,
            isNegativeInverted: isNegativeInverted,
            cardConfig: appliedCardMountConfig,
            mountContext: currentMountContext,
            mountHint: cachedMountHint,
            restorationOptions: makeVintageRestorationOptions(),
            disparitySamples: lastDisparitySamples
        ) else {
            return
        }

        if let img = result.image {
            displayImage = img
        }
        let erg = result.ergonomics
        hasWindowViolationRisk = erg.hasWindowViolationRisk
        requiresFloatingWindow = erg.requiresFloatingWindow
        maxDisparityPercent = erg.dispRangePct
        nearParallaxPercent = erg.nearPct
        farParallaxPercent = erg.farPct
        statusMessage = String(format: "Window Shift: %.1f px | Disparity: %.2f%%", tx, erg.dispRangePct)
    }

    /// スライダードラッグ終了後などの精密プレビュー更新（軽量バッファ＋Metal Lanczos-3）
    func scheduleRealtimeWindowPreview() {
        guard isAligned else { return }
        if isPreviewWarping {
            needsAnotherPreviewWarp = true
            return
        }
        runNextPreviewWarp()
    }

    private func runNextPreviewWarp() {
        guard isAligned else { return }

        if stereoReconstructionMode.isDepthSynthesized {
            guard let rL = rectifiedPreviewLeftRGB,
                  let rR = rectifiedPreviewRightRGB,
                  rectifiedPreviewWidth > 0,
                  rectifiedPreviewHeight > 0,
                  cachedBaseW > 0,
                  cachedBaseH > 0 else {
                return
            }
            let rw = rectifiedPreviewWidth
            let rh = rectifiedPreviewHeight
            let tx = windowShiftX
            let sx = Double(rw) / Double(cachedBaseW)
            let dxL = Int((-0.5 * tx * sx).rounded())
            let dxR = Int((+0.5 * tx * sx).rounded())
            let startX = max(0, max(dxL, dxR))
            let endX = min(rw, min(rw + dxL, rw + dxR))
            let cropW = endX - startX
            guard cropW >= 16 else { return }

            let srcXL = startX - dxL
            let srcXR = startX - dxR
            let sl = StereoImageComposer.cropHorizontalSlice(rL, srcW: rw, height: rh, srcX: srcXL, cropW: cropW)
            let sr = StereoImageComposer.cropHorizontalSlice(rR, srcW: rw, height: rh, srcX: srcXR, cropW: cropW)

            let fullDxL = Int((-0.5 * tx).rounded())
            let fullDxR = Int((+0.5 * tx).rounded())
            let fullStartX = max(0, max(fullDxL, fullDxR))
            let fullEndX = min(cachedBaseW, min(cachedBaseW + fullDxL, cachedBaseW + fullDxR))
            let fullCW = max(16, fullEndX - fullStartX)

            previewAlignedLeftRGB = sl
            previewAlignedRightRGB = sr
            previewCroppedWidth = cropW
            previewCroppedHeight = rh
            croppedWidth = fullCW
            croppedHeight = cachedBaseH

            if !lastDisparitySamples.isEmpty {
                let erg = StereoWindowOptimizer.evaluateWindowErgonomics(
                    samples: lastDisparitySamples,
                    shiftX: tx,
                    imageWidth: Double(cachedBaseW),
                    imageHeight: Double(cachedBaseH),
                    cropWidth: fullCW
                )
                hasWindowViolationRisk = erg.hasWindowViolationRisk
                requiresFloatingWindow = erg.requiresFloatingWindow
                maxDisparityPercent = erg.dispRangePct
                nearParallaxPercent = erg.nearPct
                farParallaxPercent = erg.farPct
            }
            renderDisplayPreview()
            return
        }

        guard let rectRes = lastRectResult,
              let pL = previewRawLeftRGB,
              let pR = previewRawRightRGB,
              let renderer = metalRenderer else {
            return
        }

        let w = imageWidth, h = imageHeight
        let pw = previewWidth, ph = previewHeight
        let preserveArch = hasPreservedArch
        let mountCtx = currentMountContext
        let mountHint = cachedMountHint
        let isCardSource = preserveArch || (mountCtx != nil)
        let rawTx = windowShiftX
        let maxArchShift = Double(w) * 0.28
        let tx = (preserveArch || isCardSource) ? min(maxArchShift, max(-maxArchShift, rawTx)) : rawTx
        let keepAR = keepOriginalAspectRatio
        let samples = lastDisparitySamples
        let mode = displayMode
        let style = frameStyle
        let swapped = isSwapped
        let negInverted = isNegativeInverted
        let cardCfg = appliedCardMountConfig
        let restOpts = makeVintageRestorationOptions()
        let detailOpts = makeDetailRestorationOptions()
        let colorOpts = makeColorizationOptions()
        let removeStamp = effectiveRemoveRedStamp()
        let crossEyeOpts = effectiveCrossEyePatchOptions()
        let showCrossEyeOverlay = showCrossEyeCandidateOverlay && !isShowingBeforeRestoration
        let currentShiftTx = windowShiftX
        let colorMode: StereoAutoColorMode = stereoReconstructionMode.isSingleEyeDepth ? .off : autoColorMode
        let colorEngine = effectiveAutoColorEngine
        let colorStrength = autoColorStrength
        let baselineScale = stereoReconstructionMode.isDepthSynthesized ? 1.0 : stereoBaselineScale
        let cachedFlowSnapshot = cachedRAFTFlow
        let cachedColorModel = cachedColorCorrectionModel
        let cachedColorRefTx = cachedColorCorrectionRefShiftX
        let removeNoise = effectiveRemoveUnilateralNoise
        let cacheRootForSave = (!isWorkbenchMode && !stereoReconstructionMode.isSingleEyeDepth) ? workspaceRootFolder : nil
        let cacheRelKeyForSave = cacheRootForSave.flatMap { root in
            leftURL.flatMap { WorkspaceFolderSettingsStore.relativeKey(for: $0, in: root) }
        }
        let cacheRecipeSigForSave = currentPreviewCacheRecipeSignature()

        isPreviewWarping = true
        needsAnotherPreviewWarp = false
        previewRenderGeneration += 1
        let gen = previewRenderGeneration
        let showHeavyProgress = removeNoise || !detailOpts.isIdentity || !colorOpts.isIdentity
        let isJa = Locale.preferredLanguages.first?.hasPrefix("ja") ?? true
        if showHeavyProgress {
            isRestoringPreview = true
            restorationProgress = 0.08
            restorationProgressMessage = removeNoise
                ? (isJa ? "片側ノイズ・ダストを除去中..." : "Removing unilateral noise & dust...")
                : (isJa ? "ステレオ位置合わせ・プレビュー準備中..." : "Aligning stereo view & preparing preview...")
        }

        Task {
            let output = await Task.detached(priority: .userInitiated) { () -> ([UInt8], [UInt8], [UInt8], [UInt8], [UInt8], [UInt8], [UInt8]?, Int, Int, Int, Int, Bool, Bool, Double, Double, Double, NSImage?)? in
                let shiftL = HomographyGeometry.translation(dx: -0.5 * tx, dy: 0) * rectRes.homographyLeftPixel
                let shiftR = HomographyGeometry.translation(dx: +0.5 * tx, dy: 0) * rectRes.homographyRightPixel
                let corners = [SIMD2(0.0, 0.0), SIMD2(Double(w), 0.0), SIMD2(Double(w), Double(h)), SIMD2(0.0, Double(h))]
                let quadL = corners.compactMap { HomographyGeometry.project($0, by: shiftL) }
                let quadR = corners.compactMap { HomographyGeometry.project($0, by: shiftR) }
                guard quadL.count == 4, quadR.count == 4 else { return nil }
                let fullCW: Int
                let fullCH: Int
                let prevOrigin: SIMD2<Double>
                let rawPrevCW: Int
                let rawPrevCH: Int
                let sx = Double(pw) / Double(max(1, w))
                let sy = Double(ph) / Double(max(1, h))
                if preserveArch {
                    let minCommonX = max(quadL.map { $0.x }.min() ?? 0.0, quadR.map { $0.x }.min() ?? 0.0)
                    let maxCommonX = min(quadL.map { $0.x }.max() ?? Double(w), quadR.map { $0.x }.max() ?? Double(w))
                    let minCommonY = max(quadL.map { $0.y }.min() ?? 0.0, quadR.map { $0.y }.min() ?? 0.0)

                    let originX = ceil(max(0.0, minCommonX))
                    let originY = ceil(max(0.0, minCommonY))
                    let endX = floor(min(Double(w), maxCommonX))
                    let endY = floor(Double(h))

                    fullCW = max(16, Int(endX - originX))
                    fullCH = max(16, Int(endY - originY))
                    prevOrigin = SIMD2<Double>(ceil(originX * sx), ceil(originY * sy))
                    rawPrevCW = max(16, Int(floor(endX * sx) - prevOrigin.x))
                    rawPrevCH = max(16, Int(floor(endY * sy) - prevOrigin.y))
                } else {
                    let poly = ConvexPolygonRect.intersectConvexPolygons(quadL, quadR)
                    let aspect: Double? = keepAR ? (Double(w) / Double(h)) : nil
                    guard let maair = ConvexPolygonRect.largestAxisParallelInscribedRectangle(in: poly, aspectRatio: aspect) else {
                        return nil
                    }
                    let insetVal = isCardSource ? 1.5 : 4.0
                    let inset = (maair.maxX - maair.minX > 48 && maair.maxY - maair.minY > 48) ? insetVal : 0.0
                    fullCW = max(16, Int(floor(maair.maxX - inset) - ceil(maair.minX + inset)))
                    fullCH = max(16, Int(floor(maair.maxY - inset) - ceil(maair.minY + inset)))
                    prevOrigin = SIMD2<Double>(ceil((maair.minX + inset) * sx), ceil((maair.minY + inset) * sy))
                    rawPrevCW = max(16, Int(floor((maair.maxX - inset) * sx) - prevOrigin.x))
                    rawPrevCH = max(16, Int(floor((maair.maxY - inset) * sy) - prevOrigin.y))
                }

                let scaleMat = simd_double3x3(columns: (
                    SIMD3<Double>(sx, 0, 0),
                    SIMD3<Double>(0, sy, 0),
                    SIMD3<Double>(0, 0, 1)
                ))
                let invScaleMat = simd_double3x3(columns: (
                    SIMD3<Double>(1.0 / sx, 0, 0),
                    SIMD3<Double>(0, 1.0 / sy, 0),
                    SIMD3<Double>(0, 0, 1)
                ))
                let prevShiftL = scaleMat * shiftL * invScaleMat
                let prevShiftR = scaleMat * shiftR * invScaleMat

                let prevSrcL: [UInt8]
                let prevSrcR: [UInt8]
                let prevSrcW: Int
                let prevSrcH: Int
                if preserveArch,
                   let mctx = mountCtx,
                   mctx.unmaskedWidth == w, mctx.unmaskedHeight == h,
                   mctx.unmaskedLeftRGB.count == w * h * 3, mctx.unmaskedRightRGB.count == w * h * 3 {
                    let (ul, ulw, ulh) = StereoImageComposer.downsampleForPreview(mctx.unmaskedLeftRGB, width: w, height: h, maxDim: Self.previewMaxDimension)
                    let (ur, _, _) = StereoImageComposer.downsampleForPreview(mctx.unmaskedRightRGB, width: w, height: h, maxDim: Self.previewMaxDimension)
                    prevSrcL = ul
                    prevSrcR = ur
                    prevSrcW = ulw
                    prevSrcH = ulh
                } else {
                    prevSrcL = pL
                    prevSrcR = pR
                    prevSrcW = pw
                    prevSrcH = ph
                }

                let hasAlphaPair = preserveArch && (mountCtx != nil &&
                    mountCtx!.unmaskedWidth == w &&
                    mountCtx!.unmaskedHeight == h &&
                    mountCtx!.unmaskedAlphaL.count == w * h &&
                    mountCtx!.unmaskedAlphaR.count == w * h)

                guard let rawWarpedPL = try? renderer.warpRGB8(rgbData: prevSrcL, srcWidth: prevSrcW, srcHeight: prevSrcH, forwardHomography: prevShiftL, cropOrigin: prevOrigin, dstWidth: rawPrevCW, dstHeight: rawPrevCH),
                      let rawWarpedPR = try? renderer.warpRGB8(rgbData: prevSrcR, srcWidth: prevSrcW, srcHeight: prevSrcH, forwardHomography: prevShiftR, cropOrigin: prevOrigin, dstWidth: rawPrevCW, dstHeight: rawPrevCH) else {
                    return nil
                }
                var prevAlphaL: [UInt8]? = nil
                var prevAlphaR: [UInt8]? = nil
                if hasAlphaPair, let mctx = mountCtx {
                    let mL = StereoImageComposer.downsampleMaskForPreview(mctx.unmaskedAlphaL, srcW: w, srcH: h, dstW: prevSrcW, dstH: prevSrcH)
                    let mR = StereoImageComposer.downsampleMaskForPreview(mctx.unmaskedAlphaR, srcW: w, srcH: h, dstW: prevSrcW, dstH: prevSrcH)
                    prevAlphaL = try? renderer.warpMask8(maskData: mL, srcWidth: prevSrcW, srcHeight: prevSrcH, forwardHomography: prevShiftL, cropOrigin: prevOrigin, dstWidth: rawPrevCW, dstHeight: rawPrevCH)
                    prevAlphaR = try? renderer.warpMask8(maskData: mR, srcWidth: prevSrcW, srcHeight: prevSrcH, forwardHomography: prevShiftR, cropOrigin: prevOrigin, dstWidth: rawPrevCW, dstHeight: rawPrevCH)
                }

                var (warpedPL, warpedPR, prevCW, prevCH) = preserveArch
                    ? (rawWarpedPL, rawWarpedPR, rawPrevCW, rawPrevCH)
                    : StereoImageComposer.trimEdgeColorFringe(left: rawWarpedPL, right: rawWarpedPR, alphaL: &prevAlphaL, alphaR: &prevAlphaR, width: rawPrevCW, height: rawPrevCH)

                let prevCardMask: [UInt8]? = {
                    guard let aL = prevAlphaL, let aR = prevAlphaR else { return nil }
                    return StereoAlignmentEngine.buildIntersectionMask(alphaL: aL, alphaR: aR, width: prevCW, height: prevCH).mask
                }()

                let preColorPL = warpedPL
                let preColorPR = warpedPR
                if colorMode != .off {
                    if colorEngine == .raftSpatial, let model = cachedColorModel, model.mode == colorMode {
                        let dtx = tx - cachedColorRefTx
                        let denomW = Double(max(1, fullCW))
                        let applied = StereoRAFTColorMatcher.apply(
                            model: model,
                            leftRGB: preColorPL,
                            rightRGB: preColorPR,
                            width: prevCW,
                            height: prevCH,
                            strength: colorStrength,
                            shiftOffsetNormLeft: -0.5 * dtx / denomW,
                            shiftOffsetNormRight: +0.5 * dtx / denomW
                        )
                        warpedPL = applied.left
                        warpedPR = applied.right
                    } else {
                        let matched = StereoRAFTColorMatcher.applyHistogramFallback(
                            leftRGB: preColorPL,
                            rightRGB: preColorPR,
                            width: prevCW,
                            height: prevCH,
                            mode: colorMode,
                            strength: colorStrength
                        )
                        warpedPL = matched.left
                        warpedPR = matched.right
                    }
                }

                let erg = StereoWindowOptimizer.evaluateWindowErgonomics(samples: samples, shiftX: tx, imageWidth: Double(w), imageHeight: Double(h), cropWidth: fullCW)
                if removeNoise {
                    await MainActor.run {
                        if self.previewRenderGeneration == gen {
                            self.restorationProgress = 0.20
                            self.restorationProgressMessage = String(localized: "Removing unilateral noise & dust...")
                        }
                    }
                    let pScale = Double(prevCW) / Double(max(1, fullCW))
                    let cleaned = UnilateralNoiseRemover.clean(
                        leftRGB: warpedPL,
                        rightRGB: warpedPR,
                        width: prevCW,
                        height: prevCH,
                        minParallax: erg.dispRangePct > 0 ? -max(20.0, Double(prevCW) * 0.08 * pScale) : -24.0,
                        maxParallax: erg.dispRangePct > 0 ? max(20.0, Double(prevCW) * 0.08 * pScale) : 24.0
                    )
                    warpedPL = cleaned.left
                    warpedPR = cleaned.right
                }

                let preBaselinePL = warpedPL
                let preBaselinePR = warpedPR
                if abs(baselineScale - 1.0) >= 1e-4, let cachedFlow = cachedFlowSnapshot {
                    let reb = StudioRAFTRebaseliner.rebaseline(
                        leftRGB: preBaselinePL,
                        rightRGB: preBaselinePR,
                        width: prevCW,
                        height: prevCH,
                        flow: cachedFlow.flow,
                        scale: baselineScale,
                        isSwapped: swapped,
                        shiftDeltaX: tx - cachedFlow.refWindowShiftX,
                        cardMask: prevCardMask
                    )
                    if !reb.wasBypassed {
                        warpedPL = reb.leftRGB
                        warpedPR = reb.rightRGB
                    }
                }

                if preserveArch && prevCardMask == nil {
                    let archParams = StereoCardSegmenter.shared.currentArchParams
                    StereoCardSegmenter.applyArchMaskPair(&warpedPL, &warpedPR, width: prevCW, height: prevCH, params: archParams, extraInsetRatio: 0.008, cardLuma: StereoCardSegmenter.shared.currentCardLuma)
                }

                var dispL = warpedPL
                var dispR = warpedPR
                if negInverted {
                    StereoImageComposer.invertNegativeRGB(&dispL)
                    StereoImageComposer.invertNegativeRGB(&dispR)
                }
                if !restOpts.isIdentity || !detailOpts.isIdentity || !colorOpts.isIdentity || removeStamp || !crossEyeOpts.isIdentity {
                    let restored = StereoVintageRestorationEngine.applyVintagePipeline(
                        left: dispL,
                        right: dispR,
                        width: prevCW,
                        height: prevCH,
                        toneOptions: restOpts,
                        detailOptions: detailOpts,
                        colorOptions: colorOpts,
                        removeRedStamp: removeStamp,
                        crossEyeOptions: crossEyeOpts,
                        crossEyeFlow: cachedFlowSnapshot?.flow,
                        crossEyeIsSwapped: swapped,
                        crossEyeShiftDeltaX: cachedFlowSnapshot.map { currentShiftTx - $0.refWindowShiftX } ?? 0.0,
                        crossEyeCardMask: prevCardMask,
                        stageChanged: { stageLabel in
                            Task { @MainActor in
                                if self.previewRenderGeneration == gen {
                                    self.restorationProgressMessage = stageLabel
                                }
                            }
                        },
                        progress: { p in
                            Task { @MainActor in
                                if self.previewRenderGeneration == gen {
                                    self.restorationProgress = (removeNoise ? 0.35 : 0.10) + p * (removeNoise ? 0.55 : 0.80)
                                }
                            }
                        }
                    )
                    dispL = restored.left
                    dispR = restored.right
                    if ViewStereoSettings.shared.releaseAIModelsAfterGeneration {
                        StereoVintageRestorationEngine.releaseCachedModels()
                    }
                }
                if mode != .stereoviewCard {
                    StereoImageComposer.applyFrameStyleIfNeeded(left: &dispL, right: &dispR, width: prevCW, height: prevCH, style: style)
                }
                if showCrossEyeOverlay, let flow = cachedFlowSnapshot?.flow {
                    let overlayOpts = StereoCrossEyePatchOptions(
                        isEnabled: true,
                        targetEye: crossEyeOpts.targetEye,
                        manualStrokes: crossEyeOpts.manualStrokes
                    )
                    let overlayMasks = StereoCrossEyePatcher.buildMasks(
                        leftRGB: dispL,
                        rightRGB: dispR,
                        width: prevCW,
                        height: prevCH,
                        flow: flow,
                        isSwapped: swapped,
                        shiftDeltaX: cachedFlowSnapshot.map { currentShiftTx - $0.refWindowShiftX } ?? 0.0,
                        cardMask: prevCardMask,
                        options: overlayOpts
                    )
                    StereoCrossEyePatcher.applyCandidateOverlay(leftRGB: &dispL, rightRGB: &dispR, masks: overlayMasks)
                    let cL = overlayMasks.leftPixelCount
                    let cR = overlayMasks.rightPixelCount
                    Task { @MainActor in
                        if self.previewRenderGeneration == gen {
                            self.updateCrossEyeCandidateStatus(leftCount: cL, rightCount: cR)
                        }
                    }
                }
                let trimmed = StereoImageComposer.trimToTightBoundingBox(
                    left: dispL, right: dispR,
                    mask: (mode == .stereoviewCard || preserveArch) ? prevCardMask : nil,
                    width: prevCW, height: prevCH
                )
                let tl = trimmed.left, tr = trimmed.right, tMask = trimmed.mask, tw = trimmed.width, th = trimmed.height

                let previewImg = StereoImageComposer.renderPreviewNSImage(
                    left: tl, right: tr, width: tw, height: th,
                    mode: mode, isSwapped: swapped, transparentCorners: true,
                    cardConfig: cardCfg, mountContext: mountCtx, mountHint: mountHint,
                    cardAlphaMask: tMask
                )
                return (warpedPL, warpedPR, preColorPL, preColorPR, preBaselinePL, preBaselinePR, prevCardMask, prevCW, prevCH, fullCW, fullCH, erg.hasWindowViolationRisk, erg.requiresFloatingWindow, erg.dispRangePct, erg.nearPct, erg.farPct, previewImg)
            }.value

            isPreviewWarping = false
            if let (warpedPL, warpedPR, preColorPL, preColorPR, preBaselinePL, preBaselinePR, prevCardMask, prevCW, prevCH, fullCW, fullCH, wvRisk, fwReq, dispPct, nearPct, farPct, previewImg) = output {
                previewAlignedLeftRGB = warpedPL
                previewAlignedRightRGB = warpedPR
                previewPreColorLeftRGB = preColorPL
                previewPreColorRightRGB = preColorPR
                previewPreBaselineLeftRGB = preBaselinePL
                previewPreBaselineRightRGB = preBaselinePR
                previewAlignedCardMask = prevCardMask
                previewCroppedWidth = prevCW
                previewCroppedHeight = prevCH
                croppedWidth = fullCW
                croppedHeight = fullCH
                if !refreshRAFTDisparityMetricsIfAvailable(), !samples.isEmpty {
                    hasWindowViolationRisk = wvRisk
                    requiresFloatingWindow = fwReq
                    baseMaxDisparityPercent = dispPct
                    baseNearParallaxPercent = nearPct
                    baseFarParallaxPercent = farPct
                    applyDisplayedParallaxMetricsFromBase()
                }
                if let previewImg {
                    displayImage = previewImg
                }
                statusMessage = String(format: "Window Shift: %.1f px | Disparity: %.2f%%", tx, maxDisparityPercent)

                if let cRoot = cacheRootForSave,
                   let cKey = cacheRelKeyForSave {
                    var cacheMeta = StereoPreviewCache.Metadata(
                        width: prevCW,
                        height: prevCH,
                        windowShiftX: tx,
                        isSwapped: swapped,
                        preservedArch: preserveArch,
                        verticalRMSE: rectRes.verticalRMSEPixels,
                        disparityRangePercent: dispPct,
                        nearParallaxPercent: nearPct,
                        farParallaxPercent: farPct,
                        hasWindowViolationRisk: wvRisk,
                        savedAt: Date(),
                        recipeSignature: cacheRecipeSigForSave
                    )
                    cacheMeta.applyMountContext(mountCtx)
                    if mountCtx == nil {
                        cacheMeta.applyMountHint(mountHint)
                    }
                    Task.detached(priority: .utility) {
                        StereoPreviewCache.save(
                            folderURL: cRoot,
                            relKey: cKey,
                            leftRGB: warpedPL,
                            rightRGB: warpedPR,
                            cardMask: prevCardMask,
                            metadata: cacheMeta
                        )
                    }
                }
            }

            if needsAnotherPreviewWarp {
                runNextPreviewWarp()
            } else if gen == self.previewRenderGeneration {
                isRestoringPreview = false
                restorationProgress = 0.0
            }
        }
    }

    /// 片側ノイズ・ダスト自動除去トグル変更時に非破壊でプレビューを即時更新
    func applyUnilateralNoiseToggle() {
        guard isAligned, !isProcessing else { return }
        scheduleRealtimeWindowPreview()
    }

    /// 手動ステレオウィンドウ微調整確定時の処理（即座にプレビュー更新、フル解像度は書き出し時に同期）
    func applyManualWindowShift() {
        scheduleRealtimeWindowPreview()
    }

    /// 手動ステレオウィンドウ確定時にプレビュー更新＋ViewStereo_Settings.json へ自動保存する
    func commitManualWindowShiftAndSave() {
        applyManualWindowShift()
        guard hasLoadedImages, !isProcessing, isAligned else { return }
        captureActiveItemSettingsToFolderMap(force: true)
        saveWorkspaceFolderSettings(silent: true)
        if let url = leftURL,
           let root = currentFolderRootURL(),
           let relKey = WorkspaceFolderSettingsStore.relativeKey(for: url, in: root) {
            browserStore.adjustedItemKeys.insert(relKey)
        }
        invalidatePreviewCacheForCurrentItem()
    }

    /// Strength スライダー変更時にキャッシュ済みモデルからプレビューへ即時再適用（~3-8ms）
    func reapplyColorStrengthToPreview() {
        guard isAligned, !isProcessing, !stereoReconstructionMode.isSingleEyeDepth else { return }
        let mode = autoColorMode
        guard mode != .off else { return }
        guard let preL = previewPreColorLeftRGB,
              let preR = previewPreColorRightRGB,
              previewCroppedWidth > 0, previewCroppedHeight > 0 else {
            return
        }
        let pw = previewCroppedWidth
        let ph = previewCroppedHeight
        let strength = autoColorStrength
        if effectiveAutoColorEngine == .raftSpatial,
           let model = cachedColorCorrectionModel,
           model.mode == mode {
            let dtx = windowShiftX - cachedColorCorrectionRefShiftX
            let denomW = Double(max(1, croppedWidth))
            let applied = StereoRAFTColorMatcher.apply(
                model: model,
                leftRGB: preL,
                rightRGB: preR,
                width: pw,
                height: ph,
                strength: strength,
                shiftOffsetNormLeft: -0.5 * dtx / denomW,
                shiftOffsetNormRight: +0.5 * dtx / denomW
            )
            previewAlignedLeftRGB = applied.left
            previewAlignedRightRGB = applied.right
            previewPreBaselineLeftRGB = applied.left
            previewPreBaselineRightRGB = applied.right
        } else {
            let fb = StereoRAFTColorMatcher.applyHistogramFallback(
                leftRGB: preL,
                rightRGB: preR,
                width: pw,
                height: ph,
                mode: mode,
                strength: strength
            )
            previewAlignedLeftRGB = fb.left
            previewAlignedRightRGB = fb.right
            previewPreBaselineLeftRGB = fb.left
            previewPreBaselineRightRGB = fb.right
        }
        if abs(stereoBaselineScale - 1.0) >= 1e-4 {
            reapplyBaselineScaleToPreview()
        } else {
            renderDisplayPreview()
        }
    }

    /// 基準眼モード切替（Off / Symmetric / Left / Right）時にキャッシュ済み RAFT フローから再推論なしで即時再フィット（~15ms）
    func reapplyColorModeFromCachedFlow() {
        guard isAligned, !isProcessing, !stereoReconstructionMode.isSingleEyeDepth else { return }
        let mode = autoColorMode
        guard let prePrevL = previewPreColorLeftRGB,
              let prePrevR = previewPreColorRightRGB,
              previewCroppedWidth > 0, previewCroppedHeight > 0 else {
            return
        }
        let pw = previewCroppedWidth
        let ph = previewCroppedHeight
        if mode == .off {
            previewAlignedLeftRGB = prePrevL
            previewAlignedRightRGB = prePrevR
            appliedRecipeConfig.autoColorMode = .off
            invalidatePreviewCacheForCurrentItem()
            renderDisplayPreview()
            return
        }
        if effectiveAutoColorEngine == .raftSpatial,
           let flow = cachedRAFTFlowForColor,
           let fullPreL = alignedPreColorLeftRGB,
           let fullPreR = alignedPreColorRightRGB,
           croppedWidth > 0, croppedHeight > 0 {
            let cw = croppedWidth
            let ch = croppedHeight
            let mask = alignedCardMask
            let strength = autoColorStrength
            let dtx = windowShiftX - cachedColorCorrectionRefShiftX
            let denomW = Double(max(1, cw))
            let est = StereoRAFTColorMatcher.estimate(
                leftRGB: fullPreL,
                rightRGB: fullPreR,
                width: cw,
                height: ch,
                mode: mode,
                flow: flow,
                cardMask: mask
            )
            switch est {
            case .estimated(let model):
                cachedColorCorrectionModel = model
                let applied = StereoRAFTColorMatcher.apply(
                    model: model,
                    leftRGB: prePrevL,
                    rightRGB: prePrevR,
                    width: pw,
                    height: ph,
                    strength: strength,
                    shiftOffsetNormLeft: -0.5 * dtx / denomW,
                    shiftOffsetNormRight: +0.5 * dtx / denomW
                )
                previewAlignedLeftRGB = applied.left
                previewAlignedRightRGB = applied.right
            case .fallbackRequired:
                cachedColorCorrectionModel = nil
                let fb = StereoRAFTColorMatcher.applyHistogramFallback(
                    leftRGB: prePrevL,
                    rightRGB: prePrevR,
                    width: pw,
                    height: ph,
                    mode: mode,
                    strength: strength
                )
                previewAlignedLeftRGB = fb.left
                previewAlignedRightRGB = fb.right
            }
            appliedRecipeConfig.autoColorMode = mode
            invalidatePreviewCacheForCurrentItem()
            renderDisplayPreview()
        } else if effectiveAutoColorEngine == .histogramFast {
            let fb = StereoRAFTColorMatcher.applyHistogramFallback(
                leftRGB: prePrevL,
                rightRGB: prePrevR,
                width: pw,
                height: ph,
                mode: mode,
                strength: autoColorStrength
            )
            previewAlignedLeftRGB = fb.left
            previewAlignedRightRGB = fb.right
            appliedRecipeConfig.autoColorMode = mode
            invalidatePreviewCacheForCurrentItem()
            renderDisplayPreview()
        }
    }

    /// 現在の windowShiftX と removeUnilateralNoise・カラー設定でフル解像度バッファを同期する（Export / Color Match 用）
    func ensureFullResAlignedSynced() async -> Bool {
        guard isAligned else { return hasLoadedImages }
        let effectiveColorMode: StereoAutoColorMode = stereoReconstructionMode.isSingleEyeDepth ? .off : autoColorMode
        let colorEngine = effectiveAutoColorEngine
        let colorStrength = autoColorStrength
        let baselineScale = stereoReconstructionMode.isDepthSynthesized ? 1.0 : stereoBaselineScale
        let releaseRAFT = ViewStereoSettings.shared.releaseAIModelsAfterGeneration

        if isLoadedFromPreviewCache, let url = leftURL, let renderer = metalRenderer {
            let cardMode = stereoCardMode
            let useCoreML = useCoreMLCardSegmentation
            let interp: StereoInputInterpretation = effectiveInputInterpretation
            let useMask = usePersonMotionMask
            let useSaliency = useAttentionSaliency
            let keepAR = keepOriginalAspectRatio
            let colorMode = effectiveColorMode
            let removeNoise = effectiveRemoveUnilateralNoise
            let desiredShiftX = windowShiftX
            let maskOverride = currentMaskGuideOverride
            let activeDewarp = cardDewarpParams.normalizedForPersistence
            let item = StereoBatchItem(
                baseName: url.deletingPathExtension().lastPathComponent,
                displayLabel: url.lastPathComponent,
                leftURL: url,
                rightURL: nil
            )
            let hydrated = await Task.detached(priority: .userInitiated) { () -> (loaded: (left: [UInt8], right: [UInt8], width: Int, height: Int, preservedArch: Bool, mountContext: StereoCardSegmenter.OriginalCardMountContext?), out: AlignmentPipelineOutput)? in
                guard let loaded = StereoBatchProcessor.loadBatchPair(item: item, cardMode: cardMode, useCoreML: useCoreML, interpretation: interp, maskGuideOverride: maskOverride, dewarpParams: activeDewarp),
                      !loaded.is2DPhoto else {
                    return nil
                }
                let res = StereoAlignmentEngine.executeAlignmentPipeline(
                    lRGB: loaded.left, rRGB: loaded.right,
                    width: loaded.width, height: loaded.height,
                    useMask: useMask, useSaliency: useSaliency, keepAR: keepAR,
                    colorMode: colorMode,
                    colorEngine: colorEngine,
                    colorStrength: colorStrength,
                    baselineScale: baselineScale,
                    releaseRAFTAfterInference: releaseRAFT,
                    removeNoise: removeNoise,
                    preserveArch: loaded.preservedArch,
                    isCardSource: loaded.preservedArch || (loaded.mountContext != nil),
                    mountContext: loaded.mountContext,
                    renderer: renderer,
                    explicitShiftX: desiredShiftX
                )
                guard case .success(let out) = res else { return nil }
                return ((loaded.left, loaded.right, loaded.width, loaded.height, loaded.preservedArch, loaded.mountContext), out)
            }.value

            if let hydrated {
                let (hPrevL, hPrevW, hPrevH) = StereoImageComposer.downsampleForPreview(hydrated.loaded.left, width: hydrated.loaded.width, height: hydrated.loaded.height, maxDim: Self.previewMaxDimension)
                let (hPrevR, _, _) = StereoImageComposer.downsampleForPreview(hydrated.loaded.right, width: hydrated.loaded.width, height: hydrated.loaded.height, maxDim: Self.previewMaxDimension)
                rawLeftRGB = hydrated.loaded.left
                rawRightRGB = hydrated.loaded.right
                imageWidth = hydrated.loaded.width
                imageHeight = hydrated.loaded.height
                previewRawLeftRGB = hPrevL
                previewRawRightRGB = hPrevR
                previewWidth = hPrevW
                previewHeight = hPrevH
                hasPreservedArch = hydrated.loaded.preservedArch
                currentMountContext = hydrated.loaded.mountContext
                cachedMountHint = hydrated.loaded.mountContext.map { StereoCardMountRenderer.MountAppearanceHint(from: $0) }
                lastMatches = hydrated.out.matches
                lastRectResult = hydrated.out.rectRes
                lastCommonPolygon = hydrated.out.commonPoly
                lastDisparitySamples = hydrated.out.samples
                lastDenseEdgeSamples = hydrated.out.denseEdgeSamples
                lastRawSaliencyMap = hydrated.out.saliencyMap
                matchCount = hydrated.out.matches.count
                inlierCount = hydrated.out.rectRes.inlierCount
                verticalRMSE = hydrated.out.rectRes.verticalRMSEPixels
                alignedLeftRGB = hydrated.out.warpedL
                alignedRightRGB = hydrated.out.warpedR
                alignedCardMask = hydrated.out.warpedCardMask
                alignedPreColorLeftRGB = hydrated.out.preColorWarpedL
                alignedPreColorRightRGB = hydrated.out.preColorWarpedR
                alignedPreBaselineLeftRGB = hydrated.out.preBaselineWarpedL
                alignedPreBaselineRightRGB = hydrated.out.preBaselineWarpedR
                croppedWidth = hydrated.out.cw
                croppedHeight = hydrated.out.ch
                previewAlignedLeftRGB = hydrated.out.prevWarpedL
                previewAlignedRightRGB = hydrated.out.prevWarpedR
                previewAlignedCardMask = hydrated.out.prevWarpedCardMask
                previewPreColorLeftRGB = hydrated.out.preColorPrevL
                previewPreColorRightRGB = hydrated.out.preColorPrevR
                previewPreBaselineLeftRGB = hydrated.out.preBaselinePrevL
                previewPreBaselineRightRGB = hydrated.out.preBaselinePrevR
                previewCroppedWidth = hydrated.out.prevCW
                previewCroppedHeight = hydrated.out.prevCH
                storeCachedRAFTFlow(hydrated.out.raftFlowForColor, refWidth: hydrated.out.cw, refHeight: hydrated.out.ch, refWindowShiftX: hydrated.out.colorCorrectionRefShiftX)
                latestRAFTDisparityAnalysis = hydrated.out.raftDisparityAnalysis
                cachedColorCorrectionModel = hydrated.out.colorCorrectionModel
                cachedColorCorrectionRefShiftX = hydrated.out.colorCorrectionRefShiftX
                lastFullResColorMode = colorMode
                lastFullResColorEngine = colorEngine
                lastFullResColorStrength = colorStrength
                lastFullResBaselineScale = hydrated.out.appliedBaselineScale
                rectifiedPreviewLeftRGB = hydrated.out.rectPrevL
                rectifiedPreviewRightRGB = hydrated.out.rectPrevR
                rectifiedPreviewAlphaL = hydrated.out.rectPrevAlphaL
                rectifiedPreviewAlphaR = hydrated.out.rectPrevAlphaR
                rectifiedPreviewWidth = hydrated.out.rectPrevW
                rectifiedPreviewHeight = hydrated.out.rectPrevH
                lastFullResShiftX = desiredShiftX
                if abs(autoOptimalShiftX) < 1e-4 {
                    autoOptimalShiftX = hydrated.out.windowDecision.optimalShiftX
                }
                hasWindowViolationRisk = hydrated.out.windowDecision.hasWindowViolationRisk
                requiresFloatingWindow = hydrated.out.windowDecision.requiresFloatingWindow
                maxDisparityPercent = hydrated.out.dispRangePct
                nearParallaxPercent = hydrated.out.nearPct
                farParallaxPercent = hydrated.out.farPct
                lastFullResRemoveNoise = removeNoise
                windowShiftX = desiredShiftX
                isLoadedFromPreviewCache = false
                if let mountCtx = hydrated.loaded.mountContext,
                   !stereoReconstructionMode.isSingleEyeDepth,
                   let root = workspaceRootFolder,
                   let relKey = WorkspaceFolderSettingsStore.relativeKey(for: url, in: root) {
                    var upgradedMeta = StereoPreviewCache.Metadata(
                        width: hydrated.out.prevCW,
                        height: hydrated.out.prevCH,
                        windowShiftX: desiredShiftX,
                        isSwapped: isSwapped,
                        preservedArch: hydrated.loaded.preservedArch,
                        verticalRMSE: hydrated.out.rectRes.verticalRMSEPixels,
                        disparityRangePercent: hydrated.out.dispRangePct,
                        nearParallaxPercent: hydrated.out.nearPct,
                        farParallaxPercent: hydrated.out.farPct,
                        hasWindowViolationRisk: hydrated.out.windowDecision.hasWindowViolationRisk,
                        savedAt: Date(),
                        recipeSignature: currentPreviewCacheRecipeSignature()
                    )
                    upgradedMeta.applyMountContext(mountCtx)
                    let pL = hydrated.out.prevWarpedL
                    let pR = hydrated.out.prevWarpedR
                    let pM = hydrated.out.prevWarpedCardMask
                    Task.detached(priority: .utility) {
                        StereoPreviewCache.save(folderURL: root, relKey: relKey, leftRGB: pL, rightRGB: pR, cardMask: pM, metadata: upgradedMeta)
                    }
                }
                renderDisplayPreview()
            }
        }
        let removeNoise = effectiveRemoveUnilateralNoise
        let colorMode = effectiveColorMode
        let needsColorSync: Bool = {
            if stereoReconstructionMode.isDepthSynthesized {
                return false
            }
            if colorMode == .off {
                return lastFullResColorMode != .off
            }
            if colorEngine == .raftSpatial {
                return cachedColorCorrectionModel?.mode != colorMode
                    || lastFullResColorMode != colorMode
                    || lastFullResColorEngine != colorEngine
                    || abs(lastFullResColorStrength - colorStrength) > 1e-4
            }
            return lastFullResColorMode != colorMode
                || lastFullResColorEngine != colorEngine
                || abs(lastFullResColorStrength - colorStrength) > 1e-4
        }()
        let needsBaselineSync: Bool = (!stereoReconstructionMode.isDepthSynthesized)
            && (abs(lastFullResBaselineScale - baselineScale) > 1e-4)
        if abs(windowShiftX - lastFullResShiftX) <= 1e-4,
           lastFullResRemoveNoise == removeNoise,
           !needsColorSync,
           !needsBaselineSync,
           alignedLeftRGB != nil,
           alignedRightRGB != nil {
            return true
        }
        if stereoReconstructionMode.isDepthSynthesized {
            guard let fullL = cachedSynthFullLeftRGB,
                  let fullR = cachedSynthFullRightRGB,
                  cachedBaseW > 0,
                  cachedBaseH > 0 else {
                return false
            }
            let w = cachedBaseW
            let h = cachedBaseH
            let tx = windowShiftX
            let dxL = Int((-0.5 * tx).rounded())
            let dxR = Int((+0.5 * tx).rounded())
            let startX = max(0, max(dxL, dxR))
            let endX = min(w, min(w + dxL, w + dxR))
            let cropW = endX - startX
            guard cropW >= 16 else { return false }

            if cropW == w && dxL == 0 && dxR == 0 {
                alignedLeftRGB = fullL
                alignedRightRGB = fullR
                croppedWidth = w
                croppedHeight = h
            } else {
                let srcXL = startX - dxL
                let srcXR = startX - dxR
                let (sl, sr) = await Task.detached(priority: .userInitiated) {
                    (
                        StereoImageComposer.cropHorizontalSlice(fullL, srcW: w, height: h, srcX: srcXL, cropW: cropW),
                        StereoImageComposer.cropHorizontalSlice(fullR, srcW: w, height: h, srcX: srcXR, cropW: cropW)
                    )
                }.value
                alignedLeftRGB = sl
                alignedRightRGB = sr
                croppedWidth = cropW
                croppedHeight = h
            }
            lastFullResShiftX = tx
            lastFullResRemoveNoise = removeNoise
            lastFullResColorMode = .off
            return true
        }

        // ジオメトリ再ワープ不要で色補正・Re-baselining のオンデマンド Estimate / Apply のみ必要な経路
        // （プレビューキャッシュ直後・Strength / 基準眼 / 視差量スライダー変更後の直接書き出し等）
        if abs(windowShiftX - lastFullResShiftX) <= 1e-4,
           lastFullResRemoveNoise == removeNoise,
           (needsColorSync || needsBaselineSync),
           let baseL = alignedPreColorLeftRGB ?? alignedPreBaselineLeftRGB ?? alignedLeftRGB,
           let baseR = alignedPreColorRightRGB ?? alignedPreBaselineRightRGB ?? alignedRightRGB,
           croppedWidth > 0, croppedHeight > 0 {
            let cw = croppedWidth
            let ch = croppedHeight
            let mask = alignedCardMask
            let existingFlow = cachedRAFTFlowForColor
            let existingModel = cachedColorCorrectionModel
            let refTx = cachedColorCorrectionRefShiftX
            let curTx = windowShiftX
            let swapped = isSwapped
            let preBaseLForOnlyBaseline = alignedPreBaselineLeftRGB ?? alignedLeftRGB ?? baseL
            let preBaseRForOnlyBaseline = alignedPreBaselineRightRGB ?? alignedRightRGB ?? baseR

            if needsColorSync {
                let colorRes = await Task.detached(priority: .userInitiated) { () -> ([UInt8], [UInt8], StudioRAFTFlowResult?, StereoColorCorrectionModel?, Double) in
                    guard colorMode != .off else {
                        return (baseL, baseR, existingFlow, existingModel, refTx)
                    }
                    if colorEngine == .raftSpatial {
                        if let model = existingModel, model.mode == colorMode {
                            let dtx = curTx - refTx
                            let denomW = Double(max(1, cw))
                            let applied = StereoRAFTColorMatcher.apply(
                                model: model,
                                leftRGB: baseL,
                                rightRGB: baseR,
                                width: cw,
                                height: ch,
                                strength: colorStrength,
                                shiftOffsetNormLeft: -0.5 * dtx / denomW,
                                shiftOffsetNormRight: +0.5 * dtx / denomW
                            )
                            return (applied.left, applied.right, existingFlow, model, refTx)
                        }
                        if let flow = existingFlow {
                            if case .estimated(let model) = StereoRAFTColorMatcher.estimate(
                                leftRGB: baseL,
                                rightRGB: baseR,
                                width: cw,
                                height: ch,
                                mode: colorMode,
                                flow: flow,
                                cardMask: mask
                            ) {
                                let applied = StereoRAFTColorMatcher.apply(
                                    model: model,
                                    leftRGB: baseL,
                                    rightRGB: baseR,
                                    width: cw,
                                    height: ch,
                                    strength: colorStrength
                                )
                                return (applied.left, applied.right, flow, model, curTx)
                            }
                        }
                        let outcome = StereoRAFTColorMatcher.estimateWithFlowAndApply(
                            leftRGB: baseL,
                            rightRGB: baseR,
                            width: cw,
                            height: ch,
                            mode: colorMode,
                            engine: .raftSpatial,
                            strength: colorStrength,
                            cardMask: mask,
                            flowOptions: StudioRAFTFlowOptions(
                                iterations: 12,
                                computeUnits: .all,
                                bidirectional: true,
                                releaseAfterInference: releaseRAFT
                            )
                        )
                        return (outcome.left, outcome.right, outcome.flow, outcome.model, curTx)
                    } else {
                        let fb = StereoRAFTColorMatcher.applyHistogramFallback(
                            leftRGB: baseL,
                            rightRGB: baseR,
                            width: cw,
                            height: ch,
                            mode: colorMode,
                            strength: colorStrength
                        )
                        return (fb.left, fb.right, existingFlow, existingModel, refTx)
                    }
                }.value
                if alignedPreColorLeftRGB == nil {
                    alignedPreColorLeftRGB = baseL
                    alignedPreColorRightRGB = baseR
                }
                alignedPreBaselineLeftRGB = colorRes.0
                alignedPreBaselineRightRGB = colorRes.1
                alignedLeftRGB = colorRes.0
                alignedRightRGB = colorRes.1
                storeCachedRAFTFlow(colorRes.2, refWidth: cw, refHeight: ch, refWindowShiftX: colorRes.4)
                cachedColorCorrectionModel = colorRes.3
                cachedColorCorrectionRefShiftX = colorRes.4
                lastFullResColorMode = colorMode
                lastFullResColorEngine = colorEngine
                lastFullResColorStrength = colorStrength
                lastFullResBaselineScale = 1.0
            } else if alignedPreBaselineLeftRGB == nil {
                alignedPreBaselineLeftRGB = preBaseLForOnlyBaseline
                alignedPreBaselineRightRGB = preBaseRForOnlyBaseline
            }

            let srcBaseL = alignedPreBaselineLeftRGB ?? alignedLeftRGB ?? baseL
            let srcBaseR = alignedPreBaselineRightRGB ?? alignedRightRGB ?? baseR
            if abs(baselineScale - 1.0) < 1e-4 {
                alignedLeftRGB = srcBaseL
                alignedRightRGB = srcBaseR
                lastFullResBaselineScale = 1.0
            } else {
                let cachedFlow = await resolveOrEstimateRAFTFlowForCurrentAlignedPair(releaseAfterInference: releaseRAFT)
                if let flow = cachedFlow?.flow {
                    let flowDeltaTx = curTx - (cachedFlow?.refWindowShiftX ?? curTx)
                    let reb = await Task.detached(priority: .userInitiated) {
                        StudioRAFTRebaseliner.rebaseline(
                            leftRGB: srcBaseL,
                            rightRGB: srcBaseR,
                            width: cw,
                            height: ch,
                            flow: flow,
                            scale: baselineScale,
                            isSwapped: swapped,
                            shiftDeltaX: flowDeltaTx,
                            cardMask: mask
                        )
                    }.value
                    alignedLeftRGB = reb.leftRGB
                    alignedRightRGB = reb.rightRGB
                    lastFullResBaselineScale = reb.appliedScale
                } else {
                    alignedLeftRGB = srcBaseL
                    alignedRightRGB = srcBaseR
                    lastFullResBaselineScale = 1.0
                }
            }
            return true
        }

        guard let rectRes = lastRectResult,
              let lRGB = rawLeftRGB,
              let rRGB = rawRightRGB,
              let renderer = metalRenderer else {
            return false
        }
        let w = imageWidth, h = imageHeight
        let preserveArch = hasPreservedArch
        let mountCtxForWarp = currentMountContext
        let isCardSource = preserveArch || (mountCtxForWarp != nil)
        let rawTx = windowShiftX
        let maxArchShift = Double(w) * 0.28
        let tx = (preserveArch || isCardSource) ? min(maxArchShift, max(-maxArchShift, rawTx)) : rawTx
        let keepAR = keepOriginalAspectRatio
        let existingModel = cachedColorCorrectionModel
        let existingFlow = cachedRAFTFlowForColor
        let existingRefTx = cachedColorCorrectionRefShiftX
        let swappedForFull = isSwapped

        let res = await Task.detached(priority: .userInitiated) { () -> ([UInt8], [UInt8], [UInt8], [UInt8], [UInt8], [UInt8], [UInt8]?, Int, Int, StudioRAFTFlowResult?, StereoColorCorrectionModel?, Double, Double)? in
            let shiftL = HomographyGeometry.translation(dx: -0.5 * tx, dy: 0) * rectRes.homographyLeftPixel
            let shiftR = HomographyGeometry.translation(dx: +0.5 * tx, dy: 0) * rectRes.homographyRightPixel
            let corners = [SIMD2(0.0, 0.0), SIMD2(Double(w), 0.0), SIMD2(Double(w), Double(h)), SIMD2(0.0, Double(h))]
            let quadL = corners.compactMap { HomographyGeometry.project($0, by: shiftL) }
            let quadR = corners.compactMap { HomographyGeometry.project($0, by: shiftR) }
            guard quadL.count == 4, quadR.count == 4 else { return nil }
            let cropOrigin: SIMD2<Double>
            let rawCW: Int
            let rawCH: Int
            if preserveArch {
                let minCommonX = max(quadL.map { $0.x }.min() ?? 0.0, quadR.map { $0.x }.min() ?? 0.0)
                let maxCommonX = min(quadL.map { $0.x }.max() ?? Double(w), quadR.map { $0.x }.max() ?? Double(w))
                let minCommonY = max(quadL.map { $0.y }.min() ?? 0.0, quadR.map { $0.y }.min() ?? 0.0)

                let originX = ceil(max(0.0, minCommonX))
                let originY = ceil(max(0.0, minCommonY))
                let endX = floor(min(Double(w), maxCommonX))
                let endY = floor(Double(h))

                cropOrigin = SIMD2<Double>(originX, originY)
                rawCW = max(16, Int(endX - originX))
                rawCH = max(16, Int(endY - originY))
            } else {
                let poly = ConvexPolygonRect.intersectConvexPolygons(quadL, quadR)
                let aspect: Double? = keepAR ? (Double(w) / Double(h)) : nil
                guard let maair = ConvexPolygonRect.largestAxisParallelInscribedRectangle(in: poly, aspectRatio: aspect) else {
                    return nil
                }
                let insetVal = isCardSource ? 1.5 : 4.0
                let inset = (maair.maxX - maair.minX > 48 && maair.maxY - maair.minY > 48) ? insetVal : 0.0
                cropOrigin = SIMD2<Double>(ceil(maair.minX + inset), ceil(maair.minY + inset))
                rawCW = max(16, Int(floor(maair.maxX - inset) - cropOrigin.x))
                rawCH = max(16, Int(floor(maair.maxY - inset) - cropOrigin.y))
            }

            let warpSrcL: [UInt8]
            let warpSrcR: [UInt8]
            if preserveArch,
               let mctx = mountCtxForWarp,
               mctx.unmaskedWidth == w, mctx.unmaskedHeight == h,
               mctx.unmaskedLeftRGB.count == w * h * 3, mctx.unmaskedRightRGB.count == w * h * 3 {
                warpSrcL = mctx.unmaskedLeftRGB
                warpSrcR = mctx.unmaskedRightRGB
            } else {
                warpSrcL = lRGB
                warpSrcR = rRGB
            }
            guard let rawWarpedL = try? renderer.warpRGB8(rgbData: warpSrcL, srcWidth: w, srcHeight: h, forwardHomography: shiftL, cropOrigin: cropOrigin, dstWidth: rawCW, dstHeight: rawCH),
                  let rawWarpedR = try? renderer.warpRGB8(rgbData: warpSrcR, srcWidth: w, srcHeight: h, forwardHomography: shiftR, cropOrigin: cropOrigin, dstWidth: rawCW, dstHeight: rawCH) else {
                return nil
            }
            var rawAlphaL: [UInt8]? = nil
            var rawAlphaR: [UInt8]? = nil
            if preserveArch,
               let mctx = mountCtxForWarp,
               mctx.unmaskedWidth == w, mctx.unmaskedHeight == h,
               mctx.unmaskedAlphaL.count == w * h, mctx.unmaskedAlphaR.count == w * h {
                rawAlphaL = try? renderer.warpMask8(maskData: mctx.unmaskedAlphaL, srcWidth: w, srcHeight: h, forwardHomography: shiftL, cropOrigin: cropOrigin, dstWidth: rawCW, dstHeight: rawCH)
                rawAlphaR = try? renderer.warpMask8(maskData: mctx.unmaskedAlphaR, srcWidth: w, srcHeight: h, forwardHomography: shiftR, cropOrigin: cropOrigin, dstWidth: rawCW, dstHeight: rawCH)
            }
            var (warpedL, warpedR, cw, ch) = preserveArch
                ? (rawWarpedL, rawWarpedR, rawCW, rawCH)
                : StereoImageComposer.trimEdgeColorFringe(left: rawWarpedL, right: rawWarpedR, alphaL: &rawAlphaL, alphaR: &rawAlphaR, width: rawCW, height: rawCH)
            let syncedMask: [UInt8]? = {
                guard let aL = rawAlphaL, let aR = rawAlphaR else { return nil }
                return StereoAlignmentEngine.buildIntersectionMask(alphaL: aL, alphaR: aR, width: cw, height: ch).mask
            }()
            let preColorL = warpedL
            let preColorR = warpedR
            var outFlow = existingFlow
            var outModel = existingModel
            var outRefTx = existingRefTx

            if colorMode != .off {
                if colorEngine == .raftSpatial {
                    if let model = existingModel, model.mode == colorMode {
                        let dtx = tx - existingRefTx
                        let denomW = Double(max(1, cw))
                        let applied = StereoRAFTColorMatcher.apply(
                            model: model,
                            leftRGB: preColorL,
                            rightRGB: preColorR,
                            width: cw,
                            height: ch,
                            strength: colorStrength,
                            shiftOffsetNormLeft: -0.5 * dtx / denomW,
                            shiftOffsetNormRight: +0.5 * dtx / denomW
                        )
                        warpedL = applied.left
                        warpedR = applied.right
                    } else {
                        let outcome = StereoRAFTColorMatcher.estimateWithFlowAndApply(
                            leftRGB: preColorL,
                            rightRGB: preColorR,
                            width: cw,
                            height: ch,
                            mode: colorMode,
                            engine: .raftSpatial,
                            strength: colorStrength,
                            cardMask: syncedMask,
                            flowOptions: StudioRAFTFlowOptions(
                                iterations: 12,
                                computeUnits: .all,
                                bidirectional: true,
                                releaseAfterInference: releaseRAFT
                            )
                        )
                        warpedL = outcome.left
                        warpedR = outcome.right
                        outFlow = outcome.flow
                        outModel = outcome.model
                        outRefTx = tx
                    }
                } else {
                    let matched = StereoRAFTColorMatcher.applyHistogramFallback(
                        leftRGB: preColorL,
                        rightRGB: preColorR,
                        width: cw,
                        height: ch,
                        mode: colorMode,
                        strength: colorStrength
                    )
                    warpedL = matched.left
                    warpedR = matched.right
                }
            }
            if removeNoise {
                let cleaned = UnilateralNoiseRemover.clean(leftRGB: warpedL, rightRGB: warpedR, width: cw, height: ch)
                warpedL = cleaned.left
                warpedR = cleaned.right
            }
            let preBaselineL = warpedL
            let preBaselineR = warpedR
            var appliedBaseScale = 1.0
            if abs(baselineScale - 1.0) >= 1e-4 {
                if outFlow == nil, let dir = StereoRAFTColorMatcher.resolveRAFTModelsDirectory() {
                    ViewStereoLLMService.evictSharedForHeavyWorkloadIfNeeded(estimatedBytes: 600 * 1024 * 1024)
                    if let estFlow = try? StudioRAFTFlowEngine.shared.estimateFlow(
                        leftRGB: preColorL, rightRGB: preColorR, width: cw, height: ch,
                        modelsDirectory: dir,
                        options: StudioRAFTFlowOptions(iterations: 12, computeUnits: .all, bidirectional: true, releaseAfterInference: releaseRAFT)
                    ) {
                        outFlow = estFlow
                        outRefTx = tx
                    }
                }
                if let flow = outFlow {
                    let reb = StudioRAFTRebaseliner.rebaseline(
                        leftRGB: preBaselineL, rightRGB: preBaselineR, width: cw, height: ch,
                        flow: flow, scale: baselineScale, isSwapped: swappedForFull,
                        shiftDeltaX: tx - outRefTx, cardMask: syncedMask
                    )
                    if !reb.wasBypassed {
                        warpedL = reb.leftRGB
                        warpedR = reb.rightRGB
                        appliedBaseScale = reb.appliedScale
                    }
                }
            }
            if preserveArch && syncedMask == nil {
                let archParams = StereoCardSegmenter.shared.currentArchParams
                StereoCardSegmenter.applyArchMaskPair(&warpedL, &warpedR, width: cw, height: ch, params: archParams, extraInsetRatio: 0.008, cardLuma: StereoCardSegmenter.shared.currentCardLuma)
            }
            return (warpedL, warpedR, preColorL, preColorR, preBaselineL, preBaselineR, syncedMask, cw, ch, outFlow, outModel, outRefTx, appliedBaseScale)
        }.value

        guard let (warpedL, warpedR, preColorL, preColorR, preBaselineL, preBaselineR, syncedMask, cw, ch, outFlow, outModel, outRefTx, appliedBaseScale) = res else { return false }
        alignedLeftRGB = warpedL
        alignedRightRGB = warpedR
        alignedPreColorLeftRGB = preColorL
        alignedPreColorRightRGB = preColorR
        alignedPreBaselineLeftRGB = preBaselineL
        alignedPreBaselineRightRGB = preBaselineR
        alignedCardMask = syncedMask
        croppedWidth = cw
        croppedHeight = ch
        storeCachedRAFTFlow(outFlow, refWidth: cw, refHeight: ch, refWindowShiftX: outRefTx)
        cachedColorCorrectionModel = outModel
        cachedColorCorrectionRefShiftX = outRefTx
        lastFullResShiftX = tx
        lastFullResRemoveNoise = removeNoise
        lastFullResColorMode = colorMode
        lastFullResColorEngine = colorEngine
        lastFullResColorStrength = colorStrength
        lastFullResBaselineScale = appliedBaseScale
        return true
    }

    // MARK: - Auto Color Matching

    func applyAutoColor(leftReference: Bool) {
        applyAutoColor(mode: leftReference ? .left : .right)
    }

    func applyAutoColor(mode: StereoAutoColorMode) {
        guard hasLoadedImages, mode != .off else { return }
        if stereoReconstructionMode.isSingleEyeDepth {
            statusMessage = String(localized: "Auto color match is skipped in single-eye 2D→3D mode.")
            return
        }
        let colorEngine = effectiveAutoColorEngine
        let colorStrength = autoColorStrength
        let releaseRAFT = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
        isProcessing = true
        statusMessage = "Matching color..."
        Task {
            if isAligned {
                _ = await ensureFullResAlignedSynced()
            }
            let wasAligned = isAligned
            let sourceL: [UInt8]? = wasAligned ? (alignedPreColorLeftRGB ?? alignedLeftRGB) : rawLeftRGB
            let sourceR: [UInt8]? = wasAligned ? (alignedPreColorRightRGB ?? alignedRightRGB) : rawRightRGB
            guard let l = sourceL, let r = sourceR else {
                isProcessing = false
                return
            }
            let w = activeWidth, h = activeHeight
            let mask = wasAligned ? alignedCardMask : nil
            let existingFlow = cachedRAFTFlowForColor
            let currentTx = windowShiftX
            let rPrevL = rectifiedPreviewLeftRGB
            let rPrevR = rectifiedPreviewRightRGB
            let rPrevW = rectifiedPreviewWidth
            let rPrevH = rectifiedPreviewHeight

            let result = await Task.detached(priority: .userInitiated) { () -> ([UInt8], [UInt8], [UInt8], [UInt8], Int, Int, [UInt8]?, [UInt8]?, StudioRAFTFlowResult?, StereoColorCorrectionModel?, Bool) in
                let resL: [UInt8]
                let resR: [UInt8]
                var outFlow = existingFlow
                var outModel: StereoColorCorrectionModel? = nil
                var usedFallback = false

                if colorEngine == .raftSpatial {
                    if let flow = existingFlow, flow.sourceWidth == w, flow.sourceHeight == h,
                       case .estimated(let model) = StereoRAFTColorMatcher.estimate(
                           leftRGB: l,
                           rightRGB: r,
                           width: w,
                           height: h,
                           mode: mode,
                           flow: flow,
                           cardMask: mask
                       ) {
                        let applied = StereoRAFTColorMatcher.apply(
                            model: model,
                            leftRGB: l,
                            rightRGB: r,
                            width: w,
                            height: h,
                            strength: colorStrength
                        )
                        resL = applied.left
                        resR = applied.right
                        outModel = model
                    } else {
                        let outcome = StereoRAFTColorMatcher.estimateWithFlowAndApply(
                            leftRGB: l,
                            rightRGB: r,
                            width: w,
                            height: h,
                            mode: mode,
                            engine: .raftSpatial,
                            strength: colorStrength,
                            cardMask: mask,
                            flowOptions: StudioRAFTFlowOptions(
                                iterations: 12,
                                computeUnits: .all,
                                bidirectional: true,
                                releaseAfterInference: releaseRAFT
                            )
                        )
                        resL = outcome.left
                        resR = outcome.right
                        outFlow = outcome.flow
                        outModel = outcome.model
                        usedFallback = outcome.usedFallback
                    }
                } else {
                    let fb = StereoRAFTColorMatcher.applyHistogramFallback(
                        leftRGB: l,
                        rightRGB: r,
                        width: w,
                        height: h,
                        mode: mode,
                        strength: colorStrength
                    )
                    resL = fb.left
                    resR = fb.right
                }

                let (pL, pw, ph) = StereoImageComposer.downsampleForPreview(resL, width: w, height: h, maxDim: Self.previewMaxDimension)
                let (pR, _, _) = StereoImageComposer.downsampleForPreview(resR, width: w, height: h, maxDim: Self.previewMaxDimension)

                var outRectL: [UInt8]? = rPrevL
                var outRectR: [UInt8]? = rPrevR
                if wasAligned, let rl = rPrevL, let rr = rPrevR, rPrevW > 0, rPrevH > 0 {
                    if let model = outModel {
                        let appliedRect = StereoRAFTColorMatcher.apply(
                            model: model,
                            leftRGB: rl,
                            rightRGB: rr,
                            width: rPrevW,
                            height: rPrevH,
                            strength: colorStrength
                        )
                        outRectL = appliedRect.left
                        outRectR = appliedRect.right
                    } else {
                        let fbRect = StereoRAFTColorMatcher.applyHistogramFallback(
                            leftRGB: rl,
                            rightRGB: rr,
                            width: rPrevW,
                            height: rPrevH,
                            mode: mode,
                            strength: colorStrength
                        )
                        outRectL = fbRect.left
                        outRectR = fbRect.right
                    }
                }
                return (resL, resR, pL, pR, pw, ph, outRectL, outRectR, outFlow, outModel, usedFallback)
            }.value

            if isAligned {
                if alignedPreColorLeftRGB == nil {
                    alignedPreColorLeftRGB = l
                    alignedPreColorRightRGB = r
                }
                alignedLeftRGB = result.0
                alignedRightRGB = result.1
                previewAlignedLeftRGB = result.2
                previewAlignedRightRGB = result.3
                previewCroppedWidth = result.4
                previewCroppedHeight = result.5
                rectifiedPreviewLeftRGB = result.6
                rectifiedPreviewRightRGB = result.7
                storeCachedRAFTFlow(result.8, refWidth: w, refHeight: h, refWindowShiftX: currentTx)
                cachedColorCorrectionModel = result.9
                cachedColorCorrectionRefShiftX = currentTx
                lastFullResColorMode = mode
                lastFullResColorEngine = colorEngine
                lastFullResColorStrength = colorStrength
            } else {
                rawLeftRGB = result.0
                rawRightRGB = result.1
                previewRawLeftRGB = result.2
                previewRawRightRGB = result.3
                previewWidth = result.4
                previewHeight = result.5
            }
            isProcessing = false
            switch mode {
            case .symmetric:
                statusMessage = result.10 ? "Matched color symmetrically (histogram fallback)." : "Matched color symmetrically."
            case .left:
                statusMessage = result.10 ? "Matched color to Left (histogram fallback)." : "Matched color to Left."
            case .right:
                statusMessage = result.10 ? "Matched color to Right (histogram fallback)." : "Matched color to Right."
            case .off:
                break
            }
            renderDisplayPreview()
        }
    }

    // MARK: - Preview & Export

    func renderDisplayPreview() {
        guard var l = activePreviewLeftRGB, var r = activePreviewRightRGB else {
            displayImage = nil
            return
        }
        let w = activePreviewWidth, h = activePreviewHeight
        let curvature = mountCurvature
        let keystone = mountKeystone
        if abs(curvature) > 0.001 || abs(keystone) > 0.001 {
            l = StereoImageComposer.applyCylindricalDewarpRGB(l, width: w, height: h, curvature: curvature, keystone: keystone)
            r = StereoImageComposer.applyCylindricalDewarpRGB(r, width: w, height: h, curvature: curvature, keystone: keystone)
        }
        let mode = displayMode
        let style = frameStyle
        let swapped = isSwapped
        let negInverted = isNegativeInverted
        let cardCfg = appliedCardMountConfig
        let mountCtx = currentMountContext
        let mountHint = cachedMountHint
        let prevMask = activePreviewCardMask
        let preserveArch = hasPreservedArch
        let restOpts = makeVintageRestorationOptions()
        let detailOpts = makeDetailRestorationOptions()
        let colorOpts = makeColorizationOptions()
        let removeStamp = effectiveRemoveRedStamp()
        let crossEyeOpts = effectiveCrossEyePatchOptions()
        let showCrossEyeOverlay = showCrossEyeCandidateOverlay && !isShowingBeforeRestoration
        let cachedFlowSnapshot = cachedRAFTFlow
        let currentShiftTx = windowShiftX
        let swappedForCrossEye = isSwapped
        previewRenderGeneration += 1
        let gen = previewRenderGeneration
        let showHeavyProgress = !detailOpts.isIdentity || !colorOpts.isIdentity
        let isJa = Locale.preferredLanguages.first?.hasPrefix("ja") ?? true
        if showHeavyProgress {
            isRestoringPreview = true
            restorationProgress = 0.06
            restorationProgressMessage = isJa ? "古写真復元を準備中..." : "Preparing photo restoration..."
        }

        Task {
            let image = await Task.detached(priority: .userInitiated) { () -> NSImage? in
                var dispL = l
                var dispR = r
                if negInverted {
                    StereoImageComposer.invertNegativeRGB(&dispL)
                    StereoImageComposer.invertNegativeRGB(&dispR)
                }
                if !restOpts.isIdentity || !detailOpts.isIdentity || !colorOpts.isIdentity || removeStamp || !crossEyeOpts.isIdentity {
                    let restored = StereoVintageRestorationEngine.applyVintagePipeline(
                        left: dispL,
                        right: dispR,
                        width: w,
                        height: h,
                        toneOptions: restOpts,
                        detailOptions: detailOpts,
                        colorOptions: colorOpts,
                        removeRedStamp: removeStamp,
                        crossEyeOptions: crossEyeOpts,
                        crossEyeFlow: cachedFlowSnapshot?.flow,
                        crossEyeIsSwapped: swappedForCrossEye,
                        crossEyeShiftDeltaX: cachedFlowSnapshot.map { currentShiftTx - $0.refWindowShiftX } ?? 0.0,
                        crossEyeCardMask: prevMask,
                        stageChanged: { stageLabel in
                            Task { @MainActor in
                                if self.previewRenderGeneration == gen {
                                    self.restorationProgressMessage = stageLabel
                                }
                            }
                        },
                        progress: { p in
                            Task { @MainActor in
                                if self.previewRenderGeneration == gen {
                                    self.restorationProgress = 0.08 + p * 0.84
                                }
                            }
                        }
                    )
                    dispL = restored.left
                    dispR = restored.right
                    if ViewStereoSettings.shared.releaseAIModelsAfterGeneration {
                        StereoVintageRestorationEngine.releaseCachedModels()
                    }
                }
                if mode != .stereoviewCard {
                    StereoImageComposer.applyFrameStyleIfNeeded(left: &dispL, right: &dispR, width: w, height: h, style: style)
                }
                if showCrossEyeOverlay, let flow = cachedFlowSnapshot?.flow {
                    let overlayOpts = StereoCrossEyePatchOptions(
                        isEnabled: true,
                        targetEye: crossEyeOpts.targetEye,
                        manualStrokes: crossEyeOpts.manualStrokes
                    )
                    let overlayMasks = StereoCrossEyePatcher.buildMasks(
                        leftRGB: dispL,
                        rightRGB: dispR,
                        width: w,
                        height: h,
                        flow: flow,
                        isSwapped: swappedForCrossEye,
                        shiftDeltaX: cachedFlowSnapshot.map { currentShiftTx - $0.refWindowShiftX } ?? 0.0,
                        cardMask: prevMask,
                        options: overlayOpts
                    )
                    StereoCrossEyePatcher.applyCandidateOverlay(leftRGB: &dispL, rightRGB: &dispR, masks: overlayMasks)
                    let cL = overlayMasks.leftPixelCount
                    let cR = overlayMasks.rightPixelCount
                    Task { @MainActor in
                        if self.previewRenderGeneration == gen {
                            self.updateCrossEyeCandidateStatus(leftCount: cL, rightCount: cR)
                        }
                    }
                }
                let trimmed = StereoImageComposer.trimToTightBoundingBox(
                    left: dispL, right: dispR,
                    mask: (mode == .stereoviewCard || preserveArch) ? prevMask : nil,
                    width: w, height: h
                )
                let tl = trimmed.left, tr = trimmed.right, tMask = trimmed.mask, tw = trimmed.width, th = trimmed.height

                return StereoImageComposer.renderPreviewNSImage(
                    left: tl, right: tr, width: tw, height: th,
                    mode: mode, isSwapped: swapped, transparentCorners: true,
                    cardConfig: cardCfg, mountContext: mountCtx, mountHint: mountHint,
                    cardAlphaMask: tMask
                )
            }.value
            guard gen == self.previewRenderGeneration else { return }
            if showHeavyProgress {
                isRestoringPreview = false
                restorationProgress = 0.0
            }
            displayImage = image
        }
    }

    // MARK: - .vstereo ハイブリッド・サイドカー非破壊保存 & ViewStereo_Settings.json 統合

    /// レガシーな .vstereo サイドカーから FolderItemSettings を復元・変換する（互換ラッパー）
    static func folderItemSettings(from sidecar: ViewStereoSidecarPayload, baseline: FolderItemSettings? = nil) -> FolderItemSettings {
        StereoPersistenceCoordinator.folderItemSettings(from: sidecar, baseline: baseline)
    }

    /// 現在開いている画像の調整内容をフォルダ統合設定（ViewStereo_Settings.json）に保存する
    func saveSidecarForCurrentImage(silent: Bool = false) {
        guard hasLoadedImages else { return }
        captureActiveItemSettingsToFolderMap(force: true)
        saveWorkspaceFolderSettings()
    }

    func applySidecarIfPresent(for url: URL) {
        guard let loaded = StereoSidecarCodec.load(for: url) else {
            return
        }
        switch loaded.sidecar {
        case .v1(let s):
            isSwapped = s.isSwapped
            windowShiftX = s.windowShiftX
            if let mode = StereoCardMode(rawValue: s.stereoCardModeRaw) { stereoCardMode = mode }
            if let frame = StereoFrameStyle(rawValue: s.frameStyleRaw) { frameStyle = frame }
            if let color = StereoAutoColorMode(rawValue: s.autoColorModeRaw) { autoColorMode = color }
            keepOriginalAspectRatio = s.keepOriginalAspectRatio
            virtualDepthBasePercent = s.virtualDepthBasePercent
            depthGamma = s.depthGamma
            if let el = StereoExportLayout(rawValue: s.exportLayoutRaw) { exportLayout = el }
            if let ef = StereoExportImageFormat(rawValue: s.exportImageFormatRaw) { exportImageFormat = ef }
        case .v2(let doc):
            applyFolderItemSettingsFields(doc.settings, itemKey: url.lastPathComponent)
        }
    }

    /// 選択された .vstereo ファイル群（v1 / v2 両対応）を直接デコードし、現在の ViewStereo_Settings.json にマージ統合する
    @discardableResult
    func importAndMergeSidecarFiles(urls: [URL]) -> Int {
        guard let folder = currentFolderRootURL() else { return 0 }
        let importedKeys = StereoPersistenceCoordinator.mergeSidecarFiles(
            urls: urls,
            in: folder,
            into: &folderSettingsMap
        )
        for key in importedKeys {
            browserStore.adjustedItemKeys.insert(key)
        }
        let importedCount = importedKeys.count
        if importedCount > 0 {
            saveWorkspaceFolderSettings()
            statusMessage = String(
                format: String(localized: "Merged %lld .vstereo sidecar(s) into ViewStereo_Settings.json"),
                Int64(importedCount)
            )
            if let url = leftURL {
                if let rURL = rightURL, url != rURL {
                    loadSeparateImages(left: url, right: rURL)
                } else {
                    loadSingleSBSImage(url: url)
                }
            }
        }
        return importedCount
    }

    /// フォルダ内のレガシーな .vstereo サイドカーファイルを検出し、ViewStereo_Settings.json へ自動統合移行する
    func migrateLegacySidecarsIntoFolderSettings(folder: URL) {
        let sidecarURLs = StereoPersistenceCoordinator.collectSidecarURLs(in: folder)
        if !sidecarURLs.isEmpty {
            let count = importAndMergeSidecarFiles(urls: sidecarURLs)
            if count > 0 {
                NSLog("[ViewStereo] Successfully migrated %d legacy .vstereo file(s) into ViewStereo_Settings.json", count)
            }
        }
    }

    /// OpenPanel を表示して、外部または既存の .vstereo ファイルやフォルダを選択して一括統合する
    func openImportSidecarPanel(in window: NSWindow? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Import and Merge")
        panel.message = String(localized: "Select .vstereo files or folders to merge into ViewStereo_Settings.json.")
        if let root = currentFolderRootURL() {
            panel.directoryURL = root
        }

        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK else { return }
            let targetSidecarURLs = StereoPersistenceCoordinator.collectSidecarURLs(from: panel.urls)
            let count = self.importAndMergeSidecarFiles(urls: targetSidecarURLs)
            if count == 0 {
                self.statusMessage = String(localized: "No valid .vstereo files were found to import.")
            }
        }

        if let win = window ?? NSApp.keyWindow {
            panel.beginSheetModal(for: win, completionHandler: handler)
        } else {
            let res = panel.runModal()
            handler(res)
        }
    }

    // MARK: - フォルダ単位の個別設定ファイル（ViewStereo_Settings.json）

    func currentFolderRootURL() -> URL? {
        StereoPersistenceCoordinator.resolveFolderRootURL(
            batchInputFolder: batchInputFolder,
            isVirtualSelection: browserStore.isVirtualSelection,
            browserRootFolder: browserStore.rootFolder,
            leftURL: leftURL
        )
    }

    func currentFolderItemKey(for url: URL? = nil) -> String? {
        guard let root = currentFolderRootURL(),
              let target = url ?? leftURL else {
            return nil
        }
        return WorkspaceFolderSettingsStore.relativeKey(for: target, in: root)
    }

    func autoMaskGuideSnapshot() -> FolderMaskGuideOverride? {
        StereoPersistenceCoordinator.autoMaskGuideSnapshot(from: currentMountContext)
    }

    func snapshotCurrentItemSettings() -> FolderItemSettings {
        let existingVerso = currentFolderItemKey().flatMap { folderSettingsMap[$0] }
        return FolderItemSettings(
            updatedAt: Date(),
            stereoCardModeRaw: stereoCardMode.rawValue,
            useCoreMLCardSegmentation: useCoreMLCardSegmentation,
            frameStyleRaw: frameStyle.rawValue,
            autoAlignOnLoad: autoAlignOnLoad,
            autoColorModeRaw: autoColorMode.rawValue,
            autoColorEngineRaw: itemAutoColorEngineOverride?.rawValue,
            autoColorStrength: abs(autoColorStrength - 1.0) > 1e-4 ? autoColorStrength : nil,
            keepOriginalAspectRatio: keepOriginalAspectRatio,
            usePersonMotionMask: usePersonMotionMask,
            useAttentionSaliency: useAttentionSaliency,
            removeUnilateralNoise: removeUnilateralNoise,
            isSwapped: isSwapped,
            isNegativeInverted: isNegativeInverted,
            windowShiftX: windowShiftX,
            stereoBaselineScale: abs(stereoBaselineScale - 1.0) > 1e-4 ? stereoBaselineScale : nil,
            maskGuideOverride: currentMaskGuideOverride,
            cardDewarpParams: {
                guard !cardDewarpParams.isIdentity else { return nil }
                var p = cardDewarpParams
                p.previewFlattened = false
                return p
            }(),
            autoOptimalShiftX: (isAligned || abs(autoOptimalShiftX) > 1e-6) ? autoOptimalShiftX : nil,
            autoMaskGuide: autoMaskGuideSnapshot(),
            cardMountPresetRaw: cardMountPreset.rawValue,
            cardSizeSpecRaw: cardSizeSpec.rawValue,
            cardPrintCutStyleRaw: cardPrintCutStyle.rawValue,
            cardCenterGapStyleRaw: cardCenterGapStyle.rawValue,
            cardTextModeRaw: cardTextMode.rawValue,
            cardBottomCaption: cardBottomCaption,
            cardTopCenterText: "",
            cardLeftMarginText: cardLeftMarginText,
            cardRightMarginText: cardRightMarginText,
            cardUseFilenameAsCaption: cardUseFilenameAsCaption,
            cardUniformSlotFill: cardUniformSlotFill,
            cardDigestLanguageRaw: cardDigestLanguage.rawValue,
            cardDigestManualPrimary: cardDigestManualPrimary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : cardDigestManualPrimary,
            cardDigestManualSecondary: cardDigestManualSecondary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : cardDigestManualSecondary,
            isRestorationEnabled: isRestorationEnabled,
            removeRedStamp: removeRedStamp,
            crossEyePatchEnabled: crossEyePatchEnabled ? true : nil,
            crossEyePatchTargetEyeRaw: (crossEyePatchEnabled || crossEyePatchTargetEye != .auto) ? crossEyePatchTargetEye.rawValue : nil,
            crossEyePatchStrokes: crossEyePatchStrokes.isEmpty ? nil : crossEyePatchStrokes,
            restorationPrintToneRaw: restorationPrintTone.rawValue,
            restorationAutoLevel: restorationAutoLevel,
            restorationLocalContrast: restorationLocalContrast,
            restorationDeblurStrength: restorationDeblurStrength,
            restorationTextureProtection: restorationTextureProtection,
            restorationColorizationModeRaw: restorationColorizationMode.rawValue,
            restorationColorStrength: restorationColorStrength,
            restorationPaperWarmth: restorationPaperWarmth,
            virtualDepthBasePercent: virtualDepthBasePercent,
            depthGamma: depthGamma,
            exportLayoutRaw: exportLayout.rawValue,
            exportImageFormatRaw: exportImageFormat.rawValue,
            inputInterpretationRaw: inputInterpretation.rawValue,
            stereoReconstructionModeRaw: stereoReconstructionMode.storageKey,
            archivalMetadataOverride: activeArchivalMetadataOverride,
            archivalTranslationJa: activeArchivalTranslationJa.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : activeArchivalTranslationJa,
            versoRelativePath: existingVerso?.versoRelativePath,
            versoPairingDisabled: existingVerso?.versoPairingDisabled,
            versoRotationOverride: existingVerso?.versoRotationOverride
        )
    }

    // MARK: - Recipe Undo / Redo Actions

    func performUndo() {
        switch surfaceMode {
        case .workbench:
            activeWorkbenchSession?.undoLastAction()
        case .editor:
            undoRecipe()
        case .library:
            break
        }
    }

    func performRedo() {
        switch surfaceMode {
        case .workbench:
            activeWorkbenchSession?.redoLastAction()
        case .editor:
            redoRecipe()
        case .library:
            break
        }
    }

    func clearRecipeUndoHistory() {
        syncRecipeUndoFlags(from: recipeUndoController.clear())
    }

    private func syncRecipeUndoFlags(from state: RecipeUndoState) {
        canUndoRecipe = state.canUndo
        canRedoRecipe = state.canRedo
        undoRecipeActionName = state.undoActionName
        redoRecipeActionName = state.redoActionName
    }

    func pushRecipeUndoSnapshot(_ snap: FolderItemSettings? = nil, actionName: String? = nil) {
        guard !recipeUndoController.isApplyingUndoRedo, hasLoadedImages else { return }
        let target = snap ?? snapshotCurrentItemSettings()
        syncRecipeUndoFlags(from: recipeUndoController.push(target, actionName: actionName))
    }

    func beginRecipeSliderUndo(actionName: String? = nil) {
        guard !recipeUndoController.isApplyingUndoRedo, hasLoadedImages else { return }
        recipeUndoController.beginSliderTransaction(
            snapshotProvider: { self.snapshotCurrentItemSettings() },
            actionName: actionName
        )
    }

    func endRecipeSliderUndo() {
        guard hasLoadedImages else { return }
        if let state = recipeUndoController.endSliderTransaction(currentSnapshot: snapshotCurrentItemSettings()) {
            syncRecipeUndoFlags(from: state)
        }
    }

    func undoRecipe() {
        if let state = recipeUndoController.performUndo(
            currentSnapshot: snapshotCurrentItemSettings(),
            apply: { self.applyRecipeSnapshot($0) }
        ) {
            syncRecipeUndoFlags(from: state)
        }
    }

    func redoRecipe() {
        if let state = recipeUndoController.performRedo(
            currentSnapshot: snapshotCurrentItemSettings(),
            apply: { self.applyRecipeSnapshot($0) }
        ) {
            syncRecipeUndoFlags(from: state)
        }
    }

    private func applyRecipeSnapshot(_ snap: FolderItemSettings) {
        if let m = StereoCardMode(rawValue: snap.stereoCardModeRaw) { stereoCardMode = m }
        useCoreMLCardSegmentation = snap.useCoreMLCardSegmentation
        if let f = StereoFrameStyle(rawValue: snap.frameStyleRaw) { frameStyle = f }
        autoAlignOnLoad = snap.autoAlignOnLoad
        if let c = StereoAutoColorMode(rawValue: snap.autoColorModeRaw) { autoColorMode = c }
        itemAutoColorEngineOverride = snap.autoColorEngineRaw.flatMap { StereoAutoColorEngine(rawValue: $0) }
        autoColorStrength = snap.resolvedAutoColorStrength
        keepOriginalAspectRatio = snap.keepOriginalAspectRatio
        usePersonMotionMask = snap.usePersonMotionMask
        useAttentionSaliency = snap.useAttentionSaliency
        removeUnilateralNoise = snap.removeUnilateralNoise

        isSwapped = snap.isSwapped
        isNegativeInverted = snap.isNegativeInverted ?? false
        windowShiftX = snap.windowShiftX
        stereoBaselineScale = snap.resolvedStereoBaselineScale
        currentMaskGuideOverride = snap.maskGuideOverride
        cardDewarpParams = (snap.cardDewarpParams?.isIdentity == false) ? snap.cardDewarpParams! : CardDewarpParams()

        if let p = StereoCardMountPreset(rawValue: snap.cardMountPresetRaw) { cardMountPreset = p }
        if let s = StereoCardSizeSpec(rawValue: snap.cardSizeSpecRaw) { cardSizeSpec = s }
        if let cut = StereoCardPrintCutStyle(rawValue: snap.cardPrintCutStyleRaw) { cardPrintCutStyle = cut }
        if let gap = StereoCardCenterGapStyle(rawValue: snap.cardCenterGapStyleRaw) { cardCenterGapStyle = gap }
        cardTextMode = StereoCardTextMode.fromPersistedRaw(snap.cardTextModeRaw)
        cardBottomCaption = snap.cardBottomCaption
        cardLeftMarginText = snap.cardLeftMarginText
        cardRightMarginText = snap.cardRightMarginText
        cardUseFilenameAsCaption = snap.cardUseFilenameAsCaption
        cardUniformSlotFill = snap.cardUniformSlotFill ?? false
        if let langRaw = snap.cardDigestLanguageRaw, let lang = CardDigestLanguage(rawValue: langRaw) {
            cardDigestLanguage = lang
        }
        cardDigestManualPrimary = snap.cardDigestManualPrimary ?? ""
        cardDigestManualSecondary = snap.cardDigestManualSecondary ?? ""

        isRestorationEnabled = snap.isRestorationEnabled
        removeRedStamp = snap.removeRedStamp ?? false
        crossEyePatchEnabled = snap.crossEyePatchEnabled ?? false
        crossEyePatchTargetEye = snap.crossEyePatchTargetEyeRaw.flatMap { StereoCrossEyeTargetEye(rawValue: $0) } ?? .auto
        crossEyePatchStrokes = snap.crossEyePatchStrokes ?? []
        if let tone = VintagePrintTone(rawValue: snap.restorationPrintToneRaw) { restorationPrintTone = tone }
        restorationAutoLevel = snap.restorationAutoLevel
        restorationLocalContrast = snap.restorationLocalContrast
        restorationDeblurStrength = snap.restorationDeblurStrength
        restorationTextureProtection = snap.restorationTextureProtection
        if let cm = StereoColorizationMode(rawValue: snap.restorationColorizationModeRaw) { restorationColorizationMode = cm }
        restorationColorStrength = snap.restorationColorStrength
        restorationPaperWarmth = snap.restorationPaperWarmth

        virtualDepthBasePercent = snap.virtualDepthBasePercent
        depthGamma = snap.depthGamma
        if let el = StereoExportLayout(rawValue: snap.exportLayoutRaw) { exportLayout = el }
        if let ef = StereoExportImageFormat(rawValue: snap.exportImageFormatRaw) { exportImageFormat = ef }

        applyManualWindowShift()
    }

    func captureActiveItemSettingsToFolderMap(force: Bool = false) {
        if !force && isProcessing { return }
        guard hasLoadedImages,
              let key = currentFolderItemKey() else {
            return
        }
        let snap = snapshotCurrentItemSettings()
        let existing = folderSettingsMap[key]
        let modifiedSinceBaseline = currentItemBaselineSettings.map { !$0.isSameValues(as: snap) } ?? false
        guard force || existing != nil || modifiedSinceBaseline else { return }

        if let existing, existing.isSameValues(as: snap) {
            return
        }
        folderSettingsMap[key] = snap
        browserStore.adjustedItemKeys.insert(key)
        syncBrowserReconstructionModes()
        hasUnsavedFolderSettings = true
    }

    @discardableResult
    func applyFolderItemSettingsBeforeLoad(for url: URL) -> FolderItemSettings? {
        // もし folderSettingsMap が空で、親フォルダに ViewStereo_Settings.json / ViewStereo_AutoSettings.json があれば自動ロード
        if folderSettingsMap.isEmpty, initialVerificationsMap.isEmpty, archivalLLMMap.isEmpty, let root = currentFolderRootURL() {
            if let doc = WorkspaceFolderSettingsStore.load(from: root) {
                folderSettingsMap = doc.items
                if let ver = doc.initialVerifications {
                    initialVerificationsMap = ver
                }
                if let ai = doc.archivalLLMByKey {
                    archivalLLMMap = ai
                }
                if let verso = doc.versoOCRByKey {
                    versoOCRMap = verso
                }
                browserStore.folderSettingsByRelKey = folderSettingsMap
                browserStore.adjustedItemKeys = Set(folderSettingsMap.keys)
                syncBrowserReconstructionModes()
                syncBrowserOCRSearchIndex()
            }
        }

        guard let key = currentFolderItemKey(for: url) else {
            pendingRestoredWindowShiftX = nil
            pendingRestoredIsSwapped = nil
            pendingRestoredMaskGuideOverride = nil
            activeArchivalMetadataOverride = nil
            activeArchivalTranslationJa = ""
            archivalLLMWarningMessage = nil
            archivalTranslationScriptWarnings = []
            return nil
        }

        // もし folderSettingsMap にまだ入っていないが、.vstereo（v1 / v2）が存在する場合は自動統合
        if folderSettingsMap[key] == nil, let loaded = StereoSidecarCodec.load(for: url) {
            let converted = loaded.sidecar.toFolderItemSettings()
            folderSettingsMap[key] = converted
            browserStore.adjustedItemKeys.insert(key)
            hasUnsavedFolderSettings = true
        }

        guard let s = folderSettingsMap[key] else {
            pendingRestoredWindowShiftX = nil
            pendingRestoredIsSwapped = nil
            pendingRestoredMaskGuideOverride = nil
            activeArchivalMetadataOverride = nil
            let cached = archivalLLMMap[key]
            let cachedTr = cached?.translatedTextJa ?? ""
            activeArchivalTranslationJa = ArchivalTranslationQualityChecker.isRefusalOrChatBoilerplate(cachedTr) ? "" : cachedTr
            archivalTranslationScriptWarnings = cached?.translationUnexpectedScripts ?? []
            archivalLLMWarningMessage = nil
            return nil
        }

        applyFolderItemSettingsFields(s, itemKey: key)
        return s
    }

    private func applyFolderItemSettingsFields(_ s: FolderItemSettings, itemKey key: String) {
        if let mode = StereoCardMode(rawValue: s.stereoCardModeRaw) { stereoCardMode = mode }
        useCoreMLCardSegmentation = s.useCoreMLCardSegmentation
        if let frame = StereoFrameStyle(rawValue: s.frameStyleRaw) { frameStyle = frame }
        autoAlignOnLoad = s.autoAlignOnLoad
        if let color = StereoAutoColorMode(rawValue: s.autoColorModeRaw) { autoColorMode = color }
        itemAutoColorEngineOverride = s.autoColorEngineRaw.flatMap { StereoAutoColorEngine(rawValue: $0) }
        if let str = s.autoColorStrength {
            autoColorStrength = min(max(str, 0.0), 1.0)
        }
        keepOriginalAspectRatio = s.keepOriginalAspectRatio
        usePersonMotionMask = s.usePersonMotionMask
        useAttentionSaliency = s.useAttentionSaliency
        removeUnilateralNoise = s.removeUnilateralNoise

        if let preset = StereoCardMountPreset(rawValue: s.cardMountPresetRaw) { cardMountPreset = preset }
        if let sizeSpec = StereoCardSizeSpec(rawValue: s.cardSizeSpecRaw) { cardSizeSpec = sizeSpec }
        if let cutStyle = StereoCardPrintCutStyle(rawValue: s.cardPrintCutStyleRaw) { cardPrintCutStyle = cutStyle }
        if let gapStyle = StereoCardCenterGapStyle(rawValue: s.cardCenterGapStyleRaw) { cardCenterGapStyle = gapStyle }
        cardTextMode = StereoCardTextMode.fromPersistedRaw(s.cardTextModeRaw)
        cardBottomCaption = s.cardBottomCaption
        cardLeftMarginText = s.cardLeftMarginText
        cardRightMarginText = s.cardRightMarginText
        cardUseFilenameAsCaption = s.cardUseFilenameAsCaption
        if let uniformFill = s.cardUniformSlotFill { cardUniformSlotFill = uniformFill }
        if let langRaw = s.cardDigestLanguageRaw, let lang = CardDigestLanguage(rawValue: langRaw) {
            cardDigestLanguage = lang
        }
        cardDigestManualPrimary = s.cardDigestManualPrimary ?? ""
        cardDigestManualSecondary = s.cardDigestManualSecondary ?? ""

        isApplyingRestorationBatch = true
        isRestorationEnabled = s.isRestorationEnabled
        if let savedStamp = s.removeRedStamp { removeRedStamp = savedStamp }
        crossEyePatchEnabled = s.crossEyePatchEnabled ?? false
        crossEyePatchTargetEye = s.crossEyePatchTargetEyeRaw.flatMap { StereoCrossEyeTargetEye(rawValue: $0) } ?? .auto
        crossEyePatchStrokes = s.crossEyePatchStrokes ?? []
        showCrossEyeCandidateOverlay = false
        if let tone = VintagePrintTone(rawValue: s.restorationPrintToneRaw) { restorationPrintTone = tone }
        restorationAutoLevel = s.restorationAutoLevel
        restorationLocalContrast = s.restorationLocalContrast
        restorationDeblurStrength = s.restorationDeblurStrength
        restorationTextureProtection = s.restorationTextureProtection
        if let colMode = StereoColorizationMode(rawValue: s.restorationColorizationModeRaw) { restorationColorizationMode = colMode }
        restorationColorStrength = s.restorationColorStrength
        restorationPaperWarmth = s.restorationPaperWarmth
        appliedRestorationOptions = buildPendingVintageRestorationOptions()
        appliedDetailOptions = buildPendingDetailRestorationOptions()
        appliedColorizationOptions = buildPendingColorizationOptions()
        isApplyingRestorationBatch = false

        virtualDepthBasePercent = s.virtualDepthBasePercent
        depthGamma = s.depthGamma
        if let el = StereoExportLayout(rawValue: s.exportLayoutRaw) { exportLayout = el }
        if let ef = StereoExportImageFormat(rawValue: s.exportImageFormatRaw) { exportImageFormat = ef }
        if let interpRaw = s.inputInterpretationRaw, let interp = StereoInputInterpretation(rawValue: interpRaw) {
            inputInterpretation = interp
        } else {
            inputInterpretation = .auto
        }
        if let recRaw = s.stereoReconstructionModeRaw, let rec = StereoReconstructionMode(storageKey: recRaw) {
            stereoReconstructionMode = rec
        } else {
            stereoReconstructionMode = .trueStereo
        }

        pendingRestoredWindowShiftX = s.windowShiftX
        pendingRestoredIsSwapped = s.isSwapped
        pendingRestoredMaskGuideOverride = s.maskGuideOverride
        stereoBaselineScale = s.resolvedStereoBaselineScale
        activeArchivalMetadataOverride = s.archivalMetadataOverride
        let cachedAI = archivalLLMMap[key]
        let rawTr = s.archivalTranslationJa ?? cachedAI?.translatedTextJa ?? ""
        activeArchivalTranslationJa = ArchivalTranslationQualityChecker.isRefusalOrChatBoilerplate(rawTr) ? "" : rawTr
        archivalTranslationScriptWarnings = cachedAI?.translationUnexpectedScripts ?? []
        archivalLLMWarningMessage = nil
        if let savedDewarp = s.cardDewarpParams, !savedDewarp.isIdentity {
            var restored = savedDewarp
            restored.previewFlattened = false
            cardDewarpParams = restored
            print(String(
                format: "[DewarpPersist] restore(relKey=%@, found=true, thetaMax=%.1f, topArch=%.4f, botArch=%.4f)",
                key, restored.effectiveThetaMaxDeg, restored.topArch, restored.bottomArch
            ))
        } else {
            cardDewarpParams = CardDewarpParams()
            print("[DewarpPersist] restore(relKey=\(key), found=false, thetaMax=0.0)")
        }
    }

    /// 指定した 1 アイテムの設定・初期検証レコードだけを O(1) で保存する（中央ライブラリ有効時）
    func saveWorkspaceFolderItem(relKey: String, in folder: URL? = nil, silent: Bool = true) {
        guard let targetFolder = folder ?? currentFolderRootURL() else { return }
        if ViewStereoLibraryManager.shared.useCentralLibrary {
            do {
                try WorkspaceFolderSettingsStore.saveItem(
                    relKey: relKey,
                    settings: folderSettingsMap[relKey],
                    initialVerification: initialVerificationsMap[relKey],
                    archivalLLM: archivalLLMMap[relKey],
                    in: targetFolder
                )
            } catch {
                if !silent {
                    statusMessage = String(
                        format: String(localized: "Failed to save folder settings: %@"),
                        error.localizedDescription
                    )
                }
            }
        } else {
            saveWorkspaceFolderSettings(silent: silent)
        }
    }

    func saveWorkspaceFolderSettings(silent: Bool = false) {
        guard let folder = currentFolderRootURL() else { return }
        if hasLoadedImages {
            captureActiveItemSettingsToFolderMap(force: !silent)
            if !silent {
                invalidatePreviewCacheForCurrentItem()
            }
        }
        // 中央ライブラリ有効時のサイレント保存で単一アイテムがアクティブな場合は、その1ファイルだけを O(1) 保存する
        if silent,
           ViewStereoLibraryManager.shared.useCentralLibrary,
           hasLoadedImages,
           let url = leftURL,
           let relKey = WorkspaceFolderSettingsStore.relativeKey(for: url, in: folder) {
            saveWorkspaceFolderItem(relKey: relKey, in: folder, silent: true)
            return
        }
        do {
            let savedURL = try StereoPersistenceCoordinator.saveFolderDocument(
                items: folderSettingsMap,
                initialVerifications: initialVerificationsMap,
                archivalLLMByKey: archivalLLMMap,
                to: folder
            )
            if !silent {
                hasUnsavedFolderSettings = false
                browserStore.adjustedItemKeys = Set(folderSettingsMap.keys)
                syncBrowserReconstructionModes()
                syncBrowserOCRSearchIndex()
                if hasLoadedImages {
                    currentItemBaselineSettings = snapshotCurrentItemSettings()
                }
                statusMessage = String(
                    format: String(localized: "Saved folder settings (%lld items): %@"),
                    Int64(folderSettingsMap.count),
                    savedURL.lastPathComponent
                )
            }
        } catch {
            if !silent {
                statusMessage = String(
                    format: String(localized: "Failed to save folder settings: %@"),
                    error.localizedDescription
                )
            }
        }
    }

    /// 現在の修復・整準済み画像を共有ステージング経由で他の StereoStudio アプリへハンドオフする
    func sendToStudioApp(_ target: StudioAppTarget) {
        guard hasLoadedImages else { return }
        saveSidecarForCurrentImage(silent: true)

        // 未インストール時は公式サイトへ案内するクロスセルダイアログを表示
        if !StudioHandoffManager.isTargetAppInstalled(target) {
            let alert = NSAlert()
            alert.messageText = String(format: String(localized: "%@ is Not Installed"), target.displayName)
            alert.informativeText = String(
                format: String(localized: "To open this image directly in %@, please download and install it from the official StereoStudio Labs website."),
                target.displayName
            )
            alert.alertStyle = .informational
            alert.addButton(withTitle: String(localized: "Open Official Website"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(target.officialURL)
            }
            return
        }

        let swapped = isSwapped
        let negInverted = isNegativeInverted
        let title = leftURL?.deletingPathExtension().lastPathComponent ?? "ViewStereo_Handoff"
        let shiftX = windowShiftX
        let isDepthSynth = stereoReconstructionMode.isDepthSynthesized
        let releaseAIModels = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
        let restOpts = isRestorationEnabled ? buildPendingVintageRestorationOptions() : VintageRestorationOptions()
        let detailOpts = isRestorationEnabled ? buildPendingDetailRestorationOptions() : StereoDetailRestorationOptions(deblurStrength: 0.0, textureProtection: 0.60)
        let colorOpts = buildPendingColorizationOptions()
        let removeStamp = effectiveRemoveRedStamp(ignorePreviewToggle: true)
        let crossEyeOpts = effectiveCrossEyePatchOptions(ignorePreviewToggle: true)

        isProcessing = true
        statusMessage = String(format: String(localized: "Preparing handoff to %@..."), target.displayName)

        Task {
            if isAligned {
                _ = await ensureFullResAlignedSynced()
            }
            guard let lRaw = activeLeftRGB, let rRaw = activeRightRGB else {
                isProcessing = false
                statusMessage = String(localized: "Handoff failed: No active image.")
                return
            }
            let w = activeWidth
            let h = activeHeight
            let maskForHandoff = self.activeCardMask
            let monoDepth = isDepthSynth ? self.cachedDisparityMap : nil
            let monoW = self.cachedDepthW
            let monoH = self.cachedDepthH

            let cachedFlowForHandoff: CachedStereoRAFTFlow? = isDepthSynth
                ? nil
                : await self.resolveOrEstimateRAFTFlowForCurrentAlignedPair(releaseAfterInference: releaseAIModels)
            let flowToUse = cachedFlowForHandoff?.flow
            let flowDeltaTx = cachedFlowForHandoff.map { shiftX - $0.refWindowShiftX } ?? 0.0

            let result: Result<(id: String, directoryURL: URL), Error> = await Task.detached(priority: .userInitiated) {
                defer {
                    if releaseAIModels {
                        StereoVintageRestorationEngine.releaseCachedModels()
                    }
                }
                do {
                    let written = try StereoExportCoordinator.renderAndWriteStudioHandoffPackage(
                        physicalLeftRGB: lRaw,
                        physicalRightRGB: rRaw,
                        width: w,
                        height: h,
                        title: title,
                        windowShiftX: shiftX,
                        isSwapped: swapped,
                        isDepthSynthesized: isDepthSynth,
                        cardAlphaMask: maskForHandoff,
                        restorationOptions: restOpts,
                        detailOptions: detailOpts,
                        colorOptions: colorOpts,
                        removeRedStamp: removeStamp,
                        crossEyeOptions: crossEyeOpts,
                        isNegativeInverted: negInverted,
                        precomputedDepthValues: monoDepth,
                        precomputedDepthW: monoW,
                        precomputedDepthH: monoH,
                        raftFlow: flowToUse,
                        raftShiftDeltaX: flowDeltaTx,
                        releaseRAFTAfterInference: releaseAIModels
                    )
                    return .success(written)
                } catch {
                    return .failure(error)
                }
            }.value

            isProcessing = false
            switch result {
            case .success(let written):
                let opened = StudioHandoffManager.openTargetApp(target, id: written.id)
                statusMessage = opened
                    ? String(format: String(localized: "Sent to %@ (%@)"), target.displayName, title)
                    : String(format: String(localized: "Failed to launch %@."), target.displayName)
            case .failure(let error):
                statusMessage = String(format: String(localized: "Handoff failed: %@"), error.localizedDescription)
            }
        }
    }

    func exportImage() {
        guard hasLoadedImages else { return }
        saveSidecarForCurrentImage(silent: true)
        let layout = exportLayout
        let imgFormat = exportImageFormat
        let style = frameStyle
        let swapped = isSwapped
        let negInverted = isNegativeInverted
        let cardCfg = makeCardMountConfig()
        let mountCtx = currentMountContext
        let restOpts = isRestorationEnabled ? buildPendingVintageRestorationOptions() : VintageRestorationOptions()
        let detailOpts = isRestorationEnabled ? buildPendingDetailRestorationOptions() : StereoDetailRestorationOptions(deblurStrength: 0.0, textureProtection: 0.60)
        let colorOpts = buildPendingColorizationOptions()
        let removeStamp = effectiveRemoveRedStamp(ignorePreviewToggle: true)
        let crossEyeOpts = effectiveCrossEyePatchOptions(ignorePreviewToggle: true)
        let exportArchivalMeta = resolvedArchivalMetadataForCurrentItemExport()
        let ext = imgFormat.fileExtension

        if layout == .separateLR {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Export L/R Here"
            if panel.runModal() == .OK, let dir = panel.url {
                let rawBase = leftURL?.deletingPathExtension().lastPathComponent ?? "stereo"
                let base = stereoReconstructionMode.isDepthSynthesized ? "\(rawBase)_2D3D" : rawBase
                let outL = dir.appendingPathComponent("\(base)_L.\(ext)")
                let outR = dir.appendingPathComponent("\(base)_R.\(ext)")
                isProcessing = true
                statusMessage = "Rendering full-resolution L/R..."
                Task {
                    if isAligned {
                        _ = await ensureFullResAlignedSynced()
                    }
                    guard let lRaw = activeLeftRGB, let rRaw = activeRightRGB else {
                        isProcessing = false
                        statusMessage = "Export failed."
                        return
                    }
                    let w = activeWidth, h = activeHeight
                    let maskForSep = self.activeCardMask
                    let isDepthSynth = self.stereoReconstructionMode.isDepthSynthesized
                    let releaseRAFT = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
                    let needsRAFT = !crossEyeOpts.isIdentity && !isDepthSynth
                    let cachedFlowForExport: CachedStereoRAFTFlow? = needsRAFT
                        ? await self.resolveOrEstimateRAFTFlowForCurrentAlignedPair(releaseAfterInference: releaseRAFT)
                        : self.cachedRAFTFlow
                    let flowToUse = cachedFlowForExport?.flow
                    let flowDeltaTx = cachedFlowForExport.map { self.windowShiftX - $0.refWindowShiftX } ?? 0.0
                    let ok = await Task.detached(priority: .userInitiated) {
                        StereoExportCoordinator.renderAndSaveSeparateLR(
                            left: lRaw,
                            right: rRaw,
                            width: w, height: h,
                            style: style, imageFormat: imgFormat,
                            isSwapped: swapped,
                            cardConfig: cardCfg,
                            cardAlphaMask: maskForSep,
                            restorationOptions: restOpts,
                            detailOptions: detailOpts,
                            colorOptions: colorOpts,
                            removeRedStamp: removeStamp,
                            crossEyeOptions: crossEyeOpts,
                            isNegativeInverted: negInverted,
                            archivalMetadata: exportArchivalMeta,
                            raftFlow: flowToUse,
                            raftShiftDeltaX: flowDeltaTx,
                            outL: outL, outR: outR
                        )
                    }.value
                    isProcessing = false
                    statusMessage = ok
                        ? "Exported \(outL.lastPathComponent) & \(outR.lastPathComponent)"
                        : "Failed to export L/R images."
                }
            }
            return
        }

        let panel = NSSavePanel()
        let rawBase = leftURL?.deletingPathExtension().lastPathComponent ?? "ViewStereo_Output"
        let base = stereoReconstructionMode.isDepthSynthesized ? "\(rawBase)_2D3D" : rawBase
        let spec = StereoExportCoordinator.singleFileSpec(layout: layout, imageFormat: imgFormat)
        panel.allowedContentTypes = spec.allowedContentTypes
        panel.nameFieldStringValue = "\(base)\(spec.suffix).\(spec.fileExtension)"

        if panel.runModal() == .OK, let url = panel.url {
            isProcessing = true
            statusMessage = "Rendering full-resolution \(url.lastPathComponent)..."
            Task {
                if isAligned {
                    _ = await ensureFullResAlignedSynced()
                }
                guard let lRaw = activeLeftRGB, let rRaw = activeRightRGB else {
                    isProcessing = false
                    statusMessage = "Export failed."
                    return
                }
                let w = activeWidth, h = activeHeight
                let maskForSave = self.activeCardMask
                let resolvedMountCtx = self.currentMountContext ?? mountCtx
                let isDepthSynth = self.stereoReconstructionMode.isDepthSynthesized
                let monoDepth = isDepthSynth ? self.cachedDisparityMap : nil
                let monoW = self.cachedDepthW
                let monoH = self.cachedDepthH
                let releaseRAFT = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
                let crossEyeOpts = self.effectiveCrossEyePatchOptions(ignorePreviewToggle: true)
                let needsDepth = (layout == .depthMap16 || layout == .rgbd)
                let needsRAFT = (needsDepth || !crossEyeOpts.isIdentity) && !isDepthSynth
                let cachedFlowForExport: CachedStereoRAFTFlow? = needsRAFT
                    ? await self.resolveOrEstimateRAFTFlowForCurrentAlignedPair(releaseAfterInference: releaseRAFT)
                    : self.cachedRAFTFlow
                let flowToUse = cachedFlowForExport?.flow
                let flowDeltaTx = cachedFlowForExport.map { self.windowShiftX - $0.refWindowShiftX } ?? 0.0
                let ok = await Task.detached(priority: .userInitiated) {
                    StereoExportCoordinator.renderAndSaveSingleFile(
                        left: lRaw, right: rRaw, width: w, height: h,
                        style: style, layout: layout, imageFormat: imgFormat, isSwapped: swapped,
                        cardConfig: cardCfg, mountContext: resolvedMountCtx,
                        cardAlphaMask: maskForSave,
                        restorationOptions: restOpts,
                        detailOptions: detailOpts,
                        colorOptions: colorOpts,
                        removeRedStamp: removeStamp,
                        crossEyeOptions: crossEyeOpts,
                        isNegativeInverted: negInverted,
                        archivalMetadata: exportArchivalMeta,
                        precomputedDepthValues: monoDepth,
                        precomputedDepthW: monoW,
                        precomputedDepthH: monoH,
                        raftFlow: flowToUse,
                        raftShiftDeltaX: flowDeltaTx,
                        releaseRAFTAfterInference: releaseRAFT,
                        to: url
                    )
                }.value
                isProcessing = false
                statusMessage = ok ? "Saved \(url.lastPathComponent)" : "Failed to save \(url.lastPathComponent)."
            }
        }
    }

    /// 現在編集中の単体アイテムに対する書き出し用アーカイブメタデータを解決する単一入口。
    /// 優先順位: 編集中の手動確定値 > `folderSettingsMap[key]` 手動確定値 > `archivalLLMMap[key]` AI キャッシュ > `nil`
    func resolvedArchivalMetadataForCurrentItemExport(
        embedEnabled: Bool = ViewStereoSettings.shared.embedArchivalMetadataOnExport
    ) -> VersoArchivalMetadata? {
        let key = currentFolderItemKey()
        let manual = activeArchivalMetadataOverride ?? key.flatMap { folderSettingsMap[$0]?.archivalMetadataOverride }
        let cached = key.flatMap { archivalLLMMap[$0] }
        return StereoExportCoordinator.resolvedArchivalMetadataForExport(
            embedEnabled: embedEnabled,
            manualOverride: manual,
            cachedRecord: cached
        )
    }

    var canExportAdjustmentReport: Bool {
        isAligned && lastRectResult != nil && effectiveItemPipelineMode.isStereoRestore
    }

    func exportAdjustmentReport() {
        guard let res = lastRectResult else { return }
        let report = StereoExportCoordinator.formatSingleAlignmentReport(
            leftPath: leftURL?.path ?? "-",
            rightPath: rightURL?.path ?? "-",
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            croppedWidth: croppedWidth,
            croppedHeight: croppedHeight,
            matchCount: matchCount,
            inlierCount: inlierCount,
            verticalRMSE: verticalRMSE,
            windowShiftX: windowShiftX,
            autoOptimalShiftX: autoOptimalShiftX,
            isSwapped: isSwapped,
            stereoReportText: stereoReportText,
            rectResult: res
        )
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        let base = leftURL?.deletingPathExtension().lastPathComponent ?? "ViewStereo"
        panel.nameFieldStringValue = "\(base)_adj.txt"
        if panel.runModal() == .OK, let url = panel.url {
            try? report.write(to: url, atomically: true, encoding: .utf8)
            statusMessage = "Saved \(url.lastPathComponent)"
        }
    }

    /// 作業フォルダ内の出力先（ViewStereo_Output）へダイアログなしで即座に書き出す
    func quickExportToWorkspaceOutput(outputDirectoryOverride: URL? = nil) {
        guard hasLoadedImages, !isProcessing, !isBatchRunning else { return }
        let baseDir: URL
        if let overrideDir = outputDirectoryOverride {
            baseDir = overrideDir
        } else if let out = batchOutputFolder, !isTemporaryLocation(out) {
            baseDir = out
        } else if browserStore.isVirtualSelection || leftURL.map(isTemporaryLocation) == true {
            guard let chosen = promptOutputFolderForSelection() else {
                statusMessage = String(localized: "Export cancelled (no output folder selected).")
                return
            }
            baseDir = chosen
        } else if let root = workspaceRootFolder {
            baseDir = root.appendingPathComponent("ViewStereo_Output", isDirectory: true)
        } else {
            // 単体編集モード（workspaceRootFolder == nil）では親フォルダに勝手に ViewStereo_Output を作らず NSSavePanel へフォールバック
            exportImage()
            return
        }

        do {
            try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        } catch {
            statusMessage = "Failed to create output folder."
            return
        }

        let layout = exportLayout
        let imgFormat = exportImageFormat
        let style = frameStyle
        let swapped = isSwapped
        let negInverted = isNegativeInverted
        let cardCfg = makeCardMountConfig()
        let mountCtx = currentMountContext
        let restOpts = isRestorationEnabled ? buildPendingVintageRestorationOptions() : VintageRestorationOptions()
        let detailOpts = isRestorationEnabled ? buildPendingDetailRestorationOptions() : StereoDetailRestorationOptions(deblurStrength: 0.0, textureProtection: 0.60)
        let colorOpts = buildPendingColorizationOptions()
        let removeStamp = effectiveRemoveRedStamp(ignorePreviewToggle: true)
        let exportArchivalMeta = resolvedArchivalMetadataForCurrentItemExport()
        let ext = imgFormat.fileExtension
        let rawBase = leftURL?.deletingPathExtension().lastPathComponent ?? "ViewStereo_Output"
        let base = stereoReconstructionMode.isDepthSynthesized ? "\(rawBase)_2D3D" : rawBase
        let activeID = workspaceActiveItemID

        isProcessing = true
        statusMessage = "Quick exporting to \(baseDir.lastPathComponent)/..."

        Task {
            if isAligned {
                _ = await ensureFullResAlignedSynced()
            }
            guard let lRaw = activeLeftRGB, let rRaw = activeRightRGB else {
                isProcessing = false
                statusMessage = "Quick export failed."
                return
            }
            let w = activeWidth, h = activeHeight
            let maskForSave = self.activeCardMask
            let resolvedMountCtx = self.currentMountContext ?? mountCtx
            let isDepthSynth = self.stereoReconstructionMode.isDepthSynthesized
            let releaseRAFT = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
            let crossEyeOpts = self.effectiveCrossEyePatchOptions(ignorePreviewToggle: true)
            let needsDepth = (layout == .depthMap16 || layout == .rgbd)
            let needsRAFT = (needsDepth || !crossEyeOpts.isIdentity) && !isDepthSynth
            let cachedFlowForExport: CachedStereoRAFTFlow? = needsRAFT
                ? await self.resolveOrEstimateRAFTFlowForCurrentAlignedPair(releaseAfterInference: releaseRAFT)
                : self.cachedRAFTFlow
            let flowToUse = cachedFlowForExport?.flow
            let flowDeltaTx = cachedFlowForExport.map { self.windowShiftX - $0.refWindowShiftX } ?? 0.0
            let ok: Bool
            if layout == .separateLR {
                let outL = baseDir.appendingPathComponent("\(base)_L.\(ext)")
                let outR = baseDir.appendingPathComponent("\(base)_R.\(ext)")
                ok = await Task.detached(priority: .userInitiated) {
                    StereoExportCoordinator.renderAndSaveSeparateLR(
                        left: lRaw,
                        right: rRaw,
                        width: w, height: h,
                        style: style, imageFormat: imgFormat,
                        isSwapped: swapped,
                        cardConfig: cardCfg,
                        cardAlphaMask: maskForSave,
                        restorationOptions: restOpts,
                        detailOptions: detailOpts,
                        colorOptions: colorOpts,
                        removeRedStamp: removeStamp,
                        crossEyeOptions: crossEyeOpts,
                        isNegativeInverted: negInverted,
                        archivalMetadata: exportArchivalMeta,
                        raftFlow: flowToUse,
                        raftShiftDeltaX: flowDeltaTx,
                        outL: outL, outR: outR
                    )
                }.value
            } else {
                let spec = StereoExportCoordinator.singleFileSpec(layout: layout, imageFormat: imgFormat)
                let outURL = baseDir.appendingPathComponent("\(base)\(spec.suffix).\(spec.fileExtension)")
                let monoDepth = isDepthSynth ? self.cachedDisparityMap : nil
                let monoW = self.cachedDepthW
                let monoH = self.cachedDepthH
                ok = await Task.detached(priority: .userInitiated) {
                    StereoExportCoordinator.renderAndSaveSingleFile(
                        left: lRaw, right: rRaw, width: w, height: h,
                        style: style, layout: layout, imageFormat: imgFormat, isSwapped: swapped,
                        cardConfig: cardCfg, mountContext: resolvedMountCtx,
                        cardAlphaMask: maskForSave,
                        restorationOptions: restOpts,
                        detailOptions: detailOpts,
                        colorOptions: colorOpts,
                        removeRedStamp: removeStamp,
                        crossEyeOptions: crossEyeOpts,
                        isNegativeInverted: negInverted,
                        archivalMetadata: exportArchivalMeta,
                        precomputedDepthValues: monoDepth,
                        precomputedDepthW: monoW,
                        precomputedDepthH: monoH,
                        raftFlow: flowToUse,
                        raftShiftDeltaX: flowDeltaTx,
                        releaseRAFTAfterInference: releaseRAFT,
                        to: outURL
                    )
                }.value
            }
            isProcessing = false
            if ok {
                statusMessage = "Quick exported \(base) → \(baseDir.lastPathComponent)/"
                if let activeID {
                    workspaceItemStatuses[activeID] = .completed
                }
                refreshWorkspaceBrowser()
            } else {
                statusMessage = "Quick export failed."
            }
        }
    }

    /// 選択中の「立体視方式（exportLayout）」および画像形式で、写真.app 登録 / AirDrop 送信用の一時ファイルを生成する（複数選択時は全選択項目を一括生成）
    func prepareSelectedLayoutForDelivery() async throws -> [SpatialDeliveryItem] {
        guard !isProcessing, !isBatchRunning else { return [] }

        let selectedItems = resolveSelectedBatchItems()
        if selectedItems.count > 1 || (!hasLoadedImages && !selectedItems.isEmpty) {
            let sessionDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("StereoStudioDelivery", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)

            let targetDir = workspaceRootFolder ?? selectedItems[0].leftURL.deletingLastPathComponent()
            startBatchProcessing(
                inputDir: targetDir,
                itemsOverride: selectedItems,
                verifyOnly: false,
                outputDirectoryOverride: sessionDir,
                suppressCompletionUI: true
            )
            await batchTask?.value

            return try StereoExportCoordinator.collectDeliveryItems(in: sessionDir)
        }

        guard hasLoadedImages else { return [] }

        let layout = exportLayout
        let imgFormat = exportImageFormat
        let style = frameStyle
        let swapped = isSwapped
        let negInverted = isNegativeInverted
        let cardCfg = makeCardMountConfig()
        let mountCtx = currentMountContext
        let restOpts = isRestorationEnabled ? buildPendingVintageRestorationOptions() : VintageRestorationOptions()
        let detailOpts = isRestorationEnabled ? buildPendingDetailRestorationOptions() : StereoDetailRestorationOptions(deblurStrength: 0.0, textureProtection: 0.60)
        let colorOpts = buildPendingColorizationOptions()
        let removeStamp = effectiveRemoveRedStamp(ignorePreviewToggle: true)
        let crossEyeOpts = effectiveCrossEyePatchOptions(ignorePreviewToggle: true)
        let exportArchivalMeta = resolvedArchivalMetadataForCurrentItemExport()
        let rawBase = leftURL?.deletingPathExtension().lastPathComponent ?? "ViewStereo_Output"
        let base = stereoReconstructionMode.isDepthSynthesized ? "\(rawBase)_2D3D" : rawBase

        if isAligned {
            _ = await ensureFullResAlignedSynced()
        }
        guard let lRaw = activeLeftRGB, let rRaw = activeRightRGB else {
            let dummyURL = FileManager.default.temporaryDirectory.appendingPathComponent("ViewStereo_Empty")
            throw SpatialDeliveryError.invalidFileURL(dummyURL)
        }
        let w = activeWidth
        let h = activeHeight
        let maskForSave = self.activeCardMask
        let resolvedMountCtx = self.currentMountContext ?? mountCtx
        let isDepthSynth = self.stereoReconstructionMode.isDepthSynthesized
        let monoDepth = isDepthSynth ? self.cachedDisparityMap : nil
        let monoW = self.cachedDepthW
        let monoH = self.cachedDepthH
        let releaseRAFT = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
        let needsDepth = (layout == .depthMap16 || layout == .rgbd)
        let needsRAFT = (needsDepth || !crossEyeOpts.isIdentity) && !isDepthSynth
        let cachedFlowForExport: CachedStereoRAFTFlow? = needsRAFT
            ? await self.resolveOrEstimateRAFTFlowForCurrentAlignedPair(releaseAfterInference: releaseRAFT)
            : self.cachedRAFTFlow
        let flowToUse = cachedFlowForExport?.flow
        let flowDeltaTx = cachedFlowForExport.map { self.windowShiftX - $0.refWindowShiftX } ?? 0.0

        return try await StereoExportCoordinator.exportSingleDeliveryItems(
            left: lRaw,
            right: rRaw,
            width: w,
            height: h,
            baseName: base,
            style: style,
            layout: layout,
            imageFormat: imgFormat,
            isSwapped: swapped,
            cardConfig: cardCfg,
            mountContext: resolvedMountCtx,
            cardAlphaMask: maskForSave,
            restorationOptions: restOpts,
            detailOptions: detailOpts,
            colorOptions: colorOpts,
            removeRedStamp: removeStamp,
            crossEyeOptions: crossEyeOpts,
            isNegativeInverted: negInverted,
            archivalMetadata: exportArchivalMeta,
            precomputedDepthValues: monoDepth,
            precomputedDepthW: monoW,
            precomputedDepthH: monoH,
            raftFlow: flowToUse,
            raftShiftDeltaX: flowDeltaTx,
            releaseRAFTAfterInference: releaseRAFT
        )
    }

    // MARK: - Workspace File Browser Management

    func presentStartupFolderPromptIfNeeded(in window: NSWindow?) {
        guard !hasHandledStartupWorkspacePrompt else { return }
        hasHandledStartupWorkspacePrompt = true

        let settings = ViewStereoSettings.shared
        switch Self.resolveStartupLaunchAction(
            action: settings.startupFolderAction,
            lastWorkspaceFolderPath: settings.lastWorkspaceFolderPath
        ) {
        case .showWelcome:
            return
        case .reopenFolder(let url):
            setWorkspaceRootFolder(url)
        case .promptFolderSheet:
            if let presenter = startupFolderPanelPresenter {
                presenter(window)
            } else {
                openWorkspaceFolderPanel(in: window)
            }
        }
    }

    /// フォルダ選択シート（NSOpenPanel）の案内メッセージ文言
    static func workspaceFolderPanelMessage() -> String {
        String(localized: "Select a working folder containing stereo cards, L/R pairs, or 3D photos.")
    }

    func openWorkspaceFolderPanel(in window: NSWindow? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = String(localized: "Open Workspace Folder")
        panel.message = Self.workspaceFolderPanelMessage()
        if let initialURL = ViewStereoSettings.shared.preferredInitialFolderURL() {
            panel.directoryURL = initialURL
        } else if let pics = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first {
            panel.directoryURL = pics
        }

        let handleResult: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            if response == .OK, let dir = panel.url {
                self.setWorkspaceRootFolder(dir)
                self.isShowingFileBrowser = true
            }
        }

        if let win = window ?? NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: win, completionHandler: handleResult)
        } else {
            handleResult(panel.runModal())
        }
    }

    func setWorkspaceRootFolder(_ folder: URL) {
        browserSelectionPreviewTask?.cancel()
        browserSelectionPreviewTask = nil
        currentImageLoadTask?.cancel()
        currentImageLoadTask = nil
        imageLoadGeneration += 1
        clearOriginalSourcePreview()
        enterLibraryMode()
        cancelInitialVerification()
        if isBatchRunning || batchTask != nil {
            cancelBatchProcessing()
        }
        leftURL = nil
        rightURL = nil
        workspaceActiveItemID = nil
        hasPreparedEditPipelineForCurrentItem = false
        clearStaticImageBuffers()
        displayImage = nil
        isAligned = false

        let stdFolder = folder.standardizedFileURL
        let outDir = stdFolder.appendingPathComponent("ViewStereo_Output", isDirectory: true)
        batchInputFolder = stdFolder
        batchOutputFolder = outDir
        folderSettingsMap.removeAll()
        initialVerificationsMap.removeAll()
        hasUnsavedFolderSettings = false
        currentItemBaselineSettings = nil
        currentMaskGuideOverride = nil
        cardDewarpParams = CardDewarpParams()
        print("[DewarpPersist] reset(reason=resetToInitialState)")
        pendingRestoredWindowShiftX = nil
        pendingRestoredIsSwapped = nil
        pendingRestoredMaskGuideOverride = nil
        pendingPreservedUserWindowDelta = nil

        // 移動・リネームされたフォルダに対する自動再接続（Bookmark → fastFingerprint）
        var autoReconnectNotice: String? = nil
        if let reconnected = ViewStereoLibraryManager.shared.attemptAutoReconnectIfNeeded(for: stdFolder) {
            let oldName = URL(fileURLWithPath: reconnected.oldPath).lastPathComponent
            ViewStereoSettings.shared.migrateWorkspaceFolderPath(from: reconnected.oldPath, to: reconnected.newPath)
            let methodLabel = (reconnected.method == .bookmark) ? "Bookmark" : "指紋照合"
            autoReconnectNotice = String(
                format: String(localized: "Auto-reconnected from \"%@\" (%@)"),
                oldName,
                methodLabel
            )
        }

        if let doc = WorkspaceFolderSettingsStore.load(from: stdFolder) {
            folderSettingsMap = doc.items
            initialVerificationsMap = doc.initialVerifications ?? [:]
            archivalLLMMap = doc.archivalLLMByKey ?? [:]
            versoOCRMap = doc.versoOCRByKey ?? [:]
        } else {
            archivalLLMMap = [:]
            versoOCRMap = [:]
        }
        if ViewStereoLibraryManager.shared.useCentralLibrary {
            ViewStereoLibraryManager.shared.recordFolderAccess(stdFolder)
        }
        migrateLegacySidecarsIntoFolderSettings(folder: stdFolder)
        browserStore.folderSettingsByRelKey = folderSettingsMap
        browserStore.adjustedItemKeys = Set(folderSettingsMap.keys)
        syncBrowserReconstructionModes()
        syncBrowserOCRSearchIndex()
        ViewStereoSettings.shared.recordWorkspaceFolder(stdFolder)
        browserStore.setRootFolder(
            stdFolder,
            pairingMode: effectiveBrowserPairingMode,
            outputFolder: outDir,
            includeSubfolders: batchIncludeSubfolders
        )
        hasWorkspaceFolder = true
        isShowingFileBrowser = true
        if let notice = autoReconnectNotice {
            statusMessage = notice
        } else if !folderSettingsMap.isEmpty {
            statusMessage = String(
                format: String(localized: "Loaded folder settings (%lld items): %@"),
                Int64(folderSettingsMap.count),
                WorkspaceFolderSettingsStore.filename
            )
        } else {
            statusMessage = "Workspace: \(stdFolder.lastPathComponent)"
        }
        let settingsFileURL = stdFolder.appendingPathComponent(WorkspaceFolderSettingsStore.filename)
        let autoSettingsFileURL = WorkspaceFolderSettingsStore.legacyAutoFileURL(in: stdFolder)
        let hasExistingSettings = !initialVerificationsMap.isEmpty
            || !folderSettingsMap.isEmpty
            || FileManager.default.fileExists(atPath: settingsFileURL.path)
            || FileManager.default.fileExists(atPath: autoSettingsFileURL.path)
        if hasExistingSettings {
            // 既存設定があるフォルダのみ、保存済みステータスをファイルブラウザへ反映（自動一括復元は走らせない）
            syncExistingVerificationStatuses(in: stdFolder)
        }
    }

    /// 既存設定ファイルがあるフォルダの保存済み検証ステータスだけをファイルブラウザへ即時反映する
    private func syncExistingVerificationStatuses(in folder: URL) {
        let stdFolder = folder.standardizedFileURL
        let pairingMode = effectiveBrowserPairingMode
        let includeSub = batchIncludeSubfolders
        let outFolder = batchOutputFolder
        Task { @MainActor [weak self] in
            guard let self else { return }
            let allItems = await Task.detached(priority: .utility) {
                WorkspaceScanner.collectBatchItems(
                    from: [],
                    rootFolder: stdFolder,
                    pairingMode: pairingMode,
                    includeSubfolders: includeSub,
                    customOutputFolder: outFolder
                )
            }.value
            guard self.workspaceRootFolder?.standardizedFileURL == stdFolder else { return }
            for item in allItems {
                guard let relKey = WorkspaceFolderSettingsStore.relativeKey(for: item.leftURL, in: stdFolder),
                      let existing = self.initialVerificationsMap[relKey] else { continue }
                switch existing.statusKind {
                case "ok":
                    self.workspaceItemStatuses[item.id] = .completed
                case "warning":
                    self.workspaceItemStatuses[item.id] = .warning(existing.warningMessage ?? String(localized: "Warning"))
                case "error":
                    self.workspaceItemStatuses[item.id] = .failed(existing.warningMessage ?? String(localized: "Error"))
                default:
                    break
                }
            }
        }
    }

    /// 手動ボタンからフォルダ全件または選択項目の一括自動復元を実行する（完了まで全画面操作ブロック）
    func startManualAutoRestore(selectedOnly: Bool) {
        guard let folder = workspaceRootFolder, !isRunningInitialVerification, !isBatchRunning else { return }
        let targetURLs: Set<URL>? = selectedOnly
            ? Set(resolveSelectedBatchItems().map { $0.leftURL.standardizedFileURL })
            : nil
        scheduleDifferentialInitialVerification(in: folder, targetURLs: targetURLs, blocking: true)
    }

    func cancelInitialVerification() {
        activeInitialVerificationRunID = nil
        initialVerificationTask?.cancel()
        initialVerificationTask = nil
        isRunningInitialVerification = false
        isBlockingInitialVerification = false
        initialVerificationProgressText = ""
        initialVerificationCurrentFile = ""
    }

    /// initialVerifications と items (手動確定値優先) からブラウザの OCR 全文検索インデックスを構築・同期する
    private func syncBrowserReconstructionModes() {
        var modes: [String: StereoReconstructionMode] = [:]
        for (k, item) in folderSettingsMap {
            if let raw = item.stereoReconstructionModeRaw,
               let rec = StereoReconstructionMode(storageKey: raw),
               rec != .trueStereo {
                modes[k] = rec
            }
        }
        if let url = leftURL, let key = currentFolderItemKey(for: url), stereoReconstructionMode != .trueStereo {
            modes[key] = stereoReconstructionMode
        }
        browserStore.itemReconstructionModes = modes
    }

    /// 表面 OCR 生テキスト・裏面 OCR 本文および AI 構造化メタデータ（自動キャッシュ・手動確定値）から
    /// ファイルブラウザ検索用の小文字化インデックスを構築する純粋関数。
    nonisolated static func buildOCRSearchIndex(
        initialVerifications: [String: InitialStereoVerificationRecord],
        folderSettings: [String: FolderItemSettings],
        archivalLLM: [String: ArchivalLLMCacheRecord],
        versoOCR: [String: VersoOCRCacheRecord] = [:]
    ) -> [String: String] {
        func metadataTokens(_ meta: VersoArchivalMetadata?) -> [String] {
            guard let m = meta else { return [] }
            var parts: [String] = []
            if let v = m.catalogNumber, !v.isEmpty { parts.append(v) }
            if let v = m.seriesName, !v.isEmpty { parts.append(v) }
            if let v = m.titleOriginal, !v.isEmpty { parts.append(v) }
            if let v = m.titleJa, !v.isEmpty { parts.append(v) }
            if let v = m.captionSummaryJa, !v.isEmpty { parts.append(v) }
            if let v = m.locationOriginal, !v.isEmpty { parts.append(v) }
            if let v = m.countryISO, !v.isEmpty { parts.append(v) }
            if let pub = m.publisher {
                if let name = pub.name, !name.isEmpty { parts.append(name) }
                parts.append(contentsOf: pub.offices.filter { !$0.isEmpty })
                if let pat = pub.patentOrCopyright, !pat.isEmpty { parts.append(pat) }
            }
            if let dr = m.dateRange {
                if let sy = dr.startYear {
                    parts.append(String(sy))
                    if dr.circa { parts.append("circa \(sy)") }
                }
                if let ey = dr.endYear, ey != dr.startYear {
                    parts.append(String(ey))
                }
                if let basis = dr.basis, !basis.isEmpty { parts.append(basis) }
            }
            parts.append(contentsOf: m.subjects.filter { !$0.isEmpty })
            return parts
        }

        let allKeys = Set(initialVerifications.keys)
            .union(folderSettings.keys)
            .union(archivalLLM.keys)
            .union(versoOCR.keys)

        var index: [String: String] = [:]
        for key in allKeys {
            var tokens: [String] = []
            if let item = folderSettings[key] {
                tokens.append(contentsOf: [item.cardBottomCaption, item.cardTopCenterText, item.cardLeftMarginText, item.cardRightMarginText].filter { !$0.isEmpty })
                tokens.append(contentsOf: metadataTokens(item.archivalMetadataOverride))
                if let tr = item.archivalTranslationJa, !tr.isEmpty {
                    tokens.append(tr)
                }
            } else if let rec = initialVerifications[key] {
                tokens.append(contentsOf: [rec.ocrBottomCaption, rec.ocrTopCenter, rec.ocrLeftMargin, rec.ocrRightMargin].compactMap { $0 }.filter { !$0.isEmpty })
            }
            if let verso = versoOCR[key], !verso.extractedText.isEmpty {
                tokens.append(verso.extractedText)
            }
            if let autoAI = archivalLLM[key] {
                tokens.append(contentsOf: metadataTokens(autoAI.metadata))
                if let tr = autoAI.translatedTextJa, !tr.isEmpty {
                    tokens.append(tr)
                }
            }
            let joined = tokens.joined(separator: " ").lowercased()
            if !joined.isEmpty {
                index[key] = joined
            }
        }
        return index
    }

    func syncBrowserOCRSearchIndex() {
        browserStore.ocrSearchTextsByKey = Self.buildOCRSearchIndex(
            initialVerifications: initialVerificationsMap,
            folderSettings: folderSettingsMap,
            archivalLLM: archivalLLMMap,
            versoOCR: versoOCRMap
        )
    }

    // MARK: - On-Device Archival LLM (Pass 1 Structuring & Pass 2 Translation)

    var currentArchivalLLMCache: ArchivalLLMCacheRecord? {
        guard let key = currentFolderItemKey() else { return nil }
        return archivalLLMMap[key]
    }

    var displayedArchivalMetadata: VersoArchivalMetadata? {
        activeArchivalMetadataOverride ?? currentArchivalLLMCache?.metadata
    }

    var hasManualArchivalOverride: Bool {
        activeArchivalMetadataOverride != nil
    }

    /// 旧キャッシュ（廃止済みの `[CARD SIDE: FRONT_TOP_CENTER]` セクション含有）との後方互換比較用正規化。
    /// `FRONT_TOP_CENTER` セクションのみを除去し、空白・改行差を正規化した文字列を返す。
    nonisolated static func normalizedSourceInputIgnoringTopCenter(_ raw: String) -> String {
        let lines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var kept: [String] = []
        var skippingTopCenter = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("[CARD SIDE:") {
                if trimmed.hasPrefix("[CARD SIDE: FRONT_TOP_CENTER]") {
                    skippingTopCenter = true
                    continue
                } else {
                    skippingTopCenter = false
                }
            }
            if skippingTopCenter { continue }
            if !trimmed.isEmpty {
                kept.append(trimmed)
            }
        }
        return kept.joined(separator: "\n")
    }

    /// 現在の編集画面 3 欄テキスト＋裏面 OCR テキストと、保存されている `auto/<itemHash>.json` キャッシュの入力元ハッシュが異なるか。
    /// （表面 OCR または裏面 OCR が進行中の間は不要な点滅・誤警告を防ぐため `false` を返す。
    ///  また、旧キャッシュとの差分が廃止済み `[CARD SIDE: FRONT_TOP_CENTER]` セクションの有無のみの場合は Stale とみなさない）
    var isCurrentArchivalCacheStale: Bool {
        guard !hasManualArchivalOverride,
              !isRunningCardOCR,
              !isAnalyzingVersoOCR,
              !isProcessing,
              let cached = currentArchivalLLMCache else {
            return false
        }
        let input = currentArchivalOCRInput()
        if input.isEmpty { return true }
        if cached.rawSourceHash == input.rawSourceHash() {
            return false
        }
        if let savedSource = cached.sourceInputText,
           savedSource.contains("[CARD SIDE: FRONT_TOP_CENTER]") {
            let normalizedSaved = Self.normalizedSourceInputIgnoringTopCenter(savedSource)
            let normalizedCurrent = Self.normalizedSourceInputIgnoringTopCenter(input.formattedLabeledText())
            if !normalizedSaved.isEmpty && normalizedSaved == normalizedCurrent {
                return false
            }
        }
        return true
    }

    /// インスペクタ「根拠スパン・OCR 補正メモ」内に表示する入力 OCR 生テキスト（参照用）
    var displayedArchivalSourceInputText: String? {
        if let saved = currentArchivalLLMCache?.sourceInputText, !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return saved
        }
        let currentText = currentArchivalOCRInput().formattedLabeledText()
        return currentText.isEmpty ? nil : currentText
    }

    /// Pass 2（日本語訳ドラフト生成）の実行可否と対象テキストを検証する
    var pass2TranslationValidation: ArchivalTranslationInputValidator.ValidationResult {
        ArchivalTranslationInputValidator.validate(
            input: currentArchivalOCRInput(),
            metadata: displayedArchivalMetadata
        )
    }

    // MARK: - On-Demand Verso OCR & Fingerprint Cache

    /// 裏面ファイルの指紋（NFC 正規化相対パス＋ファイルサイズ＋更新日時）を生成する
    nonisolated static func versoFingerprint(for versoURL: URL, rootFolder: URL?) -> String {
        let stdURL = versoURL.standardizedFileURL
        let pathKey: String
        if let root = rootFolder, let rel = WorkspaceFolderSettingsStore.relativeKey(for: stdURL, in: root) {
            pathKey = rel.precomposedStringWithCanonicalMapping
        } else {
            pathKey = stdURL.path.precomposedStringWithCanonicalMapping
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: stdURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtimeMs = Int64(((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000.0)
        return "\(pathKey)|\(size)|\(mtimeMs)"
    }

    /// 現在開いているカードの裏面（`activeVersoURL`）に対してオンデマンド Vision OCR を実行する。
    /// - `auto/<itemHash>.json` の指紋および適用回転角が一致し `forceReanalyze == false` なら推論をスキップして即再利用する。
    @discardableResult
    func ensureVersoOCRAnalyzedForCurrentItem(
        forceReanalyze: Bool = false,
        rotationOverrideDeg: Int? = nil
    ) async -> VersoOCRCacheRecord? {
        guard let versoURL = activeVersoURL else { return nil }
        let targetKey = currentFolderItemKey()
        let targetFolder = currentFolderRootURL()
        let fp = Self.versoFingerprint(for: versoURL, rootFolder: targetFolder)
        let manualOverride = rotationOverrideDeg ?? targetKey.flatMap { folderSettingsMap[$0]?.versoRotationOverride }
        let normalizedOverride = manualOverride.map { StereoCardVersoAnalyzer.normalizedRotationDegrees($0) }

        if !forceReanalyze,
           let key = targetKey,
           let cached = versoOCRMap[key],
           cached.versoFingerprint == fp {
            let rotationMatches: Bool
            if let ov = normalizedOverride {
                rotationMatches = (cached.appliedRotationDeg == ov)
            } else {
                rotationMatches = (cached.appliedRotationDeg == cached.detectedRotationDeg)
            }
            if rotationMatches {
                activeVersoOCRText = cached.extractedText
                activeVersoDetectedRotationDeg = cached.detectedRotationDeg
                activeVersoAppliedRotationDeg = cached.appliedRotationDeg
                activeVersoIsCatalogList = cached.isLikelyCatalogList
                return cached
            }
        }

        isAnalyzingVersoOCR = true
        defer { isAnalyzingVersoOCR = false }

        do {
            let analysis = try await StereoCardVersoAnalyzer.analyze(
                versoURL: versoURL,
                rotationOverrideDeg: normalizedOverride
            )
            let record = VersoOCRCacheRecord(
                extractedText: analysis.rawText,
                detectedRotationDeg: analysis.detectedRotationDeg,
                appliedRotationDeg: analysis.appliedRotationDeg,
                isLikelyCatalogList: analysis.isLikelyCatalogList,
                versoFingerprint: fp,
                extractedAt: Date()
            )
            activeVersoOCRText = record.extractedText
            activeVersoDetectedRotationDeg = record.detectedRotationDeg
            activeVersoAppliedRotationDeg = record.appliedRotationDeg
            activeVersoIsCatalogList = record.isLikelyCatalogList

            if let key = targetKey {
                versoOCRMap[key] = record
                if let folder = targetFolder {
                    try? WorkspaceFolderSettingsStore.saveVersoOCRCache(
                        relKey: key,
                        record: record,
                        in: folder
                    )
                }
                syncBrowserOCRSearchIndex()
            }
            return record
        } catch {
            NSLog("[VersoOCR] Failed to analyze %@: %@", versoURL.lastPathComponent, error.localizedDescription)
            return nil
        }
    }

    /// 現在のアイテム（画面上の表面 4 領域入力欄 ＋ 裏面 OCR 本文 ＋ View-Master リール由来テキスト）から `ArchivalOCRInput` を構築する。
    /// 4 欄が空のまま裏の `initialVerificationsMap` の別テキストを無断混入させないことで透明性を担保する。
    func currentArchivalOCRInput() -> ArchivalOCRInput {
        return ViewStereoLLMService.makeOCRInput(
            bottomCaption: cardBottomCaption,
            topCenter: "",
            leftMargin: cardLeftMarginText,
            rightMargin: cardRightMarginText,
            versoBody: activeVersoOCRText,
            sourceURL: leftURL
        )
    }

    /// 単枚 Pass 1: 表面・裏面 OCR テキストを言語 AI（またはルールベースフォールバック）で構造化し、
    /// `.vslib` の `auto/<itemHash>.json` のみを更新する（`FolderItemSettings` のユーザー手動値は絶対に上書きしない）。
    func runArchivalLLMExtraction(
        forceRefresh: Bool = false,
        service: ViewStereoLLMService? = nil
    ) {
        let llmService = service ?? .shared
        let needsVersoOCR = (activeVersoURL != nil) && activeVersoOCRText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !needsVersoOCR {
            let initialInput = currentArchivalOCRInput()
            guard !initialInput.isEmpty else {
                archivalLLMWarningMessage = String(localized: "llm_no_ocr_text_warning")
                return
            }
        }
        let targetKey = currentFolderItemKey()
        let targetFolder = currentFolderRootURL()
        let existingCache = targetKey.flatMap { archivalLLMMap[$0] }

        isRunningArchivalLLM = true
        archivalLLMWarningMessage = nil
        Task {
            if needsVersoOCR {
                _ = await self.ensureVersoOCRAnalyzedForCurrentItem()
            }
            let input = self.currentArchivalOCRInput()
            guard !input.isEmpty else {
                self.isRunningArchivalLLM = false
                self.archivalLLMWarningMessage = String(localized: "llm_no_ocr_text_warning")
                return
            }
            let outcome = await llmService.extractArchivalMetadata(
                input: input,
                existingCache: existingCache,
                forceRefresh: forceRefresh
            )
            self.isRunningArchivalLLM = false
            self.archivalLLMWarningMessage = outcome.warningMessage

            if let key = targetKey {
                self.archivalLLMMap[key] = outcome.record
                if let folder = targetFolder {
                    try? WorkspaceFolderSettingsStore.saveArchivalLLMCache(
                        relKey: key,
                        record: outcome.record,
                        in: folder
                    )
                }
                self.syncBrowserOCRSearchIndex()
                if self.cardTextMode == .bottomDigest && self.hasLoadedImages {
                    self.appliedCardMountConfig = self.makeCardMountConfig()
                    self.renderDisplayPreview()
                }
            }
            if outcome.wasCacheHit {
                self.statusMessage = String(localized: "llm_extraction_cache_hit_status")
            } else {
                self.statusMessage = String(localized: "llm_extraction_completed_status")
            }
        }
    }

    /// 抽出された AI メタデータをユーザー確定値として `FolderItemSettings`（`items/<itemHash>.json`）へ反映する。
    /// 既にユーザーが手動入力済みのキャプション欄は上書きしない。
    func applyArchivalMetadataToManualSettings() {
        guard let meta = displayedArchivalMetadata else { return }
        activeArchivalMetadataOverride = meta
        if cardBottomCaption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let title = meta.titleOriginal, !title.isEmpty {
            cardBottomCaption = title
        }
        captureActiveItemSettingsToFolderMap(force: true)
        if let key = currentFolderItemKey(), let folder = currentFolderRootURL() {
            saveWorkspaceFolderItem(relKey: key, in: folder, silent: true)
        }
        syncBrowserOCRSearchIndex()
        if cardTextMode == .bottomDigest && hasLoadedImages {
            appliedCardMountConfig = makeCardMountConfig()
            renderDisplayPreview()
        }
        statusMessage = String(localized: "llm_metadata_applied_manual_status")
    }

    /// 手動確定オーバーライドを解除し、`auto/<itemHash>.json` キャッシュ表示へ戻す
    func clearManualArchivalOverride() {
        activeArchivalMetadataOverride = nil
        captureActiveItemSettingsToFolderMap(force: true)
        if let key = currentFolderItemKey(), let folder = currentFolderRootURL() {
            saveWorkspaceFolderItem(relKey: key, in: folder, silent: true)
        }
        syncBrowserOCRSearchIndex()
        if cardTextMode == .bottomDigest && hasLoadedImages {
            appliedCardMountConfig = makeCardMountConfig()
            renderDisplayPreview()
        }
    }

    /// Pass 2: 現在の OCR 原文からオンデマンドで日本語訳ドラフトを生成する（空・ノイズ入力ガード＋拒否文フィルタ＋想定外 Unicode スクリプト検出付き）
    func runArchivalTranslationPass2(service: ViewStereoLLMService? = nil) {
        let llmService = service ?? .shared
        let needsVersoOCR = (activeVersoURL != nil) && activeVersoOCRText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !needsVersoOCR {
            let initialValidation = ArchivalTranslationInputValidator.validate(
                input: currentArchivalOCRInput(),
                metadata: displayedArchivalMetadata
            )
            guard initialValidation.isValid else {
                archivalLLMWarningMessage = Self.pass2RejectionTooltip(for: initialValidation.reason)
                return
            }
        }

        let targetKey = currentFolderItemKey()
        let targetFolder = currentFolderRootURL()

        isRunningArchivalTranslation = true
        archivalLLMWarningMessage = nil
        archivalTranslationScriptWarnings = []

        Task {
            if needsVersoOCR {
                _ = await self.ensureVersoOCRAnalyzedForCurrentItem()
            }
            let input = self.currentArchivalOCRInput()
            let validation = ArchivalTranslationInputValidator.validate(
                input: input,
                metadata: self.displayedArchivalMetadata
            )
            guard validation.isValid else {
                self.isRunningArchivalTranslation = false
                self.archivalLLMWarningMessage = Self.pass2RejectionTooltip(for: validation.reason)
                return
            }
            let sourceHash = input.rawSourceHash()
            do {
                let result = try await llmService.translateToJapanese(rawText: validation.effectiveText)
                self.isRunningArchivalTranslation = false
                if ArchivalTranslationQualityChecker.isRefusalOrChatBoilerplate(result.translatedJapanese) {
                    self.archivalLLMWarningMessage = String(localized: "llm_pass2_refusal_filtered_warning")
                    return
                }
                self.activeArchivalTranslationJa = result.translatedJapanese
                let scriptNames = result.unexpectedScripts.map { "\($0.scriptName): \($0.sample)" }
                self.archivalTranslationScriptWarnings = scriptNames

                if let key = targetKey {
                    var rec = self.archivalLLMMap[key] ?? ArchivalLLMCacheRecord(
                        metadata: self.displayedArchivalMetadata ?? RuleBasedArchivalOCRParser.parse(input),
                        rawSourceHash: sourceHash,
                        sourceInputText: input.formattedLabeledText(),
                        strategyRaw: StudioArchivalExtractionResult.StrategyUsed.ruleBasedFallback.rawValue,
                        extractedAt: Date()
                    )
                    rec.translatedTextJa = result.translatedJapanese
                    rec.translatedSourceHash = sourceHash
                    rec.translatedAt = Date()
                    rec.translationUnexpectedScripts = scriptNames.isEmpty ? nil : scriptNames
                    self.archivalLLMMap[key] = rec
                    if let folder = targetFolder {
                        try? WorkspaceFolderSettingsStore.saveArchivalLLMCache(
                            relKey: key,
                            record: rec,
                            in: folder
                        )
                    }
                    self.syncBrowserOCRSearchIndex()
                }
                self.statusMessage = String(localized: "llm_translation_completed_status")
            } catch {
                self.isRunningArchivalTranslation = false
                self.archivalLLMWarningMessage = error.localizedDescription
            }
        }
    }

    static func pass2RejectionTooltip(for reason: ArchivalTranslationInputValidator.RejectionReason?) -> String {
        switch reason {
        case .empty:
            return String(localized: "llm_pass2_disabled_empty")
        case .missingCaptionOrTitle:
            return String(localized: "llm_pass2_disabled_no_caption")
        case .insufficientSubstantiveText:
            return String(localized: "llm_pass2_disabled_too_short")
        case nil:
            return ""
        }
    }

    /// フォルダ内の OCR 済みアイテムに対して一括で Pass 1 抽出を実行する（セッション中は XPC を保持し、完了後に解放ルール適用）
    func runBatchArchivalLLMExtraction(
        forceRefresh: Bool = false,
        service: ViewStereoLLMService? = nil
    ) {
        let llmService = service ?? .shared
        guard let folder = currentFolderRootURL() else { return }
        let keys = Array(Set(initialVerificationsMap.keys).union(folderSettingsMap.keys)).sorted()
        guard !keys.isEmpty else { return }

        isRunningArchivalLLM = true
        archivalLLMWarningMessage = nil

        Task {
            await llmService.beginBatchSession()
            defer {
                Task { await llmService.endBatchSession() }
            }
            var processed = 0
            for key in keys {
                if Task.isCancelled { break }
                let manual = self.folderSettingsMap[key]
                let ver = self.initialVerificationsMap[key]
                let input = ViewStereoLLMService.makeOCRInput(
                    bottomCaption: (manual?.cardBottomCaption.isEmpty == false ? manual!.cardBottomCaption : (ver?.ocrBottomCaption ?? "")),
                    topCenter: "",
                    leftMargin: (manual?.cardLeftMarginText.isEmpty == false ? manual!.cardLeftMarginText : (ver?.ocrLeftMargin ?? "")),
                    rightMargin: (manual?.cardRightMarginText.isEmpty == false ? manual!.cardRightMarginText : (ver?.ocrRightMargin ?? "")),
                    sourceURL: nil
                )
                guard !input.isEmpty else { continue }
                let outcome = await llmService.extractArchivalMetadata(
                    input: input,
                    existingCache: self.archivalLLMMap[key],
                    forceRefresh: forceRefresh
                )
                self.archivalLLMMap[key] = outcome.record
                try? WorkspaceFolderSettingsStore.saveArchivalLLMCache(
                    relKey: key,
                    record: outcome.record,
                    in: folder
                )
                processed += 1
            }
            self.isRunningArchivalLLM = false
            self.syncBrowserOCRSearchIndex()
            self.statusMessage = String(
                format: String(localized: "llm_batch_extraction_completed_format"),
                Int64(processed)
            )
        }
    }

    /// フォルダを開いた際、初期検証未実施のステレオファイルのみをバックグラウンドで静かに検証し、
    /// ViewStereo_Settings.json の initialVerifications（別枠・不変）に保存する。
    /// ユーザーが画像読み込み・ワークベンチ編集・一括処理を行っている間は自動的に一時停止する。
    private func scheduleDifferentialInitialVerification(in folder: URL, targetURLs: Set<URL>? = nil, blocking: Bool = false) {
        initialVerificationTask?.cancel()
        let stdFolder = folder.standardizedFileURL
        let runID = UUID()
        activeInitialVerificationRunID = runID

        let config = StereoBatchProcessor.InitialVerificationConfiguration(
            folder: stdFolder,
            targetURLs: targetURLs,
            blocking: blocking,
            pairingMode: effectiveBrowserPairingMode,
            includeSubfolders: batchIncludeSubfolders,
            customOutputFolder: batchOutputFolder,
            cardMode: stereoCardMode,
            useCoreML: useCoreMLCardSegmentation,
            interpretation: workspaceDefaultInputInterpretation,
            useMask: usePersonMotionMask,
            useSaliency: useAttentionSaliency,
            keepAR: keepOriginalAspectRatio,
            colorMode: autoColorMode,
            colorEngine: effectiveAutoColorEngine,
            colorStrength: autoColorStrength,
            removeNoise: workspaceDefaultRemoveUnilateralNoise,
            autoSwapPseudoscopic: ViewStereoSettings.shared.autoSwapPseudoscopic,
            existingVerificationsSnapshot: initialVerificationsMap,
            renderer: metalRenderer
        )

        initialVerificationTask = Task { [weak self] in
            await StereoBatchProcessor.runDifferentialInitialVerification(
                config: config,
                isFolderStillActive: { @MainActor [weak self] in
                    guard let self else { return false }
                    return self.activeInitialVerificationRunID == runID
                        && self.workspaceRootFolder?.standardizedFileURL == stdFolder
                },
                shouldPauseForBatch: { @MainActor [weak self] in
                    guard let self else { return false }
                    return self.isBatchRunning
                },
                shouldPauseForProcessing: { @MainActor [weak self] in
                    guard let self else { return false }
                    return self.isProcessing
                },
                onEvent: { @MainActor [weak self] event in
                    self?.handleInitialVerificationEvent(event, runID: runID, folder: stdFolder)
                }
            )
        }
    }

    private func handleInitialVerificationEvent(
        _ event: StereoBatchProcessor.InitialVerificationEvent,
        runID: UUID,
        folder stdFolder: URL
    ) {
        guard activeInitialVerificationRunID == runID else { return }

        switch event {
        case .syncedExistingStatus(let itemID, let status):
            workspaceItemStatuses[itemID] = status

        case .emptyQueue:
            activeInitialVerificationRunID = nil
            initialVerificationTask = nil
            isRunningInitialVerification = false
            isBlockingInitialVerification = false
            initialVerificationProgressText = ""
            initialVerificationCurrentFile = ""

        case .started(let total, let blocking):
            isRunningInitialVerification = true
            isBlockingInitialVerification = blocking
            initialVerificationTotalCount = total
            initialVerificationCompletedCount = 0

        case .paused(let completed, _, let currentFile, let text):
            initialVerificationCompletedCount = completed
            initialVerificationCurrentFile = currentFile
            initialVerificationProgressText = text

        case .progress(let completed, _, let currentFile, let text):
            initialVerificationCompletedCount = completed
            initialVerificationCurrentFile = currentFile
            initialVerificationProgressText = text

        case .itemVerified(let item, let relKey, let ocrOnly, let record):
            if ocrOnly {
                if var existing = initialVerificationsMap[relKey] {
                    existing.ocrBottomCaption = record.ocrBottomCaption ?? ""
                    existing.ocrTopCenter = record.ocrTopCenter ?? ""
                    existing.ocrLeftMargin = record.ocrLeftMargin ?? ""
                    existing.ocrRightMargin = record.ocrRightMargin ?? ""
                    initialVerificationsMap[relKey] = existing
                    syncBrowserOCRSearchIndex()
                }
            } else {
                // 初期検証レコードは不変枠として未登録時のみ記録する
                if initialVerificationsMap[relKey] == nil {
                    initialVerificationsMap[relKey] = record
                    syncBrowserOCRSearchIndex()
                }
                if let status = StereoBatchProcessor.workspaceStatus(for: record) {
                    workspaceItemStatuses[item.id] = status
                } else {
                    workspaceItemStatuses[item.id] = .failed(record.warningMessage ?? String(localized: "Error"))
                }
            }

        case .checkpointSave(let pendingSaveKeys):
            if ViewStereoLibraryManager.shared.useCentralLibrary {
                for k in pendingSaveKeys {
                    saveWorkspaceFolderItem(relKey: k, in: stdFolder, silent: true)
                }
            } else {
                saveWorkspaceFolderSettings(silent: true)
            }

        case .finished(let total, let pendingSaveKeys, let hasDirtyChanges, _):
            if hasDirtyChanges && workspaceRootFolder?.standardizedFileURL == stdFolder {
                if ViewStereoLibraryManager.shared.useCentralLibrary {
                    for k in pendingSaveKeys {
                        saveWorkspaceFolderItem(relKey: k, in: stdFolder, silent: true)
                    }
                } else {
                    saveWorkspaceFolderSettings(silent: true)
                }
            }
            activeInitialVerificationRunID = nil
            initialVerificationTask = nil
            isRunningInitialVerification = false
            isBlockingInitialVerification = false
            initialVerificationCompletedCount = total
            initialVerificationProgressText = ""
            initialVerificationCurrentFile = ""
        }
    }

    func refreshWorkspaceBrowser() {
        browserStore.configureOptions(
            pairingMode: effectiveBrowserPairingMode,
            includeSubfolders: batchIncludeSubfolders,
            outputFolder: batchOutputFolder
        )
        browserStore.refreshAsync()
    }

    // MARK: - 直交 2 軸モード遷移（Surface × Pipeline） & 元画像プレビュー

    /// ワークスペース既定のステレオ復元プリセットを切り替える
    func switchPipelineMode(
        to targetMode: StudioPipelineMode,
        reloadCurrentItemIfNeeded _: Bool = true,
        persistToActiveFolder _: Bool = true
    ) {
        let preset = targetMode.restoreTaskPreset
        lastSelectedRestoreTaskPreset = preset
        StudioModePersistence.saveRestoreTaskPreset(preset)
        guard workspaceDefaultPipelineMode != targetMode else { return }
        workspaceDefaultPipelineMode = targetMode
        StudioModePersistence.saveWorkspaceMode(targetMode)
    }

    /// 表示画面サーフェス（Library / Editor / Workbench）を明示的に切り替える
    @discardableResult
    func setSurfaceMode(
        _ target: StudioSurfaceMode,
        targetPipeline: StudioPipelineMode? = nil
    ) -> Bool {
        switch target {
        case .library:
            if let targetPipeline {
                switchPipelineMode(to: targetPipeline, reloadCurrentItemIfNeeded: false)
            }
            guard surfaceMode != .library else { return true }
            surfaceMode = .library
            isShowingInspector = false
            browserStore.configureOptions(
                pairingMode: effectiveBrowserPairingMode,
                includeSubfolders: batchIncludeSubfolders,
                outputFolder: batchOutputFolder
            )
            if let l = leftURL {
                let expected = OriginalSourceIdentity(leftURL: l, rightURL: rightURL)
                if originalSourceImage == nil || originalSourceIdentity != expected {
                    refreshOriginalSourceImageOnly(left: l, right: rightURL)
                }
            } else {
                clearOriginalSourcePreview()
            }
            return true

        case .editor:
            if let targetPipeline {
                switchPipelineMode(to: targetPipeline, reloadCurrentItemIfNeeded: false)
            }
            let wasWorkbench = (surfaceMode == .workbench)
            surfaceMode = .editor
            isShowingInspector = true
            browserStore.configureOptions(
                pairingMode: effectiveBrowserPairingMode,
                includeSubfolders: batchIncludeSubfolders,
                outputFolder: batchOutputFolder
            )
            if !wasWorkbench, let l = leftURL, !isProcessing && !isBatchRunning {
                if !hasPreparedEditPipelineForCurrentItem {
                    if let r = rightURL, r != l {
                        pendingForceAutoAlignOnLoad = shouldForceAutoAlignForURL(l)
                        loadSeparateImages(left: l, right: r)
                    } else {
                        pendingForceAutoAlignOnLoad = shouldForceAutoAlignForURL(l)
                        loadSingleSBSImage(url: l, resetRestoration: false)
                    }
                }
            }
            return true

        case .workbench:
            if let targetPipeline {
                switchPipelineMode(to: targetPipeline, reloadCurrentItemIfNeeded: false)
            }
            if surfaceMode != .workbench {
                surfaceMode = .workbench
            }
            return true
        }
    }

    @discardableResult
    func toggleWorkbenchMode() -> Bool {
        if surfaceMode == .workbench {
            return setSurfaceMode(.editor)
        }
        return setSurfaceMode(.workbench)
    }

    func enterLibraryMode() {
        _ = setSurfaceMode(.library)
    }

    func enterEditMode() {
        _ = setSurfaceMode(.editor)
    }

    private func shouldForceAutoAlignForURL(_ url: URL) -> Bool {
        if let root = currentFolderRootURL(),
           let relKey = WorkspaceFolderSettingsStore.relativeKey(for: url, in: root) {
            return folderSettingsMap[relKey] == nil
        }
        return true
    }

    private func clearOriginalSourcePreview() {
        currentOriginalSourceTask?.cancel()
        currentOriginalSourceTask = nil
        originalSourceLoadGeneration += 1
        originalSourceImage = nil
        originalSourceInfoText = ""
        originalSourceIdentity = nil
    }

    private func invalidateOriginalSourcePreviewIfNeeded(for targetIdentity: OriginalSourceIdentity) {
        if originalSourceIdentity != targetIdentity {
            clearOriginalSourcePreview()
        }
    }

    func loadOriginalSourceForLibrary(left: URL, right: URL?) {
        browserSelectionPreviewTask?.cancel()
        browserSelectionPreviewTask = nil
        currentImageLoadTask?.cancel()
        if isWorkbenchMode, let session = activeWorkbenchSession, session.isDirty {
            session.saveCurrentChangesToQueue(applyToMainVM: false)
        }
        if hasPreparedEditPipelineForCurrentItem {
            captureActiveItemSettingsToFolderMap(force: false)
            if hasUnsavedFolderSettings {
                saveWorkspaceFolderSettings(silent: true)
            }
        }
        imageLoadGeneration += 1
        let gen = imageLoadGeneration

        let targetIdentity = OriginalSourceIdentity(leftURL: left, rightURL: right)
        invalidateOriginalSourcePreviewIfNeeded(for: targetIdentity)

        let activeID = (right != nil) ? (left.path + right!.path) : left.path
        workspaceActiveItemID = activeID
        leftURL = left
        rightURL = right
        hasPreparedEditPipelineForCurrentItem = false
        rawLeftRGB = nil
        rawRightRGB = nil
        alignedLeftRGB = nil
        alignedRightRGB = nil
        alignedCardMask = nil
        previewRawLeftRGB = nil
        previewRawRightRGB = nil
        previewAlignedLeftRGB = nil
        previewAlignedRightRGB = nil
        previewAlignedCardMask = nil
        displayImage = nil
        isAligned = false
        statusMessage = left.lastPathComponent

        refreshOriginalSourceImageOnly(left: left, right: right, generationOverride: gen)
    }

    func refreshOriginalSourceImageOnly(left: URL, right: URL?, generationOverride: Int? = nil) {
        currentOriginalSourceTask?.cancel()
        originalSourceLoadGeneration += 1
        let origGen = originalSourceLoadGeneration
        let imgGen = generationOverride ?? imageLoadGeneration
        let expectedIdentity = OriginalSourceIdentity(leftURL: left, rightURL: right)
        if originalSourceIdentity != expectedIdentity {
            originalSourceImage = nil
            originalSourceInfoText = ""
            originalSourceIdentity = nil
        }
        let customLoader = originalSourceLoaderOverride

        let task = Task { [weak self] in
            let result: (NSImage?, String)?
            if let customLoader {
                result = await customLoader(left, right)
            } else {
                result = await Task.detached(priority: .userInitiated) { () -> (NSImage?, String)? in
                    if Task.isCancelled { return nil }

                    if let r = right, r != left {
                        guard let (lRGB, lw, lh) = StereoImageIO.loadNormalizedRGB(url: left),
                              let (rRGBRaw, rw, rh) = StereoImageIO.loadNormalizedRGB(url: r) else {
                            return nil
                        }
                        if Task.isCancelled { return nil }
                        let rRGB = (lw == rw && lh == rh) ? rRGBRaw : StereoImageComposer.resizeBilinearRGB(rRGBRaw, sw: rw, sh: rh, dw: lw, dh: lh)
                        let (pL, pw, ph) = StereoImageComposer.downsampleForPreview(lRGB, width: lw, height: lh, maxDim: Self.previewMaxDimension / 2)
                        let (pR, _, _) = StereoImageComposer.downsampleForPreview(rRGB, width: lw, height: lh, maxDim: Self.previewMaxDimension / 2)
                        let combined = StereoImageComposer.combineSBS(left: pL, right: pR, width: pw, height: ph)
                        let img = StereoImageIO.makeNSImage(from: combined, width: pw * 2, height: ph)
                        return (img, "L/R Pair · \(lw)×\(lh)")
                    } else {
                        guard let (rgb, w, h) = StereoImageIO.loadNormalizedRGB(url: left) else {
                            return nil
                        }
                        if Task.isCancelled { return nil }
                        let (pRGB, pw, ph) = StereoImageComposer.downsampleForPreview(rgb, width: w, height: h, maxDim: Self.previewMaxDimension)
                        let img = StereoImageIO.makeNSImage(from: pRGB, width: pw, height: ph)
                        return (img, "\(w)×\(h)")
                    }
                }.value
            }

            guard let self else { return }
            guard !Task.isCancelled,
                  self.originalSourceLoadGeneration == origGen,
                  self.imageLoadGeneration == imgGen,
                  let currentLeft = self.leftURL else {
                return
            }
            let currentIdentity = OriginalSourceIdentity(
                leftURL: currentLeft,
                rightURL: self.rightURL
            )
            guard currentIdentity == expectedIdentity else { return }

            if let (img, info) = result {
                self.originalSourceImage = img
                self.originalSourceInfoText = info
                self.originalSourceIdentity = expectedIdentity
            } else {
                self.originalSourceImage = nil
                self.originalSourceInfoText = ""
                self.originalSourceIdentity = nil
            }
        }
        currentOriginalSourceTask = task
        if generationOverride != nil {
            currentImageLoadTask = task
        }
    }

    func openBrowserItem(_ item: StereoBatchItem) {
        guard !isBatchRunning else { return }
        // 別アイテムへ切り替えた際は必ず表面表示へリセットする
        isShowingVersoOverlay = false
        syncActiveVersoState(versoURL: item.versoURL, frontURL: item.leftURL)

        if slideshowController.isActive && slideshowController.isExternalDisplayMode {
            slideshowController.jumpToSlide(matchingItemID: item.id)
        }
        if interactionMode == .library {
            loadOriginalSourceForLibrary(left: item.leftURL, right: item.rightURL)
            return
        }
        // 未調整（フォルダ設定に未登録）の場合は必ず自動調整状態で表示する
        pendingForceAutoAlignOnLoad = shouldForceAutoAlignForURL(item.leftURL)
        if let rURL = item.rightURL {
            loadSeparateImages(left: item.leftURL, right: rURL)
        } else {
            loadSingleSBSImage(url: item.leftURL)
        }
    }

    // MARK: - Verso (Card Back) UI State, Manual Pairing & Rotation Actions

    /// アイテム切替・紐付け変更時に `activeVersoURL` およびキャッシュ済み裏面 OCR 状態を同期する
    func syncActiveVersoState(versoURL: URL?, frontURL: URL) {
        activeVersoURL = versoURL?.standardizedFileURL
        guard let versoURL else {
            activeVersoOCRText = ""
            activeVersoDetectedRotationDeg = 0
            activeVersoAppliedRotationDeg = 0
            activeVersoIsCatalogList = false
            return
        }
        let root = currentFolderRootURL()
        let key = currentFolderItemKey(for: frontURL)
        let manualRot = key.flatMap { folderSettingsMap[$0]?.versoRotationOverride }
            .map { StereoCardVersoAnalyzer.normalizedRotationDegrees($0) }
        if let key, let cached = versoOCRMap[key] {
            let fp = Self.versoFingerprint(for: versoURL, rootFolder: root)
            if cached.versoFingerprint == fp {
                activeVersoOCRText = cached.extractedText
                activeVersoDetectedRotationDeg = cached.detectedRotationDeg
                activeVersoAppliedRotationDeg = manualRot ?? cached.appliedRotationDeg
                activeVersoIsCatalogList = cached.isLikelyCatalogList
                return
            }
        }
        activeVersoOCRText = ""
        activeVersoDetectedRotationDeg = 0
        activeVersoAppliedRotationDeg = manualRot ?? 0
        activeVersoIsCatalogList = false
    }

    /// 表面 / 裏面オーバーレイを切り替える（立体視状態・`cachedRAFTFlow` は一切破棄しない）
    func toggleVersoOverlay() {
        guard activeVersoURL != nil else {
            isShowingVersoOverlay = false
            return
        }
        if isShowingVersoOverlay {
            isShowingVersoOverlay = false
        } else {
            showVersoOverlay()
        }
    }

    /// 裏面オーバーレイを表示し、未解析または指紋不一致ならオンデマンドで Vision OCR を実行する
    func showVersoOverlay() {
        guard activeVersoURL != nil else { return }
        isShowingVersoOverlay = true
        if activeVersoOCRText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Task {
                _ = await self.ensureVersoOCRAnalyzedForCurrentItem()
            }
        }
    }

    /// ブラウザの右クリックメニュー「裏面を表示」から該当カードを開き、そのまま裏面オーバーレイへ遷移する
    func openBrowserItemInVerso(_ item: StereoBatchItem) {
        guard item.versoURL != nil else { return }
        let alreadyLoaded = (leftURL?.standardizedFileURL == item.leftURL.standardizedFileURL &&
                             rightURL?.standardizedFileURL == item.rightURL?.standardizedFileURL &&
                             hasLoadedImages)
        if !alreadyLoaded {
            openBrowserItem(item)
        } else {
            syncActiveVersoState(versoURL: item.versoURL, frontURL: item.leftURL)
        }
        showVersoOverlay()
    }

    /// フォルダ基準の相対パス（同一フォルダ内・サブフォルダ・`../` 含むフォルダ外にも対応・NFC 正規化）を算出する
    nonisolated static func computeRelativePath(from baseFolder: URL, to targetURL: URL) -> String {
        let baseComps = baseFolder.standardizedFileURL.pathComponents.map { $0.precomposedStringWithCanonicalMapping }
        let targetComps = targetURL.standardizedFileURL.pathComponents.map { $0.precomposedStringWithCanonicalMapping }
        var common = 0
        while common < baseComps.count && common < targetComps.count && baseComps[common] == targetComps[common] {
            common += 1
        }
        let upCount = baseComps.count - common
        var parts = Array(repeating: "..", count: max(0, upCount))
        parts.append(contentsOf: targetComps[common...])
        return parts.joined(separator: "/")
    }

    /// 指定アイテム（ブラウザ行または現在表示中カード）へ任意の裏面画像を手動紐付けする。
    /// - `itemHash` 不変・`archivalMetadataOverride` 非上書き。
    /// - 同一フォルダ内の孤立裏面を紐付けた場合、再スキャンで左ツリー・バッチ対象から即吸収する。
    func attachVersoImage(for item: StereoBatchItem, versoURL: URL) {
        let stdVerso = versoURL.standardizedFileURL
        guard stdVerso.path != item.leftURL.standardizedFileURL.path,
              stdVerso.path != item.rightURL?.standardizedFileURL.path else {
            return
        }
        let root = currentFolderRootURL() ?? item.leftURL.deletingLastPathComponent()
        guard let relKey = WorkspaceFolderSettingsStore.relativeKey(for: item.leftURL, in: root) else {
            // ワークスペース外の単体ドロップ画像の場合はメモリ上のみ即時反映
            if leftURL?.standardizedFileURL == item.leftURL.standardizedFileURL {
                syncActiveVersoState(versoURL: stdVerso, frontURL: item.leftURL)
            }
            return
        }

        let versoRel = Self.computeRelativePath(from: root, to: stdVerso)
        var settings = folderSettingsMap[relKey] ?? snapshotCurrentItemSettings()
        settings.updatedAt = Date()
        settings.versoRelativePath = versoRel
        settings.versoPairingDisabled = nil
        settings.versoRotationOverride = nil
        folderSettingsMap[relKey] = settings

        try? WorkspaceFolderSettingsStore.saveItem(
            relKey: relKey,
            settings: settings,
            initialVerification: initialVerificationsMap[relKey],
            archivalLLM: archivalLLMMap[relKey],
            versoOCR: nil,
            in: root
        )
        browserStore.folderSettingsByRelKey = folderSettingsMap
        browserStore.adjustedItemKeys.insert(relKey)
        browserStore.refreshAsync()

        if leftURL?.standardizedFileURL == item.leftURL.standardizedFileURL {
            syncActiveVersoState(versoURL: stdVerso, frontURL: item.leftURL)
        }
    }

    /// 現在開いているカードへ裏面画像を手動紐付けするラッパー
    func attachVersoImageToCurrentItem(versoURL: URL) {
        guard let left = leftURL else { return }
        let currentItem = StereoBatchItem(
            baseName: left.deletingPathExtension().lastPathComponent,
            displayLabel: left.lastPathComponent,
            leftURL: left,
            rightURL: rightURL,
            versoURL: activeVersoURL
        )
        attachVersoImage(for: currentItem, versoURL: versoURL)
    }

    /// `NSOpenPanel` を開いて裏面画像を選択し、指定アイテム（省略時は現在カード）へ手動紐付けする
    func presentAttachVersoPanel(for item: StereoBatchItem? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        panel.message = String(localized: "verso_open_panel_message")
        if let dir = item?.leftURL.deletingLastPathComponent() ?? leftURL?.deletingLastPathComponent() ?? currentFolderRootURL() {
            panel.directoryURL = dir
        }
        guard panel.runModal() == .OK, let chosenURL = panel.url else { return }
        if let item {
            attachVersoImage(for: item, versoURL: chosenURL)
        } else {
            attachVersoImageToCurrentItem(versoURL: chosenURL)
        }
    }

    /// 指定アイテムの裏面紐付けを解除する（自動ペアリング復活防止のため `versoPairingDisabled = true` を保存）
    func unlinkVersoImage(for item: StereoBatchItem) {
        let root = currentFolderRootURL() ?? item.leftURL.deletingLastPathComponent()
        if let relKey = WorkspaceFolderSettingsStore.relativeKey(for: item.leftURL, in: root) {
            var settings = folderSettingsMap[relKey] ?? snapshotCurrentItemSettings()
            settings.updatedAt = Date()
            settings.versoRelativePath = nil
            settings.versoPairingDisabled = true
            settings.versoRotationOverride = nil
            folderSettingsMap[relKey] = settings

            try? WorkspaceFolderSettingsStore.saveItem(
                relKey: relKey,
                settings: settings,
                initialVerification: initialVerificationsMap[relKey],
                archivalLLM: archivalLLMMap[relKey],
                versoOCR: nil,
                in: root
            )
            browserStore.folderSettingsByRelKey = folderSettingsMap
            browserStore.adjustedItemKeys.insert(relKey)
            browserStore.refreshAsync()
        }

        if leftURL?.standardizedFileURL == item.leftURL.standardizedFileURL {
            isShowingVersoOverlay = false
            syncActiveVersoState(versoURL: nil, frontURL: item.leftURL)
        }
    }

    /// 現在開いているカードの裏面紐付けを解除するラッパー
    func unlinkCurrentVersoImage() {
        guard let left = leftURL else { return }
        let currentItem = StereoBatchItem(
            baseName: left.deletingPathExtension().lastPathComponent,
            displayLabel: left.lastPathComponent,
            leftURL: left,
            rightURL: rightURL,
            versoURL: activeVersoURL
        )
        unlinkVersoImage(for: currentItem)
    }

    /// 現在開いているカードの裏面を ±90° 回転し、`versoRotationOverride` へ永続化＋即座に再 OCR する
    func rotateCurrentVerso(by deltaDeg: Int) {
        guard activeVersoURL != nil else { return }
        let newDeg = StereoCardVersoAnalyzer.normalizedRotationDegrees(activeVersoAppliedRotationDeg + deltaDeg)
        activeVersoAppliedRotationDeg = newDeg

        if let key = currentFolderItemKey(), let root = currentFolderRootURL() {
            var settings = folderSettingsMap[key] ?? snapshotCurrentItemSettings()
            settings.updatedAt = Date()
            settings.versoRotationOverride = newDeg
            folderSettingsMap[key] = settings
            try? WorkspaceFolderSettingsStore.saveItem(
                relKey: key,
                settings: settings,
                initialVerification: initialVerificationsMap[key],
                archivalLLM: archivalLLMMap[key],
                versoOCR: versoOCRMap[key],
                in: root
            )
            browserStore.folderSettingsByRelKey = folderSettingsMap
            browserStore.adjustedItemKeys.insert(key)
        }

        Task {
            _ = await self.ensureVersoOCRAnalyzedForCurrentItem(
                forceReanalyze: true,
                rotationOverrideDeg: newDeg
            )
        }
    }

    // MARK: - View-Master Reel Actions

    /// リール親ノードの 7 シーンを選択して物語順にスライドショー再生する
    func playViewMasterReelSlideshow(for reelNode: WorkspaceBrowserNode) {
        guard reelNode.isReelContainer else { return }
        browserStore.updateSelection([reelNode.id])
        startSlideshow(scope: .selectedOnly)
    }

    /// リールの裏面スキャン補正（鏡像反転＋L/R スワップ）をトグルして再展開する
    func toggleViewMasterBackScanned(for reelURL: URL) {
        var ov = ViewMasterReelOverrideStore.override(for: reelURL) ?? ViewMasterReelOverride()
        ov.isBackScanned.toggle()
        ov.disabled = false
        ViewMasterReelOverrideStore.save(ov, for: reelURL)
        ViewMasterReelProcessor.invalidateMemoryCache(for: reelURL)
        WorkspaceThumbnailCache.shared.invalidateAll()
        refreshWorkspaceBrowser()
        let isJa = Locale.preferredLanguages.first?.hasPrefix("ja") ?? true
        statusMessage = ov.isBackScanned
            ? (isJa ? "裏面スキャン補正（鏡像＋L/R反転）を有効にしました: \(reelURL.lastPathComponent)" : "Enabled Back-Scanned Flip: \(reelURL.lastPathComponent)")
            : (isJa ? "裏面スキャン補正を解除しました: \(reelURL.lastPathComponent)" : "Disabled Back-Scanned Flip: \(reelURL.lastPathComponent)")
    }

    /// リールの Scene 1 開始位置を +1 / -1 シフトして再展開する
    func shiftViewMasterStartScene(for reelURL: URL, delta: Int) {
        var ov = ViewMasterReelOverrideStore.override(for: reelURL) ?? ViewMasterReelOverride()
        ov.startSceneShift = ((ov.startSceneShift + delta) % 7 + 7) % 7
        ov.disabled = false
        ViewMasterReelOverrideStore.save(ov, for: reelURL)
        ViewMasterReelProcessor.invalidateMemoryCache(for: reelURL)
        WorkspaceThumbnailCache.shared.invalidateAll()
        refreshWorkspaceBrowser()
        let isJa = Locale.preferredLanguages.first?.hasPrefix("ja") ?? true
        statusMessage = isJa
            ? "Scene 1 開始位置をシフトしました（オフセット \(ov.startSceneShift)）: \(reelURL.lastPathComponent)"
            : "Shifted Scene 1 start (offset \(ov.startSceneShift)): \(reelURL.lastPathComponent)"
    }

    /// 誤検出救済：この画像の View-Master リール自動検出を無効化し、通常画像として開く
    func disableViewMasterReelDetection(for reelURL: URL) {
        var ov = ViewMasterReelOverrideStore.override(for: reelURL) ?? ViewMasterReelOverride()
        ov.disabled = true
        ViewMasterReelOverrideStore.save(ov, for: reelURL)
        ViewMasterReelProcessor.invalidateMemoryCache(for: reelURL)
        refreshWorkspaceBrowser()
        if interactionMode == .library {
            loadOriginalSourceForLibrary(left: reelURL, right: nil)
        } else {
            loadSingleSBSImage(url: reelURL)
        }
    }

    /// 無効化していた View-Master リール自動検出を再有効化する
    func reenableViewMasterReelDetection(for reelURL: URL) {
        var ov = ViewMasterReelOverrideStore.override(for: reelURL) ?? ViewMasterReelOverride()
        ov.disabled = false
        ViewMasterReelOverrideStore.save(ov, for: reelURL)
        ViewMasterReelProcessor.invalidateMemoryCache(for: reelURL)
        refreshWorkspaceBrowser()
    }

    /// 選択したリールの全 7 ペアをユーザー指定フォルダへ明示的に書き出す
    func exportViewMasterReelPairs(for reelURL: URL) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        let isJa = Locale.preferredLanguages.first?.hasPrefix("ja") ?? true
        panel.prompt = isJa ? "ここへ書き出し" : "Export Here"
        panel.message = isJa
            ? "View-Master リールの 7 ペア (SBS JPEG) の書き出し先フォルダを選択してください。"
            : "Choose a destination folder to export the 7 View-Master stereo pairs."
        guard panel.runModal() == .OK, let destDir = panel.url else { return }

        let cacheRoot = ViewStereoLibraryManager.shared.viewMasterCacheRootURL()
        let allowMulti = UserDefaults.standard.bool(forKey: "VS.viewMasterMultiReelScan")
        let ov = ViewMasterReelOverrideStore.override(for: reelURL)

        Task {
            let exportedCount: Int = await Task.detached(priority: .userInitiated) {
                guard let reels = ViewMasterReelProcessor.expandReels(
                    fileURL: reelURL,
                    cacheRoot: cacheRoot,
                    allowMultiReel: allowMulti,
                    override: ov
                ) else { return 0 }
                let fm = FileManager.default
                var count = 0
                for reel in reels {
                    for pair in reel.pairs {
                        let outURL = destDir.appendingPathComponent(pair.url.lastPathComponent)
                        try? fm.removeItem(at: outURL)
                        if (try? fm.copyItem(at: pair.url, to: outURL)) != nil {
                            count += 1
                        }
                    }
                }
                return count
            }.value

            self.statusMessage = isJa
                ? "View-Master ペアを \(exportedCount) 件書き出しました: \(destDir.lastPathComponent)"
                : "Exported \(exportedCount) View-Master pairs to \(destDir.lastPathComponent)"
        }
    }

    func twoSelectedUnpairedFiles() -> (URL, URL)? {
        browserStore.twoSelectedUnpairedFiles()
    }

    func openTwoSelectedAsLRPair() {
        guard !isBatchRunning,
              let (l, r) = twoSelectedUnpairedFiles() else { return }
        if surfaceMode == .library {
            surfaceMode = .editor
            isShowingInspector = true
            browserStore.configureOptions(
                pairingMode: effectiveBrowserPairingMode,
                includeSubfolders: batchIncludeSubfolders,
                outputFolder: batchOutputFolder
            )
        }
        loadSeparateImages(left: l, right: r)
    }

    /// 2ファイルを `_L` / `_R` 命名規則にリネームして自動ペア化を確定する
    func renameSelectedTwoFilesAsLRPair(leftURL lURL: URL, rightURL rURL: URL, baseName rawBase: String) -> String? {
        let trimmedBase = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty else {
            return String(localized: "Please enter a valid base filename.")
        }
        let invalidChars = CharacterSet(charactersIn: "/:\\")
        guard trimmedBase.rangeOfCharacter(from: invalidChars) == nil else {
            return String(localized: "Filename cannot contain '/', ':', or '\\'.")
        }

        let extL = lURL.pathExtension
        let extR = rURL.pathExtension
        let dirL = lURL.deletingLastPathComponent()
        let dirR = rURL.deletingLastPathComponent()
        let newLeftName = extL.isEmpty ? "\(trimmedBase)_L" : "\(trimmedBase)_L.\(extL)"
        let newRightName = extR.isEmpty ? "\(trimmedBase)_R" : "\(trimmedBase)_R.\(extR)"
        let destL = dirL.appendingPathComponent(newLeftName)
        let destR = dirR.appendingPathComponent(newRightName)

        let fm = FileManager.default
        if destL != lURL && fm.fileExists(atPath: destL.path) {
            return String(format: String(localized: "File already exists: %@"), newLeftName)
        }
        if destR != rURL && fm.fileExists(atPath: destR.path) {
            return String(format: String(localized: "File already exists: %@"), newRightName)
        }
        if destL == destR {
            return String(localized: "Left and Right target filenames must be different.")
        }

        do {
            if destL != lURL {
                try fm.moveItem(at: lURL, to: destL)
            }
            if destR != rURL {
                try fm.moveItem(at: rURL, to: destR)
            }
        } catch {
            return error.localizedDescription
        }

        refreshWorkspaceBrowser()
        if interactionMode == .library {
            loadOriginalSourceForLibrary(left: destL, right: destR)
        } else {
            loadSeparateImages(left: destL, right: destR)
        }
        statusMessage = String(format: String(localized: "Paired as %@ + %@"), newLeftName, newRightName)
        return nil
    }

    func resolveSelectedBatchItems() -> [StereoBatchItem] {
        browserStore.resolveBatchItems()
    }

    func startBatchProcessingFromBrowser() {
        let items = resolveSelectedBatchItems()
        guard !items.isEmpty else {
            statusMessage = String(localized: "No stereo images found in selection.")
            return
        }
        let targetDir = workspaceRootFolder ?? items[0].leftURL.deletingLastPathComponent()
        startBatchProcessing(inputDir: targetDir, itemsOverride: items, verifyOnly: false)
    }

    func startStereoVerificationFromBrowser() {
        let items = resolveSelectedBatchItems()
        guard !items.isEmpty else {
            statusMessage = String(localized: "No stereo images found in selection.")
            return
        }
        let targetDir = workspaceRootFolder ?? items[0].leftURL.deletingLastPathComponent()
        startBatchProcessing(inputDir: targetDir, itemsOverride: items, verifyOnly: true)
    }

    /// 現在のブラウザで展開・表示中の全ファイル項目を選択する
    func selectAllBrowserFiles() {
        browserStore.selectAllVisibleFiles()
    }

    func deselectAllBrowserNodes() {
        browserStore.deselectAll()
    }

    // MARK: - Folder Batch Auto-Alignment

    func openBatchFolderPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Folder for Batch"
        if panel.runModal() == .OK, let dir = panel.url {
            prepareBatchQueue(folder: dir)
        }
    }

    func chooseBatchOutputFolderPanel() {
        _ = promptOutputFolderForSelection()
    }

    func dismissBatchCompletionNotice() {
        batchCompletionSummary = nil
    }

    func openBatchOutputFolderInFinder() {
        let dir = batchCompletionSummary?.outputDirectory ?? batchOutputFolder
        guard let dir else { return }
        NSWorkspace.shared.open(dir)
    }

    func cancelBatchProcessing() {
        activeBatchRunID = nil
        batchTask?.cancel()
        batchTask = nil
        isBatchRunning = false
        batchCurrentFile = ""
        statusMessage = "Batch processing cancelled."
    }

    func startBatchProcessing(
        inputDir: URL? = nil,
        itemsOverride: [StereoBatchItem]? = nil,
        verifyOnly: Bool = false,
        outputDirectoryOverride: URL? = nil,
        suppressCompletionUI: Bool = false
    ) {
        guard !isBatchRunning else { return }
        let targetDir = inputDir ?? batchInputFolder ?? workspaceRootFolder ?? itemsOverride?.first?.leftURL.deletingLastPathComponent()
        guard let targetDir else {
            openWorkspaceFolderPanel()
            return
        }

        if browserStore.isVirtualSelection && !verifyOnly && outputDirectoryOverride == nil {
            let needsPrompt = (batchOutputFolder == nil) || batchOutputFolder.map(isTemporaryLocation) == true
            if needsPrompt {
                guard promptOutputFolderForSelection() != nil else {
                    statusMessage = String(localized: "Export cancelled (no output folder selected).")
                    return
                }
            }
        }

        let outDir = outputDirectoryOverride ?? batchOutputFolder ?? targetDir.appendingPathComponent("ViewStereo_Output", isDirectory: true)
        if outputDirectoryOverride == nil {
            if !browserStore.isVirtualSelection {
                batchInputFolder = targetDir
            }
            batchOutputFolder = outDir
        }

        let pairingMode = effectiveBrowserPairingMode
        let rawItems: [StereoBatchItem]
        if let itemsOverride {
            rawItems = itemsOverride
        } else if !batchQueueItems.isEmpty && (inputDir == nil || inputDir == batchInputFolder) {
            rawItems = batchQueueItems
        } else {
            rawItems = WorkspaceScanner.collectBatchItems(
                from: [],
                rootFolder: targetDir,
                pairingMode: pairingMode,
                includeSubfolders: batchIncludeSubfolders,
                customOutputFolder: outDir
            )
        }
        let items = rawItems
        guard !items.isEmpty else {
            statusMessage = "No stereo images found in \(targetDir.lastPathComponent)."
            return
        }

        // 未適用（Pending）のスライダーや設定もバッチ実行時に確実に反映する
        if hasLoadedImages {
            appliedRecipeConfig = currentRecipeConfig
            appliedCardMountConfig = makeCardMountConfig()
        }
        let restOpts = isRestorationEnabled ? buildPendingVintageRestorationOptions() : VintageRestorationOptions()
        let detailOpts = isRestorationEnabled ? buildPendingDetailRestorationOptions() : StereoDetailRestorationOptions(deblurStrength: 0.0, textureProtection: 0.60)
        let colorOpts = buildPendingColorizationOptions()
        let removeRedStampGlobal = removeRedStamp
        let removeStamp = effectiveRemoveRedStamp(ignorePreviewToggle: true)

        // 未導入のまま AI 彩色を含むバッチ処理を実行する場合の明示ガード（verifyOnly / 自動テスト抑止時はスキップ）
        if !verifyOnly && !suppressCompletionUI {
            let globalNeedsAI = (colorOpts.mode == .naturalAI || colorOpts.mode == .handTinted1890s) && !colorOpts.isIdentity
            let itemNeedsAI = items.contains { item in
                guard let key = currentFolderItemKey(for: item.leftURL),
                      let rec = folderSettingsMap[key],
                      let mode = StereoColorizationMode(rawValue: rec.restorationColorizationModeRaw) else {
                    return false
                }
                return (mode == .naturalAI || mode == .handTinted1890s) && rec.restorationColorStrength > 1e-4
            }
            if (globalNeedsAI || itemNeedsAI) && StereoVintageRestorationEngine.resolveColorizerModel() == nil {
                let alert = NSAlert()
                alert.messageText = String(localized: "AI Colorization Model (DDColor) Not Installed")
                alert.informativeText = String(localized: "batch_missing_colorizer_warning")
                alert.alertStyle = .warning
                alert.addButton(withTitle: String(localized: "Continue with Fallback"))
                alert.addButton(withTitle: String(localized: "Cancel"))
                if alert.runModal() != .alertFirstButtonReturn {
                    statusMessage = String(localized: "Batch cancelled (AI colorization model not installed).")
                    return
                }
            }
        }

        clearCardMountTexts()
        let config = StereoBatchProcessor.BatchRunConfiguration(
            items: items,
            outDir: outDir,
            verifyOnly: verifyOnly,
            suppressCompletionUI: suppressCompletionUI,
            warningPolicy: batchWarningPolicy,
            cardMode: stereoCardMode,
            useCoreML: useCoreMLCardSegmentation,
            interpretation: workspaceDefaultInputInterpretation,
            useMask: usePersonMotionMask,
            useSaliency: useAttentionSaliency,
            keepAR: keepOriginalAspectRatio,
            colorMode: autoColorMode,
            colorEngine: effectiveAutoColorEngine,
            colorStrength: autoColorStrength,
            baselineScale: stereoReconstructionMode.isDepthSynthesized ? 1.0 : stereoBaselineScale,
            removeNoise: workspaceDefaultRemoveUnilateralNoise,
            frameStyle: frameStyle,
            exportLayout: exportLayout,
            exportImageFormat: exportImageFormat,
            isSwapped: isSwapped,
            isNegativeInverted: isNegativeInverted,
            autoSwapPseudoscopic: ViewStereoSettings.shared.autoSwapPseudoscopic,
            saveReport: batchSaveReport,
            preferredDepthEngine: ViewStereoSettings.shared.preferredDepthEngine,
            virtualDepthBasePercent: virtualDepthBasePercent,
            depthGamma: depthGamma,
            releaseAIModelsAfterBatch: ViewStereoSettings.shared.releaseAIModelsAfterGeneration,
            baseCardConfig: makeCardMountConfig(),
            defaultRestorationOptions: restOpts,
            defaultDetailOptions: detailOpts,
            defaultColorOptions: colorOpts,
            removeRedStampGlobal: removeRedStampGlobal,
            defaultRemoveRedStamp: removeStamp,
            rootForOCR: currentFolderRootURL(),
            folderSettingsSnapshot: folderSettingsMap,
            initialVerificationsSnapshot: initialVerificationsMap,
            archivalLLMSnapshot: archivalLLMMap,
            embedArchivalMetadataOnExport: ViewStereoSettings.shared.embedArchivalMetadataOnExport,
            cachedStatusesSnapshot: workspaceItemStatuses,
            renderer: metalRenderer
        )

        isBatchQueueActive = false
        isBatchVerifyOnly = verifyOnly
        isBatchRunning = true
        batchCompletionSummary = nil
        batchTotalCount = items.count
        batchCompletedCount = 0
        batchFailedCount = 0
        verifyWarningCount = 0
        batchProgress = 0.0
        batchCurrentFile = ""
        statusMessage = verifyOnly ? "Stereo verification starting (\(items.count) items)..." : "Batch starting (\(items.count) items)..."

        let runID = UUID()
        activeBatchRunID = runID
        batchTask = Task { [weak self] in
            await StereoBatchProcessor.runBatch(config: config) { @MainActor [weak self] event in
                self?.handleBatchEvent(event, runID: runID, config: config)
            }
        }
    }

    private func handleBatchEvent(
        _ event: StereoBatchProcessor.BatchEvent,
        runID: UUID,
        config: StereoBatchProcessor.BatchRunConfiguration
    ) {
        switch event {
        case .outputFolderCreationFailed:
            guard activeBatchRunID == runID else { return }
            activeBatchRunID = nil
            batchTask = nil
            isBatchRunning = false
            batchCurrentFile = ""
            statusMessage = "Failed to create output folder."

        case .itemSkippedCached(let idx, let total, let item):
            guard activeBatchRunID == runID else { return }
            batchCurrentFile = item.displayLabel
            batchCompletedCount = idx + 1
            batchProgress = Double(idx + 1) / Double(max(1, total))

        case .itemStarted(let idx, let total, let item):
            guard activeBatchRunID == runID else { return }
            batchCurrentFile = item.displayLabel
            workspaceItemStatuses[item.id] = .processing
            statusMessage = config.verifyOnly
                ? "Verifying [\(idx + 1)/\(total)]: \(item.displayLabel)"
                : "Batch [\(idx + 1)/\(total)]: \(item.displayLabel)"

        case .itemCompleted(let idx, let total, let item, let outcome, _, let failCnt, let warnCnt, let isLastItem, let cachedStatus):
            guard activeBatchRunID == runID else { return }
            switch outcome {
            case .alignedSuccess(let out, let w, let h, let preservedArch, let mountCtx, let itemCfg):
                if isLastItem {
                    workspaceActiveItemID = item.id
                    leftURL = item.leftURL
                    rightURL = item.rightURL ?? item.leftURL
                    isSingleSBSInput = (item.rightURL == nil)
                    hasPreservedArch = preservedArch
                    currentMountContext = mountCtx
                    if !config.verifyOnly && config.baseCardConfig.textMode != .none {
                        cardBottomCaption = itemCfg.bottomCaption
                        cardLeftMarginText = itemCfg.leftMarginText
                        cardRightMarginText = itemCfg.rightMarginText
                    }
                    imageWidth = w
                    imageHeight = h
                    isSwapped = config.isSwapped
                    applyAlignmentOutput(out)
                }

                if out.stereoQualityWarning != nil || out.salvageAdvisory.shouldShowSalvagePrompt {
                    workspaceItemStatuses[item.id] = .warning(StereoBatchProcessor.warningMessage(for: out))
                } else if workspaceItemStatuses[item.id] == nil || workspaceItemStatuses[item.id] == .processing {
                    workspaceItemStatuses[item.id] = .completed
                }

            case .aiConverted2D3D(let fullL, let fullR, let w, let h, let is2DSource, let preservedArch, let mountCtx, let itemCfg):
                if isLastItem {
                    workspaceActiveItemID = item.id
                    leftURL = item.leftURL
                    rightURL = item.rightURL ?? item.leftURL
                    isSingleSBSInput = false
                    hasPreservedArch = preservedArch
                    currentMountContext = mountCtx
                    if config.baseCardConfig.textMode != .none {
                        cardBottomCaption = itemCfg.bottomCaption
                        cardLeftMarginText = itemCfg.leftMarginText
                        cardRightMarginText = itemCfg.rightMarginText
                    }
                    let (pL, pw, ph) = StereoImageComposer.downsampleForPreview(fullL, width: w, height: h, maxDim: Self.previewMaxDimension)
                    let (pR, _, _) = StereoImageComposer.downsampleForPreview(fullR, width: w, height: h, maxDim: Self.previewMaxDimension)
                    rawLeftRGB = fullL
                    rawRightRGB = fullR
                    alignedLeftRGB = fullL
                    alignedRightRGB = fullR
                    previewRawLeftRGB = pL
                    previewRawRightRGB = pR
                    previewAlignedLeftRGB = pL
                    previewAlignedRightRGB = pR
                    rectifiedPreviewLeftRGB = pL
                    rectifiedPreviewRightRGB = pR
                    imageWidth = w
                    imageHeight = h
                    croppedWidth = w
                    croppedHeight = h
                    previewWidth = pw
                    previewHeight = ph
                    previewCroppedWidth = pw
                    previewCroppedHeight = ph
                    rectifiedPreviewWidth = pw
                    rectifiedPreviewHeight = ph
                    isAligned = true
                    stereoReconstructionMode = is2DSource ? .fullFrame2DDepth : .singleEyeDepth(.left)
                    salvageAdvisory = nil
                    isStereoMismatchSuspected = false
                    isPseudoscopicSuspected = false
                    stereoQualityWarning = nil
                    isSwapped = false
                    renderDisplayPreview()
                }
                workspaceItemStatuses[item.id] = .aiConverted(is2DSource ? "2D→3D" : "AI 3D")

            case .skippedWarning(let warnMsg):
                workspaceItemStatuses[item.id] = .warning(warnMsg)

            case .skippedClean:
                if cachedStatus == nil {
                    workspaceItemStatuses[item.id] = .completed
                }

            case .failed(let msg):
                workspaceItemStatuses[item.id] = .failed(msg)
            }

            batchCompletedCount = idx + 1
            batchFailedCount = failCnt
            verifyWarningCount = warnCnt
            batchProgress = Double(idx + 1) / Double(max(1, total))

        case .finished(let summary, let successCnt, let failCnt, let warnCnt, let cancelled):
            // 別バッチが既に起動済みなら古い終了イベントは無視する
            if let currentID = activeBatchRunID, currentID != runID { return }
            if activeBatchRunID == nil && !cancelled { return }

            activeBatchRunID = nil
            isBatchRunning = false
            batchTask = nil
            batchCurrentFile = ""
            if !config.verifyOnly && !config.suppressCompletionUI {
                refreshWorkspaceBrowser()
            }
            if !config.suppressCompletionUI {
                batchCompletionSummary = summary
            }
            if cancelled {
                statusMessage = config.verifyOnly
                    ? "Verification cancelled (\(successCnt)/\(config.items.count) checked)."
                    : "Batch cancelled (\(successCnt)/\(config.items.count) completed)."
            } else if config.verifyOnly {
                statusMessage = "Verification finished: \(successCnt - warnCnt) OK, \(warnCnt) warning(s), \(failCnt) failed."
            } else {
                statusMessage = "Batch finished: \(successCnt) succeeded, \(failCnt) failed → \(config.outDir.lastPathComponent)/"
            }
        }
    }
}
