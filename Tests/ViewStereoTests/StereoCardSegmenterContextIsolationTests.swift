import Foundation
import StereoCore
import StereoStudioCore
import XCTest
@testable import ViewStereo

/// Step 2A-2: `StereoCardSegmenter.shared` の Keep Arch クロス汚染解消・値型コンテキスト化を検証する
/// Core ML 非依存・決定論的リグレッションテスト群。
final class StereoCardSegmenterContextIsolationTests: XCTestCase {

    override func tearDown() {
        StereoCardSegmenter.shared.clearCurrentContext()
        super.tearDown()
    }

    // MARK: - Deterministic Synthetic Fixtures

    /// SIFT 特徴点が十分かつ安定してマッチし、四隅も含めて明るい高コントラスト幾何テクスチャを持つステレオペアを生成する。
    /// `topBandRows > 0` の場合、上端帯を `topBandRGB` で塗り、`cardLuma` による残留台紙帯トリミング検証にも用いる。
    private func makeTexturedStereoPair(
        width w: Int = 320,
        height h: Int = 320,
        topBandRows: Int = 0,
        topBandRGB: (UInt8, UInt8, UInt8) = (230, 230, 230)
    ) -> (left: [UInt8], right: [UInt8]) {
        var img = [UInt8](repeating: 150, count: w * h * 3)

        // 決定論的 LCG で多スケール矩形・円・十字を配置し、全体で輝度 115〜195 の明瞭なコーナー特徴を生成
        var state: UInt64 = 0x5EED_2A20_2026_1229
        func nextUInt() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 32
        }

        // 全面ベース模様（四隅も黒にならず輝度 125〜185 のチェッカー＋波形を維持）
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 3
                let tile = ((x / 10) + (y / 10)) % 2 == 0 ? 175 : 132
                let wave = Int((sin(Double(x) * 0.23) + cos(Double(y) * 0.19)) * 12.0)
                let r = max(110, min(200, tile + wave))
                let g = max(110, min(200, tile - wave / 2))
                let b = max(110, min(200, tile + (wave / 3)))
                img[idx] = UInt8(r)
                img[idx + 1] = UInt8(g)
                img[idx + 2] = UInt8(b)
            }
        }

        // 高コントラスト局所構造（SIFT キーポイント源：画面全域へ均一に配置）
        for _ in 0..<220 {
            let cx = Int(nextUInt() % UInt64(max(1, w - 24))) + 12
            let cy = Int(nextUInt() % UInt64(max(1, h - 24))) + 12
            let rad = Int(nextUInt() % 7) + 4
            let bright = (nextUInt() % 2 == 0)
            let cr: UInt8 = bright ? 198 : 96
            let cg: UInt8 = bright ? 192 : 92
            let cb: UInt8 = bright ? 186 : 102
            for dy in -rad...rad {
                for dx in -rad...rad {
                    let px = cx + dx
                    let py = cy + dy
                    guard px >= 0, px < w, py >= 0, py < h else { continue }
                    if dx * dx + dy * dy <= rad * rad {
                        let idx = (py * w + px) * 3
                        img[idx] = cr
                        img[idx + 1] = cg
                        img[idx + 2] = cb
                    }
                }
            }
        }

        // 必要時のみ上端に残留台紙帯を描画
        if topBandRows > 0 {
            for y in 0..<min(topBandRows, h) {
                for x in 0..<w {
                    let idx = (y * w + x) * 3
                    img[idx] = topBandRGB.0
                    img[idx + 1] = topBandRGB.1
                    img[idx + 2] = topBandRGB.2
                }
            }
        }

        return (left: img, right: img)
    }

    private func makeMountContext(
        archParams: StereoCardSegmenter.ArchShapeParams,
        cardLuma: Double?,
        unmaskedWidth: Int = 0,
        unmaskedHeight: Int = 0,
        unmaskedRGB: [UInt8] = [],
        unmaskedAlpha: [UInt8] = []
    ) -> StereoCardSegmenter.OriginalCardMountContext {
        let cardW = 64
        let cardH = 32
        let cardRGB = [UInt8](repeating: 180, count: cardW * cardH * 3)
        let mask = [Bool](repeating: true, count: cardW * cardH)
        return StereoCardSegmenter.OriginalCardMountContext(
            cardRGB: cardRGB,
            cardWidth: cardW,
            cardHeight: cardH,
            leftBox: (x0: 4, y0: 4, x1: 30, y1: 28),
            rightBox: (x0: 34, y0: 4, x1: 60, y1: 28),
            maskL: mask,
            maskR: mask,
            maskWidth: cardW,
            maskHeight: cardH,
            rawSegMaskL: mask,
            rawSegMaskR: mask,
            rawSegMaskWidth: cardW,
            rawSegMaskHeight: cardH,
            skewAngleRad: 0.0,
            autoDeskewAngleRad: 0.0,
            sampledCardRGB: (220, 210, 190),
            archParams: archParams,
            unmaskedLeftRGB: unmaskedRGB,
            unmaskedRightRGB: unmaskedRGB,
            unmaskedAlphaL: unmaskedAlpha,
            unmaskedAlphaR: unmaskedAlpha,
            unmaskedWidth: unmaskedWidth,
            unmaskedHeight: unmaskedHeight,
            cardLuma: cardLuma
        )
    }

    private func pixelLuma(_ rgb: [UInt8], width: Int, x: Int, y: Int) -> Double {
        let off = (y * width + x) * 3
        return (Double(rgb[off]) + Double(rgb[off + 1]) + Double(rgb[off + 2])) / 3.0
    }

    private func makeSyntheticRealistSlide(
        width: Int = 984,
        height: Int = 400,
        mountRGB: (UInt8, UInt8, UInt8),
        windowL: (x0: Int, y0: Int, x1: Int, y1: Int),
        windowR: (x0: Int, y0: Int, x1: Int, y1: Int)
    ) -> [UInt8] {
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 3
                rgb[i] = mountRGB.0
                rgb[i + 1] = mountRGB.1
                rgb[i + 2] = mountRGB.2
            }
        }
        func drawPhoto(_ box: (x0: Int, y0: Int, x1: Int, y1: Int)) {
            for y in box.y0..<box.y1 {
                for x in box.x0..<box.x1 {
                    let i = (y * width + x) * 3
                    let fx = Double(x - box.x0) / Double(max(1, box.x1 - box.x0))
                    let fy = Double(y - box.y0) / Double(max(1, box.y1 - box.y0))
                    rgb[i] = UInt8(max(0, Int(95 - 45 * fx)))
                    rgb[i + 1] = UInt8(max(0, Int(105 - 50 * fy)))
                    rgb[i + 2] = UInt8(max(0, Int(120 - 40 * (1.0 - fx))))
                }
            }
        }
        drawPhoto(windowL)
        drawPhoto(windowR)
        return rgb
    }

    // MARK: - 1. Keep Arch パラメトリック再マスク汚染耐性（StereoAlignmentEngine L816/L824）

    func testAlignmentEngineKeepArchRemaskResistsSingletonCrossContamination() throws {
        let renderer = try XCTUnwrap(try? MetalWarpRenderer())
        let w = 320
        let h = 320
        // 上端 8 行にカード A 台紙輝度 (230) の残留帯を配置
        let pair = makeTexturedStereoPair(width: w, height: h, topBandRows: 8, topBandRGB: (230, 230, 230))

        // カード A: 深い上部アーチ + 高輝度台紙 (cardLuma = 230.0)、unmaskedWidth = 0 により warpedCardMask == nil 経路を通す
        let cardAArch = StereoCardSegmenter.ArchShapeParams(
            topRxRatio: 0.35,
            topRyRatio: 0.30,
            botRxRatio: 0.0,
            botRyRatio: 0.0,
            topArchExp: 2.0
        )
        let cardAContext = makeMountContext(archParams: cardAArch, cardLuma: 230.0)

        // カード B: 直角 (0.0, 0.0) + 低輝度 (cardLuma = 30.0) でシングルトンを明示汚染
        let cardBArch = StereoCardSegmenter.ArchShapeParams(
            topRxRatio: 0.0,
            topRyRatio: 0.0,
            botRxRatio: 0.0,
            botRyRatio: 0.0,
            topArchExp: 2.0
        )
        let cardBContext = makeMountContext(archParams: cardBArch, cardLuma: 30.0)
        StereoCardSegmenter.shared.overwriteLatestContextForTesting(
            archParams: cardBArch,
            cardLuma: 30.0,
            mountContext: cardBContext
        )

        let res = StereoAlignmentEngine.executeAlignmentPipeline(
            lRGB: pair.left,
            rRGB: pair.right,
            width: w,
            height: h,
            useMask: false,
            useSaliency: false,
            keepAR: true,
            colorMode: .off,
            colorEngine: .histogramFast,
            baselineScale: 1.0,
            releaseRAFTAfterInference: false,
            removeNoise: false,
            preserveArch: true,
            isCardSource: true,
            mountContext: cardAContext,
            renderer: renderer,
            explicitShiftX: 0.0
        )

        guard case .success(let out) = res else {
            XCTFail("Expected alignment pipeline to succeed, got: \(res)")
            return
        }

        XCTAssertNil(out.warpedCardMask, "unmaskedWidth == 0 のためパラメトリック Keep Arch 再マスク経路を通るべき")

        // カード A の深い上部アーチ（topRx=0.35, topRy=0.30）が適用され、左上・右上隅が黒マスクされること
        // （カード B の直角パラメータに汚染されていれば輝度 110〜200 のテクスチャが残ってしまう）
        for (px, py) in [(16, 16), (out.cw - 17, 16)] {
            XCTAssertLessThanOrEqual(
                pixelLuma(out.warpedL, width: out.cw, x: px, y: py), 5.0,
                "左画像の上部アーチ外側 (\(px),\(py)) がカード B に汚染されず黒マスクされるべき"
            )
            XCTAssertLessThanOrEqual(
                pixelLuma(out.warpedR, width: out.cw, x: px, y: py), 5.0,
                "右画像の上部アーチ外側 (\(px),\(py)) がカード B に汚染されず黒マスクされるべき"
            )
        }

        // カード A の cardLuma = 230.0 により、上端中央の残留台紙帯（y=1）が黒トリムされること
        // （カード B の cardLuma = 30.0 に汚染されていれば residualBorderInsets が発火せず輝度 230 のまま残る）
        XCTAssertLessThanOrEqual(
            pixelLuma(out.warpedL, width: out.cw, x: out.cw / 2, y: 1), 5.0,
            "上端中央の残留台紙帯がカード A の cardLuma=230 でトリムされるべき"
        )
        XCTAssertLessThanOrEqual(
            pixelLuma(out.warpedR, width: out.cw, x: out.cw / 2, y: 1), 5.0,
            "右画像の上端中央の残留台紙帯もカード A の cardLuma=230 でトリムされるべき"
        )

        // 中央本体および下部直角コーナー内側（botRx=0, botRy=0）は明るいテクスチャが保持されること
        XCTAssertGreaterThan(pixelLuma(out.warpedL, width: out.cw, x: out.cw / 2, y: out.ch / 2), 80.0)
        XCTAssertGreaterThan(pixelLuma(out.warpedL, width: out.cw, x: 16, y: out.ch - 17), 80.0)
        XCTAssertGreaterThan(pixelLuma(out.warpedR, width: out.cw, x: out.cw - 17, y: out.ch - 17), 80.0)
    }

    // MARK: - 2. 非カード（mountContext == nil）での L486 シングルトン誤引用防止

    func testAlignmentEngineNilMountContextIgnoresPollutedSingletonAlphaMask() throws {
        let renderer = try XCTUnwrap(try? MetalWarpRenderer())
        let w = 320
        let h = 320
        let pair = makeTexturedStereoPair(width: w, height: h)

        // 同サイズ (320x320) で極端なアルファマスク（外周 30% が全て 0）＋極端な下部角丸を持つカード B でシングルトンを汚染
        var pollutedAlpha = [UInt8](repeating: 0, count: w * h)
        for y in (h * 3 / 10)..<(h * 7 / 10) {
            for x in (w * 3 / 10)..<(w * 7 / 10) {
                pollutedAlpha[y * w + x] = 255
            }
        }
        var pollutedRGB = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            pollutedRGB[i * 3] = 255
        }
        let cardBArch = StereoCardSegmenter.ArchShapeParams(
            topRxRatio: 0.45,
            topRyRatio: 0.45,
            botRxRatio: 0.45,
            botRyRatio: 0.45,
            topArchExp: 2.0
        )
        let cardBContext = makeMountContext(
            archParams: cardBArch,
            cardLuma: 230.0,
            unmaskedWidth: w,
            unmaskedHeight: h,
            unmaskedRGB: pollutedRGB,
            unmaskedAlpha: pollutedAlpha
        )
        StereoCardSegmenter.shared.overwriteLatestContextForTesting(
            archParams: cardBArch,
            cardLuma: 230.0,
            mountContext: cardBContext
        )

        // 非カード経路（mountContext == nil）で実行
        let res = StereoAlignmentEngine.executeAlignmentPipeline(
            lRGB: pair.left,
            rRGB: pair.right,
            width: w,
            height: h,
            useMask: false,
            useSaliency: false,
            keepAR: true,
            colorMode: .off,
            colorEngine: .histogramFast,
            baselineScale: 1.0,
            releaseRAFTAfterInference: false,
            removeNoise: false,
            preserveArch: true,
            isCardSource: false,
            mountContext: nil,
            renderer: renderer,
            explicitShiftX: 0.0
        )

        guard case .success(let out) = res else {
            XCTFail("Expected alignment pipeline to succeed, got: \(res)")
            return
        }

        // 旧 L486（mountContext ?? StereoCardSegmenter.shared.currentMountContext）が残っていれば
        // 同サイズカード B の unmaskedAlphaL/R が誤引用され非 nil になる。
        XCTAssertNil(out.rectPrevAlphaL, "mountContext == nil 時にシングルトンのアルファが誤引用されてはならない")
        XCTAssertNil(out.rectPrevAlphaR, "mountContext == nil 時にシングルトンのアルファが誤引用されてはならない")
        XCTAssertNil(out.warpedCardMask, "mountContext == nil 時にシングルトン由来の交差マスクが生成されてはならない")

        // 下部 2 隅もカード B の下部 45% 角丸に汚染されず、デフォルト直角仕様で明るいテクスチャが残ること
        XCTAssertGreaterThan(pixelLuma(out.warpedL, width: out.cw, x: 16, y: out.ch - 17), 80.0)
        XCTAssertGreaterThan(pixelLuma(out.warpedR, width: out.cw, x: out.cw - 17, y: out.ch - 17), 80.0)
    }

    // MARK: - 3. Keep Arch 解決ヘルパー・値型抽出・cardLuma 引き継ぎの汚染耐性

    func testKeepArchResolutionAndCardLumaPropagationResistSingletonPollution() throws {
        // 3-1. resolveKeepArchMaskParameters がシングルトン汚染を完全に無視すること
        let cardAArch = StereoCardSegmenter.ArchShapeParams(
            topRxRatio: 0.31,
            topRyRatio: 0.19,
            botRxRatio: 0.05,
            botRyRatio: 0.04,
            topArchExp: 2.3
        )
        let cardAContext = makeMountContext(archParams: cardAArch, cardLuma: 214.5)

        let cardBArch = StereoCardSegmenter.ArchShapeParams(
            topRxRatio: 0.02,
            topRyRatio: 0.01,
            botRxRatio: 0.0,
            botRyRatio: 0.0,
            topArchExp: 2.0
        )
        StereoCardSegmenter.shared.overwriteLatestContextForTesting(
            archParams: cardBArch,
            cardLuma: 25.0,
            mountContext: makeMountContext(archParams: cardBArch, cardLuma: 25.0)
        )

        let resolvedA = StereoCardSegmenter.resolveKeepArchMaskParameters(mountContext: cardAContext)
        XCTAssertEqual(resolvedA.archParams, cardAArch)
        XCTAssertEqual(resolvedA.cardLuma ?? -1.0, 214.5, accuracy: 1e-6)

        let resolvedNil = StereoCardSegmenter.resolveKeepArchMaskParameters(mountContext: nil)
        XCTAssertEqual(resolvedNil.archParams, StereoCardSegmenter.ArchShapeParams())
        XCTAssertNil(resolvedNil.cardLuma)

        // 3-2. extractRealistSlidePairWithContext の値型返却と、早期リターン時の状態クリア確認
        let slideW = 984
        let slideH = 400
        let slideRGB = makeSyntheticRealistSlide(
            width: slideW,
            height: slideH,
            mountRGB: (210, 204, 198),
            windowL: (84, 82, 296, 314),
            windowR: (688, 82, 900, 314)
        )
        let realistRes = try XCTUnwrap(
            StereoCardSegmenter.shared.extractRealistSlidePairWithContext(
                from: slideRGB,
                width: slideW,
                height: slideH,
                mode: .keepArchBlack
            )
        )
        XCTAssertEqual(realistRes.context.cardLuma ?? -1.0, 204.0, accuracy: 1e-6)
        XCTAssertEqual(realistRes.context.mountContext?.cardLuma ?? -1.0, 204.0, accuracy: 1e-6)

        // 抽出失敗（早期リターン）時は直前のシングルトン状態が残留せずクリアされること
        let invalidRGB = [UInt8](repeating: 120, count: 64 * 32 * 3)
        XCTAssertNil(
            StereoCardSegmenter.shared.extractRealistSlidePairWithContext(
                from: invalidRGB,
                width: 64,
                height: 32,
                mode: .keepArchBlack
            )
        )
        XCTAssertNil(StereoCardSegmenter.shared.currentMountContext)
        XCTAssertNil(StereoCardSegmenter.shared.currentCardLuma)
        // 既に受け取った値型コンテキストはクリア後も不変であること
        XCTAssertEqual(realistRes.context.mountContext?.cardLuma ?? -1.0, 204.0, accuracy: 1e-6)

        // 3-3. applyDewarpAndFinalizePair（tempDewarpedCtx -> finalizeInteractiveMasks -> preservedBaseCtx）で cardLuma が引き継がれること
        let cardW = 400
        let cardH = 220
        var cardRGB = [UInt8](repeating: 190, count: cardW * cardH * 3)
        var maskL = [Bool](repeating: false, count: cardW * cardH)
        var maskR = [Bool](repeating: false, count: cardW * cardH)
        for y in 24..<(cardH - 24) {
            for x in 30..<190 {
                maskL[y * cardW + x] = true
                let idx = (y * cardW + x) * 3
                cardRGB[idx] = 80; cardRGB[idx + 1] = 100; cardRGB[idx + 2] = 120
            }
            for x in 210..<370 {
                maskR[y * cardW + x] = true
                let idx = (y * cardW + x) * 3
                cardRGB[idx] = 80; cardRGB[idx + 1] = 100; cardRGB[idx + 2] = 120
            }
        }
        let baseCtx = StereoCardSegmenter.OriginalCardMountContext(
            cardRGB: cardRGB,
            cardWidth: cardW,
            cardHeight: cardH,
            leftBox: (x0: 30, y0: 24, x1: 190, y1: cardH - 24),
            rightBox: (x0: 210, y0: 24, x1: 370, y1: cardH - 24),
            maskL: maskL,
            maskR: maskR,
            maskWidth: cardW,
            maskHeight: cardH,
            rawSegMaskL: maskL,
            rawSegMaskR: maskR,
            rawSegMaskWidth: cardW,
            rawSegMaskHeight: cardH,
            skewAngleRad: 0.0,
            autoDeskewAngleRad: 0.0,
            sampledCardRGB: (190, 190, 190),
            archParams: cardAArch,
            unmaskedLeftRGB: [],
            unmaskedRightRGB: [],
            unmaskedAlphaL: [],
            unmaskedAlphaR: [],
            unmaskedWidth: 0,
            unmaskedHeight: 0,
            cardLuma: 187.25
        )
        // 直前に別値でシングルトンを汚染しても baseCtx.cardLuma = 187.25 が伝搬すること
        StereoCardSegmenter.shared.overwriteLatestContextForTesting(
            archParams: cardBArch,
            cardLuma: 42.0,
            mountContext: makeMountContext(archParams: cardBArch, cardLuma: 42.0)
        )
        let dewarpOut = try XCTUnwrap(
            StereoCardSegmenter.shared.applyDewarpAndFinalizePair(
                baseContext: baseCtx,
                dewarpParams: nil,
                mode: .keepArchBlack
            )
        )
        XCTAssertEqual(dewarpOut.dewarpedContext.cardLuma ?? -1.0, 187.25, accuracy: 1e-6)
        XCTAssertEqual(dewarpOut.preservedBaseContext.cardLuma ?? -1.0, 187.25, accuracy: 1e-6)
    }
}
