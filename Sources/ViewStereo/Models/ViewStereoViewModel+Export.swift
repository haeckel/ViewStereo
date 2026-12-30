import AppKit
import Combine
import CoreGraphics
import ImageIO
import os
import StereoCore
import StereoStudioCore
import SwiftUI
import UniformTypeIdentifiers
import simd

/// 単枚・Quick Export・調整レポート・Spatial Delivery・Send to Studio ハンドオフ接続
extension ViewStereoViewModel {
    /// 深度書き出し・Studio ハンドオフ経路で、事前に RAFT768 フル推論を走らせる必要があるか判定する。
    /// - 単眼 2D→3D 時: 不要（単眼深度マップを使用）。
    /// - Cross-Eye Patching 有効時: 2D 密フローが必須のため常に事前推論する。
    /// - 実写ステレオ深度のみが必要かつ WAFT-Stereo が優先実行される場合:
    ///   事前 RAFT 推論をスキップし、既存の `cachedRAFTFlow` のみ Gate 1 へ渡す（RAFT 二重実行を回避）。
    nonisolated static func shouldPrefetchRAFTFlowForDepthPath(
        needsDepth: Bool,
        needsCrossEye: Bool,
        isDepthSynthesized: Bool,
        preference: StereoDepthEnginePreference = ViewStereoSettings.currentStereoDepthEnginePreference(),
        isWAFTInstalled: Bool = StudioStereoDepthModel.waftStereoDAv2S640FP16.isInstalled(preferredAppFolder: "ViewStereo")
    ) -> Bool {
        if isDepthSynthesized {
            return false
        }
        if needsCrossEye {
            return true
        }
        guard needsDepth else {
            return false
        }
        return !ViewStereoSettings.resolveShouldPreferWAFTStereo(
            preference: preference,
            isWAFTInstalled: isWAFTInstalled
        )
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

            let shouldPrefetchRAFT = Self.shouldPrefetchRAFTFlowForDepthPath(
                needsDepth: true,
                needsCrossEye: !crossEyeOpts.isIdentity,
                isDepthSynthesized: isDepthSynth
            )
            let cachedFlowForHandoff: CachedStereoRAFTFlow? = shouldPrefetchRAFT
                ? await self.resolveOrEstimateRAFTFlowForCurrentAlignedPair(releaseAfterInference: releaseAIModels)
                : (isDepthSynth ? nil : self.cachedRAFTFlow)
            let flowToUse = cachedFlowForHandoff?.flow
            let flowDeltaTx = cachedFlowForHandoff.map { shiftX - $0.refWindowShiftX } ?? 0.0
            let fallbackNoticeLock = OSAllocatedUnfairLock<String?>(initialState: nil)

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
                        releaseRAFTAfterInference: releaseAIModels,
                        onDepthFallbackNotice: { reason in
                            fallbackNoticeLock.withLock { $0 = reason }
                        }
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
                let fallbackSuffix = fallbackNoticeLock.withLock { $0 != nil }
                    ? String(localized: "stereo_depth_raft_fallback_suffix")
                    : ""
                statusMessage = opened
                    ? String(format: String(localized: "Sent to %@ (%@)"), target.displayName, title) + fallbackSuffix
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
                let shouldPrefetchRAFT = Self.shouldPrefetchRAFTFlowForDepthPath(
                    needsDepth: needsDepth,
                    needsCrossEye: !crossEyeOpts.isIdentity,
                    isDepthSynthesized: isDepthSynth
                )
                let cachedFlowForExport: CachedStereoRAFTFlow? = shouldPrefetchRAFT
                    ? await self.resolveOrEstimateRAFTFlowForCurrentAlignedPair(releaseAfterInference: releaseRAFT)
                    : self.cachedRAFTFlow
                let flowToUse = cachedFlowForExport?.flow
                let flowDeltaTx = cachedFlowForExport.map { self.windowShiftX - $0.refWindowShiftX } ?? 0.0
                let fallbackNoticeLock = OSAllocatedUnfairLock<String?>(initialState: nil)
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
                        onDepthFallbackNotice: { reason in
                            fallbackNoticeLock.withLock { $0 = reason }
                        },
                        to: url
                    )
                }.value
                isProcessing = false
                let fallbackSuffix = fallbackNoticeLock.withLock { $0 != nil }
                    ? String(localized: "stereo_depth_raft_fallback_suffix")
                    : ""
                statusMessage = ok
                    ? "Saved \(url.lastPathComponent)\(fallbackSuffix)"
                    : "Failed to save \(url.lastPathComponent)."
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
            let shouldPrefetchRAFT = Self.shouldPrefetchRAFTFlowForDepthPath(
                needsDepth: needsDepth,
                needsCrossEye: !crossEyeOpts.isIdentity,
                isDepthSynthesized: isDepthSynth
            )
            let cachedFlowForExport: CachedStereoRAFTFlow? = shouldPrefetchRAFT
                ? await self.resolveOrEstimateRAFTFlowForCurrentAlignedPair(releaseAfterInference: releaseRAFT)
                : self.cachedRAFTFlow
            let flowToUse = cachedFlowForExport?.flow
            let flowDeltaTx = cachedFlowForExport.map { self.windowShiftX - $0.refWindowShiftX } ?? 0.0
            let fallbackNoticeLock = OSAllocatedUnfairLock<String?>(initialState: nil)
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
                        onDepthFallbackNotice: { reason in
                            fallbackNoticeLock.withLock { $0 = reason }
                        },
                        to: outURL
                    )
                }.value
            }
            isProcessing = false
            if ok {
                let fallbackSuffix = fallbackNoticeLock.withLock { $0 != nil }
                    ? String(localized: "stereo_depth_raft_fallback_suffix")
                    : ""
                statusMessage = "Quick exported \(base) → \(baseDir.lastPathComponent)/\(fallbackSuffix)"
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
        let shouldPrefetchRAFT = Self.shouldPrefetchRAFTFlowForDepthPath(
            needsDepth: needsDepth,
            needsCrossEye: !crossEyeOpts.isIdentity,
            isDepthSynthesized: isDepthSynth
        )
        let cachedFlowForExport: CachedStereoRAFTFlow? = shouldPrefetchRAFT
            ? await self.resolveOrEstimateRAFTFlowForCurrentAlignedPair(releaseAfterInference: releaseRAFT)
            : self.cachedRAFTFlow
        let flowToUse = cachedFlowForExport?.flow
        let flowDeltaTx = cachedFlowForExport.map { self.windowShiftX - $0.refWindowShiftX } ?? 0.0
        let fallbackNoticeLock = OSAllocatedUnfairLock<String?>(initialState: nil)

        let items = try await StereoExportCoordinator.exportSingleDeliveryItems(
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
            releaseRAFTAfterInference: releaseRAFT,
            onDepthFallbackNotice: { reason in
                fallbackNoticeLock.withLock { $0 = reason }
            }
        )
        if fallbackNoticeLock.withLock({ $0 != nil }) {
            statusMessage = String(localized: "stereo_depth_raft_fallback_notice")
        }
        return items
    }

    // MARK: - Multiview Export (Smooth Wiggle GIF / Looking Glass Quilt / Lenticular)

    /// WAFT-Stereo 2 パス LRC（優先）または RAFT768（フォールバック）から多視点合成用視差フィールドを構築する
    private func resolveMultiviewRebaselineField(
        width: Int,
        height: Int,
        releaseAIModels: Bool
    ) async -> StudioRAFTRebaselineField? {
        let swapped = isSwapped
        let curTx = windowShiftX
        let mask = activeCardMask

        if let waftCached = await resolveOrEstimateWAFTBidirectionalForCurrentAlignedPair(releaseAfterInference: releaseAIModels),
           waftCached.result.isReliable {
            let dtx = curTx - waftCached.refWindowShiftX
            return await Task.detached(priority: .userInitiated) {
                StudioRAFTRebaseliner.prepareField(
                    waftBidirectional: waftCached.result,
                    width: width,
                    height: height,
                    isSwapped: swapped,
                    shiftDeltaX: dtx,
                    cardMask: mask
                )
            }.value
        }

        if let raftCached = await resolveOrEstimateRAFTFlowForCurrentAlignedPair(releaseAfterInference: releaseAIModels) {
            let dtx = curTx - raftCached.refWindowShiftX
            return await Task.detached(priority: .userInitiated) {
                StudioRAFTRebaseliner.prepareField(
                    flow: raftCached.flow,
                    width: width,
                    height: height,
                    isSwapped: swapped,
                    shiftDeltaX: dtx,
                    cardMask: mask
                )
            }.value
        }

        return nil
    }

    /// L〜R 間を滑らかに多視点補間したスーパースムーズ・ウィグルグラム（GIF）を書き出す
    func exportSmoothWiggleGIF(steps: Int = 6) {
        guard hasLoadedImages, !isProcessing else { return }
        let base = leftURL?.deletingPathExtension().lastPathComponent ?? "ViewStereo"
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.gif]
        panel.nameFieldStringValue = "\(base)_SmoothWiggle.gif"
        guard panel.runModal() == .OK, let outURL = panel.url else { return }

        let releaseAI = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
        isProcessing = true
        statusMessage = String(localized: "Generating Smooth Wiggle GIF...")

        Task {
            defer { isProcessing = false }
            if isAligned {
                _ = await ensureFullResAlignedSynced()
            }
            guard let lRaw = activeLeftRGB, let rRaw = activeRightRGB else {
                statusMessage = String(localized: "Export failed: No active image.")
                return
            }
            let w = activeWidth
            let h = activeHeight
            let dispL = isSwapped ? rRaw : lRaw
            let dispR = isSwapped ? lRaw : rRaw
            let maskForExport = activeCardMask

            guard let field = await resolveMultiviewRebaselineField(width: w, height: h, releaseAIModels: releaseAI),
                  field.isReliable else {
                statusMessage = String(localized: "Multiview export failed: Disparity field unavailable.")
                return
            }

            let res: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    try StereoMultiviewExporter.exportSmoothWiggleGIF(
                        leftRGB: dispL,
                        rightRGB: dispR,
                        width: w,
                        height: h,
                        field: field,
                        to: outURL,
                        cardAlphaMask: maskForExport,
                        steps: steps
                    )
                    return .success(())
                } catch {
                    return .failure(error)
                }
            }.value

            switch res {
            case .success:
                statusMessage = String(format: String(localized: "Exported Smooth Wiggle GIF: %@"), outURL.lastPathComponent)
            case .failure(let error):
                statusMessage = String(format: String(localized: "Export failed: %@"), error.localizedDescription)
            }
        }
    }

    /// Looking Glass Studio 互換 Quilt PNG（例: 5x9 = 45 視点）を書き出す
    func exportLookingGlassQuiltPNG(cols: Int = 5, rows: Int = 9) {
        guard hasLoadedImages, !isProcessing else { return }
        let base = leftURL?.deletingPathExtension().lastPathComponent ?? "ViewStereo"
        let aspect = activeHeight > 0 ? Double(activeWidth) / Double(activeHeight) : 1.0
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = String(format: "%@_qs%dx%da%.2f.png", base, cols, rows, aspect)
        guard panel.runModal() == .OK, let outURL = panel.url else { return }

        let releaseAI = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
        isProcessing = true
        statusMessage = String(format: String(localized: "Generating Looking Glass Quilt (%dx%d)..."), cols, rows)

        Task {
            defer { isProcessing = false }
            if isAligned {
                _ = await ensureFullResAlignedSynced()
            }
            guard let lRaw = activeLeftRGB, let rRaw = activeRightRGB else {
                statusMessage = String(localized: "Export failed: No active image.")
                return
            }
            let w = activeWidth
            let h = activeHeight
            let dispL = isSwapped ? rRaw : lRaw
            let dispR = isSwapped ? lRaw : rRaw
            let maskForExport = activeCardMask

            guard let field = await resolveMultiviewRebaselineField(width: w, height: h, releaseAIModels: releaseAI),
                  field.isReliable else {
                statusMessage = String(localized: "Multiview export failed: Disparity field unavailable.")
                return
            }

            let res: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    try StereoMultiviewExporter.exportLookingGlassQuiltPNG(
                        leftRGB: dispL,
                        rightRGB: dispR,
                        width: w,
                        height: h,
                        field: field,
                        to: outURL,
                        cardAlphaMask: maskForExport,
                        cols: cols,
                        rows: rows
                    )
                    return .success(())
                } catch {
                    return .failure(error)
                }
            }.value

            switch res {
            case .success:
                statusMessage = String(format: String(localized: "Exported Quilt PNG: %@"), outURL.lastPathComponent)
            case .failure(let error):
                statusMessage = String(format: String(localized: "Export failed: %@"), error.localizedDescription)
            }
        }
    }

    /// レンチキュラー印刷用の多眼連番 PNG をフォルダへ書き出す
    func exportLenticularViews(viewCount: Int = 12) {
        guard hasLoadedImages, !isProcessing else { return }
        let base = leftURL?.deletingPathExtension().lastPathComponent ?? "ViewStereo"
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Export Here")
        guard panel.runModal() == .OK, let dirURL = panel.url else { return }

        let targetDir = dirURL.appendingPathComponent("\(base)_Lenticular_\(viewCount)views", isDirectory: true)
        let releaseAI = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
        isProcessing = true
        statusMessage = String(format: String(localized: "Generating %d Lenticular Views..."), viewCount)

        Task {
            defer { isProcessing = false }
            if isAligned {
                _ = await ensureFullResAlignedSynced()
            }
            guard let lRaw = activeLeftRGB, let rRaw = activeRightRGB else {
                statusMessage = String(localized: "Export failed: No active image.")
                return
            }
            let w = activeWidth
            let h = activeHeight
            let dispL = isSwapped ? rRaw : lRaw
            let dispR = isSwapped ? lRaw : rRaw
            let maskForExport = activeCardMask

            guard let field = await resolveMultiviewRebaselineField(width: w, height: h, releaseAIModels: releaseAI),
                  field.isReliable else {
                statusMessage = String(localized: "Multiview export failed: Disparity field unavailable.")
                return
            }

            let res: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    try StereoMultiviewExporter.exportLenticularSequence(
                        leftRGB: dispL,
                        rightRGB: dispR,
                        width: w,
                        height: h,
                        field: field,
                        to: targetDir,
                        baseName: base,
                        cardAlphaMask: maskForExport,
                        viewCount: viewCount
                    )
                    return .success(())
                } catch {
                    return .failure(error)
                }
            }.value

            switch res {
            case .success:
                statusMessage = String(format: String(localized: "Exported %d Lenticular Views: %@"), viewCount, targetDir.lastPathComponent)
            case .failure(let error):
                statusMessage = String(format: String(localized: "Export failed: %@"), error.localizedDescription)
            }
        }
    }
}
