import AppKit
import CoreGraphics
import CoreML
import CoreText
import Foundation
import StereoCore
import StereoStudioCore
import Vision

extension StereoCardSegmenter {
    // MARK: - Helpers

    struct IntBox { var minX, minY, maxX, maxY: Int }

    /// 指定された元解像度行 y が Stage 1 外周連結台紙バリアかつ非写真の平坦台紙帯と一致するかを判定
    static func isPureMountBarrierRow(
        rgb: [UInt8],
        width: Int,
        height: Int,
        y: Int,
        x0: Int,
        x1: Int,
        isRightSide: Bool,
        scanningFromTop: Bool,
        cardRGB: (r: Double, g: Double, b: Double)?,
        barrier: MountBarrierMap,
        minConnRatio: Double,
        minRowConnRatio: Double
    ) -> Bool {
        guard y >= 0, y < height, rgb.count >= width * height * 3 else { return false }
        let bw = x1 - x0
        let sxStart = min(width - 1, max(0, x0 + bw / 8))
        let sxEnd = min(width - 1, max(sxStart, x0 + (isRightSide ? (bw * 65) / 100 : (bw * 7) / 8)))
        guard sxEnd > sxStart + 8 else { return false }

        let ny = Double(y) / Double(max(1, height - 1))
        let yAdj = scanningFromTop ? min(height - 1, y + 2) : max(0, y - 2)
        var nonCardCnt = 0, sampleTot = 0
        var lumaSum = 0.0, lumaSq = 0.0
        for sx in stride(from: sxStart, through: sxEnd, by: max(1, (sxEnd - sxStart) / 36)) {
            let nx = Double(sx) / Double(max(1, width - 1))
            if barrier.isConnectedBarrierAt(normX: nx, normY: ny) {
                continue
            }
            let idx = (y * width + sx) * 3
            let r = Double(rgb[idx]), g = Double(rgb[idx + 1]), b = Double(rgb[idx + 2])
            let l = (r + g + b) / 3.0
            let idxR = (y * width + min(width - 1, sx + 2)) * 3
            let lR = (Double(rgb[idxR]) + Double(rgb[idxR + 1]) + Double(rgb[idxR + 2])) / 3.0
            let idxA = (yAdj * width + sx) * 3
            let lA = (Double(rgb[idxA]) + Double(rgb[idxA + 1]) + Double(rgb[idxA + 2])) / 3.0
            lumaSum += l; lumaSq += l * l
            sampleTot += 1
            if abs(l - lR) >= 12.0 || abs(l - lA) >= 12.0 {
                nonCardCnt += 1
            } else if let cRGB = cardRGB {
                let dr = abs(r - cRGB.r), dg = abs(g - cRGB.g), db = abs(b - cRGB.b)
                if max(dr, max(dg, db)) > 20.0 {
                    nonCardCnt += 1
                }
            }
        }
        if sampleTot >= 4 {
            let meanL = lumaSum / Double(sampleTot)
            let rowStd = sqrt(max(0.0, lumaSq / Double(sampleTot) - meanL * meanL))
            if rowStd >= 10.5 || Double(nonCardCnt) / Double(sampleTot) >= 0.18 {
                return false
            }
        }

        let midS = min(width - 1, max(0, x0 + bw / 4))
        let midE = min(width - 1, max(midS, x0 + (isRightSide ? (bw * 2) / 3 : (bw * 3) / 4)))
        var connCnt = 0, tot = 0
        for sx in stride(from: midS, through: midE, by: max(1, (midE - midS) / 24)) {
            tot += 1
            if barrier.isConnectedBarrierAt(normX: Double(sx) / Double(max(1, width - 1)), normY: ny) {
                connCnt += 1
            }
        }
        let connRatio = Double(connCnt) / Double(max(1, tot))
        let nx0 = CGFloat(midS) / CGFloat(max(1, width - 1))
        let nx1 = CGFloat(midE) / CGFloat(max(1, width - 1))
        let rowBarrier = barrier.isMountBarrierRow(
            normalizedY: CGFloat(ny),
            normalizedXRange: min(nx0, nx1)...max(nx0, nx1),
            threshold: 0.45
        )
        return connRatio >= minConnRatio || (rowBarrier && connRatio >= minRowConnRatio)
    }

    /// マスク座標のボックスをフル解像度に変換して上下端を補正し、マスク座標へ戻す
    func refineVerticalBoundsInMask(
        rgb: [UInt8], srcW: Int, srcH: Int,
        boxL: inout IntBox, boxR: inout IntBox,
        maskW: Int, maskH: Int
    ) {
        guard maskW >= 16, maskH >= 16 else { return }
        func toSrc(_ b: IntBox) -> (Int, Int, Int, Int) {
            (b.minX * srcW / maskW, (b.maxX + 1) * srcW / maskW, b.minY * srcH / maskH, (b.maxY + 1) * srcH / maskH - 1)
        }
        let (vl, vr) = refineVerticalBoundsPair(rgb: rgb, srcW: srcW, srcH: srcH, left: toSrc(boxL), right: toSrc(boxR))
        boxL.minY = max(0, vl.y0 * maskH / srcH)
        boxL.maxY = min(maskH - 1, vl.y1 * maskH / srcH)
        boxR.minY = max(0, vr.y0 * maskH / srcH)
        boxR.maxY = min(maskH - 1, vr.y1 * maskH / srcH)
    }

    /// 左右の写真窓それぞれについて上下端を補正し、左右で一致した補正のみ採用する
    /// （左右窓は同じ高さに印刷されるため、片側だけ大きく動く補正は誤検出とみなす）
    func refineVerticalBoundsPair(
        rgb: [UInt8], srcW: Int, srcH: Int,
        left: (x0: Int, x1: Int, y0: Int, y1: Int),
        right: (x0: Int, x1: Int, y0: Int, y1: Int)
    ) -> (left: (y0: Int, y1: Int), right: (y0: Int, y1: Int)) {
        var l = refineVerticalBounds(rgb: rgb, srcW: srcW, srcH: srcH, x0: left.x0, x1: left.x1, y0Guess: left.y0, y1Guess: left.y1)
        var r = refineVerticalBounds(rgb: rgb, srcW: srcW, srcH: srcH, x0: right.x0, x1: right.x1, y0Guess: right.y0, y1Guess: right.y1)
        let tol = max(2, Int(Double(srcH) * 0.02))
        if abs(l.y0 - r.y0) > tol { l.y0 = left.y0; r.y0 = right.y0 }
        if abs(l.y1 - r.y1) > tol { l.y1 = left.y1; r.y1 = right.y1 }
        return (l, r)
    }

    /// 写真窓中央 40% 幅の行統計（平均・標準偏差）から、写真と台紙帯（均一な行の連続）の上下境界を求める。
    /// - スキャナ背景（画像端から続く均一行）は台紙と区別して除外
    /// - 縮小は最大 5%、拡張は「台紙より十分暗い領域（宇宙・夜空）」を取り戻す場合のみ許可
    func refineVerticalBounds(
        rgb: [UInt8], srcW: Int, srcH: Int,
        x0: Int, x1: Int, y0Guess: Int, y1Guess: Int
    ) -> (y0: Int, y1: Int) {
        let H = srcH
        let y0g = min(max(0, y0Guess), H - 1)
        let y1g = min(max(0, y1Guess), H - 1)
        guard srcW >= 64, H >= 64, x1 - x0 >= 32, y1g > y0g + 32, rgb.count >= srcW * H * 3 else {
            return (y0g, y1g)
        }
        let bw = x1 - x0
        let cx0 = max(0, x0 + Int(Double(bw) * 0.30))
        let cx1 = min(srcW, x1 - Int(Double(bw) * 0.30))
        guard cx1 > cx0 + 4 else { return (y0g, y1g) }
        let step = max(1, (cx1 - cx0) / 96)

        var mean = [Double](repeating: 0, count: H)
        var std = [Double](repeating: 0, count: H)
        rgb.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for y in 0..<H {
                let row = y * srcW * 3
                var s = 0.0, sq = 0.0, n = 0.0
                var x = cx0
                while x < cx1 {
                    let i = row + x * 3
                    let v = (Double(base[i]) + Double(base[i + 1]) + Double(base[i + 2])) / 3.0
                    s += v; sq += v * v; n += 1
                    x += step
                }
                let m = s / max(1, n)
                mean[y] = m
                std[y] = sqrt(max(0, sq / max(1, n) - m * m))
            }
        }

        func median(_ a: ArraySlice<Double>) -> Double {
            let s = a.sorted()
            return s.isEmpty ? 0 : s[s.count / 2]
        }

        // 画像端から続くスキャナ背景の範囲
        func bgExtent(fromTop: Bool) -> (last: Int, ref: Double) {
            let e = fromTop ? 0 : H - 1
            let ref = mean[e]
            var last = e
            let seq: [Int] = fromTop ? Array(0..<H) : Array((0..<H).reversed())
            for y in seq {
                if abs(mean[y] - ref) < 12 && std[y] <= 12 { last = y } else { break }
            }
            return (last, ref)
        }
        func cardRef(_ lo: Int, _ hi: Int, bgRef: Double) -> Double? {
            let a = max(0, lo), b = min(H, hi)
            guard b - a >= 2 else { return nil }
            guard median(std[a..<b]) <= 10 else { return nil }
            let r = median(mean[a..<b])
            return abs(r - bgRef) >= 20 ? r : nil
        }

        let (topBg, topBgRef) = bgExtent(fromTop: true)
        let (botBg, botBgRef) = bgExtent(fromTop: false)
        let refB = cardRef(botBg - Int(Double(H) * 0.03), botBg - Int(Double(H) * 0.005), bgRef: botBgRef)
        let rawRefT = cardRef(topBg + Int(Double(H) * 0.005), topBg + Int(Double(H) * 0.02), bgRef: topBgRef)

        // 上端台紙 refT の厳格な整合性検証:
        // ステレオカード台紙は同素材のため、下端台紙 refB との整合性がある場合のみ上端台紙として認定。
        // 下端台紙がない場合や明色（空・天井の誤認防止）の場合は台紙とみなさない。
        let refT: Double?
        if let rawT = rawRefT {
            if let b = refB {
                refT = abs(rawT - b) <= 25.0 ? rawT : nil
            } else {
                lock.lock()
                let prevCard = latestCardLuma
                lock.unlock()
                if let pc = prevCard, abs(rawT - pc) <= 20.0, rawT < 175.0 {
                    refT = rawT
                } else {
                    refT = nil
                }
            }
        } else {
            refT = nil
        }

        if let r = refB ?? refT {
            lock.lock()
            latestCardLuma = r
            lock.unlock()
        }

        let k = max(3, Int(Double(H) * 0.006))
        let win = Int(Double(H) * 0.12)
        let shrink = Int(Double(H) * 0.05)
        let cy = (y0g + y1g) / 2
        var ny0 = y0g, ny1 = y1g

        if let ref = refB {
            func isCard(_ y: Int) -> Bool { std[y] <= 10 && abs(mean[y] - ref) <= 14 }
            let from = max(cy, y1g - win)
            let to = min(H - k, y1g + win)
            if to > from {
                for y in from..<to {
                    if y >= botBg { ny1 = y - 2; break }
                    if (0..<k).allSatisfy({ isCard(y + $0) }) { ny1 = y - 1; break }
                }
            }
            if ny1 < y1g - shrink { ny1 = y1g }
        }

        // 上端の台紙トリミングは、上端に真の台紙（refT）が検証・確認された場合のみ実施
        // （下端台紙 refB しかない場合に、その色で上端の空を誤トリムするのを防止）
        if let ref = refT {
            func isCard(_ y: Int) -> Bool { std[y] <= 10 && abs(mean[y] - ref) <= 14 }
            let from = min(cy, y0g + win)
            let to = max(k, y0g - win)
            if from > to {
                for y in stride(from: from, to: to, by: -1) {
                    if y <= topBg { ny0 = y + 2; break }
                    if (0..<k).allSatisfy({ isCard(y - $0) }) { ny0 = y + 1; break }
                }
            }
            if ny0 > y0g + shrink { ny0 = y0g }
            if ny0 < y0g - 2 && median(mean[ny0..<y0g]) > ref - 25 { ny0 = y0g }
        }

        guard ny1 > ny0 + 32 else { return (y0g, y1g) }
        return (ny0, ny1)
    }

    /// 上下端 4% 以内にある均一な台紙帯の水平境界線を検出してトリミング
    func trimHorizontalCardBorders(
        rgb: [UInt8],
        srcW: Int,
        srcH: Int,
        x0: Int,
        x1: Int,
        y0: inout Int,
        y1: inout Int
    ) {
        let bw = x1 - x0
        let bh = y1 - y0
        guard bw >= 64, bh >= 64 else { return }
        let sx0 = x0 + Int(Double(bw) * 0.25)
        let sx1 = x1 - Int(Double(bw) * 0.25)
        let step = max(1, (sx1 - sx0) / 64)
        let maxScan = max(6, Int(Double(bh) * 0.028))
        let outerOffset = max(6, Int(Double(srcH) * 0.015))

        func rowStats(_ y: Int) -> (mean: Double, std: Double) {
            let cy = min(srcH - 1, max(0, y))
            let rowOff = cy * srcW * 3
            var sum = 0.0
            var sumSq = 0.0
            var n = 0
            var x = sx0
            while x < sx1 {
                let idx = rowOff + x * 3
                let luma = (Double(rgb[idx]) + Double(rgb[idx + 1]) + Double(rgb[idx + 2])) / 3.0
                sum += luma
                sumSq += luma * luma
                n += 1
                x += step
            }
            guard n > 0 else { return (0, 255) }
            let mean = sum / Double(n)
            let variance = max(0.0, sumSq / Double(n) - mean * mean)
            return (mean, sqrt(variance))
        }

        // 下端スキャン: 外側(y1+outerOffset)の台紙輝度と一致し、かつ写真本体との間に段差がある水平境界のみトリミング
        // （上端はアーチ頂点がカード外周の黒余白に近く、宇宙を誤検出しやすいため下端のみ対象）
        let cardBot = rowStats(y1 + outerOffset)
        var newY1 = y1
        for dy in 1...maxScan {
            let y = y1 - dy
            let stOuter = rowStats(y)
            let stNext = rowStats(y - 3)
            if stOuter.std <= 14.0
                && abs(stOuter.mean - cardBot.mean) <= 18.0
                && abs(stOuter.mean - stNext.mean) >= 18.0 {
                newY1 = max(y0 + 32, y - 1)
            }
        }
        y1 = newY1
    }

    /// U-Net / SAM が明るい天井や空などの写真上部を過小予測した場合に、
    /// フル解像度 RGB・左右中腹テクスチャ・Stage 1 外周連結台紙バリアから写真本体の物理上端境界まで安全に外側（上方向）へ復元する
    static func recoverOvercroppedTopEdgeRGB(
        rgb: [UInt8],
        srcW: Int,
        srcH: Int,
        cLx0: Int, cLx1: Int, cLy0: inout Int, cLy1: Int,
        cRx0: Int, cRx1: Int, cRy0: inout Int, cRy1: Int,
        cardRGB: (r: Double, g: Double, b: Double),
        barrier: MountBarrierMap? = nil
    ) {
        guard srcW >= 64, srcH >= 64, rgb.count >= srcW * srcH * 3 else { return }
        let cLuma = (cardRGB.r + cardRGB.g + cardRGB.b) / 3.0
        let hasValidBarrier = (barrier != nil && barrier!.model.confidence >= 0.25)

        // 画像最上端 (y = 1) でスキャナ背景を判定
        let scanX0 = srcW / 4
        let scanX1 = srcW * 3 / 4
        let scanStep = max(1, (scanX1 - scanX0) / 64)
        var sr = 0.0, sg = 0.0, sb = 0.0, slSq = 0.0
        var scanCount = 0
        rgb.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            let rowOff = min(srcH - 1, 1) * srcW * 3
            var x = scanX0
            while x < scanX1 && scanCount < 64 {
                let i = rowOff + x * 3
                let r = Double(base[i]), g = Double(base[i + 1]), b = Double(base[i + 2])
                let luma = (r + g + b) / 3.0
                sr += r; sg += g; sb += b
                slSq += luma * luma
                scanCount += 1
                x += scanStep
            }
        }
        let topMeanR = scanCount > 0 ? sr / Double(scanCount) : 0.0
        let topMeanG = scanCount > 0 ? sg / Double(scanCount) : 0.0
        let topMeanB = scanCount > 0 ? sb / Double(scanCount) : 0.0
        let topLuma = (topMeanR + topMeanG + topMeanB) / 3.0
        let topStd = scanCount > 0 ? sqrt(max(0.0, slSq / Double(scanCount) - topLuma * topLuma)) : 255.0
        let hasWhiteScan = (scanCount > 0 && topStd <= 14.0 && topLuma >= 218.0)
        let hasBlackScan = (scanCount > 0 && topStd <= 14.0 && topLuma <= 35.0)

        func centerBarrierRatio(y: Int, sx0: Int, sx1: Int) -> Double {
            guard hasValidBarrier, let b = barrier, sx1 > sx0 else { return 0.0 }
            let normY = Double(min(srcH - 1, max(0, y))) / Double(max(1, srcH - 1))
            let step = max(1, (sx1 - sx0) / 24)
            var hit = 0, tot = 0
            var x = sx0
            while x < sx1 {
                let normX = Double(x) / Double(max(1, srcW - 1))
                if b.isConnectedBarrierAt(normX: normX, normY: normY) { hit += 1 }
                tot += 1
                x += step
            }
            return tot > 0 ? Double(hit) / Double(tot) : 0.0
        }

        func recoverSide(x0: Int, x1: Int, y0: Int, y1: Int) -> Int {
            let bw = x1 - x0
            let bh = y1 - y0
            guard bw >= 48, bh >= 64, y0 >= 4 else { return y0 }
            let sx0 = max(0, x0 + bw / 4)
            let sx1 = min(srcW, x1 - bw / 4)
            guard sx1 > sx0 + 4 else { return y0 }

            let wingL0 = max(0, x0 + Int(Double(bw) * 0.12))
            let wingL1 = min(srcW, x0 + Int(Double(bw) * 0.32))
            let wingR0 = max(0, x1 - Int(Double(bw) * 0.32))
            let wingR1 = min(srcW, x1 - Int(Double(bw) * 0.12))

            func analyzeBand(_ y: Int, bx0: Int, bx1: Int, skipBarrier: Bool) -> (bgRatio: Double, darkRatio: Double, distCard: Double, meanLuma: Double, std: Double, scanMatch: Bool, samples: Int) {
                guard bx1 > bx0 else { return (1.0, 0.0, 0.0, cLuma, 0.0, false, 0) }
                let cy = min(srcH - 1, max(0, y))
                let rowOff = cy * srcW * 3
                let normY = Double(cy) / Double(max(1, srcH - 1))
                let step = max(1, (bx1 - bx0) / 36)
                var rSum = 0.0, gSum = 0.0, bSum = 0.0, lSq = 0.0
                var bgCnt = 0, darkCnt = 0, n = 0
                rgb.withUnsafeBufferPointer { ptr in
                    guard let base = ptr.baseAddress else { return }
                    var x = bx0
                    while x < bx1 {
                        if skipBarrier, hasValidBarrier, let bMap = barrier,
                           bMap.isConnectedBarrierAt(normX: Double(x) / Double(max(1, srcW - 1)), normY: normY) {
                            x += step
                            continue
                        }
                        let i = rowOff + x * 3
                        let r = Double(base[i]), g = Double(base[i + 1]), b = Double(base[i + 2])
                        let luma = (r + g + b) / 3.0
                        rSum += r; gSum += g; bSum += b; lSq += luma * luma
                        if max(abs(r - cardRGB.r), max(abs(g - cardRGB.g), abs(b - cardRGB.b))) <= 26.0 {
                            bgCnt += 1
                        }
                        if luma <= 85.0 {
                            darkCnt += 1
                        }
                        n += 1
                        x += step
                    }
                }
                guard n > 0 else { return (1.0, 0.0, 0.0, cLuma, 0.0, false, 0) }
                let mr = rSum / Double(n), mg = gSum / Double(n), mb = bSum / Double(n)
                let ml = (mr + mg + mb) / 3.0
                let std = sqrt(max(0.0, lSq / Double(n) - ml * ml))
                let dist = sqrt(pow(mr - cardRGB.r, 2) + pow(mg - cardRGB.g, 2) + pow(mb - cardRGB.b, 2))
                let maxDiffTop = max(abs(mr - topMeanR), max(abs(mg - topMeanG), abs(mb - topMeanB)))
                let scanMatch = (hasWhiteScan && (ml >= 212.0 || maxDiffTop <= 28.0))
                    || (hasBlackScan && (ml <= 38.0 || maxDiffTop <= 28.0))
                return (Double(bgCnt) / Double(n), Double(darkCnt) / Double(n), dist, ml, std, scanMatch, n)
            }

            let maxExpand = min(Int(Double(bh) * 0.24), Int(Double(srcH) * 0.22))
            let limitY = max(0, y0 - maxExpand)
            let minGain = max(4, Int(Double(srcH) * 0.012))
            guard y0 - 1 >= limitY else { return y0 }

            var candY = y0
            var bgSum = 0.0
            var distSum = 0.0
            var steps = 0
            var barrierConfirmedSteps = 0
            var wingPhotoHits = 0

            for y in stride(from: y0 - 1, through: limitY, by: -1) {
                let st = analyzeBand(y, bx0: sx0, bx1: sx1, skipBarrier: false)
                if st.scanMatch { break }
                if hasWhiteScan && st.meanLuma >= max(210.0, cLuma + 22.0) { break }
                if cLuma >= 115.0 && ((st.darkRatio >= 0.45 && st.meanLuma <= 95.0) || st.darkRatio >= 0.55) { break }

                let wL = analyzeBand(y, bx0: wingL0, bx1: wingL1, skipBarrier: true)
                let wR = analyzeBand(y, bx0: wingR0, bx1: wingR1, skipBarrier: true)
                let isWingPhoto = (wL.samples >= 4 && wL.bgRatio < 0.55 && wL.std >= 11.0 && !wL.scanMatch)
                    || (wR.samples >= 4 && wR.bgRatio < 0.55 && wR.std >= 11.0 && !wR.scanMatch)
                if !isWingPhoto && st.bgRatio >= 0.72 && st.std <= 11.0 { break }

                var hitBarrier = false
                var barrierRatio = 1.0
                if hasValidBarrier, let b = barrier {
                    let normY = CGFloat(y) / CGFloat(max(1, srcH - 1))
                    let nx0 = CGFloat(sx0) / CGFloat(max(1, srcW - 1))
                    let nx1 = CGFloat(sx1) / CGFloat(max(1, srcW - 1))
                    barrierRatio = centerBarrierRatio(y: y, sx0: sx0, sx1: sx1)
                    let isRowB = b.isMountBarrierRow(normalizedY: normY, normalizedXRange: min(nx0, nx1)...max(nx0, nx1), threshold: 0.55)
                    if barrierRatio >= 0.48 || (isRowB && !isWingPhoto && barrierRatio >= 0.25) {
                        hitBarrier = true
                    }
                }
                if hitBarrier { break }

                let isColorPhoto = (st.bgRatio < 0.35 && st.distCard >= 26.0)
                let isBarrierFree = hasValidBarrier && (barrierRatio < 0.20)
                guard isColorPhoto || isWingPhoto || isBarrierFree else { break }

                candY = y
                bgSum += st.bgRatio
                distSum += st.distCard
                steps += 1
                if isBarrierFree { barrierConfirmedSteps += 1 }
                if isWingPhoto { wingPhotoHits += 1 }
            }

            guard steps >= minGain else { return y0 }
            let meanBg = bgSum / Double(steps)
            let meanDist = distSum / Double(steps)
            let barrierConfirmed = (barrierConfirmedSteps >= minGain) || (wingPhotoHits >= 3)
            if !barrierConfirmed {
                guard meanBg <= 0.15, meanDist >= 32.0 else { return y0 }
            } else {
                let maxBg = (wingPhotoHits >= 3) ? 0.88 : 0.72
                guard meanBg <= maxBg else { return y0 }
            }

            var boundaryOK = (candY <= 2)
            if !boundaryOK && candY >= 1 {
                for k in 1...min(6, candY) {
                    let checkY = candY - k
                    let st = analyzeBand(checkY, bx0: sx0, bx1: sx1, skipBarrier: false)
                    let cBar = centerBarrierRatio(y: checkY, sx0: sx0, sx1: sx1)
                    if st.bgRatio >= 0.45 || (cLuma >= 115.0 && st.darkRatio >= 0.50) || st.scanMatch || cBar >= 0.35 {
                        boundaryOK = true
                        break
                    }
                }
            }
            guard boundaryOK else { return y0 }

            let inset = max(1, Int(Double(bh) * 0.002))
            return min(y0, candY + inset)
        }

        cLy0 = recoverSide(x0: cLx0, x1: cLx1, y0: cLy0, y1: cLy1)
        cRy0 = recoverSide(x0: cRx0, x1: cRx1, y0: cRy0, y1: cRy1)

        // 片側の上端回復だけが不自然に大きく取り残された場合の同期救済
        if abs(cLy0 - cRy0) > max(18, srcH / 36) {
            let highY = min(cLy0, cRy0)
            let targetIsLeft = (cLy0 > cRy0)
            let tx0 = targetIsLeft ? cLx0 : cRx0
            let tx1 = targetIsLeft ? cLx1 : cRx1
            let sx0 = tx0 + (tx1 - tx0) / 4
            let sx1 = tx1 - (tx1 - tx0) / 4
            if sx1 > sx0 + 4 {
                let cBar = centerBarrierRatio(y: highY + 2, sx0: sx0, sx1: sx1)
                if !hasValidBarrier || cBar < 0.25 {
                    if targetIsLeft {
                        cLy0 = highY
                    } else {
                        cRy0 = highY
                    }
                }
            }
        }
    }

    /// Stage 1 外周連結台紙バリアと局所RGBから、過小予測された下端（淡色床・絨毯等）を物理プリント下端境界まで復元する
    static func recoverOvercroppedBottomEdgeRGB(
        rgb: [UInt8],
        srcW: Int,
        srcH: Int,
        cLx0: Int, cLx1: Int, cLy0: Int, cLy1: inout Int,
        cRx0: Int, cRx1: Int, cRy0: Int, cRy1: inout Int,
        cardRGB: (r: Double, g: Double, b: Double),
        barrier: MountBarrierMap?
    ) {
        guard srcW >= 64, srcH >= 64, rgb.count >= srcW * srcH * 3,
              let bMap = barrier, bMap.model.confidence >= 0.25 else {
            return
        }
        let cLuma = (cardRGB.r + cardRGB.g + cardRGB.b) / 3.0

        // 画像最下端 (y = srcH - 2) でスキャナ背景を判定
        let scanX0 = srcW / 4
        let scanX1 = srcW * 3 / 4
        let scanStep = max(1, (scanX1 - scanX0) / 64)
        var sr = 0.0, sg = 0.0, sb = 0.0, slSq = 0.0, scanCount = 0
        rgb.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            let rowOff = max(0, srcH - 2) * srcW * 3
            var x = scanX0
            while x < scanX1 && scanCount < 64 {
                let i = rowOff + x * 3
                let r = Double(base[i]), g = Double(base[i + 1]), b = Double(base[i + 2])
                let l = (r + g + b) / 3.0
                sr += r; sg += g; sb += b; slSq += l * l; scanCount += 1
                x += scanStep
            }
        }
        let botMeanR = scanCount > 0 ? sr / Double(scanCount) : 0.0
        let botMeanG = scanCount > 0 ? sg / Double(scanCount) : 0.0
        let botMeanB = scanCount > 0 ? sb / Double(scanCount) : 0.0
        let botLuma = (botMeanR + botMeanG + botMeanB) / 3.0
        let botStd = scanCount > 0 ? sqrt(max(0.0, slSq / Double(scanCount) - botLuma * botLuma)) : 255.0
        let hasWhiteScan = (scanCount > 0 && botStd <= 14.0 && botLuma >= 218.0)
        let hasBlackScan = (scanCount > 0 && botStd <= 14.0 && botLuma <= 35.0)

        func recoverSide(x0: Int, x1: Int, y0: Int, y1: Int, isRightSide: Bool) -> Int {
            let bw = x1 - x0
            let bh = y1 - y0
            guard bw >= 48, bh >= 64, y1 < srcH - 3 else { return y1 }
            let sx0 = max(0, x0 + Int(Double(bw) * 0.15))
            // 右画像は右下赤スタンプ領域を避けるため 65% までで検査
            let sx1 = min(srcW, x0 + Int(Double(bw) * (isRightSide ? 0.65 : 0.85)))
            guard sx1 > sx0 + 8 else { return y1 }
            let step = max(1, (sx1 - sx0) / 36)

            let maxExpand = min(Int(Double(srcH) * 0.10), srcH - 2 - y1)
            guard maxExpand >= 3 else { return y1 }

            var candY1 = y1
            var steps = 0

            for y in y1..<(y1 + maxExpand) {
                let normY = Double(y) / Double(max(1, srcH - 1))
                var barHits = 0, darkHits = 0, bgHits = 0, tot = 0
                var rSum = 0.0, gSum = 0.0, bSum = 0.0, lSq = 0.0
                var x = sx0
                while x < sx1 {
                    let normX = Double(x) / Double(max(1, srcW - 1))
                    if bMap.isConnectedBarrierAt(normX: normX, normY: normY) { barHits += 1 }
                    let i = (y * srcW + x) * 3
                    let r = Double(rgb[i]), g = Double(rgb[i + 1]), b = Double(rgb[i + 2])
                    let l = (r + g + b) / 3.0
                    rSum += r; gSum += g; bSum += b; lSq += l * l
                    if max(abs(r - cardRGB.r), max(abs(g - cardRGB.g), abs(b - cardRGB.b))) <= 26.0 { bgHits += 1 }
                    if l <= 80.0 { darkHits += 1 }
                    tot += 1
                    x += step
                }
                guard tot > 0 else { break }
                let barRatio = Double(barHits) / Double(tot)
                let bgRatio = Double(bgHits) / Double(tot)
                let mr = rSum / Double(tot), mg = gSum / Double(tot), mb = bSum / Double(tot)
                let ml = (mr + mg + mb) / 3.0
                let std = sqrt(max(0.0, lSq / Double(tot) - ml * ml))
                let maxDiffBot = max(abs(mr - botMeanR), max(abs(mg - botMeanG), abs(mb - botMeanB)))
                let scanMatch = (hasWhiteScan && (ml >= 212.0 || maxDiffBot <= 28.0))
                    || (hasBlackScan && (ml <= 38.0 || maxDiffBot <= 28.0))

                if scanMatch { break }
                if bgRatio >= 0.55 || (bgRatio >= 0.35 && std <= 18.0) { break }
                if barRatio >= 0.25 { break }
                let isRowB = bMap.isMountBarrierRow(
                    normalizedY: CGFloat(normY),
                    normalizedXRange: CGFloat(sx0) / CGFloat(max(1, srcW - 1))...CGFloat(sx1) / CGFloat(max(1, srcW - 1)),
                    threshold: 0.60
                )
                if isRowB && std < 9.5 && barRatio >= 0.15 { break }
                if cLuma >= 115.0 && Double(darkHits) / Double(tot) >= 0.65 && std <= 22.0 && ml <= 65.0 { break }

                candY1 = y + 1
                steps += 1
            }

            guard steps >= 3 else { return y1 }
            // 台紙境界から1pxだけ安全に内側へ残す
            return max(y1, min(srcH, candY1 - 1))
        }

        cLy1 = recoverSide(x0: cLx0, x1: cLx1, y0: cLy0, y1: cLy1, isRightSide: false)
        cRy1 = recoverSide(x0: cRx0, x1: cRx1, y0: cRy0, y1: cRy1, isRightSide: true)
    }

    /// 写真窓の下部にある台紙帯・キャプション文字帯（London Stereoscopic... 等）や金枠・黒帯を検出し、
    /// 写真本体の水平境界線まで正確にトリミングする
    /// 写真窓の上下端にある太い黒枠（Black Frame）・台紙帯・下部キャプション文字帯を検出し、
    /// 写真本体の水平境界線まで安全かつ正確にトリミングする
    static func trimHorizontalCardAndCaptionBorders(
        rgb: [UInt8],
        srcW: Int,
        srcH: Int,
        cLx0: Int, cLx1: Int, cLy0: inout Int, cLy1: inout Int,
        cRx0: Int, cRx1: Int, cRy0: inout Int, cRy1: inout Int,
        cardRGB: (r: Double, g: Double, b: Double)?,
        barrier: MountBarrierMap? = nil
    ) {
        guard srcW >= 64, srcH >= 64, rgb.count >= srcW * srcH * 3,
              let cRGB = cardRGB else { return }

        let cLuma = (cRGB.r + cRGB.g + cRGB.b) / 3.0
        let sxL0 = cLx0 + (cLx1 - cLx0) / 6
        let sxL1 = cLx1 - (cLx1 - cLx0) / 6
        let sxR0 = cRx0 + (cRx1 - cRx0) / 6
        let sxR1 = cRx1 - (cRx1 - cRx0) / 6
        guard sxL1 > sxL0 + 8, sxR1 > sxR0 + 8 else { return }

        struct RowMetrics {
            let bgRatio: Double
            let darkRatio: Double
            let meanLuma: Double
            let distCard: Double
            let std: Double
        }

        func analyzeRow(_ y: Int, x0: Int, x1: Int) -> RowMetrics {
            let cy = min(srcH - 1, max(0, y))
            let rowOff = cy * srcW * 3
            let step = max(1, (x1 - x0) / 64)
            var sr = 0.0, sg = 0.0, sb = 0.0, slSq = 0.0
            var bgCnt = 0, darkCnt = 0, n = 0
            rgb.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return }
                var x = x0
                while x < x1 {
                    let i = rowOff + x * 3
                    let r = Double(base[i]), g = Double(base[i + 1]), b = Double(base[i + 2])
                    let luma = (r + g + b) / 3.0
                    sr += r; sg += g; sb += b
                    slSq += luma * luma
                    let dCard = max(abs(r - cRGB.r), max(abs(g - cRGB.g), abs(b - cRGB.b)))
                    if dCard <= 28.0 { bgCnt += 1 }
                    if luma <= 85.0 { darkCnt += 1 }
                    n += 1
                    x += step
                }
            }
            guard n > 0 else { return RowMetrics(bgRatio: 0, darkRatio: 0, meanLuma: 0, distCard: 255, std: 255) }
            let mr = sr / Double(n), mg = sg / Double(n), mb = sb / Double(n)
            let ml = (mr + mg + mb) / 3.0
            let std = sqrt(max(0.0, slSq / Double(n) - ml * ml))
            let dist = sqrt(pow(mr - cRGB.r, 2) + pow(mg - cRGB.g, 2) + pow(mb - cRGB.b, 2))
            return RowMetrics(
                bgRatio: Double(bgCnt) / Double(n),
                darkRatio: Double(darkCnt) / Double(n),
                meanLuma: ml,
                distCard: dist,
                std: std
            )
        }

        func stepDiff(_ y: Int, x0: Int, x1: Int) -> Double {
            let yP = min(srcH - 1, y + 2)
            let yM = max(0, y - 2)
            let rP = yP * srcW * 3
            let rM = yM * srcW * 3
            let step = max(1, (x1 - x0) / 64)
            var sum = 0.0, n = 0
            rgb.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return }
                var x = x0
                while x < x1 {
                    let iP = rP + x * 3, iM = rM + x * 3
                    let dr = Double(base[iP]) - Double(base[iM])
                    let dg = Double(base[iP + 1]) - Double(base[iM + 1])
                    let db = Double(base[iP + 2]) - Double(base[iM + 2])
                    sum += sqrt(dr * dr + dg * dg + db * db)
                    n += 1
                    x += step
                }
            }
            return n > 0 ? sum / Double(n) : 0.0
        }

        // 各サイドの上端・下端それぞれを精密トリミング
        func trimSideBottom(yTop: Int, yBot: Int, sx0: Int, sx1: Int) -> Int {
            let bh = yBot - yTop
            guard bh >= 64 else { return yBot }
            let maxScan = min(Int(Double(bh) * 0.16), Int(Double(srcH) * 0.15))
            guard maxScan >= 4 else { return yBot }

            var currentY1 = yBot

            // 1. 太い水平黒枠（明色台紙の内側にある均一暗帯）を検出して除去
            // （濃灰台紙 16645-3 等の暗い空・宇宙誤切断防止のため cLuma >= 115.0 のみ対象）
            if cLuma >= 115.0 {
                let off1 = analyzeRow(min(srcH - 1, yBot + max(3, Int(Double(srcH) * 0.008))), x0: sx0, x1: sx1)
                let off2 = analyzeRow(min(srcH - 1, yBot + max(8, Int(Double(srcH) * 0.025))), x0: sx0, x1: sx1)
                if max(off1.meanLuma, off2.meanLuma) >= 115.0 || max(off1.bgRatio, off2.bgRatio) >= 0.45 {
                    let maxDarkRows = max(5, Int(Double(bh) * 0.065))
                    var y = currentY1 - 1
                    let limitY = max(yTop + 48, currentY1 - maxScan)
                    // 外周台紙帯を通過
                    while y > limitY {
                        let st = analyzeRow(y, x0: sx0, x1: sx1)
                        if st.bgRatio >= 0.48 {
                            y -= 1
                        } else {
                            break
                        }
                    }
                    // 外縁の1px抗エイリアス滲みも1行だけ許容しつつ均一黒帯に入る
                    if y > limitY {
                        let stEdge = analyzeRow(y, x0: sx0, x1: sx1)
                        let stNext = analyzeRow(y - 1, x0: sx0, x1: sx1)
                        if stEdge.darkRatio >= 0.40 && stNext.darkRatio >= 0.62 {
                            y -= 1
                        }
                    }
                    var darkRun = 0
                    var darkSumLuma = 0.0
                    while y > limitY && darkRun < maxDarkRows {
                        let st = analyzeRow(y, x0: sx0, x1: sx1)
                        if st.darkRatio >= 0.62 && st.std <= 32.0 && st.meanLuma <= 88.0 {
                            darkRun += 1
                            darkSumLuma += st.meanLuma
                            y -= 1
                        } else {
                            break
                        }
                    }
                    if darkRun >= 2 {
                        let darkMean = darkSumLuma / Double(darkRun)
                        let insideSt = analyzeRow(max(yTop + 16, y - 1), x0: sx0, x1: sx1)
                        let edge = stepDiff(y + 1, x0: sx0, x1: sx1)
                        if insideSt.darkRatio < 0.55
                            && (insideSt.meanLuma >= darkMean + 12.0 || edge >= 15.0 || insideSt.std >= 12.0) {
                            currentY1 = min(currentY1, max(yTop + 32, y + 1))
                        }
                    }
                }
            }

            // 2. 台紙帯・キャプション文字帯（行の多くが cardRGB で構成され、写真本体との間に明確な境界がある帯）を検出
            let capScanMax = min(Int(Double(bh) * 0.08), Int(Double(srcH) * 0.07))
            let capLimitY = max(yTop + 48, yBot - capScanMax)
            if currentY1 > capLimitY + 3 {
                var sumBgRatio = 0.0
                var rowCount = 0
                var photoStreak = 0
                var missBudget = 0
                var lastMarginY: Int? = nil
                var darkRuleStreak = 0

                // 外縁から内側（上）へ向かって台紙・文字行を辿る
                let hasValidBar = (barrier != nil && barrier!.model.confidence >= 0.25)
                for y in stride(from: currentY1 - 1, through: capLimitY, by: -1) {
                    let st = analyzeRow(y, x0: sx0, x1: sx1)
                    let isLikelyTextOnMount = (rowCount >= 2 && st.bgRatio >= 0.52 && st.std <= 24.0)
                    if hasValidBar, let b = barrier, !isLikelyTextOnMount {
                        let normY = Double(min(srcH - 1, max(0, y))) / Double(max(1, srcH - 1))
                        let stepB = max(1, (sx1 - sx0) / 16)
                        var barCnt = 0, bTot = 0
                        var bx = sx0
                        while bx < sx1 {
                            if b.isConnectedBarrierAt(normX: Double(bx) / Double(max(1, srcW - 1)), normY: normY) { barCnt += 1 }
                            bTot += 1
                            bx += stepB
                        }
                        if bTot > 0 && Double(barCnt) / Double(bTot) < 0.25 {
                            photoStreak += 1
                            if photoStreak >= 2 { break }
                            continue
                        }
                    }
                    // 写真内の床模様や足元（背景一致率が低く、かつ std や暗部が高い行）に入ったら探索停止
                    if st.bgRatio < 0.45 && (st.std >= 14.0 || st.darkRatio >= 0.14) {
                        photoStreak += 1
                        if photoStreak >= 2 { break }
                        continue
                    }
                    let isMarginOrTextRow = (st.bgRatio >= 0.60 && st.std <= 18.0)
                        || (st.bgRatio >= 0.48 && st.std <= 24.0 && st.darkRatio <= 0.35)
                    let isDarkRuleRow = st.darkRatio >= 0.62 && st.std <= 28.0
                    if isMarginOrTextRow {
                        sumBgRatio += st.bgRatio
                        rowCount += 1
                        photoStreak = 0
                        missBudget = 0
                        darkRuleStreak = 0
                        lastMarginY = y
                    } else if isDarkRuleRow && darkRuleStreak < 2 && rowCount >= 1 {
                        // 台紙と写真の間の細い黒罫線（最大2px）のみ許容
                        // 宇宙空間・夜空等の暗部写真への侵入を防止
                        sumBgRatio += st.bgRatio
                        rowCount += 1
                        photoStreak = 0
                        missBudget = 0
                        darkRuleStreak += 1
                        lastMarginY = y
                    } else if st.bgRatio >= 0.42 && missBudget < 1 && rowCount >= 2 {
                        // キャプション文字密度が濃い1行のみ許容
                        sumBgRatio += st.bgRatio
                        rowCount += 1
                        missBudget += 1
                        darkRuleStreak = 0
                    } else {
                        photoStreak += 1
                        if photoStreak >= 2 {
                            // 連続2行以上写真領域に突入 → 直前までが台紙/文字帯の候補
                            break
                        }
                    }
                }

                if let borderY = lastMarginY, rowCount >= 2 {
                    let overallBgMean = sumBgRatio / Double(rowCount)
                    let inside1 = analyzeRow(max(yTop + 8, borderY - 2), x0: sx0, x1: sx1)
                    let inside2 = analyzeRow(max(yTop + 8, borderY - 4), x0: sx0, x1: sx1)
                    let diff = stepDiff(borderY, x0: sx0, x1: sx1)
                    let hasBoundaryTransition =
                        inside1.bgRatio < 0.50 && inside2.bgRatio < 0.50 &&
                        (diff >= 15.0 || inside1.distCard >= 15.0 || inside1.std >= 12.0)
                    if overallBgMean >= 0.62 && hasBoundaryTransition {
                        currentY1 = min(currentY1, max(yTop + 32, borderY))
                    }
                }
            }

            // 3. 最下端 8.5% 以内の「プリント下縁水平暗線＋直下手書きキャプションインク帯」専用検出
            func rowLumaRange(_ y: Int) -> (mean: Double, std: Double, minL: Double, maxL: Double) {
                let cy = min(srcH - 1, max(0, y))
                let rowOff = cy * srcW * 3
                let step = max(1, (sx1 - sx0) / 72)
                var sum = 0.0, sq = 0.0, minL = 255.0, maxL = 0.0, n = 0
                rgb.withUnsafeBufferPointer { ptr in
                    guard let base = ptr.baseAddress else { return }
                    var x = sx0
                    while x < sx1 {
                        let i = rowOff + x * 3
                        let l = (Double(base[i]) + Double(base[i + 1]) + Double(base[i + 2])) / 3.0
                        sum += l; sq += l * l
                        if l < minL { minL = l }
                        if l > maxL { maxL = l }
                        n += 1
                        x += step
                    }
                }
                guard n > 0 else { return (0, 255, 255, 0) }
                let m = sum / Double(n)
                return (m, sqrt(max(0.0, sq / Double(n) - m * m)), minL, maxL)
            }

            let seamScan = min(Int(Double(bh) * 0.085), Int(Double(srcH) * 0.08))
            let seamStart = max(yTop + 48, currentY1 - seamScan)
            let seamEnd = max(yTop + 48, currentY1 - 2)
            if seamEnd > seamStart + 4 {
                for y in seamStart..<seamEnd {
                    let line = rowLumaRange(y)
                    let up = rowLumaRange(max(yTop + 8, y - 4))
                    guard up.mean >= line.mean + 16.0 && up.std <= 14.0 else {
                        continue
                    }
                    let lowStart = y + 2
                    let lowEnd = currentY1
                    guard lowEnd - lowStart >= 2 else { continue }
                    var lowSum = 0.0
                    var lowCnt = 0
                    var inkRows = 0
                    for ly in lowStart..<lowEnd {
                        let r = rowLumaRange(ly)
                        lowSum += r.mean
                        lowCnt += 1
                        if r.minL <= 70.0 && (r.maxL - r.minL) >= 45.0 && r.std >= 10.5 {
                            inkRows += 1
                        }
                    }
                    guard lowCnt >= 2 else { continue }
                    let lowMean = lowSum / Double(lowCnt)
                    if lowMean >= line.mean + 10.0 && inkRows >= 2 {
                        currentY1 = min(currentY1, max(yTop + 32, y - 1))
                        break
                    }
                }
            }

            return currentY1
        }

        func trimSideTop(yTop: Int, yBot: Int, sx0: Int, sx1: Int, fullX0: Int, fullX1: Int) -> Int {
            let bh = yBot - yTop
            guard bh >= 64 else { return yTop }
            let maxScan = min(Int(Double(bh) * 0.08), Int(Double(srcH) * 0.075))
            guard maxScan >= 4 else { return yTop }

            // 1. 明色台紙＋均一黒枠バンドの除去
            if cLuma >= 115.0 {
                let off1 = analyzeRow(max(0, yTop - max(3, Int(Double(srcH) * 0.008))), x0: sx0, x1: sx1)
                let off2 = analyzeRow(max(0, yTop - max(8, Int(Double(srcH) * 0.025))), x0: sx0, x1: sx1)
                if max(off1.meanLuma, off2.meanLuma) >= 115.0 || max(off1.bgRatio, off2.bgRatio) >= 0.45 {
                    var y = yTop
                    let limitY = min(yBot - 48, yTop + maxScan)
                    while y < limitY {
                        let st = analyzeRow(y, x0: sx0, x1: sx1)
                        if st.bgRatio >= 0.48 {
                            y += 1
                        } else {
                            break
                        }
                    }
                    if y < limitY {
                        let stEdge = analyzeRow(y, x0: sx0, x1: sx1)
                        let stNext = analyzeRow(y + 1, x0: sx0, x1: sx1)
                        if stEdge.darkRatio >= 0.40 && stNext.darkRatio >= 0.62 {
                            y += 1
                        }
                    }
                    let maxDarkRows = max(5, Int(Double(bh) * 0.055))
                    var darkRun = 0
                    var darkSumLuma = 0.0
                    while y < limitY && darkRun < maxDarkRows {
                        let st = analyzeRow(y, x0: sx0, x1: sx1)
                        if st.darkRatio >= 0.62 && st.std <= 32.0 && st.meanLuma <= 88.0 {
                            darkRun += 1
                            darkSumLuma += st.meanLuma
                            y += 1
                        } else {
                            break
                        }
                    }
                    if darkRun >= 2 {
                        let darkMean = darkSumLuma / Double(darkRun)
                        let insideSt = analyzeRow(min(yBot - 16, y + 1), x0: sx0, x1: sx1)
                        let edge = stepDiff(y - 1, x0: sx0, x1: sx1)
                        if insideSt.darkRatio < 0.55
                            && (insideSt.meanLuma >= darkMean + 12.0 || edge >= 15.0 || insideSt.std >= 12.0) {
                            return max(yTop, min(yBot - 32, y))
                        }
                    }
                }
            }

            // 2. 上端の均一な外周台紙帯＋明瞭なプリント境界（02_white_columns 等：空誤切断を防ぐ厳格チェック）
            let limitMarginY = min(yBot - 48, yTop + min(maxScan, Int(Double(bh) * 0.06)))
            var y = yTop
            var bgRun = 0
            while y < limitMarginY {
                let st = analyzeRow(y, x0: sx0, x1: sx1)
                if st.bgRatio >= 0.68 && st.std <= 15.0 {
                    bgRun += 1
                    y += 1
                } else {
                    break
                }
            }
            if bgRun >= 2 {
                // 境界直下の細い枠暗線（1〜3px）を通過しつつ、その内側が明確な別トーン（空と色違い・構造あり）である場合のみカット
                var ruleAdv = y
                while ruleAdv < min(limitMarginY, y + 4) {
                    let st = analyzeRow(ruleAdv, x0: sx0, x1: sx1)
                    if st.darkRatio >= 0.45 || st.meanLuma < cLuma - 18.0 {
                        ruleAdv += 1
                    } else {
                        break
                    }
                }
                if ruleAdv > y {
                    // 明確な水平境界枠線が存在したため安全にトリム
                    return max(yTop, min(yBot - 32, ruleAdv))
                }
            }

            // 3. 天頂中央40%における無地純台紙帯の除去（外縁影0..5pxを跨ぎ、純台紙帯が終わる境界までトリム）
            // 注意: 11603-7589 のように中央40%が無地の空で左右中腹にヤシの葉・背景構造がある場合は写真内部なので絶対停止する
            let fw = fullX1 - fullX0
            let cx0 = max(0, fullX0 + (fw * 3) / 10)
            let cx1 = min(srcW, fullX0 + (fw * 7) / 10)
            let wingL0 = max(0, fullX0 + fw / 10)
            let wingL1 = min(srcW, fullX0 + (fw * 3) / 10)
            let wingR0 = max(0, fullX0 + (fw * 7) / 10)
            let wingR1 = min(srcW, fullX0 + (fw * 9) / 10)
            let hasValidBarrier = (barrier != nil && barrier!.model.confidence >= 0.25)

            func hasSidePhotoTexture(y: Int) -> Bool {
                func wingHasPhoto(wx0: Int, wx1: Int) -> Bool {
                    guard wx1 > wx0 + 4 else { return false }
                    if hasValidBarrier, let b = barrier {
                        // アーチ外角上の台紙と混同しないよう、連結バリア外の画素だけで写真テクスチャを判定
                        let normY = Double(min(srcH - 1, max(0, y))) / Double(max(1, srcH - 1))
                        var nonBarrierCnt = 0
                        var nonBgOrTexCnt = 0
                        var sum = 0.0, sumSq = 0.0
                        let step = max(1, (wx1 - wx0) / 24)
                        var x = wx0
                        while x < wx1 {
                            if !b.isConnectedBarrierAt(normX: Double(x) / Double(max(1, srcW - 1)), normY: normY) {
                                let i = (y * srcW + x) * 3
                                let r = Double(rgb[i]), g = Double(rgb[i + 1]), bl = Double(rgb[i + 2])
                                let l = (r + g + bl) / 3.0
                                sum += l; sumSq += l * l
                                nonBarrierCnt += 1
                                let dCard = max(abs(r - cRGB.r), max(abs(g - cRGB.g), abs(bl - cRGB.b)))
                                if dCard >= 16.0 { nonBgOrTexCnt += 1 }
                            }
                            x += step
                        }
                        guard nonBarrierCnt >= 4 else { return false }
                        let ml = sum / Double(nonBarrierCnt)
                        let std = sqrt(max(0.0, sumSq / Double(nonBarrierCnt) - ml * ml))
                        let nonBgRatio = Double(nonBgOrTexCnt) / Double(nonBarrierCnt)
                        return std >= 10.5 || nonBgRatio >= 0.45
                    } else if y >= yTop + Int(Double(bh) * 0.06) {
                        let wst = analyzeRow(y, x0: wx0, x1: wx1)
                        return wst.std >= 10.5 || wst.bgRatio < 0.65 || wst.distCard >= 16.0
                    }
                    return false
                }
                return wingHasPhoto(wx0: wingL0, wx1: wingL1) || wingHasPhoto(wx0: wingR0, wx1: wingR1)
            }

            func isCenterConnectedBarrier(y: Int) -> Bool {
                guard hasValidBarrier, let b = barrier, cx1 > cx0 else { return true }
                let normY = Double(min(srcH - 1, max(0, y))) / Double(max(1, srcH - 1))
                let step = max(1, (cx1 - cx0) / 16)
                var hit = 0, tot = 0
                var x = cx0
                while x < cx1 {
                    if b.isConnectedBarrierAt(normX: Double(x) / Double(max(1, srcW - 1)), normY: normY) { hit += 1 }
                    tot += 1
                    x += step
                }
                return tot > 0 && Double(hit) / Double(tot) >= 0.35
            }

            if cx1 - cx0 >= 16 {
                let pureMaxScan = min(Int(Double(bh) * 0.14), Int(Double(srcH) * 0.13))
                let limitPureY = min(yBot - 48, yTop + pureMaxScan)
                let skipLimit = min(limitPureY, yTop + 6)
                var pStart = yTop
                while pStart < skipLimit {
                    if hasSidePhotoTexture(y: pStart) || !isCenterConnectedBarrier(y: pStart) {
                        pStart = skipLimit
                        break
                    }
                    let st = analyzeRow(pStart, x0: cx0, x1: cx1)
                    if st.bgRatio >= 0.85 && st.distCard <= 13.0 && st.std <= 10.0 {
                        break
                    }
                    pStart += 1
                }
                if pStart < skipLimit {
                    var pEnd = pStart
                    var pureRun = 0
                    while pEnd < limitPureY {
                        if hasSidePhotoTexture(y: pEnd) || !isCenterConnectedBarrier(y: pEnd) {
                            break
                        }
                        let st = analyzeRow(pEnd, x0: cx0, x1: cx1)
                        if st.bgRatio >= 0.85 && st.distCard <= 13.0 && st.std <= 10.0 {
                            pureRun += 1
                            pEnd += 1
                        } else {
                            break
                        }
                    }
                    if pureRun >= 6 && pEnd < limitPureY && !hasSidePhotoTexture(y: pEnd) {
                        let diff = stepDiff(pEnd, x0: cx0, x1: cx1)
                        let nextSt = analyzeRow(min(yBot - 16, pEnd + 2), x0: cx0, x1: cx1)
                        // 空の緩やかな階調変化を純台紙帯と誤認して写真を切り落とすのを防ぐため、明確なエッジや構造変化を要求
                        if diff >= 14.0 || nextSt.std >= 12.0 || nextSt.distCard >= 20.0 {
                            return max(yTop, min(yBot - 32, pEnd))
                        }
                    }
                }
            }

            return yTop
        }

        let newLy1 = trimSideBottom(yTop: cLy0, yBot: cLy1, sx0: sxL0, sx1: sxL1)
        let newRy1 = trimSideBottom(yTop: cRy0, yBot: cRy1, sx0: sxR0, sx1: sxR1)
        let newLy0 = trimSideTop(yTop: cLy0, yBot: newLy1, sx0: sxL0, sx1: sxL1, fullX0: cLx0, fullX1: cLx1)
        let newRy0 = trimSideTop(yTop: cRy0, yBot: newRy1, sx0: sxR0, sx1: sxR1, fullX0: cRx0, fullX1: cRx1)

        // ステレオ下端Y同期（もし片側だけ大きく残っていたらより清潔に切れた側の近くも確認）
        cLy1 = min(cLy1, newLy1)
        cRy1 = min(cRy1, newRy1)
        cLy0 = max(cLy0, newLy0)
        cRy0 = max(cRy0, newRy0)

        // L/R の下端差が開いている場合、長い側のはみ出し分が台紙/キャプション帯なら短い側に揃える
        let minY1 = min(cLy1, cRy1)
        let maxY1 = max(cLy1, cRy1)
        if maxY1 - minY1 >= 4 {
            let wideIsLeft = cLy1 > cRy1
            let sx0 = wideIsLeft ? sxL0 : sxR0
            let sx1 = wideIsLeft ? sxL1 : sxR1
            var sumBg = 0.0
            var cnt = 0
            for y in minY1..<maxY1 {
                let st = analyzeRow(y, x0: sx0, x1: sx1)
                sumBg += st.bgRatio
                cnt += 1
            }
            if cnt > 0 && (sumBg / Double(cnt)) >= 0.45 {
                cLy1 = minY1
                cRy1 = minY1
            }
        }
    }

    /// roughBoxL と roughBoxR の上下 Y 境界を、はみ出し側帯域の局所平坦性（台紙余白・キャプション vs 写真テクスチャ）に基づいて安全に同期する
    func syncRoughBoundsY(
        rgb: [UInt8],
        srcW: Int,
        srcH: Int,
        boxL: inout IntBox,
        boxR: inout IntBox,
        maskW: Int,
        maskH: Int
    ) {
        let minDiff = abs(boxL.minY - boxR.minY)
        let maxDiff = abs(boxL.maxY - boxR.maxY)
        guard minDiff >= 2 || maxDiff >= 2,
              maskW >= 16, maskH >= 16, srcW >= 64, srcH >= 64, rgb.count >= srcW * srcH * 3 else {
            let syncMinY = min(boxL.minY, boxR.minY)
            let syncMaxY = max(boxL.maxY, boxR.maxY)
            boxL = IntBox(minX: boxL.minX, minY: syncMinY, maxX: boxL.maxX, maxY: syncMaxY)
            boxR = IntBox(minX: boxR.minX, minY: syncMinY, maxX: boxR.maxX, maxY: syncMaxY)
            return
        }

        // 指定したマスクY範囲の領域が「台紙余白・少数の文字のみ（局所平坦率が高い均一帯）」かどうかを判定
        func isLikelyMarginBand(box: IntBox, yStartMask: Int, yEndMask: Int) -> Bool {
            guard yEndMask > yStartMask else { return false }
            let bx0 = Double(box.minX) * Double(srcW) / Double(maskW)
            let bx1 = Double(box.maxX + 1) * Double(srcW) / Double(maskW)
            let bw = bx1 - bx0
            guard bw >= 24 else { return false }
            let sx0 = max(2, Int(bx0 + bw * 0.20))
            let sx1 = min(srcW - 3, Int(bx1 - bw * 0.20))
            guard sx1 > sx0 + 8 else { return false }

            let sy0 = max(0, yStartMask * srcH / maskH)
            let sy1 = min(srcH, yEndMask * srcH / maskH)
            guard sy1 > sy0 else { return false }

            let stepX = max(2, (sx1 - sx0) / 48)
            let stepY = max(1, (sy1 - sy0) / 8)
            var totalFlatRatio = 0.0
            var rows = 0

            rgb.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return }
                var y = sy0
                while y < sy1 {
                    let row = y * srcW * 3
                    var flat = 0
                    var cnt = 0
                    var x = sx0 + 2
                    while x < sx1 - 2 {
                        let iC = row + x * 3
                        let iP = row + (x - 2) * 3
                        let iN = row + (x + 2) * 3
                        let lC = (Double(base[iC]) + Double(base[iC + 1]) + Double(base[iC + 2])) / 3.0
                        let lP = (Double(base[iP]) + Double(base[iP + 1]) + Double(base[iP + 2])) / 3.0
                        let lN = (Double(base[iN]) + Double(base[iN + 1]) + Double(base[iN + 2])) / 3.0
                        if abs(lC - lP) <= 6.0 && abs(lC - lN) <= 6.0 {
                            flat += 1
                        }
                        cnt += 1
                        x += stepX
                    }
                    if cnt > 0 {
                        totalFlatRatio += Double(flat) / Double(cnt)
                        rows += 1
                    }
                    y += stepY
                }
            }
            guard rows > 0 else { return false }
            return (totalFlatRatio / Double(rows)) >= 0.65
        }

        let topLow = min(boxL.minY, boxR.minY)
        let topHigh = max(boxL.minY, boxR.minY)
        let finalMinY: Int
        if minDiff >= 2 {
            let widerTopBox = (boxL.minY < boxR.minY) ? boxL : boxR
            finalMinY = isLikelyMarginBand(box: widerTopBox, yStartMask: topLow, yEndMask: topHigh) ? topHigh : topLow
        } else {
            finalMinY = topLow
        }

        let botLow = min(boxL.maxY, boxR.maxY)
        let botHigh = max(boxL.maxY, boxR.maxY)
        let finalMaxY: Int
        if maxDiff >= 2 {
            let widerBotBox = (boxL.maxY > boxR.maxY) ? boxL : boxR
            finalMaxY = isLikelyMarginBand(box: widerBotBox, yStartMask: botLow + 1, yEndMask: botHigh + 1) ? botLow : botHigh
        } else {
            finalMaxY = botHigh
        }

        guard finalMaxY > finalMinY + 8 else { return }
        boxL = IntBox(minX: boxL.minX, minY: finalMinY, maxX: boxL.maxX, maxY: finalMaxY)
        boxR = IntBox(minX: boxR.minX, minY: finalMinY, maxX: boxR.maxX, maxY: finalMaxY)
    }

    /// 外周ラベル枠（P. Rossier / Keystone 等）と写真本体の間にある強い垂直境界線を検出してトリミング
    func trimOuterLabelBorders(
        rgb: [UInt8],
        srcW: Int,
        srcH: Int,
        boxL: inout IntBox,
        boxR: inout IntBox,
        maskW: Int,
        maskH: Int
    ) {
        guard maskW >= 64, maskH >= 32, srcW >= 64, srcH >= 32 else { return }
        let y0 = Int(Double(maskH) * 0.18)
        let y1 = max(y0 + 4, Int(Double(maskH) * 0.82))
        let rowCount = Double(y1 - y0)

        // maskW x maskH グリッドでのグレースケール輝度と水平勾配 grad[x] = mean(|I(y, x+1) - I(y, x-1)|)
        var gray = [Float](repeating: 0, count: maskW * maskH)
        rgb.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for y in y0..<y1 {
                let sy = min(srcH - 1, y * srcH / maskH)
                let srcRow = sy * srcW * 3
                let dstRow = y * maskW
                for x in 0..<maskW {
                    let sx = min(srcW - 1, x * srcW / maskW)
                    let idx = srcRow + sx * 3
                    gray[dstRow + x] = (Float(base[idx]) + Float(base[idx + 1]) + Float(base[idx + 2])) / 3.0
                }
            }
        }

        var grad = [Float](repeating: 0, count: maskW)
        for x in 1..<(maskW - 1) {
            var sum: Float = 0
            for y in y0..<y1 {
                let row = y * maskW
                sum += abs(gray[row + x + 1] - gray[row + x - 1])
            }
            grad[x] = sum / Float(rowCount)
        }

        // 外側帯が真に均一な台紙・ラベル紙帯であり、内側写真領域と明瞭な輝度・色差を持つか検証するガード
        func isTrueOuterLabelStrip(outerMaskX0: Int, outerMaskX1: Int, innerMaskX0: Int, innerMaskX1: Int) -> Bool {
            let ox0 = max(1, outerMaskX0 * srcW / maskW)
            let ox1 = min(srcW - 1, outerMaskX1 * srcW / maskW)
            let ix0 = max(1, innerMaskX0 * srcW / maskW)
            let ix1 = min(srcW - 1, innerMaskX1 * srcW / maskW)
            guard ox1 > ox0 + 2, ix1 > ix0 + 4 else { return false }
            let sy0 = max(0, srcH / 5)
            let sy1 = min(srcH, (srcH * 4) / 5)
            let stepY = max(1, (sy1 - sy0) / 48)

            func stripStats(_ x0: Int, _ x1: Int) -> (meanR: Double, meanG: Double, meanB: Double, meanL: Double, flatRatio: Double) {
                var sr = 0.0, sg = 0.0, sb = 0.0, n = 0
                var flat = 0
                let stepX = max(1, (x1 - x0) / 8)
                rgb.withUnsafeBufferPointer { ptr in
                    guard let base = ptr.baseAddress else { return }
                    var y = sy0
                    while y < sy1 {
                        let row = y * srcW * 3
                        var x = x0
                        while x < x1 {
                            let i = row + x * 3
                            let r = Double(base[i]), g = Double(base[i + 1]), b = Double(base[i + 2])
                            sr += r; sg += g; sb += b; n += 1
                            let xl = max(0, x - 1), xr = min(srcW - 1, x + 1)
                            let il = row + xl * 3, ir = row + xr * 3
                            let ll = (Double(base[il]) + Double(base[il + 1]) + Double(base[il + 2])) / 3.0
                            let lr = (Double(base[ir]) + Double(base[ir + 1]) + Double(base[ir + 2])) / 3.0
                            if abs(lr - ll) <= 8.0 { flat += 1 }
                            x += stepX
                        }
                        y += stepY
                    }
                }
                guard n > 0 else { return (0, 0, 0, 0, 0) }
                let mr = sr / Double(n), mg = sg / Double(n), mb = sb / Double(n)
                return (mr, mg, mb, (mr + mg + mb) / 3.0, Double(flat) / Double(n))
            }

            let outer = stripStats(ox0, ox1)
            let inner = stripStats(ix0, ix1)
            guard outer.flatRatio >= 0.45 else { return false }
            let lumaDiff = abs(outer.meanL - inner.meanL)
            let colorDiff = hypot(hypot(outer.meanR - inner.meanR, outer.meanG - inner.meanG), outer.meanB - inner.meanB)
            return lumaDiff >= 18.0 || colorDiff >= 22.0
        }

        // 左ボックスの外端トリミング
        let bwL = boxL.maxX - boxL.minX
        if bwL >= 32 {
            let i0 = max(1, boxL.minX + Int(Double(bwL) * 0.25))
            let i1 = min(maskW - 2, boxL.maxX - Int(Double(bwL) * 0.15))
            if i1 > i0 + 4 {
                let sortedL = grad[i0...i1].sorted()
                let baseL = sortedL[sortedL.count / 2]
                let thL = max(42.0, baseL * 4.2)
                let searchEnd = min(maskW - 2, boxL.minX + Int(Double(bwL) * 0.09))
                let searchStart = max(1, boxL.minX + 3)
                if searchEnd >= searchStart {
                    var newMinX = boxL.minX
                    for x in searchStart...searchEnd where grad[x] >= thL {
                        newMinX = x + 1
                    }
                    if newMinX > boxL.minX && boxL.maxX - newMinX >= 32,
                       isTrueOuterLabelStrip(
                           outerMaskX0: boxL.minX, outerMaskX1: newMinX - 1,
                           innerMaskX0: newMinX + 1, innerMaskX1: min(boxL.maxX, newMinX + max(4, bwL / 10))
                       ) {
                        boxL.minX = newMinX
                    }
                }
            }
        }

        // 右ボックスの外端トリミング
        let bwR = boxR.maxX - boxR.minX
        if bwR >= 32 {
            let i0 = max(1, boxR.minX + Int(Double(bwR) * 0.15))
            let i1 = min(maskW - 2, boxR.maxX - Int(Double(bwR) * 0.25))
            if i1 > i0 + 4 {
                let sortedR = grad[i0...i1].sorted()
                let baseR = sortedR[sortedR.count / 2]
                let thR = max(42.0, baseR * 4.2)
                let searchStart = max(1, boxR.maxX - Int(Double(bwR) * 0.09))
                let searchEnd = min(maskW - 2, boxR.maxX - 3)
                if searchEnd >= searchStart {
                    var newMaxX = boxR.maxX
                    for x in (searchStart...searchEnd).reversed() where grad[x] >= thR {
                        newMaxX = x - 1
                    }
                    if newMaxX < boxR.maxX && newMaxX - boxR.minX >= 32,
                       isTrueOuterLabelStrip(
                           outerMaskX0: newMaxX + 1, outerMaskX1: boxR.maxX,
                           innerMaskX0: max(boxR.minX, newMaxX - max(4, bwR / 10)), innerMaskX1: newMaxX - 1
                       ) {
                        boxR.maxX = newMaxX
                    }
                }
            }
        }
    }

    /// 突出した数pxの波打ち（台紙残り）を無視して直線エッジを捉えるロバスト外接矩形
    func robustBoundingBox(mask: [Bool], w: Int, h: Int) -> IntBox? {
        var rowCounts = [Int](repeating: 0, count: h)
        var colCounts = [Int](repeating: 0, count: w)
        for y in 0..<h {
            let row = y * w
            for x in 0..<w where mask[row + x] {
                rowCounts[y] += 1
                colCounts[x] += 1
            }
        }
        guard let maxRow = rowCounts.max(), let maxCol = colCounts.max(),
              maxRow > 8, maxCol > 8 else {
            return boundingBox(mask: mask, w: w, h: h)
        }
        let rowThresh = max(2, Int(Double(maxRow) * 0.05))
        let colThresh = max(2, Int(Double(maxCol) * 0.05))

        var minY = h, maxY = -1
        for y in 0..<h where rowCounts[y] >= rowThresh {
            if y < minY { minY = y }
            if y > maxY { maxY = y }
        }
        var minX = w, maxX = -1
        for x in 0..<w where colCounts[x] >= colThresh {
            if x < minX { minX = x }
            if x > maxX { maxX = x }
        }
        guard maxX > minX + 8, maxY > minY + 8 else {
            return boundingBox(mask: mask, w: w, h: h)
        }
        return IntBox(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
    }

    /// 左右マスクの四隅の欠け面積から、上部アーチ・下部角丸の幾何曲率パラメータを推定
    func estimateArchParams(
        maskL: [Bool], boxL: IntBox,
        maskR: [Bool], boxR: IntBox,
        w: Int, h: Int
    ) -> ArchShapeParams {
        func measureCorners(mask: [Bool], box: IntBox) -> (tl: Double, tr: Double, bl: Double, br: Double) {
            let bw = max(16, box.maxX - box.minX + 1)
            let bh = max(16, box.maxY - box.minY + 1)
            let cwTop = max(4, Int(Double(bw) * 0.50))
            let chTop = max(4, Int(Double(bh) * 0.45))
            let cwBot = max(4, Int(Double(bw) * 0.28))
            let chBot = max(4, Int(Double(bh) * 0.28))

            var missTL = 0, missTR = 0
            for dy in 0..<chTop {
                let y = box.minY + dy
                for dx in 0..<cwTop {
                    if !mask[y * w + (box.minX + dx)] { missTL += 1 }
                    if !mask[y * w + (box.maxX - dx)] { missTR += 1 }
                }
            }

            var missBL = 0, missBR = 0
            for dy in 0..<chBot {
                let y = box.maxY - dy
                for dx in 0..<cwBot {
                    if !mask[y * w + (box.minX + dx)] { missBL += 1 }
                    if !mask[y * w + (box.maxX - dx)] { missBR += 1 }
                }
            }

            // 楕円四分円の外側面積 A = (1 - pi/4) * rx * ry ≈ 0.2146 * r^2 * bw * bh
            let s = max(1.0, 0.2146018 * Double(bw * bh))
            return (
                sqrt(max(0.0, Double(missTL) / s)),
                sqrt(max(0.0, Double(missTR) / s)),
                sqrt(max(0.0, Double(missBL) / s)),
                sqrt(max(0.0, Double(missBR) / s))
            )
        }

        let cL = measureCorners(mask: maskL, box: boxL)
        let cR = measureCorners(mask: maskR, box: boxR)
        // 外側ペア（Lの左上/左下 ＋ Rの右上/右下）は中央谷間の番号印字等の影響を受けにくい
        let leftPair = (cL.tl + cR.tl) * 0.5
        let rightPair = (cL.tr + cR.tr) * 0.5
        let rTop = max(min(leftPair, rightPair), min(cL.tl, cR.tr))
        let leftBotPair = (cL.bl + cR.bl) * 0.5
        let rightBotPair = (cL.br + cR.br) * 0.5
        let rBot = max(min(leftBotPair, rightBotPair), min(cL.bl, cR.br))

        let hasTop = rTop >= 0.045
        // 上部アーチ（Arch-top）が存在する場合、ステレオカード本来の仕様に基づき下部は直角（ただしコーナー実測側で両角丸も判定）
        let hasBot = !hasTop && (rBot >= 0.045)
        let topRx: Double
        let topRy: Double
        if hasTop {
            // 手動ガイド (makeGuideArchParams) および v5 学習マスク (rx = 1.35 * ry) と整合する理論係数 1/sqrt(1.35) ≈ 0.861
            topRy = min(0.45, max(0.08, rTop * 0.861))
            topRx = min(0.50, max(0.10, topRy * 1.35))
        } else {
            topRx = 0.0
            topRy = 0.0
        }
        return ArchShapeParams(
            topRxRatio: topRx,
            topRyRatio: topRy,
            botRxRatio: hasBot ? min(0.18, rBot * 1.02) : 0.0,
            botRyRatio: hasBot ? min(0.18, rBot * 1.02) : 0.0,
            topArchExp: 2.0
        )
    }

    /// フル解像度の外側コーナー（L外側 & R外側：中央谷間の数字印字の影響を受けない隅）から
    /// 上部または下部の楕円角丸パラメータ (rxRatio, ryRatio) を L1 楕円フィッティングで直接計測する
    static func measureOuterCornerArchShapeRGB(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width w: Int,
        height h: Int,
        cardRGB: (r: Double, g: Double, b: Double),
        isTop: Bool = true
    ) -> (rxRatio: Double, ryRatio: Double, exp: Double)? {
        guard w >= 64, h >= 64, leftRGB.count >= w * h * 3, rightRGB.count >= w * h * 3 else { return nil }
        if isCornersSquareRGB(leftRGB: leftRGB, rightRGB: rightRGB, width: w, height: h, cardRGB: cardRGB, isTop: isTop) {
            return nil
        }

        let maxScanX = min(w / 2, Int(Double(w) * 0.52))
        let maxScanY = min(h / 2, Int(Double(h) * 0.48))
        guard maxScanX >= 12, maxScanY >= 12 else { return nil }

        // 外側 2 隅先端の局所背景色を抽出（照明ムラ・黄変・白抜きの差を吸収）
        let ix = max(2, Int(Double(w) * 0.006))
        let iy = max(2, Int(Double(h) * 0.006))
        let cwSample = max(3, Int(Double(w) * 0.020))
        let chSample = max(3, Int(Double(h) * 0.020))
        let y0c = isTop ? min(h - chSample, iy) : max(0, h - iy - chSample)
        let xR0c = max(0, w - ix - cwSample)
        var nearR: [Double] = []
        var nearG: [Double] = []
        var nearB: [Double] = []
        func collectNear(_ rgb: [UInt8], xStart: Int) {
            for y in y0c..<(y0c + chSample) {
                let row = y * w * 3
                for x in xStart..<(xStart + cwSample) {
                    let i = row + x * 3
                    let r = Double(rgb[i]), g = Double(rgb[i + 1]), b = Double(rgb[i + 2])
                    if max(abs(r - cardRGB.r), max(abs(g - cardRGB.g), abs(b - cardRGB.b))) <= 26.0 {
                        nearR.append(r); nearG.append(g); nearB.append(b)
                    }
                }
            }
        }
        collectNear(leftRGB, xStart: ix)
        collectNear(rightRGB, xStart: xR0c)
        let localBg: (r: Double, g: Double, b: Double)
        if nearR.count >= 8 {
            nearR.sort(); nearG.sort(); nearB.sort()
            let mid = nearR.count / 2
            localBg = (nearR[mid], nearG[mid], nearB[mid])
        } else {
            localBg = cardRGB
        }

        // 上部アーチ曲線上の Sobel エッジ勾配吸着に用いる局所勾配マップ（上部 maxScanY 範囲のみ事前計算）
        let gradH = isTop ? min(h, maxScanY + 4) : 0
        func computeTopGrad(_ rgb: [UInt8]) -> [Double] {
            guard isTop, gradH >= 4, w >= 16 else { return [] }
            var luma = [Double](repeating: 0.0, count: w * gradH)
            for i in 0..<(w * gradH) {
                let p = i * 3
                luma[i] = (Double(rgb[p]) + Double(rgb[p + 1]) + Double(rgb[p + 2])) / 3.0
            }
            var grad = [Double](repeating: 0.0, count: w * gradH)
            for y in 1..<(gradH - 1) {
                let r0 = (y - 1) * w, r1 = y * w, r2 = (y + 1) * w
                for x in 1..<(w - 1) {
                    let gx = (-luma[r0 + x - 1] + luma[r0 + x + 1]) + 2.0 * (-luma[r1 + x - 1] + luma[r1 + x + 1]) + (-luma[r2 + x - 1] + luma[r2 + x + 1])
                    let gy = (-luma[r0 + x - 1] - 2.0 * luma[r0 + x] - luma[r0 + x + 1]) + (luma[r2 + x - 1] + 2.0 * luma[r2 + x] + luma[r2 + x + 1])
                    grad[r1 + x] = min(1.0, hypot(gx, gy) / 255.0)
                }
            }
            return grad
        }
        let topGradL = computeTopGrad(leftRGB)
        let topGradR = computeTopGrad(rightRGB)

        func tryMeasure(refCol: (r: Double, g: Double, b: Double), tol: Double) -> (rxRatio: Double, ryRatio: Double, exp: Double)? {
            func isBg(_ rgb: [UInt8], _ x: Int, _ y: Int) -> Bool {
                let idx = (y * w + x) * 3
                let dr = abs(Double(rgb[idx]) - refCol.r)
                let dg = abs(Double(rgb[idx + 1]) - refCol.g)
                let db = abs(Double(rgb[idx + 2]) - refCol.b)
                return max(dr, max(dg, db)) <= tol
            }

            func columnDrop(_ rgb: [UInt8], x: Int) -> Int {
                guard maxScanY > 4 else { return 0 }
                // 台紙から非台紙（写真）へ遷移する位置をピクセル精度で検出
                // 局所シミ・ゴミを回避するため、非台紙ピクセルが3点連続する最初の位置を採用
                for dy in 0..<(maxScanY - 3) {
                    let y = isTop ? dy : (h - 1 - dy)
                    if !isBg(rgb, x, y) {
                        let y1 = isTop ? (dy + 1) : (h - 1 - (dy + 1))
                        let y2 = isTop ? (dy + 2) : (h - 1 - (dy + 2))
                        if !isBg(rgb, x, y1) && !isBg(rgb, x, y2) {
                            return dy
                        }
                    }
                }
                return maxScanY - 3
            }

            // 中央辺縁（x ∈ [0.35w ..< 0.65w]）のドロップ量を計測：上辺全体に台紙色の空がある場合を排除
            let centerStart = Int(Double(w) * 0.35)
            let centerEnd = Int(Double(w) * 0.65)
            var centerDropSum = 0.0
            let centerSamples = 7
            for i in 0..<centerSamples {
                let cx = min(w - 1, max(0, centerStart + (centerEnd - centerStart) * i / max(1, centerSamples - 1)))
                centerDropSum += Double(columnDrop(leftRGB, x: cx))
                centerDropSum += Double(columnDrop(rightRGB, x: cx))
            }
            let dropCenterRatio = (centerDropSum / Double(centerSamples * 2)) / Double(h)
            guard dropCenterRatio <= 0.12 else { return nil }

            // L 外側・R 外側の隅先端に十分な背景色が存在することを確認（片側欠けでの誤爆防止）
            var cornerHitsL = 0
            var cornerHitsR = 0
            let endY = min(10, maxScanY)
            let endX = min(10, maxScanX)
            if endY > 2 && endX > 2 {
                for dy in 2..<endY {
                    let y = isTop ? dy : (h - 1 - dy)
                    for dx in 2..<endX {
                        if isBg(leftRGB, dx, y) { cornerHitsL += 1 }
                        if isBg(rightRGB, w - 1 - dx, y) { cornerHitsR += 1 }
                    }
                }
            }
            guard cornerHitsL >= 6, cornerHitsR >= 6 else { return nil }

            var profile: [(fx: Double, fy: Double)] = []
            let stepX = max(1, maxScanX / 44)
            var dx = 2
            var flatRun = 0
            let symMinThreshold = max(4, Int(Double(h) * 0.02))
            while dx < maxScanX {
                let dL = columnDrop(leftRGB, x: dx)
                let dR = columnDrop(rightRGB, x: w - 1 - dx)
                let drop: Double
                let hi = Double(max(dL, dR))
                let lo = Double(min(dL, dR))
                if lo >= Double(symMinThreshold) || (dx <= stepX * 2 && lo >= 4.0) {
                    if hi > lo * 1.6 + Double(h) * 0.04 {
                        drop = lo
                    } else {
                        drop = (hi + lo) * 0.5
                    }
                } else if hi >= Double(symMinThreshold) && isTop {
                    // 片側に台紙ドロップが残っている場合、片側の暗部・汚れによる0急落を防ぐため重み付き平均
                    drop = (hi + lo * 2.0) / 3.0
                } else {
                    drop = lo
                }
                let fy = drop / Double(h)
                profile.append((Double(dx) / Double(w), fy))
                if !isTop && fy < 0.005 {
                    flatRun += 1
                    if flatRun >= 3 && profile.count >= 5 { break }
                } else {
                    flatRun = 0
                }
                dx += stepX
            }

            guard !profile.isEmpty else { return nil }
            // 単発の台紙ゴミ・シミによる 1 列急落（0 スパイク等）が curMax を永久ラッチするのを防ぐ 3 点メジアン平滑
            let smoothed: [(fx: Double, fy: Double)]
            if profile.count >= 3 {
                var tmp = profile
                for i in 1..<(profile.count - 1) {
                    let a = profile[i - 1].fy
                    let b = profile[i].fy
                    let c = profile[i + 1].fy
                    let med = max(min(a, b), min(max(a, b), c))
                    tmp[i] = (profile[i].fx, med)
                }
                smoothed = tmp
            } else {
                smoothed = profile
            }
            var mono: [(fx: Double, fy: Double)] = []
            mono.reserveCapacity(smoothed.count)
            var curMax = smoothed[0].fy
            for i in 0..<smoothed.count {
                let pt = smoothed[i]
                let clamped = (pt.fy > curMax + 0.02) ? curMax : pt.fy
                // 1〜2点連続の局所ディップ（シミ・境界ノイズ）で curMax が永久ラッチするのを防ぐ後方3点窓
                var winMax = pt.fy
                let winEnd = min(smoothed.count, i + 3)
                if i + 1 < winEnd {
                    for j in (i + 1)..<winEnd {
                        if smoothed[j].fy > winMax { winMax = smoothed[j].fy }
                    }
                }
                curMax = min(curMax, winMax)
                mono.append((pt.fx, clamped))
            }

            guard let maxFy = mono.prefix(3).map(\.fy).max(),
                  maxFy >= 0.035,
                  maxFy - dropCenterRatio >= 0.025 else {
                return nil
            }

            // モデルA: フラット天井＋左右2隅角丸の直接 L1 非対称楕円フィッティング
            var bestLoss = Double.greatestFiniteMagnitude
            var bestRx = 0.0
            var bestRy = 0.0
            var bestExp = 2.0
            for ixStep in 6...38 {
                let rx = Double(ixStep) * 0.01
                for iyStep in 6...34 {
                    let ry = Double(iyStep) * 0.01
                    guard rx >= ry * 0.60 && rx <= ry * 2.80 else { continue }
                    var loss = 0.0
                    for pt in mono {
                        let pred: Double
                        if pt.fx < rx {
                            let u = min(1.0, max(0.0, (rx - pt.fx) / rx))
                            pred = ry * (1.0 - sqrt(max(0.0, 1.0 - u * u)))
                        } else {
                            pred = 0.0
                        }
                        let diff = pred - pt.fy
                        loss += (diff < 0.0) ? (-2.6 * diff) : diff
                    }
                    if loss < bestLoss {
                        bestLoss = loss
                        bestRx = rx
                        bestRy = ry
                        bestExp = 2.0
                    }
                }
            }

            // モデルB（上部のみ）: 全幅深いドームアーチ（rx=0.50, ry=0.12...0.45, q=2.0...2.4）の L1 フィット比較
            if isTop {
                for iyStep in 12...45 {
                    let ry = Double(iyStep) * 0.01
                    for q in [2.0, 2.2, 2.4] {
                        var loss = 0.0
                        for pt in mono {
                            let u = min(1.0, max(0.0, (0.50 - pt.fx) / 0.50))
                            let pred = ry * (1.0 - sqrt(max(0.0, 1.0 - pow(u, q))))
                            let diff = pred - pt.fy
                            loss += (diff < 0.0) ? (-2.6 * diff) : diff
                        }
                        if loss < bestLoss {
                            bestLoss = loss
                            bestRx = 0.50
                            bestRy = ry
                            bestExp = q
                        }
                    }
                }
            }

            guard bestRx > 0.0 && bestRy > 0.0 else { return nil }
            let finalRx = min(0.50, bestRx)
            let finalRy = min(isTop ? 0.45 : 0.24, bestRy)
            return (finalRx, finalRy, bestExp)
        }

        // 色差ベース実測が色同系・斑点等で失敗／浅く止まった場合の上部専用「領域平坦性＋Sobel勾配」2変数直接アーチフィット
        func fitArchByEdgeAndRegion() -> (rxRatio: Double, ryRatio: Double, exp: Double)? {
            guard isTop, !topGradL.isEmpty, !topGradR.isEmpty, gradH >= 8 else { return nil }
            func medianCornerRGB(_ rgb: [UInt8], isLeftCorner: Bool) -> (r: Double, g: Double, b: Double)? {
                let xEnd = min(16, w / 16)
                let yEnd = min(16, h / 16)
                guard xEnd > 2, yEnd > 2 else { return nil }
                var rs: [Double] = [], gs: [Double] = [], bs: [Double] = []
                let cap = (xEnd - 2) * (yEnd - 2)
                rs.reserveCapacity(cap); gs.reserveCapacity(cap); bs.reserveCapacity(cap)
                for dy in 2..<yEnd {
                    let row = dy * w * 3
                    for dx in 2..<xEnd {
                        let x = isLeftCorner ? dx : (w - 1 - dx)
                        let i = row + x * 3
                        rs.append(Double(rgb[i]))
                        gs.append(Double(rgb[i + 1]))
                        bs.append(Double(rgb[i + 2]))
                    }
                }
                guard !rs.isEmpty else { return nil }
                rs.sort(); gs.sort(); bs.sort()
                let mid = rs.count / 2
                return (rs[mid], gs[mid], bs[mid])
            }
            guard let bgL = medianCornerRGB(leftRGB, isLeftCorner: true),
                  let bgR = medianCornerRGB(rightRGB, isLeftCorner: false) else { return nil }

            @inline(__always)
            func calcPBg(_ rgb: [UInt8], _ gradMap: [Double], _ x: Int, _ y: Int, _ bg: (r: Double, g: Double, b: Double)) -> Double {
                let idx = y * w + x
                let off = idx * 3
                let dist = max(abs(Double(rgb[off]) - bg.r), max(abs(Double(rgb[off + 1]) - bg.g), abs(Double(rgb[off + 2]) - bg.b)))
                let g = gradMap[idx]
                let pColor = 1.0 / (1.0 + exp((dist - 24.0) / 5.5))
                let texGate = (g <= 0.25) ? 1.0 : max(0.25, 1.0 - (g - 0.25) * 1.5)
                return pColor * texGate
            }

            let step = max(2, min(w, h) / 140)
            var ys: [Int] = []
            var yy = 1
            while yy < gradH - 1 { ys.append(yy); yy += step }
            guard ys.count >= 4 else { return nil }

            // アーチ頂点直下（中央帯 y ∈ 5%..15%）が均一な無地背景一色である場合（空・天井等）はアーチ誤検出を防ぐ
            let cyStart = max(1, Int(Double(h) * 0.05))
            let cyEnd = min(gradH - 1, max(cyStart + 1, Int(Double(h) * 0.15)))
            var centerBgSum = 0.0
            var centerBgCnt = 0
            for cy in stride(from: cyStart, to: cyEnd, by: step) {
                for cx in stride(from: Int(Double(w) * 0.35), to: w / 2, by: step) {
                    centerBgSum += calcPBg(leftRGB, topGradL, cx, cy, bgL)
                    centerBgSum += calcPBg(rightRGB, topGradR, w - 1 - cx, cy, bgR)
                    centerBgCnt += 2
                }
            }
            if centerBgCnt > 0 && (centerBgSum / Double(centerBgCnt)) >= 0.55 {
                return nil
            }

            struct ColCache {
                let fx: Double
                let xL: Int
                let xR: Int
                let pBgL: [Double]
                let pBgR: [Double]
            }
            var cols: [ColCache] = []
            var xx = 2
            while xx < w / 2 {
                let xR = w - 1 - xx
                var pL = [Double](); pL.reserveCapacity(ys.count)
                var pR = [Double](); pR.reserveCapacity(ys.count)
                for y in ys {
                    pL.append(calcPBg(leftRGB, topGradL, xx, y, bgL))
                    pR.append(calcPBg(rightRGB, topGradR, xR, y, bgR))
                }
                cols.append(ColCache(fx: Double(xx) / Double(w), xL: xx, xR: xR, pBgL: pL, pBgR: pR))
                xx += step
            }
            guard !cols.isEmpty else { return nil }

            func evalArchCost(ry: Double, q: Double) -> Double {
                var errSum = 0.0
                var cnt = 0
                var edgeSum = 0.0
                var edgeCnt = 0
                for col in cols {
                    let u = min(1.0, max(0.0, (0.50 - col.fx) / 0.50))
                    let yCurve = (ry > 0.0) ? (ry * Double(h) * (1.0 - sqrt(max(0.0, 1.0 - pow(u, q))))) : 0.0
                    for rIdx in 0..<ys.count {
                        let py = Double(ys[rIdx])
                        let pL = col.pBgL[rIdx]
                        let pR = col.pBgR[rIdx]
                        if py < yCurve {
                            errSum += (1.0 - pL) + (1.0 - pR)
                        } else {
                            errSum += 1.75 * pL + 1.75 * pR
                        }
                        cnt += 2
                    }
                    if ry > 0.0 {
                        let cy = Int(yCurve.rounded())
                        let yOut = max(0, min(gradH - 1, cy - 4))
                        let yIn = max(0, min(gradH - 1, cy + 4))
                        let pOutL = calcPBg(leftRGB, topGradL, col.xL, yOut, bgL)
                        let pOutR = calcPBg(rightRGB, topGradR, col.xR, yOut, bgR)
                        let pInL = calcPBg(leftRGB, topGradL, col.xL, yIn, bgL)
                        let pInR = calcPBg(rightRGB, topGradR, col.xR, yIn, bgR)
                        let dirContrastL = max(0.0, pOutL - pInL)
                        let dirContrastR = max(0.0, pOutR - pInR)
                        var maxGL = 0.0
                        var maxGR = 0.0
                        for dy in -2...2 {
                            let gy = max(0, min(gradH - 1, cy + dy))
                            let rowOff = gy * w
                            maxGL = max(maxGL, topGradL[rowOff + col.xL])
                            maxGR = max(maxGR, topGradR[rowOff + col.xR])
                        }
                        let bL = maxGL * (0.4 + 0.6 * dirContrastL)
                        let bR = maxGR * (0.4 + 0.6 * dirContrastR)
                        edgeSum += (bL + bR) * 0.5
                        edgeCnt += 1
                    }
                }
                let regionErr = errSum / Double(max(1, cnt))
                let edgeScore = (ry > 0.0 && edgeCnt > 0) ? (edgeSum / Double(edgeCnt)) : 0.0
                return regionErr - 0.14 * edgeScore
            }

            let squareCost = evalArchCost(ry: 0.0, q: 2.0)
            var bestCost = squareCost
            var bestRy = 0.0
            var bestQ = 2.0
            for q in [2.0, 2.2] {
                for ry in stride(from: 0.10, through: 0.45, by: 0.01) {
                    let cost = evalArchCost(ry: ry, q: q)
                    if cost < bestCost {
                        bestCost = cost
                        bestRy = ry
                        bestQ = q
                    }
                }
            }
            guard bestCost < squareCost - 0.020, bestRy >= 0.10 else { return nil }
            let outRx = (bestRy >= 0.18) ? 0.50 : 0.26
            return (outRx, min(0.45, bestRy), bestQ)
        }

        var colorRes: (rxRatio: Double, ryRatio: Double, exp: Double)? = nil
        for (ref, tol) in [(cardRGB, 24.0), (localBg, 18.0), (localBg, 14.0)] {
            if let res = tryMeasure(refCol: ref, tol: tol) {
                colorRes = res
                break
            }
        }
        if isTop {
            if let cRes = colorRes {
                return cRes
            } else {
                return fitArchByEdgeAndRegion()
            }
        }
        return colorRes
    }

    /// 上隅または下隅に残った元カードの台紙画素および境界縁線を、境界沿いの平坦な写真背景色（被写体・構造物を複製しない拡散補間）で外側へシームレスに補間する
    static func inpaintTopArchCornersWithPhotoBackground(
        leftRGB: inout [UInt8],
        rightRGB: inout [UInt8],
        width w: Int,
        height h: Int,
        cardRGB: (r: Double, g: Double, b: Double),
        globalCardRGB: (r: Double, g: Double, b: Double)? = nil,
        leftBoxStart: (x: Int, y: Int),
        rightBoxStart: (x: Int, y: Int),
        cardSize: (w: Int, h: Int),
        barrier: MountBarrierMap?,
        isTop: Bool = true
    ) {
        guard w >= 48, h >= 48, leftRGB.count >= w * h * 3, rightRGB.count >= w * h * 3 else { return }
        let maxCornerX = isTop ? min(w / 2, Int(Double(w) * 0.46)) : min(w / 2, Int(Double(w) * 0.28))
        let maxCornerY = isTop ? min(h / 2, Int(Double(h) * 0.28)) : min(h / 2, Int(Double(h) * 0.22))
        guard maxCornerX >= 8, maxCornerY >= 8 else { return }

        let useBarrier = (barrier != nil && barrier!.model.confidence >= 0.25)
        let cardLuma = (cardRGB.r + cardRGB.g + cardRGB.b) / 3.0
        let globalLuma = globalCardRGB.map { ($0.r + $0.g + $0.b) / 3.0 } ?? cardLuma
        let isPureWhiteCard = (cardLuma >= 242.0 || globalLuma >= 242.0)

        @inline(__always)
        func archEnvelopeY(_ dx: Int) -> Int {
            let u = min(1.0, max(0.0, Double(maxCornerX - dx) / Double(max(1, maxCornerX))))
            return Int((Double(maxCornerY) * (1.0 - sqrt(max(0.0, 1.0 - u * u)))).rounded())
        }

        func processCorner(_ rgb: inout [UInt8], boxStart: (x: Int, y: Int), isRightCorner: Bool) {
            @inline(__always)
            func xAt(_ dx: Int) -> Int { isRightCorner ? (w - 1 - dx) : dx }
            @inline(__always)
            func yAt(_ dy: Int) -> Int { isTop ? dy : (h - 1 - dy) }

            // 隅三角域 (dx + dy < 18) から局所台紙色を採取（明色台紙では外縁黒仕切り線・影画素を母数から除外）
            var cornerSamplesR: [Double] = []
            var cornerSamplesG: [Double] = []
            var cornerSamplesB: [Double] = []
            var cornerBgHits = 0
            var cornerTotal = 0
            let sampleLimX = min(16, maxCornerX)
            let sampleLimY = min(16, maxCornerY)
            for dy in 0..<sampleLimY {
                let row = yAt(dy) * w * 3
                for dx in 0..<sampleLimX where dx + dy < 18 {
                    let i = row + xAt(dx) * 3
                    let r = Double(rgb[i]), g = Double(rgb[i + 1]), b = Double(rgb[i + 2])
                    let luma = (r + g + b) / 3.0
                    if cardLuma > 130.0 && luma < 95.0 { continue }
                    cornerTotal += 1
                    let dCard = max(abs(r - cardRGB.r), max(abs(g - cardRGB.g), abs(b - cardRGB.b)))
                    let dGlob = globalCardRGB.map { max(abs(r - $0.r), max(abs(g - $0.g), abs(b - $0.b))) } ?? dCard
                    let minD = min(dCard, dGlob)
                    if minD <= 32.0 {
                        cornerBgHits += 1
                        cornerSamplesR.append(r)
                        cornerSamplesG.append(g)
                        cornerSamplesB.append(b)
                    }
                }
            }
            guard cornerTotal > 0,
                  cornerSamplesR.count >= 8,
                  Double(cornerBgHits) / Double(cornerTotal) >= 0.35 else {
                return
            }
            cornerSamplesR.sort(); cornerSamplesG.sort(); cornerSamplesB.sort()
            let mid = cornerSamplesR.count / 2
            let localBg = (r: cornerSamplesR[mid], g: cornerSamplesG[mid], b: cornerSamplesB[mid])

            @inline(__always)
            func isStrictMountPixel(_ x: Int, _ dy: Int) -> Bool {
                let y = yAt(dy)
                let i = (y * w + x) * 3
                let r = Double(rgb[i]), g = Double(rgb[i + 1]), b = Double(rgb[i + 2])
                if isPureWhiteCard {
                    let luma = (r + g + b) / 3.0
                    let chroma = max(r, max(g, b)) - min(r, min(g, b))
                    return luma >= 236.0 && chroma <= 18.0
                }
                let dLocal = max(abs(r - localBg.r), max(abs(g - localBg.g), abs(b - localBg.b)))
                let dCard = max(abs(r - cardRGB.r), max(abs(g - cardRGB.g), abs(b - cardRGB.b)))
                let dGlob = globalCardRGB.map { max(abs(r - $0.r), max(abs(g - $0.g), abs(b - $0.b))) } ?? dCard
                let minD = min(dLocal, min(dCard, dGlob))
                if minD > 28.0 { return false }
                if useBarrier, let bMap = barrier, cardSize.w > 1, cardSize.h > 1 {
                    let nx = Double(max(0, min(cardSize.w - 1, boxStart.x + x))) / Double(cardSize.w - 1)
                    let ny = Double(max(0, min(cardSize.h - 1, boxStart.y + y))) / Double(cardSize.h - 1)
                    if bMap.isConnectedBarrierAt(normX: nx, normY: ny) {
                        return minD <= 28.0
                    }
                }
                return minD <= (isTop ? 25.0 : 18.0)
            }

            // 外端 (dx = 0) から内側へ向かって各列の台紙終了行を特定（厳格単調減少＋楕円アーチ包絡線上限）
            var dropYs = [Int](repeating: 0, count: maxCornerX)
            var curUpperBound = maxCornerY - 3
            var zeroRun = 0
            var extremeDepthCols = 0
            for dx in 0..<maxCornerX {
                let x = xAt(dx)
                var hasEdgeMount = false
                var topIsDarkRule = true
                for tdy in 0..<min(6, maxCornerY) {
                    let ti = (yAt(tdy) * w + x) * 3
                    let tl = (Double(rgb[ti]) + Double(rgb[ti + 1]) + Double(rgb[ti + 2])) / 3.0
                    if !(cardLuma > 130.0 && tl < 95.0) { topIsDarkRule = false }
                    if isStrictMountPixel(x, tdy) {
                        hasEdgeMount = true
                        break
                    }
                }
                if !hasEdgeMount {
                    if dx < 8 && topIsDarkRule {
                        continue
                    }
                    zeroRun += 1
                    if zeroRun >= 5 && dx >= 12 { break }
                    continue
                }
                zeroRun = 0

                let envLim = archEnvelopeY(dx) + 2
                let scanLim = min(maxCornerY - 3, min(envLim, (dx < 8) ? (maxCornerY - 3) : curUpperBound))
                guard scanLim >= 1 else { break }
                var drop = 0
                for dy in 0..<scanLim {
                    if !isStrictMountPixel(x, dy)
                        && !isStrictMountPixel(x, dy + 1)
                        && !isStrictMountPixel(x, dy + 2) {
                        drop = dy
                        break
                    }
                    drop = dy + 1
                }
                if drop >= maxCornerY - 3 {
                    // 台紙が探索上限まで突き抜ける場合（空と台紙の完全同色化）は誤侵食防止のため安全抑制
                    extremeDepthCols += 1
                    if dx < 5 && extremeDepthCols >= 3 {
                        return
                    }
                    drop = 0
                }
                // 境界直下の暗いアーチ縁取り線 (最大 3px) のみを跨いでクリーンな写真境界へ進める
                if drop > 0 && drop + 2 < maxCornerY {
                    for _ in 0..<3 {
                        guard drop + 2 < maxCornerY && drop + 1 <= envLim else { break }
                        let iC = (yAt(drop) * w + x) * 3
                        let iN = (yAt(drop + 2) * w + x) * 3
                        let lC = (Double(rgb[iC]) + Double(rgb[iC + 1]) + Double(rgb[iC + 2])) / 3.0
                        let lN = (Double(rgb[iN]) + Double(rgb[iN + 1]) + Double(rgb[iN + 2])) / 3.0
                        if lN - lC >= 10.0 || isStrictMountPixel(x, drop) {
                            drop += 1
                        } else {
                            break
                        }
                    }
                }
                if drop > 0 {
                    let safeDrop = min(envLim, min(h / 2 - 4, drop + 2))
                    dropYs[dx] = safeDrop
                    curUpperBound = (dx < 8) ? safeDrop : min(curUpperBound, safeDrop)
                }
            }

            // 外縁 dx < 8 が黒仕切り線等で欠けた場合は直近内側有効列の高さで補完
            if let firstValid = (0..<min(10, maxCornerX)).first(where: { dropYs[$0] > 0 }), firstValid > 0 {
                for dx in 0..<firstValid where dropYs[dx] == 0 {
                    dropYs[dx] = min(archEnvelopeY(dx) + 2, dropYs[firstValid])
                }
            }

            // 列方向のノイズ平滑（3点中央値）＋ 単調非増加・楕円包絡線の厳格強制
            var smoothDrops = dropYs
            if maxCornerX >= 3 {
                for dx in 1..<(maxCornerX - 1) {
                    let a = dropYs[dx - 1], b = dropYs[dx], c = dropYs[dx + 1]
                    smoothDrops[dx] = max(min(a, b), min(max(a, b), c))
                }
            }
            for dx in 0..<maxCornerX {
                smoothDrops[dx] = min(smoothDrops[dx], archEnvelopeY(dx) + 2)
                if dx > 0 {
                    smoothDrops[dx] = min(smoothDrops[dx], smoothDrops[dx - 1])
                }
            }

            let activeEndDx = (0..<maxCornerX).reversed().first(where: { smoothDrops[$0] >= 2 }) ?? -1
            guard activeEndDx >= 2 else { return }

            // 境界直下の「構造物・暗部を避けた平坦な写真背景色」を列ごとに抽出
            var colBgColors = [(r: Double, g: Double, b: Double)?](repeating: nil, count: maxCornerX)
            for dx in 0...activeEndDx {
                let drop = smoothDrops[dx]
                guard drop >= 2 else { continue }
                let x = xAt(dx)
                let dyStart = min(h - 2, drop + 1)
                let dyEnd = min(h - 1, dyStart + 6)
                var bestScore = Double.greatestFiniteMagnitude
                var bestCol: (r: Double, g: Double, b: Double)? = nil
                for sdy in dyStart..<dyEnd {
                    let sy = yAt(sdy)
                    let i = (sy * w + x) * 3
                    let r = Double(rgb[i]), g = Double(rgb[i + 1]), b = Double(rgb[i + 2])
                    let luma = (r + g + b) / 3.0
                    // 縦・横の局所勾配を計算（平坦な空・壁ほどスコアが良い）
                    let syN = yAt(min(h - 1, sdy + 1))
                    let sxP = max(0, x - 1), sxN = min(w - 1, x + 1)
                    let iYN = (syN * w + x) * 3
                    let iXP = (sy * w + sxP) * 3
                    let iXN = (sy * w + sxN) * 3
                    let lYN = (Double(rgb[iYN]) + Double(rgb[iYN + 1]) + Double(rgb[iYN + 2])) / 3.0
                    let lXP = (Double(rgb[iXP]) + Double(rgb[iXP + 1]) + Double(rgb[iXP + 2])) / 3.0
                    let lXN = (Double(rgb[iXN]) + Double(rgb[iXN + 1]) + Double(rgb[iXN + 2])) / 3.0
                    let grad = abs(luma - lYN) + abs(lXN - lXP) * 0.5
                    let darkPenalty = max(0.0, 90.0 - luma) * 0.35
                    let score = grad + darkPenalty + Double(sdy - dyStart) * 1.5
                    if score < bestScore {
                        bestScore = score
                        bestCol = (r, g, b)
                    }
                }
                colBgColors[dx] = bestCol
            }

            // 暗い被写体（ヤシの葉・頭髪など）を除いた平坦背景帯 (40%..85%輝度) からコーナー代表背景色を算出
            var validCols: [(dx: Int, r: Double, g: Double, b: Double, luma: Double)] = []
            for dx in 0...activeEndDx {
                if let c = colBgColors[dx] {
                    validCols.append((dx, c.r, c.g, c.b, (c.r + c.g + c.b) / 3.0))
                }
            }
            guard !validCols.isEmpty else { return }
            let sortedByLuma = validCols.sorted { $0.luma < $1.luma }
            let cornerPhotoBgLuma = sortedByLuma[sortedByLuma.count * 2 / 3].luma
            let loBand = (sortedByLuma.count * 2) / 5
            let hiBand = max(loBand, (sortedByLuma.count * 17) / 20)
            let flatBand = Array(sortedByLuma[loBand...min(sortedByLuma.count - 1, hiBand)])
            let flatMid = flatBand[flatBand.count / 2]
            let baseCornerBg = (r: flatMid.r, g: flatMid.g, b: flatMid.b)

            // 暗部列を baseCornerBg に置換した上で、広い水平平滑半径 (-rad...rad) で列間の縦ストライプを完全に消去
            var filteredCols = [(r: Double, g: Double, b: Double)](repeating: baseCornerBg, count: activeEndDx + 1)
            for dx in 0...activeEndDx {
                if let c = colBgColors[dx] {
                    let l = (c.r + c.g + c.b) / 3.0
                    filteredCols[dx] = (l < cornerPhotoBgLuma - 16.0) ? baseCornerBg : c
                }
            }
            let rad = max(16, activeEndDx / 3)
            var smoothCols = [(r: Double, g: Double, b: Double)](repeating: baseCornerBg, count: activeEndDx + 1)
            for dx in 0...activeEndDx {
                var rSum = 0.0, gSum = 0.0, bSum = 0.0, wSum = 0.0
                for off in -rad...rad {
                    let nx = dx + off
                    guard nx >= 0 && nx <= activeEndDx else { continue }
                    let c = filteredCols[nx]
                    let wt = exp(-Double(off * off) / (2.0 * Double(rad * rad) * 0.25))
                    rSum += c.r * wt; gSum += c.g * wt; bSum += c.b * wt; wSum += wt
                }
                if wSum > 0 {
                    smoothCols[dx] = (rSum / wSum, gSum / wSum, bSum / wSum)
                }
            }

            // 内側端（肩付近）のクリーンな写真境界色も取得し、外側隅に向かって滑らかにブレンド
            let innerAnchorX = xAt(min(w - 1, activeEndDx + 3))
            var innerR = 0.0, innerG = 0.0, innerB = 0.0, innerCnt = 0.0
            for tdy in 1..<min(5, h) {
                let i = (yAt(tdy) * w + innerAnchorX) * 3
                innerR += Double(rgb[i]); innerG += Double(rgb[i + 1]); innerB += Double(rgb[i + 2]); innerCnt += 1.0
            }
            let rawInnerBg = innerCnt > 0
                ? (r: innerR / innerCnt, g: innerG / innerCnt, b: innerB / innerCnt)
                : baseCornerBg
            let innerLuma = (rawInnerBg.r + rawInnerBg.g + rawInnerBg.b) / 3.0
            let innerBg = (innerLuma < cornerPhotoBgLuma - 18.0) ? baseCornerBg : rawInnerBg

            // 構造物を一切コピーせず、平坦背景色の広域2D拡散補間＋微細紙グレイン＋4px境界フェザリングで縦筋ゼロに埋める
            let featherAlphas = [0.25, 0.50, 0.75, 0.90]
            for dx in 0...activeEndDx {
                let drop = smoothDrops[dx]
                guard drop >= 2 else { continue }
                let x = xAt(dx)
                let colC = smoothCols[dx]
                let rowSpan = max(1.0, Double(drop))

                for dy in 0..<drop {
                    let y = yAt(dy)
                    let distFromBoundary = drop - 1 - dy
                    // 境界付近は smoothCols[dx]、隅先端へ向かうほど代表平場色 baseCornerBg へ速やかに収束（縦ストライプ防止）
                    let tBase = min(1.0, Double(max(0, distFromBoundary)) / max(6.0, rowSpan * 0.45))
                    let localR = colC.r * (1.0 - tBase) + baseCornerBg.r * tBase
                    let localG = colC.g * (1.0 - tBase) + baseCornerBg.g * tBase
                    let localB = colC.b * (1.0 - tBase) + baseCornerBg.b * tBase
                    let tVert = Double(dy) / rowSpan
                    let mixInner = (1.0 - tVert) * 0.35
                    var br = localR * (1.0 - mixInner) + innerBg.r * mixInner
                    var bg = localG * (1.0 - mixInner) + innerBg.g * mixInner
                    var bb = localB * (1.0 - mixInner) + innerBg.b * mixInner

                    // 微細なヴィンテージ紙粒状ノイズ（19世紀印画紙の質感を保ち、のっぺり感をなくす）
                    let h1 = UInt64(truncatingIfNeeded: x &* 73856093) ^ UInt64(truncatingIfNeeded: y &* 19349663) ^ 0x9e3779b97f4a7c15
                    let h2 = (h1 ^ (h1 >> 30)) &* 0xbf58476d1ce4e5b9
                    let grain = (Double(h2 & 0xff) / 255.0 - 0.5) * 4.5
                    br += grain; bg += grain; bb += grain * 0.85

                    let dstI = (y * w + x) * 3
                    // 最内縁 4px は元写真画素とソフトフェザーブレンド
                    if distFromBoundary < 4 {
                        let alpha = featherAlphas[distFromBoundary]
                        let inv = 1.0 - alpha
                        br = br * alpha + Double(rgb[dstI]) * inv
                        bg = bg * alpha + Double(rgb[dstI + 1]) * inv
                        bb = bb * alpha + Double(rgb[dstI + 2]) * inv
                    }
                    rgb[dstI]     = UInt8(max(0, min(255, Int(br.rounded()))))
                    rgb[dstI + 1] = UInt8(max(0, min(255, Int(bg.rounded()))))
                    rgb[dstI + 2] = UInt8(max(0, min(255, Int(bb.rounded()))))
                }
            }
        }

        processCorner(&leftRGB, boxStart: leftBoxStart, isRightCorner: false)
        processCorner(&leftRGB, boxStart: leftBoxStart, isRightCorner: true)
        processCorner(&rightRGB, boxStart: rightBoxStart, isRightCorner: false)
        processCorner(&rightRGB, boxStart: rightBoxStart, isRightCorner: true)
    }

    /// 外側コーナー（L左上・R右上）の実測台紙深さプロファイルを左右対称に全4上隅へ適用し、
    /// 中央谷間の数字（594等）やその下のグレー台紙・白フリンジを完全に黒マスク化する
    static func cleanSymmetricTopArchShoulders(
        _ leftRGB: inout [UInt8],
        _ rightRGB: inout [UInt8],
        width w: Int,
        height h: Int,
        cardRGB: (r: Double, g: Double, b: Double)
    ) {
        let tol = 25.0
        let maxScanX = min(w / 2, Int(Double(w) * 0.42))
        let maxScanY = min(h / 2, Int(Double(h) * 0.36))
        guard maxScanX >= 12, maxScanY >= 12 else { return }

        func isCard(_ rgb: [UInt8], _ x: Int, _ y: Int) -> Bool {
            let idx = (y * w + x) * 3
            let dr = abs(Double(rgb[idx]) - cardRGB.r)
            let dg = abs(Double(rgb[idx + 1]) - cardRGB.g)
            let db = abs(Double(rgb[idx + 2]) - cardRGB.b)
            return max(dr, max(dg, db)) <= tol
        }

        let safetyInsetY = max(4, Int(Double(h) * 0.006))
        for dx in 0..<maxScanX {
            var dropL = 0
            for y in 0..<(maxScanY - 7) {
                var nonCard = 0
                for k in 0..<7 {
                    if !isCard(leftRGB, dx, y + k) { nonCard += 1 }
                }
                if nonCard >= 6 { dropL = y; break }
            }
            var dropR = 0
            let rx = w - 1 - dx
            for y in 0..<(maxScanY - 7) {
                var nonCard = 0
                for k in 0..<7 {
                    if !isCard(rightRGB, rx, y + k) { nonCard += 1 }
                }
                if nonCard >= 6 { dropR = y; break }
            }
            let drop = max(dropL, dropR)
            guard drop > 2 else { continue }
            let maskEndY = min(maxScanY, drop + safetyInsetY)
            let xLeft = dx
            let xRight = w - 1 - dx
            for y in 0..<maskEndY {
                let iLL = (y * w + xLeft) * 3
                let iLR = (y * w + xRight) * 3
                leftRGB[iLL] = 0; leftRGB[iLL + 1] = 0; leftRGB[iLL + 2] = 0
                leftRGB[iLR] = 0; leftRGB[iLR + 1] = 0; leftRGB[iLR + 2] = 0
                rightRGB[iLL] = 0; rightRGB[iLL + 1] = 0; rightRGB[iLL + 2] = 0
                rightRGB[iLR] = 0; rightRGB[iLR + 1] = 0; rightRGB[iLR + 2] = 0
            }
        }
    }

    /// フル解像度 RGB 画像の上部 4 隅で、台紙の RGB 色（緑台紙・セピア空の区別を含む）から上部角丸半径（直角=0.0含む）を実測する
    static func measureTopArchRadiusRGB(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width w: Int,
        height h: Int,
        cardRGB: (r: Double, g: Double, b: Double)
    ) -> Double? {
        guard w >= 64, h >= 64, leftRGB.count >= w * h * 3, rightRGB.count >= w * h * 3 else { return nil }
        // まず上隅先端 2.2% × 2.2% に台紙色が存在しない（長方形プリントの直角上隅）なら 0.0 を返す
        if isCornersSquareRGB(leftRGB: leftRGB, rightRGB: rightRGB, width: w, height: h, cardRGB: cardRGB, isTop: true) {
            return 0.0
        }

        let cw = max(8, Int(Double(w) * 0.34))
        let ch = max(8, Int(Double(h) * 0.38))
        let areaScale = max(1.0, 0.2146018 * Double(w * h))
        let tol = 24.0

        func cornerRadius(_ rgb: [UInt8], isRight: Bool) -> Double {
            var count = 0
            rgb.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return }
                func rgbAt(_ x: Int, _ y: Int) -> (r: Double, g: Double, b: Double) {
                    let cx = min(w - 1, max(0, x))
                    let cy = min(h - 1, max(0, y))
                    let i = (cy * w + cx) * 3
                    return (Double(base[i]), Double(base[i + 1]), Double(base[i + 2]))
                }
                for dy in 0..<ch {
                    let maxDX = min(cw, Int(Double(cw) * (1.05 - Double(dy) / Double(ch))))
                    guard maxDX > 0 else { continue }
                    for dx in 0..<maxDX {
                        let x = isRight ? (w - 1 - dx) : dx
                        let p = rgbAt(x, dy)
                        guard abs(p.r - cardRGB.r) <= tol,
                              abs(p.g - cardRGB.g) <= tol,
                              abs(p.b - cardRGB.b) <= tol else { continue }
                        let px = rgbAt(isRight ? (x - 2) : (x + 2), dy)
                        let py = rgbAt(x, dy + 2)
                        let dxMax = max(abs(p.r - px.r), max(abs(p.g - px.g), abs(p.b - px.b)))
                        let dyMax = max(abs(p.r - py.r), max(abs(p.g - py.g), abs(p.b - py.b)))
                        if dxMax <= 18.0 && dyMax <= 18.0 {
                            count += 1
                        }
                    }
                }
            }
            return sqrt(Double(count) / areaScale)
        }

        let tlL = cornerRadius(leftRGB, isRight: false)
        let trL = cornerRadius(leftRGB, isRight: true)
        let tlR = cornerRadius(rightRGB, isRight: false)
        let trR = cornerRadius(rightRGB, isRight: true)
        let rMinPair = min((tlL + tlR) * 0.5, (trL + trR) * 0.5)
        guard rMinPair > 0.01 else { return 0.0 }
        // 外周インセット（0.4%〜0.8%）で削られた台紙縁の補正分 +0.03 を加算
        return rMinPair + 0.03
    }

    /// コーナー形状計測用の背景色を決定する。
    /// 台紙のない純白背景（luma >= 244, 例: 白抜きアーチ画像）や純黒背景（luma <= 12）が
    /// 4隅すべてに広がり、かつ中央辺縁部には広がっていない場合はその背景色を優先する。
    static func resolveCornerBackgroundRGB(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width w: Int,
        height h: Int,
        cardRGB: (r: Double, g: Double, b: Double)?,
        isTop: Bool
    ) -> (r: Double, g: Double, b: Double)? {
        guard w >= 32, h >= 32, leftRGB.count >= w * h * 3, rightRGB.count >= w * h * 3 else {
            return cardRGB
        }
        let ix = max(2, Int(Double(w) * 0.006))
        let iy = max(2, Int(Double(h) * 0.006))
        let cw = max(3, Int(Double(w) * 0.022))
        let ch = max(3, Int(Double(h) * 0.022))
        let y0 = isTop ? min(h - ch, iy) : max(0, h - iy - ch)
        let xR = max(0, w - ix - cw)

        func extremeRatios(_ rgb: [UInt8], xStart: Int, xEnd: Int, yStart: Int, yEnd: Int) -> (white: Double, black: Double) {
            var total = 0, wCnt = 0, bCnt = 0
            rgb.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return }
                for y in yStart..<yEnd {
                    let row = y * w * 3
                    for x in xStart..<xEnd {
                        let i = row + x * 3
                        let luma = (Double(base[i]) + Double(base[i + 1]) + Double(base[i + 2])) / 3.0
                        total += 1
                        if luma >= 244.0 { wCnt += 1 }
                        if luma <= 12.0 { bCnt += 1 }
                    }
                }
            }
            guard total > 0 else { return (0.0, 0.0) }
            return (Double(wCnt) / Double(total), Double(bCnt) / Double(total))
        }

        let patches = [
            extremeRatios(leftRGB, xStart: ix, xEnd: ix + cw, yStart: y0, yEnd: y0 + ch),
            extremeRatios(leftRGB, xStart: xR, xEnd: xR + cw, yStart: y0, yEnd: y0 + ch),
            extremeRatios(rightRGB, xStart: ix, xEnd: ix + cw, yStart: y0, yEnd: y0 + ch),
            extremeRatios(rightRGB, xStart: xR, xEnd: xR + cw, yStart: y0, yEnd: y0 + ch),
        ]
        let cx0 = max(0, Int(Double(w) * 0.38))
        let cx1 = min(w, max(cx0 + 1, Int(Double(w) * 0.62)))
        let midL = extremeRatios(leftRGB, xStart: cx0, xEnd: cx1, yStart: y0, yEnd: y0 + ch)
        let midR = extremeRatios(rightRGB, xStart: cx0, xEnd: cx1, yStart: y0, yEnd: y0 + ch)
        let centerWhite = (midL.white + midR.white) * 0.5
        let centerBlack = (midL.black + midR.black) * 0.5

        let minWhite = patches.map(\.white).min() ?? 0.0
        if minWhite >= 0.85 && centerWhite < 0.35 {
            return (255.0, 255.0, 255.0)
        }
        let minBlack = patches.map(\.black).min() ?? 0.0
        let cardLuma = cardRGB.map { ($0.r + $0.g + $0.b) / 3.0 }
        if minBlack >= 0.85 && centerBlack < 0.35 && (cardLuma == nil || cardLuma! > 28.0) {
            return (0.0, 0.0, 0.0)
        }
        return cardRGB
    }

    /// 切り出し画像の上部または下部 4 隅（最外縁インセット内 2.2% × 2.2%）で背景 RGB 色との一致率を昇順で返す
    static func cornerCardRatiosRGB(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width w: Int,
        height h: Int,
        cardRGB: (r: Double, g: Double, b: Double),
        isTop: Bool
    ) -> [Double] {
        guard w >= 32, h >= 32, leftRGB.count >= w * h * 3, rightRGB.count >= w * h * 3 else {
            return [0.0, 0.0, 0.0, 0.0]
        }
        let ix = max(2, Int(Double(w) * 0.006))
        let iy = max(2, Int(Double(h) * 0.006))
        let cw = max(3, Int(Double(w) * 0.022))
        let ch = max(3, Int(Double(h) * 0.022))
        let tol = 24.0

        func cornerCardRatio(_ rgb: [UInt8], xStart: Int, yStart: Int) -> Double {
            var count = 0
            var match = 0
            rgb.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return }
                for y in yStart..<(yStart + ch) {
                    let row = y * w * 3
                    for x in xStart..<(xStart + cw) {
                        let i = row + x * 3
                        let dr = abs(Double(base[i]) - cardRGB.r)
                        let dg = abs(Double(base[i + 1]) - cardRGB.g)
                        let db = abs(Double(base[i + 2]) - cardRGB.b)
                        count += 1
                        if max(dr, max(dg, db)) <= tol { match += 1 }
                    }
                }
            }
            return count > 0 ? Double(match) / Double(count) : 0.0
        }

        let y0 = isTop ? min(h - ch, iy) : max(0, h - iy - ch)
        let xR = max(0, w - ix - cw)
        return [
            cornerCardRatio(leftRGB, xStart: ix, yStart: y0),
            cornerCardRatio(leftRGB, xStart: xR, yStart: y0),
            cornerCardRatio(rightRGB, xStart: ix, yStart: y0),
            cornerCardRatio(rightRGB, xStart: xR, yStart: y0),
        ].sorted()
    }

    /// 切り出し画像の上部または下部 4 隅（最外縁インセット内 2.2% × 2.2%）で台紙 RGB 色との一致率を調べ、
    /// 写真本体が隅まで詰まっている（＝角丸ではなく直角）かを自動判定する
    static func isCornersSquareRGB(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width w: Int,
        height h: Int,
        cardRGB: (r: Double, g: Double, b: Double),
        isTop: Bool
    ) -> Bool {
        let ratios = cornerCardRatiosRGB(leftRGB: leftRGB, rightRGB: rightRGB, width: w, height: h, cardRGB: cardRGB, isTop: isTop)
        // 下位 2 隅の平均が 30% 未満なら、写真本体が直角の角まで入っているとみなす
        return (ratios[0] + ratios[1]) * 0.5 < 0.30
    }

    /// 左右外端（cLx0, cRx1）に台紙 RGB と同色の均一な帯（緑台紙等）が連続して残っている場合のみ内側へトリミングする
    /// 左右外端（cLx0, cRx1）の均一台紙帯・縦書き文字マージン（外側文字+内側ギャップ+細枠線）・縦黒枠バンドおよび中央仕切り黒線を検出し、
    /// 写真本体の垂直境界線まで安全かつ正確にトリミングする
    static func trimOuterCardColumnsRGB(
        rgb: [UInt8],
        srcW: Int,
        srcH: Int,
        cLx0: inout Int,
        cLx1: inout Int,
        cLy0: Int,
        cLy1: Int,
        cRx0: inout Int,
        cRx1: inout Int,
        cRy0: Int,
        cRy1: Int,
        cardRGB: (r: Double, g: Double, b: Double)
    ) {
        guard srcW >= 64, srcH >= 64, rgb.count >= srcW * srcH * 3 else { return }
        let tol = 28.0
        let cardLuma = (cardRGB.r + cardRGB.g + cardRGB.b) / 3.0

        struct ColMetrics {
            let bgRatio: Double
            let inkRatio: Double
            let darkRatio: Double
            let meanLuma: Double
            let std: Double
        }

        func analyzeCol(x: Int, y0: Int, y1: Int) -> ColMetrics {
            let h = y1 - y0
            guard h >= 16, x >= 0, x < srcW else {
                return ColMetrics(bgRatio: 0, inkRatio: 0, darkRatio: 0, meanLuma: 0, std: 255)
            }
            let sy0 = max(0, y0 + h / 7)
            let sy1 = min(srcH, y1 - h / 7)
            let step = max(1, (sy1 - sy0) / 64)
            var count = 0
            var bgCnt = 0
            var inkCnt = 0
            var darkCnt = 0
            var sum = 0.0
            var sumSq = 0.0
            rgb.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return }
                var y = sy0
                while y < sy1 {
                    let i = (y * srcW + x) * 3
                    let r = Double(base[i])
                    let g = Double(base[i + 1])
                    let b = Double(base[i + 2])
                    let luma = (r + g + b) / 3.0
                    sum += luma
                    sumSq += luma * luma
                    count += 1
                    if max(abs(r - cardRGB.r), max(abs(g - cardRGB.g), abs(b - cardRGB.b))) <= tol {
                        bgCnt += 1
                    } else if cardLuma >= 120.0 ? (luma <= cardLuma - 22.0) : (luma >= cardLuma + 22.0) {
                        inkCnt += 1
                    }
                    if luma <= 92.0 {
                        darkCnt += 1
                    }
                    y += step
                }
            }
            guard count >= 8 else {
                return ColMetrics(bgRatio: 0, inkRatio: 0, darkRatio: 0, meanLuma: 0, std: 255)
            }
            let mean = sum / Double(count)
            let std = sqrt(max(0.0, sumSq / Double(count) - mean * mean))
            return ColMetrics(
                bgRatio: Double(bgCnt) / Double(count),
                inkRatio: Double(inkCnt) / Double(count),
                darkRatio: Double(darkCnt) / Double(count),
                meanLuma: mean,
                std: std
            )
        }

        // 外側から内側へ向かって最大 12% 範囲でマージン/縦文字/黒枠境界を探索（dir = +1: cLx0→右, -1: cRx1-1→左）
        func scanOuterEdge(startEdge: Int, dir: Int, widthBound: Int, y0: Int, y1: Int) -> Int? {
            let maxTrim = min(Int(Double(widthBound) * 0.12), max(4, widthBound - 64))
            guard maxTrim >= 4 else { return nil }

            // 開始位置の外側にすでに明るい台紙色があるか事前チェック（U-Netが黒枠の直前で止まったケース向け）
            var outerEdgeHasCard = false
            for back in 1...8 {
                let bx = startEdge - dir * back
                if bx >= 0 && bx < srcW {
                    let st = analyzeCol(x: bx, y0: y0, y1: y1)
                    if st.bgRatio >= 0.45 {
                        outerEdgeHasCard = true
                        break
                    }
                }
            }

            var cols: [ColMetrics] = []
            cols.reserveCapacity(maxTrim)
            var photoMissStreak = 0
            for dx in 0..<maxTrim {
                let x = dir > 0 ? (startEdge + dx) : (startEdge - dx)
                let st = analyzeCol(x: x, y0: y0, y1: y1)
                cols.append(st)
                let isMarginLike =
                    st.bgRatio >= 0.42 ||
                    st.darkRatio >= 0.64 ||
                    (st.bgRatio >= 0.24 && (st.bgRatio + st.inkRatio) >= 0.74)
                if isMarginLike {
                    photoMissStreak = 0
                } else {
                    photoMissStreak += 1
                    // 連続4列以上、純粋な写真テクスチャが続いたら探索打ち切り（写真内誤侵食を防止）
                    if photoMissStreak >= 4 {
                        break
                    }
                }
            }

            let validLen = cols.count - photoMissStreak
            guard validLen >= 1 else { return nil }

            // 1. 最も内側にある連続クリーン台紙ギャップ（または外側文字を越えた境界クリーンギャップ）終端を探す
            // ただし、一度でも明確な写真テクスチャ（bgRatio < 0.35 かつ darkRatio < 0.50、または std >= 26.0 かつ bgRatio < 0.55）に入った後は写真内部の空・壁とみなして停止
            var pureRun = 0
            var bestCutIdx: Int? = nil
            var prefixBgSum = 0.0
            for idx in 0..<validLen {
                let st = cols[idx]
                if (st.bgRatio < 0.35 && st.darkRatio < 0.50) || (st.std >= 26.0 && st.bgRatio < 0.55) {
                    break
                }
                prefixBgSum += st.bgRatio
                let isPure = st.bgRatio >= 0.78 && st.std <= 14.0
                let prevIsNearPure = idx > 0 && cols[idx - 1].bgRatio >= 0.74
                if isPure {
                    pureRun += 1
                    if idx < 4 || pureRun >= 2 || (prevIsNearPure && st.std <= 15.0) {
                        let meanPrefixBg = prefixBgSum / Double(idx + 1)
                        if meanPrefixBg >= 0.42 {
                            bestCutIdx = idx + 1
                        }
                    }
                } else {
                    pureRun = 0
                }
            }

            // 1b. 上記純粋台紙境界の直内側に 1〜6px の暗い縦枠線・縁取りがある場合は黒枠の内側まで進める
            if let cut = bestCutIdx {
                var adv = cut
                let maxDarkBorder = min(validLen, cut + 8)
                while adv < maxDarkBorder && cols[adv].darkRatio >= 0.62 && cols[adv].std <= 30.0 {
                    adv += 1
                }
                if adv > cut {
                    bestCutIdx = adv
                }
            }

            // 2. 太い縦黒枠（cardLuma >= 115 の明台紙カードで外周に明るい台紙を伴う均一縦黒バンド）を検出
            if cardLuma >= 115.0 {
                let maxDarkBand = max(5, Int(Double(widthBound) * 0.065))
                var darkRun = 0
                var darkSumLuma = 0.0
                var hasOuterCard = outerEdgeHasCard
                for idx in 0..<validLen {
                    let st = cols[idx]
                    if st.bgRatio >= 0.48 {
                        hasOuterCard = true
                    }
                    // 黒枠始まり1列目の抗エイリアス滲みだけ darkRatio >= 0.72 && 次が濃厚黒枠なら開始可
                    let isStartAntiAlias = darkRun == 0 && idx + 1 < validLen
                        && st.darkRatio >= 0.72 && cols[idx + 1].darkRatio >= 0.88 && st.std <= 20.0
                    if (st.darkRatio >= 0.88 && st.std <= 16.0 && st.meanLuma <= 55.0) || isStartAntiAlias {
                        darkRun += 1
                        darkSumLuma += st.meanLuma
                        if darkRun >= 2 && darkRun <= maxDarkBand && (hasOuterCard || idx <= 6) {
                            let nextIdx = idx + 1
                            if nextIdx < cols.count {
                                let darkMean = darkSumLuma / Double(darkRun)
                                let nextCol = cols[nextIdx]
                                if nextCol.darkRatio < 0.55
                                    && (nextCol.meanLuma >= darkMean + 12.0 || nextCol.std >= 12.0) {
                                    bestCutIdx = max(bestCutIdx ?? 0, nextIdx)
                                }
                            }
                        }
                    } else {
                        darkRun = 0
                        darkSumLuma = 0.0
                    }
                }
            }

            guard let finalSteps = bestCutIdx, finalSteps > 0 else { return nil }
            return dir > 0 ? (startEdge + finalSteps) : (startEdge - finalSteps + 1)
        }

        let candLx0 = scanOuterEdge(startEdge: cLx0, dir: 1, widthBound: cLx1 - cLx0, y0: cLy0, y1: cLy1)
        let candRx1 = scanOuterEdge(startEdge: cRx1 - 1, dir: -1, widthBound: cRx1 - cRx0, y0: cRy0, y1: cRy1)

        let origLW = cLx1 - cLx0
        let origRW = cRx1 - cRx0
        let nextLW = (candLx0.map { $0 > cLx0 && cLx1 - $0 >= 64 ? cLx1 - $0 : origLW }) ?? origLW
        let nextRW = (candRx1.map { $0 < cRx1 && $0 - cRx0 >= 64 ? $0 - cRx0 : origRW }) ?? origRW

        // 片側だけが反対側の幅を大きく下回る（8%以上狭い）過剰トリムは、写真内部の無地背景（空・壁等）への誤侵食とみなして抑止する
        if let newLx0 = candLx0, newLx0 > cLx0 && cLx1 - newLx0 >= 64 {
            if Double(nextLW) >= Double(nextRW) * 0.92 {
                cLx0 = newLx0
            }
        }

        if let newRx1 = candRx1, newRx1 < cRx1 && newRx1 - cRx0 >= 64 {
            if Double(nextRW) >= Double(nextLW) * 0.92 {
                cRx1 = newRx1
            }
        }

        // 3. 中央セパレータ（cLx1, cRx0）の細い黒仕切り線のみを安全に除去（暗い椅子・着物等の被写体保護）
        if cardLuma >= 115.0 {
            let maxCenterTrimL = min(4, max(1, (cLx1 - cLx0) / 80))
            var trimmedL = cLx1
            for dx in 0..<maxCenterTrimL {
                let x = cLx1 - 1 - dx
                let st = analyzeCol(x: x, y0: cLy0, y1: cLy1)
                if st.darkRatio >= 0.90 && st.std <= 14.0 && st.meanLuma <= 48.0 {
                    trimmedL = x
                } else {
                    break
                }
            }
            if trimmedL < cLx1 && trimmedL - cLx0 >= 64 {
                cLx1 = trimmedL
            }

            let maxCenterTrimR = min(4, max(1, (cRx1 - cRx0) / 80))
            var trimmedR = cRx0
            for dx in 0..<maxCenterTrimR {
                let x = cRx0 + dx
                let st = analyzeCol(x: x, y0: cRy0, y1: cRy1)
                if st.darkRatio >= 0.90 && st.std <= 14.0 && st.meanLuma <= 48.0 {
                    trimmedR = x + 1
                } else {
                    break
                }
            }
            if trimmedR > cRx0 && cRx1 - trimmedR >= 64 {
                cRx0 = trimmedR
            }
        }
    }

    /// 過剰トリムされた左右外端および密着カードの中央継ぎ目ギャップを、台紙境界・外周連結バリア・勾配継ぎ目に沿って外側へ復元する
    static func recoverOvercroppedHorizontalEdgesRGB(
        rgb: [UInt8],
        srcW: Int,
        srcH: Int,
        cLx0: inout Int,
        cLx1: inout Int,
        cLy0: Int,
        cLy1: Int,
        cRx0: inout Int,
        cRx1: inout Int,
        cRy0: Int,
        cRy1: Int,
        cardRGB: (r: Double, g: Double, b: Double),
        barrier: MountBarrierMap?
    ) {
        guard srcW >= 64, srcH >= 64, rgb.count >= srcW * srcH * 3 else { return }
        let tol = 26.0
        let cardLuma = (cardRGB.r + cardRGB.g + cardRGB.b) / 3.0
        let hasValidBarrier = (barrier != nil && barrier!.model.confidence >= 0.25)

        func analyzeVerticalCol(x: Int, yStart: Int, yEnd: Int) -> (bgRatio: Double, darkRatio: Double, meanLuma: Double, std: Double, barrierRatio: Double, isScanMargin: Bool) {
            guard x >= 0, x < srcW, yEnd > yStart + 8 else {
                return (1.0, 0.0, cardLuma, 0.0, 1.0, true)
            }
            let step = max(1, (yEnd - yStart) / 64)
            let normX = Double(x) / Double(max(1, srcW - 1))
            var bgCnt = 0, darkCnt = 0, barCnt = 0, n = 0
            var sum = 0.0, sumSq = 0.0
            rgb.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return }
                var y = yStart
                while y < yEnd {
                    let i = (y * srcW + x) * 3
                    let r = Double(base[i]), g = Double(base[i + 1]), b = Double(base[i + 2])
                    let luma = (r + g + b) / 3.0
                    sum += luma; sumSq += luma * luma
                    n += 1
                    if max(abs(r - cardRGB.r), max(abs(g - cardRGB.g), abs(b - cardRGB.b))) <= tol {
                        bgCnt += 1
                    }
                    if luma <= 78.0 {
                        darkCnt += 1
                    }
                    if hasValidBarrier, let bar = barrier,
                       bar.isConnectedBarrierAt(normX: normX, normY: Double(y) / Double(max(1, srcH - 1))) {
                        barCnt += 1
                    }
                    y += step
                }
            }
            guard n > 0 else { return (1.0, 0.0, cardLuma, 0.0, 1.0, true) }
            let ml = sum / Double(n)
            let std = sqrt(max(0.0, sumSq / Double(n) - ml * ml))
            let bRatio = Double(bgCnt) / Double(n)
            let dRatio = Double(darkCnt) / Double(n)
            let barRatio = hasValidBarrier ? (Double(barCnt) / Double(n)) : 0.0
            let isScan = (std <= 12.0 && (ml >= 228.0 || ml <= 28.0))
            return (bRatio, dRatio, ml, std, barRatio, isScan)
        }

        let maxExpandX = min(Int(Double(srcW) * 0.06), max(8, srcW / 16))

        // 1. 左外端 (cLx0) を外側（左）へ復元
        do {
            let lh = max(16, cLy1 - cLy0)
            let yStart = max(0, cLy0 + lh / 5)
            let yEnd = min(srcH, cLy1 - (lh * 3) / 20)
            var candX = cLx0
            let limitX = max(1, cLx0 - maxExpandX)
            if cLx0 - 1 >= limitX {
                for x in stride(from: cLx0 - 1, through: limitX, by: -1) {
                    let st = analyzeVerticalCol(x: x, yStart: yStart, yEnd: yEnd)
                    if st.isScanMargin || st.barrierRatio >= 0.25 { break }
                    if st.bgRatio >= 0.45 && st.std < 14.0 { break }
                    // 明色台紙上の太い黒枠でない限り写真構造として外へ拡張
                    if st.std >= 16.0 || st.bgRatio < 0.35 {
                        candX = x
                    } else {
                        break
                    }
                }
            }
            if candX < cLx0 - 1 {
                cLx0 = min(cLx0, candX + 1)
            }
        }

        // 2. 右外端 (cRx1) を外側（右）へ復元（右下スタンプを避けるため高さ 18%..68% 帯で判定）
        do {
            let rh = max(16, cRy1 - cRy0)
            let yStart = max(0, cRy0 + Int(Double(rh) * 0.18))
            let yEnd = min(srcH, cRy0 + Int(Double(rh) * 0.68))
            var candX = cRx1
            let limitX = min(srcW - 1, cRx1 + maxExpandX)
            if cRx1 < limitX {
                for x in cRx1..<limitX {
                    let st = analyzeVerticalCol(x: x, yStart: yStart, yEnd: yEnd)
                    if st.isScanMargin || st.barrierRatio >= 0.25 { break }
                    if st.bgRatio >= 0.45 && st.std < 14.0 { break }
                    if st.std >= 16.0 || st.bgRatio < 0.35 {
                        candX = x + 1
                    } else {
                        break
                    }
                }
            }
            if candX > cRx1 + 1 {
                cRx1 = max(cRx1, candX - 1)
            }
        }

        // 3. 中央密着継ぎ目 (cLx1 ..< cRx0) の過剰ギャップ回復
        let gap = cRx0 - cLx1
        let maxSeamlessGap = max(6, Int(Double(srcW) * 0.035))
        if gap >= 2 && gap <= maxSeamlessGap && cLx1 < cRx0 {
            let hCom = max(32, max(cLy1 - cLy0, cRy1 - cRy0))
            let yStart = max(0, min(cLy0, cRy0) + Int(Double(hCom) * 0.22))
            let yEnd = min(srcH, max(cLy1, cRy1) - Int(Double(hCom) * 0.22))
            var mountColStreak = 0
            var maxMountStreak = 0
            for x in cLx1..<cRx0 {
                let st = analyzeVerticalCol(x: x, yStart: yStart, yEnd: yEnd)
                if st.isScanMargin || (st.bgRatio >= 0.55 && st.std <= 16.0) || st.barrierRatio >= 0.45 {
                    mountColStreak += 1
                    maxMountStreak = max(maxMountStreak, mountColStreak)
                } else {
                    mountColStreak = 0
                }
            }
            // 中央に真の台紙分離帯（3列以上）がない密着継ぎ目であれば、最大水平勾配列を継ぎ目として再設定
            if maxMountStreak < 3 && yEnd > yStart + 8 {
                let sx0 = max(cLx0 + 32, cLx1 - 2)
                let sx1 = min(cRx1 - 32, cRx0 + 2)
                if sx1 > sx0 {
                    var bestSeamX = (cLx1 + cRx0) / 2
                    var bestGrad = -1.0
                    let stepY = max(1, (yEnd - yStart) / 64)
                    rgb.withUnsafeBufferPointer { ptr in
                        guard let base = ptr.baseAddress else { return }
                        for x in sx0...sx1 {
                            let xl = max(0, x - 1), xr = min(srcW - 1, x + 1)
                            var gSum = 0.0, n = 0
                            var y = yStart
                            while y < yEnd {
                                let il = (y * srcW + xl) * 3
                                let ir = (y * srcW + xr) * 3
                                let ll = (Double(base[il]) + Double(base[il + 1]) + Double(base[il + 2])) / 3.0
                                let lr = (Double(base[ir]) + Double(base[ir + 1]) + Double(base[ir + 2])) / 3.0
                                gSum += abs(lr - ll)
                                n += 1
                                y += stepY
                            }
                            let gMean = n > 0 ? gSum / Double(n) : 0.0
                            if gMean > bestGrad {
                                bestGrad = gMean
                                bestSeamX = x
                            }
                        }
                    }
                    // 継ぎ目上の細い黒仕切り線だけ回避
                    var newLx1 = bestSeamX
                    var newRx0 = bestSeamX
                    while newLx1 > cLx1 {
                        let st = analyzeVerticalCol(x: newLx1 - 1, yStart: yStart, yEnd: yEnd)
                        if cardLuma >= 115.0 && st.darkRatio >= 0.88 && st.std <= 16.0 && st.meanLuma <= 52.0 {
                            newLx1 -= 1
                        } else {
                            break
                        }
                    }
                    while newRx0 < cRx0 {
                        let st = analyzeVerticalCol(x: newRx0, yStart: yStart, yEnd: yEnd)
                        if cardLuma >= 115.0 && st.darkRatio >= 0.88 && st.std <= 16.0 && st.meanLuma <= 52.0 {
                            newRx0 += 1
                        } else {
                            break
                        }
                    }
                    if newLx1 > cLx1 && newLx1 - cLx0 >= 64 { cLx1 = newLx1 }
                    if newRx0 < cRx0 && cRx1 - newRx0 >= 64 { cRx0 = newRx0 }
                }
            }
        }
    }

    /// 画像枠の上下左右に存在する完全な黒余白（スキャン黒帯やレターボックス・ピラーボックス黒枠）を検出し、
    /// 左右写真ペアから余計な外周黒枠を均等にトリミングし、トリミングピクセル数を返す
    @discardableResult
    static func trimOuterBlackBorders(
        leftRGB: inout [UInt8],
        rightRGB: inout [UInt8],
        leftAlpha: inout [UInt8],
        rightAlpha: inout [UInt8],
        width w: inout Int,
        height h: inout Int
    ) -> (top: Int, bottom: Int, left: Int, right: Int) {
        guard w >= 64, h >= 64, leftRGB.count >= w * h * 3, rightRGB.count >= w * h * 3 else {
            return (0, 0, 0, 0)
        }
        let hasAlpha = (leftAlpha.count >= w * h && rightAlpha.count >= w * h)
        let tol = 16.0
        let maxTrimX = max(4, Int(Double(w) * 0.15))
        let maxTrimY = max(4, Int(Double(h) * 0.15))

        func countBlackRowsTop(_ rgb: [UInt8]) -> Int {
            var trimmed = 0
            for y in 0..<maxTrimY {
                let rowOff = y * w * 3
                var blackCount = 0
                for x in 0..<w {
                    let i = rowOff + x * 3
                    let luma = (Double(rgb[i]) + Double(rgb[i + 1]) + Double(rgb[i + 2])) / 3.0
                    if luma <= tol { blackCount += 1 }
                }
                if Double(blackCount) / Double(w) >= 0.96 {
                    trimmed += 1
                } else {
                    break
                }
            }
            return trimmed
        }

        func countBlackRowsBottom(_ rgb: [UInt8]) -> Int {
            var trimmed = 0
            for dy in 0..<maxTrimY {
                let y = h - 1 - dy
                let rowOff = y * w * 3
                var blackCount = 0
                for x in 0..<w {
                    let i = rowOff + x * 3
                    let luma = (Double(rgb[i]) + Double(rgb[i + 1]) + Double(rgb[i + 2])) / 3.0
                    if luma <= tol { blackCount += 1 }
                }
                if Double(blackCount) / Double(w) >= 0.96 {
                    trimmed += 1
                } else {
                    break
                }
            }
            return trimmed
        }

        func countBlackColsLeft(_ rgb: [UInt8]) -> Int {
            var trimmed = 0
            for x in 0..<maxTrimX {
                var blackCount = 0
                for y in 0..<h {
                    let i = (y * w + x) * 3
                    let luma = (Double(rgb[i]) + Double(rgb[i + 1]) + Double(rgb[i + 2])) / 3.0
                    if luma <= tol { blackCount += 1 }
                }
                if Double(blackCount) / Double(h) >= 0.96 {
                    trimmed += 1
                } else {
                    break
                }
            }
            return trimmed
        }

        func countBlackColsRight(_ rgb: [UInt8]) -> Int {
            var trimmed = 0
            for dx in 0..<maxTrimX {
                let x = w - 1 - dx
                var blackCount = 0
                for y in 0..<h {
                    let i = (y * w + x) * 3
                    let luma = (Double(rgb[i]) + Double(rgb[i + 1]) + Double(rgb[i + 2])) / 3.0
                    if luma <= tol { blackCount += 1 }
                }
                if Double(blackCount) / Double(h) >= 0.96 {
                    trimmed += 1
                } else {
                    break
                }
            }
            return trimmed
        }

        let topL = countBlackRowsTop(leftRGB), topR = countBlackRowsTop(rightRGB)
        let botL = countBlackRowsBottom(leftRGB), botR = countBlackRowsBottom(rightRGB)
        let leftL = countBlackColsLeft(leftRGB), leftR = countBlackColsLeft(rightRGB)
        let rightL = countBlackColsRight(leftRGB), rightR = countBlackColsRight(rightRGB)

        let trimTop = min(topL, topR)
        let trimBot = min(botL, botR)
        let trimLeft = min(leftL, leftR)
        let trimRight = min(rightL, rightR)

        guard trimTop > 0 || trimBot > 0 || trimLeft > 0 || trimRight > 0 else { return (0, 0, 0, 0) }
        let newW = w - trimLeft - trimRight
        let newH = h - trimTop - trimBot
        guard newW >= 64, newH >= 64 else { return (0, 0, 0, 0) }

        var croppedL = [UInt8](repeating: 0, count: newW * newH * 3)
        var croppedR = [UInt8](repeating: 0, count: newW * newH * 3)
        for dy in 0..<newH {
            let srcY = trimTop + dy
            let srcRowOff = (srcY * w + trimLeft) * 3
            let dstRowOff = dy * newW * 3
            let byteCount = newW * 3
            croppedL[dstRowOff..<(dstRowOff + byteCount)] = leftRGB[srcRowOff..<(srcRowOff + byteCount)]
            croppedR[dstRowOff..<(dstRowOff + byteCount)] = rightRGB[srcRowOff..<(srcRowOff + byteCount)]
        }

        if hasAlpha {
            var croppedAL = [UInt8](repeating: 0, count: newW * newH)
            var croppedAR = [UInt8](repeating: 0, count: newW * newH)
            for dy in 0..<newH {
                let srcY = trimTop + dy
                let srcOff = srcY * w + trimLeft
                let dstOff = dy * newW
                croppedAL[dstOff..<(dstOff + newW)] = leftAlpha[srcOff..<(srcOff + newW)]
                croppedAR[dstOff..<(dstOff + newW)] = rightAlpha[srcOff..<(srcOff + newW)]
            }
            leftAlpha = croppedAL
            rightAlpha = croppedAR
        }

        leftRGB = croppedL
        rightRGB = croppedR
        w = newW
        h = newH
        return (trimTop, trimBot, trimLeft, trimRight)
    }

    /// 確定した切り出し枠 (centerX, centerY, boxWidth, boxHeight, angleRad) と実測 archParams に基づき、
    /// ワープ前元カード空間 (cardWidth × cardHeight) 上の滑らかな連続ソフト確率マップ (0.0...1.0) を生成する
}
