import AppKit
import Combine
import CoreGraphics
import ImageIO
import StereoCore
import StereoStudioCore
import SwiftUI
import UniformTypeIdentifiers
import simd

/// RAFT 密フロー・密視差解析・リベースライン・空間色マッチ・Cross-Eye Patching オーケストレーション
extension ViewStereoViewModel {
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

    func updateCrossEyeCandidateStatus(leftCount: Int, rightCount: Int) {
        guard showCrossEyeCandidateOverlay else { return }
        if leftCount == 0 && rightCount == 0 {
            crossEyeCandidateStatusText = String(localized: "No candidates found (0 px)")
        } else {
            let fmt = String(localized: "Candidates: L %d px / R %d px")
            crossEyeCandidateStatusText = String(format: fmt, leftCount, rightCount)
        }
    }

    func triggerOnDemandRAFTFlowForCrossEye() {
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
            cachedWAFTBidirectional = nil
            latestRAFTDisparityAnalysis = nil
            cachedPreviewRebaselineField = nil
        }
    }

    func clearColorCorrectionCache() {
        raftFlowGeneration += 1
        cachedRAFTFlow = nil
        cachedWAFTBidirectional = nil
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

    func applyDisplayedParallaxMetricsFromBase() {
        let effScale = stereoReconstructionMode.isDepthSynthesized ? 1.0 : stereoBaselineScale
        nearParallaxPercent = baseNearParallaxPercent * effScale
        farParallaxPercent = baseFarParallaxPercent * effScale
        maxDisparityPercent = baseMaxDisparityPercent * effScale
    }

    /// キャッシュ済み共通 WAFT-Stereo 2 パス LRC または RAFT フローから現在の `isSwapped` / `windowShiftX` に対応する
    /// 精密視差レンジを再評価し、信頼できる場合は `StereoDepthBudgetMeterView` 向けメトリクスを更新する（追加推論 0ms）。
    @discardableResult
    func refreshRAFTDisparityMetricsIfAvailable() -> Bool {
        guard isAligned,
              !stereoReconstructionMode.isDepthSynthesized,
              croppedWidth > 0, croppedHeight > 0 else {
            return false
        }
        let analysis: StudioRAFTDisparityAnalysis
        if let waftCached = cachedWAFTBidirectional, waftCached.result.isReliable {
            analysis = StudioRAFTDisparityAnalyzer.analyze(
                waftBidirectional: waftCached.result,
                cardMask: alignedCardMask,
                cardMaskWidth: croppedWidth,
                cardMaskHeight: croppedHeight,
                isSwapped: isSwapped,
                shiftDeltaX: windowShiftX - waftCached.refWindowShiftX
            )
        } else if let cached = cachedRAFTFlow {
            analysis = StudioRAFTDisparityAnalyzer.analyze(
                flow: cached.flow,
                cardMask: alignedCardMask,
                cardMaskWidth: croppedWidth,
                cardMaskHeight: croppedHeight,
                isSwapped: isSwapped,
                shiftDeltaX: windowShiftX - cached.refWindowShiftX
            )
        } else {
            return false
        }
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

        let hasWAFT = (cachedWAFTBidirectional?.result.isReliable == true)
        let hasRAFT = (cachedRAFTFlow != nil)
        if !hasWAFT && !hasRAFT {
            // 色合わせ OFF / Fast Histogram / プレビューキャッシュ直後等は 1 回だけオンデマンド推論してキャッシュ
            guard !isFetchingOnDemandFlowForRebaseline else { return }
            isFetchingOnDemandFlowForRebaseline = true
            let releaseAI = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.isFetchingOnDemandFlowForRebaseline = false }
                if self.isLoadedFromPreviewCache {
                    _ = await self.ensureFullResAlignedSynced()
                }
                // WAFT-Stereo が利用可能かつ優先設定なら 2 パス LRC を優先取得し、不通過・未導入時は RAFT へフォールバック
                let waftRes = await self.resolveOrEstimateWAFTBidirectionalForCurrentAlignedPair(releaseAfterInference: releaseAI)
                if waftRes == nil {
                    _ = await self.resolveOrEstimateRAFTFlowForCurrentAlignedPair(releaseAfterInference: releaseAI)
                }
                if self.cachedWAFTBidirectional?.result.isReliable == true || self.cachedRAFTFlow != nil {
                    self.reapplyBaselineScaleToPreview()
                }
            }
            return
        }

        let pw = previewCroppedWidth
        let ph = previewCroppedHeight
        let swapped = isSwapped
        let dtx: Double
        if let waftCached = cachedWAFTBidirectional, waftCached.result.isReliable {
            dtx = windowShiftX - waftCached.refWindowShiftX
        } else if let cached = cachedRAFTFlow {
            dtx = windowShiftX - cached.refWindowShiftX
        } else {
            return
        }

        let field: StudioRAFTRebaselineField
        if let existing = cachedPreviewRebaselineField,
           existing.width == pw, existing.height == ph,
           existing.isSwapped == swapped,
           abs(existing.shiftDeltaX - dtx) <= 1e-4 {
            field = existing
        } else if let waftCached = cachedWAFTBidirectional, waftCached.result.isReliable {
            let built = StudioRAFTRebaseliner.prepareField(
                waftBidirectional: waftCached.result,
                width: pw,
                height: ph,
                isSwapped: swapped,
                shiftDeltaX: dtx,
                cardMask: previewAlignedCardMask
            )
            cachedPreviewRebaselineField = built
            field = built
        } else if let cached = cachedRAFTFlow {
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
        } else {
            return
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

    /// 共通 1 枚 WAFT-Stereo 2 パス LRC キャッシュを返す（未キャッシュ時は物理整準済み L/R ペアから 1 回だけオンデマンド推論してキャッシュ）。
    /// WAFT モデル未導入・RAFT 固定設定・単眼 2D→3D モード・信頼性ゲート不通過時は `nil` を返す。
    func resolveOrEstimateWAFTBidirectionalForCurrentAlignedPair(
        releaseAfterInference: Bool
    ) async -> CachedStereoWAFTBidirectional? {
        guard !stereoReconstructionMode.isDepthSynthesized else { return nil }
        if let cached = cachedWAFTBidirectional, cached.result.isReliable {
            return cached
        }
        let pref = ViewStereoSettings.currentStereoDepthEnginePreference()
        let isInstalled = StudioStereoDepthModel.waftStereoDAv2S640FP16.isInstalled(preferredAppFolder: "ViewStereo")
        guard ViewStereoSettings.resolveShouldPreferWAFTStereo(preference: pref, isWAFTInstalled: isInstalled) else {
            return nil
        }

        let physL = isAligned ? (alignedPreColorLeftRGB ?? alignedLeftRGB) : rawLeftRGB
        let physR = isAligned ? (alignedPreColorRightRGB ?? alignedRightRGB) : rawRightRGB
        let w = activeWidth
        let h = activeHeight
        let mask = isAligned ? alignedCardMask : nil
        let existingRAFT = cachedRAFTFlow?.flow
        guard let l = physL, let r = physR, w >= 16, h >= 16,
              l.count == w * h * 3, r.count == w * h * 3 else {
            return nil
        }
        let refTx = windowShiftX
        let estimated: StudioWAFTStereoBidirectionalResult? = await Task.detached(priority: .userInitiated) {
            ViewStereoLLMService.evictSharedForHeavyWorkloadIfNeeded(estimatedBytes: 600 * 1024 * 1024)
            var opts = StudioWAFTStereoOptions(
                computeMode: .autoHybrid,
                releaseAfterInference: releaseAfterInference,
                existingRAFTFlowForDYGuard: existingRAFT
            )
            if let mask, mask.count == w * h {
                opts.cardMask = mask
                opts.cardMaskWidth = w
                opts.cardMaskHeight = h
            }
            return try? StudioWAFTStereoEngine.shared.estimateBidirectionalDisparity(
                leftRGB: l,
                rightRGB: r,
                width: w,
                height: h,
                preferredAppFolder: "ViewStereo",
                options: opts
            )
        }.value

        guard let estimated, estimated.isReliable else { return nil }
        raftFlowGeneration += 1
        cachedWAFTBidirectional = CachedStereoWAFTBidirectional(
            result: estimated,
            refWidth: w,
            refHeight: h,
            refWindowShiftX: refTx,
            sourceGeneration: raftFlowGeneration
        )
        cachedPreviewRebaselineField = nil
        _ = refreshRAFTDisparityMetricsIfAvailable()
        return cachedWAFTBidirectional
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
        self.cachedWAFTBidirectional = nil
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
}
