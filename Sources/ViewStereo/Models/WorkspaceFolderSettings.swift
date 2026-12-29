import Foundation
import StereoStudioCore

// MARK: - フォルダ単位の個別設定ファイル（ViewStereo_Settings.json）

/// 1クリックマスク補正でユーザーが確定したガイド枠・アーチ曲率のオーバーライド設定
struct FolderMaskGuideOverride: Codable, Equatable, Sendable {
    let boxL: InteractivePromptBox
    let boxR: InteractivePromptBox
    let topArchRatio: Double
    let botRoundRatio: Double
    var insetRatio: Double? = nil
    var skewAngleDeg: Double? = nil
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
    /// 自動カラーマッチングエンジン種別（旧 JSON 互換のため Optional、`nil` 時は `.raftSpatial`）
    var autoColorEngineRaw: String? = nil
    /// 自動カラーマッチング強度 `0.0...1.0`（旧 JSON 互換のため Optional、`nil` 時は `1.0`）
    var autoColorStrength: Double? = nil
    var keepOriginalAspectRatio: Bool
    var usePersonMotionMask: Bool
    var useAttentionSaliency: Bool
    var removeUnilateralNoise: Bool

    // ステレオウィンドウ・左右スワップ・ネガポジ反転・実写視差量調整
    var isSwapped: Bool
    var isNegativeInverted: Bool? = nil
    var windowShiftX: Double
    /// 実写ステレオ視差量調整倍率 `0.50...1.50`（旧 JSON 互換のため Optional、`nil` 時は `1.0` バイパス）
    var stereoBaselineScale: Double? = nil

    // カスタムガイドマスク（1クリックマスク補正で枠・アーチを確定した場合）
    var maskGuideOverride: FolderMaskGuideOverride?
    // 湾曲台紙（Curved Mount）3D円筒面＋4隅ホモグラフィ補正（未調整 isIdentity 時は nil）
    var cardDewarpParams: CardDewarpParams? = nil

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
    var cardDigestLanguageRaw: String? = nil
    var cardDigestManualPrimary: String? = nil
    var cardDigestManualSecondary: String? = nil

    // 退色復元・彩色
    var isRestorationEnabled: Bool
    var removeRedStamp: Bool? = nil
    /// Cross-Eye Patching（片側破損の相互補完）設定（旧 JSON / .vstereo 互換のため Optional）
    var crossEyePatchEnabled: Bool? = nil
    var crossEyePatchTargetEyeRaw: String? = nil
    var crossEyePatchStrokes: [StereoCrossEyeStroke]? = nil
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

    // AI 構造化メタデータの手動確定オーバーライド（ユーザー確定値・AI 再実行で絶対に上書きしない）
    var archivalMetadataOverride: VersoArchivalMetadata? = nil
    var archivalTranslationJa: String? = nil

    // 裏面（Verso）ペアリング・正立角度の手動設定（Optional 追記で旧 JSON 100% 後方互換）
    var versoRelativePath: String? = nil
    var versoPairingDisabled: Bool? = nil
    var versoRotationOverride: Int? = nil

    /// タイムスタンプ（updatedAt）を除き、すべての調整値・設定値が一致しているかを比較する
    var resolvedCrossEyePatchOptions: StereoCrossEyePatchOptions {
        StereoCrossEyePatchOptions(
            isEnabled: crossEyePatchEnabled ?? false,
            targetEye: crossEyePatchTargetEyeRaw.flatMap { StereoCrossEyeTargetEye(rawValue: $0) } ?? .auto,
            manualStrokes: crossEyePatchStrokes ?? []
        )
    }

    func isSameValues(as other: FolderItemSettings) -> Bool {
        return stereoCardModeRaw == other.stereoCardModeRaw
            && useCoreMLCardSegmentation == other.useCoreMLCardSegmentation
            && frameStyleRaw == other.frameStyleRaw
            && autoAlignOnLoad == other.autoAlignOnLoad
            && autoColorModeRaw == other.autoColorModeRaw
            && resolvedAutoColorEngine == other.resolvedAutoColorEngine
            && abs(resolvedAutoColorStrength - other.resolvedAutoColorStrength) < 1e-4
            && keepOriginalAspectRatio == other.keepOriginalAspectRatio
            && usePersonMotionMask == other.usePersonMotionMask
            && useAttentionSaliency == other.useAttentionSaliency
            && removeUnilateralNoise == other.removeUnilateralNoise
            && isSwapped == other.isSwapped
            && (isNegativeInverted ?? false) == (other.isNegativeInverted ?? false)
            && abs(windowShiftX - other.windowShiftX) < 1e-4
            && abs(resolvedStereoBaselineScale - other.resolvedStereoBaselineScale) < 1e-4
            && maskGuideOverride == other.maskGuideOverride
            && ((cardDewarpParams?.isIdentity ?? true) ? nil : cardDewarpParams) == ((other.cardDewarpParams?.isIdentity ?? true) ? nil : other.cardDewarpParams)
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
            && cardDigestLanguageRaw == other.cardDigestLanguageRaw
            && (cardDigestManualPrimary ?? "") == (other.cardDigestManualPrimary ?? "")
            && (cardDigestManualSecondary ?? "") == (other.cardDigestManualSecondary ?? "")
            && isRestorationEnabled == other.isRestorationEnabled
            && (removeRedStamp ?? false) == (other.removeRedStamp ?? false)
            && (crossEyePatchEnabled ?? false) == (other.crossEyePatchEnabled ?? false)
            && (crossEyePatchTargetEyeRaw ?? StereoCrossEyeTargetEye.auto.rawValue) == (other.crossEyePatchTargetEyeRaw ?? StereoCrossEyeTargetEye.auto.rawValue)
            && (crossEyePatchStrokes ?? []) == (other.crossEyePatchStrokes ?? [])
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
            && archivalMetadataOverride == other.archivalMetadataOverride
            && archivalTranslationJa == other.archivalTranslationJa
            && versoRelativePath == other.versoRelativePath
            && (versoPairingDisabled ?? false) == (other.versoPairingDisabled ?? false)
            && versoRotationOverride == other.versoRotationOverride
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
    /// 手動設定ファイルから自動推定フィールドを除外したクリーンなコピーを返す
    func strippingAutoFields() -> FolderItemSettings {
        var copy = self
        copy.autoOptimalShiftX = nil
        copy.autoMaskGuide = nil
        return copy
    }

    var resolvedAutoColorEngine: StereoAutoColorEngine {
        guard let raw = autoColorEngineRaw, let engine = StereoAutoColorEngine(rawValue: raw) else {
            return .raftSpatial
        }
        return engine
    }

    var resolvedAutoColorStrength: Double {
        min(max(autoColorStrength ?? 1.0, 0.0), 1.0)
    }

    var resolvedStereoBaselineScale: Double {
        min(max(stereoBaselineScale ?? 1.0, 0.50), 1.50)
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

/// 言語 AI（Gemma 4 E2B / Apple FoundationModels / ルールベースフォールバック）による自動抽出キャッシュ（`auto/<itemHash>.json` 保存枠）
/// - Diplomatic 原本翻刻層・無銘カード視覚解析層はすべて Optional で後方互換維持し、既存 Vision OCR 層・手動確定 `items/` とは厳格分離する。
struct ArchivalLLMCacheRecord: Codable, Equatable, Sendable {
    var metadata: VersoArchivalMetadata
    var rawSourceHash: String
    /// 実際に LLM へ渡した入力 OCR 生テキスト（インスペクタ参照用・透明化）
    var sourceInputText: String? = nil
    var strategyRaw: String
    var extractedAt: Date
    var translatedTextJa: String? = nil
    var translatedSourceHash: String? = nil
    var translatedAt: Date? = nil
    var translationUnexpectedScripts: [String]? = nil
    /// VLM による Diplomatic 原本翻刻テキスト（旧綴り・旧字を正規化しない原本層）
    var diplomaticTranscription: String? = nil
    /// VLM により本文から分離抽出されたスタンプ・印鑑テキスト
    var diplomaticStampText: String? = nil
    var diplomaticExtractedAt: Date? = nil
    /// 無銘カード／正面画像の VLM 視覚解説（英・日）・IPTC タグ候補・推定年代/地域
    var visualDescriptionEn: String? = nil
    var visualDescriptionJa: String? = nil
    var visualIPTCKeywords: [String]? = nil
    var visualEstimatedEra: String? = nil
    var visualEstimatedRegion: String? = nil
    var visualAnalyzedAt: Date? = nil
}

/// 裏面専用 Vision OCR（`StereoCardVersoAnalyzer`）の自動キャッシュ（`auto/<itemHash>.json` 保存枠）
struct VersoOCRCacheRecord: Codable, Equatable, Sendable {
    var extractedText: String
    /// 自動プローブで検出された正立回転角（0 / 90 / 180 / 270 時計回り）
    var detectedRotationDeg: Int
    /// 実際に OCR 適用した回転角（`versoRotationOverride` 反映後）
    var appliedRotationDeg: Int
    var isLikelyCatalogList: Bool
    /// 裏面ファイルの指紋（相対パス＋サイズ＋更新日時）
    var versoFingerprint: String
    var extractedAt: Date
}

/// ワークスペースフォルダ直下の ViewStereo_Settings.json ドキュメント（手動設定用）
struct FolderSettingsDocument: Codable, Sendable {
    var version: Int = 3
    var updatedAt: Date
    var items: [String: FolderItemSettings]
    /// v2以前の旧形式との読み込み互換用（v3以降の保存時は nil にして自動設定ファイルへ分離）
    var initialVerifications: [String: InitialStereoVerificationRecord]? = nil
    /// 自動 AI メタデータキャッシュ（実行時ロード・保存受け渡し用。手動 ViewStereo_Settings.json 書き出し時は nil にして自動ファイルへ分離）
    var archivalLLMByKey: [String: ArchivalLLMCacheRecord]? = nil
    /// 裏面 OCR 自動キャッシュ（実行時ロード・保存受け渡し用。手動 ViewStereo_Settings.json 書き出し時は nil にして自動ファイルへ分離）
    var versoOCRByKey: [String: VersoOCRCacheRecord]? = nil
}

/// ワークスペースフォルダ直下の ViewStereo_AutoSettings.json ドキュメント（自動設定・初期検証用）
struct FolderAutoSettingsDocument: Codable, Sendable {
    var version: Int = 1
    var updatedAt: Date
    var initialVerifications: [String: InitialStereoVerificationRecord]
    var archivalLLMByKey: [String: ArchivalLLMCacheRecord]? = nil
    var versoOCRByKey: [String: VersoOCRCacheRecord]? = nil
}

/// ローカルライブラリ内の 1 画像ファイルに対応する手動設定レコード（items/<itemHash>.json）
struct LibraryItemRecord: Codable, Sendable {
    var version: Int = 2
    var relKey: String
    var updatedAt: Date
    var settings: FolderItemSettings?
    /// v1以前の旧形式との読み込み互換用（v2以降の保存時は nil にして auto/<itemHash>.json へ分離）
    var initialVerification: InitialStereoVerificationRecord? = nil
    var fingerprint: String? = nil
}

/// ローカルライブラリ内の 1 画像ファイルに対応する自動設定・初期検証レコード（auto/<itemHash>.json）
struct LibraryAutoItemRecord: Codable, Sendable {
    var version: Int = 1
    var relKey: String
    var updatedAt: Date
    var initialVerification: InitialStereoVerificationRecord?
    var archivalLLM: ArchivalLLMCacheRecord? = nil
    var versoOCR: VersoOCRCacheRecord? = nil
    var fingerprint: String? = nil
}

/// フォルダ単位設定ファイルの読み書きと相対キー解決を担当するストア
enum WorkspaceFolderSettingsStore {
    static let filename = "ViewStereo_Settings.json"
    static let autoFilename = "ViewStereo_AutoSettings.json"

    static func legacyFileURL(in folder: URL) -> URL {
        folder.standardizedFileURL.appendingPathComponent(filename, isDirectory: false)
    }

    static func legacyAutoFileURL(in folder: URL) -> URL {
        folder.standardizedFileURL.appendingPathComponent(autoFilename, isDirectory: false)
    }

    static func fileURL(in folder: URL) -> URL {
        let lib = ViewStereoLibraryManager.shared
        if lib.useCentralLibrary {
            return lib.settingsItemsDirectory(for: folder)
        }
        return legacyFileURL(in: folder)
    }

    static func relativeKey(for fileURL: URL, in folder: URL) -> String? {
        if let origin = ViewMasterReelProcessor.origin(forExtractedURL: fileURL),
           let logical = origin.logicalRelativeKey(in: folder) {
            return logical
        }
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
            let autoDir = lib.settingsAutoDirectory(for: folder)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            var items: [String: FolderItemSettings] = [:]
            var verifications: [String: InitialStereoVerificationRecord] = [:]
            var archivalLLMMap: [String: ArchivalLLMCacheRecord] = [:]
            var versoOCRMap: [String: VersoOCRCacheRecord] = [:]
            var legacySplitKeys: Set<String> = []
            var latestDate = Date.distantPast

            // 1. 手動設定（items/*.json）の読み込み
            if let fileURLs = try? fm.contentsOfDirectory(
                at: itemsDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                for fileURL in fileURLs where fileURL.pathExtension.lowercased() == "json" {
                    guard let data = try? Data(contentsOf: fileURL),
                          let rec = try? decoder.decode(LibraryItemRecord.self, from: data) else {
                        continue
                    }
                    if rec.updatedAt > latestDate {
                        latestDate = rec.updatedAt
                    }
                    if let s = rec.settings {
                        items[rec.relKey] = s
                        if s.autoOptimalShiftX != nil || s.autoMaskGuide != nil {
                            legacySplitKeys.insert(rec.relKey)
                        }
                    }
                    if let v = rec.initialVerification {
                        verifications[rec.relKey] = v
                        legacySplitKeys.insert(rec.relKey)
                    }
                }
            }

            // 2. 自動設定（auto/*.json）の読み込み（分離ファイル側を優先）
            if let autoURLs = try? fm.contentsOfDirectory(
                at: autoDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                for fileURL in autoURLs where fileURL.pathExtension.lowercased() == "json" {
                    guard let data = try? Data(contentsOf: fileURL),
                          let rec = try? decoder.decode(LibraryAutoItemRecord.self, from: data) else {
                        continue
                    }
                    if rec.updatedAt > latestDate {
                        latestDate = rec.updatedAt
                    }
                    if let ver = rec.initialVerification {
                        verifications[rec.relKey] = ver
                    }
                    if let ai = rec.archivalLLM {
                        archivalLLMMap[rec.relKey] = ai
                    }
                    if let verso = rec.versoOCR {
                        versoOCRMap[rec.relKey] = verso
                    }
                }
            }

            // 旧 v1 形式（1ファイル混在）から v2 分離形式へ透過マイグレーション
            if !legacySplitKeys.isEmpty {
                for key in legacySplitKeys {
                    try? saveItem(
                        relKey: key,
                        settings: items[key],
                        initialVerification: verifications[key],
                        archivalLLM: archivalLLMMap[key],
                        versoOCR: versoOCRMap[key],
                        in: folder
                    )
                }
            }

            if !items.isEmpty || !verifications.isEmpty || !archivalLLMMap.isEmpty || !versoOCRMap.isEmpty {
                return FolderSettingsDocument(
                    version: 3,
                    updatedAt: latestDate == .distantPast ? Date() : latestDate,
                    items: items,
                    initialVerifications: verifications.isEmpty ? nil : verifications,
                    archivalLLMByKey: archivalLLMMap.isEmpty ? nil : archivalLLMMap,
                    versoOCRByKey: versoOCRMap.isEmpty ? nil : versoOCRMap
                )
            }

            // 既存の単一 ViewStereo_Settings.json / ViewStereo_AutoSettings.json からの自動マイグレーション
            let centralSingleURL = lib.settingsFileURL(for: folder)
            let legacyURL = legacyFileURL(in: folder)
            let legacyAutoURL = legacyAutoFileURL(in: folder)
            let sourceURL: URL? = fm.fileExists(atPath: centralSingleURL.path)
                ? centralSingleURL
                : (fm.fileExists(atPath: legacyURL.path) ? legacyURL : nil)

            var migratedDoc: FolderSettingsDocument? = nil
            if let srcURL = sourceURL {
                do {
                    let data = try Data(contentsOf: srcURL)
                    migratedDoc = try decoder.decode(FolderSettingsDocument.self, from: data)
                } catch {
                    NSLog("[WorkspaceFolderSettings] Failed to migrate %@: %@", srcURL.path, error.localizedDescription)
                }
            }
            if fm.fileExists(atPath: legacyAutoURL.path),
               let autoData = try? Data(contentsOf: legacyAutoURL),
               let autoDoc = try? decoder.decode(FolderAutoSettingsDocument.self, from: autoData) {
                var base = migratedDoc ?? FolderSettingsDocument(version: 3, updatedAt: autoDoc.updatedAt, items: [:], initialVerifications: nil)
                var mergedVer = base.initialVerifications ?? [:]
                for (k, v) in autoDoc.initialVerifications {
                    mergedVer[k] = v
                }
                base.initialVerifications = mergedVer
                if let aiMap = autoDoc.archivalLLMByKey, !aiMap.isEmpty {
                    var mergedAI = base.archivalLLMByKey ?? [:]
                    for (k, v) in aiMap {
                        mergedAI[k] = v
                    }
                    base.archivalLLMByKey = mergedAI
                }
                if let versoMap = autoDoc.versoOCRByKey, !versoMap.isEmpty {
                    var mergedVerso = base.versoOCRByKey ?? [:]
                    for (k, v) in versoMap {
                        mergedVerso[k] = v
                    }
                    base.versoOCRByKey = mergedVerso
                }
                base.updatedAt = max(base.updatedAt, autoDoc.updatedAt)
                migratedDoc = base
            }
            if let doc = migratedDoc {
                do {
                    _ = try save(doc, to: folder)
                    if sourceURL == centralSingleURL {
                        let backupURL = lib.migratedSettingsFileURL(for: folder)
                        try? fm.removeItem(at: backupURL)
                        try? fm.moveItem(at: centralSingleURL, to: backupURL)
                    }
                    return doc
                } catch {
                    NSLog("[WorkspaceFolderSettings] Failed to save migrated doc: %@", error.localizedDescription)
                }
            }
            return nil
        }

        // 元フォルダ直下モード（useCentralLibrary == false）
        let url = legacyFileURL(in: folder)
        let autoURL = legacyAutoFileURL(in: folder)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var manualDoc: FolderSettingsDocument? = nil
        if fm.fileExists(atPath: url.path) {
            do {
                let data = try Data(contentsOf: url)
                manualDoc = try decoder.decode(FolderSettingsDocument.self, from: data)
            } catch {
                NSLog("[WorkspaceFolderSettings] Failed to load %@: %@", url.path, error.localizedDescription)
            }
        }

        var autoDoc: FolderAutoSettingsDocument? = nil
        if fm.fileExists(atPath: autoURL.path) {
            do {
                let data = try Data(contentsOf: autoURL)
                autoDoc = try decoder.decode(FolderAutoSettingsDocument.self, from: data)
            } catch {
                NSLog("[WorkspaceFolderSettings] Failed to load %@: %@", autoURL.path, error.localizedDescription)
            }
        }

        if manualDoc == nil && autoDoc == nil {
            return nil
        }

        var mergedVerifications = manualDoc?.initialVerifications ?? [:]
        if let autoVer = autoDoc?.initialVerifications {
            for (k, v) in autoVer {
                mergedVerifications[k] = v
            }
        }
        let mergedAI = autoDoc?.archivalLLMByKey
        let mergedVerso = autoDoc?.versoOCRByKey
        let latest = max(manualDoc?.updatedAt ?? .distantPast, autoDoc?.updatedAt ?? .distantPast)
        return FolderSettingsDocument(
            version: 3,
            updatedAt: latest == .distantPast ? Date() : latest,
            items: manualDoc?.items ?? [:],
            initialVerifications: mergedVerifications.isEmpty ? nil : mergedVerifications,
            archivalLLMByKey: (mergedAI?.isEmpty ?? true) ? nil : mergedAI,
            versoOCRByKey: (mergedVerso?.isEmpty ?? true) ? nil : mergedVerso
        )
    }

    /// `auto/<itemHash>.json`（または `ViewStereo_AutoSettings.json`）内の AI メタデータキャッシュのみを安全に更新する。
    /// ユーザーが手動編集・確定した `items/<itemHash>.json`（`FolderItemSettings`）には一切触れない。
    static func saveArchivalLLMCache(
        relKey: String,
        record: ArchivalLLMCacheRecord,
        in folder: URL
    ) throws {
        let lib = ViewStereoLibraryManager.shared
        let fm = FileManager.default
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if lib.useCentralLibrary {
            let autoDir = lib.settingsAutoDirectory(for: folder)
            try fm.createDirectory(at: autoDir, withIntermediateDirectories: true)
            let autoFileURL = lib.itemAutoSettingsFileURL(for: relKey, in: folder)

            var existingAuto: LibraryAutoItemRecord? = nil
            if let existingData = try? Data(contentsOf: autoFileURL) {
                existingAuto = try? decoder.decode(LibraryAutoItemRecord.self, from: existingData)
            }
            let sourceFileURL = folder.standardizedFileURL.appendingPathComponent(relKey, isDirectory: false)
            let fp = existingAuto?.fingerprint ?? ViewStereoLibraryManager.fastFingerprint(for: sourceFileURL)

            let updated = LibraryAutoItemRecord(
                version: 1,
                relKey: relKey,
                updatedAt: max(existingAuto?.updatedAt ?? .distantPast, record.extractedAt),
                initialVerification: existingAuto?.initialVerification,
                archivalLLM: record,
                versoOCR: existingAuto?.versoOCR,
                fingerprint: fp
            )
            let data = try encoder.encode(updated)
            try data.write(to: autoFileURL, options: [.atomic])
            lib.recordFolderAccess(folder)
        } else {
            let autoURL = legacyAutoFileURL(in: folder)
            var existingDoc: FolderAutoSettingsDocument
            if let data = try? Data(contentsOf: autoURL),
               let decoded = try? decoder.decode(FolderAutoSettingsDocument.self, from: data) {
                existingDoc = decoded
            } else {
                existingDoc = FolderAutoSettingsDocument(version: 1, updatedAt: Date(), initialVerifications: [:], archivalLLMByKey: [:])
            }
            var map = existingDoc.archivalLLMByKey ?? [:]
            map[relKey] = record
            existingDoc.archivalLLMByKey = map
            existingDoc.updatedAt = Date()
            try fm.createDirectory(at: autoURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(existingDoc)
            try data.write(to: autoURL, options: [.atomic])
        }
    }

    /// `auto/<itemHash>.json`（または `ViewStereo_AutoSettings.json`）内の裏面 OCR キャッシュのみを安全に更新する。
    /// ユーザーが手動編集・確定した `items/<itemHash>.json`（`FolderItemSettings`）には一切触れない。
    static func saveVersoOCRCache(
        relKey: String,
        record: VersoOCRCacheRecord,
        in folder: URL
    ) throws {
        let lib = ViewStereoLibraryManager.shared
        let fm = FileManager.default
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if lib.useCentralLibrary {
            let autoDir = lib.settingsAutoDirectory(for: folder)
            try fm.createDirectory(at: autoDir, withIntermediateDirectories: true)
            let autoFileURL = lib.itemAutoSettingsFileURL(for: relKey, in: folder)

            var existingAuto: LibraryAutoItemRecord? = nil
            if let existingData = try? Data(contentsOf: autoFileURL) {
                existingAuto = try? decoder.decode(LibraryAutoItemRecord.self, from: existingData)
            }
            let sourceFileURL = folder.standardizedFileURL.appendingPathComponent(relKey, isDirectory: false)
            let fp = existingAuto?.fingerprint ?? ViewStereoLibraryManager.fastFingerprint(for: sourceFileURL)

            let updated = LibraryAutoItemRecord(
                version: 1,
                relKey: relKey,
                updatedAt: max(existingAuto?.updatedAt ?? .distantPast, record.extractedAt),
                initialVerification: existingAuto?.initialVerification,
                archivalLLM: existingAuto?.archivalLLM,
                versoOCR: record,
                fingerprint: fp
            )
            let data = try encoder.encode(updated)
            try data.write(to: autoFileURL, options: [.atomic])
            lib.recordFolderAccess(folder)
        } else {
            let autoURL = legacyAutoFileURL(in: folder)
            var existingDoc: FolderAutoSettingsDocument
            if let data = try? Data(contentsOf: autoURL),
               let decoded = try? decoder.decode(FolderAutoSettingsDocument.self, from: data) {
                existingDoc = decoded
            } else {
                existingDoc = FolderAutoSettingsDocument(version: 1, updatedAt: Date(), initialVerifications: [:], archivalLLMByKey: nil, versoOCRByKey: [:])
            }
            var map = existingDoc.versoOCRByKey ?? [:]
            map[relKey] = record
            existingDoc.versoOCRByKey = map
            existingDoc.updatedAt = Date()
            try fm.createDirectory(at: autoURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(existingDoc)
            try data.write(to: autoURL, options: [.atomic])
        }
    }

    static func saveItem(
        relKey: String,
        settings: FolderItemSettings?,
        initialVerification: InitialStereoVerificationRecord?,
        archivalLLM: ArchivalLLMCacheRecord? = nil,
        versoOCR: VersoOCRCacheRecord? = nil,
        in folder: URL,
        fingerprint: String? = nil
    ) throws {
        let lib = ViewStereoLibraryManager.shared
        guard lib.useCentralLibrary else { return }

        let fm = FileManager.default
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        let sourceFileURL = folder.standardizedFileURL.appendingPathComponent(relKey, isDirectory: false)
        var cachedFingerprint = fingerprint
        func resolveFingerprint(existing: String?) -> String? {
            if let fp = existing, !fp.isEmpty { return fp }
            if let fp = cachedFingerprint, !fp.isEmpty { return fp }
            cachedFingerprint = ViewStereoLibraryManager.fastFingerprint(for: sourceFileURL)
            return cachedFingerprint
        }

        // 1. 手動設定ファイル（items/<itemHash>.json）の保存または削除
        let manualFileURL = lib.itemSettingsFileURL(for: relKey, in: folder)
        if let s = settings {
            let itemsDir = lib.settingsItemsDirectory(for: folder)
            try fm.createDirectory(at: itemsDir, withIntermediateDirectories: true)

            var existingFP: String? = nil
            if let existingData = try? Data(contentsOf: manualFileURL) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                existingFP = (try? decoder.decode(LibraryItemRecord.self, from: existingData))?.fingerprint
            }

            let record = LibraryItemRecord(
                version: 2,
                relKey: relKey,
                updatedAt: s.updatedAt,
                settings: s.strippingAutoFields(),
                initialVerification: nil,
                fingerprint: resolveFingerprint(existing: existingFP)
            )
            let data = try encoder.encode(record)
            try data.write(to: manualFileURL, options: [.atomic])
        } else {
            try? fm.removeItem(at: manualFileURL)
        }

        // 2. 自動設定ファイル（auto/<itemHash>.json）の保存（既存自動設定は nil 指定では消さない）
        if initialVerification != nil || archivalLLM != nil || versoOCR != nil {
            let autoDir = lib.settingsAutoDirectory(for: folder)
            try fm.createDirectory(at: autoDir, withIntermediateDirectories: true)
            let autoFileURL = lib.itemAutoSettingsFileURL(for: relKey, in: folder)

            var existingAuto: LibraryAutoItemRecord? = nil
            if let existingData = try? Data(contentsOf: autoFileURL) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                existingAuto = try? decoder.decode(LibraryAutoItemRecord.self, from: existingData)
            }

            let mergedVer = initialVerification ?? existingAuto?.initialVerification
            let mergedAI = archivalLLM ?? existingAuto?.archivalLLM
            let mergedVerso = versoOCR ?? existingAuto?.versoOCR
            let updatedAt = max(
                max(mergedVer?.verifiedAt ?? .distantPast, mergedAI?.extractedAt ?? .distantPast),
                mergedVerso?.extractedAt ?? .distantPast
            )

            let autoRecord = LibraryAutoItemRecord(
                version: 1,
                relKey: relKey,
                updatedAt: updatedAt == .distantPast ? Date() : updatedAt,
                initialVerification: mergedVer,
                archivalLLM: mergedAI,
                versoOCR: mergedVerso,
                fingerprint: resolveFingerprint(existing: existingAuto?.fingerprint)
            )
            let data = try encoder.encode(autoRecord)
            try data.write(to: autoFileURL, options: [.atomic])
        }

        if settings != nil || initialVerification != nil || archivalLLM != nil || versoOCR != nil {
            lib.recordFolderAccess(folder)
        }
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
            if let aiKeys = document.archivalLLMByKey?.keys {
                allKeys.formUnion(aiKeys)
            }
            if let versoKeys = document.versoOCRByKey?.keys {
                allKeys.formUnion(versoKeys)
            }
            for key in allKeys {
                try saveItem(
                    relKey: key,
                    settings: document.items[key],
                    initialVerification: document.initialVerifications?[key],
                    archivalLLM: document.archivalLLMByKey?[key],
                    versoOCR: document.versoOCRByKey?[key],
                    in: folder
                )
            }
            lib.recordFolderAccess(folder)
            return itemsDir
        }

        let fm = FileManager.default
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        // 1. 手動設定ファイル（ViewStereo_Settings.json）
        let url = legacyFileURL(in: folder)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let cleanItems = document.items.mapValues { $0.strippingAutoFields() }
        let manualDoc = FolderSettingsDocument(
            version: 3,
            updatedAt: document.updatedAt,
            items: cleanItems,
            initialVerifications: nil,
            archivalLLMByKey: nil,
            versoOCRByKey: nil
        )
        let data = try encoder.encode(manualDoc)
        try data.write(to: url, options: [.atomic])

        // 2. 自動設定ファイル（ViewStereo_AutoSettings.json）
        let hasVer = !(document.initialVerifications?.isEmpty ?? true)
        let hasAI = !(document.archivalLLMByKey?.isEmpty ?? true)
        let hasVerso = !(document.versoOCRByKey?.isEmpty ?? true)
        if hasVer || hasAI || hasVerso {
            let autoURL = legacyAutoFileURL(in: folder)
            let autoDoc = FolderAutoSettingsDocument(
                version: 1,
                updatedAt: document.updatedAt,
                initialVerifications: document.initialVerifications ?? [:],
                archivalLLMByKey: hasAI ? document.archivalLLMByKey : nil,
                versoOCRByKey: hasVerso ? document.versoOCRByKey : nil
            )
            let autoData = try encoder.encode(autoDoc)
            try autoData.write(to: autoURL, options: [.atomic])
        }

        return url
    }

    /// 中央ライブラリに保存されている指定フォルダの設定を、元フォルダ直下の ViewStereo_Settings.json（手動）と ViewStereo_AutoSettings.json（自動）へ逆書き出しする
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
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        let url = legacyFileURL(in: stdFolder)
        let cleanItems = doc.items.mapValues { $0.strippingAutoFields() }
        let manualDoc = FolderSettingsDocument(
            version: 3,
            updatedAt: doc.updatedAt,
            items: cleanItems,
            initialVerifications: nil
        )
        let data = try encoder.encode(manualDoc)
        try data.write(to: url, options: [.atomic])

        let hasVer = !(doc.initialVerifications?.isEmpty ?? true)
        let hasAI = !(doc.archivalLLMByKey?.isEmpty ?? true)
        let hasVerso = !(doc.versoOCRByKey?.isEmpty ?? true)
        if hasVer || hasAI || hasVerso {
            let autoURL = legacyAutoFileURL(in: stdFolder)
            let autoDoc = FolderAutoSettingsDocument(
                version: 1,
                updatedAt: doc.updatedAt,
                initialVerifications: doc.initialVerifications ?? [:],
                archivalLLMByKey: hasAI ? doc.archivalLLMByKey : nil,
                versoOCRByKey: hasVerso ? doc.versoOCRByKey : nil
            )
            let autoData = try encoder.encode(autoDoc)
            try autoData.write(to: autoURL, options: [.atomic])
        }

        return (url, doc.items.count)
    }
}

/// View-Master リール単位の手動オーバーライド（裏表反転・Scene 1 シフト・誤検出解除・微調整）の永続化ストア
enum ViewMasterReelOverrideStore {
    private static let filename = "ViewStereo_ViewMasterOverrides.json"
    private static let lock = NSLock()

    private struct Document: Codable {
        var version: Int = 1
        var updatedAt: Date
        var overrides: [String: ViewMasterReelOverride] // key: 元ファイルのファイル名 (lastPathComponent)
    }

    private static func storeFileURL(for directory: URL) -> URL {
        let lib = ViewStereoLibraryManager.shared
        if lib.useCentralLibrary {
            return lib.settingsDirectory(for: directory).appendingPathComponent(filename, isDirectory: false)
        }
        return directory.standardizedFileURL.appendingPathComponent(filename, isDirectory: false)
    }

    static func loadAll(in directory: URL) -> [String: ViewMasterReelOverride] {
        lock.lock()
        defer { lock.unlock() }
        let url = storeFileURL(for: directory)
        guard let data = try? Data(contentsOf: url) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Document.self, from: data).overrides) ?? [:]
    }

    static func override(for fileURL: URL) -> ViewMasterReelOverride? {
        let dir = fileURL.deletingLastPathComponent()
        let key = fileURL.lastPathComponent
        return loadAll(in: dir)[key]
    }

    static func save(_ override: ViewMasterReelOverride?, for fileURL: URL) {
        lock.lock()
        defer { lock.unlock() }
        let dir = fileURL.deletingLastPathComponent()
        let key = fileURL.lastPathComponent
        let url = storeFileURL(for: dir)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var map = (try? Data(contentsOf: url))
            .flatMap { try? decoder.decode(Document.self, from: $0).overrides } ?? [:]

        if let ov = override, !ov.isIdentity {
            map[key] = ov
        } else {
            map.removeValue(forKey: key)
        }

        let fm = FileManager.default
        if map.isEmpty {
            try? fm.removeItem(at: url)
            return
        }
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let doc = Document(version: 1, updatedAt: Date(), overrides: map)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(doc) {
            try? data.write(to: url, options: [.atomic])
        }
    }
}
