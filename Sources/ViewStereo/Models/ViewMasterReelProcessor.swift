import Foundation
import CoreGraphics
import Accelerate
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import Vision

/// ユーザーによる View-Master リール単位の手動オーバーライド設定（ViewStereo_Settings.json に永続化）
public struct ViewMasterReelOverride: Codable, Equatable, Sendable {
    /// true の場合、この画像を View-Master リールとして自動展開せず通常画像として扱う（誤検出救済）
    public var disabled: Bool = false
    /// 裏面スキャン補正（各コマの左右鏡像反転＋L/R スワップ）
    public var isBackScanned: Bool = false
    /// Scene 1 の開始位置シフト（0...6）
    public var startSceneShift: Int = 0
    /// 中心 X の微調整（元画像ピクセル単位）
    public var centerOffsetX: Double = 0
    /// 中心 Y の微調整（元画像ピクセル単位）
    public var centerOffsetY: Double = 0
    /// 半径スケール係数（1.0 が自動検出値）
    public var radiusScale: Double = 1.0
    /// 位相角の微調整（度）
    public var phaseOffsetDeg: Double = 0
    /// 窓インセット補正（0.0 が標準、正で内側へ縮小、負で外側へ拡大）
    public var windowInsetDelta: Double = 0

    public init(
        disabled: Bool = false,
        isBackScanned: Bool = false,
        startSceneShift: Int = 0,
        centerOffsetX: Double = 0,
        centerOffsetY: Double = 0,
        radiusScale: Double = 1.0,
        phaseOffsetDeg: Double = 0,
        windowInsetDelta: Double = 0
    ) {
        self.disabled = disabled
        self.isBackScanned = isBackScanned
        self.startSceneShift = startSceneShift
        self.centerOffsetX = centerOffsetX
        self.centerOffsetY = centerOffsetY
        self.radiusScale = radiusScale
        self.phaseOffsetDeg = phaseOffsetDeg
        self.windowInsetDelta = windowInsetDelta
    }

    public var isIdentity: Bool {
        !disabled && !isBackScanned && (startSceneShift % 7 == 0)
            && abs(centerOffsetX) < 0.01 && abs(centerOffsetY) < 0.01
            && abs(radiusScale - 1.0) < 0.001 && abs(phaseOffsetDeg) < 0.01
            && abs(windowInsetDelta) < 0.001
    }

    public var cacheFingerprint: String {
        String(
            format: "d%d_b%d_s%d_cx%.1f_cy%.1f_rs%.4f_ph%.2f_in%.3f",
            disabled ? 1 : 0,
            isBackScanned ? 1 : 0,
            ((startSceneShift % 7) + 7) % 7,
            centerOffsetX,
            centerOffsetY,
            radiusScale,
            phaseOffsetDeg,
            windowInsetDelta
        )
    }
}

/// 抽出された 1 シーンの View-Master 出自メタデータ
public struct ViewMasterReelOrigin: Codable, Equatable, Hashable, Sendable {
    public let sourceURL: URL
    public let reelIndex: Int
    public let reelCount: Int
    public let pairIndex: Int
    public let sceneNumber: Int
    public let reelTitle: String?
    public let sceneCaption: String?
    public let reelCenterMetadataText: String?
    public let isBackScanned: Bool

    public init(
        sourceURL: URL,
        reelIndex: Int,
        reelCount: Int,
        pairIndex: Int,
        sceneNumber: Int,
        reelTitle: String? = nil,
        sceneCaption: String? = nil,
        reelCenterMetadataText: String? = nil,
        isBackScanned: Bool = false
    ) {
        self.sourceURL = sourceURL
        self.reelIndex = reelIndex
        self.reelCount = reelCount
        self.pairIndex = pairIndex
        self.sceneNumber = sceneNumber
        self.reelTitle = reelTitle
        self.sceneCaption = sceneCaption
        self.reelCenterMetadataText = reelCenterMetadataText
        self.isBackScanned = isBackScanned
    }

    /// フォルダ基準の論理相対キー（例: "Daktari_1.tif#vm=r1p03"）
    public func logicalRelativeKey(in folder: URL) -> String? {
        let stdFolderPath = folder.standardizedFileURL.path
        let stdFilePath = sourceURL.standardizedFileURL.path
        let prefix = stdFolderPath.hasSuffix("/") ? stdFolderPath : stdFolderPath + "/"
        guard stdFilePath.hasPrefix(prefix) else { return nil }
        let rel = String(stdFilePath.dropFirst(prefix.count))
        guard !rel.isEmpty else { return nil }
        return String(format: "%@#vm=r%dp%02d", rel, reelIndex + 1, pairIndex + 1)
    }
}

/// 1 リール分の展開済み結果
public struct ViewMasterExpandedReel: Sendable {
    public let sourceURL: URL
    public let reelIndex: Int
    public let reelCount: Int
    public let detection: ViewMasterReelDetection
    public let reelTitle: String?
    public let pairs: [(url: URL, origin: ViewMasterReelOrigin)]
}

/// View-Master リールの自動検出結果
public struct ViewMasterReelDetection: Sendable, Equatable {
    /// 元画像ピクセル座標（左上原点）での中心
    public let center: CGPoint
    /// 元画像ピクセル単位でのリール外周半径
    public let radius: CGFloat
    /// 14コマの基準位相角（ラジアン）：i=0 が右目側、i=1 が左目側（Scene 1 基準）
    public let phaseAngle: CGFloat
    /// 検出の確信度 (0.0 ... 1.0)
    public let confidence: Double
    /// 実測フィットした 14 窓の中心半径（元画像ピクセル単位）
    public let windowCenterRadius: CGFloat
    /// 実測フィットした 14 窓の半径方向幅（切り出し幅、元画像ピクセル単位）
    public let windowWidth: CGFloat
    /// 実測フィットした 14 窓の接線方向高さ（切り出し高さ、元画像ピクセル単位）
    public let windowHeight: CGFloat
    /// 外周 V 字ノッチの中点角度（ラジアン、Scene 1 送り穴位置）。未検出時は nil
    public let notchAngle: CGFloat?
    /// 裏面スキャン（鏡像反転＋L/R 入れ替えが必要）フラグ
    public let isBackScanned: Bool

    public init(
        center: CGPoint,
        radius: CGFloat,
        phaseAngle: CGFloat,
        confidence: Double,
        windowCenterRadius: CGFloat? = nil,
        windowWidth: CGFloat? = nil,
        windowHeight: CGFloat? = nil,
        notchAngle: CGFloat? = nil,
        isBackScanned: Bool = false
    ) {
        self.center = center
        self.radius = radius
        self.phaseAngle = phaseAngle
        self.confidence = confidence
        self.windowCenterRadius = windowCenterRadius ?? (radius * 0.722)
        self.windowWidth = windowWidth ?? (radius * 0.240)
        self.windowHeight = windowHeight ?? (radius * 0.220)
        self.notchAngle = notchAngle
        self.isBackScanned = isBackScanned
    }
}

/// 抽出された 1 組のステレオペア
public struct ViewMasterStereoPair: Sendable {
    /// ペア番号 (0...6、Scene 1...7 に対応)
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

    /// キャッシュ互換性管理用のアルゴリズムバージョン（v3: OCR 5行/140文字緩和・中央出版情報保持・特許ガード・ノッチ未検出フォールバック）
    public static let algorithmVersion: Int = 3

    /// 非リール判定・検出結果・抽出URL逆引きのインメモリ高速キャッシュ
    private static let cacheLock = NSLock()
    private static var nonReelCache: Set<String> = []
    private static var detectionMemo: [String: [ViewMasterReelDetection]] = [:]
    private static var originByExtractedPath: [String: ViewMasterReelOrigin] = [:]

    /// 抽出キャッシュ URL から元の View-Master リール出自情報を逆引きする
    public static func origin(forExtractedURL url: URL) -> ViewMasterReelOrigin? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return originByExtractedPath[url.standardizedFileURL.path]
    }

    /// 抽出キャッシュ URL と出自情報を登録する
    private static func registerOrigin(_ origin: ViewMasterReelOrigin, for extractedURL: URL) {
        cacheLock.lock()
        originByExtractedPath[extractedURL.standardizedFileURL.path] = origin
        cacheLock.unlock()
    }

    /// インメモリキャッシュをクリア（手動設定変更や強制リフレッシュ時）
    public static func invalidateMemoryCache(for fileURL: URL? = nil) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let url = fileURL {
            let prefix = url.standardizedFileURL.path + "|"
            nonReelCache = nonReelCache.filter { !$0.hasPrefix(prefix) }
            detectionMemo = detectionMemo.filter { !$0.key.hasPrefix(prefix) }
        } else {
            nonReelCache.removeAll()
            detectionMemo.removeAll()
        }
    }

    /// URL が View-Master 抽出キャッシュ画像かどうかを判定（StereoCardSeg 二重クロップ抑止用）
    public static func isViewMasterExtractedURL(_ url: URL) -> Bool {
        let p = url.standardizedFileURL.path
        return p.contains("/ViewMasterCache/") || p.contains("/ViewMaster_Extracted/")
    }

    /// ファイルのメタデータから高速にキャッシュキーを生成
    private static func fileIdentityKey(for fileURL: URL, allowMultiReel: Bool) -> String {
        let std = fileURL.standardizedFileURL
        let vals = try? std.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = vals?.fileSize ?? 0
        let mtime = Int64((vals?.contentModificationDate?.timeIntervalSince1970 ?? 0).rounded())
        return "\(std.path)|\(size)|\(mtime)|v\(algorithmVersion)|m\(allowMultiReel ? 1 : 0)"
    }

    private static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 事前スクリーニング＋縮小サムネイルデコードによる高速検出（通常フォルダ走査を 34.5秒 → <1秒 へ短縮）
    /// - リールでない画像ではフル解像度デコードを一切行わない
    public static func detectReelsFast(
        fileURL: URL,
        allowMultiReel: Bool = false
    ) -> [ViewMasterReelDetection] {
        let idKey = fileIdentityKey(for: fileURL, allowMultiReel: allowMultiReel)

        cacheLock.lock()
        if nonReelCache.contains(idKey) {
            cacheLock.unlock()
            return []
        }
        if let cached = detectionMemo[idKey] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else {
            return []
        }

        // 1. デコードなしでヘッダからピクセルサイズと EXIF Orientation を取得（~0.1ms）
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let rawW = props[kCGImagePropertyPixelWidth] as? Int,
           let rawH = props[kCGImagePropertyPixelHeight] as? Int,
           rawW > 0, rawH > 0 {
            if rawW < 128 || rawH < 128 {
                markNonReel(idKey)
                return []
            }
            let aspect = Double(max(rawW, rawH)) / Double(min(rawW, rawH))
            // 単一リール自動検出では極端な横長/縦長（通常ステレオカード 1.8〜2.0、Stereo Realist 2.47 等）をデコード前に即スキップ
            if !allowMultiReel && aspect > 1.72 {
                markNonReel(idKey)
                return []
            }

            // 2. EXIF 向き適用済みの縮小サムネイルだけを直接デコード（フル解像度デコード不要！）
            let orient = (props[kCGImagePropertyOrientation] as? UInt32) ?? 1
            let origW = (orient >= 5 && orient <= 8) ? rawH : rawW
            let origH = (orient >= 5 && orient <= 8) ? rawW : rawH
            let targetMax: Int = allowMultiReel ? 1024 : 640

            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: targetMax
            ]
            if let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) {
                let rawDets = detectReels(in: thumb, allowMultiReel: allowMultiReel).filter { $0.confidence >= 0.45 }
                if rawDets.isEmpty {
                    markNonReel(idKey)
                    return []
                }
                let scaleX = CGFloat(origW) / CGFloat(max(1, thumb.width))
                let scaleY = CGFloat(origH) / CGFloat(max(1, thumb.height))
                let scaleR = 0.5 * (scaleX + scaleY)
                let scaled = rawDets.map { d in
                    ViewMasterReelDetection(
                        center: CGPoint(x: d.center.x * scaleX, y: d.center.y * scaleY),
                        radius: d.radius * scaleR,
                        phaseAngle: d.phaseAngle,
                        confidence: d.confidence,
                        windowCenterRadius: d.windowCenterRadius * scaleR,
                        windowWidth: d.windowWidth * scaleR,
                        windowHeight: d.windowHeight * scaleR,
                        notchAngle: d.notchAngle,
                        isBackScanned: d.isBackScanned
                    )
                }
                cacheLock.lock()
                detectionMemo[idKey] = scaled
                cacheLock.unlock()
                return scaled
            }
        }

        // フォールバック（ヘッダサイズ取得不可の特殊形式のみ）
        guard let cgImage = loadOrientedCGImage(from: fileURL) else {
            markNonReel(idKey)
            return []
        }
        let dets = detectReels(in: cgImage, allowMultiReel: allowMultiReel).filter { $0.confidence >= 0.45 }
        if dets.isEmpty {
            markNonReel(idKey)
        } else {
            cacheLock.lock()
            detectionMemo[idKey] = dets
            cacheLock.unlock()
        }
        return dets
    }

    private static func markNonReel(_ idKey: String) {
        cacheLock.lock()
        nonReelCache.insert(idKey)
        cacheLock.unlock()
    }

    /// オーバーライド設定を検出結果へ適用した新しい検出結果を返す
    public static func applying(
        override ov: ViewMasterReelOverride?,
        to det: ViewMasterReelDetection
    ) -> ViewMasterReelDetection {
        guard let ov, !ov.isIdentity else { return det }
        let step14 = 2.0 * CGFloat.pi / 14.0
        let shiftSteps = ((ov.startSceneShift % 7) + 7) % 7
        // Scene 1 -> 2 は反時計回り (-2 * step14) なので、+1 シフトは -2 * step14
        let phaseShift = -CGFloat(2 * shiftSteps) * step14 + CGFloat(ov.phaseOffsetDeg) * .pi / 180.0
        let rScale = CGFloat(max(0.75, min(1.25, ov.radiusScale)))
        let insetMul = CGFloat(max(0.75, min(1.18, 1.0 - ov.windowInsetDelta)))
        return ViewMasterReelDetection(
            center: CGPoint(x: det.center.x + CGFloat(ov.centerOffsetX), y: det.center.y + CGFloat(ov.centerOffsetY)),
            radius: det.radius * rScale,
            phaseAngle: normalizeAngle(det.phaseAngle + phaseShift),
            confidence: det.confidence,
            windowCenterRadius: det.windowCenterRadius * rScale,
            windowWidth: det.windowWidth * rScale * insetMul,
            windowHeight: det.windowHeight * rScale * insetMul,
            notchAngle: det.notchAngle,
            isBackScanned: ov.isBackScanned
        )
    }

    /// ファイルを検査し、View-Master リールであれば元フォルダを汚さず指定キャッシュディレクトリ配下へ展開して返す
    public static func expandReels(
        fileURL: URL,
        cacheRoot: URL,
        allowMultiReel: Bool = false,
        override: ViewMasterReelOverride? = nil
    ) -> [ViewMasterExpandedReel]? {
        if override?.disabled == true {
            return nil
        }

        let baseDets = detectReelsFast(fileURL: fileURL, allowMultiReel: allowMultiReel)
        guard !baseDets.isEmpty else { return nil }

        let baseName = fileURL.deletingPathExtension().lastPathComponent
        let idKey = fileIdentityKey(for: fileURL, allowMultiReel: allowMultiReel)
        let ovKey = override?.cacheFingerprint ?? "default"
        let cacheHash = sha256Hex("\(idKey)|\(ovKey)")
        let extractDir = cacheRoot.appendingPathComponent(cacheHash, isDirectory: true)

        let fm = FileManager.default
        let reelCount = baseDets.count

        // キャッシュ済み OCR メタデータがあれば読み込み
        let ocrMetaURL = extractDir.appendingPathComponent("ocr_meta.json", isDirectory: false)
        var ocrMetaByReel: [Int: ReelOCRMetadata] = loadOCRMetadata(from: ocrMetaURL)

        // 既存キャッシュが揃っていればフル画像デコードなしで即返却
        var allCached = true
        var cachedResults: [ViewMasterExpandedReel] = []
        for (reelIdx, rawDet) in baseDets.enumerated() {
            let det = applying(override: override, to: rawDet)
            let ocr = ocrMetaByReel[reelIdx]
            var pairs: [(url: URL, origin: ViewMasterReelOrigin)] = []
            for pairIdx in 0..<7 {
                let fileName = reelCount == 1
                    ? String(format: "%@_pair_%02d.jpg", baseName, pairIdx + 1)
                    : String(format: "%@_reel%02d_pair_%02d.jpg", baseName, reelIdx + 1, pairIdx + 1)
                let outURL = extractDir.appendingPathComponent(fileName)
                if !fm.fileExists(atPath: outURL.path) {
                    allCached = false
                    break
                }
                let origin = ViewMasterReelOrigin(
                    sourceURL: fileURL,
                    reelIndex: reelIdx,
                    reelCount: reelCount,
                    pairIndex: pairIdx,
                    sceneNumber: pairIdx + 1,
                    reelTitle: ocr?.reelTitle,
                    sceneCaption: ocr?.sceneCaptions[pairIdx + 1],
                    reelCenterMetadataText: ocr?.reelCenterMetadataText,
                    isBackScanned: det.isBackScanned
                )
                registerOrigin(origin, for: outURL)
                pairs.append((outURL, origin))
            }
            if !allCached { break }
            cachedResults.append(
                ViewMasterExpandedReel(
                    sourceURL: fileURL,
                    reelIndex: reelIdx,
                    reelCount: reelCount,
                    detection: det,
                    reelTitle: ocr?.reelTitle,
                    pairs: pairs
                )
            )
        }
        if allCached && !cachedResults.isEmpty {
            return cachedResults
        }

        // 未キャッシュ時のみフル解像度画像を読み込んで 7 ペアを書き出す
        guard let cgImage = loadOrientedCGImage(from: fileURL) else {
            return nil
        }

        try? fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        let jpegOptions: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.94
        ]

        var expandedReels: [ViewMasterExpandedReel] = []
        for (reelIdx, rawDet) in baseDets.enumerated() {
            let det = applying(override: override, to: rawDet)
            let ocr = ocrMetaByReel[reelIdx] ?? recognizeReelText(in: cgImage, detection: det)
            if let ocr {
                ocrMetaByReel[reelIdx] = ocr
            }
            let extracted = extractPairs(from: cgImage, detection: det)
            var pairs: [(url: URL, origin: ViewMasterReelOrigin)] = []
            for pair in extracted {
                let fileName = reelCount == 1
                    ? String(format: "%@_pair_%02d.jpg", baseName, pair.index + 1)
                    : String(format: "%@_reel%02d_pair_%02d.jpg", baseName, reelIdx + 1, pair.index + 1)
                let outURL = extractDir.appendingPathComponent(fileName)
                if let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, pair.sideBySideImage, jpegOptions as CFDictionary)
                    if CGImageDestinationFinalize(dest) {
                        let origin = ViewMasterReelOrigin(
                            sourceURL: fileURL,
                            reelIndex: reelIdx,
                            reelCount: reelCount,
                            pairIndex: pair.index,
                            sceneNumber: pair.index + 1,
                            reelTitle: ocr?.reelTitle,
                            sceneCaption: ocr?.sceneCaptions[pair.index + 1],
                            reelCenterMetadataText: ocr?.reelCenterMetadataText,
                            isBackScanned: det.isBackScanned
                        )
                        registerOrigin(origin, for: outURL)
                        pairs.append((outURL, origin))
                    }
                }
            }
            if !pairs.isEmpty {
                expandedReels.append(
                    ViewMasterExpandedReel(
                        sourceURL: fileURL,
                        reelIndex: reelIdx,
                        reelCount: reelCount,
                        detection: det,
                        reelTitle: ocr?.reelTitle,
                        pairs: pairs
                    )
                )
            }
        }
        if !ocrMetaByReel.isEmpty {
            saveOCRMetadata(ocrMetaByReel, to: ocrMetaURL)
        }

        return expandedReels.isEmpty ? nil : expandedReels
    }

    /// 互換ラッパー：元フォルダを汚さず `ViewStereoLibraryManager.shared.viewMasterCacheRootURL()` 配下へ展開する
    public static func expandReelIfNeeded(
        fileURL: URL,
        allowMultiReel: Bool = false,
        override: ViewMasterReelOverride? = nil
    ) -> [URL]? {
        let cacheRoot = ViewStereoLibraryManager.shared.viewMasterCacheRootURL()
        guard let reels = expandReels(
            fileURL: fileURL,
            cacheRoot: cacheRoot,
            allowMultiReel: allowMultiReel,
            override: override
        ) else {
            return nil
        }
        let urls = reels.flatMap { $0.pairs.map(\.url) }
        return urls.isEmpty ? nil : urls
    }

    /// EXIF Orientation を適用したフル解像度 CGImage を読み込む
    public static func loadOrientedCGImage(from fileURL: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let pw = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let ph = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let orient = (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1

        if orient == 1 {
            return CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
        let maxDim = max(pw, ph)
        if maxDim > 0 {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxDim
            ]
            if let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                return img
            }
        }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// 画像が View-Master リールを含むか判定し、検出されたリール一覧を返す
    public static func detectReels(
        in image: CGImage,
        allowMultiReel: Bool = false
    ) -> [ViewMasterReelDetection] {
        let origW = image.width
        let origH = image.height
        guard origW >= 128, origH >= 128 else { return [] }

        // 解析用に長辺 640px（複数リール時は 1024px）に縮小した RGB + Gray + Sat バッファを作成
        let maxDim: CGFloat = allowMultiReel ? 1024 : 640
        let scale = min(maxDim / CGFloat(origW), maxDim / CGFloat(origH), 1.0)
        let w = max(64, Int((CGFloat(origW) * scale).rounded()))
        let h = max(64, Int((CGFloat(origH) * scale).rounded()))

        guard let buf = makeAnalysisBuffers(from: image, width: w, height: h) else {
            return []
        }

        // 0. 外周四隅から背景代表色（白透過光／黒バック）を推定
        let bgRGB = estimateBackgroundRGB(buf: buf)

        // 1. マルチスケール勾配放射投票（Hough Circle + 局所極大）で外周円候補を列挙
        let circleCandidates = detectCircleCandidates(
            buf: buf,
            allowMultiReel: allowMultiReel
        )

        var results: [ViewMasterReelDetection] = []
        let invScale = 1.0 / scale

        for cand in circleCandidates {
            // 2. 外周エッジ点群に対する連続円フィッティングで (cx, cy, r) をサブピクセル精度に収束
            let refinedCircle = refineOuterCircle(
                buf: buf,
                bgRGB: bgRGB,
                cx: cand.cx,
                cy: cand.cy,
                r: cand.r
            )

            // 3. 中央丸穴が存在する場合のみ安全に中心補正（中央写真合成等のカスタムリールではスキップ）
            let centerAfterHole = refineCenterWithHoleSafely(
                buf: buf,
                cx: refinedCircle.cx,
                cy: refinedCircle.cy,
                r: refinedCircle.r
            )

            // 4. 台紙代表色（r ∈ [0.34R, 0.50R]）を推定し、色差 ΔE + 輝度 + 彩度の 14 周期＋高調波 SNR を検証
            let mountRGB = estimateMountRGB(buf: buf, cx: centerAfterHole.x, cy: centerAfterHole.y, r: refinedCircle.r)
            guard let eval = evaluateReelCandidate(
                buf: buf,
                mountRGB: mountRGB,
                bgRGB: bgRGB,
                cx: centerAfterHole.x,
                cy: centerAfterHole.y,
                r: refinedCircle.r
            ) else {
                continue
            }

            // 5. 外周の 7 つの送り穴（背景色との一致度で判定：白背景・黒背景両対応）で位相を正立側へ揃える
            var alignedPhase = alignPhaseToSprocketHoles(
                buf: buf,
                mountRGB: mountRGB,
                bgRGB: bgRGB,
                cx: centerAfterHole.x,
                cy: centerAfterHole.y,
                r: refinedCircle.r,
                phase: eval.phase
            )

            // 6. 14 窓の個別エッジ精密フィッティング（中心偏心・窓半径・幅・高さ・位相の微調整）
            let fitted = fitWindowGeometry(
                buf: buf,
                mountRGB: mountRGB,
                cx: centerAfterHole.x,
                cy: centerAfterHole.y,
                r: refinedCircle.r,
                phase: alignedPhase
            )
            alignedPhase = fitted.phase

            // 7. 外周 V 字ノッチ（Scene 1 送り穴を ±6.7° で挟む切り欠き）を検出し、Scene 1 基準角に揃える
            let notchAngle = detectAlignmentNotch(
                buf: buf,
                bgRGB: bgRGB,
                cx: fitted.center.x,
                cy: fitted.center.y,
                r: refinedCircle.r,
                phase: alignedPhase
            )
            if let notch = notchAngle {
                alignedPhase = alignPhaseToScene1(phase: alignedPhase, notchAngle: notch)
            }

            // 重複チェック
            let realCenter = CGPoint(x: fitted.center.x * invScale, y: fitted.center.y * invScale)
            let realRadius = refinedCircle.r * invScale
            let overlaps = results.contains { existing in
                hypot(existing.center.x - realCenter.x, existing.center.y - realCenter.y) < max(existing.radius, realRadius) * 1.15
            }
            if !overlaps {
                results.append(
                    ViewMasterReelDetection(
                        center: realCenter,
                        radius: realRadius,
                        phaseAngle: alignedPhase,
                        confidence: eval.confidence,
                        windowCenterRadius: fitted.windowCenterRadius * invScale,
                        windowWidth: fitted.windowWidth * invScale,
                        windowHeight: fitted.windowHeight * invScale,
                        notchAngle: notchAngle,
                        isBackScanned: false
                    )
                )
            }
        }

        // 複数リール検出時：同一物理直径拘束（最有力リールの ±20% 以内）＋読み順（左上→右下）ソート
        if results.count > 1, let dominant = results.max(by: { $0.confidence < $1.confidence }) {
            let domR = dominant.radius
            results = results.filter { abs($0.radius - domR) <= domR * 0.20 }
            results.sort { a, b in
                if abs(a.center.y - b.center.y) < domR * 0.85 {
                    return a.center.x < b.center.x
                }
                return a.center.y < b.center.y
            }
        }

        return results
    }

    /// 検出されたリールから 14 コマを切り出し、7 組のステレオペア（Scene 1...7 の物語順・全ペア L-R 正視）を生成する
    public static func extractPairs(from image: CGImage, detection: ViewMasterReelDetection) -> [ViewMasterStereoPair] {
        let rWin = detection.windowCenterRadius
        let cropW = max(32, Int(detection.windowWidth.rounded()))
        let cropH = max(32, Int(detection.windowHeight.rounded()))
        let step14 = 2.0 * CGFloat.pi / 14.0

        // 14 コマを切り出す（alignPhaseToSprocketHoles 後、奇数インデックスが左目用、偶数インデックスが右目用）
        // View-Master の幾何構造：
        // - 奇数インデックス i (1,3,5,7,9,11,13): 左目用、正立回転角 = theta_i + pi
        // - 偶数インデックス j (0,2,4,6,8,10,12): 右目用、正立回転角 = theta_j
        //   対向ペア (leftIdx, rightIdx = (leftIdx + 7) % 14) は theta_right = theta_left + pi なので、
        //   left と right の回転角は完全に一致する。
        // - 再生順（Scene 1 -> 2 -> ... -> 7）は反時計回り（-2 コマ刻み）に進行する。
        var pairs: [ViewMasterStereoPair] = []
        pairs.reserveCapacity(7)

        for k in 0..<7 {
            // Scene 1 (k=0) から反時計回りに 2 コマ刻みで進行
            let leftIdx = ((1 - 2 * k) % 14 + 14) % 14   // 必ず奇数: 1, 13, 11, 9, 7, 5, 3
            let rightIdx = (leftIdx + 7) % 14            // 必ず偶数: 8, 6, 4, 2, 0, 12, 10

            let thetaL = detection.phaseAngle + CGFloat(leftIdx) * step14
            let thetaR = detection.phaseAngle + CGFloat(rightIdx) * step14

            let centerL = CGPoint(
                x: detection.center.x + rWin * cos(thetaL),
                y: detection.center.y + rWin * sin(thetaL)
            )
            let centerR = CGPoint(
                x: detection.center.x + rWin * cos(thetaR),
                y: detection.center.y + rWin * sin(thetaR)
            )

            // 奇数インデックス（左目）は thetaL + pi、偶数インデックス（右目）は thetaR (= thetaL + pi) で正立
            let rotL = thetaL + .pi
            let rotR = thetaR

            guard let croppedL = cropRotatedRect(
                from: image,
                center: centerL,
                size: CGSize(width: cropW, height: cropH),
                angle: rotL,
                mirrorHorizontal: detection.isBackScanned
            ),
            let croppedR = cropRotatedRect(
                from: image,
                center: centerR,
                size: CGSize(width: cropW, height: cropH),
                angle: rotR,
                mirrorHorizontal: detection.isBackScanned
            ) else {
                continue
            }

            // 裏面スキャンの場合は水平ミラー反転に加えて L/R を入れ替える
            let finalL = detection.isBackScanned ? croppedR : croppedL
            let finalR = detection.isBackScanned ? croppedL : croppedR

            if let sbs = makeSideBySide(left: finalL, right: finalR) {
                pairs.append(
                    ViewMasterStereoPair(
                        index: k,
                        leftImage: finalL,
                        rightImage: finalR,
                        sideBySideImage: sbs
                    )
                )
            }
        }

        return pairs
    }

    // MARK: - Analysis Buffers

    private struct RGBColor {
        let r: Float
        let g: Float
        let b: Float

        @inline(__always)
        func distance(to other: RGBColor) -> Float {
            let dr = r - other.r
            let dg = g - other.g
            let db = b - other.b
            return sqrt(dr * dr + dg * dg + db * db)
        }

        @inline(__always)
        var luma: Float {
            0.299 * r + 0.587 * g + 0.114 * b
        }
    }

    private struct AnalysisBuffers {
        let width: Int
        let height: Int
        let r: [Float]
        let g: [Float]
        let b: [Float]
        let gray: [Float]
        let sat: [Float]

        @inline(__always)
        func sampleRGB(x: CGFloat, y: CGFloat) -> RGBColor {
            let ix = Int(x.rounded())
            let iy = Int(y.rounded())
            guard ix >= 0, ix < width, iy >= 0, iy < height else {
                return RGBColor(r: 0, g: 0, b: 0)
            }
            let idx = iy * width + ix
            return RGBColor(r: r[idx], g: g[idx], b: b[idx])
        }

        @inline(__always)
        func sampleGray(x: CGFloat, y: CGFloat) -> Float {
            let ix = Int(x.rounded())
            let iy = Int(y.rounded())
            guard ix >= 0, ix < width, iy >= 0, iy < height else { return 0 }
            return gray[iy * width + ix]
        }

        @inline(__always)
        func sampleSat(x: CGFloat, y: CGFloat) -> Float {
            let ix = Int(x.rounded())
            let iy = Int(y.rounded())
            guard ix >= 0, ix < width, iy >= 0, iy < height else { return 0 }
            return sat[iy * width + ix]
        }
    }

    private static func makeAnalysisBuffers(from image: CGImage, width: Int, height: Int) -> AnalysisBuffers? {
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

        var rArr = [Float](repeating: 0, count: count)
        var gArr = [Float](repeating: 0, count: count)
        var bArr = [Float](repeating: 0, count: count)
        var gray = [Float](repeating: 0, count: count)
        var sat = [Float](repeating: 0, count: count)

        for i in 0..<count {
            let rv = Float(rgba[i * 4]) / 255.0
            let gv = Float(rgba[i * 4 + 1]) / 255.0
            let bv = Float(rgba[i * 4 + 2]) / 255.0
            rArr[i] = rv
            gArr[i] = gv
            bArr[i] = bv
            gray[i] = 0.299 * rv + 0.587 * gv + 0.114 * bv
            sat[i] = max(rv, max(gv, bv)) - min(rv, min(gv, bv))
        }
        return AnalysisBuffers(width: width, height: height, r: rArr, g: gArr, b: bArr, gray: gray, sat: sat)
    }

    private static func medianFloat(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) * 0.5
    }

    private static func estimateBackgroundRGB(buf: AnalysisBuffers) -> RGBColor {
        let w = buf.width
        let h = buf.height
        let margin = max(2, min(w, h) / 30)
        var rs: [Float] = []
        var gs: [Float] = []
        var bs: [Float] = []
        let corners = [
            (0..<margin, 0..<margin),
            ((w - margin)..<w, 0..<margin),
            (0..<margin, (h - margin)..<h),
            ((w - margin)..<w, (h - margin)..<h)
        ]
        for (xr, yr) in corners {
            for y in yr {
                let row = y * w
                for x in xr {
                    let idx = row + x
                    rs.append(buf.r[idx])
                    gs.append(buf.g[idx])
                    bs.append(buf.b[idx])
                }
            }
        }
        return RGBColor(r: medianFloat(rs), g: medianFloat(gs), b: medianFloat(bs))
    }

    private static func estimateMountRGB(buf: AnalysisBuffers, cx: CGFloat, cy: CGFloat, r: CGFloat) -> RGBColor {
        var rs: [Float] = []
        var gs: [Float] = []
        var bs: [Float] = []
        rs.reserveCapacity(144)
        gs.reserveCapacity(144)
        bs.reserveCapacity(144)
        // 窓のすぐ外側（0.86R〜0.88R）と内側縁（0.54R〜0.56R）の純粋な台紙帯から推定
        // （中央の印刷文字やカスタム写真合成の影響を受けない）
        let rFracs: [CGFloat] = [0.54, 0.56, 0.86, 0.88]
        for rf in rFracs {
            let rad = r * rf
            for k in 0..<36 {
                let th = CGFloat(k) * (2.0 * .pi / 36.0)
                let c = buf.sampleRGB(x: cx + rad * cos(th), y: cy + rad * sin(th))
                rs.append(c.r)
                gs.append(c.g)
                bs.append(c.b)
            }
        }
        return RGBColor(r: medianFloat(rs), g: medianFloat(gs), b: medianFloat(bs))
    }

    // MARK: - 1. Circle Detection (Multi-Scale Gradient Radial Voting + Local Maxima)

    private static func detectCircleCandidates(
        buf: AnalysisBuffers,
        allowMultiReel: Bool
    ) -> [(cx: CGFloat, cy: CGFloat, r: CGFloat, votes: Float)] {
        let width = buf.width
        let height = buf.height
        let gray = buf.gray

        var gx = [Float](repeating: 0, count: width * height)
        var gy = [Float](repeating: 0, count: width * height)
        var mag = [Float](repeating: 0, count: width * height)

        for y in 1..<(height - 1) {
            let rowUp = (y - 1) * width
            let row = y * width
            let rowDn = (y + 1) * width
            for x in 1..<(width - 1) {
                let idx = row + x
                let dx = (gray[rowUp + x + 1] + 2 * gray[row + x + 1] + gray[rowDn + x + 1])
                       - (gray[rowUp + x - 1] + 2 * gray[row + x - 1] + gray[rowDn + x - 1])
                let dy = (gray[rowDn + x - 1] + 2 * gray[rowDn + x] + gray[rowDn + x + 1])
                       - (gray[rowUp + x - 1] + 2 * gray[rowUp + x] + gray[rowUp + x + 1])
                gx[idx] = dx
                gy[idx] = dy
                mag[idx] = hypot(dx, dy)
            }
        }

        let minDim = CGFloat(min(width, height))
        // 全帯域（端ギリギリ 0.50、スタンド撮影 0.35、複数リール 0.16〜0.24）を連続的にカバー
        let radiusScales: [CGFloat] = allowMultiReel
            ? [0.50, 0.47, 0.44, 0.40, 0.36, 0.32, 0.28, 0.24, 0.21, 0.18, 0.15]
            : [0.50, 0.48, 0.46, 0.44, 0.41, 0.38, 0.35, 0.32, 0.28, 0.24, 0.21]

        var allCandidates: [(cx: CGFloat, cy: CGFloat, r: CGFloat, votes: Float)] = []

        let gridW = width / 2
        let gridH = height / 2
        let edgeThreshold: Float = 0.22
        let maxPeaksPerScale = allowMultiReel ? 6 : 2

        for rScale in radiusScales {
            let r = minDim * rScale
            var acc = [Float](repeating: 0, count: gridW * gridH)

            // 画像端ギリギリ（1px内側）から走査して rScale=0.50 の外周エッジを落とさない
            for y in stride(from: 1, to: height - 1, by: 2) {
                let row = y * width
                for x in stride(from: 1, to: width - 1, by: 2) {
                    let idx = row + x
                    let m = mag[idx]
                    guard m > edgeThreshold else { continue }
                    let nx = CGFloat(gx[idx] / m)
                    let ny = CGFloat(gy[idx] / m)

                    for sign: CGFloat in [-1.0, 1.0] {
                        let vx = Int(((CGFloat(x) + sign * nx * r) * 0.5).rounded())
                        let vy = Int(((CGFloat(y) + sign * ny * r) * 0.5).rounded())
                        if vx >= 1, vx < gridW - 1, vy >= 1, vy < gridH - 1 {
                            acc[vy * gridW + vx] += 1.0
                        }
                    }
                }
            }

            // 3x3 平滑化マップを構築して局所極大を複数抽出
            var smooth = [Float](repeating: 0, count: gridW * gridH)
            for gyIdx in 1..<(gridH - 1) {
                for gxIdx in 1..<(gridW - 1) {
                    var sum: Float = 0
                    for dy in -1...1 {
                        for dx in -1...1 {
                            sum += acc[(gyIdx + dy) * gridW + (gxIdx + dx)]
                        }
                    }
                    smooth[gyIdx * gridW + gxIdx] = sum
                }
            }

            var peaks: [(cx: CGFloat, cy: CGFloat, votes: Float)] = []
            for gyIdx in 2..<(gridH - 2) {
                for gxIdx in 2..<(gridW - 2) {
                    let v = smooth[gyIdx * gridW + gxIdx]
                    guard v > 15 else { continue }
                    // 3x3 局所極大チェック
                    var isMax = true
                    for dy in -1...1 where isMax {
                        for dx in -1...1 {
                            if dx == 0 && dy == 0 { continue }
                            if smooth[(gyIdx + dy) * gridW + (gxIdx + dx)] > v {
                                isMax = false
                                break
                            }
                        }
                    }
                    if isMax {
                        peaks.append((CGFloat(gxIdx * 2), CGFloat(gyIdx * 2), v))
                    }
                }
            }

            peaks.sort { $0.votes > $1.votes }
            var selected: [(cx: CGFloat, cy: CGFloat, votes: Float)] = []
            let minSep = r * 1.4
            for p in peaks {
                if selected.count >= maxPeaksPerScale { break }
                let tooClose = selected.contains { hypot($0.cx - p.cx, $0.cy - p.cy) < minSep }
                if !tooClose {
                    selected.append(p)
                    let normVote = p.votes / Float(max(1.0, r))
                    allCandidates.append((p.cx, p.cy, r, normVote))
                }
            }
        }

        // 正規化投票数でソート（ただし大円と小円が両方ある場合は投票密度を重視）
        allCandidates.sort { $0.votes > $1.votes }
        return Array(allCandidates.prefix(allowMultiReel ? 28 : 14))
    }

    // MARK: - 2. Sub-pixel Outer Circle Refinement

    private static func refineOuterCircle(
        buf: AnalysisBuffers,
        bgRGB: RGBColor,
        cx initCX: CGFloat,
        cy initCY: CGFloat,
        r initR: CGFloat
    ) -> (cx: CGFloat, cy: CGFloat, r: CGFloat) {
        var cx = initCX
        var cy = initCY
        var r = initR
        let w = buf.width
        let h = buf.height

        // 2反復で外周境界点を探索し、円フィッティングで (cx, cy, r) を連続収束させる
        for _ in 0..<2 {
            let rMin = max(16.0, r * 0.90)
            let rMax = r * 1.10
            var ptsX: [Double] = []
            var ptsY: [Double] = []
            ptsX.reserveCapacity(120)
            ptsY.reserveCapacity(120)

            for k in 0..<120 {
                let th = CGFloat(k) * (2.0 * .pi / 120.0)
                let cosT = cos(th)
                let sinT = sin(th)

                // rMin .. rMax の範囲で最大の放射方向色差勾配を持つ位置を検出
                var bestGrad: Float = 0
                var bestR: CGFloat = -1
                let steps = max(8, Int((rMax - rMin).rounded()))
                var prevC = buf.sampleRGB(x: cx + rMin * cosT, y: cy + rMin * sinT)
                for s in 1...steps {
                    let curR = rMin + CGFloat(s)
                    let px = cx + curR * cosT
                    let py = cy + curR * sinT
                    if px < 1 || px >= CGFloat(w - 1) || py < 1 || py >= CGFloat(h - 1) {
                        break
                    }
                    let curC = buf.sampleRGB(x: px, y: py)
                    let grad = curC.distance(to: prevC)
                    // 外側が背景色に近づくエッジを優先
                    let outerC = buf.sampleRGB(x: cx + (curR + 2) * cosT, y: cy + (curR + 2) * sinT)
                    let bgBonus: Float = outerC.distance(to: bgRGB) < 0.25 ? 1.35 : 1.0
                    let weighted = grad * bgBonus
                    if weighted > bestGrad {
                        bestGrad = weighted
                        bestR = curR - 0.5
                    }
                    prevC = curC
                }

                if bestR > 0 && bestGrad > 0.14 {
                    ptsX.append(Double(cx + bestR * cosT))
                    ptsY.append(Double(cy + bestR * sinT))
                }
            }

            guard ptsX.count >= 24 else { break }

            // Kåsa / 最小二乗円フィット + インライア再フィット
            if let fit1 = fitCircleLeastSquares(xs: ptsX, ys: ptsY) {
                // 残差が小さいインライアのみで再フィット（V字ノッチや背景重なりを除外）
                var inX: [Double] = []
                var inY: [Double] = []
                let tol = max(3.0, Double(r) * 0.025)
                for i in 0..<ptsX.count {
                    let d = abs(hypot(ptsX[i] - fit1.cx, ptsY[i] - fit1.cy) - fit1.r)
                    if d <= tol {
                        inX.append(ptsX[i])
                        inY.append(ptsY[i])
                    }
                }
                if inX.count >= 20, let fit2 = fitCircleLeastSquares(xs: inX, ys: inY) {
                    // 元の候補から極端に乖離しない範囲で採用
                    if abs(CGFloat(fit2.r) - initR) < initR * 0.12 &&
                       hypot(CGFloat(fit2.cx) - initCX, CGFloat(fit2.cy) - initCY) < initR * 0.12 {
                        cx = CGFloat(fit2.cx)
                        cy = CGFloat(fit2.cy)
                        r = CGFloat(fit2.r)
                    }
                }
            }
        }

        return (cx, cy, r)
    }

    /// 3x3 正規方程式による最小二乗円フィッティング
    private static func fitCircleLeastSquares(xs: [Double], ys: [Double]) -> (cx: Double, cy: Double, r: Double)? {
        let n = Double(xs.count)
        guard n >= 6 else { return nil }
        var mx = 0.0, my = 0.0
        for i in 0..<xs.count { mx += xs[i]; my += ys[i] }
        mx /= n; my /= n

        var suu = 0.0, suv = 0.0, svv = 0.0
        var suuu = 0.0, svvv = 0.0, suvv = 0.0, svuu = 0.0
        for i in 0..<xs.count {
            let u = xs[i] - mx
            let v = ys[i] - my
            let uu = u * u
            let vv = v * v
            suu += uu
            suv += u * v
            svv += vv
            suuu += uu * u
            svvv += vv * v
            suvv += u * vv
            svuu += v * uu
        }

        let det = suu * svv - suv * suv
        guard abs(det) > 1e-9 else { return nil }
        let rhs1 = 0.5 * (suuu + suvv)
        let rhs2 = 0.5 * (svvv + svuu)
        let uc = (rhs1 * svv - rhs2 * suv) / det
        let vc = (suu * rhs2 - suv * rhs1) / det
        let r2 = uc * uc + vc * vc + (suu + svv) / n
        guard r2 > 1.0 else { return nil }
        return (mx + uc, my + vc, sqrt(r2))
    }

    // MARK: - 3. Safe Center Hole Refinement

    private static func refineCenterWithHoleSafely(
        buf: AnalysisBuffers,
        cx: CGFloat,
        cy: CGFloat,
        r: CGFloat
    ) -> CGPoint {
        let width = buf.width
        let height = buf.height
        let gray = buf.gray

        let searchR = max(8, Int((r * 0.12).rounded()))
        let ix0 = Int(cx.rounded())
        let iy0 = Int(cy.rounded())

        // 周囲リング (0.11R..0.16R) の輝度分布
        var ringVals: [Float] = []
        ringVals.reserveCapacity(32)
        for rf: CGFloat in [0.11, 0.15] {
            for k in 0..<16 {
                let t = CGFloat(k) * (2.0 * .pi / 16.0)
                ringVals.append(buf.sampleGray(x: cx + r * rf * cos(t), y: cy + r * rf * sin(t)))
            }
        }
        let ringMed = medianFloat(ringVals)
        let ringMAD = medianFloat(ringVals.map { abs($0 - ringMed) })
        // 周囲リングが写真等で大きくバラついている場合（中央穴なしカスタム画像）は補正をスキップ
        guard ringMAD < 0.12 else { return CGPoint(x: cx, y: cy) }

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

        let brightDiff = maxVal - ringMed
        let darkDiff = ringMed - minVal
        let contrast = max(brightDiff, darkDiff)
        // 中央穴と周囲台紙のコントラスト差が十分でない場合はスキップ
        guard contrast > 0.18 else { return CGPoint(x: cx, y: cy) }

        let holeIsBright = brightDiff >= darkDiff
        let thresh = holeIsBright ? (ringMed + contrast * 0.45) : (ringMed - contrast * 0.45)

        var sumX: Double = 0
        var sumY: Double = 0
        var count: Double = 0
        var minX = width, maxX = 0, minY = height, maxY = 0
        let holeMaxR = r * 0.085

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
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }

        // 面積と円形度チェック（View-Master 中央穴半径は 0.045R 〜 0.068R）
        let expectedAreaMin = Double.pi * pow(Double(r * 0.032), 2)
        let expectedAreaMax = Double.pi * pow(Double(r * 0.082), 2)
        guard count >= max(8.0, expectedAreaMin), count <= expectedAreaMax else {
            return CGPoint(x: cx, y: cy)
        }
        let bw = Double(maxX - minX + 1)
        let bh = Double(maxY - minY + 1)
        let aspect = min(bw, bh) / max(1.0, max(bw, bh))
        guard aspect >= 0.72 else {
            return CGPoint(x: cx, y: cy)
        }

        let newCenter = CGPoint(x: sumX / count, y: sumY / count)
        if hypot(newCenter.x - cx, newCenter.y - cy) > r * 0.055 {
            return CGPoint(x: cx, y: cy)
        }
        return newCenter
    }

    // MARK: - 4. Mount Color-Difference 14-Period Verification + Harmonic SNR

    private struct ReelEvaluation {
        let confidence: Double
        let phase: CGFloat
    }

    private static func evaluateReelCandidate(
        buf: AnalysisBuffers,
        mountRGB: RGBColor,
        bgRGB: RGBColor,
        cx: CGFloat,
        cy: CGFloat,
        r: CGFloat
    ) -> ReelEvaluation? {
        let samples = 280 // 14コマ × 20サンプル/コマ
        let rFracs: [CGFloat] = [0.64, 0.68, 0.72, 0.76, 0.80]
        var ringDiff = [Float](repeating: 0, count: samples)
        var ringGray = [Float](repeating: 0, count: samples)
        var ringSat = [Float](repeating: 0, count: samples)

        for i in 0..<samples {
            let th = CGFloat(i) * (2.0 * .pi / CGFloat(samples))
            let cosT = cos(th)
            let sinT = sin(th)
            var sumD: Float = 0
            var sumG: Float = 0
            var sumS: Float = 0
            for rf in rFracs {
                let px = cx + r * rf * cosT
                let py = cy + r * rf * sinT
                let c = buf.sampleRGB(x: px, y: py)
                // 非線形圧縮で「台紙と違う窓」を明暗差に依らず均一な正パルスに揃える
                let d = min(1.0, c.distance(to: mountRGB) / 0.30)
                sumD += d
                sumG += c.luma
                sumS += buf.sampleSat(x: px, y: py)
            }
            let inv = 1.0 / Float(rFracs.count)
            ringDiff[i] = sumD * inv
            ringGray[i] = sumG * inv
            ringSat[i] = sumS * inv
        }

        func analyzeRing(_ ring: [Float]) -> (ratio14: Double, snr14: Double, phase: CGFloat) {
            let n = ring.count
            let mean = ring.reduce(0, +) / Float(n)
            var energy = 0.0
            for v in ring {
                let d = Double(v - mean)
                energy += d * d
            }
            guard energy > 1e-4 else { return (0, 0, 0) }

            func harmonic(_ k: Int) -> (re: Double, im: Double, mag: Double) {
                var re = 0.0, im = 0.0
                let factor = Double(k) * (2.0 * .pi / Double(n))
                for i in 0..<n {
                    let d = Double(ring[i] - mean)
                    let a = factor * Double(i)
                    re += d * cos(a)
                    im += d * sin(a)
                }
                return (re, im, hypot(re, im))
            }

            let h14 = harmonic(14)
            let ratio14 = (4.0 * h14.mag * h14.mag) / (Double(n) * energy)

            // 周辺非関連次数との SNR（通常ステレオカードの偶発ノイズを完全に弾く）
            var maxNeighbor = 1e-6
            for k in [10, 11, 12, 13, 15, 16, 17, 18] {
                let m = harmonic(k).mag
                if m > maxNeighbor { maxNeighbor = m }
            }
            let snr14 = h14.mag / maxNeighbor
            let phase = CGFloat(atan2(h14.im, h14.re) / 14.0)
            return (ratio14, snr14, phase)
        }

        let aDiff = analyzeRing(ringDiff)
        let aGray = analyzeRing(ringGray)
        let aSat = analyzeRing(ringSat)

        // 最も強い 14 周期チャネルを選択（色差 ΔE を主軸とし、彩度・輝度で補完）
        let best: (ratio14: Double, snr14: Double, phase: CGFloat)
        if aDiff.ratio14 * min(3.0, aDiff.snr14) >= max(aGray.ratio14 * min(3.0, aGray.snr14), aSat.ratio14 * min(3.0, aSat.snr14)) {
            best = aDiff
        } else if aSat.ratio14 * min(3.0, aSat.snr14) >= aGray.ratio14 * min(3.0, aGray.snr14) {
            best = aSat
        } else {
            best = aGray
        }

        // 高調波 SNR と 14 周期比のハードゲート（ステレオカード誤爆防止）
        guard best.snr14 >= 1.85, best.ratio14 >= 0.14 else { return nil }

        // 位相が「窓中心」か「窓間の台紙」かを色差 ΔE で一意決定（窓中心は ΔE が大きい側）
        var phase = best.phase
        let step14 = 2.0 * CGFloat.pi / 14.0
        let halfStep = step14 * 0.5
        var sumAtPhase: Float = 0
        var sumAtHalf: Float = 0
        var windowsClearCount = 0

        for k in 0..<14 {
            let t1 = phase + CGFloat(k) * step14
            let t2 = t1 + halfStep
            let d1 = sampleRingDiff(buf: buf, mountRGB: mountRGB, cx: cx, cy: cy, r: r, theta: t1)
            let d2 = sampleRingDiff(buf: buf, mountRGB: mountRGB, cx: cx, cy: cy, r: r, theta: t2)
            sumAtPhase += d1
            sumAtHalf += d2
        }
        if sumAtHalf > sumAtPhase {
            phase += halfStep
        }

        // 14 個すべての窓で「窓中心の ΔE > 隣接台紙（窓間）の ΔE」が何個成立するか検証
        for k in 0..<14 {
            let tWin = phase + CGFloat(k) * step14
            let tGapL = tWin - halfStep
            let tGapR = tWin + halfStep
            let dWin = sampleRingDiff(buf: buf, mountRGB: mountRGB, cx: cx, cy: cy, r: r, theta: tWin)
            let dGap = 0.5 * (
                sampleRingDiff(buf: buf, mountRGB: mountRGB, cx: cx, cy: cy, r: r, theta: tGapL) +
                sampleRingDiff(buf: buf, mountRGB: mountRGB, cx: cx, cy: cy, r: r, theta: tGapR)
            )
            if dWin > dGap + 0.03 {
                windowsClearCount += 1
            }
        }
        // 本物のリールなら暗所シーンを含めても最低 10/14 以上の窓が台紙と分離する
        guard windowsClearCount >= 10 else { return nil }

        // 7 周期スプロケットホールの存在ボーナス（r = 0.915R 上の 7 周期 vs 周辺）
        let sprocketBonus = evaluateSprocketPresence(buf: buf, mountRGB: mountRGB, bgRGB: bgRGB, cx: cx, cy: cy, r: r, phase: phase)

        let ratioScore = min(1.0, best.ratio14 * 1.45)
        let snrScore = min(1.0, (best.snr14 - 1.4) / 3.0)
        let winScore = Double(windowsClearCount) / 14.0
        let confidence = min(1.0, max(0.0, 0.45 * ratioScore + 0.25 * snrScore + 0.20 * winScore + 0.10 * sprocketBonus))

        guard confidence >= 0.35 else { return nil }
        return ReelEvaluation(confidence: confidence, phase: phase)
    }

    private static func sampleRingDiff(
        buf: AnalysisBuffers,
        mountRGB: RGBColor,
        cx: CGFloat,
        cy: CGFloat,
        r: CGFloat,
        theta: CGFloat
    ) -> Float {
        let cosT = cos(theta)
        let sinT = sin(theta)
        var s: Float = 0
        for rf: CGFloat in [0.65, 0.72, 0.79] {
            let c = buf.sampleRGB(x: cx + r * rf * cosT, y: cy + r * rf * sinT)
            s += min(1.0, c.distance(to: mountRGB) / 0.30)
        }
        return s / 3.0
    }

    private static func evaluateSprocketPresence(
        buf: AnalysisBuffers,
        mountRGB: RGBColor,
        bgRGB: RGBColor,
        cx: CGFloat,
        cy: CGFloat,
        r: CGFloat,
        phase: CGFloat
    ) -> Double {
        let rSlot = r * 0.915
        let step14 = 2.0 * CGFloat.pi / 14.0
        var scoreEven: Float = 0
        var scoreOdd: Float = 0
        for k in 0..<7 {
            let tE = phase + CGFloat(k * 2) * step14 + step14 * 0.5
            let tO = phase + CGFloat(k * 2 + 1) * step14 + step14 * 0.5
            let cE = buf.sampleRGB(x: cx + rSlot * cos(tE), y: cy + rSlot * sin(tE))
            let cO = buf.sampleRGB(x: cx + rSlot * cos(tO), y: cy + rSlot * sin(tO))
            // 送り穴は台紙色から離れ、背景色に近い
            scoreEven += cE.distance(to: mountRGB) - cE.distance(to: bgRGB)
            scoreOdd += cO.distance(to: mountRGB) - cO.distance(to: bgRGB)
        }
        let diff = abs(scoreEven - scoreOdd) / 7.0
        return min(1.0, Double(diff) / 0.35)
    }

    // MARK: - 5. Background-Invariant Sprocket Alignment

    /// 外周の 7 つの送り穴（r * 0.915）を「台紙色との差 − 背景色との差」で評価し、
    /// 白背景・黒背景を問わず i=0..1 の間に送り穴が来るように phase を揃える
    private static func alignPhaseToSprocketHoles(
        buf: AnalysisBuffers,
        mountRGB: RGBColor,
        bgRGB: RGBColor,
        cx: CGFloat,
        cy: CGFloat,
        r: CGFloat,
        phase: CGFloat
    ) -> CGFloat {
        let step14 = 2.0 * CGFloat.pi / 14.0
        var scoreEven: Float = 0
        var scoreOdd: Float = 0

        for rf: CGFloat in [0.90, 0.92, 0.94] {
            let rSlot = r * rf
            for k in 0..<7 {
                let tEven = phase + CGFloat(k * 2) * step14 + step14 * 0.5
                let tOdd = phase + CGFloat(k * 2 + 1) * step14 + step14 * 0.5
                let cEven = buf.sampleRGB(x: cx + rSlot * cos(tEven), y: cy + rSlot * sin(tEven))
                let cOdd = buf.sampleRGB(x: cx + rSlot * cos(tOdd), y: cy + rSlot * sin(tOdd))
                scoreEven += cEven.distance(to: mountRGB) - cEven.distance(to: bgRGB)
                scoreOdd += cOdd.distance(to: mountRGB) - cOdd.distance(to: bgRGB)
            }
        }

        // 送り穴がある側を (2k, 2k+1) の間に揃える
        return scoreOdd > scoreEven ? (phase + step14) : phase
    }

    // MARK: - 6. Individual 14-Window Edge Fitting (Eliminates ±15% Shift & Expands FOV)

    private struct FittedWindowGeometry {
        let center: CGPoint
        let phase: CGFloat
        let windowCenterRadius: CGFloat
        let windowWidth: CGFloat
        let windowHeight: CGFloat
    }

    private static func fitWindowGeometry(
        buf: AnalysisBuffers,
        mountRGB: RGBColor,
        cx initCX: CGFloat,
        cy initCY: CGFloat,
        r: CGFloat,
        phase initPhase: CGFloat
    ) -> FittedWindowGeometry {
        var cx = initCX
        var cy = initCY
        var phase = initPhase
        let step14 = 2.0 * CGFloat.pi / 14.0

        var rIns: [Float] = []
        var rOuts: [Float] = []
        var vMins: [Float] = []
        var vMaxs: [Float] = []
        var phaseOffsets: [Float] = []

        // 2反復：1回目で 14 窓の幾何中心偏心と位相微ズレを補正、2回目で最終窓寸法を確定
        for iter in 0..<2 {
            rIns.removeAll(keepingCapacity: true)
            rOuts.removeAll(keepingCapacity: true)
            vMins.removeAll(keepingCapacity: true)
            vMaxs.removeAll(keepingCapacity: true)
            phaseOffsets.removeAll(keepingCapacity: true)

            var radialCenters = [Float](repeating: -1, count: 14)

            for i in 0..<14 {
                let th = phase + CGFloat(i) * step14
                let cosT = cos(th)
                let sinT = sin(th)

                // 放射プロファイル（u ∈ [0.54R, 0.88R]、接線中央帯 v ∈ [-0.05R, +0.05R] の平均 ΔE）
                let uSteps = 68
                var uProf = [Float](repeating: 0, count: uSteps)
                let uStart: CGFloat = 0.54
                let uEnd: CGFloat = 0.88
                for ui in 0..<uSteps {
                    let u = uStart + (uEnd - uStart) * CGFloat(ui) / CGFloat(uSteps - 1)
                    var acc: Float = 0
                    for vFrac: CGFloat in [-0.04, 0.0, 0.04] {
                        let px = cx + (u * cosT - vFrac * sinT) * r
                        let py = cy + (u * sinT + vFrac * cosT) * r
                        acc += buf.sampleRGB(x: px, y: py).distance(to: mountRGB)
                    }
                    uProf[ui] = acc / 3.0
                }
                let uMax = uProf.max() ?? 0
                let uThresh = max(0.06, uMax * 0.30)

                // 中央付近（u ≈ 0.72R → ui ≈ 36）から内側・外側へ連続領域を走査
                let midU = uSteps / 2
                if uProf[midU] > uThresh {
                    var li = midU
                    while li > 0 && uProf[li - 1] > uThresh { li -= 1 }
                    var ri = midU
                    while ri < uSteps - 1 && uProf[ri + 1] > uThresh { ri += 1 }
                    let rIn = Float(uStart + (uEnd - uStart) * CGFloat(li) / CGFloat(uSteps - 1))
                    let rOut = Float(uStart + (uEnd - uStart) * CGFloat(ri) / CGFloat(uSteps - 1))
                    let span = rOut - rIn
                    if span >= 0.17 && span <= 0.31 && rIn >= 0.56 && rOut <= 0.87 {
                        rIns.append(rIn)
                        rOuts.append(rOut)
                        radialCenters[i] = 0.5 * (rIn + rOut)
                    }
                }

                // 接線プロファイル（v ∈ [-0.16R, +0.16R]、放射中央帯 u ∈ [0.68R, 0.76R] の平均 ΔE）
                let vSteps = 64
                var vProf = [Float](repeating: 0, count: vSteps)
                let vStart: CGFloat = -0.16
                let vEnd: CGFloat = 0.16
                for vi in 0..<vSteps {
                    let v = vStart + (vEnd - vStart) * CGFloat(vi) / CGFloat(vSteps - 1)
                    var acc: Float = 0
                    for uFrac: CGFloat in [0.68, 0.72, 0.76] {
                        let px = cx + (uFrac * cosT - v * sinT) * r
                        let py = cy + (uFrac * sinT + v * cosT) * r
                        acc += buf.sampleRGB(x: px, y: py).distance(to: mountRGB)
                    }
                    vProf[vi] = acc / 3.0
                }
                let vMax = vProf.max() ?? 0
                let vThresh = max(0.06, vMax * 0.30)
                let midV = vSteps / 2
                if vProf[midV] > vThresh {
                    var li = midV
                    while li > 0 && vProf[li - 1] > vThresh { li -= 1 }
                    var ri = midV
                    while ri < vSteps - 1 && vProf[ri + 1] > vThresh { ri += 1 }
                    let vMin = Float(vStart + (vEnd - vStart) * CGFloat(li) / CGFloat(vSteps - 1))
                    let vMaxVal = Float(vStart + (vEnd - vStart) * CGFloat(ri) / CGFloat(vSteps - 1))
                    let span = vMaxVal - vMin
                    if span >= 0.16 && span <= 0.28 {
                        vMins.append(vMin)
                        vMaxs.append(vMaxVal)
                        let vMid = 0.5 * (vMin + vMaxVal)
                        phaseOffsets.append(Float(atan2(Double(vMid), 0.72)))
                    }
                }
            }

            if iter == 0 {
                // 1回目：対向ペア (i, i+7) の放射中心差から中心偏心 (dx, dy) を補正
                var sumDX = 0.0, sumDY = 0.0, pairCount = 0.0
                for i in 0..<7 {
                    let rA = radialCenters[i]
                    let rB = radialCenters[i + 7]
                    if rA > 0 && rB > 0 {
                        let th = Double(phase + CGFloat(i) * step14)
                        // rA > rB なら中心を cos(th), sin(th) 方向へ (rA - rB)/2 * r だけ寄せる
                        let shift = Double(rA - rB) * 0.5 * Double(r)
                        sumDX += shift * cos(th)
                        sumDY += shift * sin(th)
                        pairCount += 1.0
                    }
                }
                if pairCount >= 4 {
                    let dx = CGFloat(2.0 * sumDX / pairCount) // 2倍は cos^2 平均=0.5 の補正
                    let dy = CGFloat(2.0 * sumDY / pairCount)
                    if hypot(dx, dy) < r * 0.04 {
                        cx += dx
                        cy += dy
                    }
                }
                if phaseOffsets.count >= 6 {
                    let dPhase = CGFloat(medianFloat(phaseOffsets))
                    if abs(dPhase) < 0.08 {
                        phase += dPhase
                    }
                }
            }
        }

        // 14 窓の中央値から最終寸法を決定（フォールバックは View-Master 規格実測値）
        let medRIn = rIns.count >= 6 ? CGFloat(medianFloat(rIns)) : 0.598
        let medROut = rOuts.count >= 6 ? CGFloat(medianFloat(rOuts)) : 0.846
        let medVMin = vMins.count >= 6 ? CGFloat(medianFloat(vMins)) : -0.116
        let medVMax = vMaxs.count >= 6 ? CGFloat(medianFloat(vMaxs)) : 0.116

        let rWinCenter = 0.5 * (medRIn + medROut) * r
        let rawW = (medROut - medRIn) * r
        let rawH = (medVMax - medVMin) * r

        // 角丸の黒縁と微小誤差を避ける 4.5% の安全インセット（現行 0.205x0.185 比で面積約 +35% 拡大）
        let safeW = min(r * 0.252, max(r * 0.200, rawW * 0.955))
        let safeH = min(r * 0.232, max(r * 0.182, rawH * 0.955))

        return FittedWindowGeometry(
            center: CGPoint(x: cx, y: cy),
            phase: phase,
            windowCenterRadius: rWinCenter,
            windowWidth: safeW,
            windowHeight: safeH
        )
    }

    // MARK: - 7. Outer V-Notch Detection & Scene 1 Alignment

    /// 外周シルエットの 0.5° 刻み半径プロファイルから V 字ノッチ（Scene 1 送り穴を ±6.7° で挟む切り欠き）を検出する
    private static func detectAlignmentNotch(
        buf: AnalysisBuffers,
        bgRGB: RGBColor,
        cx: CGFloat,
        cy: CGFloat,
        r: CGFloat,
        phase: CGFloat
    ) -> CGFloat? {
        let bins = 720 // 0.5 deg step
        let w = buf.width
        let h = buf.height
        let rMaxLim = Int((r * 1.04).rounded())
        let rMinLim = Int((r * 0.88).rounded())
        guard rMaxLim > rMinLim else { return nil }

        var rim = [Float](repeating: 0, count: bins)
        var validCount = 0
        for i in 0..<bins {
            let th = CGFloat(i) * (2.0 * .pi / CGFloat(bins))
            let cosT = cos(th)
            let sinT = sin(th)
            var found: Float = 0
            for rr in stride(from: rMaxLim, through: rMinLim, by: -1) {
                let px = Int((cx + CGFloat(rr) * cosT).rounded())
                let py = Int((cy + CGFloat(rr) * sinT).rounded())
                guard px >= 0, px < w, py >= 0, py < h else { continue }
                let c = buf.sampleRGB(x: CGFloat(px), y: CGFloat(py))
                if c.distance(to: bgRGB) > 0.18 {
                    found = Float(rr)
                    break
                }
            }
            rim[i] = found
            if found > 0 { validCount += 1 }
        }
        guard validCount >= 360 else { return nil }

        // 各角度での局所中央値（±8°）に対する凹み率を計算
        var dip = [Float](repeating: 0, count: bins)
        var winBuf = [Float]()
        winBuf.reserveCapacity(33)
        for i in 0..<bins {
            guard rim[i] > 0 else { continue }
            winBuf.removeAll(keepingCapacity: true)
            for k in -16...16 {
                let v = rim[(i + k + bins) % bins]
                if v > 0 { winBuf.append(v) }
            }
            guard winBuf.count >= 10 else { continue }
            let locMed = medianFloat(winBuf)
            let drop = (locMed - rim[i]) / Float(r)
            if drop > 0.012 && drop < 0.065 {
                dip[i] = drop
            }
        }

        // 7 つの送り穴それぞれの角度に対して、±6.7° (±4.5°..9.0°) に存在するノッチ凹みスコアを評価
        let step14 = 2.0 * CGFloat.pi / 14.0
        var bestSprocketAngle: CGFloat? = nil
        var bestScore: Float = 0
        var secondScore: Float = 0

        for k in 0..<7 {
            let sAngle = normalizeAngle(phase + CGFloat(k * 2) * step14 + step14 * 0.5)
            let leftDip = maxDipAround(dip: dip, bins: bins, centerAngle: sAngle - 6.7 * .pi / 180.0, halfWidthDeg: 2.5)
            let rightDip = maxDipAround(dip: dip, bins: bins, centerAngle: sAngle + 6.7 * .pi / 180.0, halfWidthDeg: 2.5)
            // 二重ノッチ（両側）を強く評価しつつ、1950年代単一ノッチ（片側のみ）も許容
            let score = (leftDip > 0.012 && rightDip > 0.012)
                ? (leftDip + rightDip) * 1.5
                : max(leftDip, rightDip)
            if score > bestScore {
                secondScore = bestScore
                bestScore = score
                bestSprocketAngle = sAngle
            } else if score > secondScore {
                secondScore = score
            }
        }

        // 他 6 箇所より明確に突出している場合のみ採用
        guard let winner = bestSprocketAngle,
              bestScore >= 0.015,
              bestScore > secondScore * 1.45 else {
            return nil
        }
        return winner
    }

    private static func maxDipAround(dip: [Float], bins: Int, centerAngle: CGFloat, halfWidthDeg: CGFloat) -> Float {
        let norm = normalizeAngle(centerAngle)
        let centerBin = Int((norm / (2.0 * .pi) * CGFloat(bins)).rounded()) % bins
        let halfBins = max(1, Int((halfWidthDeg / 360.0 * CGFloat(bins)).rounded()))
        var m: Float = 0
        for d in -halfBins...halfBins {
            let v = dip[(centerBin + d + bins) % bins]
            if v > m { m = v }
        }
        return m
    }

    /// Scene 1 の送り穴角（ノッチ中点角）から、extractPairs の k=0（leftIdx=1）が Scene 1 に一致するよう phase を 2 コマ単位でシフトする
    private static func alignPhaseToScene1(phase: CGFloat, notchAngle: CGFloat) -> CGFloat {
        // Scene 1 の左目コマ角は notchAngle ± 90° のうち奇数インデックス側（phase + (2m + 1) * step14）
        let step14 = 2.0 * CGFloat.pi / 14.0
        let targetA = normalizeAngle(notchAngle - .pi / 2.0)
        let targetB = normalizeAngle(notchAngle + .pi / 2.0)

        var bestM = 0
        var bestDist = CGFloat.greatestFiniteMagnitude
        for m in 0..<7 {
            let oddAngle = normalizeAngle(phase + CGFloat(2 * m + 1) * step14)
            let dA = abs(shortestAngleDiff(oddAngle, targetA))
            let dB = abs(shortestAngleDiff(oddAngle, targetB))
            let d = min(dA, dB)
            if d < bestDist {
                bestDist = d
                bestM = m
            }
        }
        return normalizeAngle(phase + CGFloat(2 * bestM) * step14)
    }

    private static func normalizeAngle(_ a: CGFloat) -> CGFloat {
        let twoPi = 2.0 * CGFloat.pi
        var r = a.truncatingRemainder(dividingBy: twoPi)
        if r < 0 { r += twoPi }
        return r
    }

    private static func shortestAngleDiff(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
        var d = (a - b).truncatingRemainder(dividingBy: 2.0 * .pi)
        if d > .pi { d -= 2.0 * .pi }
        if d < -.pi { d += 2.0 * .pi }
        return d
    }

    // MARK: - Cropping & SBS Composition

    private static func cropRotatedRect(
        from image: CGImage,
        center: CGPoint,
        size: CGSize,
        angle: CGFloat,
        mirrorHorizontal: Bool = false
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
        if mirrorHorizontal {
            ctx.scaleBy(x: -1.0, y: 1.0)
        }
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

    // MARK: - Vision OCR (Reel Title & 7-Scene Captions)

    public struct ReelOCRMetadata: Codable, Equatable, Sendable {
        public let reelTitle: String?
        public let sceneCaptions: [Int: String]
        public let reelCenterMetadataText: String?

        public init(
            reelTitle: String?,
            sceneCaptions: [Int: String],
            reelCenterMetadataText: String? = nil
        ) {
            self.reelTitle = reelTitle
            self.sceneCaptions = sceneCaptions
            self.reelCenterMetadataText = reelCenterMetadataText
        }
    }

    private static func loadOCRMetadata(from url: URL) -> [Int: ReelOCRMetadata] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([Int: ReelOCRMetadata].self, from: data)) ?? [:]
    }

    private static func saveOCRMetadata(_ meta: [Int: ReelOCRMetadata], to url: URL) {
        if let data = try? JSONEncoder().encode(meta) {
            try? data.write(to: url, options: [.atomic])
        }
    }

    /// 中央タイトルおよび 7 セクターのシーンキャプションを Vision OCR で抽出する。
    /// 透過スキャン黒台紙（中央輝度・コントラストが極低）の場合は即座に nil を返し 0ms スキップする。
    public static func recognizeReelText(
        in image: CGImage,
        detection: ViewMasterReelDetection
    ) -> ReelOCRMetadata? {
        let R = detection.radius
        guard R >= 140 else { return nil }

        // 1. 中央ディスク（0.70R x 0.70R）をノッチ基準で正立切り出し
        let step14 = 2.0 * CGFloat.pi / 14.0
        // UP FOR VIEWER ▲ (12時 = -pi/2) はノッチ中点角 + step14 の位置
        let upAngle: CGFloat = {
            if let notch = detection.notchAngle {
                return notch + step14
            }
            return -CGFloat.pi / 2.0
        }()
        let centerRot = upAngle + CGFloat.pi / 2.0
        let centerSide = max(128, min(512, Int((R * 0.72).rounded())))

        guard let centerPatch = cropRotatedRect(
            from: image,
            center: detection.center,
            size: CGSize(width: centerSide, height: centerSide),
            angle: centerRot,
            mirrorHorizontal: detection.isBackScanned
        ) else {
            return nil
        }

        // 透過黒台紙チェック：中央領域の輝度・コントラストが低ければ OCR をスキップ
        guard hasReadableMountContrast(in: centerPatch) else {
            return nil
        }

        // 2. 中央タイトル ＆ 出版メタデータ OCR
        let centerLines = runVisionTextRecognition(on: centerPatch)
        let reelTitle = extractReelTitle(from: centerLines)
        let centerMeta = extractCenterMetadataText(from: centerLines)

        // 3. 7 セクター放射状キャプション OCR（Scene 1...7）
        // ノッチ未検出時でも phaseAngle 基準の 7 送り穴角からフォールバック抽出する
        var captions: [Int: String] = [:]
        let baseSectorAngle = detection.notchAngle ?? (detection.phaseAngle + step14)
        let patchW = max(96, min(360, Int((R * 0.44).rounded())))
        let patchH = max(64, min(260, Int((R * 0.30).rounded())))
        for k in 0..<7 {
            // Scene 1 (k=0) はノッチ角、Scene 2..7 は反時計回りに -2*step14 刻み
            let secAngle = baseSectorAngle - CGFloat(2 * k) * step14
            let pos = CGPoint(
                x: detection.center.x + R * 0.44 * cos(secAngle),
                y: detection.center.y + R * 0.44 * sin(secAngle)
            )
            let rot = secAngle + CGFloat.pi / 2.0
            if let patch = cropRotatedRect(
                from: image,
                center: pos,
                size: CGSize(width: patchW, height: patchH),
                angle: rot,
                mirrorHorizontal: detection.isBackScanned
            ) {
                let lines = runVisionTextRecognition(on: patch)
                if let cap = cleanSceneCaption(lines: lines, sceneNumber: k + 1) {
                    captions[k + 1] = cap
                }
            }
        }

        if reelTitle == nil && centerMeta == nil && captions.isEmpty {
            return nil
        }
        return ReelOCRMetadata(
            reelTitle: reelTitle,
            sceneCaptions: captions,
            reelCenterMetadataText: centerMeta
        )
    }

    private static func hasReadableMountContrast(in image: CGImage) -> Bool {
        let w = 64, h = 64
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        var lumas: [Float] = []
        lumas.reserveCapacity(w * h)
        for i in 0..<(w * h) {
            let r = Float(rgba[i * 4]) / 255.0
            let g = Float(rgba[i * 4 + 1]) / 255.0
            let b = Float(rgba[i * 4 + 2]) / 255.0
            lumas.append(0.299 * r + 0.587 * g + 0.114 * b)
        }
        lumas.sort()
        let med = lumas[lumas.count / 2]
        let p95 = lumas[Int(Double(lumas.count - 1) * 0.95)]
        let p05 = lumas[Int(Double(lumas.count - 1) * 0.05)]
        // 黒台紙（中央値 < 0.16）または文字コントラスト不足を除外
        return med >= 0.16 && (p95 - p05) >= 0.15
    }

    private static func runVisionTextRecognition(on image: CGImage) -> [String] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        req.recognitionLanguages = ["en-US", "fr-FR", "de-DE", "nl-NL"]
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([req])
            guard let results = req.results else { return [] }
            return results
                .sorted { $0.boundingBox.midY > $1.boundingBox.midY }
                .compactMap { obs in
                    guard let top = obs.topCandidates(1).first, top.confidence >= 0.35 else { return nil }
                    let s = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    return s.count >= 2 ? s : nil
                }
        } catch {
            return []
        }
    }

    /// 特許番号行（`U. S. PAT. 2,189,285`, `ENG. PAT.`, `CAN. PAT.`, `FOR. PATS. PEND.` 等）を判定する。
    /// catalogNumber 誤爆防止のためスペース入り表記も正規表現で確実に除外する。
    static func isPatentLine(_ line: String) -> Bool {
        let up = line.uppercased()
        let pattern = #"(?:U\.?\s*S\.?|ENG\.?|CAN\.?|FOR\.?|OTHER\s+FOR\.?)\s*PATS?\.?"#
        return up.range(of: pattern, options: .regularExpression) != nil
    }

    static func extractReelTitle(from lines: [String]) -> String? {
        let boilerplate = [
            "VIEW-MASTER", "VIEWMASTER", "STEREO REEL", "MADE IN", "UP FOR VIEWER",
            "UP FOR PROJECTOR", "TM REG", "T.M. REG", "MARCA REG", "PORTLAND",
            "COPYRIGHT", "SAWYER", "ALL RIGHTS RESERVED", "FISHER-PRICE",
            "EAST AURORA", "NEW YORK"
        ]
        let filtered = lines.filter { line in
            let up = line.uppercased()
            if up.count < 3 { return false }
            if isPatentLine(line) { return false }
            return !boilerplate.contains { up.contains($0) }
        }
        guard !filtered.isEmpty else { return nil }
        let joined = filtered.prefix(3).joined(separator: " - ")
        return String(joined.prefix(96))
    }

    /// 中央ディスクから Archival LLM 用の出版・著作権・型番テキストを抽出する（特許番号・挿入ガイドのみ除外）。
    static func extractCenterMetadataText(from lines: [String]) -> String? {
        let noise = [
            "UP FOR VIEWER", "UP FOR PROJECTOR", "MADE IN", "TM REG", "T.M. REG",
            "MARCA REG", "ALL RIGHTS RESERVED"
        ]
        let filtered = lines.filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count < 2 { return false }
            if isPatentLine(trimmed) { return false }
            let up = trimmed.uppercased()
            return !noise.contains { up.contains($0) }
        }
        guard !filtered.isEmpty else { return nil }
        let joined = filtered.joined(separator: " | ")
        return String(joined.prefix(240))
    }

    static func cleanSceneCaption(lines: [String], sceneNumber: Int) -> String? {
        let filtered = lines.filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return false }
            if trimmed == "\(sceneNumber)" || trimmed == "\(sceneNumber)." || trimmed == "\(sceneNumber))" {
                return false
            }
            if isPatentLine(trimmed) { return false }
            let up = trimmed.uppercased()
            if up.contains("COPYRIGHT") || up.contains("ALL RIGHTS") || up.contains("©") { return false }
            if up.contains("VIEW-MASTER") || up.contains("UP FOR") { return false }
            return true
        }
        guard !filtered.isEmpty else { return nil }
        var text = filtered.prefix(5).joined(separator: " ")
        // 先頭のシーン番号重複を除去（例: "1 Sesame Street" / "1. Sesame Street" -> "Sesame Street"）
        let prefixes = ["\(sceneNumber) ", "\(sceneNumber). ", "\(sceneNumber)) "]
        for prefix in prefixes where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
            break
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3 else { return nil }
        return String(trimmed.prefix(140))
    }
}
