import AppKit
import Combine
import CoreGraphics
import ImageIO
import StereoCore
import StereoStudioCore
import SwiftUI
import UniformTypeIdentifiers
import simd

/// .vstereo サイドカー・ViewStereo_Settings.json フォルダ設定・Recipe Undo/Redo アクション
extension ViewStereoViewModel {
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
}
