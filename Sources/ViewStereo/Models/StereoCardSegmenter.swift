import AppKit
import CoreGraphics
import CoreML
import CoreText
import Foundation
import StereoCore
import StereoStudioCore
import Vision

/// Core ML (StereoCardSeg v2 + SAM 2.1 Tiny) を用いたステレオカードの台紙・左右写真領域自動セグメンテーション
final class StereoCardSegmenter: @unchecked Sendable {
    static let shared = StereoCardSegmenter()

    let inputWidth = 512
    let inputHeight = 256
    let samSize = 1024
    let samMaskSize = 256

    struct ArchShapeParams: Sendable, Equatable {
        var topRxRatio: Double = 0.26
        var topRyRatio: Double = 0.14
        var botRxRatio: Double = 0.0
        var botRyRatio: Double = 0.0
        var topArchExp: Double = 2.0
    }

    /// 元ステレオカードの台紙・印画枠・地色・傾き・マスク情報（デジタル・リマウント & インク転写 & OCR 用）
    struct OriginalCardMountContext: Sendable {
        let cardRGB: [UInt8]
        let cardWidth: Int
        let cardHeight: Int
        let leftBox: (x0: Int, y0: Int, x1: Int, y1: Int)
        let rightBox: (x0: Int, y0: Int, x1: Int, y1: Int)
        let maskL: [Bool]
        let maskR: [Bool]
        let maskWidth: Int
        let maskHeight: Int
        /// ガイド上書き前の生セグメンテーション実輪郭マスク（Print-Anchored Auto-Dewarp 用）
        let rawSegMaskL: [Bool]
        let rawSegMaskR: [Bool]
        let rawSegMaskWidth: Int
        let rawSegMaskHeight: Int
        let skewAngleRad: Double
        let autoDeskewAngleRad: Double
        let sampledCardRGB: (r: UInt8, g: UInt8, b: UInt8)
        let archParams: ArchShapeParams
        let unmaskedLeftRGB: [UInt8]
        let unmaskedRightRGB: [UInt8]
        let unmaskedAlphaL: [UInt8]
        let unmaskedAlphaR: [UInt8]
        let unmaskedWidth: Int
        let unmaskedHeight: Int
        /// 抽出時に推定された台紙輝度（Keep Arch パラメトリック再マスク時の残留台紙帯トリミングに使用）
        let cardLuma: Double?

        init(
            cardRGB: [UInt8],
            cardWidth: Int,
            cardHeight: Int,
            leftBox: (x0: Int, y0: Int, x1: Int, y1: Int),
            rightBox: (x0: Int, y0: Int, x1: Int, y1: Int),
            maskL: [Bool],
            maskR: [Bool],
            maskWidth: Int,
            maskHeight: Int,
            rawSegMaskL: [Bool],
            rawSegMaskR: [Bool],
            rawSegMaskWidth: Int,
            rawSegMaskHeight: Int,
            skewAngleRad: Double,
            autoDeskewAngleRad: Double,
            sampledCardRGB: (r: UInt8, g: UInt8, b: UInt8),
            archParams: ArchShapeParams,
            unmaskedLeftRGB: [UInt8],
            unmaskedRightRGB: [UInt8],
            unmaskedAlphaL: [UInt8],
            unmaskedAlphaR: [UInt8],
            unmaskedWidth: Int,
            unmaskedHeight: Int,
            cardLuma: Double? = nil
        ) {
            self.cardRGB = cardRGB
            self.cardWidth = cardWidth
            self.cardHeight = cardHeight
            self.leftBox = leftBox
            self.rightBox = rightBox
            self.maskL = maskL
            self.maskR = maskR
            self.maskWidth = maskWidth
            self.maskHeight = maskHeight
            self.rawSegMaskL = rawSegMaskL
            self.rawSegMaskR = rawSegMaskR
            self.rawSegMaskWidth = rawSegMaskWidth
            self.rawSegMaskHeight = rawSegMaskHeight
            self.skewAngleRad = skewAngleRad
            self.autoDeskewAngleRad = autoDeskewAngleRad
            self.sampledCardRGB = sampledCardRGB
            self.archParams = archParams
            self.unmaskedLeftRGB = unmaskedLeftRGB
            self.unmaskedRightRGB = unmaskedRightRGB
            self.unmaskedAlphaL = unmaskedAlphaL
            self.unmaskedAlphaR = unmaskedAlphaR
            self.unmaskedWidth = unmaskedWidth
            self.unmaskedHeight = unmaskedHeight
            self.cardLuma = cardLuma
        }
    }

    /// 1 回のカード抽出に紐づく不変な値型付帯コンテキスト（シングルトン共有状態への依存を排除）
    struct SegmentationContext: Sendable {
        let mountContext: OriginalCardMountContext?
        let archParams: ArchShapeParams
        let cardLuma: Double?
        let fullCardAlphas: (left: [UInt8], right: [UInt8])?
        let deskewResult: CardDeskewResult?
        let gateReport: SegV3GateReport?
    }

    /// 抽出済み左右ペアと付帯コンテキストの原子的戻り値
    struct SegmentationResult: Sendable {
        let crop: StereoCardCropper.CropResult
        let context: SegmentationContext
    }

    /// Keep Arch パラメトリック再マスク用のパラメータを値型コンテキストのみから解決する（シングルトン状態に一切依存しない）
    static func resolveKeepArchMaskParameters(
        mountContext: OriginalCardMountContext?
    ) -> (archParams: ArchShapeParams, cardLuma: Double?) {
        guard let ctx = mountContext else {
            return (ArchShapeParams(), nil)
        }
        return (ctx.archParams, ctx.cardLuma)
    }

    var cachedModel: MLModel? = nil
    var cachedSam2Encoder: MLModel? = nil
    var cachedSam2Prompt: MLModel? = nil
    var cachedSam2Decoder: MLModel? = nil
    var cachedSam2EncoderCPU: MLModel? = nil
    var cachedSam2PromptCPU: MLModel? = nil
    var cachedSam2DecoderCPU: MLModel? = nil
    var interactiveEmbeddingCache: SAMImageEmbeddingCache? = nil
    var latestArchParams = ArchShapeParams()
    var latestCardLuma: Double? = nil
    var latestMountContext: OriginalCardMountContext? = nil
    var latestFullCardAlphaL: [UInt8]? = nil
    var latestFullCardAlphaR: [UInt8]? = nil
    var latestDeskewResult: CardDeskewResult? = nil
    var _latestGateReport: SegV3GateReport? = nil
    /// 抽出パイプライン全体の原子的実行・スナップショット取得を直列化する外縁ロック（ロック順序は必ず extractionLock → lock）
    let extractionLock = NSRecursiveLock()
    let lock = NSLock()

    private init() {}

    /// `extractionLock` 保持下で現在の内部状態を一貫した値型スナップショットとして取得する
    func snapshotCurrentContextLocked() -> SegmentationContext {
        lock.lock()
        defer { lock.unlock() }
        let fullAlphas: (left: [UInt8], right: [UInt8])?
        if let l = latestFullCardAlphaL, let r = latestFullCardAlphaR {
            fullAlphas = (l, r)
        } else {
            fullAlphas = nil
        }
        return SegmentationContext(
            mountContext: latestMountContext,
            archParams: latestArchParams,
            cardLuma: latestCardLuma,
            fullCardAlphas: fullAlphas,
            deskewResult: latestDeskewResult,
            gateReport: _latestGateReport
        )
    }

    /// `extractionLock` 保持下で一時状態をすべて初期化する（早期リターン時の前カード残留防止）
    func resetCurrentContextLocked() {
        lock.lock()
        latestArchParams = ArchShapeParams()
        latestCardLuma = nil
        latestMountContext = nil
        latestFullCardAlphaL = nil
        latestFullCardAlphaR = nil
        latestDeskewResult = nil
        _latestGateReport = nil
        lock.unlock()
    }

    /// テスト互換ブリッジ：直近のカードで推定した台紙の輝度
    var currentCardLuma: Double? {
        extractionLock.lock()
        defer { extractionLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        return latestCardLuma
    }

    /// テスト互換ブリッジ：直近のカードで推定したアーチ形状パラメータ
    var currentArchParams: ArchShapeParams {
        extractionLock.lock()
        defer { extractionLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        return latestArchParams
    }

    /// テスト互換ブリッジ：直近のカードで生成したマウントコンテキスト
    var currentMountContext: OriginalCardMountContext? {
        extractionLock.lock()
        defer { extractionLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        return latestMountContext
    }

    /// テスト互換ブリッジ：直近のカードのフル解像度アルファマスク対
    var currentFullCardAlphas: (left: [UInt8], right: [UInt8])? {
        extractionLock.lock()
        defer { extractionLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        guard let l = latestFullCardAlphaL, let r = latestFullCardAlphaR else { return nil }
        return (l, r)
    }

    /// テスト互換ブリッジ：直近のカードのデスキュー解析結果
    var currentDeskewResult: CardDeskewResult? {
        extractionLock.lock()
        defer { extractionLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        return latestDeskewResult
    }

    /// テスト互換ブリッジ：直近の Seg v3 ゲート判定レポート
    var latestGateReport: SegV3GateReport? {
        extractionLock.lock()
        defer { extractionLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        return _latestGateReport
    }

    func clearCurrentContext() {
        extractionLock.lock()
        defer { extractionLock.unlock() }
        resetCurrentContextLocked()
    }

    /// 回帰テスト用：シングルトン最新状態を原子的に上書きしてクロス汚染をシミュレートする
    func overwriteLatestContextForTesting(
        archParams: ArchShapeParams,
        cardLuma: Double?,
        mountContext: OriginalCardMountContext?,
        fullCardAlphas: (left: [UInt8], right: [UInt8])? = nil,
        deskewResult: CardDeskewResult? = nil,
        gateReport: SegV3GateReport? = nil
    ) {
        extractionLock.lock()
        defer { extractionLock.unlock() }
        lock.lock()
        latestArchParams = archParams
        latestCardLuma = cardLuma
        latestMountContext = mountContext
        latestFullCardAlphaL = fullCardAlphas?.left
        latestFullCardAlphaR = fullCardAlphas?.right
        latestDeskewResult = deskewResult
        _latestGateReport = gateReport
        lock.unlock()
    }

    var isModelAvailable: Bool {
        resolveModelURL(name: "StereoCardSeg") != nil
    }

    /// モデルを解決してロード（未導入時は nil）
    func loadModel(name: String, cache: inout MLModel?, computeUnitsOverride: MLComputeUnits? = nil) -> MLModel? {
        lock.lock()
        defer { lock.unlock() }
        if computeUnitsOverride == nil, let existing = cache { return existing }
        guard let url = resolveModelURL(name: name) else { return nil }

        do {
            let compiledURL: URL
            if url.pathExtension == "mlpackage" || url.pathExtension == "mlmodel" {
                compiledURL = try MLModel.compileModel(at: url)
            } else {
                compiledURL = url
            }
            let config = MLModelConfiguration()
            if let forced = computeUnitsOverride {
                config.computeUnits = forced
            } else if name == "StereoCardSeg" {
                config.computeUnits = .cpuAndNeuralEngine
            } else if name == "SAM2_1TinyMaskDecoderFLOAT16" {
                // MIL conv_transpose の ANE コンパイル失敗＋フォールバック遅延を回避
                config.computeUnits = .cpuAndGPU
            } else {
                config.computeUnits = .all
            }
            let model: MLModel
            do {
                model = try MLModel(contentsOf: compiledURL, configuration: config)
            } catch {
                if computeUnitsOverride == nil && name == "StereoCardSeg" {
                    let fallbackCfg = MLModelConfiguration()
                    fallbackCfg.computeUnits = .all
                    model = try MLModel(contentsOf: compiledURL, configuration: fallbackCfg)
                } else {
                    throw error
                }
            }
            cache = model
            return model
        } catch {
            return nil
        }
    }

    func resolveModelURL(name: String) -> URL? {
        if let u = Bundle.main.url(forResource: name, withExtension: "mlmodelc") {
            return u
        }
        if let u = Bundle.main.url(forResource: name, withExtension: "mlpackage") {
            return u
        }
        #if SWIFT_PACKAGE
        if let u = Bundle.safeViewStereoModule?.url(forResource: name, withExtension: "mlmodelc") {
            return u
        }
        if let u = Bundle.safeViewStereoModule?.url(forResource: name, withExtension: "mlpackage") {
            return u
        }
        #endif
        if let located = StudioModelLocator.locateExistingItem(
            relativeSubpath: "Models/\(name).mlmodelc",
            preferredAppFolder: "ViewStereo"
        ) ?? StudioModelLocator.locateExistingItem(
            relativeSubpath: "Models/\(name).mlmodelc",
            preferredAppFolder: "StereoWindow"
        ) {
            return located.url
        }
        if let located = StudioModelLocator.locateExistingItem(
            relativeSubpath: "Models/\(name).mlpackage",
            preferredAppFolder: "ViewStereo"
        ) ?? StudioModelLocator.locateExistingItem(
            relativeSubpath: "Models/\(name).mlpackage",
            preferredAppFolder: "StereoWindow"
        ) {
            return located.url
        }
        return nil
    }

    /// セグメンテーション推論（U-Net / SAM / MountAnalyzer）用に下部コーナーの鮮烈な赤色透かしスタンプを周囲背景で補間無害化する。
    /// 1870s 朱赤・オレンジ台紙の誤爆を防ぐため、上半分台紙代表色との差・下部コーナー限定・面積上限 (4.5%) を厳格に検査し、
    /// かつ元の `rgb` 自体は一切変更せず推論専用コピーを返す。
    func neutralizeRedWatermarkForSegmentation(
        rgb: [UInt8],
        width w: Int,
        height h: Int,
        fallbackCGImage: CGImage
    ) -> (rgb: [UInt8], cgImage: CGImage) {
        let pixelCount = w * h
        guard w >= 32, h >= 32, rgb.count >= pixelCount * 3 else {
            return (rgb, fallbackCGImage)
        }

        // 上半分（スタンプのない左右台紙帯 y∈[15%..45%], x∈[4%..9%]∪[91%..96%]）から台紙代表色をサンプリング
        var cardRs: [Double] = [], cardGs: [Double] = [], cardBs: [Double] = []
        let mY0 = Int(Double(h) * 0.15), mY1 = Int(Double(h) * 0.45)
        let mLX0 = Int(Double(w) * 0.04), mLX1 = Int(Double(w) * 0.09)
        let mRX0 = Int(Double(w) * 0.91), mRX1 = Int(Double(w) * 0.96)
        let mStepY = max(1, (mY1 - mY0) / 16)
        let mStepX = max(1, (mLX1 - mLX0) / 8)
        rgb.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            var y = mY0
            while y < mY1 {
                for (xa, xb) in [(mLX0, mLX1), (mRX0, mRX1)] {
                    var x = xa
                    while x < xb {
                        let i = (y * w + x) * 3
                        let r = Double(base[i]), g = Double(base[i + 1]), b = Double(base[i + 2])
                        let luma = (r + g + b) / 3.0
                        if luma > 25.0 && luma < 242.0 {
                            cardRs.append(r); cardGs.append(g); cardBs.append(b)
                        }
                        x += mStepX
                    }
                }
                y += mStepY
            }
        }
        let hasMarginCard: Bool
        let cardRef: (r: Double, g: Double, b: Double)
        if cardRs.count >= 12 {
            cardRs.sort(); cardGs.sort(); cardBs.sort()
            let mid = cardRs.count / 2
            cardRef = (cardRs[mid], cardGs[mid], cardBs[mid])
            hasMarginCard = true
        } else {
            cardRef = (0, 0, 0)
            hasMarginCard = false
        }

        var isRed = [Bool](repeating: false, count: pixelCount)
        var redCount = 0
        let yMin = h / 2
        let xLeftMax = (w * 32) / 100
        let xRightMin = (w * 68) / 100

        rgb.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for y in yMin..<h {
                let row = y * w
                for x in 0..<w {
                    guard x <= xLeftMax || x >= xRightMin else { continue }
                    let idx = row + x
                    let off = idx * 3
                    let r = Int(base[off]), g = Int(base[off + 1]), b = Int(base[off + 2])
                    guard r >= 125 && (r - max(g, b)) >= 32 && r * 4 >= g * 5 else { continue }
                    if hasMarginCard {
                        let dCard = max(abs(Double(r) - cardRef.r), max(abs(Double(g) - cardRef.g), abs(Double(b) - cardRef.b)))
                        if dCard < 42.0 { continue }
                    }
                    isRed[idx] = true
                    redCount += 1
                }
            }
        }
        guard redCount >= 16, Double(redCount) <= Double(pixelCount) * 0.045 else {
            return (rgb, fallbackCGImage)
        }

        // 2px 膨張させて赤縁アンチエイリアスも確実に覆う
        var mask = isRed
        for y in 0..<h {
            let row = y * w
            for x in 0..<w where isRed[row + x] {
                let y0 = max(0, y - 2), y1 = min(h - 1, y + 2)
                let x0 = max(0, x - 2), x1 = min(w - 1, x + 2)
                for yy in y0...y1 {
                    let rOff = yy * w
                    for xx in x0...x1 {
                        mask[rOff + xx] = true
                    }
                }
            }
        }

        var cleaned = rgb
        cleaned.withUnsafeMutableBufferPointer { dstPtr in
            rgb.withUnsafeBufferPointer { srcPtr in
                guard let dst = dstPtr.baseAddress, let src = srcPtr.baseAddress else { return }
                let searchMax = max(12, min(w, h) / 14)
                for y in 0..<h {
                    let row = y * w
                    for x in 0..<w where mask[row + x] {
                        var sumR = 0, sumG = 0, sumB = 0, hits = 0
                        // 左右外方向および上下方向から直近の非赤画素を収集
                        let dirs = [(1, 0), (-1, 0), (0, -1), (0, 1)]
                        for (dx, dy) in dirs {
                            var step = 1
                            while step <= searchMax {
                                let nx = x + dx * step
                                let ny = y + dy * step
                                if nx < 0 || nx >= w || ny < 0 || ny >= h { break }
                                if !mask[ny * w + nx] {
                                    let idx = (ny * w + nx) * 3
                                    sumR += Int(src[idx])
                                    sumG += Int(src[idx + 1])
                                    sumB += Int(src[idx + 2])
                                    hits += 1
                                    break
                                }
                                step += 1
                            }
                        }
                        if hits > 0 {
                            let di = (row + x) * 3
                            dst[di]     = UInt8(sumR / hits)
                            dst[di + 1] = UInt8(sumG / hits)
                            dst[di + 2] = UInt8(sumB / hits)
                        }
                    }
                }
            }
        }
        let cleanedCG = makeCGImage(from: cleaned, width: w, height: h) ?? fallbackCGImage
        return (cleaned, cleanedCG)
    }

    /// Core ML でステレオカード画像をセグメンテーションし、左右写真ペアと値型コンテキストを原子的に返す
    func extractPhotoPairWithContext(
        from inputRGB: [UInt8],
        width inputImgW: Int,
        height inputImgH: Int,
        mode: StereoCardCropper.ExtractionMode
    ) -> SegmentationResult? {
        let outcome = extractPhotoPairOutcome(from: inputRGB, width: inputImgW, height: inputImgH, mode: mode)
        guard let crop = outcome.crop else { return nil }
        return SegmentationResult(crop: crop, context: outcome.context)
    }

    /// 抽出失敗時も含めゲートレポート等の値型コンテキストを原子的に返す評価・回帰向けエントリポイント
    func extractPhotoPairOutcome(
        from inputRGB: [UInt8],
        width inputImgW: Int,
        height inputImgH: Int,
        mode: StereoCardCropper.ExtractionMode
    ) -> (crop: StereoCardCropper.CropResult?, context: SegmentationContext) {
        extractionLock.lock()
        defer { extractionLock.unlock() }
        resetCurrentContextLocked()
        let crop = extractPhotoPairBody(from: inputRGB, width: inputImgW, height: inputImgH, mode: mode)
        let snapshot = snapshotCurrentContextLocked()
        return (crop, snapshot)
    }

    /// Core ML でステレオカード画像をセグメンテーションし、左右写真ペアを切り出す（後方互換ラッパー）
    func extractPhotoPair(
        from inputRGB: [UInt8],
        width inputImgW: Int,
        height inputImgH: Int,
        mode: StereoCardCropper.ExtractionMode
    ) -> StereoCardCropper.CropResult? {
        extractPhotoPairWithContext(from: inputRGB, width: inputImgW, height: inputImgH, mode: mode)?.crop
    }

    private func extractPhotoPairBody(
        from inputRGB: [UInt8],
        width inputImgW: Int,
        height inputImgH: Int,
        mode: StereoCardCropper.ExtractionMode
    ) -> StereoCardCropper.CropResult? {
        guard inputImgW >= 64, inputImgH >= 32, inputRGB.count >= inputImgW * inputImgH * 3,
              let model = loadModel(name: "StereoCardSeg", cache: &cachedModel),
              let rawCGImage = makeCGImage(from: inputRGB, width: inputImgW, height: inputImgH) else {
            return nil
        }

        // Stage 0 を含む 3段階カスケード解析は常に無加工の rawCGImage / inputRGB で 1 回だけ実行し、元画素を 100% 保持
        let mountAnalysis = StereoCardMountAnalyzer.analyze(cgImage: rawCGImage, rgb: inputRGB)
        lock.lock()
        latestDeskewResult = mountAnalysis?.deskew
        lock.unlock()
        let rgb: [UInt8]
        let baseCGImage: CGImage
        let width: Int
        let height: Int
        if let deskew = mountAnalysis?.deskew, deskew.hasScanMargin,
           deskew.width >= 64, deskew.height >= 32,
           deskew.deskewedRGB.count >= deskew.width * deskew.height * 3 {
            rgb = deskew.deskewedRGB
            width = deskew.width
            height = deskew.height
            baseCGImage = deskew.deskewedImage
        } else {
            rgb = inputRGB
            width = inputImgW
            height = inputImgH
            baseCGImage = rawCGImage
        }
        let tPipelineStart = CFAbsoluteTimeGetCurrent()

        if StereoCardSAM3Fallback.shared.segmentationMode == .primary && StereoCardSAM3Fallback.shared.isAvailable {
            let cleanSAM = neutralizeRedWatermarkForSegmentation(
                rgb: rgb, width: width, height: height, fallbackCGImage: baseCGImage
            )
            if let sam3 = StereoCardSAM3Fallback.shared.detectStereoPair(cgImage: cleanSAM.cgImage),
               sam3.scoreL >= 0.60, sam3.scoreR >= 0.60 {
                let sam3Crop = finalizeExtractedPair(
                    rgb: rgb,
                    segRGB: cleanSAM.rgb,
                    width: width,
                    height: height,
                    finalMaskL: sam3.maskL,
                    finalMaskR: sam3.maskR,
                    probL: sam3.probL,
                    probR: sam3.probR,
                    mw: sam3.width,
                    mh: sam3.height,
                    mountAnalysis: mountAnalysis,
                    mode: mode
                )
                let totMs = (CFAbsoluteTimeGetCurrent() - tPipelineStart) * 1000.0
                let dummyTier1 = SegV3Tier1Metrics(
                    passed: true, reasons: ["SAM3Primary"],
                    areaLPct: 0, areaRPct: 0, lrSymmetry: 1,
                    fragL: 0, fragR: 0, xOverlapRatio: 0, yDiffRatio: 0,
                    solidityL: 1, solidityR: 1, aspectRealL: 1, aspectRealR: 1,
                    cxOrderValid: true
                )
                let dummyTier2 = SegV3Tier2Metrics(
                    status: .pass, reasons: ["SAM3Primary"],
                    coreConfidence: (sam3.scoreL + sam3.scoreR) * 0.5,
                    boundaryLow75Ratio: 0, boundaryMargin35Ratio: 0,
                    boundaryNormEntropy: 0, lrConfusionRatio: 0
                )
                let rep = SegV3GateReport(
                    modelVersion: "sam3",
                    decision: .pass,
                    usedSAM2Fallback: false,
                    usedSAM3Fallback: true,
                    v3InferenceMs: 0,
                    totalElapsedMs: totMs,
                    tier1: dummyTier1,
                    tier2: dummyTier2,
                    tier3: nil
                )
                lock.lock()
                _latestGateReport = rep
                lock.unlock()
                NSLog("[StereoCardSegV3] decision=Pass sam3_primary=1 tot=%.1fms (scoreL=%.3f, scoreR=%.3f)",
                      totMs, sam3.scoreL, sam3.scoreR)
                return sam3Crop
            }
        }

        do {
            var pixelBuffer: CVPixelBuffer?
            let attrs: [CFString: Any] = [
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true
            ]
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                inputWidth,
                inputHeight,
                kCVPixelFormatType_32BGRA,
                attrs as CFDictionary,
                &pixelBuffer
            )
            guard status == kCVReturnSuccess, let pb = pixelBuffer else {
                return nil
            }
            CVPixelBufferLockBaseAddress(pb, [])
            if let pxData = CVPixelBufferGetBaseAddress(pb) {
                let colorSpace = CGColorSpaceCreateDeviceRGB()
                let bpr = CVPixelBufferGetBytesPerRow(pb)
                if let ctx = CGContext(
                    data: pxData,
                    width: inputWidth,
                    height: inputHeight,
                    bitsPerComponent: 8,
                    bytesPerRow: bpr,
                    space: colorSpace,
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
                ) {
                    ctx.interpolationQuality = .high
                    // v3 は赤スタンプ未中和の原画ドメインで学習済みのため baseCGImage をそのまま入力
                    ctx.draw(baseCGImage, in: CGRect(x: 0, y: 0, width: inputWidth, height: inputHeight))
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            let tModelStart = CFAbsoluteTimeGetCurrent()
            let inputFeature = MLFeatureValue(pixelBuffer: pb)
            let provider = try MLDictionaryFeatureProvider(dictionary: ["image": inputFeature])
            let output = try model.prediction(from: provider)
            guard let logits = output.featureValue(for: "logits")?.multiArrayValue else {
                return nil
            }
            let v3InferMs = (CFAbsoluteTimeGetCurrent() - tModelStart) * 1000.0

            let H = inputHeight
            let W = inputWidth
            let cCount = logits.shape.count >= 2 ? logits.shape[1].intValue : 2
            let strideC = logits.strides[1].intValue
            let strideY = logits.strides[2].intValue
            let strideX = logits.strides[3].intValue
            let isFloat16 = (logits.dataType == .float16)

            // Phase 2-5: v3 3クラス (0=Bg, 1=Left, 2=Right) + 3層フォールバックゲート
            if cCount >= 3 {
                let count = W * H
                var probBg = [Float](repeating: 0, count: count)
                var probL = [Float](repeating: 0, count: count)
                var probR = [Float](repeating: 0, count: count)
                var predClass = [UInt8](repeating: 0, count: count)

                if isFloat16 {
                    let ptr16 = logits.dataPointer.assumingMemoryBound(to: Float16.self)
                    for y in 0..<H {
                        let yOff = y * strideY
                        let row = y * W
                        for x in 0..<W {
                            let base = yOff + x * strideX
                            let v0 = Float(ptr16[base])
                            let v1 = Float(ptr16[base + strideC])
                            let v2 = Float(ptr16[base + strideC * 2])
                            let m = max(v0, max(v1, v2))
                            let e0 = expf(v0 - m), e1 = expf(v1 - m), e2 = expf(v2 - m)
                            let inv = 1.0 / max(1e-7, e0 + e1 + e2)
                            let p0 = e0 * inv, p1 = e1 * inv, p2 = e2 * inv
                            let idx = row + x
                            probBg[idx] = p0
                            probL[idx] = p1
                            probR[idx] = p2
                            if p1 >= p0 && p1 >= p2 {
                                predClass[idx] = 1
                            } else if p2 >= p0 && p2 >= p1 {
                                predClass[idx] = 2
                            } else {
                                predClass[idx] = 0
                            }
                        }
                    }
                } else {
                    let ptr32 = logits.dataPointer.assumingMemoryBound(to: Float.self)
                    for y in 0..<H {
                        let yOff = y * strideY
                        let row = y * W
                        for x in 0..<W {
                            let base = yOff + x * strideX
                            let v0 = ptr32[base]
                            let v1 = ptr32[base + strideC]
                            let v2 = ptr32[base + strideC * 2]
                            let m = max(v0, max(v1, v2))
                            let e0 = expf(v0 - m), e1 = expf(v1 - m), e2 = expf(v2 - m)
                            let inv = 1.0 / max(1e-7, e0 + e1 + e2)
                            let p0 = e0 * inv, p1 = e1 * inv, p2 = e2 * inv
                            let idx = row + x
                            probBg[idx] = p0
                            probL[idx] = p1
                            probR[idx] = p2
                            if p1 >= p0 && p1 >= p2 {
                                predClass[idx] = 1
                            } else if p2 >= p0 && p2 >= p1 {
                                predClass[idx] = 2
                            } else {
                                predClass[idx] = 0
                            }
                        }
                    }
                }

                let raw = StereoCardSegV3Gate.parseRawPrediction(
                    probBg: probBg, probL: probL, probR: probR, predClass: predClass, width: W, height: H
                )
                let tier1 = StereoCardSegV3Gate.evaluateTier1(raw: raw, origWidth: width, origHeight: height)
                let tier2 = StereoCardSegV3Gate.evaluateTier2(raw: raw)

                func runSAM2Fallback(tier3Metrics: SegV3Tier3Metrics?) -> StereoCardCropper.CropResult? {
                    let cleanSAM = neutralizeRedWatermarkForSegmentation(
                        rgb: rgb, width: width, height: height, fallbackCGImage: baseCGImage
                    )
                    var hints = StereoCardSegV3Gate.buildSAMSeedHints(from: raw)
                    var probPhotoV3 = [Float](repeating: 0, count: count)
                    for i in 0..<count {
                        probPhotoV3[i] = max(raw.probL[i], raw.probR[i])
                    }
                    var roughBoxL = hints.coreBoxL ?? raw.boxL
                    var roughBoxR = hints.coreBoxR ?? raw.boxR
                    if tier1.passed && (hints.coreBoxL == nil || hints.coreBoxR == nil) {
                        syncRoughBoundsY(rgb: cleanSAM.rgb, srcW: width, srcH: height, boxL: &roughBoxL, boxR: &roughBoxR, maskW: W, maskH: H)
                    }

                    lock.lock()
                    let fbCardLuma = latestCardLuma
                    lock.unlock()
                    let preLx0 = max(0, roughBoxL.minX * width / W)
                    let preLy0 = max(0, roughBoxL.minY * height / H)
                    let preLy1 = min(height, (roughBoxL.maxY + 1) * height / H)
                    let preRx1 = min(width, (roughBoxR.maxX + 1) * width / W)
                    let preRy0 = max(0, roughBoxR.minY * height / H)
                    let preRy1 = min(height, (roughBoxR.maxY + 1) * height / H)
                    let prelimRGB = Self.sampleLocalCardRGB(
                        rgb: cleanSAM.rgb, srcW: width, srcH: height,
                        yTop: min(preLy0, preRy0), yBot: max(preLy1, preRy1),
                        xLeft: preLx0, xRight: preRx1,
                        fallbackLuma: fbCardLuma
                    )

                    // 高信頼 Stage 1 外周連結台紙バリアが粗バウンディングボックス下端に深く侵入している場合、
                    // SAM 2.1 プロンプト Box の過剰膨張を防ぎ、連結バリア内の安全負点を補強する
                    if tier1.passed,
                       let barrier = mountAnalysis?.barrier,
                       barrier.model.confidence >= 0.40,
                       let cRGB = prelimRGB,
                       cleanSAM.rgb.count >= width * height * 3 {
                        func trimRoughBottomByBarrier(_ box: inout IntBox, isRight: Bool) {
                            let bhMask = box.maxY - box.minY + 1
                            let bwMask = box.maxX - box.minX + 1
                            guard bhMask >= 24, bwMask >= 16 else { return }
                            let origMaxY = box.maxY
                            let limitMaskY = max(box.minY + bhMask / 2, box.maxY - max(4, Int(Double(H) * 0.25)))
                            let x0Orig = max(0, box.minX * width / W)
                            let x1Orig = min(width, (box.maxX + 1) * width / W)
                            var my = box.maxY
                            while my > limitMaskY {
                                let sy = min(height - 2, max(0, (my * height + height / 2) / H))
                                if Self.isPureMountBarrierRow(
                                    rgb: cleanSAM.rgb, width: width, height: height,
                                    y: sy, x0: x0Orig, x1: x1Orig, isRightSide: isRight,
                                    scanningFromTop: false, cardRGB: cRGB, barrier: barrier,
                                    minConnRatio: 0.45, minRowConnRatio: 0.20
                                ) {
                                    my -= 1
                                } else {
                                    break
                                }
                            }
                            if origMaxY - my >= 3 && my > box.minY + 16 {
                                box.maxY = my
                                let negX = (box.minX + box.maxX) / 2
                                let negY = min(H - 1, my + 5)
                                let nNx = Double(negX) / Double(max(1, W - 1))
                                let nNy = Double(negY) / Double(max(1, H - 1))
                                if barrier.isConnectedBarrierAt(normX: nNx, normY: nNy) {
                                    let tooClose = hints.bgNegPoints.contains { abs($0.x - negX) < 12 && abs($0.y - negY) < 12 }
                                    if !tooClose {
                                        hints.bgNegPoints.append((x: negX, y: negY))
                                    }
                                }
                            }
                        }
                        trimRoughBottomByBarrier(&roughBoxL, isRight: false)
                        trimRoughBottomByBarrier(&roughBoxR, isRight: true)
                    }

                    var finalMaskL = raw.ccMaskL
                    var finalMaskR = raw.ccMaskR
                    var finalProbL: [Float]? = raw.probL
                    var finalProbR: [Float]? = raw.probR
                    var mw = W, mh = H
                    var sam2Applied = false
                    var sam3Applied = false

                    // Tier1 不合格（U-Net 粗ボックスが信頼できない重度失敗）時は、ボックス不要の SAM 3 を優先試行
                    if !tier1.passed,
                       StereoCardSAM3Fallback.shared.isAutoFallbackEnabled,
                       StereoCardSAM3Fallback.shared.isAvailable,
                       let sam3 = StereoCardSAM3Fallback.shared.detectStereoPair(cgImage: cleanSAM.cgImage) {
                        finalMaskL = sam3.maskL
                        finalMaskR = sam3.maskR
                        finalProbL = sam3.probL
                        finalProbR = sam3.probR
                        mw = sam3.width
                        mh = sam3.height
                        sam3Applied = true
                    }

                    if !sam3Applied {
                        if let refined = refineWithSAM21Tiny(
                            cgImage: cleanSAM.cgImage,
                            rgb: cleanSAM.rgb,
                            cardRGB: prelimRGB,
                            barrier: mountAnalysis?.barrier,
                            srcW: width,
                            srcH: height,
                            boxL: roughBoxL,
                            boxR: roughBoxR,
                            refMaskL: raw.ccMaskL,
                            refMaskR: raw.ccMaskR,
                            probPhoto: probPhotoV3,
                            splitX: raw.splitX,
                            refW: W,
                            refH: H,
                            v3SeedHints: hints
                        ) {
                            finalMaskL = refined.maskL
                            finalMaskR = refined.maskR
                            finalProbL = refined.probL
                            finalProbR = refined.probR
                            mw = refined.w
                            mh = refined.h
                            sam2Applied = true
                        } else if StereoCardSAM3Fallback.shared.isAutoFallbackEnabled,
                                  StereoCardSAM3Fallback.shared.isAvailable,
                                  let sam3 = StereoCardSAM3Fallback.shared.detectStereoPair(cgImage: cleanSAM.cgImage) {
                            finalMaskL = sam3.maskL
                            finalMaskR = sam3.maskR
                            finalProbL = sam3.probL
                            finalProbR = sam3.probR
                            mw = sam3.width
                            mh = sam3.height
                            sam3Applied = true
                        }
                    }

                    let samCrop = finalizeExtractedPair(
                        rgb: rgb,
                        segRGB: cleanSAM.rgb,
                        width: width,
                        height: height,
                        finalMaskL: finalMaskL,
                        finalMaskR: finalMaskR,
                        probL: finalProbL,
                        probR: finalProbR,
                        mw: mw,
                        mh: mh,
                        mountAnalysis: mountAnalysis,
                        mode: mode
                    )
                    let totMs = (CFAbsoluteTimeGetCurrent() - tPipelineStart) * 1000.0
                    let rep = SegV3GateReport(
                        modelVersion: "v3",
                        decision: .fallback,
                        usedSAM2Fallback: sam2Applied,
                        usedSAM3Fallback: sam3Applied,
                        v3InferenceMs: v3InferMs,
                        totalElapsedMs: totMs,
                        tier1: tier1,
                        tier2: tier2,
                        tier3: tier3Metrics
                    )
                    lock.lock()
                    _latestGateReport = rep
                    lock.unlock()
                    NSLog("[StereoCardSegV3] decision=Fallback sam2=%d sam3=%d v3=%.2fms tot=%.1fms T1=%d(%@) T2=%@(%@) T3=%@",
                          sam2Applied ? 1 : 0, sam3Applied ? 1 : 0,
                          v3InferMs, totMs, tier1.passed ? 1 : 0, tier1.reasons.joined(separator: ";"),
                          tier2.status.rawValue, tier2.reasons.joined(separator: ";"),
                          tier3Metrics?.reasons.joined(separator: ";") ?? "-")
                    return samCrop
                }

                if !tier1.passed || tier2.status == .fallback {
                    return runSAM2Fallback(tier3Metrics: nil)
                }

                // Pass / SoftWarn: SAM 2.1 をスキップして高速フィッティング + GPU 仕上げを実行し、第 3 層で整合性検証
                if let fastCrop = finalizeExtractedPair(
                    rgb: rgb,
                    segRGB: rgb,
                    width: width,
                    height: height,
                    finalMaskL: raw.ccMaskL,
                    finalMaskR: raw.ccMaskR,
                    probL: raw.probL,
                    probR: raw.probR,
                    mw: W,
                    mh: H,
                    mountAnalysis: mountAnalysis,
                    mode: mode
                ) {
                    let postSnapshot = snapshotCurrentContextLocked()
                    if let postCtx = postSnapshot.mountContext,
                       let postAlphas = postSnapshot.fullCardAlphas {
                        let prelimTuple: (r: Double, g: Double, b: Double) = (
                            Double(postCtx.sampledCardRGB.r),
                            Double(postCtx.sampledCardRGB.g),
                            Double(postCtx.sampledCardRGB.b)
                        )
                        let tier3 = StereoCardSegV3Gate.evaluateTier3(
                            raw: raw,
                            refinedAlphaL: postAlphas.left,
                            refinedAlphaR: postAlphas.right,
                            cardRGB: postCtx.cardRGB,
                            cardW: postCtx.cardWidth,
                            cardH: postCtx.cardHeight,
                            prelimCardRGB: prelimTuple,
                            tier2: tier2
                        )
                        if tier3.passed {
                            let finalDecision: SegV3GateDecision = (tier2.status == .softWarn) ? .softWarn : .pass
                            let totMs = (CFAbsoluteTimeGetCurrent() - tPipelineStart) * 1000.0
                            let rep = SegV3GateReport(
                                modelVersion: "v3",
                                decision: finalDecision,
                                usedSAM2Fallback: false,
                                usedSAM3Fallback: false,
                                v3InferenceMs: v3InferMs,
                                totalElapsedMs: totMs,
                                tier1: tier1,
                                tier2: tier2,
                                tier3: tier3
                            )
                            lock.lock()
                            _latestGateReport = rep
                            lock.unlock()
                            NSLog("[StereoCardSegV3] decision=%@ sam2=0 v3=%.2fms tot=%.1fms core=%.3f b75=%.1f%% ent=%.3f iou=(%.2f,%.2f) edge=(avg=%.2f,worst=%.2f[%@])",
                                  finalDecision.rawValue, v3InferMs, totMs,
                                  tier2.coreConfidence, tier2.boundaryLow75Ratio * 100.0, tier2.boundaryNormEntropy,
                                  tier3.postIoUL, tier3.postIoUR, tier3.overallEdgeSupport, tier3.worstEdgeSupport, tier3.worstEdgeName)
                            return fastCrop
                        } else {
                            return runSAM2Fallback(tier3Metrics: tier3)
                        }
                    } else {
                        return runSAM2Fallback(tier3Metrics: nil)
                    }
                } else {
                    return runSAM2Fallback(tier3Metrics: nil)
                }
            }

            // 後方互換 (2クラス v2 モデル): 赤スタンプ中和版 rgb/cgImage を遅延生成
            let cleanDeskew = neutralizeRedWatermarkForSegmentation(
                rgb: rgb, width: width, height: height, fallbackCGImage: baseCGImage
            )
            let segRGB = cleanDeskew.rgb
            let cgImage = cleanDeskew.cgImage

            // logits shape: [1, 2, H=256, W=512] (0=Card/Bg, 1=Photo)
            var probPhoto = [Float](repeating: 0, count: W * H)

            if isFloat16 {
                let ptr16 = logits.dataPointer.assumingMemoryBound(to: Float16.self)
                for y in 0..<H {
                    let yOff = y * strideY
                    for x in 0..<W {
                        let base = yOff + x * strideX
                        let v0 = Float(ptr16[base])
                        let v1 = Float(ptr16[base + strideC])
                        let m = max(v0, v1)
                        let e0 = expf(v0 - m), e1 = expf(v1 - m)
                        probPhoto[y * W + x] = e1 / (e0 + e1)
                    }
                }
            } else {
                let ptr32 = logits.dataPointer.assumingMemoryBound(to: Float.self)
                for y in 0..<H {
                    let yOff = y * strideY
                    for x in 0..<W {
                        let base = yOff + x * strideX
                        let v0 = ptr32[base]
                        let v1 = ptr32[base + strideC]
                        let m = max(v0, v1)
                        let e0 = expf(v0 - m), e1 = expf(v1 - m)
                        probPhoto[y * W + x] = e1 / (e0 + e1)
                    }
                }
            }

            // Stage 1 外周連結台紙バリアによる強制 0 マスク（安全策3: 外周・中央連結領域のみをマスクし、月写真の宇宙空間など内部の平坦領域を保護）
            if let barrier = mountAnalysis?.barrier, barrier.model.confidence >= 0.25 {
                for y in 0..<H {
                    let ny = Double(y) / Double(max(1, H - 1))
                    let row = y * W
                    for x in 0..<W {
                        let nx = Double(x) / Double(max(1, W - 1))
                        if barrier.isConnectedBarrierAt(normX: nx, normY: ny) {
                            probPhoto[row + x] = 0.0
                        }
                    }
                }
            }

            // 中央付近 x ∈ [40%..60%] で写真確率の列平均が最小になる列を左右セパレータとして検出
            let c0 = Int(Double(W) * 0.40)
            let c1 = Int(Double(W) * 0.60)
            var splitX = W / 2
            var bestColMean = Float.greatestFiniteMagnitude
            var colMeans = [Float](repeating: 0.0, count: W)
            for x in 0..<W {
                var sum: Float = 0
                for y in 0..<H {
                    sum += probPhoto[y * W + x]
                }
                let mean = sum / Float(H)
                colMeans[x] = mean
                if x >= c0 && x < c1 && mean < bestColMean {
                    bestColMean = mean
                    splitX = x
                }
            }

            // ゼロギャップ・細線セパレータ・左右非対称マージン密着カード対策:
            // U-Netの確率谷が浅い（bestColMean >= 0.60）場合、または谷が幾何中心からズレた対称継ぎ目がある場合に物理垂直境界線へスナップ
            if (bestColMean >= 0.60 || bestColMean >= 0.12), width >= 64, height >= 64, rgb.count >= width * height * 3 {
                let sy0 = Int(Double(height) * 0.22)
                let sy1 = max(sy0 + 8, Int(Double(height) * 0.78))
                let stepY = max(1, (sy1 - sy0) / 48)
                var sampleCount = 0
                var yCheck = sy0
                while yCheck < sy1 { sampleCount += 1; yCheck += stepY }

                if sampleCount >= 8 {
                    func evalSeamColumn(_ ux: Int) -> (bestContrast: Double, physAtBestContrast: Double, bestPhys: Double, contrastAtBestPhys: Double) {
                        var bestC = 0.0, physAtC = 0.0
                        var bestP = 0.0, contrastAtP = 0.0
                        rgb.withUnsafeBufferPointer { ptr in
                            guard let base = ptr.baseAddress else { return }
                            func lumaAt(_ px: Int, _ py: Int) -> Double {
                                let cx = min(width - 1, max(0, px))
                                let i = (py * width + cx) * 3
                                return (Double(base[i]) + Double(base[i + 1]) + Double(base[i + 2])) / 3.0
                            }
                            let sxA = max(3, min(width - 4, ux * width / W))
                            let sxB = max(sxA + 1, min(width - 3, (ux + 1) * width / W))
                            for sx in sxA..<sxB {
                                var sumContrast = 0.0
                                var sumVertDiff = 0.0
                                var sumL = 0.0
                                var lumas: [Double] = []
                                lumas.reserveCapacity(sampleCount)

                                var y = sy0
                                var prevL: Double? = nil
                                while y < sy1 {
                                    let lc = lumaAt(sx, y)
                                    let lL1 = lumaAt(sx - 1, y)
                                    let lR1 = lumaAt(sx + 1, y)
                                    let lL3 = lumaAt(sx - 3, y)
                                    let lR3 = lumaAt(sx + 3, y)
                                    // 細い仕切り線（暗線・明線）または左右画面間の急峻なステップの両方を捉える
                                    let thinContrast = abs(lc - 0.5 * (lL3 + lR3))
                                    let stepContrast = max(abs(lR1 - lL1), abs(lR3 - lL3) * 0.7)
                                    sumContrast += max(thinContrast, stepContrast)
                                    if let p = prevL {
                                        sumVertDiff += abs(lc - p)
                                    }
                                    prevL = lc
                                    sumL += lc
                                    lumas.append(lc)
                                    y += stepY
                                }

                                let avgContrast = sumContrast / Double(lumas.count)
                                let avgVertDiff = sumVertDiff / Double(max(1, lumas.count - 1))
                                let meanL = sumL / Double(lumas.count)
                                let consistentCnt = lumas.filter { abs($0 - meanL) <= 24.0 }.count
                                let consistentRatio = Double(consistentCnt) / Double(lumas.count)
                                let phys = (avgContrast / (avgVertDiff + 8.0)) * (0.4 + 0.6 * consistentRatio)

                                if avgContrast > bestC {
                                    bestC = avgContrast
                                    physAtC = phys
                                }
                                if phys > bestP {
                                    bestP = phys
                                    contrastAtP = avgContrast
                                }
                            }
                        }
                        return (bestC, physAtC, bestP, contrastAtP)
                    }

                    if bestColMean >= 0.60 {
                        let tight0 = max(c0, Int(Double(W) * 0.44))
                        let tight1 = min(c1, Int(Double(W) * 0.56))
                        if tight1 > tight0 + 2 {
                            var bestHybridScore = -1.0
                            var bestHybridX = splitX
                            var peakLineContrast = 0.0
                            let sigma = max(4.0, Double(W) * 0.045)

                            for x in tight0..<tight1 {
                                let res = evalSeamColumn(x)
                                let dx = Double(x - W / 2)
                                let centerPrior = exp(-(dx * dx) / (2.0 * sigma * sigma))
                                let probValley = max(0.0, 1.0 - Double(colMeans[x]))
                                let score = (res.bestPhys + probValley * 3.0) * centerPrior
                                if score > bestHybridScore {
                                    bestHybridScore = score
                                    bestHybridX = x
                                    peakLineContrast = res.contrastAtBestPhys
                                }
                            }

                            if peakLineContrast >= 4.0 || bestColMean >= 0.85 {
                                splitX = bestHybridX
                            }
                        }
                    } else if let outerL = (0..<W).first(where: { colMeans[$0] >= 0.35 }),
                              let outerR = (0..<W).reversed().first(where: { colMeans[$0] >= 0.35 }),
                              outerR > outerL + W / 3 {
                        // 左右非対称マージン＋密着カード向けの対称物理継ぎ目補正
                        let midU = (outerL + outerR) / 2
                        if abs(splitX - midU) >= 5 && midU >= c0 && midU < c1 {
                            var uNearC = 0.0
                            for ux in max(c0, splitX - 2)...min(c1 - 1, splitX + 2) {
                                uNearC = max(uNearC, evalSeamColumn(ux).bestContrast)
                            }
                            var midBestX = midU
                            var midBestC = 0.0
                            var midBestP = 0.0
                            for ux in max(c0, midU - 4)...min(c1 - 1, midU + 4) {
                                let res = evalSeamColumn(ux)
                                if res.bestContrast > midBestC {
                                    midBestC = res.bestContrast
                                    midBestP = res.physAtBestContrast
                                    midBestX = ux
                                }
                            }
                            if midBestC >= 40.0 && midBestP >= 1.20 && midBestC >= uNearC * 1.6 {
                                splitX = midBestX
                            }
                        }
                    }
                }
            }

            var rawMaskL = [Bool](repeating: false, count: W * H)
            var rawMaskR = [Bool](repeating: false, count: W * H)
            var probL = [Float](repeating: 0, count: W * H)
            var probR = [Float](repeating: 0, count: W * H)

            for y in 0..<H {
                for x in 0..<W {
                    let idx = y * W + x
                    let p = probPhoto[idx]
                    if x < splitX {
                        probL[idx] = p
                        if p >= 0.5 { rawMaskL[idx] = true }
                    } else {
                        probR[idx] = p
                        if p >= 0.5 { rawMaskR[idx] = true }
                    }
                }
            }

            // 孤立ノイズを除去し最大連結成分 + HV凸包で穴埋め
            let maskL = hvConvexFill(rawMaskL, w: W, h: H)
            let maskR = hvConvexFill(rawMaskR, w: W, h: H)
            let cntL = maskL.reduce(0) { $0 + ($1 ? 1 : 0) }
            let cntR = maskR.reduce(0) { $0 + ($1 ? 1 : 0) }

            // 台紙なし通常 SBS 画像等（左右領域がそれぞれ 10% 未満、または背景が 4% 未満）なら nil を返してフォールバック
            let total = Double(W * H)
            let ratioL = Double(cntL) / total
            let ratioR = Double(cntR) / total
            let ratioBg = 1.0 - ratioL - ratioR
            guard ratioL >= 0.10, ratioR >= 0.10, ratioBg >= 0.04 else {
                return nil
            }

            guard var roughBoxL = robustBoundingBox(mask: maskL, w: W, h: H),
                  var roughBoxR = robustBoundingBox(mask: maskR, w: W, h: H) else {
                return nil
            }
            // 台紙境界エッジへのスナップ + 帯域検証付き左右上下Y範囲同期
            refineVerticalBoundsInMask(rgb: segRGB, srcW: width, srcH: height, boxL: &roughBoxL, boxR: &roughBoxR, maskW: W, maskH: H)
            syncRoughBoundsY(rgb: segRGB, srcW: width, srcH: height, boxL: &roughBoxL, boxR: &roughBoxR, maskW: W, maskH: H)

            lock.lock()
            let prelimCardLuma = latestCardLuma
            lock.unlock()
            let preLx0 = max(0, roughBoxL.minX * width / W)
            let preLx1 = min(width, (roughBoxL.maxX + 1) * width / W)
            var preLy0 = max(0, roughBoxL.minY * height / H)
            let preLy1 = min(height, (roughBoxL.maxY + 1) * height / H)
            let preRx0 = max(0, roughBoxR.minX * width / W)
            let preRx1 = min(width, (roughBoxR.maxX + 1) * width / W)
            var preRy0 = max(0, roughBoxR.minY * height / H)
            let preRy1 = min(height, (roughBoxR.maxY + 1) * height / H)
            let prelimCardRGB = Self.sampleLocalCardRGB(
                rgb: segRGB, srcW: width, srcH: height,
                yTop: min(preLy0, preRy0), yBot: max(preLy1, preRy1),
                xLeft: preLx0, xRight: preRx1,
                fallbackLuma: prelimCardLuma
            )
            if let prelimCardRGB {
                let origPreLy0 = preLy0
                let origPreRy0 = preRy0
                Self.recoverOvercroppedTopEdgeRGB(
                    rgb: segRGB, srcW: width, srcH: height,
                    cLx0: preLx0, cLx1: preLx1, cLy0: &preLy0, cLy1: preLy1,
                    cRx0: preRx0, cRx1: preRx1, cRy0: &preRy0, cRy1: preRy1,
                    cardRGB: prelimCardRGB,
                    barrier: mountAnalysis?.barrier
                )
                if preLy0 < origPreLy0 {
                    roughBoxL.minY = min(roughBoxL.minY, max(0, preLy0 * H / height))
                }
                if preRy0 < origPreRy0 {
                    roughBoxR.minY = min(roughBoxR.minY, max(0, preRy0 * H / height))
                }
            }

            var finalMaskL = maskL
            var finalMaskR = maskR
            var finalProbL: [Float]? = nil
            var finalProbR: [Float]? = nil
            var mw = W
            var mh = H

            let refinedResult = refineWithSAM21Tiny(
                cgImage: cgImage,
                rgb: segRGB,
                cardRGB: prelimCardRGB,
                barrier: mountAnalysis?.barrier,
                srcW: width,
                srcH: height,
                boxL: roughBoxL,
                boxR: roughBoxR,
                refMaskL: maskL,
                refMaskR: maskR,
                probPhoto: probPhoto,
                splitX: splitX,
                refW: W,
                refH: H
            )

            if let refined = refinedResult {
                finalMaskL = refined.maskL
                finalMaskR = refined.maskR
                finalProbL = refined.probL
                finalProbR = refined.probR
                mw = refined.w
                mh = refined.h
            }

            return finalizeExtractedPair(
                rgb: rgb,
                segRGB: segRGB,
                width: width,
                height: height,
                finalMaskL: finalMaskL,
                finalMaskR: finalMaskR,
                probL: finalProbL,
                probR: finalProbR,
                mw: mw,
                mh: mh,
                mountAnalysis: mountAnalysis,
                mode: mode
            )
        } catch {
            return nil
        }
    }

}
