import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 一括自動復元後の低解像度 L/R ペアをローカルキャッシュ (`~/Library/Caches/ViewStereo/PreviewCache/`) に保存し、
/// ファイルブラウザでの切り替え時に即座にプレビュー表示するためのキャッシュストア。
enum StereoPreviewCache {

    struct Metadata: Codable, Sendable {
        let width: Int
        let height: Int
        let windowShiftX: Double
        let isSwapped: Bool
        var isNegativeInverted: Bool? = nil
        let preservedArch: Bool
        let verticalRMSE: Double
        let disparityRangePercent: Double
        var nearParallaxPercent: Double? = nil
        var farParallaxPercent: Double? = nil
        var hasWindowViolationRisk: Bool? = nil
        let savedAt: Date
        var recipeSignature: String? = nil
        var sampledCardR: UInt8? = nil
        var sampledCardG: UInt8? = nil
        var sampledCardB: UInt8? = nil
        var centerGapRatio: Double? = nil
        var archTopRxRatio: Double? = nil
        var archTopRyRatio: Double? = nil
        var archBotRxRatio: Double? = nil
        var archBotRyRatio: Double? = nil
        var archTopExp: Double? = nil

        var mountAppearanceHint: StereoCardMountRenderer.MountAppearanceHint? {
            guard let r = sampledCardR, let g = sampledCardG, let b = sampledCardB else {
                return nil
            }
            let arch: StereoCardSegmenter.ArchShapeParams?
            if let trx = archTopRxRatio, let tryR = archTopRyRatio {
                arch = StereoCardSegmenter.ArchShapeParams(
                    topRxRatio: trx,
                    topRyRatio: tryR,
                    botRxRatio: archBotRxRatio ?? 0.0,
                    botRyRatio: archBotRyRatio ?? 0.0,
                    topArchExp: archTopExp ?? 2.0
                )
            } else {
                arch = nil
            }
            return StereoCardMountRenderer.MountAppearanceHint(
                sampledCardRGB: (r, g, b),
                centerGapRatio: centerGapRatio,
                archParams: arch
            )
        }

        mutating func applyMountHint(_ hint: StereoCardMountRenderer.MountAppearanceHint?) {
            guard let hint else { return }
            sampledCardR = hint.sampledR
            sampledCardG = hint.sampledG
            sampledCardB = hint.sampledB
            centerGapRatio = hint.centerGapRatio
            if let arch = hint.archParams {
                archTopRxRatio = arch.topRxRatio
                archTopRyRatio = arch.topRyRatio
                archBotRxRatio = arch.botRxRatio
                archBotRyRatio = arch.botRyRatio
                archTopExp = arch.topArchExp
            }
        }

        mutating func applyMountContext(_ ctx: StereoCardSegmenter.OriginalCardMountContext?) {
            guard let ctx else { return }
            applyMountHint(StereoCardMountRenderer.MountAppearanceHint(from: ctx))
        }

        func matches(
            expectedSignature: String,
            expectedWindowShiftX: Double?,
            expectedIsSwapped: Bool?,
            expectedIsNegativeInverted: Bool? = nil
        ) -> Bool {
            guard let sig = recipeSignature, sig == expectedSignature else {
                return false
            }
            if let expectedShift = expectedWindowShiftX,
               abs(expectedShift - windowShiftX) >= 1e-4 {
                return false
            }
            if let expectedSwap = expectedIsSwapped,
               expectedSwap != isSwapped {
                return false
            }
            if let expectedNeg = expectedIsNegativeInverted,
               expectedNeg != (isNegativeInverted ?? false) {
                return false
            }
            return true
        }
    }

    static func makeRecipeSignature(
        cardModeRaw: String,
        useCoreML: Bool,
        colorModeRaw: String,
        colorEngineRaw: String = StereoAutoColorEngine.raftSpatial.rawValue,
        colorStrength: Double = 1.0,
        keepAR: Bool,
        useMask: Bool,
        useSaliency: Bool,
        removeNoise: Bool,
        reconstructionKey: String,
        maskGuideOverride: FolderMaskGuideOverride?,
        cardDewarpParams: CardDewarpParams? = nil,
        baselineScale: Double = 1.0,
        crossEyeOptions: StereoCrossEyePatchOptions? = nil
    ) -> String {
        let maskSig: String
        if let ov = maskGuideOverride {
            maskSig = String(
                format: "%.4f,%.4f,%.4f,%.4f|%.4f,%.4f,%.4f,%.4f|%.4f,%.4f,%.4f,%.2f",
                ov.boxL.normMinX, ov.boxL.normMinY, ov.boxL.normMaxX, ov.boxL.normMaxY,
                ov.boxR.normMinX, ov.boxR.normMinY, ov.boxR.normMaxX, ov.boxR.normMaxY,
                ov.topArchRatio, ov.botRoundRatio, ov.insetRatio ?? 0.006, ov.skewAngleDeg ?? 0.0
            )
        } else {
            maskSig = "none"
        }
        let colorSig = String(format: "%@|%@|%.2f", colorModeRaw, colorEngineRaw, min(max(colorStrength, 0.0), 1.0))
        var sig = "\(cardModeRaw)|\(useCoreML)|\(colorSig)|\(keepAR)|\(useMask)|\(useSaliency)|\(removeNoise)|\(reconstructionKey)|\(maskSig)"
        if let dewarpFrag = cardDewarpParams?.recipeSignatureFragment {
            sig += "|\(dewarpFrag)"
        }
        let clampedBase = min(max(baselineScale, 0.50), 1.50)
        if abs(clampedBase - 1.0) >= 1e-4 {
            sig += String(format: "|base:%.2f", clampedBase)
        }
        if let cepFrag = crossEyeOptions?.recipeSignatureFragment, !cepFrag.isEmpty {
            sig += "|\(cepFrag)"
            NSLog("[CrossEye] makeRecipeSignature fragment=%@", cepFrag)
        }
        return sig
    }

    struct CachedEntry: Sendable {
        let leftRGB: [UInt8]
        let rightRGB: [UInt8]
        let cardMask: [UInt8]?
        let metadata: Metadata
    }

    private static func cacheRootDirectory() -> URL? {
        let lib = ViewStereoLibraryManager.shared
        if lib.useCentralLibrary {
            return lib.previewsRootURL()
        }
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return caches
            .appendingPathComponent("ViewStereo", isDirectory: true)
            .appendingPathComponent("PreviewCache", isDirectory: true)
    }

    private static func cacheDirectory(for folderURL: URL) -> URL? {
        let lib = ViewStereoLibraryManager.shared
        if lib.useCentralLibrary {
            return lib.previewsDirectory(for: folderURL)
        }
        guard let root = cacheRootDirectory() else { return nil }
        return root.appendingPathComponent(sha256Hex(folderURL.standardizedFileURL.path), isDirectory: true)
    }

    private static func sha256Hex(_ text: String) -> String {
        let normalized = text.precomposedStringWithCanonicalMapping
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func save(
        folderURL: URL,
        relKey: String,
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        cardMask: [UInt8]? = nil,
        metadata: Metadata
    ) {
        let w = metadata.width
        let h = metadata.height
        guard w > 0, h > 0,
              leftRGB.count >= w * h * 3,
              rightRGB.count >= w * h * 3,
              let dir = cacheDirectory(for: folderURL) else {
            return
        }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let keyHash = ViewStereoLibraryManager.shared.itemHash(for: relKey)
            let leftURL = dir.appendingPathComponent("\(keyHash)_L.jpg")
            let rightURL = dir.appendingPathComponent("\(keyHash)_R.jpg")
            let maskURL = dir.appendingPathComponent("\(keyHash)_M.png")
            let metaURL = dir.appendingPathComponent("\(keyHash).json")

            guard writeJPEG(rgb: leftRGB, width: w, height: h, to: leftURL),
                  writeJPEG(rgb: rightRGB, width: w, height: h, to: rightURL) else {
                return
            }
            if let mask = cardMask, mask.count >= w * h {
                _ = writePNGGray8(mask: mask, width: w, height: h, to: maskURL)
            } else {
                try? FileManager.default.removeItem(at: maskURL)
            }
            let data = try JSONEncoder().encode(metadata)
            try data.write(to: metaURL, options: .atomic)
        } catch {
            // キャッシュ保存失敗は致命的ではないため握りつぶす
        }
    }

    nonisolated static func load(folderURL: URL, relKey: String) -> CachedEntry? {
        guard let dir = cacheDirectory(for: folderURL) else { return nil }
        let keyHash = ViewStereoLibraryManager.shared.itemHash(for: relKey)
        let leftURL = dir.appendingPathComponent("\(keyHash)_L.jpg")
        let rightURL = dir.appendingPathComponent("\(keyHash)_R.jpg")
        let maskURL = dir.appendingPathComponent("\(keyHash)_M.png")
        let metaURL = dir.appendingPathComponent("\(keyHash).json")

        guard FileManager.default.fileExists(atPath: metaURL.path),
              let metaData = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(Metadata.self, from: metaData),
              let leftRGB = readJPEGAsRGB(from: leftURL, expectedW: meta.width, expectedH: meta.height),
              let rightRGB = readJPEGAsRGB(from: rightURL, expectedW: meta.width, expectedH: meta.height) else {
            return nil
        }
        let cardMask: [UInt8]?
        if FileManager.default.fileExists(atPath: maskURL.path) {
            cardMask = readPNGAsGray8(from: maskURL, expectedW: meta.width, expectedH: meta.height)
        } else {
            cardMask = nil
        }
        return CachedEntry(leftRGB: leftRGB, rightRGB: rightRGB, cardMask: cardMask, metadata: meta)
    }

    nonisolated static func invalidate(folderURL: URL, relKey: String) {
        guard let dir = cacheDirectory(for: folderURL) else { return }
        let keyHash = ViewStereoLibraryManager.shared.itemHash(for: relKey)
        for suffix in ["_L.jpg", "_R.jpg", "_M.png", ".json"] {
            let u = dir.appendingPathComponent("\(keyHash)\(suffix)")
            try? FileManager.default.removeItem(at: u)
        }
    }

    nonisolated static func totalCacheSizeBytes() -> Int64 {
        guard let root = cacheRootDirectory() else {
            return 0
        }
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    nonisolated static func clearFolder(_ folderURL: URL) {
        guard let dir = cacheDirectory(for: folderURL) else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    nonisolated static func clearAll() {
        guard let root = cacheRootDirectory() else {
            return
        }
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - JPEG Helpers

    private static func writeJPEG(rgb: [UInt8], width: Int, height: Int, to url: URL) -> Bool {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            rgba[i * 4 + 0] = rgb[i * 3 + 0]
            rgba[i * 4 + 1] = rgb[i * 3 + 1]
            rgba[i * 4 + 2] = rgb[i * 3 + 2]
        }
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            return false
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    private static func readJPEGAsRGB(from url: URL, expectedW: Int, expectedH: Int) -> [UInt8]? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        let w = cgImage.width
        let h = cgImage.height
        guard w == expectedW, h == expectedH, w > 0, h > 0 else { return nil }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            rgb[i * 3 + 0] = rgba[i * 4 + 0]
            rgb[i * 3 + 1] = rgba[i * 4 + 1]
            rgb[i * 3 + 2] = rgba[i * 4 + 2]
        }
        return rgb
    }

    private static func writePNGGray8(mask: [UInt8], width: Int, height: Int, to url: URL) -> Bool {
        let count = width * height
        guard mask.count >= count else { return false }
        let data = Data(mask.prefix(count))
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        return CGImageDestinationFinalize(dest)
    }

    private static func readPNGAsGray8(from url: URL, expectedW: Int, expectedH: Int) -> [UInt8]? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        let w = cgImage.width
        let h = cgImage.height
        guard w == expectedW, h == expectedH, w > 0, h > 0 else { return nil }
        var gray = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(
            data: &gray,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        return gray
    }
}
