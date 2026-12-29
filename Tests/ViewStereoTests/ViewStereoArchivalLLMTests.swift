import AppKit
import CoreGraphics
import Foundation
import ImageIO
import StereoStudioCore
import XCTest
@testable import ViewStereo

@MainActor
final class ViewStereoArchivalLLMTests: XCTestCase {
    private var tempWorkspaceDir: URL!
    private var tempLibraryDir: URL!
    private var savedUseCentral: Any?
    private var savedLibraryPath: Any?
    private var savedIdleSec: Any?
    private var savedAutoExtract: Any?

    override func setUp() async throws {
        try await super.setUp()
        let ud = UserDefaults.standard
        savedUseCentral = ud.object(forKey: "VS.useCentralLibrary")
        savedLibraryPath = ud.object(forKey: "VS.libraryURLPath")
        savedIdleSec = ud.object(forKey: "VS.llmIdleUnloadSeconds")
        savedAutoExtract = ud.object(forKey: "VS.llmAutoExtractOnOCR")

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ViewStereoArchivalLLMTests-\(UUID().uuidString)", isDirectory: true)
        tempWorkspaceDir = base.appendingPathComponent("Workspace", isDirectory: true)
        tempLibraryDir = base.appendingPathComponent("Library.vslib", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWorkspaceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempLibraryDir, withIntermediateDirectories: true)

        ud.set(true, forKey: "VS.useCentralLibrary")
        ud.set(tempLibraryDir.path, forKey: "VS.libraryURLPath")
    }

    override func tearDown() async throws {
        let ud = UserDefaults.standard
        if let v = savedUseCentral { ud.set(v, forKey: "VS.useCentralLibrary") } else { ud.removeObject(forKey: "VS.useCentralLibrary") }
        if let v = savedLibraryPath { ud.set(v, forKey: "VS.libraryURLPath") } else { ud.removeObject(forKey: "VS.libraryURLPath") }
        if let v = savedIdleSec { ud.set(v, forKey: "VS.llmIdleUnloadSeconds") } else { ud.removeObject(forKey: "VS.llmIdleUnloadSeconds") }
        if let v = savedAutoExtract { ud.set(v, forKey: "VS.llmAutoExtractOnOCR") } else { ud.removeObject(forKey: "VS.llmAutoExtractOnOCR") }
        if let base = tempWorkspaceDir?.deletingLastPathComponent() {
            try? FileManager.default.removeItem(at: base)
        }
        try await super.tearDown()
    }

    private func makeSampleFolderItemSettings(caption: String, override: VersoArchivalMetadata? = nil) -> FolderItemSettings {
        var snap = ViewStereoViewModel().snapshotCurrentItemSettings()
        snap.cardBottomCaption = caption
        snap.cardTopCenterText = "42"
        snap.cardLeftMarginText = "Underwood & Underwood"
        snap.cardRightMarginText = ""
        snap.archivalMetadataOverride = override
        return snap
    }

    /// モック LLM サーバー（推論呼び出し回数をカウントし、決定論 JSON を返す）
    private final class CountingMockLLMServer: StudioLLMServing, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var generateCallCount: Int = 0
        private(set) var terminateCount: Int = 0
        var responseText: String

        init(responseText: String) {
            self.responseText = responseText
        }

        func warmUp(modelPath: String, cacheDir: String, maxNumTokens: Int, timeoutSeconds: Double) async throws -> Double {
            return 0.01
        }

        func generate(_ request: StudioLLMGenerationRequest) async throws -> StudioLLMGenerationResponse {
            lock.withLock { generateCallCount += 1 }
            return StudioLLMGenerationResponse(text: responseText, finishReason: "stop", elapsedSeconds: 0.02)
        }

        func cancelCurrentGeneration() async {}

        func terminate() async {
            lock.withLock { terminateCount += 1 }
        }

        func terminateImmediatelySync() {
            lock.withLock { terminateCount += 1 }
        }
    }

    func testAutoCacheSaveLoadPreservesInitialVerificationAndNeverOverwritesManualSettings() throws {
        let relKey = "card_001.jpg"
        let imgURL = tempWorkspaceDir.appendingPathComponent(relKey)
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: imgURL)

        // 1. ユーザー手動編集済みの FolderItemSettings と既存の初期ステレオ検証を保存
        let manualOverride = VersoArchivalMetadata(
            schemaVersion: 1,
            titleOriginal: "User Hand-Edited Title",
            titleJa: "ユーザー確定タイトル",
            locationOriginal: "Kyoto, Japan",
            countryISO: "JP"
        )
        let manualSettings = makeSampleFolderItemSettings(
            caption: "USER_LOCKED_CAPTION_DO_NOT_OVERWRITE",
            override: manualOverride
        )
        let initialVer = InitialStereoVerificationRecord(
            verifiedAt: Date(),
            statusKind: "ok",
            warningMessage: nil,
            verticalRMSE: 0.4,
            disparityRangePercent: 2.1,
            isPseudoscopic: false,
            isStereoMismatch: false,
            autoWindowShiftX: 0.0,
            autoIsSwapped: false,
            autoMaskGuide: nil,
            ocrBottomCaption: "Kiyomizu Temple, Kyoto",
            ocrTopCenter: "42",
            ocrLeftMargin: "Underwood & Underwood",
            ocrRightMargin: nil
        )
        try WorkspaceFolderSettingsStore.saveItem(
            relKey: relKey,
            settings: manualSettings,
            initialVerification: initialVer,
            in: tempWorkspaceDir
        )

        // 2. AI 自動抽出キャッシュを auto/<itemHash>.json へ保存（再実行を模擬）
        let aiMeta = VersoArchivalMetadata(
            schemaVersion: 1,
            catalogNumber: "4128",
            titleOriginal: "AI Re-extracted Caption",
            titleJa: "清水寺（AI再抽出）",
            captionSummaryJa: "京都・清水寺のステレオ写真。",
            locationOriginal: "Kyoto, Japan",
            countryISO: "JP",
            dateRange: .init(startYear: 1904, endYear: nil, circa: false, basis: "copyright"),
            publisher: .init(name: "Underwood & Underwood", offices: ["New York"], patentOrCopyright: "Copyright 1904"),
            subjects: ["清水寺", "京都", "寺院"]
        )
        let cacheRecord = ArchivalLLMCacheRecord(
            metadata: aiMeta,
            rawSourceHash: "hash_abc123",
            strategyRaw: StudioArchivalExtractionResult.StrategyUsed.promptOnlyPrimary.rawValue,
            extractedAt: Date()
        )
        try WorkspaceFolderSettingsStore.saveArchivalLLMCache(
            relKey: relKey,
            record: cacheRecord,
            in: tempWorkspaceDir
        )

        // 3. ロードして検証：
        // - auto/<itemHash>.json に initialVerification と archivalLLM の両方が共存していること
        // - items/<itemHash>.json のユーザー手動編集値が一文字も上書きされていないこと
        let loaded = try XCTUnwrap(WorkspaceFolderSettingsStore.load(from: tempWorkspaceDir))
        let loadedManual = try XCTUnwrap(loaded.items[relKey])
        XCTAssertEqual(loadedManual.cardBottomCaption, "USER_LOCKED_CAPTION_DO_NOT_OVERWRITE")
        XCTAssertEqual(loadedManual.archivalMetadataOverride?.titleJa, "ユーザー確定タイトル")

        let loadedVer = try XCTUnwrap(loaded.initialVerifications?[relKey])
        XCTAssertEqual(loadedVer.ocrBottomCaption, "Kiyomizu Temple, Kyoto")

        let loadedAI = try XCTUnwrap(loaded.archivalLLMByKey?[relKey])
        XCTAssertEqual(loadedAI.rawSourceHash, "hash_abc123")
        XCTAssertEqual(loadedAI.metadata.titleJa, "清水寺（AI再抽出）")
        XCTAssertEqual(loadedAI.metadata.publisher?.name, "Underwood & Underwood")

        // 物理ファイルが .vslib の auto/<hash>.json と items/<hash>.json に分離保存されていること
        let autoFile = ViewStereoLibraryManager.shared.itemAutoSettingsFileURL(for: relKey, in: tempWorkspaceDir)
        let itemFile = ViewStereoLibraryManager.shared.itemSettingsFileURL(for: relKey, in: tempWorkspaceDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: autoFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: itemFile.path))
    }

    func testRawSourceHashMatchSkipsRedundantInference() async throws {
        // テスト用の一時モデルファイルを作成して availability = .available にする
        let fakeAppSupport = tempWorkspaceDir.deletingLastPathComponent().appendingPathComponent("AppSupport", isDirectory: true)
        let modelURL = StudioLanguageModel.gemma4E2BCoreAI32K.defaultModelFileURL(
            createParentIfMissing: true,
            overrideAppSupportBaseURL: fakeAppSupport
        )
        try Data("stub".utf8).write(to: modelURL)

        let jsonResp = """
        {"schemaVersion":1,"catalogNumber":"4128","seriesName":null,"titleOriginal":"Kiyomizu Temple, Kyoto","titleJa":"京都・清水寺","captionSummaryJa":"清水寺の風景。","locationOriginal":"Kyoto, Japan","countryISO":"JP","dateRange":{"startYear":1904,"endYear":null,"circa":false,"basis":"copyright"},"publisher":{"name":"Underwood & Underwood","offices":["New York"],"patentOrCopyright":"1904"},"subjects":["京都","清水寺"],"languageDetected":"en","ocrCorrections":[],"evidence":{"titleSpan":"Kiyomizu Temple","dateSpan":"1904","publisherSpan":"Underwood","locationSpan":"Kyoto"}}
        """
        let mockServer = CountingMockLLMServer(responseText: jsonResp)
        let service = ViewStereoLLMService(
            model: .gemma4E2BCoreAI32K,
            preferredAppFolder: "ViewStereo",
            overrideAppSupportBaseURL: fakeAppSupport,
            injectedServer: mockServer
        )

        let input = ViewStereoLLMService.makeOCRInput(
            bottomCaption: "Kiyomizu Temple, Kyoto. Copyright 1904",
            topCenter: "4128",
            leftMargin: "Underwood & Underwood",
            rightMargin: ""
        )

        // 1回目: キャッシュなし -> LLM が 1 回呼ばれる
        let first = await service.extractArchivalMetadata(input: input, existingCache: nil, forceRefresh: false)
        XCTAssertFalse(first.wasCacheHit)
        XCTAssertEqual(mockServer.generateCallCount, 1)
        XCTAssertEqual(first.record.metadata.titleJa, "京都・清水寺")

        // 2回目: 同一 rawSourceHash のキャッシュあり -> 再推論スキップ（呼び出し回数は 1 のまま）
        let second = await service.extractArchivalMetadata(input: input, existingCache: first.record, forceRefresh: false)
        XCTAssertTrue(second.wasCacheHit)
        XCTAssertEqual(mockServer.generateCallCount, 1)

        // 3回目: forceRefresh = true -> 再推論が実行される
        let third = await service.extractArchivalMetadata(input: input, existingCache: first.record, forceRefresh: true)
        XCTAssertFalse(third.wasCacheHit)
        XCTAssertEqual(mockServer.generateCallCount, 2)
    }

    func testOCRSearchIndexIncludesStructuredFieldsForJapanesePublisherYearAndTags() {
        let key = "kyoto_1904.jpg"
        let aiRecord = ArchivalLLMCacheRecord(
            metadata: VersoArchivalMetadata(
                schemaVersion: 1,
                catalogNumber: "4128",
                seriesName: "Japan Through the Stereoscope",
                titleOriginal: "Kiyomizu Temple, Kyoto",
                titleJa: "京都・清水寺の本堂",
                captionSummaryJa: "東山に建つ歴史的寺院の眺望。",
                locationOriginal: "Kyoto, Japan",
                countryISO: "JP",
                dateRange: .init(startYear: 1904, endYear: nil, circa: true, basis: "copyright"),
                publisher: .init(name: "Underwood & Underwood", offices: ["New York", "London"], patentOrCopyright: nil),
                subjects: ["世界遺産", "木造建築"]
            ),
            rawSourceHash: "hash1",
            strategyRaw: StudioArchivalExtractionResult.StrategyUsed.promptOnlyPrimary.rawValue,
            extractedAt: Date()
        )

        let index = ViewStereoViewModel.buildOCRSearchIndex(
            initialVerifications: [:],
            folderSettings: [:],
            archivalLLM: [key: aiRecord]
        )
        let indexedText = index[key] ?? ""

        // 日本語タイトル・出版社・年号・撮影地・タグ・要約で横断検索ヒットすること
        XCTAssertTrue(indexedText.contains("京都・清水寺の本堂"))
        XCTAssertTrue(indexedText.contains("underwood & underwood"))
        XCTAssertTrue(indexedText.contains("1904"))
        XCTAssertTrue(indexedText.contains("kyoto, japan"))
        XCTAssertTrue(indexedText.contains("世界遺産"))
        XCTAssertTrue(indexedText.contains("東山に建つ歴史的寺院"))
    }

    func testStereoImageIOOptionalArchivalMetadataPreservesCompatibility() {
        // archivalMetadata == nil かつ cardConfig == nil -> 空辞書（既存互換）
        let empty = StereoImageIO.buildImageMetadataProperties(cardConfig: nil, archivalMetadata: nil)
        XCTAssertTrue(empty.isEmpty)

        // archivalMetadata 指定時 -> IPTC Keywords / Credit / SubLocation / CountryCode が設定される
        let meta = VersoArchivalMetadata(
            schemaVersion: 1,
            titleOriginal: "Tour Eiffel, Paris",
            titleJa: "パリ・エッフェル塔",
            locationOriginal: "Paris, France",
            countryISO: "FR",
            publisher: .init(name: "L. Lévy & Fils", offices: ["Paris"], patentOrCopyright: nil),
            subjects: ["エッフェル塔", "パリ万博"]
        )
        let props = StereoImageIO.buildImageMetadataProperties(cardConfig: nil, archivalMetadata: meta)
        let iptc = props[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        XCTAssertEqual(iptc?[kCGImagePropertyIPTCCredit] as? String, "L. Lévy & Fils")
        XCTAssertEqual(iptc?[kCGImagePropertyIPTCSubLocation] as? String, "Paris, France")
        XCTAssertEqual(iptc?[kCGImagePropertyIPTCCountryPrimaryLocationCode] as? String, "FR")
        XCTAssertEqual(iptc?[kCGImagePropertyIPTCKeywords] as? [String], ["エッフェル塔", "パリ万博"])
    }

    /// 合成した縦書きマージン画像（下→上、および上→下の両方向）＋暖色バフ台紙背景で、
    /// `recognizeVerticalMarginBothOrientations` が両回転評価から正しく活字を読み取り、
    /// バフ台紙の赤透かし誤爆が一切起きないことを検証する。
    func testSyntheticVerticalMarginBothOrientationsOnWarmBuffMount() throws {
        func renderVerticalMarginRGB(text: String, rotateUpward: Bool) -> (rgb: [UInt8], w: Int, h: Int) {
            // 横書きでバフ色台紙（R=224, G=180, B=142 — 旧赤透かし判定で誤爆していた暖色）に黒文字を描画してから90度回転
            let horizW = 900
            let horizH = 140
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: horizW,
                pixelsHigh: horizH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: horizW * 4,
                bitsPerPixel: 32
            )!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor(calibratedRed: 224.0 / 255.0, green: 180.0 / 255.0, blue: 142.0 / 255.0, alpha: 1.0).setFill()
            NSRect(x: 0, y: 0, width: horizW, height: horizH).fill()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 44, weight: .semibold),
                .foregroundColor: NSColor(calibratedWhite: 0.12, alpha: 1.0)
            ]
            (text as NSString).draw(at: NSPoint(x: 40, y: 42), withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()

            // RGB へ抽出して 90° 回転（縦書きマージン画像を生成）
            let srcBytes = rep.bitmapData!
            let bpr = rep.bytesPerRow
            let outW = horizH
            let outH = horizW
            var rgb = [UInt8](repeating: 0, count: outW * outH * 3)
            for y in 0..<horizH {
                for x in 0..<horizW {
                    let s = y * bpr + x * 4
                    let r = srcBytes[s], g = srcBytes[s + 1], b = srcBytes[s + 2]
                    let nx: Int
                    let ny: Int
                    if rotateUpward {
                        // 下→上（左マージン典型：CCW90°で縦書き化 -> 読むときはCW90°）
                        nx = y
                        ny = horizW - 1 - x
                    } else {
                        // 上→下（右マージン典型：CW90°で縦書き化 -> 読むときはCCW90°）
                        nx = horizH - 1 - y
                        ny = x
                    }
                    let d = (ny * outW + nx) * 3
                    rgb[d] = r
                    rgb[d + 1] = g
                    rgb[d + 2] = b
                }
            }
            return (rgb, outW, outH)
        }

        let leftMargin = renderVerticalMarginRGB(text: "UNDERWOOD & UNDERWOOD", rotateUpward: true)
        let leftChoice = StereoCardMountRenderer.recognizeVerticalMarginBothOrientations(
            rgb: leftMargin.rgb,
            width: leftMargin.w,
            height: leftMargin.h,
            preferClockwiseOnTie: true
        )
        XCTAssertTrue(leftChoice.text.uppercased().contains("UNDERWOOD"), "Expected UNDERWOOD, got: \(leftChoice.text)")

        let rightMargin = renderVerticalMarginRGB(text: "PHILADELPHIA, LONDON, HAMBURG", rotateUpward: false)
        let rightChoice = StereoCardMountRenderer.recognizeVerticalMarginBothOrientations(
            rgb: rightMargin.rgb,
            width: rightMargin.w,
            height: rightMargin.h,
            preferClockwiseOnTie: false
        )
        XCTAssertTrue(rightChoice.text.uppercased().contains("PHILADELPHIA"), "Expected PHILADELPHIA, got: \(rightChoice.text)")
        XCTAssertTrue(rightChoice.text.uppercased().contains("HAMBURG"), "Expected HAMBURG, got: \(rightChoice.text)")
    }

    func testEmptyMountFieldsDoNotSilentlyPullHiddenInitialVerificationAndFlagStaleCache() {
        let vm = ViewStereoViewModel()
        let key = "1s45622u.tif"
        vm.initialVerificationsMap[key] = InitialStereoVerificationRecord(
            verifiedAt: Date(),
            statusKind: "ok",
            warningMessage: nil,
            verticalRMSE: 0.2,
            disparityRangePercent: 2.0,
            isPseudoscopic: false,
            isStereoMismatch: false,
            autoWindowShiftX: 0.0,
            autoIsSwapped: false,
            autoMaskGuide: nil,
            ocrBottomCaption: "",
            ocrTopCenter: "",
            ocrLeftMargin: "Canada, Mishere, Hen Bers",
            ocrRightMargin: ""
        )
        // 画面の 3 欄がすべて空の状態
        vm.cardBottomCaption = ""
        vm.cardLeftMarginText = ""
        vm.cardRightMarginText = ""

        // 4 欄が空のときは裏の initialVerificationsMap を無断混入させない
        let input = vm.currentArchivalOCRInput()
        XCTAssertTrue(input.isEmpty)
        XCTAssertFalse(vm.pass2TranslationValidation.isValid)
        XCTAssertEqual(vm.pass2TranslationValidation.reason, .empty)
    }

    func testHasCardMountForOCRRecognizesPreviewCacheMountHint() {
        let vm = ViewStereoViewModel()
        XCTAssertFalse(vm.hasCardMountForOCR)

        // プレビューキャッシュから開いた直後（currentMountContext == nil, cachedMountHint != nil）を模擬
        vm.cachedMountHint = StereoCardMountRenderer.MountAppearanceHint(
            sampledCardRGB: (r: 224, g: 180, b: 142)
        )
        // 元画像 URL がまだ無い状態では OCR 不可
        XCTAssertFalse(vm.hasCardMountForOCR)

        // 元画像 URL が紐づいていればキャッシュ読み込み直後でも OCR 実行可能と判定されること
        vm.leftURL = tempWorkspaceDir.appendingPathComponent("1s28369u.tif")
        XCTAssertTrue(vm.hasCardMountForOCR)
    }

    // MARK: - Track 1: IPTC/EXIF Export Metadata Resolution & Real-File Round-Trip Tests

    func testExportArchivalMetadataResolutionPriorityAndToggle() {
        let manualMeta = VersoArchivalMetadata(
            schemaVersion: 1,
            titleOriginal: "Manual Confirmed Title",
            titleJa: "手動確定タイトル",
            locationOriginal: "Kyoto, Japan",
            countryISO: "JP"
        )
        let aiMeta = VersoArchivalMetadata(
            schemaVersion: 1,
            titleOriginal: "AI Cached Title",
            titleJa: "AI 自動キャッシュタイトル",
            locationOriginal: "Osaka, Japan",
            countryISO: "JP"
        )
        let aiRecord = ArchivalLLMCacheRecord(
            metadata: aiMeta,
            rawSourceHash: "h1",
            strategyRaw: StudioArchivalExtractionResult.StrategyUsed.promptOnlyPrimary.rawValue,
            extractedAt: Date()
        )

        // 1. 最優先: items/ 手動確定 > auto/ AIキャッシュ > nil
        let resolvedManual = StereoExportCoordinator.resolvedArchivalMetadataForExport(
            embedEnabled: true,
            manualOverride: manualMeta,
            cachedRecord: aiRecord
        )
        XCTAssertEqual(resolvedManual?.titleOriginal, "Manual Confirmed Title")

        // 2. 次点: 手動確定なしなら auto/ AIキャッシュを採用
        let resolvedAI = StereoExportCoordinator.resolvedArchivalMetadataForExport(
            embedEnabled: true,
            manualOverride: nil,
            cachedRecord: aiRecord
        )
        XCTAssertEqual(resolvedAI?.titleOriginal, "AI Cached Title")

        // 3. どちらもない場合は nil
        let resolvedNil = StereoExportCoordinator.resolvedArchivalMetadataForExport(
            embedEnabled: true,
            manualOverride: nil,
            cachedRecord: nil
        )
        XCTAssertNil(resolvedNil)

        // 4. トグル OFF (embedEnabled == false) 時は常に nil
        let resolvedDisabled = StereoExportCoordinator.resolvedArchivalMetadataForExport(
            embedEnabled: false,
            manualOverride: manualMeta,
            cachedRecord: aiRecord
        )
        XCTAssertNil(resolvedDisabled)
    }

    func testManualCardCaptionIsPreservedAndNeverOverwrittenByTitleJa() {
        var cardCfg = StereoCardMountConfig()
        cardCfg.bottomCaption = "Manual Archival Caption 1904"
        cardCfg.leftMarginText = "Manual Credit Left"

        let aiMeta = VersoArchivalMetadata(
            schemaVersion: 1,
            titleOriginal: "Kiyomizu Temple, Kyoto, Japan",
            titleJa: "2B誤訳ドラフトタイトル",
            captionSummaryJa: "要約文。",
            locationOriginal: "Kyoto, Japan",
            countryISO: "jp",
            dateRange: .init(startYear: 1904, endYear: nil, circa: false, basis: "copyright"),
            publisher: .init(name: "Underwood & Underwood", offices: [], patentOrCopyright: nil),
            subjects: ["京都", " ", "!", "Kyoto", "kyoto", "清水寺"]
        )

        let baseProps: [CFString: Any] = [
            kCGImagePropertyIPTCDictionary: [
                kCGImagePropertyIPTCKeywords: ["ExistingTag", "Kyoto"]
            ]
        ]
        let props = StereoImageIO.buildImageMetadataProperties(
            baseProps: baseProps,
            cardConfig: cardCfg,
            archivalMetadata: aiMeta
        )

        let iptc = props[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        // 手動キャプションが titleJa 等で上書きされず完全保護されること
        XCTAssertEqual(iptc?[kCGImagePropertyIPTCCaptionAbstract] as? String, "Manual Archival Caption 1904")
        // ObjectName は原文 titleOriginal が入り、titleJa で上書きされないこと
        XCTAssertEqual(iptc?[kCGImagePropertyIPTCObjectName] as? String, "Kiyomizu Temple, Kyoto, Japan")
        // 手動クレジットが優先されること
        XCTAssertEqual(iptc?[kCGImagePropertyIPTCCredit] as? String, "Manual Credit Left")
        // CountryISO は大文字 2 文字へ正規化されること
        XCTAssertEqual(iptc?[kCGImagePropertyIPTCCountryPrimaryLocationCode] as? String, "JP")
        // 既存キーワード＋subjects がノイズ除外＆大文字小文字重複排除でマージされること
        XCTAssertEqual(iptc?[kCGImagePropertyIPTCKeywords] as? [String], ["ExistingTag", "Kyoto", "京都", "清水寺"])
        // 確定年は YYYY0101 で記録されること
        XCTAssertEqual(iptc?[kCGImagePropertyIPTCDateCreated] as? String, "19040101")
    }

    func testBatchArchivalMetadataResolutionIsIsolatedPerItem() {
        let metaA = VersoArchivalMetadata(schemaVersion: 1, titleOriginal: "Card A Confirmed", countryISO: "US")
        let metaB = VersoArchivalMetadata(schemaVersion: 1, titleOriginal: "Card B Cached", countryISO: "JP")

        let settingsA = makeSampleFolderItemSettings(caption: "A", override: metaA)
        let folderSettings: [String: FolderItemSettings] = ["card_A.tif": settingsA]
        let archivalLLM: [String: ArchivalLLMCacheRecord] = [
            "card_A.tif": ArchivalLLMCacheRecord(
                metadata: VersoArchivalMetadata(schemaVersion: 1, titleOriginal: "Card A Old AI"),
                rawSourceHash: "ha",
                strategyRaw: StudioArchivalExtractionResult.StrategyUsed.promptOnlyPrimary.rawValue,
                extractedAt: Date()
            ),
            "card_B.tif": ArchivalLLMCacheRecord(
                metadata: metaB,
                rawSourceHash: "hb",
                strategyRaw: StudioArchivalExtractionResult.StrategyUsed.promptOnlyPrimary.rawValue,
                extractedAt: Date()
            )
        ]

        let resolvedA = StereoExportCoordinator.resolvedArchivalMetadataForExport(
            relKey: "card_A.tif",
            embedEnabled: true,
            folderSettings: folderSettings,
            archivalLLM: archivalLLM
        )
        let resolvedB = StereoExportCoordinator.resolvedArchivalMetadataForExport(
            relKey: "card_B.tif",
            embedEnabled: true,
            folderSettings: folderSettings,
            archivalLLM: archivalLLM
        )
        let resolvedC = StereoExportCoordinator.resolvedArchivalMetadataForExport(
            relKey: "card_C.tif",
            embedEnabled: true,
            folderSettings: folderSettings,
            archivalLLM: archivalLLM
        )

        XCTAssertEqual(resolvedA?.titleOriginal, "Card A Confirmed")
        XCTAssertEqual(resolvedB?.titleOriginal, "Card B Cached")
        XCTAssertNil(resolvedC)
    }

    func testRealFileRoundTripExportForJPEGAndPNGAndMPOAndCircaGuard() throws {
        let w = 32, h = 24
        var rgbL = [UInt8](repeating: 0, count: w * h * 3)
        var rgbR = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            rgbL[i * 3] = 180; rgbL[i * 3 + 1] = 140; rgbL[i * 3 + 2] = 110
            rgbR[i * 3] = 175; rgbR[i * 3 + 1] = 138; rgbR[i * 3 + 2] = 108
        }

        let exactYearMeta = VersoArchivalMetadata(
            schemaVersion: 1,
            titleOriginal: "Kiyomizu Temple, Kyoto, Japan",
            titleJa: "京都・清水寺",
            captionSummaryJa: "1904年の清水寺の風景。",
            locationOriginal: "Kyoto, Japan",
            countryISO: "JP",
            dateRange: .init(startYear: 1904, endYear: nil, circa: false, basis: "Copyright 1904"),
            publisher: .init(name: "Underwood & Underwood", offices: ["New York"], patentOrCopyright: nil),
            subjects: ["京都", "清水寺"]
        )

        let circaYearMeta = VersoArchivalMetadata(
            schemaVersion: 1,
            titleOriginal: "Galveston Flood, Commissary Dept.",
            titleJa: "ガルベストン洪水",
            captionSummaryJa: "1900年頃の災害記録。",
            locationOriginal: "Galveston, Texas",
            countryISO: "US",
            dateRange: .init(startYear: 1900, endYear: nil, circa: true, basis: "estimated"),
            publisher: .init(name: "Universal Photo Art Co.", offices: [], patentOrCopyright: nil),
            subjects: ["Galveston", "Flood"]
        )

        // 1. JPEG (確定年あり): 全 IPTC フィールドと DateCreated (19040101) が読み戻せること
        let jpgExactURL = tempWorkspaceDir.appendingPathComponent("roundtrip_exact.jpg")
        XCTAssertTrue(StereoExportCoordinator.renderAndSaveSingleFile(
            left: rgbL, right: rgbR, width: w, height: h,
            style: .off, layout: .sbs, imageFormat: .jpeg, isSwapped: false,
            cardConfig: StereoCardMountConfig(),
            archivalMetadata: exactYearMeta,
            to: jpgExactURL
        ))
        let jpgSrc = try XCTUnwrap(CGImageSourceCreateWithURL(jpgExactURL as CFURL, nil))
        let jpgProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(jpgSrc, 0, nil) as? [CFString: Any])
        let jpgIPTC = try XCTUnwrap(jpgProps[kCGImagePropertyIPTCDictionary] as? [CFString: Any])
        XCTAssertEqual(jpgIPTC[kCGImagePropertyIPTCObjectName] as? String, "Kiyomizu Temple, Kyoto, Japan")
        XCTAssertEqual(jpgIPTC[kCGImagePropertyIPTCCredit] as? String, "Underwood & Underwood")
        XCTAssertEqual(jpgIPTC[kCGImagePropertyIPTCSubLocation] as? String, "Kyoto, Japan")
        XCTAssertEqual(jpgIPTC[kCGImagePropertyIPTCCountryPrimaryLocationCode] as? String, "JP")
        XCTAssertEqual(jpgIPTC[kCGImagePropertyIPTCKeywords] as? [String], ["京都", "清水寺"])
        XCTAssertEqual(jpgIPTC[kCGImagePropertyIPTCDateCreated] as? String, "19040101")
        XCTAssertTrue((jpgIPTC[kCGImagePropertyIPTCCaptionAbstract] as? String)?.contains("Kiyomizu Temple, Kyoto, Japan") == true)

        // 2. JPEG (circa == true): DateCreated は記録されず、CaptionAbstract に "c. 1900" が入ること
        let jpgCircaURL = tempWorkspaceDir.appendingPathComponent("roundtrip_circa.jpg")
        XCTAssertTrue(StereoExportCoordinator.renderAndSaveSingleFile(
            left: rgbL, right: rgbR, width: w, height: h,
            style: .off, layout: .twoD, imageFormat: .jpeg, isSwapped: false,
            cardConfig: StereoCardMountConfig(),
            archivalMetadata: circaYearMeta,
            to: jpgCircaURL
        ))
        let circaSrc = try XCTUnwrap(CGImageSourceCreateWithURL(jpgCircaURL as CFURL, nil))
        let circaProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(circaSrc, 0, nil) as? [CFString: Any])
        let circaIPTC = try XCTUnwrap(circaProps[kCGImagePropertyIPTCDictionary] as? [CFString: Any])
        XCTAssertNil(circaIPTC[kCGImagePropertyIPTCDateCreated])
        XCTAssertEqual(circaIPTC[kCGImagePropertyIPTCObjectName] as? String, "Galveston Flood, Commissary Dept.")
        XCTAssertTrue((circaIPTC[kCGImagePropertyIPTCCaptionAbstract] as? String)?.contains("c. 1900") == true)

        // 3. MPO (2フレーム): 代表左フレーム (index 0) に IPTC が保持され、2フレーム構造が壊れないこと
        let mpoURL = tempWorkspaceDir.appendingPathComponent("roundtrip.mpo")
        XCTAssertTrue(StereoExportCoordinator.renderAndSaveSingleFile(
            left: rgbL, right: rgbR, width: w, height: h,
            style: .off, layout: .mpo, imageFormat: .jpeg, isSwapped: false,
            cardConfig: StereoCardMountConfig(),
            archivalMetadata: exactYearMeta,
            to: mpoURL
        ))
        let mpoSrc = try XCTUnwrap(CGImageSourceCreateWithURL(mpoURL as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(mpoSrc), 2)
        let mpoProps0 = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(mpoSrc, 0, nil) as? [CFString: Any])
        let mpoIPTC0 = try XCTUnwrap(mpoProps0[kCGImagePropertyIPTCDictionary] as? [CFString: Any])
        XCTAssertEqual(mpoIPTC0[kCGImagePropertyIPTCObjectName] as? String, "Kiyomizu Temple, Kyoto, Japan")
        XCTAssertEqual(mpoIPTC0[kCGImagePropertyIPTCCredit] as? String, "Underwood & Underwood")
        XCTAssertEqual(mpoIPTC0[kCGImagePropertyIPTCSubLocation] as? String, "Kyoto, Japan")
        XCTAssertEqual(mpoIPTC0[kCGImagePropertyIPTCCountryPrimaryLocationCode] as? String, "JP")
        XCTAssertEqual(mpoIPTC0[kCGImagePropertyIPTCKeywords] as? [String], ["京都", "清水寺"])
        XCTAssertEqual(mpoIPTC0[kCGImagePropertyIPTCDateCreated] as? String, "19040101")

        // 4. Separate L/R JPEG: 左右どちらのファイルにも IPTC が保持されること
        let sepL = tempWorkspaceDir.appendingPathComponent("sep_L.jpg")
        let sepR = tempWorkspaceDir.appendingPathComponent("sep_R.jpg")
        XCTAssertTrue(StereoExportCoordinator.renderAndSaveSeparateLR(
            left: rgbL, right: rgbR, width: w, height: h,
            style: .off, imageFormat: .jpeg,
            cardConfig: StereoCardMountConfig(),
            archivalMetadata: exactYearMeta,
            outL: sepL, outR: sepR
        ))
        for sepURL in [sepL, sepR] {
            let s = try XCTUnwrap(CGImageSourceCreateWithURL(sepURL as CFURL, nil))
            let p = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any])
            let iptc = try XCTUnwrap(p[kCGImagePropertyIPTCDictionary] as? [CFString: Any])
            XCTAssertEqual(iptc[kCGImagePropertyIPTCObjectName] as? String, "Kiyomizu Temple, Kyoto, Japan")
            XCTAssertEqual(iptc[kCGImagePropertyIPTCCredit] as? String, "Underwood & Underwood")
        }

        // 5. PNG 実ファイル書き戻し: macOS ImageIO では IPTC 主要キーと EXIF UserComment / DateTimeOriginal が保持される
        // （一方、TIFF 辞書と IPTC DateCreated キー単体は PNG フォーマット制約により ImageIO が EXIF/PNG チャンク側へ変換・省略する）
        let pngURL = tempWorkspaceDir.appendingPathComponent("roundtrip.png")
        XCTAssertTrue(StereoExportCoordinator.renderAndSaveSingleFile(
            left: rgbL, right: rgbR, width: w, height: h,
            style: .off, layout: .sbs, imageFormat: .png, isSwapped: false,
            cardConfig: StereoCardMountConfig(),
            archivalMetadata: exactYearMeta,
            to: pngURL
        ))
        let pngSrc = try XCTUnwrap(CGImageSourceCreateWithURL(pngURL as CFURL, nil))
        let pngProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(pngSrc, 0, nil) as? [CFString: Any])
        let pngIPTC = try XCTUnwrap(pngProps[kCGImagePropertyIPTCDictionary] as? [CFString: Any])
        let pngEXIF = try XCTUnwrap(pngProps[kCGImagePropertyExifDictionary] as? [CFString: Any])
        XCTAssertEqual(pngIPTC[kCGImagePropertyIPTCObjectName] as? String, "Kiyomizu Temple, Kyoto, Japan")
        XCTAssertEqual(pngIPTC[kCGImagePropertyIPTCCredit] as? String, "Underwood & Underwood")
        XCTAssertEqual(pngIPTC[kCGImagePropertyIPTCSubLocation] as? String, "Kyoto, Japan")
        XCTAssertEqual(pngIPTC[kCGImagePropertyIPTCCountryPrimaryLocationCode] as? String, "JP")
        XCTAssertEqual(pngIPTC[kCGImagePropertyIPTCKeywords] as? [String], ["京都", "清水寺"])
        XCTAssertTrue((pngIPTC[kCGImagePropertyIPTCCaptionAbstract] as? String)?.contains("Kiyomizu Temple, Kyoto, Japan") == true)
        XCTAssertTrue((pngEXIF[kCGImagePropertyExifUserComment] as? String)?.contains("Underwood & Underwood") == true)
        // PNG では ImageIO が IPTC DateCreated を EXIF DateTimeOriginal へブリッジ保持する
        XCTAssertTrue((pngEXIF[kCGImagePropertyExifDateTimeOriginal] as? String)?.hasPrefix("1904:01:01") == true)
    }

    // MARK: - Phase B (Step 1): Verso Persistence, ItemHash Invariance & Stale Detection

    func testVersoPairingPreservesItemHashAndBackwardCompatibleDecoding() throws {
        let relKey = "562320ec-5181-41a3-bf90-6961cd666df1_3000.tif"
        let hashBefore = ViewStereoLibraryManager.shared.itemHash(for: relKey)

        // 旧 JSON（versoRelativePath / versoPairingDisabled / versoRotationOverride を一切含まない v0.5.3 形式）
        let legacyJSON = """
        {
          "updatedAt": "2026-12-27T00:00:00Z",
          "stereoCardModeRaw": "Auto",
          "useCoreMLCardSegmentation": true,
          "frameStyleRaw": "Window",
          "autoAlignOnLoad": true,
          "autoColorModeRaw": "Off",
          "keepOriginalAspectRatio": true,
          "usePersonMotionMask": false,
          "useAttentionSaliency": false,
          "removeUnilateralNoise": false,
          "isSwapped": false,
          "windowShiftX": 0.0,
          "cardMountPresetRaw": "Keystone Gray (1900s)",
          "cardSizeSpecRaw": "Cabinet (7x4.5 in)",
          "cardPrintCutStyleRaw": "Arch Top",
          "cardCenterGapStyleRaw": "Auto",
          "cardTextModeRaw": "Letterpress (Auto OCR)",
          "cardBottomCaption": "Doll Factory, Sonneberg",
          "cardTopCenterText": "",
          "cardLeftMarginText": "",
          "cardRightMarginText": "",
          "cardUseFilenameAsCaption": false,
          "isRestorationEnabled": false,
          "restorationPrintToneRaw": "auto",
          "restorationAutoLevel": 0.0,
          "restorationLocalContrast": 0.0,
          "restorationDeblurStrength": 0.0,
          "restorationTextureProtection": 0.5,
          "restorationColorizationModeRaw": "off",
          "restorationColorStrength": 0.0,
          "restorationPaperWarmth": 0.0,
          "virtualDepthBasePercent": 2.0,
          "depthGamma": 1.0,
          "exportLayoutRaw": "sbs",
          "exportImageFormatRaw": "jpeg"
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var settings = try decoder.decode(FolderItemSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(settings.versoRelativePath)
        XCTAssertNil(settings.versoPairingDisabled)
        XCTAssertNil(settings.versoRotationOverride)

        // 裏面手動紐付け・回転上書きを付与しても isSameValues が差分を検知し、itemHash は不変であること
        let originalCopy = settings
        settings.versoRelativePath = "562320ec-5181-41a3-bf90-6961cd666df1_3000_verso.jpg"
        settings.versoRotationOverride = 180
        XCTAssertFalse(settings.isSameValues(as: originalCopy))

        let hashAfter = ViewStereoLibraryManager.shared.itemHash(for: relKey)
        XCTAssertEqual(hashBefore, hashAfter)
    }

    func testVersoOCRCacheRoundTripAndStaleDetectionWithoutOverwritingManualOverride() throws {
        let relKey = "05e18e4b_3000.jpg"
        let frontFile = tempWorkspaceDir.appendingPathComponent(relKey)
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: frontFile)

        // 1. auto/<itemHash>.json へ VersoOCRCacheRecord を保存・読込ラウンドトリップ
        let versoRecord = VersoOCRCacheRecord(
            extractedText: "You are looking north from a point almost three hundred feet above the Tennessee River.",
            detectedRotationDeg: 90,
            appliedRotationDeg: 90,
            isLikelyCatalogList: false,
            versoFingerprint: "05e18e4b_3000_back.jpg|1265072|1735300000",
            extractedAt: Date(timeIntervalSince1970: 1_735_300_100)
        )
        try WorkspaceFolderSettingsStore.saveVersoOCRCache(
            relKey: relKey,
            record: versoRecord,
            in: tempWorkspaceDir
        )
        let loaded = try XCTUnwrap(WorkspaceFolderSettingsStore.load(from: tempWorkspaceDir))
        XCTAssertEqual(loaded.versoOCRByKey?[relKey], versoRecord)

        // 2. 表面のみの AI キャッシュがある場合、versoBody 追加で rawSourceHash が変動し Stale 検知されること
        let frontOnlyInput = ArchivalOCRInput(frontCaption: "Confederate Signal Station, Lookout Mt.")
        let withVersoInput = ArchivalOCRInput(
            frontCaption: "Confederate Signal Station, Lookout Mt.",
            versoBody: versoRecord.extractedText
        )
        XCTAssertNotEqual(frontOnlyInput.rawSourceHash(), withVersoInput.rawSourceHash())

        // 3. 手動確定済みの archivalMetadataOverride は、auto/<itemHash>.json 更新後も絶対上書きされないこと
        let manualMeta = VersoArchivalMetadata(
            schemaVersion: 1,
            titleOriginal: "User Confirmed Title",
            titleJa: "ユーザー確定タイトル"
        )
        let manualSettings = FolderItemSettings(
            updatedAt: Date(),
            stereoCardModeRaw: "Auto",
            useCoreMLCardSegmentation: true,
            frameStyleRaw: "Window",
            autoAlignOnLoad: true,
            autoColorModeRaw: "Off",
            keepOriginalAspectRatio: true,
            usePersonMotionMask: false,
            useAttentionSaliency: false,
            removeUnilateralNoise: false,
            isSwapped: false,
            windowShiftX: 0.0,
            maskGuideOverride: nil,
            cardMountPresetRaw: "Keystone Gray (1900s)",
            cardSizeSpecRaw: "Cabinet (7x4.5 in)",
            cardPrintCutStyleRaw: "Arch Top",
            cardCenterGapStyleRaw: "Auto",
            cardTextModeRaw: "Letterpress (Auto OCR)",
            cardBottomCaption: "",
            cardTopCenterText: "",
            cardLeftMarginText: "",
            cardRightMarginText: "",
            cardUseFilenameAsCaption: false,
            isRestorationEnabled: false,
            restorationPrintToneRaw: "auto",
            restorationAutoLevel: 0.0,
            restorationLocalContrast: 0.0,
            restorationDeblurStrength: 0.0,
            restorationTextureProtection: 0.5,
            restorationColorizationModeRaw: "off",
            restorationColorStrength: 0.0,
            restorationPaperWarmth: 0.0,
            virtualDepthBasePercent: 2.0,
            depthGamma: 1.0,
            exportLayoutRaw: "sbs",
            exportImageFormatRaw: "jpeg",
            archivalMetadataOverride: manualMeta
        )
        try WorkspaceFolderSettingsStore.saveItem(
            relKey: relKey,
            settings: manualSettings,
            initialVerification: nil,
            in: tempWorkspaceDir
        )
        // 裏面 OCR キャッシュ再保存後も manualOverride が無傷で保持されること
        var updatedVerso = versoRecord
        updatedVerso.extractedText += " Updated."
        try WorkspaceFolderSettingsStore.saveVersoOCRCache(
            relKey: relKey,
            record: updatedVerso,
            in: tempWorkspaceDir
        )
        let reloaded = try XCTUnwrap(WorkspaceFolderSettingsStore.load(from: tempWorkspaceDir))
        XCTAssertEqual(reloaded.items[relKey]?.archivalMetadataOverride?.titleOriginal, "User Confirmed Title")
        XCTAssertEqual(reloaded.versoOCRByKey?[relKey]?.extractedText, updatedVerso.extractedText)
        _ = manualSettings.updatedAt
    }

    // MARK: - Bottom Digest & Classic 3-Side Letterpress (Top-Center Removal) Tests

    func testCardDigestDefaultLaunchLanguage() {
        XCTAssertEqual(
            CardDigestLanguage.defaultForLaunchLanguage(preferredLocalizations: ["ja"], preferredLanguages: ["en-US"]),
            .originalAndJapanese
        )
        XCTAssertEqual(
            CardDigestLanguage.defaultForLaunchLanguage(preferredLocalizations: ["ja-JP"], preferredLanguages: ["en-US"]),
            .originalAndJapanese
        )
        XCTAssertEqual(
            CardDigestLanguage.defaultForLaunchLanguage(preferredLocalizations: ["en"], preferredLanguages: ["ja-JP"]),
            .originalOnly
        )
        XCTAssertEqual(
            CardDigestLanguage.defaultForLaunchLanguage(preferredLocalizations: ["fr"], preferredLanguages: ["fr-FR"]),
            .originalOnly
        )
        // preferredLocalizations が空のときは Locale.preferredLanguages へフォールバック
        XCTAssertEqual(
            CardDigestLanguage.defaultForLaunchLanguage(preferredLocalizations: [], preferredLanguages: ["ja-JP"]),
            .originalAndJapanese
        )
        XCTAssertEqual(
            CardDigestLanguage.defaultForLaunchLanguage(preferredLocalizations: [], preferredLanguages: ["de-DE"]),
            .originalOnly
        )
    }

    func testCardDigestResolverPriorityAndLanguages() {
        let overrideMeta = VersoArchivalMetadata(
            schemaVersion: 1,
            seriesName: "Watkins' New Series",
            titleOriginal: "At the Mechanics' Institute. 378",
            titleJa: "機械工学研究所 378",
            locationOriginal: "San Francisco",
            dateRange: .init(startYear: 1870, endYear: 1879, circa: true, basis: "mount"),
            publisher: .init(name: "C. E. Watkins", offices: [], patentOrCopyright: nil)
        )
        let aiMetaNoJa = VersoArchivalMetadata(
            schemaVersion: 1,
            seriesName: "Pacific Coast Views",
            titleOriginal: "Yosemite Valley from Inspiration Point",
            titleJa: nil,
            locationOriginal: "California",
            dateRange: .init(startYear: 1868, endYear: nil, circa: true, basis: "mount"),
            publisher: .init(name: "Houseworth", offices: [], patentOrCopyright: nil)
        )
        let aiRecord = ArchivalLLMCacheRecord(
            metadata: aiMetaNoJa,
            rawSourceHash: "h_digest",
            strategyRaw: StudioArchivalExtractionResult.StrategyUsed.promptOnlyPrimary.rawValue,
            extractedAt: Date()
        )

        // 1. 手動編集が最優先（片方のみ手動編集時はもう片方を自動解決）
        let manualBoth = StereoCardDigestResolver.resolve(
            language: .originalAndJapanese,
            manualPrimary: "Custom Primary Line",
            manualSecondary: "Custom Secondary Line",
            archivalMetadataOverride: overrideMeta,
            archivalLLMCache: aiRecord,
            frontBottomCaption: "OCR Bottom",
            frontLeftMargin: "OCR Left",
            useFilenameAsCaption: true,
            sourceFilename: "sample.tif"
        )
        XCTAssertEqual(manualBoth.primaryLine, "Custom Primary Line")
        XCTAssertEqual(manualBoth.secondaryLine, "Custom Secondary Line")

        // 2. 確定済み手動メタデータ（archivalMetadataOverride） > AIキャッシュ
        let bothLang = StereoCardDigestResolver.resolve(
            language: .originalAndJapanese,
            manualPrimary: "",
            manualSecondary: "",
            archivalMetadataOverride: overrideMeta,
            archivalLLMCache: aiRecord,
            frontBottomCaption: "OCR Bottom",
            frontLeftMargin: "OCR Left",
            useFilenameAsCaption: false,
            sourceFilename: "sample.tif"
        )
        XCTAssertEqual(bothLang.primaryLine, "At the Mechanics' Institute. 378")
        XCTAssertTrue(bothLang.secondaryLine.contains("機械工学研究所 378"))
        XCTAssertTrue(bothLang.secondaryLine.contains("C. E. Watkins"))
        XCTAssertTrue(bothLang.secondaryLine.contains("San Francisco"))

        let origOnly = StereoCardDigestResolver.resolve(
            language: .originalOnly,
            manualPrimary: nil,
            manualSecondary: nil,
            archivalMetadataOverride: overrideMeta,
            archivalLLMCache: aiRecord,
            frontBottomCaption: "",
            frontLeftMargin: "",
            useFilenameAsCaption: false,
            sourceFilename: ""
        )
        XCTAssertEqual(origOnly.primaryLine, "At the Mechanics' Institute. 378")
        XCTAssertFalse(origOnly.secondaryLine.contains("機械工学研究所"))
        XCTAssertTrue(origOnly.secondaryLine.contains("Watkins' New Series"))

        let jaOnly = StereoCardDigestResolver.resolve(
            language: .japaneseOnly,
            manualPrimary: nil,
            manualSecondary: nil,
            archivalMetadataOverride: overrideMeta,
            archivalLLMCache: aiRecord,
            frontBottomCaption: "",
            frontLeftMargin: "",
            useFilenameAsCaption: false,
            sourceFilename: ""
        )
        XCTAssertEqual(jaOnly.primaryLine, "機械工学研究所 378")
        XCTAssertTrue(jaOnly.secondaryLine.contains("C. E. Watkins"))

        // 3. AI キャッシュ採用 ＆ titleJa 未生成時のクリーンなフォールバック
        let noJaBoth = StereoCardDigestResolver.resolve(
            language: .originalAndJapanese,
            manualPrimary: nil,
            manualSecondary: nil,
            archivalMetadataOverride: nil,
            archivalLLMCache: aiRecord,
            frontBottomCaption: "OCR Bottom",
            frontLeftMargin: "OCR Left",
            useFilenameAsCaption: false,
            sourceFilename: ""
        )
        XCTAssertEqual(noJaBoth.primaryLine, "Yosemite Valley from Inspiration Point")
        XCTAssertTrue(noJaBoth.secondaryLine.contains("Houseworth"))
        XCTAssertFalse(noJaBoth.secondaryLine.hasPrefix(" ·"))

        let noJaJapaneseMode = StereoCardDigestResolver.resolve(
            language: .japaneseOnly,
            manualPrimary: nil,
            manualSecondary: nil,
            archivalMetadataOverride: nil,
            archivalLLMCache: aiRecord,
            frontBottomCaption: "",
            frontLeftMargin: "",
            useFilenameAsCaption: false,
            sourceFilename: ""
        )
        // titleJa 未生成時は原文へクリーンにフォールバック
        XCTAssertEqual(noJaJapaneseMode.primaryLine, "Yosemite Valley from Inspiration Point")

        // 4. 表面 OCR フォールバック（左マージン先頭短フレーズのみ、右マージン長文は含めない）
        let ocrFallback = StereoCardDigestResolver.resolve(
            language: .originalAndJapanese,
            manualPrimary: nil,
            manualSecondary: nil,
            archivalMetadataOverride: nil,
            archivalLLMCache: nil,
            frontBottomCaption: "5441 Galveston Flood, Sept., 1900.",
            frontLeftMargin: "Keystone View Company / Manufacturers MADE IN U.S.A. Publishers",
            useFilenameAsCaption: true,
            sourceFilename: "galveston_1900.tif"
        )
        XCTAssertEqual(ocrFallback.primaryLine, "5441 Galveston Flood, Sept., 1900.")
        XCTAssertEqual(ocrFallback.secondaryLine, "Keystone View Company")

        // 5. ファイル名フォールバック（ON のときのみ）
        let fileFallbackOn = StereoCardDigestResolver.resolve(
            language: .originalOnly,
            manualPrimary: nil,
            manualSecondary: nil,
            archivalMetadataOverride: nil,
            archivalLLMCache: nil,
            frontBottomCaption: "",
            frontLeftMargin: "",
            useFilenameAsCaption: true,
            sourceFilename: "card_1875_archive.tif"
        )
        XCTAssertEqual(fileFallbackOn.primaryLine, "card_1875_archive")
        XCTAssertEqual(fileFallbackOn.secondaryLine, "")

        let fileFallbackOff = StereoCardDigestResolver.resolve(
            language: .originalOnly,
            manualPrimary: nil,
            manualSecondary: nil,
            archivalMetadataOverride: nil,
            archivalLLMCache: nil,
            frontBottomCaption: "",
            frontLeftMargin: "",
            useFilenameAsCaption: false,
            sourceFilename: "card_1875_archive.tif"
        )
        XCTAssertTrue(fileFallbackOff.isEmpty)
    }

    func testBottomDigestNarrowMarginNoPrintOverlapAndNoTopCenterText() {
        // 印画紙（鮮やかな均一青）を Standard (7 x 3.5 in) + uniformSlotFill = true (Aspect Fill 狭余白) で合成
        let pw = 400
        let ph = 420
        var printL = [UInt8](repeating: 0, count: pw * ph * 3)
        var printR = [UInt8](repeating: 0, count: pw * ph * 3)
        for i in 0..<(pw * ph) {
            printL[i * 3] = 40; printL[i * 3 + 1] = 120; printL[i * 3 + 2] = 210
            printR[i * 3] = 40; printR[i * 3 + 1] = 120; printR[i * 3 + 2] = 210
        }

        var noneCfg = StereoCardMountConfig()
        noneCfg.preset = .victorianGreen
        noneCfg.sizeSpec = .standard
        noneCfg.printCutStyle = .archTop
        noneCfg.uniformSlotFill = true
        noneCfg.textMode = .none

        var digestCfg = noneCfg
        digestCfg.textMode = .bottomDigest
        digestCfg.digestLanguage = .originalAndJapanese
        digestCfg.digestPrimaryText = "At the Mechanics' Institute. 378 — Extended Title For Narrow Margin Fit Test"
        digestCfg.digestSecondaryText = "機械工学研究所 378 · C. E. Watkins · San Francisco, California, c. 1870s"

        var classicCfg = noneCfg
        classicCfg.textMode = .classicLetterpress
        classicCfg.bottomCaption = "At the Mechanics' Institute. 378"
        classicCfg.leftMarginText = "Watkins' New Series"
        classicCfg.rightMarginText = "427 Montgomery Street, San Francisco — Very Long Publisher Imprint That Must Fit Cleanly Inside Margin"

        let baseRes = StereoCardMountRenderer.renderCardRGBA(
            leftRGB: printL, rightRGB: printR, printWidth: pw, printHeight: ph,
            config: noneCfg, mountContext: nil, transparentOuterCorners: false
        )
        let digestRes = StereoCardMountRenderer.renderCardRGBA(
            leftRGB: printL, rightRGB: printR, printWidth: pw, printHeight: ph,
            config: digestCfg, mountContext: nil, transparentOuterCorners: false
        )
        let classicRes = StereoCardMountRenderer.renderCardRGBA(
            leftRGB: printL, rightRGB: printR, printWidth: pw, printHeight: ph,
            config: classicCfg, mountContext: nil, transparentOuterCorners: false
        )

        XCTAssertEqual(baseRes.width, digestRes.width)
        XCTAssertEqual(baseRes.height, digestRes.height)
        XCTAssertEqual(digestRes.width, classicRes.width)
        XCTAssertEqual(digestRes.height, classicRes.height)
        let w = digestRes.width
        let h = digestRes.height

        // 1. 印画紙（鮮やかな青：R<80, G>90, B>170）の画素数が `.none` と `.bottomDigest` で完全一致すること
        // （hasText=true で印画紙は上寄せされるが、印画紙自体の 1 ピクセルも文字で上書きされないこと）
        func countBluePrintPixels(_ res: (rgba: [UInt8], width: Int, height: Int)) -> Int {
            var count = 0
            for i in 0..<(res.width * res.height) {
                let idx = i * 4
                if res.rgba[idx] < 80 && res.rgba[idx + 1] > 90 && res.rgba[idx + 2] > 170 {
                    count += 1
                }
            }
            return count
        }
        let blueBase = countBluePrintPixels(baseRes)
        let blueDigest = countBluePrintPixels(digestRes)
        let blueClassic = countBluePrintPixels(classicRes)
        XCTAssertGreaterThan(blueBase, 100_000)
        // hasText=true で印画紙は上寄せされる（整数丸めで slotH が最大 1px 変動し得るが、文字侵入による減少は 0）
        XCTAssertGreaterThanOrEqual(blueDigest, blueBase, "下部ダイジェストが印画紙領域へ侵入しています")
        XCTAssertEqual(blueDigest, blueClassic, "下部ダイジェストとクラシック 3 面活版で印画紙領域が一致していません")

        // 印画紙の青領域の最下端 Y を実測し、その上側（印画紙帯）に下部ダイジェストの暗インク（luma < 60）が 0 画素であることを検証
        var maxBlueY = 0
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                if digestRes.rgba[idx] < 80 && digestRes.rgba[idx + 1] > 90 && digestRes.rgba[idx + 2] > 170 {
                    if y > maxBlueY { maxBlueY = y }
                }
            }
        }
        var inkInsidePrintBand = 0
        for y in 0...maxBlueY {
            for x in Int(Double(w) * 0.08)..<Int(Double(w) * 0.92) {
                let idx = (y * w + x) * 4
                let luma = 0.299 * Double(digestRes.rgba[idx]) + 0.587 * Double(digestRes.rgba[idx + 1]) + 0.114 * Double(digestRes.rgba[idx + 2])
                if luma < 60.0 {
                    inkInsidePrintBand += 1
                }
            }
        }
        XCTAssertEqual(inkInsidePrintBand, 0, "下部ダイジェストのインクが印画紙領域内（y <= \(maxBlueY)）へ侵入しています")

        // 2. 下部余白帯（y >= h * 0.88）に暗い活版インク画素（luma < 60）が描画されていること
        var lowerInkPixels = 0
        for y in Int(Double(h) * 0.88)..<h {
            for x in Int(Double(w) * 0.08)..<Int(Double(w) * 0.92) {
                let idx = (y * w + x) * 4
                let luma = 0.299 * Double(digestRes.rgba[idx]) + 0.587 * Double(digestRes.rgba[idx + 1]) + 0.114 * Double(digestRes.rgba[idx + 2])
                if luma < 60.0 {
                    lowerInkPixels += 1
                }
            }
        }
        XCTAssertGreaterThan(lowerInkPixels, 20, "下部余白帯にダイジェスト文字が描画されていません")

        // 3. 中央上アーチ谷間領域（x: 42%〜58%, y: 0%〜22%）に暗い活版インクが 1 ピクセルも描画されないこと
        var digestTopInk = 0
        var classicTopInk = 0
        for y in 0..<Int(Double(h) * 0.22) {
            for x in Int(Double(w) * 0.42)..<Int(Double(w) * 0.58) {
                let idx = (y * w + x) * 4
                let dl = 0.299 * Double(digestRes.rgba[idx]) + 0.587 * Double(digestRes.rgba[idx + 1]) + 0.114 * Double(digestRes.rgba[idx + 2])
                let cl = 0.299 * Double(classicRes.rgba[idx]) + 0.587 * Double(classicRes.rgba[idx + 1]) + 0.114 * Double(classicRes.rgba[idx + 2])
                if dl < 60.0 { digestTopInk += 1 }
                if cl < 60.0 { classicTopInk += 1 }
            }
        }
        XCTAssertEqual(digestTopInk, 0, "下部ダイジェストで中央上番号領域にテキストが描画されています")
        XCTAssertEqual(classicTopInk, 0, "クラシック 3 面活版で廃止された中央上番号領域にテキストが描画されています")
    }

    func testLegacyCardTextModeAndTopCenterBackwardCompatibilityDecode() throws {
        // 旧 JSON（cardTextModeRaw 旧値・cardTopCenterText あり・新規 cardDigest* キー未定義）の透過デコード確認
        let legacyJSON = """
        {
          "updatedAt": 0,
          "stereoCardModeRaw": "Auto Crop",
          "useCoreMLCardSegmentation": true,
          "frameStyleRaw": "Off",
          "autoAlignOnLoad": true,
          "autoColorModeRaw": "Off",
          "keepOriginalAspectRatio": true,
          "usePersonMotionMask": true,
          "useAttentionSaliency": true,
          "removeUnilateralNoise": true,
          "isSwapped": false,
          "windowShiftX": 0,
          "cardMountPresetRaw": "Auto (Sample Original Card)",
          "cardSizeSpecRaw": "Standard (7 x 3.5 in)",
          "cardPrintCutStyleRaw": "Auto (Match Era)",
          "cardCenterGapStyleRaw": "Auto",
          "cardTextModeRaw": "Letterpress (Auto OCR)",
          "cardBottomCaption": "Legacy Caption",
          "cardTopCenterText": "594",
          "cardLeftMarginText": "Keystone",
          "cardRightMarginText": "Meadville",
          "cardUseFilenameAsCaption": false,
          "isRestorationEnabled": false,
          "restorationPrintToneRaw": "Original",
          "restorationAutoLevel": 0,
          "restorationLocalContrast": 0,
          "restorationDeblurStrength": 0,
          "restorationTextureProtection": 0.7,
          "restorationColorizationModeRaw": "Off",
          "restorationColorStrength": 50,
          "restorationPaperWarmth": 30,
          "virtualDepthBasePercent": 2.5,
          "depthGamma": 1.0,
          "exportLayoutRaw": "SBS",
          "exportImageFormatRaw": "JPEG"
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(FolderItemSettings.self, from: legacyJSON)
        XCTAssertEqual(decoded.cardTopCenterText, "594")
        XCTAssertNil(decoded.cardDigestLanguageRaw)
        XCTAssertNil(decoded.cardDigestManualPrimary)
        XCTAssertNil(decoded.cardDigestManualSecondary)

        // 旧 rawValue → 新モードへの安全マッピング
        XCTAssertEqual(StereoCardTextMode.fromPersistedRaw(decoded.cardTextModeRaw), .bottomDigest)
        XCTAssertEqual(StereoCardTextMode.fromPersistedRaw("OCR Auto"), .bottomDigest)
        XCTAssertEqual(StereoCardTextMode.fromPersistedRaw("Letterpress (Manual)"), .classicLetterpress)
        XCTAssertEqual(StereoCardTextMode.fromPersistedRaw("None"), .none)
        XCTAssertEqual(StereoCardTextMode.fromPersistedRaw("No Text"), .none)
        XCTAssertEqual(StereoCardTextMode.fromPersistedRaw("UnknownFutureMode"), .bottomDigest)
    }

    func testLegacyTopCenterOnlyCacheDifferenceIsNotMarkedStale() {
        let vm = ViewStereoViewModel()
        let imgURL = tempWorkspaceDir.appendingPathComponent("watkins_378.tif")
        vm.leftURL = imgURL

        // 旧バージョンで生成されたキャッシュ（廃止済み FRONT_TOP_CENTER セクションを含む）
        let legacyInput = ArchivalOCRInput(
            frontMarginLeft: "Watkins' New Series",
            frontMarginRight: "427 Montgomery St., S. F.",
            frontTopCenter: "1Y St Sac.",
            frontCaption: "At the Mechanics' Institute. 378",
            versoBody: ""
        )
        let cachedRecord = ArchivalLLMCacheRecord(
            metadata: VersoArchivalMetadata(schemaVersion: 1, titleOriginal: "At the Mechanics' Institute. 378"),
            rawSourceHash: legacyInput.rawSourceHash(),
            sourceInputText: legacyInput.formattedLabeledText(),
            strategyRaw: StudioArchivalExtractionResult.StrategyUsed.promptOnlyPrimary.rawValue,
            extractedAt: Date()
        )
        let relKey = WorkspaceFolderSettingsStore.relativeKey(for: imgURL, in: tempWorkspaceDir)!
        vm.archivalLLMMap[relKey] = cachedRecord

        // 1. 現在の画面入力（中央上番号なし・他は完全一致）→ FRONT_TOP_CENTER の有無のみなので Stale にならないこと
        vm.cardBottomCaption = "At the Mechanics' Institute. 378"
        vm.cardLeftMarginText = "Watkins' New Series"
        vm.cardRightMarginText = "427 Montgomery St., S. F."
        vm.activeVersoOCRText = ""
        XCTAssertFalse(vm.isCurrentArchivalCacheStale)

        // 2. 下部タイトルが実際に変化した場合 → 従来どおり Stale になること
        vm.cardBottomCaption = "At the Mechanics' Institute. 379 (Updated)"
        XCTAssertTrue(vm.isCurrentArchivalCacheStale)

        // 3. 元に戻し、裏面 OCR が新たに追加入力された場合 → Stale になること
        vm.cardBottomCaption = "At the Mechanics' Institute. 378"
        XCTAssertFalse(vm.isCurrentArchivalCacheStale)
        vm.activeVersoOCRText = "Newly scanned verso historical description."
        XCTAssertTrue(vm.isCurrentArchivalCacheStale)
    }

    // MARK: - Track 2: Spatial Photo HEIC Archival Metadata Embedding Tests

    private func makeSolidRGBPair(width: Int = 64, height: Int = 48) -> ([UInt8], [UInt8]) {
        let count = width * height
        var left = [UInt8](repeating: 0, count: count * 3)
        var right = [UInt8](repeating: 0, count: count * 3)
        for i in 0..<count {
            left[i * 3] = 180
            left[i * 3 + 1] = 120
            left[i * 3 + 2] = 70
            right[i * 3] = 170
            right[i * 3 + 1] = 115
            right[i * 3 + 2] = 65
        }
        return (left, right)
    }

    func testSaveSpatialHEICRoundTripDateGuardsAndManualCaptionPriority() throws {
        let (leftRGB, rightRGB) = makeSolidRGBPair()

        // 1. circa: false かつ単一確定年 -> IPTC DateCreated + EXIF DateTimeOriginal の双方が出力される
        let exactMeta = VersoArchivalMetadata(
            schemaVersion: 1,
            titleOriginal: "Kiyomizu-dera Temple, Kyoto",
            titleJa: "京都・清水寺",
            captionSummaryJa: "明治期の清水寺本堂と舞台",
            locationOriginal: "Kyoto, Japan",
            countryISO: "JP",
            dateRange: .init(startYear: 1904, endYear: nil, circa: false, basis: "copyright"),
            publisher: .init(name: "Underwood & Underwood", offices: ["New York"], patentOrCopyright: "1904"),
            subjects: ["清水寺", "京都"]
        )
        let exactURL = tempWorkspaceDir.appendingPathComponent("exact_year_spatial.heic")
        XCTAssertTrue(StereoImageIO.saveSpatialHEIC(
            left: leftRGB,
            right: rightRGB,
            width: 64,
            height: 48,
            to: exactURL,
            cardConfig: nil,
            archivalMetadata: exactMeta
        ))

        let exactSource = try XCTUnwrap(CGImageSourceCreateWithURL(exactURL as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(exactSource), 2)
        let exactProps0 = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(exactSource, 0, nil) as? [CFString: Any])
        let exactIPTC = try XCTUnwrap(exactProps0[kCGImagePropertyIPTCDictionary] as? [CFString: Any])
        let exactEXIF = try XCTUnwrap(exactProps0[kCGImagePropertyExifDictionary] as? [CFString: Any])
        let exactXMP = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(exactSource, 0, nil))
        let exactXMPDate = CGImageMetadataCopyStringValueWithPath(exactXMP, nil, "photoshop:DateCreated" as CFString) as String?
        XCTAssertEqual(exactIPTC[kCGImagePropertyIPTCObjectName] as? String, "Kiyomizu-dera Temple, Kyoto")
        XCTAssertEqual(exactXMPDate, "1904-01-01")
        XCTAssertEqual(exactEXIF[kCGImagePropertyExifDateTimeOriginal] as? String, "1904:01:01 00:00:00")
        XCTAssertEqual(exactIPTC[kCGImagePropertyIPTCKeywords] as? [String], ["清水寺", "京都"])
        XCTAssertEqual(exactIPTC[kCGImagePropertyIPTCCountryPrimaryLocationCode] as? String, "JP")

        // 2. circa: true -> DateCreated / DateTimeOriginal は両方 nil、キャプションに "c. 1904" が含まれる
        let circaMeta = VersoArchivalMetadata(
            schemaVersion: 1,
            titleOriginal: "Kiyomizu-dera Temple, Kyoto",
            titleJa: "京都・清水寺",
            captionSummaryJa: "清水寺の風景",
            dateRange: .init(startYear: 1904, endYear: nil, circa: true, basis: "estimated"),
            publisher: .init(name: "Keystone View Company", offices: [], patentOrCopyright: nil),
            subjects: ["京都"]
        )
        let circaURL = tempWorkspaceDir.appendingPathComponent("circa_year_spatial.heic")
        XCTAssertTrue(StereoImageIO.saveSpatialHEIC(
            left: leftRGB,
            right: rightRGB,
            width: 64,
            height: 48,
            to: circaURL,
            cardConfig: nil,
            archivalMetadata: circaMeta
        ))

        let circaSource = try XCTUnwrap(CGImageSourceCreateWithURL(circaURL as CFURL, nil))
        let circaProps0 = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(circaSource, 0, nil) as? [CFString: Any])
        let circaIPTC = try XCTUnwrap(circaProps0[kCGImagePropertyIPTCDictionary] as? [CFString: Any])
        let circaEXIF = circaProps0[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let circaXMP = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(circaSource, 0, nil))
        XCTAssertNil(circaIPTC[kCGImagePropertyIPTCDateCreated])
        XCTAssertNil(CGImageMetadataCopyStringValueWithPath(circaXMP, nil, "photoshop:DateCreated" as CFString))
        XCTAssertNil(circaEXIF?[kCGImagePropertyExifDateTimeOriginal])
        XCTAssertTrue((circaIPTC[kCGImagePropertyIPTCCaptionAbstract] as? String)?.contains("c. 1904") == true)

        // 3. cardConfig.bottomCaption がある場合は手動キャプションが優先保護される
        var manualCard = StereoCardMountConfig()
        manualCard.bottomCaption = "Manual Archival Caption Override"
        manualCard.leftMarginText = "Custom Studio Left"
        let manualURL = tempWorkspaceDir.appendingPathComponent("manual_caption_spatial.heic")
        XCTAssertTrue(StereoImageIO.saveSpatialHEIC(
            left: leftRGB,
            right: rightRGB,
            width: 64,
            height: 48,
            to: manualURL,
            cardConfig: manualCard,
            archivalMetadata: exactMeta
        ))

        let manualSource = try XCTUnwrap(CGImageSourceCreateWithURL(manualURL as CFURL, nil))
        let manualProps0 = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(manualSource, 0, nil) as? [CFString: Any])
        let manualIPTC = try XCTUnwrap(manualProps0[kCGImagePropertyIPTCDictionary] as? [CFString: Any])
        XCTAssertEqual(manualIPTC[kCGImagePropertyIPTCCaptionAbstract] as? String, "Manual Archival Caption Override")
        XCTAssertEqual(manualIPTC[kCGImagePropertyIPTCCredit] as? String, "Custom Studio Left")
    }

    func testSpatialHEICWithArchivalMetadataReloadsViaLoadStereoPairFromContainer() throws {
        let (leftRGB, rightRGB) = makeSolidRGBPair(width: 64, height: 48)
        let meta = VersoArchivalMetadata(
            schemaVersion: 1,
            titleOriginal: "Mount Fuji from Lake Ashi",
            locationOriginal: "Hakone, Japan",
            countryISO: "JP",
            dateRange: .init(startYear: 1902, endYear: nil, circa: false, basis: "printed"),
            subjects: ["富士山", "箱根"]
        )
        let url = tempWorkspaceDir.appendingPathComponent("reload_compat_spatial.heic")
        XCTAssertTrue(StereoImageIO.saveSpatialHEIC(
            left: leftRGB,
            right: rightRGB,
            width: 64,
            height: 48,
            to: url,
            cardConfig: nil,
            archivalMetadata: meta
        ))

        let reloaded = try XCTUnwrap(StereoImageIO.loadStereoPairFromContainer(url: url))
        XCTAssertEqual(reloaded.2, 64)
        XCTAssertEqual(reloaded.3, 48)
        XCTAssertEqual(reloaded.0.count, 64 * 48 * 3)
        XCTAssertEqual(reloaded.1.count, 64 * 48 * 3)
    }

    func testRenderAndSaveSingleFileSpatialPhotoWiringAndEmbedDisabledToggle() throws {
        let (leftRGB, rightRGB) = makeSolidRGBPair(width: 64, height: 48)
        let meta = VersoArchivalMetadata(
            schemaVersion: 1,
            titleOriginal: "Nikko Toshogu Shrine",
            locationOriginal: "Nikko, Japan",
            countryISO: "JP",
            dateRange: .init(startYear: 1905, endYear: nil, circa: false, basis: "copyright"),
            subjects: ["日光東照宮"]
        )

        // 1. renderAndSaveSingleFile(layout: .spatialPhoto) 経由でメタデータが埋め込まれること
        let enabledURL = tempWorkspaceDir.appendingPathComponent("coordinator_enabled_spatial.heic")
        let enabledMeta = StereoExportCoordinator.resolvedArchivalMetadataForExport(
            embedEnabled: true,
            manualOverride: meta,
            cachedRecord: nil
        )
        XCTAssertTrue(StereoExportCoordinator.renderAndSaveSingleFile(
            left: leftRGB,
            right: rightRGB,
            width: 64,
            height: 48,
            style: .off,
            layout: .spatialPhoto,
            imageFormat: .jpeg,
            isSwapped: false,
            cardConfig: StereoCardMountConfig(),
            archivalMetadata: enabledMeta,
            to: enabledURL
        ))
        let enabledSrc = try XCTUnwrap(CGImageSourceCreateWithURL(enabledURL as CFURL, nil))
        let enabledProps0 = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(enabledSrc, 0, nil) as? [CFString: Any])
        let enabledIPTC = try XCTUnwrap(enabledProps0[kCGImagePropertyIPTCDictionary] as? [CFString: Any])
        let enabledEXIF = try XCTUnwrap(enabledProps0[kCGImagePropertyExifDictionary] as? [CFString: Any])
        let enabledXMP = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(enabledSrc, 0, nil))
        XCTAssertEqual(enabledIPTC[kCGImagePropertyIPTCObjectName] as? String, "Nikko Toshogu Shrine")
        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(enabledXMP, nil, "photoshop:DateCreated" as CFString) as String?, "1905-01-01")
        XCTAssertEqual(enabledEXIF[kCGImagePropertyExifDateTimeOriginal] as? String, "1905:01:01 00:00:00")

        // 2. embedEnabled == false -> nil が渡され、IPTC が一切埋め込まれないこと
        let disabledURL = tempWorkspaceDir.appendingPathComponent("coordinator_disabled_spatial.heic")
        let disabledMeta = StereoExportCoordinator.resolvedArchivalMetadataForExport(
            embedEnabled: false,
            manualOverride: meta,
            cachedRecord: nil
        )
        XCTAssertNil(disabledMeta)
        XCTAssertTrue(StereoExportCoordinator.renderAndSaveSingleFile(
            left: leftRGB,
            right: rightRGB,
            width: 64,
            height: 48,
            style: .off,
            layout: .spatialPhoto,
            imageFormat: .jpeg,
            isSwapped: false,
            cardConfig: StereoCardMountConfig(),
            archivalMetadata: disabledMeta,
            to: disabledURL
        ))
        let disabledSrc = try XCTUnwrap(CGImageSourceCreateWithURL(disabledURL as CFURL, nil))
        let disabledProps0 = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(disabledSrc, 0, nil) as? [CFString: Any])
        XCTAssertNil(disabledProps0[kCGImagePropertyIPTCDictionary])
    }

    // MARK: - Step 2: Upright Rotation for VLM, 3-Tier Fallback, Diplomatic/Visual Layer Isolation & Vision GPU Eviction

    func testPrepareUprightImageForVLMHandlesEXIFAnd90DegRotationDeterministically() throws {
        // 1. 200x100 横長 PNG に knownRotationDeg = 90° CW を適用 → 100x200 縦長＆EXIF Orientation=1 になること
        let rawURL = tempWorkspaceDir.appendingPathComponent("sideways_200x100.jpg")
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: 200,
            height: 100,
            bitsPerComponent: 8,
            bytesPerRow: 200 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(red: 0.9, green: 0.85, blue: 0.75, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        let img200x100 = try XCTUnwrap(ctx.makeImage())
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(rawURL as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img200x100, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        let upright = try StereoCardVersoAnalyzer.prepareUprightImageForVLM(
            from: rawURL,
            knownRotationDeg: 90,
            autoDetectOrientation: false,
            outputDirectory: tempWorkspaceDir
        )
        defer { try? FileManager.default.removeItem(at: upright.fileURL) }
        XCTAssertEqual(upright.appliedRotationDeg, 90)
        let outSrc = try XCTUnwrap(CGImageSourceCreateWithURL(upright.fileURL as CFURL, nil))
        let outProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(outSrc, 0, nil) as? [CFString: Any])
        XCTAssertEqual(outProps[kCGImagePropertyPixelWidth] as? Int, 100)
        XCTAssertEqual(outProps[kCGImagePropertyPixelHeight] as? Int, 200)
        XCTAssertEqual(outProps[kCGImagePropertyOrientation] as? Int, 1)

        // 2. EXIF Orientation=6（90° CW メタデータ回転）付き 200x100 画像は knownRotationDeg = 0 でもピクセルが 100x200 へ正立化されること
        let exifURL = tempWorkspaceDir.appendingPathComponent("exif6_200x100.jpg")
        let exifDest = try XCTUnwrap(CGImageDestinationCreateWithURL(exifURL as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(exifDest, img200x100, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(exifDest))

        let uprightExif = try StereoCardVersoAnalyzer.prepareUprightImageForVLM(
            from: exifURL,
            knownRotationDeg: 0,
            autoDetectOrientation: false,
            outputDirectory: tempWorkspaceDir
        )
        defer { try? FileManager.default.removeItem(at: uprightExif.fileURL) }
        let exifOutSrc = try XCTUnwrap(CGImageSourceCreateWithURL(uprightExif.fileURL as CFURL, nil))
        let exifOutProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(exifOutSrc, 0, nil) as? [CFString: Any])
        XCTAssertEqual(exifOutProps[kCGImagePropertyPixelWidth] as? Int, 100)
        XCTAssertEqual(exifOutProps[kCGImagePropertyPixelHeight] as? Int, 200)
    }

    func testThreeTierFallbackPrefersGemma4ThenFoundationModelsThenRuleBased() async throws {
        final class MockFMBackend: FoundationModelsBackendProviding, @unchecked Sendable {
            private let lock = NSLock()
            var status: FoundationModelsBackendAvailability
            var outcome: Result<String, Error>
            private(set) var calls = 0

            init(status: FoundationModelsBackendAvailability, outcome: Result<String, Error>) {
                self.status = status
                self.outcome = outcome
            }
            func availability() -> FoundationModelsBackendAvailability { status }
            func contextSize() -> Int { 4096 }
            func estimateInputTokens(systemPrompt: String, userPrompt: String) async throws -> Int { 200 }
            func respond(systemPrompt: String, userPrompt: String, maxOutputTokens: Int) async throws -> String {
                lock.withLock { calls += 1 }
                return try outcome.get()
            }
        }

        let appSupportEmpty = tempWorkspaceDir.appendingPathComponent("AppSupportEmpty", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportEmpty, withIntermediateDirectories: true)

        let input = ArchivalOCRInput(
            frontMarginLeft: "Underwood & Underwood",
            frontCaption: "The Antient Ruins of Palmyra, 1894."
        )
        let fmJSON = """
        {"schemaVersion":1,"catalogNumber":"482","seriesName":null,"titleOriginal":"The Antient Ruins of Palmyra","titleJa":"パルミラ古代遺跡（FM）","captionSummaryJa":"パルミラ遺跡のステレオ写真。","locationOriginal":"Palmyra","countryISO":"SY","dateRange":{"startYear":1894,"endYear":1894,"circa":false,"basis":"caption"},"publisher":{"name":"Underwood & Underwood","offices":[],"patentOrCopyright":null},"subjects":["ruins"],"languageDetected":"en","ocrCorrections":[],"evidence":{}}
        """

        // Tier 2: Gemma 4 未導入 ＋ FoundationModels .available → .foundationModelsPrimary 採用
        let fmAvailBackend = MockFMBackend(status: .available, outcome: .success(fmJSON))
        let svcTier2 = ViewStereoLLMService(
            overrideAppSupportBaseURL: appSupportEmpty,
            injectedServer: CountingMockLLMServer(responseText: "{}"),
            injectedFoundationModelsServer: FoundationModelsLLMServer(backend: fmAvailBackend)
        )
        XCTAssertFalse(svcTier2.isModelInstalled)
        XCTAssertTrue(svcTier2.isFoundationModelsAvailable)
        let resTier2 = await svcTier2.extractArchivalMetadata(input: input, existingCache: nil, forceRefresh: true)
        XCTAssertEqual(resTier2.record.strategyRaw, StudioArchivalExtractionResult.StrategyUsed.foundationModelsPrimary.rawValue)
        XCTAssertEqual(resTier2.record.metadata.titleJa, "パルミラ古代遺跡（FM）")
        XCTAssertEqual(fmAvailBackend.calls, 1)

        // Tier 2 → Tier 3: FoundationModels guardrailViolation 時は即座に Rule-Based へ退避
        let fmGuardBackend = MockFMBackend(status: .available, outcome: .failure(StudioLLMError.guardrailBlocked("guardrailViolation")))
        let svcGuard = ViewStereoLLMService(
            overrideAppSupportBaseURL: appSupportEmpty,
            injectedServer: CountingMockLLMServer(responseText: "{}"),
            injectedFoundationModelsServer: FoundationModelsLLMServer(backend: fmGuardBackend)
        )
        let resGuard = await svcGuard.extractArchivalMetadata(input: input, existingCache: nil, forceRefresh: true)
        XCTAssertEqual(resGuard.record.strategyRaw, StudioArchivalExtractionResult.StrategyUsed.ruleBasedFallback.rawValue)
        XCTAssertEqual(fmGuardBackend.calls, 1)

        // Tier 3: Gemma 4 未導入 ＋ FoundationModels .modelNotReady → 静かに Rule-Based へ
        let fmNotReadyBackend = MockFMBackend(status: .modelNotReady, outcome: .success(fmJSON))
        let svcTier3 = ViewStereoLLMService(
            overrideAppSupportBaseURL: appSupportEmpty,
            injectedServer: CountingMockLLMServer(responseText: "{}"),
            injectedFoundationModelsServer: FoundationModelsLLMServer(backend: fmNotReadyBackend)
        )
        let resTier3 = await svcTier3.extractArchivalMetadata(input: input, existingCache: nil, forceRefresh: true)
        XCTAssertEqual(resTier3.record.strategyRaw, StudioArchivalExtractionResult.StrategyUsed.ruleBasedFallback.rawValue)
        XCTAssertEqual(fmNotReadyBackend.calls, 0)

        // Tier 1 優先: Gemma 4 導入済み時は FoundationModels を呼ばず Gemma 4 XPC を優先
        let appSupportWithModel = tempWorkspaceDir.appendingPathComponent("AppSupportWithModel", isDirectory: true)
        let modelURL = StudioLanguageModel.gemma4E2BCoreAI32K.defaultModelFileURL(
            createParentIfMissing: true,
            overrideAppSupportBaseURL: appSupportWithModel
        )
        try Data("stub".utf8).write(to: modelURL)

        let gemmaJSON = """
        {"schemaVersion":1,"catalogNumber":"482","seriesName":null,"titleOriginal":"The Antient Ruins of Palmyra","titleJa":"パルミラ古代遺跡（Gemma4）","captionSummaryJa":"Gemma 4 抽出。","locationOriginal":"Palmyra","countryISO":"SY","dateRange":{"startYear":1894,"endYear":1894,"circa":false,"basis":"caption"},"publisher":{"name":"Underwood & Underwood","offices":[],"patentOrCopyright":null},"subjects":["ruins"],"languageDetected":"en","ocrCorrections":[],"evidence":{}}
        """
        let gemmaServer = CountingMockLLMServer(responseText: gemmaJSON)
        let fmUnusedBackend = MockFMBackend(status: .available, outcome: .success(fmJSON))
        let svcTier1 = ViewStereoLLMService(
            overrideAppSupportBaseURL: appSupportWithModel,
            injectedServer: gemmaServer,
            injectedFoundationModelsServer: FoundationModelsLLMServer(backend: fmUnusedBackend)
        )
        let resTier1 = await svcTier1.extractArchivalMetadata(input: input, existingCache: nil, forceRefresh: true)
        XCTAssertEqual(resTier1.record.strategyRaw, StudioArchivalExtractionResult.StrategyUsed.promptOnlyPrimary.rawValue)
        XCTAssertEqual(resTier1.record.metadata.titleJa, "パルミラ古代遺跡（Gemma4）")
        XCTAssertEqual(gemmaServer.generateCallCount, 1)
        XCTAssertEqual(fmUnusedBackend.calls, 0)
    }

    func testDiplomaticAndVisualVLMKeepSeparateLayersAndEvictVisionGPUOnHeavyWorkload() async throws {
        // 1. 旧スキーマ JSON（新規 Diplomatic / Visual フィールド欠落）の後方互換デコード確認
        let legacyJSON = """
        {
          "metadata": {
            "schemaVersion": 1,
            "titleOriginal": "Legacy Card",
            "subjects": [],
            "ocrCorrections": [],
            "evidence": {}
          },
          "rawSourceHash": "deadbeef",
          "strategyRaw": "promptOnlyPrimary",
          "extractedAt": 0
        }
        """
        let legacyDecoded = try JSONDecoder().decode(ArchivalLLMCacheRecord.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacyDecoded.metadata.titleOriginal, "Legacy Card")
        XCTAssertNil(legacyDecoded.diplomaticTranscription)
        XCTAssertNil(legacyDecoded.visualDescriptionEn)

        // 2. Vision GPU 推論 → Diplomatic 原本層・視覚解説層を分離保存＋Vision GPU 時の積極的退避検証
        let appSupportWithModel = tempWorkspaceDir.appendingPathComponent("AppSupportVLM", isDirectory: true)
        let modelURL = StudioLanguageModel.gemma4E2BCoreAI32K.defaultModelFileURL(
            createParentIfMissing: true,
            overrideAppSupportBaseURL: appSupportWithModel
        )
        try Data("stub".utf8).write(to: modelURL)

        let cardFrontURL = tempWorkspaceDir.appendingPathComponent("card_vlm_front.jpg")
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: 120,
            height: 80,
            bitsPerComponent: 8,
            bytesPerRow: 120 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(red: 0.7, green: 0.65, blue: 0.55, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        let img = try XCTUnwrap(ctx.makeImage())
        let dst = try XCTUnwrap(CGImageDestinationCreateWithURL(cardFrontURL as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(dst, img, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dst))

        final class MockVLMServer: StudioLLMServing, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var terminateCount = 0
            private(set) var lastVisionBackend: String? = nil
            private(set) var lastMaxVisionTokens: Int? = nil

            func warmUp(modelPath: String, cacheDir: String, maxNumTokens: Int, timeoutSeconds: Double) async throws -> Double { 0.01 }
            func warmUp(
                modelPath: String,
                cacheDir: String,
                maxNumTokens: Int,
                visionBackend: String?,
                maxVisionTokens: Int?,
                timeoutSeconds: Double
            ) async throws -> Double {
                lock.withLock {
                    lastVisionBackend = visionBackend
                    lastMaxVisionTokens = maxVisionTokens
                }
                return 0.01
            }
            func generate(_ request: StudioLLMGenerationRequest) async throws -> StudioLLMGenerationResponse {
                if request.userPrompt.contains("subject_description_en") {
                    return StudioLLMGenerationResponse(
                        text: "{\"subject_description_en\":\"Outdoor crowd before columns.\",\"subject_description_ja\":\"列柱建築前の屋外群衆。\",\"iptc_keywords\":[\"stereograph\",\"crowd\"],\"estimated_era\":\"1880s-1900s, uncertainty: Moderate\",\"estimated_region\":\"uncertain\"}",
                        elapsedSeconds: 0.03
                    )
                }
                return StudioLLMGenerationResponse(
                    text: "The Antient Publick Views shew Palmyra.\n\n**Rubber Stamp Text:**\nARCHIVE 1894",
                    elapsedSeconds: 0.02
                )
            }
            func cancelCurrentGeneration() async {}
            func terminate() async { lock.withLock { terminateCount += 1 } }
            func terminateImmediatelySync() { lock.withLock { terminateCount += 1 } }
        }

        let vlmServer = MockVLMServer()
        let service = ViewStereoLLMService(
            overrideAppSupportBaseURL: appSupportWithModel,
            injectedServer: vlmServer
        )

        let dipOutcome = try await service.transcribeDiplomaticFromImage(
            imageURL: cardFrontURL,
            knownRotationDeg: 0,
            autoDetectOrientation: false
        )
        XCTAssertEqual(vlmServer.lastVisionBackend, "gpu")
        XCTAssertEqual(vlmServer.lastMaxVisionTokens, 280)
        XCTAssertTrue(dipOutcome.result.diplomaticText.contains("Antient Publick"))
        XCTAssertEqual(dipOutcome.result.stampText, "ARCHIVE 1894")

        let visualOutcome = try await service.describeUnmarkedCardFromImage(imageURL: cardFrontURL)
        XCTAssertEqual(visualOutcome.iptcKeywords, ["stereograph", "crowd"])
        XCTAssertEqual(visualOutcome.estimatedRegion, "uncertain")

        // Vision GPU アクティブ時は 32 GB RAM ＋ releaseAfterGeneration=false ＋ 600 MB 推定でも強制退避されること
        let savedRelease = UserDefaults.standard.object(forKey: "VS.releaseAIModelsAfterGeneration")
        defer {
            if let v = savedRelease { UserDefaults.standard.set(v, forKey: "VS.releaseAIModelsAfterGeneration") }
            else { UserDefaults.standard.removeObject(forKey: "VS.releaseAIModelsAfterGeneration") }
        }
        UserDefaults.standard.set(false, forKey: "VS.releaseAIModelsAfterGeneration")
        let beforeTerm = vlmServer.terminateCount
        service.evictForHeavyWorkloadIfNeeded(
            estimatedBytes: 600 * 1024 * 1024,
            physicalMemoryBytes: 32 * 1024 * 1024 * 1024
        )
        XCTAssertGreaterThan(vlmServer.terminateCount, beforeTerm)
    }
}
