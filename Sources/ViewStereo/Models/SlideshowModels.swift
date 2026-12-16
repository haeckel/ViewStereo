import AppKit
import CoreGraphics
import Foundation

// MARK: - スライドショー設定・モデル

/// スライド切替トランジション（立体視の眼精疲労軽減のため黒挟みフェードを既定とする）
enum SlideshowTransition: String, CaseIterable, Identifiable {
    case dipToBlack = "dipToBlack"
    case cut = "cut"
    case crossfade = "crossfade"

    var id: String { rawValue }

    var labelKey: String {
        switch self {
        case .dipToBlack: return "Dip to Black"
        case .cut: return "Cut (Instant)"
        case .crossfade: return "Short Crossfade"
        }
    }

    var fadeDuration: TimeInterval {
        switch self {
        case .dipToBlack: return 0.22
        case .cut: return 0.0
        case .crossfade: return 0.18
        }
    }
}

/// SBS 出力時の画面フィット方式（外部 3D モニター・AR グラス・3D TV 対応）
enum SlideshowSBSLayout: String, CaseIterable, Identifiable {
    case standard = "standard"
    case fullSBS = "fullSBS"
    case halfSBS = "halfSBS"

    var id: String { rawValue }

    var labelKey: String {
        switch self {
        case .standard: return "Standard SBS"
        case .fullSBS: return "Full-SBS (Split Fit)"
        case .halfSBS: return "Half-SBS (3D TV 50%)"
        }
    }
}

/// スライドショーの再生対象スコープ
enum SlideshowScope: String, CaseIterable, Identifiable {
    case allInWorkspace = "all"
    case selectedOnly = "selected"

    var id: String { rawValue }
}

/// 出力先ディスプレイの指定
enum SlideshowTargetDisplay: Hashable, Identifiable {
    case currentScreen
    case external(displayID: CGDirectDisplayID, name: String, pixelWidth: Int, pixelHeight: Int)

    var id: String {
        switch self {
        case .currentScreen:
            return "current"
        case .external(let displayID, _, _, _):
            return "screen-\(displayID)"
        }
    }

    var displayID: CGDirectDisplayID? {
        switch self {
        case .currentScreen: return nil
        case .external(let id, _, _, _): return id
        }
    }

    var displayName: String {
        switch self {
        case .currentScreen:
            return String(localized: "Current Display")
        case .external(_, let name, _, _):
            return name
        }
    }

    @MainActor
    var resolutionLabel: String? {
        switch self {
        case .currentScreen:
            guard let screen = Self.resolveCurrentScreen() else { return nil }
            let scale = screen.backingScaleFactor
            return "\(Int(round(screen.frame.width * scale)))×\(Int(round(screen.frame.height * scale)))"
        case .external(_, _, let pw, let ph):
            return "\(pw)×\(ph)"
        }
    }

    @MainActor
    static func screenDisplayID(for screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    @MainActor
    static func resolveCurrentScreen() -> NSScreen? {
        let app: NSApplication? = NSApp
        return app?.mainWindow?.screen ?? app?.keyWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// 接続中のディスプレイ一覧を返す（先頭は常に .currentScreen、続いて接続中の各ディスプレイ）
    @MainActor
    static func availableTargets() -> [SlideshowTargetDisplay] {
        var result: [SlideshowTargetDisplay] = [.currentScreen]
        let currentID = resolveCurrentScreen().map { screenDisplayID(for: $0) }
        for screen in NSScreen.screens {
            let sid = screenDisplayID(for: screen)
            if sid == 0 || sid == currentID { continue }
            let scale = screen.backingScaleFactor
            let pw = Int(round(screen.frame.width * scale))
            let ph = Int(round(screen.frame.height * scale))
            result.append(.external(displayID: sid, name: screen.localizedName, pixelWidth: pw, pixelHeight: ph))
        }
        return result
    }

    @MainActor
    func resolveNSScreen() -> NSScreen? {
        switch self {
        case .currentScreen:
            return Self.resolveCurrentScreen()
        case .external(let targetID, _, _, _):
            return NSScreen.screens.first { Self.screenDisplayID(for: $0) == targetID }
        }
    }
}

/// スライドショーの1枚を表すアイテム
struct SlideshowSlide: Identifiable, Equatable, Sendable {
    let id: String
    let leftURL: URL
    let rightURL: URL?
    let displayName: String
    let batchItemID: String?

    init(item: StereoBatchItem) {
        self.id = item.id
        self.leftURL = item.leftURL
        self.rightURL = item.rightURL
        self.displayName = item.displayLabel
        self.batchItemID = item.id
    }

    init(id: String, leftURL: URL, rightURL: URL?, displayName: String, batchItemID: String? = nil) {
        self.id = id
        self.leftURL = leftURL
        self.rightURL = rightURL
        self.displayName = displayName
        self.batchItemID = batchItemID
    }
}

/// 再生キュー構築・インデックス計算用の純粋ロジック（ユニットテスト対象）
enum SlideshowQueueBuilder {
    /// 動画アイテムを除外し、開始アイテムの位置を特定する
    static func buildSlides(
        from items: [StereoBatchItem],
        activeItemID: String?,
        shuffle: Bool,
        randomSeed: UInt64? = nil
    ) -> (slides: [SlideshowSlide], startIndex: Int) {
        let imageSlides = items
            .filter { !$0.isVideo }
            .map { SlideshowSlide(item: $0) }

        guard !imageSlides.isEmpty else {
            return ([], 0)
        }

        let initialIndex = activeItemID.flatMap { aid in
            imageSlides.firstIndex(where: { $0.batchItemID == aid || $0.id == aid })
        } ?? 0

        guard shuffle, imageSlides.count > 1 else {
            return (imageSlides, initialIndex)
        }

        var remaining = imageSlides
        let firstSlide = remaining.remove(at: initialIndex)
        if let seed = randomSeed {
            var rng = SplitMix64(seed: seed)
            remaining.shuffle(using: &rng)
        } else {
            remaining.shuffle()
        }
        return ([firstSlide] + remaining, 0)
    }

    /// 次または前のスライドインデックスを計算する（ループOFFで端に達したら nil）
    static func nextIndex(
        current: Int,
        delta: Int,
        count: Int,
        isLooping: Bool
    ) -> Int? {
        guard count > 0 else { return nil }
        let raw = current + delta
        if isLooping {
            return ((raw % count) + count) % count
        }
        if raw < 0 || raw >= count {
            return nil
        }
        return raw
    }

    /// 先読み対象インデックスを最大 maxAhead 枚返す
    static func prefetchIndices(
        current: Int,
        count: Int,
        isLooping: Bool,
        maxAhead: Int = 2
    ) -> [Int] {
        guard count > 1, maxAhead > 0 else { return [] }
        var indices: [Int] = []
        var cursor = current
        for _ in 0..<maxAhead {
            guard let nxt = nextIndex(current: cursor, delta: 1, count: count, isLooping: isLooping),
                  nxt != current,
                  !indices.contains(nxt) else {
                break
            }
            indices.append(nxt)
            cursor = nxt
        }
        return indices
    }
}

/// 決定論的テスト用の軽量 PRNG
private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

// MARK: - スライドショー向け物理ピクセル合成ヘルパー

enum SlideshowImageComposer {
    /// 偏光 3D（Row Interlaced）をターゲット物理ピクセル解像度で 1:1 補間なし合成する
    nonisolated static func composePhysicalPolarized(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width: Int,
        height: Int,
        targetPixelWidth: Int,
        targetPixelHeight: Int,
        backingScaleFactor: CGFloat,
        isSwapped: Bool
    ) -> NSImage? {
        guard width > 0, height > 0,
              targetPixelWidth > 0, targetPixelHeight > 0,
              leftRGB.count >= width * height * 3,
              rightRGB.count >= width * height * 3 else {
            return nil
        }

        let effL = isSwapped ? rightRGB : leftRGB
        let effR = isSwapped ? leftRGB : rightRGB

        // アスペクト比を維持してターゲット物理ピクセル枠に収まるサイズを算出
        let scaleX = Double(targetPixelWidth) / Double(width)
        let scaleY = Double(targetPixelHeight) / Double(height)
        let fitScale = min(scaleX, scaleY)
        let outW = max(2, Int(round(Double(width) * fitScale)))
        let outH = max(2, Int(round(Double(height) * fitScale)) & ~1) // 偶数行揃え

        guard let resizedL = resizeRGB(effL, srcW: width, srcH: height, dstW: outW, dstH: outH),
              let resizedR = resizeRGB(effR, srcW: width, srcH: height, dstW: outW, dstH: outH) else {
            return nil
        }

        let rowBytes = outW * 4
        var outRGBA = [UInt8](repeating: 255, count: outW * outH * 4)
        for y in 0..<outH {
            let srcRow = ((y & 1) == 0 ? resizedL : resizedR)
            let srcOffset = y * outW * 3
            let dstOffset = y * rowBytes
            for x in 0..<outW {
                let s = srcOffset + x * 3
                let d = dstOffset + x * 4
                outRGBA[d] = srcRow[s]
                outRGBA[d + 1] = srcRow[s + 1]
                outRGBA[d + 2] = srcRow[s + 2]
                outRGBA[d + 3] = 255
            }
        }

        let pointSize = NSSize(
            width: CGFloat(outW) / max(1.0, backingScaleFactor),
            height: CGFloat(outH) / max(1.0, backingScaleFactor)
        )
        return makeNSImageFromRGBA(outRGBA, pixelWidth: outW, pixelHeight: outH, pointSize: pointSize)
    }

    /// Full-SBS（左右半分へ独立アスペクト比維持フィット）または Half-SBS（50% 水平圧縮フィット）をターゲット画面解像度で合成する
    nonisolated static func composeScreenSBS(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        width: Int,
        height: Int,
        targetPixelWidth: Int,
        targetPixelHeight: Int,
        backingScaleFactor: CGFloat,
        layout: SlideshowSBSLayout,
        isSwapped: Bool
    ) -> NSImage? {
        guard layout != .standard,
              width > 0, height > 0,
              targetPixelWidth >= 4, targetPixelHeight >= 2,
              leftRGB.count >= width * height * 3,
              rightRGB.count >= width * height * 3 else {
            return nil
        }

        let effL = isSwapped ? rightRGB : leftRGB
        let effR = isSwapped ? leftRGB : rightRGB

        let canvasW = targetPixelWidth & ~1
        let canvasH = targetPixelHeight
        let halfW = canvasW / 2

        guard let cgL = makeCGImage(fromRGB: effL, width: width, height: height),
              let cgR = makeCGImage(fromRGB: effR, width: width, height: height) else {
            return nil
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: canvasW,
            height: canvasH,
            bitsPerComponent: 8,
            bytesPerRow: canvasW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))
        ctx.interpolationQuality = .high

        let drawRectL: CGRect
        let drawRectR: CGRect

        switch layout {
        case .fullSBS:
            // 左右それぞれの半画面（halfW x canvasH）にアスペクト比維持でフィット
            let fit = min(CGFloat(halfW) / CGFloat(width), CGFloat(canvasH) / CGFloat(height))
            let dw = CGFloat(width) * fit
            let dh = CGFloat(height) * fit
            let dy = (CGFloat(canvasH) - dh) * 0.5
            let dxL = (CGFloat(halfW) - dw) * 0.5
            let dxR = CGFloat(halfW) + (CGFloat(halfW) - dw) * 0.5
            drawRectL = CGRect(x: dxL, y: dy, width: dw, height: dh)
            drawRectR = CGRect(x: dxR, y: dy, width: dw, height: dh)

        case .halfSBS:
            // 3D TV で横に 2 倍伸長されたときに元アスペクト比になるよう、全画面枠（canvasW x canvasH）基準のフィット幅を 50% に水平圧縮
            let fit = min(CGFloat(canvasW) / CGFloat(width), CGFloat(canvasH) / CGFloat(height))
            let expandedW = CGFloat(width) * fit
            let compressedW = expandedW * 0.5
            let dh = CGFloat(height) * fit
            let dy = (CGFloat(canvasH) - dh) * 0.5
            let dxL = (CGFloat(halfW) - compressedW) * 0.5
            let dxR = CGFloat(halfW) + (CGFloat(halfW) - compressedW) * 0.5
            drawRectL = CGRect(x: dxL, y: dy, width: compressedW, height: dh)
            drawRectR = CGRect(x: dxR, y: dy, width: compressedW, height: dh)

        case .standard:
            return nil
        }

        ctx.draw(cgL, in: drawRectL)
        ctx.draw(cgR, in: drawRectR)

        guard let outCG = ctx.makeImage() else { return nil }
        let pointSize = NSSize(
            width: CGFloat(canvasW) / max(1.0, backingScaleFactor),
            height: CGFloat(canvasH) / max(1.0, backingScaleFactor)
        )
        return NSImage(cgImage: outCG, size: pointSize)
    }

    nonisolated private static func resizeRGB(_ rgb: [UInt8], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> [UInt8]? {
        if srcW == dstW && srcH == dstH {
            return rgb
        }
        guard let cg = makeCGImage(fromRGB: rgb, width: srcW, height: srcH) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var rgba = [UInt8](repeating: 255, count: dstW * dstH * 4)
        let ok = rgba.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: dstW,
                    height: dstH,
                    bitsPerComponent: 8,
                    bytesPerRow: dstW * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
            return true
        }
        guard ok else { return nil }
        var out = [UInt8](repeating: 0, count: dstW * dstH * 3)
        let count = dstW * dstH
        for i in 0..<count {
            out[i * 3] = rgba[i * 4]
            out[i * 3 + 1] = rgba[i * 4 + 1]
            out[i * 3 + 2] = rgba[i * 4 + 2]
        }
        return out
    }

    nonisolated private static func makeCGImage(fromRGB rgb: [UInt8], width: Int, height: Int) -> CGImage? {
        let count = width * height
        guard rgb.count >= count * 3 else { return nil }
        var rgba = [UInt8](repeating: 255, count: count * 4)
        for i in 0..<count {
            rgba[i * 4] = rgb[i * 3]
            rgba[i * 4 + 1] = rgb[i * 3 + 1]
            rgba[i * 4 + 2] = rgb[i * 3 + 2]
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    nonisolated private static func makeNSImageFromRGBA(
        _ rgba: [UInt8],
        pixelWidth: Int,
        pixelHeight: Int,
        pointSize: NSSize
    ) -> NSImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData),
              let cg = CGImage(
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: pixelWidth * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            return nil
        }
        return NSImage(cgImage: cg, size: pointSize)
    }
}
