import Foundation

// MARK: - フォルダ単位の個別設定ファイル（ViewStereo_Settings.json）

/// 1クリックマスク補正でユーザーが確定したガイド枠・アーチ曲率のオーバーライド設定
struct FolderMaskGuideOverride: Codable, Equatable, Sendable {
    let boxL: InteractivePromptBox
    let boxR: InteractivePromptBox
    let topArchRatio: Double
    let botRoundRatio: Double
    var insetRatio: Double? = nil
}

/// フォルダ内の 1 アイテム（画像ファイル）に対する個別設定スナップショット
struct FolderItemSettings: Codable, Equatable, Sendable {
    var updatedAt: Date

    // 基本設定
    var stereoCardModeRaw: String
    var useCoreMLCardSegmentation: Bool
    var frameStyleRaw: String
    var autoAlignOnLoad: Bool
    var autoColorModeRaw: String
    var keepOriginalAspectRatio: Bool
    var usePersonMotionMask: Bool
    var useAttentionSaliency: Bool
    var removeUnilateralNoise: Bool

    // ステレオウィンドウ・左右スワップ・ネガポジ反転
    var isSwapped: Bool
    var isNegativeInverted: Bool? = nil
    var windowShiftX: Double

    // カスタムガイドマスク（1クリックマスク補正で枠・アーチを確定した場合）
    var maskGuideOverride: FolderMaskGuideOverride?

    // Data Flywheel (自動推定初期値と確定値の学習・改善ログ用)
    var autoOptimalShiftX: Double? = nil
    var autoMaskGuide: FolderMaskGuideOverride? = nil

    // 台紙設定
    var cardMountPresetRaw: String
    var cardSizeSpecRaw: String
    var cardPrintCutStyleRaw: String
    var cardCenterGapStyleRaw: String
    var cardTextModeRaw: String
    var cardBottomCaption: String
    var cardTopCenterText: String
    var cardLeftMarginText: String
    var cardRightMarginText: String
    var cardUseFilenameAsCaption: Bool
    var cardUniformSlotFill: Bool? = nil

    // 退色復元・彩色
    var isRestorationEnabled: Bool
    var removeRedStamp: Bool? = nil
    var restorationPrintToneRaw: String
    var restorationAutoLevel: Double
    var restorationLocalContrast: Double
    var restorationDeblurStrength: Double
    var restorationTextureProtection: Double
    var restorationColorizationModeRaw: String
    var restorationColorStrength: Double
    var restorationPaperWarmth: Double

    // 2D→3D・出力設定
    var virtualDepthBasePercent: Double
    var depthGamma: Double
    var exportLayoutRaw: String
    var exportImageFormatRaw: String
    var inputInterpretationRaw: String? = nil
    var stereoReconstructionModeRaw: String? = nil

    /// タイムスタンプ（updatedAt）を除き、すべての調整値・設定値が一致しているかを比較する
    func isSameValues(as other: FolderItemSettings) -> Bool {
        return stereoCardModeRaw == other.stereoCardModeRaw
            && useCoreMLCardSegmentation == other.useCoreMLCardSegmentation
            && frameStyleRaw == other.frameStyleRaw
            && autoAlignOnLoad == other.autoAlignOnLoad
            && autoColorModeRaw == other.autoColorModeRaw
            && keepOriginalAspectRatio == other.keepOriginalAspectRatio
            && usePersonMotionMask == other.usePersonMotionMask
            && useAttentionSaliency == other.useAttentionSaliency
            && removeUnilateralNoise == other.removeUnilateralNoise
            && isSwapped == other.isSwapped
            && (isNegativeInverted ?? false) == (other.isNegativeInverted ?? false)
            && abs(windowShiftX - other.windowShiftX) < 1e-4
            && maskGuideOverride == other.maskGuideOverride
            && cardMountPresetRaw == other.cardMountPresetRaw
            && cardSizeSpecRaw == other.cardSizeSpecRaw
            && cardPrintCutStyleRaw == other.cardPrintCutStyleRaw
            && cardCenterGapStyleRaw == other.cardCenterGapStyleRaw
            && cardTextModeRaw == other.cardTextModeRaw
            && cardBottomCaption == other.cardBottomCaption
            && cardTopCenterText == other.cardTopCenterText
            && cardLeftMarginText == other.cardLeftMarginText
            && cardRightMarginText == other.cardRightMarginText
            && cardUseFilenameAsCaption == other.cardUseFilenameAsCaption
            && (cardUniformSlotFill ?? false) == (other.cardUniformSlotFill ?? false)
            && isRestorationEnabled == other.isRestorationEnabled
            && (removeRedStamp ?? false) == (other.removeRedStamp ?? false)
            && restorationPrintToneRaw == other.restorationPrintToneRaw
            && abs(restorationAutoLevel - other.restorationAutoLevel) < 1e-4
            && abs(restorationLocalContrast - other.restorationLocalContrast) < 1e-4
            && abs(restorationDeblurStrength - other.restorationDeblurStrength) < 1e-4
            && abs(restorationTextureProtection - other.restorationTextureProtection) < 1e-4
            && restorationColorizationModeRaw == other.restorationColorizationModeRaw
            && abs(restorationColorStrength - other.restorationColorStrength) < 1e-4
            && abs(restorationPaperWarmth - other.restorationPaperWarmth) < 1e-4
            && abs(virtualDepthBasePercent - other.virtualDepthBasePercent) < 1e-4
            && abs(depthGamma - other.depthGamma) < 1e-4
            && exportLayoutRaw == other.exportLayoutRaw
            && exportImageFormatRaw == other.exportImageFormatRaw
            && inputInterpretationRaw == other.inputInterpretationRaw
            && stereoReconstructionModeRaw == other.stereoReconstructionModeRaw
    }

    /// .vstereo サイドカーの値で設定を更新・マージする
    mutating func applySidecarValues(
        updatedAt: Date,
        isSwapped: Bool,
        windowShiftX: Double,
        stereoCardModeRaw: String,
        frameStyleRaw: String,
        autoColorModeRaw: String,
        keepOriginalAspectRatio: Bool,
        virtualDepthBasePercent: Double,
        depthGamma: Double,
        exportLayoutRaw: String,
        exportImageFormatRaw: String
    ) {
        self.updatedAt = max(self.updatedAt, updatedAt)
        self.isSwapped = isSwapped
        self.windowShiftX = windowShiftX
        self.stereoCardModeRaw = stereoCardModeRaw
        self.frameStyleRaw = frameStyleRaw
        self.autoColorModeRaw = autoColorModeRaw
        self.keepOriginalAspectRatio = keepOriginalAspectRatio
        self.virtualDepthBasePercent = virtualDepthBasePercent
        self.depthGamma = depthGamma
        self.exportLayoutRaw = exportLayoutRaw
        self.exportImageFormatRaw = exportImageFormatRaw
    }
}

/// 起動・フォルダ追加時の自動ステレオ検証による初期設定記録（手動設定とは別枠・不変）
struct InitialStereoVerificationRecord: Codable, Equatable, Sendable {
    var verifiedAt: Date
    var statusKind: String // "ok", "warning", "error"
    var warningMessage: String?
    var verticalRMSE: Double
    var disparityRangePercent: Double
    var isPseudoscopic: Bool
    var isStereoMismatch: Bool
    var autoWindowShiftX: Double
    var autoIsSwapped: Bool
    var autoMaskGuide: FolderMaskGuideOverride?
    var ocrBottomCaption: String? = nil
    var ocrTopCenter: String? = nil
    var ocrLeftMargin: String? = nil
    var ocrRightMargin: String? = nil
}

/// ワークスペースフォルダ直下の ViewStereo_Settings.json ドキュメント
struct FolderSettingsDocument: Codable, Sendable {
    var version: Int = 2
    var updatedAt: Date
    var items: [String: FolderItemSettings]
    var initialVerifications: [String: InitialStereoVerificationRecord]? = nil
}

/// ローカルライブラリ内の 1 画像ファイルに対応する個別設定レコード（items/<itemHash>.json）
struct LibraryItemRecord: Codable, Sendable {
    var version: Int = 1
    var relKey: String
    var updatedAt: Date
    var settings: FolderItemSettings?
    var initialVerification: InitialStereoVerificationRecord?
    var fingerprint: String? = nil
}

/// フォルダ単位設定ファイルの読み書きと相対キー解決を担当するストア
enum WorkspaceFolderSettingsStore {
    static let filename = "ViewStereo_Settings.json"

    static func legacyFileURL(in folder: URL) -> URL {
        folder.standardizedFileURL.appendingPathComponent(filename, isDirectory: false)
    }

    static func fileURL(in folder: URL) -> URL {
        let lib = ViewStereoLibraryManager.shared
        if lib.useCentralLibrary {
            return lib.settingsItemsDirectory(for: folder)
        }
        return legacyFileURL(in: folder)
    }

    static func relativeKey(for fileURL: URL, in folder: URL) -> String? {
        let stdFolderPath = folder.standardizedFileURL.path
        let stdFilePath = fileURL.standardizedFileURL.path
        let prefix = stdFolderPath.hasSuffix("/") ? stdFolderPath : stdFolderPath + "/"
        guard stdFilePath.hasPrefix(prefix) else { return nil }
        let rel = String(stdFilePath.dropFirst(prefix.count))
        return rel.isEmpty ? nil : rel
    }

    static func load(from folder: URL) -> FolderSettingsDocument? {
        let lib = ViewStereoLibraryManager.shared
        let fm = FileManager.default

        if lib.useCentralLibrary {
            let itemsDir = lib.settingsItemsDirectory(for: folder)
            if let fileURLs = try? fm.contentsOfDirectory(
                at: itemsDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                let jsonFiles = fileURLs.filter { $0.pathExtension.lowercased() == "json" }
                if !jsonFiles.isEmpty {
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    var items: [String: FolderItemSettings] = [:]
                    var verifications: [String: InitialStereoVerificationRecord] = [:]
                    var latestDate = Date.distantPast
                    for fileURL in jsonFiles {
                        guard let data = try? Data(contentsOf: fileURL),
                              let rec = try? decoder.decode(LibraryItemRecord.self, from: data) else {
                            continue
                        }
                        if rec.updatedAt > latestDate {
                            latestDate = rec.updatedAt
                        }
                        if let s = rec.settings {
                            items[rec.relKey] = s
                        }
                        if let v = rec.initialVerification {
                            verifications[rec.relKey] = v
                        }
                    }
                    if !items.isEmpty || !verifications.isEmpty {
                        return FolderSettingsDocument(
                            version: 2,
                            updatedAt: latestDate == .distantPast ? Date() : latestDate,
                            items: items,
                            initialVerifications: verifications.isEmpty ? nil : verifications
                        )
                    }
                }
            }

            // 既存の単一 ViewStereo_Settings.json（ライブラリ内旧形式 or 画像フォルダ直下）からの自動マイグレーション
            let centralSingleURL = lib.settingsFileURL(for: folder)
            let legacyURL = legacyFileURL(in: folder)
            let sourceURL: URL? = fm.fileExists(atPath: centralSingleURL.path)
                ? centralSingleURL
                : (fm.fileExists(atPath: legacyURL.path) ? legacyURL : nil)

            if let srcURL = sourceURL {
                do {
                    let data = try Data(contentsOf: srcURL)
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    let doc = try decoder.decode(FolderSettingsDocument.self, from: data)
                    _ = try save(doc, to: folder)
                    if srcURL == centralSingleURL {
                        let backupURL = lib.migratedSettingsFileURL(for: folder)
                        try? fm.removeItem(at: backupURL)
                        try? fm.moveItem(at: centralSingleURL, to: backupURL)
                    }
                    return doc
                } catch {
                    NSLog("[WorkspaceFolderSettings] Failed to migrate %@: %@", srcURL.path, error.localizedDescription)
                }
            }
            return nil
        }

        // 元フォルダ直下モード（useCentralLibrary == false）
        let url = legacyFileURL(in: folder)
        if fm.fileExists(atPath: url.path) {
            do {
                let data = try Data(contentsOf: url)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                return try decoder.decode(FolderSettingsDocument.self, from: data)
            } catch {
                NSLog("[WorkspaceFolderSettings] Failed to load %@: %@", url.path, error.localizedDescription)
                return nil
            }
        }
        return nil
    }

    static func saveItem(
        relKey: String,
        settings: FolderItemSettings?,
        initialVerification: InitialStereoVerificationRecord?,
        in folder: URL,
        fingerprint: String? = nil
    ) throws {
        let lib = ViewStereoLibraryManager.shared
        guard lib.useCentralLibrary else { return }

        let fileURL = lib.itemSettingsFileURL(for: relKey, in: folder)
        if settings == nil && initialVerification == nil {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }

        let itemsDir = lib.settingsItemsDirectory(for: folder)
        try FileManager.default.createDirectory(at: itemsDir, withIntermediateDirectories: true)

        var existing: LibraryItemRecord? = nil
        if let existingData = try? Data(contentsOf: fileURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            existing = try? decoder.decode(LibraryItemRecord.self, from: existingData)
        }

        let mergedVerification = initialVerification ?? existing?.initialVerification
        var mergedSettings = settings
        if var s = mergedSettings {
            let hasValidAutoShift = (s.autoOptimalShiftX.map { abs($0) > 1e-6 } ?? false)
            if !hasValidAutoShift {
                if let prev = existing?.settings?.autoOptimalShiftX, abs(prev) > 1e-6 {
                    s.autoOptimalShiftX = prev
                } else if let verShift = initialVerification?.autoWindowShiftX, abs(verShift) > 1e-6 {
                    s.autoOptimalShiftX = verShift
                } else if let prevVerShift = existing?.initialVerification?.autoWindowShiftX, abs(prevVerShift) > 1e-6 {
                    s.autoOptimalShiftX = prevVerShift
                }
            }
            if s.autoMaskGuide == nil {
                s.autoMaskGuide = existing?.settings?.autoMaskGuide
                    ?? initialVerification?.autoMaskGuide
                    ?? existing?.initialVerification?.autoMaskGuide
            }
            mergedSettings = s
        }

        var resolvedFingerprint = fingerprint ?? existing?.fingerprint
        if resolvedFingerprint == nil {
            let sourceFileURL = folder.standardizedFileURL.appendingPathComponent(relKey, isDirectory: false)
            resolvedFingerprint = ViewStereoLibraryManager.fastFingerprint(for: sourceFileURL)
        }

        let record = LibraryItemRecord(
            version: 1,
            relKey: relKey,
            updatedAt: mergedSettings?.updatedAt ?? mergedVerification?.verifiedAt ?? Date(),
            settings: mergedSettings,
            initialVerification: mergedVerification,
            fingerprint: resolvedFingerprint
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(record)
        try data.write(to: fileURL, options: [.atomic])
        lib.recordFolderAccess(folder)
    }

    @discardableResult
    static func save(_ document: FolderSettingsDocument, to folder: URL) throws -> URL {
        let lib = ViewStereoLibraryManager.shared
        if lib.useCentralLibrary {
            let itemsDir = lib.settingsItemsDirectory(for: folder)
            try FileManager.default.createDirectory(at: itemsDir, withIntermediateDirectories: true)
            var allKeys = Set(document.items.keys)
            if let verKeys = document.initialVerifications?.keys {
                allKeys.formUnion(verKeys)
            }
            for key in allKeys {
                try saveItem(
                    relKey: key,
                    settings: document.items[key],
                    initialVerification: document.initialVerifications?[key],
                    in: folder
                )
            }
            lib.recordFolderAccess(folder)
            return itemsDir
        }

        let url = legacyFileURL(in: folder)
        let parentDir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(document)
        try data.write(to: url, options: [.atomic])
        return url
    }

    /// 中央ライブラリに保存されている指定フォルダの設定を、元フォルダ直下の ViewStereo_Settings.json へ逆書き出しする
    @discardableResult
    static func exportPortableSettings(for folder: URL) throws -> (outputURL: URL, itemCount: Int) {
        let stdFolder = folder.standardizedFileURL
        guard FileManager.default.fileExists(atPath: stdFolder.path) else {
            throw NSError(
                domain: "ViewStereoLibrary",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Target folder does not exist: \(stdFolder.path)"]
            )
        }
        guard let doc = load(from: stdFolder) else {
            throw NSError(
                domain: "ViewStereoLibrary",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "No saved settings found in library for \(stdFolder.lastPathComponent)."]
            )
        }
        let url = legacyFileURL(in: stdFolder)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(doc)
        try data.write(to: url, options: [.atomic])
        return (url, doc.items.count)
    }
}
