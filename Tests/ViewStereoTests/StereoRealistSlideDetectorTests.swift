import XCTest
@testable import ViewStereo

final class StereoRealistSlideDetectorTests: XCTestCase {

    /// 合成の Stereo Realist スライド画像（41x101mm 比率 ≒ 2.46）を生成するヘルパー
    private func makeSyntheticRealistSlide(
        width: Int = 984,
        height: Int = 400,
        mountRGB: (UInt8, UInt8, UInt8),
        windowL: (x0: Int, y0: Int, x1: Int, y1: Int),
        windowR: (x0: Int, y0: Int, x1: Int, y1: Int),
        withPunchHoles: Bool = true,
        withEdgeGlare: Bool = true
    ) -> [UInt8] {
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 3
                var r = Int(mountRGB.0)
                var g = Int(mountRGB.1)
                var b = Int(mountRGB.2)
                // 外周の軽い光漏れグラデーションを再現
                if withEdgeGlare && (x < Int(Double(width) * 0.025) || x > Int(Double(width) * 0.975)) {
                    r = min(255, r + 60)
                    g = min(255, g + 60)
                    b = min(255, b + 60)
                }
                rgb[i] = UInt8(r)
                rgb[i + 1] = UInt8(g)
                rgb[i + 2] = UInt8(b)
            }
        }

        // テクスチャ付き写真窓を描画
        func drawPhoto(_ box: (x0: Int, y0: Int, x1: Int, y1: Int)) {
            let isDarkMount = Int(mountRGB.0) < 128
            for y in box.y0..<box.y1 {
                for x in box.x0..<box.x1 {
                    let i = (y * width + x) * 3
                    let fx = Double(x - box.x0) / Double(max(1, box.x1 - box.x0))
                    let fy = Double(y - box.y0) / Double(max(1, box.y1 - box.y0))
                    if isDarkMount {
                        rgb[i] = UInt8(min(255, Int(120 + 90 * fx)))
                        rgb[i + 1] = UInt8(min(255, Int(90 + 100 * fy)))
                        rgb[i + 2] = UInt8(min(255, Int(70 + 80 * (1.0 - fx))))
                    } else {
                        rgb[i] = UInt8(max(0, Int(90 - 50 * fx)))
                        rgb[i + 1] = UInt8(max(0, Int(110 - 60 * fy)))
                        rgb[i + 2] = UInt8(max(0, Int(130 - 50 * (1.0 - fx))))
                    }
                }
            }
        }
        drawPhoto(windowL)
        drawPhoto(windowR)

        // マウント上下の透過パンチ穴（真っ白な丸点）
        if withPunchHoles {
            let holes: [(Double, Double)] = [
                (0.35, 0.05), (0.97, 0.05), (0.03, 0.95), (0.66, 0.95)
            ]
            let rad = max(3, height / 60)
            for (hx, hy) in holes {
                let cx = Int(Double(width) * hx)
                let cy = Int(Double(height) * hy)
                for dy in -rad...rad {
                    for dx in -rad...rad where dx * dx + dy * dy <= rad * rad {
                        let px = cx + dx, py = cy + dy
                        if px >= 0, px < width, py >= 0, py < height {
                            let i = (py * width + px) * 3
                            rgb[i] = 255; rgb[i + 1] = 255; rgb[i + 2] = 255
                        }
                    }
                }
            }
        }
        return rgb
    }

    func testDetectsBlackMountStereoRealistWithPunchHolesAndGlare() {
        let w = 984, h = 400
        let winL = (x0: 84, y0: 82, x1: 296, y1: 314)
        let winR = (x0: 688, y0: 82, x1: 900, y1: 314)
        let rgb = makeSyntheticRealistSlide(
            width: w, height: h,
            mountRGB: (18, 19, 22),
            windowL: winL, windowR: winR,
            withPunchHoles: true, withEdgeGlare: true
        )

        guard let det = StereoRealistSlideDetector.detect(rgb: rgb, width: w, height: h) else {
            XCTFail("Expected Stereo Realist black mount to be detected")
            return
        }

        XCTAssertLessThanOrEqual(abs(det.leftBox.x0 - winL.x0), 10)
        XCTAssertLessThanOrEqual(abs(det.leftBox.x1 - winL.x1), 10)
        XCTAssertLessThanOrEqual(abs(det.leftBox.y0 - winL.y0), 10)
        XCTAssertLessThanOrEqual(abs(det.leftBox.y1 - winL.y1), 10)
        XCTAssertLessThanOrEqual(abs(det.rightBox.x0 - winR.x0), 10)
        XCTAssertLessThanOrEqual(abs(det.rightBox.x1 - winR.x1), 10)
        XCTAssertGreaterThan(det.gapRatio, 0.35)
        XCTAssertGreaterThanOrEqual(det.widthSymmetry, 0.90)
        XCTAssertGreaterThanOrEqual(det.heightSymmetry, 0.90)
    }

    func testDetectsWhitePaperMountStereoRealist() {
        let w = 984, h = 400
        let winL = (x0: 84, y0: 82, x1: 296, y1: 314)
        let winR = (x0: 688, y0: 82, x1: 900, y1: 314)
        let rgb = makeSyntheticRealistSlide(
            width: w, height: h,
            mountRGB: (235, 232, 224),
            windowL: winL, windowR: winR,
            withPunchHoles: false, withEdgeGlare: false
        )

        guard let det = StereoRealistSlideDetector.detect(rgb: rgb, width: w, height: h) else {
            XCTFail("Expected white paper Stereo Realist mount to be detected")
            return
        }

        XCTAssertLessThanOrEqual(abs(det.leftBox.x0 - winL.x0), 10)
        XCTAssertLessThanOrEqual(abs(det.rightBox.x1 - winR.x1), 10)
    }

    func testRejectsConventionalCloselySpacedStereoCard() {
        // 横長であっても左右写真が中央密着（ギャップ 3%）のステレオカードは必ず nil になること
        let w = 960, h = 400
        let winL = (x0: 48, y0: 48, x1: 465, y1: 352)
        let winR = (x0: 495, y0: 48, x1: 912, y1: 352)
        let rgb = makeSyntheticRealistSlide(
            width: w, height: h,
            mountRGB: (210, 195, 165),
            windowL: winL, windowR: winR,
            withPunchHoles: false, withEdgeGlare: false
        )

        XCTAssertNil(StereoRealistSlideDetector.detect(rgb: rgb, width: w, height: h))
    }

    func testRejectsCroppedSideBySidePhoto() {
        // 切り出し済み SBS（アスペクト比 1.83）は nil になること
        let w = 732, h = 400
        let rgb = [UInt8](repeating: 140, count: w * h * 3)
        XCTAssertNil(StereoRealistSlideDetector.detect(rgb: rgb, width: w, height: h))
    }

    func testSegmenterExtractionSetsRectangularMountContext() {
        let w = 984, h = 400
        let winL = (x0: 84, y0: 82, x1: 296, y1: 314)
        let winR = (x0: 688, y0: 82, x1: 900, y1: 314)
        let rgb = makeSyntheticRealistSlide(
            width: w, height: h,
            mountRGB: (20, 20, 22),
            windowL: winL, windowR: winR
        )

        StereoCardSegmenter.shared.clearCurrentContext()
        guard let crop = StereoCardSegmenter.shared.extractRealistSlidePair(
            from: rgb, width: w, height: h, mode: .keepArchBlack
        ) else {
            XCTFail("Expected extractRealistSlidePair to succeed")
            return
        }

        XCTAssertTrue(crop.detectedCard)
        XCTAssertFalse(crop.preservedArch)
        XCTAssertGreaterThan(crop.width, 180)
        XCTAssertGreaterThan(crop.height, 200)
        XCTAssertEqual(StereoCardSegmenter.shared.currentArchParams.topRxRatio, 0.0, accuracy: 1e-6)
        XCTAssertEqual(StereoCardSegmenter.shared.currentArchParams.topRyRatio, 0.0, accuracy: 1e-6)
        XCTAssertNotNil(StereoCardSegmenter.shared.currentMountContext)
    }
}
