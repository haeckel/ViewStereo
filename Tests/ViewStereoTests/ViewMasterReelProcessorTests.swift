import XCTest
import CoreGraphics
@testable import ViewStereo

final class ViewMasterReelProcessorTests: XCTestCase {

    // MARK: - Synthetic Reel Generator

    /// View-Master 物理規格に準拠した合成リール画像を生成する
    /// - 各窓の上半分を赤(220,50,50)・下半分を青(50,80,220)で塗り分けることで正立/倒立を厳密検証可能
    /// - 左目コマ(奇数インデックス)の右上に緑ドット、右目コマ(偶数インデックス)の左上に黄ドットを描画し L/R を厳密検証可能
    private func makeSyntheticReel(
        size: Int = 800,
        reelRadiusRatio: CGFloat = 0.45,
        rotationDeg: CGFloat = 0,
        darkBackground: Bool = false,
        includeDoubleNotch: Bool = true
    ) -> CGImage {
        let w = size
        let h = size
        let cx = CGFloat(w) * 0.5
        let cy = CGFloat(h) * 0.5
        let R = CGFloat(min(w, h)) * reelRadiusRatio
        let rot = rotationDeg * .pi / 180.0
        let step14 = 2.0 * CGFloat.pi / 14.0

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!

        // 背景色（白透過光 or 黒バック）
        if darkBackground {
            ctx.setFillColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
        } else {
            ctx.setFillColor(red: 0.96, green: 0.96, blue: 0.96, alpha: 1.0)
        }
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // CGContext は左下原点。UI/画像座標(左上原点)と一致させるため Y 反転して描画する
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)

        // 台紙円盤（ライトグレー）
        ctx.setFillColor(red: 0.55, green: 0.56, blue: 0.54, alpha: 1.0)
        ctx.fillEllipse(in: CGRect(x: cx - R, y: cy - R, width: R * 2, height: R * 2))

        // 中央丸穴（背景色）
        let holeR = R * 0.055
        if darkBackground {
            ctx.setFillColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
        } else {
            ctx.setFillColor(red: 0.96, green: 0.96, blue: 0.96, alpha: 1.0)
        }
        ctx.fillEllipse(in: CGRect(x: cx - holeR, y: cy - holeR, width: holeR * 2, height: holeR * 2))

        // 外周の 7 つの送り穴（i=2k と i=2k+1 の中間角）
        let slotR = R * 0.915
        let slotW = R * 0.075
        let slotH = R * 0.045
        for k in 0..<7 {
            let th = rot + CGFloat(k * 2) * step14 + step14 * 0.5
            ctx.saveGState()
            ctx.translateBy(x: cx + slotR * cos(th), y: cy + slotR * sin(th))
            ctx.rotate(by: th)
            ctx.fill(CGRect(x: -slotW * 0.5, y: -slotH * 0.5, width: slotW, height: slotH))
            ctx.restoreGState()
        }

        // 外周の二重 V 字ノッチ（k=0 の送り穴を ±6.7° で挟む）
        if includeDoubleNotch {
            let s0 = rot + step14 * 0.5
            for deltaDeg: CGFloat in [-6.7, 6.7] {
                let nth = s0 + deltaDeg * .pi / 180.0
                let notchTipR = R * 0.968
                let notchBaseR = R * 1.02
                let halfAng: CGFloat = 1.6 * .pi / 180.0
                ctx.beginPath()
                ctx.move(to: CGPoint(x: cx + notchTipR * cos(nth), y: cy + notchTipR * sin(nth)))
                ctx.addLine(to: CGPoint(x: cx + notchBaseR * cos(nth - halfAng), y: cy + notchBaseR * sin(nth - halfAng)))
                ctx.addLine(to: CGPoint(x: cx + notchBaseR * cos(nth + halfAng), y: cy + notchBaseR * sin(nth + halfAng)))
                ctx.closePath()
                ctx.fillPath()
            }
        }

        // 14 個のフィルム窓を描画
        // 物理規格：
        // - 奇数インデックス i (1,3,5,7,9,11,13) = 左目用。extractPairs では angle = theta + pi で正立化。
        // - 偶数インデックス i (0,2,4,6,8,10,12) = 右目用。extractPairs では angle = theta で正立化。
        // CGContext Y反転座標系では、局所座標の -y が「上（空）」、+y が「下（地面）」、
        // cropRotatedRect(angle: rotAngle) で正立するには、窓のローカル座標を (-rotAngle) ではなく
        // +rotAngle だけ回した状態で描画すればよい（Y反転時は回転方向が逆になるため）。
        let rWin = R * 0.722
        let winW = R * 0.250
        let winH = R * 0.232

        for i in 0..<14 {
            let th = rot + CGFloat(i) * step14
            let isLeftEye = (i % 2 == 1)
            let drawAngle = isLeftEye ? (th + .pi) : th

            ctx.saveGState()
            ctx.translateBy(x: cx + rWin * cos(th), y: cy + rWin * sin(th))
            // Y反転コンテキストで angle 回転すると、元画像（左上原点）では時計回りに angle 回転
            ctx.rotate(by: drawAngle)

            // 上半分（y < 0）：赤（空）
            ctx.setFillColor(red: 0.85, green: 0.18, blue: 0.18, alpha: 1.0)
            ctx.fill(CGRect(x: -winW * 0.5, y: -winH * 0.5, width: winW, height: winH * 0.5))

            // 下半分（y > 0）：青（地面）
            ctx.setFillColor(red: 0.16, green: 0.30, blue: 0.85, alpha: 1.0)
            ctx.fill(CGRect(x: -winW * 0.5, y: 0, width: winW, height: winH * 0.5))

            // L/R 識別マーカー（上半分の中央に左目＝緑帯、右目＝黄帯）
            if isLeftEye {
                ctx.setFillColor(red: 0.10, green: 0.90, blue: 0.20, alpha: 1.0)
                ctx.fill(CGRect(x: winW * 0.10, y: -winH * 0.35, width: winW * 0.28, height: winH * 0.25))
            } else {
                ctx.setFillColor(red: 0.95, green: 0.90, blue: 0.10, alpha: 1.0)
                ctx.fill(CGRect(x: -winW * 0.38, y: -winH * 0.35, width: winW * 0.28, height: winH * 0.25))
            }

            ctx.restoreGState()
        }

        ctx.restoreGState()
        return ctx.makeImage()!
    }

    private func averageRGB(of image: CGImage, in normRect: CGRect) -> (r: Double, g: Double, b: Double) {
        let w = image.width
        let h = image.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(
            data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let x0 = max(0, Int(normRect.minX * CGFloat(w)))
        let x1 = min(w, Int(normRect.maxX * CGFloat(w)))
        let y0 = max(0, Int(normRect.minY * CGFloat(h)))
        let y1 = min(h, Int(normRect.maxY * CGFloat(h)))
        var sr = 0.0, sg = 0.0, sb = 0.0, n = 0.0
        for y in y0..<y1 {
            for x in x0..<x1 {
                let idx = (y * w + x) * 4
                sr += Double(rgba[idx])
                sg += Double(rgba[idx + 1])
                sb += Double(rgba[idx + 2])
                n += 1.0
            }
        }
        guard n > 0 else { return (0, 0, 0) }
        return (sr / n, sg / n, sb / n)
    }

    // MARK: - Tests

    func testDetectsAndExtractsAll7PairsUprightAndConsistentLR() {
        for deg: CGFloat in [0, 37, 143] {
            let reel = makeSyntheticReel(size: 800, reelRadiusRatio: 0.45, rotationDeg: deg, darkBackground: false)
            let dets = ViewMasterReelProcessor.detectReels(in: reel)
            XCTAssertEqual(dets.count, 1, "rotation=\(deg)° でリールが 1 個検出されること")
            guard let det = dets.first else { continue }
            XCTAssertGreaterThanOrEqual(det.confidence, 0.70)
            XCTAssertNotNil(det.notchAngle, "二重 V 字ノッチが検出されること (rotation=\(deg)°)")

            let pairs = ViewMasterReelProcessor.extractPairs(from: reel, detection: det)
            XCTAssertEqual(pairs.count, 7)

            for pair in pairs {
                // 上半分が赤・下半分が青（全 7 ペアが正立していること）
                let topL = averageRGB(of: pair.leftImage, in: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.3))
                let botL = averageRGB(of: pair.leftImage, in: CGRect(x: 0.1, y: 0.6, width: 0.8, height: 0.3))
                XCTAssertGreaterThan(topL.r, topL.b + 40, "pair \(pair.index) Left 上半分が赤（正立）")
                XCTAssertGreaterThan(botL.b, botL.r + 40, "pair \(pair.index) Left 下半分が青（正立）")

                let topR = averageRGB(of: pair.rightImage, in: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.3))
                let botR = averageRGB(of: pair.rightImage, in: CGRect(x: 0.1, y: 0.6, width: 0.8, height: 0.3))
                XCTAssertGreaterThan(topR.r, topR.b + 40, "pair \(pair.index) Right 上半分が赤（正立）")
                XCTAssertGreaterThan(botR.b, botR.r + 40, "pair \(pair.index) Right 下半分が青（正立）")

                // L/R 一貫性検証（左目画像に緑マーカー、右目画像に黄マーカーが全 7 ペアで一致）
                let leftMarkerArea = averageRGB(of: pair.leftImage, in: CGRect(x: 0.62, y: 0.18, width: 0.22, height: 0.18))
                let rightMarkerArea = averageRGB(of: pair.rightImage, in: CGRect(x: 0.16, y: 0.18, width: 0.22, height: 0.18))
                XCTAssertGreaterThan(leftMarkerArea.g, leftMarkerArea.r + 40, "pair \(pair.index) Left に左目用緑マーカーがあること")
                XCTAssertGreaterThan(rightMarkerArea.r, rightMarkerArea.b + 80, "pair \(pair.index) Right に右目用黄マーカーがあること")
                XCTAssertGreaterThan(rightMarkerArea.g, rightMarkerArea.b + 80, "pair \(pair.index) Right に右目用黄マーカーがあること")
            }
        }
    }

    func testDarkBackgroundReelDetectionAndSprocketAlignment() {
        let reel = makeSyntheticReel(size: 800, reelRadiusRatio: 0.44, rotationDeg: 22, darkBackground: true)
        let dets = ViewMasterReelProcessor.detectReels(in: reel)
        XCTAssertEqual(dets.count, 1, "黒背景リールも検出されること")
        guard let det = dets.first else { return }
        XCTAssertGreaterThanOrEqual(det.confidence, 0.65)

        let pairs = ViewMasterReelProcessor.extractPairs(from: reel, detection: det)
        XCTAssertEqual(pairs.count, 7)
        // 黒背景でも送り穴判定が反転せず全 7 ペアが正立すること
        for pair in pairs {
            let topL = averageRGB(of: pair.leftImage, in: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.3))
            let botL = averageRGB(of: pair.leftImage, in: CGRect(x: 0.1, y: 0.6, width: 0.8, height: 0.3))
            XCTAssertGreaterThan(topL.r, topL.b + 40, "黒背景でも pair \(pair.index) が正立")
            XCTAssertGreaterThan(botL.b, botL.r + 40, "黒背景でも pair \(pair.index) が正立")
        }
    }

    func testBackScannedFlagMirrorsAndSwapsLR() {
        let reel = makeSyntheticReel(size: 800, reelRadiusRatio: 0.45, rotationDeg: 0, darkBackground: false)
        guard let det = ViewMasterReelProcessor.detectReels(in: reel).first else {
            XCTFail("リール検出失敗")
            return
        }
        let backDet = ViewMasterReelDetection(
            center: det.center,
            radius: det.radius,
            phaseAngle: det.phaseAngle,
            confidence: det.confidence,
            windowCenterRadius: det.windowCenterRadius,
            windowWidth: det.windowWidth,
            windowHeight: det.windowHeight,
            notchAngle: det.notchAngle,
            isBackScanned: true
        )
        let pairs = ViewMasterReelProcessor.extractPairs(from: reel, detection: backDet)
        XCTAssertEqual(pairs.count, 7)
        // 裏面フラグ時は L/R が入れ替わり、さらに水平ミラー反転されるため：
        // 元 Right の左上(黄)が Left の右上へ、元 Left の右上(緑)が Right の左上へ移動する
        let p0 = pairs[0]
        let leftTopRight = averageRGB(of: p0.leftImage, in: CGRect(x: 0.62, y: 0.18, width: 0.22, height: 0.18))
        let rightTopLeft = averageRGB(of: p0.rightImage, in: CGRect(x: 0.16, y: 0.18, width: 0.22, height: 0.18))
        XCTAssertGreaterThan(leftTopRight.r, leftTopRight.b + 80, "裏面補正後 Left 右上に黄マーカー")
        XCTAssertGreaterThan(leftTopRight.g, leftTopRight.b + 80, "裏面補正後 Left 右上に黄マーカー")
        XCTAssertGreaterThan(rightTopLeft.g, rightTopLeft.r + 40, "裏面補正後 Right 左上に緑マーカー")
    }

    func testRejectsNormalStereoCard() {
        let w = 1000, h = 520
        let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        // クリーム台紙＋左右 2 枚の矩形写真
        ctx.setFillColor(red: 0.82, green: 0.76, blue: 0.65, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(red: 0.25, green: 0.30, blue: 0.35, alpha: 1.0)
        ctx.fill(CGRect(x: 60, y: 50, width: 420, height: 420))
        ctx.fill(CGRect(x: 520, y: 50, width: 420, height: 420))
        let cardImg = ctx.makeImage()!

        let dets = ViewMasterReelProcessor.detectReels(in: cardImg).filter { $0.confidence >= 0.45 }
        XCTAssertTrue(dets.isEmpty, "通常のステレオカードが誤検出されないこと")
    }

    func testLogicalRelativeKeyAndOverrideApplication() {
        let folder = URL(fileURLWithPath: "/tmp/TestReels", isDirectory: true)
        let source = folder.appendingPathComponent("Daktari_1.tif")
        let origin = ViewMasterReelOrigin(
            sourceURL: source,
            reelIndex: 0,
            reelCount: 1,
            pairIndex: 2,
            sceneNumber: 3,
            reelTitle: "Daktari",
            sceneCaption: "Zebra"
        )
        XCTAssertEqual(origin.logicalRelativeKey(in: folder), "Daktari_1.tif#vm=r1p03")

        let base = ViewMasterReelDetection(center: CGPoint(x: 500, y: 500), radius: 450, phaseAngle: 0.5, confidence: 0.95)
        let ov = ViewMasterReelOverride(isBackScanned: true, startSceneShift: 1, centerOffsetX: 5, centerOffsetY: -3, radiusScale: 1.02)
        let applied = ViewMasterReelProcessor.applying(override: ov, to: base)
        XCTAssertTrue(applied.isBackScanned)
        XCTAssertEqual(applied.center.x, 505, accuracy: 0.01)
        XCTAssertEqual(applied.center.y, 497, accuracy: 0.01)
        XCTAssertEqual(applied.radius, 459, accuracy: 0.01)
        XCTAssertNotEqual(applied.phaseAngle, base.phaseAngle)
    }

    func testMultiReel2x2DetectionAndReadingOrder() {
        // 1600x1600 に 2x2 で 4 枚の合成リールを配置して複数リール検出＋読み順（左上→右上→左下→右下）を検証
        let single = makeSyntheticReel(size: 700, reelRadiusRatio: 0.44, rotationDeg: 15, darkBackground: false)
        let W = 1500, H = 1500
        let ctx = CGContext(
            data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: 0.96, green: 0.96, blue: 0.96, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        // CGContext は左下原点：y=780 が上段、y=20 が下段
        let rects = [
            CGRect(x: 20, y: 780, width: 700, height: 700),   // 左上
            CGRect(x: 780, y: 780, width: 700, height: 700),  // 右上
            CGRect(x: 20, y: 20, width: 700, height: 700),    // 左下
            CGRect(x: 780, y: 20, width: 700, height: 700)    // 右下
        ]
        for r in rects {
            ctx.draw(single, in: r)
        }
        let gridImg = ctx.makeImage()!

        let dets = ViewMasterReelProcessor.detectReels(in: gridImg, allowMultiReel: true).filter { $0.confidence >= 0.45 }
        XCTAssertEqual(dets.count, 4, "2x2 の 4 リールすべてが検出されること")
        if dets.count == 4 {
            // 読み順検証：上段2枚 (y < 750) -> 下段2枚 (y > 750)、各段で左 < 右
            XCTAssertLessThan(dets[0].center.y, 750)
            XCTAssertLessThan(dets[1].center.y, 750)
            XCTAssertLessThan(dets[0].center.x, dets[1].center.x)
            XCTAssertGreaterThan(dets[2].center.y, 750)
            XCTAssertGreaterThan(dets[3].center.y, 750)
            XCTAssertLessThan(dets[2].center.x, dets[3].center.x)
        }
    }

    func testDR6OCRTextFilteringAndPatentGuard() {
        let centerLines = [
            "DR-6",
            "VIEW-MASTER",
            "STEREO-ENGINEERED",
            "U. S. PAT. 2,189,285",
            "ENG. PAT. 538,492",
            "CAN. PAT. 406,893",
            "FOR. PATS. PEND.",
            "POSITIVE ALIGNMENT",
            "COPYRIGHT 1954",
            "SAWYER'S INC.",
            "PORTLAND 7, OREGON"
        ]
        let title = ViewMasterReelProcessor.extractReelTitle(from: centerLines)
        XCTAssertNotNil(title)
        XCTAssertTrue(title?.contains("DR-6") == true)
        XCTAssertTrue(title?.contains("STEREO-ENGINEERED") == true)
        XCTAssertFalse(title?.contains("2,189,285") == true, "スペース入り米国特許番号がタイトルに混入しないこと")

        let meta = ViewMasterReelProcessor.extractCenterMetadataText(from: centerLines)
        XCTAssertNotNil(meta)
        XCTAssertTrue(meta?.contains("COPYRIGHT 1954") == true, "著作権年が保持されること")
        XCTAssertTrue(meta?.contains("SAWYER'S INC.") == true, "出版社名が保持されること")
        XCTAssertFalse(meta?.contains("2,189,285") == true, "特許番号がメタデータに混入しないこと")

        let fourLineCaption = [
            "1",
            "FILM SPACING,",
            "REGISTRATION AND",
            "MOVEMENT IN",
            "THE CAMERA...."
        ]
        let cleaned = ViewMasterReelProcessor.cleanSceneCaption(lines: fourLineCaption, sceneNumber: 1)
        XCTAssertEqual(cleaned, "FILM SPACING, REGISTRATION AND MOVEMENT IN THE CAMERA....")
    }
}
