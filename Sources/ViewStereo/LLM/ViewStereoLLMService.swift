import Combine
import Foundation
import StereoStudioCore

/// `ViewStereo` アプリ本体向けの言語 AI（Gemma 4 E2B Core AI XPC）統合サービス。
/// - `ViewStereo` 本体は `CLiteRTLM` / `CoreAI.framework` に一切リンクせず、`ViewStereoLLMRuntimeFactory` の
///   `@available(macOS 27.0, *)` ガード越しにのみ XPC 接続を遅延生成する。
/// - 表面 4 領域 OCR ＋ View-Master リール OCR テキストを整形し、`auto/<itemHash>.json` キャッシュ照合・
///   Pass 1 構造化抽出・Pass 2 日本語訳ドラフト生成・高メモリ処理前退避・同期終了を統括する。
@MainActor
final class ViewStereoLLMService: ObservableObject {
    static let shared = ViewStereoLLMService(isSharedInstance: true)

    @Published private(set) var lifecycleState: StudioLLMLifecycleState = .unloaded
    @Published private(set) var isBusy: Bool = false
    @Published private(set) var statusBannerMessage: String? = nil
    @Published private(set) var lastErrorMessage: String? = nil
    @Published private(set) var isWarmCacheReady: Bool = false
    @Published private(set) var isVisionGPUCacheReady: Bool = false
    @Published private(set) var modelStorageBytes: Int64 = 0
    @Published private(set) var cacheStorageBytes: Int64 = 0
    @Published private(set) var isModelInstalled: Bool = false

    let downloader: StudioLanguageModelDownloader
    private let model: StudioLanguageModel
    private let preferredAppFolder: String
    private let overrideAppSupportBaseURL: URL?
    private let foundationModelsServer: FoundationModelsLLMServer

    /// 同期終了パス（`applicationWillTerminate` / `releaseCachedModels` / 高メモリ退避）から
    /// MainActor や Actor を待たずに XPC を即終了させるためのロック保護参照
    private nonisolated static let sharedSyncLock = NSLock()
    private nonisolated(unsafe) static var sharedSyncControllerRef: StudioLLMLifecycleController? = nil
    private nonisolated(unsafe) static var sharedSyncVisionGPUActive: Bool = false
    private nonisolated let syncLock = NSLock()
    private nonisolated(unsafe) var syncControllerRef: StudioLLMLifecycleController? = nil
    private nonisolated(unsafe) var syncVisionGPUActive: Bool = false
    private var controller: StudioLLMLifecycleController? = nil
    private var settingsCancellable: AnyCancellable? = nil
    private var downloaderCancellable: AnyCancellable? = nil

    private let isSharedInstance: Bool

    init(
        model: StudioLanguageModel = .gemma4E2BCoreAI32K,
        preferredAppFolder: String = "ViewStereo",
        overrideAppSupportBaseURL: URL? = nil,
        injectedServer: (any StudioLLMServing)? = nil,
        injectedFoundationModelsServer: FoundationModelsLLMServer? = nil,
        isSharedInstance: Bool = false
    ) {
        self.model = model
        self.preferredAppFolder = preferredAppFolder
        self.overrideAppSupportBaseURL = overrideAppSupportBaseURL
        self.foundationModelsServer = injectedFoundationModelsServer ?? FoundationModelsLLMServer()
        self.isSharedInstance = isSharedInstance
        self.downloader = StudioLanguageModelDownloader(
            appFolder: preferredAppFolder,
            overrideAppSupportBaseURL: overrideAppSupportBaseURL
        )

        if let injectedServer {
            configureController(with: injectedServer)
        } else if let xpcServer = ViewStereoLLMRuntimeFactory.makeServingClient() {
            configureController(with: xpcServer)
        }

        // 設定変更（アイドル自動停止秒数）をライフサイクルコントローラへ反映
        settingsCancellable = ViewStereoSettings.shared.$llmIdleUnloadSeconds
            .removeDuplicates()
            .sink { [weak self] seconds in
                guard let self else { return }
                Task {
                    await self.controller?.setIdleUnloadSeconds(TimeInterval(seconds))
                }
            }

        // ダウンローダ状態変化時にストレージ・導入状態をリフレッシュ
        downloaderCancellable = downloader.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.objectWillChange.send()
                    self?.refreshModelStatus()
                }
            }

        refreshModelStatus()
    }

    private func configureController(with server: any StudioLLMServing) {
        let idle = TimeInterval(ViewStereoSettings.shared.llmIdleUnloadSeconds)
        let ctrl = StudioLLMLifecycleController(
            server: server,
            model: model,
            preferredAppFolder: preferredAppFolder,
            idleUnloadSeconds: idle,
            monitorMemoryPressure: true,
            overrideAppSupportBaseURL: overrideAppSupportBaseURL
        )
        self.controller = ctrl
        syncLock.withLock {
            syncControllerRef = ctrl
        }
        if isSharedInstance {
            Self.sharedSyncLock.withLock {
                Self.sharedSyncControllerRef = ctrl
            }
        }
        Task { [weak self, ctrl] in
            await ctrl.startMemoryPressureMonitoring()
            await ctrl.setStateChangeHandler { [weak self] newState in
                Task { @MainActor [weak self] in
                    self?.handleLifecycleStateChange(newState)
                }
            }
        }
    }

    private func handleLifecycleStateChange(_ newState: StudioLLMLifecycleState) {
        lifecycleState = newState
        switch newState {
        case .warmingUp(let isFirstCompile):
            if isFirstCompile {
                statusBannerMessage = String(localized: "llm_first_compile_progress_banner")
            } else {
                statusBannerMessage = String(localized: "llm_ane_revalidation_progress_banner")
            }
        case .active:
            statusBannerMessage = String(localized: "llm_running_inference_banner")
        case .idleWarm, .unloaded:
            if !isBusy {
                statusBannerMessage = nil
            }
            refreshModelStatus()
        }
    }

    // MARK: - Availability & Storage Inspection

    var availability: StudioLLMRuntimeAvailability {
        if controller != nil, overrideAppSupportBaseURL != nil {
            return model.isInstalled(
                preferredAppFolder: preferredAppFolder,
                overrideAppSupportBaseURL: overrideAppSupportBaseURL
            ) ? .available : .modelNotInstalled
        }
        return ViewStereoLLMRuntimeFactory.currentAvailability(
            model: model,
            preferredAppFolder: preferredAppFolder,
            overrideAppSupportBaseURL: overrideAppSupportBaseURL
        )
    }

    var isOSSupported: Bool {
        if case .unsupportedOS = availability {
            return false
        }
        return true
    }

    /// 2 段目フォールバック（0 MB の Apple `FoundationModels`）が現在利用可能か
    var isFoundationModelsAvailable: Bool {
        foundationModelsServer.isAvailable
    }

    var foundationModelsAvailabilityStatus: FoundationModelsBackendAvailability {
        foundationModelsServer.availabilityStatus()
    }

    /// 1 段目（Gemma 4 XPC）または 2 段目（Apple `FoundationModels`）のいずれかが稼働可能か
    var hasAnyAIStructuringBackendAvailable: Bool {
        availability.isAvailable || isFoundationModelsAvailable
    }

    /// オンデマンド Vision GPU（Gemma 4 E2B XPC）が利用可能か
    var isVisionGPUAvailable: Bool {
        availability.isAvailable && controller != nil
    }

    /// モデル導入済みだが ANE コンパイルキャッシュが未作成（`0 KB`）または OS/アプリ更新で未検証状態か
    var needsInitialOptimization: Bool {
        isModelInstalled && (!isWarmCacheReady || cacheStorageBytes == 0)
    }

    /// キャッシュディレクトリ配下に実キャッシュファイルが存在するか（初回最適化と更新後再検証の文言区別に利用）
    var hasPhysicalCacheFiles: Bool {
        cacheStorageBytes > 0
    }

    func refreshModelStatus() {
        let located = model.locateInstalledModel(
            preferredAppFolder: preferredAppFolder,
            overrideAppSupportBaseURL: overrideAppSupportBaseURL
        )
        isModelInstalled = (located != nil)
        if let url = located?.url,
           let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber {
            modelStorageBytes = size.int64Value
        } else {
            modelStorageBytes = 0
        }

        let cacheDir = model.cacheDirectoryURL(
            createIfMissing: false,
            overrideAppSupportBaseURL: overrideAppSupportBaseURL
        )
        let expected = StudioLanguageModelWarmupMarker.currentEnvironment(for: model)
        isWarmCacheReady = StudioLanguageModelWarmupMarker.isWarmupCacheValid(in: cacheDir, expected: expected)
        isVisionGPUCacheReady = StudioLanguageModelWarmupMarker.isVisionGPUWarmupCacheValid(in: cacheDir, expected: expected)
        cacheStorageBytes = Self.directorySize(at: cacheDir)
    }

    private func setVisionGPUActiveFlag(_ active: Bool) {
        syncLock.withLock {
            syncVisionGPUActive = active
        }
        if isSharedInstance {
            Self.sharedSyncLock.withLock {
                Self.sharedSyncVisionGPUActive = active
            }
        }
    }

    private static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path),
              let enumerator = fm.enumerator(
                at: url,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
              ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  vals.isRegularFile == true,
                  let sz = vals.fileSize else {
                continue
            }
            total += Int64(sz)
        }
        return total
    }

    // MARK: - OCR Input Construction (Front 4 Regions + View-Master Reel)

    /// 表面 4 領域 OCR 結果・裏面（Verso）OCR 本文および View-Master リール由来メタ情報から `ArchivalOCRInput` を構築する純粋関数
    nonisolated static func makeOCRInput(
        bottomCaption: String,
        topCenter: String,
        leftMargin: String,
        rightMargin: String,
        versoBody: String = "",
        sourceURL: URL? = nil
    ) -> ArchivalOCRInput {
        var effectiveTop = topCenter.trimmingCharacters(in: .whitespacesAndNewlines)
        var effectiveCaption = bottomCaption.trimmingCharacters(in: .whitespacesAndNewlines)
        var effectiveLeftMargin = leftMargin.trimmingCharacters(in: .whitespacesAndNewlines)

        // View-Master リール展開シーンの場合はリール OCR（reelTitle / sceneCaption / reelCenterMetadataText / sceneNumber）を組み込む
        if let url = sourceURL, let origin = ViewMasterReelProcessor.origin(forExtractedURL: url) {
            let reelTitle = origin.reelTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let sceneCap = origin.sceneCaption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let centerMeta = origin.reelCenterMetadataText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let sceneTag = "View-Master Scene \(origin.sceneNumber)"
            if effectiveTop.isEmpty {
                effectiveTop = reelTitle.isEmpty ? sceneTag : "\(reelTitle) — \(sceneTag)"
            }
            if effectiveCaption.isEmpty {
                if !sceneCap.isEmpty {
                    effectiveCaption = sceneCap
                } else {
                    let stem = origin.sourceURL.deletingPathExtension().lastPathComponent
                    effectiveCaption = reelTitle.isEmpty ? "\(stem) — \(sceneTag)" : "\(reelTitle) — \(sceneTag)"
                }
            }
            if effectiveLeftMargin.isEmpty && !centerMeta.isEmpty {
                effectiveLeftMargin = centerMeta
            }
        }

        return ArchivalOCRInput(
            frontMarginLeft: effectiveLeftMargin,
            frontMarginRight: rightMargin.trimmingCharacters(in: .whitespacesAndNewlines),
            frontTopCenter: effectiveTop,
            frontCaption: effectiveCaption,
            versoBody: versoBody.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    // MARK: - Pass 1 (Metadata Extraction) & Pass 2 (Japanese Translation)

    struct CachedExtractionOutcome: Sendable {
        let record: ArchivalLLMCacheRecord
        let wasCacheHit: Bool
        let warningMessage: String?
    }

    /// Pass 1: 表面 OCR 構造化メタデータ抽出。
    /// - 同一 `rawSourceHash` の有効キャッシュがあり `forceRefresh == false` なら推論をスキップして即時返却する。
    /// - macOS 26 以下またはモデル未導入時はルールベース簡易パーサーへ安全にフォールバックする。
    func extractArchivalMetadata(
        input: ArchivalOCRInput,
        existingCache: ArchivalLLMCacheRecord?,
        forceRefresh: Bool = false
    ) async -> CachedExtractionOutcome {
        let sourceHash = input.rawSourceHash()
        let formattedSourceText = input.formattedLabeledText()
        if !forceRefresh,
           let cached = existingCache,
           cached.rawSourceHash == sourceHash {
            var enriched = cached
            if enriched.sourceInputText == nil {
                enriched.sourceInputText = formattedSourceText
            }
            return CachedExtractionOutcome(record: enriched, wasCacheHit: true, warningMessage: nil)
        }

        lastErrorMessage = nil

        // 3 段優先順位:
        // 1. 導入済み Gemma 4 E2B XPC（textOnly）
        // 2. Apple FoundationModels（0 MB フォールバック: availability == .available 時のみ、guardrail/context 超過時は即時 3 段目へ）
        // 3. RuleBasedArchivalOCRParser（.modelNotReady 等はエラーダイアログなし・控えめステータスのみ）
        if let controller, availability.isAvailable {
            isBusy = true
            defer {
                isBusy = false
                if lifecycleState == .idleWarm || lifecycleState == .unloaded {
                    statusBannerMessage = nil
                }
            }

            do {
                let result = try await controller.extractArchivalMetadata(from: input)
                setVisionGPUActiveFlag(false)
                let rec = ArchivalLLMCacheRecord(
                    metadata: result.metadata,
                    rawSourceHash: sourceHash,
                    sourceInputText: formattedSourceText,
                    strategyRaw: result.strategy.rawValue,
                    extractedAt: Date(),
                    translatedTextJa: existingCache?.translatedTextJa,
                    translatedSourceHash: existingCache?.translatedSourceHash,
                    translatedAt: existingCache?.translatedAt,
                    translationUnexpectedScripts: existingCache?.translationUnexpectedScripts,
                    diplomaticTranscription: existingCache?.diplomaticTranscription,
                    diplomaticStampText: existingCache?.diplomaticStampText,
                    diplomaticExtractedAt: existingCache?.diplomaticExtractedAt,
                    visualDescriptionEn: existingCache?.visualDescriptionEn,
                    visualDescriptionJa: existingCache?.visualDescriptionJa,
                    visualIPTCKeywords: existingCache?.visualIPTCKeywords,
                    visualEstimatedEra: existingCache?.visualEstimatedEra,
                    visualEstimatedRegion: existingCache?.visualEstimatedRegion,
                    visualAnalyzedAt: existingCache?.visualAnalyzedAt
                )
                if let warn = result.warningMessage {
                    lastErrorMessage = warn
                }
                refreshModelStatus()
                return CachedExtractionOutcome(record: rec, wasCacheHit: false, warningMessage: result.warningMessage)
            } catch {
                let parsed = RuleBasedArchivalOCRParser.parse(input)
                let msg = error.localizedDescription
                lastErrorMessage = msg
                let rec = ArchivalLLMCacheRecord(
                    metadata: parsed,
                    rawSourceHash: sourceHash,
                    sourceInputText: formattedSourceText,
                    strategyRaw: StudioArchivalExtractionResult.StrategyUsed.rawOCRPreservedOnFailure.rawValue,
                    extractedAt: Date(),
                    translatedTextJa: existingCache?.translatedTextJa,
                    translatedSourceHash: existingCache?.translatedSourceHash,
                    translatedAt: existingCache?.translatedAt,
                    translationUnexpectedScripts: existingCache?.translationUnexpectedScripts,
                    diplomaticTranscription: existingCache?.diplomaticTranscription,
                    diplomaticStampText: existingCache?.diplomaticStampText,
                    diplomaticExtractedAt: existingCache?.diplomaticExtractedAt,
                    visualDescriptionEn: existingCache?.visualDescriptionEn,
                    visualDescriptionJa: existingCache?.visualDescriptionJa,
                    visualIPTCKeywords: existingCache?.visualIPTCKeywords,
                    visualEstimatedEra: existingCache?.visualEstimatedEra,
                    visualEstimatedRegion: existingCache?.visualEstimatedRegion,
                    visualAnalyzedAt: existingCache?.visualAnalyzedAt
                )
                return CachedExtractionOutcome(record: rec, wasCacheHit: false, warningMessage: msg)
            }
        }

        if foundationModelsServer.isAvailable {
            isBusy = true
            statusBannerMessage = String(localized: "llm_foundation_models_running_banner")
            defer {
                isBusy = false
                statusBannerMessage = nil
            }
            let coordinator = StudioArchivalLLMCoordinator(
                server: foundationModelsServer,
                primaryStrategyOverride: .foundationModelsPrimary
            )
            let result = await coordinator.extractArchivalMetadata(from: input)
            let rec = ArchivalLLMCacheRecord(
                metadata: result.metadata,
                rawSourceHash: sourceHash,
                sourceInputText: formattedSourceText,
                strategyRaw: result.strategy.rawValue,
                extractedAt: Date(),
                translatedTextJa: existingCache?.translatedTextJa,
                translatedSourceHash: existingCache?.translatedSourceHash,
                translatedAt: existingCache?.translatedAt,
                translationUnexpectedScripts: existingCache?.translationUnexpectedScripts,
                diplomaticTranscription: existingCache?.diplomaticTranscription,
                diplomaticStampText: existingCache?.diplomaticStampText,
                diplomaticExtractedAt: existingCache?.diplomaticExtractedAt,
                visualDescriptionEn: existingCache?.visualDescriptionEn,
                visualDescriptionJa: existingCache?.visualDescriptionJa,
                visualIPTCKeywords: existingCache?.visualIPTCKeywords,
                visualEstimatedEra: existingCache?.visualEstimatedEra,
                visualEstimatedRegion: existingCache?.visualEstimatedRegion,
                visualAnalyzedAt: existingCache?.visualAnalyzedAt
            )
            let subtleNote: String? = (result.strategy == .ruleBasedFallback)
                ? String(localized: "llm_foundation_models_guardrail_fallback_notice")
                : result.warningMessage
            return CachedExtractionOutcome(record: rec, wasCacheHit: false, warningMessage: subtleNote)
        }

        // 3 段目: モデル未導入かつ FoundationModels 未準備時は静かにルールベース簡易抽出を返す
        let parsed = RuleBasedArchivalOCRParser.parse(input)
        let rec = ArchivalLLMCacheRecord(
            metadata: parsed,
            rawSourceHash: sourceHash,
            sourceInputText: formattedSourceText,
            strategyRaw: StudioArchivalExtractionResult.StrategyUsed.ruleBasedFallback.rawValue,
            extractedAt: Date(),
            translatedTextJa: existingCache?.translatedTextJa,
            translatedSourceHash: existingCache?.translatedSourceHash,
            translatedAt: existingCache?.translatedAt,
            translationUnexpectedScripts: existingCache?.translationUnexpectedScripts,
            diplomaticTranscription: existingCache?.diplomaticTranscription,
            diplomaticStampText: existingCache?.diplomaticStampText,
            diplomaticExtractedAt: existingCache?.diplomaticExtractedAt,
            visualDescriptionEn: existingCache?.visualDescriptionEn,
            visualDescriptionJa: existingCache?.visualDescriptionJa,
            visualIPTCKeywords: existingCache?.visualIPTCKeywords,
            visualEstimatedEra: existingCache?.visualEstimatedEra,
            visualEstimatedRegion: existingCache?.visualEstimatedRegion,
            visualAnalyzedAt: existingCache?.visualAnalyzedAt
        )
        let warn: String? = isOSSupported
            ? String(localized: "llm_rule_based_fallback_model_missing")
            : String(localized: "llm_rule_based_fallback_os_unsupported")
        return CachedExtractionOutcome(record: rec, wasCacheHit: false, warningMessage: warn)
    }

    /// Pass 2: オンデマンド日本語訳ドラフト生成（1 段目 Gemma 4 XPC → 2 段目 FoundationModels 0 MB フォールバック）
    func translateToJapanese(rawText: String) async throws -> StudioTranslationResult {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return StudioTranslationResult(translatedJapanese: "", elapsedSeconds: 0, unexpectedScripts: [])
        }
        guard isOSSupported else {
            throw StudioLLMError.unsupportedOS(required: "macOS 27.0")
        }

        if let controller, availability.isAvailable {
            lastErrorMessage = nil
            isBusy = true
            defer {
                isBusy = false
                if lifecycleState == .idleWarm || lifecycleState == .unloaded {
                    statusBannerMessage = nil
                }
            }

            do {
                let result = try await controller.translateText(trimmed)
                setVisionGPUActiveFlag(false)
                refreshModelStatus()
                return result
            } catch {
                lastErrorMessage = error.localizedDescription
                throw error
            }
        }

        if foundationModelsServer.isAvailable {
            lastErrorMessage = nil
            isBusy = true
            statusBannerMessage = String(localized: "llm_foundation_models_running_banner")
            defer {
                isBusy = false
                statusBannerMessage = nil
            }
            do {
                let coordinator = StudioArchivalLLMCoordinator(server: foundationModelsServer)
                return try await coordinator.translateText(trimmed)
            } catch {
                lastErrorMessage = error.localizedDescription
                throw error
            }
        }

        throw StudioLLMError.modelNotInstalled(model.displayName)
    }

    // MARK: - On-Demand Vision GPU (Gemma 4 E2B XPC, 280 tokens fixed)

    /// オンデマンド VLM: 手書き・難読裏面向けの Diplomatic 原本翻刻（投入前に自動正立回転を適用）
    func transcribeDiplomaticFromImage(
        imageURL: URL,
        knownRotationDeg: Int? = nil,
        autoDetectOrientation: Bool = true
    ) async throws -> (result: StudioArchivalDiplomaticOCRResult, appliedRotationDeg: Int) {
        guard let controller, availability.isAvailable else {
            throw StudioLLMError.modelNotInstalled(model.displayName)
        }

        lastErrorMessage = nil
        isBusy = true
        statusBannerMessage = String(localized: "llm_vision_gpu_running_banner")
        defer {
            isBusy = false
            if lifecycleState == .idleWarm || lifecycleState == .unloaded {
                statusBannerMessage = nil
            }
        }

        let prepared = try await Task.detached(priority: .userInitiated) {
            try StereoCardVersoAnalyzer.prepareUprightImageForVLM(
                from: imageURL,
                knownRotationDeg: knownRotationDeg,
                autoDetectOrientation: autoDetectOrientation
            )
        }.value
        defer { try? FileManager.default.removeItem(at: prepared.fileURL) }

        do {
            setVisionGPUActiveFlag(true)
            let result = try await controller.transcribeDiplomaticFromImage(imagePath: prepared.fileURL.path)
            refreshModelStatus()
            return (result, prepared.appliedRotationDeg)
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    /// オンデマンド VLM: 無銘カード／正面画像の視覚解説・IPTC タグ候補・推定年代/地域生成
    func describeUnmarkedCardFromImage(imageURL: URL) async throws -> StudioArchivalVisualTagResult {
        guard let controller, availability.isAvailable else {
            throw StudioLLMError.modelNotInstalled(model.displayName)
        }

        lastErrorMessage = nil
        isBusy = true
        statusBannerMessage = String(localized: "llm_vision_gpu_running_banner")
        defer {
            isBusy = false
            if lifecycleState == .idleWarm || lifecycleState == .unloaded {
                statusBannerMessage = nil
            }
        }

        let prepared = try await Task.detached(priority: .userInitiated) {
            try StereoCardVersoAnalyzer.prepareUprightImageForVLM(
                from: imageURL,
                knownRotationDeg: 0,
                autoDetectOrientation: false
            )
        }.value
        defer { try? FileManager.default.removeItem(at: prepared.fileURL) }

        do {
            setVisionGPUActiveFlag(true)
            let result = try await controller.describeUnmarkedCardFromImage(imagePath: prepared.fileURL.path)
            refreshModelStatus()
            return result
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    // MARK: - Batch Session & Lifecycle / Memory Eviction Hooks

    func beginBatchSession() async {
        await controller?.beginBatchSession()
    }

    func endBatchSession(forceShutdown: Bool = false) async {
        let release = forceShutdown || ViewStereoSettings.shared.releaseAIModelsAfterGeneration
        await controller?.endBatchSession(releaseAfterGeneration: release)
        if release {
            setVisionGPUActiveFlag(false)
            isBusy = false
            statusBannerMessage = nil
        }
        refreshModelStatus()
    }

    func cancelCurrentOperation() {
        Task {
            await controller?.cancelCurrentOperation()
            await MainActor.run {
                self.isBusy = false
                self.statusBannerMessage = nil
            }
        }
    }

    /// ユーザーの明示的操作（「今すぐ最適化」ボタン）で ANE 最適化／ウォームアップのみを事前実行する。
    /// ダウンロード完了直後に自動起動せず、初回実行待ちを事前に解消したい場合のみ呼び出す。
    @discardableResult
    func warmUpModelNow() async -> Bool {
        guard isOSSupported, isModelInstalled, let controller else { return false }
        lastErrorMessage = nil
        isBusy = true
        defer {
            isBusy = false
            if lifecycleState == .idleWarm || lifecycleState == .unloaded {
                statusBannerMessage = nil
            }
            refreshModelStatus()
        }
        do {
            try await controller.ensureWarmedUp()
            return true
        } catch StudioLLMError.cancelled {
            return false
        } catch is CancellationError {
            return false
        } catch {
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    func shutdownAsync() async {
        await controller?.shutdown()
        setVisionGPUActiveFlag(false)
        isBusy = false
        statusBannerMessage = nil
        refreshModelStatus()
    }

    /// モデル削除前に XPC を必ず終了し、モデル本体とキャッシュを両方削除する
    func deleteModelAndCache() async throws {
        await shutdownAsync()
        try downloader.deleteModelAndCache(model)
        refreshModelStatus()
    }

    /// 高メモリ推論（Depth Pro 2 Large/Base・SAM 3・バッチ復元 NAFNet+DDColor）開始前の退避フック。
    /// 非 MainActor（バックグラウンド推論スレッド）からも MainActor に触れず同期的に安全に呼べる。
    nonisolated static func evictSharedForHeavyWorkloadIfNeeded(
        estimatedBytes: Int64,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) {
        let sixteenGiB: UInt64 = 16 * 1024 * 1024 * 1024
        let releaseAfterGen = UserDefaults.standard.object(forKey: "VS.releaseAIModelsAfterGeneration") as? Bool ?? true
        let visionActive = sharedSyncLock.withLock { sharedSyncVisionGPUActive }
        let shouldEvict: Bool
        if visionActive {
            // Vision GPU モードは ~2.8 GB＋GPU 占有のため高負荷前に必ず退避
            shouldEvict = true
        } else if physicalMemoryBytes <= sixteenGiB {
            shouldEvict = true
        } else if releaseAfterGen {
            shouldEvict = true
        } else {
            shouldEvict = estimatedBytes >= (3_500 * 1024 * 1024)
        }
        guard shouldEvict else { return }
        terminateSharedImmediatelySync()
    }

    /// `releaseCachedModels()` および `applicationWillTerminate` から MainActor 非依存で同期呼び出しできる即終了パス
    nonisolated static func terminateSharedImmediatelySync() {
        let ref = sharedSyncLock.withLock { () -> StudioLLMLifecycleController? in
            sharedSyncVisionGPUActive = false
            return sharedSyncControllerRef
        }
        ref?.terminateImmediatelySync()
        if let ref {
            Task {
                await ref.markUnloadedAfterSyncTermination()
            }
        }
    }

    nonisolated func evictForHeavyWorkloadIfNeeded(
        estimatedBytes: Int64,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) {
        let sixteenGiB: UInt64 = 16 * 1024 * 1024 * 1024
        let releaseAfterGen = UserDefaults.standard.object(forKey: "VS.releaseAIModelsAfterGeneration") as? Bool ?? true
        let visionActive = syncLock.withLock { syncVisionGPUActive }
        let shouldEvict: Bool
        if visionActive {
            shouldEvict = true
        } else if physicalMemoryBytes <= sixteenGiB {
            shouldEvict = true
        } else if releaseAfterGen {
            shouldEvict = true
        } else {
            shouldEvict = estimatedBytes >= (3_500 * 1024 * 1024)
        }
        guard shouldEvict else { return }
        terminateImmediatelySync()
    }

    nonisolated func terminateImmediatelySync() {
        let ref = syncLock.withLock { () -> StudioLLMLifecycleController? in
            syncVisionGPUActive = false
            return syncControllerRef
        }
        ref?.terminateImmediatelySync()
        if let ref {
            Task {
                await ref.markUnloadedAfterSyncTermination()
            }
        }
    }
}
