import AppKit
import Combine
import Foundation
import StereoStudioCore
import SwiftUI

// MARK: - Workbench Enums & Models

enum WorkbenchLayoutMode: String, CaseIterable, Identifiable {
    case windowOnly = "Window"
    case split = "Split"
    case cardOnly = "Card Guides"

    var id: String { rawValue }
    var iconName: String {
        switch self {
        case .windowOnly: return "eyeglasses"
        case .split: return "rectangle.split.2x1"
        case .cardOnly: return "photo.artframe"
        }
    }
}

enum WorkbenchStereoPreviewMode: String, CaseIterable, Identifiable {
    case anaglyph = "Anaglyph"
    case sbs = "SBS"

    var id: String { rawValue }
    var iconName: String {
        switch self {
        case .anaglyph: return "eyeglasses"
        case .sbs: return "rectangle.split.2x1"
        }
    }
}

enum WorkbenchGuideHandle: Equatable {
    case top(side: CardPrintSide)
    case bottom(side: CardPrintSide)
    case leftOuter
    case leftInner
    case rightInner
    case rightOuter

    var isHorizontal: Bool {
        switch self {
        case .top, .bottom: return true
        default: return false
        }
    }
}

struct WorkbenchSnapshot {
    let geometry: CardGeometryRecipe
    let crop: PrintCropRecipe
    let window: StereoWindowRecipe
    let maskL: [Bool]
    let probL: [Float]
    let maskR: [Bool]
    let probR: [Float]

    // 既存呼び出し元との互換アクセサ
    var points: [InteractivePromptPoint] { crop.points }
    var baseAnchorBoxL: InteractivePromptBox { crop.baseAnchorBoxL }
    var baseAnchorBoxR: InteractivePromptBox { crop.baseAnchorBoxR }
    var effectiveBoxL: InteractivePromptBox? { crop.effectiveBoxL }
    var effectiveBoxR: InteractivePromptBox? { crop.effectiveBoxR }
    var hasCustomBoxL: Bool { crop.hasCustomBoxL }
    var hasCustomBoxR: Bool { crop.hasCustomBoxR }
    var guideTopArchRatio: Double { crop.topArchRatio }
    var guideBotRoundRatio: Double { crop.botRoundRatio }
    var guideInsetRatio: Double { crop.insetRatio }
    var guideSkewAngleDeg: Double { geometry.skewAngleDeg }
    var isDirectGuideMaskActive: Bool { crop.isDirectGuideMaskActive }
    var windowShiftX: Double { window.windowShiftX }
    var isSwapped: Bool { window.isSwapped }
    var isNegativeInverted: Bool { window.isNegativeInverted }
    var cardDewarpParams: CardDewarpParams { geometry.dewarpParams }
}

// MARK: - StereoWorkbenchSession

@MainActor
final class StereoWorkbenchSession: ObservableObject {
    let vm: ViewStereoViewModel
    let saveQueue = StereoWorkbenchSaveQueue.shared

    // MARK: - Layout & Navigation
    @Published var layoutMode: WorkbenchLayoutMode = .split
    @Published var currentItemIndex: Int = 0
    @Published var totalItemCount: Int = 0
    @Published var currentFileName: String = ""
    @Published var isDirty: Bool = false
    @Published var isLoadingCard: Bool = false
    @Published private(set) var isResettingState: Bool = false
    @Published var statusBanner: (text: String, isError: Bool)? = nil

    // MARK: - Card & Mask State
    @Published var activeSide: CardPrintSide = .left
    @Published var toolMode: MaskEditorToolMode = .adjustGuides
    @Published var previewStyle: MaskEditorPreviewStyle = .overlay
    @Published var useBoxAnchor: Bool = true
    @Published var lockEqualGuideWidth: Bool = true

    @Published var baseAnchorBoxL = InteractivePromptBox(normMinX: 0.04, normMinY: 0.08, normMaxX: 0.48, normMaxY: 0.92)
    @Published var baseAnchorBoxR = InteractivePromptBox(normMinX: 0.52, normMinY: 0.08, normMaxX: 0.96, normMaxY: 0.92)
    @Published var effectiveBoxL: InteractivePromptBox? = nil
    @Published var effectiveBoxR: InteractivePromptBox? = nil
    @Published var hasCustomBoxL: Bool = false
    @Published var hasCustomBoxR: Bool = false

    @Published var guideTopArchRatio: Double = 0.0 {
        didSet {
            if oldValue != guideTopArchRatio && !isPreparingEmbedding && !isResettingState {
                isDirectGuideMaskActive = true
                isDirty = true
            }
        }
    }
    @Published var guideBotRoundRatio: Double = 0.0 {
        didSet {
            if oldValue != guideBotRoundRatio && !isPreparingEmbedding && !isResettingState {
                isDirectGuideMaskActive = true
                isDirty = true
            }
        }
    }
    @Published var guideInsetRatio: Double = 0.006 {
        didSet {
            if oldValue != guideInsetRatio && !isPreparingEmbedding && !isResettingState {
                isDirectGuideMaskActive = true
                isDirty = true
            }
        }
    }
    @Published var guideSkewAngleDeg: Double = 0.0 {
        didSet {
            if oldValue != guideSkewAngleDeg && !isPreparingEmbedding && !isResettingState {
                if !appliedGeometry.isDewarped {
                    appliedGeometry = CardGeometryRecipe(
                        mode: .flat(skewAngleDeg: guideSkewAngleDeg),
                        autoDeskewAngleDeg: autoDeskewAngleDeg
                    )
                }
                isDirectGuideMaskActive = true
                isDirty = true
            }
        }
    }
    @Published private(set) var autoDeskewAngleDeg: Double = 0.0
    @Published var isDirectGuideMaskActive: Bool = true

    // MARK: - Stage 1 Geometry State (3-Stage Pipeline)
    /// Stage 1 確定済みのカード幾何レシピ（傾き or 湾曲 Dewarp の型レベル排他）
    @Published private(set) var appliedGeometry: CardGeometryRecipe = .autoFlat(autoDeskewAngleDeg: 0.0)
    /// Stage 1 編集セッション中のみ非 nil となるドラフト幾何（キャンセル時は nil 破棄で下流無傷）
    @Published var draftGeometry: CardGeometryMode? = nil
    var isEditingStage1: Bool { draftGeometry != nil }

    var currentPipelineRecipe: WorkbenchPipelineRecipe {
        WorkbenchPipelineRecipe(
            geometry: appliedGeometry,
            crop: PrintCropRecipe(
                baseAnchorBoxL: baseAnchorBoxL,
                baseAnchorBoxR: baseAnchorBoxR,
                effectiveBoxL: effectiveBoxL,
                effectiveBoxR: effectiveBoxR,
                hasCustomBoxL: hasCustomBoxL,
                hasCustomBoxR: hasCustomBoxR,
                topArchRatio: guideTopArchRatio,
                botRoundRatio: guideBotRoundRatio,
                insetRatio: guideInsetRatio,
                isDirectGuideMaskActive: isDirectGuideMaskActive,
                points: points
            ),
            window: StereoWindowRecipe(
                windowShiftX: windowShiftX,
                isSwapped: isSwapped,
                isNegativeInverted: isNegativeInverted
            )
        )
    }

    @Published var points: [InteractivePromptPoint] = []
    @Published var isPreparingEmbedding: Bool = false
    @Published var isInferring: Bool = false
    @Published var cacheStatusText: String = ""
    @Published var lastElapsedMs: Double? = nil

    @Published var renderedCardImage: NSImage? = nil
    /// 暗幕オーバーレイ・手動回転なしの生カードプレビュー画像（.dewarp モード表示・座標基準用）
    @Published var rawCardPreviewImage: NSImage? = nil
    /// 上段立体視・ガイド座標系に最後に適用済みの Dewarp パラメータ（未適用バッジ判定用）
    @Published var appliedDewarpParams: CardDewarpParams = CardDewarpParams()
    @Published var isApplyingDewarp: Bool = false

    var hasUnappliedDewarpChanges: Bool {
        if let draft = draftGeometry {
            return draft.normalized(fallbackSkewDeg: autoDeskewAngleDeg) != appliedGeometry.mode.normalized(fallbackSkewDeg: autoDeskewAngleDeg)
        }
        return !vm.cardDewarpParams.isEffectivelyEqual(to: appliedDewarpParams)
    }

    // Guide Dragging State
    var hoveredGuide: WorkbenchGuideHandle? = nil
    var draggingGuide: WorkbenchGuideHandle? = nil {
        didSet {
            if !isResettingState, (oldValue == nil) != (draggingGuide == nil), previewStyle == .overlay {
                rebuildCardPreview()
            }
        }
    }
    var draggingGuideIndependent: Bool = false
    var pendingDragSnapshot: WorkbenchSnapshot? = nil

    // MARK: - Stereo Window State
    @Published var stereoPreviewMode: WorkbenchStereoPreviewMode = .anaglyph
    @Published var windowShiftX: Double = 0.0
    @Published var autoOptimalShiftX: Double = 0.0
    @Published var isSwapped: Bool = false
    @Published var isNegativeInverted: Bool = false
    @Published var nearParallaxPercent: Double = 0.0
    @Published var farParallaxPercent: Double = 0.0
    @Published var hasWindowViolationRisk: Bool = false
    @Published var renderedStereoImage: NSImage? = nil

    // MARK: - Internal Buffers
    private var initialWindowShiftX: Double = 0.0
    private var initialIsSwapped: Bool = false
    private var initialIsNegativeInverted: Bool = false
    private var initialAnchorBoxL = InteractivePromptBox(normMinX: 0.04, normMinY: 0.08, normMaxX: 0.48, normMaxY: 0.92)
    private var initialAnchorBoxR = InteractivePromptBox(normMinX: 0.52, normMinY: 0.08, normMaxX: 0.96, normMaxY: 0.92)
    private var maskW: Int = 256
    private var maskH: Int = 128
    private var currentMaskL: [Bool] = []
    private var currentProbL: [Float] = []
    private var currentMaskR: [Bool] = []
    private var currentProbR: [Float] = []

    private var rawMountContext: StereoCardSegmenter.OriginalCardMountContext? = nil
    /// Stage 1（Dewarp）適用済み座標系の MountContext（Stage 2 ガイド調整および切り抜き参照用）
    private var dewarpedMountContext: StereoCardSegmenter.OriginalCardMountContext? = nil
    /// Stage 1 適用・Undo 復元・ナビゲーションリセット中の Combine 再入を遮断するガード
    private var isPipelineSyncSuppressed: Bool { isResettingState || isApplyingDewarp }
    private var rawPreviewBaseRGB: [UInt8] = []
    private var previewBaseRGB: [UInt8] = []
    private var previewBaseW: Int = 0
    private var previewBaseH: Int = 0

    private var embeddingCache: SAMImageEmbeddingCache? = nil
    private let history = StudioSnapshotUndoStack<WorkbenchSnapshot>(maxDepth: 30)
    private var initialSnapshot: WorkbenchSnapshot? = nil
    @Published private(set) var canUndo: Bool = false
    @Published private(set) var canRedo: Bool = false
    @Published private(set) var undoActionName: String? = nil
    @Published private(set) var redoActionName: String? = nil
    private var inferenceTask: Task<Void, Never>? = nil
    private var stereoRenderTask: Task<Void, Never>? = nil

    private var currentLoadedItem: StereoBatchItem? = nil
    private var loadedImageURL: URL? = nil
    private var navigationTargetURL: URL? = nil
    private var cancellables = Set<AnyCancellable>()

    init(vm: ViewStereoViewModel) {
        self.vm = vm
        bindViewModel()
    }

    private func bindViewModel() {
        // 1. currentMountContext の変化を購読（外部からの画像切替時のみ自動反映。ナビゲーション中や同一画像の内部更新時は再発火しない）
        vm.$currentMountContext
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newCtx in
                guard let self, self.navigationTargetURL == nil else { return }
                let isSameLoadedImage = (self.loadedImageURL != nil && self.loadedImageURL == self.vm.leftURL && self.rawMountContext != nil)
                guard !self.isPipelineSyncSuppressed && !isSameLoadedImage else { return }
                if newCtx != nil {
                    // runAutoAlignment() 等の処理完了後に loadCurrentVMState() を走らせるため、処理中は完了を待つ
                    guard !self.vm.isProcessing else { return }
                    self.isLoadingCard = false
                    self.statusBanner = nil
                    Task {
                        await self.loadCurrentVMState()
                    }
                } else if !self.vm.isProcessing && self.vm.leftURL != nil {
                    self.isLoadingCard = false
                    self.statusBanner = (String(localized: "No stereoview card mount detected."), true)
                }
            }
            .store(in: &cancellables)

        // 2. isProcessing の監視（ロード中状態の追従）
        vm.$isProcessing
            .receive(on: DispatchQueue.main)
            .sink { [weak self] processing in
                guard let self, self.navigationTargetURL == nil, !self.isPipelineSyncSuppressed else { return }
                if processing {
                    if self.vm.currentMountContext == nil {
                        self.isLoadingCard = true
                        self.statusBanner = nil
                    }
                } else {
                    self.isLoadingCard = false
                    if self.vm.currentMountContext != nil && (self.renderedCardImage == nil || self.loadedImageURL != self.vm.leftURL) {
                        Task {
                            await self.loadCurrentVMState()
                        }
                    }
                }
            }
            .store(in: &cancellables)

        // 3. leftURL の変化（外部切替時のファイル名表示同期 & 未保存ガード）
        vm.$leftURL
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newURL in
                guard let self else { return }
                if self.navigationTargetURL != nil {
                    // ナビゲーション中は loadItemAtIndex 側で保存・リセット・インデックス設定済み
                    return
                }
                if let url = newURL {
                    if self.loadedImageURL != nil && self.loadedImageURL != url {
                        if self.isDirty {
                            self.saveCurrentChangesToQueue(applyToMainVM: false)
                        }
                        self.resetWorkbenchStateForNavigation()
                    }
                    self.currentFileName = url.lastPathComponent
                }
                self.updateNavigationMetadata()
            }
            .store(in: &cancellables)

        // 4. メイン画面のリアルタイム表示画像・視差情報のワークベンチ同期
        vm.$displayImage
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newImg in
                guard let self, !self.isLoadingCard, !self.isPipelineSyncSuppressed else { return }
                if let img = newImg {
                    self.renderedStereoImage = img
                }
            }
            .store(in: &cancellables)

        vm.$nearParallaxPercent
            .receive(on: DispatchQueue.main)
            .sink { [weak self] val in
                guard let self, !self.isLoadingCard, !self.isPipelineSyncSuppressed else { return }
                self.nearParallaxPercent = val
            }
            .store(in: &cancellables)

        vm.$farParallaxPercent
            .receive(on: DispatchQueue.main)
            .sink { [weak self] val in
                guard let self, !self.isLoadingCard, !self.isPipelineSyncSuppressed else { return }
                self.farParallaxPercent = val
            }
            .store(in: &cancellables)

        vm.$hasWindowViolationRisk
            .receive(on: DispatchQueue.main)
            .sink { [weak self] val in
                guard let self, !self.isLoadingCard, !self.isPipelineSyncSuppressed else { return }
                self.hasWindowViolationRisk = val
            }
            .store(in: &cancellables)

        vm.$isSwapped
            .receive(on: DispatchQueue.main)
            .sink { [weak self] val in
                guard let self, !self.isLoadingCard, !self.isPipelineSyncSuppressed, self.isSwapped != val else { return }
                self.isSwapped = val
            }
            .store(in: &cancellables)

        vm.$windowShiftX
            .receive(on: DispatchQueue.main)
            .sink { [weak self] val in
                guard let self, !self.isLoadingCard, !self.isPipelineSyncSuppressed, abs(self.windowShiftX - val) > 1e-4 else { return }
                self.windowShiftX = val
            }
            .store(in: &cancellables)

        vm.$autoOptimalShiftX
            .receive(on: DispatchQueue.main)
            .sink { [weak self] val in
                guard let self, !self.isPipelineSyncSuppressed, abs(self.autoOptimalShiftX - val) > 1e-4 else { return }
                self.autoOptimalShiftX = val
            }
            .store(in: &cancellables)
    }

    // MARK: - Session Setup & Loading

    func loadCurrentVMState() async {
        updateNavigationMetadata()

        if vm.currentMountContext == nil && vm.isLoadedFromPreviewCache && !vm.isProcessing {
            isLoadingCard = true
            statusBanner = nil
            vm.isProcessing = true
            _ = await vm.ensureFullResAlignedSynced()
            vm.isProcessing = false
        }

        guard let ctx = vm.currentMountContext else {
            if vm.isProcessing {
                isLoadingCard = true
                statusBanner = nil
            } else {
                isLoadingCard = false
                statusBanner = (String(localized: "No stereoview card mount detected."), true)
            }
            return
        }

        isLoadingCard = false
        let isSameImage = (loadedImageURL != nil && loadedImageURL == vm.leftURL)
        loadedImageURL = vm.leftURL

        isPreparingEmbedding = true
        if !isSameImage || rawMountContext == nil {
            rawMountContext = ctx
        }
        let baseCtx = rawMountContext ?? ctx
        let cardW = max(1, baseCtx.cardWidth)
        let cardH = max(1, baseCtx.cardHeight)
        autoDeskewAngleDeg = baseCtx.autoDeskewAngleRad * 180.0 / .pi

        // フォルダ保存済みオーバーライドがあれば優先適用、なければ初期自動推定枠
        if let ov = vm.currentMaskGuideOverride {
            baseAnchorBoxL = ov.boxL
            baseAnchorBoxR = ov.boxR
            guideTopArchRatio = ov.topArchRatio
            guideBotRoundRatio = ov.botRoundRatio
            guideInsetRatio = ov.insetRatio ?? 0.006
            guideSkewAngleDeg = ov.skewAngleDeg ?? autoDeskewAngleDeg
            hasCustomBoxL = true
            hasCustomBoxR = true
            isDirectGuideMaskActive = true
        } else {
            baseAnchorBoxL = InteractivePromptBox(
                normMinX: Double(baseCtx.leftBox.x0) / Double(cardW),
                normMinY: Double(baseCtx.leftBox.y0) / Double(cardH),
                normMaxX: Double(baseCtx.leftBox.x1) / Double(cardW),
                normMaxY: Double(baseCtx.leftBox.y1) / Double(cardH)
            )
            baseAnchorBoxR = InteractivePromptBox(
                normMinX: Double(baseCtx.rightBox.x0) / Double(cardW),
                normMinY: Double(baseCtx.rightBox.y0) / Double(cardH),
                normMaxX: Double(baseCtx.rightBox.x1) / Double(cardW),
                normMaxY: Double(baseCtx.rightBox.y1) / Double(cardH)
            )
            guideTopArchRatio = baseCtx.archParams.topRyRatio
            guideBotRoundRatio = baseCtx.archParams.botRyRatio
            guideInsetRatio = 0.006
            guideSkewAngleDeg = autoDeskewAngleDeg
            hasCustomBoxL = false
            hasCustomBoxR = false
            isDirectGuideMaskActive = true
        }

        initialAnchorBoxL = baseAnchorBoxL
        initialAnchorBoxR = baseAnchorBoxR
        if lockEqualGuideWidth && !(hasCustomBoxL && hasCustomBoxR) {
            equalizeGuideWidthsIfNeeded(rebuild: false)
        }
        effectiveBoxL = baseAnchorBoxL
        effectiveBoxR = baseAnchorBoxR

        windowShiftX = vm.windowShiftX
        autoOptimalShiftX = vm.autoOptimalShiftX
        isSwapped = vm.isSwapped
        isNegativeInverted = vm.isNegativeInverted
        initialWindowShiftX = vm.windowShiftX
        initialIsSwapped = vm.isSwapped
        initialIsNegativeInverted = vm.isNegativeInverted
        if vm.displayMode == .sbs {
            stereoPreviewMode = .sbs
        } else {
            stereoPreviewMode = .anaglyph
        }
        if let img = vm.displayImage {
            renderedStereoImage = img
        }
        nearParallaxPercent = vm.nearParallaxPercent
        farParallaxPercent = vm.farParallaxPercent
        hasWindowViolationRisk = vm.hasWindowViolationRisk
        isDirty = false
        if !isSameImage {
            history.clear()
            appliedGeometry = WorkbenchLegacyPersistenceAdapter.makeGeometryRecipe(
                maskGuideOverride: vm.currentMaskGuideOverride,
                cardDewarpParams: vm.cardDewarpParams,
                autoDeskewAngleDeg: autoDeskewAngleDeg
            )
            appliedDewarpParams = appliedGeometry.dewarpParams
            draftGeometry = nil
            updateUndoRedoFlags()
            initialSnapshot = captureSnapshot()
        }

        updateNavigationMetadata()

        // プレビュー用カードRGB（.dewarp タブ用 rawCardPreviewImage は常に無加工 Stage 0 カード）
        let (rawPrevRGB, rpw, rph) = StereoImageComposer.downsampleForPreview(baseCtx.cardRGB, width: cardW, height: cardH, maxDim: 1400)
        if let rawCG = StereoCardSegmenter.shared.makeCGImage(from: rawPrevRGB, width: rpw, height: rph) {
            rawCardPreviewImage = NSImage(cgImage: rawCG, size: NSSize(width: rpw, height: rph))
        } else {
            rawCardPreviewImage = nil
        }

        if appliedDewarpParams.isActive {
            let (dewRGB, dewW, dewH) = StereoCardDewarper.dewarpRGB(baseCtx.cardRGB, width: cardW, height: cardH, params: appliedDewarpParams)
            let (dPrevRGB, dpw, dph) = StereoImageComposer.downsampleForPreview(dewRGB, width: dewW, height: dewH, maxDim: 1400)
            rawPreviewBaseRGB = dPrevRGB
            previewBaseW = dpw
            previewBaseH = dph
            dewarpedMountContext = StereoCardSegmenter.OriginalCardMountContext(
                cardRGB: dewRGB,
                cardWidth: dewW,
                cardHeight: dewH,
                leftBox: baseCtx.leftBox,
                rightBox: baseCtx.rightBox,
                maskL: baseCtx.maskL,
                maskR: baseCtx.maskR,
                maskWidth: baseCtx.maskWidth,
                maskHeight: baseCtx.maskHeight,
                rawSegMaskL: baseCtx.rawSegMaskL,
                rawSegMaskR: baseCtx.rawSegMaskR,
                rawSegMaskWidth: baseCtx.rawSegMaskWidth,
                rawSegMaskHeight: baseCtx.rawSegMaskHeight,
                skewAngleRad: 0.0,
                autoDeskewAngleRad: baseCtx.autoDeskewAngleRad,
                sampledCardRGB: baseCtx.sampledCardRGB,
                archParams: baseCtx.archParams,
                unmaskedLeftRGB: baseCtx.unmaskedLeftRGB,
                unmaskedRightRGB: baseCtx.unmaskedRightRGB,
                unmaskedAlphaL: baseCtx.unmaskedAlphaL,
                unmaskedAlphaR: baseCtx.unmaskedAlphaR,
                unmaskedWidth: baseCtx.unmaskedWidth,
                unmaskedHeight: baseCtx.unmaskedHeight,
                cardLuma: baseCtx.cardLuma
            )
        } else {
            dewarpedMountContext = nil
            rawPreviewBaseRGB = rawPrevRGB
            previewBaseW = rpw
            previewBaseH = rph
        }
        applyPreviewRotation(rebuild: false)

        // SAM 2.1 キャッシュ取得
        let cache = await Task.detached(priority: .userInitiated) { () -> SAMImageEmbeddingCache? in
            StereoCardSegmenter.shared.prepareInteractiveEmbedding(
                cardRGB: ctx.cardRGB,
                width: ctx.cardWidth,
                height: ctx.cardHeight
            )
        }.value

        isPreparingEmbedding = false
        embeddingCache = cache
        if cache != nil {
            cacheStatusText = "SAM 2.1 Ready"
        } else {
            cacheStatusText = "SAM 2.1 Off"
        }

        // embedding 準備中に ViewModel 側の自動アライメントやウィンドウ値が確定した場合に備えて最新値を同期
        if abs(windowShiftX - vm.windowShiftX) > 1e-4 || abs(autoOptimalShiftX - vm.autoOptimalShiftX) > 1e-4 {
            windowShiftX = vm.windowShiftX
            autoOptimalShiftX = vm.autoOptimalShiftX
            initialWindowShiftX = vm.windowShiftX
        }

        let targetW = cache?.validW ?? max(64, ctx.maskWidth)
        let targetH = cache?.validH ?? max(32, ctx.maskHeight)
        maskW = targetW
        maskH = targetH

        if isDirectGuideMaskActive {
            applyDirectGuideMask(recordUndo: false, syncToViewModel: false)
        } else {
            let initial = StereoCardSegmenter.makeInitialInteractiveMasks(
                from: ctx,
                targetW: targetW,
                targetH: targetH
            )
            currentMaskL = initial.maskL
            currentProbL = initial.probL
            currentMaskR = initial.maskR
            currentProbR = initial.probR
            rebuildCardPreview()
        }

        updateStereoPreview()
        isDirty = false
    }

    private func updateNavigationMetadata() {
        let items = vm.browserStore.allFlattenedItems()
        totalItemCount = items.count
        if let currentURL = vm.leftURL {
            currentFileName = currentURL.lastPathComponent
            if let idx = items.firstIndex(where: { $0.leftURL == currentURL }) {
                currentItemIndex = idx
                currentLoadedItem = items[idx]
            }
        }
    }

    // MARK: - Navigation: Prev / Next / Save & Next

    func cancelAndDiscardChanges() {
        isDirty = false
        if let initSnap = initialSnapshot {
            applySnapshot(initSnap)
            syncMaskToViewModel()
        }
        windowShiftX = initialWindowShiftX
        isSwapped = initialIsSwapped
        isNegativeInverted = initialIsNegativeInverted
        vm.windowShiftX = initialWindowShiftX
        vm.isSwapped = initialIsSwapped
        vm.isNegativeInverted = initialIsNegativeInverted
        vm.cardDewarpParams = initialSnapshot?.cardDewarpParams ?? CardDewarpParams()
        vm.applyManualWindowShift()
    }

    func navigatePrevious() {
        guard !isPreparingEmbedding else { return }
        cancelPendingTasksForNavigation()
        if isDirty {
            saveCurrentChangesToQueue(applyToMainVM: false)
        }
        let items = vm.browserStore.allFlattenedItems()
        guard !items.isEmpty else { return }
        let nextIdx = (currentItemIndex > 0) ? currentItemIndex - 1 : items.count - 1
        loadItemAtIndex(nextIdx, items: items)
    }

    func navigateNext() {
        guard !isPreparingEmbedding else { return }
        cancelPendingTasksForNavigation()
        if isDirty {
            saveCurrentChangesToQueue(applyToMainVM: false)
        }
        let items = vm.browserStore.allFlattenedItems()
        guard !items.isEmpty else { return }
        let nextIdx = (currentItemIndex + 1 < items.count) ? currentItemIndex + 1 : 0
        loadItemAtIndex(nextIdx, items: items)
    }

    func saveAndNext() {
        guard !isPreparingEmbedding else { return }
        cancelPendingTasksForNavigation()
        saveCurrentChangesToQueue(applyToMainVM: false)
        let items = vm.browserStore.allFlattenedItems()
        guard !items.isEmpty else { return }
        let nextIdx = (currentItemIndex + 1 < items.count) ? currentItemIndex + 1 : 0
        loadItemAtIndex(nextIdx, items: items)
    }

    func saveCurrentChangesToQueue(applyToMainVM: Bool = true) {
        guard let ctx = effectiveMountContext(), let url = loadedImageURL else { return }
        let overrides = currentDirectOverrides()
        let baseSet = vm.snapshotCurrentItemSettings()

        // 1. メインウィンドウ側の ViewModel にパラメータを即時同期（別画像へ移動する直前は上書き不要）
        if applyToMainVM {
            vm.windowShiftX = windowShiftX
            vm.isSwapped = isSwapped
            vm.isNegativeInverted = isNegativeInverted
        }

        // 2. メモリ上の folderSettingsMap とディスク上の ViewStereo_Settings.json を即時更新
        let rootFolder = vm.currentFolderRootURL()
        let relKey = rootFolder.flatMap { WorkspaceFolderSettingsStore.relativeKey(for: url, in: $0) }
        var persistedDewarp = normalizedDewarpParamsForPersistence()
        var effectiveMaskOverride = vm.currentMaskGuideOverride
        if let ovBoxes = overrides.boxes {
            let legacy = WorkbenchLegacyPersistenceAdapter.toLegacyPersistence(
                geometry: appliedGeometry,
                boxL: ovBoxes.left,
                boxR: ovBoxes.right,
                topArchRatio: overrides.arch?.topRyRatio ?? 0.0,
                botRoundRatio: overrides.arch?.botRyRatio ?? 0.0,
                insetRatio: guideInsetRatio
            )
            effectiveMaskOverride = legacy.maskGuideOverride
            persistedDewarp = legacy.cardDewarpParams
        }
        if let root = rootFolder, let relKey = relKey {
            var itemSettings = vm.folderSettingsMap[relKey] ?? baseSet
            itemSettings.updatedAt = Date()
            itemSettings.windowShiftX = windowShiftX
            itemSettings.isSwapped = isSwapped
            itemSettings.isNegativeInverted = isNegativeInverted
            if let ov = effectiveMaskOverride {
                itemSettings.maskGuideOverride = ov
            }
            itemSettings.cardDewarpParams = persistedDewarp
            vm.folderSettingsMap[relKey] = itemSettings
            vm.browserStore.adjustedItemKeys.insert(relKey)
            vm.saveWorkspaceFolderItem(relKey: relKey, in: root, silent: true)
            StereoPreviewCache.invalidate(folderURL: root, relKey: relKey)
            print(String(
                format: "[DewarpPersist] save(relKey=%@, isDirty=%@, thetaMax=%.1f, topArch=%.4f, botArch=%.4f)",
                relKey,
                isDirty ? "true" : "false",
                persistedDewarp?.effectiveThetaMaxDeg ?? 0.0,
                persistedDewarp?.topArch ?? 0.0,
                persistedDewarp?.bottomArch ?? 0.0
            ))
        }

        let recipeSig = StereoPreviewCache.makeRecipeSignature(
            cardModeRaw: vm.stereoCardMode.rawValue,
            useCoreML: vm.useCoreMLCardSegmentation,
            colorModeRaw: vm.autoColorMode.rawValue,
            colorEngineRaw: vm.effectiveAutoColorEngine.rawValue,
            colorStrength: vm.autoColorStrength,
            keepAR: vm.keepOriginalAspectRatio,
            useMask: vm.usePersonMotionMask,
            useSaliency: vm.useAttentionSaliency,
            removeNoise: vm.effectiveRemoveUnilateralNoise,
            reconstructionKey: vm.stereoReconstructionMode.storageKey,
            maskGuideOverride: effectiveMaskOverride,
            cardDewarpParams: persistedDewarp,
            baselineScale: vm.stereoBaselineScale
        )

        // 3. 現在アクティブな画像であれば、フル解像度マスクとアライメント・アナグリフをメインウィンドウに即時適用
        if applyToMainVM {
            let curMaskL = self.currentMaskL
            let curProbL = self.currentProbL
            let curMaskR = self.currentMaskR
            let curProbR = self.currentProbR
            let curMaskW = self.maskW
            let curMaskH = self.maskH
            let curPoints = self.points
            let curShiftX = self.windowShiftX
            let curSwapped = self.isSwapped

            let curSkewDeg = self.guideSkewAngleDeg

            Task { @MainActor in
                _ = await self.vm.applyInteractiveMaskCorrection(
                    maskL: curMaskL,
                    softProbL: curProbL,
                    maskR: curMaskR,
                    softProbR: curProbR,
                    maskW: curMaskW,
                    maskH: curMaskH,
                    points: curPoints,
                    exportTrainingData: false,
                    overrideArchParams: overrides.arch,
                    overrideBoxes: overrides.boxes,
                    overrideInsetRatio: guideInsetRatio,
                    overrideSkewAngleDeg: curSkewDeg,
                    sourceMountContext: ctx,
                    explicitWindowShiftX: curShiftX,
                    explicitIsSwapped: curSwapped
                )
            }
        }

        // 4. 直列保存キュー（3クラス教師データ書き出し＋最新プレビューキャッシュ生成を非同期直列実行）
        let job = StereoWorkbenchSaveQueue.SaveJob(
            id: UUID(),
            itemURL: url,
            sourceFileName: url.lastPathComponent,
            mountContext: ctx,
            maskL: currentMaskL,
            softProbL: currentProbL,
            maskR: currentMaskR,
            softProbR: currentProbR,
            maskW: maskW,
            maskH: maskH,
            points: points,
            overrideArchParams: overrides.arch,
            overrideBoxes: overrides.boxes,
            overrideInsetRatio: guideInsetRatio,
            windowShiftX: windowShiftX,
            isSwapped: isSwapped,
            exportTrainingData: vm.autoExportTrainingDatasetOnMaskApply,
            trainingDatasetDirectoryPath: vm.trainingDatasetDirectoryPath,
            rootFolderURL: rootFolder,
            relKey: relKey,
            recipeSignature: recipeSig,
            useMask: vm.usePersonMotionMask,
            useSaliency: vm.useAttentionSaliency,
            keepAR: vm.keepOriginalAspectRatio,
            colorMode: vm.autoColorMode,
            colorEngine: vm.effectiveAutoColorEngine,
            colorStrength: vm.autoColorStrength,
            baselineScale: vm.stereoBaselineScale,
            removeNoise: vm.effectiveRemoveUnilateralNoise,
            isSingleEyeDepth: vm.stereoReconstructionMode.isSingleEyeDepth,
            renderer: vm.metalRenderer,
            baseSettings: baseSet
        )

        saveQueue.enqueue(job: job)
        isDirty = false
        statusBanner = (String(format: String(localized: "Saved & synced for %@"), url.lastPathComponent), false)
    }

    private var itemLoadWaitTask: Task<Void, Never>? = nil

    private func cancelPendingTasksForNavigation() {
        itemLoadWaitTask?.cancel()
        itemLoadWaitTask = nil
        autoSaveWindowTask?.cancel()
        autoSaveWindowTask = nil
        syncMaskTask?.cancel()
        syncMaskTask = nil
        inferenceTask?.cancel()
        inferenceTask = nil
        stereoRenderTask?.cancel()
        stereoRenderTask = nil
        isInferring = false
    }

    private func resetWorkbenchStateForNavigation() {
        cancelPendingTasksForNavigation()
        isResettingState = true
        defer { isResettingState = false }

        isLoadingCard = true
        isDirty = false
        loadedImageURL = nil
        currentLoadedItem = nil
        statusBanner = nil
        lastElapsedMs = nil
        cacheStatusText = ""

        renderedCardImage = nil
        rawCardPreviewImage = nil
        renderedStereoImage = nil
        rawMountContext = nil
        dewarpedMountContext = nil
        appliedGeometry = .autoFlat(autoDeskewAngleDeg: 0.0)
        draftGeometry = nil
        appliedDewarpParams = CardDewarpParams()
        isApplyingDewarp = false
        rawPreviewBaseRGB = []
        previewBaseRGB = []
        previewBaseW = 0
        previewBaseH = 0
        embeddingCache = nil

        points = []
        currentMaskL = []
        currentProbL = []
        currentMaskR = []
        currentProbR = []

        baseAnchorBoxL = InteractivePromptBox(normMinX: 0.04, normMinY: 0.08, normMaxX: 0.48, normMaxY: 0.92)
        baseAnchorBoxR = InteractivePromptBox(normMinX: 0.52, normMinY: 0.08, normMaxX: 0.96, normMaxY: 0.92)
        effectiveBoxL = nil
        effectiveBoxR = nil
        hasCustomBoxL = false
        hasCustomBoxR = false
        guideTopArchRatio = 0.0
        guideBotRoundRatio = 0.0
        guideInsetRatio = 0.006
        guideSkewAngleDeg = 0.0
        autoDeskewAngleDeg = 0.0
        isDirectGuideMaskActive = true

        windowShiftX = 0.0
        autoOptimalShiftX = 0.0
        isSwapped = false
        isNegativeInverted = false
        // NOTE: vm.cardDewarpParams のリセット・復元は loadSingleSBSImage / loadSeparateImages 側で
        // 前アイテムの captureActiveItemSettingsToFolderMap 完了後に単一責任で行う（二重上書き防止）
        initialWindowShiftX = 0.0
        initialIsSwapped = false
        nearParallaxPercent = 0.0
        farParallaxPercent = 0.0
        hasWindowViolationRisk = false

        hoveredGuide = nil
        draggingGuide = nil
        draggingGuideIndependent = false
        pendingDragSnapshot = nil

        history.clear()
        updateUndoRedoFlags()
        initialSnapshot = nil
    }

    private func loadItemAtIndex(_ idx: Int, items: [StereoBatchItem]) {
        guard idx >= 0 && idx < items.count else { return }
        let item = items[idx]
        let targetURL = item.leftURL

        // 1. ワークベンチ表示・状態を完全にリセット
        resetWorkbenchStateForNavigation()

        // 2. 遷移先メタデータを設定してファイル読み込みを開始
        navigationTargetURL = targetURL
        currentItemIndex = idx
        currentLoadedItem = item
        currentFileName = targetURL.lastPathComponent
        totalItemCount = items.count

        vm.openBrowserItem(item)

        // 3. 対象ファイルの読み込み完了を単一トリガーで待機し、1回だけ再構築
        itemLoadWaitTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.navigationTargetURL == targetURL {
                    self.navigationTargetURL = nil
                }
            }
            for _ in 0..<600 {
                if Task.isCancelled { return }
                if self.vm.leftURL == targetURL && !self.vm.isProcessing {
                    break
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if Task.isCancelled { return }
            self.navigationTargetURL = nil
            await self.loadCurrentVMState()
        }
    }

    // MARK: - Direct Guide Mask & Arch Generation

    private var syncMaskTask: Task<Void, Never>? = nil

    func syncMaskToViewModel() {
        guard let url = vm.leftURL else { return }
        let overrides = currentDirectOverrides()

        // 1. メモリ上の folderSettingsMap を更新
        if let root = vm.currentFolderRootURL(),
           let relKey = WorkspaceFolderSettingsStore.relativeKey(for: url, in: root) {
            var itemSettings = vm.folderSettingsMap[relKey] ?? vm.snapshotCurrentItemSettings()
            itemSettings.updatedAt = Date()
            itemSettings.windowShiftX = windowShiftX
            itemSettings.isSwapped = isSwapped
            itemSettings.isNegativeInverted = isNegativeInverted
            if let ovBoxes = overrides.boxes {
                itemSettings.maskGuideOverride = FolderMaskGuideOverride(
                    boxL: ovBoxes.left,
                    boxR: ovBoxes.right,
                    topArchRatio: overrides.arch?.topRyRatio ?? 0.0,
                    botRoundRatio: overrides.arch?.botRyRatio ?? 0.0,
                    insetRatio: guideInsetRatio,
                    skewAngleDeg: abs(guideSkewAngleDeg - autoDeskewAngleDeg) >= 0.01 ? guideSkewAngleDeg : nil
                )
            }
            itemSettings.cardDewarpParams = normalizedDewarpParamsForPersistence()
            vm.folderSettingsMap[relKey] = itemSettings
            vm.browserStore.adjustedItemKeys.insert(relKey)
        }

        // 2. vm に対してフル解像度マスクとアライメント・アナグリフを即時適用
        syncMaskTask?.cancel()
        let curMaskL = self.currentMaskL
        let curProbL = self.currentProbL
        let curMaskR = self.currentMaskR
        let curProbR = self.currentProbR
        let curMaskW = self.maskW
        let curMaskH = self.maskH
        let curPoints = self.points
        let curShiftX = self.windowShiftX
        let curSwapped = self.isSwapped
        let curSkewDeg = self.guideSkewAngleDeg
        let effCtx = effectiveMountContext()

        syncMaskTask = Task { @MainActor in
            _ = await self.vm.applyInteractiveMaskCorrection(
                maskL: curMaskL,
                softProbL: curProbL,
                maskR: curMaskR,
                softProbR: curProbR,
                maskW: curMaskW,
                maskH: curMaskH,
                points: curPoints,
                exportTrainingData: false,
                overrideArchParams: overrides.arch,
                overrideBoxes: overrides.boxes,
                overrideInsetRatio: guideInsetRatio,
                overrideSkewAngleDeg: curSkewDeg,
                sourceMountContext: effCtx,
                explicitWindowShiftX: curShiftX,
                explicitIsSwapped: curSwapped
            )
        }
    }

    func equalizeGuideWidthsIfNeeded(rebuild: Bool = true) {
        let wL = baseAnchorBoxL.normMaxX - baseAnchorBoxL.normMinX
        let wR = baseAnchorBoxR.normMaxX - baseAnchorBoxR.normMinX
        guard abs(wL - wR) > 0.002 else { return }
        let targetW = min(
            max(wL, wR),
            min(baseAnchorBoxL.normMaxX, 1.0 - baseAnchorBoxR.normMinX)
        )
        baseAnchorBoxL.normMinX = max(0.0, baseAnchorBoxL.normMaxX - targetW)
        baseAnchorBoxR.normMaxX = min(1.0, baseAnchorBoxR.normMinX + targetW)
        effectiveBoxL = baseAnchorBoxL
        effectiveBoxR = baseAnchorBoxR
        if rebuild {
            applyDirectGuideMask(recordUndo: true, syncToViewModel: true)
        }
    }

    func applyDirectGuideMask(recordUndo: Bool = true, syncToViewModel: Bool = false) {
        if recordUndo {
            pushCurrentSnapshot()
        }
        guard maskW > 0, maskH > 0 else { return }
        let arch = StereoCardSegmenter.makeGuideArchParams(
            topRyRatio: guideTopArchRatio,
            botRyRatio: guideBotRoundRatio
        )
        let direct = StereoCardSegmenter.buildGuideDirectMasks(
            boxL: baseAnchorBoxL,
            boxR: baseAnchorBoxR,
            archParams: arch,
            maskW: maskW,
            maskH: maskH,
            insetRatio: guideInsetRatio
        )
        currentMaskL = direct.maskL
        currentProbL = direct.probL
        currentMaskR = direct.maskR
        currentProbR = direct.probR
        effectiveBoxL = baseAnchorBoxL
        effectiveBoxR = baseAnchorBoxR
        hasCustomBoxL = true
        hasCustomBoxR = true
        isDirectGuideMaskActive = true
        isDirty = true
        rebuildCardPreview()
        if syncToViewModel {
            syncMaskToViewModel()
        }
    }

    /// ガイド調整・アーチスライダー等の操作完了時に ViewModel へのフル解像度同期をトリガー
    func commitGuideMaskChange() {
        applyDirectGuideMask(recordUndo: false, syncToViewModel: true)
    }

    /// rawPreviewBaseRGB に対して自動補正角との差分回転を適用してプレビュー画像を更新
    /// - Note: Dewarp 有効時は二重回転を遮断するため deltaDeg = 0 固定
    func applyPreviewRotation(rebuild: Bool = true) {
        let w = previewBaseW
        let h = previewBaseH
        guard w > 0, h > 0, rawPreviewBaseRGB.count >= w * h * 3 else { return }
        let deltaDeg = appliedDewarpParams.isActive ? 0.0 : (guideSkewAngleDeg - autoDeskewAngleDeg)
        if abs(deltaDeg) < 0.01 {
            previewBaseRGB = rawPreviewBaseRGB
        } else {
            let rad = deltaDeg * .pi / 180.0
            previewBaseRGB = StereoCardSegmenter.shared.cropRotatedRGB(
                rawPreviewBaseRGB,
                srcW: w,
                srcH: h,
                centerX: Double(w) * 0.5,
                centerY: Double(h) * 0.5,
                width: w,
                height: h,
                angleRad: rad
            )
        }
        if rebuild {
            rebuildCardPreview()
        }
    }

    // MARK: - Stage 1 Edit Session & Unidirectional Pipeline

    /// Stage 1（カード幾何・湾曲補正）の編集セッションを開始する。
    func beginStage1Edit() {
        draftGeometry = appliedGeometry.mode
    }

    /// Stage 1 編集中のドラフト幾何を更新する（下流の Stage 2/3 は一切変更しない）。
    func updateDraftGeometry(_ mode: CardGeometryMode) {
        draftGeometry = mode
    }

    /// Stage 1 の編集をキャンセルし、ドラフトを破棄して下流を無傷のまま復帰する。
    func cancelStage1Edit() {
        draftGeometry = nil
        vm.cardDewarpParams = appliedGeometry.dewarpParams
    }

    /// Stage 1 のドラフトを確定し、1手前をアトミックな Undo 履歴に積んだ上で下流へ単方向伝播する。
    func commitStage1Edit(actionName: String = "幾何・湾曲適用") async {
        guard let draft = draftGeometry else { return }
        pushCurrentSnapshot(actionName: actionName)
        let normalized = draft.normalized(fallbackSkewDeg: autoDeskewAngleDeg)
        draftGeometry = nil
        await applyStage1Geometry(normalized)
    }

    /// Stage 1 を明示的に `.flat(skewAngleDeg: autoDeskewAngleDeg)` へリセットし、1手前を Undo 履歴に積んだ上で下流を再構築する。
    func resetStage1Geometry(actionName: String = "幾何リセット") async {
        pushCurrentSnapshot(actionName: actionName)
        draftGeometry = nil
        await applyStage1Geometry(.flat(skewAngleDeg: autoDeskewAngleDeg))
    }

    /// 既存 UI 互換エントリポイント：現在の `vm.cardDewarpParams` を Stage 1 幾何として単方向適用する。
    func applyDewarpAndRealign() async {
        let targetMode: CardGeometryMode = vm.cardDewarpParams.isActive
            ? .dewarped(vm.cardDewarpParams)
            : .flat(skewAngleDeg: autoDeskewAngleDeg)
        draftGeometry = nil
        await applyStage1Geometry(targetMode)
    }

    /// Stage 1 幾何を確定し、Stage 1 → Stage 2 → Stage 3 の単方向パイプラインを実行する。
    /// - Parameters:
    ///   - targetMode: 適用する Stage 1 幾何モード（`.flat` or `.dewarped`）
    ///   - restoreCrop: Undo/Redo 復元時に下流 Stage 2 レシピをそのまま復元する場合に指定
    ///   - restoreWindow: Undo/Redo 復元時に下流 Stage 3 レシピをそのまま復元する場合に指定
    private func applyStage1Geometry(
        _ targetMode: CardGeometryMode,
        restoreCrop: PrintCropRecipe? = nil,
        restoreWindow: StereoWindowRecipe? = nil
    ) async {
        let normalizedMode = targetMode.normalized(fallbackSkewDeg: autoDeskewAngleDeg)
        let targetRecipe = CardGeometryRecipe(
            mode: normalizedMode,
            autoDeskewAngleDeg: autoDeskewAngleDeg
        )
        let wasDewarped = appliedGeometry.isDewarped

        // MountContext が未ロード（テスト環境等）でも状態遷移の整合性を保つ
        guard let baseCtx = rawMountContext ?? vm.currentMountContext else {
            isResettingState = true
            draftGeometry = nil
            appliedGeometry = targetRecipe
            appliedDewarpParams = targetRecipe.dewarpParams
            vm.cardDewarpParams = targetRecipe.dewarpParams
            guideSkewAngleDeg = targetRecipe.skewAngleDeg
            if let crop = restoreCrop {
                applyCropRecipe(crop)
            } else if wasDewarped, case .flat = targetRecipe.mode {
                baseAnchorBoxL = initialAnchorBoxL
                baseAnchorBoxR = initialAnchorBoxR
                effectiveBoxL = initialAnchorBoxL
                effectiveBoxR = initialAnchorBoxR
                guideBotRoundRatio = 0.0
            }
            if let win = restoreWindow {
                applyWindowRecipe(win)
            }
            isResettingState = false
            isDirty = true
            return
        }

        guard !isApplyingDewarp else { return }
        isApplyingDewarp = true
        defer {
            isApplyingDewarp = false
            draftGeometry = nil
        }

        let targetDewarp = targetRecipe.dewarpParams
        var restoredGuideOverride: FolderMaskGuideOverride? = nil
        var execBaseCtx = baseCtx

        if case .flat(let targetSkewDeg) = targetRecipe.mode {
            // .dewarped → .flat リセット時（restoreCrop == nil）は、Dewarp 後座標系の枠を流用せず
            // Stage 0 の基準枠（initialAnchorBoxL/R）へ必ず復帰させる
            let boxL = restoreCrop?.baseAnchorBoxL ?? (wasDewarped ? initialAnchorBoxL : baseAnchorBoxL)
            let boxR = restoreCrop?.baseAnchorBoxR ?? (wasDewarped ? initialAnchorBoxR : baseAnchorBoxR)
            let topArch = restoreCrop?.topArchRatio ?? guideTopArchRatio
            let botRound = restoreCrop?.botRoundRatio ?? 0.0
            let inset = restoreCrop?.insetRatio ?? guideInsetRatio

            isResettingState = true
            if let crop = restoreCrop {
                applyCropRecipe(crop)
            } else if wasDewarped {
                baseAnchorBoxL = boxL
                baseAnchorBoxR = boxR
                effectiveBoxL = boxL
                effectiveBoxR = boxR
                guideBotRoundRatio = 0.0
            }
            guideSkewAngleDeg = targetSkewDeg
            isResettingState = false

            restoredGuideOverride = WorkbenchLegacyPersistenceAdapter.toLegacyPersistence(
                geometry: targetRecipe,
                boxL: boxL,
                boxR: boxR,
                topArchRatio: topArch,
                botRoundRatio: botRound,
                insetRatio: inset
            ).maskGuideOverride

            let deltaDeg = targetSkewDeg - autoDeskewAngleDeg
            if abs(deltaDeg) >= 0.01 {
                let rad = deltaDeg * .pi / 180.0
                let rotatedRGB = StereoCardSegmenter.shared.cropRotatedRGB(
                    baseCtx.cardRGB,
                    srcW: baseCtx.cardWidth,
                    srcH: baseCtx.cardHeight,
                    centerX: Double(baseCtx.cardWidth) * 0.5,
                    centerY: Double(baseCtx.cardHeight) * 0.5,
                    width: baseCtx.cardWidth,
                    height: baseCtx.cardHeight,
                    angleRad: rad
                )
                execBaseCtx = StereoCardSegmenter.OriginalCardMountContext(
                    cardRGB: rotatedRGB,
                    cardWidth: baseCtx.cardWidth,
                    cardHeight: baseCtx.cardHeight,
                    leftBox: baseCtx.leftBox,
                    rightBox: baseCtx.rightBox,
                    maskL: baseCtx.maskL,
                    maskR: baseCtx.maskR,
                    maskWidth: baseCtx.maskWidth,
                    maskHeight: baseCtx.maskHeight,
                    rawSegMaskL: baseCtx.rawSegMaskL,
                    rawSegMaskR: baseCtx.rawSegMaskR,
                    rawSegMaskWidth: baseCtx.rawSegMaskWidth,
                    rawSegMaskHeight: baseCtx.rawSegMaskHeight,
                    skewAngleRad: 0.0,
                    autoDeskewAngleRad: baseCtx.autoDeskewAngleRad,
                    sampledCardRGB: baseCtx.sampledCardRGB,
                    archParams: baseCtx.archParams,
                    unmaskedLeftRGB: baseCtx.unmaskedLeftRGB,
                    unmaskedRightRGB: baseCtx.unmaskedRightRGB,
                    unmaskedAlphaL: baseCtx.unmaskedAlphaL,
                    unmaskedAlphaR: baseCtx.unmaskedAlphaR,
                    unmaskedWidth: baseCtx.unmaskedWidth,
                    unmaskedHeight: baseCtx.unmaskedHeight,
                    cardLuma: baseCtx.cardLuma
                )
            }
        }

        let preferredArch: StereoCardSegmenter.ArchShapeParams? = targetDewarp.isActive
            ? StereoCardSegmenter.makeGuideArchParams(topRyRatio: restoreCrop?.topArchRatio ?? guideTopArchRatio, botRyRatio: 0.0)
            : nil
        guard let outcome = await vm.applyDewarpAndRealign(
            baseContext: execBaseCtx,
            dewarpParams: targetDewarp,
            maskGuideOverride: restoredGuideOverride,
            preferredArchParams: preferredArch,
            preferredInsetRatio: restoreCrop?.insetRatio ?? guideInsetRatio,
            preserveExistingWindowShift: restoreWindow != nil
        ) else {
            statusBanner = ("平面化の適用・再整準に失敗しました", true)
            return
        }

        let activeNorm = targetDewarp.normalizedForPersistence ?? CardDewarpParams()
        appliedGeometry = targetRecipe
        appliedDewarpParams = activeNorm
        dewarpedMountContext = activeNorm.isActive ? outcome.dewarpedContext : nil

        // ガイド調整 (G) 座標系を Stage 1 確定後のカードへ完全同期
        let guideCtx = activeNorm.isActive ? outcome.dewarpedContext : baseCtx
        let gw = max(1, guideCtx.cardWidth)
        let gh = max(1, guideCtx.cardHeight)
        let (prevRGB, pw, ph) = StereoImageComposer.downsampleForPreview(guideCtx.cardRGB, width: gw, height: gh, maxDim: 1400)
        rawPreviewBaseRGB = prevRGB
        previewBaseW = pw
        previewBaseH = ph

        if activeNorm.isActive {
            let boxSrc = outcome.dewarpedContext
            let bw = Double(max(1, boxSrc.cardWidth))
            let bh = Double(max(1, boxSrc.cardHeight))
            isResettingState = true
            if let crop = restoreCrop {
                applyCropRecipe(crop)
            } else {
                baseAnchorBoxL = InteractivePromptBox(
                    normMinX: Double(boxSrc.leftBox.x0) / bw,
                    normMinY: Double(boxSrc.leftBox.y0) / bh,
                    normMaxX: Double(boxSrc.leftBox.x1) / bw,
                    normMaxY: Double(boxSrc.leftBox.y1) / bh
                )
                baseAnchorBoxR = InteractivePromptBox(
                    normMinX: Double(boxSrc.rightBox.x0) / bw,
                    normMinY: Double(boxSrc.rightBox.y0) / bh,
                    normMaxX: Double(boxSrc.rightBox.x1) / bw,
                    normMaxY: Double(boxSrc.rightBox.y1) / bh
                )
                effectiveBoxL = baseAnchorBoxL
                effectiveBoxR = baseAnchorBoxR
                guideTopArchRatio = boxSrc.archParams.topRyRatio
                guideBotRoundRatio = 0.0
            }
            guideSkewAngleDeg = 0.0
            isResettingState = false
            var previewParams = activeNorm
            previewParams.previewFlattened = true
            vm.cardDewarpParams = previewParams
        } else {
            vm.cardDewarpParams = CardDewarpParams()
        }

        maskW = outcome.dewarpedMaskW
        maskH = outcome.dewarpedMaskH
        currentMaskL = outcome.dewarpedMaskL
        currentProbL = outcome.dewarpedProbL
        currentMaskR = outcome.dewarpedMaskR
        currentProbR = outcome.dewarpedProbR
        applyPreviewRotation(rebuild: true)

        // Stage 3: ステレオウィンドウ・視差コンフォートを単一ソース（vm の最新値）で即時同期
        if let win = restoreWindow {
            applyWindowRecipe(win)
            vm.windowShiftX = win.windowShiftX
            vm.isSwapped = win.isSwapped
            vm.isNegativeInverted = win.isNegativeInverted
        } else {
            windowShiftX = vm.windowShiftX
        }
        autoOptimalShiftX = vm.autoOptimalShiftX
        updateStereoPreview()
        if let img = vm.displayImage {
            renderedStereoImage = img
        }
        nearParallaxPercent = vm.nearParallaxPercent
        farParallaxPercent = vm.farParallaxPercent
        hasWindowViolationRisk = vm.hasWindowViolationRisk
        isDirty = true

        if activeNorm.isActive {
            statusBanner = (
                String(format: "平面化適用完了: %dx%d / RMSE %.2fpx / 視差 %+.1f%%〜%+.1f%%", outcome.outWidth, outcome.outHeight, outcome.verticalRMSE, nearParallaxPercent, farParallaxPercent),
                false
            )
        } else {
            statusBanner = (
                String(format: "平面化リセット完了: %dx%d / RMSE %.2fpx / 視差 %+.1f%%〜%+.1f%%", outcome.outWidth, outcome.outHeight, outcome.verticalRMSE, nearParallaxPercent, farParallaxPercent),
                false
            )
        }
    }

    private func applyCropRecipe(_ crop: PrintCropRecipe) {
        points = crop.points
        baseAnchorBoxL = crop.baseAnchorBoxL
        baseAnchorBoxR = crop.baseAnchorBoxR
        effectiveBoxL = crop.effectiveBoxL
        effectiveBoxR = crop.effectiveBoxR
        hasCustomBoxL = crop.hasCustomBoxL
        hasCustomBoxR = crop.hasCustomBoxR
        guideTopArchRatio = crop.topArchRatio
        guideBotRoundRatio = crop.botRoundRatio
        guideInsetRatio = crop.insetRatio
        isDirectGuideMaskActive = crop.isDirectGuideMaskActive
    }

    private func applyWindowRecipe(_ win: StereoWindowRecipe) {
        windowShiftX = win.windowShiftX
        isSwapped = win.isSwapped
        isNegativeInverted = win.isNegativeInverted
    }

    /// 保存用に正規化した cardDewarpParams（isIdentity 時は nil、非 identity 時は previewFlattened = false）
    private func normalizedDewarpParamsForPersistence() -> CardDewarpParams? {
        appliedGeometry.dewarpParams.normalizedForPersistence
    }

    /// ユーザーの傾き補正角度（または Dewarp 後座標系）を反映した実効 MountContext を返す
    /// - Note: Dewarp 有効時は二重回転を遮断するため deltaDeg = 0 固定で dewarpedMountContext を返す
    func effectiveMountContext() -> StereoCardSegmenter.OriginalCardMountContext? {
        if appliedDewarpParams.isActive, let dewCtx = dewarpedMountContext {
            return dewCtx
        }
        guard let base = rawMountContext ?? vm.currentMountContext else { return nil }
        let deltaDeg = vm.cardDewarpParams.isActive ? 0.0 : (guideSkewAngleDeg - autoDeskewAngleDeg)
        guard abs(deltaDeg) >= 0.01 else { return base }
        let rad = deltaDeg * .pi / 180.0
        let rotatedCardRGB = StereoCardSegmenter.shared.cropRotatedRGB(
            base.cardRGB,
            srcW: base.cardWidth,
            srcH: base.cardHeight,
            centerX: Double(base.cardWidth) * 0.5,
            centerY: Double(base.cardHeight) * 0.5,
            width: base.cardWidth,
            height: base.cardHeight,
            angleRad: rad
        )
        return StereoCardSegmenter.OriginalCardMountContext(
            cardRGB: rotatedCardRGB,
            cardWidth: base.cardWidth,
            cardHeight: base.cardHeight,
            leftBox: base.leftBox,
            rightBox: base.rightBox,
            maskL: base.maskL,
            maskR: base.maskR,
            maskWidth: base.maskWidth,
            maskHeight: base.maskHeight,
            rawSegMaskL: base.rawSegMaskL,
            rawSegMaskR: base.rawSegMaskR,
            rawSegMaskWidth: base.rawSegMaskWidth,
            rawSegMaskHeight: base.rawSegMaskHeight,
            skewAngleRad: 0.0,
            autoDeskewAngleRad: base.autoDeskewAngleRad,
            sampledCardRGB: base.sampledCardRGB,
            archParams: base.archParams,
            unmaskedLeftRGB: base.unmaskedLeftRGB,
            unmaskedRightRGB: base.unmaskedRightRGB,
            unmaskedAlphaL: base.unmaskedAlphaL,
            unmaskedAlphaR: base.unmaskedAlphaR,
            unmaskedWidth: base.unmaskedWidth,
            unmaskedHeight: base.unmaskedHeight,
            cardLuma: base.cardLuma
        )
    }

    func toggleDirectGuideMask() {
        pushCurrentSnapshot()
        isDirectGuideMaskActive.toggle()
        isDirty = true
        if isDirectGuideMaskActive {
            applyDirectGuideMask(recordUndo: false, syncToViewModel: false)
        } else {
            rerunBothSidesInference()
        }
    }

    func addPromptPoint(normX: Double, normY: Double, isPositive: Bool, side: CardPrintSide) {
        pushCurrentSnapshot()
        isDirectGuideMaskActive = false
        isDirty = true
        let newPoint = InteractivePromptPoint(
            side: side,
            normX: min(1.0, max(0.0, normX)),
            normY: min(1.0, max(0.0, normY)),
            isPositive: isPositive
        )
        points.append(newPoint)
        rerunInference(for: side, forceIfNoPoints: (side == .left) ? hasCustomBoxL : hasCustomBoxR)
    }

    func removeNearestPoint(normX: Double, normY: Double, threshold: Double = 0.035) {
        var bestIdx: Int? = nil
        var bestDist = Double.infinity
        for (i, pt) in points.enumerated() {
            let d = hypot(pt.normX - normX, pt.normY - normY)
            if d <= threshold && d < bestDist {
                bestDist = d
                bestIdx = i
            }
        }
        if let idx = bestIdx {
            pushCurrentSnapshot()
            isDirectGuideMaskActive = false
            isDirty = true
            let side = points[idx].side
            points.remove(at: idx)
            rerunInference(for: side, forceIfNoPoints: (side == .left) ? hasCustomBoxL : hasCustomBoxR)
        }
    }

    private func resolvedOtherCenter(for side: CardPrintSide) -> (normX: Double, normY: Double)? {
        let otherSide: CardPrintSide = (side == .left) ? .right : .left
        let otherMask = (otherSide == .left) ? currentMaskL : currentMaskR
        if let centroid = StereoCardSegmenter.computeMaskCentroid(mask: otherMask, width: maskW, height: maskH) {
            return centroid
        }
        return (otherSide == .left)
            ? (effectiveBoxL ?? baseAnchorBoxL).centerNorm
            : (effectiveBoxR ?? baseAnchorBoxR).centerNorm
    }

    func rerunInference(for side: CardPrintSide, forceIfNoPoints: Bool) {
        guard let cache = embeddingCache else { return }

        let anchorBox = (side == .left) ? baseAnchorBoxL : baseAnchorBoxR
        let otherCenter = resolvedOtherCenter(for: side)
        let allPoints = points

        inferenceTask?.cancel()
        isInferring = true
        inferenceTask = Task {
            let result = await Task.detached(priority: .userInitiated) {
                StereoCardSegmenter.shared.predictInteractiveMask(
                    cache: cache,
                    side: side,
                    points: allPoints,
                    anchorBox: anchorBox,
                    otherBoxCenter: otherCenter,
                    useBoxAnchor: true
                )
            }.value

            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.isInferring = false
                guard let res = result else { return }
                if side == .left {
                    self.currentMaskL = res.mask
                    self.currentProbL = res.softProb
                    self.effectiveBoxL = res.effectiveBox
                } else {
                    self.currentMaskR = res.mask
                    self.currentProbR = res.softProb
                    self.effectiveBoxR = res.effectiveBox
                }
                self.lastElapsedMs = res.elapsedMs
                self.rebuildCardPreview()
                self.updateStereoPreview()
                self.syncMaskToViewModel()
            }
        }
    }

    var isSAM3Available: Bool {
        StereoCardSAM3Fallback.shared.isAvailable
    }

    /// SAM 3 (`"photo"` プロンプト) で現在のカードを再検出し、左右マスクとガイド枠を更新する
    func runSAM3Redetect() {
        guard !isInferring,
              isSAM3Available,
              let ctx = vm.currentMountContext else { return }

        let targetW = max(1, maskW)
        let targetH = max(1, maskH)
        let cardRGB = ctx.cardRGB
        let cardW = ctx.cardWidth
        let cardH = ctx.cardHeight

        pushCurrentSnapshot()
        isDirectGuideMaskActive = false
        isInferring = true
        statusBanner = (String(localized: "Detecting photo regions with SAM 3..."), false)

        inferenceTask?.cancel()
        inferenceTask = Task {
            let res = await Task.detached(priority: .userInitiated) { () -> StereoCardSAM3Fallback.PairMaskResult? in
                guard cardW > 0, cardH > 0, cardRGB.count >= cardW * cardH * 3 else { return nil }
                var rgba = [UInt8](repeating: 255, count: cardW * cardH * 4)
                for i in 0..<(cardW * cardH) {
                    rgba[i * 4 + 0] = cardRGB[i * 3 + 0]
                    rgba[i * 4 + 1] = cardRGB[i * 3 + 1]
                    rgba[i * 4 + 2] = cardRGB[i * 3 + 2]
                }
                let data = Data(rgba)
                guard let provider = CGDataProvider(data: data as CFData),
                      let cgImage = CGImage(
                        width: cardW,
                        height: cardH,
                        bitsPerComponent: 8,
                        bitsPerPixel: 32,
                        bytesPerRow: cardW * 4,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                        provider: provider,
                        decode: nil,
                        shouldInterpolate: true,
                        intent: .defaultIntent
                      ) else {
                    return nil
                }
                return StereoCardSAM3Fallback.shared.detectStereoPair(cgImage: cgImage)
            }.value

            guard !Task.isCancelled else { return }

            guard let sam3 = res else {
                await MainActor.run {
                    self.isInferring = false
                    self.statusBanner = (String(localized: "SAM 3 could not detect left/right photos"), true)
                }
                return
            }

            // 288x288 の確率マップを現在の maskW x maskH へバイリニア補間
            func resizeMask(srcProb: [Float], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> (mask: [Bool], prob: [Float], box: InteractivePromptBox?) {
                var outProb = [Float](repeating: 0, count: dstW * dstH)
                var outMask = [Bool](repeating: false, count: dstW * dstH)
                var minX = dstW, minY = dstH, maxX = -1, maxY = -1

                for y in 0..<dstH {
                    let sy = (Double(y) + 0.5) * Double(srcH) / Double(dstH) - 0.5
                    let y0 = max(0, min(srcH - 1, Int(floor(sy))))
                    let y1 = max(0, min(srcH - 1, y0 + 1))
                    let fy = Float(max(0.0, min(1.0, sy - Double(y0))))
                    for x in 0..<dstW {
                        let sx = (Double(x) + 0.5) * Double(srcW) / Double(dstW) - 0.5
                        let x0 = max(0, min(srcW - 1, Int(floor(sx))))
                        let x1 = max(0, min(srcW - 1, x0 + 1))
                        let fx = Float(max(0.0, min(1.0, sx - Double(x0))))

                        let p00 = srcProb[y0 * srcW + x0]
                        let p10 = srcProb[y0 * srcW + x1]
                        let p01 = srcProb[y1 * srcW + x0]
                        let p11 = srcProb[y1 * srcW + x1]
                        let p0 = p00 + (p10 - p00) * fx
                        let p1 = p01 + (p11 - p01) * fx
                        let p = p0 + (p1 - p0) * fy

                        let idx = y * dstW + x
                        outProb[idx] = p
                        if p > 0.5 {
                            outMask[idx] = true
                            if x < minX { minX = x }
                            if x > maxX { maxX = x }
                            if y < minY { minY = y }
                            if y > maxY { maxY = y }
                        }
                    }
                }

                let box: InteractivePromptBox?
                if maxX >= minX && maxY >= minY {
                    box = InteractivePromptBox(
                        normMinX: Double(minX) / Double(max(1, dstW)),
                        normMinY: Double(minY) / Double(max(1, dstH)),
                        normMaxX: Double(maxX + 1) / Double(max(1, dstW)),
                        normMaxY: Double(maxY + 1) / Double(max(1, dstH))
                    )
                } else {
                    box = nil
                }
                return (outMask, outProb, box)
            }

            let resL = resizeMask(srcProb: sam3.probL, srcW: sam3.width, srcH: sam3.height, dstW: targetW, dstH: targetH)
            let resR = resizeMask(srcProb: sam3.probR, srcW: sam3.width, srcH: sam3.height, dstW: targetW, dstH: targetH)

            await MainActor.run {
                self.isInferring = false
                self.currentMaskL = resL.mask
                self.currentProbL = resL.prob
                self.currentMaskR = resR.mask
                self.currentProbR = resR.prob
                if let bL = resL.box {
                    self.baseAnchorBoxL = bL
                    self.effectiveBoxL = bL
                    self.hasCustomBoxL = true
                }
                if let bR = resR.box {
                    self.baseAnchorBoxR = bR
                    self.effectiveBoxR = bR
                    self.hasCustomBoxR = true
                }
                self.lastElapsedMs = sam3.elapsedMs
                self.isDirty = true
                self.statusBanner = (String(format: "SAM 3 Re-detect OK (%d ms)", Int(sam3.elapsedMs.rounded())), false)
                self.rebuildCardPreview()
                self.updateStereoPreview()
                self.syncMaskToViewModel()
            }
        }
    }

    func rerunBothSidesInference() {
        guard let cache = embeddingCache else { return }
        let boxL = baseAnchorBoxL
        let boxR = baseAnchorBoxR
        let allPoints = points
        let otherForL = resolvedOtherCenter(for: .left)

        inferenceTask?.cancel()
        isInferring = true
        inferenceTask = Task {
            let pairRes = await Task.detached(priority: .userInitiated) { () -> (InteractiveMaskResult?, InteractiveMaskResult?) in
                let resL = StereoCardSegmenter.shared.predictInteractiveMask(
                    cache: cache,
                    side: .left,
                    points: allPoints,
                    anchorBox: boxL,
                    otherBoxCenter: otherForL,
                    useBoxAnchor: true
                )
                var otherForR: (normX: Double, normY: Double)? = nil
                if let rL = resL, let cL = StereoCardSegmenter.computeMaskCentroid(mask: rL.mask, width: cache.validW, height: cache.validH) {
                    otherForR = cL
                } else {
                    otherForR = boxL.centerNorm
                }
                let resR = StereoCardSegmenter.shared.predictInteractiveMask(
                    cache: cache,
                    side: .right,
                    points: allPoints,
                    anchorBox: boxR,
                    otherBoxCenter: otherForR,
                    useBoxAnchor: true
                )
                return (resL, resR)
            }.value

            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.isInferring = false
                if let l = pairRes.0 {
                    self.currentMaskL = l.mask
                    self.currentProbL = l.softProb
                    self.effectiveBoxL = l.effectiveBox
                }
                if let r = pairRes.1 {
                    self.currentMaskR = r.mask
                    self.currentProbR = r.softProb
                    self.effectiveBoxR = r.effectiveBox
                }
                self.rebuildCardPreview()
                self.updateStereoPreview()
                self.syncMaskToViewModel()
            }
        }
    }

    func currentDirectOverrides() -> (arch: StereoCardSegmenter.ArchShapeParams?, boxes: (left: InteractivePromptBox, right: InteractivePromptBox)?) {
        guard isDirectGuideMaskActive || hasCustomBoxL || hasCustomBoxR else { return (nil, nil) }
        let arch = StereoCardSegmenter.makeGuideArchParams(
            topRyRatio: guideTopArchRatio,
            botRyRatio: guideBotRoundRatio
        )
        return (arch, (left: baseAnchorBoxL, right: baseAnchorBoxR))
    }

    // MARK: - Stereo Window Operations

    private var autoSaveWindowTask: Task<Void, Never>? = nil

    func autoSaveWindowSettings() {
        autoSaveWindowTask?.cancel()
        autoSaveWindowTask = nil
        vm.windowShiftX = windowShiftX
        vm.isSwapped = isSwapped
        vm.isNegativeInverted = isNegativeInverted
        vm.commitManualWindowShiftAndSave()
    }

    func adjustWindowShift(delta: Double) {
        pushCurrentSnapshot()
        windowShiftX = max(-300.0, min(300.0, windowShiftX + delta))
        vm.windowShiftX = windowShiftX
        isDirty = true
        updateStereoPreview()
        autoSaveWindowTask?.cancel()
        autoSaveWindowTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self else { return }
            self.autoSaveWindowSettings()
        }
    }

    func resetWindowShiftToAuto() {
        pushCurrentSnapshot()
        windowShiftX = autoOptimalShiftX
        vm.windowShiftX = windowShiftX
        isDirty = true
        updateStereoPreview()
        autoSaveWindowSettings()
    }

    func toggleSwap() {
        pushCurrentSnapshot()
        isSwapped.toggle()
        vm.isSwapped = isSwapped
        isDirty = true
        updateStereoPreview()
    }

    func toggleNegativeInvert() {
        pushCurrentSnapshot()
        isNegativeInverted.toggle()
        vm.isNegativeInverted = isNegativeInverted
        isDirty = true
        updateStereoPreview()
    }

    // MARK: - Preview Rendering (Card & Stereo)

    private func rebuildCardPreview() {
        let w = previewBaseW
        let h = previewBaseH
        guard w > 0, h > 0, previewBaseRGB.count >= w * h * 3,
              maskW > 0, maskH > 0,
              currentProbL.count >= maskW * maskH,
              currentProbR.count >= maskW * maskH else {
            return
        }

        var outRGB = previewBaseRGB
        let style = previewStyle
        let mw = maskW
        let mh = maskH

        if style == .overlay && draggingGuide != nil {
            if let cgImg = StereoCardSegmenter.shared.makeCGImage(from: outRGB, width: w, height: h) {
                renderedCardImage = NSImage(cgImage: cgImg, size: NSSize(width: w, height: h))
            }
            return
        }

        for y in 0..<h {
            let fy = (Double(y) + 0.5) / Double(h) * Double(mh) - 0.5
            let y0 = max(0, min(mh - 1, Int(floor(fy))))
            let y1 = max(0, min(mh - 1, y0 + 1))
            let ay = Float(max(0.0, min(1.0, fy - Double(y0))))
            let row0 = y0 * mw
            let row1 = y1 * mw
            let dRow = y * w * 3

            for x in 0..<w {
                let fx = (Double(x) + 0.5) / Double(w) * Double(mw) - 0.5
                let x0 = max(0, min(mw - 1, Int(floor(fx))))
                let x1 = max(0, min(mw - 1, x0 + 1))
                let ax = Float(max(0.0, min(1.0, fx - Double(x0))))

                let w00 = (1 - ax) * (1 - ay)
                let w10 = ax * (1 - ay)
                let w01 = (1 - ax) * ay
                let w11 = ax * ay

                let p00 = row0 + x0, p10 = row0 + x1, p01 = row1 + x0, p11 = row1 + x1
                let pL = currentProbL[p00] * w00 + currentProbL[p10] * w10 + currentProbL[p01] * w01 + currentProbL[p11] * w11
                let pR = currentProbR[p00] * w00 + currentProbR[p10] * w10 + currentProbR[p01] * w01 + currentProbR[p11] * w11

                let idx = dRow + x * 3
                let r = Float(outRGB[idx])
                let g = Float(outRGB[idx + 1])
                let b = Float(outRGB[idx + 2])

                switch style {
                case .overlay:
                    let alpha = max(pL, pR)
                    let dim: Float = 0.45 + 0.55 * min(Float(1.0), max(Float(0.0), (alpha - 0.35) / 0.30))
                    outRGB[idx]     = UInt8(min(255, max(0, Int((r * dim).rounded()))))
                    outRGB[idx + 1] = UInt8(min(255, max(0, Int((g * dim).rounded()))))
                    outRGB[idx + 2] = UInt8(min(255, max(0, Int((b * dim).rounded()))))

                case .whiteCutout:
                    let alpha = max(pL, pR)
                    let softA = min(Float(1.0), max(Float(0.0), (alpha - 0.35) / 0.30))
                    outRGB[idx]     = UInt8(min(255, max(0, Int((r * softA + 255.0 * (1.0 - softA)).rounded()))))
                    outRGB[idx + 1] = UInt8(min(255, max(0, Int((g * softA + 255.0 * (1.0 - softA)).rounded()))))
                    outRGB[idx + 2] = UInt8(min(255, max(0, Int((b * softA + 255.0 * (1.0 - softA)).rounded()))))
                }
            }
        }

        if let cgImg = StereoCardSegmenter.shared.makeCGImage(from: outRGB, width: w, height: h) {
            renderedCardImage = NSImage(cgImage: cgImg, size: NSSize(width: w, height: h))
        }
    }

    func updateStereoPreview() {
        vm.windowShiftX = windowShiftX
        vm.isSwapped = isSwapped
        vm.isNegativeInverted = isNegativeInverted
        let targetDisplayMode: StereoDisplayMode = (stereoPreviewMode == .anaglyph) ? .grayAnaglyph : .sbs
        if vm.displayMode != targetDisplayMode {
            vm.displayMode = targetDisplayMode
        }
        // ゼロレイテンシで上段「1. 立体視」を即時追従させつつ、精密プレビューワープもスケジュール
        vm.updateRealtimeDragPreview()
        vm.applyManualWindowShift()

        if let img = vm.displayImage {
            renderedStereoImage = img
        }
        nearParallaxPercent = vm.nearParallaxPercent
        farParallaxPercent = vm.farParallaxPercent
        hasWindowViolationRisk = vm.hasWindowViolationRisk
    }

    func toggleSwapLeftRight() {
        pushCurrentSnapshot()
        vm.swapLeftRight()
        isSwapped = vm.isSwapped
        isNegativeInverted = vm.isNegativeInverted
        windowShiftX = vm.windowShiftX
        autoOptimalShiftX = vm.autoOptimalShiftX
        isDirty = true
        updateStereoPreview()
    }

    // MARK: - Undo / Redo & Snapshots

    private func updateUndoRedoFlags() {
        canUndo = history.canUndo
        canRedo = history.canRedo
        undoActionName = history.undoActionName
        redoActionName = history.redoActionName
    }

    func pushCurrentSnapshot(actionName: String? = nil) {
        let snap = captureSnapshot()
        pushSnapshot(snap, actionName: actionName)
    }

    func pushSnapshot(_ snap: WorkbenchSnapshot, actionName: String? = nil) {
        history.push(snap, actionName: actionName)
        updateUndoRedoFlags()
    }

    func captureSnapshot() -> WorkbenchSnapshot {
        let recipe = currentPipelineRecipe
        return WorkbenchSnapshot(
            geometry: recipe.geometry,
            crop: recipe.crop,
            window: recipe.window,
            maskL: currentMaskL,
            probL: currentProbL,
            maskR: currentMaskR,
            probR: currentProbR
        )
    }

    func undoLastAction() {
        guard let snap = history.undo(currentSnapshot: captureSnapshot()) else { return }
        applySnapshot(snap)
        updateUndoRedoFlags()
    }

    func redoLastAction() {
        guard let snap = history.redo(currentSnapshot: captureSnapshot()) else { return }
        applySnapshot(snap)
        updateUndoRedoFlags()
    }

    private func applySnapshot(_ snap: WorkbenchSnapshot) {
        let geometryChanged = (snap.geometry != appliedGeometry)

        isResettingState = true
        draftGeometry = nil
        appliedGeometry = snap.geometry
        appliedDewarpParams = snap.geometry.dewarpParams
        vm.cardDewarpParams = snap.geometry.dewarpParams
        guideSkewAngleDeg = snap.geometry.skewAngleDeg
        applyCropRecipe(snap.crop)
        applyWindowRecipe(snap.window)
        currentMaskL = snap.maskL
        currentProbL = snap.probL
        currentMaskR = snap.maskR
        currentProbR = snap.probR
        isResettingState = false
        isDirty = true

        if geometryChanged, (rawMountContext ?? vm.currentMountContext) != nil {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.applyStage1Geometry(
                    snap.geometry.mode,
                    restoreCrop: snap.crop,
                    restoreWindow: snap.window
                )
            }
            return
        }

        applyPreviewRotation(rebuild: false)
        rebuildCardPreview()
        updateStereoPreview()
        syncMaskToViewModel()
        autoSaveWindowSettings()
    }
}
