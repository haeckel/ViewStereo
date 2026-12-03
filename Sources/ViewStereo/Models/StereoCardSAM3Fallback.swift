import CoreGraphics
import CoreML
import Foundation
import StereoStudioCore

enum SAM3SegmentationMode: String, CaseIterable, Identifiable, Sendable {
    case fallback = "Auto (Fallback)"
    case primary = "SAM 3 First"
    case manualOnly = "Manual Only"

    var id: String { rawValue }
}

/// Core ML 版 SAM 3 (`heypatkay/solume-sam3-coreml`) を用いたステレオカード左右写真領域フォールバック検出器。
///
/// - Note: Neural Engine 併用 (`.all`) では初回コンパイルに数分〜十数分かかるため、
///   実測でロード約3.6秒・推論約2.0秒となる `.cpuAndGPU` を強制指定する。
/// - Note: モデルは巨大（約1.69GB）かつ SAM License のため、アプリ本体には同梱せず
///   `Application Support/ViewStereo/Models/`（`StudioModelLocator` 経由）に配置された場合のみ有効化する。
final class StereoCardSAM3Fallback: @unchecked Sendable {
    static let shared = StereoCardSAM3Fallback()

    static let autoFallbackDefaultsKey = "VS.useSAM3AutoFallback"
    static let modeDefaultsKey = "VS.sam3SegmentationMode"
    static let modelInputSize = 1008
    static let maskSize = 288
    private static let photoPromptTokens: [Int32] = [49406, 1125, 49407] // "<|startoftext|> photo </w> <|endoftext|>"

    struct PairMaskResult: Sendable {
        let maskL: [Bool]
        let maskR: [Bool]
        let probL: [Float]
        let probR: [Float]
        let width: Int
        let height: Int
        let scoreL: Double
        let scoreR: Double
        let elapsedMs: Double
    }

    private let lock = NSLock()
    private var cachedImageEncoder: MLModel?
    private var cachedTextEncoder: MLModel?
    private var cachedDetector: MLModel?
    private var cachedPhotoTextFeat: MLMultiArray?
    private var cachedPhotoTextMask: MLMultiArray?

    private init() {}

    /// SAM 3 の3モデルがすべて配置されているか
    var isAvailable: Bool {
        resolveModelURL(name: "SAM3ImageEncoder") != nil &&
        resolveModelURL(name: "SAM3TextEncoder") != nil &&
        resolveModelURL(name: "SAM3Detector") != nil
    }

    var segmentationMode: SAM3SegmentationMode {
        if let raw = UserDefaults.standard.string(forKey: Self.modeDefaultsKey),
           let mode = SAM3SegmentationMode(rawValue: raw) {
            return mode
        }
        if UserDefaults.standard.object(forKey: Self.autoFallbackDefaultsKey) != nil &&
           !UserDefaults.standard.bool(forKey: Self.autoFallbackDefaultsKey) {
            return .manualOnly
        }
        return .fallback
    }

    var isAutoFallbackEnabled: Bool {
        segmentationMode != .manualOnly
    }

    func invalidateCache() {
        lock.lock()
        cachedImageEncoder = nil
        cachedTextEncoder = nil
        cachedDetector = nil
        cachedPhotoTextFeat = nil
        cachedPhotoTextMask = nil
        lock.unlock()
    }

    /// ステレオカード画像から `"photo"` プロンプトで左右2枚の写真マスクを抽出する
    func detectStereoPair(cgImage: CGImage) -> PairMaskResult? {
        let tStart = CFAbsoluteTimeGetCurrent()
        guard let models = loadModelsIfNeeded() else { return nil }

        do {
            let imgFeat = try MLFeatureValue(
                cgImage: cgImage,
                pixelsWide: Self.modelInputSize,
                pixelsHigh: Self.modelInputSize,
                pixelFormatType: kCVPixelFormatType_32BGRA,
                options: nil
            )
            let imgIn = try MLDictionaryFeatureProvider(dictionary: ["image": imgFeat])
            let imgOut = try models.imageEncoder.prediction(from: imgIn)

            guard let fpn0 = imgOut.featureValue(for: "fpn0"),
                  let fpn1 = imgOut.featureValue(for: "fpn1"),
                  let fpn2 = imgOut.featureValue(for: "fpn2") else {
                return nil
            }

            let detIn = try MLDictionaryFeatureProvider(dictionary: [
                "fpn0": fpn0,
                "fpn1": fpn1,
                "fpn2": fpn2,
                "text": models.textFeat,
                "text_mask": models.textMask
            ])
            let detOut = try models.detector.prediction(from: detIn)

            guard let logitsArr = detOut.featureValue(for: "logits")?.multiArrayValue,
                  let presenceArr = detOut.featureValue(for: "presence")?.multiArrayValue,
                  let boxesArr = detOut.featureValue(for: "boxes")?.multiArrayValue,
                  let masksArr = detOut.featureValue(for: "masks")?.multiArrayValue else {
                return nil
            }

            let presenceProb = sigmoid(presenceArr[0].doubleValue)
            let numQueries = logitsArr.shape[1].intValue // 200
            let mh = Self.maskSize
            let mw = Self.maskSize
            let maskPixels = mw * mh

            struct Candidate {
                let index: Int
                let score: Double
                let x0: Double
                let y0: Double
                let x1: Double
                let y1: Double
                let centerX: Double
                let areaRatio: Double
                let mask: [Bool]
                let prob: [Float]
            }

            var leftCandidates: [Candidate] = []
            var rightCandidates: [Candidate] = []

            // クエリごとにスコアとバウンディングボックスを評価し、左右写真候補を絞る
            for q in 0..<numQueries {
                let logit = readFloat(logitsArr, flatIndex: q)
                let score = sigmoid(Double(logit)) * presenceProb
                guard score >= 0.30 else { continue }

                let bBase = q * 4
                let x0 = Double(readFloat(boxesArr, flatIndex: bBase + 0))
                let y0 = Double(readFloat(boxesArr, flatIndex: bBase + 1))
                let x1 = Double(readFloat(boxesArr, flatIndex: bBase + 2))
                let y1 = Double(readFloat(boxesArr, flatIndex: bBase + 3))
                let bw = x1 - x0
                let bh = y1 - y0

                // 台紙全体 (幅>0.6) や写真内の小さな額縁・装飾 (幅<0.22 or 高さ<0.35) を除外
                guard bw >= 0.22, bw <= 0.54, bh >= 0.35, bh <= 0.98 else { continue }

                var prob = [Float](repeating: 0, count: maskPixels)
                var mask = [Bool](repeating: false, count: maskPixels)
                var fgCount = 0
                let mBase = q * maskPixels
                for p in 0..<maskPixels {
                    let ml = readFloat(masksArr, flatIndex: mBase + p)
                    let mp = Float(sigmoid(Double(ml)))
                    prob[p] = mp
                    if mp > 0.5 {
                        mask[p] = true
                        fgCount += 1
                    }
                }

                let areaRatio = Double(fgCount) / Double(maskPixels)
                guard areaRatio >= 0.08, areaRatio <= 0.48 else { continue }

                let cx = (x0 + x1) * 0.5
                let cand = Candidate(
                    index: q,
                    score: score,
                    x0: x0, y0: y0, x1: x1, y1: y1,
                    centerX: cx,
                    areaRatio: areaRatio,
                    mask: mask,
                    prob: prob
                )
                if cx < 0.5 {
                    leftCandidates.append(cand)
                } else {
                    rightCandidates.append(cand)
                }
            }

            guard !leftCandidates.isEmpty, !rightCandidates.isEmpty else { return nil }

            // 左右のペアとして最も整合性が高い組み合わせを選択
            var bestPair: (left: Candidate, right: Candidate, pairScore: Double)?
            for lc in leftCandidates.prefix(6) {
                for rc in rightCandidates.prefix(6) {
                    // 左右が重なりすぎていないか
                    let interX0 = max(lc.x0, rc.x0)
                    let interX1 = min(lc.x1, rc.x1)
                    if interX1 > interX0 {
                        let overlapW = interX1 - interX0
                        let minW = min(lc.x1 - lc.x0, rc.x1 - rc.x0)
                        if overlapW > minW * 0.25 { continue }
                    }
                    // 高さと面積の対称性ボーナス
                    let hL = lc.y1 - lc.y0
                    let hR = rc.y1 - rc.y0
                    let hSim = min(hL, hR) / max(1e-6, max(hL, hR))
                    let aSim = min(lc.areaRatio, rc.areaRatio) / max(1e-6, max(lc.areaRatio, rc.areaRatio))
                    let pairScore = (lc.score + rc.score) * 0.5 * (0.6 + 0.2 * hSim + 0.2 * aSim)
                    if bestPair == nil || pairScore > bestPair!.pairScore {
                        bestPair = (lc, rc, pairScore)
                    }
                }
            }

            guard let chosen = bestPair else { return nil }
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - tStart) * 1000.0
            NSLog("[StereoCardSAM3Fallback] Detected pair in %.1fms (scoreL=%.3f, scoreR=%.3f)",
                  elapsedMs, chosen.left.score, chosen.right.score)

            return PairMaskResult(
                maskL: chosen.left.mask,
                maskR: chosen.right.mask,
                probL: chosen.left.prob,
                probR: chosen.right.prob,
                width: mw,
                height: mh,
                scoreL: chosen.left.score,
                scoreR: chosen.right.score,
                elapsedMs: elapsedMs
            )
        } catch {
            NSLog("[StereoCardSAM3Fallback] Prediction failed: %@", error.localizedDescription)
            return nil
        }
    }

    // MARK: - Model Loading & Helpers

    private struct LoadedBundle {
        let imageEncoder: MLModel
        let detector: MLModel
        let textFeat: MLMultiArray
        let textMask: MLMultiArray
    }

    private func loadModelsIfNeeded() -> LoadedBundle? {
        lock.lock()
        defer { lock.unlock() }

        if let img = cachedImageEncoder,
           let det = cachedDetector,
           let feat = cachedPhotoTextFeat,
           let mask = cachedPhotoTextMask {
            return LoadedBundle(imageEncoder: img, detector: det, textFeat: feat, textMask: mask)
        }

        guard let imgURL = resolveModelURL(name: "SAM3ImageEncoder"),
              let txtURL = resolveModelURL(name: "SAM3TextEncoder"),
              let detURL = resolveModelURL(name: "SAM3Detector") else {
            return nil
        }

        do {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = .cpuAndGPU

            let imgModel = try compileAndLoad(url: imgURL, config: cfg)
            let txtModel = try compileAndLoad(url: txtURL, config: cfg)
            let detModel = try compileAndLoad(url: detURL, config: cfg)

            let (ids, attnMask, textMaskF) = try makePhotoTextInputs()
            let txtIn = try MLDictionaryFeatureProvider(dictionary: [
                "input_ids": ids,
                "attention_mask": attnMask
            ])
            let txtOut = try txtModel.prediction(from: txtIn)
            guard let textFeat = txtOut.featureValue(for: "text")?.multiArrayValue else {
                return nil
            }

            cachedImageEncoder = imgModel
            cachedTextEncoder = txtModel
            cachedDetector = detModel
            cachedPhotoTextFeat = textFeat
            cachedPhotoTextMask = textMaskF

            return LoadedBundle(imageEncoder: imgModel, detector: detModel, textFeat: textFeat, textMask: textMaskF)
        } catch {
            NSLog("[StereoCardSAM3Fallback] Load failed: %@", error.localizedDescription)
            return nil
        }
    }

    private func compileAndLoad(url: URL, config: MLModelConfiguration) throws -> MLModel {
        let compiledURL: URL
        if url.pathExtension == "mlpackage" || url.pathExtension == "mlmodel" {
            compiledURL = try MLModel.compileModel(at: url)
        } else {
            compiledURL = url
        }
        return try MLModel(contentsOf: compiledURL, configuration: config)
    }

    private func makePhotoTextInputs() throws -> (MLMultiArray, MLMultiArray, MLMultiArray) {
        let ids = try MLMultiArray(shape: [1, 32], dataType: .int32)
        let attnMask = try MLMultiArray(shape: [1, 32], dataType: .int32)
        let textMaskF = try MLMultiArray(shape: [1, 32], dataType: .float32)

        let tokens = Self.photoPromptTokens
        for i in 0..<32 {
            ids[[0, NSNumber(value: i)]] = NSNumber(value: i < tokens.count ? tokens[i] : 49407)
            let valid: Int32 = i < tokens.count ? 1 : 0
            attnMask[[0, NSNumber(value: i)]] = NSNumber(value: valid)
            textMaskF[[0, NSNumber(value: i)]] = NSNumber(value: Float(valid))
        }
        return (ids, attnMask, textMaskF)
    }

    private func resolveModelURL(name: String) -> URL? {
        if let u = Bundle.main.url(forResource: name, withExtension: "mlmodelc") { return u }
        if let u = Bundle.main.url(forResource: name, withExtension: "mlpackage") { return u }
        #if SWIFT_PACKAGE
        if let u = Bundle.module.url(forResource: name, withExtension: "mlmodelc") { return u }
        if let u = Bundle.module.url(forResource: name, withExtension: "mlpackage") { return u }
        #endif
        if let located = StudioModelLocator.locateExistingItem(
            relativeSubpath: "Models/\(name).mlmodelc",
            preferredAppFolder: "ViewStereo"
        ) {
            return located.url
        }
        if let located = StudioModelLocator.locateExistingItem(
            relativeSubpath: "Models/\(name).mlpackage",
            preferredAppFolder: "ViewStereo"
        ) {
            return located.url
        }
        return nil
    }

    private func sigmoid(_ x: Double) -> Double {
        let clamped = min(50.0, max(-50.0, x))
        return 1.0 / (1.0 + exp(-clamped))
    }

    private func readFloat(_ arr: MLMultiArray, flatIndex: Int) -> Float {
        if arr.dataType == .float16 {
            return Float(arr.dataPointer.assumingMemoryBound(to: Float16.self)[flatIndex])
        } else {
            return arr.dataPointer.assumingMemoryBound(to: Float32.self)[flatIndex]
        }
    }
}

@MainActor
final class SAM3ModelDownloader: ObservableObject {
    @Published var isDownloading = false
    @Published var progress: Double = 0.0
    @Published var statusText: String = ""
    @Published var errorMessage: String? = nil
    @Published var isInstalled: Bool = false

    private static let baseURL = "https://huggingface.co/heypatkay/solume-sam3-coreml/resolve/main/sam3/"
    private static let packageNames = [
        "SAM3ImageEncoder.mlpackage",
        "SAM3TextEncoder.mlpackage",
        "SAM3Detector.mlpackage"
    ]
    private static let innerFiles = [
        "Manifest.json",
        "Data/com.apple.CoreML/model.mlmodel",
        "Data/com.apple.CoreML/weights/weight.bin"
    ]

    init() {
        refreshStatus()
    }

    func refreshStatus() {
        isInstalled = StereoCardSAM3Fallback.shared.isAvailable
    }

    private func modelsDirectoryURL() throws -> URL {
        let appSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = appSupport.appendingPathComponent("ViewStereo/Models", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func downloadModels() {
        guard !isDownloading else { return }
        isDownloading = true
        progress = 0.0
        errorMessage = nil
        statusText = String(localized: "Preparing SAM 3 download...")

        Task {
            do {
                let modelsDir = try modelsDirectoryURL()
                let totalSteps = Double(Self.packageNames.count * Self.innerFiles.count)
                var completedSteps = 0.0

                for pkg in Self.packageNames {
                    for rel in Self.innerFiles {
                        let remoteStr = "\(Self.baseURL)\(pkg)/\(rel)"
                        guard let remoteURL = URL(string: remoteStr) else { continue }
                        let localURL = modelsDir.appendingPathComponent("\(pkg)/\(rel)")
                        try FileManager.default.createDirectory(
                            at: localURL.deletingLastPathComponent(),
                            withIntermediateDirectories: true
                        )

                        statusText = "\(pkg) (\(Int(completedSteps) + 1)/\(Int(totalSteps)))"
                        let (tempURL, response) = try await URLSession.shared.download(from: remoteURL)
                        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                            throw NSError(
                                domain: "SAM3ModelDownloader",
                                code: http.statusCode,
                                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) for \(pkg)/\(rel)"]
                            )
                        }
                        if FileManager.default.fileExists(atPath: localURL.path) {
                            try FileManager.default.removeItem(at: localURL)
                        }
                        try FileManager.default.moveItem(at: tempURL, to: localURL)
                        completedSteps += 1.0
                        progress = completedSteps / totalSteps
                    }
                }

                statusText = String(localized: "SAM 3 models installed")
                isDownloading = false
                refreshStatus()
            } catch {
                errorMessage = error.localizedDescription
                statusText = ""
                isDownloading = false
                refreshStatus()
            }
        }
    }

    func deleteModels() {
        guard !isDownloading else { return }
        errorMessage = nil
        do {
            let modelsDir = try modelsDirectoryURL()
            for pkg in Self.packageNames {
                let target = modelsDir.appendingPathComponent(pkg)
                if FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.removeItem(at: target)
                }
            }
            StereoCardSAM3Fallback.shared.invalidateCache()
            refreshStatus()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
