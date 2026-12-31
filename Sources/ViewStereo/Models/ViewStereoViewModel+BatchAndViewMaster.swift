import AppKit
import Combine
import CoreGraphics
import ImageIO
import StereoCore
import StereoStudioCore
import SwiftUI
import UniformTypeIdentifiers
import simd

/// View-Master リール操作・ブラウザ選択アクション・フォルダ一括整準バッチ
extension ViewStereoViewModel {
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
        suppressCompletionUI: Bool = false,
        archivalPreExtractOverride: Bool? = nil,
        llmServiceOverride: ViewStereoLLMService? = nil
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
        let rootForOCR = currentFolderRootURL() ?? targetDir
        let shouldPreExtractArchival = !verifyOnly
            && (archivalPreExtractOverride ?? ViewStereoSettings.shared.batchPreExtractArchivalMetadata)
        let baseCardConfig = makeCardMountConfig()
        let batchCardMode = stereoCardMode
        let batchUseCoreML = useCoreMLCardSegmentation
        let batchInterpretation = workspaceDefaultInputInterpretation
        let batchUseMask = usePersonMotionMask
        let batchUseSaliency = useAttentionSaliency
        let batchKeepAR = keepOriginalAspectRatio
        let batchColorMode = autoColorMode
        let batchColorEngine = effectiveAutoColorEngine
        let batchColorStrength = autoColorStrength
        let batchBaselineScale = stereoReconstructionMode.isDepthSynthesized ? 1.0 : stereoBaselineScale
        let batchRemoveNoise = workspaceDefaultRemoveUnilateralNoise
        let batchFrameStyle = frameStyle
        let batchExportLayout = exportLayout
        let batchExportImageFormat = exportImageFormat
        let batchIsSwapped = isSwapped
        let batchIsNegativeInverted = isNegativeInverted
        let batchAutoSwapPseudoscopic = ViewStereoSettings.shared.autoSwapPseudoscopic
        let batchSaveReportFlag = batchSaveReport
        let batchPreferredDepthEngine = ViewStereoSettings.shared.preferredDepthEngine
        let batchVirtualDepthBasePercent = virtualDepthBasePercent
        let batchDepthGamma = depthGamma
        let batchReleaseAIModels = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
        let batchEmbedArchival = ViewStereoSettings.shared.embedArchivalMetadataOnExport
        let batchWarningPolicySnapshot = batchWarningPolicy
        let batchRenderer = metalRenderer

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
            guard let self else { return }

            var didShutdownLLMInPrepass = false
            if shouldPreExtractArchival {
                let prepass = await self.runArchivalBatchPrepass(
                    items: items,
                    folder: rootForOCR,
                    cardMode: batchCardMode,
                    useCoreML: batchUseCoreML,
                    interpretation: batchInterpretation,
                    llmService: llmServiceOverride,
                    onProgress: { @MainActor [weak self] progress in
                    guard let self, self.activeBatchRunID == runID else { return }
                    switch progress {
                    case .scanningOCR(let idx, let total, let label):
                        self.batchCurrentFile = label
                        self.batchTotalCount = total
                        self.batchCompletedCount = idx
                        self.batchProgress = Double(idx) / Double(max(1, total))
                        self.statusMessage = String(
                            format: String(localized: "batch_phase1_ocr_progress_format"),
                            Int64(idx + 1),
                            Int64(total),
                            label
                        )
                    case .extractingLLM(let idx, let total, let label):
                        self.batchCurrentFile = label
                        self.batchTotalCount = total
                        self.batchCompletedCount = idx
                        self.batchProgress = Double(idx) / Double(max(1, total))
                        self.statusMessage = String(
                            format: String(localized: "batch_phase1_llm_progress_format"),
                            Int64(idx + 1),
                            Int64(total),
                            label
                        )
                    case .shuttingDownLLM:
                        self.statusMessage = String(localized: "batch_phase1_releasing_llm_status")
                    }
                })
                didShutdownLLMInPrepass = prepass.didStartLLMSession

                if prepass.wasCancelled || Task.isCancelled {
                    guard self.activeBatchRunID == runID else { return }
                    self.activeBatchRunID = nil
                    self.isBatchRunning = false
                    self.batchTask = nil
                    self.batchCurrentFile = ""
                    self.statusMessage = String(localized: "Batch processing cancelled.")
                    return
                }

                // Phase 2 開始に向けて進捗カウンタをリセット
                if self.activeBatchRunID == runID {
                    self.batchTotalCount = items.count
                    self.batchCompletedCount = 0
                    self.batchProgress = 0.0
                    self.batchCurrentFile = ""
                }
            }

            let config = StereoBatchProcessor.BatchRunConfiguration(
                items: items,
                outDir: outDir,
                verifyOnly: verifyOnly,
                suppressCompletionUI: suppressCompletionUI,
                warningPolicy: batchWarningPolicySnapshot,
                cardMode: batchCardMode,
                useCoreML: batchUseCoreML,
                interpretation: batchInterpretation,
                useMask: batchUseMask,
                useSaliency: batchUseSaliency,
                keepAR: batchKeepAR,
                colorMode: batchColorMode,
                colorEngine: batchColorEngine,
                colorStrength: batchColorStrength,
                baselineScale: batchBaselineScale,
                removeNoise: batchRemoveNoise,
                frameStyle: batchFrameStyle,
                exportLayout: batchExportLayout,
                exportImageFormat: batchExportImageFormat,
                isSwapped: batchIsSwapped,
                isNegativeInverted: batchIsNegativeInverted,
                autoSwapPseudoscopic: batchAutoSwapPseudoscopic,
                saveReport: batchSaveReportFlag,
                preferredDepthEngine: batchPreferredDepthEngine,
                virtualDepthBasePercent: batchVirtualDepthBasePercent,
                depthGamma: batchDepthGamma,
                releaseAIModelsAfterBatch: batchReleaseAIModels,
                baseCardConfig: baseCardConfig,
                defaultRestorationOptions: restOpts,
                defaultDetailOptions: detailOpts,
                defaultColorOptions: colorOpts,
                removeRedStampGlobal: removeRedStampGlobal,
                defaultRemoveRedStamp: removeStamp,
                rootForOCR: rootForOCR,
                folderSettingsSnapshot: self.folderSettingsMap,
                initialVerificationsSnapshot: self.initialVerificationsMap,
                archivalLLMSnapshot: self.archivalLLMMap,
                embedArchivalMetadataOnExport: batchEmbedArchival,
                skipInitialLLMEviction: didShutdownLLMInPrepass,
                cachedStatusesSnapshot: self.workspaceItemStatuses,
                renderer: batchRenderer
            )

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
