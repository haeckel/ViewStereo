import CoreGraphics
import Foundation
import simd
import StereoCore
import StereoStudioCore

/// 7-DoF ステレオ整準・Metal 並列ワープ・交差マスク生成・ステレオ品質／偽視／片側破損診断を担う
/// ステートレスな計算エンジン（Phase A-6b）。
enum StereoAlignmentEngine {

    // MARK: - Output & Error Types

    struct Output: Sendable {
        let warpedL: [UInt8]
        let warpedR: [UInt8]
        let warpedCardMask: [UInt8]?
        let cw: Int
        let ch: Int
        let prevWarpedL: [UInt8]
        let prevWarpedR: [UInt8]
        let prevWarpedCardMask: [UInt8]?
        let prevCW: Int
        let prevCH: Int
        let rectPrevL: [UInt8]
        let rectPrevR: [UInt8]
        let rectPrevAlphaL: [UInt8]?
        let rectPrevAlphaR: [UInt8]?
        let rectPrevW: Int
        let rectPrevH: Int
        let matches: [StereoMatchPoint]
        let rectRes: RectificationResult
        let commonPoly: [SIMD2<Double>]
        let samples: [DisparitySample]
        let denseEdgeSamples: [DisparitySample]
        let saliencyMap: NormalizedFloatMap?
        let windowDecision: StereoWindowDecision
        let elapsedMs: Double
        let dispRangePct: Double
        let nearPct: Double
        let farPct: Double
        let isPseudoscopicSuspected: Bool
        let isStereoMismatchSuspected: Bool
        let stereoQualityWarning: String?
        let stereoReportText: String
        let salvageAdvisory: StereoSalvageAdvisory
        let maskDiscrepancyWarning: String?
        let preColorWarpedL: [UInt8]
        let preColorWarpedR: [UInt8]
        let preColorPrevL: [UInt8]
        let preColorPrevR: [UInt8]
        let preBaselineWarpedL: [UInt8]
        let preBaselineWarpedR: [UInt8]
        let preBaselinePrevL: [UInt8]
        let preBaselinePrevR: [UInt8]
        let appliedBaselineScale: Double
        let raftFlowForColor: StudioRAFTFlowResult?
        let raftDisparityAnalysis: StudioRAFTDisparityAnalysis?
        let colorCorrectionModel: StereoColorCorrectionModel?
        let colorCorrectionRefShiftX: Double
        let colorMatchUsedFallback: Bool
    }

    enum PipelineError: Error {
        case notEnoughMatches(Int)
        case rectificationFailed
        case projectionFailed
        case noValidInteriorRect
        case metalWarpFailed
    }

    struct IntersectionMaskResult: Sendable {
        let mask: [UInt8]
        let areaL: Int
        let areaR: Int
        let areaInter: Int
        let lrAreaRatio: Double
        let interAreaRatio: Double
        let usedFallback: Bool
        let warningMessage: String?
    }

    // MARK: - Thread-Safe Non-Contending Concurrency Helpers

    /// Vision / Espresso 推論の並列競合を防ぐ直列実行キュー
    private static let visionSerialQueue = DispatchQueue(
        label: "com.viewstereo.vision.serial",
        qos: .userInitiated
    )

    /// 互いに排他的な添字（0..<count）へロックレス書き込みするための非競合スロット
    private final class WarpResultSlots: @unchecked Sendable {
        private let storage: UnsafeMutableBufferPointer<[UInt8]?>

        init(count: Int) {
            storage = .allocate(capacity: count)
            storage.initialize(repeating: nil)
        }

        deinit {
            storage.deinitialize()
            storage.deallocate()
        }

        func set(_ index: Int, value: [UInt8]?) {
            storage[index] = value
        }

        subscript(_ index: Int) -> [UInt8]? {
            storage[index]
        }
    }

    /// DispatchGroup の単一書き込み側→wait 後の読み出し側受け渡し用ボックス
    private final class GroupResultBox<T>: @unchecked Sendable {
        var value: T
        init(_ initial: T) { self.value = initial }
    }

    // MARK: - Parallel Metal Warp Execution

    /// 左右 RGB および任意の実輪郭アルファマスクを排他スロット経由で並列 Lanczos-3 ワープする
    static func runParallelWarps(
        renderer: MetalWarpRenderer,
        warpSrcL: [UInt8],
        warpSrcR: [UInt8],
        width w: Int,
        height h: Int,
        shiftL: simd_double3x3,
        shiftR: simd_double3x3,
        cropOrigin: SIMD2<Double>,
        dstWidth rawCW: Int,
        dstHeight rawCH: Int,
        alphaL: [UInt8]? = nil,
        alphaR: [UInt8]? = nil
    ) -> (warpedL: [UInt8], warpedR: [UInt8], alphaL: [UInt8]?, alphaR: [UInt8]?)? {
        let hasAlphaPair = (alphaL != nil && alphaR != nil)
        let slots = WarpResultSlots(count: 4)
        DispatchQueue.concurrentPerform(iterations: hasAlphaPair ? 4 : 2) { taskIdx in
            switch taskIdx {
            case 0:
                slots.set(0, value: try? renderer.warpRGB8(
                    rgbData: warpSrcL,
                    srcWidth: w,
                    srcHeight: h,
                    forwardHomography: shiftL,
                    cropOrigin: cropOrigin,
                    dstWidth: rawCW,
                    dstHeight: rawCH
                ))
            case 1:
                slots.set(1, value: try? renderer.warpRGB8(
                    rgbData: warpSrcR,
                    srcWidth: w,
                    srcHeight: h,
                    forwardHomography: shiftR,
                    cropOrigin: cropOrigin,
                    dstWidth: rawCW,
                    dstHeight: rawCH
                ))
            case 2:
                if let aL = alphaL {
                    slots.set(2, value: try? renderer.warpMask8(
                        maskData: aL,
                        srcWidth: w,
                        srcHeight: h,
                        forwardHomography: shiftL,
                        cropOrigin: cropOrigin,
                        dstWidth: rawCW,
                        dstHeight: rawCH
                    ))
                }
            default:
                if let aR = alphaR {
                    slots.set(3, value: try? renderer.warpMask8(
                        maskData: aR,
                        srcWidth: w,
                        srcHeight: h,
                        forwardHomography: shiftR,
                        cropOrigin: cropOrigin,
                        dstWidth: rawCW,
                        dstHeight: rawCH
                    ))
                }
            }
        }
        guard let warpedL = slots[0], let warpedR = slots[1] else {
            return nil
        }
        return (warpedL, warpedR, slots[2], slots[3])
    }

    // MARK: - Intersection Mask

    /// 同時ワープ後の左右実輪郭マスクを交差（AND = min）し、片側の大きな欠けによる道連れ防止のため面積比乖離チェックを行う
    static func buildIntersectionMask(
        alphaL: [UInt8],
        alphaR: [UInt8],
        width w: Int,
        height h: Int
    ) -> IntersectionMaskResult {
        let count = w * h
        guard w > 0, h > 0, alphaL.count >= count, alphaR.count >= count else {
            let empty = [UInt8](repeating: 255, count: max(0, count))
            return IntersectionMaskResult(
                mask: empty,
                areaL: count,
                areaR: count,
                areaInter: count,
                lrAreaRatio: 1.0,
                interAreaRatio: 1.0,
                usedFallback: false,
                warningMessage: nil
            )
        }

        var inter = [UInt8](repeating: 0, count: count)
        var areaL = 0
        var areaR = 0
        var areaInter = 0
        alphaL.withUnsafeBufferPointer { lPtr in
            alphaR.withUnsafeBufferPointer { rPtr in
                inter.withUnsafeMutableBufferPointer { oPtr in
                    guard let lp = lPtr.baseAddress, let rp = rPtr.baseAddress, let op = oPtr.baseAddress else { return }
                    for i in 0..<count {
                        let aL = lp[i]
                        let aR = rp[i]
                        let aI = aL < aR ? aL : aR
                        op[i] = aI
                        if aL >= 128 { areaL += 1 }
                        if aR >= 128 { areaR += 1 }
                        if aI >= 128 { areaInter += 1 }
                    }
                }
            }
        }

        let maxArea = max(1, max(areaL, areaR))
        let minArea = min(areaL, areaR)
        let lrAreaRatio = Double(minArea) / Double(maxArea)
        let interAreaRatio = Double(areaInter) / Double(maxArea)

        var warningMsg: String? = nil
        var usedFallback = false
        var finalMask = inter

        if lrAreaRatio < 0.85 || interAreaRatio < 0.80 {
            let smallSide = areaL <= areaR ? "L" : "R"
            var msg = String(
                format: "L/R mask area discrepancy (smaller=%@): L=%d R=%d Inter=%d (LR=%.1f%%, Inter=%.1f%%)",
                smallSide, areaL, areaR, areaInter, lrAreaRatio * 100.0, interAreaRatio * 100.0
            )
            if lrAreaRatio < 0.50 || interAreaRatio < 0.45 {
                usedFallback = true
                finalMask = (areaL >= areaR) ? Array(alphaL.prefix(count)) : Array(alphaR.prefix(count))
                msg += " -> Fallback to larger side mask to prevent collateral cropping."
            }
            warningMsg = msg
            NSLog("[ViewStereo][MaskCheck] WARNING: %@", msg)
        } else {
            NSLog("[ViewStereo][MaskCheck] OK: L=%d R=%d Inter=%d (LR=%.1f%%, Inter=%.1f%%)",
                  areaL, areaR, areaInter, lrAreaRatio * 100.0, interAreaRatio * 100.0)
        }

        return IntersectionMaskResult(
            mask: finalMask,
            areaL: areaL,
            areaR: areaR,
            areaInter: areaInter,
            lrAreaRatio: lrAreaRatio,
            interAreaRatio: interAreaRatio,
            usedFallback: usedFallback,
            warningMessage: warningMsg
        )
    }

    // MARK: - 7-DoF Alignment Pipeline

    static func executeAlignmentPipeline(
        lRGB: [UInt8],
        rRGB: [UInt8],
        width w: Int,
        height h: Int,
        useMask: Bool,
        useSaliency: Bool,
        keepAR: Bool,
        colorMode: StereoAutoColorMode,
        colorEngine: StereoAutoColorEngine = .raftSpatial,
        colorStrength: Double = 1.0,
        baselineScale: Double = 1.0,
        releaseRAFTAfterInference: Bool = false,
        removeNoise: Bool,
        preserveArch: Bool,
        isCardSource: Bool = false,
        mountContext: StereoCardSegmenter.OriginalCardMountContext? = nil,
        renderer: MetalWarpRenderer?,
        explicitShiftX: Double? = nil
    ) -> Result<Output, PipelineError> {
        let startTime = CFAbsoluteTimeGetCurrent()

        // 1 & 2. SIFT 特徴点抽出・マッチングと Vision 推論（動体マスク L/R・Saliency）を同時並列実行
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)

        let matchesBox = GroupResultBox<[StereoMatchPoint]>([])
        let maskLBox = GroupResultBox<NormalizedFloatMap?>(nil)
        let maskRBox = GroupResultBox<NormalizedFloatMap?>(nil)
        let saliencyBox = GroupResultBox<NormalizedFloatMap?>(nil)

        group.enter()
        queue.async {
            matchesBox.value = SiftFeatureMatcher.detectAndMatch(leftRGB: lRGB, rightRGB: rRGB, width: w, height: h)
            group.leave()
        }

        // Vision は内部で低解像度リサイズするため、長辺最大 1024px で生成してメモリ転送を 1/15 に削減
        let (vL, vw, vh) = StereoImageComposer.downsampleForPreview(
            lRGB,
            width: w,
            height: h,
            maxDim: ViewStereoViewModel.realtimeDragMaxDimension
        )
        let (vR, _, _) = StereoImageComposer.downsampleForPreview(
            rRGB,
            width: w,
            height: h,
            maxDim: ViewStereoViewModel.realtimeDragMaxDimension
        )

        if let cgL = StereoImageIO.makeCGImage(from: vL, width: vw, height: vh),
           let cgR = StereoImageIO.makeCGImage(from: vR, width: vw, height: vh) {
            group.enter()
            visionSerialQueue.async {
                if useMask {
                    maskLBox.value = try? VisionAnalyzer.extractPersonMask(from: cgL)
                    maskRBox.value = try? VisionAnalyzer.extractPersonMask(from: cgR)
                }
                saliencyBox.value = try? VisionAnalyzer.extractAttentionSaliency(from: cgL)
                group.leave()
            }
        }

        group.wait()

        var matches = matchesBox.value
        let maskL = maskLBox.value
        let maskR = maskRBox.value
        let saliencyMap = saliencyBox.value

        guard matches.count >= 4 else {
            return .failure(.notEnoughMatches(matches.count))
        }

        // アーチ角丸保持時は最外周 2.5% および黒マスク境界（半径 10px 以内に純黒マスク画素がある位置）の特徴点を除外
        if preserveArch {
            let ex0 = Double(w) * 0.025, ex1 = Double(w) * 0.975
            let ey0 = Double(h) * 0.025, ey1 = Double(h) * 0.975
            func isNearBlackMask(_ rgb: [UInt8], px: Double, py: Double) -> Bool {
                let cx = Int(px.rounded())
                let cy = Int(py.rounded())
                for dy in stride(from: -10, through: 10, by: 5) {
                    let y = min(h - 1, max(0, cy + dy))
                    for dx in stride(from: -10, through: 10, by: 5) {
                        let x = min(w - 1, max(0, cx + dx))
                        let idx = (y * w + x) * 3
                        if rgb[idx] == 0 && rgb[idx + 1] == 0 && rgb[idx + 2] == 0 {
                            return true
                        }
                    }
                }
                return false
            }
            let interior = matches.filter { m in
                m.x1 > ex0 && m.x1 < ex1 && m.y1 > ey0 && m.y1 < ey1
                && m.x2 > ex0 && m.x2 < ex1 && m.y2 > ey0 && m.y2 < ey1
                && !isNearBlackMask(lRGB, px: m.x1, py: m.y1)
                && !isNearBlackMask(rRGB, px: m.x2, py: m.y2)
            }
            if interior.count >= 10 {
                matches = interior
            }
        }

        // 事前 2D 並進コンセンサスフィルタ（天体写真など類似点が多い画像での SIFT 誤マッチ暴走を防止）
        let dyTol = max(20.0, Double(h) * 0.05)
        let dxTol = max(48.0, Double(w) * (preserveArch ? 0.14 : 0.25))
        if matches.count >= 8 {
            let binSize = max(8.0, Double(h) * 0.015)
            var dyBins: [Int: [StereoMatchPoint]] = [:]
            for m in matches {
                let dy = m.y2 - m.y1
                let b = Int((dy / binSize).rounded())
                dyBins[b, default: []].append(m)
            }
            if let bestBin = dyBins.max(by: { $0.value.count < $1.value.count }) {
                let bestKey = bestBin.key
                let nearDy = matches.filter { abs(Int((($0.y2 - $0.y1) / binSize).rounded()) - bestKey) <= 2 }
                if nearDy.count >= 6 {
                    let sortedDy = nearDy.map { $0.y2 - $0.y1 }.sorted()
                    let medDy = sortedDy[sortedDy.count / 2]
                    let sortedDx = nearDy.map { $0.x2 - $0.x1 }.sorted()
                    let medDx = sortedDx[sortedDx.count / 2]
                    let consensus = nearDy.filter {
                        abs(($0.y2 - $0.y1) - medDy) <= dyTol && abs(($0.x2 - $0.x1) - medDx) <= dxTol
                    }
                    if consensus.count >= 6 {
                        matches = consensus
                    }
                }
            }
        }

        if let maskL, let maskR {
            for i in 0..<matches.count {
                let mL = maskL.sample(atPixelX: matches[i].x1, pixelY: matches[i].y1, imageWidth: Double(w), imageHeight: Double(h))
                let mR = maskR.sample(atPixelX: matches[i].x2, pixelY: matches[i].y2, imageWidth: Double(w), imageHeight: Double(h))
                if max(mL, mR) > 0.5 {
                    matches[i].weight = 0.05
                }
            }
        }

        // 3. 7自由度対称ホモグラフィ最適化 (LAPACK dposv_ + IRLS) + 破綻防止サニティチェック
        func isSaneRectification(_ res: RectificationResult) -> Bool {
            let maxRMSE = max(18.0, Double(h) * 0.025)
            guard res.verticalRMSEPixels.isFinite, res.verticalRMSEPixels <= maxRMSE else {
                return false
            }
            if isCardSource {
                // 歴史的ステレオカードは同一平面マウントのため過学習による台形歪みや拡大縮小を厳格抑制する
                return abs(res.params.rollL) <= 0.055
                    && abs(res.params.rollR) <= 0.055
                    && abs(res.params.logScale) <= 0.030
                    && abs(res.params.keystoneXL) <= 0.022
                    && abs(res.params.keystoneXR) <= 0.022
                    && abs(res.params.keystoneY) <= 0.022
            }
            return abs(res.params.rollL) <= 0.18
                && abs(res.params.rollR) <= 0.18
                && abs(res.params.logScale) <= 0.15
                && abs(res.params.keystoneXL) <= 0.15
                && abs(res.params.keystoneXR) <= 0.15
                && abs(res.params.keystoneY) <= 0.15
        }

        var rectRes: RectificationResult? = StereoRectifier.solve(
            matches: matches,
            width: w,
            height: h,
            tikhonovGamma: isCardSource ? 0.15 : 1e-2
        )
        if let r = rectRes, !isSaneRectification(r) {
            rectRes = StereoRectifier.solve(
                matches: matches,
                width: w,
                height: h,
                tikhonovGamma: isCardSource ? 4.0 : 2.0
            )
        }
        if isCardSource, let r = rectRes, !isSaneRectification(r) {
            rectRes = StereoRectifier.solve(matches: matches, width: w, height: h, tikhonovGamma: 25.0)
        }
        if rectRes == nil || !isSaneRectification(rectRes!) {
            rectRes = RectificationResult(
                params: RectificationParams(),
                homographyLeftPixel: matrix_identity_double3x3,
                homographyRightPixel: matrix_identity_double3x3,
                verticalRMSEPixels: 0.0,
                inlierCount: matches.count,
                weights: [Double](repeating: 1.0, count: matches.count),
                iterations: 0
            )
        }
        guard let rectRes else {
            return .failure(.rectificationFailed)
        }

        // IRLS インライヤー判定を matches に反映
        for i in 0..<matches.count {
            matches[i].isInlier = (i < rectRes.weights.count && rectRes.weights[i] > 0)
        }

        // 4. 平行化後の軽量バッファ (tx = 0) を先に生成し、SIFT 視差 + 密エッジ視差補強でインテリジェント・ウィンドウ最適化
        guard let renderer else {
            return .failure(.metalWarpFailed)
        }
        let resolvedMountCtx = mountContext ?? StereoCardSegmenter.shared.currentMountContext
        let hasAlphaPair = preserveArch && (resolvedMountCtx != nil &&
            resolvedMountCtx!.unmaskedWidth == w &&
            resolvedMountCtx!.unmaskedHeight == h &&
            resolvedMountCtx!.unmaskedAlphaL.count == w * h &&
            resolvedMountCtx!.unmaskedAlphaR.count == w * h)

        let rw = vw, rh = vh
        let rsx = Double(rw) / Double(max(1, w))
        let rsy = Double(rh) / Double(max(1, h))
        let rScale = simd_double3x3(columns: (SIMD3(rsx, 0, 0), SIMD3(0, rsy, 0), SIMD3(0, 0, 1)))
        let rInvScale = simd_double3x3(columns: (SIMD3(1.0 / rsx, 0, 0), SIMD3(0, 1.0 / rsy, 0), SIMD3(0, 0, 1)))
        let rHL = rScale * rectRes.homographyLeftPixel * rInvScale
        let rHR = rScale * rectRes.homographyRightPixel * rInvScale
        var rectPrevL = (try? renderer.warpRGB8(rgbData: vL, srcWidth: rw, srcHeight: rh, forwardHomography: rHL, cropOrigin: .zero, dstWidth: rw, dstHeight: rh)) ?? vL
        var rectPrevR = (try? renderer.warpRGB8(rgbData: vR, srcWidth: rw, srcHeight: rh, forwardHomography: rHR, cropOrigin: .zero, dstWidth: rw, dstHeight: rh)) ?? vR
        var rectPrevAlphaL: [UInt8]? = nil
        var rectPrevAlphaR: [UInt8]? = nil
        if hasAlphaPair, let mctx = resolvedMountCtx {
            let mL = StereoImageComposer.downsampleMaskForPreview(mctx.unmaskedAlphaL, srcW: w, srcH: h, dstW: rw, dstH: rh)
            let mR = StereoImageComposer.downsampleMaskForPreview(mctx.unmaskedAlphaR, srcW: w, srcH: h, dstW: rw, dstH: rh)
            rectPrevAlphaL = try? renderer.warpMask8(maskData: mL, srcWidth: rw, srcHeight: rh, forwardHomography: rHL, cropOrigin: .zero, dstWidth: rw, dstHeight: rh)
            rectPrevAlphaR = try? renderer.warpMask8(maskData: mR, srcWidth: rw, srcHeight: rh, forwardHomography: rHR, cropOrigin: .zero, dstWidth: rw, dstHeight: rh)
        }

        let rCount = rw * rh
        switch colorMode {
        case .off:
            break
        case .left:
            rectPrevR = HistogramColorMatcher.matchHistogram(referenceRGB: rectPrevL, targetRGB: rectPrevR, pixelCount: rCount)
        case .right:
            rectPrevL = HistogramColorMatcher.matchHistogram(referenceRGB: rectPrevR, targetRGB: rectPrevL, pixelCount: rCount)
        case .symmetric:
            let matched = StereoRAFTColorMatcher.applyHistogramFallback(leftRGB: rectPrevL, rightRGB: rectPrevR, width: rw, height: rh, mode: .symmetric)
            rectPrevL = matched.left
            rectPrevR = matched.right
        }

        var siftSamples: [DisparitySample] = []
        siftSamples.reserveCapacity(rectRes.inlierCount)
        for m in matches where m.isInlier {
            if let qL = HomographyGeometry.project(SIMD2(m.x1, m.y1), by: rectRes.homographyLeftPixel),
               let qR = HomographyGeometry.project(SIMD2(m.x2, m.y2), by: rectRes.homographyRightPixel) {
                let parallax = qR.x - qL.x
                let rawSal = saliencyMap?.sample(atPixelX: m.x1, pixelY: m.y1, imageWidth: Double(w), imageHeight: Double(h)) ?? 0.5
                let sal = useSaliency ? max(0.05, rawSal) : 0.5
                siftSamples.append(DisparitySample(x: qL.x, y: qL.y, parallax: parallax, saliency: sal, foregroundWeight: 0.7))
            }
        }

        var medP = 0.0
        if siftSamples.count >= 8 {
            let sortedP = siftSamples.map { $0.parallax }.sorted()
            medP = sortedP[sortedP.count / 2]
            let maxDev = Double(w) * 0.12
            let filtered = siftSamples.filter { abs($0.parallax - medP) <= maxDev }
            if filtered.count >= 6 {
                siftSamples = filtered
            }
            siftSamples = StereoWindowOptimizer.filterRobustDisparityOutliers(siftSamples, imageWidth: Double(w))
        }
        if !siftSamples.isEmpty {
            let sortedP = siftSamples.map { $0.parallax }.sorted()
            medP = sortedP[sortedP.count / 2]
        }

        let denseEdgeSamples: [DisparitySample] = siftSamples.count >= 4
            ? StereoWindowOptimizer.probeDenseEdgeDisparitySamples(
                rectLeftRGB: rectPrevL,
                rectRightRGB: rectPrevR,
                alphaL: rectPrevAlphaL,
                alphaR: rectPrevAlphaR,
                rectW: rw,
                rectH: rh,
                fullW: w,
                fullH: h,
                medianParallaxFull: medP,
                isCardSource: isCardSource || preserveArch
            )
            : []
        let samples = siftSamples + denseEdgeSamples

        let isPseudoscopicSuspected = detectPseudoscopicParallax(samples: siftSamples, height: Double(h), isCardSource: isCardSource)

        let winOpts = StereoWindowOptimizer.makeWindowOptimizationOptions(preserveArch: preserveArch || isCardSource)
        // 左右逆を自動スワップする場合、ユーザーが見る視差は符号反転 (-p) になるため、
        // 反転視差でウィンドウ最適化を行い、実ワープ座標系のシフトは符号を戻して適用する
        let willAutoSwap = isPseudoscopicSuspected && (UserDefaults.standard.object(forKey: "VS.autoSwapPseudoscopic") as? Bool ?? true)
        let solveSamples = willAutoSwap
            ? samples.map { DisparitySample(x: $0.x, y: $0.y, parallax: -$0.parallax, saliency: $0.saliency, foregroundWeight: $0.foregroundWeight) }
            : samples
        let solved = StereoWindowOptimizer.resolveWindowDecision(
            samples: solveSamples,
            width: Double(w),
            height: Double(h),
            preserveArch: preserveArch,
            isCardSource: isCardSource,
            options: winOpts
        )
        let windowDecision = willAutoSwap
            ? StereoWindowDecision(
                optimalShiftX: -solved.optimalShiftX,
                minShiftedParallax: -solved.farShiftedParallax,
                farShiftedParallax: -solved.minShiftedParallax,
                hasWindowViolationRisk: solved.hasWindowViolationRisk,
                requiresFloatingWindow: solved.requiresFloatingWindow
            )
            : solved
        let tx = explicitShiftX ?? windowDecision.optimalShiftX

        // 5. 対称水平シフトを適用した最終行列と MAAIR 内接矩形算出
        let shiftL = HomographyGeometry.translation(dx: -0.5 * tx, dy: 0) * rectRes.homographyLeftPixel
        let shiftR = HomographyGeometry.translation(dx: +0.5 * tx, dy: 0) * rectRes.homographyRightPixel

        let corners = [
            SIMD2<Double>(0, 0),
            SIMD2<Double>(Double(w), 0),
            SIMD2<Double>(Double(w), Double(h)),
            SIMD2<Double>(0, Double(h))
        ]
        guard let quadL = try? corners.map({ p -> SIMD2<Double> in
            guard let q = HomographyGeometry.project(p, by: shiftL) else { throw NSError() }
            return q
        }),
              let quadR = try? corners.map({ p -> SIMD2<Double> in
                  guard let q = HomographyGeometry.project(p, by: shiftR) else { throw NSError() }
                  return q
              }) else {
            return .failure(.projectionFailed)
        }

        let commonPoly = ConvexPolygonRect.intersectConvexPolygons(quadL, quadR)
        let cropOrigin: SIMD2<Double>
        let rawCW: Int
        let rawCH: Int
        if preserveArch {
            // 左右の視差シフト (tx) や回転・垂直ズレで生じる外周の黒い隙間（未定義領域）を除去するため、
            // quadL と quadR の共通有効矩形にフィットさせて余計な黒枠の発生を防ぐ
            let minCommonX = max(quadL.map { $0.x }.min() ?? 0.0, quadR.map { $0.x }.min() ?? 0.0)
            let maxCommonX = min(quadL.map { $0.x }.max() ?? Double(w), quadR.map { $0.x }.max() ?? Double(w))
            let minCommonY = max(quadL.map { $0.y }.min() ?? 0.0, quadR.map { $0.y }.min() ?? 0.0)

            let originX = ceil(max(0.0, minCommonX))
            let originY = ceil(max(0.0, minCommonY))
            let endX = floor(min(Double(w), maxCommonX))
            // 下端（endY）は足先や車輪底の被写体を切断しないよう下端フルハイト（Double(h)）を最大限確保
            let endY = floor(Double(h))

            cropOrigin = SIMD2<Double>(originX, originY)
            rawCW = max(16, Int(endX - originX))
            rawCH = max(16, Int(endY - originY))
        } else {
            let aspect: Double? = keepAR ? (Double(w) / Double(h)) : nil
            guard let maair = ConvexPolygonRect.largestAxisParallelInscribedRectangle(in: commonPoly, aspectRatio: aspect) else {
                return .failure(.noValidInteriorRect)
            }
            // Lanczos-3 境界誤差（3px）を避けるため、十分大きければ安全インセット（ステレオカード時は最小限 1.5px）
            let insetVal = isCardSource ? 1.5 : 4.0
            let inset = (maair.maxX - maair.minX > 48 && maair.maxY - maair.minY > 48) ? insetVal : 0.0
            cropOrigin = SIMD2<Double>(ceil(maair.minX + inset), ceil(maair.minY + inset))
            rawCW = max(16, Int(floor(maair.maxX - inset) - cropOrigin.x))
            rawCH = max(16, Int(floor(maair.maxY - inset) - cropOrigin.y))
        }

        // 6. Metal 1パス Lanczos-3 ワープ + 実輪郭マスク同時ワープ実行（非競合スロットによる左右並列）
        let warpSrcL: [UInt8]
        let warpSrcR: [UInt8]
        if preserveArch,
           let mctx = resolvedMountCtx,
           mctx.unmaskedWidth == w, mctx.unmaskedHeight == h,
           mctx.unmaskedLeftRGB.count == w * h * 3, mctx.unmaskedRightRGB.count == w * h * 3 {
            warpSrcL = mctx.unmaskedLeftRGB
            warpSrcR = mctx.unmaskedRightRGB
        } else {
            warpSrcL = lRGB
            warpSrcR = rRGB
        }

        guard let warpOut = runParallelWarps(
            renderer: renderer,
            warpSrcL: warpSrcL,
            warpSrcR: warpSrcR,
            width: w,
            height: h,
            shiftL: shiftL,
            shiftR: shiftR,
            cropOrigin: cropOrigin,
            dstWidth: rawCW,
            dstHeight: rawCH,
            alphaL: hasAlphaPair ? resolvedMountCtx?.unmaskedAlphaL : nil,
            alphaR: hasAlphaPair ? resolvedMountCtx?.unmaskedAlphaR : nil
        ) else {
            return .failure(.metalWarpFailed)
        }

        // 6.5 縁の黒枠・片側欠損ラインを自動クロップ（アルファマスクも同一オフセットで同期トリム）
        var warpedAlphaL = warpOut.alphaL
        var warpedAlphaR = warpOut.alphaR
        var (warpedL, warpedR, cw, ch) = preserveArch
            ? (warpOut.warpedL, warpOut.warpedR, rawCW, rawCH)
            : StereoImageComposer.trimEdgeColorFringe(
                left: warpOut.warpedL,
                right: warpOut.warpedR,
                alphaL: &warpedAlphaL,
                alphaR: &warpedAlphaR,
                width: rawCW,
                height: rawCH
            )

        // 6.6 左右交差マスク（AND）生成＋面積比乖離チェック
        var intersectionResult: IntersectionMaskResult? = nil
        if let aL = warpedAlphaL, let aR = warpedAlphaR {
            intersectionResult = buildIntersectionMask(alphaL: aL, alphaR: aR, width: cw, height: ch)
        }
        let warpedCardMask = intersectionResult?.mask

        // 7. 自動カラーマッチング（基本設定：RAFT 空間色合わせ / 高速ヒストグラムフォールバック）
        let preColorWarpedL = warpedL
        let preColorWarpedR = warpedR
        var raftFlowForColor: StudioRAFTFlowResult? = nil
        var colorCorrectionModel: StereoColorCorrectionModel? = nil
        var colorMatchUsedFallback = false

        if colorMode != .off {
            let colorOutcome = StereoRAFTColorMatcher.estimateWithFlowAndApply(
                leftRGB: warpedL,
                rightRGB: warpedR,
                width: cw,
                height: ch,
                mode: colorMode,
                engine: colorEngine,
                strength: colorStrength,
                cardMask: warpedCardMask,
                flowOptions: StudioRAFTFlowOptions(
                    iterations: 12,
                    computeUnits: .all,
                    bidirectional: true,
                    releaseAfterInference: releaseRAFTAfterInference
                )
            )
            warpedL = colorOutcome.left
            warpedR = colorOutcome.right
            raftFlowForColor = colorOutcome.flow
            colorCorrectionModel = colorOutcome.model
            colorMatchUsedFallback = colorOutcome.usedFallback
        }

        // 7.5 RAFT 密視差レンジ解析（Step 7 で取得済みフローを 0ms 追加推論で流用、二重フルワープなし）
        var raftDisparityAnalysis: StudioRAFTDisparityAnalysis? = raftFlowForColor.map { flow in
            StudioRAFTDisparityAnalyzer.analyze(
                flow: flow,
                cardMask: warpedCardMask,
                cardMaskWidth: cw,
                cardMaskHeight: ch,
                isSwapped: willAutoSwap,
                shiftDeltaX: 0.0
            )
        }

        // 8. 片側ノイズ自動除去（反対側の正常テクスチャを移植）
        if removeNoise {
            let cleaned = UnilateralNoiseRemover.clean(
                leftRGB: warpedL,
                rightRGB: warpedR,
                width: cw,
                height: ch,
                minParallax: windowDecision.minShiftedParallax,
                maxParallax: windowDecision.farShiftedParallax
            )
            warpedL = cleaned.left
            warpedR = cleaned.right
        }

        // 8.2 実写ステレオ視差量調整（Re-baselining: scale == 1.0 時は完全バイパス・アーチマスク非ワープで黒フリンジゼロ）
        let preBaselineWarpedL = warpedL
        let preBaselineWarpedR = warpedR
        var appliedBaselineScale = 1.0
        let clampedBaseline = min(1.50, max(0.50, baselineScale))
        if abs(clampedBaseline - 1.0) >= 1e-4 {
            if raftFlowForColor == nil, let dir = StereoRAFTColorMatcher.resolveRAFTModelsDirectory() {
                ViewStereoLLMService.evictSharedForHeavyWorkloadIfNeeded(estimatedBytes: 600 * 1024 * 1024)
                if let flow = try? StudioRAFTFlowEngine.shared.estimateFlow(
                    leftRGB: preColorWarpedL,
                    rightRGB: preColorWarpedR,
                    width: cw,
                    height: ch,
                    modelsDirectory: dir,
                    options: StudioRAFTFlowOptions(
                        iterations: 12,
                        computeUnits: .all,
                        bidirectional: true,
                        releaseAfterInference: releaseRAFTAfterInference
                    )
                ) {
                    raftFlowForColor = flow
                    raftDisparityAnalysis = StudioRAFTDisparityAnalyzer.analyze(
                        flow: flow,
                        cardMask: warpedCardMask,
                        cardMaskWidth: cw,
                        cardMaskHeight: ch,
                        isSwapped: willAutoSwap,
                        shiftDeltaX: 0.0
                    )
                }
            }
            if let flow = raftFlowForColor {
                let reb = StudioRAFTRebaseliner.rebaseline(
                    leftRGB: warpedL,
                    rightRGB: warpedR,
                    width: cw,
                    height: ch,
                    flow: flow,
                    scale: clampedBaseline,
                    isSwapped: willAutoSwap,
                    shiftDeltaX: 0.0,
                    cardMask: warpedCardMask
                )
                if !reb.wasBypassed {
                    warpedL = reb.leftRGB
                    warpedR = reb.rightRGB
                    appliedBaselineScale = reb.appliedScale
                } else if let reason = reb.bypassReason {
                    NSLog("[StereoAlignmentEngine] RAFT Re-baselining bypassed: %@", reason)
                }
            }
        }

        // 8.5 Keep Arch 時は左右交差マスクが存在する場合、黒塗りは表示・書き出し側へ委譲し、ここでは境界色パディング済み画像を維持する（黒フリンジ防止）
        if preserveArch && warpedCardMask == nil {
            let archParams = StereoCardSegmenter.shared.currentArchParams
            StereoCardSegmenter.applyArchMaskPair(
                &warpedL,
                &warpedR,
                width: cw,
                height: ch,
                params: archParams,
                extraInsetRatio: 0.008,
                cardLuma: StereoCardSegmenter.shared.currentCardLuma
            )
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
        var finalWindowDecision = windowDecision
        var nearPct = cw > 0 ? (windowDecision.minShiftedParallax / Double(cw) * 100.0) : 0.0
        var farPct = cw > 0 ? (windowDecision.farShiftedParallax / Double(cw) * 100.0) : 0.0
        var dispRangePct = cw > 0 ? ((windowDecision.farShiftedParallax - windowDecision.minShiftedParallax) / Double(cw) * 100.0) : 0.0
        if let raftDisp = raftDisparityAnalysis, raftDisp.isReliable {
            nearPct = raftDisp.nearPercent * appliedBaselineScale
            farPct = raftDisp.farPercent * appliedBaselineScale
            dispRangePct = raftDisp.totalRangePercent * appliedBaselineScale
            let exceedsComfort = (raftDisp.farParallaxPx * appliedBaselineScale) > 0.04 * Double(cw) + 0.5
            finalWindowDecision = StereoWindowDecision(
                optimalShiftX: windowDecision.optimalShiftX,
                minShiftedParallax: raftDisp.nearParallaxPx * appliedBaselineScale,
                farShiftedParallax: raftDisp.farParallaxPx * appliedBaselineScale,
                hasWindowViolationRisk: raftDisp.hasWindowViolationRisk,
                requiresFloatingWindow: raftDisp.hasWindowViolationRisk || exceedsComfort
            )
        } else if abs(appliedBaselineScale - 1.0) >= 1e-4 {
            nearPct *= appliedBaselineScale
            farPct *= appliedBaselineScale
            dispRangePct *= appliedBaselineScale
        }
        let (prevL, prevCW, prevCH) = StereoImageComposer.downsampleForPreview(
            warpedL,
            width: cw,
            height: ch,
            maxDim: ViewStereoViewModel.previewMaxDimension
        )
        let (prevR, _, _) = StereoImageComposer.downsampleForPreview(
            warpedR,
            width: cw,
            height: ch,
            maxDim: ViewStereoViewModel.previewMaxDimension
        )
        let (preColorPrevL, _, _) = StereoImageComposer.downsampleForPreview(
            preColorWarpedL,
            width: cw,
            height: ch,
            maxDim: ViewStereoViewModel.previewMaxDimension
        )
        let (preColorPrevR, _, _) = StereoImageComposer.downsampleForPreview(
            preColorWarpedR,
            width: cw,
            height: ch,
            maxDim: ViewStereoViewModel.previewMaxDimension
        )
        let preBaselinePrevL: [UInt8]
        let preBaselinePrevR: [UInt8]
        if abs(appliedBaselineScale - 1.0) < 1e-4 {
            preBaselinePrevL = prevL
            preBaselinePrevR = prevR
        } else {
            preBaselinePrevL = StereoImageComposer.downsampleForPreview(
                preBaselineWarpedL, width: cw, height: ch, maxDim: ViewStereoViewModel.previewMaxDimension
            ).0
            preBaselinePrevR = StereoImageComposer.downsampleForPreview(
                preBaselineWarpedR, width: cw, height: ch, maxDim: ViewStereoViewModel.previewMaxDimension
            ).0
        }
        let prevCardMask = warpedCardMask.map {
            StereoImageComposer.downsampleMaskForPreview($0, srcW: cw, srcH: ch, dstW: prevCW, dstH: prevCH)
        }

        let stereoQuality = evaluateStereoQuality(
            matches: matches,
            samples: siftSamples,
            width: Double(w),
            height: Double(h),
            verticalRMSE: rectRes.verticalRMSEPixels,
            isPseudoscopic: isPseudoscopicSuspected,
            isSwapped: willAutoSwap
        )

        let damageEval = evaluateUnilateralDamage(
            leftRGB: warpedL,
            rightRGB: warpedR,
            width: cw,
            height: ch
        )

        let isExcessive = dispRangePct > 6.5
        let advisory = StereoSalvageAdvisory(
            isMismatchSuspected: stereoQuality.isMismatch,
            mismatchReasonText: stereoQuality.warningText,
            isUnilateralDamageSuspected: damageEval.isDamaged,
            damagedSide: damageEval.damagedSide,
            leftDefectPercent: damageEval.leftDefect,
            rightDefectPercent: damageEval.rightDefect,
            leftSharpnessScore: damageEval.leftSharp,
            rightSharpnessScore: damageEval.rightSharp,
            isExcessiveDisparity: isExcessive,
            disparityPercent: dispRangePct
        )

        let reportTextFinal: String
        if let maskWarn = intersectionResult?.warningMessage {
            reportTextFinal = stereoQuality.reportText + " | " + maskWarn
        } else {
            reportTextFinal = stereoQuality.reportText
        }

        return .success(Output(
            warpedL: warpedL,
            warpedR: warpedR,
            warpedCardMask: warpedCardMask,
            cw: cw,
            ch: ch,
            prevWarpedL: prevL,
            prevWarpedR: prevR,
            prevWarpedCardMask: prevCardMask,
            prevCW: prevCW,
            prevCH: prevCH,
            rectPrevL: rectPrevL,
            rectPrevR: rectPrevR,
            rectPrevAlphaL: rectPrevAlphaL,
            rectPrevAlphaR: rectPrevAlphaR,
            rectPrevW: rw,
            rectPrevH: rh,
            matches: matches,
            rectRes: rectRes,
            commonPoly: commonPoly,
            samples: samples,
            denseEdgeSamples: denseEdgeSamples,
            saliencyMap: saliencyMap,
            windowDecision: finalWindowDecision,
            elapsedMs: elapsedMs,
            dispRangePct: max(0, dispRangePct),
            nearPct: nearPct,
            farPct: farPct,
            isPseudoscopicSuspected: isPseudoscopicSuspected,
            isStereoMismatchSuspected: stereoQuality.isMismatch,
            stereoQualityWarning: stereoQuality.warningText,
            stereoReportText: reportTextFinal,
            salvageAdvisory: advisory,
            maskDiscrepancyWarning: intersectionResult?.warningMessage,
            preColorWarpedL: preColorWarpedL,
            preColorWarpedR: preColorWarpedR,
            preColorPrevL: preColorPrevL,
            preColorPrevR: preColorPrevR,
            preBaselineWarpedL: preBaselineWarpedL,
            preBaselineWarpedR: preBaselineWarpedR,
            preBaselinePrevL: preBaselinePrevL,
            preBaselinePrevR: preBaselinePrevR,
            appliedBaselineScale: appliedBaselineScale,
            raftFlowForColor: raftFlowForColor,
            raftDisparityAnalysis: raftDisparityAnalysis,
            colorCorrectionModel: colorCorrectionModel,
            colorCorrectionRefShiftX: tx,
            colorMatchUsedFallback: colorMatchUsedFallback
        ))
    }

    // MARK: - Stereo Quality, Pseudoscopic, and Unilateral Damage Diagnostics

    /// ステレオ写真として幾何・被写体が両立しているかの総合適合性評価
    /// 極端な特徴点不足やエピポーラ幾何の破綻（高い垂直誤差＋低インライア率）を検出する
    static func evaluateStereoQuality(
        matches: [StereoMatchPoint],
        samples: [DisparitySample],
        width w: Double,
        height h: Double,
        verticalRMSE: Double = 0.0,
        isPseudoscopic: Bool,
        isSwapped: Bool
    ) -> (isMismatch: Bool, warningText: String?, reportText: String) {
        // 1. 特徴点数が極端に少ない場合
        if matches.count < 12 || samples.count < 10 {
            let warn = String(localized: "⚠️ Low Feature Matches (Low Reliability)")
            let rep = "⚠️ Warning: Very low feature matches (\(matches.count) matches, \(samples.count) inliers)"
            return (true, warn, rep)
        }

        // 2. 幾何学的破綻（垂直誤差が異常に大きくインライア率が低い場合のみ真のステレオ不成立と判定）
        let inlierRatio = Double(samples.count) / Double(max(1, matches.count))
        if (verticalRMSE > 4.5 && inlierRatio < 0.35) || verticalRMSE > 8.0 {
            let reason = String(format: "vRMSE: %.2f px, inliers: %d/%d (%.0f%%)", verticalRMSE, samples.count, matches.count, inlierRatio * 100.0)
            let warn = String(localized: "⚠️ Mismatched (Invalid Stereo)")
            let rep = "⚠️ Warning: Stereo Mismatch / Invalid Pair (\(reason); not a consistent stereoscopic pair)"
            return (true, warn, rep)
        }

        // 3. 左右逆（偽視）
        if isPseudoscopic {
            if isSwapped {
                return (false, nil, "Pseudoscopic (Auto-Swapped: Left <-> Right)")
            } else {
                let warn = String(localized: "⚠️ Reversed (Pseudoscopic)")
                let rep = "⚠️ Warning: Pseudoscopic detected (Reversed Left/Right; needs swap)"
                return (false, warn, rep)
            }
        }

        return (false, nil, "Normal (Consistent stereo pair)")
    }

    /// 視差勾配による左右逆（偽視 / Pseudoscopic）の自動検知
    static func detectPseudoscopicParallax(samples: [DisparitySample], height: Double, isCardSource: Bool = false) -> Bool {
        let minSamples = isCardSource ? 20 : 10
        guard samples.count >= minSamples, height > 0 else { return false }

        let n = Double(samples.count)
        let meanY = samples.reduce(0.0) { $0 + $1.y } / n
        let meanP = samples.reduce(0.0) { $0 + $1.parallax } / n
        var covYP = 0.0, varY = 0.0, varP = 0.0
        for s in samples {
            let dy = s.y - meanY
            let dp = s.parallax - meanP
            covYP += dy * dp
            varY += dy * dy
            varP += dp * dp
        }
        let corrYP = (varY > 0 && varP > 0) ? (covYP / sqrt(varY * varP)) : 0.0

        let topPs = samples.filter { $0.y < height * 0.35 }.map(\.parallax).sorted()
        let botPs = samples.filter { $0.y > height * 0.65 }.map(\.parallax).sorted()
        let minZoneCount = isCardSource ? 5 : 3
        guard topPs.count >= minZoneCount, botPs.count >= minZoneCount else { return false }
        let topMed = topPs[topPs.count / 2]
        let botMed = botPs[botPs.count / 2]
        let diffBotTop = botMed - topMed

        if isCardSource {
            let minDiff = max(8.0, height * 0.007)
            return diffBotTop >= minDiff && corrYP >= 0.35
        }
        return diffBotTop >= 2.0 && corrYP >= 0.06
    }

    /// 左右画像の構造・欠損比較および鮮鋭度評価
    /// 片側プリントの破損（紙の破れ・白抜け・インク染み・カビ・乳剤剥離）を検出
    static func evaluateUnilateralDamage(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width w: Int,
        height h: Int
    ) -> (isDamaged: Bool, damagedSide: StereoSingleEyeSide?, leftDefect: Double, rightDefect: Double, leftSharp: Double, rightSharp: Double) {
        guard w >= 64, h >= 64, leftRGB.count >= w * h * 3, rightRGB.count >= w * h * 3 else {
            return (false, nil, 0.0, 0.0, 50.0, 50.0)
        }

        let stepX = max(1, w / 256)
        let stepY = max(1, h / 256)

        var sumGradL = 0.0, sumGradR = 0.0
        var sampleCount = 0

        func lumaAt(_ rgb: [UInt8], _ x: Int, _ y: Int) -> Double {
            let idx = (y * w + x) * 3
            return Double(rgb[idx]) * 0.299 + Double(rgb[idx + 1]) * 0.587 + Double(rgb[idx + 2]) * 0.114
        }

        var y = stepY
        while y < h - stepY {
            var x = stepX
            while x < w - stepX {
                let dxL = abs(lumaAt(leftRGB, x + 1, y) - lumaAt(leftRGB, x - 1, y))
                let dyL = abs(lumaAt(leftRGB, x, y + 1) - lumaAt(leftRGB, x, y - 1))
                let dxR = abs(lumaAt(rightRGB, x + 1, y) - lumaAt(rightRGB, x - 1, y))
                let dyR = abs(lumaAt(rightRGB, x, y + 1) - lumaAt(rightRGB, x, y - 1))
                sumGradL += dxL + dyL
                sumGradR += dxR + dyR
                sampleCount += 1
                x += stepX
            }
            y += stepY
        }

        let meanGradL = sampleCount > 0 ? (sumGradL / Double(sampleCount)) : 0.0
        let meanGradR = sampleCount > 0 ? (sumGradR / Double(sampleCount)) : 0.0
        let leftSharp = min(100.0, max(0.0, meanGradL * 3.5))
        let rightSharp = min(100.0, max(0.0, meanGradR * 3.5))

        // 16x16 ブロックグリッドで左右の大きな輝度乖離（欠損・剥離）を評価
        let numBlocksX = 16
        let numBlocksY = 16
        let blockW = max(2, w / numBlocksX)
        let blockH = max(2, h / numBlocksY)
        var leftDefectBlocks = 0
        var rightDefectBlocks = 0
        var totalBlocks = 0

        for by in 0..<numBlocksY {
            let by0 = by * blockH
            let by1 = min(h, (by + 1) * blockH)
            for bx in 0..<numBlocksX {
                let bx0 = bx * blockW
                let bx1 = min(w, (bx + 1) * blockW)

                var sumL = 0.0, sumR = 0.0
                var bSamples = 0
                for py in stride(from: by0, to: by1, by: max(1, blockH / 4)) {
                    for px in stride(from: bx0, to: bx1, by: max(1, blockW / 4)) {
                        sumL += lumaAt(leftRGB, px, py)
                        sumR += lumaAt(rightRGB, px, py)
                        bSamples += 1
                    }
                }
                guard bSamples > 0 else { continue }
                totalBlocks += 1
                let avgL = sumL / Double(bSamples)
                let avgR = sumR / Double(bSamples)
                let diff = abs(avgL - avgR)

                if diff >= 50.0 {
                    if (avgL >= 238.0 || avgL <= 20.0) && (avgR > 25.0 && avgR < 230.0) {
                        leftDefectBlocks += 1
                    } else if (avgR >= 238.0 || avgR <= 20.0) && (avgL > 25.0 && avgL < 230.0) {
                        rightDefectBlocks += 1
                    }
                }
            }
        }

        let leftDefectPct = totalBlocks > 0 ? (Double(leftDefectBlocks) / Double(totalBlocks) * 100.0) : 0.0
        let rightDefectPct = totalBlocks > 0 ? (Double(rightDefectBlocks) / Double(totalBlocks) * 100.0) : 0.0

        let isDamaged = (leftDefectPct >= 4.0 || rightDefectPct >= 4.0) && abs(leftDefectPct - rightDefectPct) >= 2.5
        let damagedSide: StereoSingleEyeSide?
        if isDamaged {
            damagedSide = leftDefectPct > rightDefectPct ? .left : .right
        } else {
            damagedSide = nil
        }

        return (isDamaged, damagedSide, leftDefectPct, rightDefectPct, leftSharp, rightSharp)
    }
}
