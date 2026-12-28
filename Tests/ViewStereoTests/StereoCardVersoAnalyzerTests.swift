import StereoStudioCore
import XCTest
@testable import ViewStereo

final class StereoCardVersoAnalyzerTests: XCTestCase {
    private var tempWorkspaceDir: URL!
    private var previousUseCentralLibrary: Bool = true

    override func setUpWithError() throws {
        try super.setUpWithError()
        previousUseCentralLibrary = ViewStereoLibraryManager.shared.useCentralLibrary
        ViewStereoLibraryManager.shared.useCentralLibrary = false
        tempWorkspaceDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ViewStereoVersoOCRTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWorkspaceDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        ViewStereoLibraryManager.shared.useCentralLibrary = previousUseCentralLibrary
        if let dir = tempWorkspaceDir {
            try? FileManager.default.removeItem(at: dir)
        }
        try super.tearDownWithError()
    }

    // MARK: - Deterministic Unit Tests (Synthetic Data)

    func testReconstructReadingOrderTwoColumnsWithFullWidthHeaderAndFooter() {
        let obs: [VersoTextObservation] = [
            // 全幅見出し（上部）
            VersoTextObservation(text: "THE NEW AGE IN COPENHAGEN", boundingBox: CGRect(x: 0.15, y: 0.88, width: 0.70, height: 0.04)),
            // 右カラム（わざと逆順・混在で投入）
            VersoTextObservation(text: "Called the Venice of the North,", boundingBox: CGRect(x: 0.54, y: 0.70, width: 0.36, height: 0.03)),
            VersoTextObservation(text: "Copenhagen is full of charm.", boundingBox: CGRect(x: 0.54, y: 0.66, width: 0.36, height: 0.03)),
            VersoTextObservation(text: "Its narrow lanes are lively.", boundingBox: CGRect(x: 0.54, y: 0.62, width: 0.36, height: 0.03)),
            // 左カラム
            VersoTextObservation(text: "In the northwestern part of", boundingBox: CGRect(x: 0.10, y: 0.70, width: 0.36, height: 0.03)),
            VersoTextObservation(text: "Grundtvigs Church rises high", boundingBox: CGRect(x: 0.10, y: 0.66, width: 0.36, height: 0.03)),
            VersoTextObservation(text: "designed by Jensen Klint.", boundingBox: CGRect(x: 0.10, y: 0.62, width: 0.36, height: 0.03)),
            // 全幅フッター（下部）
            VersoTextObservation(text: "Copyright by Keystone View Company", boundingBox: CGRect(x: 0.20, y: 0.12, width: 0.60, height: 0.03))
        ]

        let result = StereoCardVersoAnalyzer.reconstructReadingOrder(observations: obs)
        XCTAssertEqual(result.columnCount, 2)
        XCTAssertFalse(result.isLikelyCatalogList)

        let headerIdx = result.text.range(of: "THE NEW AGE")?.lowerBound
        let leftIdx = result.text.range(of: "Jensen Klint")?.lowerBound
        let rightIdx = result.text.range(of: "Venice of the North")?.lowerBound
        let footerIdx = result.text.range(of: "Keystone View Company")?.lowerBound

        XCTAssertNotNil(headerIdx)
        XCTAssertNotNil(leftIdx)
        XCTAssertNotNil(rightIdx)
        XCTAssertNotNil(footerIdx)
        if let h = headerIdx, let l = leftIdx, let r = rightIdx, let f = footerIdx {
            XCTAssertLessThan(h, l)
            XCTAssertLessThan(l, r)
            XCTAssertLessThan(r, f)
        }
    }

    func testReconstructReadingOrderThreeColumnsCatalogList() {
        var obs: [VersoTextObservation] = [
            VersoTextObservation(text: "STEREOSCOPIC VIEWS, PROVINCETOWN, MASS.", boundingBox: CGRect(x: 0.12, y: 0.88, width: 0.76, height: 0.04))
        ]
        let col1 = ["Provincetown, from High Pole Hill.", "“ “ from Mt. Gilboa.", "“ “ from Steamboat wharf.", "Pilgrim House."]
        let col2 = ["Sun Fish.", "Mackerel.", "Finback Whale.", "Blackfish, (fourteen different views.)"]
        let col3 = ["Railroad on Beach Point.", "Central Wharf.", "Highland Light.", "Old Mill at Highland."]

        for (i, t) in col1.enumerated() {
            obs.append(VersoTextObservation(text: t, boundingBox: CGRect(x: 0.06, y: 0.76 - CGFloat(i) * 0.05, width: 0.24, height: 0.03)))
        }
        for (i, t) in col2.enumerated() {
            obs.append(VersoTextObservation(text: t, boundingBox: CGRect(x: 0.38, y: 0.76 - CGFloat(i) * 0.05, width: 0.24, height: 0.03)))
        }
        for (i, t) in col3.enumerated() {
            obs.append(VersoTextObservation(text: t, boundingBox: CGRect(x: 0.70, y: 0.76 - CGFloat(i) * 0.05, width: 0.24, height: 0.03)))
        }

        let result = StereoCardVersoAnalyzer.reconstructReadingOrder(observations: obs)
        XCTAssertEqual(result.columnCount, 3)
        XCTAssertTrue(result.isLikelyCatalogList)
        let i1 = result.text.range(of: "Pilgrim House")?.lowerBound
        let i2 = result.text.range(of: "Blackfish")?.lowerBound
        let i3 = result.text.range(of: "Old Mill at Highland")?.lowerBound
        XCTAssertNotNil(i1)
        XCTAssertNotNil(i2)
        XCTAssertNotNil(i3)
        if let a = i1, let b = i2, let c = i3 {
            XCTAssertLessThan(a, b)
            XCTAssertLessThan(b, c)
        }
    }

    func testSoftHyphenJoiningPreservesDashesAndCapitalizedCompounds() {
        // 安全結合対象: Copen- + hagen -> Copenhagen
        XCTAssertTrue(StereoCardVersoAnalyzer.shouldJoinSoftHyphen(previousLine: "city of Copen-", nextLine: "hagen, between"))
        // 非結合: ダッシュ (—), 二重ハイフン (--), 大文字始まり (New-York)
        XCTAssertFalse(StereoCardVersoAnalyzer.shouldJoinSoftHyphen(previousLine: "P189—", nextLine: "(V24485)"))
        XCTAssertFalse(StereoCardVersoAnalyzer.shouldJoinSoftHyphen(previousLine: "New-", nextLine: "York City"))
        XCTAssertFalse(StereoCardVersoAnalyzer.shouldJoinSoftHyphen(previousLine: "word --", nextLine: "continued"))

        let rows: [VersoTextObservation] = [
            VersoTextObservation(text: "P189—(V24485)", boundingBox: CGRect(x: 0.1, y: 0.80, width: 0.3, height: 0.03)),
            VersoTextObservation(text: "city of Copen-", boundingBox: CGRect(x: 0.1, y: 0.77, width: 0.3, height: 0.03)),
            VersoTextObservation(text: "hagen, Denmark.", boundingBox: CGRect(x: 0.1, y: 0.74, width: 0.3, height: 0.03))
        ]
        let joined = StereoCardVersoAnalyzer.joinColumnObservations(rows)
        XCTAssertTrue(joined.contains("Copenhagen, Denmark."))
        XCTAssertTrue(joined.contains("P189—(V24485)"))
    }

    func testBuildOCRSearchIndexIncludesVersoOCRText() {
        let relKey = "card01.jpg"
        let versoCache = VersoOCRCacheRecord(
            extractedText: "The Highlanders marching in Tryon Row, July 4th, 1860.",
            detectedRotationDeg: 0,
            appliedRotationDeg: 0,
            isLikelyCatalogList: false,
            versoFingerprint: "card01_back.jpg|1000|1000",
            extractedAt: Date()
        )
        let index = ViewStereoViewModel.buildOCRSearchIndex(
            initialVerifications: [:],
            folderSettings: [:],
            archivalLLM: [:],
            versoOCR: [relKey: versoCache]
        )
        let searchable = index[relKey] ?? ""
        XCTAssertTrue(searchable.contains("tryon row"))
        XCTAssertTrue(searchable.contains("highlanders"))
        XCTAssertTrue(searchable.contains("1860"))
    }

    @MainActor
    func testEnsureVersoOCRAnalyzedFingerprintCacheHitAndRotationOverrideReanalysis() async throws {
        // 簡易合成テキスト裏面 PNG を生成
        let frontURL = tempWorkspaceDir.appendingPathComponent("synth_card.png")
        let versoURL = tempWorkspaceDir.appendingPathComponent("synth_card_back.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: frontURL)

        let w = 800, h = 300
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: w,
            pixelsHigh: h,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: w * 4,
            bitsPerPixel: 32
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(calibratedWhite: 0.92, alpha: 1.0).setFill()
        NSRect(x: 0, y: 0, width: w, height: h).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 36, weight: .bold),
            .foregroundColor: NSColor(calibratedWhite: 0.1, alpha: 1.0)
        ]
        ("KEYSTONE STEREOGRAPH TEST 1904" as NSString).draw(at: NSPoint(x: 40, y: 120), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try pngData.write(to: versoURL)

        let vm = ViewStereoViewModel()
        vm.browserStore.rootFolder = tempWorkspaceDir
        vm.leftURL = frontURL
        vm.activeVersoURL = versoURL

        // 1 回目: オンデマンド解析が走り auto キャッシュへ保存される
        let rawFirst = await vm.ensureVersoOCRAnalyzedForCurrentItem()
        let first = try XCTUnwrap(rawFirst)
        XCTAssertEqual(first.appliedRotationDeg, 0)
        XCTAssertTrue(first.extractedText.uppercased().contains("KEYSTONE"))

        // 2 回目: 指紋・回転角一致 -> タイムスタンプ同一でキャッシュ即ヒット
        let rawSecond = await vm.ensureVersoOCRAnalyzedForCurrentItem()
        let second = try XCTUnwrap(rawSecond)
        XCTAssertEqual(second.extractedAt, first.extractedAt)

        // 3 回目: 回転角オーバーライド変更 (90°) -> 再解析が実行され appliedRotationDeg == 90 になる
        let rawThird = await vm.ensureVersoOCRAnalyzedForCurrentItem(rotationOverrideDeg: 90)
        let third = try XCTUnwrap(rawThird)
        XCTAssertEqual(third.appliedRotationDeg, 90)
        XCTAssertGreaterThanOrEqual(third.extractedAt, first.extractedAt)
    }

    // MARK: - Real Sample Integration Tests (学習用データ_OCR — 7 Verso Samples)

    func testRealOCRTrainingFolderSevenVersoSamplesEndToEnd() async throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let contents = (try? FileManager.default.contentsOfDirectory(at: packageRoot, includingPropertiesForKeys: nil)) ?? []
        guard let ocrDir = contents.first(where: { $0.lastPathComponent.precomposedStringWithCanonicalMapping == "学習用データ_OCR" }) else {
            throw XCTSkip("学習用データ_OCR フォルダが環境に存在しないためスキップ")
        }

        struct SampleExpectation {
            let filename: String
            let expectedRotationDeg: Int
            let expectedColumns: Int?
            let expectedCatalogList: Bool
            let requiredSubstrings: [String]
        }

        let samples: [SampleExpectation] = [
            SampleExpectation(
                filename: "05e18e4b-26fb-4f63-97a0-29f322ef97d2_3000_back.jpg",
                expectedRotationDeg: 90,
                expectedColumns: nil,
                expectedCatalogList: false,
                requiredSubstrings: ["Tennessee", "Chickamauga", "Underwood"]
            ),
            SampleExpectation(
                filename: "11138e8e-f61c-4a3f-8782-9bac8b8e42ce_3000_back.jpg",
                expectedRotationDeg: 0,
                expectedColumns: 2,
                expectedCatalogList: false,
                requiredSubstrings: ["Grundtvigs", "Jensen Klint", "Venice of the North"]
            ),
            SampleExpectation(
                filename: "3484daa5-8b36-46b4-83b1-a9ee5dca3862_3000_back.jpg",
                expectedRotationDeg: 0,
                expectedColumns: nil,
                expectedCatalogList: false,
                requiredSubstrings: ["433", "Tryon Row", "1860", "Anthony"]
            ),
            SampleExpectation(
                filename: "562320ec-5181-41a3-bf90-6961cd666df1_3000_verso.jpg",
                expectedRotationDeg: 180,
                expectedColumns: 2,
                expectedCatalogList: false,
                requiredSubstrings: ["Sonneberg", "Keystone"]
            ),
            SampleExpectation(
                filename: "6b0f929e-17f2-4270-be0a-1f01b21bfe2a_3000_back.jpg",
                expectedRotationDeg: 0,
                expectedColumns: 2,
                expectedCatalogList: false,
                requiredSubstrings: ["16648", "FULL MOON"]
            ),
            SampleExpectation(
                filename: "7b571e1a-38f6-4d1e-a9ab-12e4b56f4eb6_3000_back.jpg",
                expectedRotationDeg: 0,
                expectedColumns: nil,
                expectedCatalogList: true,
                requiredSubstrings: ["PROVINCETOWN", "Blackfish"]
            ),
            SampleExpectation(
                filename: "abb87c33-49c7-4599-9034-b508272482f1_3000_verso.jpg",
                expectedRotationDeg: 90,
                expectedColumns: nil,
                expectedCatalogList: true,
                requiredSubstrings: ["Cauterskill", "Loeffler", "underlined"]
            )
        ]

        for s in samples {
            let url = ocrDir.appendingPathComponent(s.filename)
            let result = try await StereoCardVersoAnalyzer.analyze(versoURL: url)
            let snippet = result.rawText.replacingOccurrences(of: "\n", with: " / ").prefix(100)
            print("[VersoSample] \(s.filename) | rot=\(result.detectedRotationDeg)° | cols=\(result.detectedColumnCount) | chars=\(result.rawText.count) | catalog=\(result.isLikelyCatalogList) | ms=\(result.elapsedMilliseconds) | snippet=\"\(snippet)\"")

            XCTAssertEqual(result.detectedRotationDeg, s.expectedRotationDeg, "Rotation mismatch for \(s.filename)")
            if let expCols = s.expectedColumns {
                XCTAssertEqual(result.detectedColumnCount, expCols, "Column count mismatch for \(s.filename)")
            }
            XCTAssertEqual(result.isLikelyCatalogList, s.expectedCatalogList, "CatalogList flag mismatch for \(s.filename)")

            let lowerText = result.rawText.lowercased()
            for req in s.requiredSubstrings {
                XCTAssertTrue(lowerText.contains(req.lowercased()), "Missing '\(req)' in \(s.filename). Got:\n\(result.rawText.prefix(500))")
            }

            // 11138e8e: 2 段組の左→右読み順検証
            if s.filename.hasPrefix("11138e8e") {
                let leftIdx = try XCTUnwrap(lowerText.range(of: "jensen klint")?.lowerBound)
                let rightIdx = try XCTUnwrap(lowerText.range(of: "venice of the north")?.lowerBound)
                XCTAssertLessThan(leftIdx, rightIdx, "Left column must precede right column in 11138e8e")
            }

            // 562320ec: 180° 正立後の 2 段組で左段と右段が 1 行結合しないこと（how many -> hands it takes が連続し、be dressed が先頭混入しない）
            if s.filename.hasPrefix("562320ec") {
                print("[VersoSample-562320ec-Head]\n\(result.rawText.prefix(320))")
                let normalizedSpaces = lowerText.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                XCTAssertTrue(normalizedSpaces.contains("how many hands it takes"),
                              "Left column lines must stay contiguous in 562320ec. Got:\n\(result.rawText.prefix(400))")
                let leftHandsIdx = try XCTUnwrap(normalizedSpaces.range(of: "hands it takes")?.lowerBound)
                if let rightBeDressedIdx = normalizedSpaces.range(of: "be dressed")?.lowerBound {
                    XCTAssertLessThan(leftHandsIdx, rightBeDressedIdx, "Right column 'be dressed' must not mix into left column start")
                }
            }

            // 05e18e4b: 6 ヶ国語キリル文字タイトル帯の分離検証
            if s.filename.hasPrefix("05e18e4b") {
                let filtered = ArchivalVersoTextPreprocessor.filterForTranslation(result.rawText)
                XCTAssertTrue(filtered.primaryBody.lowercased().contains("tennessee"))
                XCTAssertTrue(filtered.primaryBody.lowercased().contains("chickamauga"))
                XCTAssertTrue(ArchivalTranslationQualityChecker.detectUnexpectedScripts(in: filtered.primaryBody).isEmpty,
                              "Cyrillic should be stripped from primaryBody: \(filtered.primaryBody.suffix(300))")
            }
        }
    }

    // MARK: - Phase B (Step 3): Manual Attach / Orphan Absorption / Unlink / Rotation Override / Overlay Reset

    @MainActor
    func testManualAttachAbsorbsOrphanUnlinkDisablesAutoAndSwitchResetsOverlay() throws {
        let front1 = tempWorkspaceDir.appendingPathComponent("0c17d923_3000.jpg")
        let orphanBack = tempWorkspaceDir.appendingPathComponent("11138e8e_3000_back.jpg")
        let front2 = tempWorkspaceDir.appendingPathComponent("card_auto.jpg")
        let autoBack = tempWorkspaceDir.appendingPathComponent("card_auto_back.jpg")
        for u in [front1, orphanBack, front2, autoBack] {
            try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: u)
        }

        let vm = ViewStereoViewModel()
        vm.browserStore.rootFolder = tempWorkspaceDir
        vm.leftURL = front1

        let item1 = StereoBatchItem(baseName: "0c17d923_3000", displayLabel: front1.lastPathComponent, leftURL: front1, rightURL: nil)
        let item2 = StereoBatchItem(baseName: "card_auto", displayLabel: front2.lastPathComponent, leftURL: front2, rightURL: nil, versoURL: autoBack)

        // 1. 孤立裏面を手動紐付け -> 同一フォルダ内スキャンで 11138e8e_3000_back.jpg が吸収され 2 アイテムになること
        vm.attachVersoImage(for: item1, versoURL: orphanBack)
        XCTAssertEqual(vm.activeVersoURL?.standardizedFileURL, orphanBack.standardizedFileURL)
        XCTAssertEqual(vm.folderSettingsMap["0c17d923_3000.jpg"]?.versoRelativePath, "11138e8e_3000_back.jpg")

        let scannedAfterAttach = WorkspaceScanner.scanDirectory(
            tempWorkspaceDir,
            pairingMode: .auto,
            customOutputFolder: nil,
            rootFolder: tempWorkspaceDir,
            folderSettingsByRelKey: vm.folderSettingsMap
        ).compactMap(\.item)
        XCTAssertEqual(scannedAfterAttach.count, 2)
        XCTAssertNil(scannedAfterAttach.first { $0.leftURL.lastPathComponent == "11138e8e_3000_back.jpg" })
        XCTAssertEqual(
            scannedAfterAttach.first { $0.leftURL.lastPathComponent == "0c17d923_3000.jpg" }?.versoURL?.standardizedFileURL,
            orphanBack.standardizedFileURL
        )

        // 2. 90° 回転上書きが FolderItemSettings へ永続化されること
        vm.rotateCurrentVerso(by: 90)
        XCTAssertEqual(vm.activeVersoAppliedRotationDeg, 90)
        XCTAssertEqual(vm.folderSettingsMap["0c17d923_3000.jpg"]?.versoRotationOverride, 90)

        // 3. 裏面オーバーレイ表示中に別アイテムへ切り替えると必ず isShowingVersoOverlay == false へリセットされること
        vm.isShowingVersoOverlay = true
        vm.openBrowserItem(item2)
        XCTAssertFalse(vm.isShowingVersoOverlay)

        // 4. 自動ペアリング対象を unlink -> versoPairingDisabled == true が保存され再スキャンで自動復活しないこと
        vm.unlinkVersoImage(for: item2)
        XCTAssertEqual(vm.folderSettingsMap["card_auto.jpg"]?.versoPairingDisabled, true)
        let scannedAfterUnlink = WorkspaceScanner.scanDirectory(
            tempWorkspaceDir,
            pairingMode: .auto,
            customOutputFolder: nil,
            rootFolder: tempWorkspaceDir,
            folderSettingsByRelKey: vm.folderSettingsMap
        ).compactMap(\.item)
        let unlinkedCard = scannedAfterUnlink.first { $0.leftURL.lastPathComponent == "card_auto.jpg" }
        XCTAssertNotNil(unlinkedCard)
        XCTAssertNil(unlinkedCard?.versoURL)
        // 自動解除された裏面ファイルは隠されず通常一覧へ戻る
        XCTAssertNotNil(scannedAfterUnlink.first { $0.leftURL.lastPathComponent == "card_auto_back.jpg" })

        // 5. 表面 OCR / 裏面 OCR 進行中は Stale 黄色警告を抑止すること
        let key2 = "card_auto.jpg"
        vm.leftURL = front2
        vm.archivalLLMMap[key2] = ArchivalLLMCacheRecord(
            metadata: VersoArchivalMetadata(schemaVersion: 1, titleOriginal: "Old Title"),
            rawSourceHash: "stale-old-hash",
            strategyRaw: StudioArchivalExtractionResult.StrategyUsed.promptOnlyPrimary.rawValue,
            extractedAt: Date()
        )
        vm.isRunningCardOCR = true
        XCTAssertFalse(vm.isCurrentArchivalCacheStale)
        vm.isRunningCardOCR = false
        vm.isAnalyzingVersoOCR = true
        XCTAssertFalse(vm.isCurrentArchivalCacheStale)
        vm.isAnalyzingVersoOCR = false
        XCTAssertTrue(vm.isCurrentArchivalCacheStale)
    }
}
