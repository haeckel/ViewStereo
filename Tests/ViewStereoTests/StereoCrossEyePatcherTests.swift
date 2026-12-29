import Foundation
import StereoCore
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

    // MARK: - Export Path Invariant & Propagation Regression Tests

    private func splitSBSRGB(_ sbs: [UInt8], halfWidth w: Int, height h: Int) -> (left: [UInt8], right: [UInt8]) {
        let totalW = w * 2
        var left = [UInt8](repeating: 0, count: w * h * 3)
        var right = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            let srcLRow = y * totalW * 3
            let srcRRow = (y * totalW + w) * 3
            let dstRow = y * w * 3
            left.replaceSubrange(dstRow..<(dstRow + w * 3), with: sbs[srcLRow..<(srcLRow + w * 3)])
            right.replaceSubrange(dstRow..<(dstRow + w * 3), with: sbs[srcRRow..<(srcRRow + w * 3)])
        }
        return (left, right)
    }

    func testExportPathsConsistencyWhenSwappedWithManualBrush() async throws {
        // 物理 L/R 空間で Cross-Eye Patching（手動ブラシ + 一方向指定）を実行し、
        // isSwapped == true の左右入れ替えは最終出力直前の 1 箇所のみで行う不変条件を
        // SingleFile (SBS) / Separate L/R / Batch (SBS & Separate L/R) / Delivery (Separate L/R) の全経路で検証
        let w = 96, h = 96
        let disp = 4
        let (cleanL, cleanR) = makeSepiaBasePair(width: w, height: h, disparityX: disp)
        var damagedR = cleanR

        // 物理右眼のみに濃いシミを配置（物理左眼は無傷）
        let cx = 64, cy = 44, rPx = 7
        for y in (cy - rPx)...(cy + rPx) {
            for x in (cx - rPx)...(cx + rPx) {
                let dx = x - cx, dy = y - cy
                guard dx * dx + dy * dy <= rPx * rPx else { continue }
                let p = (y * w + x) * 3
                damagedR[p] = 28; damagedR[p + 1] = 22; damagedR[p + 2] = 18
            }
        }
        let checkX = (cx - 4)..<(cx + 4)
        let checkY = (cy - 4)..<(cy + 4)
        let beforeDE = meanDeltaE76(damagedR, cleanR, width: w, xRange: checkX, yRange: checkY)
        XCTAssertGreaterThan(beforeDE, 35.0)

        let flow = makeUniformFlow(width: w, height: h, dxLR: Float(disp))
        // 物理右眼のみを対象とする手動 Include ブラシ + 一方向指定（自動検出は OFF）
        let strokeR = StereoCrossEyeStroke(
            side: .right,
            mode: .include,
            radiusNorm: Double(rPx + 2) / Double(min(w, h)),
            points: [StereoCrossEyeStrokePoint(x: Double(cx) / Double(w - 1), y: Double(cy) / Double(h - 1))]
        )
        let crossEyeOpts = StereoCrossEyePatchOptions(
            isEnabled: true,
            targetEye: .leftToRight,
            detectRedWatermark: false,
            detectDefects: false,
            manualStrokes: [strokeR]
        )

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrossEyeExportInvariant_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 1. SingleFile (SBS PNG, isSwapped = true)
        let sbsURL = tmpDir.appendingPathComponent("single_sbs.png")
        XCTAssertTrue(StereoExportCoordinator.renderAndSaveSingleFile(
            left: cleanL,
            right: damagedR,
            width: w,
            height: h,
            style: .off,
            layout: .sbs,
            imageFormat: .png,
            isSwapped: true,
            crossEyeOptions: crossEyeOpts,
            raftFlow: flow,
            raftShiftDeltaX: 0.0,
            to: sbsURL
        ))
        let loadedSBS = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: sbsURL))
        XCTAssertEqual(loadedSBS.1, w * 2)
        XCTAssertEqual(loadedSBS.2, h)
        let (sbsOutL, sbsOutR) = splitSBSRGB(loadedSBS.0, halfWidth: w, height: h)

        // isSwapped == true なので、最終出力の左画像（sbsOutL）に修復済み物理右眼が入り、
        // 最終出力の右画像（sbsOutR）に無傷の物理左眼が入る
        let sbsRepairedDE = meanDeltaE76(sbsOutL, cleanR, width: w, xRange: checkX, yRange: checkY)
        XCTAssertLessThan(sbsRepairedDE, 3.0, "Swapped SingleFile left half must contain repaired physical right eye")
        XCTAssertEqual(sbsOutR, cleanL, "Swapped SingleFile right half must match unmodified physical left eye")

        // 2. Separate L/R (PNG, isSwapped = true)
        let sepLURL = tmpDir.appendingPathComponent("sep_L.png")
        let sepRURL = tmpDir.appendingPathComponent("sep_R.png")
        XCTAssertTrue(StereoExportCoordinator.renderAndSaveSeparateLR(
            left: cleanL,
            right: damagedR,
            width: w,
            height: h,
            style: .off,
            imageFormat: .png,
            isSwapped: true,
            crossEyeOptions: crossEyeOpts,
            raftFlow: flow,
            raftShiftDeltaX: 0.0,
            outL: sepLURL,
            outR: sepRURL
        ))
        let loadedSepL = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: sepLURL))
        let loadedSepR = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: sepRURL))
        XCTAssertEqual(loadedSepL.0, sbsOutL, "Separate L output must pixel-match swapped SingleFile left output")
        XCTAssertEqual(loadedSepR.0, sbsOutR, "Separate R output must pixel-match swapped SingleFile right output")

        // 3. Batch (saveBatchRGBPair: SBS PNG & Separate L/R PNG, isSwapped = true)
        let dummyItem = StereoBatchItem(
            baseName: "batch_card",
            displayLabel: "batch_card",
            leftURL: sbsURL,
            rightURL: nil
        )
        XCTAssertTrue(StereoExportCoordinator.saveBatchRGBPair(
            left: cleanL,
            right: damagedR,
            width: w,
            height: h,
            baseName: "batch_card",
            item: dummyItem,
            srcWidth: w,
            srcHeight: h,
            outDir: tmpDir,
            layout: .sbs,
            imageFormat: .png,
            isSwapped: true,
            frameStyle: .off,
            crossEyeOptions: crossEyeOpts,
            saveReport: false,
            raftFlowOverride: flow
        ))
        let batchSBSURL = tmpDir.appendingPathComponent("batch_card_SBS.png")
        let loadedBatchSBS = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: batchSBSURL))
        let (batchSBSOutL, batchSBSOutR) = splitSBSRGB(loadedBatchSBS.0, halfWidth: w, height: h)
        XCTAssertEqual(batchSBSOutL, sbsOutL, "Batch SBS left output must pixel-match SingleFile left output")
        XCTAssertEqual(batchSBSOutR, sbsOutR, "Batch SBS right output must pixel-match SingleFile right output")

        XCTAssertTrue(StereoExportCoordinator.saveBatchRGBPair(
            left: cleanL,
            right: damagedR,
            width: w,
            height: h,
            baseName: "batch_sep",
            item: dummyItem,
            srcWidth: w,
            srcHeight: h,
            outDir: tmpDir,
            layout: .separateLR,
            imageFormat: .png,
            isSwapped: true,
            frameStyle: .off,
            crossEyeOptions: crossEyeOpts,
            saveReport: false,
            raftFlowOverride: flow
        ))
        let batchSepL = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: tmpDir.appendingPathComponent("batch_sep_L.png")))
        let batchSepR = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: tmpDir.appendingPathComponent("batch_sep_R.png")))
        XCTAssertEqual(batchSepL.0, sbsOutL, "Batch Separate L output must pixel-match SingleFile left output")
        XCTAssertEqual(batchSepR.0, sbsOutR, "Batch Separate R output must pixel-match SingleFile right output")

        // 4. Spatial Delivery (exportSingleDeliveryItems: Separate L/R PNG, isSwapped = true)
        let deliveryItems = try await StereoExportCoordinator.exportSingleDeliveryItems(
            left: cleanL,
            right: damagedR,
            width: w,
            height: h,
            baseName: "delivery_sep",
            style: .off,
            layout: .separateLR,
            imageFormat: .png,
            isSwapped: true,
            cardConfig: StereoCardMountConfig(),
            mountContext: nil,
            cardAlphaMask: nil,
            restorationOptions: VintageRestorationOptions(),
            detailOptions: StereoDetailRestorationOptions(deblurStrength: 0.0, textureProtection: 0.60),
            colorOptions: StereoColorizationOptions(),
            removeRedStamp: false,
            crossEyeOptions: crossEyeOpts,
            raftFlow: flow,
            raftShiftDeltaX: 0.0
        )
        defer {
            for item in deliveryItems {
                try? FileManager.default.removeItem(at: item.url)
            }
        }
        XCTAssertEqual(deliveryItems.count, 2)
        let delL = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: deliveryItems[0].url))
        let delR = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: deliveryItems[1].url))
        XCTAssertEqual(delL.0, sbsOutL, "Delivery Separate L output must pixel-match SingleFile left output")
        XCTAssertEqual(delR.0, sbsOutR, "Delivery Separate R output must pixel-match SingleFile right output")
    }

    func testExportPathsConsumePrecomputedFlowAndCardMaskWithoutFallback() throws {
        // 1. 事前計算済み raftFlow（実画像の幾何視差=0 と意図的に異なる dxLR=+8）が
        //    Separate L/R と Batch 経路で確実に消費されること（nil 落ち・再推論されないこと）
        // 2. 事前計算済み cardAlphaMask（枠外 alpha=0）が Cross-Eye Patching ゲートへ確実に伝播すること
        let w = 96, h = 96
        let baseR: UInt8 = 140, baseG: UInt8 = 125, baseB: UInt8 = 105
        var leftRGB = [UInt8](repeating: 0, count: w * h * 3)
        var rightRGB = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            let p = i * 3
            leftRGB[p] = baseR; leftRGB[p + 1] = baseG; leftRGB[p + 2] = baseB
            rightRGB[p] = baseR; rightRGB[p + 1] = baseG; rightRGB[p + 2] = baseB
        }

        // 左眼 x=36..<52, y=40..<56 に明るいセピアパッチを配置
        let patchR: UInt8 = 222, patchG: UInt8 = 202, patchB: UInt8 = 178
        for y in 40..<56 {
            for x in 36..<52 {
                let p = (y * w + x) * 3
                leftRGB[p] = patchR; leftRGB[p + 1] = patchG; leftRGB[p + 2] = patchB
            }
        }
        // 右眼の +8px 先（x=44..<60, y=40..<56）に暗いシミを配置（枠内）
        for y in 44..<52 {
            for x in 48..<56 {
                let p = (y * w + x) * 3
                rightRGB[p] = 25; rightRGB[p + 1] = 20; rightRGB[p + 2] = 15
            }
        }
        // 右眼の左上コーナー枠外（y=4..<12, x=4..<12）にもシミを配置（cardAlphaMask=0 で保護されるべき領域）
        for y in 4..<12 {
            for x in 4..<12 {
                let p = (y * w + x) * 3
                rightRGB[p] = 30; rightRGB[p + 1] = 24; rightRGB[p + 2] = 20
            }
        }

        // ステレオカード上部アーチ相当（左右上隅 24x16 を alpha=0、中央上部は 255 維持で全体サイズ不変）
        var cardMask = [UInt8](repeating: 255, count: w * h)
        for y in 0..<16 {
            for x in 0..<24 {
                cardMask[y * w + x] = 0
                cardMask[y * w + (w - 1 - x)] = 0
            }
        }

        let precomputedFlow = makeUniformFlow(width: w, height: h, dxLR: 8.0)
        let strokeInside = StereoCrossEyeStroke(
            side: .right,
            mode: .include,
            radiusNorm: 0.08,
            points: [StereoCrossEyeStrokePoint(x: 52.0 / Double(w - 1), y: 48.0 / Double(h - 1))]
        )
        let strokeOutside = StereoCrossEyeStroke(
            side: .right,
            mode: .include,
            radiusNorm: 0.06,
            points: [StereoCrossEyeStrokePoint(x: 8.0 / Double(w - 1), y: 8.0 / Double(h - 1))]
        )
        let opts = StereoCrossEyePatchOptions(
            isEnabled: true,
            targetEye: .leftToRight,
            detectRedWatermark: false,
            detectDefects: false,
            manualStrokes: [strokeInside, strokeOutside]
        )

        // (A) 共通ヘルパー直接検証：枠外は cardAlphaMask で除外され元画素保持、枠内は事前 flow (dx=8) の明パッチが転写される
        let prepared = StereoExportCoordinator.preparePhysicalStereoBuffersForExport(
            left: leftRGB,
            right: rightRGB,
            width: w,
            height: h,
            isSwapped: false,
            isNegativeInverted: false,
            restorationOptions: VintageRestorationOptions(),
            detailOptions: StereoDetailRestorationOptions(deblurStrength: 0.0, textureProtection: 0.60),
            colorOptions: StereoColorizationOptions(),
            removeRedStamp: false,
            crossEyeOptions: opts,
            cardAlphaMask: cardMask,
            raftFlow: precomputedFlow,
            raftShiftDeltaX: 0.0
        )
        let outsideP = (8 * w + 8) * 3
        XCTAssertEqual(prepared.right[outsideP], 30, "Pixels outside cardAlphaMask must be excluded from Cross-Eye patching")
        let insideP = (48 * w + 52) * 3
        XCTAssertGreaterThan(
            prepared.right[insideP], 190,
            "Inside defect must receive bright left-eye patch via precomputed dx=+8 flow (got R=\(prepared.right[insideP]))"
        )

        // (B) Separate L/R & Batch 書き出し経路での事前 flow + cardAlphaMask 消費一致検証
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrossEyePrecomputedFlow_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let sepLURL = tmpDir.appendingPathComponent("pre_sep_L.png")
        let sepRURL = tmpDir.appendingPathComponent("pre_sep_R.png")
        XCTAssertTrue(StereoExportCoordinator.renderAndSaveSeparateLR(
            left: leftRGB,
            right: rightRGB,
            width: w,
            height: h,
            style: .off,
            imageFormat: .png,
            isSwapped: false,
            cardAlphaMask: cardMask,
            crossEyeOptions: opts,
            raftFlow: precomputedFlow,
            raftShiftDeltaX: 0.0,
            outL: sepLURL,
            outR: sepRURL
        ))
        let sepR = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: sepRURL))
        XCTAssertEqual(sepR.1, w)
        XCTAssertEqual(sepR.2, h)
        XCTAssertEqual(sepR.0[outsideP], 0, "Corner outside cardAlphaMask must be masked to black in Separate L/R")
        XCTAssertGreaterThan(sepR.0[insideP], 190, "Separate L/R must consume precomputed dx=+8 flow")

        let dummyItem = StereoBatchItem(
            baseName: "pre_batch",
            displayLabel: "pre_batch",
            leftURL: sepLURL,
            rightURL: nil
        )
        XCTAssertTrue(StereoExportCoordinator.saveBatchRGBPair(
            left: leftRGB,
            right: rightRGB,
            width: w,
            height: h,
            baseName: "pre_batch",
            item: dummyItem,
            srcWidth: w,
            srcHeight: h,
            outDir: tmpDir,
            layout: .sbs,
            imageFormat: .png,
            isSwapped: false,
            frameStyle: .off,
            crossEyeOptions: opts,
            saveReport: false,
            raftFlowOverride: precomputedFlow,
            cardAlphaMaskOverride: cardMask
        ))
        let batchSBS = try XCTUnwrap(StereoImageIO.loadNormalizedRGB(url: tmpDir.appendingPathComponent("pre_batch_SBS.png")))
        XCTAssertEqual(batchSBS.1, w * 2)
        XCTAssertEqual(batchSBS.2, h)
        let (_, batchOutR) = splitSBSRGB(batchSBS.0, halfWidth: w, height: h)
        XCTAssertEqual(batchOutR, sepR.0, "Batch SBS right eye must pixel-match Separate L/R with precomputed flow & cardMask")
    }
}
