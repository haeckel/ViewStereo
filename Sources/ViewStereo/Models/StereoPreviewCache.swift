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
        let savedAt: Date
        var recipeSignature: String? = nil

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
        keepAR: Bool,
        useMask: Bool,
        useSaliency: Bool,
        removeNoise: Bool,
        reconstructionKey: String,
        maskGuideOverride: FolderMaskGuideOverride?
    ) -> String {
        let maskSig: String
        if let ov = maskGuideOverride {
            maskSig = String(
                format: "%.4f,%.4f,%.4f,%.4f|%.4f,%.4f,%.4f,%.4f|%.4f,%.4f,%.4f",
                ov.boxL.normMinX, ov.boxL.normMinY, ov.boxL.normMaxX, ov.boxL.normMaxY,
                ov.boxR.normMinX, ov.boxR.normMinY, ov.boxR.normMaxX, ov.boxR.normMaxY,
                ov.topArchRatio, ov.botRoundRatio, ov.insetRatio ?? 0.006
            )
        } else {
            maskSig = "none"
        }
        return "\(cardModeRaw)|\(useCoreML)|\(colorModeRaw)|\(keepAR)|\(useMask)|\(useSaliency)|\(removeNoise)|\(reconstructionKey)|\(maskSig)"
    }

    struct CachedEntry: Sendable {
        let leftRGB: [UInt8]
        let rightRGB: [UInt8]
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
            let metaURL = dir.appendingPathComponent("\(keyHash).json")

            guard writeJPEG(rgb: leftRGB, width: w, height: h, to: leftURL),
                  writeJPEG(rgb: rightRGB, width: w, height: h, to: rightURL) else {
                return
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
        let metaURL = dir.appendingPathComponent("\(keyHash).json")

        guard FileManager.default.fileExists(atPath: metaURL.path),
              let metaData = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(Metadata.self, from: metaData),
              let leftRGB = readJPEGAsRGB(from: leftURL, expectedW: meta.width, expectedH: meta.height),
              let rightRGB = readJPEGAsRGB(from: rightURL, expectedW: meta.width, expectedH: meta.height) else {
            return nil
        }
        return CachedEntry(leftRGB: leftRGB, rightRGB: rightRGB, metadata: meta)
    }

    nonisolated static func invalidate(folderURL: URL, relKey: String) {
        guard let dir = cacheDirectory(for: folderURL) else { return }
        let keyHash = ViewStereoLibraryManager.shared.itemHash(for: relKey)
        for suffix in ["_L.jpg", "_R.jpg", ".json"] {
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
}
