import Foundation
import StereoCore
import StereoStudioCore
import UniformTypeIdentifiers

/// 単体・バッチ・Spatial Delivery・Send to Studio の出力バッファ構築、レポート生成、ステージング書き出しを担当する非 UI コーディネータ
enum StereoExportCoordinator {

    // MARK: - Archival Metadata Resolution (Single Source of Truth)

    /// 書き出し時に埋め込む `VersoArchivalMetadata?` を決定論的に解決する単一真実ソース。
    /// - `embedEnabled == false` のときは常に `nil`（従来互換の書き出し）
    /// - 優先順位: 手動確定（`items/<itemHash>.json`）> AI 自動抽出キャッシュ（`auto/<itemHash>.json`）> `nil`
    static func resolvedArchivalMetadataForExport(
        embedEnabled: Bool,
        manualOverride: VersoArchivalMetadata?,
        cachedRecord: ArchivalLLMCacheRecord?
    ) -> VersoArchivalMetadata? {
        guard embedEnabled else { return nil }
        if let manualOverride {
            return manualOverride
        }
        return cachedRecord?.metadata
    }

    /// フォルダ内の特定アイテム（`relKey`）に対するアーカイブメタデータを解決する。
    /// バッチ処理で他アイテムや現在プレビュー中のアクティブ項目のメタデータが混入しないよう、
    /// 必ず対象アイテム固有の `relKey` からのみ `items/` → `auto/` を引く。
    static func resolvedArchivalMetadataForExport(
        relKey: String?,
        embedEnabled: Bool,
        folderSettings: [String: FolderItemSettings],
        archivalLLM: [String: ArchivalLLMCacheRecord]
    ) -> VersoArchivalMetadata? {
        guard embedEnabled, let relKey, !relKey.isEmpty else { return nil }
        return resolvedArchivalMetadataForExport(
            embedEnabled: true,
            manualOverride: folderSettings[relKey]?.archivalMetadataOverride,
            cachedRecord: archivalLLM[relKey]
        )
    }

    /// 単一ファイル書き出し時のレイアウト別サフィックス・拡張子・配信種別・UTType 仕様
    struct SingleFileExportSpec: Equatable, Sendable {
        let suffix: String
        let fileExtension: String
        let allowedContentTypes: [UTType]
        let deliveryKind: SpatialDeliverableKind
    }

    static func singleFileSpec(
        layout: StereoExportLayout,
        imageFormat: StereoExportImageFormat
    ) -> SingleFileExportSpec {
        let ext = imageFormat.fileExtension
        let imgUT = imageFormat.utType
        switch layout {
        case .twoD:
            return SingleFileExportSpec(suffix: "_2D", fileExtension: ext, allowedContentTypes: [imgUT], deliveryKind: .image)
        case .sbs:
            return SingleFileExportSpec(suffix: "_SBS", fileExtension: ext, allowedContentTypes: [imgUT], deliveryKind: .image)
        case .lrrl:
            return SingleFileExportSpec(suffix: "_LRRL", fileExtension: ext, allowedContentTypes: [imgUT], deliveryKind: .image)
        case .dubois:
            return SingleFileExportSpec(suffix: "_Dubois", fileExtension: ext, allowedContentTypes: [imgUT], deliveryKind: .image)
        case .colorAnaglyph:
            return SingleFileExportSpec(suffix: "_ColorAnaglyph", fileExtension: ext, allowedContentTypes: [imgUT], deliveryKind: .image)
        case .grayAnaglyph:
            return SingleFileExportSpec(suffix: "_GrayAnaglyph", fileExtension: ext, allowedContentTypes: [imgUT], deliveryKind: .image)
        case .polarized:
            return SingleFileExportSpec(suffix: "_Polarized", fileExtension: ext, allowedContentTypes: [imgUT], deliveryKind: .image)
        case .stereoviewCard:
            return SingleFileExportSpec(suffix: "_Card", fileExtension: ext, allowedContentTypes: [imgUT], deliveryKind: .image)
        case .spatialPhoto:
            return SingleFileExportSpec(suffix: "_Spatial", fileExtension: "heic", allowedContentTypes: [.heic], deliveryKind: .spatialPhoto)
        case .mpo:
            let mpoTypes: [UTType] = UTType(filenameExtension: "mpo").map { [$0] } ?? [.jpeg]
            return SingleFileExportSpec(suffix: "", fileExtension: "mpo", allowedContentTypes: mpoTypes, deliveryKind: .image)
        case .depthMap16:
            return SingleFileExportSpec(suffix: "_depth", fileExtension: "png", allowedContentTypes: [.png], deliveryKind: .image)
        case .rgbd:
            return SingleFileExportSpec(suffix: "_rgbd", fileExtension: "png", allowedContentTypes: [.png], deliveryKind: .image)
        case .separateLR:
            return SingleFileExportSpec(suffix: "", fileExtension: ext, allowedContentTypes: [imgUT], deliveryKind: .image)
        }
    }

    // MARK: - Adjustment Report Formatting

    /// 単体画像の調整レポート（`_adj.txt`）テキストを生成する
    static func formatSingleAlignmentReport(
        leftPath: String,
        rightPath: String,
        imageWidth: Int,
        imageHeight: Int,
        croppedWidth: Int,
        croppedHeight: Int,
        matchCount: Int,
        inlierCount: Int,
        verticalRMSE: Double,
        windowShiftX: Double,
        autoOptimalShiftX: Double,
        isSwapped: Bool,
        stereoReportText: String,
        rectResult: RectificationResult
    ) -> String {
        let params = rectResult.params
        return """
        ViewStereo Alignment Report
        Left File       : \(leftPath)
        Right File      : \(rightPath)
        Original Size   : \(imageWidth) x \(imageHeight)
        Cropped Size    : \(croppedWidth) x \(croppedHeight)
        Matches / Inliers: \(matchCount) / \(inlierCount)
        Vertical RMSE   : \(String(format: "%.4f px", verticalRMSE))
        Window Shift X  : \(String(format: "%.3f px (Auto: %.3f px)", windowShiftX, autoOptimalShiftX))
        Auto-Swap       : \(isSwapped ? "Applied (Left <-> Right swapped for pseudoscopic correction)" : "None")
        Stereo Status   : \(stereoReportText)
        Log Scale (u_s) : \(params.logScale)
        Roll L / R (rad): \(params.rollL) / \(params.rollR)
        Keystone H L/R  : \(params.keystoneXL) / \(params.keystoneXR)
        Keystone V (k_y): \(params.keystoneY)
        Shift V (t_y)   : \(params.shiftY)
        """
    }

    /// バッチ処理用の調整レポートテキストを生成する
    static func formatBatchReport(
        item: StereoBatchItem,
        srcWidth: Int,
        srcHeight: Int,
        outputWidth: Int,
        outputHeight: Int,
        isSwapped: Bool,
        alignmentOutput out: StereoAlignmentEngine.Output?
    ) -> String {
        if let out {
            let p = out.rectRes.params
            return """
            ViewStereo Batch Alignment Report
            Left File       : \(item.leftURL.path)
            Right File      : \(item.rightURL?.path ?? item.leftURL.path)
            Original Size   : \(srcWidth) x \(srcHeight)
            Cropped Size    : \(outputWidth) x \(outputHeight)
            Matches / Inliers: \(out.matches.count) / \(out.rectRes.inlierCount)
            Vertical RMSE   : \(String(format: "%.4f px", out.rectRes.verticalRMSEPixels))
            Window Shift X  : \(String(format: "%.3f px", out.windowDecision.optimalShiftX))
            Auto-Swap       : \(isSwapped ? "Applied (Left <-> Right swapped for pseudoscopic correction)" : "None")
            Stereo Status   : \(out.stereoReportText)
            Log Scale (u_s) : \(p.logScale)
            Roll L / R (rad): \(p.rollL) / \(p.rollR)
            Keystone H L/R  : \(p.keystoneXL) / \(p.keystoneXR)
            Keystone V (k_y): \(p.keystoneY)
            Shift V (t_y)   : \(p.shiftY)
            """
        } else {
            return """
            ViewStereo Batch 2D-3D Conversion Report
            Source File     : \(item.leftURL.path)
            Original Size   : \(srcWidth) x \(srcHeight)
            Output Size     : \(outputWidth) x \(outputHeight)
            Mode            : AI Depth 2D-to-3D Conversion (_2D3D)
            """
        }
    }

    // MARK: - Send to Studio Handoff Staging

    /// `windowShiftX` からハンドオフ用の正規化ゼロ視差面（`0.0 ... 1.0`）を算出する
    static func normalizedZeroDisparityPlane(windowShiftX: Double) -> Double {
        max(0.0, min(1.0, 0.5 + (windowShiftX / 100.0)))
    }

    /// 共有ステージングディレクトリへ他 StereoStudio アプリ向けハンドオフパッケージを書き出す
    static func writeStudioHandoffPackage(
        primaryRGB: [UInt8],
        width: Int,
        height: Int,
        title: String,
        windowShiftX: Double,
        isDepthSynthesized: Bool,
        depthValues: [Float]? = nil,
        zeroDisparityPlaneOverride: Double? = nil,
        depthSourceLabel: String? = nil,
        stagingRootURL: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> (id: String, directoryURL: URL) {
        guard let cgImage = StereoImageIO.makeCGImage(from: primaryRGB, width: width, height: height) else {
            throw StudioHandoffError.colorEncodingFailed
        }
        let zeroPlane = zeroDisparityPlaneOverride ?? normalizedZeroDisparityPlane(windowShiftX: windowShiftX)
        let modeLabel = isDepthSynthesized ? "2D3D" : "StereoPair"
        var meta: [String: String] = ["mode": modeLabel]
        if let depthSourceLabel {
            meta["depthSource"] = depthSourceLabel
        }
        let validDepth = (depthValues?.count == width * height) ? depthValues : nil
        return try StudioHandoffManager.writePackage(
            sourceApp: "ViewStereo",
            sourceTitle: title,
            colorImage: cgImage,
            depthValues: validDepth,
            depthConvention: .disparityNearHigh,
            zeroDisparityPlane: zeroPlane,
            includeRGBDSideBySide: false,
            metadata: meta,
            stagingRootURL: stagingRootURL,
            fileManager: fileManager
        )
    }

    /// Send to Studio（Handoff）向けに、物理 L/R 復元パイプライン（トーン・デブラー・AI 彩色・赤スタンプ除去・Cross-Eye Patching）、
    /// 16-bit 深度生成、および WYSIWYG アーチマスク（`.keepArchBlack` 時のみ黒塗り・`.cropInner` 時は `nil`）を
    /// 同一座標系・同一解像度（1 px のズレなし）で実行してステージングへ書き出す。
    static func renderAndWriteStudioHandoffPackage(
        physicalLeftRGB: [UInt8],
        physicalRightRGB: [UInt8],
        width: Int,
        height: Int,
        title: String,
        windowShiftX: Double,
        isSwapped: Bool,
        isDepthSynthesized: Bool,
        cardAlphaMask: [UInt8]? = nil,
        restorationOptions: VintageRestorationOptions = VintageRestorationOptions(),
        detailOptions: StereoDetailRestorationOptions = StereoDetailRestorationOptions(),
        colorOptions: StereoColorizationOptions = StereoColorizationOptions(),
        removeRedStamp: Bool = false,
        crossEyeOptions: StereoCrossEyePatchOptions = StereoCrossEyePatchOptions(),
        isNegativeInverted: Bool = false,
        precomputedDepthValues: [Float]? = nil,
        precomputedDepthW: Int = 0,
        precomputedDepthH: Int = 0,
        raftFlow: StudioRAFTFlowResult? = nil,
        raftShiftDeltaX: Double = 0.0,
        releaseRAFTAfterInference: Bool = false,
        onDepthFallbackNotice: ((String) -> Void)? = nil,
        stagingRootURL: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> (id: String, directoryURL: URL) {
        let (dispL, dispR) = preparePhysicalStereoBuffersForExport(
            left: physicalLeftRGB,
            right: physicalRightRGB,
            width: width,
            height: height,
            isSwapped: isSwapped,
            isNegativeInverted: isNegativeInverted,
            restorationOptions: restorationOptions,
            detailOptions: detailOptions,
            colorOptions: colorOptions,
            removeRedStamp: removeRedStamp,
            crossEyeOptions: crossEyeOptions,
            cardAlphaMask: cardAlphaMask,
            raftFlow: raftFlow,
            raftShiftDeltaX: raftShiftDeltaX
        )
        let guidePrimaryRGB = isSwapped ? dispR : dispL
        let resolvedDepth = resolveFullResDepthForExportOrHandoff(
            physicalLeftRGB: physicalLeftRGB,
            physicalRightRGB: physicalRightRGB,
            guidePrimaryRGB: guidePrimaryRGB,
            width: width,
            height: height,
            isSwapped: isSwapped,
            cardAlphaMask: cardAlphaMask,
            precomputedDepthValues: precomputedDepthValues,
            precomputedDepthW: precomputedDepthW,
            precomputedDepthH: precomputedDepthH,
            raftFlow: raftFlow,
            raftShiftDeltaX: raftShiftDeltaX,
            releaseRAFTAfterInference: releaseRAFTAfterInference,
            onFallbackNotice: onDepthFallbackNotice
        )
        var sendRGB = guidePrimaryRGB
        if let mask = cardAlphaMask, mask.count >= width * height {
            StereoCardSegmenter.applyAlphaMaskBlack(&sendRGB, alpha: mask, width: width, height: height)
        }
        return try writeStudioHandoffPackage(
            primaryRGB: sendRGB,
            width: width,
            height: height,
            title: title,
            windowShiftX: windowShiftX,
            isDepthSynthesized: isDepthSynthesized,
            depthValues: resolvedDepth?.depthValues,
            zeroDisparityPlaneOverride: resolvedDepth?.zeroDisparityPlane,
            depthSourceLabel: resolvedDepth?.sourceLabel,
            stagingRootURL: stagingRootURL,
            fileManager: fileManager
        )
    }

    // MARK: - 16-bit Depth & RGB+D Resolution Helper

    /// 単眼 2D→3D の既存深度配列を目標解像度へバイリニア整形する
    static func resampleDisparityMapBilinear(
        _ src: [Float],
        srcW: Int,
        srcH: Int,
        dstW: Int,
        dstH: Int
    ) -> [Float]? {
        guard srcW > 0, srcH > 0, dstW > 0, dstH > 0, src.count >= srcW * srcH else { return nil }
        if srcW == dstW && srcH == dstH {
            return Array(src.prefix(dstW * dstH))
        }
        var out = [Float](repeating: 0, count: dstW * dstH)
        let sx = Float(srcW) / Float(dstW)
        let sy = Float(srcH) / Float(dstH)
        let maxX = Float(srcW - 1)
        let maxY = Float(srcH - 1)
        for y in 0..<dstH {
            let fy = min(maxY, max(0, (Float(y) + 0.5) * sy - 0.5))
            let y0 = Int(floor(fy))
            let y1 = min(srcH - 1, y0 + 1)
            let wy = fy - Float(y0)
            let r0 = y0 * srcW
            let r1 = y1 * srcW
            let dstRow = y * dstW
            for x in 0..<dstW {
                let fx = min(maxX, max(0, (Float(x) + 0.5) * sx - 0.5))
                let x0 = Int(floor(fx))
                let x1 = min(srcW - 1, x0 + 1)
                let wx = fx - Float(x0)
                let v00 = src[r0 + x0]
                let v10 = src[r0 + x1]
                let v01 = src[r1 + x0]
                let v11 = src[r1 + x1]
                let top = v00 + (v10 - v00) * wx
                let bot = v01 + (v11 - v01) * wx
                out[dstRow + x] = min(1.0, max(0.0, top + (bot - top) * wy))
            }
        }
        return out
    }

    /// 書き出しまたは Studio Handoff 用のフル解像度深度配列（`.disparityNearHigh`: 白＝近・黒＝遠）を解決する。
    /// - 単眼 2D→3D 時（`precomputedDepthValues != nil`）はステレオ推定を走らせず既存単眼深度を整形。
    /// - 実写ステレオ時は設定（`VS.stereoDepthEngine`）と導入状態に応じて `WAFT-Stereo` を優先実行し、
    ///   未導入・OFF・Gate 1〜3 異常検知・推論失敗時は自動的に現行 `RAFT768` へシームレス・フォールバックする。
    static func resolveFullResDepthForExportOrHandoff(
        physicalLeftRGB: [UInt8],
        physicalRightRGB: [UInt8],
        guidePrimaryRGB: [UInt8],
        width: Int,
        height: Int,
        isSwapped: Bool,
        cardAlphaMask: [UInt8]?,
        precomputedDepthValues: [Float]? = nil,
        precomputedDepthW: Int = 0,
        precomputedDepthH: Int = 0,
        raftFlow: StudioRAFTFlowResult? = nil,
        raftShiftDeltaX: Double = 0.0,
        releaseRAFTAfterInference: Bool = false,
        stereoDepthPreference: StereoDepthEnginePreference = ViewStereoSettings.currentStereoDepthEnginePreference(),
        waftInstalledOverride: Bool? = nil,
        waftEstimatorOverride: ((_ leftRGB: [UInt8], _ rightRGB: [UInt8], _ width: Int, _ height: Int, _ options: StudioWAFTStereoOptions) throws -> StudioWAFTStereoResult)? = nil,
        onFallbackNotice: ((String) -> Void)? = nil
    ) -> (depthValues: [Float], zeroDisparityPlane: Double?, sourceLabel: String)? {
        if let pre = precomputedDepthValues, precomputedDepthW > 0, precomputedDepthH > 0,
           let resampled = resampleDisparityMapBilinear(pre, srcW: precomputedDepthW, srcH: precomputedDepthH, dstW: width, dstH: height) {
            return (resampled, nil, "MonocularDepth")
        }

        let waftModel = StudioStereoDepthModel.waftStereoDAv2S640FP16
        let waftInstalled = waftInstalledOverride ?? waftModel.isInstalled(preferredAppFolder: "ViewStereo")
        let shouldTryWAFT = ViewStereoSettings.resolveShouldPreferWAFTStereo(
            preference: stereoDepthPreference,
            isWAFTInstalled: waftInstalled
        )

        if shouldTryWAFT {
            if waftEstimatorOverride == nil {
                ViewStereoLLMService.evictSharedForHeavyWorkloadIfNeeded(estimatedBytes: 650 * 1024 * 1024)
            }
            // isSwapped == true 時は表示左眼＝物理 R、表示右眼＝物理 L として推論し、guidePrimaryRGB 座標と一致させる。
            // 入力の physicalLeft/Right は既に最新 windowShiftX 適用済みのため、Refiner へは shiftDeltaX = 0.0 を渡して二重シフトを防ぐ。
            let waftLeft = isSwapped ? physicalRightRGB : physicalLeftRGB
            let waftRight = isSwapped ? physicalLeftRGB : physicalRightRGB
            let waftOptions = StudioWAFTStereoOptions(
                releaseAfterInference: releaseRAFTAfterInference,
                existingRAFTFlowForDYGuard: raftFlow,
                cardMask: cardAlphaMask,
                cardMaskWidth: cardAlphaMask != nil ? width : 0,
                cardMaskHeight: cardAlphaMask != nil ? height : 0
            )
            do {
                let waftResult: StudioWAFTStereoResult
                if let customEstimator = waftEstimatorOverride {
                    waftResult = try customEstimator(waftLeft, waftRight, width, height, waftOptions)
                } else {
                    waftResult = try StudioWAFTStereoEngine.shared.estimateDisparity(
                        leftRGB: waftLeft,
                        rightRGB: waftRight,
                        width: width,
                        height: height,
                        model: waftModel,
                        preferredAppFolder: "ViewStereo",
                        options: waftOptions
                    )
                }

                if waftResult.isReliable,
                   let refined = StudioWAFTStereoDepthRefiner.refine(
                       guidePrimaryRGB: guidePrimaryRGB,
                       width: width,
                       height: height,
                       waftResult: waftResult,
                       cardMask: cardAlphaMask,
                       shiftDeltaX: 0.0
                   ) {
                    NSLog(
                        "[StereoExportCoordinator] WAFT-Stereo depth ready (%.1fms + refine %.1fms, units=%@, shift=%d, retry=%d)",
                        waftResult.elapsedMs,
                        refined.elapsedMs,
                        waftResult.diagnostics.usedComputeUnitsLabel,
                        waftResult.diagnostics.appliedShiftBucket,
                        waftResult.diagnostics.usedRetryShift ? 1 : 0
                    )
                    return (refined.disparityNearHigh, refined.zeroDisparityPlane, "WAFT-Stereo")
                }

                let reason = waftResult.diagnostics.unreliableReason ?? "Refinement failed"
                NSLog("[StereoExportCoordinator] WAFT-Stereo unreliable (%@); falling back to RAFT768.", reason)
                onFallbackNotice?(reason)
            } catch {
                let reason = error.localizedDescription
                NSLog("[StereoExportCoordinator] WAFT-Stereo inference failed (%@); falling back to RAFT768.", reason)
                onFallbackNotice?(reason)
            }
        }

        let resolvedFlow: StudioRAFTFlowResult
        if let existing = raftFlow {
            resolvedFlow = existing
        } else {
            guard let modelsDir = StereoRAFTColorMatcher.resolveRAFTModelsDirectory() else {
                NSLog("[StereoExportCoordinator] RAFT768 bundle not found; cannot generate stereo depth map.")
                return nil
            }
            ViewStereoLLMService.evictSharedForHeavyWorkloadIfNeeded(estimatedBytes: 600 * 1024 * 1024)
            do {
                resolvedFlow = try StudioRAFTFlowEngine.shared.estimateFlow(
                    leftRGB: physicalLeftRGB,
                    rightRGB: physicalRightRGB,
                    width: width,
                    height: height,
                    modelsDirectory: modelsDir,
                    options: StudioRAFTFlowOptions(
                        iterations: 12,
                        computeUnits: .all,
                        bidirectional: true,
                        releaseAfterInference: releaseRAFTAfterInference
                    )
                )
            } catch {
                NSLog("[StereoExportCoordinator] On-demand RAFT flow failed for depth export: %@", error.localizedDescription)
                return nil
            }
        }

        guard let depthRes = StudioRAFTDepthMapGenerator.generate(
            guidePrimaryRGB: guidePrimaryRGB,
            width: width,
            height: height,
            flow: resolvedFlow,
            cardMask: cardAlphaMask,
            isSwapped: isSwapped,
            shiftDeltaX: raftShiftDeltaX
        ) else {
            return nil
        }
        return (depthRes.disparityNearHigh, depthRes.zeroDisparityPlane, "RAFT")
    }

    // MARK: - Spatial Delivery Collection & Single Export

    /// 一時バッチ出力ディレクトリから Spatial Delivery 対象アイテムのみを収集し不要ファイルを削除する
    static func collectDeliveryItems(
        in sessionDir: URL,
        fileManager: FileManager = .default
    ) throws -> [SpatialDeliveryItem] {
        let allURLs = (try? fileManager.contentsOfDirectory(
            at: sessionDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        let allowedExts: Set<String> = ["png", "jpg", "jpeg", "heic", "mpo"]
        var deliveryItems: [SpatialDeliveryItem] = []
        for fileURL in allURLs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let fileExt = fileURL.pathExtension.lowercased()
            if allowedExts.contains(fileExt) {
                let itemKind: SpatialDeliverableKind = (fileExt == "heic") ? .spatialPhoto : .image
                deliveryItems.append(SpatialDeliveryItem(url: fileURL, kind: itemKind, isTemporaryFile: true))
            } else {
                try? fileManager.removeItem(at: fileURL)
            }
        }

        if deliveryItems.isEmpty {
            try? fileManager.removeItem(at: sessionDir)
            throw SpatialDeliveryError.photoLibrarySaveFailed("No images were exported from selection.")
        }
        return deliveryItems
    }

    /// 単体ステレオペアから Spatial Delivery 用の一時ファイル群を生成する
    static func exportSingleDeliveryItems(
        left: [UInt8],
        right: [UInt8],
        width: Int,
        height: Int,
        baseName: String,
        style: StereoFrameStyle,
        layout: StereoExportLayout,
        imageFormat: StereoExportImageFormat,
        isSwapped: Bool,
        cardConfig: StereoCardMountConfig,
        mountContext: StereoCardSegmenter.OriginalCardMountContext?,
        cardAlphaMask: [UInt8]?,
        restorationOptions: VintageRestorationOptions,
        detailOptions: StereoDetailRestorationOptions,
        colorOptions: StereoColorizationOptions,
        removeRedStamp: Bool,
        crossEyeOptions: StereoCrossEyePatchOptions = StereoCrossEyePatchOptions(),
        isNegativeInverted: Bool = false,
        archivalMetadata: VersoArchivalMetadata? = nil,
        precomputedDepthValues: [Float]? = nil,
        precomputedDepthW: Int = 0,
        precomputedDepthH: Int = 0,
        raftFlow: StudioRAFTFlowResult? = nil,
        raftShiftDeltaX: Double = 0.0,
        releaseRAFTAfterInference: Bool = false,
        onDepthFallbackNotice: (@Sendable (String) -> Void)? = nil
    ) async throws -> [SpatialDeliveryItem] {
        if layout == .separateLR {
            let ext = imageFormat.fileExtension
            let outL = try await SpatialDeliveryService.makeTemporaryDeliveryURL(filename: "\(baseName)_L", ext: ext)
            let outR = try await SpatialDeliveryService.makeTemporaryDeliveryURL(filename: "\(baseName)_R", ext: ext)
            let ok = await Task.detached(priority: .userInitiated) {
                renderAndSaveSeparateLR(
                    left: left,
                    right: right,
                    width: width,
                    height: height,
                    style: style,
                    imageFormat: imageFormat,
                    isSwapped: isSwapped,
                    cardConfig: cardConfig,
                    cardAlphaMask: cardAlphaMask,
                    restorationOptions: restorationOptions,
                    detailOptions: detailOptions,
                    colorOptions: colorOptions,
                    removeRedStamp: removeRedStamp,
                    crossEyeOptions: crossEyeOptions,
                    isNegativeInverted: isNegativeInverted,
                    archivalMetadata: archivalMetadata,
                    raftFlow: raftFlow,
                    raftShiftDeltaX: raftShiftDeltaX,
                    outL: outL,
                    outR: outR
                )
            }.value
            guard ok else {
                try? FileManager.default.removeItem(at: outL)
                try? FileManager.default.removeItem(at: outR)
                throw SpatialDeliveryError.photoLibrarySaveFailed("Failed to encode L/R images.")
            }
            return [
                SpatialDeliveryItem(url: outL, kind: .image, isTemporaryFile: true),
                SpatialDeliveryItem(url: outR, kind: .image, isTemporaryFile: true)
            ]
        }

        let spec = singleFileSpec(layout: layout, imageFormat: imageFormat)
        let tempURL = try await SpatialDeliveryService.makeTemporaryDeliveryURL(
            filename: "\(baseName)\(spec.suffix)",
            ext: spec.fileExtension
        )
        let maskForSave = (layout == .stereoviewCard || layout == .depthMap16 || layout == .rgbd) ? cardAlphaMask : nil
        let ok = await Task.detached(priority: .userInitiated) {
            renderAndSaveSingleFile(
                left: left,
                right: right,
                width: width,
                height: height,
                style: style,
                layout: layout,
                imageFormat: imageFormat,
                isSwapped: isSwapped,
                cardConfig: cardConfig,
                mountContext: mountContext,
                cardAlphaMask: maskForSave,
                restorationOptions: restorationOptions,
                detailOptions: detailOptions,
                colorOptions: colorOptions,
                removeRedStamp: removeRedStamp,
                crossEyeOptions: crossEyeOptions,
                isNegativeInverted: isNegativeInverted,
                archivalMetadata: archivalMetadata,
                precomputedDepthValues: precomputedDepthValues,
                precomputedDepthW: precomputedDepthW,
                precomputedDepthH: precomputedDepthH,
                raftFlow: raftFlow,
                raftShiftDeltaX: raftShiftDeltaX,
                releaseRAFTAfterInference: releaseRAFTAfterInference,
                onDepthFallbackNotice: onDepthFallbackNotice,
                to: tempURL
            )
        }.value
        guard ok else {
            try? FileManager.default.removeItem(at: tempURL)
            throw SpatialDeliveryError.photoLibrarySaveFailed("Failed to encode selected output.")
        }
        return [SpatialDeliveryItem(url: tempURL, kind: spec.deliveryKind, isTemporaryFile: true)]
    }

    // MARK: - Full-Resolution Render & Save Pipelines

    /// 物理 L/R（スワップ前）空間での前処理・ヴィンテージ復元・Cross-Eye 相互補完を単一経路へ統一する。
    /// `isSwapped` に基づく左右入れ替えは、本処理完了後（最終出力直前の 1 箇所のみ）で適用する。
    static func preparePhysicalStereoBuffersForExport(
        left: [UInt8],
        right: [UInt8],
        width: Int,
        height: Int,
        isSwapped: Bool,
        isNegativeInverted: Bool,
        restorationOptions: VintageRestorationOptions,
        detailOptions: StereoDetailRestorationOptions,
        colorOptions: StereoColorizationOptions,
        removeRedStamp: Bool,
        crossEyeOptions: StereoCrossEyePatchOptions,
        cardAlphaMask: [UInt8]?,
        raftFlow: StudioRAFTFlowResult?,
        raftShiftDeltaX: Double
    ) -> (left: [UInt8], right: [UInt8]) {
        var l = left
        var r = right
        if isNegativeInverted {
            StereoImageComposer.invertNegativeRGB(&l)
            StereoImageComposer.invertNegativeRGB(&r)
        }
        if !restorationOptions.isIdentity || !detailOptions.isIdentity || !colorOptions.isIdentity || removeRedStamp || !crossEyeOptions.isIdentity {
            let restored = StereoVintageRestorationEngine.applyVintagePipeline(
                left: l,
                right: r,
                width: width,
                height: height,
                toneOptions: restorationOptions,
                detailOptions: detailOptions,
                colorOptions: colorOptions,
                removeRedStamp: removeRedStamp,
                crossEyeOptions: crossEyeOptions,
                crossEyeFlow: raftFlow,
                crossEyeIsSwapped: isSwapped,
                crossEyeShiftDeltaX: raftShiftDeltaX,
                crossEyeCardMask: cardAlphaMask
            )
            l = restored.left
            r = restored.right
        }
        return (l, r)
    }

    static func renderAndSaveSeparateLR(
        left: [UInt8],
        right: [UInt8],
        width: Int,
        height: Int,
        style: StereoFrameStyle,
        imageFormat: StereoExportImageFormat,
        isSwapped: Bool = false,
        cardConfig: StereoCardMountConfig? = nil,
        cardAlphaMask: [UInt8]? = nil,
        restorationOptions: VintageRestorationOptions = VintageRestorationOptions(),
        detailOptions: StereoDetailRestorationOptions = StereoDetailRestorationOptions(),
        colorOptions: StereoColorizationOptions = StereoColorizationOptions(),
        removeRedStamp: Bool = false,
        crossEyeOptions: StereoCrossEyePatchOptions = StereoCrossEyePatchOptions(),
        isNegativeInverted: Bool = false,
        archivalMetadata: VersoArchivalMetadata? = nil,
        raftFlow: StudioRAFTFlowResult? = nil,
        raftShiftDeltaX: Double = 0.0,
        outL: URL,
        outR: URL
    ) -> Bool {
        var (l, r) = preparePhysicalStereoBuffersForExport(
            left: left,
            right: right,
            width: width,
            height: height,
            isSwapped: isSwapped,
            isNegativeInverted: isNegativeInverted,
            restorationOptions: restorationOptions,
            detailOptions: detailOptions,
            colorOptions: colorOptions,
            removeRedStamp: removeRedStamp,
            crossEyeOptions: crossEyeOptions,
            cardAlphaMask: cardAlphaMask,
            raftFlow: raftFlow,
            raftShiftDeltaX: raftShiftDeltaX
        )
        if let mask = cardAlphaMask, mask.count >= width * height {
            StereoCardSegmenter.applyAlphaMaskBlack(&l, alpha: mask, width: width, height: height)
            StereoCardSegmenter.applyAlphaMaskBlack(&r, alpha: mask, width: width, height: height)
        }
        StereoImageComposer.applyFrameStyleIfNeeded(left: &l, right: &r, width: width, height: height, style: style)
        let trimmed = StereoImageComposer.trimToTightBoundingBox(left: l, right: r, width: width, height: height)
        let tl = isSwapped ? trimmed.right : trimmed.left
        let tr = isSwapped ? trimmed.left : trimmed.right
        let tw = trimmed.width, th = trimmed.height
        switch imageFormat {
        case .jpeg:
            return StereoImageIO.saveRGB(tl, width: tw, height: th, to: outL, type: .jpeg, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
                && StereoImageIO.saveRGB(tr, width: tw, height: th, to: outR, type: .jpeg, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
        case .png:
            let rgbaL = StereoImageComposer.convertToRGBA(from: tl, width: tw, height: th, transparentCorners: true)
            let rgbaR = StereoImageComposer.convertToRGBA(from: tr, width: tw, height: th, transparentCorners: true)
            return StereoImageIO.saveRGBABuffer(rgbaL, width: tw, height: th, to: outL, hasAlpha: true, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
                && StereoImageIO.saveRGBABuffer(rgbaR, width: tw, height: th, to: outR, hasAlpha: true, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
        }
    }

    static func renderAndSaveSingleFile(
        left: [UInt8],
        right: [UInt8],
        width: Int,
        height: Int,
        style: StereoFrameStyle,
        layout: StereoExportLayout,
        imageFormat: StereoExportImageFormat,
        isSwapped: Bool,
        cardConfig: StereoCardMountConfig = StereoCardMountConfig(),
        mountContext: StereoCardSegmenter.OriginalCardMountContext? = nil,
        mountHint: StereoCardMountRenderer.MountAppearanceHint? = nil,
        cardAlphaMask: [UInt8]? = nil,
        restorationOptions: VintageRestorationOptions = VintageRestorationOptions(),
        detailOptions: StereoDetailRestorationOptions = StereoDetailRestorationOptions(),
        colorOptions: StereoColorizationOptions = StereoColorizationOptions(),
        removeRedStamp: Bool = false,
        crossEyeOptions: StereoCrossEyePatchOptions = StereoCrossEyePatchOptions(),
        isNegativeInverted: Bool = false,
        archivalMetadata: VersoArchivalMetadata? = nil,
        precomputedDepthValues: [Float]? = nil,
        precomputedDepthW: Int = 0,
        precomputedDepthH: Int = 0,
        raftFlow: StudioRAFTFlowResult? = nil,
        raftShiftDeltaX: Double = 0.0,
        releaseRAFTAfterInference: Bool = false,
        onDepthFallbackNotice: ((String) -> Void)? = nil,
        to url: URL
    ) -> Bool {
        // 深度・RGB+D 書き出し時は物理 L/R 座標系と cardAlphaMask を保ったまま生成（フレーム枠の黒塗りで深度が汚染されるのを防ぐ）
        if layout == .depthMap16 || layout == .rgbd {
            let (dispL, dispR) = preparePhysicalStereoBuffersForExport(
                left: left,
                right: right,
                width: width,
                height: height,
                isSwapped: isSwapped,
                isNegativeInverted: isNegativeInverted,
                restorationOptions: restorationOptions,
                detailOptions: detailOptions,
                colorOptions: colorOptions,
                removeRedStamp: removeRedStamp,
                crossEyeOptions: crossEyeOptions,
                cardAlphaMask: cardAlphaMask,
                raftFlow: raftFlow,
                raftShiftDeltaX: raftShiftDeltaX
            )
            let guidePrimaryRGB = isSwapped ? dispR : dispL
            guard let resolved = resolveFullResDepthForExportOrHandoff(
                physicalLeftRGB: left,
                physicalRightRGB: right,
                guidePrimaryRGB: guidePrimaryRGB,
                width: width,
                height: height,
                isSwapped: isSwapped,
                cardAlphaMask: cardAlphaMask,
                precomputedDepthValues: precomputedDepthValues,
                precomputedDepthW: precomputedDepthW,
                precomputedDepthH: precomputedDepthH,
                raftFlow: raftFlow,
                raftShiftDeltaX: raftShiftDeltaX,
                releaseRAFTAfterInference: releaseRAFTAfterInference,
                onFallbackNotice: onDepthFallbackNotice
            ) else {
                return false
            }
            var primaryRGB = guidePrimaryRGB
            if let mask = cardAlphaMask, mask.count >= width * height {
                StereoCardSegmenter.applyAlphaMaskBlack(&primaryRGB, alpha: mask, width: width, height: height)
            }
            if layout == .depthMap16 {
                guard let pngData = RGBDImageCodec.encodeDisparityTo16BitPNG(
                    values: resolved.depthValues,
                    width: width,
                    height: height
                ) else {
                    return false
                }
                return (try? pngData.write(to: url, options: .atomic)) != nil
            } else {
                guard let colorCG = StereoImageIO.makeCGImage(from: primaryRGB, width: width, height: height),
                      let rgbdData = RGBDImageCodec.composeRGBD16BitSideBySidePNG(
                          colorImage: colorCG,
                          disparityValues: resolved.depthValues,
                          width: width,
                          height: height
                      ) else {
                    return false
                }
                return (try? rgbdData.write(to: url, options: .atomic)) != nil
            }
        }

        var (l, r) = preparePhysicalStereoBuffersForExport(
            left: left,
            right: right,
            width: width,
            height: height,
            isSwapped: isSwapped,
            isNegativeInverted: isNegativeInverted,
            restorationOptions: restorationOptions,
            detailOptions: detailOptions,
            colorOptions: colorOptions,
            removeRedStamp: removeRedStamp,
            crossEyeOptions: crossEyeOptions,
            cardAlphaMask: cardAlphaMask,
            raftFlow: raftFlow,
            raftShiftDeltaX: raftShiftDeltaX
        )
        if layout != .stereoviewCard {
            if let mask = cardAlphaMask, mask.count >= width * height {
                StereoCardSegmenter.applyAlphaMaskBlack(&l, alpha: mask, width: width, height: height)
                StereoCardSegmenter.applyAlphaMaskBlack(&r, alpha: mask, width: width, height: height)
            }
            StereoImageComposer.applyFrameStyleIfNeeded(left: &l, right: &r, width: width, height: height, style: style)
        }
        let trimmed = StereoImageComposer.trimToTightBoundingBox(
            left: l,
            right: r,
            mask: (layout == .stereoviewCard) ? cardAlphaMask : nil,
            width: width,
            height: height
        )
        let tl = isSwapped ? trimmed.right : trimmed.left
        let tr = isSwapped ? trimmed.left : trimmed.right
        let tMask = trimmed.mask
        let tw = trimmed.width, th = trimmed.height

        switch layout {
        case .twoD:
            switch imageFormat {
            case .jpeg:
                return StereoImageIO.saveRGB(tl, width: tw, height: th, to: url, type: .jpeg, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
            case .png:
                let rgba = StereoImageComposer.convertToRGBA(from: tl, width: tw, height: th, transparentCorners: true)
                return StereoImageIO.saveRGBABuffer(rgba, width: tw, height: th, to: url, hasAlpha: true, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
            }
        case .sbs:
            switch imageFormat {
            case .jpeg:
                let combined = StereoImageComposer.combineSBS(left: tl, right: tr, width: tw, height: th)
                return StereoImageIO.saveRGB(combined, width: tw * 2, height: th, to: url, type: .jpeg, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
            case .png:
                let rgba1 = StereoImageComposer.convertToRGBA(from: tl, width: tw, height: th, transparentCorners: true)
                let rgba2 = StereoImageComposer.convertToRGBA(from: tr, width: tw, height: th, transparentCorners: true)
                let combinedRGBA = StereoImageComposer.combineSBSRGBA(left: rgba1, right: rgba2, width: tw, height: th)
                return StereoImageIO.saveRGBABuffer(combinedRGBA, width: tw * 2, height: th, to: url, hasAlpha: true, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
            }
        case .lrrl:
            switch imageFormat {
            case .jpeg:
                let grid = StereoImageComposer.combineLRRL(left: tl, right: tr, width: tw, height: th)
                return StereoImageIO.saveRGB(grid, width: tw * 2, height: th * 2, to: url, type: .jpeg, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
            case .png:
                let rgba1 = StereoImageComposer.convertToRGBA(from: tl, width: tw, height: th, transparentCorners: true)
                let rgba2 = StereoImageComposer.convertToRGBA(from: tr, width: tw, height: th, transparentCorners: true)
                let gridRGBA = StereoImageComposer.combineLRRLRGBA(left: rgba1, right: rgba2, width: tw, height: th)
                return StereoImageIO.saveRGBABuffer(gridRGBA, width: tw * 2, height: th * 2, to: url, hasAlpha: true, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
            }
        case .dubois, .colorAnaglyph, .grayAnaglyph:
            let type: AnaglyphType = (layout == .dubois) ? .dubois : (layout == .colorAnaglyph ? .color : .gray)
            let ana = StereoImageComposer.makeAnaglyph(left: tl, right: tr, width: tw, height: th, type: type)
            switch imageFormat {
            case .jpeg:
                return StereoImageIO.saveRGB(ana, width: tw, height: th, to: url, type: .jpeg, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
            case .png:
                let anaRGBA = StereoImageComposer.convertToRGBA(from: ana, width: tw, height: th, transparentCorners: true)
                return StereoImageIO.saveRGBABuffer(anaRGBA, width: tw, height: th, to: url, hasAlpha: true, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
            }
        case .polarized:
            switch imageFormat {
            case .jpeg:
                let pol = StereoImageComposer.makePolarized(left: tl, right: tr, width: tw, height: th)
                return StereoImageIO.saveRGB(pol, width: tw, height: th, to: url, type: .jpeg, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
            case .png:
                let rgba1 = StereoImageComposer.convertToRGBA(from: tl, width: tw, height: th, transparentCorners: true)
                let rgba2 = StereoImageComposer.convertToRGBA(from: tr, width: tw, height: th, transparentCorners: true)
                let polRGBA = StereoImageComposer.makePolarizedRGBA(left: rgba1, right: rgba2, width: tw, height: th)
                return StereoImageIO.saveRGBABuffer(polRGBA, width: tw, height: th, to: url, hasAlpha: true, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
            }
        case .stereoviewCard:
            switch imageFormat {
            case .jpeg:
                let card = StereoCardMountRenderer.renderCardRGB(
                    leftRGB: tl,
                    rightRGB: tr,
                    printWidth: tw,
                    printHeight: th,
                    config: cardConfig,
                    mountContext: mountContext,
                    printAlphaMask: tMask
                )
                return StereoImageIO.saveRGB(card.rgb, width: card.width, height: card.height, to: url, type: .jpeg, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
            case .png:
                let cardRGBA = StereoCardMountRenderer.renderCardRGBA(
                    leftRGB: tl,
                    rightRGB: tr,
                    printWidth: tw,
                    printHeight: th,
                    config: cardConfig,
                    mountContext: mountContext,
                    transparentOuterCorners: true,
                    printAlphaMask: tMask
                )
                return StereoImageIO.saveRGBABuffer(cardRGBA.rgba, width: cardRGBA.width, height: cardRGBA.height, to: url, hasAlpha: true, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
            }
        case .spatialPhoto:
            return StereoImageIO.saveSpatialHEIC(
                left: tl,
                right: tr,
                width: tw,
                height: th,
                to: url,
                cardConfig: cardConfig,
                archivalMetadata: archivalMetadata
            )
        case .mpo:
            return StereoImageIO.saveMPO(left: tl, right: tr, width: tw, height: th, to: url, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
        case .depthMap16, .rgbd, .separateLR:
            return false
        }
    }

    static func saveBatchOutput(
        out: StereoAlignmentEngine.Output,
        item: StereoBatchItem,
        srcWidth: Int,
        srcHeight: Int,
        outDir: URL,
        layout: StereoExportLayout,
        imageFormat: StereoExportImageFormat,
        isSwapped: Bool,
        frameStyle: StereoFrameStyle,
        cardConfig: StereoCardMountConfig = StereoCardMountConfig(),
        mountContext: StereoCardSegmenter.OriginalCardMountContext? = nil,
        restorationOptions: VintageRestorationOptions = VintageRestorationOptions(),
        detailOptions: StereoDetailRestorationOptions = StereoDetailRestorationOptions(),
        colorOptions: StereoColorizationOptions = StereoColorizationOptions(),
        removeRedStamp: Bool = false,
        crossEyeOptions: StereoCrossEyePatchOptions = StereoCrossEyePatchOptions(),
        isNegativeInverted: Bool = false,
        archivalMetadata: VersoArchivalMetadata? = nil,
        saveReport: Bool
    ) -> Bool {
        saveBatchRGBPair(
            left: out.warpedL,
            right: out.warpedR,
            width: out.cw,
            height: out.ch,
            baseName: item.baseName,
            item: item,
            srcWidth: srcWidth,
            srcHeight: srcHeight,
            outDir: outDir,
            layout: layout,
            imageFormat: imageFormat,
            isSwapped: isSwapped,
            frameStyle: frameStyle,
            cardConfig: cardConfig,
            mountContext: mountContext,
            restorationOptions: restorationOptions,
            detailOptions: detailOptions,
            colorOptions: colorOptions,
            removeRedStamp: removeRedStamp,
            crossEyeOptions: crossEyeOptions,
            isNegativeInverted: isNegativeInverted,
            archivalMetadata: archivalMetadata,
            saveReport: saveReport,
            alignmentOutput: out
        )
    }

    static func saveBatchRGBPair(
        left: [UInt8],
        right: [UInt8],
        width w: Int,
        height h: Int,
        baseName base: String,
        item: StereoBatchItem,
        srcWidth: Int,
        srcHeight: Int,
        outDir: URL,
        layout: StereoExportLayout,
        imageFormat: StereoExportImageFormat,
        isSwapped: Bool,
        frameStyle: StereoFrameStyle,
        cardConfig: StereoCardMountConfig = StereoCardMountConfig(),
        mountContext: StereoCardSegmenter.OriginalCardMountContext? = nil,
        restorationOptions: VintageRestorationOptions = VintageRestorationOptions(),
        detailOptions: StereoDetailRestorationOptions = StereoDetailRestorationOptions(),
        colorOptions: StereoColorizationOptions = StereoColorizationOptions(),
        removeRedStamp: Bool = false,
        crossEyeOptions: StereoCrossEyePatchOptions = StereoCrossEyePatchOptions(),
        isNegativeInverted: Bool = false,
        archivalMetadata: VersoArchivalMetadata? = nil,
        saveReport: Bool,
        alignmentOutput out: StereoAlignmentEngine.Output? = nil,
        precomputedDepthValues: [Float]? = nil,
        precomputedDepthW: Int = 0,
        precomputedDepthH: Int = 0,
        raftFlowOverride: StudioRAFTFlowResult? = nil,
        cardAlphaMaskOverride: [UInt8]? = nil
    ) -> Bool {
        let ext = imageFormat.fileExtension
        let resolvedFlow = raftFlowOverride ?? out?.raftFlowForColor
        let resolvedCardMask = cardAlphaMaskOverride ?? out?.warpedCardMask
        let ok: Bool

        if layout == .separateLR {
            ok = renderAndSaveSeparateLR(
                left: left,
                right: right,
                width: w,
                height: h,
                style: frameStyle,
                imageFormat: imageFormat,
                isSwapped: isSwapped,
                cardConfig: cardConfig,
                cardAlphaMask: resolvedCardMask,
                restorationOptions: restorationOptions,
                detailOptions: detailOptions,
                colorOptions: colorOptions,
                removeRedStamp: removeRedStamp,
                crossEyeOptions: crossEyeOptions,
                isNegativeInverted: isNegativeInverted,
                archivalMetadata: archivalMetadata,
                raftFlow: resolvedFlow,
                raftShiftDeltaX: 0.0,
                outL: outDir.appendingPathComponent("\(base)_L.\(ext)"),
                outR: outDir.appendingPathComponent("\(base)_R.\(ext)")
            )
        } else {
            let spec = singleFileSpec(layout: layout, imageFormat: imageFormat)
            ok = renderAndSaveSingleFile(
                left: left,
                right: right,
                width: w,
                height: h,
                style: frameStyle,
                layout: layout,
                imageFormat: imageFormat,
                isSwapped: isSwapped,
                cardConfig: cardConfig,
                mountContext: (layout == .stereoviewCard) ? mountContext : nil,
                cardAlphaMask: resolvedCardMask,
                restorationOptions: restorationOptions,
                detailOptions: detailOptions,
                colorOptions: colorOptions,
                removeRedStamp: removeRedStamp,
                crossEyeOptions: crossEyeOptions,
                isNegativeInverted: isNegativeInverted,
                archivalMetadata: archivalMetadata,
                precomputedDepthValues: precomputedDepthValues,
                precomputedDepthW: precomputedDepthW,
                precomputedDepthH: precomputedDepthH,
                raftFlow: resolvedFlow,
                raftShiftDeltaX: 0.0,
                releaseRAFTAfterInference: false,
                to: outDir.appendingPathComponent("\(base)\(spec.suffix).\(spec.fileExtension)")
            )
        }

        if ok && saveReport {
            let report = formatBatchReport(
                item: item,
                srcWidth: srcWidth,
                srcHeight: srcHeight,
                outputWidth: w,
                outputHeight: h,
                isSwapped: isSwapped,
                alignmentOutput: out
            )
            try? report.write(to: outDir.appendingPathComponent("\(base)_adj.txt"), atomically: true, encoding: .utf8)
        }
        return ok
    }
}
