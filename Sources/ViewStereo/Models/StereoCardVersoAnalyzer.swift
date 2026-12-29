import CoreGraphics
import Foundation
import ImageIO
import StereoStudioCore
import Vision

// MARK: - Verso (Card Back) Dedicated Vision OCR Analyzer

/// 裏面専用 Vision OCR（`StereoCardVersoAnalyzer`）の解析結果
struct VersoOCRAnalysisResult: Sendable, Equatable {
    let rawText: String
    /// 4 方向プローブで検出された正立回転角（0 / 90 / 180 / 270 時計回り）
    let detectedRotationDeg: Int
    /// 実際に本 OCR へ適用した回転角（`rotationOverrideDeg` 指定時は上書き値）
    let appliedRotationDeg: Int
    let averageConfidence: Double
    let isLikelyCatalogList: Bool
    /// 検出された本文カラム数（1 / 2 / 3）
    let detectedColumnCount: Int
    let elapsedMilliseconds: Int
}

/// 読み順再構築の入力単位（Vision 観測結果を単体テスト可能な純粋値型へ抽象化）
struct VersoTextObservation: Sendable, Equatable {
    let text: String
    /// Vision 正規化座標系（左下原点、x ∈ [0, 1], y ∈ [0, 1]、大きい y ほど上）
    let boundingBox: CGRect
    let confidence: Float

    init(text: String, boundingBox: CGRect, confidence: Float = 0.9) {
        self.text = text
        self.boundingBox = boundingBox
        self.confidence = confidence
    }
}

enum StereoCardVersoAnalyzerError: Error, LocalizedError {
    case unreadableImage(URL)
    case imageProcessingFailed

    var errorDescription: String? {
        switch self {
        case .unreadableImage(let url):
            return "裏面画像を読み込めませんでした: \(url.lastPathComponent)"
        case .imageProcessingFailed:
            return "裏面 OCR 用の画像前処理に失敗しました。"
        }
    }
}

/// 19〜20世紀ステレオカード裏面（Verso）専用の Apple Vision OCR 解析エンジン。
///
/// 特徴:
/// - **2 段構成 4 方向自動正立**: 長辺 1024px の縮小画像で 0°/90°/180°/270° の軽量プローブを実行し、
///   `VNRecognizedTextObservation` の 4 頂点進行ベクトル（左→右・上→下）＋信頼度・文字数で最適角度を確定後、
///   高解像度画像で本 OCR を 1 回のみ実行する。
/// - **暖色台紙セーフ前処理**: `StereoCardOCRPreprocessor`（台紙中央値偏差＋面積比 12% 未満ガード）を共有利用し、
///   黄色・ピンク・オレンジ台紙上の黒活字を欠損させない。
/// - **1〜3 段組・全幅見出しの読み順再構築**: X 座標ガター検出で 1/2/3 段組を自動判別し、
///   左→中→右のカラム順＋安全な行末ソフトハイフン結合（`Copen-\nhagen` → `Copenhagen`）を行う。
enum StereoCardVersoAnalyzer {
    private static let probeMaxDimension: Int = 1024
    private static let fullOCRMaxDimension: Int = 2400

    private static let versoCustomWords: [String] = [
        "Underwood", "Keystone", "Stereograph", "Stereoscopic", "Anthony",
        "Loeffler", "Provincetown", "Catskill", "Grundtvigs", "Copenhagen",
        "Chattanooga", "Chickamauga", "Sonneberg", "Meadville", "Copyright"
    ]

    /// 回転角を 0 / 90 / 180 / 270 へ正規化する
    static func normalizedRotationDegrees(_ deg: Int) -> Int {
        let mod = ((deg % 360) + 360) % 360
        switch mod {
        case 45..<135: return 90
        case 135..<225: return 180
        case 225..<315: return 270
        default: return 0
        }
    }

    /// 裏面画像ファイルに対して 4 方向正立判定＋マルチパス Vision OCR＋読み順再構築を実行する
    static func analyze(
        versoURL: URL,
        rotationOverrideDeg: Int? = nil
    ) async throws -> VersoOCRAnalysisResult {
        try await Task.detached(priority: .userInitiated) {
            try analyzeSync(versoURL: versoURL, rotationOverrideDeg: rotationOverrideDeg)
        }.value
    }

    static func analyzeSync(
        versoURL: URL,
        rotationOverrideDeg: Int? = nil
    ) throws -> VersoOCRAnalysisResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let sourceImage = loadOrientedCGImage(from: versoURL, maxPixelSize: fullOCRMaxDimension) else {
            throw StereoCardVersoAnalyzerError.unreadableImage(versoURL)
        }

        // 1. 回転角の確定（override 指定時はプローブをスキップ）
        let detectedDeg: Int
        let appliedDeg: Int
        if let ov = rotationOverrideDeg {
            let norm = normalizedRotationDegrees(ov)
            detectedDeg = norm
            appliedDeg = norm
        } else {
            let probeImage = downsampleCGImage(sourceImage, maxPixelSize: probeMaxDimension) ?? sourceImage
            detectedDeg = detectBestClockwiseRotationDegrees(probeImage: probeImage)
            appliedDeg = detectedDeg
        }

        // 2. 確定回転角を適用した高解像度画像でマルチパス本 OCR を実行
        guard let uprightImage = rotateCGImageClockwise(sourceImage, degrees: appliedDeg) else {
            throw StereoCardVersoAnalyzerError.imageProcessingFailed
        }

        let bestPass = runMultiPassFullOCR(on: uprightImage)
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())

        return VersoOCRAnalysisResult(
            rawText: bestPass.text,
            detectedRotationDeg: detectedDeg,
            appliedRotationDeg: appliedDeg,
            averageConfidence: bestPass.averageConfidence,
            isLikelyCatalogList: bestPass.isLikelyCatalogList,
            detectedColumnCount: bestPass.columnCount,
            elapsedMilliseconds: elapsedMs
        )
    }

    // MARK: - 4-Way Upright Rotation Probe

    /// 長辺 1024px の縮小画像に対して 0° / 90° / 180° / 270° 時計回り回転をプローブし、
    /// Vision 4 頂点進行ベクトルが「左→右・上→下」に正立する最適角度を返す。
    static func detectBestClockwiseRotationDegrees(probeImage: CGImage) -> Int {
        let candidates = [0, 90, 180, 270]
        var bestDeg = 0
        var bestScore = -1.0

        for deg in candidates {
            guard let rotated = rotateCGImageClockwise(probeImage, degrees: deg) else { continue }
            let score = probeUprightScore(on: rotated)
            // 0° と僅差（3% 未満）なら 0° を優先して不要な回転を防ぐ
            let tieBias = (deg == 0) ? 1.03 : 1.0
            if score * tieBias > bestScore {
                bestScore = score * tieBias
                bestDeg = deg
            }
        }
        return bestDeg
    }

    /// 1 角度分の軽量プローブ：4 頂点座標が正立方向（左→右かつ上→下）のテキスト行のみをスコア集計する
    private static func probeUprightScore(on cgImage: CGImage) -> Double {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["en-US", "fr-FR", "de-DE", "es-ES", "sv-SE", "ru-RU"]
        request.customWords = versoCustomWords
        request.minimumTextHeight = 0.010

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            guard let observations = request.results, !observations.isEmpty else { return 0 }

            var uprightScore = 0.0
            var totalScore = 0.0

            for obs in observations {
                guard let cand = obs.topCandidates(1).first else { continue }
                let str = cand.string.trimmingCharacters(in: .whitespacesAndNewlines)
                let alnumCount = str.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
                guard alnumCount >= 2 else { continue }
                let conf = Double(cand.confidence)
                guard conf >= 0.25 else { continue }

                // 4 頂点からテキスト進行方向（左→右）と上下方向（下→上）を確認
                let dx = Double(obs.topRight.x - obs.topLeft.x)
                let dy = Double(obs.topRight.y - obs.topLeft.y)
                let upY = Double(obs.topLeft.y - obs.bottomLeft.y)

                let lineWeight = Double(min(alnumCount, 60)) * conf
                totalScore += lineWeight

                // 画像上で正立（左→右・水平±30°以内・上が上）している行のみを加点
                let isLeftToRight = dx > 0.001 && abs(dx) > abs(dy) * 1.5
                let isRightSideUp = upY > 0.001
                if isLeftToRight && isRightSideUp {
                    uprightScore += lineWeight
                }
            }

            guard totalScore > 0 else { return 0 }
            let uprightRatio = uprightScore / totalScore
            // 正立比率を掛け合わせることで、180°/90° 逆転画像が Vision 内部補正で高得点になる誤爆を完全防止
            return uprightScore * (0.3 + 0.7 * uprightRatio)
        } catch {
            return 0
        }
    }

    // MARK: - Multi-Pass High-Resolution Full OCR

    private struct FullOCRPassResult {
        let text: String
        let averageConfidence: Double
        let columnCount: Int
        let isLikelyCatalogList: Bool
        let qualityScore: Double
    }

    private static func runMultiPassFullOCR(on uprightImage: CGImage) -> FullOCRPassResult {
        var candidates: [(result: FullOCRPassResult, bias: Double)] = []

        // RGB 抽出＋暖色台紙セーフ前処理統計
        if let extracted = extractRGBBytes(from: uprightImage),
           let stats = StereoCardOCRPreprocessor.analyzeMountAndRedWatermark(
               rgb: extracted.rgb,
               width: extracted.width,
               height: extracted.height
           ) {
            // パス 0: 自然カラー画像（赤スタンプ/赤透かしのみ台紙色で背景埋め・暖色台紙セーフ）
            if let naturalCG = StereoCardOCRPreprocessor.makeWatermarkCleanedNaturalCGImage(
                rgb: extracted.rgb,
                stats: stats,
                width: extracted.width,
                height: extracted.height
            ) {
                let res = executeFullVisionPass(on: naturalCG)
                candidates.append((res, 1.03))
            }

            // パス 1: 穏やか輝度正規化（γ=1.15・淡色インクや灰台紙向け）
            if let lumaCG = StereoCardOCRPreprocessor.makeNormalizedLumaCGImage(
                stats: stats,
                width: extracted.width,
                height: extracted.height,
                gamma: 1.15
            ) {
                let res = executeFullVisionPass(on: lumaCG)
                candidates.append((res, 1.00))
            }
        } else {
            let res = executeFullVisionPass(on: uprightImage)
            candidates.append((res, 1.00))
        }

        guard let best = candidates.max(by: { ($0.result.qualityScore * $0.bias) < ($1.result.qualityScore * $1.bias) }) else {
            return FullOCRPassResult(text: "", averageConfidence: 0, columnCount: 1, isLikelyCatalogList: false, qualityScore: 0)
        }
        return best.result
    }

    private static func executeFullVisionPass(on cgImage: CGImage) -> FullOCRPassResult {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["en-US", "fr-FR", "de-DE", "es-ES", "sv-SE", "ru-RU"]
        request.customWords = versoCustomWords
        request.minimumTextHeight = 0.008

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            guard let rawObs = request.results, !rawObs.isEmpty else {
                return FullOCRPassResult(text: "", averageConfidence: 0, columnCount: 1, isLikelyCatalogList: false, qualityScore: 0)
            }

            var filtered: [VersoTextObservation] = []
            var confSum = 0.0
            for obs in rawObs {
                guard let cand = obs.topCandidates(1).first else { continue }
                let str = cand.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !str.isEmpty else { continue }
                let conf = Double(cand.confidence)
                if conf < 0.22 { continue }
                // 極端な縦向きノイズ行（正立済み画像上で 90° 傾いた収蔵番号等）を除外
                let dx = abs(Double(obs.topRight.x - obs.topLeft.x))
                let dy = abs(Double(obs.topRight.y - obs.topLeft.y))
                if dy > dx * 1.5 { continue }

                filtered.append(VersoTextObservation(text: str, boundingBox: obs.boundingBox, confidence: cand.confidence))
                confSum += conf
            }

            guard !filtered.isEmpty else {
                return FullOCRPassResult(text: "", averageConfidence: 0, columnCount: 1, isLikelyCatalogList: false, qualityScore: 0)
            }

            let avgConf = confSum / Double(filtered.count)
            let layout = reconstructReadingOrderDetailed(observations: filtered)

            // 2〜3 段組で本文途中にガターを跨ぐ結合行が 1 本でも検出された場合、
            // 本文領域をガター X 座標で物理クロップしてカラム単位で Vision OCR を再実行し左右混入を根絶する。
            let finalText: String
            let finalCols = layout.columnCount
            let finalCatalog: Bool
            if layout.columnCount >= 2 && layout.hasMidBodyGutterCrossing,
               let splitResult = reOCRColumnsByPhysicalCrop(
                   on: cgImage,
                   gutterXs: layout.gutterXs,
                   topFullWidth: layout.topFullWidth,
                   bottomFullWidth: layout.bottomFullWidth,
                   bodyMinY: layout.bodyMinY,
                   bodyMaxY: layout.bodyMaxY,
                   isCatalogListHint: layout.isLikelyCatalogList
               ) {
                finalText = splitResult.text
                finalCatalog = splitResult.isLikelyCatalogList
            } else {
                finalText = layout.text
                finalCatalog = layout.isLikelyCatalogList
            }

            let alnumCount = finalText.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
            let quality = Double(alnumCount) * (0.4 + 0.6 * avgConf)

            return FullOCRPassResult(
                text: finalText,
                averageConfidence: avgConf,
                columnCount: finalCols,
                isLikelyCatalogList: finalCatalog,
                qualityScore: quality
            )
        } catch {
            return FullOCRPassResult(text: "", averageConfidence: 0, columnCount: 1, isLikelyCatalogList: false, qualityScore: 0)
        }
    }

    /// 2〜3 段組の本文領域をガター X 座標で物理クロップし、カラム単位で Vision OCR を再実行して左右混入を根絶する
    private static func reOCRColumnsByPhysicalCrop(
        on cgImage: CGImage,
        gutterXs: [CGFloat],
        topFullWidth: [VersoTextObservation],
        bottomFullWidth: [VersoTextObservation],
        bodyMinY: CGFloat,
        bodyMaxY: CGFloat,
        isCatalogListHint: Bool
    ) -> (text: String, isLikelyCatalogList: Bool)? {
        guard !gutterXs.isEmpty else { return nil }
        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)
        guard imgW >= 64, imgH >= 64 else { return nil }

        // Vision 座標（左下原点）-> CGImage クロップ座標（左上原点）
        let padY: CGFloat = 0.015
        let clampedTopNorm = min(1.0, bodyMaxY + padY)
        let clampedBotNorm = max(0.0, bodyMinY - padY)
        let cropY = max(0, Int(floor((1.0 - clampedTopNorm) * imgH)))
        let cropBot = min(cgImage.height, Int(ceil((1.0 - clampedBotNorm) * imgH)))
        let cropH = cropBot - cropY
        guard cropH >= 32 else { return nil }

        let boundaries: [CGFloat] = [0.0] + gutterXs + [1.0]
        var columnObservations: [[VersoTextObservation]] = []

        for c in 0..<(boundaries.count - 1) {
            let x0 = max(0, Int(floor(boundaries[c] * imgW)))
            let x1 = min(cgImage.width, Int(ceil(boundaries[c + 1] * imgW)))
            let cw = x1 - x0
            guard cw >= 32, let cropped = cgImage.cropping(to: CGRect(x: x0, y: cropY, width: cw, height: cropH)) else {
                columnObservations.append([])
                continue
            }

            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = true
            req.recognitionLanguages = ["en-US", "fr-FR", "de-DE", "es-ES", "sv-SE", "ru-RU"]
            req.customWords = versoCustomWords
            req.minimumTextHeight = 0.008

            let handler = VNImageRequestHandler(cgImage: cropped, options: [:])
            do {
                try handler.perform([req])
                var colObs: [VersoTextObservation] = []
                for obs in req.results ?? [] {
                    guard let cand = obs.topCandidates(1).first else { continue }
                    let str = cand.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !str.isEmpty, Double(cand.confidence) >= 0.22 else { continue }
                    colObs.append(VersoTextObservation(text: str, boundingBox: obs.boundingBox, confidence: cand.confidence))
                }
                let sortedCol = colObs.sorted { a, b in
                    if abs(a.boundingBox.midY - b.boundingBox.midY) <= 0.012 {
                        return a.boundingBox.minX < b.boundingBox.minX
                    }
                    return a.boundingBox.midY > b.boundingBox.midY
                }
                columnObservations.append(sortedCol)
            } catch {
                columnObservations.append([])
            }
        }

        let totalColLines = columnObservations.reduce(0) { $0 + $1.count }
        guard totalColLines >= 3 else { return nil }

        // 改行保持テキストで一覧表か最終確認
        var rawLines: [String] = topFullWidth.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        for col in columnObservations {
            rawLines.append(contentsOf: col.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) })
        }
        rawLines.append(contentsOf: bottomFullWidth.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) })
        let linePreserved = rawLines.filter { !$0.isEmpty }.joined(separator: "\n")
        let isCatalog = isCatalogListHint || ArchivalVersoTextPreprocessor.isLikelyCatalogList(linePreserved)

        if isCatalog {
            return (linePreserved, true)
        }

        var sections: [String] = []
        if !topFullWidth.isEmpty {
            sections.append(joinColumnObservations(topFullWidth))
        }
        for col in columnObservations where !col.isEmpty {
            sections.append(joinColumnObservations(col))
        }
        if !bottomFullWidth.isEmpty {
            sections.append(joinColumnObservations(bottomFullWidth))
        }
        let joined = sections
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        return (joined, false)
    }

    private struct ReconstructedReadingLayout {
        let text: String
        let columnCount: Int
        let isLikelyCatalogList: Bool
        let gutterXs: [CGFloat]
        let topFullWidth: [VersoTextObservation]
        let bottomFullWidth: [VersoTextObservation]
        let bodyMinY: CGFloat
        let bodyMaxY: CGFloat
        let hasMidBodyGutterCrossing: Bool
    }

    // MARK: - 1 to 3 Column Reading Order Reconstruction (Pure & Unit-Testable)

    /// Vision 観測ボックス群から全幅見出し＋1〜3 段組カラムを自動判定し、自然な読み順テキストへ再構築する純粋関数。
    /// - 全幅行（見出し・フッター）とカラム行を分離し、X 座標ガター（空白帯）から 1 / 2 / 3 段組を自動判定する。
    /// - 同一カラム内の行末ソフトハイフン（`[A-Za-z]-` ＋次行先頭小文字 `[a-z]`）を安全に結合する。
    static func reconstructReadingOrder(
        observations: [VersoTextObservation]
    ) -> (text: String, columnCount: Int, isLikelyCatalogList: Bool) {
        let detailed = reconstructReadingOrderDetailed(observations: observations)
        return (detailed.text, detailed.columnCount, detailed.isLikelyCatalogList)
    }

    private static func reconstructReadingOrderDetailed(
        observations: [VersoTextObservation]
    ) -> ReconstructedReadingLayout {
        let cleaned = observations.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !cleaned.isEmpty else {
            return ReconstructedReadingLayout(
                text: "", columnCount: 1, isLikelyCatalogList: false,
                gutterXs: [], topFullWidth: [], bottomFullWidth: [],
                bodyMinY: 0, bodyMaxY: 1, hasMidBodyGutterCrossing: false
            )
        }

        // 1. カラム候補行（幅 < 0.48）と全幅候補行の分類
        let narrowRows = cleaned.filter { $0.boundingBox.width < 0.48 }
        let narrowRatio = Double(narrowRows.count) / Double(cleaned.count)

        var columnCount = 1
        var gutterXs: [CGFloat] = []

        if narrowRows.count >= 6 && narrowRatio >= 0.45 {
            // X 軸 100 ビン（0.00...1.00）へカラム候補行の水平区間を投影（わずかに内側へ縮めて隣接誤接触を防止）
            let binCount = 100
            var density = [Int](repeating: 0, count: binCount)
            for row in narrowRows {
                let inset = min(row.boundingBox.width * 0.04, 0.008)
                let lo = max(0, Int(floor((row.boundingBox.minX + inset) * CGFloat(binCount))))
                let hi = min(binCount - 1, Int(ceil((row.boundingBox.maxX - inset) * CGFloat(binCount))) - 1)
                if lo <= hi {
                    for b in lo...hi {
                        density[b] += 1
                    }
                }
            }

            let threshold = max(0, Int(Double(narrowRows.count) * 0.05))

            func findGutterCenter(in range: ClosedRange<Int>) -> CGFloat? {
                var bestStart = -1
                var bestLen = 0
                var curStart = -1
                var curLen = 0
                for b in range {
                    if density[b] <= threshold {
                        if curStart < 0 { curStart = b }
                        curLen += 1
                        if curLen > bestLen {
                            bestLen = curLen
                            bestStart = curStart
                        }
                    } else {
                        curStart = -1
                        curLen = 0
                    }
                }
                guard bestStart >= 0 && bestLen >= 2 else { return nil }
                return (CGFloat(bestStart) + CGFloat(bestLen) * 0.5) / CGFloat(binCount)
            }

            // 3 段組ガター探索: [0.24...0.42] と [0.58...0.76] の両方に空白帯があり、3 列それぞれ 3 行以上
            if let g1 = findGutterCenter(in: 24...42),
               let g2 = findGutterCenter(in: 58...76) {
                let c1 = narrowRows.filter { $0.boundingBox.midX < g1 }.count
                let c2 = narrowRows.filter { $0.boundingBox.midX >= g1 && $0.boundingBox.midX < g2 }.count
                let c3 = narrowRows.filter { $0.boundingBox.midX >= g2 }.count
                if c1 >= 3 && c2 >= 3 && c3 >= 3 {
                    columnCount = 3
                    gutterXs = [g1, g2]
                }
            }

            // 2 段組ガター探索: [0.38...0.62] に空白帯があり、左右それぞれ 3 行以上
            if columnCount == 1, let gMid = findGutterCenter(in: 38...62) {
                let leftCount = narrowRows.filter { $0.boundingBox.midX < gMid }.count
                let rightCount = narrowRows.filter { $0.boundingBox.midX >= gMid }.count
                if leftCount >= 3 && rightCount >= 3 {
                    columnCount = 2
                    gutterXs = [gMid]
                }
            }
        }

        // 2. 全幅要素（見出し・フッター）と各カラムへ振り分け
        var topFullWidth: [VersoTextObservation] = []
        var bottomFullWidth: [VersoTextObservation] = []
        var columns: [[VersoTextObservation]] = Array(repeating: [], count: columnCount)
        var bodyMaxY: CGFloat = 1.0
        var bodyMinY: CGFloat = 0.0
        var hasMidBodyGutterCrossing = false

        if columnCount == 1 {
            columns[0] = cleaned
        } else {
            // ガターを跨ぐ幅広行を全幅要素として抽出
            var fullWidthRows: [VersoTextObservation] = []
            var bodyRows: [VersoTextObservation] = []
            for obs in cleaned {
                let crossesGutter = gutterXs.contains { gx in
                    obs.boundingBox.minX < gx - 0.02 && obs.boundingBox.maxX > gx + 0.02
                }
                if crossesGutter || obs.boundingBox.width >= 0.55 {
                    fullWidthRows.append(obs)
                } else {
                    bodyRows.append(obs)
                }
            }

            bodyMaxY = bodyRows.map(\.boundingBox.maxY).max() ?? 1.0
            bodyMinY = bodyRows.map(\.boundingBox.minY).min() ?? 0.0

            for fw in fullWidthRows {
                if fw.boundingBox.midY >= bodyMaxY - 0.025 {
                    topFullWidth.append(fw)
                } else if fw.boundingBox.midY <= bodyMinY + 0.025 {
                    bottomFullWidth.append(fw)
                } else {
                    // 本文領域の途中で左右行が Vision に結合された -> 物理クロップ再 OCR 対象としてフラグを立てる
                    hasMidBodyGutterCrossing = true
                    columns[0].append(fw)
                }
            }

            for row in bodyRows {
                let mx = row.boundingBox.midX
                var colIdx = 0
                for gx in gutterXs {
                    if mx >= gx { colIdx += 1 }
                }
                columns[min(colIdx, columnCount - 1)].append(row)
            }
        }

        // 同一グループ内ソート（上→下、同じ行高さなら左→右）
        func sortTopToBottom(_ list: [VersoTextObservation]) -> [VersoTextObservation] {
            let medianH = list.map(\.boundingBox.height).sorted()[list.count / 2]
            let sameLineTol = max(0.008, medianH * 0.45)
            return list.sorted { a, b in
                if abs(a.boundingBox.midY - b.boundingBox.midY) <= sameLineTol {
                    return a.boundingBox.minX < b.boundingBox.minX
                }
                return a.boundingBox.midY > b.boundingBox.midY
            }
        }

        let sortedTop = topFullWidth.isEmpty ? [] : sortTopToBottom(topFullWidth)
        let sortedBottom = bottomFullWidth.isEmpty ? [] : sortTopToBottom(bottomFullWidth)
        let sortedColumns = columns.map { $0.isEmpty ? [] : sortTopToBottom($0) }

        // 3. まず改行保持テキストでシリーズ一覧表かを判定する
        var rawLineParts: [String] = []
        rawLineParts.append(contentsOf: sortedTop.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) })
        for col in sortedColumns {
            rawLineParts.append(contentsOf: col.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) })
        }
        rawLineParts.append(contentsOf: sortedBottom.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) })
        let linePreservedText = rawLineParts.joined(separator: "\n")
        let isCatalogList = ArchivalVersoTextPreprocessor.isLikelyCatalogList(linePreservedText)

        if isCatalogList {
            // シリーズ一覧表は 1 行 1 項目構造を保持する
            return ReconstructedReadingLayout(
                text: linePreservedText,
                columnCount: columnCount,
                isLikelyCatalogList: true,
                gutterXs: gutterXs,
                topFullWidth: sortedTop,
                bottomFullWidth: sortedBottom,
                bodyMinY: bodyMinY,
                bodyMaxY: bodyMaxY,
                hasMidBodyGutterCrossing: hasMidBodyGutterCrossing
            )
        }

        // 4. 散文解説モード: 段落区切りと安全な行末ソフトハイフン結合を行う
        var sections: [String] = []
        if !sortedTop.isEmpty {
            sections.append(joinColumnObservations(sortedTop))
        }
        for col in sortedColumns where !col.isEmpty {
            sections.append(joinColumnObservations(col))
        }
        if !sortedBottom.isEmpty {
            sections.append(joinColumnObservations(sortedBottom))
        }

        let finalText = sections
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        return ReconstructedReadingLayout(
            text: finalText,
            columnCount: columnCount,
            isLikelyCatalogList: false,
            gutterXs: gutterXs,
            topFullWidth: sortedTop,
            bottomFullWidth: sortedBottom,
            bodyMinY: bodyMinY,
            bodyMaxY: bodyMaxY,
            hasMidBodyGutterCrossing: hasMidBodyGutterCrossing
        )
    }

    /// 同一カラム内のソート済み行群を結合し、段落ギャップは空行、行末ソフトハイフンは安全結合する
    static func joinColumnObservations(_ rows: [VersoTextObservation]) -> String {
        guard !rows.isEmpty else { return "" }

        // 標準的な行間ピッチを中央値で推定
        var gaps: [CGFloat] = []
        if rows.count >= 2 {
            for i in 1..<rows.count {
                let g = rows[i - 1].boundingBox.midY - rows[i].boundingBox.midY
                if g > 0.002 { gaps.append(g) }
            }
        }
        let medianPitch: CGFloat = gaps.isEmpty ? 0.03 : gaps.sorted()[gaps.count / 2]
        let paragraphGapThreshold = max(medianPitch * 1.55, 0.025)

        var lines: [String] = []
        for (idx, row) in rows.enumerated() {
            let text = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            if idx == 0 || lines.isEmpty {
                lines.append(text)
                continue
            }

            let verticalGap = rows[idx - 1].boundingBox.midY - row.boundingBox.midY
            if verticalGap >= paragraphGapThreshold {
                // 明確な段落区切り
                lines.append("")
                lines.append(text)
                continue
            }

            // 同一段落内の行末ソフトハイフン結合判定:
            // 直前行が `[A-Za-z]-` で終わり（`--` / `—` / ` -` は除外）、次行先頭が小文字 `[a-z]` のときのみ結合
            if let prev = lines.last, shouldJoinSoftHyphen(previousLine: prev, nextLine: text) {
                var merged = prev
                merged.removeLast() // 末尾の '-' を除去
                merged += text
                lines[lines.count - 1] = merged
            } else {
                lines.append(text)
            }
        }

        return lines.joined(separator: "\n")
    }

    /// 行末ソフトハイフン（例: `Copen-` + `hagen` → `Copenhagen`）かを判定する。
    /// ダッシュ（`—` / `--` / ` -`）や大文字始まりの複合語（`New-` + `York`）は結合しない。
    static func shouldJoinSoftHyphen(previousLine: String, nextLine: String) -> Bool {
        guard previousLine.count >= 2,
              previousLine.hasSuffix("-"),
              !previousLine.hasSuffix("--"),
              !previousLine.hasSuffix(" -"),
              !previousLine.hasSuffix("—") else {
            return false
        }
        let beforeHyphen = previousLine[previousLine.index(before: previousLine.index(before: previousLine.endIndex))]
        guard beforeHyphen.isASCII && beforeHyphen.isLetter else { return false }
        guard let firstNext = nextLine.first, firstNext.isASCII && firstNext.isLowercase else {
            return false
        }
        return true
    }

    /// VLM（Gemma 4 Vision GPU）へ投入する直前の正立化済み一時画像（JPEG）を生成する純粋ヘルパー。
    /// - EXIF Orientation を確実にピクセルへ焼き込み、必要に応じて `knownRotationDeg` または
    ///   4 方向 Vision OCR プローブで正立回転を適用する（90° 横倒し時の VLM 反復崩壊を防止）。
    /// - 呼び出し元は推論完了後に返却された一時 `fileURL` を削除すること。
    static func prepareUprightImageForVLM(
        from sourceURL: URL,
        knownRotationDeg: Int? = nil,
        autoDetectOrientation: Bool = true,
        maxPixelSize: Int = 1600,
        outputDirectory: URL? = nil
    ) throws -> (fileURL: URL, appliedRotationDeg: Int) {
        guard let orientedImage = loadOrientedCGImage(from: sourceURL, maxPixelSize: maxPixelSize) else {
            throw StereoCardVersoAnalyzerError.unreadableImage(sourceURL)
        }

        let appliedDeg: Int
        if let known = knownRotationDeg {
            appliedDeg = normalizedRotationDegrees(known)
        } else if autoDetectOrientation {
            let probeImage = downsampleCGImage(orientedImage, maxPixelSize: probeMaxDimension) ?? orientedImage
            appliedDeg = detectBestClockwiseRotationDegrees(probeImage: probeImage)
        } else {
            appliedDeg = 0
        }

        guard let uprightImage = rotateCGImageClockwise(orientedImage, degrees: appliedDeg) else {
            throw StereoCardVersoAnalyzerError.imageProcessingFailed
        }

        let dir = outputDirectory ?? FileManager.default.temporaryDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let outURL = dir.appendingPathComponent("viewstereo_vlm_upright_\(UUID().uuidString).jpg", isDirectory: false)
        guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, "public.jpeg" as CFString, 1, nil) else {
            throw StereoCardVersoAnalyzerError.imageProcessingFailed
        }
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.92,
            kCGImagePropertyOrientation: 1
        ]
        CGImageDestinationAddImage(dest, uprightImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: outURL)
            throw StereoCardVersoAnalyzerError.imageProcessingFailed
        }
        return (outURL, appliedDeg)
    }

    // MARK: - Image Loading, Downsampling & Clockwise Rotation Helpers

    private static func loadOrientedCGImage(from url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
    }

    private static func downsampleCGImage(_ image: CGImage, maxPixelSize: Int) -> CGImage? {
        let w = image.width
        let h = image.height
        let maxSide = max(w, h)
        guard maxSide > maxPixelSize else { return image }
        let scale = Double(maxPixelSize) / Double(maxSide)
        let newW = max(1, Int((Double(w) * scale).rounded()))
        let newH = max(1, Int((Double(h) * scale).rounded()))
        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: newW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage()
    }

    /// `CGImage` を時計回りに 0° / 90° / 180° / 270° 回転する
    static func rotateCGImageClockwise(_ image: CGImage, degrees: Int) -> CGImage? {
        let norm = normalizedRotationDegrees(degrees)
        if norm == 0 { return image }

        let origW = image.width
        let origH = image.height
        let newW = (norm == 90 || norm == 270) ? origH : origW
        let newH = (norm == 90 || norm == 270) ? origW : origH

        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: newW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .high
        switch norm {
        case 90:
            ctx.translateBy(x: 0, y: CGFloat(newH))
            ctx.rotate(by: -.pi / 2)
        case 180:
            ctx.translateBy(x: CGFloat(newW), y: CGFloat(newH))
            ctx.rotate(by: .pi)
        case 270:
            ctx.translateBy(x: CGFloat(newW), y: 0)
            ctx.rotate(by: .pi / 2)
        default:
            break
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: origW, height: origH))
        return ctx.makeImage()
    }

    private static func extractRGBBytes(from image: CGImage) -> (rgb: [UInt8], width: Int, height: Int)? {
        let w = image.width
        let h = image.height
        guard w >= 8, h >= 8 else { return nil }
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        let success = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                  ) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard success else { return nil }

        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        let pixelCount = w * h
        for i in 0..<pixelCount {
            let s = i * 4
            let d = i * 3
            rgb[d] = rgba[s]
            rgb[d + 1] = rgba[s + 1]
            rgb[d + 2] = rgba[s + 2]
        }
        return (rgb, w, h)
    }
}
