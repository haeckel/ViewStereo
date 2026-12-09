import AppKit
import CoreGraphics
import CoreML
import CoreText
import Foundation
import StereoCore
import StereoStudioCore
import Vision

extension StereoCardSegmenter {
    // MARK: - SAM 2.1 Tiny Refinement

    struct RefinedMasks {
        let maskL: [Bool]
        let maskR: [Bool]
        let probL: [Float]
        let probR: [Float]
        let w: Int
        let h: Int
    }

    struct SAMCandidateResult {
        let mask: [Bool]
        let softProb: [Float]
        let box: IntBox
        let area: Int
        let iou: Double
        let composite: Double
    }

    func containsNonFinite(_ arr: MLMultiArray) -> Bool {
        let totalCount = arr.count
        guard totalCount > 0 else { return false }
        if arr.dataType == .float16 {
            let ptr = arr.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0..<totalCount {
                if !ptr[i].isFinite { return true }
            }
        } else if arr.dataType == .float32 {
            let ptr = arr.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<totalCount {
                if !ptr[i].isFinite { return true }
            }
        }
        return false
    }

    enum SAMPromptMode {
        case symmetricPointsOnly
        case pointsAndBox
    }

    func refineWithSAM21Tiny(
        cgImage: CGImage,
        rgb: [UInt8],
        cardRGB: (r: Double, g: Double, b: Double)?,
        barrier: MountBarrierMap? = nil,
        srcW: Int,
        srcH: Int,
        boxL: IntBox,
        boxR: IntBox,
        refMaskL: [Bool],
        refMaskR: [Bool],
        probPhoto: [Float],
        splitX: Int,
        refW: Int,
        refH: Int,
        v3SeedHints: SegV3SAMSeedHints? = nil
    ) -> RefinedMasks? {
        guard let initialEncoder = loadModel(name: "SAM2_1TinyImageEncoderFLOAT16", cache: &cachedSam2Encoder),
              let initialPromptEnc = loadModel(name: "SAM2_1TinyPromptEncoderFLOAT16", cache: &cachedSam2Prompt),
              let initialDecoder = loadModel(name: "SAM2_1TinyMaskDecoderFLOAT16", cache: &cachedSam2Decoder) else {
            return nil
        }

        let scale = Double(samSize) / Double(max(srcW, srcH))
        let resizedW = max(1, Int((Double(srcW) * scale).rounded()))
        let resizedH = max(1, Int((Double(srcH) * scale).rounded()))
        let validW = max(1, Int((Double(resizedW) / 4.0).rounded()))
        let validH = max(1, Int((Double(resizedH) / 4.0).rounded()))
        let splitXValid = max(1, min(validW - 2, Int((Double(splitX) / Double(max(1, refW)) * Double(validW)).rounded())))

        do {
            var samPixelBuffer: CVPixelBuffer?
            let attrs: [CFString: Any] = [
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true
            ]
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                samSize,
                samSize,
                kCVPixelFormatType_32BGRA,
                attrs as CFDictionary,
                &samPixelBuffer
            )
            guard status == kCVReturnSuccess, let samPB = samPixelBuffer else {
                return nil
            }
            CVPixelBufferLockBaseAddress(samPB, [])
            if let pxData = CVPixelBufferGetBaseAddress(samPB) {
                let colorSpace = CGColorSpaceCreateDeviceRGB()
                let bpr = CVPixelBufferGetBytesPerRow(samPB)
                if let ctx = CGContext(
                    data: pxData,
                    width: samSize,
                    height: samSize,
                    bitsPerComponent: 8,
                    bytesPerRow: bpr,
                    space: colorSpace,
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
                ) {
                    ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
                    ctx.fill(CGRect(x: 0, y: 0, width: samSize, height: samSize))
                    ctx.interpolationQuality = .medium
                    ctx.draw(cgImage, in: CGRect(x: 0, y: samSize - resizedH, width: resizedW, height: resizedH))
                }
            }
            CVPixelBufferUnlockBaseAddress(samPB, [])

            let imgFeature = MLFeatureValue(pixelBuffer: samPB)
            var encOut = try initialEncoder.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": imgFeature]))
            guard var imgEmb = encOut.featureValue(for: "image_embedding")?.multiArrayValue,
                  var featsS0 = encOut.featureValue(for: "feats_s0")?.multiArrayValue,
                  var featsS1 = encOut.featureValue(for: "feats_s1")?.multiArrayValue else {
                return nil
            }

            var useCPUAndGPUAll = false
            if containsNonFinite(imgEmb) || containsNonFinite(featsS0) || containsNonFinite(featsS1) {
                NSLog("[SAM2] Non-finite values detected in ImageEncoder output; retrying on .cpuAndGPU")
                if let cpuEnc = cachedSam2EncoderCPU ?? loadModel(name: "SAM2_1TinyImageEncoderFLOAT16", cache: &cachedSam2EncoderCPU, computeUnitsOverride: .cpuAndGPU),
                   let retryEnc = try? cpuEnc.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": imgFeature])),
                   let rEmb = retryEnc.featureValue(for: "image_embedding")?.multiArrayValue,
                   let rS0 = retryEnc.featureValue(for: "feats_s0")?.multiArrayValue,
                   let rS1 = retryEnc.featureValue(for: "feats_s1")?.multiArrayValue,
                   !containsNonFinite(rEmb), !containsNonFinite(rS0), !containsNonFinite(rS1) {
                    encOut = retryEnc
                    imgEmb = rEmb
                    featsS0 = rS0
                    featsS1 = rS1
                    useCPUAndGPUAll = true
                } else {
                    return nil
                }
            }

            storeInteractiveEmbeddingCache(
                cardRGB: rgb,
                cardWidth: srcW,
                cardHeight: srcH,
                resizedW: resizedW,
                resizedH: resizedH,
                validW: validW,
                validH: validH,
                imageEmbedding: imgEmb,
                featsS0: featsS0,
                featsS1: featsS1,
                usedCPUAndGPU: useCPUAndGPUAll
            )

            func toSAMX(_ rx: Double) -> Float {
                Float(max(0.0, min(Double(samSize - 1), rx / Double(refW) * Double(resizedW))))
            }
            func toSAMY(_ ry: Double) -> Float {
                Float(max(0.0, min(Double(samSize - 1), ry / Double(refH) * Double(resizedH))))
            }

            // Step A: ステレオ対称 2パス正負ポイントプロンプト + 緩い Box（PromptEncoder は末尾 +1 パディングするため N ∈ [2, 14] を厳守）
            func buildPromptPoints(
                box: IntBox,
                otherBox: IntBox,
                refMask: [Bool],
                isLeft: Bool,
                mode: SAMPromptMode
            ) -> [(x: Float, y: Float, label: Float)] {
                var pts: [(x: Float, y: Float, label: Float)] = []
                pts.reserveCapacity(14)

                let cx = (box.minX + box.maxX) / 2
                let cy = (box.minY + box.maxY) / 2
                let bh = max(1, box.maxY - box.minY + 1)

                func isConnectedBarrier(_ rx: Int, _ ry: Int) -> Bool {
                    guard let barrier, barrier.model.confidence >= 0.25 else { return false }
                    let nx = Double(rx) / Double(max(1, refW - 1))
                    let ny = Double(ry) / Double(max(1, refH - 1))
                    return barrier.isConnectedBarrierAt(normX: nx, normY: ny)
                }

                func isSafePositive(_ rx: Int, _ ry: Int) -> Bool {
                    guard rx >= 1, rx < refW - 1, ry >= 1, ry < refH - 1 else { return false }
                    if refMask[ry * refW + rx] {
                        var cnt = 0
                        for dy in -1...1 {
                            for dx in -1...1 where refMask[(ry + dy) * refW + (rx + dx)] {
                                cnt += 1
                            }
                        }
                        if cnt >= 5 { return true }
                    }
                    // U-Net が明るい空・天井を過剰カットした場合でも、外周連結バリア外かつ十分内側の写真帯域であれば正点として許可
                    let nx = Double(rx) / Double(max(1, refW - 1))
                    let ny = Double(ry) / Double(max(1, refH - 1))
                    guard nx >= 0.06 && nx <= 0.94 && ny >= 0.08 && ny <= 0.92 else { return false }
                    return !isConnectedBarrier(rx, ry)
                }

                // 1. 正プロンプト (label = 1.0, 上下3点分散)
                // 上端点が U-Net に削られていても拾えるよう、外周バリア外かつ安全帯域の上部にも分散配置
                var topPosY = box.minY + max(2, Int(Double(bh) * 0.22))
                if mode == .symmetricPointsOnly {
                    let yFloor = max(2, Int(Double(refH) * 0.14))
                    var yProbe = topPosY
                    while yProbe > yFloor && !isConnectedBarrier(cx, yProbe - 1) {
                        yProbe -= 1
                    }
                    topPosY = min(topPosY, max(yFloor, yProbe + Int(Double(refH) * 0.04)))
                }
                var posCandidates: [(Int, Int)] = []
                if let hints = v3SeedHints {
                    let hPt = isLeft ? hints.posPointL : hints.posPointR
                    posCandidates.append((hPt.x, hPt.y))
                }
                posCandidates.append((cx, cy))
                posCandidates.append((cx, topPosY))
                posCandidates.append((cx, box.minY + Int(Double(bh) * 0.72)))
                var seenPosY: [Int] = []
                for (px, py) in posCandidates where !seenPosY.contains(py) && isSafePositive(px, py) {
                    seenPosY.append(py)
                    pts.append((toSAMX(Double(px)), toSAMY(Double(py)), 1.0))
                    if seenPosY.count >= 3 { break }
                }
                if seenPosY.isEmpty {
                    let fallbackPt = v3SeedHints.map { isLeft ? $0.posPointL : $0.posPointR } ?? (cx, cy)
                    pts.append((toSAMX(Double(fallbackPt.0)), toSAMY(Double(fallbackPt.1)), 1.0))
                }

                // 2. 負プロンプト (label = 0.0):
                // (a) 対向側プリント中央（必須・密着カードでの左右癒着を抑止）
                let otherCx = (otherBox.minX + otherBox.maxX) / 2
                let otherCy = (otherBox.minY + otherBox.maxY) / 2
                pts.append((toSAMX(Double(otherCx)), toSAMY(Double(otherCy)), 0.0))

                // (b) カード四隅 + 上下中央谷間（v3 SeedHints がある場合は全面写真ガード済みの確実背景点のみを使用）
                if let hints = v3SeedHints {
                    for np in hints.bgNegPoints {
                        pts.append((toSAMX(Double(np.x)), toSAMY(Double(np.y)), 0.0))
                    }
                } else {
                    let cornerAndValleyCoords: [(nx: Double, ny: Double)] = [
                        (0.02, 0.02), (0.98, 0.02), (0.02, 0.98), (0.98, 0.98),
                        (Double(splitX) / Double(max(1, refW)), 0.06),
                        (Double(splitX) / Double(max(1, refW)), 0.96),
                    ]
                    for pt in cornerAndValleyCoords {
                        let rx = max(0, min(refW - 1, Int((pt.nx * Double(refW - 1)).rounded())))
                        let ry = max(0, min(refH - 1, Int((pt.ny * Double(refH - 1)).rounded())))
                        let isBgProb = probPhoto[ry * refW + rx] < 0.45
                        if isBgProb || isConnectedBarrier(rx, ry) {
                            pts.append((toSAMX(Double(rx)), toSAMY(Double(ry)), 0.0))
                        }
                    }
                }

                // (c) 対象プリント外周の確信度高い台紙帯への補助負点（残り枠内）
                func appendNegIfBg(_ rx: Int, _ ry: Int, threshold: Float = 0.15, verifyBackgroundRGB: Bool = true) {
                    guard rx >= 0, rx < refW, ry >= 0, ry < refH,
                          probPhoto[ry * refW + rx] < threshold else { return }
                    if let barrier, barrier.model.confidence >= 0.25 {
                        guard isConnectedBarrier(rx, ry) else { return }
                    }
                    if verifyBackgroundRGB, let cRGB = cardRGB, rgb.count >= srcW * srcH * 3 {
                        let sx = min(srcW - 1, max(0, rx * srcW / refW))
                        let sy = min(srcH - 1, max(0, ry * srcH / refH))
                        let idx = (sy * srcW + sx) * 3
                        let r = Double(rgb[idx]), g = Double(rgb[idx + 1]), b = Double(rgb[idx + 2])
                        let luma = (r + g + b) / 3.0
                        let cLuma = (cRGB.r + cRGB.g + cRGB.b) / 3.0
                        let isCardLike = max(abs(r - cRGB.r), max(abs(g - cRGB.g), abs(b - cRGB.b))) <= 42.0
                        let isScanLike = (luma >= 218.0 || luma <= 35.0)
                        let isBlackFrameOnBright = (cLuma >= 115.0 && luma <= 85.0)
                        guard isCardLike || isScanLike || isBlackFrameOnBright else { return }
                    }
                    pts.append((toSAMX(Double(rx)), toSAMY(Double(ry)), 0.0))
                }

                let padY = max(3, Int(Double(refH) * 0.035))
                appendNegIfBg(cx, box.minY - padY, verifyBackgroundRGB: true)
                appendNegIfBg(cx, box.maxY + padY, verifyBackgroundRGB: true)

                let maxPointBudget = (mode == .pointsAndBox) ? 12 : 14
                if pts.count > maxPointBudget {
                    pts = Array(pts.prefix(maxPointBudget))
                }

                if mode == .pointsAndBox {
                    // Box 上端は U-Net の上空削りを引きずらないよう、外周バリア手前まで最大 6% 上方に余裕を持たせる
                    let looseMinY: Int = {
                        let target = max(0, box.minY - max(2, Int(Double(refH) * 0.06)))
                        var yCur = box.minY
                        while yCur > target && !isConnectedBarrier(cx, yCur - 1) {
                            yCur -= 1
                        }
                        return yCur
                    }()
                    pts.append((toSAMX(Double(box.minX)), toSAMY(Double(looseMinY)), 2.0))
                    pts.append((toSAMX(Double(box.maxX + 1)), toSAMY(Double(box.maxY + 1)), 3.0))
                }
                return pts
            }

            func decodeWithPrompts(
                pts: [(x: Float, y: Float, label: Float)],
                box: IntBox,
                refMask: [Bool],
                isLeft: Bool
            ) -> SAMCandidateResult? {
                let pointCount = min(14, max(2, pts.count))
                guard let ptsArr = try? MLMultiArray(shape: [1, NSNumber(value: pointCount), 2], dataType: .float16),
                      let lblArr = try? MLMultiArray(shape: [1, NSNumber(value: pointCount)], dataType: .float16) else {
                    return nil
                }

                for i in 0..<pointCount {
                    ptsArr[[0, NSNumber(value: i), 0] as [NSNumber]] = NSNumber(value: pts[i].x)
                    ptsArr[[0, NSNumber(value: i), 1] as [NSNumber]] = NSNumber(value: pts[i].y)
                    lblArr[[0, NSNumber(value: i)] as [NSNumber]] = NSNumber(value: pts[i].label)
                }

                func runPromptAndDecode(
                    pEnc: MLModel,
                    mDec: MLModel,
                    eOutEmb: MLMultiArray,
                    eOutS0: MLMultiArray,
                    eOutS1: MLMultiArray
                ) -> (masks: MLMultiArray, scores: MLMultiArray?)? {
                    guard let pProvider = try? MLDictionaryFeatureProvider(dictionary: [
                        "points": MLFeatureValue(multiArray: ptsArr),
                        "labels": MLFeatureValue(multiArray: lblArr),
                    ]),
                    let pOut = try? pEnc.prediction(from: pProvider),
                    let sparseEmb = pOut.featureValue(for: "sparse_embeddings")?.multiArrayValue,
                    let denseEmb = pOut.featureValue(for: "dense_embeddings")?.multiArrayValue,
                    let decProvider = try? MLDictionaryFeatureProvider(dictionary: [
                        "image_embedding": MLFeatureValue(multiArray: eOutEmb),
                        "sparse_embedding": MLFeatureValue(multiArray: sparseEmb),
                        "dense_embedding": MLFeatureValue(multiArray: denseEmb),
                        "feats_s0": MLFeatureValue(multiArray: eOutS0),
                        "feats_s1": MLFeatureValue(multiArray: eOutS1),
                    ]),
                    let decOut = try? mDec.prediction(from: decProvider),
                    let masks = decOut.featureValue(for: "low_res_masks")?.multiArrayValue else {
                        return nil
                    }
                    let scores = decOut.featureValue(for: "scores")?.multiArrayValue
                    return (masks, scores)
                }

                let activePromptEnc = useCPUAndGPUAll
                    ? (cachedSam2PromptCPU ?? loadModel(name: "SAM2_1TinyPromptEncoderFLOAT16", cache: &cachedSam2PromptCPU, computeUnitsOverride: .cpuAndGPU) ?? initialPromptEnc)
                    : initialPromptEnc
                let activeDecoder = initialDecoder

                guard var decoded = runPromptAndDecode(
                    pEnc: activePromptEnc,
                    mDec: activeDecoder,
                    eOutEmb: imgEmb,
                    eOutS0: featsS0,
                    eOutS1: featsS1
                ) else {
                    return nil
                }

                let maskHasNaN = containsNonFinite(decoded.masks) || (decoded.scores.map { containsNonFinite($0) } ?? false)
                if maskHasNaN {
                    NSLog("[SAM2] Non-finite values detected in MaskDecoder output; falling back to .cpuAndGPU")
                    if !useCPUAndGPUAll,
                       let cpuEnc = cachedSam2EncoderCPU ?? loadModel(name: "SAM2_1TinyImageEncoderFLOAT16", cache: &cachedSam2EncoderCPU, computeUnitsOverride: .cpuAndGPU),
                       let retryEnc = try? cpuEnc.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": imgFeature])),
                       let rEmb = retryEnc.featureValue(for: "image_embedding")?.multiArrayValue,
                       let rS0 = retryEnc.featureValue(for: "feats_s0")?.multiArrayValue,
                       let rS1 = retryEnc.featureValue(for: "feats_s1")?.multiArrayValue,
                       let cpuPrompt = cachedSam2PromptCPU ?? loadModel(name: "SAM2_1TinyPromptEncoderFLOAT16", cache: &cachedSam2PromptCPU, computeUnitsOverride: .cpuAndGPU) {
                        imgEmb = rEmb; featsS0 = rS0; featsS1 = rS1; useCPUAndGPUAll = true
                        storeInteractiveEmbeddingCache(
                            cardRGB: rgb,
                            cardWidth: srcW,
                            cardHeight: srcH,
                            resizedW: resizedW,
                            resizedH: resizedH,
                            validW: validW,
                            validH: validH,
                            imageEmbedding: imgEmb,
                            featsS0: featsS0,
                            featsS1: featsS1,
                            usedCPUAndGPU: true
                        )
                        if let retryDec = runPromptAndDecode(pEnc: cpuPrompt, mDec: activeDecoder, eOutEmb: imgEmb, eOutS0: featsS0, eOutS1: featsS1),
                           !containsNonFinite(retryDec.masks) {
                            decoded = retryDec
                        } else if let cpuOnlyDec = cachedSam2DecoderCPU ?? loadModel(name: "SAM2_1TinyMaskDecoderFLOAT16", cache: &cachedSam2DecoderCPU, computeUnitsOverride: .cpuOnly),
                                  let cpuOnlyRes = runPromptAndDecode(pEnc: cpuPrompt, mDec: cpuOnlyDec, eOutEmb: imgEmb, eOutS0: featsS0, eOutS1: featsS1),
                                  !containsNonFinite(cpuOnlyRes.masks) {
                            decoded = cpuOnlyRes
                        } else {
                            return nil
                        }
                    } else if let cpuOnlyDec = cachedSam2DecoderCPU ?? loadModel(name: "SAM2_1TinyMaskDecoderFLOAT16", cache: &cachedSam2DecoderCPU, computeUnitsOverride: .cpuOnly),
                              let cpuOnlyRes = runPromptAndDecode(pEnc: activePromptEnc, mDec: cpuOnlyDec, eOutEmb: imgEmb, eOutS0: featsS0, eOutS1: featsS1),
                              !containsNonFinite(cpuOnlyRes.masks) {
                        decoded = cpuOnlyRes
                    } else {
                        return nil
                    }
                }

                let masks = decoded.masks
                let cCount = masks.shape[1].intValue
                let sC = masks.strides[1].intValue
                let sY = masks.strides[2].intValue
                let sX = masks.strides[3].intValue
                let isFP16 = (masks.dataType == .float16)

                var candScores = [Double](repeating: 0.5, count: cCount)
                if let scoreArr = decoded.scores {
                    let sStrideK = scoreArr.strides.last?.intValue ?? 1
                    let sCount = min(cCount, scoreArr.shape.last?.intValue ?? cCount)
                    if scoreArr.dataType == .float16 {
                        let sPtr16 = scoreArr.dataPointer.assumingMemoryBound(to: Float16.self)
                        for k in 0..<sCount {
                            let val = Double(sPtr16[k * sStrideK])
                            if val.isFinite {
                                candScores[k] = min(1.0, max(0.0, val))
                            }
                        }
                    } else {
                        let sPtr32 = scoreArr.dataPointer.assumingMemoryBound(to: Float.self)
                        for k in 0..<sCount {
                            let val = Double(sPtr32[k * sStrideK])
                            if val.isFinite {
                                candScores[k] = min(1.0, max(0.0, val))
                            }
                        }
                    }
                }

                var candidates: [SAMCandidateResult] = []
                candidates.reserveCapacity(cCount)
                let totalValidArea = max(1, validW * validH)

                for k in 0..<cCount {
                    var raw = [Bool](repeating: false, count: validW * validH)
                    var rawSigmoid = [Float](repeating: 0, count: validW * validH)
                    if isFP16 {
                        let ptr16 = masks.dataPointer.assumingMemoryBound(to: Float16.self)
                        let cOff = k * sC
                        for y in 0..<validH {
                            let yOff = cOff + y * sY
                            let row = y * validW
                            for x in 0..<validW {
                                let logit = Float(ptr16[yOff + x * sX])
                                let p: Float = logit.isFinite ? (1.0 / (1.0 + expf(-max(-16.0, min(16.0, logit))))) : 0.0
                                rawSigmoid[row + x] = p
                                if p >= 0.5 { raw[row + x] = true }
                            }
                        }
                    } else {
                        let ptr32 = masks.dataPointer.assumingMemoryBound(to: Float.self)
                        let cOff = k * sC
                        for y in 0..<validH {
                            let yOff = cOff + y * sY
                            let row = y * validW
                            for x in 0..<validW {
                                let logit = ptr32[yOff + x * sX]
                                let p: Float = logit.isFinite ? (1.0 / (1.0 + expf(-max(-16.0, min(16.0, logit))))) : 0.0
                                rawSigmoid[row + x] = p
                                if p >= 0.5 { raw[row + x] = true }
                            }
                        }
                    }

                    let filled = hvConvexFill(raw, w: validW, h: validH)
                    // 境界周辺の連続確率遷移は保持し、穴埋め内部・孤立ノイズのみ補正
                    var softProb = rawSigmoid
                    for i in 0..<(validW * validH) {
                        if filled[i] && !raw[i] {
                            softProb[i] = max(softProb[i], 0.95)
                        } else if !filled[i] && raw[i] {
                            softProb[i] = 0.0
                        }
                    }

                    guard let samBox = robustBoundingBox(mask: filled, w: validW, h: validH) else { continue }
                    let area = filled.reduce(0) { $0 + ($1 ? 1 : 0) }
                    let areaRatio = Double(area) / Double(totalValidArea)
                    guard areaRatio >= 0.14 && areaRatio <= 0.49 else { continue }

                    // 中央分割線越境率チェック
                    var crossCount = 0
                    var barrierHits = 0
                    for y in samBox.minY...samBox.maxY {
                        let row = y * validW
                        let ny = Double(y) / Double(max(1, validH - 1))
                        for x in samBox.minX...samBox.maxX where filled[row + x] {
                            if (isLeft && x > splitXValid + 1) || (!isLeft && x < splitXValid - 1) {
                                crossCount += 1
                            }
                            if let barrier, barrier.model.confidence >= 0.25 {
                                let nx = Double(x) / Double(max(1, validW - 1))
                                if barrier.isConnectedBarrierAt(normX: nx, normY: ny) {
                                    barrierHits += 1
                                }
                            }
                        }
                    }
                    let crossRatio = Double(crossCount) / Double(max(1, area))
                    let barrierRatio = Double(barrierHits) / Double(max(1, area))
                    guard crossRatio <= 0.08 && barrierRatio <= 0.14 else { continue }

                    let iou = computeIoU(filled, w: validW, h: validH, refMask: refMask, refW: refW, refH: refH)
                    let boxArea = max(1, (samBox.maxX - samBox.minX + 1) * (samBox.maxY - samBox.minY + 1))
                    let fillRatio = min(1.0, Double(area) / Double(boxArea))
                    // 人物やカーテンのみを切り抜いた非凸・切り絵シルエットを棄却（印画紙枠は必ず高い充填率を持つ）
                    guard fillRatio >= 0.78 else { continue }
                    let areaPrior: Double = (areaRatio >= 0.25 && areaRatio <= 0.46)
                        ? 1.0
                        : (areaRatio < 0.25 ? max(0.0, 1.0 - (0.25 - areaRatio) * 6.0) : max(0.0, 1.0 - (areaRatio - 0.46) * 8.0))
                    let composite = iou * 0.45
                        + fillRatio * 0.22
                        + candScores[k] * 0.15
                        + areaPrior * 0.10
                        + (1.0 - min(1.0, crossRatio * 6.0)) * 0.08
                        - barrierRatio * 0.40
                    candidates.append(SAMCandidateResult(mask: filled, softProb: softProb, box: samBox, area: area, iou: iou, composite: composite))
                }
                return selectBestSAMCandidate(candidates: candidates, w: validW, h: validH, promptBox: box, refW: refW, refH: refH)
            }

            func decodeSideWithFallback(box: IntBox, otherBox: IntBox, refMask: [Bool], isLeft: Bool) -> SAMCandidateResult? {
                let ptsBox = buildPromptPoints(box: box, otherBox: otherBox, refMask: refMask, isLeft: isLeft, mode: .pointsAndBox)
                return decodeWithPrompts(pts: ptsBox, box: box, refMask: refMask, isLeft: isLeft)
            }

            func toRefMinY(_ validY: Int) -> Int {
                max(0, min(refH - 1, Int(floor(Double(validY) / Double(validH) * Double(refH)))))
            }
            func toRefMaxY(_ validY: Int) -> Int {
                max(0, min(refH - 1, Int(ceil(Double(validY + 1) / Double(validH) * Double(refH))) - 1))
            }

            // Step C: パス 1 推論 ＋ 片側失敗救済 ＋ 同一 image_embedding による高さ不整合の 2 パス自己修復
            // （手貼りカードでは L/R で垂直位置のみ 10〜25px 段差がつくため、絶対 Y 座標ではなくプリント高さの有意差でのみ補正する）
            var candL = decodeSideWithFallback(box: boxL, otherBox: boxR, refMask: refMaskL, isLeft: true)
            var candR = decodeSideWithFallback(box: boxR, otherBox: boxL, refMask: refMaskR, isLeft: false)

            if let l = candL, candR == nil {
                let sy0 = toRefMinY(l.box.minY)
                let sy1 = toRefMaxY(l.box.maxY)
                if sy1 > sy0 + 8 {
                    let syncBoxR = IntBox(minX: boxR.minX, minY: sy0, maxX: boxR.maxX, maxY: sy1)
                    candR = decodeSideWithFallback(box: syncBoxR, otherBox: boxL, refMask: refMaskR, isLeft: false)
                }
            } else if let r = candR, candL == nil {
                let sy0 = toRefMinY(r.box.minY)
                let sy1 = toRefMaxY(r.box.maxY)
                if sy1 > sy0 + 8 {
                    let syncBoxL = IntBox(minX: boxL.minX, minY: sy0, maxX: boxL.maxX, maxY: sy1)
                    candL = decodeSideWithFallback(box: syncBoxL, otherBox: boxR, refMask: refMaskL, isLeft: true)
                }
            }

            guard var resL = candL, var resR = candR else {
                return nil
            }

            let hL = resL.box.maxY - resL.box.minY + 1
            let hR = resR.box.maxY - resR.box.minY + 1
            let diffH = abs(hL - hR)
            let tolH = max(6, min(hL, hR) / 12)

            if diffH >= tolH {
                let scoreDiff = resL.composite - resR.composite
                let trustLeft: Bool
                if abs(scoreDiff) >= 0.03 {
                    trustLeft = scoreDiff > 0
                } else {
                    // スコアが同等の場合、U-Netのプロンプト高さ（expectedH）に近い方を優先する（上端が削れて小さくなった誤検出を優先しない）
                    let expectedHL = Double(boxL.maxY - boxL.minY + 1) / Double(refH) * Double(validH)
                    let expectedHR = Double(boxR.maxY - boxR.minY + 1) / Double(refH) * Double(validH)
                    let diffExpectedL = abs(Double(hL) - expectedHL)
                    let diffExpectedR = abs(Double(hR) - expectedHR)
                    if abs(diffExpectedL - diffExpectedR) >= 2.0 {
                        trustLeft = diffExpectedL < diffExpectedR
                    } else {
                        trustLeft = hL >= hR
                    }
                }
                let trust = trustLeft ? resL : resR
                let bad = trustLeft ? resR : resL
                let trustH = trust.box.maxY - trust.box.minY + 1
                let targetRefH = max(16, Int((Double(trustH) / Double(validH) * Double(refH)).rounded()))

                let badRefMinY = toRefMinY(bad.box.minY)
                let badRefMaxY = toRefMaxY(bad.box.maxY)
                let deltaTop = abs(bad.box.minY - trust.box.minY)
                let deltaBot = abs(bad.box.maxY - trust.box.maxY)

                let adjMinY: Int
                let adjMaxY: Int
                if deltaBot >= deltaTop {
                    adjMinY = badRefMinY
                    adjMaxY = min(refH - 1, adjMinY + targetRefH - 1)
                } else {
                    adjMaxY = badRefMaxY
                    adjMinY = max(0, adjMaxY - targetRefH + 1)
                }

                if adjMaxY > adjMinY + 8 {
                    if trustLeft {
                        let retryBoxR = IntBox(minX: boxR.minX, minY: adjMinY, maxX: boxR.maxX, maxY: adjMaxY)
                        if let retryR = decodeSideWithFallback(box: retryBoxR, otherBox: boxL, refMask: refMaskR, isLeft: false) {
                            let newHR = retryR.box.maxY - retryR.box.minY + 1
                            if abs(hL - newHR) < diffH {
                                resR = retryR
                            }
                        }
                    } else {
                        let retryBoxL = IntBox(minX: boxL.minX, minY: adjMinY, maxX: boxL.maxX, maxY: adjMaxY)
                        if let retryL = decodeSideWithFallback(box: retryBoxL, otherBox: boxR, refMask: refMaskL, isLeft: true) {
                            let newHL = retryL.box.maxY - retryL.box.minY + 1
                            if abs(newHL - hR) < diffH {
                                resL = retryL
                            }
                        }
                    }
                }
            }

            return RefinedMasks(
                maskL: resL.mask,
                maskR: resR.mask,
                probL: resL.softProb,
                probR: resR.softProb,
                w: validW,
                h: validH
            )
        } catch {
            return nil
        }
    }

    func makeTopLeftPaddedCGImage(_ src: CGImage, targetSize: Int, drawW: Int, drawH: Int) -> CGImage? {
        guard let ctx = CGContext(
            data: nil,
            width: targetSize,
            height: targetSize,
            bitsPerComponent: 8,
            bytesPerRow: targetSize * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: targetSize, height: targetSize))
        ctx.interpolationQuality = .medium
        // CGContext は左下原点のため、y = targetSize - drawH で画像上端が (0, 0) に一致する
        ctx.draw(src, in: CGRect(x: 0, y: targetSize - drawH, width: drawW, height: drawH))
        return ctx.makeImage()
    }

    func hvConvexFill(_ raw: [Bool], w: Int, h: Int) -> [Bool] {
        // 1. 最大連結成分抽出
        let cc = largestConnectedComponent(raw, w: w, h: h)
        // 2. 軽い 3x3 Opening (Min -> Max) で外側のヒゲ除去
        var eroded = [Bool](repeating: false, count: w * h)
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let idx = y * w + x
                if cc[idx] && cc[idx - 1] && cc[idx + 1] && cc[idx - w] && cc[idx + w] {
                    eroded[idx] = true
                }
            }
        }
        var out = eroded
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) where eroded[y * w + x] {
                let idx = y * w + x
                out[idx - 1] = true; out[idx + 1] = true
                out[idx - w] = true; out[idx + w] = true
            }
        }

        // 3. 水平スキャンライン埋め
        for y in 0..<h {
            let row = y * w
            var minX = w, maxX = -1
            for x in 0..<w where out[row + x] {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
            }
            if maxX > minX {
                for x in minX...maxX { out[row + x] = true }
            }
        }

        // 4. 垂直スキャンライン埋め
        for x in 0..<w {
            var minY = h, maxY = -1
            for y in 0..<h where out[y * w + x] {
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
            if maxY > minY {
                for y in minY...maxY { out[y * w + x] = true }
            }
        }
        return out
    }

    /// SAM 2.1 Tiny の複数候補マスクから複合品質スコアと境界妥当性で最良候補を選別
    func selectBestSAMCandidate(
        candidates: [SAMCandidateResult],
        w: Int,
        h: Int,
        promptBox: IntBox,
        refW: Int,
        refH: Int
    ) -> SAMCandidateResult? {
        let valid = candidates.filter {
            $0.iou >= 0.62 && isAcceptableSAMMask($0.mask, w: w, h: h, promptBox: promptBox, refW: refW, refH: refH)
        }
        guard let best = valid.max(by: { $0.composite < $1.composite }) else { return nil }
        return best
    }

    func isAcceptableSAMMask(
        _ mask: [Bool],
        w: Int,
        h: Int,
        promptBox: IntBox,
        refW: Int,
        refH: Int
    ) -> Bool {
        guard let samBox = robustBoundingBox(mask: mask, w: w, h: h) else { return false }
        let expectedW = Double(promptBox.maxX - promptBox.minX + 1) / Double(refW) * Double(w)
        let expectedH = Double(promptBox.maxY - promptBox.minY + 1) / Double(refH) * Double(h)
        guard expectedW >= 8, expectedH >= 8 else { return false }
        let samW = Double(samBox.maxX - samBox.minX + 1)
        let samH = Double(samBox.maxY - samBox.minY + 1)
        guard samW >= expectedW * 0.78 && samW <= expectedW * 1.18
            && samH >= expectedH * 0.78 && samH <= expectedH * 1.22 else {
            return false
        }
        let area = Double(mask.reduce(0) { $0 + ($1 ? 1 : 0) })
        guard area >= (expectedW * expectedH) * 0.72 else {
            return false
        }
        let expectedCx = (Double(promptBox.minX + promptBox.maxX) * 0.5 + 0.5) / Double(refW) * Double(w)
        let expectedCy = (Double(promptBox.minY + promptBox.maxY) * 0.5 + 0.5) / Double(refH) * Double(h)
        let samCx = Double(samBox.minX + samBox.maxX) * 0.5 + 0.5
        let samCy = Double(samBox.minY + samBox.maxY) * 0.5 + 0.5
        return abs(samCx - expectedCx) <= expectedW * 0.12
            && abs(samCy - expectedCy) <= expectedH * 0.14
    }

    func computeIoU(_ mask: [Bool], w: Int, h: Int, refMask: [Bool], refW: Int, refH: Int) -> Double {
        var inter = 0
        var union = 0
        for y in 0..<h {
            let ry = min(refH - 1, y * refH / h)
            for x in 0..<w {
                let rx = min(refW - 1, x * refW / w)
                let a = mask[y * w + x]
                let b = refMask[ry * refW + rx]
                if a && b { inter += 1 }
                if a || b { union += 1 }
            }
        }
        return union > 0 ? Double(inter) / Double(union) : 0.0
    }

    func smoothProbFromMask(_ mask: [Bool], w: Int, h: Int) -> [Float] {
        var prob = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let y0 = max(0, y - 1), y1 = min(h - 1, y + 1)
            for x in 0..<w {
                let x0 = max(0, x - 1), x1 = min(w - 1, x + 1)
                var sum: Float = 0
                var cnt: Float = 0
                for yy in y0...y1 {
                    for xx in x0...x1 {
                        sum += mask[yy * w + xx] ? 1.0 : 0.0
                        cnt += 1.0
                    }
                }
                prob[y * w + x] = sum / cnt
            }
        }
        return prob
    }

}
