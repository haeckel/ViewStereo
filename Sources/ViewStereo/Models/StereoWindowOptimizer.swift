import AppKit
import Foundation
import StereoCore

/// ステレオウィンドウ最適シフト計算・密エッジ視差プローブ・外れ値除去・
/// 2D→3D 深度視差セットアップ・エルゴノミクス診断・ゼロレイテンシドラッグプレビュー生成を担う
/// ステートレスな計算エンジン（Phase A-6c）。
enum StereoWindowOptimizer {

    struct WindowErgonomicsResult: Sendable, Equatable {
        let hasWindowViolationRisk: Bool
        let requiresFloatingWindow: Bool
        let dispRangePct: Double
        let nearPct: Double
        let farPct: Double
    }

    struct FastDragPreviewResult {
        let image: NSImage?
        let ergonomics: WindowErgonomicsResult
        let estimatedFullCropWidth: Int
    }

    // MARK: - Window Optimization Options

    static func makeWindowOptimizationOptions(preserveArch: Bool) -> WindowOptimizationOptions {
        var opts = WindowOptimizationOptions()
        opts.edgeBandRatio = preserveArch ? 0.11 : 0.09
        opts.lambdaWindowViolation = 180.0
        opts.lambdaSaliency = 0.5
        opts.maxComfortRatio = preserveArch ? 0.040 : 0.045
        opts.lambdaNear = 120.0
        opts.lambdaFar = 120.0
        return opts
    }

    // MARK: - Dense Edge Disparity Probing

    /// 平行化済み低解像度ペアの左右端・上下端で NCC＋ピーク一意性に基づく密エッジ視差を計測し、
    /// SIFT スパース特徴点が乗らない手前エッジ（ガラスケース・柵・床・額縁等）の視差を補強する
    static func probeDenseEdgeDisparitySamples(
        rectLeftRGB: [UInt8],
        rectRightRGB: [UInt8],
        alphaL: [UInt8]?,
        alphaR: [UInt8]?,
        rectW: Int,
        rectH: Int,
        fullW: Int,
        fullH: Int,
        medianParallaxFull: Double,
        isCardSource: Bool
    ) -> [DisparitySample] {
        guard rectW >= 64, rectH >= 48, fullW >= 64, fullH >= 48,
              rectLeftRGB.count >= rectW * rectH * 3,
              rectRightRGB.count >= rectW * rectH * 3 else {
            return []
        }

        let targetMax = 360
        let scale = Double(targetMax) / Double(max(rectW, rectH))
        let dw = (scale < 1.0) ? max(64, Int((Double(rectW) * scale).rounded())) : rectW
        let dh = (scale < 1.0) ? max(48, Int((Double(rectH) * scale).rounded())) : rectH
        let dCount = dw * dh

        var gL = [Float](repeating: 0, count: dCount)
        var gR = [Float](repeating: 0, count: dCount)
        var validL = [Bool](repeating: false, count: dCount)
        var validR = [Bool](repeating: false, count: dCount)
        var isRedStampR = [Bool](repeating: false, count: dCount)

        let hasAlphaL = (alphaL?.count ?? 0) >= rectW * rectH
        let hasAlphaR = (alphaR?.count ?? 0) >= rectW * rectH

        for dy in 0..<dh {
            let sy = min(rectH - 1, (dy * rectH) / dh)
            let sRow = sy * rectW
            let dRow = dy * dw
            for dx in 0..<dw {
                let sx = min(rectW - 1, (dx * rectW) / dw)
                let si = sRow + sx
                let sp = si * 3
                let di = dRow + dx

                let rL = Float(rectLeftRGB[sp]), grL = Float(rectLeftRGB[sp + 1]), bL = Float(rectLeftRGB[sp + 2])
                let lumaL = 0.299 * rL + 0.587 * grL + 0.114 * bL
                gL[di] = lumaL
                let aOKL = !hasAlphaL || alphaL![si] >= 220
                validL[di] = aOKL && (lumaL >= 8.0)

                let rR = Float(rectRightRGB[sp]), grR = Float(rectRightRGB[sp + 1]), bR = Float(rectRightRGB[sp + 2])
                let lumaR = 0.299 * rR + 0.587 * grR + 0.114 * bR
                gR[di] = lumaR
                let aOKR = !hasAlphaR || alphaR![si] >= 220
                validR[di] = aOKR && (lumaR >= 8.0)

                if isCardSource && rR >= 125.0 && (rR - max(grR, bR)) >= 35.0 {
                    isRedStampR[di] = true
                }
            }
        }

        let pw = max(24, Int((Double(dw) * 0.12).rounded()))
        let ph = max(24, Int((Double(dh) * 0.14).rounded()))
        guard dw > pw + 8, dh > ph + 8 else { return [] }

        let centerS = Int((medianParallaxFull * Double(dw) / Double(fullW)).rounded())
        let searchR = max(16, Int((Double(dw) * 0.10).rounded()))
        let sMin = centerS - searchR
        let sMax = centerS + searchR

        var patchCoords: [(x0: Int, y0: Int)] = []
        patchCoords.reserveCapacity(40)

        // 左端帯 (xRatio in [0.02, 0.10] x y 6段)
        for yr in [0.14, 0.27, 0.40, 0.53, 0.66, 0.79] {
            let y0 = max(2, min(dh - ph - 2, Int((Double(dh) * yr).rounded())))
            for xr in [0.02, 0.10] {
                patchCoords.append((max(2, min(dw - pw - 2, Int((Double(dw) * xr).rounded()))), y0))
            }
        }
        // 右端帯 (xRatio in [0.78, 0.86] x y 6段)
        for yr in [0.14, 0.27, 0.40, 0.53, 0.66, 0.79] {
            let y0 = max(2, min(dh - ph - 2, Int((Double(dh) * yr).rounded())))
            for xr in [0.78, 0.86] {
                patchCoords.append((max(2, min(dw - pw - 2, Int((Double(dw) * xr).rounded()))), y0))
            }
        }
        // 下端帯 (yRatio = 0.83 x 7列)
        let botY0 = max(2, min(dh - ph - 2, Int((Double(dh) * 0.83).rounded())))
        for k in 0..<7 {
            let xr = 0.04 + 0.80 * Double(k) / 6.0
            patchCoords.append((max(2, min(dw - pw - 2, Int((Double(dw) * xr).rounded()))), botY0))
        }
        // 上端帯 (yRatio = 0.12 x 5列)
        let topY0 = max(2, min(dh - ph - 2, Int((Double(dh) * 0.12).rounded())))
        for k in 0..<5 {
            let xr = 0.14 + 0.60 * Double(k) / 4.0
            patchCoords.append((max(2, min(dw - pw - 2, Int((Double(dw) * xr).rounded()))), topY0))
        }

        let maxAllowedDev = Double(fullW) * 0.075
        let scaleFullX = Double(fullW) / Double(dw)
        let scaleFullY = Double(fullH) / Double(dh)
        let nTotal = pw * ph
        let minValidCount = Int(Double(nTotal) * 0.96)
        var corrs = [Double](repeating: -1.0, count: max(1, sMax - sMin + 1))
        var outSamples: [DisparitySample] = []
        outSamples.reserveCapacity(patchCoords.count)

        for (x0, y0) in patchCoords {
            guard validL[y0 * dw + x0],
                  validL[y0 * dw + (x0 + pw - 1)],
                  validL[(y0 + ph - 1) * dw + x0],
                  validL[(y0 + ph - 1) * dw + (x0 + pw - 1)] else { continue }

            var sumA = 0.0, sumA2 = 0.0, validCntL = 0
            for y in y0..<(y0 + ph) {
                let row = y * dw
                for x in x0..<(x0 + pw) {
                    let idx = row + x
                    if validL[idx] { validCntL += 1 }
                    let v = Double(gL[idx])
                    sumA += v
                    sumA2 += v * v
                }
            }
            guard validCntL >= minValidCount else { continue }
            let meanA = sumA / Double(nTotal)
            let varA = sumA2 - meanA * sumA
            guard varA > 0 else { continue }
            let stdA = sqrt(varA / Double(nTotal))
            guard stdA >= 12.0 else { continue }
            let normA = sqrt(varA)

            let inBottomRightStampZone = isCardSource && (Double(x0 + pw) >= Double(dw) * 0.72) && (Double(y0 + ph) >= Double(dh) * 0.72)
            var bestIdx = -1
            var bestCorr = -1.0

            for sIdx in 0..<(sMax - sMin + 1) {
                let s = sMin + sIdx
                let rx0 = x0 + s
                if rx0 < 0 || rx0 + pw > dw {
                    corrs[sIdx] = -1.0
                    continue
                }
                guard validR[y0 * dw + rx0],
                      validR[y0 * dw + (rx0 + pw - 1)],
                      validR[(y0 + ph - 1) * dw + rx0],
                      validR[(y0 + ph - 1) * dw + (rx0 + pw - 1)] else {
                    corrs[sIdx] = -1.0
                    continue
                }
                var sumB = 0.0, sumB2 = 0.0, sumAB = 0.0
                var validCntR = 0, redCntR = 0
                for y in y0..<(y0 + ph) {
                    let row = y * dw
                    for dx in 0..<pw {
                        let li = row + (x0 + dx)
                        let ri = row + (rx0 + dx)
                        if validR[ri] { validCntR += 1 }
                        if inBottomRightStampZone && isRedStampR[ri] { redCntR += 1 }
                        let a = Double(gL[li])
                        let b = Double(gR[ri])
                        sumB += b
                        sumB2 += b * b
                        sumAB += a * b
                    }
                }
                if validCntR < minValidCount || (inBottomRightStampZone && Double(redCntR) >= Double(nTotal) * 0.15) {
                    corrs[sIdx] = -1.0
                    continue
                }
                let meanB = sumB / Double(nTotal)
                let varB = sumB2 - meanB * sumB
                guard varB > 1e-3 else {
                    corrs[sIdx] = -1.0
                    continue
                }
                let num = sumAB - meanA * sumB
                let c = num / (normA * sqrt(varB))
                corrs[sIdx] = c
                if c > bestCorr {
                    bestCorr = c
                    bestIdx = sIdx
                }
            }

            guard bestIdx >= 0, bestCorr >= 0.82 else { continue }

            // ピーク一意性チェック（|s - bestS| >= 5 の第2ピークとの差が >= 0.06）
            var secondCorr = -1.0
            for sIdx in 0..<(sMax - sMin + 1) where abs(sIdx - bestIdx) >= 5 {
                if corrs[sIdx] > secondCorr {
                    secondCorr = corrs[sIdx]
                }
            }
            guard (bestCorr - secondCorr) >= 0.06 else { continue }

            var subOffset = 0.0
            if bestIdx > 0 && bestIdx + 1 < corrs.count {
                let c0 = corrs[bestIdx - 1]
                let c1 = corrs[bestIdx]
                let c2 = corrs[bestIdx + 1]
                if c0 > -0.5 && c2 > -0.5 {
                    let denom = 2.0 * (c0 - 2.0 * c1 + c2)
                    if abs(denom) > 1e-6 {
                        subOffset = max(-0.5, min(0.5, (c0 - c2) / denom))
                    }
                }
            }
            let subS = Double(sMin + bestIdx) + subOffset
            let fullP = subS * scaleFullX
            guard abs(fullP - medianParallaxFull) <= maxAllowedDev else { continue }

            let fullX = (Double(x0) + Double(pw) * 0.5) * scaleFullX
            let fullY = (Double(y0) + Double(ph) * 0.5) * scaleFullY
            outSamples.append(DisparitySample(x: fullX, y: fullY, parallax: fullP, saliency: 0.25, foregroundWeight: 1.0))
        }

        return outSamples
    }

    // MARK: - Outlier Filtering & Window Decision

    /// 視差サンプルからパーセンタイル基準フェンスと端の孤立スパイクを除去したロバスト集合を返す。
    static func filterRobustDisparityOutliers(_ samples: [DisparitySample], imageWidth w: Double) -> [DisparitySample] {
        guard samples.count >= 8, w > 1 else { return samples }
        let sortedP = samples.map { $0.parallax }.sorted()
        func q(_ r: Double) -> Double {
            sortedP[min(sortedP.count - 1, max(0, Int(Double(sortedP.count - 1) * r)))]
        }
        let q05 = q(0.05), q10 = q(0.10), med = q(0.50), q90 = q(0.90), q95 = q(0.95)
        let spreadLow = max(0.010 * w, med - q10, 0.70 * (med - q05))
        let spreadHigh = max(0.010 * w, q90 - med, 0.70 * (q95 - med))
        let lowFence = med - min(0.055 * w, max(0.025 * w, 2.2 * spreadLow))
        let highFence = med + min(0.055 * w, max(0.025 * w, 2.2 * spreadHigh))

        let fenceFiltered = samples.filter { $0.parallax >= lowFence && $0.parallax <= highFence }
        let base = (fenceFiltered.count >= 6) ? fenceFiltered : samples
        guard base.count >= 16 else { return base }

        let baseP = base.map { $0.parallax }.sorted()
        var minKeepP = baseP.first!
        for i in 0..<2 where (i + 1) < baseP.count {
            if (baseP[i + 1] - baseP[i]) > 0.012 * w {
                minKeepP = baseP[i + 1]
            }
        }
        var maxKeepP = baseP.last!
        let lastIdx = baseP.count - 1
        for k in 0..<2 where (lastIdx - k - 1) >= 0 {
            let hiIdx = lastIdx - k
            if (baseP[hiIdx] - baseP[hiIdx - 1]) > 0.015 * w {
                maxKeepP = baseP[hiIdx - 1]
            }
        }
        let spikeFiltered = base.filter { $0.parallax >= minKeepP && $0.parallax <= maxKeepP }
        return spikeFiltered.count >= 6 ? spikeFiltered : base
    }

    /// ウィンドウ最適シフトを解き、ステレオカード向けロバストDC基準クランプ後に
    /// シフト後フレーム座標での 2-pass 再評価と快適上限内の端バイオレーション仕上げ補正を実施する。
    static func resolveWindowDecision(
        samples: [DisparitySample],
        width w: Double,
        height h: Double,
        preserveArch: Bool,
        isCardSource: Bool = false,
        options: WindowOptimizationOptions
    ) -> StereoWindowDecision {
        guard !samples.isEmpty, w > 1 else {
            return StereoWindowDecision(optimalShiftX: 0, minShiftedParallax: 0, farShiftedParallax: 0, hasWindowViolationRisk: false, requiresFloatingWindow: false)
        }

        let cleanSamples = filterRobustDisparityOutliers(samples, imageWidth: w)
        let sortedAll = cleanSamples.map { $0.parallax }.sorted()
        let medP = sortedAll[sortedAll.count / 2]

        let minAllowedTx: Double
        let maxAllowedTx: Double
        if preserveArch || isCardSource {
            if cleanSamples.count >= 12 {
                let q10 = sortedAll[min(sortedAll.count - 1, max(0, Int(Double(sortedAll.count - 1) * 0.10)))]
                let q90 = sortedAll[min(sortedAll.count - 1, max(0, Int(Double(sortedAll.count - 1) * 0.90)))]
                let absMax = (cleanSamples.count >= 20 && (q90 - q10) <= w * 0.08) ? (w * 0.28) : (w * 0.20)
                let relLo = -medP - w * 0.12
                let relHi = -medP + w * 0.12
                let lo = max(-absMax, relLo)
                let hi = min(absMax, relHi)
                if lo <= hi {
                    minAllowedTx = lo
                    maxAllowedTx = hi
                } else {
                    let clampedEdge = max(-absMax, min(absMax, -medP))
                    minAllowedTx = clampedEdge
                    maxAllowedTx = clampedEdge
                }
            } else {
                let absMax = w * 0.12
                minAllowedTx = -absMax
                maxAllowedTx = absMax
            }
        } else {
            let absMax = w * 0.25
            minAllowedTx = -absMax
            maxAllowedTx = absMax
        }

        func clampSafe(_ tx: Double) -> Double {
            min(maxAllowedTx, max(minAllowedTx, tx))
        }

        func mapVisibleSamples(txVal: Double) -> (mapped: [DisparitySample], effW: Double) {
            let effMinX = 0.5 * abs(txVal)
            let effMaxX = w - 0.5 * abs(txVal)
            let effW = max(16.0, effMaxX - effMinX)
            var out: [DisparitySample] = []
            out.reserveCapacity(cleanSamples.count)
            for s in cleanSamples {
                let xLNew = (s.x - 0.5 * txVal) - effMinX
                let xRNew = (s.x + s.parallax + 0.5 * txVal) - effMinX
                if max(xLNew, xRNew) >= 0.0 && min(xLNew, xRNew) <= effW {
                    let sx = min(effW, max(0.0, 0.5 * (xLNew + xRNew)))
                    out.append(DisparitySample(x: sx, y: s.y, parallax: s.parallax + txVal, saliency: s.saliency, foregroundWeight: s.foregroundWeight))
                }
            }
            return (out, effW)
        }

        func evalShiftedSet(txVal: Double) -> (set: [DisparitySample], evalW: Double) {
            let (vis, effW) = mapVisibleSamples(txVal: txVal)
            if !vis.isEmpty {
                return (vis, effW)
            }
            return (cleanSamples.map { DisparitySample(x: $0.x, y: $0.y, parallax: $0.parallax + txVal, saliency: $0.saliency, foregroundWeight: $0.foregroundWeight) }, w)
        }

        // Pass 1
        let solved1 = IntelligentStereoWindow.solveOptimalHorizontalShift(samples: cleanSamples, imageWidth: w, imageHeight: h, options: options)
        var tx = clampSafe(solved1.optimalShiftX)

        // Pass 2: シフト後の実有効フレーム座標へ写像して再最適化
        let (vis1, effW1) = mapVisibleSamples(txVal: tx)
        if vis1.count >= 6 {
            let solved2 = IntelligentStereoWindow.solveOptimalHorizontalShift(samples: vis1, imageWidth: effW1, imageHeight: h, options: options)
            tx = clampSafe(tx + solved2.optimalShiftX)
        }

        // 仕上げ: 遠景が快適上限 (maxComfortRatio) を超えない範囲で、シフト後端のバイオレーションをゼロ化
        let (evalSet1, evalW1) = evalShiftedSet(txVal: tx)
        let leftEdge = evalW1 * options.edgeBandRatio
        let rightEdge = evalW1 * (1.0 - options.edgeBandRatio)
        let topEdge = h * options.edgeBandRatio
        let bottomEdge = h * (1.0 - options.edgeBandRatio)
        let edgeP = evalSet1
            .filter { $0.x <= leftEdge || $0.x >= rightEdge || $0.y <= topEdge || $0.y >= bottomEdge }
            .map { $0.parallax }
            .sorted()

        let sortedVisP1 = evalSet1.map { $0.parallax }.sorted()
        if !sortedVisP1.isEmpty && !edgeP.isEmpty {
            let farIdx = min(sortedVisP1.count - 1, max(0, Int(Double(sortedVisP1.count - 1) * 0.98)))
            let farShifted = sortedVisP1[farIdx]
            let worstEdgeP = (edgeP.count >= 4 && (edgeP[1] - edgeP[0]) > 0.025 * evalW1) ? edgeP[1] : edgeP[0]
            if worstEdgeP < -0.5 {
                let needed = -worstEdgeP + 0.5
                let farHeadroom = max(0.0, options.maxComfortRatio * evalW1 - farShifted)
                let extra = min(needed, farHeadroom)
                if extra > 0.0 {
                    tx = clampSafe(tx + extra)
                }
            }
        }

        // 遠景ハード上限引き戻しガード（深い立体視画像や外れ値残存による過剰二重像の抑止）
        let (evalSet2, evalW2) = evalShiftedSet(txVal: tx)
        let sortedVisP2 = evalSet2.map { $0.parallax }.sorted()
        if !sortedVisP2.isEmpty {
            let farIdx2 = min(sortedVisP2.count - 1, max(0, Int(Double(sortedVisP2.count - 1) * 0.98)))
            let farShifted2 = sortedVisP2[farIdx2]
            let hardMaxFar = ((preserveArch || isCardSource) ? 0.045 : 0.050) * evalW2
            if farShifted2 > hardMaxFar {
                tx = clampSafe(tx - (farShifted2 - hardMaxFar))
            }
        }

        // 最終座標での評価値算出
        let (finalSet, finalEvalW) = evalShiftedSet(txVal: tx)
        let finalSorted = finalSet.map { $0.parallax }.sorted()
        let finalMin = finalSorted.first ?? 0.0
        let finalFarIdx = min(finalSorted.count - 1, max(0, Int(Double(finalSorted.count - 1) * 0.98)))
        let finalFar = finalSorted.isEmpty ? 0.0 : finalSorted[finalFarIdx]

        let fLeftEdge = finalEvalW * options.edgeBandRatio
        let fRightEdge = finalEvalW * (1.0 - options.edgeBandRatio)
        let fTopEdge = h * options.edgeBandRatio
        let fBotEdge = h * (1.0 - options.edgeBandRatio)
        let violation = finalSet.contains {
            ($0.x <= fLeftEdge || $0.x >= fRightEdge || $0.y <= fTopEdge || $0.y >= fBotEdge) && ($0.parallax < -0.5)
        }
        let exceedsComfort = finalFar > options.maxComfortRatio * finalEvalW + 0.5

        return StereoWindowDecision(
            optimalShiftX: tx,
            minShiftedParallax: finalMin,
            farShiftedParallax: finalFar,
            hasWindowViolationRisk: violation,
            requiresFloatingWindow: violation || exceedsComfort
        )
    }

    // MARK: - 2D→3D Depth Window Setup & Disparity Sample Grids

    /// 2D→3D 深度マップから視差サンプルを抽出し、ステレオウィンドウ違反を防ぐ最適 focusRatio を算出する
    static func computeDepthWindowSetup(
        disparityMap: [Float],
        depthW: Int,
        depthH: Int,
        imageWidth w: Int,
        imageHeight h: Int,
        targetDisparityPercent: Double,
        depthGamma: Double,
        saliencyMap: NormalizedFloatMap?,
        useSaliency: Bool,
        preserveArch: Bool
    ) -> (focusRatio: Double, samples: [DisparitySample], hasWindowViolationRisk: Bool, requiresFloatingWindow: Bool, dispRangePct: Double, nearPct: Double, farPct: Double) {
        guard w > 0, h > 0, depthW > 0, depthH > 0, disparityMap.count >= depthW * depthH else {
            return (0.75, [], false, false, targetDisparityPercent, -targetDisparityPercent * 0.75, targetDisparityPercent * 0.25)
        }

        let maxBaselinePx = Double(w) * max(0.2, min(8.0, targetDisparityPercent)) / 100.0
        let baseFocus = 0.5
        let cols = 32
        let rows = 24
        var gridPoints: [(x: Double, y: Double, d: Double, sal: Double)] = []
        gridPoints.reserveCapacity(cols * rows)

        for gy in 0..<rows {
            let v = 0.01 + 0.98 * Double(gy) / Double(rows - 1)
            let py = v * Double(h)
            for gx in 0..<cols {
                let u = 0.01 + 0.98 * Double(gx) / Double(cols - 1)
                let px = u * Double(w)
                let d = Double(ViewStereoDepthSynthesizer.sampleNormalizedDisparity(
                    disparityMap: disparityMap,
                    depthW: depthW,
                    depthH: depthH,
                    u: Float(u),
                    v: Float(v),
                    depthGamma: depthGamma
                ))
                let rawSal = saliencyMap?.sample(atPixelX: px, pixelY: py, imageWidth: Double(w), imageHeight: Double(h)) ?? 0.5
                let sal = useSaliency ? max(0.05, rawSal) : 0.5
                gridPoints.append((px, py, d, sal))
            }
        }

        let baseSamples = gridPoints.map { pt in
            DisparitySample(
                x: pt.x,
                y: pt.y,
                parallax: -(pt.d - baseFocus) * maxBaselinePx,
                saliency: pt.sal,
                foregroundWeight: 0.7
            )
        }

        let winOpts = makeWindowOptimizationOptions(preserveArch: preserveArch)
        let solved = resolveWindowDecision(
            samples: baseSamples,
            width: Double(w),
            height: Double(h),
            preserveArch: preserveArch,
            options: winOpts
        )

        var optFocus = min(1.0, max(0.0, baseFocus + solved.optimalShiftX / max(1.0, maxBaselinePx)))

        // 端帯域（edgeBandRatio）でウィンドウ飛び出しが残る場合は安全側（最大1.0=飛び出しゼロ）へ補正
        let edgeRatio = winOpts.edgeBandRatio
        let leftEdge = Double(w) * edgeRatio
        let rightEdge = Double(w) * (1.0 - edgeRatio)
        let topEdge = Double(h) * edgeRatio
        let bottomEdge = Double(h) * (1.0 - edgeRatio)
        let safeTol = 0.5 / max(1.0, maxBaselinePx)
        for pt in gridPoints where (pt.x <= leftEdge || pt.x >= rightEdge || pt.y <= topEdge || pt.y >= bottomEdge) {
            if pt.d - optFocus > safeTol {
                optFocus = min(1.0, max(optFocus, pt.d))
            }
        }

        let finalSamples = gridPoints.map { pt in
            DisparitySample(
                x: pt.x,
                y: pt.y,
                parallax: -(pt.d - optFocus) * maxBaselinePx,
                saliency: pt.sal,
                foregroundWeight: 0.7
            )
        }

        let erg = evaluateWindowErgonomics(
            samples: finalSamples,
            shiftX: 0.0,
            imageWidth: Double(w),
            imageHeight: Double(h),
            cropWidth: w
        )
        return (optFocus, finalSamples, erg.hasWindowViolationRisk, erg.requiresFloatingWindow, erg.dispRangePct, erg.nearPct, erg.farPct)
    }

    /// 動画等の 2D→3D 推論結果から軽量な 16×12 視差サンプル群を生成する（リアルタイムスライダー追従用・一元化）
    static func makeDepthDisparitySamples(
        disparityMap: [Float],
        depthW: Int,
        depthH: Int,
        imageWidth w: Int,
        imageHeight h: Int,
        targetDisparityPercent: Double,
        depthGamma: Double,
        focusRatio: Double
    ) -> [DisparitySample] {
        guard w > 0, h > 0, depthW > 0, depthH > 0, disparityMap.count >= depthW * depthH else {
            return []
        }
        let maxBaselinePx = Double(w) * max(0.2, min(8.0, targetDisparityPercent)) / 100.0
        let cols = 16
        let rows = 12
        var samples: [DisparitySample] = []
        samples.reserveCapacity(cols * rows)
        for gy in 0..<rows {
            let v = 0.02 + 0.96 * Double(gy) / Double(rows - 1)
            let py = v * Double(h)
            for gx in 0..<cols {
                let u = 0.02 + 0.96 * Double(gx) / Double(cols - 1)
                let px = u * Double(w)
                let d = Double(ViewStereoDepthSynthesizer.sampleNormalizedDisparity(
                    disparityMap: disparityMap,
                    depthW: depthW,
                    depthH: depthH,
                    u: Float(u),
                    v: Float(v),
                    depthGamma: depthGamma
                ))
                samples.append(DisparitySample(
                    x: px,
                    y: py,
                    parallax: -(d - focusRatio) * maxBaselinePx,
                    saliency: 0.5,
                    foregroundWeight: 0.7
                ))
            }
        }
        return samples
    }

    // MARK: - Window Ergonomics Evaluation

    static func evaluateWindowErgonomics(
        samples: [DisparitySample],
        shiftX tx: Double,
        imageWidth: Double,
        imageHeight: Double,
        cropWidth: Int
    ) -> WindowErgonomicsResult {
        guard !samples.isEmpty, imageWidth > 1, imageHeight > 1, cropWidth > 0 else {
            return WindowErgonomicsResult(
                hasWindowViolationRisk: false,
                requiresFloatingWindow: false,
                dispRangePct: 0.0,
                nearPct: 0.0,
                farPct: 0.0
            )
        }
        let sortedP = samples.map { $0.parallax }.sorted()
        let pMin = sortedP.first!
        let farIdx = min(sortedP.count - 1, max(0, Int(Double(sortedP.count - 1) * 0.98)))
        let pFar = sortedP[farIdx]

        let minShifted = pMin + tx
        let farShifted = pFar + tx
        let leftEdge = imageWidth * 0.08
        let rightEdge = imageWidth * 0.92
        let topEdge = imageHeight * 0.08
        let bottomEdge = imageHeight * 0.92
        let pMaxLimit = 0.04 * imageWidth

        let edgeViolation = samples.contains { s in
            let onEdge = (s.x <= leftEdge || s.x >= rightEdge || s.y <= topEdge || s.y >= bottomEdge)
            return onEdge && (s.parallax + tx < -0.5)
        }
        let exceedsComfort = farShifted > pMaxLimit + 0.5
        let cw = Double(cropWidth)
        let nearPct = minShifted / cw * 100.0
        let farPct = farShifted / cw * 100.0
        let dispRangePct = max(0.0, (farShifted - minShifted) / cw * 100.0)
        return WindowErgonomicsResult(
            hasWindowViolationRisk: edgeViolation,
            requiresFloatingWindow: edgeViolation || exceedsComfort,
            dispRangePct: dispRangePct,
            nearPct: nearPct,
            farPct: farPct
        )
    }

    // MARK: - Fast Zero-Latency Drag Preview Generation

    /// スライダードラッグ中のゼロレイテンシ追従プレビュー画像およびエルゴノミクス診断を生成する（Metal 呼び出しなし）
    static func renderFastDragPreview(
        rectLeftRGB rL: [UInt8],
        rectRightRGB rR: [UInt8],
        rectAlphaL: [UInt8]?,
        rectAlphaR: [UInt8]?,
        rectWidth rw: Int,
        rectHeight rh: Int,
        baseWidth: Int,
        fullImageWidth: Int,
        fullImageHeight: Int,
        shiftX tx: Double,
        displayMode mode: StereoDisplayMode,
        frameStyle style: StereoFrameStyle,
        isSwapped swapped: Bool,
        isNegativeInverted negInverted: Bool,
        cardConfig cardCfg: StereoCardMountConfig,
        mountContext mountCtx: StereoCardSegmenter.OriginalCardMountContext?,
        mountHint: StereoCardMountRenderer.MountAppearanceHint?,
        restorationOptions restOpts: VintageRestorationOptions,
        disparitySamples: [DisparitySample]
    ) -> FastDragPreviewResult? {
        guard rw > 0, rh > 0, baseWidth > 0, fullImageWidth > 0 else { return nil }
        let sx = Double(rw) / Double(baseWidth)
        let dxL = Int((-0.5 * tx * sx).rounded())
        let dxR = Int((+0.5 * tx * sx).rounded())
        let startX = max(0, max(dxL, dxR))
        let endX = min(rw, min(rw + dxL, rw + dxR))
        let cropW = endX - startX
        guard cropW >= 16 else { return nil }

        let srcXL = startX - dxL
        let srcXR = startX - dxR

        var sl = StereoImageComposer.cropHorizontalSlice(rL, srcW: rw, height: rh, srcX: srcXL, cropW: cropW)
        var sr = StereoImageComposer.cropHorizontalSlice(rR, srcW: rw, height: rh, srcX: srcXR, cropW: cropW)
        if negInverted {
            StereoImageComposer.invertNegativeRGB(&sl)
            StereoImageComposer.invertNegativeRGB(&sr)
        }
        var dragMask: [UInt8]? = nil
        if let aL = rectAlphaL, let aR = rectAlphaR,
           aL.count >= rw * rh, aR.count >= rw * rh {
            let slicedAL = StereoImageComposer.cropHorizontalSlice1Ch(aL, srcW: rw, height: rh, srcX: srcXL, cropW: cropW)
            let slicedAR = StereoImageComposer.cropHorizontalSlice1Ch(aR, srcW: rw, height: rh, srcX: srcXR, cropW: cropW)
            dragMask = StereoAlignmentEngine.buildIntersectionMask(alphaL: slicedAL, alphaR: slicedAR, width: cropW, height: rh).mask
        }
        if !restOpts.isIdentity {
            let restored = VintageToneRestorer.restorePair(leftRGB: sl, rightRGB: sr, width: cropW, height: rh, options: restOpts)
            sl = restored.left
            sr = restored.right
        }
        if style != .off && mode != .stereoviewCard {
            StereoImageComposer.applyFrameStyleIfNeeded(left: &sl, right: &sr, width: cropW, height: rh, style: style)
        }
        let img = StereoImageComposer.renderPreviewNSImage(
            left: sl,
            right: sr,
            width: cropW,
            height: rh,
            mode: mode,
            isSwapped: swapped,
            transparentCorners: (style != .off),
            cardConfig: cardCfg,
            mountContext: mountCtx,
            mountHint: mountHint,
            cardAlphaMask: dragMask
        )
        let estFullCropW = max(16, Int(Double(cropW) / sx))
        let erg = evaluateWindowErgonomics(
            samples: disparitySamples,
            shiftX: tx,
            imageWidth: Double(fullImageWidth),
            imageHeight: Double(fullImageHeight),
            cropWidth: estFullCropW
        )
        return FastDragPreviewResult(
            image: img,
            ergonomics: erg,
            estimatedFullCropWidth: estFullCropW
        )
    }
}
