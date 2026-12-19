import AppKit
import Foundation
import StereoCore

/// ステレオ画像の純粋合成・リサイズ・トリミング・円筒展開・ネガ反転・プレビュー生成を担当するステートレス演算エンジン
enum StereoImageComposer {

    static func invertNegativeRGB(_ buffer: inout [UInt8]) {
        for i in buffer.indices {
            buffer[i] = 255 &- buffer[i]
        }
    }

    /// 湾曲台紙（Curved Mount）の円筒展開 + 台形（Keystone）補正
    static func applyCylindricalDewarpRGB(_ rgb: [UInt8], width: Int, height: Int, curvature: Double, keystone: Double = 0.0) -> [UInt8] {
        guard width > 1, height > 1, (abs(curvature) > 0.001 || abs(keystone) > 0.001), rgb.count >= width * height * 3 else { return rgb }
        var out = [UInt8](repeating: 0, count: width * height * 3)
        let hasCurvature = abs(curvature) > 0.001
        let thetaMax = min(abs(curvature), 1.0) * (Double.pi / 4.0) // 最大45度
        let sinMax = sin(thetaMax)
        let halfW = Double(width - 1) * 0.5
        let halfH = Double(height - 1) * 0.5
        let bowPx = curvature * Double(height) * 0.04 // 符号付き弓なり反り補正（最大で高さの4%分）
        let keystoneFactor = keystone * 0.25          // 台形補正（最大±25%）

        out.withUnsafeMutableBufferPointer { dstPtr in
            rgb.withUnsafeBufferPointer { srcPtr in
                guard let dstBase = dstPtr.baseAddress, let srcBase = srcPtr.baseAddress else { return }
                let dstAddr = UInt(bitPattern: dstBase)
                let srcAddr = UInt(bitPattern: srcBase)
                DispatchQueue.concurrentPerform(iterations: height) { y in
                    let dst = UnsafeMutablePointer<UInt8>(bitPattern: dstAddr)!
                    let src = UnsafePointer<UInt8>(bitPattern: srcAddr)!
                    let ny = (Double(y) - halfH) / halfH
                    let scaleX = 1.0 + keystoneFactor * ny
                    let rowOffset = y * width * 3
                    for x in 0..<width {
                        let nx = (Double(x) - halfW) / halfW
                        let baseNx = (hasCurvature && sinMax > 1e-6) ? (sin(nx * thetaMax) / sinMax) : nx
                        let srcNx = baseNx * scaleX
                        let sx = srcNx * halfW + halfW
                        let sy = Double(y) - bowPx * (1.0 - nx * nx)

                        let x0 = Int(floor(sx))
                        let y0 = Int(floor(sy))
                        let x1 = min(max(x0 + 1, 0), width - 1)
                        let y1 = min(max(y0 + 1, 0), height - 1)
                        let cx0 = min(max(x0, 0), width - 1)
                        let cy0 = min(max(y0, 0), height - 1)
                        let fx = sx - Double(x0)
                        let fy = sy - Double(y0)

                        let i00 = (cy0 * width + cx0) * 3
                        let i10 = (cy0 * width + x1) * 3
                        let i01 = (y1 * width + cx0) * 3
                        let i11 = (y1 * width + x1) * 3

                        let w00 = (1.0 - fx) * (1.0 - fy)
                        let w10 = fx * (1.0 - fy)
                        let w01 = (1.0 - fx) * fy
                        let w11 = fx * fy

                        let outIdx = rowOffset + x * 3
                        dst[outIdx]     = UInt8(min(max(Double(src[i00])     * w00 + Double(src[i10])     * w10 + Double(src[i01])     * w01 + Double(src[i11])     * w11, 0), 255))
                        dst[outIdx + 1] = UInt8(min(max(Double(src[i00 + 1]) * w00 + Double(src[i10 + 1]) * w10 + Double(src[i01 + 1]) * w01 + Double(src[i11 + 1]) * w11, 0), 255))
                        dst[outIdx + 2] = UInt8(min(max(Double(src[i00 + 2]) * w00 + Double(src[i10 + 2]) * w10 + Double(src[i01 + 2]) * w01 + Double(src[i11 + 2]) * w11, 0), 255))
                    }
                }
            }
        }
        return out
    }

    /// 上下左右の端にある黒縁・片側欠損ライン（アナグリフのシアン/赤ライン）を検出して自動クロップ（同時にアルファマスクもトリム）
    static func trimEdgeColorFringe(
        left: [UInt8],
        right: [UInt8],
        width: Int,
        height: Int
    ) -> ([UInt8], [UInt8], Int, Int) {
        var nilA: [UInt8]? = nil
        var nilB: [UInt8]? = nil
        return trimEdgeColorFringe(left: left, right: right, alphaL: &nilA, alphaR: &nilB, width: width, height: height)
    }

    static func trimEdgeColorFringe(
        left: [UInt8],
        right: [UInt8],
        alphaL: inout [UInt8]?,
        alphaR: inout [UInt8]?,
        width: Int,
        height: Int
    ) -> ([UInt8], [UInt8], Int, Int) {
        guard width > 64, height > 64,
              left.count >= width * height * 3,
              right.count >= width * height * 3 else {
            return (left, right, width, height)
        }

        let maxTrimX = min(48, width / 25)
        let maxTrimY = min(48, height / 25)

        func isBadRow(_ y: Int) -> Bool {
            var darkL = 0, darkR = 0
            var sumL = 0, sumR = 0
            let rowOff = y * width * 3
            let step = max(1, width / 128)
            var samples = 0
            var x = 0
            while x < width {
                let idx = rowOff + x * 3
                let lMax = max(Int(left[idx]), max(Int(left[idx + 1]), Int(left[idx + 2])))
                let rMax = max(Int(right[idx]), max(Int(right[idx + 1]), Int(right[idx + 2])))
                if lMax < 16 { darkL += 1 }
                if rMax < 16 { darkR += 1 }
                sumL += lMax
                sumR += rMax
                samples += 1
                x += step
            }
            guard samples > 0 else { return false }
            let avgL = sumL / samples
            let avgR = sumR / samples
            let fracL = Double(darkL) / Double(samples)
            let fracR = Double(darkR) / Double(samples)
            if fracL > 0.95 && fracR > 0.95 { return true }
            if (fracL > 0.92 && avgL < 12 && avgR > 24) || (fracR > 0.92 && avgR < 12 && avgL > 24) { return true }
            return false
        }

        func isBadCol(_ x: Int) -> Bool {
            var darkL = 0, darkR = 0
            var sumL = 0, sumR = 0
            let step = max(1, height / 128)
            var samples = 0
            var y = 0
            while y < height {
                let idx = (y * width + x) * 3
                let lMax = max(Int(left[idx]), max(Int(left[idx + 1]), Int(left[idx + 2])))
                let rMax = max(Int(right[idx]), max(Int(right[idx + 1]), Int(right[idx + 2])))
                if lMax < 16 { darkL += 1 }
                if rMax < 16 { darkR += 1 }
                sumL += lMax
                sumR += rMax
                samples += 1
                y += step
            }
            guard samples > 0 else { return false }
            let avgL = sumL / samples
            let avgR = sumR / samples
            let fracL = Double(darkL) / Double(samples)
            let fracR = Double(darkR) / Double(samples)
            if fracL > 0.95 && fracR > 0.95 { return true }
            if (fracL > 0.92 && avgL < 12 && avgR > 24) || (fracR > 0.92 && avgR < 12 && avgL > 24) { return true }
            return false
        }

        var top = 0
        while top < maxTrimY && isBadRow(top) { top += 1 }
        var bottom = 0
        while bottom < maxTrimY && (height - 1 - bottom > top + 32) && isBadRow(height - 1 - bottom) { bottom += 1 }
        var leftTrim = 0
        while leftTrim < maxTrimX && isBadCol(leftTrim) { leftTrim += 1 }
        var rightTrim = 0
        while rightTrim < maxTrimX && (width - 1 - rightTrim > leftTrim + 32) && isBadCol(width - 1 - rightTrim) { rightTrim += 1 }

        guard top > 0 || bottom > 0 || leftTrim > 0 || rightTrim > 0 else {
            return (left, right, width, height)
        }

        let newW = width - leftTrim - rightTrim
        let newH = height - top - bottom
        guard newW >= 32, newH >= 32 else {
            return (left, right, width, height)
        }

        var outL = [UInt8](repeating: 0, count: newW * newH * 3)
        var outR = [UInt8](repeating: 0, count: newW * newH * 3)
        let rowBytes = newW * 3
        for y in 0..<newH {
            let srcOff = ((y + top) * width + leftTrim) * 3
            let dstOff = y * rowBytes
            outL[dstOff..<(dstOff + rowBytes)] = left[srcOff..<(srcOff + rowBytes)]
            outR[dstOff..<(dstOff + rowBytes)] = right[srcOff..<(srcOff + rowBytes)]
        }
        func cropMask(_ src: [UInt8]?) -> [UInt8]? {
            guard let src, src.count >= width * height else { return nil }
            var outM = [UInt8](repeating: 0, count: newW * newH)
            for y in 0..<newH {
                let srcOff = (y + top) * width + leftTrim
                let dstOff = y * newW
                outM[dstOff..<(dstOff + newW)] = src[srcOff..<(srcOff + newW)]
            }
            return outM
        }
        alphaL = cropMask(alphaL)
        alphaR = cropMask(alphaR)
        return (outL, outR, newW, newH)
    }

    static func applyFrameStyleIfNeeded(
        left: inout [UInt8],
        right: inout [UInt8],
        width: Int,
        height: Int,
        style: StereoFrameStyle
    ) {
        switch style {
        case .off:
            return
        case .rounded:
            let r = Double(min(width, height)) * 0.11
            StereoCardCropper.applyRoundedArchMask(&left, width: width, height: height, topRX: r, topRY: r, botRX: r, botRY: r)
            StereoCardCropper.applyRoundedArchMask(&right, width: width, height: height, topRX: r, topRY: r, botRX: r, botRY: r)
        case .arch:
            let topRX = Double(width) * 0.26
            let topRY = Double(height) * 0.14
            StereoCardCropper.applyRoundedArchMask(&left, width: width, height: height, topRX: topRX, topRY: topRY, botRX: 0.0, botRY: 0.0)
            StereoCardCropper.applyRoundedArchMask(&right, width: width, height: height, topRX: topRX, topRY: topRY, botRX: 0.0, botRY: 0.0)
        }
    }

    static func cropHorizontalSlice(
        _ src: [UInt8],
        srcW: Int,
        height: Int,
        srcX: Int,
        cropW: Int
    ) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: cropW * height * 3)
        let rowBytes = cropW * 3
        for y in 0..<height {
            let sOff = (y * srcW + srcX) * 3
            let dOff = y * rowBytes
            out[dOff..<(dOff + rowBytes)] = src[sOff..<(sOff + rowBytes)]
        }
        return out
    }

    static func cropHorizontalSlice1Ch(
        _ src: [UInt8],
        srcW: Int,
        height: Int,
        srcX: Int,
        cropW: Int
    ) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: cropW * height)
        for y in 0..<height {
            let sOff = y * srcW + srcX
            let dOff = y * cropW
            out[dOff..<(dOff + cropW)] = src[sOff..<(sOff + cropW)]
        }
        return out
    }

    static func downsampleMaskForPreview(_ src: [UInt8], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> [UInt8] {
        guard dstW > 0, dstH > 0, srcW > 0, srcH > 0, src.count >= srcW * srcH else { return [] }
        if srcW == dstW && srcH == dstH { return Array(src.prefix(dstW * dstH)) }
        var dst = [UInt8](repeating: 0, count: dstW * dstH)
        let scaleX = Float(srcW) / Float(dstW), scaleY = Float(srcH) / Float(dstH)
        src.withUnsafeBufferPointer { sPtr in
            dst.withUnsafeMutableBufferPointer { dPtr in
                guard let s = sPtr.baseAddress, let d = dPtr.baseAddress else { return }
                for y in 0..<dstH {
                    let fy = max(0.0, min(Float(srcH - 1), (Float(y) + 0.5) * scaleY - 0.5))
                    let y0 = Int(fy), y1 = min(y0 + 1, srcH - 1)
                    let ay = fy - Float(y0)
                    let row0 = y0 * srcW
                    let row1 = y1 * srcW
                    let dRow = y * dstW
                    for x in 0..<dstW {
                        let fx = max(0.0, min(Float(srcW - 1), (Float(x) + 0.5) * scaleX - 0.5))
                        let x0 = Int(fx), x1 = min(x0 + 1, srcW - 1)
                        let ax = fx - Float(x0)
                        let v00 = Float(s[row0 + x0])
                        let v10 = Float(s[row0 + x1])
                        let v01 = Float(s[row1 + x0])
                        let v11 = Float(s[row1 + x1])
                        let val = (v00 * (1 - ax) + v10 * ax) * (1 - ay) + (v01 * (1 - ax) + v11 * ax) * ay
                        d[dRow + x] = UInt8(min(255, max(0, Int(val + 0.5))))
                    }
                }
            }
        }
        return dst
    }

    static func downsampleForPreview(_ src: [UInt8], width: Int, height: Int, maxDim: Int) -> ([UInt8], Int, Int) {
        let longEdge = max(width, height)
        guard longEdge > maxDim, width > 0, height > 0 else {
            return (src, width, height)
        }
        let scale = Double(maxDim) / Double(longEdge)
        let dw = max(16, Int((Double(width) * scale).rounded()))
        let dh = max(16, Int((Double(height) * scale).rounded()))
        return (resizeBilinearRGB(src, sw: width, sh: height, dw: dw, dh: dh), dw, dh)
    }

    static func resizeBilinearRGB(_ src: [UInt8], sw: Int, sh: Int, dw: Int, dh: Int) -> [UInt8] {
        var dst = [UInt8](repeating: 0, count: dw * dh * 3)
        let scaleX = Float(sw) / Float(dw), scaleY = Float(sh) / Float(dh)
        src.withUnsafeBufferPointer { sPtr in
            dst.withUnsafeMutableBufferPointer { dPtr in
                guard let s = sPtr.baseAddress, let d = dPtr.baseAddress else { return }
                for y in 0..<dh {
                    let fy = Float(y) * scaleY
                    let y0 = Int(fy), y1 = min(y0 + 1, sh - 1)
                    let ay = fy - Float(y0)
                    let row0 = y0 * sw * 3
                    let row1 = y1 * sw * 3
                    let dRow = y * dw * 3
                    for x in 0..<dw {
                        let fx = Float(x) * scaleX
                        let x0 = Int(fx), x1 = min(x0 + 1, sw - 1)
                        let ax = fx - Float(x0)
                        let w00 = (1 - ax) * (1 - ay)
                        let w10 = ax * (1 - ay)
                        let w01 = (1 - ax) * ay
                        let w11 = ax * ay
                        let p00 = row0 + x0 * 3
                        let p10 = row0 + x1 * 3
                        let p01 = row1 + x0 * 3
                        let p11 = row1 + x1 * 3
                        let di = dRow + x * 3
                        d[di]     = UInt8(min(255, max(0, Int(Float(s[p00])     * w00 + Float(s[p10])     * w10 + Float(s[p01])     * w01 + Float(s[p11])     * w11 + 0.5))))
                        d[di + 1] = UInt8(min(255, max(0, Int(Float(s[p00 + 1]) * w00 + Float(s[p10 + 1]) * w10 + Float(s[p01 + 1]) * w01 + Float(s[p11 + 1]) * w11 + 0.5))))
                        d[di + 2] = UInt8(min(255, max(0, Int(Float(s[p00 + 2]) * w00 + Float(s[p10 + 2]) * w10 + Float(s[p01 + 2]) * w01 + Float(s[p11 + 2]) * w11 + 0.5))))
                    }
                }
            }
        }
        return dst
    }

    static func combineSBS(left: [UInt8], right: [UInt8], width: Int, height: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: width * 2 * height * 3)
        for y in 0..<height {
            let srcRow = y * width * 3
            let dstL = y * width * 2 * 3
            let dstR = dstL + width * 3
            out[dstL..<(dstL + width * 3)] = left[srcRow..<(srcRow + width * 3)]
            out[dstR..<(dstR + width * 3)] = right[srcRow..<(srcRow + width * 3)]
        }
        return out
    }

    static func combineSBSRGBA(left: [UInt8], right: [UInt8], width: Int, height: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: width * 2 * height * 4)
        for y in 0..<height {
            let srcRow = y * width * 4
            let dstL = y * width * 2 * 4
            let dstR = dstL + width * 4
            out[dstL..<(dstL + width * 4)] = left[srcRow..<(srcRow + width * 4)]
            out[dstR..<(dstR + width * 4)] = right[srcRow..<(srcRow + width * 4)]
        }
        return out
    }

    static func combineLRRL(left: [UInt8], right: [UInt8], width: Int, height: Int) -> [UInt8] {
        let outW = width * 2
        let outH = height * 2
        var out = [UInt8](repeating: 0, count: outW * outH * 3)
        let rowBytes = width * 3
        let outRowBytes = outW * 3
        for y in 0..<height {
            let srcRow = y * rowBytes
            // 上段: L | R
            let topDstL = y * outRowBytes
            let topDstR = topDstL + rowBytes
            out[topDstL..<(topDstL + rowBytes)] = left[srcRow..<(srcRow + rowBytes)]
            out[topDstR..<(topDstR + rowBytes)] = right[srcRow..<(srcRow + rowBytes)]
            // 下段: R | L
            let botDstL = (y + height) * outRowBytes
            let botDstR = botDstL + rowBytes
            out[botDstL..<(botDstL + rowBytes)] = right[srcRow..<(srcRow + rowBytes)]
            out[botDstR..<(botDstR + rowBytes)] = left[srcRow..<(srcRow + rowBytes)]
        }

        // 外枠と中央十字の細い境界線（黒）
        let b = max(2, min(outW, outH) / 400)
        let bh = max(1, b / 2)
        // 水平線（上端・中央・下端）
        for y in 0..<outH {
            if y < b || y >= outH - b || abs(y - height) < bh {
                let rowStart = y * outRowBytes
                for i in 0..<outRowBytes { out[rowStart + i] = 0 }
            } else {
                let rowStart = y * outRowBytes
                // 左端・中央・右端の垂直線
                for x in 0..<b {
                    let iL = rowStart + x * 3
                    let iR = rowStart + (outW - 1 - x) * 3
                    out[iL] = 0; out[iL + 1] = 0; out[iL + 2] = 0
                    out[iR] = 0; out[iR + 1] = 0; out[iR + 2] = 0
                }
                for x in max(0, width - bh)..<min(outW, width + bh) {
                    let iC = rowStart + x * 3
                    out[iC] = 0; out[iC + 1] = 0; out[iC + 2] = 0
                }
            }
        }
        return out
    }

    static func combineLRRLRGBA(left: [UInt8], right: [UInt8], width: Int, height: Int) -> [UInt8] {
        let outW = width * 2
        let outH = height * 2
        var out = [UInt8](repeating: 0, count: outW * outH * 4)
        let rowBytes = width * 4
        let outRowBytes = outW * 4
        for y in 0..<height {
            let srcRow = y * rowBytes
            let topDstL = y * outRowBytes
            let topDstR = topDstL + rowBytes
            out[topDstL..<(topDstL + rowBytes)] = left[srcRow..<(srcRow + rowBytes)]
            out[topDstR..<(topDstR + rowBytes)] = right[srcRow..<(srcRow + rowBytes)]

            let botDstL = (y + height) * outRowBytes
            let botDstR = botDstL + rowBytes
            out[botDstL..<(botDstL + rowBytes)] = right[srcRow..<(srcRow + rowBytes)]
            out[botDstR..<(botDstR + rowBytes)] = left[srcRow..<(srcRow + rowBytes)]
        }

        let b = max(2, min(outW, outH) / 400)
        let bh = max(1, b / 2)
        for y in 0..<outH {
            let rowStart = y * outRowBytes
            if y < b || y >= outH - b || abs(y - height) < bh {
                for x in 0..<outW {
                    let i = rowStart + x * 4
                    out[i] = 0; out[i + 1] = 0; out[i + 2] = 0; out[i + 3] = 255
                }
            } else {
                for x in 0..<b {
                    let iL = rowStart + x * 4
                    let iR = rowStart + (outW - 1 - x) * 4
                    out[iL] = 0; out[iL + 1] = 0; out[iL + 2] = 0; out[iL + 3] = 255
                    out[iR] = 0; out[iR + 1] = 0; out[iR + 2] = 0; out[iR + 3] = 255
                }
                for x in max(0, width - bh)..<min(outW, width + bh) {
                    let iC = rowStart + x * 4
                    out[iC] = 0; out[iC + 1] = 0; out[iC + 2] = 0; out[iC + 3] = 255
                }
            }
        }
        return out
    }

    static func makePolarized(left: [UInt8], right: [UInt8], width: Int, height: Int) -> [UInt8] {
        let rowBytes = width * 3
        var out = [UInt8](repeating: 0, count: height * rowBytes)
        for y in 0..<height {
            let rowStart = y * rowBytes
            if (y & 1) == 0 {
                out[rowStart..<(rowStart + rowBytes)] = left[rowStart..<(rowStart + rowBytes)]
            } else {
                out[rowStart..<(rowStart + rowBytes)] = right[rowStart..<(rowStart + rowBytes)]
            }
        }
        return out
    }

    static func makePolarizedRGBA(left: [UInt8], right: [UInt8], width: Int, height: Int) -> [UInt8] {
        let rowBytes = width * 4
        var out = [UInt8](repeating: 0, count: height * rowBytes)
        for y in 0..<height {
            let rowStart = y * rowBytes
            if (y & 1) == 0 {
                out[rowStart..<(rowStart + rowBytes)] = left[rowStart..<(rowStart + rowBytes)]
            } else {
                out[rowStart..<(rowStart + rowBytes)] = right[rowStart..<(rowStart + rowBytes)]
            }
        }
        return out
    }

    static func makeAnaglyph(left: [UInt8], right: [UInt8], width: Int, height: Int, type: AnaglyphType = .gray) -> [UInt8] {
        let count = width * height
        var out = [UInt8](repeating: 0, count: count * 3)
        left.withUnsafeBufferPointer { lPtr in
            right.withUnsafeBufferPointer { rPtr in
                out.withUnsafeMutableBufferPointer { oPtr in
                    guard let l = lPtr.baseAddress, let r = rPtr.baseAddress, let o = oPtr.baseAddress else { return }
                    switch type {
                    case .gray:
                        for i in 0..<count {
                            let idx = i * 3
                            let lGray = (77 * Int(l[idx]) + 150 * Int(l[idx + 1]) + 29 * Int(l[idx + 2])) >> 8
                            let rGray = (77 * Int(r[idx]) + 150 * Int(r[idx + 1]) + 29 * Int(r[idx + 2])) >> 8
                            o[idx] = UInt8(lGray)
                            o[idx + 1] = UInt8(rGray)
                            o[idx + 2] = UInt8(rGray)
                        }
                    case .color:
                        for i in 0..<count {
                            let idx = i * 3
                            o[idx] = l[idx]
                            o[idx + 1] = r[idx + 1]
                            o[idx + 2] = r[idx + 2]
                        }
                    case .dubois:
                        for i in 0..<count {
                            let idx = i * 3
                            let lr = Float(l[idx]), lg = Float(l[idx + 1]), lb = Float(l[idx + 2])
                            let rr = Float(r[idx]), rg = Float(r[idx + 1]), rb = Float(r[idx + 2])
                            let outR = 0.437 * lr + 0.449 * lg + 0.164 * lb - 0.011 * rr - 0.032 * rg - 0.007 * rb
                            let outG = -0.062 * lr - 0.062 * lg - 0.024 * lb + 0.377 * rr + 0.761 * rg + 0.009 * rb
                            let outB = -0.048 * lr - 0.050 * lg - 0.017 * lb - 0.026 * rr - 0.093 * rg + 1.234 * rb
                            o[idx] = UInt8(max(0, min(255, Int(outR + 0.5))))
                            o[idx + 1] = UInt8(max(0, min(255, Int(outG + 0.5))))
                            o[idx + 2] = UInt8(max(0, min(255, Int(outB + 0.5))))
                        }
                    }
                }
            }
        }
        return out
    }

    static func renderPreviewNSImage(
        left: [UInt8],
        right: [UInt8],
        width: Int,
        height: Int,
        mode: StereoDisplayMode,
        isSwapped: Bool,
        transparentCorners: Bool,
        cardConfig: StereoCardMountConfig = StereoCardMountConfig(),
        mountContext: StereoCardSegmenter.OriginalCardMountContext? = nil,
        mountHint: StereoCardMountRenderer.MountAppearanceHint? = nil,
        cardAlphaMask: [UInt8]? = nil
    ) -> NSImage? {
        var tl = isSwapped ? right : left
        var tr = isSwapped ? left : right
        if mode != .stereoviewCard, let mask = cardAlphaMask, mask.count >= width * height {
            StereoCardSegmenter.applyAlphaMaskBlack(&tl, alpha: mask, width: width, height: height)
            StereoCardSegmenter.applyAlphaMaskBlack(&tr, alpha: mask, width: width, height: height)
        }

        switch mode {
        case .twoD:
            if transparentCorners {
                let rgba = convertToRGBA(from: tl, width: width, height: height, transparentCorners: true)
                return StereoImageIO.makeNSImageFromRGBA(rgba, width: width, height: height, hasAlpha: true)
            }
            return StereoImageIO.makeNSImage(from: tl, width: width, height: height)
        case .sbs:
            if transparentCorners {
                let rgbaL = convertToRGBA(from: tl, width: width, height: height, transparentCorners: true)
                let rgbaR = convertToRGBA(from: tr, width: width, height: height, transparentCorners: true)
                let combinedRGBA = combineSBSRGBA(left: rgbaL, right: rgbaR, width: width, height: height)
                return StereoImageIO.makeNSImageFromRGBA(combinedRGBA, width: width * 2, height: height, hasAlpha: true)
            }
            let combined = combineSBS(left: tl, right: tr, width: width, height: height)
            return StereoImageIO.makeNSImage(from: combined, width: width * 2, height: height)
        case .lrrl:
            if transparentCorners {
                let rgbaL = convertToRGBA(from: tl, width: width, height: height, transparentCorners: true)
                let rgbaR = convertToRGBA(from: tr, width: width, height: height, transparentCorners: true)
                let gridRGBA = combineLRRLRGBA(left: rgbaL, right: rgbaR, width: width, height: height)
                return StereoImageIO.makeNSImageFromRGBA(gridRGBA, width: width * 2, height: height * 2, hasAlpha: true)
            }
            let grid = combineLRRL(left: tl, right: tr, width: width, height: height)
            return StereoImageIO.makeNSImage(from: grid, width: width * 2, height: height * 2)
        case .dubois, .colorAnaglyph, .grayAnaglyph:
            let type: AnaglyphType = (mode == .dubois) ? .dubois : (mode == .colorAnaglyph ? .color : .gray)
            let ana = makeAnaglyph(left: tl, right: tr, width: width, height: height, type: type)
            if transparentCorners {
                let anaRGBA = convertToRGBA(from: ana, width: width, height: height, transparentCorners: true)
                return StereoImageIO.makeNSImageFromRGBA(anaRGBA, width: width, height: height, hasAlpha: true)
            }
            return StereoImageIO.makeNSImage(from: ana, width: width, height: height)
        case .polarized:
            if transparentCorners {
                let rgbaL = convertToRGBA(from: tl, width: width, height: height, transparentCorners: true)
                let rgbaR = convertToRGBA(from: tr, width: width, height: height, transparentCorners: true)
                let polRGBA = makePolarizedRGBA(left: rgbaL, right: rgbaR, width: width, height: height)
                return StereoImageIO.makeNSImageFromRGBA(polRGBA, width: width, height: height, hasAlpha: true)
            }
            let pol = makePolarized(left: tl, right: tr, width: width, height: height)
            return StereoImageIO.makeNSImage(from: pol, width: width, height: height)
        case .stereoviewCard:
            let card = StereoCardMountRenderer.renderCardRGBA(
                leftRGB: tl,
                rightRGB: tr,
                printWidth: width,
                printHeight: height,
                config: cardConfig,
                mountContext: mountContext,
                mountHint: mountHint,
                transparentOuterCorners: true,
                printAlphaMask: cardAlphaMask
            )
            return StereoImageIO.makeNSImageFromRGBA(card.rgba, width: card.width, height: card.height, hasAlpha: true)
        }
    }

    static func drawMatchesOverlay(left: [UInt8], right: [UInt8], width: Int, height: Int, matches: [StereoMatchPoint]) -> [UInt8] {
        var buf = combineSBS(left: left, right: right, width: width, height: height)
        let outW = width * 2
        let colors: [[UInt8]] = [[80, 220, 255], [100, 255, 130], [255, 180, 60], [255, 90, 140], [180, 120, 255]]
        let inliers = matches.filter { $0.isInlier }
        let maxDisplayLines = 120
        let strideStep = max(1, inliers.count / maxDisplayLines)

        for (i, m) in inliers.enumerated() where i % strideStep == 0 {
            let col = colors[(i / strideStep) % colors.count]
            let x0 = Int(m.x1 + 0.5), y0 = Int(m.y1 + 0.5)
            let x1 = Int(m.x2 + 0.5) + width, y1 = Int(m.y2 + 0.5)
            var cx = x0, cy = y0
            let dx = abs(x1 - x0), dy = abs(y1 - y0)
            let sx = x0 < x1 ? 1 : -1, sy = y0 < y1 ? 1 : -1
            var err = dx - dy
            while true {
                if cx >= 0 && cx < outW && cy >= 0 && cy < height {
                    let idx = (cy * outW + cx) * 3
                    buf[idx] = col[0]; buf[idx + 1] = col[1]; buf[idx + 2] = col[2]
                }
                if cx == x1 && cy == y1 { break }
                let e2 = 2 * err
                if e2 > -dy { err -= dy; cx += sx }
                if e2 < dx { err += dx; cy += sy }
            }
            for d in -3...3 {
                for (px, py) in [(x0 + d, y0), (x0, y0 + d), (x1 + d, y1), (x1, y1 + d)] {
                    if px >= 0 && px < outW && py >= 0 && py < height {
                        let idx = (py * outW + px) * 3
                        buf[idx] = col[0]; buf[idx + 1] = col[1]; buf[idx + 2] = col[2]
                    }
                }
            }
        }
        return buf
    }

    static func convertToRGBA(
        from rgb: [UInt8],
        width: Int,
        height: Int,
        transparentCorners: Bool,
        isSBS: Bool = false
    ) -> [UInt8] {
        let count = width * height
        guard rgb.count >= count * 3 else { return [] }
        var rgba = [UInt8](repeating: 255, count: count * 4)

        if transparentCorners {
            var isCorner = [Bool](repeating: false, count: count)
            var queue = [Int]()
            queue.reserveCapacity(width * 8)

            var seeds = [Int]()
            if isSBS && width >= 4 {
                let halfW = width / 2
                // 左半分の4隅 + 右半分の4隅（計8隅）
                // これにより外周4隅だけでなく、中央上部の谷間と中央下部の谷間も完全に透明化される！
                seeds = [
                    0, halfW - 1, (height - 1) * width, (height - 1) * width + halfW - 1,
                    halfW, width - 1, (height - 1) * width + halfW, (height - 1) * width + width - 1
                ]
            } else {
                seeds = [0, width - 1, (height - 1) * width, (height - 1) * width + width - 1]
            }

            for c in seeds {
                let si = c * 3
                if max(rgb[si], max(rgb[si + 1], rgb[si + 2])) <= 36 {
                    isCorner[c] = true
                    queue.append(c)
                }
            }

            var head = 0
            while head < queue.count {
                let idx = queue[head]
                head += 1
                let x = idx % width
                let y = idx / width

                if x > 0 {
                    let n = idx - 1
                    if !isCorner[n] && max(rgb[n * 3], max(rgb[n * 3 + 1], rgb[n * 3 + 2])) <= 36 {
                        isCorner[n] = true
                        queue.append(n)
                    }
                }
                if x < width - 1 {
                    let n = idx + 1
                    if !isCorner[n] && max(rgb[n * 3], max(rgb[n * 3 + 1], rgb[n * 3 + 2])) <= 36 {
                        isCorner[n] = true
                        queue.append(n)
                    }
                }
                if y > 0 {
                    let n = idx - width
                    if !isCorner[n] && max(rgb[n * 3], max(rgb[n * 3 + 1], rgb[n * 3 + 2])) <= 36 {
                        isCorner[n] = true
                        queue.append(n)
                    }
                }
                if y < height - 1 {
                    let n = idx + width
                    if !isCorner[n] && max(rgb[n * 3], max(rgb[n * 3 + 1], rgb[n * 3 + 2])) <= 36 {
                        isCorner[n] = true
                        queue.append(n)
                    }
                }
            }

            rgb.withUnsafeBufferPointer { sPtr in
                rgba.withUnsafeMutableBufferPointer { dPtr in
                    guard let s = sPtr.baseAddress, let d = dPtr.baseAddress else { return }
                    for i in 0..<count {
                        let si = i * 3
                        let di = i * 4
                        let r = s[si]
                        let g = s[si + 1]
                        let b = s[si + 2]

                        if isCorner[i] {
                            let maxVal = max(r, max(g, b))
                            if maxVal <= 6 {
                                d[di] = 0; d[di + 1] = 0; d[di + 2] = 0; d[di + 3] = 0
                            } else {
                                let alpha = Float(maxVal - 6) / 30.0
                                let aByte = UInt8(min(255, max(0, Int(alpha * 255.0 + 0.5))))
                                d[di] = r
                                d[di + 1] = g
                                d[di + 2] = b
                                d[di + 3] = aByte
                            }
                        } else {
                            d[di] = r
                            d[di + 1] = g
                            d[di + 2] = b
                            d[di + 3] = 255
                        }
                    }
                }
            }
        } else {
            rgb.withUnsafeBufferPointer { sPtr in
                rgba.withUnsafeMutableBufferPointer { dPtr in
                    guard let s = sPtr.baseAddress, let d = dPtr.baseAddress else { return }
                    for i in 0..<count {
                        let si = i * 3
                        let di = i * 4
                        d[di] = s[si]
                        d[di + 1] = s[si + 1]
                        d[di + 2] = s[si + 2]
                        d[di + 3] = 255
                    }
                }
            }
        }
        return rgba
    }

    static func trimToTightBoundingBox(
        left: [UInt8],
        right: [UInt8],
        mask: [UInt8]? = nil,
        width: Int,
        height: Int
    ) -> (left: [UInt8], right: [UInt8], mask: [UInt8]?, width: Int, height: Int) {
        guard width > 0, height > 0 else {
            return (left, right, mask, width, height)
        }
        let requiredRGB = width * height * 3
        guard left.count >= requiredRGB, right.count >= requiredRGB else {
            let safeW = min(width, min(left.count, right.count) / max(1, height * 3))
            return (left, right, mask, max(1, safeW), height)
        }
        if let mask, mask.count >= width * height {
            var minX = width, maxX = -1, minY = height, maxY = -1
            for y in 0..<height {
                let row = y * width
                for x in 0..<width where mask[row + x] >= 16 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
            if maxX > minX + 16, maxY > minY + 16 {
                let tw = maxX - minX + 1
                let th = maxY - minY + 1
                if tw >= width && th >= height {
                    return (left, right, mask, width, height)
                }
                var croppedL = [UInt8](repeating: 0, count: tw * th * 3)
                var croppedR = [UInt8](repeating: 0, count: tw * th * 3)
                var croppedM = [UInt8](repeating: 0, count: tw * th)
                let rowBytes = tw * 3
                for dy in 0..<th {
                    let sy = minY + dy
                    let sRGB = (sy * width + minX) * 3
                    let dRGB = dy * rowBytes
                    croppedL[dRGB..<(dRGB + rowBytes)] = left[sRGB..<(sRGB + rowBytes)]
                    croppedR[dRGB..<(dRGB + rowBytes)] = right[sRGB..<(sRGB + rowBytes)]
                    let sM = sy * width + minX
                    let dM = dy * tw
                    croppedM[dM..<(dM + tw)] = mask[sM..<(sM + tw)]
                }
                return (croppedL, croppedR, croppedM, tw, th)
            }
            return (left, right, mask, width, height)
        }

        let threshold: UInt8 = 24

        func findBBox(img: [UInt8]) -> (minX: Int, maxX: Int, minY: Int, maxY: Int)? {
            var minX = width, maxX = -1, minY = height, maxY = -1
            for y in 0..<height {
                let rowOffset = y * width * 3
                for x in 0..<width {
                    let idx = rowOffset + x * 3
                    if img[idx] > threshold || img[idx + 1] > threshold || img[idx + 2] > threshold {
                        if x < minX { minX = x }
                        if x > maxX { maxX = x }
                        if y < minY { minY = y }
                        if y > maxY { maxY = y }
                    }
                }
            }
            if minX > maxX || minY > maxY { return nil }

            // 端の1pxがリサンプリングで暗くなったフリンジ（黒ライン）を除去するためインセットするが、
            // 既に全4辺が黒フリンジのないクリーンな矩形であれば不要な1px削りを行わない
            let touchesAllSides = (minX == 0 && maxX == width - 1 && minY == 0 && maxY == height - 1)
            let hasCleanEdges: Bool = {
                guard touchesAllSides else { return false }
                func edgeAvgLuma(isRow: Bool, pos: Int) -> Int {
                    let limit = isRow ? width : height
                    let step = max(1, limit / 48)
                    var sum = 0, cnt = 0
                    var k = 0
                    while k < limit {
                        let i = isRow ? (pos * width + k) * 3 : (k * width + pos) * 3
                        sum += (Int(img[i]) + Int(img[i + 1]) + Int(img[i + 2])) / 3
                        cnt += 1
                        k += step
                    }
                    return cnt > 0 ? sum / cnt : 0
                }
                return min(min(edgeAvgLuma(isRow: true, pos: 0), edgeAvgLuma(isRow: true, pos: height - 1)),
                           min(edgeAvgLuma(isRow: false, pos: 0), edgeAvgLuma(isRow: false, pos: width - 1))) >= 32
            }()
            if !hasCleanEdges && minX + 2 < maxX && minY + 2 < maxY {
                minX += 1
                maxX -= 1
                minY += 1
                maxY -= 1
            }
            return (minX, maxX, minY, maxY)
        }

        let bboxL = findBBox(img: left)
        let bboxR = findBBox(img: right)

        guard let bL = bboxL, let bR = bboxR else {
            return (left, right, mask, width, height)
        }

        // アナグリフ等で片側チャンネルだけが光って横線になるのを防ぐため、両眼共通の有効範囲を採用
        let minY = max(bL.minY, bR.minY)
        let maxY = min(bL.maxY, bR.maxY)
        let targetH = max(1, maxY - minY + 1)

        let wL = max(1, bL.maxX - bL.minX + 1)
        let wR = max(1, bR.maxX - bR.minX + 1)
        let targetW = max(wL, wR)

        // If practically full frame, keep original
        if targetW >= width && targetH >= height {
            return (left, right, mask, width, height)
        }

        let startX_L = max(0, min(width - targetW, bL.minX - (targetW - wL) / 2))
        let startX_R = max(0, min(width - targetW, bR.minX - (targetW - wR) / 2))

        var croppedL = [UInt8](repeating: 0, count: targetW * targetH * 3)
        var croppedR = [UInt8](repeating: 0, count: targetW * targetH * 3)

        for dy in 0..<targetH {
            let sy = minY + dy
            if sy < 0 || sy >= height { continue }
            let srcRowL = sy * width * 3
            let srcRowR = sy * width * 3
            let dstRow = dy * targetW * 3

            for dx in 0..<targetW {
                let sxL = startX_L + dx
                if sxL >= 0 && sxL < width {
                    let sIdx = srcRowL + sxL * 3
                    let dIdx = dstRow + dx * 3
                    croppedL[dIdx] = left[sIdx]
                    croppedL[dIdx + 1] = left[sIdx + 1]
                    croppedL[dIdx + 2] = left[sIdx + 2]
                }
                let sxR = startX_R + dx
                if sxR >= 0 && sxR < width {
                    let sIdx = srcRowR + sxR * 3
                    let dIdx = dstRow + dx * 3
                    croppedR[dIdx] = right[sIdx]
                    croppedR[dIdx + 1] = right[sIdx + 1]
                    croppedR[dIdx + 2] = right[sIdx + 2]
                }
            }
        }

        return (croppedL, croppedR, nil, targetW, targetH)
    }
}
