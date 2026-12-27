import Foundation
import StereoCore
import StereoStudioCore

// MARK: - Color Correction Model (Estimate / Apply Separated)

/// 片眼分のクリーンルーム色補正パラメータ（グローバル 7 項 CIE Lab 多項式 ＋ 10×10 空間補正グリッド）
struct EyeColorTransform: Sendable, Equatable {
    /// グローバル 7 項多項式係数（3ch × 7 = 21 Double, row-major: `[c * 7 + k]`）
    /// `φ(L, a, b) = [1, Ln, an, bn, Ln^2, Ln*an, Ln*bn]`
    let globalCoeffs: [Double]
    /// 空間変動 低周波グリッド列数・行数（既定 10×10）
    let gridCols: Int
    let gridRows: Int
    /// 空間補正残差 `(ΔL*, Δa*, Δb*)`（長さ `gridCols * gridRows * 3`、対象眼自身の正規化座標系）
    let spatialDeltaLab: [Double]
    /// モノクロ保護により `a*, b*` を完全ロックしているか
    let lockChroma: Bool
}

/// 整準済みステレオペア上で推定された軽量な左右色・露光・退色補正モデル（メモリ約 5 KB）
struct StereoColorCorrectionModel: Sendable, Equatable {
    let refWidth: Int
    let refHeight: Int
    let mode: StereoAutoColorMode
    let inlierCount: Int
    let inlierRatio: Double
    let isMonochromeScene: Bool
    let isSepiaScene: Bool
    /// 左眼に対する色補正（`.left` モード時は `nil`）
    let leftTransform: EyeColorTransform?
    /// 右眼に対する色補正（`.right` モード時は `nil`）
    let rightTransform: EyeColorTransform?
}

/// RAFT 左右色マッチングの推定結果
enum StereoRAFTColorEstimateResult: Sendable {
    case estimated(StereoColorCorrectionModel)
    case fallbackRequired(reason: String, inlierRatio: Double, inlierCount: Int)
}

/// RAFT 左右色マッチングの推定パラメータ
struct StereoRAFTColorMatcherOptions: Sendable, Equatable {
    /// 空間グリッド解像度（既定 10×10）
    var gridCols: Int = 10
    var gridRows: Int = 10
    /// 7-DoF 整準済み前提のエピポーラ垂直制約を厳格適用するか
    var isRectified: Bool = true
    /// 有効インライア率の下限（下回るとフォールバック判定）
    var minInlierRatio: Double = 0.08
    /// 有効インライア点数の下限（小解像度画像では自動スケーリング）
    var minInlierCount: Int = 1000
    /// 最大サンプル点数（空間均等ストライド抽出）
    var maxSamples: Int = 40_000
    /// IRLS 反復回数（前半 Huber・後半 Tukey Biweight）
    var irlsIterations: Int = 6
}

// MARK: - Clean-Room RAFT Spatially-Varying Stereo Color Matcher

/// RAFT 密対応点を用いたクリーンルーム設計の左右色・露光・退色自動マッチングエンジン。
///
/// - **Stage 1（5 重インライア抽出）**: マスク／境界／白飛び・黒潰れ／FB 一貫性／エピポーラ制約により
///   オクルージョンや片側ノイズを除外。右眼サンプルは必ず視差シフト後座標 `(x_R, y_R) = (x_L + u, y_L + v)` で記録。
/// - **Stage 2（IRLS グローバル色変換）**: CIE Lab 空間の 7 項 2 次多項式を Huber + Tukey Biweight IRLS（6 反復）で解き、
///   片側だけの黒カビ・赤スタンプ・白フラッシュを重み 0 で自動棄却。
/// - **Stage 3（10×10 ラプラシアン正則化空間グリッド）**: 残差を各眼自身の空間座標系で低周波グリッド化し、
///   片側日焼け・周辺減光を滑らかに統一。欠損・疎領域ではゼロ方向ダンピングで過適合を防止。
/// - **Stage 4（モノクロ保護＋Soft-knee 軟クリップ＋強度ブレンド）**: 無彩色カードでの偽色混入とハイライト破綻を防止。
enum StereoRAFTColorMatcher {

    /// 同梱 RAFT768 モデルディレクトリを解決する（アプリ本体 `Bundle.main` および SwiftPM `Bundle.safeViewStereoModule` 両対応）
    static func resolveRAFTModelsDirectory() -> URL? {
        if let u = Bundle.main.url(forResource: "RAFT768", withExtension: nil),
           StudioRAFTFlowEngine.isAvailable(in: u) {
            return u
        }
        #if SWIFT_PACKAGE
        if let u = Bundle.safeViewStereoModule?.url(forResource: "RAFT768", withExtension: nil),
           StudioRAFTFlowEngine.isAvailable(in: u) {
            return u
        }
        #endif
        return nil
    }

    static var isRAFTModelAvailable: Bool {
        resolveRAFTModelsDirectory() != nil
    }

    /// 推論結果付きオンデマンド Estimate + Apply（`StudioRAFTFlowResult` も返却して呼び出し側でキャッシュ可能にする）
    static func estimateWithFlowAndApply(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width: Int,
        height: Int,
        mode: StereoAutoColorMode,
        engine: StereoAutoColorEngine = .raftSpatial,
        strength: Double = 1.0,
        modelsDirectory: URL? = nil,
        cardMask: [UInt8]? = nil,
        flowOptions: StudioRAFTFlowOptions = .init(),
        matcherOptions: StereoRAFTColorMatcherOptions = .init()
    ) -> (
        left: [UInt8],
        right: [UInt8],
        flow: StudioRAFTFlowResult?,
        model: StereoColorCorrectionModel?,
        usedFallback: Bool
    ) {
        guard mode != .off else {
            return (leftRGB, rightRGB, nil, nil, false)
        }
        guard engine == .raftSpatial else {
            let fb = applyHistogramFallback(leftRGB: leftRGB, rightRGB: rightRGB, width: width, height: height, mode: mode, strength: strength)
            return (fb.left, fb.right, nil, nil, false)
        }
        guard let dir = modelsDirectory ?? resolveRAFTModelsDirectory() else {
            NSLog("[StereoRAFTColorMatcher] RAFT768 bundle not found; falling back to HistogramColorMatcher.")
            let fb = applyHistogramFallback(leftRGB: leftRGB, rightRGB: rightRGB, width: width, height: height, mode: mode, strength: strength)
            return (fb.left, fb.right, nil, nil, true)
        }

        // Step 1 実測ピーク 519 MB を反映し、メモリ逼迫時のみ言語 AI（XPC）を退避
        ViewStereoLLMService.evictSharedForHeavyWorkloadIfNeeded(estimatedBytes: 600 * 1024 * 1024)

        var effectiveFlowOpts = flowOptions
        effectiveFlowOpts.bidirectional = true

        let flow: StudioRAFTFlowResult
        do {
            flow = try StudioRAFTFlowEngine.shared.estimateFlow(
                leftRGB: leftRGB,
                rightRGB: rightRGB,
                width: width,
                height: height,
                modelsDirectory: dir,
                options: effectiveFlowOpts
            )
        } catch {
            NSLog("[StereoRAFTColorMatcher] RAFT flow inference failed (%@); falling back to HistogramColorMatcher.", error.localizedDescription)
            let fb = applyHistogramFallback(leftRGB: leftRGB, rightRGB: rightRGB, width: width, height: height, mode: mode, strength: strength)
            return (fb.left, fb.right, nil, nil, true)
        }

        switch estimate(
            leftRGB: leftRGB,
            rightRGB: rightRGB,
            width: width,
            height: height,
            mode: mode,
            flow: flow,
            cardMask: cardMask,
            options: matcherOptions
        ) {
        case .estimated(let model):
            let applied = apply(model: model, leftRGB: leftRGB, rightRGB: rightRGB, width: width, height: height, strength: strength)
            return (applied.left, applied.right, flow, model, false)
        case .fallbackRequired(let reason, _, _):
            NSLog("[StereoRAFTColorMatcher] Fallback to HistogramColorMatcher (%@).", reason)
            let fb = applyHistogramFallback(leftRGB: leftRGB, rightRGB: rightRGB, width: width, height: height, mode: mode, strength: strength)
            return (fb.left, fb.right, flow, nil, true)
        }
    }

    // MARK: - CIE Lab Conversion (sRGB D65, Thread-Safe Precomputed LUT)

    private static let srgbToLinearLUT: [Double] = (0..<256).map { i in
        let v = Double(i) / 255.0
        return v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
    }

    @inline(__always)
    static func rgb8ToLab(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> (L: Double, a: Double, b: Double) {
        let rl = srgbToLinearLUT[Int(r)]
        let gl = srgbToLinearLUT[Int(g)]
        let bl = srgbToLinearLUT[Int(b)]
        return linearRGBToLab(rl, gl, bl)
    }

    @inline(__always)
    static func rgbFloatToLab(_ r: Double, _ g: Double, _ b: Double) -> (L: Double, a: Double, b: Double) {
        @inline(__always)
        func toLin(_ c: Double) -> Double {
            let v = min(max(c / 255.0, 0.0), 1.0)
            return v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
        }
        return linearRGBToLab(toLin(r), toLin(g), toLin(b))
    }

    @inline(__always)
    private static func linearRGBToLab(_ rl: Double, _ gl: Double, _ bl: Double) -> (L: Double, a: Double, b: Double) {
        // sRGB -> CIE XYZ (D65)
        let x = (0.4124564 * rl + 0.3575761 * gl + 0.1804375 * bl) / 0.95047
        let y = (0.2126729 * rl + 0.7151522 * gl + 0.0721750 * bl) / 1.00000
        let z = (0.0193339 * rl + 0.1191920 * gl + 0.9503041 * bl) / 1.08883

        @inline(__always)
        func f(_ t: Double) -> Double {
            t > 0.008856451679035631 ? cbrt(t) : (7.787037037037037 * t + 16.0 / 116.0)
        }
        let fx = f(x)
        let fy = f(y)
        let fz = f(z)
        return (116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz))
    }

    @inline(__always)
    static func labToRGB8(_ L: Double, _ a: Double, _ b: Double) -> (UInt8, UInt8, UInt8) {
        let fy = (L + 16.0) / 116.0
        let fx = fy + a / 500.0
        let fz = fy - b / 200.0

        @inline(__always)
        func fInv(_ t: Double) -> Double {
            let t3 = t * t * t
            return t3 > 0.008856451679035631 ? t3 : ((t - 16.0 / 116.0) / 7.787037037037037)
        }
        let x = 0.95047 * fInv(fx)
        let y = 1.00000 * fInv(fy)
        let z = 1.08883 * fInv(fz)

        let rl =  3.2404542 * x - 1.5371385 * y - 0.4985314 * z
        let gl = -0.9692660 * x + 1.8760108 * y + 0.0415560 * z
        let bl =  0.0556434 * x - 0.2040259 * y + 1.0572252 * z

        @inline(__always)
        func toSRGB8(_ c: Double) -> UInt8 {
            let clamped = min(max(c, 0.0), 1.0)
            let s = clamped <= 0.0031308 ? (12.92 * clamped) : (1.055 * pow(clamped, 1.0 / 2.4) - 0.055)
            return UInt8(min(255, max(0, Int((s * 255.0).rounded()))))
        }
        return (toSRGB8(rl), toSRGB8(gl), toSRGB8(bl))
    }

    /// CIE76 ΔE（定量評価・テスト用）
    static func deltaE76(_ c1: (L: Double, a: Double, b: Double), _ c2: (L: Double, a: Double, b: Double)) -> Double {
        let dL = c1.L - c2.L
        let da = c1.a - c2.a
        let db = c1.b - c2.b
        return sqrt(dL * dL + da * da + db * db)
    }

    // MARK: - Stage 1..3: Estimate

    private struct CorrespondenceSample {
        let uL: Double
        let vL: Double
        let uR: Double
        let vR: Double
        let labL: (L: Double, a: Double, b: Double)
        let labR: (L: Double, a: Double, b: Double)
    }

    /// 推定済み `StudioRAFTFlowResult` から左右色補正モデルを推定する（Estimate フェーズ）
    static func estimate(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width: Int,
        height: Int,
        mode: StereoAutoColorMode,
        flow: StudioRAFTFlowResult,
        cardMask: [UInt8]? = nil,
        options: StereoRAFTColorMatcherOptions = .init()
    ) -> StereoRAFTColorEstimateResult {
        guard mode != .off else {
            return .fallbackRequired(reason: "Auto color mode is off", inlierRatio: 0, inlierCount: 0)
        }
        let expectedBytes = width * height * 3
        guard width >= 16, height >= 16, leftRGB.count == expectedBytes, rightRGB.count == expectedBytes else {
            return .fallbackRequired(reason: "Invalid RGB dimensions", inlierRatio: 0, inlierCount: 0)
        }

        let fw = flow.flowWidth
        let fh = flow.flowHeight
        guard fw >= 8, fh >= 8,
              flow.forwardX.count == fw * fh,
              flow.forwardY.count == fw * fh else {
            return .fallbackRequired(reason: "Invalid flow buffer dimensions", inlierRatio: 0, inlierCount: 0)
        }

        // 1. 高周波エッジ誤整合の緩和のため 3x3 軽微平滑化コピーを作成
        let smoothL = boxSmooth3x3RGB(leftRGB, width: width, height: height)
        let smoothR = boxSmooth3x3RGB(rightRGB, width: width, height: height)

        // 2. 5 重インライア抽出
        let tauFB = Float(max(1.5, 0.002 * Double(width)))
        let tauEpi = Float(options.isRectified ? max(2.0, 0.003 * Double(height)) : max(12.0, 0.02 * Double(height)))
        let fbErr = flow.fbConsistencyError

        let scaleX = Double(width) / Double(fw)
        let scaleY = Double(height) / Double(fh)
        let marginX = max(1, Int((Double(fw) * 0.02).rounded()))
        let marginY = max(1, Int((Double(fh) * 0.02).rounded()))
        let srcMarginX = max(1.0, Double(width) * 0.015)
        let srcMarginY = max(1.0, Double(height) * 0.015)
        let invWm1 = 1.0 / Double(max(1, width - 1))
        let invHm1 = 1.0 / Double(max(1, height - 1))
        let hasMask = (cardMask?.count == width * height)

        var allSamples: [CorrespondenceSample] = []
        allSamples.reserveCapacity(min(fw * fh, 65_536))
        var maskValidPixels = 0

        for fy in marginY..<(fh - marginY) {
            let yL = (Double(fy) + 0.5) * scaleY - 0.5
            let iyL = min(height - 1, max(0, Int(yL.rounded())))
            let rowOff = fy * fw
            for fx in marginX..<(fw - marginX) {
                let xL = (Double(fx) + 0.5) * scaleX - 0.5
                let ixL = min(width - 1, max(0, Int(xL.rounded())))
                if hasMask, let m = cardMask, m[iyL * width + ixL] < 240 {
                    continue
                }
                let idxL0 = (iyL * width + ixL) * 3
                if leftRGB[idxL0] <= 4 && leftRGB[idxL0 + 1] <= 4 && leftRGB[idxL0 + 2] <= 4 {
                    continue
                }
                maskValidPixels += 1

                let fIdx = rowOff + fx
                // FB 一貫性ガード
                if let fb = fbErr, fb[fIdx] >= tauFB {
                    continue
                }
                let u = flow.forwardX[fIdx]
                let v = flow.forwardY[fIdx]
                if !u.isFinite || !v.isFinite { continue }
                // エピポーラ制約ガード
                if abs(v) >= tauEpi {
                    continue
                }

                let xR = xL + Double(u)
                let yR = yL + Double(v)
                if xR < srcMarginX || xR > Double(width - 1) - srcMarginX ||
                   yR < srcMarginY || yR > Double(height - 1) - srcMarginY {
                    continue
                }
                let ixR = min(width - 1, max(0, Int(xR.rounded())))
                let iyR = min(height - 1, max(0, Int(yR.rounded())))
                if hasMask, let m = cardMask, m[iyR * width + ixR] < 240 {
                    continue
                }

                // 3x3 平滑化バッファから双線形サンプリング
                let rgbL = sampleBilinearRGB(smoothL, width: width, height: height, x: xL, y: yL)
                let rgbR = sampleBilinearRGB(smoothR, width: width, height: height, x: xR, y: yR)

                // 白飛び・黒潰れ除外
                let maxL = max(rgbL.r, max(rgbL.g, rgbL.b))
                let minL = min(rgbL.r, min(rgbL.g, rgbL.b))
                let maxR = max(rgbR.r, max(rgbR.g, rgbR.b))
                let minR = min(rgbR.r, min(rgbR.g, rgbR.b))
                if maxL <= 6.0 || minL >= 250.0 || maxR <= 6.0 || minR >= 250.0 {
                    continue
                }

                let labL = rgbFloatToLab(rgbL.r, rgbL.g, rgbL.b)
                let labR = rgbFloatToLab(rgbR.r, rgbR.g, rgbR.b)
                if labL.L <= 4.0 || labL.L >= 96.0 || labR.L <= 4.0 || labR.L >= 96.0 {
                    continue
                }

                allSamples.append(CorrespondenceSample(
                    uL: min(max(xL * invWm1, 0.0), 1.0),
                    vL: min(max(yL * invHm1, 0.0), 1.0),
                    uR: min(max(xR * invWm1, 0.0), 1.0),
                    vR: min(max(yR * invHm1, 0.0), 1.0),
                    labL: labL,
                    labR: labR
                ))
            }
        }

        let inlierCount = allSamples.count
        let inlierRatio = maskValidPixels > 0 ? (Double(inlierCount) / Double(maskValidPixels)) : 0.0
        // 小解像度テスト画像でも過度に弾かない実効最小点数（通常解像度では options.minInlierCount = 1000）
        let effectiveMinCount = min(options.minInlierCount, max(64, maskValidPixels / 20))
        guard inlierRatio >= options.minInlierRatio, inlierCount >= effectiveMinCount else {
            return .fallbackRequired(
                reason: String(format: "Insufficient inliers: %d (%.1f%%)", inlierCount, inlierRatio * 100.0),
                inlierRatio: inlierRatio,
                inlierCount: inlierCount
            )
        }

        // 空間均等ストライドサブサンプリング（最大 maxSamples）
        let samples: [CorrespondenceSample]
        if allSamples.count > options.maxSamples {
            let strideStep = Double(allSamples.count) / Double(options.maxSamples)
            var picked: [CorrespondenceSample] = []
            picked.reserveCapacity(options.maxSamples)
            for k in 0..<options.maxSamples {
                picked.append(allSamples[Int(Double(k) * strideStep)])
            }
            samples = picked
        } else {
            samples = allSamples
        }

        // 3. モノクロ／セピアシーン判定（P95 彩度）
        var chromas: [Double] = []
        chromas.reserveCapacity(samples.count * 2)
        for s in samples {
            chromas.append(hypot(s.labL.a, s.labL.b))
            chromas.append(hypot(s.labR.a, s.labR.b))
        }
        chromas.sort()
        let c95 = chromas[min(chromas.count - 1, Int(Double(chromas.count) * 0.95))]
        let isMonochrome = c95 < 6.0
        let isSepia = !isMonochrome && c95 < 20.0

        // 4. モード別に片眼または両眼の色変換モデルを推定
        // 重要: 左眼用は (uL, vL)、右眼用は視差シフト後の右眼座標 (uR, vR) で空間グリッドを集計する！
        let leftTransform: EyeColorTransform?
        let rightTransform: EyeColorTransform?

        switch mode {
        case .off:
            leftTransform = nil
            rightTransform = nil
        case .left:
            leftTransform = nil
            rightTransform = fitSingleEyeTransform(
                samples: samples,
                isRightEye: true,
                targetIsMidpoint: false,
                isMonochrome: isMonochrome,
                isSepia: isSepia,
                options: options
            )
        case .right:
            leftTransform = fitSingleEyeTransform(
                samples: samples,
                isRightEye: false,
                targetIsMidpoint: false,
                isMonochrome: isMonochrome,
                isSepia: isSepia,
                options: options
            )
            rightTransform = nil
        case .symmetric:
            leftTransform = fitSingleEyeTransform(
                samples: samples,
                isRightEye: false,
                targetIsMidpoint: true,
                isMonochrome: isMonochrome,
                isSepia: isSepia,
                options: options
            )
            rightTransform = fitSingleEyeTransform(
                samples: samples,
                isRightEye: true,
                targetIsMidpoint: true,
                isMonochrome: isMonochrome,
                isSepia: isSepia,
                options: options
            )
        }

        return .estimated(StereoColorCorrectionModel(
            refWidth: width,
            refHeight: height,
            mode: mode,
            inlierCount: inlierCount,
            inlierRatio: inlierRatio,
            isMonochromeScene: isMonochrome,
            isSepiaScene: isSepia,
            leftTransform: leftTransform,
            rightTransform: rightTransform
        ))
    }

    // MARK: - Stage 2 & 3 Core: IRLS Global + Laplacian Spatial Grid

    private static func fitSingleEyeTransform(
        samples: [CorrespondenceSample],
        isRightEye: Bool,
        targetIsMidpoint: Bool,
        isMonochrome: Bool,
        isSepia: Bool,
        options: StereoRAFTColorMatcherOptions
    ) -> EyeColorTransform {
        let n = samples.count
        let kTerms = 7

        // Extract (src, tgt, u, v) for this eye
        var srcL = [Double](repeating: 0, count: n)
        var srcA = [Double](repeating: 0, count: n)
        var srcB = [Double](repeating: 0, count: n)
        var tgtL = [Double](repeating: 0, count: n)
        var tgtA = [Double](repeating: 0, count: n)
        var tgtB = [Double](repeating: 0, count: n)
        var coordU = [Double](repeating: 0, count: n)
        var coordV = [Double](repeating: 0, count: n)

        for i in 0..<n {
            let s = samples[i]
            let src = isRightEye ? s.labR : s.labL
            let other = isRightEye ? s.labL : s.labR
            srcL[i] = src.L
            srcA[i] = src.a
            srcB[i] = src.b
            if targetIsMidpoint {
                tgtL[i] = 0.5 * (src.L + other.L)
                tgtA[i] = 0.5 * (src.a + other.a)
                tgtB[i] = 0.5 * (src.b + other.b)
            } else {
                tgtL[i] = other.L
                tgtA[i] = other.a
                tgtB[i] = other.b
            }
            // 左眼なら (uL, vL)、右眼なら視差シフト後座標 (uR, vR)
            coordU[i] = isRightEye ? s.uR : s.uL
            coordV[i] = isRightEye ? s.vR : s.vL
        }

        // Stage 2: IRLS 7-term global polynomial in CIE Lab
        var weights = [Double](repeating: 1.0, count: n)
        var coeffs = [Double](repeating: 0.0, count: 3 * kTerms)
        var residuals = [Double](repeating: 0.0, count: n)
        var phi = [Double](repeating: 0.0, count: kTerms)

        let iters = max(1, options.irlsIterations)
        for iter in 0..<iters {
            var ata = [Double](repeating: 0.0, count: kTerms * kTerms)
            var atb0 = [Double](repeating: 0.0, count: kTerms)
            var atb1 = [Double](repeating: 0.0, count: kTerms)
            var atb2 = [Double](repeating: 0.0, count: kTerms)
            var wSum = 0.0

            for i in 0..<n {
                let w = weights[i]
                if w <= 1e-12 { continue }
                wSum += w
                fillFeatures(L: srcL[i], a: srcA[i], b: srcB[i], out: &phi)
                let d0 = tgtL[i] - srcL[i]
                let d1 = tgtA[i] - srcA[i]
                let d2 = tgtB[i] - srcB[i]
                for r in 0..<kTerms {
                    let wp = w * phi[r]
                    let row = r * kTerms
                    for c in r..<kTerms {
                        ata[row + c] += wp * phi[c]
                    }
                    atb0[r] += wp * d0
                    atb1[r] += wp * d1
                    atb2[r] += wp * d2
                }
            }

            if wSum < 1e-6 { break }
            // Mirror upper triangle to lower triangle
            for r in 0..<kTerms {
                for c in 0..<r {
                    ata[r * kTerms + c] = ata[c * kTerms + r]
                }
            }
            // Tikhonov regularization (leave constant bias term unpenalized)
            let lam = 1e-3 * wSum
            ata[0] += 1e-6 * wSum
            for k in 1..<4 { ata[k * kTerms + k] += lam }
            for k in 4..<kTerms { ata[k * kTerms + k] += 2.0 * lam }

            if let sol0 = solveSPD(matrix: ata, rhs: atb0, dim: kTerms) {
                for k in 0..<kTerms { coeffs[k] = sol0[k] }
            }
            if !isMonochrome {
                if let sol1 = solveSPD(matrix: ata, rhs: atb1, dim: kTerms) {
                    for k in 0..<kTerms { coeffs[kTerms + k] = sol1[k] }
                }
                if let sol2 = solveSPD(matrix: ata, rhs: atb2, dim: kTerms) {
                    for k in 0..<kTerms { coeffs[2 * kTerms + k] = sol2[k] }
                }
            } else {
                for k in 0..<kTerms {
                    coeffs[kTerms + k] = 0.0
                    coeffs[2 * kTerms + k] = 0.0
                }
            }

            // Compute residual norms & update robust IRLS weights
            for i in 0..<n {
                let d = evalGlobalDelta(coeffs: coeffs, L: srcL[i], a: srcA[i], b: srcB[i])
                let r0 = (tgtL[i] - srcL[i]) - d.dL
                let r1 = isMonochrome ? 0.0 : ((tgtA[i] - srcA[i]) - d.da)
                let r2 = isMonochrome ? 0.0 : ((tgtB[i] - srcB[i]) - d.db)
                residuals[i] = sqrt(r0 * r0 + r1 * r1 + r2 * r2)
            }

            var sortedRes = residuals
            sortedRes.sort()
            let med = sortedRes[n / 2]
            // MAD scale estimator with safe floor so clean synthetic pairs don't collapse sigma to 0
            let sigma = max(1.5, 1.4826 * med)

            if iter < 2 {
                // Early rounds: Huber weight for stable global basin convergence
                let kHuber = 1.345 * sigma
                for i in 0..<n {
                    let e = residuals[i]
                    weights[i] = e <= kHuber ? 1.0 : (kHuber / e)
                }
            } else {
                // Later rounds: Tukey Biweight for complete rejection of unilateral mold/stamps/flashes
                let cTukey = 4.685 * sigma
                for i in 0..<n {
                    let e = residuals[i]
                    if e >= cTukey {
                        weights[i] = 0.0
                    } else {
                        let u = e / cTukey
                        let t = 1.0 - u * u
                        weights[i] = t * t
                    }
                }
            }
        }

        // Stage 3: 10x10 Laplacian-regularized spatial residual grid (2-pass spatial IRLS in target eye's own coordinates)
        // Pass 1 uses gentle Huber weights from global residuals so strong smooth sunburn/vignetting peaks aren't rejected,
        // Pass 2 re-weights with Tukey Biweight on (global + spatial) residuals so localized mold/stains/flashes are still 100% rejected.
        let cols = max(2, options.gridCols)
        let rows = max(2, options.gridRows)
        let m = cols * rows
        let maxC = Double(cols - 1)
        let maxR = Double(rows - 1)

        // Precompute global residuals & bilinear grid basis once
        var remL = [Double](repeating: 0.0, count: n)
        var remA = [Double](repeating: 0.0, count: n)
        var remB = [Double](repeating: 0.0, count: n)
        var cellIdx = [Int](repeating: 0, count: n * 4)
        var cellBasis = [Double](repeating: 0.0, count: n * 4)
        var spatialW = [Double](repeating: 1.0, count: n)

        for i in 0..<n {
            let dGlob = evalGlobalDelta(coeffs: coeffs, L: srcL[i], a: srcA[i], b: srcB[i])
            remL[i] = (tgtL[i] - srcL[i]) - dGlob.dL
            remA[i] = isMonochrome ? 0.0 : ((tgtA[i] - srcA[i]) - dGlob.da)
            remB[i] = isMonochrome ? 0.0 : ((tgtB[i] - srcB[i]) - dGlob.db)

            let gx = min(max(coordU[i] * maxC, 0.0), maxC)
            let gy = min(max(coordV[i] * maxR, 0.0), maxR)
            let c0 = min(cols - 2, Int(gx))
            let r0 = min(rows - 2, Int(gy))
            let fx = gx - Double(c0)
            let fy = gy - Double(r0)

            let base4 = i * 4
            cellIdx[base4] = r0 * cols + c0
            cellIdx[base4 + 1] = r0 * cols + (c0 + 1)
            cellIdx[base4 + 2] = (r0 + 1) * cols + c0
            cellIdx[base4 + 3] = (r0 + 1) * cols + (c0 + 1)
            cellBasis[base4] = (1.0 - fx) * (1.0 - fy)
            cellBasis[base4 + 1] = fx * (1.0 - fy)
            cellBasis[base4 + 2] = (1.0 - fx) * fy
            cellBasis[base4 + 3] = fx * fy

            // Pass 1 gentle Huber weight (keeps large smooth spatial ramps intact while downweighting extreme blobs)
            let e = sqrt(remL[i] * remL[i] + remA[i] * remA[i] + remB[i] * remB[i])
            let kSoft = 18.0
            spatialW[i] = e <= kSoft ? 1.0 : (kSoft / e)
        }

        var gridL = [Double](repeating: 0.0, count: m)
        var gridA = [Double](repeating: 0.0, count: m)
        var gridB = [Double](repeating: 0.0, count: m)

        for pass in 0..<2 {
            var btwb = [Double](repeating: 0.0, count: m * m)
            var rhsL = [Double](repeating: 0.0, count: m)
            var rhsA = [Double](repeating: 0.0, count: m)
            var rhsB = [Double](repeating: 0.0, count: m)
            var totalW = 0.0

            for i in 0..<n {
                let w = spatialW[i]
                if w <= 1e-9 { continue }
                totalW += w
                let base4 = i * 4
                let rL = remL[i], rA = remA[i], rB = remB[i]
                for p in 0..<4 {
                    let ip = cellIdx[base4 + p]
                    let wbp = w * cellBasis[base4 + p]
                    rhsL[ip] += wbp * rL
                    rhsA[ip] += wbp * rA
                    rhsB[ip] += wbp * rB
                    let row = ip * m
                    for q in 0..<4 {
                        btwb[row + cellIdx[base4 + q]] += wbp * cellBasis[base4 + q]
                    }
                }
            }

            guard totalW > 1e-6 else { break }
            let avgNodeW = totalW / Double(m)

            func solveGridChannel(rhs: [Double], lapScale: Double, dampScale: Double, clampAbs: Double) -> [Double] {
                var mat = btwb
                let alphaLap = lapScale * avgNodeW
                let alphaDamp = dampScale * avgNodeW
                for r in 0..<rows {
                    for c in 0..<cols {
                        let p = r * cols + c
                        var deg = 0.0
                        if c > 0 { mat[p * m + (p - 1)] -= alphaLap; deg += 1.0 }
                        if c + 1 < cols { mat[p * m + (p + 1)] -= alphaLap; deg += 1.0 }
                        if r > 0 { mat[p * m + (p - cols)] -= alphaLap; deg += 1.0 }
                        if r + 1 < rows { mat[p * m + (p + cols)] -= alphaLap; deg += 1.0 }
                        mat[p * m + p] += deg * alphaLap + alphaDamp
                    }
                }
                guard let sol = solveSPD(matrix: mat, rhs: rhs, dim: m) else {
                    return [Double](repeating: 0.0, count: m)
                }
                return sol.map { min(max($0, -clampAbs), clampAbs) }
            }

            gridL = solveGridChannel(rhs: rhsL, lapScale: 0.04, dampScale: 0.003, clampAbs: 25.0)
            if isMonochrome {
                gridA = [Double](repeating: 0.0, count: m)
                gridB = [Double](repeating: 0.0, count: m)
            } else {
                let sepiaFactor = isSepia ? 0.5 : 1.0
                gridA = solveGridChannel(rhs: rhsA, lapScale: 0.12, dampScale: 0.010, clampAbs: 18.0).map { $0 * sepiaFactor }
                gridB = solveGridChannel(rhs: rhsB, lapScale: 0.12, dampScale: 0.010, clampAbs: 18.0).map { $0 * sepiaFactor }
            }

            if pass == 0 {
                // Re-weight with Tukey Biweight on post-spatial residuals to completely reject localized defects
                var spRes = [Double](repeating: 0.0, count: n)
                for i in 0..<n {
                    let base4 = i * 4
                    var pL = 0.0, pA = 0.0, pB = 0.0
                    for p in 0..<4 {
                        let idx = cellIdx[base4 + p]
                        let b = cellBasis[base4 + p]
                        pL += b * gridL[idx]
                        pA += b * gridA[idx]
                        pB += b * gridB[idx]
                    }
                    let d0 = remL[i] - pL
                    let d1 = isMonochrome ? 0.0 : (remA[i] - pA)
                    let d2 = isMonochrome ? 0.0 : (remB[i] - pB)
                    spRes[i] = sqrt(d0 * d0 + d1 * d1 + d2 * d2)
                }
                var sortedSp = spRes
                sortedSp.sort()
                let sigmaSp = max(1.2, 1.4826 * sortedSp[n / 2])
                let cTukey = 4.685 * sigmaSp
                for i in 0..<n {
                    let e = spRes[i]
                    if e >= cTukey {
                        spatialW[i] = 0.0
                    } else {
                        let u = e / cTukey
                        let t = 1.0 - u * u
                        spatialW[i] = t * t
                    }
                }
            }
        }

        var spatial = [Double](repeating: 0.0, count: m * 3)
        for p in 0..<m {
            spatial[p * 3] = gridL[p]
            spatial[p * 3 + 1] = gridA[p]
            spatial[p * 3 + 2] = gridB[p]
        }

        return EyeColorTransform(
            globalCoeffs: coeffs,
            gridCols: cols,
            gridRows: rows,
            spatialDeltaLab: spatial,
            lockChroma: isMonochrome
        )
    }

    // MARK: - Stage 4: Fast Parallel Apply (Supports Full-Res Export & Window Shift Δtx)

    /// 推定済み `StereoColorCorrectionModel` を任意の解像度（プレビュー／フル解像度書き出し）の左右ペアへ高速適用する。
    /// - Parameters:
    ///   - strength: 適用強度 `0.0...1.0`
    ///   - shiftOffsetNormLeft: ウィンドウシフト変化に伴う左眼の水平正規化座標オフセット（既定 `0.0`）
    ///   - shiftOffsetNormRight: ウィンドウシフト変化に伴う右眼の水平正規化座標オフセット（既定 `0.0`）
    static func apply(
        model: StereoColorCorrectionModel,
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width: Int,
        height: Int,
        strength: Double = 1.0,
        shiftOffsetNormLeft: Double = 0.0,
        shiftOffsetNormRight: Double = 0.0
    ) -> (left: [UInt8], right: [UInt8]) {
        let clampedStrength = min(max(strength, 0.0), 1.0)
        guard clampedStrength > 1e-4 else {
            return (leftRGB, rightRGB)
        }
        let outL: [UInt8]
        if let tfL = model.leftTransform {
            outL = applySingleEye(
                transform: tfL,
                rgb: leftRGB,
                width: width,
                height: height,
                strength: clampedStrength,
                shiftOffsetNormX: shiftOffsetNormLeft
            )
        } else {
            outL = leftRGB
        }

        let outR: [UInt8]
        if let tfR = model.rightTransform {
            outR = applySingleEye(
                transform: tfR,
                rgb: rightRGB,
                width: width,
                height: height,
                strength: clampedStrength,
                shiftOffsetNormX: shiftOffsetNormRight
            )
        } else {
            outR = rightRGB
        }
        return (outL, outR)
    }

    private static func applySingleEye(
        transform: EyeColorTransform,
        rgb: [UInt8],
        width: Int,
        height: Int,
        strength: Double,
        shiftOffsetNormX: Double
    ) -> [UInt8] {
        guard rgb.count == width * height * 3, width > 0, height > 0 else { return rgb }
        var out = [UInt8](repeating: 0, count: rgb.count)
        let cols = transform.gridCols
        let rows = transform.gridRows
        let maxC = Double(cols - 1)
        let maxR = Double(rows - 1)
        let invWm1 = 1.0 / Double(max(1, width - 1))
        let invHm1 = 1.0 / Double(max(1, height - 1))
        let coeffs = transform.globalCoeffs
        let spatial = transform.spatialDeltaLab
        let lockChroma = transform.lockChroma

        rgb.withUnsafeBufferPointer { srcBuf in
            out.withUnsafeMutableBufferPointer { dstBuf in
                guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                DispatchQueue.concurrentPerform(iterations: height) { y in
                    let v = min(max(Double(y) * invHm1, 0.0), 1.0)
                    let gy = v * maxR
                    let r0 = min(rows - 2, Int(gy))
                    let fy = gy - Double(r0)
                    let ify = 1.0 - fy

                    let rowBase = y * width * 3
                    for x in 0..<width {
                        let idx = rowBase + x * 3
                        let r8 = src[idx]
                        let g8 = src[idx + 1]
                        let b8 = src[idx + 2]
                        // 純黒マスク画素を厳格保護
                        if r8 == 0 && g8 == 0 && b8 == 0 {
                            dst[idx] = 0
                            dst[idx + 1] = 0
                            dst[idx + 2] = 0
                            continue
                        }

                        let lab = rgb8ToLab(r8, g8, b8)
                        let dg = evalGlobalDelta(coeffs: coeffs, L: lab.L, a: lab.a, b: lab.b)

                        // 空間グリッド双線形補間（ウィンドウシフト Δtx オフセット反映）
                        let u = min(max(Double(x) * invWm1 + shiftOffsetNormX, 0.0), 1.0)
                        let gx = u * maxC
                        let c0 = min(cols - 2, Int(gx))
                        let fx = gx - Double(c0)
                        let ifx = 1.0 - fx

                        let p00 = (r0 * cols + c0) * 3
                        let p10 = (r0 * cols + c0 + 1) * 3
                        let p01 = ((r0 + 1) * cols + c0) * 3
                        let p11 = ((r0 + 1) * cols + c0 + 1) * 3

                        let w00 = ifx * ify
                        let w10 = fx * ify
                        let w01 = ifx * fy
                        let w11 = fx * fy

                        let dsL = spatial[p00] * w00 + spatial[p10] * w10 + spatial[p01] * w01 + spatial[p11] * w11
                        let dsA = lockChroma ? 0.0 : (spatial[p00 + 1] * w00 + spatial[p10 + 1] * w10 + spatial[p01 + 1] * w01 + spatial[p11 + 1] * w11)
                        let dsB = lockChroma ? 0.0 : (spatial[p00 + 2] * w00 + spatial[p10 + 2] * w10 + spatial[p01 + 2] * w01 + spatial[p11 + 2] * w11)

                        let rawL = lab.L + strength * (dg.dL + dsL)
                        let newL = softKneeLuminance(rawL, originalL: lab.L)
                        let newA = lockChroma ? lab.a : (lab.a + strength * (dg.da + dsA))
                        let newB = lockChroma ? lab.b : (lab.b + strength * (dg.db + dsB))

                        let (nr, ng, nb) = labToRGB8(newL, newA, newB)
                        dst[idx] = nr
                        dst[idx + 1] = ng
                        dst[idx + 2] = nb
                    }
                }
            }
        }
        return out
    }

    /// オンデマンド Estimate + Apply コンビニエンス API（プレビューキャッシュ直接書き出し等で使用）
    static func estimateAndApply(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width: Int,
        height: Int,
        mode: StereoAutoColorMode,
        strength: Double = 1.0,
        modelsDirectory: URL,
        cardMask: [UInt8]? = nil,
        flowOptions: StudioRAFTFlowOptions = .init(),
        matcherOptions: StereoRAFTColorMatcherOptions = .init()
    ) -> (left: [UInt8], right: [UInt8], model: StereoColorCorrectionModel?, usedFallback: Bool) {
        guard mode != .off else {
            return (leftRGB, rightRGB, nil, false)
        }
        var effectiveFlowOpts = flowOptions
        effectiveFlowOpts.bidirectional = true
        guard let flow = try? StudioRAFTFlowEngine.shared.estimateFlow(
            leftRGB: leftRGB,
            rightRGB: rightRGB,
            width: width,
            height: height,
            modelsDirectory: modelsDirectory,
            options: effectiveFlowOpts
        ) else {
            let fb = applyHistogramFallback(leftRGB: leftRGB, rightRGB: rightRGB, width: width, height: height, mode: mode, strength: strength)
            return (fb.left, fb.right, nil, true)
        }

        switch estimate(
            leftRGB: leftRGB,
            rightRGB: rightRGB,
            width: width,
            height: height,
            mode: mode,
            flow: flow,
            cardMask: cardMask,
            options: matcherOptions
        ) {
        case .estimated(let model):
            let applied = apply(model: model, leftRGB: leftRGB, rightRGB: rightRGB, width: width, height: height, strength: strength)
            return (applied.left, applied.right, model, false)
        case .fallbackRequired:
            let fb = applyHistogramFallback(leftRGB: leftRGB, rightRGB: rightRGB, width: width, height: height, mode: mode, strength: strength)
            return (fb.left, fb.right, nil, true)
        }
    }

    /// インライア不足／RAFT 未利用時の高速ヒストグラムフォールバック（`.symmetric` も安全に対応）
    static func applyHistogramFallback(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width: Int,
        height: Int,
        mode: StereoAutoColorMode,
        strength: Double = 1.0
    ) -> (left: [UInt8], right: [UInt8]) {
        let count = width * height
        let s = min(max(strength, 0.0), 1.0)
        guard count > 0, s > 1e-4 else { return (leftRGB, rightRGB) }
        switch mode {
        case .off:
            return (leftRGB, rightRGB)
        case .left:
            let matchedR = HistogramColorMatcher.matchHistogram(referenceRGB: leftRGB, targetRGB: rightRGB, pixelCount: count)
            return (leftRGB, blendRGB(orig: rightRGB, target: matchedR, alpha: s))
        case .right:
            let matchedL = HistogramColorMatcher.matchHistogram(referenceRGB: rightRGB, targetRGB: leftRGB, pixelCount: count)
            return (blendRGB(orig: leftRGB, target: matchedL, alpha: s), rightRGB)
        case .symmetric:
            let matchedL = HistogramColorMatcher.matchHistogram(referenceRGB: rightRGB, targetRGB: leftRGB, pixelCount: count)
            let matchedR = HistogramColorMatcher.matchHistogram(referenceRGB: leftRGB, targetRGB: rightRGB, pixelCount: count)
            let half = 0.5 * s
            return (blendRGB(orig: leftRGB, target: matchedL, alpha: half),
                    blendRGB(orig: rightRGB, target: matchedR, alpha: half))
        }
    }

    // MARK: - Math Helpers (Features, Soft-Knee, Cholesky SPD Solver, Sampling)

    @inline(__always)
    private static func fillFeatures(L: Double, a: Double, b: Double, out: inout [Double]) {
        let ln = L * 0.01
        let an = a * 0.01
        let bn = b * 0.01
        out[0] = 1.0
        out[1] = ln
        out[2] = an
        out[3] = bn
        out[4] = ln * ln
        out[5] = ln * an
        out[6] = ln * bn
    }

    @inline(__always)
    private static func evalGlobalDelta(coeffs: [Double], L: Double, a: Double, b: Double) -> (dL: Double, da: Double, db: Double) {
        let ln = L * 0.01
        let an = a * 0.01
        let bn = b * 0.01
        let ln2 = ln * ln
        let lna = ln * an
        let lnb = ln * bn
        let dL = coeffs[0] + coeffs[1] * ln + coeffs[2] * an + coeffs[3] * bn + coeffs[4] * ln2 + coeffs[5] * lna + coeffs[6] * lnb
        let da = coeffs[7] + coeffs[8] * ln + coeffs[9] * an + coeffs[10] * bn + coeffs[11] * ln2 + coeffs[12] * lna + coeffs[13] * lnb
        let db = coeffs[14] + coeffs[15] * ln + coeffs[16] * an + coeffs[17] * bn + coeffs[18] * ln2 + coeffs[19] * lna + coeffs[20] * lnb
        return (
            min(max(dL, -45.0), 45.0),
            min(max(da, -35.0), 35.0),
            min(max(db, -35.0), 35.0)
        )
    }

    /// ハイライト（> 92）およびシャドウ（< 6）での極端な露出補正によるクリップ破綻を防ぐ軟ロールオフ
    @inline(__always)
    private static func softKneeLuminance(_ targetL: Double, originalL: Double) -> Double {
        if targetL > 92.0 {
            let excess = targetL - 92.0
            let compressed = 92.0 + 8.0 * tanh(excess / 8.0)
            return min(100.0, max(compressed, min(originalL, 100.0)))
        } else if targetL < 6.0 {
            let deficit = 6.0 - targetL
            let compressed = 6.0 - 6.0 * tanh(deficit / 6.0)
            return max(0.0, min(compressed, max(originalL, 0.0)))
        }
        return targetL
    }

    /// 対称正定値連立一次方程式 A x = b を Cholesky 分解（LL^T）で解く（dim <= 100 で < 0.2 ms）
    private static func solveSPD(matrix: [Double], rhs: [Double], dim n: Int) -> [Double]? {
        var L = [Double](repeating: 0.0, count: n * n)
        for i in 0..<n {
            for j in 0...i {
                var sum = matrix[i * n + j]
                for k in 0..<j {
                    sum -= L[i * n + k] * L[j * n + k]
                }
                if i == j {
                    if sum <= 1e-14 { return nil }
                    L[i * n + j] = sqrt(sum)
                } else {
                    L[i * n + j] = sum / L[j * n + j]
                }
            }
        }
        // Forward substitution L y = b
        var y = [Double](repeating: 0.0, count: n)
        for i in 0..<n {
            var sum = rhs[i]
            for k in 0..<i {
                sum -= L[i * n + k] * y[k]
            }
            y[i] = sum / L[i * n + i]
        }
        // Backward substitution L^T x = y
        var x = [Double](repeating: 0.0, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) {
            var sum = y[i]
            for k in (i + 1)..<n {
                sum -= L[k * n + i] * x[k]
            }
            x[i] = sum / L[i * n + i]
        }
        return x
    }

    private static func boxSmooth3x3RGB(_ rgb: [UInt8], width: Int, height: Int) -> [Float] {
        var out = [Float](repeating: 0, count: width * height * 3)
        rgb.withUnsafeBufferPointer { srcBuf in
            out.withUnsafeMutableBufferPointer { dstBuf in
                guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                DispatchQueue.concurrentPerform(iterations: height) { y in
                    let y0 = max(0, y - 1)
                    let y2 = min(height - 1, y + 1)
                    let dstRow = y * width * 3
                    for x in 0..<width {
                        let x0 = max(0, x - 1)
                        let x2 = min(width - 1, x + 1)
                        var sr: Float = 0, sg: Float = 0, sb: Float = 0
                        for yy in y0...y2 {
                            let rOff = yy * width * 3
                            for xx in x0...x2 {
                                let i = rOff + xx * 3
                                sr += Float(src[i])
                                sg += Float(src[i + 1])
                                sb += Float(src[i + 2])
                            }
                        }
                        let inv = 1.0 / Float((y2 - y0 + 1) * (x2 - x0 + 1))
                        let o = dstRow + x * 3
                        dst[o] = sr * inv
                        dst[o + 1] = sg * inv
                        dst[o + 2] = sb * inv
                    }
                }
            }
        }
        return out
    }

    @inline(__always)
    private static func sampleBilinearRGB(
        _ rgb: [Float],
        width: Int,
        height: Int,
        x: Double,
        y: Double
    ) -> (r: Double, g: Double, b: Double) {
        let cx = min(max(x, 0.0), Double(width - 1))
        let cy = min(max(y, 0.0), Double(height - 1))
        let x0 = Int(cx)
        let y0 = Int(cy)
        let x1 = min(x0 + 1, width - 1)
        let y1 = min(y0 + 1, height - 1)
        let ax = cx - Double(x0)
        let ay = cy - Double(y0)
        let w00 = (1.0 - ax) * (1.0 - ay)
        let w10 = ax * (1.0 - ay)
        let w01 = (1.0 - ax) * ay
        let w11 = ax * ay
        let i00 = (y0 * width + x0) * 3
        let i10 = (y0 * width + x1) * 3
        let i01 = (y1 * width + x0) * 3
        let i11 = (y1 * width + x1) * 3
        let r = Double(rgb[i00]) * w00 + Double(rgb[i10]) * w10 + Double(rgb[i01]) * w01 + Double(rgb[i11]) * w11
        let g = Double(rgb[i00 + 1]) * w00 + Double(rgb[i10 + 1]) * w10 + Double(rgb[i01 + 1]) * w01 + Double(rgb[i11 + 1]) * w11
        let b = Double(rgb[i00 + 2]) * w00 + Double(rgb[i10 + 2]) * w10 + Double(rgb[i01 + 2]) * w01 + Double(rgb[i11 + 2]) * w11
        return (r, g, b)
    }

    private static func blendRGB(orig: [UInt8], target: [UInt8], alpha: Double) -> [UInt8] {
        guard alpha < 0.9999 else { return target }
        let ia = 1.0 - alpha
        var out = [UInt8](repeating: 0, count: orig.count)
        for i in 0..<orig.count {
            out[i] = UInt8(min(255, max(0, Int((Double(orig[i]) * ia + Double(target[i]) * alpha).rounded()))))
        }
        return out
    }
}
