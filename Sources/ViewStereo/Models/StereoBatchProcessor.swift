import Foundation
import StereoCore
import StereoStudioCore

/// フォルダ一括処理・バックグラウンド差分初期検証・バッチ用ペア読み込みを担う非 UI サービス（Phase A-4b）
/// UI 状態（@Published）は直接保持せず、@Sendable イベントコールバック経由で ViewStereoViewModel へ通知する。
enum StereoBatchProcessor {

    // MARK: - Policy & Pure Decision Helpers

    /// 事前ステレオ検証キャッシュ済みのステータスに基づく高速スキップ判定
    enum CachedStatusSkipDecision: Equatable, Sendable {
        case process
        case skipWarning
        case skipClean
    }

    /// 整準結果・警告有無・ポリシーに基づくアイテム処理方針
    enum ItemActionDecision: Equatable, Sendable {
        case exportTrueStereo
        case convertTo2D3D
        case skipWarning
        case skipClean
        case failAlignment
    }

    static func evaluateCachedStatusSkip(
        verifyOnly: Bool,
        warningPolicy: BatchWarningPolicy,
        cachedStatus: WorkspaceItemStatus?
    ) -> CachedStatusSkipDecision {
        guard !verifyOnly, let cachedStatus else { return .process }
        if warningPolicy == .skipWarnings && cachedStatus.isWarningOrError {
            return .skipWarning
        }
        if warningPolicy == .onlyConvertWarningsTo3D && cachedStatus == .completed {
            return .skipClean
        }
        return .process
    }

    static func evaluateItemAction(
        verifyOnly: Bool,
        warningPolicy: BatchWarningPolicy,
        alignmentSucceeded: Bool,
        hasWarning: Bool,
        is2DSource: Bool
    ) -> ItemActionDecision {
        if is2DSource {
            if !verifyOnly && warningPolicy == .onlyConvertWarningsTo3D {
                return .skipClean
            }
            return .convertTo2D3D
        }
        if !alignmentSucceeded {
            if verifyOnly {
                return .failAlignment
            }
            switch warningPolicy {
            case .exportAll, .skipWarnings:
                return .failAlignment
            case .convertWarningsTo3D, .onlyConvertWarningsTo3D:
                return .convertTo2D3D
            }
        }
        if verifyOnly {
            return .exportTrueStereo
        }
        if hasWarning {
            switch warningPolicy {
            case .skipWarnings:
                return .skipWarning
            case .convertWarningsTo3D, .onlyConvertWarningsTo3D:
                return .convertTo2D3D
            case .exportAll:
                return .exportTrueStereo
            }
        }
        if warningPolicy == .onlyConvertWarningsTo3D {
            return .skipClean
        }
        return .exportTrueStereo
    }

    static func warningMessage(for out: StereoAlignmentEngine.Output) -> String {
        out.stereoQualityWarning
            ?? (out.salvageAdvisory.isMismatchSuspected ? String(localized: "Stereo Mismatch Detected")
                : (out.salvageAdvisory.isUnilateralDamageSuspected ? String(localized: "Unilateral Damage Detected")
                    : String(localized: "Excessive Stereo Baseline")))
    }

    static func workspaceStatus(for record: InitialStereoVerificationRecord) -> WorkspaceItemStatus? {
        switch record.statusKind {
        case "ok":
            return .completed
        case "warning":
            return .warning(record.warningMessage ?? String(localized: "Warning"))
        case "error":
            return .failed(record.warningMessage ?? String(localized: "Error"))
        default:
            return nil
        }
    }

    // MARK: - Batch Pair Discovery & Loading (StereoMediaIngestor へ統一済み: Phase B-1)

    static func discoverBatchItems(in dir: URL, mode: StereoBatchPairingMode) -> [StereoBatchItem] {
        WorkspaceScanner.scanDirectory(dir, pairingMode: mode, customOutputFolder: nil).compactMap(\.item)
    }

    static func loadBatchPair(
        item: StereoBatchItem,
        cardMode: StereoCardMode,
        useCoreML: Bool,
        interpretation: StereoInputInterpretation = .auto,
        maskGuideOverride: FolderMaskGuideOverride? = nil,
        dewarpParams: CardDewarpParams? = nil
    ) -> (left: [UInt8], right: [UInt8], width: Int, height: Int, preservedArch: Bool, mountContext: StereoCardSegmenter.OriginalCardMountContext?, is2DPhoto: Bool)? {
        guard let ingested = StereoMediaIngestor.shared.ingest(
            item: item,
            cardMode: cardMode,
            useCoreML: useCoreML,
            interpretation: interpretation,
            maskGuideOverride: maskGuideOverride,
            dewarpParams: dewarpParams
        ) else {
            return nil
        }
        return (
            ingested.leftRGB,
            ingested.rightRGB,
            ingested.width,
            ingested.height,
            ingested.preservedArch,
            ingested.mountContext,
            ingested.is2DPhoto
        )
    }

    // MARK: - Folder Batch Auto-Alignment

    struct BatchRunConfiguration: @unchecked Sendable {
        let items: [StereoBatchItem]
        let outDir: URL
        let verifyOnly: Bool
        let suppressCompletionUI: Bool
        let warningPolicy: BatchWarningPolicy
        let cardMode: StereoCardMode
        let useCoreML: Bool
        let interpretation: StereoInputInterpretation
        let useMask: Bool
        let useSaliency: Bool
        let keepAR: Bool
        let colorMode: StereoAutoColorMode
        let colorEngine: StereoAutoColorEngine
        let colorStrength: Double
        let baselineScale: Double
        let removeNoise: Bool
        let frameStyle: StereoFrameStyle
        let exportLayout: StereoExportLayout
        let exportImageFormat: StereoExportImageFormat
        let isSwapped: Bool
        let isNegativeInverted: Bool
        let autoSwapPseudoscopic: Bool
        let saveReport: Bool
        let preferredDepthEngine: StudioDepthEngine
        let virtualDepthBasePercent: Double
        let depthGamma: Double
        let releaseAIModelsAfterBatch: Bool
        let baseCardConfig: StereoCardMountConfig
        let defaultRestorationOptions: VintageRestorationOptions
        let defaultDetailOptions: StereoDetailRestorationOptions
        let defaultColorOptions: StereoColorizationOptions
        let removeRedStampGlobal: Bool
        let defaultRemoveRedStamp: Bool
        let rootForOCR: URL?
        let folderSettingsSnapshot: [String: FolderItemSettings]
        let initialVerificationsSnapshot: [String: InitialStereoVerificationRecord]
        let archivalLLMSnapshot: [String: ArchivalLLMCacheRecord]
        let embedArchivalMetadataOnExport: Bool
        let skipInitialLLMEviction: Bool
        let cachedStatusesSnapshot: [String: WorkspaceItemStatus]
        let renderer: MetalWarpRenderer?
    }

    enum BatchStepOutcome: @unchecked Sendable {
        case alignedSuccess(
            StereoAlignmentEngine.Output,
            Int,
            Int,
            Bool,
            StereoCardSegmenter.OriginalCardMountContext?,
            StereoCardMountConfig
        )
        case aiConverted2D3D(
            left: [UInt8],
            right: [UInt8],
            width: Int,
            height: Int,
            is2DSource: Bool,
            preservedArch: Bool,
            mountCtx: StereoCardSegmenter.OriginalCardMountContext?,
            cardCfg: StereoCardMountConfig
        )
        case skippedWarning(String)
        case skippedClean
        case failed(String)
    }

    enum BatchEvent: @unchecked Sendable {
        case outputFolderCreationFailed
        case itemStarted(index: Int, total: Int, item: StereoBatchItem)
        case itemSkippedCached(index: Int, total: Int, item: StereoBatchItem)
        case itemCompleted(
            index: Int,
            total: Int,
            item: StereoBatchItem,
            outcome: BatchStepOutcome,
            successCount: Int,
            failCount: Int,
            warningCount: Int,
            isLastItem: Bool,
            cachedStatus: WorkspaceItemStatus?
        )
        case finished(
            summary: BatchCompletionSummary,
            successCount: Int,
            failCount: Int,
            warningCount: Int,
            wasCancelled: Bool
        )
    }

    static func runBatch(
        config: BatchRunConfiguration,
        onEvent: @escaping @Sendable (BatchEvent) async -> Void
    ) async {
        if !config.verifyOnly {
            if !config.skipInitialLLMEviction {
                ViewStereoLLMService.evictSharedForHeavyWorkloadIfNeeded(estimatedBytes: 2_500 * 1024 * 1024)
            }
            do {
                try FileManager.default.createDirectory(at: config.outDir, withIntermediateDirectories: true)
            } catch {
                await onEvent(.outputFolderCreationFailed)
                return
            }
        }

        let total = config.items.count
        var successCnt = 0
        var failCnt = 0
        var warnCnt = 0

        for (idx, item) in config.items.enumerated() {
            if Task.isCancelled { break }

            let cachedStatus = config.cachedStatusesSnapshot[item.id]
            let skipDecision = evaluateCachedStatusSkip(
                verifyOnly: config.verifyOnly,
                warningPolicy: config.warningPolicy,
                cachedStatus: cachedStatus
            )
            if skipDecision != .process {
                await onEvent(.itemSkippedCached(index: idx, total: total, item: item))
                continue
            }

            await onEvent(.itemStarted(index: idx, total: total, item: item))

            let stepOutcome = await Task.detached(priority: .userInitiated) { () -> BatchStepOutcome in
                await processSingleBatchItem(item: item, config: config)
            }.value

            if Task.isCancelled { break }

            let isLastItem = (idx == total - 1) || (total == 1)
            switch stepOutcome {
            case .alignedSuccess(let out, _, _, _, _, _):
                successCnt += 1
                if out.stereoQualityWarning != nil || out.salvageAdvisory.shouldShowSalvagePrompt {
                    warnCnt += 1
                }
            case .aiConverted2D3D:
                successCnt += 1
            case .skippedWarning:
                warnCnt += 1
            case .skippedClean:
                break
            case .failed:
                failCnt += 1
            }

            await onEvent(.itemCompleted(
                index: idx,
                total: total,
                item: item,
                outcome: stepOutcome,
                successCount: successCnt,
                failCount: failCnt,
                warningCount: warnCnt,
                isLastItem: isLastItem,
                cachedStatus: cachedStatus
            ))
        }

        if config.releaseAIModelsAfterBatch {
            ViewStereoDepthSynthesizer.shared.releaseCachedModels()
        }

        let cancelled = Task.isCancelled
        let summary = BatchCompletionSummary(
            succeeded: successCnt,
            failed: failCnt,
            warningCount: warnCnt,
            total: total,
            wasCancelled: cancelled,
            isVerifyOnly: config.verifyOnly,
            outputDirectory: config.outDir
        )
        await onEvent(.finished(
            summary: summary,
            successCount: successCnt,
            failCount: failCnt,
            warningCount: warnCnt,
            wasCancelled: cancelled
        ))
    }

    private static func resolveItemRestorationOptions(
        item: StereoBatchItem,
        config: BatchRunConfiguration
    ) -> (
        rest: VintageRestorationOptions,
        detail: StereoDetailRestorationOptions,
        color: StereoColorizationOptions,
        removeStamp: Bool,
        crossEye: StereoCrossEyePatchOptions
    ) {
        var itemRestOpts = config.defaultRestorationOptions
        var itemDetailOpts = config.defaultDetailOptions
        var itemColorOpts = config.defaultColorOptions
        var itemRemoveStamp = config.defaultRemoveRedStamp
        var itemCrossEye = StereoCrossEyePatchOptions()
        if let root = config.rootForOCR,
           let relKey = WorkspaceFolderSettingsStore.relativeKey(for: item.leftURL, in: root),
           let saved = config.folderSettingsSnapshot[relKey] {
            if saved.isRestorationEnabled {
                let tone = VintagePrintTone(rawValue: saved.restorationPrintToneRaw) ?? .original
                itemRestOpts = VintageRestorationOptions(
                    autoLevelStrength: min(1.0, max(0.0, saved.restorationAutoLevel / 100.0)),
                    localContrastStrength: min(1.0, max(0.0, saved.restorationLocalContrast / 100.0)),
                    printTone: tone
                )
                itemDetailOpts = StereoDetailRestorationOptions(
                    deblurStrength: min(1.0, max(0.0, saved.restorationDeblurStrength / 100.0)),
                    textureProtection: min(1.0, max(0.0, saved.restorationTextureProtection / 100.0))
                )
            } else {
                itemRestOpts = VintageRestorationOptions()
                itemDetailOpts = StereoDetailRestorationOptions(deblurStrength: 0.0, textureProtection: 0.60)
            }
            let colMode = StereoColorizationMode(rawValue: saved.restorationColorizationModeRaw) ?? .off
            itemColorOpts = StereoColorizationOptions(
                mode: colMode,
                colorStrength: min(1.0, max(0.0, saved.restorationColorStrength / 100.0)),
                paperWarmth: min(1.0, max(0.0, saved.restorationPaperWarmth / 100.0))
            )
            itemRemoveStamp = saved.isRestorationEnabled && (saved.removeRedStamp ?? config.removeRedStampGlobal)
            if saved.isRestorationEnabled {
                itemCrossEye = saved.resolvedCrossEyePatchOptions
            }
        }
        return (itemRestOpts, itemDetailOpts, itemColorOpts, itemRemoveStamp, itemCrossEye)
    }

    private static func applyOCRAutoTextsIfNeeded(
        cardConfig: inout StereoCardMountConfig,
        item: StereoBatchItem,
        mountContext: StereoCardSegmenter.OriginalCardMountContext?,
        config: BatchRunConfiguration
    ) async {
        let relKey: String? = {
            guard let root = config.rootForOCR else { return nil }
            return WorkspaceFolderSettingsStore.relativeKey(for: item.leftURL, in: root)
        }()
        let manual = relKey.flatMap { config.folderSettingsSnapshot[$0] }
        let cachedVer = relKey.flatMap { config.initialVerificationsSnapshot[$0] }
        let cachedLLM = relKey.flatMap { config.archivalLLMSnapshot[$0] }

        if let manual {
            cardConfig.textMode = StereoCardTextMode.fromPersistedRaw(manual.cardTextModeRaw)
            if let langRaw = manual.cardDigestLanguageRaw, let lang = CardDigestLanguage(rawValue: langRaw) {
                cardConfig.digestLanguage = lang
            }
            cardConfig.useFilenameAsCaption = manual.cardUseFilenameAsCaption
        }

        guard cardConfig.textMode != .none else { return }

        if let manual {
            cardConfig.bottomCaption = manual.cardBottomCaption
            cardConfig.leftMarginText = manual.cardLeftMarginText
            cardConfig.rightMarginText = manual.cardRightMarginText
        } else if let cachedVer, cachedVer.ocrBottomCaption != nil {
            cardConfig.bottomCaption = cachedVer.ocrBottomCaption ?? ""
            cardConfig.leftMarginText = cachedVer.ocrLeftMargin ?? ""
            cardConfig.rightMarginText = cachedVer.ocrRightMargin ?? ""
        } else if let ctx = mountContext {
            let rec = await StereoCardMountRenderer.recognizeTextsFromOriginalMount(ctx: ctx)
            cardConfig.bottomCaption = rec.bottomCaption
            cardConfig.leftMarginText = rec.leftMargin
            cardConfig.rightMarginText = rec.rightMargin
        }

        // View-Master リール展開シーンでキャプション・左マージンが空ならリール OCR からフォールバック補完する
        if let vmOrigin = ViewMasterReelProcessor.origin(forExtractedURL: item.leftURL) {
            let vmCaption = vmOrigin.sceneCaption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let vmTitle = vmOrigin.reelTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if cardConfig.bottomCaption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if !vmCaption.isEmpty {
                    cardConfig.bottomCaption = vmCaption
                } else if !vmTitle.isEmpty {
                    cardConfig.bottomCaption = "\(vmTitle) — Scene \(vmOrigin.sceneNumber)"
                }
            }
            if cardConfig.leftMarginText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !vmTitle.isEmpty {
                cardConfig.leftMarginText = vmTitle
            }
        }

        if cardConfig.textMode == .bottomDigest {
            let digest = StereoCardDigestResolver.resolve(
                language: cardConfig.digestLanguage,
                manualPrimary: manual?.cardDigestManualPrimary,
                manualSecondary: manual?.cardDigestManualSecondary,
                archivalMetadataOverride: manual?.archivalMetadataOverride,
                archivalLLMCache: cachedLLM,
                frontBottomCaption: cardConfig.bottomCaption,
                frontLeftMargin: cardConfig.leftMarginText,
                useFilenameAsCaption: cardConfig.useFilenameAsCaption,
                sourceFilename: cardConfig.sourceFilename
            )
            cardConfig.digestPrimaryText = digest.primaryLine
            cardConfig.digestSecondaryText = digest.secondaryLine
        }
    }

    private static func processSingleBatchItem(
        item: StereoBatchItem,
        config: BatchRunConfiguration
    ) async -> BatchStepOutcome {
        let itemRelKey: String? = {
            guard let root = config.rootForOCR else { return nil }
            return WorkspaceFolderSettingsStore.relativeKey(for: item.leftURL, in: root)
        }()
        let batchItemSetting: FolderItemSettings? = itemRelKey.flatMap { config.folderSettingsSnapshot[$0] }
        let itemArchivalMetadata: VersoArchivalMetadata? = StereoExportCoordinator.resolvedArchivalMetadataForExport(
            relKey: itemRelKey,
            embedEnabled: config.embedArchivalMetadataOnExport,
            folderSettings: config.folderSettingsSnapshot,
            archivalLLM: config.archivalLLMSnapshot
        )

        guard let loaded = loadBatchPair(
            item: item,
            cardMode: config.cardMode,
            useCoreML: config.useCoreML,
            interpretation: config.interpretation,
            maskGuideOverride: batchItemSetting?.maskGuideOverride,
            dewarpParams: batchItemSetting?.cardDewarpParams
        ) else {
            return .failed("Failed to load image")
        }

        let lRGB = loaded.left
        let rRGB = loaded.right
        let w = loaded.width
        let h = loaded.height
        let preservedArch = loaded.preservedArch
        let mountCtx = loaded.mountContext

        var itemCardCfg = config.baseCardConfig
        itemCardCfg.sourceFilename = item.leftURL.lastPathComponent
        itemCardCfg.preservedArchFromAI = preservedArch

        let resolvedOpts = resolveItemRestorationOptions(item: item, config: config)
        let itemNegativeInverted = batchItemSetting?.isNegativeInverted ?? config.isNegativeInverted

        // A. 通常の 2D 写真と判定された場合
        if loaded.is2DPhoto {
            let decision = evaluateItemAction(
                verifyOnly: config.verifyOnly,
                warningPolicy: config.warningPolicy,
                alignmentSucceeded: true,
                hasWarning: false,
                is2DSource: true
            )
            if decision == .skipClean {
                return .skippedClean
            }
            let synth = ViewStereoDepthSynthesizer.shared
            guard let depthRes = synth.estimateDisparity(
                rgb: lRGB, width: w, height: h,
                preferredEngine: config.preferredDepthEngine, releaseAfterInference: false
            ) else {
                return .failed("Depth estimation failed")
            }
            var salMap: NormalizedFloatMap? = nil
            if config.useSaliency,
               let cgImg = ViewStereoDepthSynthesizer.createCGImage(from: lRGB, width: w, height: h) {
                salMap = try? VisionAnalyzer.extractAttentionSaliency(from: cgImg)
            }
            let winSetup = StereoWindowOptimizer.computeDepthWindowSetup(
                disparityMap: depthRes.disparity,
                depthW: depthRes.width,
                depthH: depthRes.height,
                imageWidth: w,
                imageHeight: h,
                targetDisparityPercent: config.virtualDepthBasePercent,
                depthGamma: config.depthGamma,
                saliencyMap: salMap,
                useSaliency: config.useSaliency,
                preserveArch: false
            )
            let (fullL, fullR) = synth.synthesizeStereoPair(
                baseRGB: lRGB, width: w, height: h,
                disparityMap: depthRes.disparity, depthW: depthRes.width, depthH: depthRes.height,
                targetDisparityPercent: config.virtualDepthBasePercent, depthGamma: config.depthGamma,
                focusRatio: winSetup.focusRatio,
                highResCleanPlate: true
            )
            if config.verifyOnly {
                return .aiConverted2D3D(
                    left: fullL, right: fullR, width: w, height: h,
                    is2DSource: true, preservedArch: false, mountCtx: nil, cardCfg: itemCardCfg
                )
            }
            let savedOK = StereoExportCoordinator.saveBatchRGBPair(
                left: fullL, right: fullR, width: w, height: h,
                baseName: "\(item.baseName)_2D3D",
                item: item, srcWidth: w, srcHeight: h, outDir: config.outDir,
                layout: config.exportLayout, imageFormat: config.exportImageFormat, isSwapped: false,
                frameStyle: config.frameStyle, cardConfig: itemCardCfg, mountContext: nil,
                restorationOptions: resolvedOpts.rest, detailOptions: resolvedOpts.detail, colorOptions: resolvedOpts.color,
                removeRedStamp: resolvedOpts.removeStamp,
                crossEyeOptions: resolvedOpts.crossEye,
                isNegativeInverted: itemNegativeInverted,
                archivalMetadata: itemArchivalMetadata,
                saveReport: config.saveReport, alignmentOutput: nil,
                precomputedDepthValues: depthRes.disparity,
                precomputedDepthW: depthRes.width,
                precomputedDepthH: depthRes.height
            )
            return savedOK
                ? .aiConverted2D3D(
                    left: fullL, right: fullR, width: w, height: h,
                    is2DSource: true, preservedArch: false, mountCtx: nil, cardCfg: itemCardCfg
                )
                : .failed("Failed to save output")
        }

        // B. ステレオ画像（カード / SBS / L+Rペア）
        let itemColorMode = batchItemSetting.flatMap { StereoAutoColorMode(rawValue: $0.autoColorModeRaw) } ?? config.colorMode
        let itemColorEngine = batchItemSetting?.autoColorEngineRaw.flatMap { StereoAutoColorEngine(rawValue: $0) } ?? config.colorEngine
        let itemColorStrength = batchItemSetting?.autoColorStrength ?? config.colorStrength
        let itemBaselineScale = batchItemSetting?.resolvedStereoBaselineScale ?? config.baselineScale
        let res = StereoAlignmentEngine.executeAlignmentPipeline(
            lRGB: lRGB, rRGB: rRGB, width: w, height: h,
            useMask: config.useMask, useSaliency: config.useSaliency, keepAR: config.keepAR,
            colorMode: itemColorMode,
            colorEngine: itemColorEngine,
            colorStrength: itemColorStrength,
            baselineScale: itemBaselineScale,
            releaseRAFTAfterInference: false,
            removeNoise: config.removeNoise,
            preserveArch: preservedArch,
            isCardSource: preservedArch || (mountCtx != nil),
            mountContext: mountCtx,
            renderer: config.renderer
        )

        func salvageTo2D3D(
            preferredSide: StereoSingleEyeSide,
            samples: [DisparitySample] = [],
            cardCfg: StereoCardMountConfig
        ) -> BatchStepOutcome {
            let baseRGB = (preferredSide == .left) ? lRGB : rRGB
            let synth = ViewStereoDepthSynthesizer.shared
            guard let depthRes = synth.estimateDisparity(
                rgb: baseRGB, width: w, height: h,
                preferredEngine: config.preferredDepthEngine, releaseAfterInference: false
            ) else {
                return .failed("Depth estimation failed")
            }
            var dispMap = depthRes.disparity
            if !samples.isEmpty {
                dispMap = ViewStereoDepthSynthesizer.calibrateWithSparseStereo(
                    disparityMap: dispMap, depthW: depthRes.width, depthH: depthRes.height,
                    sparseSamples: samples, imageWidth: Double(w), imageHeight: Double(h)
                )
            }
            var salMap: NormalizedFloatMap? = nil
            if config.useSaliency,
               let cgImg = ViewStereoDepthSynthesizer.createCGImage(from: baseRGB, width: w, height: h) {
                salMap = try? VisionAnalyzer.extractAttentionSaliency(from: cgImg)
            }
            let winSetup = StereoWindowOptimizer.computeDepthWindowSetup(
                disparityMap: dispMap,
                depthW: depthRes.width,
                depthH: depthRes.height,
                imageWidth: w,
                imageHeight: h,
                targetDisparityPercent: config.virtualDepthBasePercent,
                depthGamma: config.depthGamma,
                saliencyMap: salMap,
                useSaliency: config.useSaliency,
                preserveArch: preservedArch
            )
            let (fullL, fullR) = synth.synthesizeStereoPair(
                baseRGB: baseRGB, width: w, height: h,
                disparityMap: dispMap, depthW: depthRes.width, depthH: depthRes.height,
                targetDisparityPercent: config.virtualDepthBasePercent, depthGamma: config.depthGamma,
                focusRatio: winSetup.focusRatio,
                highResCleanPlate: true
            )
            let savedOK = StereoExportCoordinator.saveBatchRGBPair(
                left: fullL, right: fullR, width: w, height: h,
                baseName: "\(item.baseName)_2D3D",
                item: item, srcWidth: w, srcHeight: h, outDir: config.outDir,
                layout: config.exportLayout, imageFormat: config.exportImageFormat, isSwapped: false,
                frameStyle: config.frameStyle, cardConfig: cardCfg, mountContext: mountCtx,
                restorationOptions: resolvedOpts.rest, detailOptions: resolvedOpts.detail, colorOptions: resolvedOpts.color,
                removeRedStamp: resolvedOpts.removeStamp,
                crossEyeOptions: resolvedOpts.crossEye,
                isNegativeInverted: itemNegativeInverted,
                archivalMetadata: itemArchivalMetadata,
                saveReport: config.saveReport, alignmentOutput: nil,
                precomputedDepthValues: dispMap,
                precomputedDepthW: depthRes.width,
                precomputedDepthH: depthRes.height
            )
            return savedOK
                ? .aiConverted2D3D(
                    left: fullL, right: fullR, width: w, height: h,
                    is2DSource: false, preservedArch: preservedArch, mountCtx: mountCtx, cardCfg: cardCfg
                )
                : .failed("Failed to save 2D-3D output")
        }

        switch res {
        case .failure(let err):
            let errMsg = "Alignment failed (\(err))"
            let decision = evaluateItemAction(
                verifyOnly: config.verifyOnly,
                warningPolicy: config.warningPolicy,
                alignmentSucceeded: false,
                hasWarning: true,
                is2DSource: false
            )
            switch decision {
            case .convertTo2D3D:
                await applyOCRAutoTextsIfNeeded(cardConfig: &itemCardCfg, item: item, mountContext: mountCtx, config: config)
                let dmg = StereoAlignmentEngine.evaluateUnilateralDamage(leftRGB: lRGB, rightRGB: rRGB, width: w, height: h)
                let side: StereoSingleEyeSide = (dmg.damagedSide == .left)
                    ? .right
                    : (dmg.damagedSide == .right ? .left : (dmg.leftSharp >= dmg.rightSharp ? .left : .right))
                return salvageTo2D3D(preferredSide: side, cardCfg: itemCardCfg)
            default:
                return .failed(errMsg)
            }

        case .success(let out):
            await applyOCRAutoTextsIfNeeded(cardConfig: &itemCardCfg, item: item, mountContext: mountCtx, config: config)
            if config.verifyOnly {
                return .alignedSuccess(out, w, h, preservedArch, mountCtx, itemCardCfg)
            }

            let hasWarning = (out.stereoQualityWarning != nil) || out.salvageAdvisory.shouldShowSalvagePrompt
            let decision = evaluateItemAction(
                verifyOnly: false,
                warningPolicy: config.warningPolicy,
                alignmentSucceeded: true,
                hasWarning: hasWarning,
                is2DSource: false
            )
            switch decision {
            case .skipWarning:
                return .skippedWarning(warningMessage(for: out))
            case .convertTo2D3D:
                return salvageTo2D3D(preferredSide: out.salvageAdvisory.suggestedSide, samples: out.samples, cardCfg: itemCardCfg)
            case .skipClean:
                return .skippedClean
            case .exportTrueStereo, .failAlignment:
                let itemSwapped = (out.isPseudoscopicSuspected && config.autoSwapPseudoscopic) ? true : config.isSwapped
                let savedOK = StereoExportCoordinator.saveBatchOutput(
                    out: out, item: item, srcWidth: w, srcHeight: h, outDir: config.outDir,
                    layout: config.exportLayout, imageFormat: config.exportImageFormat, isSwapped: itemSwapped,
                    frameStyle: config.frameStyle, cardConfig: itemCardCfg, mountContext: mountCtx,
                    restorationOptions: resolvedOpts.rest, detailOptions: resolvedOpts.detail, colorOptions: resolvedOpts.color,
                    removeRedStamp: resolvedOpts.removeStamp,
                crossEyeOptions: resolvedOpts.crossEye,
                    isNegativeInverted: itemNegativeInverted,
                    archivalMetadata: itemArchivalMetadata,
                    saveReport: config.saveReport
                )
                return savedOK
                    ? .alignedSuccess(out, w, h, preservedArch, mountCtx, itemCardCfg)
                    : .failed("Failed to save output")
            }
        }
    }

    // MARK: - Differential Initial Verification Worker

    struct InitialVerificationConfiguration: @unchecked Sendable {
        let folder: URL
        let targetURLs: Set<URL>?
        let blocking: Bool
        let pairingMode: StereoBatchPairingMode
        let includeSubfolders: Bool
        let customOutputFolder: URL?
        let cardMode: StereoCardMode
        let useCoreML: Bool
        let interpretation: StereoInputInterpretation
        let useMask: Bool
        let useSaliency: Bool
        let keepAR: Bool
        let colorMode: StereoAutoColorMode
        let colorEngine: StereoAutoColorEngine
        let colorStrength: Double
        let removeNoise: Bool
        let autoSwapPseudoscopic: Bool
        let existingVerificationsSnapshot: [String: InitialStereoVerificationRecord]
        let renderer: MetalWarpRenderer?
    }

    enum InitialVerificationEvent: @unchecked Sendable {
        case syncedExistingStatus(itemID: String, status: WorkspaceItemStatus)
        case emptyQueue
        case started(total: Int, blocking: Bool)
        case paused(completed: Int, total: Int, currentFile: String, text: String)
        case progress(completed: Int, total: Int, currentFile: String, text: String)
        case itemVerified(item: StereoBatchItem, relKey: String, ocrOnly: Bool, record: InitialStereoVerificationRecord)
        case checkpointSave(pendingSaveKeys: [String])
        case finished(total: Int, pendingSaveKeys: [String], hasDirtyChanges: Bool, wasCancelled: Bool)
    }

    static func runDifferentialInitialVerification(
        config: InitialVerificationConfiguration,
        isFolderStillActive: @escaping @Sendable () async -> Bool,
        shouldPauseForBatch: @escaping @Sendable () async -> Bool,
        shouldPauseForProcessing: @escaping @Sendable () async -> Bool,
        onEvent: @escaping @Sendable (InitialVerificationEvent) async -> Void
    ) async {
        let stdFolder = config.folder.standardizedFileURL
        let allItems = await Task.detached(priority: .utility) {
            WorkspaceScanner.collectBatchItems(
                from: [],
                rootFolder: stdFolder,
                pairingMode: config.pairingMode,
                includeSubfolders: config.includeSubfolders,
                customOutputFolder: config.customOutputFolder
            )
        }.value

        guard !Task.isCancelled, await isFolderStillActive() else { return }

        var pendingItems: [(item: StereoBatchItem, relKey: String, ocrOnly: Bool)] = []
        for item in allItems {
            if let targets = config.targetURLs {
                if targets.contains(item.leftURL.standardizedFileURL) {
                    guard let relKey = WorkspaceFolderSettingsStore.relativeKey(for: item.leftURL, in: stdFolder) else {
                        continue
                    }
                    pendingItems.append((item, relKey, false))
                }
                continue
            }
            guard let relKey = WorkspaceFolderSettingsStore.relativeKey(for: item.leftURL, in: stdFolder) else {
                continue
            }
            if let existing = config.existingVerificationsSnapshot[relKey] {
                if let status = workspaceStatus(for: existing) {
                    await onEvent(.syncedExistingStatus(itemID: item.id, status: status))
                }
                if existing.ocrBottomCaption == nil && existing.autoMaskGuide != nil {
                    pendingItems.append((item, relKey, true))
                }
            } else {
                pendingItems.append((item, relKey, false))
            }
        }

        guard !pendingItems.isEmpty else {
            await onEvent(.emptyQueue)
            return
        }

        let total = pendingItems.count
        await onEvent(.started(total: total, blocking: config.blocking))

        var dirtySinceLastSave = 0
        var pendingSaveKeys: [String] = []
        var knownKeys = Set(config.existingVerificationsSnapshot.keys)

        for (idx, entry) in pendingItems.enumerated() {
            if Task.isCancelled { break }
            let stillActiveAtStart = await isFolderStillActive()
            if !stillActiveAtStart { break }
            let fileName = entry.item.leftURL.lastPathComponent

            while !Task.isCancelled {
                let shouldPause = await shouldPauseForBatch()
                if !shouldPause { break }
                let pausedText = String(
                    format: String(localized: "Initial Verification Paused (%d/%d)"),
                    idx, total
                )
                await onEvent(.paused(completed: idx, total: total, currentFile: fileName, text: pausedText))
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            while !Task.isCancelled {
                let isBusyProcessing = await shouldPauseForProcessing()
                if !isBusyProcessing { break }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            if Task.isCancelled { break }
            let stillActiveAfterWait = await isFolderStillActive()
            if !stillActiveAfterWait { break }

            let progressText = String(
                format: String(localized: "Initial Verification %d/%d..."),
                idx + 1, total
            )
            await onEvent(.progress(completed: idx, total: total, currentFile: fileName, text: progressText))

            let item = entry.item
            let relKey = entry.relKey
            let ocrOnly = entry.ocrOnly
            let record: InitialStereoVerificationRecord = await Task.detached(priority: .utility) {
                await verifySingleItem(
                    item: item,
                    relKey: relKey,
                    ocrOnly: ocrOnly,
                    stdFolder: stdFolder,
                    config: config
                )
            }.value

            if Task.isCancelled { break }
            let stillActiveAfterItem = await isFolderStillActive()
            if !stillActiveAfterItem { break }

            await onEvent(.itemVerified(item: item, relKey: relKey, ocrOnly: ocrOnly, record: record))

            if ocrOnly {
                if knownKeys.contains(relKey) {
                    dirtySinceLastSave += 1
                }
            } else if !knownKeys.contains(relKey) {
                knownKeys.insert(relKey)
                dirtySinceLastSave += 1
                pendingSaveKeys.append(relKey)
            }

            if dirtySinceLastSave >= 5 {
                await onEvent(.checkpointSave(pendingSaveKeys: pendingSaveKeys))
                pendingSaveKeys.removeAll()
                dirtySinceLastSave = 0
            }
        }

        await onEvent(.finished(
            total: total,
            pendingSaveKeys: pendingSaveKeys,
            hasDirtyChanges: dirtySinceLastSave > 0,
            wasCancelled: Task.isCancelled
        ))
    }

    private static func verifySingleItem(
        item: StereoBatchItem,
        relKey: String,
        ocrOnly: Bool,
        stdFolder: URL,
        config: InitialVerificationConfiguration
    ) async -> InitialStereoVerificationRecord {
        guard let loaded = loadBatchPair(
            item: item,
            cardMode: config.cardMode,
            useCoreML: config.useCoreML,
            interpretation: config.interpretation
        ) else {
            return InitialStereoVerificationRecord(
                verifiedAt: Date(),
                statusKind: "error",
                warningMessage: "Failed to load image",
                verticalRMSE: 0.0,
                disparityRangePercent: 0.0,
                isPseudoscopic: false,
                isStereoMismatch: false,
                autoWindowShiftX: 0.0,
                autoIsSwapped: false,
                autoMaskGuide: nil
            )
        }

        var ocrRec: (bottomCaption: String, topCenter: String, leftMargin: String, rightMargin: String) = ("", "", "", "")
        if let ctx = loaded.mountContext {
            ocrRec = await StereoCardMountRenderer.recognizeTextsFromOriginalMount(ctx: ctx)
        }

        if ocrOnly {
            return InitialStereoVerificationRecord(
                verifiedAt: Date(),
                statusKind: "ok",
                warningMessage: nil,
                verticalRMSE: 0.0,
                disparityRangePercent: 0.0,
                isPseudoscopic: false,
                isStereoMismatch: false,
                autoWindowShiftX: 0.0,
                autoIsSwapped: false,
                autoMaskGuide: nil,
                ocrBottomCaption: ocrRec.bottomCaption,
                ocrTopCenter: ocrRec.topCenter,
                ocrLeftMargin: ocrRec.leftMargin,
                ocrRightMargin: ocrRec.rightMargin
            )
        }

        let res = StereoAlignmentEngine.executeAlignmentPipeline(
            lRGB: loaded.left,
            rRGB: loaded.right,
            width: loaded.width,
            height: loaded.height,
            useMask: config.useMask,
            useSaliency: config.useSaliency,
            keepAR: config.keepAR,
            colorMode: config.colorMode,
            colorEngine: .histogramFast,
            colorStrength: 1.0,
            releaseRAFTAfterInference: false,
            removeNoise: config.removeNoise,
            preserveArch: loaded.preservedArch,
            isCardSource: loaded.preservedArch || (loaded.mountContext != nil),
            mountContext: loaded.mountContext,
            renderer: config.renderer
        )

        let maskGuide: FolderMaskGuideOverride? = loaded.mountContext.map { ctx in
            let cw = Double(max(1, ctx.cardWidth))
            let ch = Double(max(1, ctx.cardHeight))
            return FolderMaskGuideOverride(
                boxL: InteractivePromptBox(
                    normMinX: Double(ctx.leftBox.x0) / cw,
                    normMinY: Double(ctx.leftBox.y0) / ch,
                    normMaxX: Double(ctx.leftBox.x1) / cw,
                    normMaxY: Double(ctx.leftBox.y1) / ch
                ),
                boxR: InteractivePromptBox(
                    normMinX: Double(ctx.rightBox.x0) / cw,
                    normMinY: Double(ctx.rightBox.y0) / ch,
                    normMaxX: Double(ctx.rightBox.x1) / cw,
                    normMaxY: Double(ctx.rightBox.y1) / ch
                ),
                topArchRatio: ctx.archParams.topRyRatio,
                botRoundRatio: ctx.archParams.botRyRatio
            )
        }

        switch res {
        case .failure(let err):
            return InitialStereoVerificationRecord(
                verifiedAt: Date(),
                statusKind: "error",
                warningMessage: "Alignment failed (\(err))",
                verticalRMSE: 0.0,
                disparityRangePercent: 0.0,
                isPseudoscopic: false,
                isStereoMismatch: false,
                autoWindowShiftX: 0.0,
                autoIsSwapped: false,
                autoMaskGuide: maskGuide,
                ocrBottomCaption: ocrRec.bottomCaption,
                ocrTopCenter: ocrRec.topCenter,
                ocrLeftMargin: ocrRec.leftMargin,
                ocrRightMargin: ocrRec.rightMargin
            )
        case .success(let out):
            let warnMsg = out.stereoQualityWarning
                ?? (out.salvageAdvisory.shouldShowSalvagePrompt
                    ? (out.salvageAdvisory.mismatchReasonText ?? String(localized: "Stereo Salvage Recommended"))
                    : nil)
            let statusKind = (warnMsg != nil) ? "warning" : "ok"
            let didAutoSwap = out.isPseudoscopicSuspected && config.autoSwapPseudoscopic
            let cacheSig = StereoPreviewCache.makeRecipeSignature(
                cardModeRaw: config.cardMode.rawValue,
                useCoreML: config.useCoreML,
                colorModeRaw: config.colorMode.rawValue,
                keepAR: config.keepAR,
                useMask: config.useMask,
                useSaliency: config.useSaliency,
                removeNoise: config.removeNoise,
                reconstructionKey: StereoReconstructionMode.trueStereo.storageKey,
                maskGuideOverride: nil
            )
            var cacheMeta = StereoPreviewCache.Metadata(
                width: out.prevCW,
                height: out.prevCH,
                windowShiftX: out.windowDecision.optimalShiftX,
                isSwapped: didAutoSwap,
                preservedArch: loaded.preservedArch,
                verticalRMSE: out.rectRes.verticalRMSEPixels,
                disparityRangePercent: out.dispRangePct,
                savedAt: Date(),
                recipeSignature: cacheSig
            )
            cacheMeta.applyMountContext(loaded.mountContext)
            StereoPreviewCache.save(
                folderURL: stdFolder,
                relKey: relKey,
                leftRGB: out.prevWarpedL,
                rightRGB: out.prevWarpedR,
                cardMask: out.prevWarpedCardMask,
                metadata: cacheMeta
            )
            return InitialStereoVerificationRecord(
                verifiedAt: Date(),
                statusKind: statusKind,
                warningMessage: warnMsg,
                verticalRMSE: out.rectRes.verticalRMSEPixels,
                disparityRangePercent: out.dispRangePct,
                isPseudoscopic: out.isPseudoscopicSuspected,
                isStereoMismatch: out.isStereoMismatchSuspected,
                autoWindowShiftX: out.windowDecision.optimalShiftX,
                autoIsSwapped: didAutoSwap,
                autoMaskGuide: maskGuide,
                ocrBottomCaption: ocrRec.bottomCaption,
                ocrTopCenter: ocrRec.topCenter,
                ocrLeftMargin: ocrRec.leftMargin,
                ocrRightMargin: ocrRec.rightMargin
            )
        }
    }
}
