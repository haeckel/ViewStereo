import CryptoKit
import Foundation
import StereoStudioCore

// MARK: - Cross-Eye Patching Domain Types

/// Cross-Eye Patching（片側破損の相互補完）の対象眼モード
enum StereoCrossEyeTargetEye: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "Auto"
    case leftToRight = "Left → Right"
    case rightToLeft = "Right → Left"

    var id: String { rawValue }
}

/// 手動補正ストロークのモード（優先順位: Exclude > Include > Auto）
enum StereoCrossEyeBrushMode: String, Codable, Sendable {
    case include
    case exclude
}

/// 手動補正ストロークの対象眼
enum StereoCrossEyeEyeSide: String, Codable, Sendable {
    case left
    case right
}

/// 正規化座標（0.0...1.0）のストローク点
struct StereoCrossEyeStrokePoint: Codable, Equatable, Sendable {
    let x: Double
    let y: Double
}

/// 解像度非依存の手動補正ブラシストローク（プレビュー・フル解像度・書き出し共通）
struct StereoCrossEyeStroke: Codable, Equatable, Sendable {
    let side: StereoCrossEyeEyeSide
    let mode: StereoCrossEyeBrushMode
    /// 短辺に対する正規化ブラシ半径（0.002...0.25）
    let radiusNorm: Double
    let points: [StereoCrossEyeStrokePoint]
}

/// Cross-Eye Patching の設定オプション（FolderItemSettings / .vstereo v2 永続化対象）
struct StereoCrossEyePatchOptions: Codable, Equatable, Sendable {
    var isEnabled: Bool = false
    var targetEye: StereoCrossEyeTargetEye = .auto
    var detectRedWatermark: Bool = true
    var detectDefects: Bool = true
    var manualStrokes: [StereoCrossEyeStroke] = []

    var isIdentity: Bool {
        !isEnabled
    }

    /// StereoPreviewCache.makeRecipeSignature 向けの署名断片（OFF 時は空文字で既存キャッシュと 100% 互換）
    var recipeSignatureFragment: String {
        guard isEnabled else { return "" }
        let flags = "\(detectRedWatermark ? 1 : 0)\(detectDefects ? 1 : 0)"
        if manualStrokes.isEmpty {
            return "cep:\(targetEye.rawValue):\(flags)"
        }
        var hasher = SHA256()
        for s in manualStrokes {
            let header = "\(s.side.rawValue)|\(s.mode.rawValue)|\(String(format: "%.4f", s.radiusNorm))|"
            hasher.update(data: Data(header.utf8))
            for pt in s.points {
                let pStr = String(format: "%.4f,%.4f;", pt.x, pt.y)
                hasher.update(data: Data(pStr.utf8))
            }
        }
        let digest = hasher.finalize().prefix(6).map { String(format: "%02x", $0) }.joined()
        return "cep:\(targetEye.rawValue):\(flags):\(digest)"
    }
}

/// 3 系統マスク＋オクルージョン除外の結果
struct StereoCrossEyePatchMasks: Sendable {
    let width: Int
    let height: Int
    /// 左眼を右眼から補完するマスク（255 = 対象, 0 = 対象外）
    let repairLeftMask: [UInt8]
    /// 右眼を左眼から補完するマスク（255 = 対象, 0 = 対象外）
    let repairRightMask: [UInt8]
    let leftPixelCount: Int
    let rightPixelCount: Int
    let occludedSkippedCount: Int
}

/// Cross-Eye Patching 実行結果
struct StereoCrossEyePatchResult: Sendable {
    let leftRGB: [UInt8]
    let rightRGB: [UInt8]
    let masks: StereoCrossEyePatchMasks
    let wasBypassed: Bool
    let patchedLeftPixels: Int
    let patchedRightPixels: Int
}

// MARK: - Cross-Eye Patching Engine (CPU BBox-Localized, No Additional ML Models)

/// 既存 RAFT 双方向フロー（`StudioRAFTFlowResult`）と CIE Lab 色空間を再利用して、
/// 片側破損（赤透かし・点欠損・破れ・手動マスク）を対向眼の実画素から相互補完するエンジン。
enum StereoCrossEyePatcher {

    /// オプション・フロー・Δtx に基づいて片側破損を相互補完する。
    /// - `options.isEnabled == false` または対象画素 0 件時は元 RGB 配列をビット完全一致で返却する。
    nonisolated static func patch(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width: Int,
        height: Int,
        flow: StudioRAFTFlowResult?,
        isSwapped: Bool = false,
        shiftDeltaX: Double = 0.0,
        cardMask: [UInt8]? = nil,
        options: StereoCrossEyePatchOptions
    ) -> StereoCrossEyePatchResult {
        let pixelCount = width * height
        let emptyMasks = StereoCrossEyePatchMasks(
            width: width,
            height: height,
            repairLeftMask: [],
            repairRightMask: [],
            leftPixelCount: 0,
            rightPixelCount: 0,
            occludedSkippedCount: 0
        )
        guard options.isEnabled,
              width >= 16, height >= 16,
              leftRGB.count == pixelCount * 3,
              rightRGB.count == pixelCount * 3,
              let flow else {
            if options.isEnabled {
                NSLog("[CrossEye] patch bypassed early: size=%dx%d hasFlow=%@ strokes=%d",
                      width, height, flow != nil ? "Y" : "N", options.manualStrokes.count)
            }
            return StereoCrossEyePatchResult(
                leftRGB: leftRGB,
                rightRGB: rightRGB,
                masks: emptyMasks,
                wasBypassed: true,
                patchedLeftPixels: 0,
                patchedRightPixels: 0
            )
        }

        let masks = buildMasks(
            leftRGB: leftRGB,
            rightRGB: rightRGB,
            width: width,
            height: height,
            flow: flow,
            isSwapped: isSwapped,
            shiftDeltaX: shiftDeltaX,
            cardMask: cardMask,
            options: options
        )

        guard masks.leftPixelCount > 0 || masks.rightPixelCount > 0 else {
            return StereoCrossEyePatchResult(
                leftRGB: leftRGB,
                rightRGB: rightRGB,
                masks: masks,
                wasBypassed: true,
                patchedLeftPixels: 0,
                patchedRightPixels: 0
            )
        }

        var outL = leftRGB
        var outR = rightRGB
        var patchedL = 0
        var patchedR = 0

        let dtx = isSwapped ? -shiftDeltaX : shiftDeltaX

        // 右眼の破損を左眼から補完（R→L フローを使用）
        if masks.rightPixelCount > 0 {
            patchedR = transferAndBlend(
                targetRGB: &outR,
                sourceRGB: leftRGB,
                targetMask: masks.repairRightMask,
                sourceMask: masks.repairLeftMask,
                width: width,
                height: height,
                flow: flow,
                targetIsLeft: false,
                shiftDeltaX: dtx,
                cardMask: cardMask
            )
        }

        // 左眼の破損を右眼から補完（L→R フローを使用）
        if masks.leftPixelCount > 0 {
            patchedL = transferAndBlend(
                targetRGB: &outL,
                sourceRGB: rightRGB,
                targetMask: masks.repairLeftMask,
                sourceMask: masks.repairRightMask,
                width: width,
                height: height,
                flow: flow,
                targetIsLeft: true,
                shiftDeltaX: dtx,
                cardMask: cardMask
            )
        }

        let bypassed = (patchedL == 0 && patchedR == 0)
        NSLog("[CrossEye] patch done: size=%dx%d strokes=%d maskL=%d maskR=%d skipped=%d patchedL=%d patchedR=%d bypassed=%@",
              width, height, options.manualStrokes.count, masks.leftPixelCount, masks.rightPixelCount,
              masks.occludedSkippedCount, patchedL, patchedR, bypassed ? "Y" : "N")
        return StereoCrossEyePatchResult(
            leftRGB: bypassed ? leftRGB : outL,
            rightRGB: bypassed ? rightRGB : outR,
            masks: masks,
            wasBypassed: bypassed,
            patchedLeftPixels: patchedL,
            patchedRightPixels: patchedR
        )
    }

    /// 3 系統マスク（赤透かし／点欠損・破れ／手動補正）＋オクルージョン除外マスクを生成する。
    nonisolated static func buildMasks(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width: Int,
        height: Int,
        flow: StudioRAFTFlowResult,
        isSwapped: Bool = false,
        shiftDeltaX: Double = 0.0,
        cardMask: [UInt8]? = nil,
        options: StereoCrossEyePatchOptions
    ) -> StereoCrossEyePatchMasks {
        let pixelCount = width * height
        guard width >= 16, height >= 16,
              leftRGB.count == pixelCount * 3,
              rightRGB.count == pixelCount * 3 else {
            return StereoCrossEyePatchMasks(
                width: width, height: height,
                repairLeftMask: [], repairRightMask: [],
                leftPixelCount: 0, rightPixelCount: 0, occludedSkippedCount: 0
            )
        }

        let dtx = isSwapped ? -shiftDeltaX : shiftDeltaX
        let allowLeftRepair = (options.targetEye == .auto || options.targetEye == .rightToLeft)
        let allowRightRepair = (options.targetEye == .auto || options.targetEye == .leftToRight)

        var autoL = [UInt8](repeating: 0, count: pixelCount)
        var autoR = [UInt8](repeating: 0, count: pixelCount)

        // 1. 系統 A: 赤透かし・スタンプ検出（RAFT 双方向対応点での Lab 差で手彩色赤被写体を保護）
        if options.detectRedWatermark {
            if allowRightRepair {
                let redR = detectRedWatermarkMask(
                    targetRGB: rightRGB, sourceRGB: leftRGB,
                    width: width, height: height,
                    flow: flow, targetIsLeft: false, shiftDeltaX: dtx, cardMask: cardMask
                )
                for i in 0..<pixelCount where redR[i] != 0 { autoR[i] = 255 }
            }
            if allowLeftRepair {
                let redL = detectRedWatermarkMask(
                    targetRGB: leftRGB, sourceRGB: rightRGB,
                    width: width, height: height,
                    flow: flow, targetIsLeft: true, shiftDeltaX: dtx, cardMask: cardMask
                )
                for i in 0..<pixelCount where redL[i] != 0 { autoL[i] = 255 }
            }
        }

        // 2. 系統 B: 点欠損・黒カビ・白傷・破れ検出（FB スパイク・局所輝度乖離を保持、単眼孤立島除去とは分離）
        if options.detectDefects {
            if allowRightRepair {
                let defR = detectUnilateralDefectMask(
                    targetRGB: rightRGB, sourceRGB: leftRGB,
                    width: width, height: height,
                    flow: flow, targetIsLeft: false, shiftDeltaX: dtx, cardMask: cardMask
                )
                for i in 0..<pixelCount where defR[i] != 0 { autoR[i] = 255 }
            }
            if allowLeftRepair {
                let defL = detectUnilateralDefectMask(
                    targetRGB: leftRGB, sourceRGB: rightRGB,
                    width: width, height: height,
                    flow: flow, targetIsLeft: true, shiftDeltaX: dtx, cardMask: cardMask
                )
                for i in 0..<pixelCount where defL[i] != 0 { autoL[i] = 255 }
            }
        }

        // 3. 系統 C: 手動ストローク（優先順位: Manual Exclude > Manual Include > Auto）
        var manualIncL = [UInt8](repeating: 0, count: pixelCount)
        var manualExcL = [UInt8](repeating: 0, count: pixelCount)
        var manualIncR = [UInt8](repeating: 0, count: pixelCount)
        var manualExcR = [UInt8](repeating: 0, count: pixelCount)

        for stroke in options.manualStrokes {
            switch (stroke.side, stroke.mode) {
            case (.left, .include):
                rasterizeStroke(stroke, into: &manualIncL, width: width, height: height)
            case (.left, .exclude):
                rasterizeStroke(stroke, into: &manualExcL, width: width, height: height)
            case (.right, .include):
                rasterizeStroke(stroke, into: &manualIncR, width: width, height: height)
            case (.right, .exclude):
                rasterizeStroke(stroke, into: &manualExcR, width: width, height: height)
            }
        }

        var finalL = [UInt8](repeating: 0, count: pixelCount)
        var finalR = [UInt8](repeating: 0, count: pixelCount)
        for i in 0..<pixelCount {
            if allowLeftRepair {
                if manualExcL[i] != 0 {
                    finalL[i] = 0
                } else if manualIncL[i] != 0 || autoL[i] != 0 {
                    finalL[i] = 255
                }
            }
            if allowRightRepair {
                if manualExcR[i] != 0 {
                    finalR[i] = 0
                } else if manualIncR[i] != 0 || autoR[i] != 0 {
                    finalR[i] = 255
                }
            }
        }

        // 4. オクルージョン・両眼同時欠損・cardMask 外の除外ゲート
        var skipped = 0
        let rawL = finalL
        let rawR = finalR

        if allowLeftRepair {
            skipped += applyOcclusionAndBilateralGate(
                targetMask: &finalL,
                sourceMask: rawR,
                manualIncludeMask: manualIncL,
                width: width,
                height: height,
                flow: flow,
                targetIsLeft: true,
                shiftDeltaX: dtx,
                cardMask: cardMask
            )
        }
        if allowRightRepair {
            skipped += applyOcclusionAndBilateralGate(
                targetMask: &finalR,
                sourceMask: rawL,
                manualIncludeMask: manualIncR,
                width: width,
                height: height,
                flow: flow,
                targetIsLeft: false,
                shiftDeltaX: dtx,
                cardMask: cardMask
            )
        }

        var countL = 0
        var countR = 0
        for i in 0..<pixelCount {
            if finalL[i] != 0 { countL += 1 }
            if finalR[i] != 0 { countR += 1 }
        }

        return StereoCrossEyePatchMasks(
            width: width,
            height: height,
            repairLeftMask: finalL,
            repairRightMask: finalR,
            leftPixelCount: countL,
            rightPixelCount: countR,
            occludedSkippedCount: skipped
        )
    }

    /// プレビュー用: 自動・手動候補マスクを半透明ハイライト＋境界強調でオーバーレイ描画する
    nonisolated static func applyCandidateOverlay(
        leftRGB: inout [UInt8],
        rightRGB: inout [UInt8],
        masks: StereoCrossEyePatchMasks
    ) {
        let w = masks.width
        let h = masks.height
        let count = w * h
        guard count > 0,
              leftRGB.count == count * 3,
              rightRGB.count == count * 3 else { return }

        @inline(__always)
        func isBorder(_ mask: [UInt8], _ x: Int, _ y: Int) -> Bool {
            if x == 0 || y == 0 || x == w - 1 || y == h - 1 { return true }
            let i = y * w + x
            return mask[i - 1] == 0 || mask[i + 1] == 0 || mask[i - w] == 0 || mask[i + w] == 0
        }

        // 左眼修復対象: シアン系 (0, 220, 255)、右眼修復対象: マゼンタ系 (255, 50, 180)
        if masks.repairLeftMask.count == count {
            for y in 0..<h {
                let row = y * w
                for x in 0..<w {
                    let i = row + x
                    guard masks.repairLeftMask[i] != 0 else { continue }
                    let p = i * 3
                    if isBorder(masks.repairLeftMask, x, y) {
                        leftRGB[p] = 0; leftRGB[p + 1] = 240; leftRGB[p + 2] = 255
                    } else {
                        leftRGB[p]     = UInt8((Int(leftRGB[p])     * 45 + 0   * 55) / 100)
                        leftRGB[p + 1] = UInt8((Int(leftRGB[p + 1]) * 45 + 220 * 55) / 100)
                        leftRGB[p + 2] = UInt8((Int(leftRGB[p + 2]) * 45 + 255 * 55) / 100)
                    }
                }
            }
        }
        if masks.repairRightMask.count == count {
            for y in 0..<h {
                let row = y * w
                for x in 0..<w {
                    let i = row + x
                    guard masks.repairRightMask[i] != 0 else { continue }
                    let p = i * 3
                    if isBorder(masks.repairRightMask, x, y) {
                        rightRGB[p] = 255; rightRGB[p + 1] = 40; rightRGB[p + 2] = 190
                    } else {
                        rightRGB[p]     = UInt8((Int(rightRGB[p])     * 45 + 255 * 55) / 100)
                        rightRGB[p + 1] = UInt8((Int(rightRGB[p + 1]) * 45 + 50  * 55) / 100)
                        rightRGB[p + 2] = UInt8((Int(rightRGB[p + 2]) * 45 + 180 * 55) / 100)
                    }
                }
            }
        }
    }

    // MARK: - Flow Sampling Helpers

    @inline(__always)
    private static func sampleFlow(
        flow: StudioRAFTFlowResult,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        targetIsLeft: Bool,
        shiftDeltaX: Double
    ) -> (dx: Double, dy: Double, fbErr: Double) {
        let fw = flow.flowWidth
        let fh = flow.flowHeight
        let fx = (Double(x) + 0.5) * Double(fw) / Double(width) - 0.5
        let fy = (Double(y) + 0.5) * Double(fh) / Double(height) - 0.5
        let cx = min(max(fx, 0.0), Double(fw - 1))
        let cy = min(max(fy, 0.0), Double(fh - 1))
        let x0 = Int(cx)
        let y0 = Int(cy)
        let x1 = min(x0 + 1, fw - 1)
        let y1 = min(y0 + 1, fh - 1)
        let ax = cx - Double(x0)
        let ay = cy - Double(y0)

        let w00 = (1.0 - ax) * (1.0 - ay)
        let w10 = ax * (1.0 - ay)
        let w01 = (1.0 - ax) * ay
        let w11 = ax * ay

        let i00 = y0 * fw + x0
        let i10 = y0 * fw + x1
        let i01 = y1 * fw + x0
        let i11 = y1 * fw + x1

        let scaleX = Double(width) / Double(max(1, flow.sourceWidth))
        let scaleY = Double(height) / Double(max(1, flow.sourceHeight))

        let arrX: [Float]
        let arrY: [Float]
        let signShift: Double
        if targetIsLeft {
            arrX = flow.forwardX
            arrY = flow.forwardY
            signShift = 1.0
        } else if let bx = flow.backwardX, let by = flow.backwardY {
            arrX = bx
            arrY = by
            signShift = -1.0
        } else {
            // 逆フロー欠如時は -forward を近似使用
            arrX = flow.forwardX
            arrY = flow.forwardY
            let rawX = (Double(arrX[i00]) * w00 + Double(arrX[i10]) * w10 + Double(arrX[i01]) * w01 + Double(arrX[i11]) * w11) * scaleX
            let rawY = (Double(arrY[i00]) * w00 + Double(arrY[i10]) * w10 + Double(arrY[i01]) * w01 + Double(arrY[i11]) * w11) * scaleY
            return (-rawX - shiftDeltaX, -rawY, 0.0)
        }

        let rawX = (Double(arrX[i00]) * w00 + Double(arrX[i10]) * w10 + Double(arrX[i01]) * w01 + Double(arrX[i11]) * w11) * scaleX
        let rawY = (Double(arrY[i00]) * w00 + Double(arrY[i10]) * w10 + Double(arrY[i01]) * w01 + Double(arrY[i11]) * w11) * scaleY

        let fbErr: Double
        if let fb = flow.fbConsistencyError {
            fbErr = (Double(fb[i00]) * w00 + Double(fb[i10]) * w10 + Double(fb[i01]) * w01 + Double(fb[i11]) * w11) * max(scaleX, scaleY)
        } else {
            fbErr = 0.0
        }

        return (rawX + signShift * shiftDeltaX, rawY, fbErr)
    }

    @inline(__always)
    private static func sampleRGBBilinear(
        _ rgb: [UInt8],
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

    // MARK: - Mask System A: Red Watermark / Stamp

    private static func detectRedWatermarkMask(
        targetRGB: [UInt8],
        sourceRGB: [UInt8],
        width: Int,
        height: Int,
        flow: StudioRAFTFlowResult,
        targetIsLeft: Bool,
        shiftDeltaX: Double,
        cardMask: [UInt8]?
    ) -> [UInt8] {
        let pixelCount = width * height
        var rgSamples: [Int] = []
        var rbSamples: [Int] = []
        var aSamples: [Double] = []
        let stepX = max(2, width / 64)
        let stepY = max(2, height / 64)
        rgSamples.reserveCapacity(4096)
        rbSamples.reserveCapacity(4096)
        aSamples.reserveCapacity(4096)

        for y in stride(from: 0, to: height, by: stepY) {
            for x in stride(from: 0, to: width, by: stepX) {
                let idx = y * width + x
                if let cm = cardMask, cm.count == pixelCount, cm[idx] == 0 { continue }
                let p = idx * 3
                let r = Int(targetRGB[p])
                let g = Int(targetRGB[p + 1])
                let b = Int(targetRGB[p + 2])
                rgSamples.append(r - g)
                rbSamples.append(r - b)
                aSamples.append(StereoRAFTColorMatcher.rgb8ToLab(targetRGB[p], targetRGB[p + 1], targetRGB[p + 2]).a)
            }
        }
        guard !rgSamples.isEmpty else { return [UInt8](repeating: 0, count: pixelCount) }
        rgSamples.sort()
        rbSamples.sort()
        aSamples.sort()
        let baseRG = rgSamples[rgSamples.count / 2]
        let baseRB = rbSamples[rbSamples.count / 2]
        let baseA = aSamples[aSamples.count / 2]

        var seed = [UInt8](repeating: 0, count: pixelCount)
        var seedCount = 0

        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                let idx = row + x
                if let cm = cardMask, cm.count == pixelCount, cm[idx] == 0 { continue }
                let p = idx * 3
                let r = Int(targetRGB[p])
                let g = Int(targetRGB[p + 1])
                let b = Int(targetRGB[p + 2])
                let rgExcess = (r - g) - baseRG
                let rbExcess = (r - b) - baseRB

                // 白飛び窓・通常の茶色家具を除外するため、明確な赤偏差と非白飛び条件を要求
                guard rgExcess >= 18 && rbExcess >= 12 && r > g + 16 && r > 60 && (g - b) < (r - g) else {
                    continue
                }

                let labT = StereoRAFTColorMatcher.rgb8ToLab(targetRGB[p], targetRGB[p + 1], targetRGB[p + 2])
                guard labT.L < 90.0 && labT.a >= 14.0 && (labT.a - baseA) >= 12.0 else {
                    continue
                }

                // RAFT 双方向対応点での CIE Lab 比較により、手彩色ドレス等の左右共通赤被写体を除外
                let f = sampleFlow(flow: flow, x: x, y: y, width: width, height: height, targetIsLeft: targetIsLeft, shiftDeltaX: shiftDeltaX)
                let sx = Double(x) + f.dx
                let sy = Double(y) + f.dy
                guard sx >= 0 && sx <= Double(width - 1) && sy >= 0 && sy <= Double(height - 1) else {
                    continue
                }
                let opp = sampleRGBBilinear(sourceRGB, width: width, height: height, x: sx, y: sy)
                let labS = StereoRAFTColorMatcher.rgbFloatToLab(opp.r, opp.g, opp.b)

                let deltaA = labT.a - labS.a
                let dE = StereoRAFTColorMatcher.deltaE76(labT, labS)
                if deltaA >= 14.0 && dE >= 20.0 {
                    seed[idx] = 255
                    seedCount += 1
                }
            }
        }

        let minPixels = max(16, pixelCount / 15_000)
        guard seedCount >= minPixels else {
            return [UInt8](repeating: 0, count: pixelCount)
        }

        // 連結成分フィルタ: 極小ノイズおよび全体色被り（画面 8% 超）を除外
        let maxRedCompPixels = max(256, pixelCount / 12)
        let components = extractConnectedComponents(mask: seed, width: width, height: height)
        var filteredSeed = [UInt8](repeating: 0, count: pixelCount)
        var keptCount = 0
        for comp in components where comp.pixels.count >= 8 && comp.pixels.count <= maxRedCompPixels {
            for idx in comp.pixels {
                filteredSeed[idx] = 255
                keptCount += 1
            }
        }
        guard keptCount >= minPixels else {
            return [UInt8](repeating: 0, count: pixelCount)
        }

        // モルフォロジー膨張＋クロージングで白抜き文字・細い枠線を包含
        let dilateR = max(2, min(8, min(width, height) / 110))
        let dilated = dilateMask(filteredSeed, width: width, height: height, radius: dilateR)
        let closeR = max(1, dilateR / 2)
        let closed = erodeMask(
            dilateMask(dilated, width: width, height: height, radius: closeR),
            width: width, height: height, radius: closeR
        )
        return closed
    }

    // MARK: - Mask System B: Unilateral Point Defects / Tears

    private static func detectUnilateralDefectMask(
        targetRGB: [UInt8],
        sourceRGB: [UInt8],
        width: Int,
        height: Int,
        flow: StudioRAFTFlowResult,
        targetIsLeft: Bool,
        shiftDeltaX: Double,
        cardMask: [UInt8]?
    ) -> [UInt8] {
        let pixelCount = width * height
        var seed = [UInt8](repeating: 0, count: pixelCount)
        var seedCount = 0

        let ringR = max(4, min(8, min(width, height) / 32))
        let margin = ringR + 2
        guard width > margin * 2, height > margin * 2 else { return seed }
        let fbThresh = max(2.0, 2.0 * Double(width) / Double(max(1, flow.sourceWidth)))

        @inline(__always)
        func luma(_ rgb: [UInt8], _ x: Int, _ y: Int) -> Double {
            let p = (y * width + x) * 3
            return 0.299 * Double(rgb[p]) + 0.587 * Double(rgb[p + 1]) + 0.114 * Double(rgb[p + 2])
        }

        for y in margin..<(height - margin) {
            let row = y * width
            for x in margin..<(width - margin) {
                let idx = row + x
                if let cm = cardMask, cm.count == pixelCount, cm[idx] == 0 { continue }

                let f = sampleFlow(flow: flow, x: x, y: y, width: width, height: height, targetIsLeft: targetIsLeft, shiftDeltaX: shiftDeltaX)
                let sx = Double(x) + f.dx
                let sy = Double(y) + f.dy
                let sxi = Int(sx.rounded())
                let syi = Int(sy.rounded())
                guard sxi >= margin && sxi < width - margin && syi >= margin && syi < height - margin else {
                    continue
                }

                let p = idx * 3
                let opp = sampleRGBBilinear(sourceRGB, width: width, height: height, x: sx, y: sy)
                let tY = luma(targetRGB, x, y)
                let sY = 0.299 * opp.r + 0.587 * opp.g + 0.114 * opp.b
                guard abs(tY - sY) >= 34.0 else { continue }

                // 1. 対向眼の滑らかさチェック（高周波テクスチャ・エッジの誤爆を除外）
                let sRing = [
                    luma(sourceRGB, sxi - ringR, syi), luma(sourceRGB, sxi + ringR, syi),
                    luma(sourceRGB, sxi, syi - ringR), luma(sourceRGB, sxi, syi + ringR)
                ]
                let sMin = min(min(sRing[0], sRing[1]), min(sRing[2], sRing[3]))
                let sMax = max(max(sRing[0], sRing[1]), max(sRing[2], sRing[3]))
                guard (sMax - sMin) <= 16.0 else { continue }
                let sMean = (sRing[0] + sRing[1] + sRing[2] + sRing[3]) * 0.25
                guard abs(sY - sMean) <= 10.0 else { continue }

                // 2. 周辺リングの FB 一貫性チェック（オクルージョン境界上の誤検出を除外）
                var reliableRingCount = 0
                if sampleFlow(flow: flow, x: x - ringR, y: y, width: width, height: height, targetIsLeft: targetIsLeft, shiftDeltaX: shiftDeltaX).fbErr <= fbThresh { reliableRingCount += 1 }
                if sampleFlow(flow: flow, x: x + ringR, y: y, width: width, height: height, targetIsLeft: targetIsLeft, shiftDeltaX: shiftDeltaX).fbErr <= fbThresh { reliableRingCount += 1 }
                if sampleFlow(flow: flow, x: x, y: y - ringR, width: width, height: height, targetIsLeft: targetIsLeft, shiftDeltaX: shiftDeltaX).fbErr <= fbThresh { reliableRingCount += 1 }
                if sampleFlow(flow: flow, x: x, y: y + ringR, width: width, height: height, targetIsLeft: targetIsLeft, shiftDeltaX: shiftDeltaX).fbErr <= fbThresh { reliableRingCount += 1 }
                guard reliableRingCount >= 3 else { continue }

                // 3. CIE Lab 色差チェック
                let labT = StereoRAFTColorMatcher.rgb8ToLab(targetRGB[p], targetRGB[p + 1], targetRGB[p + 2])
                let labS = StereoRAFTColorMatcher.rgbFloatToLab(opp.r, opp.g, opp.b)
                guard StereoRAFTColorMatcher.deltaE76(labT, labS) >= 34.0 else { continue }

                seed[idx] = 255
                seedCount += 1
            }
        }

        guard seedCount >= 4 else { return [UInt8](repeating: 0, count: pixelCount) }

        // 4. 連結成分ごとのサイズ＆外周ドーナツ帯コントラスト・露光一致検証
        //    （広大な天井・壁、通常の露光差、机・椅子のエッジを確実に除外）
        let maxCompPixels = max(128, pixelCount / 200) // 画面の 0.5% 上限
        let components = extractConnectedComponents(mask: seed, width: width, height: height)
        var filtered = [UInt8](repeating: 0, count: pixelCount)

        for comp in components where comp.pixels.count >= 4 && comp.pixels.count <= maxCompPixels {
            var tCompSum = 0.0
            for idx in comp.pixels {
                tCompSum += luma(targetRGB, idx % width, idx / width)
            }
            let tCompMean = tCompSum / Double(comp.pixels.count)

            let outerR = 6
            let x0 = max(margin, comp.minX - outerR)
            let x1 = min(width - 1 - margin, comp.maxX + outerR)
            let y0 = max(margin, comp.minY - outerR)
            let y1 = min(height - 1 - margin, comp.maxY + outerR)
            var tDonutSum = 0.0
            var sDonutSum = 0.0
            var donutCount = 0
            for yy in stride(from: y0, through: y1, by: 2) {
                let row = yy * width
                for xx in stride(from: x0, through: x1, by: 2) {
                    let idx = row + xx
                    if seed[idx] != 0 { continue }
                    if isNearMask(seed, width: width, height: height, x: xx, y: yy, radius: 1) { continue }
                    let f = sampleFlow(flow: flow, x: xx, y: yy, width: width, height: height, targetIsLeft: targetIsLeft, shiftDeltaX: shiftDeltaX)
                    guard f.fbErr <= fbThresh else { continue }
                    let sx = Double(xx) + f.dx
                    let sy = Double(yy) + f.dy
                    guard sx >= 0 && sx <= Double(width - 1) && sy >= 0 && sy <= Double(height - 1) else { continue }
                    let opp = sampleRGBBilinear(sourceRGB, width: width, height: height, x: sx, y: sy)
                    tDonutSum += luma(targetRGB, xx, yy)
                    sDonutSum += 0.299 * opp.r + 0.587 * opp.g + 0.114 * opp.b
                    donutCount += 1
                }
            }
            guard donutCount >= 6 else { continue }
            let tDonutMean = tDonutSum / Double(donutCount)
            let sDonutMean = sDonutSum / Double(donutCount)
            // 外周ドーナツ帯は左右の輝度が一致しており、かつ成分内部が周囲から明確に孤立乖離していること
            guard abs(tDonutMean - sDonutMean) <= 16.0 && abs(tCompMean - tDonutMean) >= 28.0 else {
                continue
            }
            for idx in comp.pixels { filtered[idx] = 255 }
        }
        return dilateMask(filtered, width: width, height: height, radius: 1)
    }

    // MARK: - Mask System C: Manual Stroke Rasterization

    private static func rasterizeStroke(
        _ stroke: StereoCrossEyeStroke,
        into mask: inout [UInt8],
        width: Int,
        height: Int
    ) {
        guard !stroke.points.isEmpty else { return }
        let shortSide = Double(min(width, height))
        let rPx = max(1.5, min(shortSide * 0.25, stroke.radiusNorm * shortSide))
        let r2 = rPx * rPx

        func stampCircle(cx: Double, cy: Double) {
            let x0 = max(0, Int(floor(cx - rPx)))
            let x1 = min(width - 1, Int(ceil(cx + rPx)))
            let y0 = max(0, Int(floor(cy - rPx)))
            let y1 = min(height - 1, Int(ceil(cy + rPx)))
            for y in y0...y1 {
                let dy = Double(y) - cy
                let dy2 = dy * dy
                let row = y * width
                for x in x0...x1 {
                    let dx = Double(x) - cx
                    if dx * dx + dy2 <= r2 {
                        mask[row + x] = 255
                    }
                }
            }
        }

        if stroke.points.count == 1 {
            let p = stroke.points[0]
            stampCircle(cx: p.x * Double(width - 1), cy: p.y * Double(height - 1))
            return
        }

        for i in 0..<(stroke.points.count - 1) {
            let p0 = stroke.points[i]
            let p1 = stroke.points[i + 1]
            let x0 = p0.x * Double(width - 1)
            let y0 = p0.y * Double(height - 1)
            let x1 = p1.x * Double(width - 1)
            let y1 = p1.y * Double(height - 1)
            let dist = hypot(x1 - x0, y1 - y0)
            let steps = max(1, Int(ceil(dist / max(1.0, rPx * 0.35))))
            for s in 0...steps {
                let t = Double(s) / Double(steps)
                stampCircle(cx: x0 + (x1 - x0) * t, cy: y0 + (y1 - y0) * t)
            }
        }
    }

    // MARK: - Occlusion & Bilateral-Defect Gate

    private static func applyOcclusionAndBilateralGate(
        targetMask: inout [UInt8],
        sourceMask: [UInt8],
        manualIncludeMask: [UInt8],
        width: Int,
        height: Int,
        flow: StudioRAFTFlowResult,
        targetIsLeft: Bool,
        shiftDeltaX: Double,
        cardMask: [UInt8]?
    ) -> Int {
        let pixelCount = width * height
        let fbThresh = max(2.5, 2.5 * Double(width) / Double(max(1, flow.sourceWidth)))
        let components = extractConnectedComponents(mask: targetMask, width: width, height: height)
        var skipped = 0

        for comp in components {
            let hasManualInclude = manualIncludeMask.count == pixelCount && comp.pixels.contains { manualIncludeMask[$0] != 0 }
            // 外周ドーナツ帯から有効フロー（FB <= fbThresh）の中央値を推定
            var donut = estimateDonutFlow(
                comp: comp,
                targetMask: targetMask,
                width: width,
                height: height,
                flow: flow,
                targetIsLeft: targetIsLeft,
                shiftDeltaX: shiftDeltaX,
                fbThresh: fbThresh,
                cardMask: cardMask
            )

            // 手動 Include 成分は低テクスチャ空や画像端でも確実に補完できるよう、緩和 FB → グローバル中央値へフォールバック
            if !donut.isReliable && hasManualInclude {
                donut = estimateDonutFlow(
                    comp: comp,
                    targetMask: targetMask,
                    width: width,
                    height: height,
                    flow: flow,
                    targetIsLeft: targetIsLeft,
                    shiftDeltaX: shiftDeltaX,
                    fbThresh: fbThresh * 6.0,
                    cardMask: cardMask
                )
                if !donut.isReliable {
                    donut = estimateGlobalMedianFlow(
                        flow: flow,
                        width: width,
                        height: height,
                        targetIsLeft: targetIsLeft,
                        shiftDeltaX: shiftDeltaX
                    )
                }
            }

            // 自動候補のみ: ドーナツ帯自体がオクルージョン境界（有効フロー率 < 30%）なら連結成分ごと安全スキップ
            if !donut.isReliable {
                for idx in comp.pixels {
                    targetMask[idx] = 0
                    skipped += 1
                }
                continue
            }

            for idx in comp.pixels {
                if let cm = cardMask, cm.count == pixelCount, cm[idx] == 0 {
                    targetMask[idx] = 0
                    skipped += 1
                    continue
                }
                let x = idx % width
                let y = idx / width
                let f = sampleFlow(flow: flow, x: x, y: y, width: width, height: height, targetIsLeft: targetIsLeft, shiftDeltaX: shiftDeltaX)
                let dx = (f.fbErr <= fbThresh) ? f.dx : donut.medianDX
                let dy = (f.fbErr <= fbThresh) ? f.dy : donut.medianDY

                let sx = Int((Double(x) + dx).rounded())
                let sy = Int((Double(y) + dy).rounded())
                if sx < 0 || sx >= width || sy < 0 || sy >= height {
                    targetMask[idx] = 0
                    skipped += 1
                    continue
                }
                let sIdx = sy * width + sx
                if let cm = cardMask, cm.count == pixelCount, cm[sIdx] == 0 {
                    targetMask[idx] = 0
                    skipped += 1
                    continue
                }
                // 対向眼側も同時破損している場合は転写をスキップ
                if sourceMask.count == pixelCount && sourceMask[sIdx] != 0 {
                    targetMask[idx] = 0
                    skipped += 1
                    continue
                }
            }
        }
        return skipped
    }

    // MARK: - Local Disparity Warp Transfer + Donut Band Color Blending

    private static func transferAndBlend(
        targetRGB: inout [UInt8],
        sourceRGB: [UInt8],
        targetMask: [UInt8],
        sourceMask: [UInt8],
        width: Int,
        height: Int,
        flow: StudioRAFTFlowResult,
        targetIsLeft: Bool,
        shiftDeltaX: Double,
        cardMask: [UInt8]?
    ) -> Int {
        let fbThresh = max(2.5, 2.5 * Double(width) / Double(max(1, flow.sourceWidth)))
        let components = extractConnectedComponents(mask: targetMask, width: width, height: height)
        guard !components.isEmpty else { return 0 }

        var totalPatched = 0
        let featherRadius = max(2, min(6, min(width, height) / 160))

        for comp in components {
            var donut = estimateDonutFlow(
                comp: comp,
                targetMask: targetMask,
                width: width,
                height: height,
                flow: flow,
                targetIsLeft: targetIsLeft,
                shiftDeltaX: shiftDeltaX,
                fbThresh: fbThresh,
                cardMask: cardMask
            )
            if !donut.isReliable {
                donut = estimateGlobalMedianFlow(
                    flow: flow,
                    width: width,
                    height: height,
                    targetIsLeft: targetIsLeft,
                    shiftDeltaX: shiftDeltaX
                )
            }
            guard donut.isReliable else { continue }

            // ドーナツ帯（内 2px〜外 12px）で Lab オフセット (target - warpedSource) のロバスト中央値を算出
            let labOffset = estimateDonutLabOffset(
                comp: comp,
                targetRGB: targetRGB,
                sourceRGB: sourceRGB,
                targetMask: targetMask,
                sourceMask: sourceMask,
                width: width,
                height: height,
                flow: flow,
                targetIsLeft: targetIsLeft,
                shiftDeltaX: shiftDeltaX,
                fbThresh: fbThresh,
                fallbackDX: donut.medianDX,
                fallbackDY: donut.medianDY,
                cardMask: cardMask
            )

            // BBox 限定の距離変換（フェザリング用）
            let boxW = comp.maxX - comp.minX + 1
            let boxH = comp.maxY - comp.minY + 1
            let distMap = computeLocalBorderDistance(
                targetMask: targetMask,
                width: width,
                minX: comp.minX,
                minY: comp.minY,
                boxW: boxW,
                boxH: boxH,
                maxDist: featherRadius
            )

            // BBox 行単位で CPU 並列転写＆フェザリング合成
            let origTarget = targetRGB
            var patchBuf = [UInt8](repeating: 0, count: boxW * boxH * 3)
            var patchedFlags = [UInt8](repeating: 0, count: boxW * boxH)

            patchBuf.withUnsafeMutableBufferPointer { patchPtr in
                patchedFlags.withUnsafeMutableBufferPointer { flagPtr in
                    DispatchQueue.concurrentPerform(iterations: boxH) { localY in
                        let y = comp.minY + localY
                        let rowOffset = y * width
                        for localX in 0..<boxW {
                            let x = comp.minX + localX
                            let idx = rowOffset + x
                            guard targetMask[idx] != 0 else { continue }

                            let f = sampleFlow(flow: flow, x: x, y: y, width: width, height: height, targetIsLeft: targetIsLeft, shiftDeltaX: shiftDeltaX)
                            let dx = (f.fbErr <= fbThresh) ? f.dx : donut.medianDX
                            let dy = (f.fbErr <= fbThresh) ? f.dy : donut.medianDY
                            let sx = Double(x) + dx
                            let sy = Double(y) + dy
                            guard sx >= 0 && sx <= Double(width - 1) && sy >= 0 && sy <= Double(height - 1) else {
                                continue
                            }

                            let src = sampleRGBBilinear(sourceRGB, width: width, height: height, x: sx, y: sy)
                            let srcLab = StereoRAFTColorMatcher.rgbFloatToLab(src.r, src.g, src.b)
                            let adjL = min(100.0, max(0.0, srcLab.L + labOffset.dL))
                            let adjA = srcLab.a + labOffset.da
                            let adjB = srcLab.b + labOffset.db
                            let adjRGB = StereoRAFTColorMatcher.labToRGB8(adjL, adjA, adjB)

                            let d = distMap[localY * boxW + localX]
                            let alpha = min(1.0, Double(d) / Double(max(1, featherRadius)))
                            let p = idx * 3
                            let outR = Double(adjRGB.0) * alpha + Double(origTarget[p]) * (1.0 - alpha)
                            let outG = Double(adjRGB.1) * alpha + Double(origTarget[p + 1]) * (1.0 - alpha)
                            let outB = Double(adjRGB.2) * alpha + Double(origTarget[p + 2]) * (1.0 - alpha)

                            let lp = (localY * boxW + localX) * 3
                            patchPtr[lp] = UInt8(min(255, max(0, Int(outR.rounded()))))
                            patchPtr[lp + 1] = UInt8(min(255, max(0, Int(outG.rounded()))))
                            patchPtr[lp + 2] = UInt8(min(255, max(0, Int(outB.rounded()))))
                            flagPtr[localY * boxW + localX] = 1
                        }
                    }
                }
            }

            for localY in 0..<boxH {
                let y = comp.minY + localY
                let rowOffset = y * width
                for localX in 0..<boxW {
                    let lIdx = localY * boxW + localX
                    guard patchedFlags[lIdx] != 0 else { continue }
                    let p = (rowOffset + comp.minX + localX) * 3
                    let lp = lIdx * 3
                    targetRGB[p] = patchBuf[lp]
                    targetRGB[p + 1] = patchBuf[lp + 1]
                    targetRGB[p + 2] = patchBuf[lp + 2]
                    totalPatched += 1
                }
            }
        }
        return totalPatched
    }

    // MARK: - Donut Band Statistics & Connected Components

    private struct Component {
        let pixels: [Int]
        let minX: Int
        let maxX: Int
        let minY: Int
        let maxY: Int
    }

    private struct DonutFlowEstimate {
        let medianDX: Double
        let medianDY: Double
        let isReliable: Bool
    }

    private static func estimateDonutFlow(
        comp: Component,
        targetMask: [UInt8],
        width: Int,
        height: Int,
        flow: StudioRAFTFlowResult,
        targetIsLeft: Bool,
        shiftDeltaX: Double,
        fbThresh: Double,
        cardMask: [UInt8]?
    ) -> DonutFlowEstimate {
        let pixelCount = width * height
        let outerR = 12
        let x0 = max(0, comp.minX - outerR)
        let x1 = min(width - 1, comp.maxX + outerR)
        let y0 = max(0, comp.minY - outerR)
        let y1 = min(height - 1, comp.maxY + outerR)

        var dxs: [Double] = []
        var dys: [Double] = []
        var totalRingCandidates = 0
        let strideStep = max(1, min(3, max(x1 - x0, y1 - y0) / 48))

        for y in stride(from: y0, through: y1, by: strideStep) {
            let row = y * width
            for x in stride(from: x0, through: x1, by: strideStep) {
                let idx = row + x
                if targetMask[idx] != 0 { continue }
                if let cm = cardMask, cm.count == pixelCount, cm[idx] == 0 { continue }
                // マスク境界から 2px 以内は滲み回避のためスキップ
                if isNearMask(targetMask, width: width, height: height, x: x, y: y, radius: 2) { continue }
                totalRingCandidates += 1

                let f = sampleFlow(flow: flow, x: x, y: y, width: width, height: height, targetIsLeft: targetIsLeft, shiftDeltaX: shiftDeltaX)
                if f.fbErr <= fbThresh {
                    dxs.append(f.dx)
                    dys.append(f.dy)
                }
            }
        }

        guard !dxs.isEmpty, totalRingCandidates > 0, Double(dxs.count) / Double(totalRingCandidates) >= 0.30 else {
            return DonutFlowEstimate(medianDX: 0.0, medianDY: 0.0, isReliable: false)
        }
        dxs.sort()
        dys.sort()
        return DonutFlowEstimate(
            medianDX: dxs[dxs.count / 2],
            medianDY: dys[dys.count / 2],
            isReliable: true
        )
    }

    private static func estimateGlobalMedianFlow(
        flow: StudioRAFTFlowResult,
        width: Int,
        height: Int,
        targetIsLeft: Bool,
        shiftDeltaX: Double
    ) -> DonutFlowEstimate {
        let stepX = max(4, width / 32)
        let stepY = max(4, height / 32)
        var dxs: [Double] = []
        var dys: [Double] = []
        dxs.reserveCapacity(1024)
        dys.reserveCapacity(1024)
        for y in stride(from: 0, to: height, by: stepY) {
            for x in stride(from: 0, to: width, by: stepX) {
                let f = sampleFlow(flow: flow, x: x, y: y, width: width, height: height, targetIsLeft: targetIsLeft, shiftDeltaX: shiftDeltaX)
                if f.dx.isFinite && f.dy.isFinite {
                    dxs.append(f.dx)
                    dys.append(f.dy)
                }
            }
        }
        guard !dxs.isEmpty else {
            return DonutFlowEstimate(medianDX: 0.0, medianDY: 0.0, isReliable: false)
        }
        dxs.sort()
        dys.sort()
        return DonutFlowEstimate(
            medianDX: dxs[dxs.count / 2],
            medianDY: dys[dys.count / 2],
            isReliable: true
        )
    }

    private static func estimateDonutLabOffset(
        comp: Component,
        targetRGB: [UInt8],
        sourceRGB: [UInt8],
        targetMask: [UInt8],
        sourceMask: [UInt8],
        width: Int,
        height: Int,
        flow: StudioRAFTFlowResult,
        targetIsLeft: Bool,
        shiftDeltaX: Double,
        fbThresh: Double,
        fallbackDX: Double,
        fallbackDY: Double,
        cardMask: [UInt8]?
    ) -> (dL: Double, da: Double, db: Double) {
        let pixelCount = width * height
        let outerR = 12
        let x0 = max(0, comp.minX - outerR)
        let x1 = min(width - 1, comp.maxX + outerR)
        let y0 = max(0, comp.minY - outerR)
        let y1 = min(height - 1, comp.maxY + outerR)

        var dLs: [Double] = []
        var das: [Double] = []
        var dbs: [Double] = []
        let strideStep = max(1, min(3, max(x1 - x0, y1 - y0) / 48))

        for y in stride(from: y0, through: y1, by: strideStep) {
            let row = y * width
            for x in stride(from: x0, through: x1, by: strideStep) {
                let idx = row + x
                if targetMask[idx] != 0 { continue }
                if let cm = cardMask, cm.count == pixelCount, cm[idx] == 0 { continue }
                if isNearMask(targetMask, width: width, height: height, x: x, y: y, radius: 2) { continue }

                let f = sampleFlow(flow: flow, x: x, y: y, width: width, height: height, targetIsLeft: targetIsLeft, shiftDeltaX: shiftDeltaX)
                guard f.fbErr <= fbThresh else { continue }
                let sx = Double(x) + f.dx
                let sy = Double(y) + f.dy
                let sxi = Int(sx.rounded())
                let syi = Int(sy.rounded())
                guard sxi >= 0 && sxi < width && syi >= 0 && syi < height else { continue }
                let sIdx = syi * width + sxi
                if sourceMask.count == pixelCount && sourceMask[sIdx] != 0 { continue }

                let p = idx * 3
                let labT = StereoRAFTColorMatcher.rgb8ToLab(targetRGB[p], targetRGB[p + 1], targetRGB[p + 2])
                let src = sampleRGBBilinear(sourceRGB, width: width, height: height, x: sx, y: sy)
                let labS = StereoRAFTColorMatcher.rgbFloatToLab(src.r, src.g, src.b)

                dLs.append(labT.L - labS.L)
                das.append(labT.a - labS.a)
                dbs.append(labT.b - labS.b)
            }
        }

        guard dLs.count >= 4 else { return (0.0, 0.0, 0.0) }
        dLs.sort()
        das.sort()
        dbs.sort()
        let mid = dLs.count / 2
        // 過度な赤／マゼンタ色かぶりを防ぐため、色度オフセット (da, db) は ±6.0、輝度 (dL) は ±12.0 に厳格クランプ
        return (
            dL: min(12.0, max(-12.0, dLs[mid])),
            da: min(6.0, max(-6.0, das[mid])),
            db: min(6.0, max(-6.0, dbs[mid]))
        )
    }

    @inline(__always)
    private static func isNearMask(_ mask: [UInt8], width: Int, height: Int, x: Int, y: Int, radius: Int) -> Bool {
        let x0 = max(0, x - radius)
        let x1 = min(width - 1, x + radius)
        let y0 = max(0, y - radius)
        let y1 = min(height - 1, y + radius)
        for yy in y0...y1 {
            let row = yy * width
            for xx in x0...x1 {
                if mask[row + xx] != 0 { return true }
            }
        }
        return false
    }

    private static func extractConnectedComponents(mask: [UInt8], width: Int, height: Int) -> [Component] {
        let count = width * height
        var visited = [UInt8](repeating: 0, count: count)
        var components: [Component] = []
        var queue: [Int] = []
        queue.reserveCapacity(256)

        for start in 0..<count {
            guard mask[start] != 0 && visited[start] == 0 else { continue }
            visited[start] = 1
            queue.removeAll(keepingCapacity: true)
            queue.append(start)
            var head = 0
            var pixels: [Int] = []
            var minX = start % width
            var maxX = minX
            var minY = start / width
            var maxY = minY

            while head < queue.count {
                let cur = queue[head]
                head += 1
                pixels.append(cur)
                let cx = cur % width
                let cy = cur / width
                if cx < minX { minX = cx }
                if cx > maxX { maxX = cx }
                if cy < minY { minY = cy }
                if cy > maxY { maxY = cy }

                if cx > 0 {
                    let n = cur - 1
                    if mask[n] != 0 && visited[n] == 0 { visited[n] = 1; queue.append(n) }
                }
                if cx + 1 < width {
                    let n = cur + 1
                    if mask[n] != 0 && visited[n] == 0 { visited[n] = 1; queue.append(n) }
                }
                if cy > 0 {
                    let n = cur - width
                    if mask[n] != 0 && visited[n] == 0 { visited[n] = 1; queue.append(n) }
                }
                if cy + 1 < height {
                    let n = cur + width
                    if mask[n] != 0 && visited[n] == 0 { visited[n] = 1; queue.append(n) }
                }
            }
            components.append(Component(pixels: pixels, minX: minX, maxX: maxX, minY: minY, maxY: maxY))
        }
        return components
    }

    private static func computeLocalBorderDistance(
        targetMask: [UInt8],
        width: Int,
        minX: Int,
        minY: Int,
        boxW: Int,
        boxH: Int,
        maxDist: Int
    ) -> [Int] {
        var dist = [Int](repeating: 0, count: boxW * boxH)
        let inf = maxDist + 1
        for ly in 0..<boxH {
            let row = (minY + ly) * width
            for lx in 0..<boxW {
                if targetMask[row + minX + lx] != 0 {
                    dist[ly * boxW + lx] = inf
                }
            }
        }
        // Forward pass
        for ly in 0..<boxH {
            for lx in 0..<boxW {
                let i = ly * boxW + lx
                guard dist[i] > 0 else { continue }
                var best = dist[i]
                if lx == 0 || ly == 0 || lx == boxW - 1 || ly == boxH - 1 {
                    best = min(best, 1)
                }
                if lx > 0 { best = min(best, dist[i - 1] + 1) }
                if ly > 0 { best = min(best, dist[i - boxW] + 1) }
                dist[i] = min(best, maxDist)
            }
        }
        // Backward pass
        for ly in stride(from: boxH - 1, through: 0, by: -1) {
            for lx in stride(from: boxW - 1, through: 0, by: -1) {
                let i = ly * boxW + lx
                guard dist[i] > 0 else { continue }
                var best = dist[i]
                if lx + 1 < boxW { best = min(best, dist[i + 1] + 1) }
                if ly + 1 < boxH { best = min(best, dist[i + boxW] + 1) }
                dist[i] = min(best, maxDist)
            }
        }
        return dist
    }

    private static func dilateMask(_ mask: [UInt8], width: Int, height: Int, radius: Int) -> [UInt8] {
        guard radius > 0 else { return mask }
        var tmp = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                let x0 = max(0, x - radius)
                let x1 = min(width - 1, x + radius)
                var hit: UInt8 = 0
                for xx in x0...x1 {
                    if mask[row + xx] != 0 { hit = 255; break }
                }
                tmp[row + x] = hit
            }
        }
        var out = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            let y0 = max(0, y - radius)
            let y1 = min(height - 1, y + radius)
            let row = y * width
            for x in 0..<width {
                var hit: UInt8 = 0
                for yy in y0...y1 {
                    if tmp[yy * width + x] != 0 { hit = 255; break }
                }
                out[row + x] = hit
            }
        }
        return out
    }

    private static func erodeMask(_ mask: [UInt8], width: Int, height: Int, radius: Int) -> [UInt8] {
        guard radius > 0 else { return mask }
        var tmp = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                let x0 = max(0, x - radius)
                let x1 = min(width - 1, x + radius)
                var allOn: UInt8 = 255
                for xx in x0...x1 {
                    if mask[row + xx] == 0 { allOn = 0; break }
                }
                tmp[row + x] = allOn
            }
        }
        var out = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            let y0 = max(0, y - radius)
            let y1 = min(height - 1, y + radius)
            let row = y * width
            for x in 0..<width {
                var allOn: UInt8 = 255
                for yy in y0...y1 {
                    if tmp[yy * width + x] == 0 { allOn = 0; break }
                }
                out[row + x] = allOn
            }
        }
        return out
    }
}
