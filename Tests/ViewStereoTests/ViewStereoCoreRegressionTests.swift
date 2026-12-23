import AppKit
import CoreGraphics
import ImageIO
import StereoCore
import StereoStudioCore
import UniformTypeIdentifiers
import XCTest
@testable import ViewStereo

/// Step 0: ViewStereoModels.swift 分割前の安全網（決定論的・Core ML 非依存の回帰テストスイート）
@MainActor
final class ViewStereoCoreRegressionTests: XCTestCase {

    private var tempWorkspaceDir: URL!
    private var tempLibraryDir: URL!
    private var savedDefaults: [String: Any?] = [:]

    private let trackedUserDefaultsKeys: [String] = [
        "VS.workspaceMode",
        "VS.restoreTaskType",
        "VS.useCentralLibrary",
        "VS.libraryURLPath",
        "VS.cardMountPreset",
        "VS.cardSizeSpec",
        "VS.cardPrintCutStyle",
        "VS.cardCenterGapStyle",
        "VS.cardTextMode",
        "VS.cardUniformSlotFill",
        "VS.cardUseFilenameAsCaption",
        "VS.autoSwapPseudoscopic",
        "VS.keepRecipeAcrossImages",
        "VS.isShowingFileBrowser",
        "VS.videoExportFormat",
        "VS.lastWorkspaceFolderPath",
        "VS.recentWorkspaceFolderPaths",
        "VS.recentWorkspaceFolderModes",
        "VS.autoExportTrainingDatasetOnMaskApply"
    ]

    override func setUp() async throws {
        try await super.setUp()
        let ud = UserDefaults.standard
        savedDefaults = [:]
        for key in trackedUserDefaultsKeys {
            savedDefaults[key] = ud.object(forKey: key)
        }

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ViewStereoCoreRegressionTests-\(UUID().uuidString)", isDirectory: true)
        tempWorkspaceDir = base.appendingPathComponent("Workspace", isDirectory: true)
        tempLibraryDir = base.appendingPathComponent("TestLibrary.vslib", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWorkspaceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempLibraryDir, withIntermediateDirectories: true)

        ud.set(true, forKey: "VS.useCentralLibrary")
        ud.set(tempLibraryDir.path, forKey: "VS.libraryURLPath")
        ud.set(false, forKey: "VS.keepRecipeAcrossImages")
        ud.set(ViewStereoWorkspaceMode.stereoRestore.rawValue, forKey: "VS.workspaceMode")
        ud.set(StereoRestoreTaskType.stereoCard.rawValue, forKey: "VS.restoreTaskType")
    }

    override func tearDown() async throws {
        let ud = UserDefaults.standard
        for (key, value) in savedDefaults {
            if let value {
                ud.set(value, forKey: key)
            } else {
                ud.removeObject(forKey: key)
            }
        }
        savedDefaults = [:]
        if let parent = tempWorkspaceDir?.deletingLastPathComponent() {
            try? FileManager.default.removeItem(at: parent)
        }
        tempWorkspaceDir = nil
        tempLibraryDir = nil
        try await super.tearDown()
    }

    // MARK: - Synthetic Image & Test Helpers

    /// 決定論的な特徴点付きステレオペア（左画像・右画像）を SBS として合成する
    private func makeSyntheticSBSStereoRGB(
        eyeWidth w: Int = 180,
        eyeHeight h: Int = 140,
        disparityPx: Int = 6,
        seed: Int = 1
    ) -> (rgb: [UInt8], width: Int, height: Int) {
        let fullW = w * 2
        var rgb = [UInt8](repeating: 0, count: fullW * h * 3)

        func sampleScene(x: Int, y: Int) -> (UInt8, UInt8, UInt8) {
            let cx = max(0, min(w - 1, x))
            let cy = max(0, min(h - 1, y))
            let bgR = Double(40 + (cx * 140) / max(1, w - 1))
            let bgG = Double(55 + (cy * 120) / max(1, h - 1))
            let bgB = Double(85 + ((cx + cy + seed * 17) % 90))
            var r = bgR, g = bgG, b = bgB

            // 高コントラストな幾何パターン（SIFT/特徴点対応を安定させるため）
            let gx = (cx + seed * 7) % 24
            let gy = (cy + seed * 11) % 24
            if gx < 4 || gy < 4 {
                r = min(255, r + 55)
                g = max(0, g - 30)
            }
            if ((cx / 18) + (cy / 18) + seed) % 2 == 0, (cx % 18) > 5, (cy % 18) > 5, (cx % 18) < 13, (cy % 18) < 13 {
                r = 220
                g = 190
                b = 60
            }
            let dx = cx - w / 2
            let dy = cy - h / 2
            if dx * dx + dy * dy < (min(w, h) / 4) * (min(w, h) / 4) {
                r = Double((cx * 5 + cy * 3 + seed * 29) % 210 + 30)
                g = Double((cx * 2 + cy * 7 + seed * 13) % 210 + 30)
                b = Double((cx * 4 + cy * 4 + seed * 41) % 210 + 30)
            }
            return (UInt8(clamping: Int(r)), UInt8(clamping: Int(g)), UInt8(clamping: Int(b)))
        }

        for y in 0..<h {
            for x in 0..<w {
                let (lr, lg, lb) = sampleScene(x: x, y: y)
                let (rr, rg, rb) = sampleScene(x: x + disparityPx, y: y)
                let lOff = (y * fullW + x) * 3
                let rOff = (y * fullW + (w + x)) * 3
                rgb[lOff] = lr
                rgb[lOff + 1] = lg
                rgb[lOff + 2] = lb
                rgb[rOff] = rr
                rgb[rOff + 1] = rg
                rgb[rOff + 2] = rb
            }
        }
        return (rgb, fullW, h)
    }

    /// 合成 Stereo Realist スライド画像（480x194, アスペクト比 ~2.47, 黒マウント＋左右対称矩形窓）
    private func makeSyntheticRealistSlideRGB(width w: Int = 480, height h: Int = 194) -> [UInt8] {
        var rgb = [UInt8](repeating: 14, count: w * h * 3)
        let lx0 = Int(Double(w) * 0.065), lx1 = Int(Double(w) * 0.285)
        let rx0 = Int(Double(w) * 0.715), rx1 = Int(Double(w) * 0.935)
        let y0 = Int(Double(h) * 0.14), y1 = Int(Double(h) * 0.86)

        for y in y0..<y1 {
            for x in lx0..<lx1 {
                let off = (y * w + x) * 3
                rgb[off] = UInt8(min(255, 80 + ((x - lx0) * 140) / max(1, lx1 - lx0)))
                rgb[off + 1] = UInt8(min(255, 110 + ((y - y0) * 110) / max(1, y1 - y0)))
                rgb[off + 2] = 175
            }
            for x in rx0..<rx1 {
                let off = (y * w + x) * 3
                rgb[off] = UInt8(min(255, 80 + ((x - rx0) * 140) / max(1, rx1 - rx0)))
                rgb[off + 1] = UInt8(min(255, 110 + ((y - y0) * 110) / max(1, y1 - y0)))
                rgb[off + 2] = 175
            }
        }
        return rgb
    }

    private func writePNG(rgb: [UInt8], width w: Int, height h: Int, to url: URL) throws {
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            rgba[i * 4] = rgb[i * 3]
            rgba[i * 4 + 1] = rgb[i * 3 + 1]
            rgba[i * 4 + 2] = rgb[i * 3 + 2]
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(
                width: w, height: h,
                bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "ViewStereoCoreRegressionTests", code: 1)
        }
        CGImageDestinationAddImage(dest, cg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    private func encodeJPEG(rgb: [UInt8], width w: Int, height h: Int) throws -> Data {
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            rgba[i * 4] = rgb[i * 3]
            rgba[i * 4 + 1] = rgb[i * 3 + 1]
            rgba[i * 4 + 2] = rgb[i * 3 + 2]
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        let outData = NSMutableData()
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(
                width: w, height: h,
                bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ),
              let dest = CGImageDestinationCreateWithData(outData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "ViewStereoCoreRegressionTests", code: 2)
        }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return outData as Data
    }

    /// 非同期ロード／処理完了を待機するヘルパー
    private func waitUntil(timeoutSeconds: Double = 8.0, condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return condition()
    }

    private func makeConfiguredViewModel(
        cardMode: StereoCardMode = .off,
        autoAlignOnLoad: Bool = false
    ) -> ViewStereoViewModel {
        let vm = ViewStereoViewModel()
        vm.stereoCardMode = cardMode
        vm.useCoreMLCardSegmentation = false
        vm.autoAlignOnLoad = autoAlignOnLoad
        vm.workspaceMode = .stereoRestore
        vm.interactionMode = .edit
        vm.batchInputFolder = tempWorkspaceDir
        return vm
    }

    // MARK: - 1. カード切替時の状態リセット・非汚染テスト

    func testItemSwitchResetsPerItemStateWithoutLeakage() async throws {
        let urlA = tempWorkspaceDir.appendingPathComponent("card_A.png")
        let urlB = tempWorkspaceDir.appendingPathComponent("card_B.png")
        let sbsA = makeSyntheticSBSStereoRGB(eyeWidth: 160, eyeHeight: 120, disparityPx: 4, seed: 1)
        let sbsB = makeSyntheticSBSStereoRGB(eyeWidth: 160, eyeHeight: 120, disparityPx: 8, seed: 2)
        try writePNG(rgb: sbsA.rgb, width: sbsA.width, height: sbsA.height, to: urlA)
        try writePNG(rgb: sbsB.rgb, width: sbsB.width, height: sbsB.height, to: urlB)

        let vm = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: false)
        vm.loadSingleSBSImage(url: urlA)
        let loadedA = await waitUntil { !vm.isProcessing && vm.leftURL == urlA && vm.hasLoadedImages }
        XCTAssertTrue(loadedA)

        // アイテム A で固有パラメータを大幅に変更する
        vm.isSwapped = true
        vm.windowShiftX = -18.5
        var dewarp = CardDewarpParams()
        dewarp.isEnabled = true
        dewarp.autoThetaMax = false
        dewarp.thetaMaxDeg = 16.0
        dewarp.topArch = 0.03
        dewarp.bottomArch = 0.03
        vm.cardDewarpParams = dewarp
        vm.stereoReconstructionMode = .singleEyeDepth(.left)

        // 未調整アイテム B へ切替
        vm.loadSingleSBSImage(url: urlB)
        let loadedB = await waitUntil { !vm.isProcessing && vm.leftURL == urlB && vm.hasLoadedImages }
        XCTAssertTrue(loadedB)

        // アイテム A の設定が B へ漏れていないことを検証
        XCTAssertFalse(vm.isSwapped)
        XCTAssertEqual(vm.windowShiftX, 0.0, accuracy: 1e-6)
        XCTAssertTrue(vm.cardDewarpParams.isIdentity)
        XCTAssertEqual(vm.stereoReconstructionMode, .trueStereo)
    }

    func testItemSwitchRestoresSavedPerItemSettings() async throws {
        let urlA = tempWorkspaceDir.appendingPathComponent("saved_A.png")
        let urlB = tempWorkspaceDir.appendingPathComponent("saved_B.png")
        let sbsA = makeSyntheticSBSStereoRGB(eyeWidth: 160, eyeHeight: 120, disparityPx: 4, seed: 3)
        let sbsB = makeSyntheticSBSStereoRGB(eyeWidth: 160, eyeHeight: 120, disparityPx: 6, seed: 4)
        try writePNG(rgb: sbsA.rgb, width: sbsA.width, height: sbsA.height, to: urlA)
        try writePNG(rgb: sbsB.rgb, width: sbsB.width, height: sbsB.height, to: urlB)

        let vm = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: false)
        vm.loadSingleSBSImage(url: urlA)
        let loadedA = await waitUntil { !vm.isProcessing && vm.leftURL == urlA && vm.hasLoadedImages }
        XCTAssertTrue(loadedA)

        vm.isSwapped = true
        vm.windowShiftX = -14.25
        var dewarp = CardDewarpParams()
        dewarp.isEnabled = true
        dewarp.autoThetaMax = false
        dewarp.thetaMaxDeg = 14.0
        dewarp.topArch = 0.025
        dewarp.bottomArch = 0.025
        vm.cardDewarpParams = dewarp
        vm.captureActiveItemSettingsToFolderMap(force: true)
        vm.saveWorkspaceFolderSettings(silent: true)

        // B へ切替 → A へ戻る
        vm.loadSingleSBSImage(url: urlB)
        let loadedB = await waitUntil { !vm.isProcessing && vm.leftURL == urlB }
        XCTAssertTrue(loadedB)
        XCTAssertFalse(vm.isSwapped)
        XCTAssertTrue(vm.cardDewarpParams.isIdentity)

        vm.loadSingleSBSImage(url: urlA)
        let reloadedA = await waitUntil { !vm.isProcessing && vm.leftURL == urlA }
        XCTAssertTrue(reloadedA)
        XCTAssertTrue(vm.isSwapped)
        XCTAssertEqual(vm.windowShiftX, -14.25, accuracy: 1e-4)
        XCTAssertTrue(vm.cardDewarpParams.isActive)
        XCTAssertEqual(vm.cardDewarpParams.thetaMaxDeg, 14.0, accuracy: 1e-4)
    }

    // MARK: - 2. モード遷移不変条件テスト

    func testModeTransitionsAndEffectiveBrowserPairingMode() {
        let vm = makeConfiguredViewModel(cardMode: .cropInner, autoAlignOnLoad: false)
        vm.batchPairingMode = .auto

        // Library モード中は workspaceMode に関わらず batchPairingMode を維持
        vm.enterLibraryMode()
        XCTAssertEqual(vm.interactionMode, .library)
        vm.workspaceMode = .convert2DTo3D
        XCTAssertEqual(vm.effectiveBrowserPairingMode, .auto)

        // Edit + convert2DTo3D のときのみ .sbsOnly になる契約
        vm.enterEditMode(targetWorkspaceMode: .convert2DTo3D)
        XCTAssertEqual(vm.interactionMode, .edit)
        XCTAssertEqual(vm.workspaceMode, .convert2DTo3D)
        XCTAssertEqual(vm.effectiveBrowserPairingMode, .sbsOnly)

        // Stereo Restore へ戻すと .auto に復帰
        vm.enterEditMode(targetWorkspaceMode: .stereoRestore)
        XCTAssertEqual(vm.workspaceMode, .stereoRestore)
        XCTAssertEqual(vm.effectiveBrowserPairingMode, .auto)

        // RestoreTaskType プリセット切替の連動契約
        vm.applyRestoreTaskType(.chaCha)
        XCTAssertEqual(vm.restoreTaskType, .chaCha)
        XCTAssertEqual(vm.stereoCardMode, .off)
        XCTAssertTrue(vm.usePersonMotionMask)

        vm.applyRestoreTaskType(.stereoPhoto)
        XCTAssertEqual(vm.restoreTaskType, .stereoPhoto)
        XCTAssertEqual(vm.stereoCardMode, .off)

        vm.applyRestoreTaskType(.stereoCard)
        XCTAssertEqual(vm.restoreTaskType, .stereoCard)
        XCTAssertNotEqual(vm.stereoCardMode, .off)
    }

    // MARK: - 3. 永続化後方互換 ＆ Recipe Undo/Redo テスト

    func testLegacySidecarV1ConversionAndMerge() throws {
        let imageURL = tempWorkspaceDir.appendingPathComponent("legacy_card.jpg")
        let sidecarURL = tempWorkspaceDir.appendingPathComponent("legacy_card.jpg.vstereo")
        let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 80, eyeHeight: 60)
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: imageURL)

        let v1JSON = """
        {
          "version": 1,
          "updatedAt": "2026-11-25T12:00:00Z",
          "sourceFilename": "legacy_card.jpg",
          "isSwapped": true,
          "windowShiftX": -22.5,
          "stereoCardModeRaw": "Keep Arch (Black)",
          "frameStyleRaw": "Arch",
          "autoColorModeRaw": "Match to Left",
          "keepOriginalAspectRatio": false,
          "virtualDepthBasePercent": 4.2,
          "depthGamma": 1.15,
          "exportLayoutRaw": "Spatial Photo (HEIC)",
          "exportImageFormatRaw": "PNG"
        }
        """
        try Data(v1JSON.utf8).write(to: sidecarURL)

        let vm = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: false)
        let mergedCount = vm.importAndMergeSidecarFiles(urls: [sidecarURL])
        XCTAssertEqual(mergedCount, 1)

        let saved = try XCTUnwrap(vm.folderSettingsMap["legacy_card.jpg"])
        XCTAssertTrue(saved.isSwapped)
        XCTAssertEqual(saved.windowShiftX, -22.5, accuracy: 1e-6)
        XCTAssertEqual(saved.stereoCardModeRaw, StereoCardMode.keepArchBlack.rawValue)
        XCTAssertEqual(saved.frameStyleRaw, StereoFrameStyle.arch.rawValue)
        XCTAssertEqual(saved.autoColorModeRaw, StereoAutoColorMode.left.rawValue)
        XCTAssertFalse(saved.keepOriginalAspectRatio)
        XCTAssertEqual(saved.virtualDepthBasePercent, 4.2, accuracy: 1e-6)
        XCTAssertEqual(saved.depthGamma, 1.15, accuracy: 1e-6)
        XCTAssertEqual(saved.exportLayoutRaw, StereoExportLayout.spatialPhoto.rawValue)
        XCTAssertEqual(saved.exportImageFormatRaw, StereoExportImageFormat.png.rawValue)
    }

    func testFolderSettingsLegacyV2AndCentralLibraryV1Migration() throws {
        // 1. 集中ライブラリ v1 混在レコード（settings + initialVerification 同居）を書き出し、load() が v2 分離マイグレーションすること
        let lib = ViewStereoLibraryManager.shared
        let itemsDir = lib.settingsItemsDirectory(for: tempWorkspaceDir)
        let autoDir = lib.settingsAutoDirectory(for: tempWorkspaceDir)
        try FileManager.default.createDirectory(at: itemsDir, withIntermediateDirectories: true)

        let relKey = "migrated_card.png"
        let vm = makeConfiguredViewModel(cardMode: .cropInner, autoAlignOnLoad: false)
        var itemSettings = vm.snapshotCurrentItemSettings()
        itemSettings.windowShiftX = -9.5
        itemSettings.isSwapped = true
        itemSettings.autoOptimalShiftX = -8.0

        let ver = InitialStereoVerificationRecord(
            verifiedAt: Date(timeIntervalSince1970: 1_765_000_000),
            statusKind: "ok",
            warningMessage: nil,
            verticalRMSE: 0.25,
            disparityRangePercent: 2.1,
            isPseudoscopic: false,
            isStereoMismatch: false,
            autoWindowShiftX: -8.0,
            autoIsSwapped: false,
            autoMaskGuide: nil,
            ocrBottomCaption: "Sample Archival Title"
        )
        let v1Record = LibraryItemRecord(
            version: 1,
            relKey: relKey,
            updatedAt: Date(timeIntervalSince1970: 1_765_000_000),
            settings: itemSettings,
            initialVerification: ver,
            fingerprint: nil
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let itemHash = lib.itemHash(for: relKey)
        let itemFileURL = itemsDir.appendingPathComponent("\(itemHash).json")
        try encoder.encode(v1Record).write(to: itemFileURL)

        let loadedDoc = try XCTUnwrap(WorkspaceFolderSettingsStore.load(from: tempWorkspaceDir))
        XCTAssertEqual(loadedDoc.items[relKey]?.windowShiftX ?? 0, -9.5, accuracy: 1e-6)
        XCTAssertEqual(loadedDoc.items[relKey]?.isSwapped, true)
        XCTAssertEqual(loadedDoc.initialVerifications?[relKey]?.ocrBottomCaption, "Sample Archival Title")

        // マイグレーション後は auto/<hash>.json が生成されていること
        let migratedAutoURL = autoDir.appendingPathComponent("\(itemHash).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: migratedAutoURL.path))
    }

    func testRecipeUndoRedoStackRoundTrip() async throws {
        let url = tempWorkspaceDir.appendingPathComponent("undo_test.png")
        let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 120, eyeHeight: 90)
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: url)

        let vm = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: false)
        vm.setSurfaceMode(.editor)
        vm.loadSingleSBSImage(url: url)
        let loaded = await waitUntil { !vm.isProcessing && vm.hasLoadedImages }
        XCTAssertTrue(loaded)

        let initialSnap = vm.snapshotCurrentItemSettings()
        XCTAssertFalse(vm.canUndoRecipe)

        // スナップショットを積んでレシピを変更
        vm.pushRecipeUndoSnapshot(actionName: "Adjust Shift & Polarity")
        vm.windowShiftX = -12.0
        vm.isNegativeInverted = true
        vm.cardMountPreset = .keystoneDark
        let editedSnap = vm.snapshotCurrentItemSettings()
        XCTAssertFalse(initialSnap.isSameValues(as: editedSnap))
        XCTAssertTrue(vm.canUndoRecipe)

        // Undo で完全復帰
        vm.undoRecipe()
        XCTAssertTrue(vm.snapshotCurrentItemSettings().isSameValues(as: initialSnap))
        XCTAssertTrue(vm.canRedoRecipe)

        // Redo で編集状態へ復帰
        vm.redoRecipe()
        XCTAssertTrue(vm.snapshotCurrentItemSettings().isSameValues(as: editedSnap))
    }

    // MARK: - 4. StereoPreviewCache 署名ゴールデンテスト

    func testPreviewCacheRecipeSignatureGoldenCompatibility() {
        let vm = makeConfiguredViewModel(cardMode: .cropInner, autoAlignOnLoad: false)
        vm.useCoreMLCardSegmentation = false
        vm.autoColorMode = .left
        vm.keepOriginalAspectRatio = true
        vm.usePersonMotionMask = true
        vm.useAttentionSaliency = true
        vm.removeUnilateralNoise = true
        vm.stereoReconstructionMode = .trueStereo
        vm.currentMaskGuideOverride = nil
        vm.cardDewarpParams = CardDewarpParams()

        let baseSig = vm.currentPreviewCacheRecipeSignature()
        XCTAssertEqual(
            baseSig,
            "Crop Inner|false|Match to Left|true|true|true|true|trueStereo|none"
        )

        // 水平 Dewarp のみ: 末尾に |v:... が付かない既存署名互換契約
        var hDewarp = CardDewarpParams()
        hDewarp.isEnabled = true
        hDewarp.autoThetaMax = false
        hDewarp.thetaMaxDeg = 16.0
        hDewarp.topArch = 0.04
        hDewarp.bottomArch = 0.03
        vm.cardDewarpParams = hDewarp
        let hSig = vm.currentPreviewCacheRecipeSignature()
        XCTAssertTrue(hSig.hasPrefix("\(baseSig)|dewarp:"))
        XCTAssertFalse(hSig.contains("|v:"))

        // 垂直 Dewarp 非ゼロ: 末尾に |v:... が付与される契約
        var vDewarp = hDewarp
        vDewarp.leftArch = 0.015
        vDewarp.rightArch = -0.02
        vDewarp.thetaYMaxDeg = 7.0
        vm.cardDewarpParams = vDewarp
        let vSig = vm.currentPreviewCacheRecipeSignature()
        XCTAssertTrue(vSig.contains("|v:0.0150,-0.0200,7.00"))

        // Metadata.matches(...) の厳格判定
        let meta = StereoPreviewCache.Metadata(
            width: 320,
            height: 240,
            windowShiftX: -5.5,
            isSwapped: false,
            isNegativeInverted: false,
            preservedArch: false,
            verticalRMSE: 0.2,
            disparityRangePercent: 2.0,
            savedAt: Date(),
            recipeSignature: vSig
        )
        XCTAssertTrue(meta.matches(expectedSignature: vSig, expectedWindowShiftX: -5.5, expectedIsSwapped: false, expectedIsNegativeInverted: false))
        XCTAssertFalse(meta.matches(expectedSignature: hSig, expectedWindowShiftX: -5.5, expectedIsSwapped: false, expectedIsNegativeInverted: false))
        XCTAssertFalse(meta.matches(expectedSignature: vSig, expectedWindowShiftX: -6.0, expectedIsSwapped: false, expectedIsNegativeInverted: false))
        XCTAssertFalse(meta.matches(expectedSignature: vSig, expectedWindowShiftX: -5.5, expectedIsSwapped: true, expectedIsNegativeInverted: false))
        XCTAssertFalse(meta.matches(expectedSignature: vSig, expectedWindowShiftX: -5.5, expectedIsSwapped: false, expectedIsNegativeInverted: true))
    }

    // MARK: - 5. メディアフォーマット別抽出＆バイパス経路テスト

    func testViewMasterExtractedPathBypassesCardSegmentation() async throws {
        let vmDir = tempWorkspaceDir
            .appendingPathComponent("ViewMaster_Extracted", isDirectory: true)
            .appendingPathComponent("SampleReel", isDirectory: true)
        try FileManager.default.createDirectory(at: vmDir, withIntermediateDirectories: true)
        let sceneURL = vmDir.appendingPathComponent("SampleReel_Scene01_SBS.png")

        let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 160, eyeHeight: 120)
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: sceneURL)
        XCTAssertTrue(ViewMasterReelProcessor.isViewMasterExtractedURL(sceneURL))

        let vm = makeConfiguredViewModel(cardMode: .cropInner, autoAlignOnLoad: false)
        vm.loadSingleSBSImage(url: sceneURL)
        let loaded = await waitUntil { !vm.isProcessing && vm.hasLoadedImages }
        XCTAssertTrue(loaded)

        // カード検出を確実にバイパスして等分 SBS (160x120) として読み込まれること
        XCTAssertNil(vm.currentMountContext)
        XCTAssertFalse(vm.makeCardMountConfig().preservedArchFromAI)
        XCTAssertEqual(vm.imageWidth, 160)
        XCTAssertEqual(vm.imageHeight, 120)
    }

    func testStereoRealistSlideExtractedAsSquareWithoutArch() async throws {
        let slideURL = tempWorkspaceDir.appendingPathComponent("realist_slide.png")
        let slideRGB = makeSyntheticRealistSlideRGB(width: 480, height: 194)
        try writePNG(rgb: slideRGB, width: 480, height: 194, to: slideURL)

        let vm = makeConfiguredViewModel(cardMode: .keepArchBlack, autoAlignOnLoad: false)
        vm.loadSingleSBSImage(url: slideURL)
        let loaded = await waitUntil { !vm.isProcessing && vm.hasLoadedImages }
        XCTAssertTrue(loaded)

        // Realist 専用検出が優先ヒットし、完全矩形・非アーチで抽出されること
        XCTAssertFalse(vm.makeCardMountConfig().preservedArchFromAI)
        let ctx = try XCTUnwrap(vm.currentMountContext)
        XCTAssertEqual(ctx.archParams.topRyRatio, 0.0, accuracy: 1e-6)
        XCTAssertEqual(ctx.archParams.botRyRatio, 0.0, accuracy: 1e-6)
        XCTAssertGreaterThan(vm.imageWidth, 80)
        XCTAssertLessThan(vm.imageWidth, 130)
    }

    func testMPOContainerExtractionSeparatesLeftAndRightFrames() throws {
        let w = 64, h = 48
        var redRGB = [UInt8](repeating: 0, count: w * h * 3)
        var blueRGB = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            redRGB[i * 3] = 230
            redRGB[i * 3 + 1] = 20
            redRGB[i * 3 + 2] = 20
            blueRGB[i * 3] = 20
            blueRGB[i * 3 + 1] = 30
            blueRGB[i * 3 + 2] = 235
        }
        let jpegL = try encodeJPEG(rgb: redRGB, width: w, height: h)
        let jpegR = try encodeJPEG(rgb: blueRGB, width: w, height: h)

        var mpoData = Data()
        mpoData.append(jpegL)
        mpoData.append(jpegR)
        let mpoURL = tempWorkspaceDir.appendingPathComponent("synthetic_pair.mpo")
        try mpoData.write(to: mpoURL)

        let pair = try XCTUnwrap(StereoImageIO.loadStereoPairFromContainer(url: mpoURL))
        XCTAssertEqual(pair.2, w)
        XCTAssertEqual(pair.3, h)
        let centerIdx = ((h / 2) * w + (w / 2)) * 3
        XCTAssertGreaterThan(pair.0[centerIdx], 190)     // 左フレームは赤支配
        XCTAssertLessThan(pair.0[centerIdx + 2], 60)
        XCTAssertGreaterThan(pair.1[centerIdx + 2], 190) // 右フレームは青支配
        XCTAssertLessThan(pair.1[centerIdx], 60)
    }

    func testDetectIs2DPhotoDistinguishesAsymmetric2DFromSBS() {
        let w = 240, h = 160
        // 左右非対称な 2D 写真（左は明るい水平帯、右は暗い垂直縞）
        var asymmetric = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let off = (y * w + x) * 3
                if x < w / 2 {
                    asymmetric[off] = UInt8(min(255, 190 + (y % 40)))
                    asymmetric[off + 1] = 210
                    asymmetric[off + 2] = 180
                } else {
                    let stripe: UInt8 = ((x / 8) % 2 == 0) ? 25 : 90
                    asymmetric[off] = stripe
                    asymmetric[off + 1] = stripe
                    asymmetric[off + 2] = 140
                }
            }
        }
        XCTAssertTrue(ViewStereoViewModel.detectIs2DPhoto(rgb: asymmetric, width: w, height: h))

        // 左右相関の高いステレオ SBS 画像は 2D 写真と誤認されないこと
        let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 160, eyeHeight: 120, disparityPx: 4, seed: 5)
        XCTAssertFalse(ViewStereoViewModel.detectIs2DPhoto(rgb: sbs.rgb, width: sbs.width, height: sbs.height))
    }

    // MARK: - 6. 単体読み込み vs バッチ検証整合 ＆ Static 合成ヘルパーテスト

    func testSingleAlignmentAndBatchVerificationParity() async throws {
        let sbsURL = tempWorkspaceDir.appendingPathComponent("parity_sbs.png")
        let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 220, eyeHeight: 160, disparityPx: 6, seed: 9)
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: sbsURL)

        // 1. 単体読み込み＋自動整準
        let vmSingle = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: true)
        vmSingle.inputInterpretation = .forceStereo
        vmSingle.loadSingleSBSImage(url: sbsURL)
        let aligned = await waitUntil(timeoutSeconds: 12.0) { !vmSingle.isProcessing && vmSingle.isAligned }
        XCTAssertTrue(aligned)
        let singleW = vmSingle.croppedWidth
        let singleH = vmSingle.croppedHeight
        let singleRMSE = vmSingle.verticalRMSE
        let singleShift = vmSingle.autoOptimalShiftX

        // 2. 同一アイテムに対して独立 ViewModel でバッチ検証（verifyOnly: true）を実行
        let vmBatch = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: true)
        vmBatch.inputInterpretation = .forceStereo
        let item = StereoBatchItem(
            baseName: "parity_sbs",
            displayLabel: "parity_sbs.png",
            leftURL: sbsURL,
            rightURL: nil
        )
        vmBatch.startBatchProcessing(
            inputDir: tempWorkspaceDir,
            itemsOverride: [item],
            verifyOnly: true,
            suppressCompletionUI: false
        )
        let batchDone = await waitUntil(timeoutSeconds: 12.0) { !vmBatch.isBatchRunning && vmBatch.batchCompletionSummary != nil }
        XCTAssertTrue(batchDone)
        XCTAssertEqual(vmBatch.batchCompletionSummary?.succeeded, 1)
        XCTAssertEqual(vmBatch.batchCompletionSummary?.failed, 0)
        XCTAssertEqual(vmBatch.batchCompletionSummary?.isVerifyOnly, true)

        // 単体経路とバッチ経路で切り出し寸法・垂直誤差・最適ウィンドウシフトが一致すること
        XCTAssertEqual(vmBatch.croppedWidth, singleW)
        XCTAssertEqual(vmBatch.croppedHeight, singleH)
        XCTAssertEqual(vmBatch.verticalRMSE, singleRMSE, accuracy: 0.15)
        XCTAssertEqual(vmBatch.autoOptimalShiftX, singleShift, accuracy: 1.5)
    }

    func testStaticImageComposersAndNegativeInvert() {
        let w = 24, h = 16
        var left = [UInt8](repeating: 0, count: w * h * 3)
        var right = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let off = (y * w + x) * 3
                left[off] = 200; left[off + 1] = 40; left[off + 2] = 60
                right[off] = 30; right[off + 1] = 180; right[off + 2] = 220
            }
        }

        // SBS / LRRL / Polarized / Anaglyph のサイズ・内容検証
        let sbs = StereoImageComposer.combineSBS(left: left, right: right, width: w, height: h)
        XCTAssertEqual(sbs.count, (w * 2) * h * 3)
        XCTAssertEqual(sbs[0], 200)
        XCTAssertEqual(sbs[w * 3], 30)

        let lrrl = StereoImageComposer.combineLRRL(left: left, right: right, width: w, height: h)
        XCTAssertEqual(lrrl.count, (w * 2) * (h * 2) * 3)

        let pol = StereoImageComposer.makePolarized(left: left, right: right, width: w, height: h)
        XCTAssertEqual(pol.count, w * h * 3)
        // 偶数行は左、奇数行は右
        XCTAssertEqual(pol[0], 200)
        XCTAssertEqual(pol[w * 3], 30)

        for anaType in [AnaglyphType.dubois, .color, .gray] {
            let ana = StereoImageComposer.makeAnaglyph(left: left, right: right, width: w, height: h, type: anaType)
            XCTAssertEqual(ana.count, w * h * 3)
        }

        // ネガポジ反転の対合性（2回適用で完全一致）
        var inverted = left
        StereoImageComposer.invertNegativeRGB(&inverted)
        XCTAssertEqual(inverted[0], 55)
        StereoImageComposer.invertNegativeRGB(&inverted)
        XCTAssertEqual(inverted, left)

        // 縮小プレビュー（通常縮小と 16px 下限クランプ契約の両方を検証）
        let largeRGB = [UInt8](repeating: 128, count: 64 * 48 * 3)
        let (downNormal, dnw, dnh) = StereoImageComposer.downsampleForPreview(largeRGB, width: 64, height: 48, maxDim: 32)
        XCTAssertEqual(dnw, 32)
        XCTAssertEqual(dnh, 24)
        XCTAssertEqual(downNormal.count, dnw * dnh * 3)

        let (downClamped, dcw, dch) = StereoImageComposer.downsampleForPreview(left, width: w, height: h, maxDim: 12)
        XCTAssertEqual(dcw, 16)
        XCTAssertEqual(dch, 16)
        XCTAssertEqual(downClamped.count, dcw * dch * 3)

        // 黒縁トリミング（マスクなし時はフリンジ除去の 1px 内側インセットにより 30-2=28, 32-2=30）
        var paddedL = [UInt8](repeating: 0, count: 40 * 40 * 3)
        var paddedR = [UInt8](repeating: 0, count: 40 * 40 * 3)
        var paddedMask = [UInt8](repeating: 0, count: 40 * 40)
        for y in 4..<36 {
            for x in 5..<35 {
                let off = (y * 40 + x) * 3
                paddedL[off] = 180; paddedL[off + 1] = 120; paddedL[off + 2] = 90
                paddedR[off] = 170; paddedR[off + 1] = 130; paddedR[off + 2] = 100
                paddedMask[y * 40 + x] = 255
            }
        }
        let trimmed = StereoImageComposer.trimToTightBoundingBox(left: paddedL, right: paddedR, width: 40, height: 40)
        XCTAssertEqual(trimmed.width, 28)
        XCTAssertEqual(trimmed.height, 30)

        // マスク指定時は厳密バウンディングボックス (30x32) を保持
        let trimmedWithMask = StereoImageComposer.trimToTightBoundingBox(left: paddedL, right: paddedR, mask: paddedMask, width: 40, height: 40)
        XCTAssertEqual(trimmedWithMask.width, 30)
        XCTAssertEqual(trimmedWithMask.height, 32)
    }

    /// Phase A-2: applyCylindricalDewarpRGB の UInt(bitPattern:) 並列化後の出力サイズ・画素整合・決定論性検証
    func testCylindricalDewarpRGBPixelIntegrityAndDeterminism() {
        let w = 65, h = 49
        var grad = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let off = (y * w + x) * 3
                grad[off] = UInt8((x * 255) / (w - 1))     // R: 水平グラデーション
                grad[off + 1] = UInt8((y * 255) / (h - 1)) // G: 垂直グラデーション
                grad[off + 2] = 120                        // B: 定数
            }
        }

        // 1. 恒等パラメータ時は完全無変更
        let identity = StereoImageComposer.applyCylindricalDewarpRGB(grad, width: w, height: h, curvature: 0.0, keystone: 0.0)
        XCTAssertEqual(identity, grad)

        // 2. 非ゼロ曲率＋台形補正で出力サイズ維持・B定数チャンネル保存・中央列の対称性検証
        let warped1 = StereoImageComposer.applyCylindricalDewarpRGB(grad, width: w, height: h, curvature: 0.4, keystone: 0.2)
        let warped2 = StereoImageComposer.applyCylindricalDewarpRGB(grad, width: w, height: h, curvature: 0.4, keystone: 0.2)
        XCTAssertEqual(warped1.count, w * h * 3)
        // 並列実行でも 100% 決定論的に同一結果となること
        XCTAssertEqual(warped1, warped2)

        // 定数チャンネル B=120 が全画素で保たれていること（バイリニア補間の IEEE754 切り捨て誤差 ±1 以内）
        for i in 0..<(w * h) {
            XCTAssertEqual(Int(warped1[i * 3 + 2]), 120, accuracy: 1)
        }
        // 中央列 (nx = 0) の R は水平変位ゼロのため 127±2 を維持、一方で bowPx により G は上方向へシフトすること
        let cx = w / 2, cy = h / 2
        let centerIdx = (cy * w + cx) * 3
        XCTAssertEqual(Int(warped1[centerIdx]), Int(grad[centerIdx]), accuracy: 2)
        XCTAssertLessThan(warped1[centerIdx + 1], grad[centerIdx + 1])
    }

    // MARK: - 7. Phase A-3: .vstereo v1/v2 Peek デコード・ラウンドトリップ ＆ Undo トランザクション検証

    func testSidecarV1PeekDecodeAndV2RoundTripAndMerge() throws {
        // 1. v1 JSON の Peek デコード → .v1 判別 & FolderItemSettings 透過変換
        let v1JSON = """
        {
          "version": 1,
          "updatedAt": "2026-11-25T12:00:00Z",
          "sourceFilename": "peek_v1.jpg",
          "isSwapped": true,
          "windowShiftX": -15.5,
          "stereoCardModeRaw": "Crop Inner",
          "frameStyleRaw": "Rounded",
          "autoColorModeRaw": "Match to Right",
          "keepOriginalAspectRatio": true,
          "virtualDepthBasePercent": 3.4,
          "depthGamma": 1.05,
          "exportLayoutRaw": "SBS",
          "exportImageFormatRaw": "JPEG"
        }
        """
        let decodedV1 = try XCTUnwrap(StereoSidecarCodec.decode(from: Data(v1JSON.utf8)))
        guard case .v1(let payloadV1) = decodedV1 else {
            return XCTFail("Expected .v1 sidecar decode")
        }
        XCTAssertEqual(payloadV1.sourceFilename, "peek_v1.jpg")
        let convertedFromV1 = decodedV1.toFolderItemSettings()
        XCTAssertTrue(convertedFromV1.isSwapped)
        XCTAssertEqual(convertedFromV1.windowShiftX, -15.5, accuracy: 1e-6)
        XCTAssertEqual(convertedFromV1.stereoCardModeRaw, StereoCardMode.cropInner.rawValue)

        // 2. v2 ドキュメントのエンコード → Peek デコード完全ラウンドトリップ（Dewarp・ネガ反転・赤スタンプ・キャプション保持）
        let vm = makeConfiguredViewModel(cardMode: .keepArchBlack, autoAlignOnLoad: false)
        vm.isSwapped = true
        vm.isNegativeInverted = true
        vm.removeRedStamp = true
        vm.windowShiftX = -19.25
        vm.cardBottomCaption = "1899 Full Moon Stereo Plate"
        var dewarp = CardDewarpParams()
        dewarp.isEnabled = true
        dewarp.autoThetaMax = false
        dewarp.thetaMaxDeg = 12.0
        dewarp.leftArch = 0.015
        dewarp.rightArch = -0.02
        dewarp.thetaYMaxDeg = 7.0
        vm.cardDewarpParams = dewarp

        let fullSettings = vm.snapshotCurrentItemSettings()
        let v2Doc = ViewStereoSidecarDocumentV2(
            appVersion: "0.3.8",
            updatedAt: Date(timeIntervalSince1970: 1_766_100_000),
            sourceFilename: "glass_plate_v2.png",
            settings: fullSettings
        )
        let encodedV2 = try StereoSidecarCodec.encodeV2(v2Doc)
        let decodedV2 = try XCTUnwrap(StereoSidecarCodec.decode(from: encodedV2))
        guard case .v2(let restoredV2) = decodedV2 else {
            return XCTFail("Expected .v2 sidecar decode")
        }
        XCTAssertEqual(restoredV2.schemaVersion, ViewStereoSidecarDocumentV2.currentSchemaVersion)
        XCTAssertEqual(restoredV2.appVersion, "0.3.8")
        XCTAssertEqual(restoredV2.sourceFilename, "glass_plate_v2.png")
        XCTAssertTrue(restoredV2.settings.isSameValues(as: fullSettings))

        // 3. v2 .vstereo ファイルをフォルダ設定へマージし、拡張フィールドが欠損なく統合されること
        let imgURL = tempWorkspaceDir.appendingPathComponent("glass_plate_v2.png")
        let sidecarV2URL = tempWorkspaceDir.appendingPathComponent("glass_plate_v2.png.vstereo")
        let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 80, eyeHeight: 60)
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: imgURL)
        try encodedV2.write(to: sidecarV2URL)

        let vmImport = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: false)
        let merged = vmImport.importAndMergeSidecarFiles(urls: [sidecarV2URL])
        XCTAssertEqual(merged, 1)
        let imported = try XCTUnwrap(vmImport.folderSettingsMap["glass_plate_v2.png"])
        XCTAssertEqual(imported.isNegativeInverted, true)
        XCTAssertEqual(imported.removeRedStamp, true)
        XCTAssertEqual(imported.cardBottomCaption, "1899 Full Moon Stereo Plate")
        XCTAssertEqual(imported.cardDewarpParams?.thetaYMaxDeg ?? 0.0, 7.0, accuracy: 1e-4)
    }

    func testRecipeSliderUndoTransactionAndWorkbenchPriority() async throws {
        let url = tempWorkspaceDir.appendingPathComponent("slider_undo.png")
        let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 120, eyeHeight: 90)
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: url)

        let vm = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: false)
        vm.setSurfaceMode(.editor)
        vm.loadSingleSBSImage(url: url)
        let loaded = await waitUntil { !vm.isProcessing && vm.hasLoadedImages }
        XCTAssertTrue(loaded)

        // 1. 無変化スライダードラッグでは履歴が積まれないこと
        vm.beginRecipeSliderUndo(actionName: "Window Shift")
        vm.endRecipeSliderUndo()
        XCTAssertFalse(vm.canUndoRecipe)

        // 2. ドラッグ中の複数回変更が 1 手に束ねられ、メニュータイトルへ反映されること
        vm.beginRecipeSliderUndo(actionName: "Window Shift")
        vm.windowShiftX = -4.0
        vm.windowShiftX = -9.5
        vm.windowShiftX = -16.0
        vm.endRecipeSliderUndo()
        XCTAssertTrue(vm.canUndoRecipe)
        XCTAssertTrue(vm.canPerformUndo)
        XCTAssertEqual(vm.undoRecipeActionName, "Window Shift")
        XCTAssertTrue(vm.undoMenuTitle.contains("Window Shift"))

        // 3. isWorkbenchMode == true のときは StereoWorkbenchSession 側 Undo が優先され、メインレシピ履歴を消費しないこと
        let session = StereoWorkbenchSession(vm: vm)
        vm.activeWorkbenchSession = session
        vm.isWorkbenchMode = true
        XCTAssertFalse(vm.canPerformUndo) // セッション側の履歴が空なので false
        vm.performUndo()
        XCTAssertEqual(vm.windowShiftX, -16.0, accuracy: 1e-6) // メインレシピは未消費
        XCTAssertTrue(vm.canUndoRecipe)

        // 4. ワークベンチ終了後はメイン画面の 1 手 Undo で開始前 (0.0) へ完全復帰
        vm.isWorkbenchMode = false
        XCTAssertTrue(vm.canPerformUndo)
        vm.performUndo()
        XCTAssertEqual(vm.windowShiftX, 0.0, accuracy: 1e-6)
        XCTAssertTrue(vm.canRedoRecipe)
    }

    // MARK: - 8. Phase A-4a: Send to Studio ステージング・調整レポート・Spatial Delivery 検証

    func testStudioHandoffStagingPackageAndDepthConventionMetadata() throws {
        let stagingDir = tempWorkspaceDir.appendingPathComponent("HandoffStaging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let w = 48, h = 32
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            rgb[i * 3] = 210; rgb[i * 3 + 1] = 140; rgb[i * 3 + 2] = 60
        }

        // StereoPair モード + windowShiftX = -15.0 → zeroDisparityPlane = 0.35
        let writtenStereo = try StereoExportCoordinator.writeStudioHandoffPackage(
            primaryRGB: rgb,
            width: w,
            height: h,
            title: "ArchivalCard_001",
            windowShiftX: -15.0,
            isDepthSynthesized: false,
            stagingRootURL: stagingDir
        )
        let readStereo = try StudioHandoffManager.readPackage(id: writtenStereo.id, stagingRootURL: stagingDir)
        XCTAssertEqual(readStereo.payload.sourceApp, "ViewStereo")
        XCTAssertEqual(readStereo.payload.sourceTitle, "ArchivalCard_001")
        XCTAssertEqual(readStereo.payload.depthConvention, .disparityNearHigh)
        XCTAssertEqual(readStereo.payload.zeroDisparityPlane ?? -1.0, 0.35, accuracy: 1e-6)
        XCTAssertEqual(readStereo.payload.metadata?["mode"], "StereoPair")
        XCTAssertEqual(readStereo.payload.imageWidth, w)
        XCTAssertEqual(readStereo.payload.imageHeight, h)
        XCTAssertEqual(readStereo.colorImage.width, w)

        // 2D3D モード + 極端なシフト値の [0, 1] クランプ検証
        let written2D3D = try StereoExportCoordinator.writeStudioHandoffPackage(
            primaryRGB: rgb,
            width: w,
            height: h,
            title: "Photo2D_002",
            windowShiftX: 120.0,
            isDepthSynthesized: true,
            stagingRootURL: stagingDir
        )
        let read2D3D = try StudioHandoffManager.readPackage(id: written2D3D.id, stagingRootURL: stagingDir)
        XCTAssertEqual(read2D3D.payload.zeroDisparityPlane ?? -1.0, 1.0, accuracy: 1e-6)
        XCTAssertEqual(read2D3D.payload.metadata?["mode"], "2D3D")
    }

    func testExportCoordinatorReportAndDeliveryCollection() throws {
        let outDir = tempWorkspaceDir.appendingPathComponent("ExportOut", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let w = 32, h = 24
        let left = [UInt8](repeating: 180, count: w * h * 3)
        let right = [UInt8](repeating: 120, count: w * h * 3)
        let srcURL = tempWorkspaceDir.appendingPathComponent("sample_card.png")
        let item = StereoBatchItem(baseName: "sample_card", displayLabel: "sample_card.png", leftURL: srcURL, rightURL: nil)

        // SBS + 調整レポート (_adj.txt) 書き出し
        let saved = StereoExportCoordinator.saveBatchRGBPair(
            left: left,
            right: right,
            width: w,
            height: h,
            baseName: "sample_card",
            item: item,
            srcWidth: w * 2,
            srcHeight: h,
            outDir: outDir,
            layout: .sbs,
            imageFormat: .jpeg,
            isSwapped: false,
            frameStyle: .off,
            saveReport: true,
            alignmentOutput: nil
        )
        XCTAssertTrue(saved)

        let imgOutURL = outDir.appendingPathComponent("sample_card_SBS.jpg")
        let reportURL = outDir.appendingPathComponent("sample_card_adj.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: imgOutURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: reportURL.path))

        let reportText = try String(contentsOf: reportURL, encoding: .utf8)
        XCTAssertTrue(reportText.contains("ViewStereo Batch 2D-3D Conversion Report"))
        XCTAssertTrue(reportText.contains("Output Size     : \(w) x \(h)"))

        // collectDeliveryItems は _adj.txt を除外・削除し、画像のみを SpatialDeliveryItem として返すこと
        let deliveryItems = try StereoExportCoordinator.collectDeliveryItems(in: outDir)
        XCTAssertEqual(deliveryItems.count, 1)
        XCTAssertEqual(deliveryItems.first?.url.lastPathComponent, "sample_card_SBS.jpg")
        XCTAssertEqual(deliveryItems.first?.kind, .image)
        XCTAssertFalse(FileManager.default.fileExists(atPath: reportURL.path))
    }

    // MARK: - 10. Phase A-4b: BatchWarningPolicy 判定 ＆ キャンセル・フォルダ切替復帰テスト

    func testBatchWarningPolicyAndCachedSkipDecisions() {
        // 1. 事前キャッシュ済みステータスによる高速スキップ判定
        XCTAssertEqual(
            StereoBatchProcessor.evaluateCachedStatusSkip(verifyOnly: false, warningPolicy: .skipWarnings, cachedStatus: .warning("Mismatch")),
            .skipWarning
        )
        XCTAssertEqual(
            StereoBatchProcessor.evaluateCachedStatusSkip(verifyOnly: false, warningPolicy: .skipWarnings, cachedStatus: .failed("Error")),
            .skipWarning
        )
        XCTAssertEqual(
            StereoBatchProcessor.evaluateCachedStatusSkip(verifyOnly: false, warningPolicy: .skipWarnings, cachedStatus: .completed),
            .process
        )
        XCTAssertEqual(
            StereoBatchProcessor.evaluateCachedStatusSkip(verifyOnly: false, warningPolicy: .onlyConvertWarningsTo3D, cachedStatus: .completed),
            .skipClean
        )
        XCTAssertEqual(
            StereoBatchProcessor.evaluateCachedStatusSkip(verifyOnly: false, warningPolicy: .onlyConvertWarningsTo3D, cachedStatus: .warning("Warn")),
            .process
        )
        // verifyOnly 時はキャッシュスキップを行わない
        XCTAssertEqual(
            StereoBatchProcessor.evaluateCachedStatusSkip(verifyOnly: true, warningPolicy: .skipWarnings, cachedStatus: .warning("Warn")),
            .process
        )

        // 2. 4 ポリシー ×（警告あり / なし / 整準失敗 / 2D ソース / verifyOnly）判定マトリクス
        XCTAssertEqual(
            StereoBatchProcessor.evaluateItemAction(verifyOnly: false, warningPolicy: .exportAll, alignmentSucceeded: true, hasWarning: true, is2DSource: false),
            .exportTrueStereo
        )
        XCTAssertEqual(
            StereoBatchProcessor.evaluateItemAction(verifyOnly: false, warningPolicy: .skipWarnings, alignmentSucceeded: true, hasWarning: true, is2DSource: false),
            .skipWarning
        )
        XCTAssertEqual(
            StereoBatchProcessor.evaluateItemAction(verifyOnly: false, warningPolicy: .convertWarningsTo3D, alignmentSucceeded: true, hasWarning: true, is2DSource: false),
            .convertTo2D3D
        )
        XCTAssertEqual(
            StereoBatchProcessor.evaluateItemAction(verifyOnly: false, warningPolicy: .onlyConvertWarningsTo3D, alignmentSucceeded: true, hasWarning: false, is2DSource: false),
            .skipClean
        )
        XCTAssertEqual(
            StereoBatchProcessor.evaluateItemAction(verifyOnly: false, warningPolicy: .onlyConvertWarningsTo3D, alignmentSucceeded: true, hasWarning: true, is2DSource: false),
            .convertTo2D3D
        )

        // 整準失敗時のサルベージ切替
        XCTAssertEqual(
            StereoBatchProcessor.evaluateItemAction(verifyOnly: false, warningPolicy: .exportAll, alignmentSucceeded: false, hasWarning: true, is2DSource: false),
            .failAlignment
        )
        XCTAssertEqual(
            StereoBatchProcessor.evaluateItemAction(verifyOnly: false, warningPolicy: .skipWarnings, alignmentSucceeded: false, hasWarning: true, is2DSource: false),
            .failAlignment
        )
        XCTAssertEqual(
            StereoBatchProcessor.evaluateItemAction(verifyOnly: false, warningPolicy: .convertWarningsTo3D, alignmentSucceeded: false, hasWarning: true, is2DSource: false),
            .convertTo2D3D
        )
        XCTAssertEqual(
            StereoBatchProcessor.evaluateItemAction(verifyOnly: true, warningPolicy: .convertWarningsTo3D, alignmentSucceeded: false, hasWarning: true, is2DSource: false),
            .failAlignment
        )

        // 2D 写真ソースの判定
        XCTAssertEqual(
            StereoBatchProcessor.evaluateItemAction(verifyOnly: false, warningPolicy: .onlyConvertWarningsTo3D, alignmentSucceeded: true, hasWarning: false, is2DSource: true),
            .skipClean
        )
        XCTAssertEqual(
            StereoBatchProcessor.evaluateItemAction(verifyOnly: false, warningPolicy: .exportAll, alignmentSucceeded: true, hasWarning: false, is2DSource: true),
            .convertTo2D3D
        )
        XCTAssertEqual(
            StereoBatchProcessor.evaluateItemAction(verifyOnly: true, warningPolicy: .onlyConvertWarningsTo3D, alignmentSucceeded: true, hasWarning: false, is2DSource: true),
            .convertTo2D3D
        )
    }

    func testBatchCancellationAndFolderSwitchResetsBusyState() async throws {
        let folderA = tempWorkspaceDir.appendingPathComponent("CancelFolderA", isDirectory: true)
        let folderB = tempWorkspaceDir.appendingPathComponent("CancelFolderB", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)

        var items: [StereoBatchItem] = []
        for idx in 0..<4 {
            let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 200, eyeHeight: 140, disparityPx: 5, seed: 20 + idx)
            let url = folderA.appendingPathComponent("cancel_item_\(idx).png")
            try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: url)
            items.append(StereoBatchItem(
                baseName: "cancel_item_\(idx)",
                displayLabel: "cancel_item_\(idx).png",
                leftURL: url,
                rightURL: nil
            ))
        }

        let vm = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: false)
        vm.inputInterpretation = .forceStereo

        // 1. ユーザーキャンセルで即座にビジーフラグが復帰し、完了サマリに wasCancelled = true が記録されること
        vm.startBatchProcessing(
            inputDir: folderA,
            itemsOverride: items,
            verifyOnly: true,
            suppressCompletionUI: false
        )
        XCTAssertTrue(vm.isBatchRunning)
        vm.cancelBatchProcessing()
        XCTAssertFalse(vm.isBatchRunning)
        XCTAssertEqual(vm.batchCurrentFile, "")

        let cancelSettled = await waitUntil(timeoutSeconds: 8.0) { vm.batchCompletionSummary?.wasCancelled == true }
        XCTAssertTrue(cancelSettled)
        XCTAssertFalse(vm.isBatchRunning)

        // 2. バッチ実行中のフォルダ切替で進行中タスクが中断され、バッチ／初期検証フラグが初期状態へ復帰すること
        vm.startBatchProcessing(
            inputDir: folderA,
            itemsOverride: items,
            verifyOnly: true,
            suppressCompletionUI: true
        )
        XCTAssertTrue(vm.isBatchRunning)
        vm.setWorkspaceRootFolder(folderB)
        XCTAssertFalse(vm.isBatchRunning)
        XCTAssertFalse(vm.isRunningInitialVerification)
        XCTAssertFalse(vm.isBlockingInitialVerification)
        XCTAssertEqual(vm.batchCurrentFile, "")
        XCTAssertEqual(vm.initialVerificationCurrentFile, "")
    }

    // MARK: - 11. Phase A-5: 動画セッション解放契約 ＆ 連続シーク世代 ID ガードテスト

    private final class MockVideoDepthSession: StereoVideoDepthSessionManaging, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var startCount: Int = 0
        private(set) var resetCount: Int = 0
        private(set) var endSessionReleaseFlags: [Bool] = []
        private(set) var processedFrameCount: Int = 0
        let engineLabel: String
        let disparityValueProvider: @Sendable (Int) -> Float

        init(
            engineLabel: String = "MockDepthPro2",
            disparityValueProvider: @escaping @Sendable (Int) -> Float = { _ in 0.65 }
        ) {
            self.engineLabel = engineLabel
            self.disparityValueProvider = disparityValueProvider
        }

        var activeEngineName: String { engineLabel }

        func startSession(preferredEngine: StudioDepthEngine) {
            lock.lock(); startCount += 1; lock.unlock()
        }

        func resetTemporalState() {
            lock.lock(); resetCount += 1; lock.unlock()
        }

        func processVideoFrame(
            cgImage: CGImage,
            rgb24: [UInt8],
            width: Int,
            height: Int,
            targetDisparityPercent: Double,
            depthGamma: Double,
            temporalSmoothing: Double,
            lockDepthRange: Bool,
            autoCutDetection: Bool
        ) -> (disparityMap: [Float], depthW: Int, depthH: Int, focusRatio: Double, cutDetected: Bool, engineName: String) {
            lock.lock()
            processedFrameCount += 1
            let callIndex = processedFrameCount
            lock.unlock()

            let dw = 16
            let dh = 12
            let val = disparityValueProvider(callIndex)
            let disp = [Float](repeating: val, count: dw * dh)
            // focusRatio に RGB 先頭チャンネルを反映させて世代識別に使えるようにする
            let focus = min(0.9, max(0.1, Double(rgb24.first ?? 128) / 255.0))
            return (disp, dw, dh, focus, false, engineLabel)
        }

        func endSession(releaseModel: Bool) {
            lock.lock()
            endSessionReleaseFlags.append(releaseModel)
            lock.unlock()
        }
    }

    private func makeMockDecodedFrame(width: Int = 32, height: Int = 24, r: UInt8, g: UInt8, b: UInt8, actualSeconds: Double) -> StereoVideoPlaybackBackend.DecodedPreviewFrame {
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for i in 0..<(width * height) {
            rgb[i * 3] = r
            rgb[i * 3 + 1] = g
            rgb[i * 3 + 2] = b
        }
        let cg = ViewStereoDepthSynthesizer.createCGImage(from: rgb, width: width, height: height)!
        return StereoVideoPlaybackBackend.DecodedPreviewFrame(
            rgb: rgb,
            cgImage: cg,
            width: width,
            height: height,
            actualSeconds: actualSeconds
        )
    }

    func testVideoSessionTeardownAcrossAllTransitions() async throws {
        final class SessionTracker: @unchecked Sendable {
            private let lock = NSLock()
            var sessions: [MockVideoDepthSession] = []
            func append(_ s: MockVideoDepthSession) {
                lock.lock(); sessions.append(s); lock.unlock()
            }
            func snapshot() -> [MockVideoDepthSession] {
                lock.lock(); defer { lock.unlock() }; return sessions
            }
        }
        let tracker = SessionTracker()
        let videoA = tempWorkspaceDir.appendingPathComponent("clip_A.mov")
        let videoB = tempWorkspaceDir.appendingPathComponent("clip_B.mov")
        let stillURL = tempWorkspaceDir.appendingPathComponent("still_after_video.png")
        let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 160, eyeHeight: 120, disparityPx: 4, seed: 31)
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: stillURL)

        let dummyFrame = makeMockDecodedFrame(r: 120, g: 140, b: 160, actualSeconds: 0.0)
        let backend = StereoVideoPlaybackBackend(
            makeSession: {
                let s = MockVideoDepthSession(engineLabel: "MockEngine")
                tracker.append(s)
                return s
            },
            loadMetadata: { url in
                VideoClipMetadata(
                    url: url,
                    durationSeconds: 10.0,
                    naturalWidth: 640,
                    naturalHeight: 360,
                    nominalFPS: 30.0,
                    estimatedFrameCount: 300,
                    hasAudio: false,
                    isHDR: false,
                    isLikelySBS: false
                )
            },
            decodePreviewFrame: { _, seconds, _, _ in
                StereoVideoPlaybackBackend.DecodedPreviewFrame(
                    rgb: dummyFrame.rgb,
                    cgImage: dummyFrame.cgImage,
                    width: dummyFrame.width,
                    height: dummyFrame.height,
                    actualSeconds: seconds
                )
            },
            synthesizeStereoPair: { baseRGB, _, _, _, _, _, _, _, _ in
                (baseRGB, baseRGB)
            }
        )

        let prevReleaseAfterGen = ViewStereoSettings.shared.releaseAIModelsAfterGeneration
        defer { ViewStereoSettings.shared.releaseAIModelsAfterGeneration = prevReleaseAfterGen }
        ViewStereoSettings.shared.releaseAIModelsAfterGeneration = true
        let coordinator = StereoVideoPlaybackCoordinator(backend: backend)
        let vm = ViewStereoViewModel(videoPlaybackCoordinator: coordinator)
        vm.useCoreMLCardSegmentation = false
        vm.stereoCardMode = .off
        vm.autoAlignOnLoad = false

        // 1. 動画 A ロード → 再生中もセッション常駐（releaseAIModelsAfterGeneration == true でも途中解放されない）
        vm.loadVideo(url: videoA)
        let loadedA = await waitUntil(timeoutSeconds: 5.0) { vm.isVideoLoaded && vm.videoMetadata != nil && vm.isAligned }
        XCTAssertTrue(loadedA)
        XCTAssertTrue(coordinator.hasActiveSession)
        XCTAssertEqual(tracker.snapshot().count, 1)
        let sessionA = tracker.snapshot()[0]
        XCTAssertEqual(sessionA.endSessionReleaseFlags, [])

        vm.toggleVideoPlayback()
        XCTAssertTrue(vm.isVideoPlaying)
        XCTAssertTrue(coordinator.hasActiveSession)

        // 2. 別動画 B ロード → 動画 A のセッションが releaseModel=true で確実に解放されること
        vm.loadVideo(url: videoB)
        let loadedB = await waitUntil(timeoutSeconds: 5.0) { vm.currentVideoURL == videoB && vm.videoMetadata?.url == videoB && vm.isAligned }
        XCTAssertTrue(loadedB)
        XCTAssertEqual(sessionA.endSessionReleaseFlags, [true])
        XCTAssertEqual(tracker.snapshot().count, 2)
        let sessionB = tracker.snapshot()[1]
        XCTAssertEqual(sessionB.endSessionReleaseFlags, [])

        // 3. 動画 B 再生中に静止画へ切替 → 再生タスクキャンセル＆セッション B が解放されること
        vm.toggleVideoPlayback()
        XCTAssertTrue(vm.isVideoPlaying)
        vm.loadSingleSBSImage(url: stillURL)
        XCTAssertFalse(vm.isVideoLoaded)
        XCTAssertFalse(vm.isVideoPlaying)
        XCTAssertFalse(coordinator.hasActiveSession)
        XCTAssertFalse(coordinator.hasRunningTasks)
        XCTAssertEqual(sessionB.endSessionReleaseFlags, [true])

        // 4. 動画 A 再ロード＆再生中 → resetToInitialState() で全タスクキャンセル＆セッション解放されること
        let stillLoaded = await waitUntil(timeoutSeconds: 5.0) { !vm.isProcessing }
        XCTAssertTrue(stillLoaded)
        vm.loadVideo(url: videoA)
        let reloadedA = await waitUntil(timeoutSeconds: 5.0) { vm.isVideoLoaded && vm.videoMetadata != nil && !vm.isProcessing }
        XCTAssertTrue(reloadedA)
        let sessionC = tracker.snapshot()[2]
        vm.toggleVideoPlayback()
        XCTAssertTrue(vm.isVideoPlaying)

        vm.resetToInitialState()
        XCTAssertFalse(vm.isVideoLoaded)
        XCTAssertFalse(vm.isVideoPlaying)
        XCTAssertFalse(coordinator.hasActiveSession)
        XCTAssertFalse(coordinator.hasRunningTasks)
        XCTAssertEqual(sessionC.endSessionReleaseFlags, [true])
    }

    func testVideoRapidSeekGenerationGuardAndSliderFollowup() async throws {
        let videoURL = tempWorkspaceDir.appendingPathComponent("rapid_seek.mov")
        let slowFrame = makeMockDecodedFrame(r: 51, g: 51, b: 51, actualSeconds: 1.0)     // focusRatio ≈ 0.20
        let fastFrame = makeMockDecodedFrame(r: 204, g: 204, b: 204, actualSeconds: 3.0)  // focusRatio ≈ 0.80

        let backend = StereoVideoPlaybackBackend(
            makeSession: { MockVideoDepthSession(engineLabel: "DepthPro2-Mock") },
            loadMetadata: { url in
                VideoClipMetadata(
                    url: url,
                    durationSeconds: 10.0,
                    naturalWidth: 640,
                    naturalHeight: 360,
                    nominalFPS: 30.0,
                    estimatedFrameCount: 300,
                    hasAudio: false,
                    isHDR: false,
                    isLikelySBS: false
                )
            },
            decodePreviewFrame: { _, seconds, _, _ in
                if abs(seconds - 1.0) < 0.25 {
                    // 古い世代シークを意図的に遅延させる
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    return slowFrame
                }
                return fastFrame
            },
            synthesizeStereoPair: { baseRGB, _, _, _, _, _, _, _, _ in
                (baseRGB, baseRGB)
            }
        )

        let coordinator = StereoVideoPlaybackCoordinator(backend: backend)
        let vm = ViewStereoViewModel(videoPlaybackCoordinator: coordinator)
        let meta = VideoClipMetadata(
            url: videoURL,
            durationSeconds: 10.0,
            naturalWidth: 640,
            naturalHeight: 360,
            nominalFPS: 30.0,
            estimatedFrameCount: 300,
            hasAudio: false,
            isHDR: false,
            isLikelySBS: false
        )
        coordinator.attachPreparedSessionForTesting(MockVideoDepthSession(engineLabel: "DepthPro2-Mock"), url: videoURL)
        vm.isVideoLoaded = true
        vm.currentVideoURL = videoURL
        vm.videoMetadata = meta
        vm.stereoReconstructionMode = .fullFrame2DDepth

        // 世代 1（1.0s・遅延＋ウォームアップ付き）直後に世代 2（3.0s・高速）を発行
        vm.seekVideoAndRender(to: 1.0, resetSession: true, isPlaybackFrame: false, progressiveWarmup: true)
        vm.seekVideoAndRender(to: 3.0, resetSession: true, isPlaybackFrame: false, progressiveWarmup: false)

        let settled = await waitUntil(timeoutSeconds: 5.0) {
            vm.isAligned && vm.statusMessage.contains("3.00s")
        }
        XCTAssertTrue(settled)

        // 世代 1 の遅延期間（180ms）を超えて待っても、古い結果やウォームアップが世代 2 を上書きしないこと
        try await Task.sleep(nanoseconds: 260_000_000)
        XCTAssertTrue(vm.statusMessage.contains("3.00s"), "Stale seek result overwrote newer generation: \(vm.statusMessage)")
        XCTAssertEqual(vm.lastDisparitySamples.count, 16 * 12)
        XCTAssertEqual(vm.farParallaxPercent, vm.virtualDepthBasePercent * 0.80, accuracy: 0.05)
        XCTAssertNotNil(vm.displayImage)

        // 動画フレーム適用後の立体感・ステレオウィンドウのスライダー追従が切れないこと
        vm.virtualDepthBasePercent = 4.5
        let depthUpdated = await waitUntil(timeoutSeconds: 3.0) {
            vm.lastDisparitySamples.count == 32 * 24
        }
        XCTAssertTrue(depthUpdated)
        vm.windowShiftX = 12.0
        XCTAssertEqual(vm.windowShiftX, 12.0, accuracy: 1e-6)
        XCTAssertNotNil(vm.displayImage)

        vm.clearVideoState()
    }

    // MARK: - 12. Phase A-6a: StereoVintageRestorationEngine 決定論性テスト

    func testVintageRestorationEngineToneAndContrastDeterminism() {
        let w = 48
        let h = 36
        var left = [UInt8](repeating: 0, count: w * h * 3)
        var right = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 3
                // 退色した低コントラストのセピア調合成画像
                let v = UInt8(85 + (x * 60) / max(1, w - 1) + (y * 25) / max(1, h - 1))
                left[idx] = v
                left[idx + 1] = UInt8(max(0, Int(v) - 10))
                left[idx + 2] = UInt8(max(0, Int(v) - 22))
                right[idx] = UInt8(min(255, Int(v) + 2))
                right[idx + 1] = UInt8(max(0, Int(v) - 8))
                right[idx + 2] = UInt8(max(0, Int(v) - 20))
            }
        }

        // 1. 恒等オプション時は入力と完全一致
        let identity = StereoVintageRestorationEngine.applyVintagePipeline(
            left: left,
            right: right,
            width: w,
            height: h,
            toneOptions: VintageRestorationOptions(),
            detailOptions: StereoDetailRestorationOptions(deblurStrength: 0.0, textureProtection: 0.60),
            colorOptions: StereoColorizationOptions(),
            removeRedStamp: false
        )
        XCTAssertEqual(identity.left, left)
        XCTAssertEqual(identity.right, right)

        // 2. Auto-Level + 局所コントラスト + Albumen Sepia トーン復元の決定論性（Core ML 非依存）
        let toneOpts = VintageRestorationOptions(
            autoLevelStrength: 0.75,
            localContrastStrength: 0.45,
            printTone: .albumenSepia
        )
        let detailOpts = StereoDetailRestorationOptions(deblurStrength: 0.0, textureProtection: 0.60)

        final class ProgressBox: @unchecked Sendable {
            private let lock = NSLock()
            var stages: [String] = []
            var lastProgress: Double = 0.0
            func recordStage(_ s: String) { lock.lock(); stages.append(s); lock.unlock() }
            func recordProgress(_ p: Double) { lock.lock(); lastProgress = p; lock.unlock() }
        }
        let box = ProgressBox()

        let run1 = StereoVintageRestorationEngine.applyVintagePipeline(
            left: left,
            right: right,
            width: w,
            height: h,
            toneOptions: toneOpts,
            detailOptions: detailOpts,
            colorOptions: StereoColorizationOptions(),
            removeRedStamp: false,
            stageChanged: { box.recordStage($0) },
            progress: { box.recordProgress($0) }
        )
        let run2 = StereoVintageRestorationEngine.applyVintagePipeline(
            left: left,
            right: right,
            width: w,
            height: h,
            toneOptions: toneOpts,
            detailOptions: detailOpts,
            colorOptions: StereoColorizationOptions(),
            removeRedStamp: false
        )

        XCTAssertEqual(run1.left.count, left.count)
        XCTAssertEqual(run1.right.count, right.count)
        XCTAssertEqual(run1.left, run2.left)
        XCTAssertEqual(run1.right, run2.right)
        XCTAssertNotEqual(run1.left, left)
        XCTAssertFalse(box.stages.isEmpty)
        XCTAssertEqual(box.lastProgress, 1.0, accuracy: 1e-6)
    }

    // MARK: - 13. Phase A-6b: StereoAlignmentEngine 並列ワープ決定論性 ＆ 異常診断テスト

    func testAlignmentEngineParallelWarpDeterminismAndIntersectionMask() throws {
        // 1. Metal 並列ワープの非競合スロット実行の決定論性（RGB + Alpha 4 スロット）
        let renderer = try XCTUnwrap(try? MetalWarpRenderer())
        let w = 64
        let h = 48
        var left = [UInt8](repeating: 0, count: w * h * 3)
        var right = [UInt8](repeating: 0, count: w * h * 3)
        var alphaL = [UInt8](repeating: 255, count: w * h)
        var alphaR = [UInt8](repeating: 255, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 3
                left[idx] = UInt8((x * 4) % 256)
                left[idx + 1] = UInt8((y * 5) % 256)
                left[idx + 2] = 128
                right[idx] = UInt8(((x + 3) * 4) % 256)
                right[idx + 1] = UInt8((y * 5) % 256)
                right[idx + 2] = 96
                if x < 4 && y < 4 {
                    alphaL[y * w + x] = 0
                    alphaR[y * w + x] = 0
                }
            }
        }
        let hL = HomographyGeometry.translation(dx: -1.5, dy: 0.0)
        let hR = HomographyGeometry.translation(dx: 1.5, dy: 0.0)

        let runA = try XCTUnwrap(StereoAlignmentEngine.runParallelWarps(
            renderer: renderer,
            warpSrcL: left,
            warpSrcR: right,
            width: w,
            height: h,
            shiftL: hL,
            shiftR: hR,
            cropOrigin: SIMD2<Double>(2, 2),
            dstWidth: 56,
            dstHeight: 40,
            alphaL: alphaL,
            alphaR: alphaR
        ))
        let runB = try XCTUnwrap(StereoAlignmentEngine.runParallelWarps(
            renderer: renderer,
            warpSrcL: left,
            warpSrcR: right,
            width: w,
            height: h,
            shiftL: hL,
            shiftR: hR,
            cropOrigin: SIMD2<Double>(2, 2),
            dstWidth: 56,
            dstHeight: 40,
            alphaL: alphaL,
            alphaR: alphaR
        ))
        XCTAssertEqual(runA.warpedL, runB.warpedL)
        XCTAssertEqual(runA.warpedR, runB.warpedR)
        XCTAssertEqual(runA.alphaL, runB.alphaL)
        XCTAssertEqual(runA.alphaR, runB.alphaR)
        XCTAssertEqual(runA.warpedL.count, 56 * 40 * 3)

        // 2. 交差マスク生成：通常時は AND、片側が大きく欠損（< 50%）した場合は大きい側へフォールバック
        let fullMask = [UInt8](repeating: 255, count: 100)
        var brokenMask = [UInt8](repeating: 0, count: 100)
        for i in 0..<30 { brokenMask[i] = 255 }
        let fallbackRes = StereoAlignmentEngine.buildIntersectionMask(alphaL: fullMask, alphaR: brokenMask, width: 10, height: 10)
        XCTAssertTrue(fallbackRes.usedFallback)
        XCTAssertEqual(fallbackRes.mask, fullMask)
        XCTAssertNotNil(fallbackRes.warningMessage)
    }

    func testAlignmentEngineQualityPseudoscopicAndUnilateralDamageDiagnostics() {
        // 1. 偽視判定：正視（下が負・上が正）は false、偽視（下が正・上が負）は true
        var orthoscopicSamples: [DisparitySample] = []
        var pseudoscopicSamples: [DisparitySample] = []
        for i in 0..<24 {
            let y = 20.0 + Double(i) * (460.0 / 23.0)
            let normY = y / 500.0
            let orthoP = 10.0 - 24.0 * normY
            orthoscopicSamples.append(DisparitySample(x: 200.0, y: y, parallax: orthoP, saliency: 0.5, foregroundWeight: 0.7))
            pseudoscopicSamples.append(DisparitySample(x: 200.0, y: y, parallax: -orthoP, saliency: 0.5, foregroundWeight: 0.7))
        }
        XCTAssertFalse(StereoAlignmentEngine.detectPseudoscopicParallax(samples: orthoscopicSamples, height: 500.0, isCardSource: false))
        XCTAssertTrue(StereoAlignmentEngine.detectPseudoscopicParallax(samples: pseudoscopicSamples, height: 500.0, isCardSource: false))

        // 2. ステレオ品質診断：特徴点不足・高 vRMSE 破綻・偽視警告・正常ペア
        let dummyMatches = (0..<24).map { i in
            StereoMatchPoint(x1: Double(i * 10), y1: 100, x2: Double(i * 10), y2: 100, weight: 1.0, isInlier: true)
        }
        let lowMatchQual = StereoAlignmentEngine.evaluateStereoQuality(
            matches: Array(dummyMatches.prefix(5)),
            samples: Array(orthoscopicSamples.prefix(5)),
            width: 500, height: 500, verticalRMSE: 0.5, isPseudoscopic: false, isSwapped: false
        )
        XCTAssertTrue(lowMatchQual.isMismatch)
        XCTAssertNotNil(lowMatchQual.warningText)

        let highRMSEQual = StereoAlignmentEngine.evaluateStereoQuality(
            matches: dummyMatches,
            samples: orthoscopicSamples,
            width: 500, height: 500, verticalRMSE: 9.5, isPseudoscopic: false, isSwapped: false
        )
        XCTAssertTrue(highRMSEQual.isMismatch)

        let pseudoWarnQual = StereoAlignmentEngine.evaluateStereoQuality(
            matches: dummyMatches,
            samples: pseudoscopicSamples,
            width: 500, height: 500, verticalRMSE: 0.6, isPseudoscopic: true, isSwapped: false
        )
        XCTAssertFalse(pseudoWarnQual.isMismatch)
        XCTAssertNotNil(pseudoWarnQual.warningText)

        let normalQual = StereoAlignmentEngine.evaluateStereoQuality(
            matches: dummyMatches,
            samples: orthoscopicSamples,
            width: 500, height: 500, verticalRMSE: 0.6, isPseudoscopic: false, isSwapped: false
        )
        XCTAssertFalse(normalQual.isMismatch)
        XCTAssertNil(normalQual.warningText)

        // 3. 片側破損評価：左眼に大きな白抜け欠損（> 10%）を作ると left が破損側として検出されること
        let dw = 128, dh = 128
        var left = [UInt8](repeating: 120, count: dw * dh * 3)
        var right = [UInt8](repeating: 120, count: dw * dh * 3)
        for y in 0..<dh {
            for x in 0..<dw {
                let idx = (y * dw + x) * 3
                let tex = UInt8(100 + ((x + y) % 40))
                left[idx] = tex; left[idx + 1] = tex; left[idx + 2] = tex
                right[idx] = tex; right[idx + 1] = tex; right[idx + 2] = tex
                // 左眼左上 48x48（全体の約 14%）を純白欠損にする
                if x < 48 && y < 48 {
                    left[idx] = 252; left[idx + 1] = 252; left[idx + 2] = 252
                }
            }
        }
        let dmg = StereoAlignmentEngine.evaluateUnilateralDamage(leftRGB: left, rightRGB: right, width: dw, height: dh)
        XCTAssertTrue(dmg.isDamaged)
        XCTAssertEqual(dmg.damagedSide, .left)
        XCTAssertGreaterThan(dmg.leftDefect, dmg.rightDefect)
    }

    // MARK: - 14. Phase A-6c: StereoWindowOptimizer ウィンドウ最適化 ＆ エルゴノミクス診断テスト

    func testWindowOptimizerDecisionErgonomicsAndOutlierFiltering() {
        // 1. 外れ値フィルタが孤立スパイク（-180px / +210px）を除去し正常帯域を保つこと
        var noisySamples: [DisparitySample] = []
        for i in 0..<24 {
            let x = 100.0 + Double(i % 6) * 140.0
            let y = 100.0 + Double(i / 6) * 120.0
            let p = -8.0 + Double(i % 5) * 3.0 // [-8, +4]
            noisySamples.append(DisparitySample(x: x, y: y, parallax: p, saliency: 0.5, foregroundWeight: 0.7))
        }
        noisySamples.append(DisparitySample(x: 400, y: 300, parallax: -180.0, saliency: 0.2, foregroundWeight: 0.7))
        noisySamples.append(DisparitySample(x: 420, y: 310, parallax: 210.0, saliency: 0.2, foregroundWeight: 0.7))

        let filtered = StereoWindowOptimizer.filterRobustDisparityOutliers(noisySamples, imageWidth: 1000.0)
        XCTAssertTrue(filtered.allSatisfy { $0.parallax >= -40.0 && $0.parallax <= 40.0 })
        XCTAssertGreaterThanOrEqual(filtered.count, 20)

        // 2. resolveWindowDecision が端帯域の飛び出し（ウィンドウ違反）を自動シフトで解消すること
        var edgeViolationSamples: [DisparitySample] = []
        for row in 0..<4 {
            for col in 0..<6 {
                let x = 40.0 + Double(col) * 180.0
                let y = 60.0 + Double(row) * 160.0
                // 左端 (x=40) に -10px の飛び出し、全体レンジは 16px（快適範囲内）
                let p = (col == 0) ? -10.0 : (-4.0 + Double(col) * 2.0)
                edgeViolationSamples.append(DisparitySample(x: x, y: y, parallax: p, saliency: 0.5, foregroundWeight: 0.7))
            }
        }
        let opts = StereoWindowOptimizer.makeWindowOptimizationOptions(preserveArch: false)
        let decision = StereoWindowOptimizer.resolveWindowDecision(
            samples: edgeViolationSamples,
            width: 1000.0,
            height: 600.0,
            preserveArch: false,
            isCardSource: false,
            options: opts
        )
        XCTAssertGreaterThan(decision.optimalShiftX, 5.0)
        XCTAssertFalse(decision.hasWindowViolationRisk)

        // 3. evaluateWindowErgonomics：負シフトで端違反が検出され、正シフトで解消・視差レンジ比率が一致すること
        let ergViolating = StereoWindowOptimizer.evaluateWindowErgonomics(
            samples: edgeViolationSamples,
            shiftX: 0.0,
            imageWidth: 1000.0,
            imageHeight: 600.0,
            cropWidth: 1000
        )
        XCTAssertTrue(ergViolating.hasWindowViolationRisk)
        XCTAssertTrue(ergViolating.requiresFloatingWindow)
        XCTAssertEqual(ergViolating.nearPct, -1.0, accuracy: 0.05)

        let ergSafe = StereoWindowOptimizer.evaluateWindowErgonomics(
            samples: edgeViolationSamples,
            shiftX: 12.0,
            imageWidth: 1000.0,
            imageHeight: 600.0,
            cropWidth: 1000
        )
        XCTAssertFalse(ergSafe.hasWindowViolationRisk)
        XCTAssertGreaterThan(ergSafe.nearPct, 0.0)
        XCTAssertEqual(ergSafe.dispRangePct, ergViolating.dispRangePct, accuracy: 0.05)

        // 4. 一元化された makeDepthDisparitySamples（16x12）と computeDepthWindowSetup（32x24）
        let dispMap = [Float](repeating: 0.6, count: 16 * 12)
        let gridSamples = StereoWindowOptimizer.makeDepthDisparitySamples(
            disparityMap: dispMap,
            depthW: 16,
            depthH: 12,
            imageWidth: 800,
            imageHeight: 600,
            targetDisparityPercent: 3.0,
            depthGamma: 1.0,
            focusRatio: 0.5
        )
        XCTAssertEqual(gridSamples.count, 16 * 12)

        let depthSetup = StereoWindowOptimizer.computeDepthWindowSetup(
            disparityMap: dispMap,
            depthW: 16,
            depthH: 12,
            imageWidth: 800,
            imageHeight: 600,
            targetDisparityPercent: 3.0,
            depthGamma: 1.0,
            saliencyMap: nil,
            useSaliency: false,
            preserveArch: false
        )
        XCTAssertEqual(depthSetup.samples.count, 32 * 24)
        XCTAssertFalse(depthSetup.hasWindowViolationRisk)
        XCTAssertGreaterThanOrEqual(depthSetup.focusRatio, 0.55)
    }

    // MARK: - 15. Phase B-1: StereoMediaIngestor 遅延デコード・アダプタ優先順・拡張差し込みテスト

    private func makeSyntheticStereoviewCardRGB(width: Int = 600, height: Int = 340) -> [UInt8] {
        // クリーム色台紙 (230, 215, 185) の上に左右 2 枚のコントラスト豊かな写真領域を配置
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 3
                rgb[idx] = 230; rgb[idx + 1] = 215; rgb[idx + 2] = 185
            }
        }
        let lBox = (x0: 42, x1: 288, y0: 36, y1: 304)
        let rBox = (x0: 312, x1: 558, y0: 36, y1: 304)
        for box in [lBox, rBox] {
            for y in box.y0..<box.y1 {
                for x in box.x0..<box.x1 {
                    let idx = (y * width + x) * 3
                    let rx = x - box.x0
                    let ry = y - box.y0
                    let v = UInt8(35 + ((rx * 3 + ry * 5) % 85))
                    rgb[idx] = v
                    rgb[idx + 1] = UInt8(max(20, Int(v) - 8))
                    rgb[idx + 2] = UInt8(max(15, Int(v) - 16))
                }
            }
        }
        return rgb
    }

    func testMediaIngestorLazyDecodeSkipsSingleFrameForSeparateLRAndContainer() throws {
        let w = 80, h = 60
        let leftRGB = [UInt8](repeating: 210, count: w * h * 3)
        let rightRGB = [UInt8](repeating: 90, count: w * h * 3)

        let leftURL = tempWorkspaceDir.appendingPathComponent("pair_L.png")
        let rightURL = tempWorkspaceDir.appendingPathComponent("pair_R.png")
        try writePNG(rgb: leftRGB, width: w, height: h, to: leftURL)
        try writePNG(rgb: rightRGB, width: w, height: h, to: rightURL)

        // 1. SeparateLRPair 経路：単一フレーム RGB デコード回数は 0 回
        let sepCtx = StereoIngestionContext(
            leftURL: leftURL,
            rightURL: rightURL,
            interpretation: .auto
        )
        let sepMedia = try XCTUnwrap(StereoMediaIngestor.shared.ingest(
            context: sepCtx,
            cardMode: .keepArchBlack,
            useCoreML: false
        ))
        XCTAssertEqual(sepMedia.detectedKind, .separateLRPair)
        XCTAssertEqual(sepCtx.singleFrameDecodeCount, 0)
        XCTAssertEqual(sepCtx.separatePairDecodeCount, 1)
        XCTAssertEqual(sepMedia.width, w)
        XCTAssertEqual(sepMedia.height, h)
        XCTAssertFalse(sepMedia.is2DPhoto)

        // 2. StereoContainer (MPO) 経路：単一フレーム RGB デコード回数は 0 回
        let jpegL = try encodeJPEG(rgb: leftRGB, width: w, height: h)
        let jpegR = try encodeJPEG(rgb: rightRGB, width: w, height: h)
        var mpoData = Data()
        mpoData.append(jpegL)
        mpoData.append(jpegR)
        let mpoURL = tempWorkspaceDir.appendingPathComponent("lazy_test.mpo")
        try mpoData.write(to: mpoURL)

        let containerCtx = StereoIngestionContext(
            leftURL: mpoURL,
            rightURL: nil,
            interpretation: .auto
        )
        let containerMedia = try XCTUnwrap(StereoMediaIngestor.shared.ingest(
            context: containerCtx,
            cardMode: .keepArchBlack,
            useCoreML: false
        ))
        XCTAssertEqual(containerMedia.detectedKind, .stereoContainer)
        XCTAssertTrue(containerMedia.isContainerStereo)
        XCTAssertEqual(containerCtx.singleFrameDecodeCount, 0)
        XCTAssertEqual(containerCtx.containerDecodeCount, 1)
        XCTAssertEqual(containerMedia.width, w)
        XCTAssertEqual(containerMedia.height, h)
    }

    func testMediaIngestorAdapterPriorityAndRawMountContextPreservation() throws {
        // 1. Force2D は明示的 .force2D 時のみ発火し、StereoContainer / Realist / Card より優先されること
        let w = 80, h = 60
        let dummyRGB = [UInt8](repeating: 200, count: w * h * 3)
        let dummyURL = tempWorkspaceDir.appendingPathComponent("priority_force2d.heic")

        let force2DCtx = StereoIngestionContext(
            leftURL: dummyURL,
            rightURL: nil,
            isViewMasterScene: false,
            interpretation: .force2D,
            singleRGBDecoder: { _ in (dummyRGB, w, h) },
            containerPairDecoder: { _ in (dummyRGB, dummyRGB, w, h) }
        )
        let force2DMedia = try XCTUnwrap(StereoMediaIngestor.shared.ingest(
            context: force2DCtx,
            cardMode: .keepArchBlack,
            useCoreML: false
        ))
        XCTAssertEqual(force2DMedia.detectedKind, .monocular2DPhoto)
        XCTAssertTrue(force2DMedia.is2DPhoto)
        XCTAssertFalse(force2DMedia.isContainerStereo)
        XCTAssertEqual(force2DCtx.containerDecodeCount, 0)
        XCTAssertEqual(force2DCtx.singleFrameDecodeCount, 1)

        // 同じ入力でも .auto 指定時は Force2D が発火せず StereoContainerAdapter が優先されること
        let autoContainerCtx = StereoIngestionContext(
            leftURL: dummyURL,
            rightURL: nil,
            isViewMasterScene: false,
            interpretation: .auto,
            singleRGBDecoder: { _ in (dummyRGB, w, h) },
            containerPairDecoder: { _ in (dummyRGB, dummyRGB, w, h) }
        )
        let autoContainerMedia = try XCTUnwrap(StereoMediaIngestor.shared.ingest(
            context: autoContainerCtx,
            cardMode: .keepArchBlack,
            useCoreML: false
        ))
        XCTAssertEqual(autoContainerMedia.detectedKind, .stereoContainer)
        XCTAssertEqual(autoContainerCtx.singleFrameDecodeCount, 0)
        XCTAssertEqual(autoContainerCtx.containerDecodeCount, 1)

        // 2. ViewMaster 抽出済みパスはカード検出を確実にバイパスすること
        let vmDir = tempWorkspaceDir
            .appendingPathComponent("ViewMaster_Extracted", isDirectory: true)
            .appendingPathComponent("PriorityReel", isDirectory: true)
        try FileManager.default.createDirectory(at: vmDir, withIntermediateDirectories: true)
        let vmURL = vmDir.appendingPathComponent("PriorityReel_Scene02_SBS.png")
        let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 160, eyeHeight: 120, disparityPx: 4, seed: 41)
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: vmURL)

        let vmMedia = try XCTUnwrap(StereoMediaIngestor.shared.ingest(
            leftURL: vmURL,
            cardMode: .keepArchBlack,
            useCoreML: false,
            interpretation: .auto
        ))
        XCTAssertEqual(vmMedia.detectedKind, .viewMasterScene)
        XCTAssertFalse(vmMedia.preservedArch)
        XCTAssertNil(vmMedia.rawMountContext)
        XCTAssertNil(vmMedia.mountContext)
        XCTAssertEqual(vmMedia.width, 160)

        // 3. StereoRealist は preservedArch == false かつ専用種別で抽出されること
        let realistURL = tempWorkspaceDir.appendingPathComponent("priority_realist.png")
        let realistRGB = makeSyntheticRealistSlideRGB(width: 480, height: 194)
        try writePNG(rgb: realistRGB, width: 480, height: 194, to: realistURL)

        let realistMedia = try XCTUnwrap(StereoMediaIngestor.shared.ingest(
            leftURL: realistURL,
            cardMode: .keepArchBlack,
            useCoreML: false,
            interpretation: .auto
        ))
        XCTAssertEqual(realistMedia.detectedKind, .stereoRealistSlide)
        XCTAssertFalse(realistMedia.preservedArch)
        XCTAssertNotNil(realistMedia.rawMountContext)

        // 4. StereoviewCard + Dewarp 指定時：Stage 0 無加工 rawMountContext と実効抽出ペアが分離保持されること
        let cardURL = tempWorkspaceDir.appendingPathComponent("priority_card.png")
        let cardRGB = makeSyntheticStereoviewCardRGB(width: 600, height: 340)
        try writePNG(rgb: cardRGB, width: 600, height: 340, to: cardURL)

        var dewarp = CardDewarpParams()
        dewarp.isEnabled = true
        dewarp.autoThetaMax = false
        dewarp.thetaMaxDeg = 14.0
        dewarp.topArch = 0.02
        dewarp.bottomArch = 0.02
        let cardMedia = try XCTUnwrap(StereoMediaIngestor.shared.ingest(
            leftURL: cardURL,
            cardMode: .keepArchBlack,
            useCoreML: false,
            interpretation: .auto,
            overrides: StereoIngestionOverrides(maskGuideOverride: nil, dewarpParams: dewarp)
        ))
        XCTAssertEqual(cardMedia.detectedKind, .stereoviewCard)
        XCTAssertTrue(cardMedia.didApplyDewarpOrOverride)
        let rawCtx = try XCTUnwrap(cardMedia.rawMountContext)
        let effCtx = try XCTUnwrap(cardMedia.mountContext)
        // 無加工 cardRGB と rawSegMask は Dewarp 適用後も改変されず保持されていること
        XCTAssertEqual(rawCtx.cardWidth, 600)
        XCTAssertEqual(rawCtx.cardHeight, 340)
        XCTAssertEqual(rawCtx.cardRGB, effCtx.cardRGB)
        XCTAssertEqual(rawCtx.rawSegMaskL, effCtx.rawSegMaskL)
        XCTAssertEqual(rawCtx.rawSegMaskR, effCtx.rawSegMaskR)
        XCTAssertGreaterThan(cardMedia.width, 100)
        XCTAssertGreaterThan(cardMedia.height, 100)
    }

    func testMediaIngestorPluggableVerascopeAdapterWithPolarityHint() throws {
        // 次期トラック③ Vérascope ガラス乾板アダプタの差し込み実証（既存アダプタ無改修）
        struct DummyVerascopeAdapter: StereoPairExtractorAdapter {
            let kind: StereoDetectedMediaKind = .verascopeGlassPlate

            func tryExtract(
                context: StereoIngestionContext,
                cardMode: StereoCardMode,
                useCoreML: Bool,
                overrides: StereoIngestionOverrides?
            ) -> StereoIngestedMedia? {
                guard context.rightURL == nil,
                      context.interpretation != .force2D,
                      context.leftURL.lastPathComponent.lowercased().contains("verascope") else {
                    return nil
                }
                guard let decoded = context.decodedSingleRGB() else { return nil }
                let split = StereoMediaIngestor.splitSideBySideHalf(
                    rgb: decoded.rgb,
                    width: decoded.width,
                    height: decoded.height
                )
                return StereoIngestedMedia(
                    detectedKind: .verascopeGlassPlate,
                    leftRGB: split.left,
                    rightRGB: split.right,
                    width: split.width,
                    height: split.height,
                    preservedArch: false,
                    rawMountContext: nil,
                    mountContext: nil,
                    is2DPhoto: false,
                    isContainerStereo: false,
                    polarityHint: StereoPolarityHint(
                        isNegativeSuspected: true,
                        isPseudoscopicSuspected: true,
                        isPerEyeMirroredSuspected: true
                    ),
                    segGateReport: nil,
                    didApplyDewarpOrOverride: false
                )
            }
        }

        let customIngestor = StereoMediaIngestor(
            adapters: StereoMediaIngestor.defaultAdapters(insertingBeforeStereoviewCard: [DummyVerascopeAdapter()])
        )

        let veraURL = tempWorkspaceDir.appendingPathComponent("verascope_45x107_neg.png")
        let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 140, eyeHeight: 100, disparityPx: 4, seed: 55)
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: veraURL)

        let veraMedia = try XCTUnwrap(customIngestor.ingest(
            leftURL: veraURL,
            cardMode: .keepArchBlack,
            useCoreML: false,
            interpretation: .auto
        ))
        XCTAssertEqual(veraMedia.detectedKind, .verascopeGlassPlate)
        XCTAssertEqual(
            veraMedia.polarityHint,
            StereoPolarityHint(
                isNegativeSuspected: true,
                isPseudoscopicSuspected: true,
                isPerEyeMirroredSuspected: true
            )
        )
        XCTAssertEqual(veraMedia.width, 140)
        XCTAssertEqual(veraMedia.height, 100)

        // 非該当ファイルはダミーアダプタを通り抜け、既存のフォールバックチェーンで正常動作すること
        let normalURL = tempWorkspaceDir.appendingPathComponent("regular_sbs_scene.png")
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: normalURL)
        let normalMedia = try XCTUnwrap(customIngestor.ingest(
            leftURL: normalURL,
            cardMode: .off,
            useCoreML: false,
            interpretation: .forceStereo
        ))
        XCTAssertEqual(normalMedia.detectedKind, .rawSideBySide)
        XCTAssertEqual(normalMedia.polarityHint, StereoPolarityHint())
    }

    // MARK: - 14. Phase B-2: 直交 2 軸モード正規化（StudioSurfaceMode × StudioPipelineMode）検証

    /// 混在フォルダでの「ステレオカード → 2D 動画 → ステレオカード」往復時に
    /// monocular2DTo3D が残留せず、workspaceDefaultPipelineMode と effectiveItemPipelineMode が分離されることを検証
    func testMixedFolderVideoRoundTripDoesNotLeakMonocularPipeline() async throws {
        let cardA = tempWorkspaceDir.appendingPathComponent("mixed_card_A.png")
        let cardB = tempWorkspaceDir.appendingPathComponent("mixed_card_B.png")
        let videoURL = tempWorkspaceDir.appendingPathComponent("mixed_clip.mov")
        let sbsA = makeSyntheticSBSStereoRGB(eyeWidth: 120, eyeHeight: 90, disparityPx: 4, seed: 61)
        let sbsB = makeSyntheticSBSStereoRGB(eyeWidth: 120, eyeHeight: 90, disparityPx: 5, seed: 62)
        try writePNG(rgb: sbsA.rgb, width: sbsA.width, height: sbsA.height, to: cardA)
        try writePNG(rgb: sbsB.rgb, width: sbsB.width, height: sbsB.height, to: cardB)

        let dummyFrame = makeMockDecodedFrame(r: 90, g: 130, b: 170, actualSeconds: 0.0)
        let backend = StereoVideoPlaybackBackend(
            makeSession: { MockVideoDepthSession(engineLabel: "MockEngine") },
            loadMetadata: { url in
                VideoClipMetadata(
                    url: url,
                    durationSeconds: 5.0,
                    naturalWidth: 320,
                    naturalHeight: 180,
                    nominalFPS: 30.0,
                    estimatedFrameCount: 150,
                    hasAudio: false,
                    isHDR: false,
                    isLikelySBS: false
                )
            },
            decodePreviewFrame: { _, seconds, _, _ in
                StereoVideoPlaybackBackend.DecodedPreviewFrame(
                    rgb: dummyFrame.rgb,
                    cgImage: dummyFrame.cgImage,
                    width: dummyFrame.width,
                    height: dummyFrame.height,
                    actualSeconds: seconds
                )
            },
            synthesizeStereoPair: { baseRGB, _, _, _, _, _, _, _, _ in
                (baseRGB, baseRGB)
            }
        )

        let coordinator = StereoVideoPlaybackCoordinator(backend: backend)
        let vm = ViewStereoViewModel(videoPlaybackCoordinator: coordinator)
        vm.useCoreMLCardSegmentation = false
        vm.stereoCardMode = .off
        vm.autoAlignOnLoad = false
        vm.inputInterpretation = .forceStereo
        vm.switchPipelineMode(to: .stereoRestore(taskPreset: .stereoCard), reloadCurrentItemIfNeeded: false)
        vm.setSurfaceMode(.editor)

        // 1. ステレオカード A ロード → stereoRestore が実効パイプライン
        vm.loadSingleSBSImage(url: cardA)
        let loadedA = await waitUntil { !vm.isProcessing && vm.hasLoadedImages }
        XCTAssertTrue(loadedA)
        XCTAssertEqual(vm.workspaceDefaultPipelineMode, .stereoRestore(taskPreset: .stereoCard))
        XCTAssertEqual(vm.effectiveItemPipelineMode, .stereoRestore(taskPreset: .stereoCard))
        XCTAssertEqual(vm.effectiveInputInterpretation, .forceStereo)
        XCTAssertTrue(vm.canEnterWorkbench)

        // 2. 混在 2D 動画へ切替 → effectiveItemPipelineMode のみ .monocular2DTo3D になり、既定モードは維持される
        vm.loadVideo(url: videoURL)
        let loadedV = await waitUntil(timeoutSeconds: 5.0) { vm.isVideoLoaded && vm.videoMetadata != nil && vm.isAligned }
        XCTAssertTrue(loadedV)
        XCTAssertEqual(vm.workspaceDefaultPipelineMode, .stereoRestore(taskPreset: .stereoCard))
        XCTAssertEqual(vm.effectiveItemPipelineMode, .monocular2DTo3D)
        XCTAssertEqual(vm.effectiveInputInterpretation, .force2D)
        XCTAssertEqual(vm.workspaceDefaultInputInterpretation, .forceStereo)
        XCTAssertFalse(vm.canEnterWorkbench)
        XCTAssertFalse(vm.setSurfaceMode(.workbench))
        XCTAssertEqual(vm.surfaceMode, .editor)
        XCTAssertFalse(vm.applyRestoreTaskType(.chaCha))
        XCTAssertEqual(vm.restoreTaskType, .stereoCard)

        // 3. ステレオカード B へ復帰 → monocular2DTo3D が残留せず stereoRestore へ即時復帰すること
        vm.loadSingleSBSImage(url: cardB)
        let loadedB = await waitUntil { !vm.isProcessing && vm.hasLoadedImages && vm.leftURL == cardB }
        XCTAssertTrue(loadedB)
        XCTAssertFalse(vm.isVideoLoaded)
        XCTAssertFalse(vm.isCurrentItemVideo)
        XCTAssertEqual(vm.workspaceDefaultPipelineMode, .stereoRestore(taskPreset: .stereoCard))
        XCTAssertEqual(vm.effectiveItemPipelineMode, .stereoRestore(taskPreset: .stereoCard))
        XCTAssertEqual(vm.effectiveInputInterpretation, .forceStereo)
        XCTAssertTrue(vm.canEnterWorkbench)
        XCTAssertEqual(vm.stereoReconstructionMode, .trueStereo)

        // 4. Library 閲覧での動画 → 静止画切替でも monocular2DTo3D が残留しないこと
        vm.setSurfaceMode(.library)
        vm.loadOriginalSourceForLibrary(left: videoURL, right: nil, isVideo: true)
        XCTAssertEqual(vm.effectiveItemPipelineMode, .monocular2DTo3D)
        XCTAssertEqual(vm.workspaceDefaultPipelineMode, .stereoRestore(taskPreset: .stereoCard))
        vm.loadOriginalSourceForLibrary(left: cardA, right: nil, isVideo: false)
        XCTAssertEqual(vm.effectiveItemPipelineMode, .stereoRestore(taskPreset: .stereoCard))
        XCTAssertTrue(vm.canEnterWorkbench)
    }

    /// monocular2DTo3D パイプライン中の workbench 遷移遮断・自動降格・StereoRestoreTaskType 遮断を検証
    func testMonocular2DTo3DBlocksWorkbenchAndRestoreTaskType() {
        let vm = makeConfiguredViewModel(cardMode: .cropInner, autoAlignOnLoad: false)
        vm.switchPipelineMode(to: .stereoRestore(taskPreset: .stereoCard), reloadCurrentItemIfNeeded: false)
        vm.setSurfaceMode(.editor)

        // stereoRestore 中は workbench へ遷移可能
        XCTAssertTrue(vm.canEnterWorkbench)
        XCTAssertTrue(vm.setSurfaceMode(.workbench))
        XCTAssertEqual(vm.surfaceMode, .workbench)

        // monocular2DTo3D へ切り替えると開いていた workbench が自動的に .editor へ降格する
        vm.switchPipelineMode(to: .monocular2DTo3D, reloadCurrentItemIfNeeded: false)
        XCTAssertEqual(vm.surfaceMode, .editor)
        XCTAssertEqual(vm.effectiveItemPipelineMode, .monocular2DTo3D)
        XCTAssertEqual(vm.effectiveInputInterpretation, .force2D)
        XCTAssertFalse(vm.canEnterWorkbench)
        XCTAssertFalse(vm.hasOriginalCardMount)

        // monocular2DTo3D 中は明示的遷移・互換プロパティ経由のどちらも workbench を遮断
        XCTAssertFalse(vm.setSurfaceMode(.workbench))
        XCTAssertEqual(vm.surfaceMode, .editor)
        vm.isWorkbenchMode = true
        XCTAssertFalse(vm.isWorkbenchMode)
        XCTAssertEqual(vm.surfaceMode, .editor)

        // monocular2DTo3D 中は StereoRestoreTaskType 適用が発火せず設定を書き換えない
        let prevCardMode = vm.stereoCardMode
        let prevMotionMask = vm.usePersonMotionMask
        let prevRestoreTask = vm.restoreTaskType
        XCTAssertFalse(vm.applyRestoreTaskType(.chaCha))
        XCTAssertEqual(vm.stereoCardMode, prevCardMode)
        XCTAssertEqual(vm.usePersonMotionMask, prevMotionMask)
        XCTAssertEqual(vm.restoreTaskType, prevRestoreTask)
        XCTAssertFalse(vm.applyRestoreTaskType(.stereoPhoto))
        XCTAssertEqual(vm.restoreTaskType, prevRestoreTask)
    }

    /// 既存 UserDefaults キー（"VS.workspaceMode" / "VS.restoreTaskType"）からの復元と保存後方互換を検証
    func testOrthogonalModePersistenceBackwardCompatibility() {
        let ud = UserDefaults.standard

        // 1. Stereo Restore + Cha-Cha 保存済みからの復元
        ud.set(ViewStereoWorkspaceMode.stereoRestore.rawValue, forKey: "VS.workspaceMode")
        ud.set(StereoRestoreTaskType.chaCha.rawValue, forKey: "VS.restoreTaskType")
        let vm1 = ViewStereoViewModel()
        XCTAssertEqual(vm1.surfaceMode, .library)
        XCTAssertEqual(vm1.workspaceDefaultPipelineMode, .stereoRestore(taskPreset: .chaCha))
        XCTAssertEqual(vm1.workspaceMode, .stereoRestore)
        XCTAssertEqual(vm1.restoreTaskType, .chaCha)

        // 2. 2D → 3D + 直前プリセット Stereo Photo 保存済みからの復元と往復保持
        ud.set(ViewStereoWorkspaceMode.convert2DTo3D.rawValue, forKey: "VS.workspaceMode")
        ud.set(StereoRestoreTaskType.stereoPhoto.rawValue, forKey: "VS.restoreTaskType")
        let vm2 = ViewStereoViewModel()
        XCTAssertEqual(vm2.workspaceDefaultPipelineMode, .monocular2DTo3D)
        XCTAssertEqual(vm2.workspaceMode, .convert2DTo3D)
        XCTAssertEqual(vm2.restoreTaskType, .stereoPhoto)

        // 互換セッターで stereoRestore へ戻すと直前の .stereoPhoto が復元されること
        vm2.workspaceMode = .stereoRestore
        XCTAssertEqual(vm2.workspaceDefaultPipelineMode, .stereoRestore(taskPreset: .stereoPhoto))
        XCTAssertEqual(ud.string(forKey: "VS.workspaceMode"), ViewStereoWorkspaceMode.stereoRestore.rawValue)
        XCTAssertEqual(ud.string(forKey: "VS.restoreTaskType"), StereoRestoreTaskType.stereoPhoto.rawValue)

        // 明示的 switchPipelineMode で保存キーが両方同期されること
        vm2.switchPipelineMode(to: .stereoRestore(taskPreset: .chaCha), reloadCurrentItemIfNeeded: false)
        XCTAssertEqual(ud.string(forKey: "VS.restoreTaskType"), StereoRestoreTaskType.chaCha.rawValue)
        vm2.switchPipelineMode(to: .monocular2DTo3D, reloadCurrentItemIfNeeded: false)
        XCTAssertEqual(ud.string(forKey: "VS.workspaceMode"), ViewStereoWorkspaceMode.convert2DTo3D.rawValue)
    }

    /// Library ↔ Editor ↔ Workbench の 3 サーフェスにおける Undo/Redo ルーティングを検証
    func testSurfaceModeUndoRedoRoutingAcrossLibraryEditorWorkbench() async throws {
        let url = tempWorkspaceDir.appendingPathComponent("undo_surface_routing.png")
        let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 100, eyeHeight: 80, disparityPx: 4, seed: 73)
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: url)

        let vm = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: false)
        vm.switchPipelineMode(to: .stereoRestore(taskPreset: .stereoCard), reloadCurrentItemIfNeeded: false)
        vm.setSurfaceMode(.editor)
        vm.loadSingleSBSImage(url: url)
        let loaded = await waitUntil { !vm.isProcessing && vm.hasLoadedImages }
        XCTAssertTrue(loaded)

        // Editor サーフェスでレシピ履歴を 1 手積む
        vm.beginRecipeSliderUndo(actionName: "Window Shift")
        vm.windowShiftX = -12.0
        vm.endRecipeSliderUndo()
        XCTAssertEqual(vm.surfaceMode, .editor)
        XCTAssertTrue(vm.canPerformUndo)
        XCTAssertTrue(vm.undoMenuTitle.contains("Window Shift"))

        // Library サーフェスへ遷移 → Undo/Redo は無効化され、呼んでもレシピ履歴を消費しない
        XCTAssertTrue(vm.setSurfaceMode(.library))
        XCTAssertEqual(vm.surfaceMode, .library)
        XCTAssertFalse(vm.canPerformUndo)
        XCTAssertFalse(vm.canPerformRedo)
        vm.performUndo()
        XCTAssertEqual(vm.windowShiftX, -12.0, accuracy: 1e-6)
        XCTAssertTrue(vm.canUndoRecipe)

        // Editor サーフェスへ復帰 → レシピ Undo が復活する
        XCTAssertTrue(vm.setSurfaceMode(.editor))
        XCTAssertEqual(vm.surfaceMode, .editor)
        XCTAssertTrue(vm.canPerformUndo)

        // Workbench サーフェスへ遷移 → StereoWorkbenchSession 側 Undo が優先され、メインレシピ未消費
        let session = StereoWorkbenchSession(vm: vm)
        vm.activeWorkbenchSession = session
        XCTAssertTrue(vm.setSurfaceMode(.workbench))
        XCTAssertEqual(vm.surfaceMode, .workbench)
        XCTAssertFalse(vm.canPerformUndo)
        vm.performUndo()
        XCTAssertEqual(vm.windowShiftX, -12.0, accuracy: 1e-6)

        // Editor へ戻って performUndo() → 0.0 へ復帰、Redo 可能になる
        XCTAssertTrue(vm.setSurfaceMode(.editor))
        XCTAssertTrue(vm.canPerformUndo)
        vm.performUndo()
        XCTAssertEqual(vm.windowShiftX, 0.0, accuracy: 1e-6)
        XCTAssertTrue(vm.canPerformRedo)
    }

    // MARK: - 15. Track 2: 2D → 3D 編 UI 整理（バッチ動画除外・動画フォールバック＆ガード・Pending 検知）

    /// 混在フォルダでの selectedBatchCount が動画を除外して静止画のみカウントすること、
    /// および動画のみ複数選択時にスライドショーが .allInWorkspace へフォールバックすることを検証
    func testBrowserBatchCountExcludesVideosAndSlideshowFallsBackOnVideoOnlySelection() async throws {
        let mixedDir = tempWorkspaceDir.appendingPathComponent("Mixed2D3DFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: mixedDir, withIntermediateDirectories: true)

        let img1 = mixedDir.appendingPathComponent("photo_01.png")
        let img2 = mixedDir.appendingPathComponent("photo_02.png")
        let vid1 = mixedDir.appendingPathComponent("clip_01.mov")
        let vid2 = mixedDir.appendingPathComponent("clip_02.mov")
        let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 64, eyeHeight: 48, disparityPx: 3, seed: 81)
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: img1)
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: img2)
        try Data([0x00, 0x00, 0x00, 0x18]).write(to: vid1)
        try Data([0x00, 0x00, 0x00, 0x18]).write(to: vid2)

        let vm = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: false)
        vm.switchPipelineMode(to: .monocular2DTo3D, reloadCurrentItemIfNeeded: false)
        vm.setWorkspaceRootFolder(mixedDir)

        let scanned = await waitUntil(timeoutSeconds: 5.0) {
            !vm.browserStore.isScanning && vm.browserStore.allVisibleItems().count == 4
        }
        XCTAssertTrue(scanned)

        // 1. 未選択状態（フォルダ全体対象）のバッチ件数は静止画 2 件のみ（動画 2 本を除外）
        vm.browserStore.updateSelection([])
        let folderCountSynced = await waitUntil(timeoutSeconds: 3.0) {
            vm.browserStore.selectedBatchCount == 2
        }
        XCTAssertTrue(folderCountSynced)
        XCTAssertEqual(vm.browserStore.selectedBatchCount, 2)

        let nodes = vm.browserStore.rootNodes()
        let videoNodes = nodes.filter { $0.item?.isVideo == true }
        let photoNodes = nodes.filter { $0.item?.isVideo == false }
        XCTAssertEqual(videoNodes.count, 2)
        XCTAssertEqual(photoNodes.count, 2)

        // 2. 動画 1 本のみ選択 → selectedBatchCount == 0
        vm.browserStore.updateSelection([videoNodes[0].id])
        XCTAssertEqual(vm.browserStore.selectedBatchCount, 0)

        // 3. 動画 2 本のみ複数選択 → selectedBatchCount == 0、スライドショーは空振りせず .allInWorkspace へフォールバック
        vm.browserStore.updateSelection([videoNodes[0].id, videoNodes[1].id])
        XCTAssertEqual(vm.browserStore.selectedBatchCount, 0)
        XCTAssertEqual(vm.preferredSlideshowScopeForCurrentSelection(), .allInWorkspace)
        XCTAssertTrue(vm.canStartSlideshow)

        // 4. 静止画 1 枚＋動画 1 本を選択 → selectedBatchCount == 1、スライドショーは .selectedOnly
        vm.browserStore.updateSelection([photoNodes[0].id, videoNodes[0].id])
        XCTAssertEqual(vm.browserStore.selectedBatchCount, 1)
        XCTAssertEqual(vm.preferredSlideshowScopeForCurrentSelection(), .selectedOnly)
    }

    /// 動画ロード時の StereoView → SBS 一時フォールバック（静止画永続設定の不変性）、
    /// 動画時の effectiveRemoveRedStamp / effectiveRemoveUnilateralNoise / toggleNegativeInvert ガードを検証
    func testVideoLoadDisplayModeFallbackAndGuardsWithoutOverwritingStillDefaults() async throws {
        let ud = UserDefaults.standard
        let prevExportLayout = ud.object(forKey: "VS.exportLayout")
        defer {
            if let prevExportLayout {
                ud.set(prevExportLayout, forKey: "VS.exportLayout")
            } else {
                ud.removeObject(forKey: "VS.exportLayout")
            }
        }

        let stillURL = tempWorkspaceDir.appendingPathComponent("fallback_still.png")
        let videoURL = tempWorkspaceDir.appendingPathComponent("fallback_clip.mov")
        let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 100, eyeHeight: 80, disparityPx: 4, seed: 82)
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: stillURL)

        let dummyFrame = makeMockDecodedFrame(r: 80, g: 110, b: 140, actualSeconds: 0.0)
        let backend = StereoVideoPlaybackBackend(
            makeSession: { MockVideoDepthSession(engineLabel: "MockEngine") },
            loadMetadata: { url in
                VideoClipMetadata(
                    url: url,
                    durationSeconds: 4.0,
                    naturalWidth: 320,
                    naturalHeight: 180,
                    nominalFPS: 30.0,
                    estimatedFrameCount: 120,
                    hasAudio: false,
                    isHDR: false,
                    isLikelySBS: false
                )
            },
            decodePreviewFrame: { _, seconds, _, _ in
                StereoVideoPlaybackBackend.DecodedPreviewFrame(
                    rgb: dummyFrame.rgb,
                    cgImage: dummyFrame.cgImage,
                    width: dummyFrame.width,
                    height: dummyFrame.height,
                    actualSeconds: seconds
                )
            },
            synthesizeStereoPair: { baseRGB, _, _, _, _, _, _, _, _ in
                (baseRGB, baseRGB)
            }
        )

        let coordinator = StereoVideoPlaybackCoordinator(backend: backend)
        let vm = ViewStereoViewModel(videoPlaybackCoordinator: coordinator)
        vm.useCoreMLCardSegmentation = false
        vm.stereoCardMode = .off
        vm.autoAlignOnLoad = false
        vm.switchPipelineMode(to: .stereoRestore(taskPreset: .stereoCard), reloadCurrentItemIfNeeded: false)
        vm.setSurfaceMode(.editor)

        // 静止画作業時の既定：StereoView 台紙・赤スタンプON・片側ノイズ除去ON・ネガ反転ON
        vm.displayMode = .stereoviewCard
        XCTAssertEqual(vm.exportLayout, .stereoviewCard)
        XCTAssertEqual(ud.string(forKey: "VS.exportLayout"), StereoExportLayout.stereoviewCard.rawValue)
        vm.isRestorationEnabled = true
        vm.removeRedStamp = true
        vm.removeUnilateralNoise = true
        vm.isNegativeInverted = true
        XCTAssertTrue(vm.effectiveRemoveRedStamp())
        XCTAssertTrue(vm.effectiveRemoveUnilateralNoise)

        // 動画ロード → StereoView から SBS へ一時フォールバックするが、静止画の exportLayout / UserDefaults は不変
        vm.loadVideo(url: videoURL)
        let loadedVideo = await waitUntil(timeoutSeconds: 5.0) { vm.isVideoLoaded && vm.videoMetadata != nil && vm.isAligned }
        XCTAssertTrue(loadedVideo)
        XCTAssertEqual(vm.displayMode, .sbs)
        XCTAssertEqual(vm.exportLayout, .stereoviewCard)
        XCTAssertEqual(ud.string(forKey: "VS.exportLayout"), StereoExportLayout.stereoviewCard.rawValue)

        // 動画時は赤スタンプ・片側ノイズ除去・ネガ反転がすべて安全ガードされること
        XCTAssertFalse(vm.isNegativeInverted)
        vm.toggleNegativeInvert()
        XCTAssertFalse(vm.isNegativeInverted)
        XCTAssertFalse(vm.effectiveRemoveRedStamp())
        XCTAssertFalse(vm.effectiveRemoveRedStamp(ignorePreviewToggle: true))
        XCTAssertFalse(vm.effectiveRemoveUnilateralNoise)

        // 動画編集中に表示方式を変更しても静止画の exportLayout / UserDefaults を上書きしないこと
        vm.displayMode = .dubois
        XCTAssertEqual(vm.videoExportFormat, .dubois)
        XCTAssertEqual(vm.exportLayout, .stereoviewCard)
        XCTAssertEqual(ud.string(forKey: "VS.exportLayout"), StereoExportLayout.stereoviewCard.rawValue)

        // 静止画へ復帰 → 退避していた StereoView へ自動復元され、ステレオ復元ガードも解除されること
        vm.loadSingleSBSImage(url: stillURL)
        let loadedStill = await waitUntil { !vm.isProcessing && vm.hasLoadedImages && vm.leftURL == stillURL }
        XCTAssertTrue(loadedStill)
        XCTAssertFalse(vm.isVideoLoaded)
        XCTAssertEqual(vm.displayMode, .stereoviewCard)
        XCTAssertEqual(vm.exportLayout, .stereoviewCard)
        XCTAssertTrue(vm.effectiveRemoveRedStamp())
        XCTAssertTrue(vm.effectiveRemoveUnilateralNoise)
    }

    /// 動画 2D→3D で AI Depth Engine ピッカー変更時に hasPendingDepthEngineChange が正確に点灯・消灯することを検証
    func testDepthEnginePendingIndicatorTracksAppliedVsPreferredEngine() async throws {
        let prevEngine = ViewStereoSettings.shared.preferredDepthEngine
        defer { ViewStereoSettings.shared.preferredDepthEngine = prevEngine }
        ViewStereoSettings.shared.preferredDepthEngine = .depthPro2Small

        let videoURL = tempWorkspaceDir.appendingPathComponent("pending_engine_clip.mov")
        let dummyFrame = makeMockDecodedFrame(r: 60, g: 90, b: 120, actualSeconds: 0.0)
        let backend = StereoVideoPlaybackBackend(
            makeSession: { MockVideoDepthSession(engineLabel: "MockEngine") },
            loadMetadata: { url in
                VideoClipMetadata(
                    url: url,
                    durationSeconds: 3.0,
                    naturalWidth: 320,
                    naturalHeight: 180,
                    nominalFPS: 30.0,
                    estimatedFrameCount: 90,
                    hasAudio: false,
                    isHDR: false,
                    isLikelySBS: false
                )
            },
            decodePreviewFrame: { _, seconds, _, _ in
                StereoVideoPlaybackBackend.DecodedPreviewFrame(
                    rgb: dummyFrame.rgb,
                    cgImage: dummyFrame.cgImage,
                    width: dummyFrame.width,
                    height: dummyFrame.height,
                    actualSeconds: seconds
                )
            },
            synthesizeStereoPair: { baseRGB, _, _, _, _, _, _, _, _ in
                (baseRGB, baseRGB)
            }
        )

        let coordinator = StereoVideoPlaybackCoordinator(backend: backend)
        let vm = ViewStereoViewModel(videoPlaybackCoordinator: coordinator)
        vm.switchPipelineMode(to: .monocular2DTo3D, reloadCurrentItemIfNeeded: false)
        vm.setSurfaceMode(.editor)

        vm.loadVideo(url: videoURL)
        let loaded = await waitUntil(timeoutSeconds: 5.0) { vm.isVideoLoaded && vm.isAligned }
        XCTAssertTrue(loaded)
        XCTAssertFalse(vm.hasPendingDepthEngineChange)

        ViewStereoSettings.shared.preferredDepthEngine = .depthPro2Base
        XCTAssertTrue(vm.hasPendingDepthEngineChange)

        vm.refreshVideoEngineAndReprocess()
        XCTAssertFalse(vm.hasPendingDepthEngineChange)
    }

    // MARK: - 16. フォルダ別最終処理モード記憶・自動復元（「最近開いたフォルダ」往復）検証

    /// Stereo復元フォルダと 2D → 3D フォルダを「最近開いたフォルダ」経路で交互に往復した際、
    /// 記憶された処理モードが自動復元され、未記録フォルダでは現行モードが維持されることを検証
    func testRecentFolderSwitchRestoresRememberedWorkspaceModeAndPreservesUnrecordedFallback() throws {
        let settings = ViewStereoSettings.shared
        let prevLastPath = settings.lastWorkspaceFolderPath
        let prevRecentPaths = settings.recentWorkspaceFolderPaths
        let prevFolderModes = settings.workspaceFolderModes
        defer {
            settings.lastWorkspaceFolderPath = prevLastPath
            settings.recentWorkspaceFolderPaths = prevRecentPaths
            settings.workspaceFolderModes = prevFolderModes
        }
        settings.recentWorkspaceFolderPaths = []
        settings.workspaceFolderModes = [:]

        let folderStereo = tempWorkspaceDir.appendingPathComponent("学習用データ 07", isDirectory: true)
        let folder2D3D = tempWorkspaceDir.appendingPathComponent("学習用データ 2D", isDirectory: true)
        let folderUnrecorded = tempWorkspaceDir.appendingPathComponent("LegacyUnrecordedFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: folderStereo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder2D3D, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderUnrecorded, withIntermediateDirectories: true)

        let vm = makeConfiguredViewModel(cardMode: .cropInner, autoAlignOnLoad: false)

        // 1. Stereo復元フォルダを明示選択で開く → モード記憶される
        vm.setWorkspaceRootFolder(folderStereo, explicitWorkspaceMode: .stereoRestore)
        XCTAssertEqual(vm.workspaceMode, .stereoRestore)
        XCTAssertEqual(vm.workspaceDefaultPipelineMode.workspaceMode, .stereoRestore)
        XCTAssertEqual(settings.savedWorkspaceMode(for: folderStereo), .stereoRestore)

        // 2. 2D → 3D フォルダを明示選択で開く → モード記憶され、旧フォルダの記憶は上書きされない
        vm.setWorkspaceRootFolder(folder2D3D, explicitWorkspaceMode: .convert2DTo3D)
        XCTAssertEqual(vm.workspaceMode, .convert2DTo3D)
        XCTAssertEqual(vm.workspaceDefaultPipelineMode, .monocular2DTo3D)
        XCTAssertEqual(settings.savedWorkspaceMode(for: folder2D3D), .convert2DTo3D)
        XCTAssertEqual(settings.savedWorkspaceMode(for: folderStereo), .stereoRestore)

        // 3. 「最近開いたフォルダ」経路（explicitWorkspaceMode なし）で Stereo復元フォルダへ戻る → 自動復元
        vm.setWorkspaceRootFolder(folderStereo)
        XCTAssertEqual(vm.workspaceMode, .stereoRestore)
        XCTAssertTrue(vm.workspaceDefaultPipelineMode.isStereoRestore)
        XCTAssertEqual(settings.savedWorkspaceMode(for: folder2D3D), .convert2DTo3D)

        // 4. 「最近開いたフォルダ」経路で再び 2D → 3D フォルダへ切り替え → 自動復元
        vm.setWorkspaceRootFolder(folder2D3D)
        XCTAssertEqual(vm.workspaceMode, .convert2DTo3D)
        XCTAssertEqual(vm.workspaceDefaultPipelineMode, .monocular2DTo3D)
        XCTAssertEqual(settings.savedWorkspaceMode(for: folderStereo), .stereoRestore)

        // 5. 未記録フォルダ（既存履歴でモード未保存）を最近フォルダ経路で開く → 現行モード（2D→3D）を維持
        XCTAssertNil(settings.savedWorkspaceMode(for: folderUnrecorded))
        vm.setWorkspaceRootFolder(folderUnrecorded)
        XCTAssertEqual(vm.workspaceMode, .convert2DTo3D)
        XCTAssertEqual(settings.savedWorkspaceMode(for: folderUnrecorded), .convert2DTo3D)

        // 6. フォルダ作業中にモード切替（switchPipelineMode）→ そのフォルダの記憶モードが即時更新される
        vm.switchPipelineMode(to: .stereoRestore(taskPreset: .stereoCard), reloadCurrentItemIfNeeded: false)
        XCTAssertEqual(settings.savedWorkspaceMode(for: folderUnrecorded), .stereoRestore)

        // 別フォルダ（2D→3D）へ移動後、戻ると更新後の Stereo復元 が復元される
        vm.setWorkspaceRootFolder(folder2D3D)
        XCTAssertEqual(vm.workspaceMode, .convert2DTo3D)
        vm.setWorkspaceRootFolder(folderUnrecorded)
        XCTAssertEqual(vm.workspaceMode, .stereoRestore)
    }

    // MARK: - 17. 初期導線・モード別最終フォルダ記憶・ファイルメニュー有効条件検証

    /// Stereo復元 / 2D→3D で最終フォルダ URL が別々に記憶され、未記憶時のみ共通履歴へフォールバックすること、
    /// および最近開いたフォルダの上限（10件）とシート文言連動を検証
    func testModeSpecificLastFolderMemoryAndRecentFolderLimit() throws {
        let settings = ViewStereoSettings.shared
        let prevLast = settings.lastWorkspaceFolderPath
        let prevLastStereo = settings.lastStereoRestoreFolderPath
        let prevLast2D3D = settings.lastConvert2DTo3DFolderPath
        let prevRecent = settings.recentWorkspaceFolderPaths
        let prevModes = settings.workspaceFolderModes
        defer {
            settings.lastWorkspaceFolderPath = prevLast
            settings.lastStereoRestoreFolderPath = prevLastStereo
            settings.lastConvert2DTo3DFolderPath = prevLast2D3D
            settings.recentWorkspaceFolderPaths = prevRecent
            settings.workspaceFolderModes = prevModes
        }

        settings.lastWorkspaceFolderPath = nil
        settings.lastStereoRestoreFolderPath = nil
        settings.lastConvert2DTo3DFolderPath = nil
        settings.recentWorkspaceFolderPaths = []
        settings.workspaceFolderModes = [:]

        let stereoDir = tempWorkspaceDir.appendingPathComponent("ModeMem_Stereo", isDirectory: true)
        let dir2D3D = tempWorkspaceDir.appendingPathComponent("ModeMem_2D3D", isDirectory: true)
        try FileManager.default.createDirectory(at: stereoDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir2D3D, withIntermediateDirectories: true)

        // 1. Stereo復元フォルダのみ記録 → 2D→3D は未記憶のため共通の前回フォルダへフォールバック
        settings.recordWorkspaceFolder(stereoDir, mode: .stereoRestore)
        XCTAssertEqual(settings.preferredInitialFolderURL(for: .stereoRestore)?.standardizedFileURL, stereoDir.standardizedFileURL)
        XCTAssertEqual(settings.preferredInitialFolderURL(for: .convert2DTo3D)?.standardizedFileURL, stereoDir.standardizedFileURL)
        XCTAssertEqual(settings.preferredInitialFolderURL(for: nil)?.standardizedFileURL, stereoDir.standardizedFileURL)

        // 2. 2D→3D フォルダも記録 → それぞれ別々の初期位置が返り、共通は直近の 2D→3D フォルダ
        settings.recordWorkspaceFolder(dir2D3D, mode: .convert2DTo3D)
        XCTAssertEqual(settings.preferredInitialFolderURL(for: .stereoRestore)?.standardizedFileURL, stereoDir.standardizedFileURL)
        XCTAssertEqual(settings.preferredInitialFolderURL(for: .convert2DTo3D)?.standardizedFileURL, dir2D3D.standardizedFileURL)
        XCTAssertEqual(settings.preferredInitialFolderURL(for: nil)?.standardizedFileURL, dir2D3D.standardizedFileURL)

        // 3. 2D→3D 記憶フォルダが削除された場合は共通フォルダへフォールバック
        try FileManager.default.removeItem(at: dir2D3D)
        settings.lastWorkspaceFolderPath = stereoDir.standardizedFileURL.path
        XCTAssertEqual(settings.preferredInitialFolderURL(for: .convert2DTo3D)?.standardizedFileURL, stereoDir.standardizedFileURL)

        // 4. 最近開いたフォルダの保持上限（10 件）と最新順保持を検証
        var createdDirs: [URL] = []
        for idx in 1...12 {
            let d = tempWorkspaceDir.appendingPathComponent(String(format: "RecentFolder_%02d", idx), isDirectory: true)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            createdDirs.append(d)
            settings.recordWorkspaceFolder(d, mode: idx.isMultiple(of: 2) ? .convert2DTo3D : .stereoRestore)
        }
        XCTAssertEqual(ViewStereoSettings.maxRecentWorkspaceFolderCount, 10)
        XCTAssertEqual(settings.recentWorkspaceFolderPaths.count, 10)
        XCTAssertEqual(settings.recentWorkspaceFolderPaths.first, createdDirs[11].standardizedFileURL.path)
        XCTAssertEqual(settings.recentWorkspaceFolderPaths.last, createdDirs[2].standardizedFileURL.path)

        // 5. フォルダ選択シートのメッセージ文言がモード別に切り替わること
        let msgStereo = ViewStereoViewModel.workspaceFolderPanelMessage(for: .stereoRestore)
        let msg2D3D = ViewStereoViewModel.workspaceFolderPanelMessage(for: .convert2DTo3D)
        let msgGeneric = ViewStereoViewModel.workspaceFolderPanelMessage(for: nil)
        XCTAssertFalse(msgStereo.isEmpty)
        XCTAssertFalse(msg2D3D.isEmpty)
        XCTAssertFalse(msgGeneric.isEmpty)
        XCTAssertNotEqual(msgStereo, msg2D3D)
        XCTAssertNotEqual(msgStereo, msgGeneric)
        XCTAssertNotEqual(msg2D3D, msgGeneric)
    }

    /// 初期状態・フォルダ選択後・2D→3D 切替後・画像ロード後・動画ロード後・リセット後の
    /// 上部 2 段目モードバー表示条件およびファイルメニュー有効条件を検証
    func testFileMenuEnablementAndTopModeBarVisibilityAcrossStates() async throws {
        let settings = ViewStereoSettings.shared
        let prevLast = settings.lastWorkspaceFolderPath
        let prevLastStereo = settings.lastStereoRestoreFolderPath
        let prevLast2D3D = settings.lastConvert2DTo3DFolderPath
        let prevRecent = settings.recentWorkspaceFolderPaths
        let prevModes = settings.workspaceFolderModes
        defer {
            settings.lastWorkspaceFolderPath = prevLast
            settings.lastStereoRestoreFolderPath = prevLastStereo
            settings.lastConvert2DTo3DFolderPath = prevLast2D3D
            settings.recentWorkspaceFolderPaths = prevRecent
            settings.workspaceFolderModes = prevModes
        }

        let dummyFrame = makeMockDecodedFrame(r: 90, g: 110, b: 130, actualSeconds: 0.0)
        let backend = StereoVideoPlaybackBackend(
            makeSession: { MockVideoDepthSession(engineLabel: "MockMenuEngine") },
            loadMetadata: { url in
                VideoClipMetadata(
                    url: url,
                    durationSeconds: 2.0,
                    naturalWidth: 320,
                    naturalHeight: 180,
                    nominalFPS: 30.0,
                    estimatedFrameCount: 60,
                    hasAudio: false,
                    isHDR: false,
                    isLikelySBS: false
                )
            },
            decodePreviewFrame: { _, seconds, _, _ in
                StereoVideoPlaybackBackend.DecodedPreviewFrame(
                    rgb: dummyFrame.rgb,
                    cgImage: dummyFrame.cgImage,
                    width: dummyFrame.width,
                    height: dummyFrame.height,
                    actualSeconds: seconds
                )
            },
            synthesizeStereoPair: { baseRGB, _, _, _, _, _, _, _, _ in
                (baseRGB, baseRGB)
            }
        )
        let coordinator = StereoVideoPlaybackCoordinator(backend: backend)
        let vm = ViewStereoViewModel(videoPlaybackCoordinator: coordinator)
        vm.stereoCardMode = .cropInner
        vm.useCoreMLCardSegmentation = false
        vm.autoAlignOnLoad = false

        // 1. 初期状態（フォルダ未選択・画像/動画未ロード）
        XCTAssertFalse(vm.hasWorkspaceFolder)
        XCTAssertFalse(vm.shouldShowTopWorkspaceModeBar)
        XCTAssertFalse(vm.canStartNewSessionFromMenu)
        XCTAssertFalse(vm.canRunBatchExportFromMenu)
        XCTAssertFalse(vm.canRunPreAnalyzeFromMenu)
        XCTAssertFalse(vm.canSelectAllBrowserFilesFromMenu)
        XCTAssertFalse(vm.canDeselectAllBrowserNodesFromMenu)
        XCTAssertFalse(vm.canImportSidecarFromMenu)
        XCTAssertFalse(vm.canSaveAdjustmentsFromMenu)
        XCTAssertFalse(vm.canSendToStudioFromMenu)

        // 2. 空の Stereo復元 フォルダを開く（画像未ロード）
        let emptyFolder = tempWorkspaceDir.appendingPathComponent("MenuGate_EmptyStereo", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyFolder, withIntermediateDirectories: true)
        vm.setWorkspaceRootFolder(emptyFolder, explicitWorkspaceMode: .stereoRestore)

        XCTAssertTrue(vm.hasWorkspaceFolder)
        XCTAssertTrue(vm.shouldShowTopWorkspaceModeBar)
        XCTAssertTrue(vm.canStartNewSessionFromMenu)
        XCTAssertTrue(vm.canRunBatchExportFromMenu)
        XCTAssertTrue(vm.canRunPreAnalyzeFromMenu)
        XCTAssertTrue(vm.canSelectAllBrowserFilesFromMenu)
        XCTAssertTrue(vm.canDeselectAllBrowserNodesFromMenu)
        XCTAssertTrue(vm.canImportSidecarFromMenu)
        XCTAssertTrue(vm.canSaveAdjustmentsFromMenu)
        XCTAssertFalse(vm.canSendToStudioFromMenu)

        let stereoBatchTitle = vm.fileMenuBatchExportTitle

        // 3. 2D → 3D モードへ切り替え → 事前解析のみ無効化・一括書出タイトル切替
        vm.switchPipelineMode(to: .monocular2DTo3D, reloadCurrentItemIfNeeded: false)
        XCTAssertTrue(vm.canRunBatchExportFromMenu)
        XCTAssertFalse(vm.canRunPreAnalyzeFromMenu)
        XCTAssertNotEqual(vm.fileMenuBatchExportTitle, stereoBatchTitle)

        // 4. 静止画入りフォルダを開いて静止画をロード → Send to Studio が有効化
        vm.switchPipelineMode(to: .stereoRestore(taskPreset: .stereoCard), reloadCurrentItemIfNeeded: false)
        let mediaFolder = tempWorkspaceDir.appendingPathComponent("MenuGate_MediaStereo", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaFolder, withIntermediateDirectories: true)
        let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 160, eyeHeight: 120, disparityPx: 4, seed: 73)
        let stillURL = mediaFolder.appendingPathComponent("menu_gate_still.png")
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: stillURL)
        vm.setWorkspaceRootFolder(mediaFolder, explicitWorkspaceMode: .stereoRestore)
        let scannedMedia = await waitUntil(timeoutSeconds: 5.0) { !vm.browserStore.isScanning && !vm.browserStore.rootNodes().isEmpty }
        XCTAssertTrue(scannedMedia)
        vm.browserStore.updateSelection([])
        vm.setSurfaceMode(.editor)
        vm.loadSingleSBSImage(url: stillURL)
        let loadedStill = await waitUntil(timeoutSeconds: 5.0) {
            !vm.isProcessing && vm.hasLoadedImages && vm.leftURL?.lastPathComponent == stillURL.lastPathComponent
        }
        XCTAssertTrue(loadedStill)
        XCTAssertTrue(vm.canSendToStudioFromMenu)
        XCTAssertTrue(vm.shouldShowTopWorkspaceModeBar)

        // 5. 動画をロード → Send to Studio は動画非対象のため無効化
        let videoURL = mediaFolder.appendingPathComponent("menu_gate_clip.mov")
        vm.loadVideo(url: videoURL)
        let loadedVideo = await waitUntil(timeoutSeconds: 5.0) { vm.isVideoLoaded && vm.hasLoadedImages }
        XCTAssertTrue(loadedVideo)
        XCTAssertFalse(vm.canSendToStudioFromMenu)
        XCTAssertTrue(vm.shouldShowTopWorkspaceModeBar)

        // 6. 新規セッションでリセット → 上部モードバー・ファイルメニューが初期状態へ戻る
        vm.resetToInitialState()
        XCTAssertFalse(vm.hasWorkspaceFolder)
        XCTAssertFalse(vm.shouldShowTopWorkspaceModeBar)
        XCTAssertFalse(vm.canStartNewSessionFromMenu)
        XCTAssertFalse(vm.canRunBatchExportFromMenu)
        XCTAssertFalse(vm.canRunPreAnalyzeFromMenu)
        XCTAssertFalse(vm.canSelectAllBrowserFilesFromMenu)
        XCTAssertFalse(vm.canDeselectAllBrowserNodesFromMenu)
        XCTAssertFalse(vm.canImportSidecarFromMenu)
        XCTAssertFalse(vm.canSaveAdjustmentsFromMenu)
        XCTAssertFalse(vm.canSendToStudioFromMenu)
    }

    // MARK: - 18. 静止画書き出し・バッチ・配信の isNegativeInverted 反映検証（台紙枠・文字非反転保証）

    /// 単体書き出し（SBS / Separate L&R / StereoView台紙）・バッチ書き出し・Spatial Delivery で
    /// isNegativeInverted が反映され、StereoView 台紙リマウント時は写真部分のみ反転して台紙枠・文字は反転しないことを検証
    func testNegativeInvertStillExportAndStereoviewCardPreservesMountAndText() async throws {
        let w = 120, h = 120
        var leftRGB = [UInt8](repeating: 0, count: w * h * 3)
        var rightRGB = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            leftRGB[i * 3] = 24; leftRGB[i * 3 + 1] = 44; leftRGB[i * 3 + 2] = 64
            rightRGB[i * 3] = 36; rightRGB[i * 3 + 1] = 56; rightRGB[i * 3 + 2] = 76
        }

        // 1. SBS PNG 単体書き出し
        let sbsNormalURL = tempWorkspaceDir.appendingPathComponent("neg_sbs_normal.png")
        let sbsInvURL = tempWorkspaceDir.appendingPathComponent("neg_sbs_inv.png")
        XCTAssertTrue(StereoExportCoordinator.renderAndSaveSingleFile(
            left: leftRGB, right: rightRGB, width: w, height: h,
            style: .off, layout: .sbs, imageFormat: .png, isSwapped: false,
            isNegativeInverted: false, to: sbsNormalURL
        ))
        XCTAssertTrue(StereoExportCoordinator.renderAndSaveSingleFile(
            left: leftRGB, right: rightRGB, width: w, height: h,
            style: .off, layout: .sbs, imageFormat: .png, isSwapped: false,
            isNegativeInverted: true, to: sbsInvURL
        ))

        let normSBS = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: sbsNormalURL))
        let invSBS = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: sbsInvURL))
        let samplePixel: (([UInt8], Int, Int), Int, Int) -> (Int, Int, Int) = { img, x, y in
            let idx = (y * img.1 + x) * 3
            return (Int(img.0[idx]), Int(img.0[idx + 1]), Int(img.0[idx + 2]))
        }
        let pNormL = samplePixel(normSBS, w / 2, h / 2)
        let pInvL = samplePixel(invSBS, w / 2, h / 2)
        let pInvR = samplePixel(invSBS, w + w / 2, h / 2)
        XCTAssertEqual(pNormL.0, 24, accuracy: 2)
        XCTAssertEqual(pInvL.0, 231, accuracy: 2)
        XCTAssertEqual(pInvL.1, 211, accuracy: 2)
        XCTAssertEqual(pInvL.2, 191, accuracy: 2)
        XCTAssertEqual(pInvR.0, 219, accuracy: 2)

        // 2. Separate L/R PNG 書き出し
        let sepL = tempWorkspaceDir.appendingPathComponent("neg_sep_L.png")
        let sepR = tempWorkspaceDir.appendingPathComponent("neg_sep_R.png")
        XCTAssertTrue(StereoExportCoordinator.renderAndSaveSeparateLR(
            left: leftRGB, right: rightRGB, width: w, height: h,
            style: .off, imageFormat: .png,
            isNegativeInverted: true, outL: sepL, outR: sepR
        ))
        let loadedSepL = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: sepL))
        let loadedSepR = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: sepR))
        XCTAssertEqual(samplePixel(loadedSepL, w / 2, h / 2).0, 231, accuracy: 2)
        XCTAssertEqual(samplePixel(loadedSepR, w / 2, h / 2).0, 219, accuracy: 2)

        // 3. StereoView 台紙リマウント PNG 書き出し（写真部分のみ反転、台紙枠・文字は完全非反転）
        var cardCfg = StereoCardMountConfig()
        cardCfg.preset = .classicBuff
        cardCfg.textMode = .manualTypeset
        cardCfg.bottomCaption = "1898 Glass Plate Negative Test"
        cardCfg.leftMarginText = "StereoStudio Archive"
        cardCfg.rightMarginText = "Tokyo Japan"

        let cardNormalURL = tempWorkspaceDir.appendingPathComponent("neg_card_normal.png")
        let cardInvURL = tempWorkspaceDir.appendingPathComponent("neg_card_inv.png")
        XCTAssertTrue(StereoExportCoordinator.renderAndSaveSingleFile(
            left: leftRGB, right: rightRGB, width: w, height: h,
            style: .off, layout: .stereoviewCard, imageFormat: .png, isSwapped: false,
            cardConfig: cardCfg, isNegativeInverted: false, to: cardNormalURL
        ))
        XCTAssertTrue(StereoExportCoordinator.renderAndSaveSingleFile(
            left: leftRGB, right: rightRGB, width: w, height: h,
            style: .off, layout: .stereoviewCard, imageFormat: .png, isSwapped: false,
            cardConfig: cardCfg, isNegativeInverted: true, to: cardInvURL
        ))

        let normCard = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: cardNormalURL))
        let invCard = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: cardInvURL))
        XCTAssertEqual(normCard.1, invCard.1)
        XCTAssertEqual(normCard.2, invCard.2)

        // 3a. 左右写真の中心画素は反転されていること（暗 → 明）
        let cardLeftPhotoNorm = samplePixel(normCard, Int(Double(normCard.1) * 0.28), normCard.2 / 2)
        let cardLeftPhotoInv = samplePixel(invCard, Int(Double(invCard.1) * 0.28), invCard.2 / 2)
        let cardRightPhotoNorm = samplePixel(normCard, Int(Double(normCard.1) * 0.72), normCard.2 / 2)
        let cardRightPhotoInv = samplePixel(invCard, Int(Double(invCard.1) * 0.72), invCard.2 / 2)
        XCTAssertLessThan(cardLeftPhotoNorm.0, 50)
        XCTAssertGreaterThan(cardLeftPhotoInv.0, 210)
        XCTAssertLessThan(cardRightPhotoNorm.0, 60)
        XCTAssertGreaterThan(cardRightPhotoInv.0, 200)

        // 3b. 台紙4辺（上 2.0%・下 8.5% キャプション帯・左 6.0%・右 6.0% 余白文字帯）は 1 ピクセルも反転せず完全一致すること
        // （Keystone 7"x3.5" 物理規格: top=2.7%, bottom=9.86%, left/right=7.0%）
        let topBandMaxY = max(1, Int(Double(normCard.2) * 0.02))
        let bottomBandStartY = Int(Double(normCard.2) * 0.915)
        let leftBandMaxX = max(1, Int(Double(normCard.1) * 0.06))
        let rightBandStartX = Int(Double(normCard.1) * 0.94)
        var mountAndCaptionDiffCount = 0
        for y in 0..<normCard.2 {
            let inVerticalMargin = (y < topBandMaxY) || (y >= bottomBandStartY)
            for x in 0..<normCard.1 {
                let inHorizontalMargin = (x < leftBandMaxX) || (x >= rightBandStartX)
                guard inVerticalMargin || inHorizontalMargin else { continue }
                let idx = (y * normCard.1 + x) * 3
                if normCard.0[idx] != invCard.0[idx]
                    || normCard.0[idx + 1] != invCard.0[idx + 1]
                    || normCard.0[idx + 2] != invCard.0[idx + 2] {
                    mountAndCaptionDiffCount += 1
                }
            }
        }
        XCTAssertEqual(mountAndCaptionDiffCount, 0, "台紙枠および上下左右キャプション領域はネガ反転の影響を受けてはならない")

        // 4. バッチ書き出し（saveBatchRGBPair）＆ Spatial Delivery（exportSingleDeliveryItems）
        let batchOutDir = tempWorkspaceDir.appendingPathComponent("neg_batch_out", isDirectory: true)
        try FileManager.default.createDirectory(at: batchOutDir, withIntermediateDirectories: true)
        let dummyItem = StereoBatchItem(
            baseName: "plate01", displayLabel: "plate01", leftURL: sbsNormalURL, rightURL: nil
        )
        XCTAssertTrue(StereoExportCoordinator.saveBatchRGBPair(
            left: leftRGB, right: rightRGB, width: w, height: h,
            baseName: "plate01", item: dummyItem, srcWidth: w, srcHeight: h,
            outDir: batchOutDir, layout: .stereoviewCard, imageFormat: .png,
            isSwapped: false, frameStyle: .off, cardConfig: cardCfg,
            isNegativeInverted: true, saveReport: false
        ))
        let batchCardURL = batchOutDir.appendingPathComponent("plate01_Card.png")
        let batchCard = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: batchCardURL))
        XCTAssertGreaterThan(samplePixel(batchCard, Int(Double(batchCard.1) * 0.28), batchCard.2 / 2).0, 210)
        XCTAssertEqual(samplePixel(batchCard, batchCard.1 / 2, bottomBandStartY + 2).0,
                       samplePixel(normCard, normCard.1 / 2, bottomBandStartY + 2).0)

        let deliveryItems = try await StereoExportCoordinator.exportSingleDeliveryItems(
            left: leftRGB, right: rightRGB, width: w, height: h,
            baseName: "delivery_neg", style: .off, layout: .sbs, imageFormat: .png,
            isSwapped: false, cardConfig: cardCfg, mountContext: nil, cardAlphaMask: nil,
            restorationOptions: VintageRestorationOptions(),
            detailOptions: StereoDetailRestorationOptions(deblurStrength: 0.0, textureProtection: 0.60),
            colorOptions: StereoColorizationOptions(),
            removeRedStamp: false,
            isNegativeInverted: true
        )
        defer {
            for item in deliveryItems {
                try? FileManager.default.removeItem(at: item.url)
            }
        }
        let deliveryURL = try XCTUnwrap(deliveryItems.first?.url)
        let deliveryImg = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: deliveryURL))
        XCTAssertEqual(samplePixel(deliveryImg, w / 2, h / 2).0, 231, accuracy: 2)
    }

    /// ViewStereoViewModel の quickExportToWorkspaceOutput とフォルダ一括書き出し（アイテム別 isNegativeInverted 設定）
    /// がネガ反転を正しく反映して書き出すことを検証
    func testQuickExportAndBatchRespectItemNegativeInvertedSetting() async throws {
        let workDir = tempWorkspaceDir.appendingPathComponent("NegQuickAndBatch", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        // テクスチャ付き暗い合成 SBS 画像を 2 枚生成（特徴点整準が成立するようコントラストパターン入り）
        func makeDarkTexturedSBS(eyeW: Int, eyeH: Int, seed: Int) -> ([UInt8], Int, Int) {
            let base = makeSyntheticSBSStereoRGB(eyeWidth: eyeW, eyeHeight: eyeH, disparityPx: 4, seed: seed)
            // 全体輝度を 0〜70 程度の暗いネガ想定レンジに圧縮
            var dark = [UInt8](repeating: 0, count: base.rgb.count)
            for i in 0..<base.rgb.count {
                dark[i] = UInt8(Int(base.rgb[i]) / 4)
            }
            return (dark, base.width, base.height)
        }

        let imgA = makeDarkTexturedSBS(eyeW: 160, eyeH: 120, seed: 81)
        let imgB = makeDarkTexturedSBS(eyeW: 160, eyeH: 120, seed: 82)
        let urlA = workDir.appendingPathComponent("plate_A.png")
        let urlB = workDir.appendingPathComponent("plate_B.png")
        try writePNG(rgb: imgA.0, width: imgA.1, height: imgA.2, to: urlA)
        try writePNG(rgb: imgB.0, width: imgB.1, height: imgB.2, to: urlB)

        let meanLuma: ([UInt8]) -> Double = { rgb in
            guard !rgb.isEmpty else { return 0 }
            var sum: Double = 0
            for v in rgb { sum += Double(v) }
            return sum / Double(rgb.count)
        }

        // 1. quickExportToWorkspaceOutput（isNegativeInverted = true）
        let quickOut = workDir.appendingPathComponent("QuickOut", isDirectory: true)
        let vm = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: false)
        vm.exportLayout = .sbs
        vm.exportImageFormat = .png
        vm.frameStyle = .off
        vm.loadSingleSBSImage(url: urlA)
        let loadedA = await waitUntil { !vm.isProcessing && vm.hasLoadedImages && vm.leftURL == urlA }
        XCTAssertTrue(loadedA)

        vm.isNegativeInverted = true
        vm.quickExportToWorkspaceOutput(outputDirectoryOverride: quickOut)
        let quickDone = await waitUntil(timeoutSeconds: 5.0) { !vm.isProcessing && FileManager.default.fileExists(atPath: quickOut.appendingPathComponent("plate_A_SBS.png").path) }
        XCTAssertTrue(quickDone)
        let quickImg = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: quickOut.appendingPathComponent("plate_A_SBS.png")))
        XCTAssertGreaterThan(meanLuma(quickImg.0), 180.0, "quickExport の出力はネガ反転されて明るくならなければならない")

        // 2. フォルダ一括書き出し（plate_A のみ FolderItemSettings.isNegativeInverted = true、plate_B は false）
        let batchOut = workDir.appendingPathComponent("BatchOut", isDirectory: true)
        vm.isNegativeInverted = false
        var settingA = vm.snapshotCurrentItemSettings()
        settingA.isNegativeInverted = true
        var settingB = vm.snapshotCurrentItemSettings()
        settingB.isNegativeInverted = false
        vm.setWorkspaceRootFolder(workDir, explicitWorkspaceMode: .stereoRestore)
        vm.folderSettingsMap = [
            "plate_A.png": settingA,
            "plate_B.png": settingB
        ]
        let items = [
            StereoBatchItem(baseName: "plate_A", displayLabel: "plate_A", leftURL: urlA, rightURL: nil),
            StereoBatchItem(baseName: "plate_B", displayLabel: "plate_B", leftURL: urlB, rightURL: nil)
        ]
        vm.startBatchProcessing(
            inputDir: workDir,
            itemsOverride: items,
            verifyOnly: false,
            outputDirectoryOverride: batchOut,
            suppressCompletionUI: true
        )
        let batchDone = await waitUntil(timeoutSeconds: 10.0) { !vm.isBatchRunning }
        XCTAssertTrue(batchDone)

        let batchA = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: batchOut.appendingPathComponent("plate_A_SBS.png")))
        let batchB = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: batchOut.appendingPathComponent("plate_B_SBS.png")))
        XCTAssertGreaterThan(meanLuma(batchA.0), 180.0, "個別設定 isNegativeInverted=true の plate_A は反転出力されること")
        XCTAssertLessThan(meanLuma(batchB.0), 90.0, "個別設定 isNegativeInverted=false の plate_B は非反転出力されること")
    }

    // MARK: - 19. 初回起動導線・単一メディア即編集直行・Core ML 未導入バナー回帰テスト

    /// 初回起動（lastWorkspaceFolderPath == nil または記録フォルダ不在）時は自動 NSOpenPanel を抑止し、
    /// 履歴あり時の .reopenLastFolder 即復帰と .showSheet 明示設定は維持することを検証
    func testFirstLaunchStartupResolutionSuppressesAutoSheetWhenNoHistory() throws {
        let settings = ViewStereoSettings.shared
        let prevAction = settings.startupFolderActionRaw
        let prevLast = settings.lastWorkspaceFolderPath
        let prevLastStereo = settings.lastStereoRestoreFolderPath
        let prevLast2D3D = settings.lastConvert2DTo3DFolderPath
        let prevRecent = settings.recentWorkspaceFolderPaths
        let prevModes = settings.workspaceFolderModes
        defer {
            settings.startupFolderActionRaw = prevAction
            settings.lastWorkspaceFolderPath = prevLast
            settings.lastStereoRestoreFolderPath = prevLastStereo
            settings.lastConvert2DTo3DFolderPath = prevLast2D3D
            settings.recentWorkspaceFolderPaths = prevRecent
            settings.workspaceFolderModes = prevModes
        }

        let existingDir = tempWorkspaceDir.appendingPathComponent("Startup_Existing", isDirectory: true)
        try FileManager.default.createDirectory(at: existingDir, withIntermediateDirectories: true)
        let missingPath = tempWorkspaceDir.appendingPathComponent("Startup_Missing", isDirectory: true).path

        // 1. 純粋判定ヘルパの網羅検証
        XCTAssertEqual(
            ViewStereoViewModel.resolveStartupLaunchAction(action: .reopenLastFolder, lastWorkspaceFolderPath: nil),
            .showWelcome
        )
        XCTAssertEqual(
            ViewStereoViewModel.resolveStartupLaunchAction(action: .reopenLastFolder, lastWorkspaceFolderPath: missingPath),
            .showWelcome
        )
        XCTAssertEqual(
            ViewStereoViewModel.resolveStartupLaunchAction(action: .reopenLastFolder, lastWorkspaceFolderPath: existingDir.path),
            .reopenFolder(URL(fileURLWithPath: existingDir.path, isDirectory: true))
        )
        XCTAssertEqual(
            ViewStereoViewModel.resolveStartupLaunchAction(action: .showSheet, lastWorkspaceFolderPath: nil),
            .promptFolderSheet
        )
        XCTAssertEqual(
            ViewStereoViewModel.resolveStartupLaunchAction(action: .doNothing, lastWorkspaceFolderPath: existingDir.path),
            .showWelcome
        )

        // 2. ViewModel 実呼び出し：初回履歴なし(.reopenLastFolder) → シート抑止・ウェルカム維持
        settings.startupFolderAction = .reopenLastFolder
        settings.lastWorkspaceFolderPath = nil
        var promptCallCount = 0
        let vmFirst = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: false)
        vmFirst.startupFolderPanelPresenter = { _ in promptCallCount += 1 }
        vmFirst.presentStartupFolderPromptIfNeeded(in: nil)
        XCTAssertEqual(promptCallCount, 0)
        XCTAssertNil(vmFirst.workspaceRootFolder)
        XCTAssertFalse(vmFirst.shouldShowTopWorkspaceModeBar)
        XCTAssertFalse(vmFirst.shouldShowCanvasTopStrip)

        // 3. ViewModel 実呼び出し：履歴あり(.reopenLastFolder) → 前回フォルダへ即復帰
        settings.lastWorkspaceFolderPath = existingDir.path
        let vmReopen = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: false)
        vmReopen.startupFolderPanelPresenter = { _ in promptCallCount += 1 }
        vmReopen.presentStartupFolderPromptIfNeeded(in: nil)
        XCTAssertEqual(promptCallCount, 0)
        XCTAssertEqual(vmReopen.workspaceRootFolder?.standardizedFileURL, existingDir.standardizedFileURL)
        XCTAssertTrue(vmReopen.shouldShowCanvasTopStrip)

        // 4. ViewModel 実呼び出し：明示 .showSheet → シート起動フックが 1 回呼ばれる
        settings.startupFolderAction = .showSheet
        let vmSheet = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: false)
        vmSheet.startupFolderPanelPresenter = { _ in promptCallCount += 1 }
        vmSheet.presentStartupFolderPromptIfNeeded(in: nil)
        XCTAssertEqual(promptCallCount, 1)
    }

    /// 単一静止画／単一動画ドロップ時は親フォルダを勝手に展開せず即編集へ直行し、
    /// 単体モードのメニュー・書き出しフォールバック整合および L/R 2ファイルペア／フォルダドロップの回帰防止を検証
    func testSingleImageAndVideoDropEntersEditorWithoutAdoptingParentFolderAndPreservesLRPair() async throws {
        let settings = ViewStereoSettings.shared
        let prevLast = settings.lastWorkspaceFolderPath
        let prevLastStereo = settings.lastStereoRestoreFolderPath
        let prevLast2D3D = settings.lastConvert2DTo3DFolderPath
        let prevRecent = settings.recentWorkspaceFolderPaths
        let prevModes = settings.workspaceFolderModes
        defer {
            settings.lastWorkspaceFolderPath = prevLast
            settings.lastStereoRestoreFolderPath = prevLastStereo
            settings.lastConvert2DTo3DFolderPath = prevLast2D3D
            settings.recentWorkspaceFolderPaths = prevRecent
            settings.workspaceFolderModes = prevModes
        }

        let desktopLikeDir = tempWorkspaceDir.appendingPathComponent("DesktopLike_SingleDrop", isDirectory: true)
        try FileManager.default.createDirectory(at: desktopLikeDir, withIntermediateDirectories: true)
        let sbs = makeSyntheticSBSStereoRGB(eyeWidth: 200, eyeHeight: 150, disparityPx: 4, seed: 91)
        let singleURL = desktopLikeDir.appendingPathComponent("solo_sbs.png")
        let unrelatedURL = desktopLikeDir.appendingPathComponent("unrelated_other.png")
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: singleURL)
        try writePNG(rgb: sbs.rgb, width: sbs.width, height: sbs.height, to: unrelatedURL)

        let dummyFrame = makeMockDecodedFrame(r: 80, g: 120, b: 160, actualSeconds: 0.0)
        let backend = StereoVideoPlaybackBackend(
            makeSession: { MockVideoDepthSession(engineLabel: "MockSingleDropVideo") },
            loadMetadata: { url in
                VideoClipMetadata(
                    url: url,
                    durationSeconds: 1.5,
                    naturalWidth: 320,
                    naturalHeight: 180,
                    nominalFPS: 30.0,
                    estimatedFrameCount: 45,
                    hasAudio: false,
                    isHDR: false,
                    isLikelySBS: false
                )
            },
            decodePreviewFrame: { _, seconds, _, _ in
                StereoVideoPlaybackBackend.DecodedPreviewFrame(
                    rgb: dummyFrame.rgb,
                    cgImage: dummyFrame.cgImage,
                    width: dummyFrame.width,
                    height: dummyFrame.height,
                    actualSeconds: seconds
                )
            },
            synthesizeStereoPair: { baseRGB, _, _, _, _, _, _, _, _ in
                (baseRGB, baseRGB)
            }
        )
        let coordinator = StereoVideoPlaybackCoordinator(backend: backend)
        let vm = ViewStereoViewModel(videoPlaybackCoordinator: coordinator)
        vm.stereoCardMode = .off
        vm.useCoreMLCardSegmentation = false
        vm.autoAlignOnLoad = true
        vm.inputInterpretation = .forceStereo

        // 1. 単一静止画ドロップ：親フォルダを取り込まず即編集へ直行・自動整準まで完了
        vm.handleDroppedURLs([singleURL])
        let singleReady = await waitUntil(timeoutSeconds: 12.0) {
            !vm.isProcessing && vm.hasLoadedImages && vm.isAligned && vm.leftURL == singleURL
        }
        XCTAssertTrue(singleReady)
        XCTAssertNil(vm.workspaceRootFolder, "単一画像ドロップで親フォルダを勝手に展開してはならない")
        XCTAssertFalse(vm.hasWorkspaceFolder)
        XCTAssertEqual(vm.surfaceMode, .editor)
        XCTAssertTrue(vm.isShowingInspector)
        XCTAssertTrue(vm.shouldShowCanvasTopStrip)
        // 単体モードのメニュー・書き出し整合
        XCTAssertFalse(vm.canRunBatchExportFromMenu)
        XCTAssertFalse(vm.canRunPreAnalyzeFromMenu)
        XCTAssertFalse(vm.canImportSidecarFromMenu)
        XCTAssertTrue(vm.shouldFallbackQuickExportToSavePanel)

        // 2. 単一動画ドロップ：親フォルダを取り込まず即座に 2D→3D 編集へ直行
        let videoURL = desktopLikeDir.appendingPathComponent("solo_clip.mov")
        vm.handleDroppedURLs([videoURL])
        let videoReady = await waitUntil(timeoutSeconds: 5.0) {
            !vm.isProcessing && vm.isVideoLoaded && vm.hasLoadedImages
        }
        XCTAssertTrue(videoReady)
        XCTAssertNil(vm.workspaceRootFolder, "単一動画ドロップで親フォルダを勝手に展開してはならない")
        XCTAssertFalse(vm.hasWorkspaceFolder)
        XCTAssertEqual(vm.surfaceMode, .editor)
        XCTAssertTrue(vm.isShowingInspector)
        XCTAssertTrue(vm.effectiveItemPipelineMode.isMonocular2DTo3D)
        XCTAssertTrue(vm.shouldFallbackQuickExportToSavePanel)

        // 3. 新規セッションでリセットすると library / inspector 非表示 / ウェルカム状態へ復帰
        vm.resetToInitialState()
        XCTAssertEqual(vm.surfaceMode, .library)
        XCTAssertFalse(vm.isShowingInspector)
        XCTAssertFalse(vm.shouldShowCanvasTopStrip)
        XCTAssertNil(vm.workspaceRootFolder)

        // 4. 回帰防止：_L / _R の 2 ファイルペア同時ドロップは従来どおり L/R ペア読み込み（左・右両URLが分離ロードされる）
        let pairDir = tempWorkspaceDir.appendingPathComponent("LRPairDropDir", isDirectory: true)
        try FileManager.default.createDirectory(at: pairDir, withIntermediateDirectories: true)
        let leftURL = pairDir.appendingPathComponent("scene_L.png")
        let rightURL = pairDir.appendingPathComponent("scene_R.png")
        let eyeW = 120, eyeH = 90
        let leftRGB = [UInt8](repeating: 140, count: eyeW * eyeH * 3)
        let rightRGB = [UInt8](repeating: 150, count: eyeW * eyeH * 3)
        try writePNG(rgb: leftRGB, width: eyeW, height: eyeH, to: leftURL)
        try writePNG(rgb: rightRGB, width: eyeW, height: eyeH, to: rightURL)

        vm.handleDroppedURLs([leftURL, rightURL])
        let pairReady = await waitUntil(timeoutSeconds: 5.0) {
            vm.leftURL == leftURL && vm.rightURL == rightURL && vm.originalSourceImage != nil
        }
        XCTAssertTrue(pairReady)
        XCTAssertEqual(vm.surfaceMode, .library, "2ファイルペア同時ドロップは従来どおりのライブラリ経路を維持すること")
        XCTAssertEqual(vm.leftURL, leftURL)
        XCTAssertEqual(vm.rightURL, rightURL)

        // 5. 回帰防止：フォルダドロップは従来どおり library モードでフォルダを開く
        vm.setSurfaceMode(.editor)
        vm.handleDroppedURLs([desktopLikeDir])
        XCTAssertEqual(vm.workspaceRootFolder?.standardizedFileURL, desktopLikeDir.standardizedFileURL)
        XCTAssertEqual(vm.surfaceMode, .library)
        XCTAssertFalse(vm.isShowingInspector)
        XCTAssertFalse(vm.shouldFallbackQuickExportToSavePanel)
    }

    /// 2D → 3D 編集時の Core ML 深度モデル未導入インラインバナー表示条件を検証
    func testMissingDepthModelBannerVisibilityCondition() {
        XCTAssertTrue(
            ViewStereoViewModel.shouldShowMissingDepthModelBanner(
                isMonocular2DTo3D: true,
                isAnyCoreMLDepthModelInstalled: false
            )
        )
        XCTAssertFalse(
            ViewStereoViewModel.shouldShowMissingDepthModelBanner(
                isMonocular2DTo3D: true,
                isAnyCoreMLDepthModelInstalled: true
            )
        )
        XCTAssertFalse(
            ViewStereoViewModel.shouldShowMissingDepthModelBanner(
                isMonocular2DTo3D: false,
                isAnyCoreMLDepthModelInstalled: false
            )
        )
        XCTAssertFalse(
            ViewStereoViewModel.shouldShowMissingDepthModelBanner(
                isMonocular2DTo3D: false,
                isAnyCoreMLDepthModelInstalled: true
            )
        )
    }

    // MARK: - 20. 一覧（Library）モード表示対象・メタデータ一致＆遅延上書き防止回帰テスト

    /// Core ML 非依存で以下 3 シナリオを決定論的に検証:
    /// 1) 先頭アイテム読み込み中に別アイテムへ切り替えた際、遅延完了した先頭タスクが後発アイテムの画像・解像度を上書きしないこと
    /// 2) 一覧（1件目）→ 編集（8件目へ切替）→ 一覧復帰で、1件目の画像・解像度が残らず 8件目へ確実に切り替わること
    /// 3) フォルダを開き直した直後および高速連続切替でも、最終選択アイテムの URL・画像・解像度が一致すること
    func testLibraryPreviewMatchesSelectedItemAcrossDelayedLoadEditRoundTripAndFolderReopen() async throws {
        let settings = ViewStereoSettings.shared
        let prevLast = settings.lastWorkspaceFolderPath
        let prevLastStereo = settings.lastStereoRestoreFolderPath
        let prevLast2D3D = settings.lastConvert2DTo3DFolderPath
        let prevRecent = settings.recentWorkspaceFolderPaths
        let prevModes = settings.workspaceFolderModes
        defer {
            settings.lastWorkspaceFolderPath = prevLast
            settings.lastStereoRestoreFolderPath = prevLastStereo
            settings.lastConvert2DTo3DFolderPath = prevLast2D3D
            settings.recentWorkspaceFolderPaths = prevRecent
            settings.workspaceFolderModes = prevModes
        }

        // UUID 末尾が類似する 2 ファイル（実機現象と同構造・異なる解像度＆色）
        let sampleDir = tempWorkspaceDir.appendingPathComponent("LibrarySyncSample", isDirectory: true)
        try FileManager.default.createDirectory(at: sampleDir, withIntermediateDirectories: true)
        let firstURL = sampleDir.appendingPathComponent("5fb9bd93-b2f1-44d0-8f65-6a695c018654_3000.jpg")
        let eighthURL = sampleDir.appendingPathComponent("635b4f49-c122-44fe-86b7-3e38b3346fc4_3000.jpg")

        // 1件目: 160x100 赤系、8件目: 180x90 青系（サイズ・色ともに明確に識別可能）
        var redRGB = [UInt8](repeating: 0, count: 160 * 100 * 3)
        for i in 0..<(160 * 100) {
            redRGB[i * 3] = 220; redRGB[i * 3 + 1] = 30; redRGB[i * 3 + 2] = 30
        }
        var blueRGB = [UInt8](repeating: 0, count: 180 * 90 * 3)
        for i in 0..<(180 * 90) {
            blueRGB[i * 3] = 25; blueRGB[i * 3 + 1] = 70; blueRGB[i * 3 + 2] = 230
        }
        try writePNG(rgb: redRGB, width: 160, height: 100, to: firstURL)
        try writePNG(rgb: blueRGB, width: 180, height: 90, to: eighthURL)

        let sampleCenterRGB: (NSImage) -> (Int, Int, Int)? = { img in
            guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            let w = cg.width, h = cg.height
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            guard let ctx = CGContext(
                data: &buf,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            let idx = ((h / 2) * w + (w / 2)) * 4
            return (Int(buf[idx]), Int(buf[idx + 1]), Int(buf[idx + 2]))
        }

        // ---------------------------------------------------------------
        // シナリオ 1: 先頭アイテム読み込みを人工遅延させ、後発アイテムへ切替後に
        //            遅延完了した先頭タスクが上書きしないことを決定論的に検証
        // ---------------------------------------------------------------
        let vm = makeConfiguredViewModel(cardMode: .off, autoAlignOnLoad: false)
        vm.inputInterpretation = .forceStereo

        final class GateBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Never>?
            private var opened = false
            private var startedFirst = false

            func markFirstStartedAndWait() async {
                let alreadyOpen: Bool = lock.withLock {
                    startedFirst = true
                    return opened
                }
                if alreadyOpen { return }
                await withCheckedContinuation { cont in
                    lock.withLock {
                        if opened {
                            cont.resume()
                        } else {
                            continuation = cont
                        }
                    }
                }
            }

            func isFirstStarted() -> Bool {
                lock.withLock { startedFirst }
            }

            func releaseFirst() {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                    opened = true
                    let c = continuation
                    continuation = nil
                    return c
                }
                cont?.resume()
            }
        }

        let gate = GateBox()
        let redImg = try XCTUnwrap(StereoImageIO.makeNSImage(from: redRGB, width: 160, height: 100))
        let blueImg = try XCTUnwrap(StereoImageIO.makeNSImage(from: blueRGB, width: 180, height: 90))
        let firstStd = firstURL.standardizedFileURL
        let eighthStd = eighthURL.standardizedFileURL

        // キャンセルされても遅延後に値を返す非協力ローダーで、世代＆URL一致ガードの堅牢性を検証
        vm.originalSourceLoaderOverride = { left, _, _ in
            if left.standardizedFileURL == firstStd {
                await gate.markFirstStartedAndWait()
                return (redImg, "160×100")
            }
            if left.standardizedFileURL == eighthStd {
                return (blueImg, "180×90")
            }
            return nil
        }

        vm.loadOriginalSourceForLibrary(left: firstURL, right: nil, isVideo: false)
        let firstStarted = await waitUntil(timeoutSeconds: 3.0) { gate.isFirstStarted() }
        XCTAssertTrue(firstStarted)

        // 先頭タスク進行中に 8 件目へ切替
        vm.loadOriginalSourceForLibrary(left: eighthURL, right: nil, isVideo: false)
        let eighthLoaded = await waitUntil(timeoutSeconds: 3.0) {
            vm.originalSourceIdentity?.leftURL == eighthStd && vm.originalSourceImage != nil
        }
        XCTAssertTrue(eighthLoaded)
        XCTAssertEqual(vm.leftURL?.standardizedFileURL, eighthStd)
        XCTAssertEqual(vm.originalSourceInfoText, "180×90")

        // 先頭タスクの遅延ブロックを解放し、完了後もしばらく待って上書きされないことを確認
        gate.releaseFirst()
        try await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertEqual(vm.leftURL?.standardizedFileURL, eighthStd)
        XCTAssertEqual(vm.originalSourceIdentity?.leftURL, eighthStd)
        XCTAssertEqual(vm.originalSourceInfoText, "180×90", "遅延完了した先頭タスクが解像度メタデータを上書きしてはならない")
        let afterDelayPixel = try XCTUnwrap(vm.originalSourceImage.flatMap(sampleCenterRGB))
        XCTAssertGreaterThan(afterDelayPixel.2, 180, "遅延完了した先頭タスク（赤）が後発画像（青）を上書きしてはならない")
        XCTAssertLessThan(afterDelayPixel.0, 60)

        // ---------------------------------------------------------------
        // シナリオ 2: 実デコーダでの「一覧(1件目) → 編集(8件目へ切替) → 一覧復帰」
        //            （実機再現パス：編集時の stale 残留で 1件目が表示される不具合の回帰防止）
        // ---------------------------------------------------------------
        vm.originalSourceLoaderOverride = nil
        vm.setSurfaceMode(.library)
        vm.loadOriginalSourceForLibrary(left: firstURL, right: nil, isVideo: false)
        let firstRealLoaded = await waitUntil(timeoutSeconds: 5.0) {
            vm.originalSourceIdentity?.leftURL == firstStd && vm.originalSourceInfoText == "160×100"
        }
        XCTAssertTrue(firstRealLoaded)
        let firstPixel = try XCTUnwrap(vm.originalSourceImage.flatMap(sampleCenterRGB))
        XCTAssertGreaterThan(firstPixel.0, 180)

        // 編集モードへ移り、8件目を選択・ロード
        vm.setSurfaceMode(.editor)
        vm.loadSingleSBSImage(url: eighthURL)
        let eighthEditLoaded = await waitUntil(timeoutSeconds: 5.0) {
            !vm.isProcessing && vm.hasLoadedImages && vm.leftURL?.standardizedFileURL == eighthStd
        }
        XCTAssertTrue(eighthEditLoaded)
        // 編集で別アイテムへ切り替えた時点で旧 1件目の originalSourceImage は無効化されていること
        XCTAssertNil(vm.originalSourceImage)
        XCTAssertNil(vm.originalSourceIdentity)

        // 一覧へ戻す → 8件目の元画像（青・180×90）が確実にロード・表示されること
        vm.setSurfaceMode(.library)
        let eighthLibrarySynced = await waitUntil(timeoutSeconds: 5.0) {
            vm.originalSourceIdentity?.leftURL == eighthStd && vm.originalSourceImage != nil
        }
        XCTAssertTrue(eighthLibrarySynced)
        XCTAssertEqual(vm.leftURL?.standardizedFileURL, eighthStd)
        XCTAssertEqual(vm.originalSourceInfoText, "180×90")
        let eighthPixel = try XCTUnwrap(vm.originalSourceImage.flatMap(sampleCenterRGB))
        XCTAssertGreaterThan(eighthPixel.2, 180)
        XCTAssertLessThan(eighthPixel.0, 60)

        // ---------------------------------------------------------------
        // シナリオ 3: フォルダを開き直した直後＆高速連続切替でも一致すること
        // ---------------------------------------------------------------
        vm.setWorkspaceRootFolder(sampleDir, explicitWorkspaceMode: .stereoRestore)
        let scanned = await waitUntil(timeoutSeconds: 5.0) {
            !vm.browserStore.isScanning && vm.browserStore.allVisibleItems().count == 2
        }
        XCTAssertTrue(scanned)
        // 高速に 1件目 → 8件目 → 1件目 → 8件目 と連続切替
        vm.loadOriginalSourceForLibrary(left: firstURL, right: nil, isVideo: false)
        vm.loadOriginalSourceForLibrary(left: eighthURL, right: nil, isVideo: false)
        vm.loadOriginalSourceForLibrary(left: firstURL, right: nil, isVideo: false)
        vm.loadOriginalSourceForLibrary(left: eighthURL, right: nil, isVideo: false)

        let rapidSynced = await waitUntil(timeoutSeconds: 5.0) {
            vm.originalSourceIdentity?.leftURL == eighthStd
                && vm.originalSourceInfoText == "180×90"
                && vm.originalSourceImage != nil
        }
        XCTAssertTrue(rapidSynced)
        let rapidPixel = try XCTUnwrap(vm.originalSourceImage.flatMap(sampleCenterRGB))
        XCTAssertGreaterThan(rapidPixel.2, 180)
        XCTAssertLessThan(rapidPixel.0, 60)
    }

    // MARK: - 21. サイドバー選択状態・NSOutlineView同期・一括書出件数の 1 対 1 一致回帰テスト

    /// 単一選択・複数選択・全選択(ViewStereo_Output除外)・解除・stale ID prune・再スキャン・
    /// アクティブ同期(←/→)および実 NSOutlineView の選択行とバッチ対象件数/スコープが常に 1 対 1 で一致することを検証
    func testBrowserSelectionScopeCountAndOutlineSyncConsistency() async throws {
        let workDir = tempWorkspaceDir.appendingPathComponent("BrowserSelectionSync", isDirectory: true)
        let outDir = workDir.appendingPathComponent("ViewStereo_Output", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let tinyRGB = [UInt8](repeating: 120, count: 32 * 24 * 3)
        var fileURLs: [URL] = []
        for idx in 1...5 {
            let u = workDir.appendingPathComponent(String(format: "img_%02d.png", idx))
            try writePNG(rgb: tinyRGB, width: 32, height: 24, to: u)
            fileURLs.append(u)
        }
        // ViewStereo_Output 配下にも出力済み画像を配置（全選択・フォルダ全件のどちらでも除外されるべき）
        try writePNG(rgb: tinyRGB, width: 32, height: 24, to: outDir.appendingPathComponent("exported_01.png"))
        try writePNG(rgb: tinyRGB, width: 32, height: 24, to: outDir.appendingPathComponent("exported_02.png"))

        let store = WorkspaceBrowserStore()
        store.setRootFolder(workDir, pairingMode: .auto, outputFolder: outDir, includeSubfolders: false)
        let scanned = await waitUntil(timeoutSeconds: 5.0) {
            !store.isScanning && store.allVisibleItems().count == 5
        }
        XCTAssertTrue(scanned)

        let rootNodes = store.rootNodes()
        let outputNode = try XCTUnwrap(rootNodes.first(where: { $0.isOutputFolder }))
        let fileNodes = rootNodes.filter { !$0.isDirectory }
        XCTAssertEqual(fileNodes.count, 5)

        // 1. 初期状態（未選択）：フォルダ全件フォールバック（5件、ViewStereo_Output 除外）
        XCTAssertTrue(store.selectedNodeIDs.isEmpty)
        XCTAssertEqual(store.selectedBatchScope, .folderAll)
        XCTAssertFalse(store.hasExplicitSelection)
        XCTAssertEqual(store.selectedBatchCount, 5)

        // 2. 単一選択 → 選択項目 1 件
        store.updateSelection([fileNodes[2].id])
        XCTAssertEqual(store.selectedNodeIDs.count, 1)
        XCTAssertEqual(store.selectedBatchScope, .selectedItems)
        XCTAssertTrue(store.hasExplicitSelection)
        XCTAssertEqual(store.selectedBatchCount, 1)

        // 3. 複数選択（Shift / ⌘クリック相当） → 選択項目 3 件
        let threeIDs: Set<String> = [fileNodes[0].id, fileNodes[2].id, fileNodes[4].id]
        store.updateSelection(threeIDs)
        XCTAssertEqual(store.selectedNodeIDs, threeIDs)
        XCTAssertEqual(store.selectedBatchScope, .selectedItems)
        XCTAssertEqual(store.selectedBatchCount, 3)

        // 4. 複数選択中のアイテムへアクティブ移動（←/→相当）→ 複数選択を維持
        store.activeItemID = fileNodes[2].item?.id
        XCTAssertEqual(store.selectedNodeIDs, threeIDs)
        XCTAssertEqual(store.selectedBatchCount, 3)

        // 複数選択外のアイテムへアクティブ移動 → 単一選択へ追従
        store.activeItemID = fileNodes[1].item?.id
        XCTAssertEqual(store.selectedNodeIDs, [fileNodes[1].id])
        XCTAssertEqual(store.selectedBatchScope, .selectedItems)
        XCTAssertEqual(store.selectedBatchCount, 1)

        // 5. ViewStereo_Output を展開した状態で全選択しても出力フォルダ配下は除外され 5 件のみ選択
        store.expandedFolderIDs.insert(outputNode.id)
        store.loadChildrenIfNeeded(for: outputNode)
        _ = await waitUntil(timeoutSeconds: 3.0) { !store.childNodes(of: outputNode).isEmpty }
        store.selectAllVisibleFiles()
        XCTAssertEqual(store.selectedNodeIDs.count, 5)
        XCTAssertEqual(store.selectedBatchScope, .selectedItems)
        XCTAssertEqual(store.selectedBatchCount, 5)
        XCTAssertFalse(store.selectedNodeIDs.contains(outputNode.id))
        for outChild in store.childNodes(of: outputNode) {
            XCTAssertFalse(store.selectedNodeIDs.contains(outChild.id))
        }

        // 6. ViewStereo_Output 単体選択 → 0 件
        store.updateSelection([outputNode.id])
        XCTAssertEqual(store.selectedBatchScope, .selectedItems)
        XCTAssertEqual(store.selectedBatchCount, 0)

        // 7. 解除（deselectAll）→ 未選択・フォルダ全件フォールバック（5件）
        store.deselectAll()
        XCTAssertTrue(store.selectedNodeIDs.isEmpty)
        XCTAssertEqual(store.selectedBatchScope, .folderAll)
        XCTAssertEqual(store.selectedBatchCount, 5)

        // 8. 存在しない stale ID を渡しても自動 prune され「選択あり扱いなのに全件表示」にならないこと
        store.updateSelection(["item::/nonexistent/stale_file.jpg"])
        XCTAssertTrue(store.selectedNodeIDs.isEmpty)
        XCTAssertEqual(store.selectedBatchScope, .folderAll)
        XCTAssertEqual(store.selectedBatchCount, 5)

        // 9. 実 NSOutlineView（Coordinator）と store 選択の 1 対 1 同期検証
        let outlineRep = WorkspaceOutlineView(
            store: store,
            isLargeText: false,
            currentWorkspaceMode: { .stereoRestore },
            isBatchRunning: { false },
            onOpenItem: { _ in },
            onOpenForce2D: { _ in },
            onOpenForceStereo: { _ in },
            onOpenLRPair: { _, _ in },
            onRequestRenameLRPair: { _, _ in },
            onBatchSelection: {},
            onVerifySelection: {},
            onSetRootFolder: { _ in }
        )
        let coordinator = outlineRep.makeCoordinator()
        let outline = KeyHandlingOutlineView()
        outline.allowsMultipleSelection = true
        outline.allowsEmptySelection = true
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("MainColumn"))
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.dataSource = coordinator
        outline.delegate = coordinator
        coordinator.outlineView = outline
        coordinator.bindStore(store)
        coordinator.syncAll(forceReload: true)

        // 1件選択 → outline も 1 行選択
        store.updateSelection([fileNodes[3].id])
        let synced1 = await waitUntil(timeoutSeconds: 2.0) { outline.selectedRowIndexes.count == 1 }
        XCTAssertTrue(synced1)
        XCTAssertEqual(store.selectedBatchCount, 1)
        XCTAssertEqual(store.selectedBatchScope, .selectedItems)

        // 全選択 → outline も 5 行すべて選択（見た目と件数が 1 対 1 一致）
        store.selectAllVisibleFiles()
        let synced5 = await waitUntil(timeoutSeconds: 2.0) { outline.selectedRowIndexes.count == 5 }
        XCTAssertTrue(synced5)
        XCTAssertEqual(store.selectedBatchCount, 5)
        XCTAssertEqual(store.selectedBatchScope, .selectedItems)

        // 解除 → outline も 0 行選択・スコープは .folderAll
        store.deselectAll()
        let synced0 = await waitUntil(timeoutSeconds: 2.0) { outline.selectedRowIndexes.isEmpty }
        XCTAssertTrue(synced0)
        XCTAssertEqual(store.selectedBatchCount, 5)
        XCTAssertEqual(store.selectedBatchScope, .folderAll)

        // 10. 選択中ファイルがディスクから削除されて再スキャンされた場合も stale ID が除去されること
        store.updateSelection([fileNodes[4].id])
        XCTAssertEqual(store.selectedBatchCount, 1)
        try FileManager.default.removeItem(at: fileURLs[4])
        store.refreshAsync()
        let rescanned = await waitUntil(timeoutSeconds: 5.0) {
            !store.isScanning && store.allVisibleItems().count == 4
        }
        XCTAssertTrue(rescanned)
        XCTAssertTrue(store.selectedNodeIDs.isEmpty)
        XCTAssertEqual(store.selectedBatchScope, .folderAll)
        XCTAssertEqual(store.selectedBatchCount, 4)
    }

    /// ViewStereo_Output（出力画像15件入り）の折りたたみ → 展開（行番号+15シフト） → スクロール／リロード → 再折りたたみの
    /// 全遷移を通じて、1 行選択なら件数 1・selectedRowIndexes / 可視 rowView.isSelected も該当 1 行のみと一致し、
    /// ViewStereo_Output 配下ファイルやフィルタ非表示行がカウント・選択に混入しないことを実 NSOutlineView 上で検証
    func testOutputFolderExpansionScrollReloadAndCollapseSelectionConsistency() async throws {
        let workDir = tempWorkspaceDir.appendingPathComponent("SampleOutputExpandSync", isDirectory: true)
        let outDir = workDir.appendingPathComponent("ViewStereo_Output", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let tinyRGB = [UInt8](repeating: 120, count: 32 * 24 * 3)
        let names = [
            "5fb9bd93-b2f1-44d0-8f65-6a695c018654_3000.jpg",
            "7f9e0baf-414b-4d49-bcd5-178efb2c885e_3000.jpg",
            "16bbea9d-ad69-4c74-8e86-0e085b8b4fda_3000.jpg",
            "26cc8df6-cfb3-4e47-abc6-77a4d5af2093_3000.jpg",
            "62d1a3ab-83e9-4410-ad8d-3398e2985cae_3000.jpg",
            "97f30667-1024-40bb-ae77-4d984ea042bc_3000.jpg",
            "359a762d-d57f-4cfc-8494-41cad84557c4_3000.jpg",
            "635b4f49-c122-44fe-86b7-3e38b3346fc4_3000.jpg",
            "74887434-a7d3-4e12-b877-572216a1a77e_3000.jpg",
            "Ans_05092-150-Print_on_demand.jpg",
            "ce161087-52b7-4482-af1f-67b2219b96b8_3000.jpg",
            "dad05eab-4b43-4243-a095-a8b49cd4c612_3000.jpg",
            "e346f28a-2bee-43d8-8d2f-ed4b75a9c45f_3000.jpg",
            "e9e14f0e-6122-4d2e-b794-5e5a8083d707_3000.jpg",
            "fc1066df-0fc0-4645-903c-c14ec508cfee_3000.jpg"
        ]
        for name in names {
            try writePNG(rgb: tinyRGB, width: 32, height: 24, to: workDir.appendingPathComponent(name))
            let stem = (name as NSString).deletingPathExtension
            try writePNG(rgb: tinyRGB, width: 32, height: 24, to: outDir.appendingPathComponent("\(stem)_GrayAnaglyph.jpg"))
        }

        let store = WorkspaceBrowserStore()
        store.setRootFolder(workDir, pairingMode: .auto, outputFolder: outDir, includeSubfolders: false)
        let scanned = await waitUntil(timeoutSeconds: 5.0) {
            !store.isScanning && store.allVisibleItems().count == 15
        }
        XCTAssertTrue(scanned)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 640),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 280, height: 640))
        scrollView.hasVerticalScroller = true
        let outline = KeyHandlingOutlineView(frame: NSRect(x: 0, y: 0, width: 280, height: 640))
        outline.headerView = nil
        outline.allowsMultipleSelection = true
        outline.allowsEmptySelection = true
        outline.selectionHighlightStyle = .regular
        outline.style = .plain
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("MainColumn"))
        col.width = 280
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        let outlineRep = WorkspaceOutlineView(
            store: store,
            isLargeText: false,
            currentWorkspaceMode: { .stereoRestore },
            isBatchRunning: { false },
            onOpenItem: { _ in },
            onOpenForce2D: { _ in },
            onOpenForceStereo: { _ in },
            onOpenLRPair: { _, _ in },
            onRequestRenameLRPair: { _, _ in },
            onBatchSelection: {},
            onVerifySelection: {},
            onSetRootFolder: { _ in }
        )
        let coordinator = outlineRep.makeCoordinator()
        outline.dataSource = coordinator
        outline.delegate = coordinator
        scrollView.documentView = outline
        window.contentView = scrollView
        coordinator.outlineView = outline
        coordinator.bindStore(store)
        coordinator.syncAll(forceReload: true)
        window.layoutIfNeeded()

        func assertRowViewsMatchSelection(file: StaticString = #filePath, line: UInt = #line) {
            window.layoutIfNeeded()
            outline.layoutSubtreeIfNeeded()
            outline.enumerateAvailableRowViews { rowView, row in
                let expected = outline.selectedRowIndexes.contains(row)
                XCTAssertEqual(rowView.isSelected, expected, "Row \(row) isSelected mismatch", file: file, line: line)
            }
        }

        let rootNodes = store.rootNodes()
        let outputNode = try XCTUnwrap(rootNodes.first(where: { $0.isOutputFolder }))
        let firstFile = try XCTUnwrap(rootNodes.first(where: { !$0.isDirectory && $0.displayName.hasPrefix("5fb9bd93") }))

        // 1. 折りたたみ状態：1 行目（5fb9bd93）のみ選択 → count=1, row=1 のみ選択
        store.activeItemID = firstFile.item?.id
        let collapsedSynced = await waitUntil(timeoutSeconds: 2.0) {
            outline.numberOfRows == 16 && outline.selectedRowIndexes == IndexSet(integer: 1)
        }
        XCTAssertTrue(collapsedSynced)
        XCTAssertEqual(store.selectedNodeIDs, [firstFile.id])
        XCTAssertEqual(store.selectedBatchScope, .selectedItems)
        XCTAssertEqual(store.selectedBatchCount, 1)
        XCTAssertEqual(store.resolveBatchItems().count, 1)
        assertRowViewsMatchSelection()

        // 2. ViewStereo_Output 展開（初回非同期ロード → 行番号が row 1 → row 16 へ +15 シフト）
        if coordinator.outlineView(outline, shouldExpandItem: outputNode) {
            outline.expandItem(outputNode)
        }
        let expandedSynced = await waitUntil(timeoutSeconds: 3.0) {
            !store.childNodes(of: outputNode).isEmpty
                && outline.numberOfRows == 31
                && outline.selectedRowIndexes == IndexSet(integer: 16)
        }
        XCTAssertTrue(expandedSynced)
        XCTAssertEqual(store.selectedNodeIDs, [firstFile.id])
        XCTAssertEqual(store.selectedBatchScope, .selectedItems)
        XCTAssertEqual(store.selectedBatchCount, 1)
        XCTAssertEqual(store.resolveBatchItems().count, 1)
        XCTAssertEqual((outline.item(atRow: 16) as? WorkspaceBrowserNode)?.id, firstFile.id)
        assertRowViewsMatchSelection()

        // 3. 展開状態でのスクロール（先頭→中部→末尾→中部）＋ refreshAsync リロードでも 1 行選択と一致
        for targetRow in [0, 18, 30, 16] {
            outline.scrollRowToVisible(targetRow)
            window.layoutIfNeeded()
            outline.layoutSubtreeIfNeeded()
            XCTAssertEqual(store.selectedNodeIDs, [firstFile.id])
            XCTAssertEqual(store.selectedBatchScope, .selectedItems)
            XCTAssertEqual(store.selectedBatchCount, 1)
            XCTAssertEqual(outline.selectedRowIndexes, IndexSet(integer: 16))
            assertRowViewsMatchSelection()
        }

        store.refreshAsync()
        let reloaded = await waitUntil(timeoutSeconds: 3.0) {
            !store.isScanning && outline.numberOfRows == 31 && outline.selectedRowIndexes == IndexSet(integer: 16)
        }
        XCTAssertTrue(reloaded)
        XCTAssertEqual(store.selectedNodeIDs, [firstFile.id])
        XCTAssertEqual(store.selectedBatchScope, .selectedItems)
        XCTAssertEqual(store.selectedBatchCount, 1)
        XCTAssertEqual(store.resolveBatchItems().count, 1)
        assertRowViewsMatchSelection()

        // 4. 再折りたたみ → 行番号が row 16 → row 1 へ戻っても 1 行選択・count=1 を維持
        outline.collapseItem(outputNode)
        let recollapsed = await waitUntil(timeoutSeconds: 2.0) {
            outline.numberOfRows == 16 && outline.selectedRowIndexes == IndexSet(integer: 1)
        }
        XCTAssertTrue(recollapsed)
        XCTAssertEqual(store.selectedNodeIDs, [firstFile.id])
        XCTAssertEqual(store.selectedBatchScope, .selectedItems)
        XCTAssertEqual(store.selectedBatchCount, 1)
        XCTAssertEqual(store.resolveBatchItems().count, 1)
        assertRowViewsMatchSelection()

        // 5. ViewStereo_Output を再展開し、配下の出力画像（1件・全15件）を選択しても一括書出対象は常に 0 件（誤カウント・再処理防止）
        if coordinator.outlineView(outline, shouldExpandItem: outputNode) {
            outline.expandItem(outputNode)
        }
        let reexpanded = await waitUntil(timeoutSeconds: 2.0) { outline.numberOfRows == 31 }
        XCTAssertTrue(reexpanded)
        let outputChildren = store.childNodes(of: outputNode)
        XCTAssertEqual(outputChildren.count, 15)
        XCTAssertTrue(outputChildren.allSatisfy { $0.isInsideOutputFolder })

        outline.selectRowIndexes(IndexSet(1...15), byExtendingSelection: false)
        let outputChildrenSelected = await waitUntil(timeoutSeconds: 2.0) {
            store.selectedNodeIDs.count == 15
        }
        XCTAssertTrue(outputChildrenSelected)
        XCTAssertEqual(store.selectedBatchScope, .selectedItems)
        XCTAssertEqual(store.selectedBatchCount, 0)
        XCTAssertTrue(store.resolveBatchItems().isEmpty)
        assertRowViewsMatchSelection()

        // 6. 展開中に全選択(⌘A相当) → 出力フォルダ配下は除外され本体 15 件のみ選択、さらに検索フィルタで 1 行のみ表示されたら
        // 非表示 14 行は選択から即時除去され count=1 / outlineSel.count=1 で 1 対 1 一致すること
        store.selectAllVisibleFiles()
        let allSelected = await waitUntil(timeoutSeconds: 2.0) {
            outline.selectedRowIndexes == IndexSet(16...30)
        }
        XCTAssertTrue(allSelected)
        XCTAssertEqual(store.selectedBatchScope, .selectedItems)
        XCTAssertEqual(store.selectedBatchCount, 15)
        XCTAssertEqual(store.resolveBatchItems().count, 15)
        assertRowViewsMatchSelection()

        store.searchText = "5fb9bd93"
        let filteredSynced = await waitUntil(timeoutSeconds: 2.0) {
            outline.selectedRowIndexes.count == 1 && store.selectedNodeIDs == [firstFile.id]
        }
        XCTAssertTrue(filteredSynced)
        XCTAssertEqual(store.selectedBatchScope, .selectedItems)
        XCTAssertEqual(store.selectedBatchCount, 1)
        XCTAssertEqual(store.resolveBatchItems().count, 1)
        assertRowViewsMatchSelection()
    }
}
