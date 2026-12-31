import AppKit
import Combine
import CoreGraphics
import ImageIO
import StereoCore
import StereoStudioCore
import SwiftUI
import UniformTypeIdentifiers
import simd

/// 表面/裏面 OCR・検索索引・オンデバイス Archival LLM（Gemma 4 E2B XPC）・Verso ペアリング/回転
extension ViewStereoViewModel {
    func clearCardMountTexts() {
        ocrGeneration += 1
        isRunningCardOCR = false
        cardDigestManualPrimary = ""
        cardDigestManualSecondary = ""
        cardBottomCaption = ""
        cardLeftMarginText = ""
        cardRightMarginText = ""
    }

    /// プレビューキャッシュから開いた直後（`currentMountContext == nil` かつ `cachedMountHint != nil`）も含め、
    /// 元ステレオカード台紙から OCR 読み取りが可能かどうか
    var hasCardMountForOCR: Bool {
        currentMountContext != nil || (cachedMountHint != nil && leftURL != nil)
    }

    func extractTextsFromOriginalCardMount() {
        let existingCtx = currentMountContext
        let targetURL = leftURL
        guard existingCtx != nil || (cachedMountHint != nil && targetURL != nil) else { return }

        ocrGeneration += 1
        let gen = ocrGeneration
        isRunningCardOCR = true
        statusMessage = "Recognizing text on original stereoview mount (Vision OCR)..."
        let cardMode = stereoCardMode
        let useCoreML = useCoreMLCardSegmentation
        let maskOverride = currentMaskGuideOverride
        let activeDewarp = cardDewarpParams.normalizedForPersistence

        Task {
            var resolvedCtx = existingCtx
            if resolvedCtx == nil, let url = targetURL {
                resolvedCtx = await Task.detached(priority: .userInitiated) {
                    let ingCtx = StereoIngestionContext(leftURL: url, rightURL: nil)
                    let overrides = StereoIngestionOverrides(
                        maskGuideOverride: maskOverride,
                        dewarpParams: activeDewarp
                    )
                    let ingested = StereoviewCardAdapter().tryExtract(
                        context: ingCtx,
                        cardMode: cardMode,
                        useCoreML: useCoreML,
                        overrides: overrides
                    )
                    return ingested?.mountContext ?? ingested?.rawMountContext
                }.value
                guard gen == self.ocrGeneration, self.leftURL == targetURL else { return }
                if let resolvedCtx {
                    self.currentMountContext = resolvedCtx
                }
            }

            guard let ctx = resolvedCtx else {
                guard gen == self.ocrGeneration else { return }
                self.isRunningCardOCR = false
                self.statusMessage = "No readable text detected on card mount."
                return
            }

            let recognized = await StereoCardMountRenderer.recognizeTextsFromOriginalMount(ctx: ctx)
            guard gen == self.ocrGeneration else { return }
            isRunningCardOCR = false
            cardBottomCaption = recognized.bottomCaption
            cardLeftMarginText = recognized.leftMargin
            cardRightMarginText = recognized.rightMargin
            let foundCount = [recognized.bottomCaption, recognized.leftMargin, recognized.rightMargin].filter { !$0.isEmpty }.count
            statusMessage = foundCount > 0
                ? "OCR extracted \(foundCount) text zone(s) from card mount."
                : "No readable text detected on card mount."

            // 初期検証レコードの OCR キャッシュおよび検索索引も最新結果へ同期する
            if let key = currentFolderItemKey(), var ver = initialVerificationsMap[key] {
                ver.ocrBottomCaption = recognized.bottomCaption
                ver.ocrTopCenter = ""
                ver.ocrLeftMargin = recognized.leftMargin
                ver.ocrRightMargin = recognized.rightMargin
                initialVerificationsMap[key] = ver
                if let folder = currentFolderRootURL() {
                    saveWorkspaceFolderItem(relKey: key, in: folder, silent: true)
                }
            }
            syncBrowserOCRSearchIndex()
            appliedCardMountConfig = makeCardMountConfig()
            renderDisplayPreview()
            if foundCount > 0 && ViewStereoSettings.shared.llmAutoExtractOnOCR {
                runArchivalLLMExtraction(forceRefresh: false)
            }
        }
    }

    /// 表面 OCR 生テキスト・裏面 OCR 本文および AI 構造化メタデータ（自動キャッシュ・手動確定値）から
    /// ファイルブラウザ検索用の小文字化インデックスを構築する純粋関数。
    nonisolated static func buildOCRSearchIndex(
        initialVerifications: [String: InitialStereoVerificationRecord],
        folderSettings: [String: FolderItemSettings],
        archivalLLM: [String: ArchivalLLMCacheRecord],
        versoOCR: [String: VersoOCRCacheRecord] = [:]
    ) -> [String: String] {
        func metadataTokens(_ meta: VersoArchivalMetadata?) -> [String] {
            guard let m = meta else { return [] }
            var parts: [String] = []
            if let v = m.catalogNumber, !v.isEmpty { parts.append(v) }
            if let v = m.seriesName, !v.isEmpty { parts.append(v) }
            if let v = m.titleOriginal, !v.isEmpty { parts.append(v) }
            if let v = m.titleJa, !v.isEmpty { parts.append(v) }
            if let v = m.captionSummaryJa, !v.isEmpty { parts.append(v) }
            if let v = m.locationOriginal, !v.isEmpty { parts.append(v) }
            if let v = m.countryISO, !v.isEmpty { parts.append(v) }
            if let pub = m.publisher {
                if let name = pub.name, !name.isEmpty { parts.append(name) }
                parts.append(contentsOf: pub.offices.filter { !$0.isEmpty })
                if let pat = pub.patentOrCopyright, !pat.isEmpty { parts.append(pat) }
            }
            if let dr = m.dateRange {
                if let sy = dr.startYear {
                    parts.append(String(sy))
                    if dr.circa { parts.append("circa \(sy)") }
                }
                if let ey = dr.endYear, ey != dr.startYear {
                    parts.append(String(ey))
                }
                if let basis = dr.basis, !basis.isEmpty { parts.append(basis) }
            }
            parts.append(contentsOf: m.subjects.filter { !$0.isEmpty })
            return parts
        }

        let allKeys = Set(initialVerifications.keys)
            .union(folderSettings.keys)
            .union(archivalLLM.keys)
            .union(versoOCR.keys)

        var index: [String: String] = [:]
        for key in allKeys {
            var tokens: [String] = []
            if let item = folderSettings[key] {
                tokens.append(contentsOf: [item.cardBottomCaption, item.cardTopCenterText, item.cardLeftMarginText, item.cardRightMarginText].filter { !$0.isEmpty })
                tokens.append(contentsOf: metadataTokens(item.archivalMetadataOverride))
                if let tr = item.archivalTranslationJa, !tr.isEmpty {
                    tokens.append(tr)
                }
            } else if let rec = initialVerifications[key] {
                tokens.append(contentsOf: [rec.ocrBottomCaption, rec.ocrTopCenter, rec.ocrLeftMargin, rec.ocrRightMargin].compactMap { $0 }.filter { !$0.isEmpty })
            }
            if let verso = versoOCR[key], !verso.extractedText.isEmpty {
                tokens.append(verso.extractedText)
            }
            if let autoAI = archivalLLM[key] {
                tokens.append(contentsOf: metadataTokens(autoAI.metadata))
                if let tr = autoAI.translatedTextJa, !tr.isEmpty {
                    tokens.append(tr)
                }
            }
            let joined = tokens.joined(separator: " ").lowercased()
            if !joined.isEmpty {
                index[key] = joined
            }
        }
        return index
    }

    func syncBrowserOCRSearchIndex() {
        browserStore.ocrSearchTextsByKey = Self.buildOCRSearchIndex(
            initialVerifications: initialVerificationsMap,
            folderSettings: folderSettingsMap,
            archivalLLM: archivalLLMMap,
            versoOCR: versoOCRMap
        )
    }

    // MARK: - On-Device Archival LLM (Pass 1 Structuring & Pass 2 Translation)

    var currentArchivalLLMCache: ArchivalLLMCacheRecord? {
        guard let key = currentFolderItemKey() else { return nil }
        return archivalLLMMap[key]
    }

    var displayedArchivalMetadata: VersoArchivalMetadata? {
        activeArchivalMetadataOverride ?? currentArchivalLLMCache?.metadata
    }

    var hasManualArchivalOverride: Bool {
        activeArchivalMetadataOverride != nil
    }

    /// 旧キャッシュ（廃止済みの `[CARD SIDE: FRONT_TOP_CENTER]` セクション含有）との後方互換比較用正規化。
    /// `FRONT_TOP_CENTER` セクションのみを除去し、空白・改行差を正規化した文字列を返す。
    nonisolated static func normalizedSourceInputIgnoringTopCenter(_ raw: String) -> String {
        let lines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var kept: [String] = []
        var skippingTopCenter = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("[CARD SIDE:") {
                if trimmed.hasPrefix("[CARD SIDE: FRONT_TOP_CENTER]") {
                    skippingTopCenter = true
                    continue
                } else {
                    skippingTopCenter = false
                }
            }
            if skippingTopCenter { continue }
            if !trimmed.isEmpty {
                kept.append(trimmed)
            }
        }
        return kept.joined(separator: "\n")
    }

    /// 現在の編集画面 3 欄テキスト＋裏面 OCR テキストと、保存されている `auto/<itemHash>.json` キャッシュの入力元ハッシュが異なるか。
    /// （表面 OCR または裏面 OCR が進行中の間は不要な点滅・誤警告を防ぐため `false` を返す。
    ///  また、旧キャッシュとの差分が廃止済み `[CARD SIDE: FRONT_TOP_CENTER]` セクションの有無のみの場合は Stale とみなさない）
    var isCurrentArchivalCacheStale: Bool {
        guard !hasManualArchivalOverride,
              !isRunningCardOCR,
              !isAnalyzingVersoOCR,
              !isProcessing,
              let cached = currentArchivalLLMCache else {
            return false
        }
        let input = currentArchivalOCRInput()
        if input.isEmpty { return true }
        if cached.rawSourceHash == input.rawSourceHash() {
            return false
        }
        if let savedSource = cached.sourceInputText,
           savedSource.contains("[CARD SIDE: FRONT_TOP_CENTER]") {
            let normalizedSaved = Self.normalizedSourceInputIgnoringTopCenter(savedSource)
            let normalizedCurrent = Self.normalizedSourceInputIgnoringTopCenter(input.formattedLabeledText())
            if !normalizedSaved.isEmpty && normalizedSaved == normalizedCurrent {
                return false
            }
        }
        return true
    }

    /// インスペクタ「根拠スパン・OCR 補正メモ」内に表示する入力 OCR 生テキスト（参照用）
    var displayedArchivalSourceInputText: String? {
        if let saved = currentArchivalLLMCache?.sourceInputText, !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return saved
        }
        let currentText = currentArchivalOCRInput().formattedLabeledText()
        return currentText.isEmpty ? nil : currentText
    }

    /// Pass 2（日本語訳ドラフト生成）の実行可否と対象テキストを検証する
    var pass2TranslationValidation: ArchivalTranslationInputValidator.ValidationResult {
        ArchivalTranslationInputValidator.validate(
            input: currentArchivalOCRInput(),
            metadata: displayedArchivalMetadata
        )
    }

    // MARK: - On-Demand Verso OCR & Fingerprint Cache

    /// 裏面ファイルの指紋（NFC 正規化相対パス＋ファイルサイズ＋更新日時）を生成する
    nonisolated static func versoFingerprint(for versoURL: URL, rootFolder: URL?) -> String {
        let stdURL = versoURL.standardizedFileURL
        let pathKey: String
        if let root = rootFolder, let rel = WorkspaceFolderSettingsStore.relativeKey(for: stdURL, in: root) {
            pathKey = rel.precomposedStringWithCanonicalMapping
        } else {
            pathKey = stdURL.path.precomposedStringWithCanonicalMapping
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: stdURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtimeMs = Int64(((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000.0)
        return "\(pathKey)|\(size)|\(mtimeMs)"
    }

    /// 現在開いているカードの裏面（`activeVersoURL`）に対してオンデマンド Vision OCR を実行する。
    /// - `auto/<itemHash>.json` の指紋および適用回転角が一致し `forceReanalyze == false` なら推論をスキップして即再利用する。
    @discardableResult
    func ensureVersoOCRAnalyzedForCurrentItem(
        forceReanalyze: Bool = false,
        rotationOverrideDeg: Int? = nil
    ) async -> VersoOCRCacheRecord? {
        guard let versoURL = activeVersoURL else { return nil }
        let targetKey = currentFolderItemKey()
        let targetFolder = currentFolderRootURL()
        let fp = Self.versoFingerprint(for: versoURL, rootFolder: targetFolder)
        let manualOverride = rotationOverrideDeg ?? targetKey.flatMap { folderSettingsMap[$0]?.versoRotationOverride }
        let normalizedOverride = manualOverride.map { StereoCardVersoAnalyzer.normalizedRotationDegrees($0) }

        if !forceReanalyze,
           let key = targetKey,
           let cached = versoOCRMap[key],
           cached.versoFingerprint == fp {
            let rotationMatches: Bool
            if let ov = normalizedOverride {
                rotationMatches = (cached.appliedRotationDeg == ov)
            } else {
                rotationMatches = (cached.appliedRotationDeg == cached.detectedRotationDeg)
            }
            if rotationMatches {
                activeVersoOCRText = cached.extractedText
                activeVersoDetectedRotationDeg = cached.detectedRotationDeg
                activeVersoAppliedRotationDeg = cached.appliedRotationDeg
                activeVersoIsCatalogList = cached.isLikelyCatalogList
                return cached
            }
        }

        isAnalyzingVersoOCR = true
        defer { isAnalyzingVersoOCR = false }

        do {
            let analysis = try await StereoCardVersoAnalyzer.analyze(
                versoURL: versoURL,
                rotationOverrideDeg: normalizedOverride
            )
            let record = VersoOCRCacheRecord(
                extractedText: analysis.rawText,
                detectedRotationDeg: analysis.detectedRotationDeg,
                appliedRotationDeg: analysis.appliedRotationDeg,
                isLikelyCatalogList: analysis.isLikelyCatalogList,
                versoFingerprint: fp,
                extractedAt: Date()
            )
            activeVersoOCRText = record.extractedText
            activeVersoDetectedRotationDeg = record.detectedRotationDeg
            activeVersoAppliedRotationDeg = record.appliedRotationDeg
            activeVersoIsCatalogList = record.isLikelyCatalogList

            if let key = targetKey {
                versoOCRMap[key] = record
                if let folder = targetFolder {
                    try? WorkspaceFolderSettingsStore.saveVersoOCRCache(
                        relKey: key,
                        record: record,
                        in: folder
                    )
                }
                syncBrowserOCRSearchIndex()
            }
            return record
        } catch {
            NSLog("[VersoOCR] Failed to analyze %@: %@", versoURL.lastPathComponent, error.localizedDescription)
            return nil
        }
    }

    /// 現在のアイテム（画面上の表面 4 領域入力欄 ＋ 裏面 OCR 本文 ＋ View-Master リール由来テキスト）から `ArchivalOCRInput` を構築する。
    /// 4 欄が空のまま裏の `initialVerificationsMap` の別テキストを無断混入させないことで透明性を担保する。
    func currentArchivalOCRInput() -> ArchivalOCRInput {
        return ViewStereoLLMService.makeOCRInput(
            bottomCaption: cardBottomCaption,
            topCenter: "",
            leftMargin: cardLeftMarginText,
            rightMargin: cardRightMarginText,
            versoBody: activeVersoOCRText,
            sourceURL: leftURL
        )
    }

    /// 単枚 Pass 1: 表面・裏面 OCR テキストを言語 AI（またはルールベースフォールバック）で構造化し、
    /// `.vslib` の `auto/<itemHash>.json` のみを更新する（`FolderItemSettings` のユーザー手動値は絶対に上書きしない）。
    func runArchivalLLMExtraction(
        forceRefresh: Bool = false,
        service: ViewStereoLLMService? = nil
    ) {
        let llmService = service ?? .shared
        let needsVersoOCR = (activeVersoURL != nil) && activeVersoOCRText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !needsVersoOCR {
            let initialInput = currentArchivalOCRInput()
            guard !initialInput.isEmpty else {
                archivalLLMWarningMessage = String(localized: "llm_no_ocr_text_warning")
                return
            }
        }
        let targetKey = currentFolderItemKey()
        let targetFolder = currentFolderRootURL()
        let existingCache = targetKey.flatMap { archivalLLMMap[$0] }

        isRunningArchivalLLM = true
        archivalLLMWarningMessage = nil
        Task {
            if needsVersoOCR {
                _ = await self.ensureVersoOCRAnalyzedForCurrentItem()
            }
            let input = self.currentArchivalOCRInput()
            guard !input.isEmpty else {
                self.isRunningArchivalLLM = false
                self.archivalLLMWarningMessage = String(localized: "llm_no_ocr_text_warning")
                return
            }
            let outcome = await llmService.extractArchivalMetadata(
                input: input,
                existingCache: existingCache,
                forceRefresh: forceRefresh
            )
            self.isRunningArchivalLLM = false
            self.archivalLLMWarningMessage = outcome.warningMessage

            if let key = targetKey {
                self.archivalLLMMap[key] = outcome.record
                if let folder = targetFolder {
                    try? WorkspaceFolderSettingsStore.saveArchivalLLMCache(
                        relKey: key,
                        record: outcome.record,
                        in: folder
                    )
                }
                self.syncBrowserOCRSearchIndex()
                if self.cardTextMode == .bottomDigest && self.hasLoadedImages {
                    self.appliedCardMountConfig = self.makeCardMountConfig()
                    self.renderDisplayPreview()
                }
            }
            if outcome.wasCacheHit {
                self.statusMessage = String(localized: "llm_extraction_cache_hit_status")
            } else {
                self.statusMessage = String(localized: "llm_extraction_completed_status")
            }
        }
    }

    /// 抽出された AI メタデータをユーザー確定値として `FolderItemSettings`（`items/<itemHash>.json`）へ反映する。
    /// 既にユーザーが手動入力済みのキャプション欄は上書きしない。
    func applyArchivalMetadataToManualSettings() {
        guard let meta = displayedArchivalMetadata else { return }
        activeArchivalMetadataOverride = meta
        if cardBottomCaption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let title = meta.titleOriginal, !title.isEmpty {
            cardBottomCaption = title
        }
        captureActiveItemSettingsToFolderMap(force: true)
        if let key = currentFolderItemKey(), let folder = currentFolderRootURL() {
            saveWorkspaceFolderItem(relKey: key, in: folder, silent: true)
        }
        syncBrowserOCRSearchIndex()
        if cardTextMode == .bottomDigest && hasLoadedImages {
            appliedCardMountConfig = makeCardMountConfig()
            renderDisplayPreview()
        }
        statusMessage = String(localized: "llm_metadata_applied_manual_status")
    }

    /// オンデマンド VLM 機能 1: 手書き・難読裏面（または選択カード）から Diplomatic 原本翻刻を実行する。
    /// 原本層（`diplomaticTranscription` / `diplomaticStampText`）を `auto/<itemHash>.json` へ分離保持し、
    /// 既存の Vision OCR テキストや手動設定 `items/` は一切上書きしない。
    func runDiplomaticVisionOCR(service: ViewStereoLLMService? = nil) {
        let llmService = service ?? .shared
        guard let targetImageURL = activeVersoURL ?? leftURL else {
            archivalLLMWarningMessage = String(localized: "llm_vision_no_target_image_warning")
            return
        }
        let targetKey = currentFolderItemKey()
        let targetFolder = currentFolderRootURL()
        let knownRotation: Int? = (activeVersoURL != nil)
            ? (targetKey.flatMap { folderSettingsMap[$0]?.versoRotationOverride }
               ?? (activeVersoAppliedRotationDeg != 0 ? activeVersoAppliedRotationDeg : nil))
            : nil
        let autoDetect = (activeVersoURL != nil)

        isRunningVisionVLM = true
        archivalLLMWarningMessage = nil

        Task {
            do {
                let outcome = try await llmService.transcribeDiplomaticFromImage(
                    imageURL: targetImageURL,
                    knownRotationDeg: knownRotation,
                    autoDetectOrientation: autoDetect
                )
                self.isRunningVisionVLM = false

                if let key = targetKey {
                    let input = self.currentArchivalOCRInput()
                    var rec = self.archivalLLMMap[key] ?? ArchivalLLMCacheRecord(
                        metadata: self.displayedArchivalMetadata ?? RuleBasedArchivalOCRParser.parse(input),
                        rawSourceHash: input.rawSourceHash(),
                        sourceInputText: input.formattedLabeledText(),
                        strategyRaw: StudioArchivalExtractionResult.StrategyUsed.ruleBasedFallback.rawValue,
                        extractedAt: Date()
                    )
                    rec.diplomaticTranscription = outcome.result.diplomaticText
                    rec.diplomaticStampText = outcome.result.stampText
                    rec.diplomaticExtractedAt = Date()
                    self.archivalLLMMap[key] = rec
                    if let folder = targetFolder {
                        try? WorkspaceFolderSettingsStore.saveArchivalLLMCache(
                            relKey: key,
                            record: rec,
                            in: folder
                        )
                    }
                    self.syncBrowserOCRSearchIndex()
                }
                self.statusMessage = String(localized: "llm_vision_diplomatic_completed_status")
            } catch {
                self.isRunningVisionVLM = false
                self.archivalLLMWarningMessage = error.localizedDescription
            }
        }
    }

    /// オンデマンド VLM 機能 2: 無銘カード／正面画像から視覚解説・IPTC タグ候補・推定年代/地域を生成する。
    /// 結果は `auto/<itemHash>.json` の視覚解析層へ分離保存し、手動設定 `items/` は上書きしない。
    func runUnmarkedCardVisualTagging(service: ViewStereoLLMService? = nil) {
        let llmService = service ?? .shared
        guard let frontImageURL = leftURL else {
            archivalLLMWarningMessage = String(localized: "llm_vision_no_target_image_warning")
            return
        }
        let targetKey = currentFolderItemKey()
        let targetFolder = currentFolderRootURL()

        isRunningVisionVLM = true
        archivalLLMWarningMessage = nil

        Task {
            do {
                let result = try await llmService.describeUnmarkedCardFromImage(imageURL: frontImageURL)
                self.isRunningVisionVLM = false

                if let key = targetKey {
                    let input = self.currentArchivalOCRInput()
                    var rec = self.archivalLLMMap[key] ?? ArchivalLLMCacheRecord(
                        metadata: self.displayedArchivalMetadata ?? RuleBasedArchivalOCRParser.parse(input),
                        rawSourceHash: input.rawSourceHash(),
                        sourceInputText: input.formattedLabeledText(),
                        strategyRaw: StudioArchivalExtractionResult.StrategyUsed.ruleBasedFallback.rawValue,
                        extractedAt: Date()
                    )
                    rec.visualDescriptionEn = result.subjectDescriptionEn
                    rec.visualDescriptionJa = result.subjectDescriptionJa
                    rec.visualIPTCKeywords = result.iptcKeywords
                    rec.visualEstimatedEra = result.estimatedEra
                    rec.visualEstimatedRegion = result.estimatedRegion
                    rec.visualAnalyzedAt = Date()
                    self.archivalLLMMap[key] = rec
                    if let folder = targetFolder {
                        try? WorkspaceFolderSettingsStore.saveArchivalLLMCache(
                            relKey: key,
                            record: rec,
                            in: folder
                        )
                    }
                    self.syncBrowserOCRSearchIndex()
                }
                self.statusMessage = String(localized: "llm_vision_visual_tags_completed_status")
            } catch {
                self.isRunningVisionVLM = false
                self.archivalLLMWarningMessage = error.localizedDescription
            }
        }
    }

    /// 手動確定オーバーライドを解除し、`auto/<itemHash>.json` キャッシュ表示へ戻す
    func clearManualArchivalOverride() {
        activeArchivalMetadataOverride = nil
        captureActiveItemSettingsToFolderMap(force: true)
        if let key = currentFolderItemKey(), let folder = currentFolderRootURL() {
            saveWorkspaceFolderItem(relKey: key, in: folder, silent: true)
        }
        syncBrowserOCRSearchIndex()
        if cardTextMode == .bottomDigest && hasLoadedImages {
            appliedCardMountConfig = makeCardMountConfig()
            renderDisplayPreview()
        }
    }

    /// Pass 2: 現在の OCR 原文からオンデマンドで日本語訳ドラフトを生成する（空・ノイズ入力ガード＋拒否文フィルタ＋想定外 Unicode スクリプト検出付き）
    func runArchivalTranslationPass2(service: ViewStereoLLMService? = nil) {
        let llmService = service ?? .shared
        let needsVersoOCR = (activeVersoURL != nil) && activeVersoOCRText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !needsVersoOCR {
            let initialValidation = ArchivalTranslationInputValidator.validate(
                input: currentArchivalOCRInput(),
                metadata: displayedArchivalMetadata
            )
            guard initialValidation.isValid else {
                archivalLLMWarningMessage = Self.pass2RejectionTooltip(for: initialValidation.reason)
                return
            }
        }

        let targetKey = currentFolderItemKey()
        let targetFolder = currentFolderRootURL()

        isRunningArchivalTranslation = true
        archivalLLMWarningMessage = nil
        archivalTranslationScriptWarnings = []

        Task {
            if needsVersoOCR {
                _ = await self.ensureVersoOCRAnalyzedForCurrentItem()
            }
            let input = self.currentArchivalOCRInput()
            let validation = ArchivalTranslationInputValidator.validate(
                input: input,
                metadata: self.displayedArchivalMetadata
            )
            guard validation.isValid else {
                self.isRunningArchivalTranslation = false
                self.archivalLLMWarningMessage = Self.pass2RejectionTooltip(for: validation.reason)
                return
            }
            let sourceHash = input.rawSourceHash()
            do {
                let result = try await llmService.translateToJapanese(rawText: validation.effectiveText)
                self.isRunningArchivalTranslation = false
                if ArchivalTranslationQualityChecker.isRefusalOrChatBoilerplate(result.translatedJapanese) {
                    self.archivalLLMWarningMessage = String(localized: "llm_pass2_refusal_filtered_warning")
                    return
                }
                self.activeArchivalTranslationJa = result.translatedJapanese
                let scriptNames = result.unexpectedScripts.map { "\($0.scriptName): \($0.sample)" }
                self.archivalTranslationScriptWarnings = scriptNames

                if let key = targetKey {
                    var rec = self.archivalLLMMap[key] ?? ArchivalLLMCacheRecord(
                        metadata: self.displayedArchivalMetadata ?? RuleBasedArchivalOCRParser.parse(input),
                        rawSourceHash: sourceHash,
                        sourceInputText: input.formattedLabeledText(),
                        strategyRaw: StudioArchivalExtractionResult.StrategyUsed.ruleBasedFallback.rawValue,
                        extractedAt: Date()
                    )
                    rec.translatedTextJa = result.translatedJapanese
                    rec.translatedSourceHash = sourceHash
                    rec.translatedAt = Date()
                    rec.translationUnexpectedScripts = scriptNames.isEmpty ? nil : scriptNames
                    self.archivalLLMMap[key] = rec
                    if let folder = targetFolder {
                        try? WorkspaceFolderSettingsStore.saveArchivalLLMCache(
                            relKey: key,
                            record: rec,
                            in: folder
                        )
                    }
                    self.syncBrowserOCRSearchIndex()
                }
                self.statusMessage = String(localized: "llm_translation_completed_status")
            } catch {
                self.isRunningArchivalTranslation = false
                self.archivalLLMWarningMessage = error.localizedDescription
            }
        }
    }

    static func pass2RejectionTooltip(for reason: ArchivalTranslationInputValidator.RejectionReason?) -> String {
        switch reason {
        case .empty:
            return String(localized: "llm_pass2_disabled_empty")
        case .missingCaptionOrTitle:
            return String(localized: "llm_pass2_disabled_no_caption")
        case .insufficientSubstantiveText:
            return String(localized: "llm_pass2_disabled_too_short")
        case nil:
            return ""
        }
    }

    /// フォルダ一括処理の前段（Phase 1A: 表面・裏面 Vision OCR → Phase 1B: Gemma Text Pass 1 → 1 回終了）の結果サマリー
    struct ArchivalBatchPrepassResult: Sendable {
        let totalItems: Int
        let frontOCRCount: Int
        let versoOCRCount: Int
        let llmExtractedCount: Int
        let cacheHitCount: Int
        let skippedEmptyCount: Int
        let didStartLLMSession: Bool
        let wasCancelled: Bool
    }

    /// Phase 1A で用いる表面 3 領域 OCR 結果
    struct BatchFrontOCRResult: Sendable {
        let bottomCaption: String
        let leftMargin: String
        let rightMargin: String
    }

    /// Phase 1A/1B 進捗イベント
    enum ArchivalBatchPrepassProgress: Sendable {
        case scanningOCR(index: Int, total: Int, label: String)
        case extractingLLM(index: Int, total: Int, label: String)
        case shuttingDownLLM
    }

    /// フォルダ一括バッチ前段のフェーズ分離アーカイブ解析（Phase 1A → Phase 1B → 1 回シャットダウン）。
    /// - Phase 1A: 未解析カードの表面（Recto）および裏面（Verso）の Vision OCR を一括取得して `.vslib/auto/` へ保存。
    /// - Phase 1B: 未キャッシュ対象が 1 件以上ある場合のみ `beginBatchSession()` で Gemma XPC を 1 回ウォーム保持して
    ///   Pass 1 構造化抽出を連続実行し、完了／キャンセルを問わず必ず 1 回だけ `endBatchSession(forceShutdown: true)` で 0 MB 回収する。
    /// - 未キャッシュ対象が 0 件の場合は `beginBatchSession()` / `warmUp` / `shutdown` を一切呼ばずに即終了する。
    @discardableResult
    func runArchivalBatchPrepass(
        items: [StereoBatchItem],
        folder: URL,
        cardMode: StereoCardMode? = nil,
        useCoreML: Bool? = nil,
        interpretation: StereoInputInterpretation? = nil,
        forceRefresh: Bool = false,
        llmService: ViewStereoLLMService? = nil,
        frontOCRProvider: (@Sendable (StereoBatchItem, FolderItemSettings?, StereoCardMode, Bool, StereoInputInterpretation) async -> BatchFrontOCRResult?)? = nil,
        versoOCRProvider: (@Sendable (URL, Int?) async throws -> VersoOCRAnalysisResult)? = nil,
        onProgress: (@MainActor (ArchivalBatchPrepassProgress) -> Void)? = nil
    ) async -> ArchivalBatchPrepassResult {
        let service = llmService ?? .shared
        let activeCardMode = cardMode ?? stereoCardMode
        let activeUseCoreML = useCoreML ?? useCoreMLCardSegmentation
        let activeInterp = interpretation ?? workspaceDefaultInputInterpretation

        let resolveFrontOCR: @Sendable (StereoBatchItem, FolderItemSettings?, StereoCardMode, Bool, StereoInputInterpretation) async -> BatchFrontOCRResult? = frontOCRProvider ?? { item, setting, mode, ml, interp in
            await Task.detached(priority: .userInitiated) {
                guard let loaded = StereoBatchProcessor.loadBatchPair(
                    item: item,
                    cardMode: mode,
                    useCoreML: ml,
                    interpretation: interp,
                    maskGuideOverride: setting?.maskGuideOverride,
                    dewarpParams: setting?.cardDewarpParams
                ),
                let ctx = loaded.mountContext else {
                    return nil
                }
                let rec = await StereoCardMountRenderer.recognizeTextsFromOriginalMount(ctx: ctx)
                return BatchFrontOCRResult(
                    bottomCaption: rec.bottomCaption,
                    leftMargin: rec.leftMargin,
                    rightMargin: rec.rightMargin
                )
            }.value
        }

        let resolveVersoOCR: @Sendable (URL, Int?) async throws -> VersoOCRAnalysisResult = versoOCRProvider ?? { versoURL, rotOverride in
            try await StereoCardVersoAnalyzer.analyze(
                versoURL: versoURL,
                rotationOverrideDeg: rotOverride
            )
        }

        struct PendingLLMItem {
            let item: StereoBatchItem
            let relKey: String
            let input: ArchivalOCRInput
        }

        let total = items.count
        var frontOCRCount = 0
        var versoOCRCount = 0
        var cacheHitCount = 0
        var skippedEmptyCount = 0
        var pendingLLMItems: [PendingLLMItem] = []

        // Phase 1A: 全対象カードの表面・裏面 Vision OCR を一括走査
        for (idx, item) in items.enumerated() {
            if Task.isCancelled {
                return ArchivalBatchPrepassResult(
                    totalItems: total,
                    frontOCRCount: frontOCRCount,
                    versoOCRCount: versoOCRCount,
                    llmExtractedCount: 0,
                    cacheHitCount: cacheHitCount,
                    skippedEmptyCount: skippedEmptyCount,
                    didStartLLMSession: false,
                    wasCancelled: true
                )
            }

            onProgress?(.scanningOCR(index: idx, total: total, label: item.displayLabel))

            guard let relKey = WorkspaceFolderSettingsStore.relativeKey(for: item.leftURL, in: folder) else {
                continue
            }
            let manual = folderSettingsMap[relKey]
            var ver = initialVerificationsMap[relKey]

            // 1. 表面（Recto）OCR 解決：手動入力 → キャッシュ済み → 未解析ならオンデマンド Vision OCR
            var bottomCaption = (manual?.cardBottomCaption.isEmpty == false ? manual!.cardBottomCaption : (ver?.ocrBottomCaption ?? ""))
            var leftMargin = (manual?.cardLeftMarginText.isEmpty == false ? manual!.cardLeftMarginText : (ver?.ocrLeftMargin ?? ""))
            var rightMargin = (manual?.cardRightMarginText.isEmpty == false ? manual!.cardRightMarginText : (ver?.ocrRightMargin ?? ""))

            let hasManualFrontText = !(manual?.cardBottomCaption.isEmpty ?? true)
                || !(manual?.cardLeftMarginText.isEmpty ?? true)
                || !(manual?.cardRightMarginText.isEmpty ?? true)
            let hasCachedFrontOCR = (ver?.ocrBottomCaption != nil)

            if !hasManualFrontText && !hasCachedFrontOCR {
                if let frontRec = await resolveFrontOCR(item, manual, activeCardMode, activeUseCoreML, activeInterp) {
                    bottomCaption = frontRec.bottomCaption
                    leftMargin = frontRec.leftMargin
                    rightMargin = frontRec.rightMargin
                    frontOCRCount += 1

                    let updatedVer: InitialStereoVerificationRecord
                    if var existing = ver {
                        existing.ocrBottomCaption = frontRec.bottomCaption
                        existing.ocrLeftMargin = frontRec.leftMargin
                        existing.ocrRightMargin = frontRec.rightMargin
                        updatedVer = existing
                    } else {
                        // 未検証アイテムのステータスを "ok" と誤認させないよう "ocr_only" で保存
                        updatedVer = InitialStereoVerificationRecord(
                            verifiedAt: Date(),
                            statusKind: "ocr_only",
                            warningMessage: nil,
                            verticalRMSE: 0.0,
                            disparityRangePercent: 0.0,
                            isPseudoscopic: false,
                            isStereoMismatch: false,
                            autoWindowShiftX: 0.0,
                            autoIsSwapped: false,
                            autoMaskGuide: nil,
                            ocrBottomCaption: frontRec.bottomCaption,
                            ocrTopCenter: "",
                            ocrLeftMargin: frontRec.leftMargin,
                            ocrRightMargin: frontRec.rightMargin
                        )
                    }
                    ver = updatedVer
                    initialVerificationsMap[relKey] = updatedVer
                    try? WorkspaceFolderSettingsStore.saveItem(
                        relKey: relKey,
                        settings: manual,
                        initialVerification: updatedVer,
                        archivalLLM: archivalLLMMap[relKey],
                        versoOCR: versoOCRMap[relKey],
                        in: folder
                    )
                }
            }

            if Task.isCancelled {
                return ArchivalBatchPrepassResult(
                    totalItems: total,
                    frontOCRCount: frontOCRCount,
                    versoOCRCount: versoOCRCount,
                    llmExtractedCount: 0,
                    cacheHitCount: cacheHitCount,
                    skippedEmptyCount: skippedEmptyCount,
                    didStartLLMSession: false,
                    wasCancelled: true
                )
            }

            // 2. 裏面（Verso）OCR 解決：versoURL があり未キャッシュ／指紋不一致なら Vision OCR
            var versoBody = ""
            if let versoURL = item.versoURL {
                let fp = Self.versoFingerprint(for: versoURL, rootFolder: folder)
                let normalizedOverride = manual?.versoRotationOverride.map { StereoCardVersoAnalyzer.normalizedRotationDegrees($0) }
                var matchedCachedVerso: VersoOCRCacheRecord? = nil
                if let cachedVerso = versoOCRMap[relKey], cachedVerso.versoFingerprint == fp {
                    let rotOK = (normalizedOverride != nil)
                        ? (cachedVerso.appliedRotationDeg == normalizedOverride)
                        : (cachedVerso.appliedRotationDeg == cachedVerso.detectedRotationDeg)
                    if rotOK {
                        matchedCachedVerso = cachedVerso
                    }
                }

                if let cachedVerso = matchedCachedVerso {
                    versoBody = cachedVerso.extractedText
                } else {
                    do {
                        let analysis = try await resolveVersoOCR(versoURL, normalizedOverride)
                        let record = VersoOCRCacheRecord(
                            extractedText: analysis.rawText,
                            detectedRotationDeg: analysis.detectedRotationDeg,
                            appliedRotationDeg: analysis.appliedRotationDeg,
                            isLikelyCatalogList: analysis.isLikelyCatalogList,
                            versoFingerprint: fp,
                            extractedAt: Date()
                        )
                        versoOCRMap[relKey] = record
                        versoBody = record.extractedText
                        versoOCRCount += 1
                        try? WorkspaceFolderSettingsStore.saveVersoOCRCache(
                            relKey: relKey,
                            record: record,
                            in: folder
                        )
                    } catch {
                        NSLog("[ArchivalBatchPrepass] Verso OCR failed for %@: %@", versoURL.lastPathComponent, error.localizedDescription)
                    }
                }
            } else if let cachedVerso = versoOCRMap[relKey] {
                versoBody = cachedVerso.extractedText
            }

            // 3. 表面＋裏面入力構築と LLM キャッシュ事前判定
            let input = ViewStereoLLMService.makeOCRInput(
                bottomCaption: bottomCaption,
                topCenter: "",
                leftMargin: leftMargin,
                rightMargin: rightMargin,
                versoBody: versoBody,
                sourceURL: item.leftURL
            )
            guard !input.isEmpty else {
                skippedEmptyCount += 1
                continue
            }

            let sourceHash = input.rawSourceHash()
            if !forceRefresh,
               let cachedLLM = archivalLLMMap[relKey],
               cachedLLM.rawSourceHash == sourceHash {
                cacheHitCount += 1
                continue
            }

            pendingLLMItems.append(PendingLLMItem(item: item, relKey: relKey, input: input))
        }

        // 未キャッシュ対象が 0 件またはキャンセル済みなら LLM セッションを一切起動せず即完了
        guard !pendingLLMItems.isEmpty, !Task.isCancelled else {
            if frontOCRCount > 0 || versoOCRCount > 0 {
                syncBrowserOCRSearchIndex()
            }
            return ArchivalBatchPrepassResult(
                totalItems: total,
                frontOCRCount: frontOCRCount,
                versoOCRCount: versoOCRCount,
                llmExtractedCount: 0,
                cacheHitCount: cacheHitCount,
                skippedEmptyCount: skippedEmptyCount,
                didStartLLMSession: false,
                wasCancelled: Task.isCancelled
            )
        }

        // Phase 1B: Gemma Text Pass 1 を 1 回のバッチセッションで連続実行し、終了／キャンセル時は必ず 1 回シャットダウン
        var llmExtractedCount = 0
        var wasCancelled = false
        isRunningArchivalLLM = true
        archivalLLMWarningMessage = nil

        await service.beginBatchSession()
        for (llmIdx, pending) in pendingLLMItems.enumerated() {
            if Task.isCancelled {
                wasCancelled = true
                break
            }
            onProgress?(.extractingLLM(index: llmIdx, total: pendingLLMItems.count, label: pending.item.displayLabel))
            let outcome = await service.extractArchivalMetadata(
                input: pending.input,
                existingCache: archivalLLMMap[pending.relKey],
                forceRefresh: forceRefresh
            )
            archivalLLMMap[pending.relKey] = outcome.record
            try? WorkspaceFolderSettingsStore.saveArchivalLLMCache(
                relKey: pending.relKey,
                record: outcome.record,
                in: folder
            )
            llmExtractedCount += 1
            if Task.isCancelled {
                wasCancelled = true
                break
            }
        }

        onProgress?(.shuttingDownLLM)
        await service.endBatchSession(forceShutdown: true)
        isRunningArchivalLLM = false
        syncBrowserOCRSearchIndex()

        return ArchivalBatchPrepassResult(
            totalItems: total,
            frontOCRCount: frontOCRCount,
            versoOCRCount: versoOCRCount,
            llmExtractedCount: llmExtractedCount,
            cacheHitCount: cacheHitCount,
            skippedEmptyCount: skippedEmptyCount,
            didStartLLMSession: true,
            wasCancelled: wasCancelled || Task.isCancelled
        )
    }

    /// フォルダ内の OCR 済みアイテムに対して一括で Pass 1 抽出を実行する（セッション中は XPC を保持し、完了後に解放ルール適用）
    func runBatchArchivalLLMExtraction(
        forceRefresh: Bool = false,
        service: ViewStereoLLMService? = nil
    ) {
        let llmService = service ?? .shared
        guard let folder = currentFolderRootURL() else { return }
        let keys = Array(Set(initialVerificationsMap.keys).union(folderSettingsMap.keys).union(versoOCRMap.keys)).sorted()
        guard !keys.isEmpty else { return }

        isRunningArchivalLLM = true
        archivalLLMWarningMessage = nil

        Task {
            await llmService.beginBatchSession()
            var processed = 0
            for key in keys {
                if Task.isCancelled { break }
                let manual = self.folderSettingsMap[key]
                let ver = self.initialVerificationsMap[key]
                let versoBody = self.versoOCRMap[key]?.extractedText ?? ""
                let input = ViewStereoLLMService.makeOCRInput(
                    bottomCaption: (manual?.cardBottomCaption.isEmpty == false ? manual!.cardBottomCaption : (ver?.ocrBottomCaption ?? "")),
                    topCenter: "",
                    leftMargin: (manual?.cardLeftMarginText.isEmpty == false ? manual!.cardLeftMarginText : (ver?.ocrLeftMargin ?? "")),
                    rightMargin: (manual?.cardRightMarginText.isEmpty == false ? manual!.cardRightMarginText : (ver?.ocrRightMargin ?? "")),
                    versoBody: versoBody,
                    sourceURL: nil
                )
                guard !input.isEmpty else { continue }
                let outcome = await llmService.extractArchivalMetadata(
                    input: input,
                    existingCache: self.archivalLLMMap[key],
                    forceRefresh: forceRefresh
                )
                self.archivalLLMMap[key] = outcome.record
                try? WorkspaceFolderSettingsStore.saveArchivalLLMCache(
                    relKey: key,
                    record: outcome.record,
                    in: folder
                )
                processed += 1
            }
            await llmService.endBatchSession()
            self.isRunningArchivalLLM = false
            self.syncBrowserOCRSearchIndex()
            self.statusMessage = String(
                format: String(localized: "llm_batch_extraction_completed_format"),
                Int64(processed)
            )
        }
    }

    // MARK: - Verso (Card Back) UI State, Manual Pairing & Rotation Actions

    /// アイテム切替・紐付け変更時に `activeVersoURL` およびキャッシュ済み裏面 OCR 状態を同期する
    func syncActiveVersoState(versoURL: URL?, frontURL: URL) {
        activeVersoURL = versoURL?.standardizedFileURL
        guard let versoURL else {
            activeVersoOCRText = ""
            activeVersoDetectedRotationDeg = 0
            activeVersoAppliedRotationDeg = 0
            activeVersoIsCatalogList = false
            return
        }
        let root = currentFolderRootURL()
        let key = currentFolderItemKey(for: frontURL)
        let manualRot = key.flatMap { folderSettingsMap[$0]?.versoRotationOverride }
            .map { StereoCardVersoAnalyzer.normalizedRotationDegrees($0) }
        if let key, let cached = versoOCRMap[key] {
            let fp = Self.versoFingerprint(for: versoURL, rootFolder: root)
            if cached.versoFingerprint == fp {
                activeVersoOCRText = cached.extractedText
                activeVersoDetectedRotationDeg = cached.detectedRotationDeg
                activeVersoAppliedRotationDeg = manualRot ?? cached.appliedRotationDeg
                activeVersoIsCatalogList = cached.isLikelyCatalogList
                return
            }
        }
        activeVersoOCRText = ""
        activeVersoDetectedRotationDeg = 0
        activeVersoAppliedRotationDeg = manualRot ?? 0
        activeVersoIsCatalogList = false
    }

    /// 表面 / 裏面オーバーレイを切り替える（立体視状態・`cachedRAFTFlow` は一切破棄しない）
    func toggleVersoOverlay() {
        guard activeVersoURL != nil else {
            isShowingVersoOverlay = false
            return
        }
        if isShowingVersoOverlay {
            isShowingVersoOverlay = false
        } else {
            showVersoOverlay()
        }
    }

    /// 裏面オーバーレイを表示し、未解析または指紋不一致ならオンデマンドで Vision OCR を実行する
    func showVersoOverlay() {
        guard activeVersoURL != nil else { return }
        isShowingVersoOverlay = true
        if activeVersoOCRText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Task {
                _ = await self.ensureVersoOCRAnalyzedForCurrentItem()
            }
        }
    }

    /// ブラウザの右クリックメニュー「裏面を表示」から該当カードを開き、そのまま裏面オーバーレイへ遷移する
    func openBrowserItemInVerso(_ item: StereoBatchItem) {
        guard item.versoURL != nil else { return }
        let alreadyLoaded = (leftURL?.standardizedFileURL == item.leftURL.standardizedFileURL &&
                             rightURL?.standardizedFileURL == item.rightURL?.standardizedFileURL &&
                             hasLoadedImages)
        if !alreadyLoaded {
            openBrowserItem(item)
        } else {
            syncActiveVersoState(versoURL: item.versoURL, frontURL: item.leftURL)
        }
        showVersoOverlay()
    }

    /// フォルダ基準の相対パス（同一フォルダ内・サブフォルダ・`../` 含むフォルダ外にも対応・NFC 正規化）を算出する
    nonisolated static func computeRelativePath(from baseFolder: URL, to targetURL: URL) -> String {
        let baseComps = baseFolder.standardizedFileURL.pathComponents.map { $0.precomposedStringWithCanonicalMapping }
        let targetComps = targetURL.standardizedFileURL.pathComponents.map { $0.precomposedStringWithCanonicalMapping }
        var common = 0
        while common < baseComps.count && common < targetComps.count && baseComps[common] == targetComps[common] {
            common += 1
        }
        let upCount = baseComps.count - common
        var parts = Array(repeating: "..", count: max(0, upCount))
        parts.append(contentsOf: targetComps[common...])
        return parts.joined(separator: "/")
    }

    /// 指定アイテム（ブラウザ行または現在表示中カード）へ任意の裏面画像を手動紐付けする。
    /// - `itemHash` 不変・`archivalMetadataOverride` 非上書き。
    /// - 同一フォルダ内の孤立裏面を紐付けた場合、再スキャンで左ツリー・バッチ対象から即吸収する。
    func attachVersoImage(for item: StereoBatchItem, versoURL: URL) {
        let stdVerso = versoURL.standardizedFileURL
        guard stdVerso.path != item.leftURL.standardizedFileURL.path,
              stdVerso.path != item.rightURL?.standardizedFileURL.path else {
            return
        }
        let root = currentFolderRootURL() ?? item.leftURL.deletingLastPathComponent()
        guard let relKey = WorkspaceFolderSettingsStore.relativeKey(for: item.leftURL, in: root) else {
            // ワークスペース外の単体ドロップ画像の場合はメモリ上のみ即時反映
            if leftURL?.standardizedFileURL == item.leftURL.standardizedFileURL {
                syncActiveVersoState(versoURL: stdVerso, frontURL: item.leftURL)
            }
            return
        }

        let versoRel = Self.computeRelativePath(from: root, to: stdVerso)
        var settings = folderSettingsMap[relKey] ?? snapshotCurrentItemSettings()
        settings.updatedAt = Date()
        settings.versoRelativePath = versoRel
        settings.versoPairingDisabled = nil
        settings.versoRotationOverride = nil
        folderSettingsMap[relKey] = settings

        try? WorkspaceFolderSettingsStore.saveItem(
            relKey: relKey,
            settings: settings,
            initialVerification: initialVerificationsMap[relKey],
            archivalLLM: archivalLLMMap[relKey],
            versoOCR: nil,
            in: root
        )
        browserStore.folderSettingsByRelKey = folderSettingsMap
        browserStore.adjustedItemKeys.insert(relKey)
        browserStore.refreshAsync()

        if leftURL?.standardizedFileURL == item.leftURL.standardizedFileURL {
            syncActiveVersoState(versoURL: stdVerso, frontURL: item.leftURL)
        }
    }

    /// 現在開いているカードへ裏面画像を手動紐付けするラッパー
    func attachVersoImageToCurrentItem(versoURL: URL) {
        guard let left = leftURL else { return }
        let currentItem = StereoBatchItem(
            baseName: left.deletingPathExtension().lastPathComponent,
            displayLabel: left.lastPathComponent,
            leftURL: left,
            rightURL: rightURL,
            versoURL: activeVersoURL
        )
        attachVersoImage(for: currentItem, versoURL: versoURL)
    }

    /// `NSOpenPanel` を開いて裏面画像を選択し、指定アイテム（省略時は現在カード）へ手動紐付けする
    func presentAttachVersoPanel(for item: StereoBatchItem? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        panel.message = String(localized: "verso_open_panel_message")
        if let dir = item?.leftURL.deletingLastPathComponent() ?? leftURL?.deletingLastPathComponent() ?? currentFolderRootURL() {
            panel.directoryURL = dir
        }
        guard panel.runModal() == .OK, let chosenURL = panel.url else { return }
        if let item {
            attachVersoImage(for: item, versoURL: chosenURL)
        } else {
            attachVersoImageToCurrentItem(versoURL: chosenURL)
        }
    }

    /// 指定アイテムの裏面紐付けを解除する（自動ペアリング復活防止のため `versoPairingDisabled = true` を保存）
    func unlinkVersoImage(for item: StereoBatchItem) {
        let root = currentFolderRootURL() ?? item.leftURL.deletingLastPathComponent()
        if let relKey = WorkspaceFolderSettingsStore.relativeKey(for: item.leftURL, in: root) {
            var settings = folderSettingsMap[relKey] ?? snapshotCurrentItemSettings()
            settings.updatedAt = Date()
            settings.versoRelativePath = nil
            settings.versoPairingDisabled = true
            settings.versoRotationOverride = nil
            folderSettingsMap[relKey] = settings

            try? WorkspaceFolderSettingsStore.saveItem(
                relKey: relKey,
                settings: settings,
                initialVerification: initialVerificationsMap[relKey],
                archivalLLM: archivalLLMMap[relKey],
                versoOCR: nil,
                in: root
            )
            browserStore.folderSettingsByRelKey = folderSettingsMap
            browserStore.adjustedItemKeys.insert(relKey)
            browserStore.refreshAsync()
        }

        if leftURL?.standardizedFileURL == item.leftURL.standardizedFileURL {
            isShowingVersoOverlay = false
            syncActiveVersoState(versoURL: nil, frontURL: item.leftURL)
        }
    }

    /// 現在開いているカードの裏面紐付けを解除するラッパー
    func unlinkCurrentVersoImage() {
        guard let left = leftURL else { return }
        let currentItem = StereoBatchItem(
            baseName: left.deletingPathExtension().lastPathComponent,
            displayLabel: left.lastPathComponent,
            leftURL: left,
            rightURL: rightURL,
            versoURL: activeVersoURL
        )
        unlinkVersoImage(for: currentItem)
    }

    /// 現在開いているカードの裏面を ±90° 回転し、`versoRotationOverride` へ永続化＋即座に再 OCR する
    func rotateCurrentVerso(by deltaDeg: Int) {
        guard activeVersoURL != nil else { return }
        let newDeg = StereoCardVersoAnalyzer.normalizedRotationDegrees(activeVersoAppliedRotationDeg + deltaDeg)
        activeVersoAppliedRotationDeg = newDeg

        if let key = currentFolderItemKey(), let root = currentFolderRootURL() {
            var settings = folderSettingsMap[key] ?? snapshotCurrentItemSettings()
            settings.updatedAt = Date()
            settings.versoRotationOverride = newDeg
            folderSettingsMap[key] = settings
            try? WorkspaceFolderSettingsStore.saveItem(
                relKey: key,
                settings: settings,
                initialVerification: initialVerificationsMap[key],
                archivalLLM: archivalLLMMap[key],
                versoOCR: versoOCRMap[key],
                in: root
            )
            browserStore.folderSettingsByRelKey = folderSettingsMap
            browserStore.adjustedItemKeys.insert(key)
        }

        Task {
            _ = await self.ensureVersoOCRAnalyzedForCurrentItem(
                forceReanalyze: true,
                rotationOverrideDeg: newDeg
            )
        }
    }
}
