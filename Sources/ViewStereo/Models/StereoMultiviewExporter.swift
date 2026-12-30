import CoreGraphics
import Foundation
import ImageIO
import StereoStudioCore
import UniformTypeIdentifiers

/// WAFT-Stereo 2 パス LRC（または RAFT フォールバック）の双方向視差フィールドを用いて、
/// スーパースムーズ・ウィグルグラム（GIF）、Looking Glass Quilt（PNG）、およびレンチキュラー用多眼連番 PNG を書き出すエクスポータ。
enum StereoMultiviewExporter {

    enum ExportError: Error, LocalizedError {
        case invalidDimensions
        case imageCreationFailed
        case destinationCreationFailed
        case finalizeFailed

        var errorDescription: String? {
            switch self {
            case .invalidDimensions:
                return "Invalid image dimensions for multiview export."
            case .imageCreationFailed:
                return "Failed to construct CGImage for multiview frame."
            case .destinationCreationFailed:
                return "Failed to create output image destination."
            case .finalizeFailed:
                return "Failed to finalize exported multiview file."
            }
        }
    }

    /// L〜R 間を多視点補間した滑らかな往復アニメーション GIF を書き出す。
    /// - Parameters:
    ///   - steps: 片道の視点分割数（既定 6 → t = 0.0, 0.2, 0.4, 0.6, 0.8, 1.0 の往復 10 フレーム）
    ///   - frameDelay: 1 フレームあたりの表示秒数（既定 0.065 秒）
    ///   - maxDimension: 長辺上限ピクセル数（既定 960 px、GIF 容量最適化）
    static func exportSmoothWiggleGIF(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width: Int,
        height: Int,
        field: StudioRAFTRebaselineField,
        to url: URL,
        cardAlphaMask: [UInt8]? = nil,
        steps: Int = 6,
        frameDelay: Double = 0.065,
        maxDimension: Int = 960
    ) throws {
        guard width >= 16, height >= 16,
              leftRGB.count == width * height * 3,
              rightRGB.count == width * height * 3 else {
            throw ExportError.invalidDimensions
        }

        let clampedSteps = max(3, min(16, steps))
        var forwardImages: [CGImage] = []
        forwardImages.reserveCapacity(clampedSteps)

        let scale = min(1.0, Double(maxDimension) / Double(max(width, height)))
        let outW = max(16, Int((Double(width) * scale).rounded()))
        let outH = max(16, Int((Double(height) * scale).rounded()))

        for i in 0..<clampedSteps {
            let t = Double(i) / Double(clampedSteps - 1)
            let synth = StudioRAFTRebaseliner.synthesizeView(
                leftRGB: leftRGB,
                rightRGB: rightRGB,
                field: field,
                t: t
            )
            let cg = try makeCGImage(
                rgb: synth.rgb,
                width: width,
                height: height,
                targetWidth: outW,
                targetHeight: outH,
                cardAlphaMask: cardAlphaMask
            )
            forwardImages.append(cg)
        }

        // 往復ループ（折り返し端の重複フレームを除いて滑らかに）
        var loopFrames = forwardImages
        if clampedSteps > 2 {
            for i in stride(from: clampedSteps - 2, through: 1, by: -1) {
                loopFrames.append(forwardImages[i])
            }
        }

        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.gif.identifier as CFString,
            loopFrames.count,
            nil
        ) else {
            throw ExportError.destinationCreationFailed
        }

        let gifProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0
            ]
        ]
        CGImageDestinationSetProperties(dest, gifProps as CFDictionary)

        let frameProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: frameDelay,
                kCGImagePropertyGIFUnclampedDelayTime: frameDelay
            ]
        ]
        for frame in loopFrames {
            CGImageDestinationAddImage(dest, frame, frameProps as CFDictionary)
        }

        guard CGImageDestinationFinalize(dest) else {
            throw ExportError.finalizeFailed
        }
    }

    /// Looking Glass Studio 互換の Quilt PNG（左下スタート・右→上順）を書き出す。
    /// - Parameters:
    ///   - cols: 横タイル数（既定 5）
    ///   - rows: 縦タイル数（既定 9 → 計 45 視点）
    ///   - tileMaxWidth: 1 タイルあたりの横幅上限（既定 420 px）
    ///   - maxQuiltDimension: Quilt 全体の縦横最大ピクセル数（既定 4096 px、Looking Glass Studio 互換 4K 収まり）
    static func exportLookingGlassQuiltPNG(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width: Int,
        height: Int,
        field: StudioRAFTRebaselineField,
        to url: URL,
        cardAlphaMask: [UInt8]? = nil,
        cols: Int = 5,
        rows: Int = 9,
        tileMaxWidth: Int = 420,
        maxQuiltDimension: Int = 4096
    ) throws {
        guard width >= 16, height >= 16,
              leftRGB.count == width * height * 3,
              rightRGB.count == width * height * 3 else {
            throw ExportError.invalidDimensions
        }

        let c = max(2, cols)
        let r = max(2, rows)
        let totalViews = c * r
        let tileScale = min(
            1.0,
            Double(tileMaxWidth) / Double(width),
            Double(maxQuiltDimension) / Double(width * c),
            Double(maxQuiltDimension) / Double(height * r)
        )
        let tileW = max(16, Int((Double(width) * tileScale).rounded()))
        let tileH = max(16, Int((Double(height) * tileScale).rounded()))
        let quiltW = tileW * c
        let quiltH = tileH * r

        let colorSpace = sRGBColorSpace()
        guard let ctx = CGContext(
            data: nil,
            width: quiltW,
            height: quiltH,
            bitsPerComponent: 8,
            bytesPerRow: quiltW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw ExportError.imageCreationFailed
        }
        ctx.interpolationQuality = .high

        // Looking Glass 規約: ビュー 0（最左視点）を左下 (col=0, row=0)、右へ進み上段へ配置。
        // CGContext は原点が左下なので、y = row * tileH がそのまま Looking Glass の配置と一致する。
        for viewIdx in 0..<totalViews {
            let t = Double(viewIdx) / Double(max(1, totalViews - 1))
            let synth = StudioRAFTRebaseliner.synthesizeView(
                leftRGB: leftRGB,
                rightRGB: rightRGB,
                field: field,
                t: t
            )
            let tileCG = try makeCGImage(
                rgb: synth.rgb,
                width: width,
                height: height,
                targetWidth: tileW,
                targetHeight: tileH,
                cardAlphaMask: cardAlphaMask
            )
            let col = viewIdx % c
            let row = viewIdx / c
            let rect = CGRect(x: col * tileW, y: row * tileH, width: tileW, height: tileH)
            ctx.draw(tileCG, in: rect)
        }

        guard let quiltCG = ctx.makeImage() else {
            throw ExportError.imageCreationFailed
        }
        try writePNG(quiltCG, to: url)
    }

    /// レンチキュラー印刷用の多眼連番 PNG を指定フォルダへ書き出す。
    static func exportLenticularSequence(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width: Int,
        height: Int,
        field: StudioRAFTRebaselineField,
        to directoryURL: URL,
        baseName: String,
        cardAlphaMask: [UInt8]? = nil,
        viewCount: Int = 12
    ) throws {
        guard width >= 16, height >= 16,
              leftRGB.count == width * height * 3,
              rightRGB.count == width * height * 3 else {
            throw ExportError.invalidDimensions
        }

        let count = max(3, min(64, viewCount))
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        for i in 0..<count {
            let t = Double(i) / Double(count - 1)
            let synth = StudioRAFTRebaseliner.synthesizeView(
                leftRGB: leftRGB,
                rightRGB: rightRGB,
                field: field,
                t: t
            )
            let cg = try makeCGImage(
                rgb: synth.rgb,
                width: width,
                height: height,
                targetWidth: width,
                targetHeight: height,
                cardAlphaMask: cardAlphaMask
            )
            let fileURL = directoryURL.appendingPathComponent(String(format: "%@_view_%02d.png", baseName, i + 1))
            try writePNG(cg, to: fileURL)
        }
    }

    // MARK: - Helpers

    private static func sRGBColorSpace() -> CGColorSpace {
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    private static func makeCGImage(
        rgb: [UInt8],
        width: Int,
        height: Int,
        targetWidth: Int,
        targetHeight: Int,
        cardAlphaMask: [UInt8]? = nil
    ) throws -> CGImage {
        let n = width * height
        let hasMask = (cardAlphaMask?.count == n)
        var rgba = [UInt8](repeating: 255, count: n * 4)
        if hasMask, let mask = cardAlphaMask {
            for i in 0..<n {
                if mask[i] >= 128 {
                    rgba[i * 4] = rgb[i * 3]
                    rgba[i * 4 + 1] = rgb[i * 3 + 1]
                    rgba[i * 4 + 2] = rgb[i * 3 + 2]
                } else {
                    rgba[i * 4] = 0
                    rgba[i * 4 + 1] = 0
                    rgba[i * 4 + 2] = 0
                }
            }
        } else {
            for i in 0..<n {
                rgba[i * 4] = rgb[i * 3]
                rgba[i * 4 + 1] = rgb[i * 3 + 1]
                rgba[i * 4 + 2] = rgb[i * 3 + 2]
            }
        }
        let colorSpace = sRGBColorSpace()
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let srcCG = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            throw ExportError.imageCreationFailed
        }

        if targetWidth == width && targetHeight == height {
            return srcCG
        }

        guard let ctx = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: targetWidth * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw ExportError.imageCreationFailed
        }
        ctx.interpolationQuality = .high
        ctx.draw(srcCG, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let resized = ctx.makeImage() else {
            throw ExportError.imageCreationFailed
        }
        return resized
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw ExportError.destinationCreationFailed
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw ExportError.finalizeFailed
        }
    }
}
