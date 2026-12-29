import CoreGraphics
import Foundation
import StereoCore
import StereoStudioCore
import XCTest
@testable import ViewStereo

final class StereoCropInnerAndHandoffTests: XCTestCase {

    // MARK: - Helpers

    private func makeRoundedRectAlphaMask(
        width w: Int,
        height h: Int,
        topRxRatio: Double,
        topRyRatio: Double,
        botRxRatio: Double,
        botRyRatio: Double,
        aaEdgeWidth: Double = 2.0
    ) -> [UInt8] {
        var alpha = [UInt8](repeating: 255, count: w * h)
        let topRx = max(0.0, Double(w) * topRxRatio)
        let topRy = max(0.0, Double(h) * topRyRatio)
        let botRx = max(0.0, Double(w) * botRxRatio)
        let botRy = max(0.0, Double(h) * botRyRatio)

        for y in 0..<h {
            let fy = Double(y) + 0.5
            for x in 0..<w {
                let fx = Double(x) + 0.5
                var signedDist = 100.0
                if topRx > 1.0 && topRy > 1.0 && fy < topRy {
                    if fx < topRx {
                        let nx = (topRx - fx) / topRx
                        let ny = (topRy - fy) / topRy
                        let r = sqrt(nx * nx + ny * ny)
                        signedDist = (1.0 - r) * min(topRx, topRy)
                    } else if fx > Double(w) - topRx {
                        let nx = (fx - (Double(w) - topRx)) / topRx
                        let ny = (topRy - fy) / topRy
                        let r = sqrt(nx * nx + ny * ny)
                        signedDist = (1.0 - r) * min(topRx, topRy)
                    }
                } else if botRx > 1.0 && botRy > 1.0 && fy > Double(h) - botRy {
                    if fx < botRx {
                        let nx = (botRx - fx) / botRx
                        let ny = (fy - (Double(h) - botRy)) / botRy
                        let r = sqrt(nx * nx + ny * ny)
                        signedDist = (1.0 - r) * min(botRx, botRy)
                    } else if fx > Double(w) - botRx {
                        let nx = (fx - (Double(w) - botRx)) / botRx
                        let ny = (fy - (Double(h) - botRy)) / botRy
                        let r = sqrt(nx * nx + ny * ny)
                        signedDist = (1.0 - r) * min(botRx, botRy)
                    }
                }

                let aNorm: Double
                if signedDist <= -aaEdgeWidth * 0.5 {
                    aNorm = 0.0
                } else if signedDist >= aaEdgeWidth * 0.5 {
                    aNorm = 1.0
                } else {
                    aNorm = (signedDist + aaEdgeWidth * 0.5) / aaEdgeWidth
                }
                alpha[y * w + x] = UInt8(max(0, min(255, Int((aNorm * 255.0).rounded()))))
            }
        }
        return alpha
    }

    private func decodeCGImageToRGB(_ cgImage: CGImage) -> (rgb: [UInt8], width: Int, height: Int) {
        let w = cgImage.width
        let h = cgImage.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        )
        ctx?.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            rgb[i * 3] = rgba[i * 4]
            rgb[i * 3 + 1] = rgba[i * 4 + 1]
            rgb[i * 3 + 2] = rgba[i * 4 + 2]
        }
        return (rgb, w, h)
    }

    private func makeUniformFlow(width: Int, height: Int, dxLR: Float) -> StudioRAFTFlowResult {
        let count = width * height
        let geom = StudioRAFTResamplingGeometry(
            sourceWidth: width,
            sourceHeight: height,
            bucketWidth: width,
            bucketHeight: height
        )
        return StudioRAFTFlowResult(
            flowWidth: width,
            flowHeight: height,
            sourceWidth: width,
            sourceHeight: height,
            geometry: geom,
            forwardX: [Float](repeating: dxLR, count: count),
            forwardY: [Float](repeating: 0.0, count: count),
            backwardX: [Float](repeating: -dxLR, count: count),
            backwardY: [Float](repeating: 0.0, count: count),
            fbConsistencyError: [Float](repeating: 0.0, count: count),
            usedMetalCorrelation: false,
            elapsedMs: 1.0
        )
    }

    /// 対象実カード（四隅丸角＋ベージュ台紙）と同等構造の合成ステレオカードを生成する
    private func makeSyntheticRoundedMountCard(
        cardW: Int = 800,
        cardH: Int = 420,
        boxL: InteractivePromptBox = InteractivePromptBox(normMinX: 0.093, normMinY: 0.102, normMaxX: 0.496, normMaxY: 0.921),
        boxR: InteractivePromptBox = InteractivePromptBox(normMinX: 0.503, normMinY: 0.102, normMaxX: 0.906, normMaxY: 0.921),
        topArchRatio: Double = 0.182,
        botRoundRatio: Double = 0.180,
        mountRGB: (UInt8, UInt8, UInt8) = (232, 212, 168)
    ) -> (rgb: [UInt8], maskL: [Bool], maskR: [Bool], leftBox: (x0: Int, y0: Int, x1: Int, y1: Int), rightBox: (x0: Int, y0: Int, x1: Int, y1: Int)) {
        var rgb = [UInt8](repeating: 0, count: cardW * cardH * 3)
        for i in 0..<(cardW * cardH) {
            rgb[i * 3] = mountRGB.0
            rgb[i * 3 + 1] = mountRGB.1
            rgb[i * 3 + 2] = mountRGB.2
        }

        let arch = StereoCardSegmenter.makeGuideArchParams(topRyRatio: topArchRatio, botRyRatio: botRoundRatio)
        let direct = StereoCardSegmenter.buildGuideDirectMasks(
            boxL: boxL,
            boxR: boxR,
            archParams: arch,
            maskW: cardW,
            maskH: cardH,
            insetRatio: 0.0
        )

        func boxPixels(_ b: InteractivePromptBox) -> (x0: Int, y0: Int, x1: Int, y1: Int) {
            (
                x0: max(0, Int((b.normMinX * Double(cardW)).rounded())),
                y0: max(0, Int((b.normMinY * Double(cardH)).rounded())),
                x1: min(cardW, Int((b.normMaxX * Double(cardW)).rounded())),
                y1: min(cardH, Int((b.normMaxY * Double(cardH)).rounded()))
            )
        }

        let lb = boxPixels(boxL)
        let rb = boxPixels(boxR)

        // 左右の写真領域内（マスク内）に高コントラストな決定論的テクスチャを描画（元台紙ベージュと明確に分離）
        func paintPhoto(mask: [Bool], box: (x0: Int, y0: Int, x1: Int, y1: Int), shiftX: Int) {
            for y in box.y0..<box.y1 {
                let ly = y - box.y0
                for x in box.x0..<box.x1 {
                    guard mask[y * cardW + x] else { continue }
                    let lx = (x - box.x0) + shiftX
                    let checker = (((lx / 12) + (ly / 12)) % 2 == 0) ? 24 : 0
                    let ring = Int(18.0 * sin(Double(lx) * 0.17) * cos(Double(ly) * 0.13))
                    let r = UInt8(max(20, min(145, 72 + checker + ring)))
                    let g = UInt8(max(25, min(155, 86 + checker - ring / 2)))
                    let b = UInt8(max(20, min(135, 62 + (checker / 2) + ring / 3)))
                    let off = (y * cardW + x) * 3
                    rgb[off] = r
                    rgb[off + 1] = g
                    rgb[off + 2] = b
                }
            }
        }
        paintPhoto(mask: direct.maskL, box: lb, shiftX: 0)
        paintPhoto(mask: direct.maskR, box: rb, shiftX: 4)
        return (rgb, direct.maskL, direct.maskR, lb, rb)
    }

    // MARK: - 1. 案 A-1 最大面積・軸平行内接矩形クロップの決定論的検証

    func testLargestInscribedAxisParallelRectRemovesRoundedCornersAndSoftAntiAlias() {
        let w = 400
        let h = 420
        // 対象カード相当（topRy=0.182, botRy=0.180, rx=ry*1.35）＋ 境界アンチエイリアス 2px
        let alphaL = makeRoundedRectAlphaMask(
            width: w, height: h,
            topRxRatio: 0.182 * 1.35, topRyRatio: 0.182,
            botRxRatio: 0.180 * 1.35, botRyRatio: 0.180,
            aaEdgeWidth: 3.0
        )
        // 右眼マスクは左上だけわずかに大きく欠けている非対称ケース（交差 L ∩ R を検証）
        var alphaR = alphaL
        for y in 0..<44 {
            for x in 0..<44 {
                alphaR[y * w + x] = 0
            }
        }

        // マスク外・アンチエイリアス領域には元台紙ベージュ (232, 212, 168) を混色、内側は写真色 (60, 95, 70)
        var leftRGB = [UInt8](repeating: 0, count: w * h * 3)
        var rightRGB = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            let aL = Double(alphaL[i]) / 255.0
            let aR = Double(alphaR[i]) / 255.0
            leftRGB[i * 3] = UInt8((60.0 * aL + 232.0 * (1.0 - aL)).rounded())
            leftRGB[i * 3 + 1] = UInt8((95.0 * aL + 212.0 * (1.0 - aL)).rounded())
            leftRGB[i * 3 + 2] = UInt8((70.0 * aL + 168.0 * (1.0 - aL)).rounded())

            rightRGB[i * 3] = UInt8((60.0 * aR + 232.0 * (1.0 - aR)).rounded())
            rightRGB[i * 3 + 1] = UInt8((95.0 * aR + 212.0 * (1.0 - aR)).rounded())
            rightRGB[i * 3 + 2] = UInt8((70.0 * aR + 168.0 * (1.0 - aR)).rounded())
        }

        let res = StereoCardSegmenter.cropPairToInscribedRectIfNeeded(
            leftRGB: leftRGB,
            rightRGB: rightRGB,
            alphaL: alphaL,
            alphaR: alphaR,
            width: w,
            height: h,
            hasValidAlphaMasks: true
        )

        guard let rect = res.rect else {
            XCTFail("Expected valid inscribed crop rect")
            return
        }
        XCTAssertLessThan(res.width, w, "丸角カードでは幅が内接クロップされるべき")
        XCTAssertLessThan(res.height, h, "丸角カードでは高さが内接クロップされるべき")
        let areaRatio = Double(res.width * res.height) / Double(w * h)
        // 単純な上下肩下カット（約 63.8%）より確実に広い画角を維持しつつ、元台紙角を完全排除できること
        XCTAssertGreaterThan(areaRatio, 0.70, "最大面積内接矩形は縦フルカットより広い画角を維持すべき (actual=\(areaRatio))")

        // 切り抜き後の全画素（四隅含む 100%）が完全に写真色 (60, 95, 70) であり、台紙ベージュや AA 混色が 0 件であること
        var contaminatedCount = 0
        for i in 0..<(res.width * res.height) {
            let lOk = (res.leftRGB[i * 3] == 60 && res.leftRGB[i * 3 + 1] == 95 && res.leftRGB[i * 3 + 2] == 70)
            let rOk = (res.rightRGB[i * 3] == 60 && res.rightRGB[i * 3 + 1] == 95 && res.rightRGB[i * 3 + 2] == 70)
            if !lOk || !rOk {
                contaminatedCount += 1
            }
        }
        XCTAssertEqual(contaminatedCount, 0, "切り抜き後の全画素に元台紙ベージュや AA 混色が 1px も残ってはならない")
        // 非対称欠け領域 (0..<44, 0..<44) に侵入していないこと
        XCTAssertTrue(rect.x0 >= 44 || rect.y0 >= 44, "片眼欠け領域を含む交差マスク外に侵入してはならない")

        // 完全矩形（全画素 255）では 1px も削らないこと
        let fullAlpha = [UInt8](repeating: 255, count: w * h)
        let fullRect = StereoCardSegmenter.largestInscribedAxisParallelRect(
            alphaL: fullAlpha, alphaR: fullAlpha, width: w, height: h
        )
        XCTAssertEqual(fullRect, StereoCardSegmenter.InscribedCropRect(x0: 0, y0: 0, x1: w, y1: h))

        // 極小マスク（面積比 < 25%）では安全フォールバック（nil → 元サイズ返却）が働くこと
        var tinyAlpha = [UInt8](repeating: 0, count: w * h)
        for y in 180..<240 {
            for x in 170..<230 {
                tinyAlpha[y * w + x] = 255
            }
        }
        let tinyRect = StereoCardSegmenter.largestInscribedAxisParallelRect(
            alphaL: tinyAlpha, alphaR: tinyAlpha, width: w, height: h
        )
        XCTAssertNil(tinyRect, "異常な極小マスクでは安全フォールバックとして nil を返すべき")
        let fallbackRes = StereoCardSegmenter.cropPairToInscribedRectIfNeeded(
            leftRGB: leftRGB, rightRGB: rightRGB, alphaL: tinyAlpha, alphaR: tinyAlpha,
            width: w, height: h, hasValidAlphaMasks: true
        )
        XCTAssertEqual(fallbackRes.width, w)
        XCTAssertEqual(fallbackRes.height, h)
    }

    // MARK: - 2. maskGuideOverride 経由の .cropInner vs .keepArchBlack 分岐検証

    func testFinalizeInteractiveMasksCropInnerVsKeepArchBlackRemovesMountCorners() {
        let boxL = InteractivePromptBox(normMinX: 0.093, normMinY: 0.102, normMaxX: 0.496, normMaxY: 0.921)
        let boxR = InteractivePromptBox(normMinX: 0.503, normMinY: 0.102, normMaxX: 0.906, normMaxY: 0.921)
        let synth = makeSyntheticRoundedMountCard(boxL: boxL, boxR: boxR, topArchRatio: 0.182, botRoundRatio: 0.180)
        let cardW = 800
        let cardH = 420
        let baseCtx = StereoCardSegmenter.OriginalCardMountContext(
            cardRGB: synth.rgb,
            cardWidth: cardW,
            cardHeight: cardH,
            leftBox: synth.leftBox,
            rightBox: synth.rightBox,
            maskL: synth.maskL,
            maskR: synth.maskR,
            maskWidth: cardW,
            maskHeight: cardH,
            rawSegMaskL: synth.maskL,
            rawSegMaskR: synth.maskR,
            rawSegMaskWidth: cardW,
            rawSegMaskHeight: cardH,
            skewAngleRad: 0.0,
            autoDeskewAngleRad: 0.0,
            sampledCardRGB: (232, 212, 168),
            archParams: StereoCardSegmenter.makeGuideArchParams(topRyRatio: 0.182, botRyRatio: 0.180),
            unmaskedLeftRGB: [],
            unmaskedRightRGB: [],
            unmaskedAlphaL: [],
            unmaskedAlphaR: [],
            unmaskedWidth: 0,
            unmaskedHeight: 0
        )
        let override = FolderMaskGuideOverride(
            boxL: boxL,
            boxR: boxR,
            topArchRatio: 0.182,
            botRoundRatio: 0.180,
            insetRatio: 0.006,
            skewAngleDeg: 0.0
        )

        guard let keepRes = StereoCardSegmenter.shared.applyDewarpAndFinalizePair(
            baseContext: baseCtx,
            dewarpParams: nil,
            maskGuideOverride: override,
            mode: .keepArchBlack
        ), let cropRes = StereoCardSegmenter.shared.applyDewarpAndFinalizePair(
            baseContext: baseCtx,
            dewarpParams: nil,
            maskGuideOverride: override,
            mode: .cropInner
        ) else {
            XCTFail("applyDewarpAndFinalizePair failed")
            return
        }

        XCTAssertTrue(keepRes.cropResult.preservedArch)
        XCTAssertFalse(cropRes.cropResult.preservedArch)

        // .cropInner は .keepArchBlack（外接矩形）より明確に小さい内接矩形になっていること
        XCTAssertLessThan(cropRes.cropResult.width, keepRes.cropResult.width)
        XCTAssertLessThan(cropRes.cropResult.height, keepRes.cropResult.height)

        // .keepArchBlack の四隅は黒マスクされていること（ベージュ台紙が露出しない）
        let kw = keepRes.cropResult.width
        let kh = keepRes.cropResult.height
        for (cx, cy) in [(0, 0), (kw - 1, 0), (0, kh - 1), (kw - 1, kh - 1)] {
            let off = (cy * kw + cx) * 3
            XCTAssertLessThanOrEqual(keepRes.cropResult.leftRGB[off], 5, "keepArchBlack の四隅は黒であるべき")
            XCTAssertLessThanOrEqual(keepRes.cropResult.rightRGB[off], 5)
        }

        // .cropInner の全画素（四隅含む）にベージュ元台紙 (232,212,168) も黒アーチ (0,0,0) も残っていないこと
        let cw = cropRes.cropResult.width
        let ch = cropRes.cropResult.height
        var beigeLike = 0
        var blackCorner = 0
        for i in 0..<(cw * ch) {
            for buf in [cropRes.cropResult.leftRGB, cropRes.cropResult.rightRGB] {
                let r = Int(buf[i * 3]), g = Int(buf[i * 3 + 1]), b = Int(buf[i * 3 + 2])
                if r > 175 && g > 160 && b > 125 {
                    beigeLike += 1
                }
                if r < 10 && g < 10 && b < 10 {
                    blackCorner += 1
                }
            }
        }
        XCTAssertEqual(beigeLike, 0, "cropInner 出力にベージュ色の元台紙角が残ってはならない")
        XCTAssertEqual(blackCorner, 0, "cropInner 出力に黒アーチ欠けが残ってはならない")

        // 非破壊 MountContext には元カード全体と外接 unmasked 寸法が保持されていること
        XCTAssertEqual(cropRes.preservedBaseContext.cardWidth, cardW)
        XCTAssertEqual(cropRes.preservedBaseContext.unmaskedWidth, kw)
        XCTAssertEqual(cropRes.preservedBaseContext.unmaskedHeight, kh)
    }

    // MARK: - 3. applyRecipeAndRealign の順序・非巻き戻し・activeCardMask 遮断検証

    @MainActor
    func testApplyRecipeAndRealignPreservesCropInnerOverSavedSettingsAndSidecar() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ViewStereoCropInnerRealignTest_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let cardURL = tmpDir.appendingPathComponent("rounded_card_test.png")
        let boxL = InteractivePromptBox(normMinX: 0.093, normMinY: 0.102, normMaxX: 0.496, normMaxY: 0.921)
        let boxR = InteractivePromptBox(normMinX: 0.503, normMinY: 0.102, normMaxX: 0.906, normMaxY: 0.921)
        let synth = makeSyntheticRoundedMountCard(cardW: 800, cardH: 420, boxL: boxL, boxR: boxR)
        XCTAssertTrue(StereoImageIO.saveRGB(synth.rgb, width: 800, height: 420, to: cardURL, type: .png))

        // 旧設定 "Keep Arch (Black)" + maskGuideOverride を ViewStereo_Settings.json と .vstereo の両方に保存（緑 OK 相当）
        let savedOverride = FolderMaskGuideOverride(
            boxL: boxL,
            boxR: boxR,
            topArchRatio: 0.182,
            botRoundRatio: 0.180,
            insetRatio: 0.006,
            skewAngleDeg: 0.0
        )
        let savedItem = FolderItemSettings(
            updatedAt: Date(),
            stereoCardModeRaw: StereoCardMode.keepArchBlack.rawValue,
            useCoreMLCardSegmentation: false,
            frameStyleRaw: StereoFrameStyle.off.rawValue,
            autoAlignOnLoad: true,
            autoColorModeRaw: StereoAutoColorMode.off.rawValue,
            keepOriginalAspectRatio: false,
            usePersonMotionMask: false,
            useAttentionSaliency: false,
            removeUnilateralNoise: false,
            isSwapped: false,
            windowShiftX: 0.0,
            maskGuideOverride: savedOverride,
            cardMountPresetRaw: StereoCardMountPreset.autoSampleColor.rawValue,
            cardSizeSpecRaw: StereoCardSizeSpec.standard.rawValue,
            cardPrintCutStyleRaw: StereoCardPrintCutStyle.autoFromPreset.rawValue,
            cardCenterGapStyleRaw: StereoCardCenterGapStyle.autoFromPreset.rawValue,
            cardTextModeRaw: StereoCardTextMode.none.rawValue,
            cardBottomCaption: "",
            cardTopCenterText: "",
            cardLeftMarginText: "",
            cardRightMarginText: "",
            cardUseFilenameAsCaption: false,
            isRestorationEnabled: false,
            restorationPrintToneRaw: VintagePrintTone.original.rawValue,
            restorationAutoLevel: 0,
            restorationLocalContrast: 0,
            restorationDeblurStrength: 0,
            restorationTextureProtection: 60,
            restorationColorizationModeRaw: StereoColorizationMode.off.rawValue,
            restorationColorStrength: 20,
            restorationPaperWarmth: 30,
            virtualDepthBasePercent: 3.0,
            depthGamma: 1.0,
            exportLayoutRaw: StereoExportLayout.sbs.rawValue,
            exportImageFormatRaw: StereoExportImageFormat.png.rawValue
        )
        let folderDoc = FolderSettingsDocument(
            version: 3,
            updatedAt: Date(),
            items: [cardURL.lastPathComponent: savedItem]
        )
        _ = try WorkspaceFolderSettingsStore.save(folderDoc, to: tmpDir)
        let sidecarURL = cardURL.appendingPathExtension("vstereo")
        let sidecarV2 = ViewStereoSidecarDocumentV2(
            schemaVersion: 2,
            appVersion: "0.7.1",
            updatedAt: Date(),
            sourceFilename: cardURL.lastPathComponent,
            settings: savedItem
        )
        let encodedSidecar = try StereoSidecarCodec.makeEncoder().encode(sidecarV2)
        try encodedSidecar.write(to: sidecarURL)

        let vm = ViewStereoViewModel()
        vm.batchInputFolder = tmpDir
        vm.loadSingleSBSImage(url: cardURL)

        let waitUntilIdle: () async -> Void = {
            for _ in 0..<240 {
                if !vm.isProcessing && vm.hasLoadedImages {
                    break
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        await waitUntilIdle()

        XCTAssertEqual(vm.stereoCardMode, .keepArchBlack, "初回ロード時は保存済みの元枠を残す設定が復元される")
        let keepWidth = vm.activeWidth
        let keepHeight = vm.activeHeight
        XCTAssertGreaterThan(keepWidth, 100)
        XCTAssertGreaterThan(keepHeight, 100)

        // ユーザーが「矩形クロップ」へ切り替えて「基本設定で再整準」を実行
        vm.stereoCardMode = .cropInner
        vm.applyRecipeAndRealign()
        await waitUntilIdle()

        XCTAssertEqual(vm.stereoCardMode, .cropInner, "applyRecipeAndRealign 後に旧設定（Keep Arch）へ巻き戻ってはならない")
        XCTAssertNil(vm.activeCardMask, "矩形クロップ（.cropInner）時は activeCardMask が nil であるべき")
        XCTAssertLessThan(vm.activeWidth, keepWidth, "矩形クロップ後の出力幅は元枠を残すより小さく内接クロップされるべき")
        XCTAssertLessThan(vm.activeHeight, keepHeight, "矩形クロップ後の出力高さは元枠を残すより小さく内接クロップされるべき")
        XCTAssertEqual(
            vm.folderSettingsMap[cardURL.lastPathComponent]?.stereoCardModeRaw,
            StereoCardMode.cropInner.rawValue,
            "フォルダ設定マップも新しい矩形クロップ設定へ確定保存されているべき"
        )

        // 単体ファイルモード（フォルダなし）＋旧 .vstereo サイドカーのみ存在する場合でも巻き戻らないこと
        vm.batchInputFolder = nil
        vm.stereoCardMode = .cropInner
        vm.applyRecipeAndRealign()
        await waitUntilIdle()
        XCTAssertEqual(vm.stereoCardMode, .cropInner, "単体ファイル＋旧 .vstereo サイドカーでも巻き戻ってはならない")
        XCTAssertNil(vm.activeCardMask)
    }

    // MARK: - 4. Send to Studio（Handoff）の WYSIWYG 分岐＋復元パイプライン統一検証

    func testStudioHandoffWYSIWYGAndRestorationPipelineParity() throws {
        let tmpStage = FileManager.default.temporaryDirectory
            .appendingPathComponent("ViewStereoHandoffWYSIWYGTest_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpStage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpStage) }

        let w = 160
        let h = 168
        let roundedMask = makeRoundedRectAlphaMask(
            width: w, height: h,
            topRxRatio: 0.24, topRyRatio: 0.18,
            botRxRatio: 0.24, botRyRatio: 0.18,
            aaEdgeWidth: 2.0
        )

        // 物理 L/R バッファ：マスク外（四隅）にベージュ元台紙 (232, 212, 168)、内側に左右で少し異なる実写色
        var physL = [UInt8](repeating: 0, count: w * h * 3)
        var physR = [UInt8](repeating: 0, count: w * h * 3)
        var depthVals = [Float](repeating: 0.5, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let idx = y * w + x
                let inside = roundedMask[idx] >= 128
                let baseR: UInt8 = inside ? UInt8(60 + (x % 40)) : 232
                let baseG: UInt8 = inside ? UInt8(90 + (y % 40)) : 212
                let baseB: UInt8 = inside ? UInt8(70 + ((x + y) % 30)) : 168
                physL[idx * 3] = baseR
                physL[idx * 3 + 1] = baseG
                physL[idx * 3 + 2] = baseB

                // 右眼は意図的に青みを変えて isSwapped 検証と Cross-Eye 転写を観測可能にする
                physR[idx * 3] = inside ? UInt8(min(255, Int(baseR) + 18)) : 232
                physR[idx * 3 + 1] = baseG
                physR[idx * 3 + 2] = inside ? UInt8(max(0, Int(baseB) - 18)) : 168

                depthVals[idx] = Float(x) / Float(max(1, w - 1)) * 0.8 + 0.1
            }
        }

        // Case A: 「元枠を残す（.keepArchBlack）」相当（cardAlphaMask あり）
        let keepPkg = try StereoExportCoordinator.renderAndWriteStudioHandoffPackage(
            physicalLeftRGB: physL,
            physicalRightRGB: physR,
            width: w,
            height: h,
            title: "KeepArchHandoff",
            windowShiftX: 0.0,
            isSwapped: false,
            isDepthSynthesized: true,
            cardAlphaMask: roundedMask,
            precomputedDepthValues: depthVals,
            precomputedDepthW: w,
            precomputedDepthH: h,
            stagingRootURL: tmpStage
        )
        let loadedKeep = try StudioHandoffManager.readPackage(
            id: keepPkg.id,
            targetConvention: .depthNearLow,
            stagingRootURL: tmpStage
        )
        let keepColor = decodeCGImageToRGB(loadedKeep.colorImage)
        XCTAssertEqual(keepColor.width, w)
        XCTAssertEqual(keepColor.height, h)
        XCTAssertEqual(loadedKeep.depthValues?.count, w * h)
        // 四隅は必ず黒マスク (0, 0, 0) になっておりベージュ台紙が露出しないこと
        for (cx, cy) in [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)] {
            let off = (cy * w + cx) * 3
            XCTAssertEqual(keepColor.rgb[off], 0, "keepArchBlack Handoff の四隅は黒アーチで遮蔽されるべき")
            XCTAssertEqual(keepColor.rgb[off + 1], 0)
            XCTAssertEqual(keepColor.rgb[off + 2], 0)
        }

        // Case B: 「矩形クロップ（.cropInner）」相当（内接矩形クロップ済み・cardAlphaMask == nil）
        let inscribed = StereoCardSegmenter.cropPairToInscribedRectIfNeeded(
            leftRGB: physL, rightRGB: physR,
            alphaL: roundedMask, alphaR: roundedMask,
            width: w, height: h, hasValidAlphaMasks: true
        )
        let iw = inscribed.width
        let ih = inscribed.height
        XCTAssertLessThan(iw, w)
        XCTAssertLessThan(ih, h)
        var inscribedDepth = [Float](repeating: 0.5, count: iw * ih)
        for y in 0..<ih {
            for x in 0..<iw {
                inscribedDepth[y * iw + x] = Float(x + y) / Float(max(1, iw + ih - 2))
            }
        }
        let cropPkg = try StereoExportCoordinator.renderAndWriteStudioHandoffPackage(
            physicalLeftRGB: inscribed.leftRGB,
            physicalRightRGB: inscribed.rightRGB,
            width: iw,
            height: ih,
            title: "CropInnerHandoff",
            windowShiftX: 0.0,
            isSwapped: false,
            isDepthSynthesized: true,
            cardAlphaMask: nil,
            precomputedDepthValues: inscribedDepth,
            precomputedDepthW: iw,
            precomputedDepthH: ih,
            stagingRootURL: tmpStage
        )
        let loadedCrop = try StudioHandoffManager.readPackage(
            id: cropPkg.id,
            targetConvention: .depthNearLow,
            stagingRootURL: tmpStage
        )
        let cropColor = decodeCGImageToRGB(loadedCrop.colorImage)
        XCTAssertEqual(cropColor.width, iw)
        XCTAssertEqual(cropColor.height, ih)
        XCTAssertEqual(loadedCrop.depthValues?.count, iw * ih)
        // 四隅は黒マスクでもベージュでもなく実写画素であること
        for (cx, cy) in [(0, 0), (iw - 1, 0), (0, ih - 1), (iw - 1, ih - 1)] {
            let off = (cy * iw + cx) * 3
            XCTAssertGreaterThan(cropColor.rgb[off], 30, "cropInner Handoff の四隅に黒枠が残ってはならない")
            XCTAssertLessThan(cropColor.rgb[off], 160, "cropInner Handoff の四隅にベージュ元台紙が残ってはならない")
        }
        // 16-bit 深度ラウンドトリップ精度（.disparityNearHigh → .depthNearLow 反転後の最大誤差 < 1e-4）
        if let decodedDepth = loadedCrop.depthValues {
            var maxErr: Float = 0.0
            for i in 0..<(iw * ih) {
                let expected = 1.0 - inscribedDepth[i]
                maxErr = max(maxErr, abs(decodedDepth[i] - expected))
            }
            XCTAssertLessThan(maxErr, 1e-4, "16-bit Handoff 深度精度が保持されていること (maxErr=\(maxErr))")
        }

        // Case C: 復元パイプライン（トーン復元＋ネガ反転＋isSwapped == true＋Cross-Eye Patching）が
        //         通常 RGB+D 書き出し（renderAndSaveSingleFile）とピクセル完全一致すること
        let toneOpts = VintageRestorationOptions(
            autoLevelStrength: 0.35,
            localContrastStrength: 0.2,
            printTone: .albumenSepia
        )
        let stroke = StereoCrossEyeStroke(
            side: .left,
            mode: .include,
            radiusNorm: 0.08,
            points: [StereoCrossEyeStrokePoint(x: 0.5, y: 0.5)]
        )
        let crossEyeOpts = StereoCrossEyePatchOptions(
            isEnabled: true,
            targetEye: .rightToLeft,
            manualStrokes: [stroke]
        )
        let zeroFlow = makeUniformFlow(width: iw, height: ih, dxLR: 0.0)

        let restoredHandoff = try StereoExportCoordinator.renderAndWriteStudioHandoffPackage(
            physicalLeftRGB: inscribed.leftRGB,
            physicalRightRGB: inscribed.rightRGB,
            width: iw,
            height: ih,
            title: "RestoredParity",
            windowShiftX: 0.0,
            isSwapped: true,
            isDepthSynthesized: true,
            cardAlphaMask: nil,
            restorationOptions: toneOpts,
            crossEyeOptions: crossEyeOpts,
            isNegativeInverted: true,
            precomputedDepthValues: inscribedDepth,
            precomputedDepthW: iw,
            precomputedDepthH: ih,
            raftFlow: zeroFlow,
            stagingRootURL: tmpStage
        )
        let loadedRestored = try StudioHandoffManager.readPackage(
            id: restoredHandoff.id,
            targetConvention: .disparityNearHigh,
            stagingRootURL: tmpStage
        )
        let handoffRGB = decodeCGImageToRGB(loadedRestored.colorImage)

        // 同一条件で通常 RGB+D 書き出しを実行し、左半分のカラー画像とピクセル完全一致を検証
        let rgbdURL = tmpStage.appendingPathComponent("parity_rgbd.png")
        let savedRGBD = StereoExportCoordinator.renderAndSaveSingleFile(
            left: inscribed.leftRGB,
            right: inscribed.rightRGB,
            width: iw,
            height: ih,
            style: .off,
            layout: .rgbd,
            imageFormat: .png,
            isSwapped: true,
            cardAlphaMask: nil,
            restorationOptions: toneOpts,
            crossEyeOptions: crossEyeOpts,
            isNegativeInverted: true,
            precomputedDepthValues: inscribedDepth,
            precomputedDepthW: iw,
            precomputedDepthH: ih,
            raftFlow: zeroFlow,
            to: rgbdURL
        )
        XCTAssertTrue(savedRGBD)
        guard let split = RGBDImageCodec.autoSplitRGBDFileIfApplicable(url: rgbdURL) else {
            XCTFail("Failed to split RGB+D parity PNG")
            return
        }
        let rgbdColor = decodeCGImageToRGB(split.colorImage)
        XCTAssertEqual(handoffRGB.width, rgbdColor.width)
        XCTAssertEqual(handoffRGB.height, rgbdColor.height)
        XCTAssertEqual(handoffRGB.rgb, rgbdColor.rgb, "Handoff カラー出力は通常 RGB+D 書き出しの復元・スワップ・Cross-Eye 結果と 100% ピクセル一致すべき")
        XCTAssertEqual(loadedRestored.depthValues?.count, iw * ih)

        // 復元なし（生カラー）とは明確に異なることも念押し検証
        XCTAssertNotEqual(handoffRGB.rgb, inscribed.rightRGB, "ネガ反転＋トーン復元＋Cross-Eye が確実に反映されているべき")
    }

    // MARK: - 5. StereoWorkbenchSaveQueue の mode rawValue 解釈 & StereoPreviewCache 署名差異

    func testWorkbenchSaveQueueRawValueAndPreviewCacheSignature() {
        XCTAssertEqual(StereoCardMode(rawValue: "Keep Arch (Black)"), .keepArchBlack)
        XCTAssertEqual(StereoCardMode(rawValue: "Crop Inner"), .cropInner)
        XCTAssertNil(StereoCardMode(rawValue: "keepArchBlack"))

        let sigKeep = StereoPreviewCache.makeRecipeSignature(
            cardModeRaw: StereoCardMode.keepArchBlack.rawValue,
            useCoreML: true,
            colorModeRaw: StereoAutoColorMode.symmetric.rawValue,
            keepAR: true,
            useMask: true,
            useSaliency: true,
            removeNoise: false,
            reconstructionKey: "trueStereo",
            maskGuideOverride: nil
        )
        let sigCrop = StereoPreviewCache.makeRecipeSignature(
            cardModeRaw: StereoCardMode.cropInner.rawValue,
            useCoreML: true,
            colorModeRaw: StereoAutoColorMode.symmetric.rawValue,
            keepAR: true,
            useMask: true,
            useSaliency: true,
            removeNoise: false,
            reconstructionKey: "trueStereo",
            maskGuideOverride: nil
        )
        XCTAssertNotEqual(sigKeep, sigCrop)
        XCTAssertTrue(sigKeep.hasPrefix("Keep Arch (Black)|"))
        XCTAssertTrue(sigCrop.hasPrefix("Crop Inner|"))
    }

    // MARK: - 6. 実カード（52f26e36-585d-47b3-bd8d-e6ec764e3193_6482.jpg）相当の実データ検証

    func testRealSampleCard52f26e36CropInnerRemovesBeigeCornersIfPresent() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sampleURL = projectRoot
            .appendingPathComponent("学習用データ01", isDirectory: true)
            .appendingPathComponent("52f26e36-585d-47b3-bd8d-e6ec764e3193_6482.jpg")
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            throw XCTSkip("Sample card not present in this checkout: \(sampleURL.path)")
        }

        guard let (decodedRGB, cardW, cardH) = StereoImageIO.loadNormalizedRGB(url: sampleURL) else {
            XCTFail("Failed to decode real sample card")
            return
        }

        // 同フォルダ ViewStereo_Settings.json 保存値と完全同一の maskGuideOverride
        let boxL = InteractivePromptBox(
            normMinX: 0.09290871201201029,
            normMinY: 0.10249584026622297,
            normMaxX: 0.4961428852201258,
            normMaxY: 0.9212902647882487
        )
        let boxR = InteractivePromptBox(
            normMinX: 0.502662514740566,
            normMinY: 0.10249584026622297,
            normMaxX: 0.9058966879486815,
            normMaxY: 0.9212902647882487
        )
        let arch = StereoCardSegmenter.makeGuideArchParams(topRyRatio: 0.182, botRyRatio: 0.180)
        let maskW = 1024
        let maskH = max(64, Int((Double(cardH) / Double(cardW) * Double(maskW)).rounded()))
        let direct = StereoCardSegmenter.buildGuideDirectMasks(
            boxL: boxL, boxR: boxR, archParams: arch,
            maskW: maskW, maskH: maskH, insetRatio: 0.006
        )
        let leftBoxTuple = (
            x0: Int((boxL.normMinX * Double(cardW)).rounded()),
            y0: Int((boxL.normMinY * Double(cardH)).rounded()),
            x1: Int((boxL.normMaxX * Double(cardW)).rounded()),
            y1: Int((boxL.normMaxY * Double(cardH)).rounded())
        )
        let rightBoxTuple = (
            x0: Int((boxR.normMinX * Double(cardW)).rounded()),
            y0: Int((boxR.normMinY * Double(cardH)).rounded()),
            x1: Int((boxR.normMaxX * Double(cardW)).rounded()),
            y1: Int((boxR.normMaxY * Double(cardH)).rounded())
        )
        let baseCtx = StereoCardSegmenter.OriginalCardMountContext(
            cardRGB: decodedRGB,
            cardWidth: cardW,
            cardHeight: cardH,
            leftBox: leftBoxTuple,
            rightBox: rightBoxTuple,
            maskL: direct.maskL,
            maskR: direct.maskR,
            maskWidth: maskW,
            maskHeight: maskH,
            rawSegMaskL: direct.maskL,
            rawSegMaskR: direct.maskR,
            rawSegMaskWidth: maskW,
            rawSegMaskHeight: maskH,
            skewAngleRad: 0.0,
            autoDeskewAngleRad: 0.0,
            sampledCardRGB: (224, 204, 152),
            archParams: arch,
            unmaskedLeftRGB: [],
            unmaskedRightRGB: [],
            unmaskedAlphaL: [],
            unmaskedAlphaR: [],
            unmaskedWidth: 0,
            unmaskedHeight: 0
        )
        let override = FolderMaskGuideOverride(
            boxL: boxL,
            boxR: boxR,
            topArchRatio: 0.182,
            botRoundRatio: 0.180,
            insetRatio: 0.006,
            skewAngleDeg: 0.0
        )

        guard let keepRes = StereoCardSegmenter.shared.applyDewarpAndFinalizePair(
            baseContext: baseCtx, dewarpParams: nil, maskGuideOverride: override, mode: .keepArchBlack
        ), let cropRes = StereoCardSegmenter.shared.applyDewarpAndFinalizePair(
            baseContext: baseCtx, dewarpParams: nil, maskGuideOverride: override, mode: .cropInner
        ) else {
            XCTFail("applyDewarpAndFinalizePair failed on real sample card")
            return
        }

        let kw = keepRes.cropResult.width
        let kh = keepRes.cropResult.height
        let cw = cropRes.cropResult.width
        let ch = cropRes.cropResult.height
        let areaRatio = Double(cw * ch) / Double(max(1, kw * kh))
        print(String(
            format: "[RealCard52f26e36] keepArch=%dx%d -> cropInner=%dx%d (W=%.1f%%, H=%.1f%%, Area=%.1f%%)",
            kw, kh, cw, ch,
            Double(cw) / Double(kw) * 100.0,
            Double(ch) / Double(kh) * 100.0,
            areaRatio * 100.0
        ))

        XCTAssertTrue(keepRes.cropResult.preservedArch)
        XCTAssertFalse(cropRes.cropResult.preservedArch)
        XCTAssertLessThan(cw, kw)
        XCTAssertLessThan(ch, kh)
        XCTAssertGreaterThan(areaRatio, 0.70, "実カードでも 70% 超の広い内接画角を保持すべき")

        // A. 自動抽出（Core ML / ヒューリスティックフォールバック）での .cropInner 実カード検証
        //    （extractPhotoPair(.cropInner) が currentMountContext に元外接 unmaskedLeftRGB/RightRGB も保持するため 1 パスで比較可能）
        let autoCrop = StereoCardSegmenter.shared.extractPhotoPair(from: decodedRGB, width: cardW, height: cardH, mode: .cropInner)
            ?? StereoCardSegmenter.shared.extractPhotoPairHeuristic(from: decodedRGB, width: cardW, height: cardH, mode: .cropInner)
        let autoCtx = StereoCardSegmenter.shared.currentMountContext
        XCTAssertNotNil(autoCrop)
        XCTAssertNotNil(autoCtx)

        // 元カード中央上部（左右写真の境界上部）のベージュ台紙実色を取得
        let mountSampleX = cardW / 2
        let mountSampleY = Int(Double(cardH) * 0.12)
        let sampleIdx = (mountSampleY * cardW + mountSampleX) * 3
        let sampleMountR = Double(decodedRGB[sampleIdx])
        let sampleMountG = Double(decodedRGB[sampleIdx + 1])
        let sampleMountB = Double(decodedRGB[sampleIdx + 2])
        func countMountBeigeInCorners(rgb: [UInt8], w: Int, h: Int, patch: Int = 32) -> (total: Int, tl: Int, tr: Int, bl: Int, br: Int) {
            func countPatch(sx: Int, sy: Int) -> Int {
                var count = 0
                for y in sy..<min(h, sy + patch) {
                    for x in sx..<min(w, sx + patch) {
                        let off = (y * w + x) * 3
                        let r = Double(rgb[off]), g = Double(rgb[off + 1]), b = Double(rgb[off + 2])
                        let dist = abs(r - sampleMountR) + abs(g - sampleMountG) + abs(b - sampleMountB)
                        // ベージュ台紙は高輝度かつ黄味 (R - B > 45) が強い
                        if dist < 60.0 && (r - b) > 45.0 && r > 195.0 {
                            count += 1
                        }
                    }
                }
                return count
            }
            let tl = countPatch(sx: 0, sy: 0)
            let tr = countPatch(sx: max(0, w - patch), sy: 0)
            let bl = countPatch(sx: 0, sy: max(0, h - patch))
            let br = countPatch(sx: max(0, w - patch), sy: max(0, h - patch))
            return (tl + tr + bl + br, tl, tr, bl, br)
        }

        if let ac = autoCrop, let ctx = autoCtx {
            let akW = ctx.unmaskedWidth
            let akH = ctx.unmaskedHeight
            let akBeigeL = countMountBeigeInCorners(rgb: ctx.unmaskedLeftRGB, w: akW, h: akH)
            let akBeigeR = countMountBeigeInCorners(rgb: ctx.unmaskedRightRGB, w: akW, h: akH)
            let acBeigeL = countMountBeigeInCorners(rgb: ac.leftRGB, w: ac.width, h: ac.height)
            let acBeigeR = countMountBeigeInCorners(rgb: ac.rightRGB, w: ac.width, h: ac.height)
            let autoArea = Double(ac.width * ac.height) / Double(max(1, akW * akH))
            print(String(
                format: "[RealCard52f26e36][Auto] outer=%dx%d -> cropInner=%dx%d (W=%.1f%%, H=%.1f%%, Area=%.1f%%) arch=(topRx=%.3f,topRy=%.3f,botRx=%.3f,botRy=%.3f) cornerBeige: outer=(L=%d,R=%d) -> cropInner=(L=%d[%d,%d,%d,%d],R=%d[%d,%d,%d,%d])",
                akW, akH, ac.width, ac.height,
                Double(ac.width) / Double(max(1, akW)) * 100.0,
                Double(ac.height) / Double(max(1, akH)) * 100.0,
                autoArea * 100.0,
                ctx.archParams.topRxRatio, ctx.archParams.topRyRatio,
                ctx.archParams.botRxRatio, ctx.archParams.botRyRatio,
                akBeigeL.total, akBeigeR.total,
                acBeigeL.total, acBeigeL.tl, acBeigeL.tr, acBeigeL.bl, acBeigeL.br,
                acBeigeR.total, acBeigeR.tl, acBeigeR.tr, acBeigeR.bl, acBeigeR.br
            ))
            XCTAssertFalse(ac.preservedArch)
            XCTAssertLessThan(ac.width, akW)
            XCTAssertLessThan(ac.height, akH)
            XCTAssertGreaterThan(autoArea, 0.70)
            XCTAssertGreaterThan(akBeigeL.total, 2000)
            XCTAssertGreaterThan(akBeigeR.total, 2000)
            // 自動抽出の .cropInner で四隅の元台紙ベージュが劇的に除去されていること（セピア写真自体の明るい点画素を除く < 0.5%）
            XCTAssertLessThanOrEqual(acBeigeL.total, 20, "自動抽出 .cropInner の左眼四隅に元台紙角が残ってはならない")
            XCTAssertLessThanOrEqual(acBeigeR.total, 20, "自動抽出 .cropInner の右眼四隅に元台紙角が残ってはならない")
        }

        // B. maskGuideOverride 経由でも、ガイドマスク交差 (alpha >= 245) に対して 100% 内接クロップされることを検証
        let oldUnmaskedBeigeL = countMountBeigeInCorners(
            rgb: keepRes.preservedBaseContext.unmaskedLeftRGB, w: kw, h: kh
        ).total
        let oldUnmaskedBeigeR = countMountBeigeInCorners(
            rgb: keepRes.preservedBaseContext.unmaskedRightRGB, w: kw, h: kh
        ).total
        let newCropInnerBeigeL = countMountBeigeInCorners(
            rgb: cropRes.cropResult.leftRGB, w: cw, h: ch
        ).total
        let newCropInnerBeigeR = countMountBeigeInCorners(
            rgb: cropRes.cropResult.rightRGB, w: cw, h: ch
        ).total
        print("[RealCard52f26e36][GuideOverride] cornerMountBeigePx(4x32x32=4096px): oldUnmasked=(L=\(oldUnmaskedBeigeL), R=\(oldUnmaskedBeigeR)) -> newCropInner=(L=\(newCropInnerBeigeL), R=\(newCropInnerBeigeR))")

        XCTAssertGreaterThan(oldUnmaskedBeigeL, 2000, "外接矩形の四隅には実際に大量の元台紙ベージュが存在する前提")
        XCTAssertGreaterThan(oldUnmaskedBeigeR, 2000)
        // maskGuideOverride の交差マスクに対する内接矩形内は 100% alpha >= 245 であること
        let guideRect = StereoCardSegmenter.largestInscribedAxisParallelRect(
            alphaL: keepRes.preservedBaseContext.unmaskedAlphaL,
            alphaR: keepRes.preservedBaseContext.unmaskedAlphaR,
            width: kw,
            height: kh
        )
        XCTAssertEqual(guideRect?.width, cw)
        XCTAssertEqual(guideRect?.height, ch)
        if let gr = guideRect {
            var lowAlphaPx = 0
            for y in gr.y0..<gr.y1 {
                let row = y * kw
                for x in gr.x0..<gr.x1 {
                    if keepRes.preservedBaseContext.unmaskedAlphaL[row + x] < 245
                        || keepRes.preservedBaseContext.unmaskedAlphaR[row + x] < 245 {
                        lowAlphaPx += 1
                    }
                }
            }
            XCTAssertEqual(lowAlphaPx, 0, "maskGuideOverride 経由の .cropInner 矩形内は全画素 alpha >= 245 であるべき")
        }
        XCTAssertLessThan(newCropInnerBeigeL, oldUnmaskedBeigeL)
        XCTAssertLessThan(newCropInnerBeigeR, oldUnmaskedBeigeR)
    }
}
