import Foundation
import CoreGraphics
import Accelerate
import ImageIO
import UniformTypeIdentifiers

/// View-Master リールの自動検出結果
public struct ViewMasterReelDetection: Sendable {
    /// 元画像ピクセル座標（左上原点）での中心
    public let center: CGPoint
    /// 元画像ピクセル単位でのリール外周半径
    public let radius: CGFloat
    /// 14コマの基準位相角（ラジアン）
    public let phaseAngle: CGFloat
    /// 検出の確信度 (0.0 ... 1.0)
    public let confidence: Double
}

/// 抽出された 1 組のステレオペア
public struct ViewMasterStereoPair: Sendable {
    /// ペア番号 (0...6)
    public let index: Int
    /// 左目用画像
    public let leftImage: CGImage
    /// 右目用画像
    public let rightImage: CGImage
    /// Side-by-Side 結合画像
    public let sideBySideImage: CGImage
}

/// View-Master リールの自動検出・14コマ切り出し・7ペア生成を行うプロセッサ
public enum ViewMasterReelProcessor {

    /// ファイルを検査し、View-Master リールであれば同階層の `ViewMaster_Extracted/<ファイル名>/` に
    /// 7 組（複数リールなら 7×N 組）の Side-by-Side 画像を展開してその URL 一覧を返す。
    /// リールでない場合は nil を返す。
    public static func expandReelIfNeeded(fileURL: URL) -> [URL]? {
        let baseName = fileURL.deletingPathExtension().lastPathComponent
        let parentDir = fileURL.deletingLastPathComponent()
        let extractDir = parentDir
            .appendingPathComponent("ViewMaster_Extracted", isDirectory: true)
            .appendingPathComponent(baseName, isDirectory: true)

        let fm = FileManager.default
        if fm.fileExists(atPath: extractDir.path) {
            if let existing = try? fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                let jpgs = existing.filter { $0.pathExtension.lowercased() == "jpg" }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                if !jpgs.isEmpty {
                    return jpgs
                }
            }
        }

        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }

        // 通常のステレオカード（アーチトップ等）を誤って View-Master リールと判定しないよう閾値を厳格化
        let detections = detectReels(in: cgImage).filter { $0.confidence >= 0.45 }
        guard !detections.isEmpty else { return nil }

        try? fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        var outputURLs: [URL] = []

        for (reelIdx, det) in detections.enumerated() {
            let pairs = extractPairs(from: cgImage, detection: det)
            for pair in pairs {
                let fileName = detections.count == 1
                    ? String(format: "%@_pair_%02d.jpg", baseName, pair.index + 1)
                    : String(format: "%@_reel%02d_pair_%02d.jpg", baseName, reelIdx + 1, pair.index + 1)
                let outURL = extractDir.appendingPathComponent(fileName)
                if let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, pair.sideBySideImage, nil)
                    if CGImageDestinationFinalize(dest) {
                        outputURLs.append(outURL)
                    }
                }
            }
        }

        return outputURLs.isEmpty ? nil : outputURLs
    }

    /// 画像が View-Master リールを含むか判定し、検出されたリール一覧を返す
    public static func detectReels(in image: CGImage) -> [ViewMasterReelDetection] {
        let origW = image.width
        let origH = image.height
        guard origW >= 128, origH >= 128 else { return [] }

        // 解析用に長辺 512px に縮小したグレースケールバッファを作成
        let maxDim: CGFloat = 512
        let scale = min(maxDim / CGFloat(origW), maxDim / CGFloat(origH), 1.0)
        let w = max(64, Int((CGFloat(origW) * scale).rounded()))
        let h = max(64, Int((CGFloat(origH) * scale).rounded()))

        guard let (gray, sat) = makeGrayAndSatBuffers(from: image, width: w, height: h) else {
            return []
        }

        // 1. 勾配放射投票（Hough Circle）で外周円の中心と半径を検出
        let circleCandidates = detectCircleCandidates(gray: gray, width: w, height: h)

        var results: [ViewMasterReelDetection] = []
        let invScale = 1.0 / scale

        for cand in circleCandidates {
            // 2. 中央丸穴の重心で中心座標を 1px 精度に補正
            let holeCenter = refineCenterWithHole(gray: gray, width: w, height: h, cx: cand.cx, cy: cand.cy, r: cand.r)

            // 3. 確定した中心・半径に対して 14 周期（輝度または彩度）を検証
            let evalGray = evaluateReelCandidate(channel: gray, width: w, height: h, cx: holeCenter.x, cy: holeCenter.y, r: cand.r)
            let evalSat = evaluateReelCandidate(channel: sat, width: w, height: h, cx: holeCenter.x, cy: holeCenter.y, r: cand.r)
            var eval = evalSat.score > evalGray.score ? evalSat : evalGray
            if eval.score > 0.12 {
                // 外周の 7 つの送り穴（r * 0.90）の位置から、偶数/奇数コマのどちらが正立側かを一意に決定
                eval.phase = alignPhaseToSprocketHoles(gray: gray, width: w, height: h, cx: holeCenter.x, cy: holeCenter.y, r: cand.r, phase: eval.phase)
                // 既存の検出と重複していないか確認
                let realCenter = CGPoint(x: holeCenter.x * invScale, y: holeCenter.y * invScale)
                let realRadius = cand.r * invScale
                let overlaps = results.contains { existing in
                    hypot(existing.center.x - realCenter.x, existing.center.y - realCenter.y) < max(existing.radius, realRadius) * 1.1
                }
                if !overlaps {
                    results.append(
                        ViewMasterReelDetection(
                            center: realCenter,
                            radius: realRadius,
                            phaseAngle: eval.phase,
                            confidence: min(1.0, eval.score * 1.5)
                        )
                    )
                }
            }
        }

        return results
    }

    /// 検出されたリールから 14 コマを切り出し、7 組のステレオペアを生成する
    public static func extractPairs(from image: CGImage, detection: ViewMasterReelDetection) -> [ViewMasterStereoPair] {
        let rWin = detection.radius * 0.72
        let cropW = max(32, Int((detection.radius * 0.205).rounded()))
        let cropH = max(32, Int((detection.radius * 0.185).rounded()))

        var frames: [CGImage] = []
        frames.reserveCapacity(14)

        for i in 0..<14 {
            let theta = detection.phaseAngle + CGFloat(i) * (2.0 * .pi / 14.0)
            let frameCenter = CGPoint(
                x: detection.center.x + rWin * cos(theta),
                y: detection.center.y + rWin * sin(theta)
            )
            let pairIndex = i % 7
            let oddFlip: CGFloat = (pairIndex % 2 == 1) ? .pi : 0
            let rotation = ((i < 7) ? theta : (theta - .pi)) + oddFlip

            if let cropped = cropRotatedRect(
                from: image,
                center: frameCenter,
                size: CGSize(width: cropW, height: cropH),
                angle: rotation
            ) {
                frames.append(cropped)
            }
        }

        guard frames.count == 14 else { return [] }

        var pairs: [ViewMasterStereoPair] = []
        pairs.reserveCapacity(7)

        for i in 0..<7 {
            let left = frames[i]
            let right = frames[i + 7]
            if let sbs = makeSideBySide(left: left, right: right) {
                pairs.append(
                    ViewMasterStereoPair(
                        index: i,
                        leftImage: left,
                        rightImage: right,
                        sideBySideImage: sbs
                    )
                )
            }
        }

        return pairs
    }

    // MARK: - Circle Detection (Gradient Radial Voting)

    private static func detectCircleCandidates(
        gray: [Float],
        width: Int,
        height: Int
    ) -> [(cx: CGFloat, cy: CGFloat, r: CGFloat, votes: Float)] {
        // Sobel 勾配を計算
        var gx = [Float](repeating: 0, count: width * height)
        var gy = [Float](repeating: 0, count: width * height)
        var mag = [Float](repeating: 0, count: width * height)

        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let idx = y * width + x
                let dx = (gray[(y - 1) * width + (x + 1)] + 2 * gray[y * width + (x + 1)] + gray[(y + 1) * width + (x + 1)])
                       - (gray[(y - 1) * width + (x - 1)] + 2 * gray[y * width + (x - 1)] + gray[(y + 1) * width + (x - 1)])
                let dy = (gray[(y + 1) * width + (x - 1)] + 2 * gray[(y + 1) * width + x] + gray[(y + 1) * width + (x + 1)])
                       - (gray[(y - 1) * width + (x - 1)] + 2 * gray[(y - 1) * width + x] + gray[(y - 1) * width + (x + 1)])
                gx[idx] = dx
                gy[idx] = dy
                mag[idx] = hypot(dx, dy)
            }
        }

        let minDim = CGFloat(min(width, height))
        // 単一リール (0.44〜0.50) と複数リール (0.20〜0.24) の半径候補
        let radiusScales: [CGFloat] = [0.49, 0.47, 0.45, 0.43, 0.24, 0.22, 0.20]
        var allCandidates: [(cx: CGFloat, cy: CGFloat, r: CGFloat, votes: Float)] = []

        // 投票マップ（計算コストを抑えるため 2px グリッド）
        let gridW = width / 2
        let gridH = height / 2
        let edgeThreshold: Float = 0.25

        for rScale in radiusScales {
            let r = minDim * rScale
            var acc = [Float](repeating: 0, count: gridW * gridH)

            for y in stride(from: 2, to: height - 2, by: 2) {
                for x in stride(from: 2, to: width - 2, by: 2) {
                    let idx = y * width + x
                    let m = mag[idx]
                    guard m > edgeThreshold else { continue }
                    let nx = CGFloat(gx[idx] / m)
                    let ny = CGFloat(gy[idx] / m)

                    // 勾配の順方向・逆方向の両方に半径 r 分だけ進んだ位置に投票
                    for sign: CGFloat in [-1.0, 1.0] {
                        let vx = Int(((CGFloat(x) + sign * nx * r) * 0.5).rounded())
                        let vy = Int(((CGFloat(y) + sign * ny * r) * 0.5).rounded())
                        if vx >= 1, vx < gridW - 1, vy >= 1, vy < gridH - 1 {
                            acc[vy * gridW + vx] += 1.0
                        }
                    }
                }
            }

            // ピークを抽出
            var bestVote: Float = 0
            var bestX = 0
            var bestY = 0
            for gyIdx in 1..<(gridH - 1) {
                for gxIdx in 1..<(gridW - 1) {
                    // 3x3 近傍和で平滑化して安定化
                    var sum: Float = 0
                    for dy in -1...1 {
                        for dx in -1...1 {
                            sum += acc[(gyIdx + dy) * gridW + (gxIdx + dx)]
                        }
                    }
                    if sum > bestVote {
                        bestVote = sum
                        bestX = gxIdx * 2
                        bestY = gyIdx * 2
                    }
                }
            }

            // 投票数を半径 r で正規化し、大きい円盤を優先的に評価
            let normalizedVote = bestVote / Float(r)
            if bestVote > 15 {
                allCandidates.append((CGFloat(bestX), CGFloat(bestY), r, normalizedVote))
            }
        }

        // 大きい円盤（単一リール）を先に評価するため、半径の大きい順にソート
        allCandidates.sort {
            if abs($0.r - $1.r) > 20 { return $0.r > $1.r }
            return $0.votes > $1.votes
        }
        return allCandidates
    }

    // MARK: - Private Helpers

    private static func makeGrayAndSatBuffers(from image: CGImage, width: Int, height: Int) -> (gray: [Float], sat: [Float])? {
        let count = width * height
        var rgba = [UInt8](repeating: 0, count: count * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var gray = [Float](repeating: 0, count: count)
        var sat = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let r = Float(rgba[i * 4]) / 255.0
            let g = Float(rgba[i * 4 + 1]) / 255.0
            let b = Float(rgba[i * 4 + 2]) / 255.0
            gray[i] = 0.299 * r + 0.587 * g + 0.114 * b
            sat[i] = max(r, max(g, b)) - min(r, min(g, b))
        }
        return (gray, sat)
    }

    private static func sampleGray(_ gray: [Float], width: Int, height: Int, x: CGFloat, y: CGFloat) -> Float {
        let ix = Int(x.rounded())
        let iy = Int(y.rounded())
        guard ix >= 0, ix < width, iy >= 0, iy < height else { return 0 }
        return gray[iy * width + ix]
    }

    private static func evaluateReelCandidate(
        channel: [Float],
        width: Int,
        height: Int,
        cx: CGFloat,
        cy: CGFloat,
        r: CGFloat
    ) -> (score: Double, phase: CGFloat) {
        let samples = 140
        let rWin = r * 0.72
        var ring = [Float](repeating: 0, count: samples)
        var mean: Float = 0

        for i in 0..<samples {
            let theta = CGFloat(i) * (2.0 * .pi / CGFloat(samples))
            let x = cx + rWin * cos(theta)
            let y = cy + rWin * sin(theta)
            let v = sampleGray(channel, width: width, height: height, x: x, y: y)
            ring[i] = v
            mean += v
        }
        mean /= Float(samples)

        var re14: Double = 0
        var im14: Double = 0
        var energy: Double = 0

        for i in 0..<samples {
            let diff = Double(ring[i] - mean)
            energy += diff * diff
            let angle = 14.0 * Double(i) * (2.0 * .pi / Double(samples))
            re14 += diff * cos(angle)
            im14 += diff * sin(angle)
        }

        guard energy > 1e-4 else { return (0, 0) }
        let mag14 = hypot(re14, im14)
        let ratio14 = (4.0 * mag14 * mag14) / (Double(samples) * energy)

        var phase = CGFloat(atan2(im14, re14) / 14.0)
        var sumAtPhase: Float = 0
        var sumAtHalf: Float = 0
        let halfStep = CGFloat.pi / 14.0
        for k in 0..<14 {
            let t1 = phase + CGFloat(k) * (2.0 * .pi / 14.0)
            let t2 = t1 + halfStep
            sumAtPhase += sampleGray(channel, width: width, height: height, x: cx + rWin * cos(t1), y: cy + rWin * sin(t1))
            sumAtHalf += sampleGray(channel, width: width, height: height, x: cx + rWin * cos(t2), y: cy + rWin * sin(t2))
        }
        var centerBg: Float = 0
        for k in 0..<14 {
            let t = CGFloat(k) * (2.0 * .pi / 14.0)
            centerBg += sampleGray(channel, width: width, height: height, x: cx + r * 0.35 * cos(t), y: cy + r * 0.35 * sin(t))
        }
        if abs(sumAtHalf - centerBg) > abs(sumAtPhase - centerBg) {
            phase += halfStep
        }

        return (ratio14, phase)
    }

    private static func refineCenterWithHole(
        gray: [Float],
        width: Int,
        height: Int,
        cx: CGFloat,
        cy: CGFloat,
        r: CGFloat
    ) -> CGPoint {
        let searchR = max(8, Int((r * 0.14).rounded()))
        let ix0 = Int(cx.rounded())
        let iy0 = Int(cy.rounded())
        var minVal: Float = 1.0
        var maxVal: Float = 0.0

        for dy in -searchR...searchR {
            for dx in -searchR...searchR {
                let x = ix0 + dx
                let y = iy0 + dy
                guard x >= 0, x < width, y >= 0, y < height else { continue }
                let v = gray[y * width + x]
                if v < minVal { minVal = v }
                if v > maxVal { maxVal = v }
            }
        }
        let thresh = (minVal + maxVal) * 0.5
        var ringSum: Float = 0
        var ringCount: Float = 0
        let ringR = r * 0.12
        for k in 0..<16 {
            let t = CGFloat(k) * (2.0 * .pi / 16.0)
            ringSum += sampleGray(gray, width: width, height: height, x: cx + ringR * cos(t), y: cy + ringR * sin(t))
            ringCount += 1
        }
        let ringMean = ringSum / max(1, ringCount)
        let holeIsBright = (maxVal - ringMean) > (ringMean - minVal)

        var sumX: Double = 0
        var sumY: Double = 0
        var count: Double = 0
        let holeMaxR = r * 0.09
        for dy in -searchR...searchR {
            for dx in -searchR...searchR {
                if hypot(Double(dx), Double(dy)) > Double(holeMaxR) { continue }
                let x = ix0 + dx
                let y = iy0 + dy
                guard x >= 0, x < width, y >= 0, y < height else { continue }
                let v = gray[y * width + x]
                let isHole = holeIsBright ? (v > thresh) : (v < thresh)
                if isHole {
                    sumX += Double(x)
                    sumY += Double(y)
                    count += 1
                }
            }
        }
        guard count > 5 else { return CGPoint(x: cx, y: cy) }
        return CGPoint(x: sumX / count, y: sumY / count)
    }

    /// 外周の 7 つの送り穴（r * 0.90）の明暗差から、i=0 が正立側になるように phase を 1 コマ分 (2π/14) 調整する
    private static func alignPhaseToSprocketHoles(
        gray: [Float],
        width: Int,
        height: Int,
        cx: CGFloat,
        cy: CGFloat,
        r: CGFloat,
        phase: CGFloat
    ) -> CGFloat {
        let rSlot = r * 0.90
        let step14 = 2.0 * .pi / 14.0
        var sumEven: Float = 0
        var sumOdd: Float = 0

        for k in 0..<7 {
            let tEven = phase + CGFloat(k * 2) * step14 + step14 * 0.5
            let tOdd = phase + CGFloat(k * 2 + 1) * step14 + step14 * 0.5
            sumEven += sampleGray(gray, width: width, height: height, x: cx + rSlot * cos(tEven), y: cy + rSlot * sin(tEven))
            sumOdd += sampleGray(gray, width: width, height: height, x: cx + rSlot * cos(tOdd), y: cy + rSlot * sin(tOdd))
        }

        // 送り穴がある側（輝度が高い側）を基準に位相を 1 コマシフトして揃える
        return sumOdd > sumEven ? (phase + step14) : phase
    }

    private static func cropRotatedRect(
        from image: CGImage,
        center: CGPoint,
        size: CGSize,
        angle: CGFloat
    ) -> CGImage? {
        let w = Int(size.width)
        let h = Int(size.height)
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high

        let cgCenterY = CGFloat(image.height) - center.y
        ctx.translateBy(x: size.width / 2.0, y: size.height / 2.0)
        ctx.rotate(by: angle)
        ctx.translateBy(x: -center.x, y: -cgCenterY)

        let imageRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.draw(image, in: imageRect)

        return ctx.makeImage()
    }

    private static func makeSideBySide(left: CGImage, right: CGImage) -> CGImage? {
        let w = left.width + right.width
        let h = max(left.height, right.height)
        let colorSpace = left.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(left, in: CGRect(x: 0, y: 0, width: left.width, height: left.height))
        ctx.draw(right, in: CGRect(x: left.width, y: 0, width: right.width, height: right.height))
        return ctx.makeImage()
    }
}
