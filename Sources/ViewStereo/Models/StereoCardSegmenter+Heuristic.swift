import AppKit
import CoreGraphics
import CoreML
import CoreText
import Foundation
import StereoCore
import StereoStudioCore
import Vision

extension StereoCardSegmenter {
    /// Core ML を使わず 3段階数理解析 (Stage 0/1/2) と同一の高精度境界精密化パイプラインで切り出し、値型コンテキストを原子的に返す
    func extractPhotoPairHeuristicWithContext(
        from inputRGB: [UInt8],
        width inputImgW: Int,
        height inputImgH: Int,
        mode: StereoCardCropper.ExtractionMode
    ) -> SegmentationResult? {
        extractionLock.lock()
        defer { extractionLock.unlock() }
        resetCurrentContextLocked()
        guard let crop = extractPhotoPairHeuristicBody(from: inputRGB, width: inputImgW, height: inputImgH, mode: mode) else {
            return nil
        }
        return SegmentationResult(crop: crop, context: snapshotCurrentContextLocked())
    }

    /// Core ML を使わず 3段階数理解析 (Stage 0/1/2) と同一の高精度境界精密化パイプラインでステレオカードを切り出す（後方互換ラッパー）
    func extractPhotoPairHeuristic(
        from inputRGB: [UInt8],
        width inputImgW: Int,
        height inputImgH: Int,
        mode: StereoCardCropper.ExtractionMode
    ) -> StereoCardCropper.CropResult? {
        extractPhotoPairHeuristicWithContext(from: inputRGB, width: inputImgW, height: inputImgH, mode: mode)?.crop
    }

    private func extractPhotoPairHeuristicBody(
        from inputRGB: [UInt8],
        width inputImgW: Int,
        height inputImgH: Int,
        mode: StereoCardCropper.ExtractionMode
    ) -> StereoCardCropper.CropResult? {
        guard inputImgW >= 64, inputImgH >= 32, inputRGB.count >= inputImgW * inputImgH * 3,
              let rawCGImage = makeCGImage(from: inputRGB, width: inputImgW, height: inputImgH) else {
            return nil
        }

        guard let mountAnalysis = StereoCardMountAnalyzer.analyze(cgImage: rawCGImage, rgb: inputRGB),
              mountAnalysis.barrier.model.confidence >= 0.25 else {
            return nil
        }
        lock.lock()
        latestDeskewResult = mountAnalysis.deskew
        lock.unlock()

        let rgb: [UInt8]
        let baseCGImage: CGImage
        let width: Int
        let height: Int
        if mountAnalysis.deskew.hasScanMargin,
           mountAnalysis.deskew.width >= 64, mountAnalysis.deskew.height >= 32,
           mountAnalysis.deskew.deskewedRGB.count >= mountAnalysis.deskew.width * mountAnalysis.deskew.height * 3 {
            rgb = mountAnalysis.deskew.deskewedRGB
            width = mountAnalysis.deskew.width
            height = mountAnalysis.deskew.height
            baseCGImage = mountAnalysis.deskew.deskewedImage
        } else {
            rgb = inputRGB
            width = inputImgW
            height = inputImgH
            baseCGImage = rawCGImage
        }
        let cleanDeskew = neutralizeRedWatermarkForSegmentation(
            rgb: rgb, width: width, height: height, fallbackCGImage: baseCGImage
        )
        let segRGB = cleanDeskew.rgb

        let barrier = mountAnalysis.barrier
        let bw = barrier.width
        let bh = barrier.height
        guard bw >= 16, bh >= 16, barrier.connectedBarrierMask.count >= bw * bh else { return nil }

        // 1. segRGB の左右外周帯（スタンプ除外・上半身帯）から台紙代表色 refCardRGB を算出
        let refCardRGB: (r: Double, g: Double, b: Double) = {
            var rs: [Double] = [], gs: [Double] = [], bs: [Double] = []
            let yA = Int(Double(height) * 0.20), yB = Int(Double(height) * 0.55)
            let xLA = Int(Double(width) * 0.03), xLB = Int(Double(width) * 0.08)
            let xRA = Int(Double(width) * 0.92), xRB = Int(Double(width) * 0.97)
            let stY = max(1, (yB - yA) / 20), stX = max(1, (xLB - xLA) / 10)
            segRGB.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return }
                var y = yA
                while y < yB {
                    for (xa, xb) in [(xLA, xLB), (xRA, xRB)] {
                        var x = xa
                        while x < xb {
                            let i = (y * width + x) * 3
                            let r = Double(base[i]), g = Double(base[i + 1]), b = Double(base[i + 2])
                            let l = (r + g + b) / 3.0
                            if l > 28.0 && l < 232.0 {
                                rs.append(r); gs.append(g); bs.append(b)
                            }
                            x += stX
                        }
                    }
                    y += stY
                }
            }
            if rs.count >= 12 {
                rs.sort(); gs.sort(); bs.sort()
                let m = rs.count / 2
                return (rs[m], gs[m], bs[m])
            }
            // フォールバック: barrier 確率上位画素の平均
            var sumR = 0.0, sumG = 0.0, sumB = 0.0, cnt = 0.0
            for by in (bh / 6)..<(bh / 2) {
                for bx in 0..<bw where barrier.probabilities[by * bw + bx] >= 0.80 {
                    let sx = min(width - 1, bx * width / bw)
                    let sy = min(height - 1, by * height / bh)
                    let i = (sy * width + sx) * 3
                    sumR += Double(segRGB[i]); sumG += Double(segRGB[i + 1]); sumB += Double(segRGB[i + 2])
                    cnt += 1.0
                }
            }
            if cnt > 0 { return (sumR / cnt, sumG / cnt, sumB / cnt) }
            return (195.0, 195.0, 195.0)
        }()

        // 2. 各列 x の前景率 colFg[x] 算出と左右外端 photoX0, photoX1 の決定
        var colFg = [Double](repeating: 0.0, count: bw)
        var colBar = [Double](repeating: 0.0, count: bw)
        var colCard = [Double](repeating: 0.0, count: bw)
        let yTopGrid = max(0, Int(Double(bh) * 0.18))
        let yBotGridL = min(bh, Int(Double(bh) * 0.80))
        let yBotGridR = min(bh, Int(Double(bh) * 0.66))

        segRGB.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for x in 0..<bw {
                let yBotG = (x < bw / 2) ? yBotGridL : yBotGridR
                guard yBotG > yTopGrid else { continue }
                let sx = min(width - 2, max(1, x * width / bw))
                var fgCnt = 0, barCnt = 0, cardCnt = 0, tot = 0
                for y in yTopGrid..<yBotG {
                    let idx = y * bw + x
                    let sy = min(height - 1, y * height / bh)
                    let off = (sy * width + sx) * 3
                    let offL = (sy * width + (sx - 1)) * 3
                    let offR = (sy * width + (sx + 1)) * 3
                    let r = Double(base[off]), g = Double(base[off + 1]), b = Double(base[off + 2])
                    let lC = (r + g + b) / 3.0
                    let lL = (Double(base[offL]) + Double(base[offL + 1]) + Double(base[offL + 2])) / 3.0
                    let lR = (Double(base[offR]) + Double(base[offR + 1]) + Double(base[offR + 2])) / 3.0
                    let dCard = max(abs(r - refCardRGB.r), max(abs(g - refCardRGB.g), abs(b - refCardRGB.b)))
                    let hDiff = max(abs(lC - lL), abs(lR - lC))
                    let isBar = barrier.connectedBarrierMask[idx]
                    if isBar { barCnt += 1 }
                    if dCard <= 22.0 { cardCnt += 1 }
                    if !isBar && barrier.probabilities[idx] < 0.50 && (dCard > 22.0 || hDiff > 10.0) {
                        fgCnt += 1
                    }
                    tot += 1
                }
                if tot > 0 {
                    colFg[x] = Double(fgCnt) / Double(tot)
                    colBar[x] = Double(barCnt) / Double(tot)
                    colCard[x] = Double(cardCnt) / Double(tot)
                }
            }
        }

        let minScanX = max(1, Int(Double(bw) * 0.03))
        let maxScanX = min(bw - 2, Int(Double(bw) * 0.97))
        var photoX0 = Int(Double(bw) * 0.08)
        if minScanX + 2 <= maxScanX {
            for x in minScanX...(maxScanX - 2) {
                if colFg[x] >= 0.30 && colFg[x + 1] >= 0.30 && colFg[x + 2] >= 0.30 {
                    photoX0 = x
                    break
                }
            }
        }
        var photoX1 = Int(Double(bw) * 0.92)
        if maxScanX - 2 >= minScanX {
            for x in stride(from: maxScanX, through: minScanX + 2, by: -1) {
                if colFg[x] >= 0.30 && colFg[x - 1] >= 0.30 && colFg[x - 2] >= 0.30 {
                    photoX1 = x
                    break
                }
            }
        }

        // 3. 中央分割区間 [splitLeftEnd, splitRightStart] の決定（常に中央 43%..57% を探索し、淡色右端に影響されない）
        let c0 = max(2, Int(Double(bw) * 0.43))
        let c1 = min(bw - 3, Int(Double(bw) * 0.57))
        var splitLeftEnd = bw / 2
        var splitRightStart = bw / 2

        var bestGapLen = 0, bestGapStart = 0
        var curLen = 0, curStart = 0
        for x in c0...c1 {
            let isGap = (colFg[x] <= 0.15) && (colBar[x] >= 0.45 || colCard[x] >= 0.65)
            if isGap {
                if curLen == 0 { curStart = x }
                curLen += 1
                if curLen > bestGapLen {
                    bestGapLen = curLen
                    bestGapStart = curStart
                }
            } else {
                curLen = 0
            }
        }

        if bestGapLen >= 2 {
            splitLeftEnd = bestGapStart
            splitRightStart = bestGapStart + bestGapLen
        } else {
            // 密着型カード: フル解像度 segRGB の垂直継ぎ目スコア最大列（中心 prior: bw/2, sigma: 0.055*bw）
            var seamX = bw / 2
            if width >= 64, height >= 64, segRGB.count >= width * height * 3 {
                let py0 = Int(Double(height) * 0.22)
                let py1 = max(py0 + 8, Int(Double(height) * 0.78))
                let stepY = max(1, (py1 - py0) / 48)
                var bestScore = -1.0
                let sigma = max(4.0, Double(bw) * 0.055)
                let midCenter = Double(bw) * 0.5
                segRGB.withUnsafeBufferPointer { ptr in
                    guard let base = ptr.baseAddress else { return }
                    func luma(_ px: Int, _ py: Int) -> Double {
                        let cx = min(width - 1, max(0, px))
                        let i = (py * width + cx) * 3
                        return (Double(base[i]) + Double(base[i + 1]) + Double(base[i + 2])) / 3.0
                    }
                    for ux in c0...c1 {
                        let sx = min(width - 4, max(3, ux * width / bw))
                        var sumC = 0.0, cnt = 0
                        var y = py0
                        while y < py1 {
                            let lc = luma(sx, y)
                            let lL1 = luma(sx - 1, y), lR1 = luma(sx + 1, y)
                            let lL3 = luma(sx - 3, y), lR3 = luma(sx + 3, y)
                            let thinC = abs(lc - 0.5 * (lL3 + lR3))
                            let stepC = max(abs(lR1 - lL1), abs(lR3 - lL3) * 0.7)
                            sumC += max(thinC, stepC)
                            cnt += 1
                            y += stepY
                        }
                        let avgC = cnt > 0 ? (sumC / Double(cnt)) : 0.0
                        let dx = Double(ux) - midCenter
                        let prior = exp(-(dx * dx) / (2.0 * sigma * sigma))
                        let score = avgC * prior
                        if score > bestScore {
                            bestScore = score
                            seamX = ux
                        }
                    }
                }
            }
            splitLeftEnd = seamX
            splitRightStart = seamX
        }

        // 4. 左右対称幅の救済（11603-7589 のような淡色端が反対側より 6% 以上狭い場合、真のバリア帯まで復元）
        func hasBarrierWall(from xA: Int, to xB: Int) -> Bool {
            let lo = max(0, min(xA, xB))
            let hi = min(bw - 1, max(xA, xB))
            guard hi - lo >= 2 else { return false }
            var streak = 0
            for x in lo...hi {
                var hits = 0, tot = 0
                for y in (bh / 5)..<(bh * 13 / 20) {
                    if barrier.connectedBarrierMask[y * bw + x] { hits += 1 }
                    tot += 1
                }
                if tot > 0 && Double(hits) / Double(tot) >= 0.55 {
                    streak += 1
                    if streak >= 3 { return true }
                } else {
                    streak = 0
                }
            }
            return false
        }

        let leftW = max(1, splitLeftEnd - photoX0)
        let rightW = max(1, photoX1 - splitRightStart + 1)
        if Double(rightW) < Double(leftW) * 0.94 {
            let candX1 = min(bw - 2, splitRightStart + leftW - 1)
            if candX1 > photoX1 && !hasBarrierWall(from: photoX1 + 1, to: candX1) {
                photoX1 = candX1
            }
        } else if Double(leftW) < Double(rightW) * 0.94 {
            let candX0 = max(1, splitLeftEnd - rightW)
            if candX0 < photoX0 && !hasBarrierWall(from: candX0, to: photoX0 - 1) {
                photoX0 = candX0
            }
        }

        let twin = mountAnalysis.twinWindow
        let useTwinSeed = twin.fitScore >= 0.40
        let rectL = twin.normalizedRect(isLeft: true)
        let rectR = twin.normalizedRect(isLeft: false)
        var rawMaskL = [Bool](repeating: false, count: bw * bh)
        var rawMaskR = [Bool](repeating: false, count: bw * bh)

        for y in 0..<bh {
            let ny = CGFloat(y) / CGFloat(max(1, bh - 1))
            let row = y * bw
            for x in 0..<bw {
                let idx = row + x
                if barrier.connectedBarrierMask[idx] || barrier.probabilities[idx] >= 0.58 {
                    continue
                }
                if x >= photoX0 && x < splitLeftEnd {
                    if !useTwinSeed || (ny >= rectL.minY - 0.08 && ny <= rectL.maxY + 0.08) {
                        rawMaskL[idx] = true
                    }
                } else if x >= splitRightStart && x <= photoX1 {
                    if !useTwinSeed || (ny >= rectR.minY - 0.08 && ny <= rectR.maxY + 0.08) {
                        rawMaskR[idx] = true
                    }
                }
            }
        }

        let maskL = hvConvexFill(rawMaskL, w: bw, h: bh)
        let maskR = hvConvexFill(rawMaskR, w: bw, h: bh)
        let total = Double(bw * bh)
        let cntL = maskL.reduce(0) { $0 + ($1 ? 1 : 0) }
        let cntR = maskR.reduce(0) { $0 + ($1 ? 1 : 0) }
        let ratioL = Double(cntL) / total
        let ratioR = Double(cntR) / total
        guard ratioL >= 0.10, ratioR >= 0.10, (1.0 - ratioL - ratioR) >= 0.04 else {
            return nil
        }

        return finalizeExtractedPair(
            rgb: rgb,
            segRGB: segRGB,
            width: width,
            height: height,
            finalMaskL: maskL,
            finalMaskR: maskR,
            mw: bw,
            mh: bh,
            mountAnalysis: mountAnalysis,
            mode: mode
        )
    }

    func finalizeExtractedPair(
        rgb: [UInt8],
        segRGB: [UInt8],
        width: Int,
        height: Int,
        finalMaskL: [Bool],
        finalMaskR: [Bool],
        probL: [Float]? = nil,
        probR: [Float]? = nil,
        mw: Int,
        mh: Int,
        mountAnalysis: MountAnalysisOutput?,
        mode: StereoCardCropper.ExtractionMode
    ) -> StereoCardCropper.CropResult? {
            let invScaleX = Double(width) / Double(mw)
            let invScaleY = Double(height) / Double(mh)

            // 共通: 外枠バウンディングボックス・台紙地色・傾き角・アーチ形状の推定（OriginalMountContext 用）
            guard var boxL = robustBoundingBox(mask: finalMaskL, w: mw, h: mh),
                  var boxR = robustBoundingBox(mask: finalMaskR, w: mw, h: mh) else {
                return nil
            }
            trimOuterLabelBorders(rgb: segRGB, srcW: width, srcH: height, boxL: &boxL, boxR: &boxR, maskW: mw, maskH: mh)
            var archParams = estimateArchParams(maskL: finalMaskL, boxL: boxL, maskR: finalMaskR, boxR: boxR, w: mw, h: mh)
            lock.lock()
            let cardLuma = latestCardLuma
            lock.unlock()

            let rawLx0 = Double(boxL.minX) * invScaleX
            let rawLx1 = Double(boxL.maxX + 1) * invScaleX
            var rawLy0 = Double(boxL.minY) * invScaleY
            var rawLy1 = Double(boxL.maxY + 1) * invScaleY
            let insetLX = 1.0

            let rawRx0 = Double(boxR.minX) * invScaleX
            let rawRx1 = Double(boxR.maxX + 1) * invScaleX
            var rawRy0 = Double(boxR.minY) * invScaleY
            var rawRy1 = Double(boxR.maxY + 1) * invScaleY

            let mlLx0 = max(0, Int(floor(rawLx0)))
            let mlLx1 = min(width, Int(ceil(rawLx1)))
            let mlLy0 = max(0, Int(floor(rawLy0)))
            let mlLy1 = min(height, Int(ceil(rawLy1)))
            let mlRx0 = max(0, Int(floor(rawRx0)))
            let mlRx1 = min(width, Int(ceil(rawRx1)))
            let mlRy0 = max(0, Int(floor(rawRy0)))
            let mlRy1 = min(height, Int(ceil(rawRy1)))

            do {
                let (vl, vr) = refineVerticalBoundsPair(
                    rgb: segRGB, srcW: width, srcH: height,
                    left: (Int(rawLx0), Int(rawLx1), Int(rawLy0), Int(rawLy1)),
                    right: (Int(rawRx0), Int(rawRx1), Int(rawRy0), Int(rawRy1))
                )
                rawLy0 = Double(vl.y0); rawLy1 = Double(vl.y1 + 1)
                rawRy0 = Double(vr.y0); rawRy1 = Double(vr.y1 + 1)
            }
            let hasTopArch = archParams.topRxRatio >= 0.05 || archParams.topRyRatio >= 0.05
            let insetRX = 1.0
            let insetRY = 1.0
            let insetLY = 1.0
            let insetTopL = hasTopArch ? 0.0 : insetLY
            let insetTopR = hasTopArch ? 0.0 : insetRY

            var cLx0 = max(0, Int(floor(rawLx0 + insetLX)))
            var cLx1 = min(width, Int(ceil(rawLx1 - insetLX)))
            var cLy0 = max(0, Int(floor(rawLy0 + insetTopL)))
            var cLy1 = min(height, Int(floor(rawLy1 - insetLY)))

            var cRx0 = max(0, Int(floor(rawRx0 + insetRX)))
            var cRx1 = min(width, Int(ceil(rawRx1 - insetRX)))
            var cRy0 = max(0, Int(floor(rawRy0 + insetTopR)))
            var cRy1 = min(height, Int(floor(rawRy1 - insetRY)))

            trimHorizontalCardBorders(rgb: segRGB, srcW: width, srcH: height, x0: cLx0, x1: cLx1, y0: &cLy0, y1: &cLy1)
            trimHorizontalCardBorders(rgb: segRGB, srcW: width, srcH: height, x0: cRx0, x1: cRx1, y0: &cRy0, y1: &cRy1)

            let effectiveCardRGB = Self.sampleLocalCardRGB(
                rgb: segRGB, srcW: width, srcH: height,
                yTop: min(cLy0, cRy0), yBot: max(cLy1, cRy1),
                xLeft: cLx0, xRight: cRx1,
                fallbackLuma: cardLuma
            )

            if let effectiveCardRGB {
                Self.recoverOvercroppedTopEdgeRGB(
                    rgb: segRGB, srcW: width, srcH: height,
                    cLx0: cLx0, cLx1: cLx1, cLy0: &cLy0, cLy1: cLy1,
                    cRx0: cRx0, cRx1: cRx1, cRy0: &cRy0, cRy1: cRy1,
                    cardRGB: effectiveCardRGB,
                    barrier: mountAnalysis?.barrier
                )
                Self.recoverOvercroppedBottomEdgeRGB(
                    rgb: segRGB, srcW: width, srcH: height,
                    cLx0: cLx0, cLx1: cLx1, cLy0: cLy0, cLy1: &cLy1,
                    cRx0: cRx0, cRx1: cRx1, cRy0: cRy0, cRy1: &cRy1,
                    cardRGB: effectiveCardRGB,
                    barrier: mountAnalysis?.barrier
                )
            }

            Self.trimHorizontalCardAndCaptionBorders(
                rgb: segRGB, srcW: width, srcH: height,
                cLx0: cLx0, cLx1: cLx1, cLy0: &cLy0, cLy1: &cLy1,
                cRx0: cRx0, cRx1: cRx1, cRy0: &cRy0, cRy1: &cRy1,
                cardRGB: effectiveCardRGB,
                barrier: mountAnalysis?.barrier
            )
            if let effectiveCardRGB {
                Self.trimOuterCardColumnsRGB(
                    rgb: segRGB, srcW: width, srcH: height,
                    cLx0: &cLx0, cLx1: &cLx1, cLy0: cLy0, cLy1: cLy1,
                    cRx0: &cRx0, cRx1: &cRx1, cRy0: cRy0, cRy1: cRy1,
                    cardRGB: effectiveCardRGB
                )
                Self.recoverOvercroppedHorizontalEdgesRGB(
                    rgb: segRGB, srcW: width, srcH: height,
                    cLx0: &cLx0, cLx1: &cLx1, cLy0: cLy0, cLy1: cLy1,
                    cRx0: &cRx0, cRx1: &cRx1, cRy0: cRy0, cRy1: cRy1,
                    cardRGB: effectiveCardRGB,
                    barrier: mountAnalysis?.barrier
                )
                // 水平トリム・リカバリ後の最終段階で写真上端（空等）を再回復
                Self.recoverOvercroppedTopEdgeRGB(
                    rgb: segRGB, srcW: width, srcH: height,
                    cLx0: cLx0, cLx1: cLx1, cLy0: &cLy0, cLy1: cLy1,
                    cRx0: cRx0, cRx1: cRx1, cRy0: &cRy0, cRy1: cRy1,
                    cardRGB: effectiveCardRGB,
                    barrier: mountAnalysis?.barrier
                )
            }

            // 上端過剰クロップ防止セーフティガード（富士山頂・空等のグラデーション領域が台紙と誤認されて削られるのを防止）
            var topBorderEnd = 0
            do {
                let midLX = (cLx0 + cLx1) / 2
                let midRX = (cRx0 + cRx1) / 2
                while topBorderEnd < min(height / 8, 32) {
                    let offL = (topBorderEnd * width + midLX) * 3
                    let offR = (topBorderEnd * width + midRX) * 3
                    let lL = (Double(rgb[offL]) + Double(rgb[offL + 1]) + Double(rgb[offL + 2])) / 3.0
                    let lR = (Double(rgb[offR]) + Double(rgb[offR + 1]) + Double(rgb[offR + 2])) / 3.0
                    if max(lL, lR) <= 35.0 {
                        topBorderEnd += 1
                    } else {
                        break
                    }
                }
                if topBorderEnd > 0 {
                    let safeTop = topBorderEnd + 1
                    let fbLuma = cardLuma ?? 200.0
                    let refRGB = effectiveCardRGB ?? (r: fbLuma, g: fbLuma, b: fbLuma)
                    // topBorderEnd から cLy0 までの間に台紙色が支配的である場合、それは台紙余白なので cLy0 を safeTop に引き上げてはならない
                    func isCardBetween(y0: Int, y1: Int, x: Int) -> Bool {
                        guard y1 > y0 else { return false }
                        var cardCount = 0
                        let total = y1 - y0
                        for y in y0..<y1 {
                            let idx = (y * width + x) * 3
                            let r = Double(rgb[idx]), g = Double(rgb[idx + 1]), b = Double(rgb[idx + 2])
                            let dr = abs(r - refRGB.r)
                            let dg = abs(g - refRGB.g)
                            let db = abs(b - refRGB.b)
                            if max(dr, max(dg, db)) <= 30.0 {
                                cardCount += 1
                            }
                        }
                        return Double(cardCount) / Double(total) >= 0.50
                    }
                    if cLy0 > safeTop + 6 && !isCardBetween(y0: safeTop, y1: cLy0, x: midLX) {
                        let blockedByBarrier = mountAnalysis?.barrier.isMountBarrierRow(
                            normalizedY: CGFloat((safeTop + cLy0) / 2) / CGFloat(max(1, height - 1)),
                            normalizedXRange: 0.15...0.40,
                            threshold: 0.55
                        ) ?? false
                        if !blockedByBarrier { cLy0 = safeTop }
                    }
                    if cRy0 > safeTop + 6 && !isCardBetween(y0: safeTop, y1: cRy0, x: midRX) {
                        let blockedByBarrier = mountAnalysis?.barrier.isMountBarrierRow(
                            normalizedY: CGFloat((safeTop + cRy0) / 2) / CGFloat(max(1, height - 1)),
                            normalizedXRange: 0.60...0.85,
                            threshold: 0.55
                        ) ?? false
                        if !blockedByBarrier { cRy0 = safeTop }
                    }
                }
            }

            // Stage 1/2 外周連結バリアによる上端・下端残留台紙の押し出しガード
            if let analysis = mountAnalysis, analysis.barrier.model.confidence >= 0.25 {
                let barrier = analysis.barrier
                func pushPastBarrier(y0: Int, y1: Int, x0: Int, x1: Int, fromTop: Bool, isRight: Bool) -> Int {
                    if fromTop {
                        let limit = min(y1 - 48, y0 + max(8, Int(Double(height) * 0.10)))
                        var y = y0
                        while y < limit {
                            if Self.isPureMountBarrierRow(
                                rgb: segRGB, width: width, height: height,
                                y: y, x0: x0, x1: x1, isRightSide: false,
                                scanningFromTop: true, cardRGB: effectiveCardRGB, barrier: barrier,
                                minConnRatio: 0.40, minRowConnRatio: 0.15
                            ) {
                                y += 1
                            } else {
                                break
                            }
                        }
                        return y
                    } else {
                        let limit = max(y0 + 48, y1 - max(8, Int(Double(height) * 0.22)))
                        var curY1 = y1
                        while curY1 > limit {
                            let y = curY1 - 1
                            if Self.isPureMountBarrierRow(
                                rgb: segRGB, width: width, height: height,
                                y: y, x0: x0, x1: x1, isRightSide: isRight,
                                scanningFromTop: false, cardRGB: effectiveCardRGB, barrier: barrier,
                                minConnRatio: 0.45, minRowConnRatio: 0.20
                            ) {
                                curY1 = y
                            } else {
                                break
                            }
                        }
                        return curY1
                    }
                }
                cLy0 = pushPastBarrier(y0: cLy0, y1: cLy1, x0: cLx0, x1: cLx1, fromTop: true, isRight: false)
                cRy0 = pushPastBarrier(y0: cRy0, y1: cRy1, x0: cRx0, x1: cRx1, fromTop: true, isRight: false)
                if analysis.barrier.model.confidence >= 0.35 {
                    cLy1 = pushPastBarrier(y0: cLy0, y1: cLy1, x0: cLx0, x1: cLx1, fromTop: false, isRight: false)
                    cRy1 = pushPastBarrier(y0: cRy0, y1: cRy1, x0: cRx0, x1: cRx1, fromTop: false, isRight: true)
                }
            }

            // アーチ頂点精密検出（上部アーチがある場合、中央付近の列で台紙から写真への真の境界Yを検出）
            let isSquareByTwin = (mountAnalysis?.twinWindow.cutType == .square && (mountAnalysis?.twinWindow.fitScore ?? 0) >= 0.50)
            let effectiveHasTopArch = hasTopArch && !(isSquareByTwin && archParams.topRyRatio < 0.14)
            if effectiveHasTopArch, let card = effectiveCardRGB ?? (cardLuma.map { (r: $0, g: $0, b: $0) }) {
                let barrier = mountAnalysis?.barrier
                func detectApexY(x0: Int, x1: Int, currentY0: Int) -> Int {
                    let bw = x1 - x0
                    let midX = (x0 + x1) / 2
                    let scanX0 = max(0, midX - Int(Double(bw) * 0.08))
                    let scanX1 = min(width - 1, midX + Int(Double(bw) * 0.08))
                    guard scanX1 > scanX0 else { return currentY0 }
                    let step = max(1, (scanX1 - scanX0) / 9)
                    var apexYList: [Int] = []
                    let minY = max(topBorderEnd + 4, currentY0 - 14)
                    let maxY = min(height - 10, currentY0 + 35)
                    guard maxY > minY + 8 else { return currentY0 }
                    let runLen = 6
                    for x in stride(from: scanX0, through: scanX1, by: step) {
                        for y in minY..<(maxY - runLen) {
                            var nonCard = 0
                            for k in 0..<runLen {
                                let py = y + k
                                let idx = (py * width + x) * 3
                                let r = Double(rgb[idx]), g = Double(rgb[idx + 1]), b = Double(rgb[idx + 2])
                                let luma = (r + g + b) / 3.0
                                if py <= topBorderEnd + 2 && luma <= 35.0 {
                                    // 画像上端直後のスキャナ黒枠は写真ではない
                                    nonCard = 0
                                    break
                                }
                                // カード外縁の白スキャン余白（低彩度・高輝度）は写真ではない
                                let chroma = max(r, max(g, b)) - min(r, min(g, b))
                                if py < currentY0 && luma >= 232.0 && chroma <= 18.0 {
                                    nonCard = 0
                                    break
                                }
                                if let bMap = barrier, bMap.model.confidence >= 0.25,
                                   bMap.isConnectedBarrierAt(normX: Double(x) / Double(max(1, width - 1)), normY: Double(py) / Double(max(1, height - 1))) {
                                    // Stage 1 外周連結台紙バリア（および外縁ドロップシャドウ）上は写真頂点ではない
                                    nonCard = 0
                                    break
                                }
                                let dr = abs(r - card.r), dg = abs(g - card.g), db = abs(b - card.b)
                                if max(dr, max(dg, db)) > 26.0 {
                                    nonCard += 1
                                }
                            }
                            if nonCard >= runLen - 1 {
                                // y が currentY0 より上にある場合、y+runLen ..< currentY0 の間に台紙帯が挟まっていればカード外縁の誤認なので棄却
                                var hasCardGapBelow = false
                                if y + runLen < currentY0 {
                                    var cardGapCount = 0
                                    let checkEnd = currentY0
                                    let checkStart = y + runLen
                                    for gy in checkStart..<checkEnd {
                                        let gIdx = (gy * width + x) * 3
                                        let dr = abs(Double(rgb[gIdx]) - card.r)
                                        let dg = abs(Double(rgb[gIdx + 1]) - card.g)
                                        let db = abs(Double(rgb[gIdx + 2]) - card.b)
                                        if max(dr, max(dg, db)) <= 24.0 {
                                            cardGapCount += 1
                                        }
                                    }
                                    if cardGapCount >= max(3, (checkEnd - checkStart) / 2) {
                                        hasCardGapBelow = true
                                    }
                                }
                                if !hasCardGapBelow {
                                    apexYList.append(y)
                                    break
                                }
                            }
                        }
                    }
                    if apexYList.count >= 3 {
                        apexYList.sort()
                        return apexYList[apexYList.count / 2]
                    }
                    return currentY0
                }
                let apexL = detectApexY(x0: cLx0, x1: cLx1, currentY0: cLy0)
                let apexR = detectApexY(x0: cRx0, x1: cRx1, currentY0: cRy0)
                if abs(apexL - apexR) >= 4 {
                    let topApex = min(apexL, apexR)
                    cLy0 = topApex
                    cRy0 = topApex
                } else {
                    cLy0 = apexL
                    cRy0 = apexR
                }
            }

            // SAM 2.1（高充填率通過済み）の実上端が、外周台紙バリア外の写真上空を捉えているのに
            // 行統計トリムで下に削られた場合は上端を保護して引き戻す
            if probL != nil {
                let samTopL = max(topBorderEnd, Int(floor(Double(boxL.minY) * invScaleY)))
                if samTopL < cLy0 {
                    let midX = (cLx0 + cLx1) / 2
                    let midY = (samTopL + cLy0) / 2
                    let isBar = mountAnalysis?.barrier.isConnectedBarrierAt(
                        normX: Double(midX) / Double(max(1, width - 1)),
                        normY: Double(midY) / Double(max(1, height - 1))
                    ) ?? false
                    if !isBar {
                        cLy0 = samTopL
                    }
                }
            }
            if probR != nil {
                let samTopR = max(topBorderEnd, Int(floor(Double(boxR.minY) * invScaleY)))
                if samTopR < cRy0 {
                    let midX = (cRx0 + cRx1) / 2
                    let midY = (samTopR + cRy0) / 2
                    let isBar = mountAnalysis?.barrier.isConnectedBarrierAt(
                        normX: Double(midX) / Double(max(1, width - 1)),
                        normY: Double(midY) / Double(max(1, height - 1))
                    ) ?? false
                    if !isBar {
                        cRy0 = samTopR
                    }
                }
            }
            if abs(cLy0 - cRy0) <= max(6, Int(Double(height) * 0.015)) {
                let topSynced = min(cLy0, cRy0)
                cLy0 = topSynced
                cRy0 = topSynced
            }

            // v5 Core ML 信頼領域ガード: RGB 枠補正による過度な枠拡張・移動（カラーチャート巻き込み・台紙噛み等）を防止
            let maxDeltaX = max(8, Int(Double(width) * 0.015))
            let maxDeltaY = max(8, Int(Double(height) * 0.015))
            cLx0 = max(0, min(width, min(max(cLx0, mlLx0 - maxDeltaX), mlLx0 + maxDeltaX)))
            cLx1 = max(0, min(width, min(max(cLx1, mlLx1 - maxDeltaX), mlLx1 + maxDeltaX)))
            cLy0 = max(0, min(height, min(max(cLy0, mlLy0 - maxDeltaY), mlLy0 + maxDeltaY)))
            cLy1 = max(0, min(height, min(max(cLy1, mlLy1 - maxDeltaY), mlLy1 + maxDeltaY)))
            cRx0 = max(0, min(width, min(max(cRx0, mlRx0 - maxDeltaX), mlRx0 + maxDeltaX)))
            cRx1 = max(0, min(width, min(max(cRx1, mlRx1 - maxDeltaX), mlRx1 + maxDeltaX)))
            cRy0 = max(0, min(height, min(max(cRy0, mlRy0 - maxDeltaY), mlRy0 + maxDeltaY)))
            cRy1 = max(0, min(height, min(max(cRy1, mlRy1 - maxDeltaY), mlRy1 + maxDeltaY)))
            if cLx1 > cRx0 {
                let midX = (cLx1 + cRx0) / 2
                cLx1 = midX
                cRx0 = midX
            }

            let lw = cLx1 - cLx0, lh = cLy1 - cLy0
            let rw = cRx1 - cRx0, rh = cRy1 - cRy0
            var cw = min(lw, rw), ch = min(lh, rh)
            guard cw >= max(64, Int(Double(width) * 0.25)),
                  ch >= max(64, Int(Double(height) * 0.40)) else {
                return nil
            }

            // 中央セパレータ（内側エッジ cLx1, cRx0）を基準にして外側の余分な枠を切り落とす
            let startLX = max(0, cLx1 - cw)
            let startLY: Int
            let startRX = min(width - cw, cRx0)
            let startRY: Int
            if hasTopArch {
                // 上部アーチカードではアーチ頂点 (y0) を幾何学的基準として上端揃えにする
                startLY = cLy0
                startRY = cRy0
            } else {
                startLY = cLy0 + (lh - ch) / 2
                startRY = cRy0 + (rh - ch) / 2
            }

            let commonSkewAngle = Self.estimateSkewAngle(maskL: finalMaskL, boxL: boxL, maskR: finalMaskR, boxR: boxR, w: mw, h: mh)
            let centerLX = Double(startLX) + Double(cw) * 0.5
            let centerLY = Double(startLY) + Double(ch) * 0.5
            let centerRX = Double(startRX) + Double(cw) * 0.5
            let centerRY = Double(startRY) + Double(ch) * 0.5

            var fullOutL = cropRotatedRGB(rgb, srcW: width, srcH: height, centerX: centerLX, centerY: centerLY, width: cw, height: ch, angleRad: commonSkewAngle)
            var fullOutR = cropRotatedRGB(rgb, srcW: width, srcH: height, centerX: centerRX, centerY: centerRY, width: cw, height: ch, angleRad: commonSkewAngle)
            var emptyAlphaL: [UInt8] = []
            var emptyAlphaR: [UInt8] = []
            let trimBorderInsets = Self.trimOuterBlackBorders(
                leftRGB: &fullOutL,
                rightRGB: &fullOutR,
                leftAlpha: &emptyAlphaL,
                rightAlpha: &emptyAlphaR,
                width: &cw,
                height: &ch
            )

            // 最終出力の上端に残った数pxの台紙帯を安全に除去
            var appliedTopTrim = 0
            if let cRGB = effectiveCardRGB {
                let cLuma = (cRGB.r + cRGB.g + cRGB.b) / 3.0
                if cLuma >= 95.0 || max(cRGB.r, max(cRGB.g, cRGB.b)) >= 140.0 {
                    let maxTopTrim = min(24, ch / 12)
                    var topTrim = 0
                    let x0 = hasTopArch ? (cw * 2) / 5 : cw / 4
                    let x1 = hasTopArch ? (cw * 3) / 5 : (cw * 3) / 4
                    let colorTol = hasTopArch ? 24.0 : 42.0
                    let reqRate = hasTopArch ? 0.70 : 0.40
                    for y in 0..<maxTopTrim {
                        var matchL = 0, matchR = 0, n = 0
                        let step = max(1, (x1 - x0) / 32)
                        for x in stride(from: x0, to: x1, by: step) {
                            let off = (y * cw + x) * 3
                            let rL = Double(fullOutL[off]), gL = Double(fullOutL[off + 1]), bL = Double(fullOutL[off + 2])
                            let rR = Double(fullOutR[off]), gR = Double(fullOutR[off + 1]), bR = Double(fullOutR[off + 2])
                            let dL = max(abs(rL - cRGB.r), max(abs(gL - cRGB.g), abs(bL - cRGB.b)))
                            let dR = max(abs(rR - cRGB.r), max(abs(gR - cRGB.g), abs(bR - cRGB.b)))
                            if dL <= colorTol { matchL += 1 }
                            if dR <= colorTol { matchR += 1 }
                            n += 1
                        }
                        let rateL = Double(matchL) / Double(max(1, n))
                        let rateR = Double(matchR) / Double(max(1, n))
                        let hit = hasTopArch ? (min(rateL, rateR) >= reqRate) : (max(rateL, rateR) >= reqRate)
                        if hit {
                            topTrim = y + 1
                        } else if y < 4 {
                            continue
                        } else {
                            break
                        }
                    }
                    if topTrim > 0 && ch - topTrim >= 64 {
                        let dropBytes = topTrim * cw * 3
                        fullOutL = Array(fullOutL.dropFirst(dropBytes))
                        fullOutR = Array(fullOutR.dropFirst(dropBytes))
                        ch -= topTrim
                        appliedTopTrim = topTrim
                    }
                }
            }

            // トリム反映後の元カード空間上における最終プリント中心座標
            let cosSkew = cos(commonSkewAngle)
            let sinSkew = sin(commonSkewAngle)
            let uTrimShift = 0.5 * Double(trimBorderInsets.left - trimBorderInsets.right)
            let vTrimShift = 0.5 * Double(trimBorderInsets.top + appliedTopTrim - trimBorderInsets.bottom)
            let dCenterX = uTrimShift * cosSkew - vTrimShift * sinSkew
            let dCenterY = uTrimShift * sinSkew + vTrimShift * cosSkew
            var effCenterLX = centerLX + dCenterX
            var effCenterLY = centerLY + dCenterY
            var effCenterRX = centerRX + dCenterX
            var effCenterRY = centerRY + dCenterY
            var effStartLX = max(0, Int(round(effCenterLX - Double(cw) * 0.5)))
            var effStartLY = max(0, Int(round(effCenterLY - Double(ch) * 0.5)))
            var effStartRX = max(0, Int(round(effCenterRX - Double(cw) * 0.5)))
            var effStartRY = max(0, Int(round(effCenterRY - Double(ch) * 0.5)))

            // フル解像度のコーナー背景色（通常台紙または白/黒抜き背景）から上下の角丸／直角／アーチを独立確定
            let topBgRGB = Self.resolveCornerBackgroundRGB(
                leftRGB: fullOutL, rightRGB: fullOutR, width: cw, height: ch,
                cardRGB: effectiveCardRGB, isTop: true
            )
            let botBgRGB = Self.resolveCornerBackgroundRGB(
                leftRGB: fullOutL, rightRGB: fullOutR, width: cw, height: ch,
                cardRGB: effectiveCardRGB, isTop: false
            )

            // Stage 1 外周連結台紙バリアによる両肩三角領域（幅14%×高さ14%）の一致率評価
            var shoulderBarrier: Double? = nil
            if let barrier = mountAnalysis?.barrier, barrier.model.confidence >= 0.25 {
                let dw = Double(max(1, width - 1))
                let dh = Double(max(1, height - 1))
                let effLY0 = min(height - 2, effStartLY)
                let effRY0 = min(height - 2, effStartRY)
                let effLY1 = min(height - 1, effLY0 + ch)
                let effRY1 = min(height - 1, effRY0 + ch)
                let sL = barrier.shoulderBarrierRatio(
                    normX0: Double(effStartLX) / dw,
                    normX1: Double(effStartLX + cw) / dw,
                    normY0: Double(effLY0) / dh,
                    normY1: Double(effLY1) / dh
                )
                let sR = barrier.shoulderBarrierRatio(
                    normX0: Double(effStartRX) / dw,
                    normX1: Double(effStartRX + cw) / dw,
                    normY0: Double(effRY0) / dh,
                    normY1: Double(effRY1) / dh
                )
                shoulderBarrier = (sL + sR) * 0.5
            }

            let twinArch: (rx: Double, ry: Double, exp: Double)?
            if let twin = mountAnalysis?.twinWindow,
               twin.fitScore >= 0.45 {
                if twin.cutType == .arch {
                    twinArch = (rx: 0.50, ry: Double(twin.archDropRatio), exp: Double(twin.archExponent))
                } else if twin.cutType == .rounded, twin.cornerRadiusRatio >= 0.04 {
                    let r = Double(twin.cornerRadiusRatio)
                    twinArch = (rx: r, ry: r, exp: 2.0)
                } else {
                    twinArch = nil
                }
            } else {
                twinArch = nil
            }

            // 上部コーナー判定・実測（v5 Core ML マスク主導 + RGB 補助）
            let maskTopRx = archParams.topRxRatio
            let maskTopRy = archParams.topRyRatio
            let strongMaskArch = (maskTopRy >= 0.18)
            if let bgT = topBgRGB {
                let topRatios = Self.cornerCardRatiosRGB(leftRGB: fullOutL, rightRGB: fullOutR, width: cw, height: ch, cardRGB: bgT, isTop: true)
                let topRatioOuterAvg = (topRatios[0] + topRatios[1]) * 0.5
                let topAllAvg = topRatios.reduce(0.0, +) * 0.25
                let topSquare = topRatioOuterAvg < 0.30
                let allTopHaveBg = topRatios[0] >= 0.50 && topAllAvg >= 0.70
                let hasShoulderBarrier = (shoulderBarrier ?? 0.0) >= 0.20

                if !strongMaskArch && ((topSquare && !hasShoulderBarrier && twinArch == nil) || (isSquareByTwin && topSquare)) {
                    archParams.topRxRatio = 0.0
                    archParams.topRyRatio = 0.0
                    archParams.topArchExp = 2.0
                } else if let measured = Self.measureOuterCornerArchShapeRGB(leftRGB: fullOutL, rightRGB: fullOutR, width: cw, height: ch, cardRGB: bgT, isTop: true) {
                    if measured.ryRatio <= 0.46 {
                        let needsBarrierGuard = measured.ryRatio > 0.25
                        let barrierOK: Bool
                        if let sb = shoulderBarrier {
                            barrierOK = (sb >= 0.20) || (allTopHaveBg && topRatioOuterAvg >= 0.70) || (topRatioOuterAvg >= 0.65 && topAllAvg >= 0.55)
                        } else {
                            barrierOK = (measured.ryRatio <= 0.28) || (allTopHaveBg && topRatioOuterAvg >= 0.60)
                        }
                        if !needsBarrierGuard || barrierOK {
                            if maskTopRy >= 0.08 {
                                let blendedRy = min(0.45, max(0.08, maskTopRy * 0.75 + min(0.45, measured.ryRatio) * 0.25))
                                archParams.topRyRatio = blendedRy
                                archParams.topRxRatio = min(0.50, max(0.10, blendedRy * 1.35))
                            } else {
                                archParams.topRxRatio = min(0.50, measured.rxRatio)
                                archParams.topRyRatio = min(0.45, measured.ryRatio)
                            }
                            archParams.topArchExp = max(2.0, min(3.5, measured.exp))
                            if maskTopRy < 0.08, let tw = twinArch, (shoulderBarrier == nil || shoulderBarrier! >= 0.18) {
                                if tw.ry > archParams.topRyRatio {
                                    archParams.topRyRatio = min(0.45, max(archParams.topRyRatio, tw.ry))
                                }
                                if archParams.topRyRatio >= 0.18 && archParams.topRxRatio < 0.45 && tw.rx >= 0.45 {
                                    archParams.topRxRatio = 0.50
                                    archParams.topArchExp = max(2.0, min(3.5, tw.exp))
                                }
                            }
                        } else if strongMaskArch {
                            archParams.topRxRatio = maskTopRx
                            archParams.topRyRatio = maskTopRy
                            archParams.topArchExp = 2.0
                        } else {
                            archParams.topRxRatio = 0.0
                            archParams.topRyRatio = 0.0
                            archParams.topArchExp = 2.0
                        }
                    } else if strongMaskArch {
                        archParams.topRxRatio = maskTopRx
                        archParams.topRyRatio = maskTopRy
                        archParams.topArchExp = 2.0
                    } else {
                        archParams.topRxRatio = 0.0
                        archParams.topRyRatio = 0.0
                        archParams.topArchExp = 2.0
                    }
                } else if let tw = twinArch, hasShoulderBarrier {
                    archParams.topRxRatio = min(0.50, tw.rx)
                    archParams.topRyRatio = min(0.45, max(0.08, tw.ry))
                    archParams.topArchExp = max(2.0, min(3.5, tw.exp))
                } else if !strongMaskArch && ((isSquareByTwin && !allTopHaveBg) || (!allTopHaveBg && archParams.topRyRatio < 0.24)) {
                    archParams.topRxRatio = 0.0
                    archParams.topRyRatio = 0.0
                    archParams.topArchExp = 2.0
                }
            } else if let tw = twinArch, (shoulderBarrier ?? 0.0) >= 0.22 {
                archParams.topRxRatio = min(0.50, tw.rx)
                archParams.topRyRatio = min(0.45, max(0.08, tw.ry))
                archParams.topArchExp = max(2.0, min(3.5, tw.exp))
            }

            // 下部コーナー判定・実測
            let hasUpperArch = (archParams.topRxRatio >= 0.15 && archParams.topRyRatio >= 0.08)
            if let bgB = botBgRGB {
                let botRatios = Self.cornerCardRatiosRGB(leftRGB: fullOutL, rightRGB: fullOutR, width: cw, height: ch, cardRGB: bgB, isTop: false)
                let botOuterMin = min(botRatios[0], botRatios[1])
                let botOuterMean = (botRatios[0] + botRatios[1]) * 0.5
                let botAllMean = botRatios.reduce(0.0, +) * 0.25
                if hasUpperArch {
                    // 深いドームアーチ (topRyRatio >= 0.34) は下部が必ず90度直角（明るい床を台紙と誤認するのを防ぐ）
                    let hasSymmetricBotRound = (archParams.topRyRatio < 0.34 && botOuterMin >= 0.40 && botOuterMean >= 0.52 && botAllMean >= 0.45)
                    if hasSymmetricBotRound,
                       let measured = Self.measureOuterCornerArchShapeRGB(leftRGB: fullOutL, rightRGB: fullOutR, width: cw, height: ch, cardRGB: bgB, isTop: false),
                       measured.rxRatio >= 0.06 && measured.ryRatio >= 0.05 {
                        archParams.botRxRatio = min(0.26, measured.rxRatio)
                        archParams.botRyRatio = min(0.22, measured.ryRatio)
                    } else {
                        archParams.botRxRatio = 0.0
                        archParams.botRyRatio = 0.0
                    }
                } else {
                    // 上部が矩形（アーチなし）のカードは下部も90度直角を維持
                    archParams.botRxRatio = 0.0
                    archParams.botRyRatio = 0.0
                }
            } else {
                archParams.botRxRatio = 0.0
                archParams.botRyRatio = 0.0
            }

            let finalTopRx = (archParams.topRxRatio < 0.03 || archParams.topRyRatio < 0.03) ? 0.0 : min(0.50, archParams.topRxRatio)
            let finalTopRy = (archParams.topRxRatio < 0.03 || archParams.topRyRatio < 0.03) ? 0.0 : min(0.45, archParams.topRyRatio)
            let finalBotRx = (archParams.botRxRatio < 0.04 || archParams.botRyRatio < 0.04) ? 0.0 : min(0.26, archParams.botRxRatio)
            let finalBotRy = (archParams.botRxRatio < 0.04 || archParams.botRyRatio < 0.04) ? 0.0 : min(0.22, archParams.botRyRatio)
            let finalTopExp = max(2.0, min(3.5, archParams.topArchExp))
            archParams = ArchShapeParams(
                topRxRatio: finalTopRx,
                topRyRatio: finalTopRy,
                botRxRatio: finalBotRx,
                botRyRatio: finalBotRy,
                topArchExp: finalTopExp
            )

            // 適応的内側インセット（ベース安全マージン + 4辺独立の台紙/黒縁残存スキャン）
            let adaptiveInsets = Self.computeAdaptiveBorderInsets(
                leftRGB: fullOutL,
                rightRGB: fullOutR,
                width: cw,
                height: ch,
                archParams: archParams,
                cardRGB: effectiveCardRGB,
                cardLuma: cardLuma
            )
            let newCW = cw - adaptiveInsets.left - adaptiveInsets.right
            let newCH = ch - adaptiveInsets.top - adaptiveInsets.bottom
            if (adaptiveInsets.top > 0 || adaptiveInsets.bottom > 0 || adaptiveInsets.left > 0 || adaptiveInsets.right > 0),
               newCW >= 64, newCH >= 64 {
                fullOutL = Self.cropRGBSubrect(
                    fullOutL, width: cw, height: ch,
                    top: adaptiveInsets.top, bottom: adaptiveInsets.bottom,
                    left: adaptiveInsets.left, right: adaptiveInsets.right
                )
                fullOutR = Self.cropRGBSubrect(
                    fullOutR, width: cw, height: ch,
                    top: adaptiveInsets.top, bottom: adaptiveInsets.bottom,
                    left: adaptiveInsets.left, right: adaptiveInsets.right
                )
                cw = newCW
                ch = newCH

                let uInShift = 0.5 * Double(adaptiveInsets.left - adaptiveInsets.right)
                let vInShift = 0.5 * Double(adaptiveInsets.top - adaptiveInsets.bottom)
                let dInX = uInShift * cosSkew - vInShift * sinSkew
                let dInY = uInShift * sinSkew + vInShift * cosSkew
                effCenterLX += dInX
                effCenterLY += dInY
                effCenterRX += dInX
                effCenterRY += dInY
                effStartLX = max(0, Int(round(effCenterLX - Double(cw) * 0.5)))
                effStartLY = max(0, Int(round(effCenterLY - Double(ch) * 0.5)))
                effStartRX = max(0, Int(round(effCenterRX - Double(cw) * 0.5)))
                effStartRY = max(0, Int(round(effCenterRY - Double(ch) * 0.5)))
            }

            // Step 1（案1・幾何学的実輪郭正則化 ＋ ワープ前 GPU 4 ステップ仕上げ）:
            // 実測アーチパラメータに基づき元カード空間 (width × height) 上に滑らかな実輪郭確率マップを生成し、
            // ワープ前の元カード画像 segRGB のエッジに対して MPSImageGuidedFilter -> CIMorphologyMinimum -> CIGaussianBlur を適用後、
            // 写真 RGB と完全同一の切り出し座標・回転角でアルファマスクを切り出す。
            let geomProbL = Self.buildCardSpaceGeometricProbMask(
                cardWidth: width, cardHeight: height,
                centerX: effCenterLX, centerY: effCenterLY,
                boxWidth: cw, boxHeight: ch,
                angleRad: commonSkewAngle,
                archParams: archParams
            )
            let geomProbR = Self.buildCardSpaceGeometricProbMask(
                cardWidth: width, cardHeight: height,
                centerX: effCenterRX, centerY: effCenterRY,
                boxWidth: cw, boxHeight: ch,
                angleRad: commonSkewAngle,
                archParams: archParams
            )
            var fullAlphaL: [UInt8] = []
            var fullAlphaR: [UInt8] = []
            DispatchQueue.concurrentPerform(iterations: 2) { side in
                if side == 0 {
                    fullAlphaL = StereoCardMaskRefiner.shared.refineMask(
                        probMask: geomProbL, maskWidth: width, maskHeight: height,
                        guideRGB: segRGB, width: width, height: height,
                        guidedKernelDiameter: 5
                    )
                } else {
                    fullAlphaR = StereoCardMaskRefiner.shared.refineMask(
                        probMask: geomProbR, maskWidth: width, maskHeight: height,
                        guideRGB: segRGB, width: width, height: height,
                        guidedKernelDiameter: 5
                    )
                }
            }
            let outAlphaL = Self.cropRotatedMask8(
                fullAlphaL, srcW: width, srcH: height,
                centerX: effCenterLX, centerY: effCenterLY,
                width: cw, height: ch, angleRad: commonSkewAngle
            )
            let outAlphaR = Self.cropRotatedMask8(
                fullAlphaR, srcW: width, srcH: height,
                centerX: effCenterRX, centerY: effCenterRY,
                width: cw, height: ch, angleRad: commonSkewAngle
            )

            // 案1（実輪郭尊重）＋ 安全エッジパディング：
            // 広範囲ぼかし塗りつぶしは一切行わず、マスク外側 5px だけを写真境界色でパディングして Lanczos-3 の台紙滲みを防ぐ。
            let totalOutPx = max(1, cw * ch)
            let activeL = outAlphaL.reduce(0) { $0 + ($1 >= 128 ? 1 : 0) }
            let activeR = outAlphaR.reduce(0) { $0 + ($1 >= 128 ? 1 : 0) }
            let hasValidAlphaMasks = (Double(activeL) / Double(totalOutPx) >= 0.35) && (Double(activeR) / Double(totalOutPx) >= 0.35)

            if hasValidAlphaMasks {
                Self.extendBoundaryColorsOutsideMask(rgb: &fullOutL, alpha: outAlphaL, width: cw, height: ch, radius: 5)
                Self.extendBoundaryColorsOutsideMask(rgb: &fullOutR, alpha: outAlphaR, width: cw, height: ch, radius: 5)
            }

            let sampledU8: (r: UInt8, g: UInt8, b: UInt8)
            if let c = effectiveCardRGB {
                sampledU8 = (
                    UInt8(max(0, min(255, Int(c.r.rounded())))),
                    UInt8(max(0, min(255, Int(c.g.rounded())))),
                    UInt8(max(0, min(255, Int(c.b.rounded()))))
                )
            } else {
                let lumaU8 = UInt8(max(0, min(255, Int((cardLuma ?? 195.0).rounded()))))
                sampledU8 = (lumaU8, lumaU8, lumaU8)
            }

            let finalUnmaskedAlphaL = hasValidAlphaMasks ? outAlphaL : [UInt8](repeating: 255, count: cw * ch)
            let finalUnmaskedAlphaR = hasValidAlphaMasks ? outAlphaR : [UInt8](repeating: 255, count: cw * ch)

            let mountCtx = OriginalCardMountContext(
                cardRGB: rgb,
                cardWidth: width,
                cardHeight: height,
                leftBox: (x0: effStartLX, y0: effStartLY, x1: effStartLX + cw, y1: effStartLY + ch),
                rightBox: (x0: effStartRX, y0: effStartRY, x1: effStartRX + cw, y1: effStartRY + ch),
                maskL: finalMaskL,
                maskR: finalMaskR,
                maskWidth: mw,
                maskHeight: mh,
                rawSegMaskL: finalMaskL,
                rawSegMaskR: finalMaskR,
                rawSegMaskWidth: mw,
                rawSegMaskHeight: mh,
                skewAngleRad: commonSkewAngle,
                autoDeskewAngleRad: (mountAnalysis?.deskew.hasScanMargin == true) ? (mountAnalysis?.deskew.skewAngleRad ?? 0.0) : 0.0,
                sampledCardRGB: sampledU8,
                archParams: archParams,
                unmaskedLeftRGB: fullOutL,
                unmaskedRightRGB: fullOutR,
                unmaskedAlphaL: finalUnmaskedAlphaL,
                unmaskedAlphaR: finalUnmaskedAlphaR,
                unmaskedWidth: cw,
                unmaskedHeight: ch,
                cardLuma: cardLuma
            )
            lock.lock()
            latestArchParams = archParams
            latestMountContext = mountCtx
            latestFullCardAlphaL = fullAlphaL
            latestFullCardAlphaR = fullAlphaR
            lock.unlock()

            if mode == .keepArchBlack {
                if hasValidAlphaMasks {
                    Self.applyAlphaMaskBlack(&fullOutL, alpha: outAlphaL, width: cw, height: ch)
                    Self.applyAlphaMaskBlack(&fullOutR, alpha: outAlphaR, width: cw, height: ch)
                } else {
                    Self.applyParametricArchMask(&fullOutL, width: cw, height: ch, params: archParams, extraInsetRatio: 0.004)
                    Self.applyParametricArchMask(&fullOutR, width: cw, height: ch, params: archParams, extraInsetRatio: 0.004)
                }

                return StereoCardCropper.CropResult(leftRGB: fullOutL, rightRGB: fullOutR, width: cw, height: ch, detectedCard: true, preservedArch: true)
            } else {
                let inscribed = Self.cropPairToInscribedRectIfNeeded(
                    leftRGB: fullOutL,
                    rightRGB: fullOutR,
                    alphaL: outAlphaL,
                    alphaR: outAlphaR,
                    width: cw,
                    height: ch,
                    hasValidAlphaMasks: hasValidAlphaMasks
                )
                return StereoCardCropper.CropResult(
                    leftRGB: inscribed.leftRGB,
                    rightRGB: inscribed.rightRGB,
                    width: inscribed.width,
                    height: inscribed.height,
                    detectedCard: true,
                    preservedArch: false
                )
            }
    }

}
