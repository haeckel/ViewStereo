import Foundation

/// ステレオ写真の右下等に押された赤いスタンプ印（透かし・検印等）を自動検出し、
/// 左画像の対応する実写テクスチャから非破壊で修復するプロトタイプエンジン。
enum StereoRedStampRemover {

    struct Result: Sendable {
        let left: [UInt8]
        let right: [UInt8]
        let detectedPixelCount: Int
        let estimatedDisparityX: Int
    }

    /// 整準済みステレオペア（RGB 3バイト/ピクセル）に対して赤いスタンプの検出・修復を行う。
    nonisolated static func removeRedStamp(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width: Int,
        height: Int
    ) -> Result {
        let pixelCount = width * height
        guard width >= 64, height >= 64,
              leftRGB.count == pixelCount * 3,
              rightRGB.count == pixelCount * 3 else {
            return Result(left: leftRGB, right: rightRGB, detectedPixelCount: 0, estimatedDisparityX: 0)
        }

        // 1. 画像全体の典型的なセピア色調（R - G, R - B の中央値）を間引きサンプリングで推定
        var rgSamples: [Int] = []
        var rbSamples: [Int] = []
        let stepX = max(4, width / 64)
        let stepY = max(4, height / 64)
        rgSamples.reserveCapacity(4096)
        rbSamples.reserveCapacity(4096)

        for y in stride(from: 0, to: height, by: stepY) {
            for x in stride(from: 0, to: width, by: stepX) {
                // 右下コーナーはスタンプ領域になり得るためベースライン推定から除外
                if x >= (width * 65) / 100 && y >= (height * 65) / 100 {
                    continue
                }
                let idx = (y * width + x) * 3
                let r = Int(rightRGB[idx])
                let g = Int(rightRGB[idx + 1])
                let b = Int(rightRGB[idx + 2])
                rgSamples.append(r - g)
                rbSamples.append(r - b)
            }
        }
        guard !rgSamples.isEmpty else {
            return Result(left: leftRGB, right: rightRGB, detectedPixelCount: 0, estimatedDisparityX: 0)
        }
        rgSamples.sort()
        rbSamples.sort()
        let baseRG = rgSamples[rgSamples.count / 2]
        let baseRB = rbSamples[rbSamples.count / 2]

        // 2. 右画像の右下エリア（右45% × 下45%）で赤色スタンプ候補ピクセルを検出
        let roiX0 = (width * 55) / 100
        let roiY0 = (height * 55) / 100
        var rawMask = [UInt8](repeating: 0, count: pixelCount)
        var rawCount = 0

        for y in roiY0..<height {
            let rowOffset = y * width
            for x in roiX0..<width {
                let idx = (rowOffset + x) * 3
                let r = Int(rightRGB[idx])
                let g = Int(rightRGB[idx + 1])
                let b = Int(rightRGB[idx + 2])

                let rgExcess = (r - g) - baseRG
                let rbExcess = (r - b) - baseRB

                // 赤スタンプ条件：基準セピアより明確に赤が強く、かつ純粋な黄・緑ではない
                if rgExcess >= 12 && rbExcess >= 8 && r > g + 11 && r > 55 {
                    // 黄色寄り（Gが高くBだけ低い）を除外するため、GとBのバランスを確認
                    let gbDiff = g - b
                    if gbDiff < (r - g) {
                        rawMask[rowOffset + x] = 1
                        rawCount += 1
                    }
                }
            }
        }

        // 検出数が極端に少ない場合はスタンプなしと判定（誤検出防止・右下隅の小面積スタンプにも対応）
        let minRequiredPixels = max(25, pixelCount / 10000)
        guard rawCount >= minRequiredPixels else {
            return Result(left: leftRGB, right: rightRGB, detectedPixelCount: 0, estimatedDisparityX: 0)
        }

        // 3. 局所ステレオ整合性チェック（手彩色ドレス等への誤爆防止）：
        //    左画像の同一行・視差探索範囲内における赤み（R - G）の分布を確認し、
        //    右画像と同程度以上の赤みがある場合は「本物の赤い被写体」として保護する。
        //    淡いピンクの手彩色ドレスの上に濃い赤スタンプが重なっている場合は、
        //    右画像の赤みが左画像より明確に強いためスタンプとして正しく抽出される。
        let stereoSearchX = max(20, min(80, width / 10))
        var leftRG = [Int](repeating: 0, count: width)
        var leftRB = [Int](repeating: 0, count: width)
        var filteredCount = 0

        for y in roiY0..<height {
            let rowOffset = y * width
            var hasCandidateInRow = false
            for x in roiX0..<width {
                if rawMask[rowOffset + x] != 0 {
                    hasCandidateInRow = true
                    break
                }
            }
            guard hasCandidateInRow else { continue }

            for x in 0..<width {
                let idx = (rowOffset + x) * 3
                let r = Int(leftRGB[idx])
                let g = Int(leftRGB[idx + 1])
                let b = Int(leftRGB[idx + 2])
                leftRG[x] = r - g
                leftRB[x] = r - b
            }

            for x in roiX0..<width {
                if rawMask[rowOffset + x] == 0 { continue }
                let idx = (rowOffset + x) * 3
                let rRG = Int(rightRGB[idx]) - Int(rightRGB[idx + 1])
                let rRB = Int(rightRGB[idx]) - Int(rightRGB[idx + 2])

                let lx0 = max(0, x - stereoSearchX)
                let lx1 = min(width - 1, x + stereoSearchX)
                var similarRedCount = 0
                for lx in lx0...lx1 {
                    // 左画像の赤みが右画像の70%以上ある場合のみ「左右共通の赤い被写体」とみなす
                    if leftRG[lx] * 10 >= rRG * 7 && leftRB[lx] * 10 >= rRB * 7 && leftRG[lx] > 9 {
                        similarRedCount += 1
                        if similarRedCount >= 4 { break }
                    }
                }
                if similarRedCount >= 4 {
                    // 左右両方にある赤い被写体（手彩色ドレス等）なので保護
                    rawMask[rowOffset + x] = 0
                } else {
                    filteredCount += 1
                }
            }
        }
        guard filteredCount >= minRequiredPixels else {
            return Result(left: leftRGB, right: rightRGB, detectedPixelCount: 0, estimatedDisparityX: 0)
        }

        // 4. モルフォロジー膨張＋クロージングで白抜き文字（"PROTECTED"等）や枠内の隙間を包含
        let dilateRadius = max(4, min(14, min(width, height) / 90))
        let dilated = dilateMask(rawMask, width: width, height: height, roiX0: roiX0, roiY0: roiY0, radius: dilateRadius)
        // さらに少し広げて白抜き文字の隙間を完全に埋める（Closing）
        let closeRadius = max(3, dilateRadius / 2)
        let closed = erodeMask(
            dilateMask(dilated, width: width, height: height, roiX0: roiX0, roiY0: roiY0, radius: closeRadius),
            width: width, height: height, roiX0: roiX0, roiY0: roiY0, radius: closeRadius
        )

        // マスクのバウンディングボックスを算出
        var minX = width, maxX = -1, minY = height, maxY = -1
        var finalMaskCount = 0
        for y in roiY0..<height {
            let rowOffset = y * width
            for x in roiX0..<width {
                if closed[rowOffset + x] != 0 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                    finalMaskCount += 1
                }
            }
        }
        guard finalMaskCount >= minRequiredPixels, minX <= maxX, minY <= maxY else {
            return Result(left: leftRGB, right: rightRGB, detectedPixelCount: 0, estimatedDisparityX: 0)
        }

        // 5. マスク周囲のリング領域（スタンプに汚染されていない正常領域）を用いて局所視差 (dx, dy) を推定
        let ringMargin = max(16, min(40, min(width, height) / 20))
        let ringX0 = max(0, minX - ringMargin)
        let ringY0 = max(0, minY - ringMargin)
        let ringX1 = min(width - 1, maxX + ringMargin)
        let ringY1 = min(height - 1, maxY + ringMargin)

        var ringPoints: [(x: Int, y: Int)] = []
        ringPoints.reserveCapacity(1024)
        let ringStride = max(2, ringMargin / 10)
        for y in stride(from: ringY0, through: ringY1, by: ringStride) {
            let rowOffset = y * width
            for x in stride(from: ringX0, through: ringX1, by: ringStride) {
                if closed[rowOffset + x] == 0 {
                    ringPoints.append((x, y))
                }
            }
        }

        let maxDispX = max(24, min(120, width / 10))
        var bestDX = 0
        var bestDY = 0
        var bestScore = Double.greatestFiniteMagnitude

        if !ringPoints.isEmpty {
            for dy in -2...2 {
                for dx in -maxDispX...maxDispX {
                    var sad: Double = 0
                    var validCount = 0
                    for pt in ringPoints {
                        let lx = pt.x + dx
                        let ly = pt.y + dy
                        if lx >= 0 && lx < width && ly >= 0 && ly < height {
                            let rIdx = (pt.y * width + pt.x) * 3
                            let lIdx = (ly * width + lx) * 3
                            // 輝度ベースで比較（色ズレに強くする）
                            let rY = 0.299 * Double(rightRGB[rIdx]) + 0.587 * Double(rightRGB[rIdx + 1]) + 0.114 * Double(rightRGB[rIdx + 2])
                            let lY = 0.299 * Double(leftRGB[lIdx]) + 0.587 * Double(leftRGB[lIdx + 1]) + 0.114 * Double(leftRGB[lIdx + 2])
                            sad += abs(rY - lY)
                            validCount += 1
                        }
                    }
                    if validCount >= max(16, ringPoints.count / 3) {
                        let meanSAD = sad / Double(validCount)
                        if meanSAD < bestScore {
                            bestScore = meanSAD
                            bestDX = dx
                            bestDY = dy
                        }
                    }
                }
            }
        }

        // 6. マスク周囲リングでの局所色調オフセット (Right - Left) とセピア比率 (G/R, B/R) を計算
        var sumDR: Double = 0, sumDG: Double = 0, sumDB: Double = 0
        var sumR: Double = 0, sumG: Double = 0, sumB: Double = 0
        var colorCount = 0
        for pt in ringPoints {
            let lx = pt.x + bestDX
            let ly = pt.y + bestDY
            if lx >= 0 && lx < width && ly >= 0 && ly < height {
                let rIdx = (pt.y * width + pt.x) * 3
                let lIdx = (ly * width + lx) * 3
                let rr = Double(rightRGB[rIdx])
                let rg = Double(rightRGB[rIdx + 1])
                let rb = Double(rightRGB[rIdx + 2])
                sumDR += rr - Double(leftRGB[lIdx])
                sumDG += rg - Double(leftRGB[lIdx + 1])
                sumDB += rb - Double(leftRGB[lIdx + 2])
                sumR += rr
                sumG += rg
                sumB += rb
                colorCount += 1
            }
        }
        let offsetR = colorCount > 0 ? sumDR / Double(colorCount) : 0
        let offsetG = colorCount > 0 ? sumDG / Double(colorCount) : 0
        let offsetB = colorCount > 0 ? sumDB / Double(colorCount) : 0
        let ratioGR = sumR > 1.0 ? (sumG / sumR) : 0.88
        let ratioBR = sumR > 1.0 ? (sumB / sumR) : 0.72

        // 7. ソフトマスク（境界フェザリング）を作成
        let featherRadius = max(3, min(10, dilateRadius))
        let alphaMask = boxBlurMask(closed, width: width, height: height,
                                    x0: max(0, minX - featherRadius),
                                    y0: max(0, minY - featherRadius),
                                    x1: min(width - 1, maxX + featherRadius),
                                    y1: min(height - 1, maxY + featherRadius),
                                    radius: featherRadius)

        // 8. 右画像のスタンプ領域を左画像からのステレオ転写（範囲外はRチャンネル色分離復元）で修復
        var outRight = rightRGB
        let blendX0 = max(0, minX - featherRadius)
        let blendY0 = max(0, minY - featherRadius)
        let blendX1 = min(width - 1, maxX + featherRadius)
        let blendY1 = min(height - 1, maxY + featherRadius)

        for y in blendY0...blendY1 {
            let rowOffset = y * width
            for x in blendX0...blendX1 {
                let alpha = alphaMask[rowOffset + x]
                if alpha <= 0.001 { continue }

                let rIdx = (rowOffset + x) * 3
                let origR = Double(rightRGB[rIdx])
                let origG = Double(rightRGB[rIdx + 1])
                let origB = Double(rightRGB[rIdx + 2])

                let lx = x + bestDX
                let ly = y + bestDY

                let targetR: Double
                let targetG: Double
                let targetB: Double

                if lx >= 0 && lx < width && ly >= 0 && ly < height {
                    // 左画像から実写テクスチャを転写＋局所色調合わせ
                    let lIdx = (ly * width + lx) * 3
                    targetR = min(255.0, max(0.0, Double(leftRGB[lIdx]) + offsetR))
                    targetG = min(255.0, max(0.0, Double(leftRGB[lIdx + 1]) + offsetG))
                    targetB = min(255.0, max(0.0, Double(leftRGB[lIdx + 2]) + offsetB))
                } else {
                    // 左画像の範囲外（最右端のオクルージョン領域）はRチャンネルからセピア色調を再構成
                    let baseLum = origR
                    targetR = min(255.0, max(0.0, baseLum))
                    targetG = min(255.0, max(0.0, baseLum * ratioGR))
                    targetB = min(255.0, max(0.0, baseLum * ratioBR))
                }

                let invAlpha = 1.0 - alpha
                outRight[rIdx]     = UInt8(min(255.0, max(0.0, (origR * invAlpha + targetR * alpha).rounded())))
                outRight[rIdx + 1] = UInt8(min(255.0, max(0.0, (origG * invAlpha + targetG * alpha).rounded())))
                outRight[rIdx + 2] = UInt8(min(255.0, max(0.0, (origB * invAlpha + targetB * alpha).rounded())))
            }
        }

        return Result(
            left: leftRGB,
            right: outRight,
            detectedPixelCount: finalMaskCount,
            estimatedDisparityX: bestDX
        )
    }

    // MARK: - Morphological Helpers (Separable 1D H + V)

    nonisolated private static func dilateMask(
        _ src: [UInt8], width: Int, height: Int, roiX0: Int, roiY0: Int, radius: Int
    ) -> [UInt8] {
        var temp = [UInt8](repeating: 0, count: width * height)
        var dst = [UInt8](repeating: 0, count: width * height)
        let xStart = max(0, roiX0 - radius)
        let yStart = max(0, roiY0 - radius)

        // Horizontal pass
        for y in yStart..<height {
            let row = y * width
            for x in xStart..<width {
                var found: UInt8 = 0
                let lo = max(0, x - radius)
                let hi = min(width - 1, x + radius)
                for k in lo...hi {
                    if src[row + k] != 0 { found = 1; break }
                }
                temp[row + x] = found
            }
        }
        // Vertical pass
        for y in yStart..<height {
            let lo = max(0, y - radius)
            let hi = min(height - 1, y + radius)
            let row = y * width
            for x in xStart..<width {
                var found: UInt8 = 0
                for k in lo...hi {
                    if temp[k * width + x] != 0 { found = 1; break }
                }
                dst[row + x] = found
            }
        }
        return dst
    }

    nonisolated private static func erodeMask(
        _ src: [UInt8], width: Int, height: Int, roiX0: Int, roiY0: Int, radius: Int
    ) -> [UInt8] {
        var temp = [UInt8](repeating: 0, count: width * height)
        var dst = [UInt8](repeating: 0, count: width * height)
        let xStart = max(0, roiX0 - radius)
        let yStart = max(0, roiY0 - radius)

        // Horizontal pass
        for y in yStart..<height {
            let row = y * width
            for x in xStart..<width {
                var allOne: UInt8 = 1
                let lo = max(0, x - radius)
                let hi = min(width - 1, x + radius)
                for k in lo...hi {
                    if src[row + k] == 0 { allOne = 0; break }
                }
                temp[row + x] = allOne
            }
        }
        // Vertical pass
        for y in yStart..<height {
            let lo = max(0, y - radius)
            let hi = min(height - 1, y + radius)
            let row = y * width
            for x in xStart..<width {
                var allOne: UInt8 = 1
                for k in lo...hi {
                    if temp[k * width + x] == 0 { allOne = 0; break }
                }
                dst[row + x] = allOne
            }
        }
        return dst
    }

    nonisolated private static func boxBlurMask(
        _ src: [UInt8], width: Int, height: Int,
        x0: Int, y0: Int, x1: Int, y1: Int, radius: Int
    ) -> [Double] {
        var temp = [Double](repeating: 0, count: width * height)
        var dst = [Double](repeating: 0, count: width * height)
        let r = max(1, radius)

        for y in y0...y1 {
            let row = y * width
            for x in x0...x1 {
                let lo = max(0, x - r)
                let hi = min(width - 1, x + r)
                var sum = 0.0
                for k in lo...hi {
                    sum += Double(src[row + k])
                }
                temp[row + x] = sum / Double(hi - lo + 1)
            }
        }
        for y in y0...y1 {
            let lo = max(0, y - r)
            let hi = min(height - 1, y + r)
            let row = y * width
            for x in x0...x1 {
                var sum = 0.0
                for k in lo...hi {
                    sum += temp[k * width + x]
                }
                dst[row + x] = sum / Double(hi - lo + 1)
            }
        }
        return dst
    }
}
