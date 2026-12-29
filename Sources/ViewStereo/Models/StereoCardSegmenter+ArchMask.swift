import AppKit
import CoreGraphics
import CoreML
import CoreText
import Foundation
import StereoCore
import StereoStudioCore
import Vision

extension StereoCardSegmenter {
    static func buildCardSpaceGeometricProbMask(
        cardWidth: Int,
        cardHeight: Int,
        centerX cx: Double,
        centerY cy: Double,
        boxWidth: Int,
        boxHeight: Int,
        angleRad theta: Double,
        archParams: ArchShapeParams
    ) -> [Float] {
        var prob = [Float](repeating: 0.0, count: max(0, cardWidth * cardHeight))
        guard cardWidth >= 16, cardHeight >= 16, boxWidth >= 16, boxHeight >= 16 else { return prob }

        let w = Double(boxWidth)
        let h = Double(boxHeight)
        let halfW = w * 0.5
        let halfH = h * 0.5
        let hasTopRound = (archParams.topRxRatio > 0.005 && archParams.topRyRatio > 0.005)
        let hasBotRound = (archParams.botRxRatio > 0.005 && archParams.botRyRatio > 0.005)
        let isFullTopArch = hasTopRound && archParams.topRxRatio >= 0.48
        let topRx = hasTopRound ? max(2.0, w * archParams.topRxRatio) : 0.0
        let topRy = hasTopRound ? max(2.0, h * archParams.topRyRatio) : 0.0
        let botRx = hasBotRound ? max(2.0, w * archParams.botRxRatio) : 0.0
        let botRy = hasBotRound ? max(2.0, h * archParams.botRyRatio) : 0.0

        let cosT = cos(theta)
        let sinT = sin(theta)
        let pad = 4.0
        let boundHalfW = abs(halfW * cosT) + abs(halfH * sinT) + pad
        let boundHalfH = abs(halfW * sinT) + abs(halfH * cosT) + pad
        let xMin = max(0, Int(floor(cx - boundHalfW)))
        let xMax = min(cardWidth - 1, Int(ceil(cx + boundHalfW)))
        let yMin = max(0, Int(floor(cy - boundHalfH)))
        let yMax = min(cardHeight - 1, Int(ceil(cy + boundHalfH)))
        guard xMax >= xMin, yMax >= yMin else { return prob }

        prob.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            DispatchQueue.concurrentPerform(iterations: yMax - yMin + 1) { dy in
                let y = yMin + dy
                let relY = (Double(y) + 0.5) - cy
                let rowOff = y * cardWidth
                for x in xMin...xMax {
                    let relX = (Double(x) + 0.5) - cx
                    // 回転クロップ座標系への逆射影 (rx, ry) ∈ [0, w] × [0, h]
                    let u = relX * cosT + relY * sinT
                    let v = -relX * sinT + relY * cosT
                    let px = u + halfW
                    let py = v + halfH

                    let d = signedArchShapeDistance(
                        px: px, py: py,
                        ax0: 0.0, ax1: w, ay0: 0.0, y1: h,
                        rxTop: topRx, ryTop: topRy, rxBot: botRx, ryBot: botRy,
                        hasTopRound: hasTopRound, hasBotRound: hasBotRound,
                        isFullTopArch: isFullTopArch, topArchExp: archParams.topArchExp
                    )
                    if d >= 2.5 {
                        base[rowOff + x] = 1.0
                    } else if d > -2.5 {
                        let t = (d + 2.5) / 5.0
                        base[rowOff + x] = Float(t * t * (3.0 - 2.0 * t))
                    }
                }
            }
        }
        return prob
    }

    /// 1ch アルファマスク (0..255) を `cropRotatedRGB` と完全同一座標でバイリニア回転クロップする
    static func cropRotatedMask8(
        _ src: [UInt8],
        srcW: Int,
        srcH: Int,
        centerX cx: Double,
        centerY cy: Double,
        width w: Int,
        height h: Int,
        angleRad theta: Double
    ) -> [UInt8] {
        guard srcW > 0, srcH > 0, src.count >= srcW * srcH else {
            return [UInt8](repeating: 255, count: max(0, w * h))
        }
        if abs(theta) < 0.002 {
            let x0 = max(0, min(srcW - w, Int(round(cx - Double(w) * 0.5))))
            let y0 = max(0, min(srcH - h, Int(round(cy - Double(h) * 0.5))))
            var out = [UInt8](repeating: 0, count: w * h)
            for row in 0..<h {
                let srcOff = (y0 + row) * srcW + x0
                let dstOff = row * w
                out[dstOff..<(dstOff + w)] = src[srcOff..<(srcOff + w)]
            }
            return out
        }

        var out = [UInt8](repeating: 0, count: w * h)
        let cosT = cos(theta)
        let sinT = sin(theta)
        let halfW = Double(w) * 0.5
        let halfH = Double(h) * 0.5
        src.withUnsafeBufferPointer { sPtr in
            out.withUnsafeMutableBufferPointer { dPtr in
                guard let s = sPtr.baseAddress, let d = dPtr.baseAddress else { return }
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    let v = Double(y) - halfH
                    let dRow = y * w
                    for x in 0..<w {
                        let u = Double(x) - halfW
                        let sx = cx + u * cosT - v * sinT
                        let sy = cy + u * sinT + v * cosT
                        if sx >= 0 && sx < Double(srcW - 1) && sy >= 0 && sy < Double(srcH - 1) {
                            let x0 = Int(sx), x1 = x0 + 1
                            let y0 = Int(sy), y1 = y0 + 1
                            let ax = Float(sx - Double(x0))
                            let ay = Float(sy - Double(y0))
                            let v00 = Float(s[y0 * srcW + x0])
                            let v10 = Float(s[y0 * srcW + x1])
                            let v01 = Float(s[y1 * srcW + x0])
                            let v11 = Float(s[y1 * srcW + x1])
                            let val = (v00 * (1 - ax) + v10 * ax) * (1 - ay) + (v01 * (1 - ax) + v11 * ax) * ay
                            d[dRow + x] = UInt8(min(255, max(0, Int(val + 0.5))))
                        }
                    }
                }
            }
        }
        return out
    }

    /// マスク外側 (`alpha < 128`) の `radius` ピクセル帯を直近の有効写真画素 (`alpha >= 128`) 色で安全パディングする。
    /// Lanczos-3 ワープが境界付近をサンプリングしても元の台紙色が写真エッジに滲まないようにするための処理で、マスク内部画素は一切変更しない。
    static func extendBoundaryColorsOutsideMask(
        rgb: inout [UInt8],
        alpha: [UInt8],
        width w: Int,
        height h: Int,
        radius: Int = 5
    ) {
        guard w >= 4, h >= 4, rgb.count >= w * h * 3, alpha.count >= w * h, radius >= 1 else { return }
        var known = alpha.map { $0 >= 128 }
        var nextKnown = known
        var nextRGB = rgb
        let dx4 = [-1, 1, 0, 0, -1, 1, -1, 1]
        let dy4 = [0, 0, -1, 1, -1, -1, 1, 1]

        for _ in 0..<radius {
            var changed = false
            for y in 0..<h {
                let row = y * w
                for x in 0..<w {
                    let idx = row + x
                    guard !known[idx] else { continue }
                    var sumR = 0, sumG = 0, sumB = 0, cnt = 0
                    for k in 0..<8 {
                        let nx = x + dx4[k], ny = y + dy4[k]
                        guard nx >= 0, nx < w, ny >= 0, ny < h else { continue }
                        let nIdx = ny * w + nx
                        if known[nIdx] {
                            let nOff = nIdx * 3
                            sumR += Int(rgb[nOff])
                            sumG += Int(rgb[nOff + 1])
                            sumB += Int(rgb[nOff + 2])
                            cnt += 1
                        }
                    }
                    if cnt > 0 {
                        let off = idx * 3
                        nextRGB[off] = UInt8(sumR / cnt)
                        nextRGB[off + 1] = UInt8(sumG / cnt)
                        nextRGB[off + 2] = UInt8(sumB / cnt)
                        nextKnown[idx] = true
                        changed = true
                    }
                }
            }
            if !changed { break }
            rgb = nextRGB
            known = nextKnown
        }
    }

    /// 1ch アルファマスクを黒背景に対して適用する (`.keepArchBlack` 用)
    static func applyAlphaMaskBlack(_ rgb: inout [UInt8], alpha: [UInt8], width w: Int, height h: Int) {
        let count = w * h
        guard rgb.count >= count * 3, alpha.count >= count else { return }
        rgb.withUnsafeMutableBufferPointer { rPtr in
            alpha.withUnsafeBufferPointer { aPtr in
                guard let rp = rPtr.baseAddress, let ap = aPtr.baseAddress else { return }
                for i in 0..<count {
                    let a = Int(ap[i])
                    if a >= 255 { continue }
                    let off = i * 3
                    if a <= 0 {
                        rp[off] = 0; rp[off + 1] = 0; rp[off + 2] = 0
                    } else {
                        rp[off]     = UInt8((Int(rp[off])     * a + 127) / 255)
                        rp[off + 1] = UInt8((Int(rp[off + 1]) * a + 127) / 255)
                        rp[off + 2] = UInt8((Int(rp[off + 2]) * a + 127) / 255)
                    }
                }
            }
        }
    }

    /// `.cropInner` 用の軸平行内接矩形（半開区間 `[x0, x1) × [y0, y1)`）
    struct InscribedCropRect: Equatable, Sendable {
        let x0: Int
        let y0: Int
        let x1: Int
        let y1: Int

        var width: Int { max(0, x1 - x0) }
        var height: Int { max(0, y1 - y0) }
    }

    /// 実マスク交差（`alphaL ∩ alphaR`）に対する最大面積・軸平行内接矩形を O(W*H) ヒストグラム法で厳密算出する。
    /// - 境界アンチエイリアスによる元台紙混色（1〜2 px の滲み）や高解像度マスクのアップスケール量子化誤差を除外するため、
    ///   高アルファ閾値（既定 `245`）で交差マスクを二値化し、マスク外領域に接する辺へ安全インセット
    ///   （未指定時は `max(2, min(8, min(w, h) / 500))` = 2〜8 px）を適用する。
    /// - マスク欠損等で極小クロップになる異常ケースでは `nil` を返し、呼び出し側の安全フォールバックを許可する。
    static func largestInscribedAxisParallelRect(
        alphaL: [UInt8],
        alphaR: [UInt8],
        width w: Int,
        height h: Int,
        alphaThreshold: UInt8 = 245,
        safetyInset: Int? = nil,
        minWidth: Int = 64,
        minHeight: Int = 64,
        minAreaRatio: Double = 0.25
    ) -> InscribedCropRect? {
        let effMinW = min(minWidth, max(8, w / 2))
        let effMinH = min(minHeight, max(8, h / 2))
        guard w >= effMinW, h >= effMinH,
              alphaL.count >= w * h, alphaR.count >= w * h else {
            return nil
        }

        let thr = alphaThreshold
        var heights = [Int](repeating: 0, count: w + 1)
        var stackIdx = [Int](repeating: 0, count: w + 1)

        var bestArea = 0
        var bestCenterDist2 = Double.greatestFiniteMagnitude
        var bestX0 = 0
        var bestY0 = 0
        var bestX1 = 0
        var bestY1 = 0
        var anyInvalid = false
        let halfW = Double(w) * 0.5
        let halfH = Double(h) * 0.5

        alphaL.withUnsafeBufferPointer { lBuf in
            alphaR.withUnsafeBufferPointer { rBuf in
                heights.withUnsafeMutableBufferPointer { hBuf in
                    stackIdx.withUnsafeMutableBufferPointer { sBuf in
                        guard let lp = lBuf.baseAddress,
                              let rp = rBuf.baseAddress,
                              let hp = hBuf.baseAddress,
                              let sp = sBuf.baseAddress else { return }

                        for y in 0..<h {
                            let row = y * w
                            for x in 0..<w {
                                let idx = row + x
                                if lp[idx] >= thr && rp[idx] >= thr {
                                    hp[x] += 1
                                } else {
                                    hp[x] = 0
                                    anyInvalid = true
                                }
                            }
                            hp[w] = 0

                            var top = 0
                            for x in 0...w {
                                let curH = hp[x]
                                while top > 0 && hp[sp[top - 1]] > curH {
                                    top -= 1
                                    let rectH = hp[sp[top]]
                                    let rectX0 = (top == 0) ? 0 : (sp[top - 1] + 1)
                                    let rectW = x - rectX0
                                    let area = rectW * rectH
                                    if area > bestArea {
                                        bestArea = area
                                        bestX0 = rectX0
                                        bestX1 = x
                                        bestY1 = y + 1
                                        bestY0 = bestY1 - rectH
                                        let cx = Double(bestX0 + bestX1) * 0.5 - halfW
                                        let cy = Double(bestY0 + bestY1) * 0.5 - halfH
                                        bestCenterDist2 = cx * cx + cy * cy
                                    } else if area == bestArea && area > 0 {
                                        let candY1 = y + 1
                                        let candY0 = candY1 - rectH
                                        let cx = Double(rectX0 + x) * 0.5 - halfW
                                        let cy = Double(candY0 + candY1) * 0.5 - halfH
                                        let d2 = cx * cx + cy * cy
                                        if d2 < bestCenterDist2 {
                                            bestCenterDist2 = d2
                                            bestX0 = rectX0
                                            bestX1 = x
                                            bestY0 = candY0
                                            bestY1 = candY1
                                        }
                                    }
                                }
                                sp[top] = x
                                top += 1
                            }
                        }
                    }
                }
            }
        }

        guard bestArea > 0, bestX1 > bestX0, bestY1 > bestY0 else { return nil }

        // 全画素が閾値以上の完全矩形（アーチ・丸角なし）であれば余計なインセットを行わない
        if !anyInvalid {
            return InscribedCropRect(x0: 0, y0: 0, x1: w, y1: h)
        }

        // マスク外領域（アンチエイリアス境界含む）に近接する辺のみ安全インセットを適用
        var x0 = bestX0
        var y0 = bestY0
        var x1 = bestX1
        var y1 = bestY1
        let resolvedInset = safetyInset ?? max(2, min(8, min(w, h) / 500))
        let inset = max(0, resolvedInset)
        if inset > 0 {
            func hasInvalidInBand(bx0: Int, bx1: Int, by0: Int, by1: Int) -> Bool {
                let cx0 = max(0, bx0), cx1 = min(w, bx1)
                let cy0 = max(0, by0), cy1 = min(h, by1)
                guard cx0 < cx1, cy0 < cy1 else { return false }
                for yy in cy0..<cy1 {
                    let row = yy * w
                    for xx in cx0..<cx1 {
                        let idx = row + xx
                        if alphaL[idx] < thr || alphaR[idx] < thr {
                            return true
                        }
                    }
                }
                return false
            }

            let padTop = (y0 > 0 || hasInvalidInBand(bx0: x0 - inset, bx1: x1 + inset, by0: y0 - inset, by1: y0 + inset)) ? inset : 0
            let padBot = (y1 < h || hasInvalidInBand(bx0: x0 - inset, bx1: x1 + inset, by0: y1 - inset, by1: y1 + inset)) ? inset : 0
            let padLeft = (x0 > 0 || hasInvalidInBand(bx0: x0 - inset, bx1: x0 + inset, by0: y0 - inset, by1: y1 + inset)) ? inset : 0
            let padRight = (x1 < w || hasInvalidInBand(bx0: x1 - inset, bx1: x1 + inset, by0: y0 - inset, by1: y1 + inset)) ? inset : 0

            if (x1 - padRight) - (x0 + padLeft) >= effMinW {
                x0 += padLeft
                x1 -= padRight
            }
            if (y1 - padBot) - (y0 + padTop) >= effMinH {
                y0 += padTop
                y1 -= padBot
            }
        }

        let outW = x1 - x0
        let outH = y1 - y0
        let areaRatio = Double(outW * outH) / Double(max(1, w * h))
        guard outW >= effMinW, outH >= effMinH, areaRatio >= minAreaRatio else {
            return nil
        }
        return InscribedCropRect(x0: x0, y0: y0, x1: x1, y1: y1)
    }

    /// `.cropInner` 用：有効な実マスク交差から最大面積・軸平行内接矩形を算出し、左右 RGB ペアを同一矩形で切り抜く。
    static func cropPairToInscribedRectIfNeeded(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        alphaL: [UInt8],
        alphaR: [UInt8],
        width w: Int,
        height h: Int,
        hasValidAlphaMasks: Bool,
        alphaThreshold: UInt8 = 245,
        safetyInset: Int? = nil,
        minWidth: Int = 64,
        minHeight: Int = 64,
        minAreaRatio: Double = 0.25
    ) -> (leftRGB: [UInt8], rightRGB: [UInt8], width: Int, height: Int, rect: InscribedCropRect?) {
        guard hasValidAlphaMasks,
              let rect = largestInscribedAxisParallelRect(
                alphaL: alphaL,
                alphaR: alphaR,
                width: w,
                height: h,
                alphaThreshold: alphaThreshold,
                safetyInset: safetyInset,
                minWidth: minWidth,
                minHeight: minHeight,
                minAreaRatio: minAreaRatio
              ) else {
            return (leftRGB, rightRGB, w, h, nil)
        }
        guard rect.x0 > 0 || rect.y0 > 0 || rect.x1 < w || rect.y1 < h else {
            return (leftRGB, rightRGB, w, h, rect)
        }
        let top = rect.y0
        let bottom = h - rect.y1
        let left = rect.x0
        let right = w - rect.x1
        let croppedL = cropRGBSubrect(leftRGB, width: w, height: h, top: top, bottom: bottom, left: left, right: right)
        let croppedR = cropRGBSubrect(rightRGB, width: w, height: h, top: top, bottom: bottom, left: left, right: right)
        return (croppedL, croppedR, rect.width, rect.height, rect)
    }

    /// 写真枠の上下外側の台紙帯（スキャナ黒・白余白を除く）から 3 チャンネル台紙 RGB カラーをサンプリングする
    static func sampleLocalCardRGB(
        rgb: [UInt8],
        srcW: Int,
        srcH: Int,
        yTop: Int,
        yBot: Int,
        xLeft: Int? = nil,
        xRight: Int? = nil,
        fallbackLuma: Double?
    ) -> (r: Double, g: Double, b: Double)? {
        guard srcW >= 32, srcH >= 32, rgb.count >= srcW * srcH * 3 else {
            return fallbackLuma.map { ($0, $0, $0) }
        }

        // 1. 外周 4 辺から均一なスキャナ余白（白・黒バック）を検出し、実カード範囲 [cardX0..<cardX1, cardY0..<cardY1] を特定
        var cardX0 = 0
        var cardX1 = srcW
        var cardY0 = 0
        var cardY1 = srcH

        rgb.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }

            func rowMeanAndStd(_ y: Int, xStart: Int, xEnd: Int) -> (r: Double, g: Double, b: Double, std: Double) {
                let step = max(1, (xEnd - xStart) / 48)
                var sr = 0.0, sg = 0.0, sb = 0.0, slSq = 0.0
                var n = 0
                var x = xStart
                while x < xEnd {
                    let i = (y * srcW + x) * 3
                    let r = Double(base[i]), g = Double(base[i + 1]), b = Double(base[i + 2])
                    sr += r; sg += g; sb += b
                    let l = (r + g + b) / 3.0
                    slSq += l * l
                    n += 1
                    x += step
                }
                guard n > 0 else { return (0, 0, 0, 255) }
                let mr = sr / Double(n), mg = sg / Double(n), mb = sb / Double(n)
                let ml = (mr + mg + mb) / 3.0
                return (mr, mg, mb, sqrt(max(0.0, slSq / Double(n) - ml * ml)))
            }

            func colMeanAndStd(_ x: Int, yStart: Int, yEnd: Int) -> (r: Double, g: Double, b: Double, std: Double) {
                let step = max(1, (yEnd - yStart) / 48)
                var sr = 0.0, sg = 0.0, sb = 0.0, slSq = 0.0
                var n = 0
                var y = yStart
                while y < yEnd {
                    let i = (y * srcW + x) * 3
                    let r = Double(base[i]), g = Double(base[i + 1]), b = Double(base[i + 2])
                    sr += r; sg += g; sb += b
                    let l = (r + g + b) / 3.0
                    slSq += l * l
                    n += 1
                    y += step
                }
                guard n > 0 else { return (0, 0, 0, 255) }
                let mr = sr / Double(n), mg = sg / Double(n), mb = sb / Double(n)
                let ml = (mr + mg + mb) / 3.0
                return (mr, mg, mb, sqrt(max(0.0, slSq / Double(n) - ml * ml)))
            }

            let maxMarginY = min(srcH / 5, max(8, Int(Double(srcH) * 0.18)))
            let maxMarginX = min(srcW / 5, max(8, Int(Double(srcW) * 0.18)))
            let midX0 = srcW / 4, midX1 = srcW * 3 / 4
            let midY0 = srcH / 4, midY1 = srcH * 3 / 4

            // スキャナのドロップシャドウ勾配を飛び越えてカード本体平坦面へ着地するヘルパー
            func findStableCardBoundary(
                limit: Int,
                ref: (r: Double, g: Double, b: Double, std: Double),
                measure: (Int) -> (r: Double, g: Double, b: Double, std: Double)
            ) -> Int? {
                var jumpIdx: Int? = nil
                for d in 2..<limit {
                    let st = measure(d)
                    let diff = max(abs(st.r - ref.r), max(abs(st.g - ref.g), abs(st.b - ref.b)))
                    if diff >= 18.0 || st.std > 18.0 {
                        jumpIdx = d
                        break
                    }
                }
                guard let start = jumpIdx else { return nil }
                // シャドウの斜面を通過し、隣接2ステップの輝度変化が <= 4.0 かつ標準偏差 <= 16.0 の平坦面に到達した先を選ぶ
                var prevL = { let s = measure(start); return (s.r + s.g + s.b) / 3.0 }()
                let searchEnd = min(limit, start + 22)
                var stableStreak = 0
                for d in (start + 1)..<searchEnd {
                    let st = measure(d)
                    let curL = (st.r + st.g + st.b) / 3.0
                    let diffFromRef = max(abs(st.r - ref.r), max(abs(st.g - ref.g), abs(st.b - ref.b)))
                    if abs(curL - prevL) <= 4.0 && st.std <= 16.0 && diffFromRef >= 24.0 {
                        stableStreak += 1
                        if stableStreak >= 2 {
                            return d + 2
                        }
                    } else {
                        stableStreak = 0
                    }
                    prevL = curL
                }
                return min(limit - 1, start + 8)
            }

            // 上スキャナ余白
            let topRef = rowMeanAndStd(1, xStart: midX0, xEnd: midX1)
            let topRefL = (topRef.r + topRef.g + topRef.b) / 3.0
            if topRef.std <= 14.0 && (topRefL >= 218.0 || topRefL <= 35.0) {
                if let y = findStableCardBoundary(limit: maxMarginY, ref: topRef, measure: { rowMeanAndStd($0, xStart: midX0, xEnd: midX1) }) {
                    cardY0 = min(srcH / 4, y)
                }
            }
            // 下スキャナ余白
            let botRef = rowMeanAndStd(srcH - 2, xStart: midX0, xEnd: midX1)
            let botRefL = (botRef.r + botRef.g + botRef.b) / 3.0
            if botRef.std <= 14.0 && (botRefL >= 218.0 || botRefL <= 35.0) {
                if let dy = findStableCardBoundary(limit: maxMarginY, ref: botRef, measure: { rowMeanAndStd(srcH - 1 - $0, xStart: midX0, xEnd: midX1) }) {
                    cardY1 = max(srcH * 3 / 4, srcH - 1 - dy)
                }
            }
            // 左スキャナ余白
            let leftRef = colMeanAndStd(1, yStart: midY0, yEnd: midY1)
            let leftRefL = (leftRef.r + leftRef.g + leftRef.b) / 3.0
            if leftRef.std <= 14.0 && (leftRefL >= 218.0 || leftRefL <= 35.0) {
                if let x = findStableCardBoundary(limit: maxMarginX, ref: leftRef, measure: { colMeanAndStd($0, yStart: midY0, yEnd: midY1) }) {
                    cardX0 = min(srcW / 4, x)
                }
            }
            // 右スキャナ余白
            let rightRef = colMeanAndStd(srcW - 2, yStart: midY0, yEnd: midY1)
            let rightRefL = (rightRef.r + rightRef.g + rightRef.b) / 3.0
            if rightRef.std <= 14.0 && (rightRefL >= 218.0 || rightRefL <= 35.0) {
                if let dx = findStableCardBoundary(limit: maxMarginX, ref: rightRef, measure: { colMeanAndStd(srcW - 1 - $0, yStart: midY0, yEnd: midY1) }) {
                    cardX1 = max(srcW * 3 / 4, srcW - 1 - dx)
                }
            }
        }

        // 2. 実カード枠内側かつ写真窓外側の余白（上・下・左右）から低勾配（平坦領域）の RGB サンプルを収集
        var samples: [(r: Double, g: Double, b: Double)] = []
        samples.reserveCapacity(1024)

        rgb.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            let cardW = max(32, cardX1 - cardX0)
            let cardH = max(32, cardY1 - cardY0)
            let sx0 = max(cardX0 + 4, cardX0 + cardW / 5)
            let sx1 = min(cardX1 - 4, cardX1 - cardW / 5)
            let xStep = max(1, (sx1 - sx0) / 48)

            func collectPoint(_ x: Int, _ y: Int, requireFlat: Bool = true) {
                guard x >= 2, x < srcW - 2, y >= 2, y < srcH - 2 else { return }
                let i = (y * srcW + x) * 3
                let r = Double(base[i]), g = Double(base[i + 1]), b = Double(base[i + 2])
                let luma = (r + g + b) / 3.0
                guard luma > 18.0 && luma < 244.0 else { return }
                if requireFlat {
                    let iR = (y * srcW + (x + 2)) * 3
                    let iD = ((y + 2) * srcW + x) * 3
                    let lR = (Double(base[iR]) + Double(base[iR + 1]) + Double(base[iR + 2])) / 3.0
                    let lD = (Double(base[iD]) + Double(base[iD + 1]) + Double(base[iD + 2])) / 3.0
                    if abs(luma - lR) > 7.0 || abs(luma - lD) > 7.0 { return }
                }
                samples.append((r, g, b))
            }

            // 1. 下マージン（カード内 yBot より下）からサンプル収集
            let botLo = min(cardY1 - 1, max(cardY0, yBot + 2))
            let botHi = min(cardY1 - 1, max(botLo, yBot + 36))
            if botHi > botLo && sx1 > sx0 {
                let yStep = max(1, (botHi - botLo) / 12)
                var y = botLo
                while y < botHi {
                    var x = sx0
                    while x < sx1 { collectPoint(x, y); x += xStep }
                    y += yStep
                }
            }

            // 2. 左右マージン（面積広く安定しているため密にサンプル収集）
            let my0 = cardY0 + cardH / 5
            let my1 = cardY1 - cardH / 5
            let yStep = max(1, (my1 - my0) / 48)
            if let xL = xLeft, xL > cardX0 + 4 {
                let lxEnd = max(cardX0 + 2, xL - 2)
                let lxStep = max(1, (lxEnd - cardX0) / 20)
                var y = my0
                while y < my1 {
                    var x = cardX0
                    while x < lxEnd { collectPoint(x, y); x += lxStep }
                    y += yStep
                }
            }
            if let xR = xRight, cardX1 > xR + 4 {
                let rxStart = min(cardX1 - 2, xR + 2)
                let rxStep = max(1, (cardX1 - rxStart) / 20)
                var y = my0
                while y < my1 {
                    var x = rxStart
                    while x < cardX1 { collectPoint(x, y); x += rxStep }
                    y += yStep
                }
            }

            // 3. 上マージン（カード内 yTop より上）
            // 注意: 空や天井などの誤サンプリング防止
            // 下部または左右マージンからサンプルが得られている場合は、その平均色と整合する場合のみ上部を採用。
            // 下部・左右マージンから十分なサンプルが得られていない場合、上マージンが明色（luma >= 165.0）なら空とみなして採用しない。
            let topLo = max(cardY0, min(yTop - 2, yTop - 22))
            let topHi = max(topLo, min(srcH - 2, yTop - 2))
            if topHi > topLo && sx1 > sx0 {
                var topSamples: [(r: Double, g: Double, b: Double)] = []
                let yStep = max(1, (topHi - topLo) / 10)
                var y = topLo
                while y < topHi {
                    var x = sx0
                    while x < sx1 {
                        if x >= 2, x < srcW - 2, y >= 2, y < srcH - 2 {
                            let i = (y * srcW + x) * 3
                            let r = Double(base[i]), g = Double(base[i + 1]), b = Double(base[i + 2])
                            let luma = (r + g + b) / 3.0
                            if luma > 18.0 && luma < 244.0 {
                                let iR = (y * srcW + (x + 2)) * 3
                                let iD = ((y + 2) * srcW + x) * 3
                                let lR = (Double(base[iR]) + Double(base[iR + 1]) + Double(base[iR + 2])) / 3.0
                                let lD = (Double(base[iD]) + Double(base[iD + 1]) + Double(base[iD + 2])) / 3.0
                                if abs(luma - lR) <= 7.0 && abs(luma - lD) <= 7.0 {
                                    topSamples.append((r, g, b))
                                }
                            }
                        }
                        x += xStep
                    }
                    y += yStep
                }

                if !topSamples.isEmpty {
                    let topMeanLuma = topSamples.reduce(0.0) { $0 + ($1.r + $1.g + $1.b) / 3.0 } / Double(topSamples.count)
                    if samples.count >= 16 {
                        let baseMeanR = samples.reduce(0.0) { $0 + $1.r } / Double(samples.count)
                        let baseMeanG = samples.reduce(0.0) { $0 + $1.g } / Double(samples.count)
                        let baseMeanB = samples.reduce(0.0) { $0 + $1.b } / Double(samples.count)
                        let baseMeanLuma = (baseMeanR + baseMeanG + baseMeanB) / 3.0
                        if abs(topMeanLuma - baseMeanLuma) <= 32.0 {
                            samples.append(contentsOf: topSamples)
                        }
                    } else if topMeanLuma < 165.0 {
                        samples.append(contentsOf: topSamples)
                    }
                }
            }

            // 第2段フォールバック（02_white_columns 等のカード外枠が写真ボックスに含まれており外側マージンが狭い場合）
            // ボックス4辺最外周 3.5% 以内の低勾配平坦面から台紙色を直接抽出（無彩色 fallbackLuma 返却を回避）
            if samples.count < 24 {
                let fb = fallbackLuma
                func collectBorderFlat(_ x: Int, _ y: Int) {
                    guard x >= 2, x < srcW - 2, y >= 2, y < srcH - 2 else { return }
                    let i = (y * srcW + x) * 3
                    let r = Double(base[i]), g = Double(base[i + 1]), b = Double(base[i + 2])
                    let luma = (r + g + b) / 3.0
                    guard luma > 20.0 && luma < 242.0 else { return }
                    if let fb, abs(luma - fb) > 42.0 { return }
                    let iR = (y * srcW + (x + 2)) * 3
                    let iD = ((y + 2) * srcW + x) * 3
                    let lR = (Double(base[iR]) + Double(base[iR + 1]) + Double(base[iR + 2])) / 3.0
                    let lD = (Double(base[iD]) + Double(base[iD + 1]) + Double(base[iD + 2])) / 3.0
                    if abs(luma - lR) <= 4.0 && abs(luma - lD) <= 4.0 {
                        samples.append((r, g, b))
                    }
                }
                let bandY = max(6, min(20, (yBot - yTop) / 24))
                let bandX = max(6, min(24, cardW / 32))
                let topY0 = max(cardY0, yTop), topY1 = min(cardY1, yTop + bandY)
                if topY0 < topY1 {
                    for y in topY0..<topY1 {
                        var x = sx0
                        while x < sx1 { collectBorderFlat(x, y); x += xStep }
                    }
                }
                let botY0 = max(cardY0, yBot - bandY), botY1 = min(cardY1, yBot)
                if botY0 < botY1 {
                    for y in botY0..<botY1 {
                        var x = sx0
                        while x < sx1 { collectBorderFlat(x, y); x += xStep }
                    }
                }
                if let xL = xLeft {
                    let leftX0 = max(cardX0, xL), leftX1 = min(cardX1, xL + bandX)
                    if leftX0 < leftX1 {
                        for x in leftX0..<leftX1 {
                            var y = my0
                            while y < my1 { collectBorderFlat(x, y); y += yStep }
                        }
                    }
                }
                if let xR = xRight {
                    let rightX0 = max(cardX0, xR - bandX), rightX1 = min(cardX1, xR)
                    if rightX0 < rightX1 {
                        for x in rightX0..<rightX1 {
                            var y = my0
                            while y < my1 { collectBorderFlat(x, y); y += yStep }
                        }
                    }
                }
            }
        }

        guard samples.count >= 16 else {
            return fallbackLuma.map { ($0, $0, $0) }
        }

        // 3. 量子化RGBヒストグラムの最頻クラスタ（±1ビン）から代表色を取り、文字インク・黒枠・傷ノイズを排除
        var counts: [Int: Int] = [:]
        counts.reserveCapacity(128)
        for s in samples {
            let kr = min(31, Int(s.r) / 8)
            let kg = min(31, Int(s.g) / 8)
            let kb = min(31, Int(s.b) / 8)
            let key = (kr << 10) | (kg << 5) | kb
            counts[key, default: 0] += 1
        }
        guard let (peakKey, _) = counts.max(by: { $0.value < $1.value }) else {
            return fallbackLuma.map { ($0, $0, $0) }
        }
        let pr = (peakKey >> 10) & 31
        let pg = (peakKey >> 5) & 31
        let pb = peakKey & 31

        var crs: [Double] = []
        var cgs: [Double] = []
        var cbs: [Double] = []
        for s in samples {
            let kr = min(31, Int(s.r) / 8)
            let kg = min(31, Int(s.g) / 8)
            let kb = min(31, Int(s.b) / 8)
            if abs(kr - pr) <= 1 && abs(kg - pg) <= 1 && abs(kb - pb) <= 1 {
                crs.append(s.r); cgs.append(s.g); cbs.append(s.b)
            }
        }
        if crs.count < 8 {
            crs = samples.map(\.r)
            cgs = samples.map(\.g)
            cbs = samples.map(\.b)
        }
        crs.sort(); cgs.sort(); cbs.sort()
        let mid = crs.count / 2
        return (crs[mid], cgs[mid], cbs[mid])
    }

    /// パラメトリック角丸アーチ SDF マスクをフル解像度で滑らかに適用（ジャギーゼロ・白フリンジ除去）
    /// 上部アーチ（topRxRatio >= 0.45）または楕円角丸・下部角丸の矩形領域からの符号付き法線距離（内側が正 [px]）
    static func signedArchShapeDistance(
        px: Double,
        py: Double,
        ax0: Double,
        ax1: Double,
        ay0: Double,
        y1: Double,
        rxTop: Double,
        ryTop: Double,
        rxBot: Double,
        ryBot: Double,
        hasTopRound: Bool,
        hasBotRound: Bool,
        isFullTopArch: Bool,
        topArchExp: Double
    ) -> Double {
        var d = min(min(px - ax0, ax1 - px), min(py - ay0, y1 - py))
        if d > -1.5 {
            if hasTopRound && py < ay0 + ryTop {
                if isFullTopArch {
                    let halfW = max(4.0, (ax1 - ax0) * 0.5)
                    let midX = (ax0 + ax1) * 0.5
                    let a = abs(px - midX) / halfW
                    let b = max(0.0, (ay0 + ryTop - py) / max(1.0, ryTop))
                    if b > 0.0 {
                        // 指数 q < 2.0 による尖頭化（とんがりすぎ）を防止し、自然な半円〜扁平ドーム（2.0〜3.5）を保証
                        let q = max(2.0, min(3.5, topArchExp))
                        let g = pow(a, q) + b * b - 1.0
                        let dgdx = (a > 1e-6) ? (q * pow(a, q - 1.0) / halfW) : 0.0
                        let dgdy = 2.0 * b / max(1.0, ryTop)
                        let grad = max(1e-6, hypot(dgdx, dgdy))
                        d = min(d, -g / grad)
                    }
                } else {
                    let topScale = min(rxTop, ryTop)
                    if px < ax0 + rxTop {
                        let nx = (ax0 + rxTop - px) / rxTop
                        let ny = (ay0 + ryTop - py) / ryTop
                        let dCorner = (1.0 - hypot(nx, ny)) * topScale
                        d = min(d, dCorner)
                    } else if px > ax1 - rxTop {
                        let nx = (px - (ax1 - rxTop)) / rxTop
                        let ny = (ay0 + ryTop - py) / ryTop
                        let dCorner = (1.0 - hypot(nx, ny)) * topScale
                        d = min(d, dCorner)
                    }
                }
            } else if hasBotRound && py > y1 - ryBot {
                let botScale = min(rxBot, ryBot)
                if px < ax0 + rxBot {
                    let nx = (ax0 + rxBot - px) / rxBot
                    let ny = (py - (y1 - ryBot)) / ryBot
                    let dCorner = (1.0 - hypot(nx, ny)) * botScale
                    d = min(d, dCorner)
                } else if px > ax1 - rxBot {
                    let nx = (px - (ax1 - rxBot)) / rxBot
                    let ny = (py - (y1 - ryBot)) / ryBot
                    let dCorner = (1.0 - hypot(nx, ny)) * botScale
                    d = min(d, dCorner)
                }
            }
        }
        return d
    }

    static func applyParametricArchMask(
        _ rgb: inout [UInt8],
        width w: Int,
        height h: Int,
        params: ArchShapeParams,
        extraInsetRatio: Double = 0.015,
        archInnerOffsetPx: Double = 2.0,
        edgeInsets: (top: Int, bottom: Int, left: Int, right: Int) = (0, 0, 0, 0)
    ) {
        guard w >= 16, h >= 16, rgb.count >= w * h * 3 else { return }
        let fw = Double(w)
        let fh = Double(h)

        let hasTopRound = (params.topRxRatio > 0.005 && params.topRyRatio > 0.005)
        let hasBotRound = (params.botRxRatio > 0.005 && params.botRyRatio > 0.005)
        let isFullTopArch = hasTopRound && params.topRxRatio >= 0.48

        let insetX = fw * max(0.0, extraInsetRatio)
        let insetYTop = fh * max(0.0, extraInsetRatio)
        // 下端に角丸がない場合でも、最外周の微小な台紙フリンジ・平行化回転誤差を除去するため極小インセットを適用
        let insetYBot = hasBotRound ? (fh * max(0.0, extraInsetRatio)) : max(1.5, fh * max(0.0, extraInsetRatio * 0.5))

        let x0 = insetX + Double(edgeInsets.left)
        let x1 = fw - insetX - Double(edgeInsets.right)
        let y0 = insetYTop + Double(edgeInsets.top)
        let y1 = fh - insetYBot - Double(edgeInsets.bottom)
        let innerW = max(8.0, x1 - x0)
        let innerH = max(8.0, y1 - y0)

        let archOff = hasTopRound ? max(0.0, archInnerOffsetPx) : 0.0
        let ax0 = x0 + archOff
        let ax1 = x1 - archOff
        let ay0 = y0 + archOff

        let rxTop = hasTopRound ? max(2.0, innerW * params.topRxRatio) : 0.0
        let ryTop = hasTopRound ? max(2.0, innerH * params.topRyRatio) : 0.0
        let rxBot = hasBotRound ? max(2.0, innerW * params.botRxRatio) : 0.0
        let ryBot = hasBotRound ? max(2.0, innerH * params.botRyRatio) : 0.0

        let safeY0 = Int(ceil(ay0 + ryTop + 2.5))
        let safeY1 = Int(floor(y1 - ryBot - 2.5))
        let safeX0 = Int(ceil(ax0 + 2.5))
        let safeX1 = Int(floor(ax1 - 2.5))

        rgb.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for y in 0..<h {
                let py = Double(y) + 0.5
                let dTop = py - ay0
                let dBot = y1 - py
                let dY = min(dTop, dBot)
                let rowOff = y * w * 3

                // 上下とも完全に外側の行は一括で黒塗り
                if dY <= -1.5 {
                    for i in rowOff..<(rowOff + w * 3) { base[i] = 0 }
                    continue
                }

                let isSafeMiddleRow = (y >= safeY0 && y < safeY1)

                for x in 0..<w {
                    if isSafeMiddleRow && x >= safeX0 && x < safeX1 {
                        continue
                    }
                    let px = Double(x) + 0.5
                    let d = signedArchShapeDistance(
                        px: px, py: py,
                        ax0: ax0, ax1: ax1, ay0: ay0, y1: y1,
                        rxTop: rxTop, ryTop: ryTop, rxBot: rxBot, ryBot: ryBot,
                        hasTopRound: hasTopRound, hasBotRound: hasBotRound,
                        isFullTopArch: isFullTopArch, topArchExp: params.topArchExp
                    )

                    if d <= -1.2 {
                        let idx = rowOff + x * 3
                        base[idx] = 0; base[idx + 1] = 0; base[idx + 2] = 0
                    } else if d < 1.2 {
                        let t = (d + 1.2) / 2.4
                        let alpha = t * t * (3.0 - 2.0 * t)
                        let idx = rowOff + x * 3
                        base[idx]     = UInt8(Double(base[idx])     * alpha)
                        base[idx + 1] = UInt8(Double(base[idx + 1]) * alpha)
                        base[idx + 2] = UInt8(Double(base[idx + 2]) * alpha)
                    }
                }
            }
        }
    }

    /// 平行化後の左右画像に共通アーチマスクを適用する。
    /// 射影変換で窓の外側（台紙帯の細い楔）が上下左右の縁に入り込んだ場合は、
    /// 台紙輝度に一致する画素が多い縁の行・列を検出し、左右の最大値だけマスクを内側へ寄せる。
    static func applyArchMaskPair(
        _ left: inout [UInt8],
        _ right: inout [UInt8],
        width w: Int,
        height h: Int,
        params: ArchShapeParams,
        extraInsetRatio: Double,
        cardLuma: Double?
    ) {
        var insets = (top: 0, bottom: 0, left: 0, right: 0)
        if let card = cardLuma, card >= 85.0, w >= 64, h >= 64 {
            let a = residualBorderInsets(left, width: w, height: h, cardLuma: card)
            let b = residualBorderInsets(right, width: w, height: h, cardLuma: card)
            // 下端（bottom）の微小クロップ漏れ・平行化楔によるアナグリフ横線を除去
            // （足先や車輪の過度な切り上げを防ぐため最大でも 4px / 0.8% に制限）
            let safeBottom = min(max(4, Int(Double(h) * 0.008)), max(a.bottom, b.bottom))
            insets = (max(a.top, b.top), safeBottom, max(a.left, b.left), max(a.right, b.right))
        }
        applyParametricArchMask(&left, width: w, height: h, params: params, extraInsetRatio: extraInsetRatio, edgeInsets: insets)
        applyParametricArchMask(&right, width: w, height: h, params: params, extraInsetRatio: extraInsetRatio, edgeInsets: insets)
    }

    /// 縁から最大 3% の範囲で「台紙色の画素が 20% 以上ある行・列」を探し、その最深位置 +2px を返す。
    /// 写真本体に到達した（台紙色画素 5% 未満が 3 行連続）時点で探索を打ち切る。
    static func residualBorderInsets(
        _ rgb: [UInt8], width w: Int, height h: Int, cardLuma: Double
    ) -> (top: Int, bottom: Int, left: Int, right: Int) {
        guard rgb.count >= w * h * 3 else { return (0, 0, 0, 0) }
        let tol = 18.0
        func luma(_ x: Int, _ y: Int) -> Double {
            let i = (y * w + x) * 3
            return (Double(rgb[i]) + Double(rgb[i + 1]) + Double(rgb[i + 2])) / 3.0
        }
        // line: 縁からの距離 d に対し、走査線上の (台紙色比率, 非黒画素数) を返す
        func scan(maxDepth: Int, line: (Int) -> (card: Double, valid: Int)) -> Int {
            var deepest = -1
            var clearRun = 0
            for d in 0..<maxDepth {
                let r = line(d)
                if r.valid < 8 { continue } // 平行化で生じた黒の余白はマスクで消えるため無視
                if r.card >= 0.20 {
                    deepest = d
                    clearRun = 0
                } else if r.card < 0.05 {
                    clearRun += 1
                    if clearRun >= 3 { break }
                }
            }
            return deepest >= 0 ? deepest + 3 : 0
        }
        func row(_ y: Int) -> (card: Double, valid: Int) {
            let xs = w / 10, xe = w - w / 10
            let step = max(1, (xe - xs) / 160)
            var n = 0, c = 0
            var x = xs
            while x < xe {
                let v = luma(x, y)
                if v > 8 {
                    n += 1
                    if abs(v - cardLuma) <= tol { c += 1 }
                }
                x += step
            }
            return (n > 0 ? Double(c) / Double(n) : 0, n)
        }
        func col(_ x: Int) -> (card: Double, valid: Int) {
            let ys = h / 10, ye = h - h / 10
            let step = max(1, (ye - ys) / 160)
            var n = 0, c = 0
            var y = ys
            while y < ye {
                let v = luma(x, y)
                if v > 8 {
                    n += 1
                    if abs(v - cardLuma) <= tol { c += 1 }
                }
                y += step
            }
            return (n > 0 ? Double(c) / Double(n) : 0, n)
        }
        let maxY = max(4, Int(Double(h) * 0.03))
        let maxX = max(4, Int(Double(w) * 0.03))
        let top = scan(maxDepth: maxY) { row($0) }
        let bottom = scan(maxDepth: maxY) { row(h - 1 - $0) }
        let left = scan(maxDepth: maxX) { col($0) }
        let right = scan(maxDepth: maxX) { col(w - 1 - $0) }
        return (top, bottom, left, right)
    }

    /// 自動復元用：4辺独立の適応的内側インセット量を算出する。
    /// ベース安全マージン（左右・上 0.45%、下端は足先保護のため直角時 0.25%）に加え、
    /// 各辺の中央帯域で台紙色または外周黒帯が連続して検出される場合のみ最大 2.0% まで追加インセットする。
    static func computeAdaptiveBorderInsets(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width w: Int,
        height h: Int,
        archParams: ArchShapeParams,
        cardRGB: (r: Double, g: Double, b: Double)?,
        cardLuma: Double?
    ) -> (top: Int, bottom: Int, left: Int, right: Int) {
        guard w >= 64, h >= 64,
              leftRGB.count >= w * h * 3,
              rightRGB.count >= w * h * 3 else {
            return (0, 0, 0, 0)
        }

        let hasTopArch = (archParams.topRxRatio > 0.005 && archParams.topRyRatio > 0.005)
        let hasBotRound = (archParams.botRxRatio > 0.005 && archParams.botRyRatio > 0.005)

        let baseX = max(2, Int((Double(w) * 0.0045).rounded()))
        let baseTop = max(2, Int((Double(h) * 0.0045).rounded()))
        let baseBot = hasBotRound
            ? max(2, Int((Double(h) * 0.0045).rounded()))
            : max(1, Int((Double(h) * 0.0025).rounded()))

        let maxY = max(baseTop + 2, Int((Double(h) * 0.020).rounded()))
        let maxX = max(baseX + 2, Int((Double(w) * 0.020).rounded()))

        @inline(__always)
        func isBorderPixel(_ rgb: [UInt8], idx: Int) -> Bool {
            let r = Double(rgb[idx])
            let g = Double(rgb[idx + 1])
            let b = Double(rgb[idx + 2])
            if r <= 14.0 && g <= 14.0 && b <= 14.0 {
                return true
            }
            if let c = cardRGB {
                return max(abs(r - c.r), max(abs(g - c.g), abs(b - c.b))) <= 22.0
            }
            if let luma = cardLuma, luma >= 85.0 {
                let v = (r + g + b) / 3.0
                return abs(v - luma) <= 18.0
            }
            return false
        }

        func borderRatioRow(_ rgb: [UInt8], y: Int, xs: Int, xe: Int) -> Double {
            guard xe > xs else { return 0.0 }
            let step = max(1, (xe - xs) / 96)
            var n = 0
            var c = 0
            var x = xs
            while x < xe {
                if isBorderPixel(rgb, idx: (y * w + x) * 3) { c += 1 }
                n += 1
                x += step
            }
            return n > 0 ? Double(c) / Double(n) : 0.0
        }

        func borderRatioCol(_ rgb: [UInt8], x: Int, ys: Int, ye: Int) -> Double {
            guard ye > ys else { return 0.0 }
            let step = max(1, (ye - ys) / 96)
            var n = 0
            var c = 0
            var y = ys
            while y < ye {
                if isBorderPixel(rgb, idx: (y * w + x) * 3) { c += 1 }
                n += 1
                y += step
            }
            return n > 0 ? Double(c) / Double(n) : 0.0
        }

        func scanEdge(base: Int, maxDepth: Int, ratioAt: (Int) -> Double) -> Int {
            var deepest = -1
            var clearRun = 0
            let start = max(0, base - 1)
            for d in start..<maxDepth {
                let ratio = ratioAt(d)
                if ratio >= 0.28 {
                    deepest = d
                    clearRun = 0
                } else if ratio < 0.08 {
                    clearRun += 1
                    if clearRun >= 3 { break }
                }
            }
            return deepest >= 0 ? max(base, deepest + 2) : base
        }

        let topXs = hasTopArch ? (w * 2) / 5 : w / 5
        let topXe = hasTopArch ? (w * 3) / 5 : (w * 4) / 5
        let botXs = hasBotRound ? (w * 3) / 10 : w / 5
        let botXe = hasBotRound ? (w * 7) / 10 : (w * 4) / 5
        let colYs = h / 4
        let colYe = (h * 3) / 4

        let top = scanEdge(base: baseTop, maxDepth: maxY) { d in
            max(borderRatioRow(leftRGB, y: d, xs: topXs, xe: topXe),
                borderRatioRow(rightRGB, y: d, xs: topXs, xe: topXe))
        }
        let bottom = scanEdge(base: baseBot, maxDepth: maxY) { d in
            let y = h - 1 - d
            return max(borderRatioRow(leftRGB, y: y, xs: botXs, xe: botXe),
                       borderRatioRow(rightRGB, y: y, xs: botXs, xe: botXe))
        }
        let left = scanEdge(base: baseX, maxDepth: maxX) { d in
            max(borderRatioCol(leftRGB, x: d, ys: colYs, ye: colYe),
                borderRatioCol(rightRGB, x: d, ys: colYs, ye: colYe))
        }
        let right = scanEdge(base: baseX, maxDepth: maxX) { d in
            let x = w - 1 - d
            return max(borderRatioCol(leftRGB, x: x, ys: colYs, ye: colYe),
                       borderRatioCol(rightRGB, x: x, ys: colYs, ye: colYe))
        }

        return (top, bottom, left, right)
    }

    static func cropRGBSubrect(
        _ rgb: [UInt8],
        width w: Int,
        height h: Int,
        top: Int,
        bottom: Int,
        left: Int,
        right: Int
    ) -> [UInt8] {
        let nw = w - left - right
        let nh = h - top - bottom
        guard nw > 0, nh > 0, rgb.count >= w * h * 3 else { return rgb }
        var out = [UInt8](repeating: 0, count: nw * nh * 3)
        let rowBytes = nw * 3
        rgb.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                guard let s = srcRaw.baseAddress, let d = dstRaw.baseAddress else { return }
                for y in 0..<nh {
                    let srcOff = ((y + top) * w + left) * 3
                    let dstOff = y * rowBytes
                    memcpy(d.advanced(by: dstOff), s.advanced(by: srcOff), rowBytes)
                }
            }
        }
        return out
    }

    func largestConnectedComponent(_ mask: [Bool], w: Int, h: Int) -> [Bool] {
        let count = w * h
        var visited = [Bool](repeating: false, count: count)
        var bestComponent: [Int] = []
        var queue: [Int] = []
        queue.reserveCapacity(4096)

        for start in 0..<count where mask[start] && !visited[start] {
            visited[start] = true
            queue.removeAll(keepingCapacity: true)
            queue.append(start)
            var head = 0
            while head < queue.count {
                let cur = queue[head]
                head += 1
                let cx = cur % w
                let cy = cur / w
                if cx > 0 {
                    let n = cur - 1
                    if mask[n] && !visited[n] { visited[n] = true; queue.append(n) }
                }
                if cx + 1 < w {
                    let n = cur + 1
                    if mask[n] && !visited[n] { visited[n] = true; queue.append(n) }
                }
                if cy > 0 {
                    let n = cur - w
                    if mask[n] && !visited[n] { visited[n] = true; queue.append(n) }
                }
                if cy + 1 < h {
                    let n = cur + w
                    if mask[n] && !visited[n] { visited[n] = true; queue.append(n) }
                }
            }
            if queue.count > bestComponent.count {
                bestComponent = queue
            }
        }

        var out = [Bool](repeating: false, count: count)
        for idx in bestComponent {
            out[idx] = true
        }
        return out
    }

    func boundingBox(mask: [Bool], w: Int, h: Int) -> IntBox? {
        var minX = w, maxX = -1, minY = h, maxY = -1
        for y in 0..<h {
            for x in 0..<w where mask[y * w + x] {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX > minX + 8, maxY > minY + 8 else { return nil }
        return IntBox(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
    }

    func largestInscribedRect(mask: [Bool], w: Int, h: Int) -> IntBox? {
        var heights = [Int](repeating: 0, count: w)
        var bestArea = 0
        var best: IntBox? = nil
        var stack: [Int] = []
        stack.reserveCapacity(w)

        for y in 0..<h {
            for x in 0..<w {
                heights[x] = mask[y * w + x] ? (heights[x] + 1) : 0
            }
            stack.removeAll(keepingCapacity: true)
            for x in 0...w {
                let curH = (x == w) ? 0 : heights[x]
                while let top = stack.last, heights[top] > curH {
                    stack.removeLast()
                    let rectH = heights[top]
                    let leftBound = stack.last.map { $0 + 1 } ?? 0
                    let rectW = x - leftBound
                    let area = rectW * rectH
                    if area > bestArea {
                        bestArea = area
                        best = IntBox(minX: leftBound, minY: y - rectH + 1, maxX: x, maxY: y + 1)
                    }
                }
                stack.append(x)
            }
        }
        return best
    }

    func applyProbMask(
        _ rgb: inout [UInt8],
        w: Int,
        h: Int,
        cropX: Int,
        cropY: Int,
        srcW: Int,
        srcH: Int,
        probMap: [Float],
        mw: Int,
        mh: Int
    ) {
        let sxScale = Float(mw) / Float(srcW)
        let syScale = Float(mh) / Float(srcH)

        rgb.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for y in 0..<h {
                let fy = min(Float(mh - 1), max(0, (Float(cropY + y) + 0.5) * syScale - 0.5))
                let y0 = Int(fy), y1 = min(mh - 1, y0 + 1)
                let ay = fy - Float(y0)
                let rowOff = y * w * 3
                for x in 0..<w {
                    let fx = min(Float(mw - 1), max(0, (Float(cropX + x) + 0.5) * sxScale - 0.5))
                    let x0 = Int(fx), x1 = min(mw - 1, x0 + 1)
                    let ax = fx - Float(x0)

                    let p = probMap[y0 * mw + x0] * (1 - ax) * (1 - ay)
                          + probMap[y0 * mw + x1] * ax * (1 - ay)
                          + probMap[y1 * mw + x0] * (1 - ax) * ay
                          + probMap[y1 * mw + x1] * ax * ay

                    // 確率 0.35〜0.65 の間を滑らかにフェード
                    let alpha = min(1.0, max(0.0, (p - 0.35) / 0.30))
                    if alpha < 0.999 {
                        let idx = rowOff + x * 3
                        base[idx]     = UInt8(Float(base[idx])     * alpha)
                        base[idx + 1] = UInt8(Float(base[idx + 1]) * alpha)
                        base[idx + 2] = UInt8(Float(base[idx + 2]) * alpha)
                    }
                }
            }
        }
    }

    /// マスクの下辺（Bottom edge）から写真の傾き角（ラジアン）をロバストに推定する
    static func estimateSkewAngle(
        maskL: [Bool], boxL: IntBox,
        maskR: [Bool], boxR: IntBox,
        w mw: Int, h mh: Int
    ) -> Double {
        func lineSlope(mask: [Bool], box: IntBox) -> (slope: Double, confidence: Double)? {
            let bw = box.maxX - box.minX + 1
            let bh = box.maxY - box.minY + 1
            guard bw >= 32, bh >= 32 else { return nil }
            let x0 = box.minX + Int(Double(bw) * 0.20)
            let x1 = box.maxX - Int(Double(bw) * 0.20)
            guard x1 > x0 + 16 else { return nil }

            var points: [(x: Double, y: Double)] = []
            points.reserveCapacity(x1 - x0)
            let yMinScan = max(0, box.maxY - Int(Double(bh) * 0.25))
            for x in x0..<x1 {
                for y in stride(from: box.maxY, through: yMinScan, by: -1) {
                    if mask[y * mw + x] {
                        points.append((Double(x), Double(y)))
                        break
                    }
                }
            }
            guard points.count >= 16 else { return nil }

            let n = Double(points.count)
            let sumX = points.reduce(0.0) { $0 + $1.x }
            let sumY = points.reduce(0.0) { $0 + $1.y }
            let meanX = sumX / n
            let meanY = sumY / n
            var num = 0.0, den = 0.0
            for p in points {
                num += (p.x - meanX) * (p.y - meanY)
                den += (p.x - meanX) * (p.x - meanX)
            }
            guard den > 1e-6 else { return nil }
            let slope = num / den

            var resSumSq = 0.0
            for p in points {
                let err = (p.y - meanY) - slope * (p.x - meanX)
                resSumSq += err * err
            }
            let resStd = sqrt(resSumSq / n)
            let confidence = max(0.0, 1.0 - resStd / 3.0)
            return (slope, confidence)
        }

        let fitL = lineSlope(mask: maskL, box: boxL)
        let fitR = lineSlope(mask: maskR, box: boxR)

        // 左右両眼の写真下辺が十分な直線性を持ち、かつ互いに傾きが整合一致（差 <= 0.025 ≈ 1.4°）するときのみ傾きを採用
        guard let l = fitL, let r = fitR,
              l.confidence >= 0.35, r.confidence >= 0.35,
              abs(l.slope - r.slope) <= 0.025 else {
            return 0.0
        }
        let slope = (l.slope + r.slope) * 0.5

        let angle = atan(slope)
        let deg = abs(angle * 180.0 / .pi)
        if deg >= 0.15 && deg <= 3.5 {
            return angle
        }
        return 0.0
    }

    /// 指定された中心 (cx, cy) と回転角 theta (ラジアン) で、高精度バイリニア補間により切り出す
    func cropRotatedRGB(
        _ src: [UInt8],
        srcW: Int,
        srcH: Int,
        centerX cx: Double,
        centerY cy: Double,
        width w: Int,
        height h: Int,
        angleRad theta: Double
    ) -> [UInt8] {
        guard abs(theta) >= 0.002 else {
            let x0 = max(0, min(srcW - w, Int(round(cx - Double(w) * 0.5))))
            let y0 = max(0, min(srcH - h, Int(round(cy - Double(h) * 0.5))))
            return cropRGB(src, srcW: srcW, x: x0, y: y0, w: w, h: h)
        }

        var out = [UInt8](repeating: 0, count: w * h * 3)
        let cosT = cos(theta)
        let sinT = sin(theta)
        let halfW = Double(w) * 0.5
        let halfH = Double(h) * 0.5

        src.withUnsafeBufferPointer { sPtr in
            out.withUnsafeMutableBufferPointer { dPtr in
                guard let s = sPtr.baseAddress, let d = dPtr.baseAddress else { return }
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    let v = Double(y) - halfH
                    let dRowOff = y * w * 3
                    for x in 0..<w {
                        let u = Double(x) - halfW
                        let sx = cx + u * cosT - v * sinT
                        let sy = cy + u * sinT + v * cosT

                        let di = dRowOff + x * 3
                        if sx >= 0 && sx < Double(srcW - 1) && sy >= 0 && sy < Double(srcH - 1) {
                            let x0 = Int(sx), x1 = x0 + 1
                            let y0 = Int(sy), y1 = y0 + 1
                            let ax = Float(sx - Double(x0))
                            let ay = Float(sy - Double(y0))

                            let w00 = (1 - ax) * (1 - ay)
                            let w10 = ax * (1 - ay)
                            let w01 = (1 - ax) * ay
                            let w11 = ax * ay

                            let r0 = y0 * srcW * 3
                            let r1 = y1 * srcW * 3
                            let p00 = r0 + x0 * 3
                            let p10 = r0 + x1 * 3
                            let p01 = r1 + x0 * 3
                            let p11 = r1 + x1 * 3

                            d[di]     = UInt8(min(255, max(0, Int(Float(s[p00])     * w00 + Float(s[p10])     * w10 + Float(s[p01])     * w01 + Float(s[p11])     * w11 + 0.5))))
                            d[di + 1] = UInt8(min(255, max(0, Int(Float(s[p00 + 1]) * w00 + Float(s[p10 + 1]) * w10 + Float(s[p01 + 1]) * w01 + Float(s[p11 + 1]) * w11 + 0.5))))
                            d[di + 2] = UInt8(min(255, max(0, Int(Float(s[p00 + 2]) * w00 + Float(s[p10 + 2]) * w10 + Float(s[p01 + 2]) * w01 + Float(s[p11 + 2]) * w11 + 0.5))))
                        }
                    }
                }
            }
        }
        return out
    }

    func cropRGB(_ src: [UInt8], srcW: Int, x: Int, y: Int, w: Int, h: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: w * h * 3)
        let rowBytes = w * 3
        for row in 0..<h {
            let srcOff = ((y + row) * srcW + x) * 3
            let dstOff = row * rowBytes
            out[dstOff..<(dstOff + rowBytes)] = src[srcOff..<(srcOff + rowBytes)]
        }
        return out
    }

    func makeCGImage(from rgb: [UInt8], width: Int, height: Int) -> CGImage? {
        let count = width * height
        guard rgb.count >= count * 3 else { return nil }
        var rgba = [UInt8](repeating: 255, count: count * 4)
        rgb.withUnsafeBufferPointer { sPtr in
            rgba.withUnsafeMutableBufferPointer { dPtr in
                guard let s = sPtr.baseAddress, let d = dPtr.baseAddress else { return }
                for i in 0..<count {
                    let si = i * 3, di = i * 4
                    d[di] = s[si]; d[di + 1] = s[si + 1]; d[di + 2] = s[si + 2]
                }
            }
        }
        guard let cfData = CFDataCreate(kCFAllocatorDefault, rgba, rgba.count),
              let provider = CGDataProvider(data: cfData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
