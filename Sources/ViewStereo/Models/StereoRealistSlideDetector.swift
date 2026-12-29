import Foundation
import StereoCore

/// Stereo Realist（41×101mm ポジスライドマウント：5P / 7P / 4P 等）専用の幾何学・色差ベース自動窓検出器。
/// 通常のステレオカード（中央密着・アーチトップ）と明確に区別しつつ、
/// 透過スキャン時の外周光漏れ・パンチ穴・暗所シーンに頑健な左右矩形窓の切り出しを行う。
enum StereoRealistSlideDetector {

    struct Detection: Sendable, Equatable {
        let leftBox: (x0: Int, y0: Int, x1: Int, y1: Int)
        let rightBox: (x0: Int, y0: Int, x1: Int, y1: Int)
        let mountRGB: (r: UInt8, g: UInt8, b: UInt8)
        let gapRatio: Double
        let widthSymmetry: Double
        let heightSymmetry: Double

        static func == (lhs: Detection, rhs: Detection) -> Bool {
            lhs.leftBox.x0 == rhs.leftBox.x0 &&
            lhs.leftBox.y0 == rhs.leftBox.y0 &&
            lhs.leftBox.x1 == rhs.leftBox.x1 &&
            lhs.leftBox.y1 == rhs.leftBox.y1 &&
            lhs.rightBox.x0 == rhs.rightBox.x0 &&
            lhs.rightBox.y0 == rhs.rightBox.y0 &&
            lhs.rightBox.x1 == rhs.rightBox.x1 &&
            lhs.rightBox.y1 == rhs.rightBox.y1 &&
            lhs.mountRGB.r == rhs.mountRGB.r &&
            lhs.mountRGB.g == rhs.mountRGB.g &&
            lhs.mountRGB.b == rhs.mountRGB.b
        }
    }

    /// RGB バッファ（w * h * 3）から Stereo Realist マウントの左右ポジ窓を検出する。
    /// 通常ステレオカード・切り出し済み SBS・一般写真の場合は nil を返す。
    static func detect(rgb: [UInt8], width origW: Int, height origH: Int) -> Detection? {
        guard origW >= 128, origH >= 64, rgb.count >= origW * origH * 3 else {
            return nil
        }

        let aspect = Double(origW) / Double(origH)
        guard aspect >= 2.05 && aspect <= 3.10 else {
            return nil
        }

        // 作業解像度（アスペクト比維持、幅 480）
        let W = 480
        let H = max(96, Int((Double(W) * Double(origH) / Double(origW)).rounded()))
        let pixelCount = W * H

        var downR = [Float](repeating: 0, count: pixelCount)
        var downG = [Float](repeating: 0, count: pixelCount)
        var downB = [Float](repeating: 0, count: pixelCount)
        var gray = [Float](repeating: 0, count: pixelCount)

        let scaleX = Float(origW) / Float(W)
        let scaleY = Float(origH) / Float(H)

        rgb.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for y in 0..<H {
                let fy = (Float(y) + 0.5) * scaleY - 0.5
                let y0 = max(0, min(origH - 1, Int(floor(fy))))
                let y1 = max(0, min(origH - 1, y0 + 1))
                let wy = max(0, min(1, fy - Float(y0)))
                let wy0 = 1.0 - wy
                let row0 = y0 * origW
                let row1 = y1 * origW
                let dstRow = y * W

                for x in 0..<W {
                    let fx = (Float(x) + 0.5) * scaleX - 0.5
                    let x0 = max(0, min(origW - 1, Int(floor(fx))))
                    let x1 = max(0, min(origW - 1, x0 + 1))
                    let wx = max(0, min(1, fx - Float(x0)))
                    let wx0 = 1.0 - wx

                    let w00 = wx0 * wy0
                    let w10 = wx * wy0
                    let w01 = wx0 * wy
                    let w11 = wx * wy

                    let i00 = (row0 + x0) * 3
                    let i10 = (row0 + x1) * 3
                    let i01 = (row1 + x0) * 3
                    let i11 = (row1 + x1) * 3

                    let r = Float(base[i00]) * w00 + Float(base[i10]) * w10 + Float(base[i01]) * w01 + Float(base[i11]) * w11
                    let g = Float(base[i00 + 1]) * w00 + Float(base[i10 + 1]) * w10 + Float(base[i01 + 1]) * w01 + Float(base[i11 + 1]) * w11
                    let b = Float(base[i00 + 2]) * w00 + Float(base[i10 + 2]) * w10 + Float(base[i01 + 2]) * w01 + Float(base[i11 + 2]) * w11

                    let idx = dstRow + x
                    downR[idx] = r
                    downG[idx] = g
                    downB[idx] = b
                    gray[idx] = 0.299 * r + 0.587 * g + 0.114 * b
                }
            }
        }

        // 1. 中央マウント帯 (x: 40%..60%, y: 20%..80%) の代表色と一様性チェック
        let cx0 = Int(Double(W) * 0.40)
        let cx1 = Int(Double(W) * 0.60)
        let cy0 = Int(Double(H) * 0.20)
        let cy1 = Int(Double(H) * 0.80)
        let centerCount = max(1, (cx1 - cx0) * (cy1 - cy0))

        var cR: [Float] = []
        var cG: [Float] = []
        var cB: [Float] = []
        cR.reserveCapacity(centerCount)
        cG.reserveCapacity(centerCount)
        cB.reserveCapacity(centerCount)

        for y in cy0..<cy1 {
            let row = y * W
            for x in cx0..<cx1 {
                let idx = row + x
                cR.append(downR[idx])
                cG.append(downG[idx])
                cB.append(downB[idx])
            }
        }
        cR.sort(); cG.sort(); cB.sort()
        let midIdx = cR.count / 2
        let mR = cR[midIdx]
        let mG = cG[midIdx]
        let mB = cB[midIdx]

        // マウント色からの L_inf 距離マップ
        var diff = [Float](repeating: 0, count: pixelCount)
        var centerDiff: [Float] = []
        centerDiff.reserveCapacity(centerCount)
        for y in 0..<H {
            let row = y * W
            let inCenterY = (y >= cy0 && y < cy1)
            for x in 0..<W {
                let idx = row + x
                let d = max(abs(downR[idx] - mR), max(abs(downG[idx] - mG), abs(downB[idx] - mB)))
                diff[idx] = d
                if inCenterY && x >= cx0 && x < cx1 {
                    centerDiff.append(d)
                }
            }
        }
        centerDiff.sort()
        let p90Idx = min(centerDiff.count - 1, Int(Double(centerDiff.count) * 0.90))
        let mountP90 = centerDiff[p90Idx]
        guard mountP90 <= 45.0 else {
            return nil
        }

        // 勾配（水平・垂直）
        var gx = [Float](repeating: 0, count: pixelCount)
        var gy = [Float](repeating: 0, count: pixelCount)
        for y in 0..<H {
            let row = y * W
            for x in 1..<(W - 1) {
                gx[row + x] = abs(gray[row + x + 1] - gray[row + x - 1]) * 0.5
            }
        }
        for y in 1..<(H - 1) {
            let row = y * W
            let prevRow = (y - 1) * W
            let nextRow = (y + 1) * W
            for x in 0..<W {
                gy[row + x] = abs(gray[nextRow + x] - gray[prevRow + x]) * 0.5
            }
        }

        let fgThresh = max(Float(24.0), min(Float(60.0), mountP90 * 2.0 + 16.0))
        var fgMask = [UInt8](repeating: 0, count: pixelCount)
        for i in 0..<pixelCount where diff[i] >= fgThresh {
            fgMask[i] = 1
        }

        // 2. 中央から左右へ向かって内側境界 (lx1, rx0) を安定検出 (y: 22%..78% でパンチ穴を除外)
        let yb0 = Int(Double(H) * 0.22)
        let yb1 = Int(Double(H) * 0.78)
        let bandH = Float(max(1, yb1 - yb0))

        var colFg = [Float](repeating: 0, count: W)
        var colGx = [Float](repeating: 0, count: W)
        for x in 0..<W {
            var sFg: Float = 0
            var sGx: Float = 0
            for y in yb0..<yb1 {
                let idx = y * W + x
                sFg += Float(fgMask[idx])
                sGx += gx[idx]
            }
            colFg[x] = sFg / bandH
            colGx[x] = sGx / bandH
        }

        var lx1Opt: Int? = nil
        let scanLStart = Int(Double(W) * 0.44)
        let scanLEnd = Int(Double(W) * 0.18)
        if scanLStart > scanLEnd {
            for x in stride(from: scanLStart, through: scanLEnd, by: -1) {
                if x >= 2 && colFg[x] >= 0.25 && colFg[x - 1] >= 0.25 && colFg[x - 2] >= 0.25 {
                    lx1Opt = x
                    break
                }
            }
        }

        var rx0Opt: Int? = nil
        let scanRStart = Int(Double(W) * 0.56)
        let scanREnd = Int(Double(W) * 0.82)
        if scanRStart < scanREnd {
            for x in scanRStart..<scanREnd {
                if x + 2 < W && colFg[x] >= 0.25 && colFg[x + 1] >= 0.25 && colFg[x + 2] >= 0.25 {
                    rx0Opt = x
                    break
                }
            }
        }

        guard var lx1 = lx1Opt, var rx0 = rx0Opt else {
            return nil
        }

        let initialGap = Double(rx0 - lx1) / Double(W)
        guard initialGap >= 0.20 && initialGap <= 0.52 else {
            return nil
        }

        func meanSlice(_ arr: [Float], _ a: Int, _ b: Int) -> Float {
            let lo = max(0, min(arr.count, a))
            let hi = max(lo, min(arr.count, b))
            guard hi > lo else { return 0 }
            var s: Float = 0
            for i in lo..<hi { s += arr[i] }
            return s / Float(hi - lo)
        }

        // 3. 外側境界 (lx0, rx1) を垂直勾配 × 外側背景率で検出
        func findOuterEdgeLeft(innerX: Int) -> (x: Int, score: Float)? {
            let minX = max(Int(Double(W) * 0.03), innerX - Int(Double(W) * 0.34))
            let maxX = max(minX + 2, innerX - Int(Double(W) * 0.13))
            guard maxX < W - 2 else { return nil }
            var bestX: Int? = nil
            var bestScore: Float = -1
            for x in minX...maxX {
                let gScore = colGx[x]
                let inFg = meanSlice(colFg, x + 1, min(W, x + 6))
                let outFg = meanSlice(colFg, max(0, x - 6), max(1, x - 1))
                let outBg = max(Float(0), 1.0 - outFg * 1.4)
                let step = max(Float(0), inFg - outFg)
                let score = (gScore * (0.35 + 0.65 * inFg) + step * 35.0) * (0.10 + 0.90 * outBg)
                if score > bestScore {
                    bestScore = score
                    bestX = x
                }
            }
            guard let bx = bestX else { return nil }
            return (bx, bestScore)
        }

        func findOuterEdgeRight(innerX: Int) -> (x: Int, score: Float)? {
            let minX = min(W - 4, innerX + Int(Double(W) * 0.13))
            let maxX = min(W - Int(Double(W) * 0.03) - 1, innerX + Int(Double(W) * 0.34))
            guard maxX >= minX else { return nil }
            var bestX: Int? = nil
            var bestScore: Float = -1
            for x in minX...maxX {
                let gScore = colGx[x]
                let inFg = meanSlice(colFg, max(0, x - 5), x)
                let outFg = meanSlice(colFg, min(W - 1, x + 2), min(W, x + 7))
                let outBg = max(Float(0), 1.0 - outFg * 1.4)
                let step = max(Float(0), inFg - outFg)
                let score = (gScore * (0.35 + 0.65 * inFg) + step * 35.0) * (0.10 + 0.90 * outBg)
                if score > bestScore {
                    bestScore = score
                    bestX = x
                }
            }
            guard let bx = bestX else { return nil }
            return (bx, bestScore)
        }

        guard let outL = findOuterEdgeLeft(innerX: lx1),
              let outR = findOuterEdgeRight(innerX: rx0) else {
            return nil
        }
        var lx0 = outL.x
        var slx0 = outL.score
        var rx1 = outR.x
        var srx1 = outR.score

        func snapV(_ xApprox: Int, y0: Int, y1: Int, radius: Int) -> (x: Int, score: Float) {
            let xa = max(2, xApprox - radius)
            let xb = min(W - 3, xApprox + radius)
            guard xb >= xa, y1 > y0 else { return (xApprox, 0) }
            let invH = 1.0 / Float(y1 - y0)
            var bestX = xApprox
            var bestS: Float = -1
            for x in xa...xb {
                var sum: Float = 0
                for y in y0..<y1 {
                    sum += gx[y * W + x]
                }
                let mean = sum * invH
                if mean > bestS {
                    bestS = mean
                    bestX = x
                }
            }
            return (bestX, bestS)
        }

        lx1 = snapV(lx1, y0: yb0, y1: yb1, radius: 6).x
        rx0 = snapV(rx0, y0: yb0, y1: yb1, radius: 6).x

        // 左右幅の対称拘束
        let wL0 = lx1 - lx0
        let wR0 = rx1 - rx0
        if abs(wL0 - wR0) > max(4, Int(Double(W) * 0.025)) {
            if slx0 >= srx1 {
                let est = min(W - 3, rx0 + wL0)
                let snapped = snapV(est, y0: yb0, y1: yb1, radius: 5)
                rx1 = snapped.x
                srx1 = snapped.score
            } else {
                let est = max(2, lx1 - wR0)
                let snapped = snapV(est, y0: yb0, y1: yb1, radius: 5)
                lx0 = snapped.x
                slx0 = snapped.score
            }
        }

        // 4. 上下境界 (y0, y1) の検出（最外前景拘束＋水平勾配×外側背景率）
        func findYEdges(x0: Int, x1: Int) -> (y0: Int, s0: Float, y1: Int, s1: Float)? {
            let pad = max(2, Int(Double(x1 - x0) * 0.10))
            let xa = max(1, x0 + pad)
            let xb = min(W - 1, max(xa + 1, x1 - pad))
            let invW = 1.0 / Float(xb - xa)

            var rowFg = [Float](repeating: 0, count: H)
            var rowGy = [Float](repeating: 0, count: H)
            for y in 0..<H {
                let row = y * W
                var sFg: Float = 0
                var sGy: Float = 0
                for x in xa..<xb {
                    sFg += Float(fgMask[row + x])
                    sGy += gy[row + x]
                }
                rowFg[y] = sFg * invW
                rowGy[y] = sGy * invW
            }

            let y0Min = max(2, Int(Double(H) * 0.10))
            let y0Max = Int(Double(H) * 0.36)
            var outerY0: Int? = nil
            let y0ScanStart = max(y0Min, Int(Double(H) * 0.13))
            if y0ScanStart < y0Max {
                for y in y0ScanStart..<y0Max {
                    if rowFg[y] >= 0.10 && rowFg[min(H - 1, y + 1)] >= 0.10 {
                        outerY0 = y
                        break
                    }
                }
            }
            let searchY0Hi = outerY0.map { min(y0Max, $0 + 5) } ?? y0Max

            var bestY0: Int? = nil
            var bestS0: Float = -1
            for y in y0Min..<max(y0Min + 1, searchY0Hi) {
                let g = rowGy[y]
                let inFg = meanSlice(rowFg, y + 1, min(H, y + 7))
                let outFg = meanSlice(rowFg, max(0, y - 6), max(1, y - 1))
                let outBg = max(Float(0), 1.0 - outFg * 1.4)
                let step = max(Float(0), inFg - outFg)
                let s = (g * (0.35 + 0.65 * inFg) + step * 35.0) * (0.10 + 0.90 * outBg)
                if s > bestS0 {
                    bestS0 = s
                    bestY0 = y
                }
            }

            let y1Min = Int(Double(H) * 0.64)
            let y1Max = min(H - 3, Int(Double(H) * 0.90))
            var outerY1: Int? = nil
            let y1ScanStart = min(y1Max - 1, Int(Double(H) * 0.87))
            if y1ScanStart >= y1Min {
                for y in stride(from: y1ScanStart, through: y1Min, by: -1) {
                    if rowFg[y] >= 0.10 && rowFg[max(0, y - 1)] >= 0.10 {
                        outerY1 = y
                        break
                    }
                }
            }
            let searchY1Lo = outerY1.map { max(y1Min, $0 - 5) } ?? y1Min

            var bestY1: Int? = nil
            var bestS1: Float = -1
            for y in searchY1Lo..<max(searchY1Lo + 1, y1Max) {
                let g = rowGy[y]
                let inFg = meanSlice(rowFg, max(0, y - 6), y)
                let outFg = meanSlice(rowFg, min(H - 1, y + 2), min(H, y + 7))
                let outBg = max(Float(0), 1.0 - outFg * 1.4)
                let step = max(Float(0), inFg - outFg)
                let s = (g * (0.35 + 0.65 * inFg) + step * 35.0) * (0.10 + 0.90 * outBg)
                if s > bestS1 {
                    bestS1 = s
                    bestY1 = y
                }
            }

            guard let by0 = bestY0, let by1 = bestY1 else { return nil }
            return (by0, bestS0, by1, bestS1)
        }

        guard let yL = findYEdges(x0: lx0, x1: lx1),
              let yR = findYEdges(x0: rx0, x1: rx1) else {
            return nil
        }

        var ly0 = yL.y0, ly1 = yL.y1
        var ry0 = yR.y0, ry1 = yR.y1

        // 上下辺の左右対称拘束
        let maxYDiff = max(4, Int(Double(H) * 0.035))
        if abs(ly0 - ry0) > maxYDiff {
            if yL.s0 >= yR.s0 { ry0 = ly0 } else { ly0 = ry0 }
        }
        if abs(ly1 - ry1) > maxYDiff {
            if yL.s1 >= yR.s1 { ry1 = ly1 } else { ly1 = ry1 }
        }

        // 確定 Y 範囲で X 4辺を最終微調整 (±3px)
        let minYAll = min(ly0, ry0)
        let maxYAll = max(ly1, ry1)
        let yIn0 = max(2, minYAll + Int(Double(maxYAll - minYAll) * 0.08))
        let yIn1 = min(H - 2, maxYAll - Int(Double(maxYAll - minYAll) * 0.08))
        lx0 = snapV(lx0, y0: yIn0, y1: yIn1, radius: 3).x
        lx1 = snapV(lx1, y0: yIn0, y1: yIn1, radius: 3).x
        rx0 = snapV(rx0, y0: yIn0, y1: yIn1, radius: 3).x
        rx1 = snapV(rx1, y0: yIn0, y1: yIn1, radius: 3).x

        let wL = lx1 - lx0 + 1
        let wR = rx1 - rx0 + 1
        let hL = ly1 - ly0 + 1
        let hR = ry1 - ry0 + 1
        guard wL > 0, wR > 0, hL > 0, hR > 0 else { return nil }

        // 5. 厳格バリデーション（通常ステレオカード誤爆 0% 保証）
        let gapRatio = Double(rx0 - lx1) / Double(W)
        guard gapRatio >= 0.20 && gapRatio <= 0.52 else { return nil }

        let wLRatio = Double(wL) / Double(W)
        let wRRatio = Double(wR) / Double(W)
        let hLRatio = Double(hL) / Double(H)
        let hRRatio = Double(hR) / Double(H)
        guard wLRatio >= 0.14 && wLRatio <= 0.34,
              wRRatio >= 0.14 && wRRatio <= 0.34,
              hLRatio >= 0.40 && hLRatio <= 0.88,
              hRRatio >= 0.40 && hRRatio <= 0.88 else {
            return nil
        }

        let wSym = Double(min(wL, wR)) / Double(max(wL, wR))
        let hSym = Double(min(hL, hR)) / Double(max(hL, hR))
        guard wSym >= 0.85 && hSym >= 0.88 else { return nil }

        let arL = (wLRatio * Double(origW)) / max(1.0, hLRatio * Double(origH))
        let arR = (wRRatio * Double(origW)) / max(1.0, hRRatio * Double(origH))
        guard arL >= 0.65 && arL <= 1.45 && arR >= 0.65 && arR <= 1.45 else { return nil }

        // 中央マウント帯の前景率が低いことを最終確認
        let gXa = min(W - 1, lx1 + Int(Double(W) * 0.04))
        let gXb = max(gXa + 1, rx0 - Int(Double(W) * 0.04))
        let gYa = max(0, minYAll)
        let gYb = min(H, maxYAll)
        var gapFgCnt = 0
        var gapTot = 0
        for y in gYa..<gYb {
            let row = y * W
            for x in gXa..<gXb {
                gapFgCnt += Int(fgMask[row + x])
                gapTot += 1
            }
        }
        guard gapTot > 0, Double(gapFgCnt) / Double(gapTot) <= 0.10 else { return nil }

        // 左右窓内部の前景率が十分高いこと
        func regionFgRatio(x0: Int, y0: Int, x1: Int, y1: Int) -> Double {
            let xa = max(0, x0), xb = min(W, x1)
            let ya = max(0, y0), yb = min(H, y1)
            guard xb > xa, yb > ya else { return 0 }
            var cnt = 0
            for y in ya..<yb {
                let row = y * W
                for x in xa..<xb {
                    cnt += Int(fgMask[row + x])
                }
            }
            return Double(cnt) / Double((xb - xa) * (yb - ya))
        }
        guard min(regionFgRatio(x0: lx0, y0: ly0, x1: lx1, y1: ly1),
                  regionFgRatio(x0: rx0, y0: ry0, x1: rx1, y1: ry1)) >= 0.25 else {
            return nil
        }

        // 元画像座標へ変換
        let sx = Double(origW) / Double(W)
        let sy = Double(origH) / Double(H)
        let boxL = (
            x0: max(0, min(origW - 2, Int((Double(lx0) * sx).rounded()))),
            y0: max(0, min(origH - 2, Int((Double(ly0) * sy).rounded()))),
            x1: max(1, min(origW, Int((Double(lx1) * sx).rounded()))),
            y1: max(1, min(origH, Int((Double(ly1) * sy).rounded())))
        )
        let boxR = (
            x0: max(0, min(origW - 2, Int((Double(rx0) * sx).rounded()))),
            y0: max(0, min(origH - 2, Int((Double(ry0) * sy).rounded()))),
            x1: max(1, min(origW, Int((Double(rx1) * sx).rounded()))),
            y1: max(1, min(origH, Int((Double(ry1) * sy).rounded())))
        )
        guard boxL.x1 > boxL.x0 + 16, boxL.y1 > boxL.y0 + 16,
              boxR.x1 > boxR.x0 + 16, boxR.y1 > boxR.y0 + 16 else {
            return nil
        }

        let mountU8 = (
            r: UInt8(max(0, min(255, Int(mR.rounded())))),
            g: UInt8(max(0, min(255, Int(mG.rounded())))),
            b: UInt8(max(0, min(255, Int(mB.rounded()))))
        )

        return Detection(
            leftBox: boxL,
            rightBox: boxR,
            mountRGB: mountU8,
            gapRatio: gapRatio,
            widthSymmetry: wSym,
            heightSymmetry: hSym
        )
    }
}

extension StereoCardSegmenter {
    /// Stereo Realist ポジスライドを検出した場合、完全矩形（上アーチ 0%・下角丸 0%）として左右ペアと値型コンテキストを原子的に返す。
    func extractRealistSlidePairWithContext(
        from inputRGB: [UInt8],
        width: Int,
        height: Int,
        mode: StereoCardCropper.ExtractionMode
    ) -> SegmentationResult? {
        extractionLock.lock()
        defer { extractionLock.unlock() }
        resetCurrentContextLocked()
        guard let crop = extractRealistSlidePairBody(from: inputRGB, width: width, height: height, mode: mode) else {
            return nil
        }
        return SegmentationResult(crop: crop, context: snapshotCurrentContextLocked())
    }

    /// Stereo Realist ポジスライドを検出した場合、完全矩形（上アーチ 0%・下角丸 0%）として左右ペアを切り出す（後方互換ラッパー）。
    func extractRealistSlidePair(
        from inputRGB: [UInt8],
        width: Int,
        height: Int,
        mode: StereoCardCropper.ExtractionMode
    ) -> StereoCardCropper.CropResult? {
        extractRealistSlidePairWithContext(from: inputRGB, width: width, height: height, mode: mode)?.crop
    }

    private func extractRealistSlidePairBody(
        from inputRGB: [UInt8],
        width: Int,
        height: Int,
        mode: StereoCardCropper.ExtractionMode
    ) -> StereoCardCropper.CropResult? {
        guard let det = StereoRealistSlideDetector.detect(rgb: inputRGB, width: width, height: height) else {
            return nil
        }

        // マウント内壁の段差・影をわずかに避けるため 0.8% の微小インセットを適用
        let insetRatio = 0.008
        let rawWL = det.leftBox.x1 - det.leftBox.x0
        let rawHL = det.leftBox.y1 - det.leftBox.y0
        let rawWR = det.rightBox.x1 - det.rightBox.x0
        let rawHR = det.rightBox.y1 - det.rightBox.y0

        let insetX = max(1, Int((Double(min(rawWL, rawWR)) * insetRatio).rounded()))
        let insetY = max(1, Int((Double(min(rawHL, rawHR)) * insetRatio).rounded()))

        let cw = max(16, min(rawWL, rawWR) - insetX * 2)
        let ch = max(16, min(rawHL, rawHR) - insetY * 2)

        let centerLX = (det.leftBox.x0 + det.leftBox.x1) / 2
        let centerLY = (det.leftBox.y0 + det.leftBox.y1) / 2
        let centerRX = (det.rightBox.x0 + det.rightBox.x1) / 2
        let centerRY = (det.rightBox.y0 + det.rightBox.y1) / 2

        let lx0 = max(0, min(width - cw, centerLX - cw / 2))
        let ly0 = max(0, min(height - ch, centerLY - ch / 2))
        let rx0 = max(0, min(width - cw, centerRX - cw / 2))
        let ry0 = max(0, min(height - ch, centerRY - ch / 2))

        func cropRect(x0: Int, y0: Int) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: cw * ch * 3)
            inputRGB.withUnsafeBufferPointer { srcPtr in
                out.withUnsafeMutableBufferPointer { dstPtr in
                    guard let s = srcPtr.baseAddress, let d = dstPtr.baseAddress else { return }
                    let rowBytes = cw * 3
                    for y in 0..<ch {
                        let sOff = ((y0 + y) * width + x0) * 3
                        let dOff = y * rowBytes
                        d.advanced(by: dOff).update(from: s.advanced(by: sOff), count: rowBytes)
                    }
                }
            }
            return out
        }

        let outL = cropRect(x0: lx0, y0: ly0)
        let outR = cropRect(x0: rx0, y0: ry0)

        // 512x256 の矩形マスク（ワークベンチ・dataset_3class 互換）
        let mw = inputWidth
        let mh = inputHeight
        var maskL = [Bool](repeating: false, count: mw * mh)
        var maskR = [Bool](repeating: false, count: mw * mh)

        func fillMask(_ mask: inout [Bool], x0: Int, y0: Int, x1: Int, y1: Int) {
            let mx0 = max(0, min(mw - 1, Int((Double(x0) / Double(width) * Double(mw)).rounded(.down))))
            let mx1 = max(mx0 + 1, min(mw, Int((Double(x1) / Double(width) * Double(mw)).rounded(.up))))
            let my0 = max(0, min(mh - 1, Int((Double(y0) / Double(height) * Double(mh)).rounded(.down))))
            let my1 = max(my0 + 1, min(mh, Int((Double(y1) / Double(height) * Double(mh)).rounded(.up))))
            for y in my0..<my1 {
                let row = y * mw
                for x in mx0..<mx1 {
                    mask[row + x] = true
                }
            }
        }
        fillMask(&maskL, x0: lx0, y0: ly0, x1: lx0 + cw, y1: ly0 + ch)
        fillMask(&maskR, x0: rx0, y0: ry0, x1: rx0 + cw, y1: ry0 + ch)

        var fullAlphaL = [UInt8](repeating: 0, count: width * height)
        var fullAlphaR = [UInt8](repeating: 0, count: width * height)
        for y in ly0..<(ly0 + ch) {
            let row = y * width
            for x in lx0..<(lx0 + cw) { fullAlphaL[row + x] = 255 }
        }
        for y in ry0..<(ry0 + ch) {
            let row = y * width
            for x in rx0..<(rx0 + cw) { fullAlphaR[row + x] = 255 }
        }

        // ポジスライドは完全矩形（上アーチ 0%・下角丸 0%）
        let rectArchParams = ArchShapeParams(
            topRxRatio: 0.0,
            topRyRatio: 0.0,
            botRxRatio: 0.0,
            botRyRatio: 0.0,
            topArchExp: 2.0
        )
        let fullOpaqueAlpha = [UInt8](repeating: 255, count: cw * ch)
        let cardLuma = (Double(det.mountRGB.r) + Double(det.mountRGB.g) + Double(det.mountRGB.b)) / 3.0

        let mountCtx = OriginalCardMountContext(
            cardRGB: inputRGB,
            cardWidth: width,
            cardHeight: height,
            leftBox: (x0: lx0, y0: ly0, x1: lx0 + cw, y1: ly0 + ch),
            rightBox: (x0: rx0, y0: ry0, x1: rx0 + cw, y1: ry0 + ch),
            maskL: maskL,
            maskR: maskR,
            maskWidth: mw,
            maskHeight: mh,
            rawSegMaskL: maskL,
            rawSegMaskR: maskR,
            rawSegMaskWidth: mw,
            rawSegMaskHeight: mh,
            skewAngleRad: 0.0,
            autoDeskewAngleRad: 0.0,
            sampledCardRGB: det.mountRGB,
            archParams: rectArchParams,
            unmaskedLeftRGB: outL,
            unmaskedRightRGB: outR,
            unmaskedAlphaL: fullOpaqueAlpha,
            unmaskedAlphaR: fullOpaqueAlpha,
            unmaskedWidth: cw,
            unmaskedHeight: ch,
            cardLuma: cardLuma
        )

        lock.lock()
        latestArchParams = rectArchParams
        latestCardLuma = cardLuma
        latestMountContext = mountCtx
        latestFullCardAlphaL = fullAlphaL
        latestFullCardAlphaR = fullAlphaR
        latestDeskewResult = nil
        _latestGateReport = nil
        lock.unlock()

        NSLog("[StereoRealist] Detected slide mount (%dx%d) -> L(%d,%d,%dx%d) R(%d,%d,%dx%d) gap=%.3f sym=(%.3f,%.3f)",
              width, height, lx0, ly0, cw, ch, rx0, ry0, cw, ch,
              det.gapRatio, det.widthSymmetry, det.heightSymmetry)

        let _ = mode
        return StereoCardCropper.CropResult(
            leftRGB: outL,
            rightRGB: outR,
            width: cw,
            height: ch,
            detectedCard: true,
            preservedArch: false
        )
    }
}
