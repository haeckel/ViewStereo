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
        stagingRootURL: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> (id: String, directoryURL: URL) {
        guard let cgImage = StereoImageIO.makeCGImage(from: primaryRGB, width: width, height: height) else {
            throw StudioHandoffError.colorEncodingFailed
        }
        let zeroPlane = normalizedZeroDisparityPlane(windowShiftX: windowShiftX)
        let modeLabel = isDepthSynthesized ? "2D3D" : "StereoPair"
        return try StudioHandoffManager.writePackage(
            sourceApp: "ViewStereo",
            sourceTitle: title,
            colorImage: cgImage,
            depthValues: nil,
            depthConvention: .disparityNearHigh,
            zeroDisparityPlane: zeroPlane,
            includeRGBDSideBySide: false,
            metadata: ["mode": modeLabel],
            stagingRootURL: stagingRootURL,
            fileManager: fileManager
        )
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
        isNegativeInverted: Bool = false,
        archivalMetadata: VersoArchivalMetadata? = nil
    ) async throws -> [SpatialDeliveryItem] {
        if layout == .separateLR {
            let ext = imageFormat.fileExtension
            let outL = try await SpatialDeliveryService.makeTemporaryDeliveryURL(filename: "\(baseName)_L", ext: ext)
            let outR = try await SpatialDeliveryService.makeTemporaryDeliveryURL(filename: "\(baseName)_R", ext: ext)
            let ok = await Task.detached(priority: .userInitiated) {
                renderAndSaveSeparateLR(
                    left: isSwapped ? right : left,
                    right: isSwapped ? left : right,
                    width: width,
                    height: height,
                    style: style,
                    imageFormat: imageFormat,
                    cardConfig: cardConfig,
                    restorationOptions: restorationOptions,
                    detailOptions: detailOptions,
                    colorOptions: colorOptions,
                    removeRedStamp: removeRedStamp,
                    isNegativeInverted: isNegativeInverted,
                    archivalMetadata: archivalMetadata,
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
        let maskForSave = (layout == .stereoviewCard) ? cardAlphaMask : nil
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
                isNegativeInverted: isNegativeInverted,
                archivalMetadata: archivalMetadata,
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

    static func renderAndSaveSeparateLR(
        left: [UInt8],
        right: [UInt8],
        width: Int,
        height: Int,
        style: StereoFrameStyle,
        imageFormat: StereoExportImageFormat,
        cardConfig: StereoCardMountConfig? = nil,
        cardAlphaMask: [UInt8]? = nil,
        restorationOptions: VintageRestorationOptions = VintageRestorationOptions(),
        detailOptions: StereoDetailRestorationOptions = StereoDetailRestorationOptions(),
        colorOptions: StereoColorizationOptions = StereoColorizationOptions(),
        removeRedStamp: Bool = false,
        isNegativeInverted: Bool = false,
        archivalMetadata: VersoArchivalMetadata? = nil,
        outL: URL,
        outR: URL
    ) -> Bool {
        var l = left
        var r = right
        if isNegativeInverted {
            StereoImageComposer.invertNegativeRGB(&l)
            StereoImageComposer.invertNegativeRGB(&r)
        }
        if !restorationOptions.isIdentity || !detailOptions.isIdentity || !colorOptions.isIdentity || removeRedStamp {
            let restored = StereoVintageRestorationEngine.applyVintagePipeline(
                left: l,
                right: r,
                width: width,
                height: height,
                toneOptions: restorationOptions,
                detailOptions: detailOptions,
                colorOptions: colorOptions,
                removeRedStamp: removeRedStamp
            )
            l = restored.left
            r = restored.right
        }
        if let mask = cardAlphaMask, mask.count >= width * height {
            StereoCardSegmenter.applyAlphaMaskBlack(&l, alpha: mask, width: width, height: height)
            StereoCardSegmenter.applyAlphaMaskBlack(&r, alpha: mask, width: width, height: height)
        }
        StereoImageComposer.applyFrameStyleIfNeeded(left: &l, right: &r, width: width, height: height, style: style)
        let trimmed = StereoImageComposer.trimToTightBoundingBox(left: l, right: r, width: width, height: height)
        let tl = trimmed.left, tr = trimmed.right, tw = trimmed.width, th = trimmed.height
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
        isNegativeInverted: Bool = false,
        archivalMetadata: VersoArchivalMetadata? = nil,
        to url: URL
    ) -> Bool {
        var l = left
        var r = right
        if isNegativeInverted {
            StereoImageComposer.invertNegativeRGB(&l)
            StereoImageComposer.invertNegativeRGB(&r)
        }
        if !restorationOptions.isIdentity || !detailOptions.isIdentity || !colorOptions.isIdentity || removeRedStamp {
            let restored = StereoVintageRestorationEngine.applyVintagePipeline(
                left: l,
                right: r,
                width: width,
                height: height,
                toneOptions: restorationOptions,
                detailOptions: detailOptions,
                colorOptions: colorOptions,
                removeRedStamp: removeRedStamp
            )
            l = restored.left
            r = restored.right
        }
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
            return StereoImageIO.saveSpatialHEIC(left: tl, right: tr, width: tw, height: th, to: url)
        case .mpo:
            return StereoImageIO.saveMPO(left: tl, right: tr, width: tw, height: th, to: url, cardConfig: cardConfig, archivalMetadata: archivalMetadata)
        case .separateLR:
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
        isNegativeInverted: Bool = false,
        archivalMetadata: VersoArchivalMetadata? = nil,
        saveReport: Bool,
        alignmentOutput out: StereoAlignmentEngine.Output? = nil
    ) -> Bool {
        let ext = imageFormat.fileExtension
        var preL = left
        var preR = right
        if isNegativeInverted {
            StereoImageComposer.invertNegativeRGB(&preL)
            StereoImageComposer.invertNegativeRGB(&preR)
        }
        let restored = (restorationOptions.isIdentity && detailOptions.isIdentity && colorOptions.isIdentity && !removeRedStamp)
            ? (left: preL, right: preR)
            : StereoVintageRestorationEngine.applyVintagePipeline(
                left: preL,
                right: preR,
                width: w,
                height: h,
                toneOptions: restorationOptions,
                detailOptions: detailOptions,
                colorOptions: colorOptions,
                removeRedStamp: removeRedStamp
            )
        let wL = restored.left
        let wR = restored.right
        let ok: Bool

        if layout == .separateLR {
            ok = renderAndSaveSeparateLR(
                left: isSwapped ? wR : wL,
                right: isSwapped ? wL : wR,
                width: w,
                height: h,
                style: frameStyle,
                imageFormat: imageFormat,
                cardConfig: cardConfig,
                cardAlphaMask: out?.warpedCardMask,
                archivalMetadata: archivalMetadata,
                outL: outDir.appendingPathComponent("\(base)_L.\(ext)"),
                outR: outDir.appendingPathComponent("\(base)_R.\(ext)")
            )
        } else {
            let spec = singleFileSpec(layout: layout, imageFormat: imageFormat)
            ok = renderAndSaveSingleFile(
                left: wL,
                right: wR,
                width: w,
                height: h,
                style: frameStyle,
                layout: layout,
                imageFormat: imageFormat,
                isSwapped: isSwapped,
                cardConfig: (layout == .stereoviewCard) ? cardConfig : StereoCardMountConfig(),
                mountContext: (layout == .stereoviewCard) ? mountContext : nil,
                cardAlphaMask: out?.warpedCardMask,
                archivalMetadata: archivalMetadata,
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
