import XCTest
@testable import ViewStereo

final class VersoPairMatcherTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ViewStereoVersoMatcherTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir = tempDir {
            try? FileManager.default.removeItem(at: dir)
        }
        try super.tearDownWithError()
    }

    @discardableResult
    private func touch(_ relPath: String) throws -> URL {
        let url = tempDir.appendingPathComponent(relPath, isDirectory: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: url)
        return url
    }

    private func makeDefaultItemSettings(
        versoRelativePath: String? = nil,
        versoPairingDisabled: Bool? = nil,
        versoRotationOverride: Int? = nil
    ) -> FolderItemSettings {
        FolderItemSettings(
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
            versoRelativePath: versoRelativePath,
            versoPairingDisabled: versoPairingDisabled,
            versoRotationOverride: versoRotationOverride
        )
    }

    // MARK: - Rules 1 to 4 & Cross-Extension Matching

    func testRule1PlainFrontPlusExplicitBackAndVersoIncludingCrossExtension() throws {
        let f1 = try touch("card01.jpg")
        let v1 = try touch("card01_back.jpg")
        let f2 = try touch("card02.tif")
        let v2 = try touch("card02_verso.jpg")
        let f3 = try touch("card03.png")
        let v3 = try touch("CARD03-BACK.JPG")
        let f4 = try touch("card 04.jpg")
        let v4 = try touch("card 04 verso.jpg")

        let items = WorkspaceScanner.pairImageFiles([f1, v1, f2, v2, f3, v3, f4, v4], mode: .auto, rootFolder: tempDir)
        XCTAssertEqual(items.count, 4)

        let byLeft = Dictionary(uniqueKeysWithValues: items.map { ($0.leftURL.lastPathComponent, $0) })
        XCTAssertEqual(byLeft["card01.jpg"]?.versoURL?.lastPathComponent, "card01_back.jpg")
        XCTAssertEqual(byLeft["card02.tif"]?.versoURL?.lastPathComponent, "card02_verso.jpg")
        XCTAssertEqual(byLeft["card03.png"]?.versoURL?.lastPathComponent, "CARD03-BACK.JPG")
        XCTAssertEqual(byLeft["card 04.jpg"]?.versoURL?.lastPathComponent, "card 04 verso.jpg")
    }

    func testRule2ExplicitFrontRectoPairedWithBackVerso() throws {
        let f1 = try touch("view01_front.jpg")
        let v1 = try touch("view01_back.jpg")
        let f2 = try touch("view02-recto.tif")
        let v2 = try touch("view02-verso.jpg")

        let items = WorkspaceScanner.pairImageFiles([f1, v1, f2, v2], mode: .auto, rootFolder: tempDir)
        XCTAssertEqual(items.count, 2)
        let byLeft = Dictionary(uniqueKeysWithValues: items.map { ($0.leftURL.lastPathComponent, $0) })
        XCTAssertEqual(byLeft["view01_front.jpg"]?.versoURL?.lastPathComponent, "view01_back.jpg")
        XCTAssertEqual(byLeft["view02-recto.tif"]?.versoURL?.lastPathComponent, "view02-verso.jpg")
    }

    func testRule3SeparateLRPlusBackThreeFileConfiguration() throws {
        let l = try touch("05e18e4b_3000b_L.jpg")
        let r = try touch("05e18e4b_3000b_R.jpg")
        let v = try touch("05e18e4b_3000b_back.jpg")

        let items = WorkspaceScanner.pairImageFiles([l, r, v], mode: .auto, rootFolder: tempDir)
        XCTAssertEqual(items.count, 1)
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.leftURL.lastPathComponent, "05e18e4b_3000b_L.jpg")
        XCTAssertEqual(item.rightURL?.lastPathComponent, "05e18e4b_3000b_R.jpg")
        XCTAssertEqual(item.versoURL?.lastPathComponent, "05e18e4b_3000b_back.jpg")
        // StereoBatchItem.id は表面 L+R のみで構成され versoURL に依存しないこと
        XCTAssertEqual(item.id, l.path + r.path)
    }

    func testRule4ShortSingleLetterStrictMatchingAndOrphanPreservation() throws {
        let f1 = try touch("plate01_f.jpg")
        let v1 = try touch("plate01_b.jpg")
        let f2 = try touch("plate02_a.jpg")
        let v2 = try touch("plate02_b.jpg")
        let f3 = try touch("plate03.jpg")
        let v3 = try touch("plate03_b.jpg")
        // 単独 *_b.jpg（対応表面なし）は裏面扱いせず残置
        let orphanB = try touch("lone_b.jpg")

        let items = WorkspaceScanner.pairImageFiles([f1, v1, f2, v2, f3, v3, orphanB], mode: .auto, rootFolder: tempDir)
        XCTAssertEqual(items.count, 4)
        let byLeft = Dictionary(uniqueKeysWithValues: items.map { ($0.leftURL.lastPathComponent, $0) })
        XCTAssertEqual(byLeft["plate01_f.jpg"]?.versoURL?.lastPathComponent, "plate01_b.jpg")
        XCTAssertEqual(byLeft["plate02_a.jpg"]?.versoURL?.lastPathComponent, "plate02_b.jpg")
        XCTAssertEqual(byLeft["plate03.jpg"]?.versoURL?.lastPathComponent, "plate03_b.jpg")
        XCTAssertNotNil(byLeft["lone_b.jpg"])
        XCTAssertNil(byLeft["lone_b.jpg"]?.versoURL)
    }

    // MARK: - Tie-Break & Forbidden Tokens

    func testDeterministicTieBreakSameExtThenTokenPriorityThenFilename() throws {
        // 同一拡張子優先: .tif の表面に対して _back.tif が _verso.jpg より優先
        let f1 = try touch("tie1.tif")
        let v1BackTif = try touch("tie1_back.tif")
        let v1VersoJpg = try touch("tie1_verso.jpg")

        // 同拡張子内では verso > back > b
        let f2 = try touch("tie2.jpg")
        let v2B = try touch("tie2_b.jpg")
        let v2Back = try touch("tie2_back.jpg")
        let v2Verso = try touch("tie2_verso.jpg")

        let items = WorkspaceScanner.pairImageFiles(
            [f1, v1BackTif, v1VersoJpg, f2, v2B, v2Back, v2Verso],
            mode: .auto,
            rootFolder: tempDir
        )
        let byLeft = Dictionary(uniqueKeysWithValues: items.map { ($0.leftURL.lastPathComponent, $0) })
        XCTAssertEqual(byLeft["tie1.tif"]?.versoURL?.lastPathComponent, "tie1_back.tif")
        XCTAssertEqual(byLeft["tie2.jpg"]?.versoURL?.lastPathComponent, "tie2_verso.jpg")
    }

    func testForbiddenTokensAndOrphanVersoAreNotMisclassified() throws {
        // _r (右目衝突), _v (版数), 直結 1 文字 (0001A/0001B), 連番, 日本語 (_裏/_ura) は自動裏面検出されないこと
        let files = try [
            touch("card_L.jpg"),
            touch("card_R.jpg"),
            touch("photo.jpg"),
            touch("photo_v.jpg"),
            touch("0001A.jpg"),
            touch("0001B.jpg"),
            touch("scan001.jpg"),
            touch("scan002.jpg"),
            touch("jp01.jpg"),
            touch("jp01_裏.jpg"),
            touch("jp02.jpg"),
            touch("jp02_ura.jpg"),
            // 孤立裏面（対応表面なし）は隠さず通常一覧に残す
            touch("11138e8e_3000_back.jpg")
        ]

        let items = WorkspaceScanner.pairImageFiles(files, mode: .auto, rootFolder: tempDir)
        // card_L + card_R が 1 ペアに統合され、残り 11 ファイルはすべて独立アイテム（versoURL == nil）
        XCTAssertEqual(items.count, 12)
        for item in items {
            XCTAssertNil(item.versoURL, "Unexpected auto verso on \(item.displayLabel)")
        }
        XCTAssertTrue(items.contains { $0.leftURL.lastPathComponent == "11138e8e_3000_back.jpg" })
    }

    // MARK: - ConsecutiveLR Isolation & Manual Overrides

    func testConsecutiveLRModeDoesNotMisPairVersoFilesAsRightEye() throws {
        let files = try [
            touch("01_left.jpg"),
            touch("01_left_back.jpg"),
            touch("02_right.jpg"),
            touch("03_left.jpg"),
            touch("04_right.jpg"),
            touch("04_right_verso.jpg")
        ]
        // 前段で裏面 2 枚が退避されるため、残る 4 枚が正しく (01_left, 02_right) と (03_left, 04_right) に組まれる
        let items = WorkspaceScanner.pairImageFiles(files, mode: .consecutiveLR, rootFolder: tempDir)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].leftURL.lastPathComponent, "01_left.jpg")
        XCTAssertEqual(items[0].rightURL?.lastPathComponent, "02_right.jpg")
        XCTAssertEqual(items[0].versoURL?.lastPathComponent, "01_left_back.jpg")
        XCTAssertEqual(items[1].leftURL.lastPathComponent, "03_left.jpg")
        XCTAssertEqual(items[1].rightURL?.lastPathComponent, "04_right.jpg")
    }

    func testManualAssignedVersoRemovesOrphanFromPrimaryListAndOverridesAuto() throws {
        let front = try touch("0c17d923_3000.jpg")
        let orphanBack = try touch("11138e8e_3000_back.jpg")
        let subfolderBack = try touch("backs/custom_back.jpg")
        let autoFront = try touch("cardA.jpg")
        let autoBack = try touch("cardA_back.jpg")

        let settings: [String: FolderItemSettings] = [
            // 孤立裏面を手動紐付け -> 同一フォルダ内の 11138e8e_3000_back.jpg が一覧から吸収されること
            "0c17d923_3000.jpg": makeDefaultItemSettings(versoRelativePath: "11138e8e_3000_back.jpg"),
            // 自動ペアリングがあるカードへサブフォルダ別画像を手動上書き
            "cardA.jpg": makeDefaultItemSettings(versoRelativePath: "backs/custom_back.jpg")
        ]

        let items = WorkspaceScanner.pairImageFiles(
            [front, orphanBack, autoFront, autoBack],
            mode: .auto,
            rootFolder: tempDir,
            folderSettingsByRelKey: settings
        )
        XCTAssertEqual(items.count, 2)
        let byLeft = Dictionary(uniqueKeysWithValues: items.map { ($0.leftURL.lastPathComponent, $0) })
        XCTAssertNil(byLeft["11138e8e_3000_back.jpg"], "Manually assigned orphan back must be excluded from primary list")
        XCTAssertEqual(byLeft["0c17d923_3000.jpg"]?.versoURL?.standardizedFileURL, orphanBack.standardizedFileURL)
        XCTAssertEqual(byLeft["cardA.jpg"]?.versoURL?.standardizedFileURL, subfolderBack.standardizedFileURL)
    }

    func testManualVersoPairingDisabledPreventsAutoPairing() throws {
        let front = try touch("cardX.jpg")
        let back = try touch("cardX_back.jpg")
        let settings: [String: FolderItemSettings] = [
            "cardX.jpg": makeDefaultItemSettings(versoPairingDisabled: true)
        ]
        let items = WorkspaceScanner.pairImageFiles(
            [front, back],
            mode: .auto,
            rootFolder: tempDir,
            folderSettingsByRelKey: settings
        )
        // 自動吸収が拒否され、2 ファイルとも通常アイテムとして残る
        XCTAssertEqual(items.count, 2)
        for item in items {
            XCTAssertNil(item.versoURL)
        }
    }

    // MARK: - Two-File Drop Matching

    func testMatchTwoDroppedFilesDistinguishesVersoPairFromLRPair() throws {
        let front = try touch("562320ec_3000.tif")
        let verso = try touch("562320ec_3000_verso.jpg")
        let matched = VersoPairMatcher.matchTwoDroppedFiles(verso, front)
        XCTAssertEqual(matched?.front.lastPathComponent, "562320ec_3000.tif")
        XCTAssertEqual(matched?.verso.lastPathComponent, "562320ec_3000_verso.jpg")

        // L/R ペアは表裏マッチしないこと（従来の loadSeparateImages へフォールバック）
        let left = try touch("stereo_L.jpg")
        let right = try touch("stereo_R.jpg")
        XCTAssertNil(VersoPairMatcher.matchTwoDroppedFiles(left, right))

        // 無関係な 2 枚・直結 1 文字もマッチしないこと
        let a = try touch("0001A.jpg")
        let b = try touch("0001B.jpg")
        XCTAssertNil(VersoPairMatcher.matchTwoDroppedFiles(a, b))
    }

    // MARK: - Real Sample Folder Integration (学習用データ_OCR)

    func testRealOCRTrainingFolderPairingSimulation() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let contents = (try? FileManager.default.contentsOfDirectory(at: packageRoot, includingPropertiesForKeys: nil)) ?? []
        guard let ocrDir = contents.first(where: { $0.lastPathComponent.precomposedStringWithCanonicalMapping == "学習用データ_OCR" }) else {
            throw XCTSkip("学習用データ_OCR フォルダが環境に存在しないためスキップ")
        }

        let nodes = WorkspaceScanner.scanDirectory(ocrDir, pairingMode: .auto, customOutputFolder: nil, rootFolder: ocrDir)
        let items = nodes.compactMap(\.item)
        // 基準 17 ファイル以上 -> 9 アイテム以上（表裏ペア 7 件以上［L+R+back 含む］＋表面単独＋孤立裏面）
        XCTAssertGreaterThanOrEqual(items.count, 9)

        let paired = items.filter { $0.versoURL != nil }
        XCTAssertGreaterThanOrEqual(paired.count, 7)

        // L/R + back 3 ファイル構成
        let lr3 = items.first { $0.leftURL.lastPathComponent == "05e18e4b-26fb-4f63-97a0-29f322ef97d2_3000b_L.jpg" }
        XCTAssertEqual(lr3?.rightURL?.lastPathComponent, "05e18e4b-26fb-4f63-97a0-29f322ef97d2_3000b_R.jpg")
        XCTAssertEqual(lr3?.versoURL?.lastPathComponent, "05e18e4b-26fb-4f63-97a0-29f322ef97d2_3000b_back.jpg")

        // 拡張子違い (.tif + _verso.jpg)
        let crossExt = items.first { $0.leftURL.lastPathComponent == "562320ec-5181-41a3-bf90-6961cd666df1_3000.tif" }
        XCTAssertEqual(crossExt?.versoURL?.lastPathComponent, "562320ec-5181-41a3-bf90-6961cd666df1_3000_verso.jpg")

        // 孤立裏面は隠さず残置
        let orphan = items.first { $0.leftURL.lastPathComponent == "11138e8e-f61c-4a3f-8782-9bac8b8e42ce_3000_back.jpg" }
        XCTAssertNotNil(orphan)
        XCTAssertNil(orphan?.versoURL)
    }
}
