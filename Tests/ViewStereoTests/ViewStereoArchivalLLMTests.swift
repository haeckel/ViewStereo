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
        // 画面の 4 欄がすべて空の状態
        vm.cardBottomCaption = ""
        vm.cardTopCenterText = ""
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
}
