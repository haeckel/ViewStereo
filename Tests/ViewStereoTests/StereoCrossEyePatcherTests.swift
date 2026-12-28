import Foundation
import StereoStudioCore
import XCTest
@testable import ViewStereo

final class StereoCrossEyePatcherTests: XCTestCase {

    // MARK: - Helpers

    private func makeUniformFlow(
        width: Int,
        height: Int,
        dxLR: Float,
        dyLR: Float = 0,
        fbError: Float = 0.0
    ) -> StudioRAFTFlowResult {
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
            forwardY: [Float](repeating: dyLR, count: count),
            backwardX: [Float](repeating: -dxLR, count: count),
            backwardY: [Float](repeating: -dyLR, count: count),
            fbConsistencyError: [Float](repeating: fbError, count: count),
            usedMetalCorrelation: false,
            elapsedMs: 1.0
        )
    }

    private func makeSepiaBasePair(width: Int, height: Int, disparityX: Int = 4) -> (left: [UInt8], right: [UInt8]) {
        var left = [UInt8](repeating: 0, count: width * height * 3)
        var right = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                // 滑らかなセピアグラデーション背景
                let gx = Double(x) / Double(max(1, width - 1))
                let gy = Double(y) / Double(max(1, height - 1))
                let r = UInt8(min(255, max(0, Int((170.0 + 30.0 * gx + 10.0 * gy).rounded()))))
                let g = UInt8(min(255, max(0, Int((150.0 + 25.0 * gx + 10.0 * gy).rounded()))))
                let b = UInt8(min(255, max(0, Int((125.0 + 20.0 * gx + 8.0 * gy).rounded()))))
                let p = (y * width + x) * 3
                left[p] = r; left[p + 1] = g; left[p + 2] = b
            }
        }
        for y in 0..<height {
            for x in 0..<width {
                let lx = min(width - 1, max(0, x - disparityX))
                let lp = (y * width + lx) * 3
                let rp = (y * width + x) * 3
                right[rp] = left[lp]
                right[rp + 1] = left[lp + 1]
                right[rp + 2] = left[lp + 2]
            }
        }
        return (left, right)
    }

    private func meanDeltaE76(
        _ a: [UInt8],
        _ b: [UInt8],
        width: Int,
        xRange: Range<Int>,
        yRange: Range<Int>
    ) -> Double {
        var sum = 0.0
        var count = 0
        for y in yRange {
            for x in xRange {
                let p = (y * width + x) * 3
                let la = StereoRAFTColorMatcher.rgb8ToLab(a[p], a[p + 1], a[p + 2])
                let lb = StereoRAFTColorMatcher.rgb8ToLab(b[p], b[p + 1], b[p + 2])
                sum += StereoRAFTColorMatcher.deltaE76(la, lb)
                count += 1
            }
        }
        return count > 0 ? sum / Double(count) : 0.0
    }

    // MARK: - Tests

    func testBypassWhenDisabledIsBitExact() {
        let w = 96, h = 96
        let (l, r) = makeSepiaBasePair(width: w, height: h, disparityX: 4)
        let flow = makeUniformFlow(width: w, height: h, dxLR: 4.0)
        let opts = StereoCrossEyePatchOptions(isEnabled: false)

        let res = StereoCrossEyePatcher.patch(
            leftRGB: l, rightRGB: r, width: w, height: h,
            flow: flow, options: opts
        )
        XCTAssertTrue(res.wasBypassed)
        XCTAssertEqual(res.patchedLeftPixels, 0)
        XCTAssertEqual(res.patchedRightPixels, 0)
        XCTAssertEqual(res.leftRGB, l)
        XCTAssertEqual(res.rightRGB, r)
    }

    func testNoFalsePositiveOnHandColoredRedSubjectAndHighFreqTexture() {
        let w = 128, h = 128
        let disp = 4
        var (l, r) = makeSepiaBasePair(width: w, height: h, disparityX: disp)

        // 1. 両眼共通の手彩色赤ドレス（左: x=24..<48, 右: x=28..<52）
        for y in 30..<70 {
            for lx in 24..<48 {
                let lp = (y * w + lx) * 3
                l[lp] = 205; l[lp + 1] = 75; l[lp + 2] = 70
                let rx = lx + disp
                let rp = (y * w + rx) * 3
                r[rp] = 205; r[rp + 1] = 75; r[rp + 2] = 70
            }
        }

        // 2. 両眼共通の高周波チェッカーボード（左: x=70..<106, 右: x=74..<110）
        for y in 30..<70 {
            for lx in 70..<106 {
                let isBright = ((lx / 2) + (y / 2)) % 2 == 0
                let v: UInt8 = isBright ? 220 : 60
                let lp = (y * w + lx) * 3
                l[lp] = v; l[lp + 1] = v; l[lp + 2] = v
                let rx = lx + disp
                let rp = (y * w + rx) * 3
                r[rp] = v; r[rp + 1] = v; r[rp + 2] = v
            }
        }

        let flow = makeUniformFlow(width: w, height: h, dxLR: Float(disp))
        let opts = StereoCrossEyePatchOptions(isEnabled: true, targetEye: .auto)
        let res = StereoCrossEyePatcher.patch(
            leftRGB: l, rightRGB: r, width: w, height: h,
            flow: flow, options: opts
        )

        XCTAssertEqual(res.masks.leftPixelCount, 0, "Normal stereo pair must have 0 false-positive left pixels")
        XCTAssertEqual(res.masks.rightPixelCount, 0, "Normal stereo pair must have 0 false-positive right pixels")
        XCTAssertTrue(res.wasBypassed)
        XCTAssertEqual(res.leftRGB, l)
        XCTAssertEqual(res.rightRGB, r)
    }

    func testRedStampOnRightEyeImprovesDeltaE76() {
        let w = 128, h = 128
        let disp = 4
        let (cleanL, cleanR) = makeSepiaBasePair(width: w, height: h, disparityX: disp)
        var damagedR = cleanR

        // 右眼の右下付近に赤いスタンプを付与
        let stampX = 80..<104
        let stampY = 82..<102
        for y in stampY {
            for x in stampX {
                let p = (y * w + x) * 3
                damagedR[p] = 215
                damagedR[p + 1] = 45
                damagedR[p + 2] = 40
            }
        }

        let beforeDE = meanDeltaE76(damagedR, cleanR, width: w, xRange: stampX, yRange: stampY)
        XCTAssertGreaterThan(beforeDE, 30.0)

        let flow = makeUniformFlow(width: w, height: h, dxLR: Float(disp))
        let opts = StereoCrossEyePatchOptions(isEnabled: true, targetEye: .leftToRight)
        let res = StereoCrossEyePatcher.patch(
            leftRGB: cleanL, rightRGB: damagedR, width: w, height: h,
            flow: flow, options: opts
        )

        XCTAssertFalse(res.wasBypassed)
        XCTAssertGreaterThan(res.patchedRightPixels, 100)
        XCTAssertEqual(res.patchedLeftPixels, 0)

        let afterDE = meanDeltaE76(res.rightRGB, cleanR, width: w, xRange: stampX, yRange: stampY)
        XCTAssertLessThan(afterDE, 8.0, "Patched red stamp region should closely match clean ground truth")
    }

    func testUnilateralPointDefectImprovesDeltaE76() {
        let w = 128, h = 128
        let disp = 4
        let (cleanL, cleanR) = makeSepiaBasePair(width: w, height: h, disparityX: disp)
        var damagedL = cleanL

        // 左眼のみに黒カビ点欠損を付与
        let defectX = 48..<58
        let defectY = 52..<62
        for y in defectY {
            for x in defectX {
                let p = (y * w + x) * 3
                damagedL[p] = 15
                damagedL[p + 1] = 12
                damagedL[p + 2] = 10
            }
        }

        let beforeDE = meanDeltaE76(damagedL, cleanL, width: w, xRange: defectX, yRange: defectY)
        XCTAssertGreaterThan(beforeDE, 40.0)

        let flow = makeUniformFlow(width: w, height: h, dxLR: Float(disp))
        let opts = StereoCrossEyePatchOptions(isEnabled: true, targetEye: .rightToLeft)
        let res = StereoCrossEyePatcher.patch(
            leftRGB: damagedL, rightRGB: cleanR, width: w, height: h,
            flow: flow, options: opts
        )

        XCTAssertFalse(res.wasBypassed)
        XCTAssertGreaterThan(res.patchedLeftPixels, 40)
        let afterDE = meanDeltaE76(res.leftRGB, cleanL, width: w, xRange: defectX, yRange: defectY)
        XCTAssertLessThan(afterDE, 8.0, "Patched unilateral black mold defect should closely match clean ground truth")
    }

    func testBilateralSimultaneousDefectIsSafelySkipped() {
        let w = 128, h = 128
        let disp = 4
        let (l, r) = makeSepiaBasePair(width: w, height: h, disparityX: disp)
        let flow = makeUniformFlow(width: w, height: h, dxLR: Float(disp))

        // 手動 Include で左右の対応位置（x_L=50, x_R=54）を同時に破損指定
        let strokeL = StereoCrossEyeStroke(
            side: .left, mode: .include, radiusNorm: 0.05,
            points: [StereoCrossEyeStrokePoint(x: 50.0 / 127.0, y: 64.0 / 127.0)]
        )
        let strokeR = StereoCrossEyeStroke(
            side: .right, mode: .include, radiusNorm: 0.05,
            points: [StereoCrossEyeStrokePoint(x: 54.0 / 127.0, y: 64.0 / 127.0)]
        )
        let opts = StereoCrossEyePatchOptions(
            isEnabled: true,
            targetEye: .auto,
            detectRedWatermark: false,
            detectDefects: false,
            manualStrokes: [strokeL, strokeR]
        )
        let masks = StereoCrossEyePatcher.buildMasks(
            leftRGB: l, rightRGB: r, width: w, height: h,
            flow: flow, options: opts
        )
        XCTAssertGreaterThan(masks.occludedSkippedCount, 0, "Bilateral overlapping defect pixels must be skipped")
        XCTAssertEqual(masks.leftPixelCount, 0)
        XCTAssertEqual(masks.rightPixelCount, 0)
    }

    func testManualStrokePriorityExcludeOverIncludeAndAuto() {
        let w = 128, h = 128
        let disp = 4
        let (l, cleanR) = makeSepiaBasePair(width: w, height: h, disparityX: disp)
        var damagedR = cleanR
        for y in 60..<76 {
            for x in 60..<76 {
                let p = (y * w + x) * 3
                damagedR[p] = 220; damagedR[p + 1] = 40; damagedR[p + 2] = 40
            }
        }
        let flow = makeUniformFlow(width: w, height: h, dxLR: Float(disp))
        let excludeStroke = StereoCrossEyeStroke(
            side: .right, mode: .exclude, radiusNorm: 0.12,
            points: [StereoCrossEyeStrokePoint(x: 68.0 / 127.0, y: 68.0 / 127.0)]
        )
        let opts = StereoCrossEyePatchOptions(
            isEnabled: true,
            targetEye: .leftToRight,
            manualStrokes: [excludeStroke]
        )
        let masks = StereoCrossEyePatcher.buildMasks(
            leftRGB: l, rightRGB: damagedR, width: w, height: h,
            flow: flow, options: opts
        )
        XCTAssertEqual(masks.rightPixelCount, 0, "Manual Exclude must override Auto red watermark detection")
    }

    func testLegacyFolderItemSettingsAndSidecarV2BackwardCompatibility() throws {
        // Cross-Eye フィールドを一切含まない旧 JSON（FolderItemSettings）のデコード互換性
        let legacyJSON = """
        {
          "updatedAt": 0,
          "stereoCardModeRaw": "Stereoview Card",
          "useCoreMLCardSegmentation": true,
          "frameStyleRaw": "None",
          "autoAlignOnLoad": true,
          "autoColorModeRaw": "Match to Left",
          "keepOriginalAspectRatio": true,
          "usePersonMotionMask": false,
          "useAttentionSaliency": false,
          "removeUnilateralNoise": false,
          "isSwapped": false,
          "windowShiftX": 0.0,
          "cardMountPresetRaw": "Classic",
          "cardSizeSpecRaw": "Standard",
          "cardPrintCutStyleRaw": "Arch",
          "cardCenterGapStyleRaw": "Standard",
          "cardTextModeRaw": "None",
          "cardBottomCaption": "",
          "cardTopCenterText": "",
          "cardLeftMarginText": "",
          "cardRightMarginText": "",
          "cardUseFilenameAsCaption": false,
          "isRestorationEnabled": true,
          "restorationPrintToneRaw": "Original",
          "restorationAutoLevel": 0.0,
          "restorationLocalContrast": 0.0,
          "restorationDeblurStrength": 0.0,
          "restorationTextureProtection": 60.0,
          "restorationColorizationModeRaw": "Off",
          "restorationColorStrength": 70.0,
          "restorationPaperWarmth": 30.0,
          "virtualDepthBasePercent": 3.0,
          "depthGamma": 1.0,
          "exportLayoutRaw": "Side-by-Side",
          "exportImageFormatRaw": "JPEG"
        }
        """
        let decoded = try JSONDecoder().decode(FolderItemSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decoded.crossEyePatchEnabled)
        XCTAssertNil(decoded.crossEyePatchTargetEyeRaw)
        XCTAssertNil(decoded.crossEyePatchStrokes)
        XCTAssertFalse(decoded.resolvedCrossEyePatchOptions.isEnabled)
        XCTAssertEqual(decoded.resolvedCrossEyePatchOptions.targetEye, .auto)

        // StereoPreviewCache 署名: OFF 時は既存署名と完全一致、ON 時は変化
        let sigBase = StereoPreviewCache.makeRecipeSignature(
            cardModeRaw: "Stereoview Card", useCoreML: true, colorModeRaw: "Off",
            keepAR: true, useMask: false, useSaliency: false, removeNoise: false,
            reconstructionKey: "trueStereo", maskGuideOverride: nil
        )
        let sigOff = StereoPreviewCache.makeRecipeSignature(
            cardModeRaw: "Stereoview Card", useCoreML: true, colorModeRaw: "Off",
            keepAR: true, useMask: false, useSaliency: false, removeNoise: false,
            reconstructionKey: "trueStereo", maskGuideOverride: nil,
            crossEyeOptions: StereoCrossEyePatchOptions(isEnabled: false)
        )
        let sigOn = StereoPreviewCache.makeRecipeSignature(
            cardModeRaw: "Stereoview Card", useCoreML: true, colorModeRaw: "Off",
            keepAR: true, useMask: false, useSaliency: false, removeNoise: false,
            reconstructionKey: "trueStereo", maskGuideOverride: nil,
            crossEyeOptions: StereoCrossEyePatchOptions(isEnabled: true, targetEye: .leftToRight)
        )
        XCTAssertEqual(sigBase, sigOff)
        XCTAssertNotEqual(sigBase, sigOn)
    }

    func testManualIncludeRepairsLowContrastCircularStain() {
        let w = 128, h = 128
        let disp = 4
        let (cleanL, cleanR) = makeSepiaBasePair(width: w, height: h, disparityX: disp)
        var stainedR = cleanR

        // 3484daa5 の右上空相当: 低コントラストなセピア円形シミ（ΔL ≒ 14 程度）
        let cx = 92, cy = 36, rPx = 10
        for y in (cy - rPx)...(cy + rPx) {
            for x in (cx - rPx)...(cx + rPx) {
                let dx = x - cx, dy = y - cy
                guard dx * dx + dy * dy <= rPx * rPx else { continue }
                let p = (y * w + x) * 3
                stainedR[p] = UInt8(max(0, Int(stainedR[p]) - 18))
                stainedR[p + 1] = UInt8(max(0, Int(stainedR[p + 1]) - 22))
                stainedR[p + 2] = UInt8(max(0, Int(stainedR[p + 2]) - 20))
            }
        }

        let flow = makeUniformFlow(width: w, height: h, dxLR: Float(disp))
        let stainX = (cx - 6)..<(cx + 6)
        let stainY = (cy - 6)..<(cy + 6)
        let beforeDE = meanDeltaE76(stainedR, cleanR, width: w, xRange: stainX, yRange: stainY)
        XCTAssertGreaterThan(beforeDE, 6.0)

        // 自動検出のみでは低コントラストのため 0 px（正常な空への誤爆防止）
        let autoOnly = StereoCrossEyePatcher.buildMasks(
            leftRGB: cleanL, rightRGB: stainedR, width: w, height: h,
            flow: flow, options: StereoCrossEyePatchOptions(isEnabled: true, targetEye: .auto)
        )
        XCTAssertEqual(autoOnly.rightPixelCount, 0)

        // 手動 Include ストロークで円形シミを指定すると綺麗に補完される
        let stroke = StereoCrossEyeStroke(
            side: .right,
            mode: .include,
            radiusNorm: Double(rPx + 2) / Double(min(w, h)),
            points: [StereoCrossEyeStrokePoint(x: Double(cx) / Double(w - 1), y: Double(cy) / Double(h - 1))]
        )
        let res = StereoCrossEyePatcher.patch(
            leftRGB: cleanL, rightRGB: stainedR, width: w, height: h,
            flow: flow,
            options: StereoCrossEyePatchOptions(isEnabled: true, targetEye: .auto, manualStrokes: [stroke])
        )
        XCTAssertFalse(res.wasBypassed)
        XCTAssertGreaterThan(res.patchedRightPixels, 100)
        let afterDE = meanDeltaE76(res.rightRGB, cleanR, width: w, xRange: stainX, yRange: stainY)
        XCTAssertLessThan(afterDE, 3.0, "Manual Include stroke must cleanly restore low-contrast stain")
    }

    func testPreviewCacheSignatureChangesOnStrokeAddUndoAndReset() {
        let s1 = StereoCrossEyeStroke(
            side: .right, mode: .include, radiusNorm: 0.04,
            points: [StereoCrossEyeStrokePoint(x: 0.7, y: 0.3)]
        )
        let s2 = StereoCrossEyeStroke(
            side: .left, mode: .exclude, radiusNorm: 0.03,
            points: [StereoCrossEyeStrokePoint(x: 0.2, y: 0.4), StereoCrossEyeStrokePoint(x: 0.25, y: 0.45)]
        )

        func sig(_ opts: StereoCrossEyePatchOptions) -> String {
            StereoPreviewCache.makeRecipeSignature(
                cardModeRaw: "Stereoview Card", useCoreML: true, colorModeRaw: "Symmetric",
                keepAR: true, useMask: false, useSaliency: false, removeNoise: false,
                reconstructionKey: "trueStereo", maskGuideOverride: nil,
                crossEyeOptions: opts
            )
        }

        let sigEmpty = sig(StereoCrossEyePatchOptions(isEnabled: true, targetEye: .auto, manualStrokes: []))
        let sigOne = sig(StereoCrossEyePatchOptions(isEnabled: true, targetEye: .auto, manualStrokes: [s1]))
        let sigTwo = sig(StereoCrossEyePatchOptions(isEnabled: true, targetEye: .auto, manualStrokes: [s1, s2]))
        let sigUndo = sig(StereoCrossEyePatchOptions(isEnabled: true, targetEye: .auto, manualStrokes: [s1]))
        let sigReset = sig(StereoCrossEyePatchOptions(isEnabled: false, targetEye: .auto, manualStrokes: []))

        XCTAssertNotEqual(sigEmpty, sigOne)
        XCTAssertNotEqual(sigOne, sigTwo)
        XCTAssertEqual(sigOne, sigUndo)
        XCTAssertNotEqual(sigEmpty, sigReset)
    }

    func testSidecarV2RoundTripPreservesCrossEyeStrokes() throws {
        let stroke = StereoCrossEyeStroke(
            side: .right,
            mode: .include,
            radiusNorm: 0.045,
            points: [
                StereoCrossEyeStrokePoint(x: 0.72, y: 0.28),
                StereoCrossEyeStrokePoint(x: 0.75, y: 0.31)
            ]
        )
        var settings = try JSONDecoder().decode(
            FolderItemSettings.self,
            from: Data("""
            {
              "updatedAt": 0,
              "stereoCardModeRaw": "Stereoview Card",
              "useCoreMLCardSegmentation": true,
              "frameStyleRaw": "None",
              "autoAlignOnLoad": true,
              "autoColorModeRaw": "Symmetric",
              "keepOriginalAspectRatio": true,
              "usePersonMotionMask": false,
              "useAttentionSaliency": false,
              "removeUnilateralNoise": false,
              "isSwapped": false,
              "windowShiftX": 0.0,
              "cardMountPresetRaw": "Classic",
              "cardSizeSpecRaw": "Standard",
              "cardPrintCutStyleRaw": "Arch",
              "cardCenterGapStyleRaw": "Standard",
              "cardTextModeRaw": "None",
              "cardBottomCaption": "",
              "cardTopCenterText": "",
              "cardLeftMarginText": "",
              "cardRightMarginText": "",
              "cardUseFilenameAsCaption": false,
              "isRestorationEnabled": true,
              "restorationPrintToneRaw": "Original",
              "restorationAutoLevel": 0.0,
              "restorationLocalContrast": 0.0,
              "restorationDeblurStrength": 0.0,
              "restorationTextureProtection": 60.0,
              "restorationColorizationModeRaw": "Off",
              "restorationColorStrength": 70.0,
              "restorationPaperWarmth": 30.0,
              "virtualDepthBasePercent": 3.0,
              "depthGamma": 1.0,
              "exportLayoutRaw": "Side-by-Side",
              "exportImageFormatRaw": "JPEG"
            }
            """.utf8)
        )
        settings.crossEyePatchEnabled = true
        settings.crossEyePatchTargetEyeRaw = StereoCrossEyeTargetEye.leftToRight.rawValue
        settings.crossEyePatchStrokes = [stroke]

        let doc = ViewStereoSidecarDocumentV2(
            appVersion: "1.3.0",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            sourceFilename: "3484daa5.jpg",
            settings: settings
        )
        let data = try StereoSidecarCodec.makeEncoder().encode(doc)
        let decoded = try StereoSidecarCodec.makeDecoder().decode(DecodedStereoSidecar.self, from: data)
        let restored = decoded.merged(into: nil)

        XCTAssertEqual(restored.crossEyePatchEnabled, true)
        XCTAssertEqual(restored.crossEyePatchTargetEyeRaw, StereoCrossEyeTargetEye.leftToRight.rawValue)
        XCTAssertEqual(restored.crossEyePatchStrokes, [stroke])
        XCTAssertTrue(restored.resolvedCrossEyePatchOptions.isEnabled)
        XCTAssertEqual(restored.resolvedCrossEyePatchOptions.targetEye, .leftToRight)
        XCTAssertEqual(restored.resolvedCrossEyePatchOptions.manualStrokes, [stroke])
    }

    func testManualIncludeFallsBackToGlobalMedianFlowOnHighFBErrorRegion() {
        let w = 128, h = 128
        let disp = 4
        let (cleanL, cleanR) = makeSepiaBasePair(width: w, height: h, disparityX: disp)
        var stainedR = cleanR
        let cx = 96, cy = 24, rPx = 8
        for y in (cy - rPx)...(cy + rPx) {
            for x in (cx - rPx)...(cx + rPx) {
                let dx = x - cx, dy = y - cy
                guard dx * dx + dy * dy <= rPx * rPx else { continue }
                let p = (y * w + x) * 3
                stainedR[p] = 110; stainedR[p + 1] = 95; stainedR[p + 2] = 80
            }
        }
        // 低テクスチャ空等で FB 誤差が高いフロー（fbError = 20.0）を模擬
        let noisyFlow = makeUniformFlow(width: w, height: h, dxLR: Float(disp), fbError: 20.0)
        let stroke = StereoCrossEyeStroke(
            side: .right,
            mode: .include,
            radiusNorm: Double(rPx + 2) / Double(min(w, h)),
            points: [StereoCrossEyeStrokePoint(x: Double(cx) / Double(w - 1), y: Double(cy) / Double(h - 1))]
        )
        let res = StereoCrossEyePatcher.patch(
            leftRGB: cleanL, rightRGB: stainedR, width: w, height: h,
            flow: noisyFlow,
            options: StereoCrossEyePatchOptions(isEnabled: true, targetEye: .auto, manualStrokes: [stroke])
        )
        XCTAssertFalse(res.wasBypassed, "Manual Include must not be discarded by strict FB error gate")
        XCTAssertGreaterThan(res.patchedRightPixels, 100)
        let afterDE = meanDeltaE76(res.rightRGB, cleanR, width: w, xRange: (cx - 5)..<(cx + 5), yRange: (cy - 5)..<(cy + 5))
        XCTAssertLessThan(afterDE, 3.0)
    }

    func testPreviewAndFullResExportConsistencyWithoutColorCast() {
        // プレビュー解像度 (128x128) とフル解像度 (256x256) で同一正規化ストロークを適用し、
        // 赤／マゼンタ色かぶりなく一致した修復結果が得られることを検証
        let stroke = StereoCrossEyeStroke(
            side: .right,
            mode: .include,
            radiusNorm: 0.08,
            points: [StereoCrossEyeStrokePoint(x: 0.72, y: 0.28)]
        )
        let opts = StereoCrossEyePatchOptions(isEnabled: true, targetEye: .auto, manualStrokes: [stroke])

        func runAt(size: Int, disp: Int) -> (meanDE: Double, maxA: Double, patched: Int) {
            let (cleanL, cleanR) = makeSepiaBasePair(width: size, height: size, disparityX: disp)
            var stainedR = cleanR
            let cx = Int(0.72 * Double(size - 1))
            let cy = Int(0.28 * Double(size - 1))
            let rPx = max(4, Int(0.06 * Double(size)))
            for y in max(0, cy - rPx)...min(size - 1, cy + rPx) {
                for x in max(0, cx - rPx)...min(size - 1, cx + rPx) {
                    if (x - cx) * (x - cx) + (y - cy) * (y - cy) <= rPx * rPx {
                        let p = (y * size + x) * 3
                        stainedR[p] = 100; stainedR[p + 1] = 85; stainedR[p + 2] = 75
                    }
                }
            }
            let flow = makeUniformFlow(width: size, height: size, dxLR: Float(disp))
            let res = StereoCrossEyePatcher.patch(
                leftRGB: cleanL, rightRGB: stainedR, width: size, height: size,
                flow: flow, options: opts
            )
            let xr = max(0, cx - rPx / 2)..<min(size, cx + rPx / 2)
            let yr = max(0, cy - rPx / 2)..<min(size, cy + rPx / 2)
            let de = meanDeltaE76(res.rightRGB, cleanR, width: size, xRange: xr, yRange: yr)
            var maxA = -999.0
            for y in yr {
                for x in xr {
                    let p = (y * size + x) * 3
                    let a = StereoRAFTColorMatcher.rgb8ToLab(res.rightRGB[p], res.rightRGB[p + 1], res.rightRGB[p + 2]).a
                    if a > maxA { maxA = a }
                }
            }
            return (de, maxA, res.patchedRightPixels)
        }

        let prev = runAt(size: 128, disp: 4)
        let full = runAt(size: 256, disp: 8)
        XCTAssertGreaterThan(prev.patched, 100)
        XCTAssertGreaterThan(full.patched, 400)
        XCTAssertLessThan(prev.meanDE, 3.0)
        XCTAssertLessThan(full.meanDE, 3.0)
        XCTAssertLessThan(prev.maxA, 12.0, "Preview must not have red/magenta color cast")
        XCTAssertLessThan(full.maxA, 12.0, "Full-res export must not have red/magenta color cast")
        XCTAssertLessThan(abs(prev.meanDE - full.meanDE), 1.5, "Preview and full-res export must match closely")
    }
}
