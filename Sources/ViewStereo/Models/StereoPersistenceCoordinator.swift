import Foundation
import StereoCore
import StereoStudioCore

/// レガシー .vstereo サイドカー（スキーマ v1）
struct ViewStereoSidecarPayload: Codable, Equatable, Sendable {
    let version: Int
    let updatedAt: Date
    let sourceFilename: String
    let isSwapped: Bool
    let windowShiftX: Double
    let stereoCardModeRaw: String
    let frameStyleRaw: String
    let autoColorModeRaw: String
    let keepOriginalAspectRatio: Bool
    let virtualDepthBasePercent: Double
    let depthGamma: Double
    let exportLayoutRaw: String
    let exportImageFormatRaw: String
}

/// .vstereo スキーマ v2 エンベロープ
/// 将来フィールド（Vérascope 極性や Cross-Eye 修復等）も .vslib / ViewStereo_Settings.json と自動同期されるよう、
/// 自由文字列辞書は持たせず `FolderItemSettings` を単一真実ソース（Single Source of Truth）として内包する。
struct ViewStereoSidecarDocumentV2: Codable, Equatable, Sendable {
    static let currentSchemaVersion: Int = 2

    var schemaVersion: Int = Self.currentSchemaVersion
    var appVersion: String
    var updatedAt: Date
    var sourceFilename: String
    var settings: FolderItemSettings
}

/// バージョン Peek により v1 / v2 を透過判別してデコードされるサイドカー表現
enum DecodedStereoSidecar: Decodable, Equatable, Sendable {
    case v1(ViewStereoSidecarPayload)
    case v2(ViewStereoSidecarDocumentV2)

    private enum HeaderKeys: String, CodingKey {
        case schemaVersion
        case version
    }

    init(from decoder: Decoder) throws {
        let header = try decoder.container(keyedBy: HeaderKeys.self)
        if let schemaVersion = try header.decodeIfPresent(Int.self, forKey: .schemaVersion),
           schemaVersion >= ViewStereoSidecarDocumentV2.currentSchemaVersion {
            self = .v2(try ViewStereoSidecarDocumentV2(from: decoder))
        } else {
            self = .v1(try ViewStereoSidecarPayload(from: decoder))
        }
    }

    var schemaVersion: Int {
        switch self {
        case .v1(let payload): return payload.version
        case .v2(let doc): return doc.schemaVersion
        }
    }

    var sourceFilename: String {
        switch self {
        case .v1(let payload): return payload.sourceFilename
        case .v2(let doc): return doc.sourceFilename
        }
    }

    var updatedAt: Date {
        switch self {
        case .v1(let payload): return payload.updatedAt
        case .v2(let doc): return doc.updatedAt
        }
    }

    /// 既存設定（baseline）を尊重しつつ単一の `FolderItemSettings` へ透過変換する
    func toFolderItemSettings(baseline: FolderItemSettings? = nil) -> FolderItemSettings {
        switch self {
        case .v1(let payload):
            return StereoPersistenceCoordinator.folderItemSettings(from: payload, baseline: baseline)
        case .v2(let doc):
            return doc.settings
        }
    }

    /// 既存の `FolderItemSettings` へマージ適用する（v1 は既存未含フィールドを保持、v2 は完全スキーマを反映）
    func merged(into existing: FolderItemSettings?) -> FolderItemSettings {
        switch self {
        case .v1(let payload):
            if var current = existing {
                current.applySidecarValues(
                    updatedAt: payload.updatedAt,
                    isSwapped: payload.isSwapped,
                    windowShiftX: payload.windowShiftX,
                    stereoCardModeRaw: payload.stereoCardModeRaw,
                    frameStyleRaw: payload.frameStyleRaw,
                    autoColorModeRaw: payload.autoColorModeRaw,
                    keepOriginalAspectRatio: payload.keepOriginalAspectRatio,
                    virtualDepthBasePercent: payload.virtualDepthBasePercent,
                    depthGamma: payload.depthGamma,
                    exportLayoutRaw: payload.exportLayoutRaw,
                    exportImageFormatRaw: payload.exportImageFormatRaw
                )
                return current
            }
            return StereoPersistenceCoordinator.folderItemSettings(from: payload)
        case .v2(let doc):
            var merged = doc.settings
            if let current = existing {
                merged.updatedAt = max(current.updatedAt, doc.updatedAt)
            }
            return merged
        }
    }
}

/// `.vstereo` サイドカー（v1 / v2）の Peek デコード・v2 エンコードおよび `StudioSidecarStore` 読み込みを担当するコーデック
enum StereoSidecarCodec {

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func decode(from data: Data) -> DecodedStereoSidecar? {
        try? makeDecoder().decode(DecodedStereoSidecar.self, from: data)
    }

    static func encodeV2(_ document: ViewStereoSidecarDocumentV2) throws -> Data {
        try makeEncoder().encode(document)
    }

    static func load(
        for mediaURL: URL,
        cacheDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> (sidecar: DecodedStereoSidecar, sourceURL: URL)? {
        guard let loaded = StudioSidecarStore.load(
            DecodedStereoSidecar.self,
            for: mediaURL,
            cacheDirectory: cacheDirectory,
            fileManager: fileManager
        ) else {
            return nil
        }
        return (loaded.payload, loaded.sourceURL)
    }
}

/// `.vstereo` サイドカー・フォルダ設定（`ViewStereo_Settings.json`）・集中ライブラリ（`.vslib`）の永続化ロジックを統括するステートレスサービス
enum StereoPersistenceCoordinator {

    /// レガシーな .vstereo サイドカー（v1）から `FolderItemSettings` を復元・変換する
    static func folderItemSettings(
        from sidecar: ViewStereoSidecarPayload,
        baseline: FolderItemSettings? = nil
    ) -> FolderItemSettings {
        FolderItemSettings(
            updatedAt: sidecar.updatedAt,
            stereoCardModeRaw: sidecar.stereoCardModeRaw,
            useCoreMLCardSegmentation: baseline?.useCoreMLCardSegmentation ?? true,
            frameStyleRaw: sidecar.frameStyleRaw,
            autoAlignOnLoad: baseline?.autoAlignOnLoad ?? true,
            autoColorModeRaw: sidecar.autoColorModeRaw,
            autoColorEngineRaw: baseline?.autoColorEngineRaw,
            autoColorStrength: baseline?.autoColorStrength,
            keepOriginalAspectRatio: sidecar.keepOriginalAspectRatio,
            usePersonMotionMask: baseline?.usePersonMotionMask ?? true,
            useAttentionSaliency: baseline?.useAttentionSaliency ?? true,
            removeUnilateralNoise: baseline?.removeUnilateralNoise ?? true,
            isSwapped: sidecar.isSwapped,
            windowShiftX: sidecar.windowShiftX,
            maskGuideOverride: baseline?.maskGuideOverride,
            autoOptimalShiftX: baseline?.autoOptimalShiftX,
            autoMaskGuide: baseline?.autoMaskGuide,
            cardMountPresetRaw: baseline?.cardMountPresetRaw ?? StereoCardMountPreset.autoSampleColor.rawValue,
            cardSizeSpecRaw: baseline?.cardSizeSpecRaw ?? StereoCardSizeSpec.standard.rawValue,
            cardPrintCutStyleRaw: baseline?.cardPrintCutStyleRaw ?? StereoCardPrintCutStyle.autoFromPreset.rawValue,
            cardCenterGapStyleRaw: baseline?.cardCenterGapStyleRaw ?? StereoCardCenterGapStyle.autoFromPreset.rawValue,
            cardTextModeRaw: baseline?.cardTextModeRaw ?? StereoCardTextMode.bottomDigest.rawValue,
            cardBottomCaption: baseline?.cardBottomCaption ?? "",
            cardTopCenterText: "",
            cardLeftMarginText: baseline?.cardLeftMarginText ?? "",
            cardRightMarginText: baseline?.cardRightMarginText ?? "",
            cardUseFilenameAsCaption: baseline?.cardUseFilenameAsCaption ?? false,
            cardUniformSlotFill: baseline?.cardUniformSlotFill,
            cardDigestLanguageRaw: baseline?.cardDigestLanguageRaw,
            cardDigestManualPrimary: baseline?.cardDigestManualPrimary,
            cardDigestManualSecondary: baseline?.cardDigestManualSecondary,
            isRestorationEnabled: baseline?.isRestorationEnabled ?? false,
            restorationPrintToneRaw: baseline?.restorationPrintToneRaw ?? VintagePrintTone.original.rawValue,
            restorationAutoLevel: baseline?.restorationAutoLevel ?? 0.0,
            restorationLocalContrast: baseline?.restorationLocalContrast ?? 0.0,
            restorationDeblurStrength: baseline?.restorationDeblurStrength ?? 0.0,
            restorationTextureProtection: baseline?.restorationTextureProtection ?? 0.7,
            restorationColorizationModeRaw: baseline?.restorationColorizationModeRaw ?? StereoColorizationMode.off.rawValue,
            restorationColorStrength: baseline?.restorationColorStrength ?? ViewStereoViewModel.defaultRestorationColorStrength,
            restorationPaperWarmth: baseline?.restorationPaperWarmth ?? 30.0,
            virtualDepthBasePercent: sidecar.virtualDepthBasePercent,
            depthGamma: sidecar.depthGamma,
            exportLayoutRaw: sidecar.exportLayoutRaw,
            exportImageFormatRaw: sidecar.exportImageFormatRaw
        )
    }

    /// フォルダ配下の `.vstereo` ファイルを再帰列挙する
    static func collectSidecarURLs(in folder: URL, fileManager: FileManager = .default) -> [URL] {
        guard let enumerator = fileManager.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }
        var results: [URL] = []
        for case let fileURL as URL in enumerator {
            if fileURL.pathExtension.lowercased() == StudioSidecarStore.defaultExtension {
                results.append(fileURL)
            }
        }
        return results
    }

    /// ファイル／フォルダ混在の選択 URL 群から対象 `.vstereo` ファイルを収集する
    static func collectSidecarURLs(from selectedURLs: [URL], fileManager: FileManager = .default) -> [URL] {
        var results: [URL] = []
        for url in selectedURLs {
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                results.append(contentsOf: collectSidecarURLs(in: url, fileManager: fileManager))
            } else if url.pathExtension.lowercased() == StudioSidecarStore.defaultExtension {
                results.append(url)
            }
        }
        return results
    }

    /// 選択された `.vstereo` ファイル群（v1 / v2 両対応）をデコードし、`folderSettingsMap` へマージ統合する
    static func mergeSidecarFiles(
        urls: [URL],
        in folder: URL,
        into settingsMap: inout [String: FolderItemSettings],
        fileManager: FileManager = .default
    ) -> [String] {
        var importedKeys: [String] = []
        for fileURL in urls {
            guard fileURL.pathExtension.lowercased() == StudioSidecarStore.defaultExtension,
                  let data = try? Data(contentsOf: fileURL),
                  let sidecar = StereoSidecarCodec.decode(from: data) else {
                continue
            }

            let targetImageName = sidecar.sourceFilename.isEmpty
                ? fileURL.deletingPathExtension().lastPathComponent
                : sidecar.sourceFilename

            let parentDir = fileURL.deletingLastPathComponent()
            let candidateImageURL = parentDir.appendingPathComponent(targetImageName)
            let resolvedImageURL: URL
            if fileManager.fileExists(atPath: candidateImageURL.path) {
                resolvedImageURL = candidateImageURL
            } else if fileManager.fileExists(atPath: fileURL.deletingPathExtension().path) {
                resolvedImageURL = fileURL.deletingPathExtension()
            } else {
                resolvedImageURL = candidateImageURL
            }

            let key: String
            if let rel = WorkspaceFolderSettingsStore.relativeKey(for: resolvedImageURL, in: folder) {
                key = rel
            } else {
                key = targetImageName
            }

            settingsMap[key] = sidecar.merged(into: settingsMap[key])
            importedKeys.append(key)
        }
        return importedKeys
    }

    /// 現在の作業フォルダのルート URL を既存優先順位（`batchInputFolder` → 非仮想 `browserRootFolder` → `leftURL` 親）で解決する
    static func resolveFolderRootURL(
        batchInputFolder: URL?,
        isVirtualSelection: Bool,
        browserRootFolder: URL?,
        leftURL: URL?
    ) -> URL? {
        if let folder = batchInputFolder {
            return folder.standardizedFileURL
        }
        if !isVirtualSelection, let root = browserRootFolder {
            return root.standardizedFileURL
        }
        if let url = leftURL {
            return url.deletingLastPathComponent().standardizedFileURL
        }
        return nil
    }

    /// `OriginalCardMountContext` から Data Flywheel 用の自動推定ガイド枠スナップショットを生成する
    static func autoMaskGuideSnapshot(
        from ctx: StereoCardSegmenter.OriginalCardMountContext?
    ) -> FolderMaskGuideOverride? {
        guard let ctx, ctx.cardWidth > 0, ctx.cardHeight > 0 else { return nil }
        let w = Double(ctx.cardWidth)
        let h = Double(ctx.cardHeight)
        let boxL = InteractivePromptBox(
            normMinX: Double(ctx.leftBox.x0) / w,
            normMinY: Double(ctx.leftBox.y0) / h,
            normMaxX: Double(ctx.leftBox.x1) / w,
            normMaxY: Double(ctx.leftBox.y1) / h
        )
        let boxR = InteractivePromptBox(
            normMinX: Double(ctx.rightBox.x0) / w,
            normMinY: Double(ctx.rightBox.y0) / h,
            normMaxX: Double(ctx.rightBox.x1) / w,
            normMaxY: Double(ctx.rightBox.y1) / h
        )
        return FolderMaskGuideOverride(
            boxL: boxL,
            boxR: boxR,
            topArchRatio: ctx.archParams.topRyRatio,
            botRoundRatio: ctx.archParams.botRyRatio
        )
    }

    /// フォルダ全体の `FolderSettingsDocument` を保存する（既存 v2/v3 互換挙動を維持）
    @discardableResult
    static func saveFolderDocument(
        items: [String: FolderItemSettings],
        initialVerifications: [String: InitialStereoVerificationRecord],
        archivalLLMByKey: [String: ArchivalLLMCacheRecord] = [:],
        to folder: URL
    ) throws -> URL {
        let doc = FolderSettingsDocument(
            version: 2,
            updatedAt: Date(),
            items: items,
            initialVerifications: initialVerifications.isEmpty ? nil : initialVerifications,
            archivalLLMByKey: archivalLLMByKey.isEmpty ? nil : archivalLLMByKey
        )
        return try WorkspaceFolderSettingsStore.save(doc, to: folder)
    }
}
