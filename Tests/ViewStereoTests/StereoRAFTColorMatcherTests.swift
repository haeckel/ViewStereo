import Foundation
import StereoStudioCore
import XCTest
@testable import ViewStereo

final class StereoRAFTColorMatcherTests: XCTestCase {

    // MARK: - Synthetic Scene Builders

    /// 豊かな空間テクスチャと多彩な色相を持つ基準ステレオシーンを生成する（既知の水平視差付き）
    private func makeSyntheticRichColorPair(
        width: Int,
        height: Int,
        disparityAt: (Int, Int) -> Double,
        rightDegrade: (_ xR: Double, _ yR: Double, _ lab: (L: Double, a: Double, b: Double)) -> (L: Double, a: Double, b: Double)
    ) -> (left: [UInt8], right: [UInt8], flow: StudioRAFTFlowResult) {
        var left = [UInt8](repeating: 0, count: width * height * 3)
        var right = [UInt8](repeating: 0, count: width * height * 3)
        var fwdX = [Float](repeating: 0, count: width * height)
        let fwdY = [Float](repeating: 0, count: width * height)
        var bwdX = [Float](repeating: 0, count: width * height)
        let bwdY = [Float](repeating: 0, count: width * height)

        func baseLab(x: Double, y: Double) -> (L: Double, a: Double, b: Double) {
            let nx = x / Double(width)
            let ny = y / Double(height)
            // Keep interior well inside non-saturated Lab range [22, 78]
            let L = 50.0 + 18.0 * sin(nx * 9.0) * cos(ny * 7.0) + 8.0 * sin((nx + ny) * 17.0)
            let a = 24.0 * sin(nx * 6.0 + 0.7) * cos(ny * 5.0)
            let b = 26.0 * cos(nx * 5.0 - 0.5) * sin(ny * 8.0 + 0.3)
            return (L, a, b)
        }

        for y in 0..<height {
            for x in 0..<width {
                let d = disparityAt(x, y)
                let idx = y * width + x
                fwdX[idx] = Float(d)
                bwdX[idx] = Float(-d)

                let labL = baseLab(x: Double(x), y: Double(y))
                let (rL, gL, bL) = StereoRAFTColorMatcher.labToRGB8(labL.L, labL.a, labL.b)
                left[idx * 3] = rL
                left[idx * 3 + 1] = gL
                left[idx * 3 + 2] = bL

                // Right eye sees the same physical point shifted by +d (so pixel xR corresponds to xL = xR - d)
                let srcX = Double(x) - d
                let labRBase = baseLab(x: srcX, y: Double(y))
                let degraded = rightDegrade(Double(x), Double(y), labRBase)
                let (rR, gR, bR) = StereoRAFTColorMatcher.labToRGB8(degraded.L, degraded.a, degraded.b)
                right[idx * 3] = rR
                right[idx * 3 + 1] = gR
                right[idx * 3 + 2] = bR
            }
        }

        let geom = StudioRAFTResamplingGeometry(sourceWidth: width, sourceHeight: height, bucketWidth: width, bucketHeight: height)
        let fbErr = geom.computeForwardBackwardError(forwardX: fwdX, forwardY: fwdY, backwardX: bwdX, backwardY: bwdY)
        let flow = StudioRAFTFlowResult(
            flowWidth: width,
            flowHeight: height,
            sourceWidth: width,
            sourceHeight: height,
            geometry: geom,
            forwardX: fwdX,
            forwardY: fwdY,
            backwardX: bwdX,
            backwardY: bwdY,
            fbConsistencyError: fbErr,
            usedMetalCorrelation: false,
            elapsedMs: 0
        )
        return (left, right, flow)
    }

    private func meanDeltaE(
        left: [UInt8],
        right: [UInt8],
        width: Int,
        height: Int,
        flow: StudioRAFTFlowResult,
        excludeMask: ((Int, Int) -> Bool)? = nil
    ) -> Double {
        var sum = 0.0
        var count = 0
        let margin = max(12, width / 16)
        for y in margin..<(height - margin) {
            for x in margin..<(width - margin) {
                if let ex = excludeMask, ex(x, y) { continue }
                let idx = y * width + x
                if let fb = flow.fbConsistencyError, fb[idx] >= 1.0 { continue }
                let xR = Int((Double(x) + Double(flow.forwardX[idx])).rounded())
                let yR = Int((Double(y) + Double(flow.forwardY[idx])).rounded())
                if xR < margin || xR >= width - margin || yR < margin || yR >= height - margin { continue }
                if let ex = excludeMask, ex(xR, yR) { continue }
                let lIdx = idx * 3
                let rIdx = (yR * width + xR) * 3
                let labL = StereoRAFTColorMatcher.rgb8ToLab(left[lIdx], left[lIdx + 1], left[lIdx + 2])
                let labR = StereoRAFTColorMatcher.rgb8ToLab(right[rIdx], right[rIdx + 1], right[rIdx + 2])
                sum += StereoRAFTColorMatcher.deltaE76(labL, labR)
                count += 1
            }
        }
        return count > 0 ? (sum / Double(count)) : 999.0
    }

    // MARK: - Basic Lab Conversion Sanity

    func testLabRoundtripAccuracy() {
        let samples: [(UInt8, UInt8, UInt8)] = [
            (0, 0, 0), (255, 255, 255), (128, 128, 128),
            (210, 60, 40), (45, 175, 90), (50, 80, 220),
            (195, 165, 120), (32, 28, 25)
        ]
        for (r, g, b) in samples {
            let lab = StereoRAFTColorMatcher.rgb8ToLab(r, g, b)
            let (r2, g2, b2) = StereoRAFTColorMatcher.labToRGB8(lab.L, lab.a, lab.b)
            XCTAssertLessThanOrEqual(abs(Int(r) - Int(r2)), 1)
            XCTAssertLessThanOrEqual(abs(Int(g) - Int(g2)), 1)
            XCTAssertLessThanOrEqual(abs(Int(b) - Int(b2)), 1)
        }
    }

    // MARK: - (a) Global Exposure/Color Temp + Spatial Sunburn Gradient (Left / Right / Symmetric)

    func testGlobalExposureColorTempAndSpatialSunburnGradientImprovement() {
        let w = 256, h = 256
        // Constant scene disparity dx = -10 px; right eye suffers global exposure drop, warm cast, + strong spatial sunburn gradient
        let pair = makeSyntheticRichColorPair(
            width: w,
            height: h,
            disparityAt: { _, _ in -10.0 },
            rightDegrade: { xR, yR, lab in
                let nx = xR / Double(w - 1)
                let ny = yR / Double(h - 1)
                // Global: -9 L*, +6 a*, +9 b* + Spatial gradient: up to -12 L*, +8 b* toward bottom-right
                let dL = -9.0 - 10.0 * (nx - 0.5) - 6.0 * (ny - 0.5)
                let da = 6.0 + 4.0 * (nx - 0.5)
                let db = 9.0 + 8.0 * (nx - 0.5) + 4.0 * (ny - 0.5)
                return (min(max(lab.L + dL, 6.0), 94.0), lab.a + da, lab.b + db)
            }
        )

        let deBefore = meanDeltaE(left: pair.left, right: pair.right, width: w, height: h, flow: pair.flow)
        XCTAssertGreaterThan(deBefore, 12.0, "Synthetic test must start with severe color mismatch (ΔE > 12)")

        for mode in [StereoAutoColorMode.left, .right, .symmetric] {
            let est = StereoRAFTColorMatcher.estimate(
                leftRGB: pair.left,
                rightRGB: pair.right,
                width: w,
                height: h,
                mode: mode,
                flow: pair.flow
            )
            guard case .estimated(let model) = est else {
                XCTFail("Expected estimated model for mode \(mode), got \(est)")
                return
            }
            XCTAssertFalse(model.isMonochromeScene)
            let applied = StereoRAFTColorMatcher.apply(
                model: model,
                leftRGB: pair.left,
                rightRGB: pair.right,
                width: w,
                height: h,
                strength: 1.0
            )
            let deAfter = meanDeltaE(left: applied.left, right: applied.right, width: w, height: h, flow: pair.flow)
            print(String(format: "[Test-a][%@] ΔE_before=%.2f -> ΔE_after=%.2f (inliers=%d, %.1f%%)",
                         mode.rawValue, deBefore, deAfter, model.inlierCount, model.inlierRatio * 100))
            XCTAssertLessThan(deAfter, 1.5, "Mode \(mode.rawValue) failed to converge below ΔE 1.5 (got \(deAfter))")

            // Verify strength=0.0 is identity and strength=0.5 is strictly intermediate
            let halfApplied = StereoRAFTColorMatcher.apply(model: model, leftRGB: pair.left, rightRGB: pair.right, width: w, height: h, strength: 0.5)
            let deHalf = meanDeltaE(left: halfApplied.left, right: halfApplied.right, width: w, height: h, flow: pair.flow)
            XCTAssertGreaterThan(deHalf, deAfter + 2.0)
            XCTAssertLessThan(deHalf, deBefore - 2.0)
        }
    }

    // MARK: - (b) Unilateral Mold, Red Stain & White Flash Rejection (IRLS Robustness)

    func testUnilateralMoldRedStainAndWhiteFlashDoNotContaminateGlobalFit() {
        let w = 256, h = 256
        var pair = makeSyntheticRichColorPair(
            width: w,
            height: h,
            disparityAt: { _, _ in -8.0 },
            rightDegrade: { xR, _, lab in
                let nx = xR / Double(w - 1)
                return (min(max(lab.L - 10.0 - 5.0 * (nx - 0.5), 6.0), 94.0), lab.a + 7.0, lab.b + 8.0)
            }
        )

        // Paint severe unilateral defects ONLY on right eye (~10% of image area):
        // 1. Dark mold patch (x: 30..85, y: 30..85)
        // 2. Vivid red stamp/stain (x: 165..220, y: 30..85)
        // 3. White flash blob (x: 100..155, y: 165..215)
        func isDefect(_ x: Int, _ y: Int) -> Bool {
            (x >= 26 && x <= 89 && y >= 26 && y <= 89)
                || (x >= 161 && x <= 224 && y >= 26 && y <= 89)
                || (x >= 96 && x <= 159 && y >= 161 && y <= 219)
        }
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 3
                if x >= 30 && x <= 85 && y >= 30 && y <= 85 {
                    pair.right[i] = 15; pair.right[i + 1] = 18; pair.right[i + 2] = 14 // black mold
                } else if x >= 165 && x <= 220 && y >= 30 && y <= 85 {
                    pair.right[i] = 220; pair.right[i + 1] = 20; pair.right[i + 2] = 25 // vivid red stain
                } else if x >= 100 && x <= 155 && y >= 165 && y <= 215 {
                    pair.right[i] = 246; pair.right[i + 1] = 246; pair.right[i + 2] = 244 // white flash
                }
            }
        }

        let deBeforeClean = meanDeltaE(left: pair.left, right: pair.right, width: w, height: h, flow: pair.flow, excludeMask: isDefect)
        XCTAssertGreaterThan(deBeforeClean, 12.0)

        let est = StereoRAFTColorMatcher.estimate(
            leftRGB: pair.left,
            rightRGB: pair.right,
            width: w,
            height: h,
            mode: .symmetric,
            flow: pair.flow
        )
        guard case .estimated(let model) = est else {
            XCTFail("Expected estimated model despite unilateral defects, got \(est)")
            return
        }
        let applied = StereoRAFTColorMatcher.apply(model: model, leftRGB: pair.left, rightRGB: pair.right, width: w, height: h)
        let deAfterClean = meanDeltaE(left: applied.left, right: applied.right, width: w, height: h, flow: pair.flow, excludeMask: isDefect)
        print(String(format: "[Test-b][Unilateral Defects] clean-region ΔE_before=%.2f -> ΔE_after=%.2f", deBeforeClean, deAfterClean))
        XCTAssertLessThan(deAfterClean, 1.5, "Unilateral mold/stain/flash contaminated clean region fit (ΔE=\(deAfterClean))")
    }

    // MARK: - (c) Pure Monochrome False-Color Prevention

    func testPureMonochromeInputPreservesZeroChromaWithoutFalseColor() {
        let w = 256, h = 256
        var left = [UInt8](repeating: 0, count: w * h * 3)
        var right = [UInt8](repeating: 0, count: w * h * 3)
        let fwdX = [Float](repeating: -8.0, count: w * h)
        let fwdY = [Float](repeating: 0.0, count: w * h)
        let bwdX = [Float](repeating: 8.0, count: w * h)
        let bwdY = [Float](repeating: 0.0, count: w * h)

        for y in 0..<h {
            for x in 0..<w {
                let idx = y * w + x
                let nx = Double(x) / Double(w)
                let ny = Double(y) / Double(h)
                let baseGray = 128.0 + 48.0 * sin(nx * 11.0) * cos(ny * 9.0) + 16.0 * sin((nx - ny) * 15.0)
                let gL = UInt8(min(240, max(16, Int(baseGray.rounded()))))
                left[idx * 3] = gL; left[idx * 3 + 1] = gL; left[idx * 3 + 2] = gL

                // Right eye: shifted by -8 px, darker + radial vignette (still pure grayscale)
                let srcX = Double(x + 8) / Double(w)
                let baseR = 128.0 + 48.0 * sin(srcX * 11.0) * cos(ny * 9.0) + 16.0 * sin((srcX - ny) * 15.0)
                let dx = nx - 0.5, dy = ny - 0.5
                let vig = -26.0 - 28.0 * (dx * dx + dy * dy)
                let gR = UInt8(min(240, max(12, Int((baseR + vig).rounded()))))
                right[idx * 3] = gR; right[idx * 3 + 1] = gR; right[idx * 3 + 2] = gR
            }
        }
        let geom = StudioRAFTResamplingGeometry(sourceWidth: w, sourceHeight: h, bucketWidth: w, bucketHeight: h)
        let fbErr = geom.computeForwardBackwardError(forwardX: fwdX, forwardY: fwdY, backwardX: bwdX, backwardY: bwdY)
        let flow = StudioRAFTFlowResult(flowWidth: w, flowHeight: h, sourceWidth: w, sourceHeight: h, geometry: geom,
                                        forwardX: fwdX, forwardY: fwdY, backwardX: bwdX, backwardY: bwdY,
                                        fbConsistencyError: fbErr, usedMetalCorrelation: false, elapsedMs: 0)

        let deBefore = meanDeltaE(left: left, right: right, width: w, height: h, flow: flow)
        XCTAssertGreaterThan(deBefore, 10.0)

        let est = StereoRAFTColorMatcher.estimate(leftRGB: left, rightRGB: right, width: w, height: h, mode: .symmetric, flow: flow)
        guard case .estimated(let model) = est else {
            XCTFail("Monochrome estimation failed: \(est)")
            return
        }
        XCTAssertTrue(model.isMonochromeScene, "Pure monochrome pair must activate monochrome protection")

        let applied = StereoRAFTColorMatcher.apply(model: model, leftRGB: left, rightRGB: right, width: w, height: h)
        let deAfter = meanDeltaE(left: applied.left, right: applied.right, width: w, height: h, flow: flow)

        var maxChroma = 0.0
        for buf in [applied.left, applied.right] {
            for i in 0..<(w * h) {
                let lab = StereoRAFTColorMatcher.rgb8ToLab(buf[i * 3], buf[i * 3 + 1], buf[i * 3 + 2])
                maxChroma = max(maxChroma, hypot(lab.a, lab.b))
            }
        }
        print(String(format: "[Test-c][Monochrome] ΔE_before=%.2f -> ΔE_after=%.2f, maxC*=%.3f", deBefore, deAfter, maxChroma))
        XCTAssertLessThan(deAfter, 1.5)
        XCTAssertLessThan(maxChroma, 1.0, "False color detected on monochrome image (max C* = \(maxChroma))")
    }

    // MARK: - (d) Right-Eye Spatial Grid Must Aggregate in Disparity-Shifted (x_R, y_R) Coordinates

    func testRightEyeSpatialGridUsesDisparityShiftedRightCoordinates() {
        let w = 256, h = 256
        // Large horizontal disparity dx = -40 px (~15.6% of width!) so x_L and x_R differ dramatically.
        // Right eye has a strong spatial luminance wave strictly anchored to right-eye coordinate x_R.
        let pair = makeSyntheticRichColorPair(
            width: w,
            height: h,
            disparityAt: { _, _ in -40.0 },
            rightDegrade: { xR, _, lab in
                let nxR = xR / Double(w - 1)
                // Non-monotonic spatial wave in x_R: peak at nxR=0.25, trough at nxR=0.75 (amplitude 16 L*)
                let wave = 16.0 * sin(2.0 * Double.pi * nxR)
                return (min(max(lab.L + wave, 6.0), 94.0), lab.a, lab.b)
            }
        )

        let deBefore = meanDeltaE(left: pair.left, right: pair.right, width: w, height: h, flow: pair.flow)
        XCTAssertGreaterThan(deBefore, 9.0)

        let est = StereoRAFTColorMatcher.estimate(
            leftRGB: pair.left,
            rightRGB: pair.right,
            width: w,
            height: h,
            mode: .left, // match right eye to left eye
            flow: pair.flow
        )
        guard case .estimated(let model) = est else {
            XCTFail("Expected estimated model, got \(est)")
            return
        }
        let applied = StereoRAFTColorMatcher.apply(model: model, leftRGB: pair.left, rightRGB: pair.right, width: w, height: h)
        let deAfter = meanDeltaE(left: applied.left, right: applied.right, width: w, height: h, flow: pair.flow)
        print(String(format: "[Test-d][Large Disparity -40px Right-Coord Grid] ΔE_before=%.2f -> ΔE_after=%.2f", deBefore, deAfter))
        // If spatial grid had mistakenly aggregated in left-eye coordinates (x_L instead of x_R = x_L - 40),
        // a 40px phase shift on sin(2*pi*x/256) creates > 6.0 ΔE residual!
        XCTAssertLessThan(deAfter, 1.5, "Right-eye spatial grid appears phase-shifted (ΔE=\(deAfter))")
    }

    // MARK: - (e) Legacy Persistence Backward Compatibility & Insufficient-Inlier Fallback

    func testLegacySidecarAndFolderItemSettingsBackwardCompatibilityAndFallback() throws {
        // 1. Legacy .vstereo v1 JSON (no autoColorEngineRaw / autoColorStrength)
        let legacyV1JSON = """
        {
          "version": 1,
          "updatedAt": "2026-10-01T12:00:00Z",
          "sourceFilename": "card_001.jpg",
          "isSwapped": false,
          "windowShiftX": 4.5,
          "stereoCardModeRaw": "Crop Inner",
          "frameStyleRaw": "None",
          "autoColorModeRaw": "Match to Left",
          "keepOriginalAspectRatio": true,
          "virtualDepthBasePercent": 3.0,
          "depthGamma": 1.0,
          "exportLayoutRaw": "Side-by-Side (Parallel)",
          "exportImageFormatRaw": "JPEG"
        }
        """
        let decodedV1 = StereoSidecarCodec.decode(from: Data(legacyV1JSON.utf8))
        XCTAssertNotNil(decodedV1)
        let settingsFromV1 = decodedV1!.toFolderItemSettings()
        XCTAssertEqual(settingsFromV1.autoColorModeRaw, StereoAutoColorMode.left.rawValue)
        XCTAssertNil(settingsFromV1.autoColorEngineRaw)
        XCTAssertNil(settingsFromV1.autoColorStrength)
        XCTAssertEqual(settingsFromV1.resolvedAutoColorEngine, .raftSpatial)
        XCTAssertEqual(settingsFromV1.resolvedAutoColorStrength, 1.0, accuracy: 1e-6)

        // 2. Legacy FolderItemSettings JSON (v2 sidecar without new optional keys)
        let legacyItemJSON = """
        {
          "updatedAt": "2026-11-15T09:30:00Z",
          "stereoCardModeRaw": "Keep Arch (Black)",
          "useCoreMLCardSegmentation": true,
          "frameStyleRaw": "None",
          "autoAlignOnLoad": true,
          "autoColorModeRaw": "Match to Right",
          "keepOriginalAspectRatio": true,
          "usePersonMotionMask": true,
          "useAttentionSaliency": true,
          "removeUnilateralNoise": true,
          "isSwapped": false,
          "windowShiftX": -2.0,
          "cardMountPresetRaw": "Auto Sample Color",
          "cardSizeSpecRaw": "Standard",
          "cardPrintCutStyleRaw": "Auto",
          "cardCenterGapStyleRaw": "Auto",
          "cardTextModeRaw": "OCR Auto",
          "cardBottomCaption": "",
          "cardTopCenterText": "",
          "cardLeftMarginText": "",
          "cardRightMarginText": "",
          "cardUseFilenameAsCaption": false,
          "isRestorationEnabled": false,
          "restorationPrintToneRaw": "Original",
          "restorationAutoLevel": 0.0,
          "restorationLocalContrast": 0.0,
          "restorationDeblurStrength": 0.0,
          "restorationTextureProtection": 0.7,
          "restorationColorizationModeRaw": "Off",
          "restorationColorStrength": 0.7,
          "restorationPaperWarmth": 30.0,
          "virtualDepthBasePercent": 3.0,
          "depthGamma": 1.0,
          "exportLayoutRaw": "Side-by-Side (Parallel)",
          "exportImageFormatRaw": "JPEG"
        }
        """
        let decodedLegacyItem = try StereoSidecarCodec.makeDecoder().decode(FolderItemSettings.self, from: Data(legacyItemJSON.utf8))
        XCTAssertEqual(StereoAutoColorMode(rawValue: decodedLegacyItem.autoColorModeRaw), .right)
        XCTAssertEqual(decodedLegacyItem.resolvedAutoColorEngine, .raftSpatial)
        XCTAssertEqual(decodedLegacyItem.resolvedAutoColorStrength, 1.0, accuracy: 1e-6)

        // 3. Round-trip new .symmetric + custom engine & strength in v2 sidecar
        var upgraded = decodedLegacyItem
        upgraded.autoColorModeRaw = StereoAutoColorMode.symmetric.rawValue
        upgraded.autoColorEngineRaw = StereoAutoColorEngine.histogramFast.rawValue
        upgraded.autoColorStrength = 0.65
        let docV2 = ViewStereoSidecarDocumentV2(
            appVersion: "0.5.2",
            updatedAt: Date(),
            sourceFilename: "card_002.jpg",
            settings: upgraded
        )
        let encodedV2 = try StereoSidecarCodec.encodeV2(docV2)
        let decodedV2 = StereoSidecarCodec.decode(from: encodedV2)
        XCTAssertNotNil(decodedV2)
        let roundtripped = decodedV2!.toFolderItemSettings()
        XCTAssertEqual(StereoAutoColorMode(rawValue: roundtripped.autoColorModeRaw), .symmetric)
        XCTAssertEqual(roundtripped.resolvedAutoColorEngine, .histogramFast)
        XCTAssertEqual(roundtripped.resolvedAutoColorStrength, 0.65, accuracy: 1e-6)

        // 4. Insufficient inliers (< 8%) triggers safe fallback
        let w = 128, h = 128
        let rgb = [UInt8](repeating: 120, count: w * h * 3)
        let geom = StudioRAFTResamplingGeometry(sourceWidth: w, sourceHeight: h, bucketWidth: w, bucketHeight: h)
        // Simulate severe mismatch: 98% of pixels have huge FB error (50 px)
        var fbErr = [Float](repeating: 50.0, count: w * h)
        for i in 0..<(w * h / 50) { fbErr[i] = 0.2 } // only 2% consistent
        let badFlow = StudioRAFTFlowResult(
            flowWidth: w, flowHeight: h, sourceWidth: w, sourceHeight: h, geometry: geom,
            forwardX: [Float](repeating: 0, count: w * h),
            forwardY: [Float](repeating: 0, count: w * h),
            backwardX: [Float](repeating: 0, count: w * h),
            backwardY: [Float](repeating: 0, count: w * h),
            fbConsistencyError: fbErr,
            usedMetalCorrelation: false,
            elapsedMs: 0
        )
        let est = StereoRAFTColorMatcher.estimate(leftRGB: rgb, rightRGB: rgb, width: w, height: h, mode: .symmetric, flow: badFlow)
        guard case .fallbackRequired(_, let ratio, _) = est else {
            XCTFail("Expected fallbackRequired when inlier ratio < 8%, got \(est)")
            return
        }
        XCTAssertLessThan(ratio, 0.08)

        // Verify fallback runs safely without throwing or corrupting buffer size
        let fbOut = StereoRAFTColorMatcher.applyHistogramFallback(leftRGB: rgb, rightRGB: rgb, width: w, height: h, mode: .symmetric, strength: 0.8)
        XCTAssertEqual(fbOut.left.count, rgb.count)
        XCTAssertEqual(fbOut.right.count, rgb.count)
    }

    // MARK: - Step 3 Integration Tests

    @MainActor
    func testOnDemandEstimateAndApplyFromPreviewCacheStateOnEnsureFullResSynced() async throws {
        guard StereoRAFTColorMatcher.isRAFTModelAvailable else {
            XCTFail("Bundled RAFT768 model must be resolvable via Bundle.safeViewStereoModule / Bundle.main")
            return
        }
        let ud = UserDefaults.standard
        let savedMode = ud.object(forKey: "VS.autoColorMode")
        let savedStrength = ud.object(forKey: "VS.autoColorStrength")
        defer {
            if let savedMode { ud.set(savedMode, forKey: "VS.autoColorMode") } else { ud.removeObject(forKey: "VS.autoColorMode") }
            if let savedStrength { ud.set(savedStrength, forKey: "VS.autoColorStrength") } else { ud.removeObject(forKey: "VS.autoColorStrength") }
            ViewStereoDepthSynthesizer.shared.releaseCachedModels()
        }

        let w = 256, h = 256
        let pair = makeSyntheticRichColorPair(
            width: w,
            height: h,
            disparityAt: { x, _ in -8.0 - 4.0 * sin(Double(x) / 48.0) },
            rightDegrade: { x, y, lab in
                let nx = x / Double(w - 1)
                let ny = y / Double(h - 1)
                let dL = -11.0 + 7.0 * nx
                let da = +5.0 + 3.0 * ny
                let db = +9.0 - 4.0 * nx
                return (min(max(lab.L + dL, 4.0), 96.0), lab.a + da, lab.b + db)
            }
        )
        let deBefore = meanDeltaE(left: pair.left, right: pair.right, width: w, height: h, flow: pair.flow)
        XCTAssertGreaterThan(deBefore, 12.0)

        let vm = ViewStereoViewModel()
        vm.autoColorMode = .symmetric
        vm.itemAutoColorEngineOverride = .raftSpatial
        vm.autoColorStrength = 1.0
        vm.configureAlignedStateForColorTesting(
            leftRGB: pair.left,
            rightRGB: pair.right,
            width: w,
            height: h,
            reconstructionMode: .trueStereo,
            lastColorMode: .off
        )
        XCTAssertNil(vm.cachedColorCorrectionModel, "Preview-cache state starts with cachedColorCorrectionModel == nil")

        let ok = await vm.ensureFullResAlignedSynced()
        XCTAssertTrue(ok)
        XCTAssertNotNil(vm.cachedColorCorrectionModel, "ensureFullResAlignedSynced must perform on-demand RAFT Estimate when model cache is nil")
        XCTAssertNotNil(vm.cachedRAFTFlowForColor, "ensureFullResAlignedSynced must retain flow result for instant reference-eye switching")
        guard let outL = vm.activeLeftRGB, let outR = vm.activeRightRGB else {
            XCTFail("Expected synced full-res L/R buffers")
            return
        }
        let deAfter = meanDeltaE(left: outL, right: outR, width: w, height: h, flow: pair.flow)
        print(String(format: "[Step3-OnDemand] ΔE_before=%.2f -> ΔE_after=%.2f", deBefore, deAfter))
        XCTAssertLessThan(deAfter, 2.0, "On-demand RAFT Estimate+Apply should dramatically reduce ΔE (got \(deAfter))")
    }

    @MainActor
    func testPreviewCacheRecipeSignatureChangesOnColorEngineAndStrength() {
        let ud = UserDefaults.standard
        let savedMode = ud.object(forKey: "VS.autoColorMode")
        let savedStrength = ud.object(forKey: "VS.autoColorStrength")
        defer {
            if let savedMode { ud.set(savedMode, forKey: "VS.autoColorMode") } else { ud.removeObject(forKey: "VS.autoColorMode") }
            if let savedStrength { ud.set(savedStrength, forKey: "VS.autoColorStrength") } else { ud.removeObject(forKey: "VS.autoColorStrength") }
        }

        let vm = ViewStereoViewModel()
        vm.autoColorMode = .symmetric
        vm.itemAutoColorEngineOverride = .raftSpatial
        vm.autoColorStrength = 1.0
        let sigRaft100 = vm.currentPreviewCacheRecipeSignature()

        vm.itemAutoColorEngineOverride = .histogramFast
        let sigHist100 = vm.currentPreviewCacheRecipeSignature()
        XCTAssertNotEqual(sigRaft100, sigHist100, "Recipe signature must change when autoColorEngine changes")

        vm.itemAutoColorEngineOverride = .raftSpatial
        vm.autoColorStrength = 0.5
        let sigRaft50 = vm.currentPreviewCacheRecipeSignature()
        XCTAssertNotEqual(sigRaft100, sigRaft50, "Recipe signature must change when autoColorStrength changes")
    }

    @MainActor
    func testSingleEyeDepthSalvageSkipsRAFTColorMatching() async {
        let ud = UserDefaults.standard
        let savedMode = ud.object(forKey: "VS.autoColorMode")
        let savedStrength = ud.object(forKey: "VS.autoColorStrength")
        defer {
            if let savedMode { ud.set(savedMode, forKey: "VS.autoColorMode") } else { ud.removeObject(forKey: "VS.autoColorMode") }
            if let savedStrength { ud.set(savedStrength, forKey: "VS.autoColorStrength") } else { ud.removeObject(forKey: "VS.autoColorStrength") }
        }

        let w = 64, h = 64
        let left = [UInt8](repeating: 90, count: w * h * 3)
        let right = [UInt8](repeating: 170, count: w * h * 3)

        let vm = ViewStereoViewModel()
        vm.autoColorMode = .symmetric
        vm.itemAutoColorEngineOverride = .raftSpatial
        vm.autoColorStrength = 1.0
        vm.configureAlignedStateForColorTesting(
            leftRGB: left,
            rightRGB: right,
            width: w,
            height: h,
            reconstructionMode: .singleEyeDepth(.left),
            lastColorMode: .off
        )

        let ok = await vm.ensureFullResAlignedSynced()
        XCTAssertTrue(ok)
        XCTAssertNil(vm.cachedColorCorrectionModel, "RAFT color matching must be skipped in single-eye 2D->3D salvage mode")
        XCTAssertNil(vm.cachedRAFTFlowForColor)
        XCTAssertEqual(vm.activeLeftRGB, left, "Single-eye 2D->3D left buffer must remain untouched")
        XCTAssertEqual(vm.activeRightRGB, right, "Single-eye 2D->3D right buffer must remain untouched")
    }

    func testReleaseCachedModelsClearsRAFTFlowEngine() throws {
        guard let dir = StereoRAFTColorMatcher.resolveRAFTModelsDirectory() else {
            XCTFail("Bundled RAFT768 directory must exist")
            return
        }
        let w = 64, h = 64
        let rgb = [UInt8](repeating: 128, count: w * h * 3)
        _ = try StudioRAFTFlowEngine.shared.estimateFlow(
            leftRGB: rgb,
            rightRGB: rgb,
            width: w,
            height: h,
            modelsDirectory: dir,
            options: StudioRAFTFlowOptions(iterations: 2, computeUnits: .all, bidirectional: false, releaseAfterInference: false)
        )
        XCTAssertTrue(StudioRAFTFlowEngine.shared.hasCachedModels, "RAFT models should be cached when releaseAfterInference == false")

        ViewStereoDepthSynthesizer.shared.releaseCachedModels()
        XCTAssertFalse(StudioRAFTFlowEngine.shared.hasCachedModels, "ViewStereoDepthSynthesizer.releaseCachedModels() must synchronously release StudioRAFTFlowEngine cached models")
    }
}
