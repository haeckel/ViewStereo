import AppKit
import CoreGraphics
import Foundation
import ImageIO
import StereoStudioCore
import UniformTypeIdentifiers

/// ステレオ画像およびマルチフレームコンテナ（MPO / Spatial HEIC）のデコード・エンコード・メタデータ保存を担当する純粋 I/O エンジン
enum StereoImageIO {

    /// MPO（マルチピクチャJPEG）および Apple 空間写真 HEIC（StereoPair グループ）から左右画像ペアを抽出
    static func loadStereoPairFromContainer(url: URL) -> ([UInt8], [UInt8], Int, Int)? {
        let ext = url.pathExtension.lowercased()
        guard ext == "mpo" || ext == "heic" || ext == "heics" else {
            return nil
        }

        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let count = CGImageSourceGetCount(source)

            // Apple 空間写真 HEIC: kCGImagePropertyGroups の StereoPair 情報を確認
            if ext == "heic" || ext == "heics" {
                if count >= 2,
                   let fileProps = CGImageSourceCopyProperties(source, nil) as? [CFString: Any],
                   let groups = fileProps[kCGImagePropertyGroups] as? [[CFString: Any]] {
                    for grp in groups {
                        if let type = grp[kCGImagePropertyGroupType] as? String,
                           type == (kCGImagePropertyGroupTypeStereoPair as String),
                           let leftIdx = grp[kCGImagePropertyGroupImageIndexLeft] as? Int,
                           let rightIdx = grp[kCGImagePropertyGroupImageIndexRight] as? Int,
                           leftIdx < count, rightIdx < count,
                           let (lRGB, lw, lh) = loadNormalizedRGB(from: source, index: leftIdx),
                           let (rRGBRaw, rw, rh) = loadNormalizedRGB(from: source, index: rightIdx) {
                            let rRGB = (lw == rw && lh == rh) ? rRGBRaw : StereoImageComposer.resizeBilinearRGB(rRGBRaw, sw: rw, sh: rh, dw: lw, dh: lh)
                            return (lRGB, rRGB, lw, lh)
                        }
                    }
                }
                return nil
            }

            // MPO: 2フレーム以上あれば index 0 (L) / index 1 (R) として読み込み
            if ext == "mpo", count >= 2,
               let (lRGB, lw, lh) = loadNormalizedRGB(from: source, index: 0),
               let (rRGBRaw, rw, rh) = loadNormalizedRGB(from: source, index: 1) {
                let rRGB = (lw == rw && lh == rh) ? rRGBRaw : StereoImageComposer.resizeBilinearRGB(rRGBRaw, sw: rw, sh: rh, dw: lw, dh: lh)
                return (lRGB, rRGB, lw, lh)
            }
        }

        // MPO フォールバック: JPEG SOI マーカー (FF D8 FF) をスキャンして埋め込み JPEG 2枚を分離抽出
        if ext == "mpo", let data = try? Data(contentsOf: url) {
            var offsets: [Int] = []
            data.withUnsafeBytes { raw in
                guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                let len = data.count
                var i = 0
                while i + 3 < len {
                    if bytes[i] == 0xFF && bytes[i + 1] == 0xD8 && bytes[i + 2] == 0xFF && (bytes[i + 3] == 0xE0 || bytes[i + 3] == 0xE1) {
                        offsets.append(i)
                        i += 4
                        continue
                    }
                    i += 1
                }
            }
            if offsets.count >= 2 {
                let dataL = data.subdata(in: offsets[0]..<offsets[1])
                let dataR = data.subdata(in: offsets[1]..<data.count)
                if let srcL = CGImageSourceCreateWithData(dataL as CFData, nil),
                   let srcR = CGImageSourceCreateWithData(dataR as CFData, nil),
                   let (lRGB, lw, lh) = loadNormalizedRGB(from: srcL, index: 0),
                   let (rRGBRaw, rw, rh) = loadNormalizedRGB(from: srcR, index: 0) {
                    let rRGB = (lw == rw && lh == rh) ? rRGBRaw : StereoImageComposer.resizeBilinearRGB(rRGBRaw, sw: rw, sh: rh, dw: lw, dh: lh)
                    return (lRGB, rRGB, lw, lh)
                }
            }
        }
        return nil
    }

    static func loadNormalizedRGB(url: URL) -> ([UInt8], Int, Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        return loadNormalizedRGB(from: source, index: 0)
    }

    private static func loadNormalizedRGB(from source: CGImageSource, index: Int) -> ([UInt8], Int, Int)? {
        guard let cgImage = CGImageSourceCreateImageAtIndex(source, index, nil) else {
            return nil
        }

        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let orientation = (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1

        let rawW = cgImage.width, rawH = cgImage.height
        let swapAxes = [5, 6, 7, 8].contains(orientation)
        let w = swapAxes ? rawH : rawW
        let h = swapAxes ? rawW : rawH

        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }

        // EXIF Orientation 補正変換を適用（CGContext 左下原点系）
        var transform = CGAffineTransform.identity
        switch orientation {
        case 2: transform = CGAffineTransform(translationX: CGFloat(w), y: 0).scaledBy(x: -1, y: 1)
        case 3: transform = CGAffineTransform(translationX: CGFloat(w), y: CGFloat(h)).rotated(by: .pi)
        case 4: transform = CGAffineTransform(translationX: 0, y: CGFloat(h)).scaledBy(x: 1, y: -1)
        case 5: transform = CGAffineTransform(translationX: CGFloat(w), y: CGFloat(h)).rotated(by: -.pi / 2).scaledBy(x: 1, y: -1)
        case 6: transform = CGAffineTransform(translationX: 0, y: CGFloat(h)).rotated(by: -.pi / 2)
        case 7: transform = CGAffineTransform(translationX: 0, y: 0).rotated(by: .pi / 2).scaledBy(x: 1, y: -1)
        case 8: transform = CGAffineTransform(translationX: CGFloat(w), y: 0).rotated(by: .pi / 2)
        default: break
        }
        ctx.concatenate(transform)
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: rawW, height: rawH))

        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            rgb[i * 3] = rgba[i * 4]
            rgb[i * 3 + 1] = rgba[i * 4 + 1]
            rgb[i * 3 + 2] = rgba[i * 4 + 2]
        }
        return (rgb, w, h)
    }

    static func makeCGImage(from rgb: [UInt8], width: Int, height: Int) -> CGImage? {
        let count = width * height
        guard rgb.count >= count * 3 else { return nil }
        var rgba = [UInt8](repeating: 255, count: count * 4)
        rgb.withUnsafeBufferPointer { sPtr in
            rgba.withUnsafeMutableBufferPointer { dPtr in
                guard let s = sPtr.baseAddress, let d = dPtr.baseAddress else { return }
                for i in 0..<count {
                    let si = i * 3
                    let di = i * 4
                    d[di] = s[si]
                    d[di + 1] = s[si + 1]
                    d[di + 2] = s[si + 2]
                }
            }
        }
        guard let cfData = CFDataCreate(kCFAllocatorDefault, rgba, rgba.count),
              let provider = CGDataProvider(data: cfData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    static func makeNSImage(from rgb: [UInt8], width: Int, height: Int) -> NSImage? {
        guard let cg = makeCGImage(from: rgb, width: width, height: height) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: width, height: height))
    }

    static func makeCGImageFromRGBA(_ rgba: [UInt8], width: Int, height: Int, hasAlpha: Bool) -> CGImage? {
        guard let cfData = CFDataCreate(kCFAllocatorDefault, rgba, rgba.count),
              let provider = CGDataProvider(data: cfData) else { return nil }
        let alphaInfo = hasAlpha ? CGImageAlphaInfo.last : CGImageAlphaInfo.noneSkipLast
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: alphaInfo.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    static func makeNSImageFromRGBA(_ rgba: [UInt8], width: Int, height: Int, hasAlpha: Bool) -> NSImage? {
        guard let cg = makeCGImageFromRGBA(rgba, width: width, height: height, hasAlpha: hasAlpha) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: width, height: height))
    }

    /// OCR 抽出テキストおよび AI 構造化アーカイブメタデータ（任意）から書き出し画像用の EXIF / IPTC / TIFF メタデータ辞書を構築する。
    /// - 既存の手動台紙タイトル／キャプション（`cardConfig`）がある場合は上書きせず保護する。
    /// - `IPTC ObjectName` には `titleOriginal`（原文）を主軸として格納し、`titleJa`（2B 訳揺れあり）で上書きしない。
    /// - `IPTC DateCreated` は `circa == false` かつ単一確定年（`1840...1960`）の場合のみ `YYYY0101` で記録し、`circa == true` 時は記録せずキャプション補足（`c. YYYY`）に留める。
    static func buildImageMetadataProperties(
        baseProps: [CFString: Any] = [:],
        cardConfig: StereoCardMountConfig?,
        archivalMetadata: VersoArchivalMetadata? = nil
    ) -> [CFString: Any] {
        var props = baseProps
        let caption = cardConfig?.bottomCaption.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let leftMargin = cardConfig?.leftMarginText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rightMargin = cardConfig?.rightMarginText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cardCaption = caption

        let titleOrig = archivalMetadata?.titleOriginal?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let titleJa = archivalMetadata?.titleJa?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let summaryJa = archivalMetadata?.captionSummaryJa?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // 日付情報: 確定単一年（circa == false かつ 1840...1960）のみ IPTC DateCreated (YYYY0101) および EXIF DateTimeOriginal (YYYY:01:01 00:00:00) を記録
        var exactIPTCDateCreated: String? = nil
        var exactExifDateTimeOriginal: String? = nil
        var dateNoteForCaption: String? = nil
        if let dr = archivalMetadata?.dateRange {
            let validRange = ArchivalOCRMetadataDecoder.validPhotoYearRange
            let startValid = dr.startYear.flatMap { validRange.contains($0) ? $0 : nil }
            let endValid = dr.endYear.flatMap { validRange.contains($0) ? $0 : nil }

            if !dr.circa, let y = startValid, (endValid == nil || endValid == y) {
                exactIPTCDateCreated = String(format: "%04d0101", y)
                exactExifDateTimeOriginal = String(format: "%04d:01:01 00:00:00", y)
            } else if let s = startValid, let e = endValid, s != e {
                dateNoteForCaption = dr.circa ? "c. \(s)–\(e)" : "\(s)–\(e)"
            } else if let y = startValid ?? endValid {
                dateNoteForCaption = dr.circa ? "c. \(y)" : "\(y)"
            }
        }

        // CaptionAbstract / ImageDescription: 既存手動キャプションがあれば上書きせずそのまま保護する
        let fullCaption: String
        if !cardCaption.isEmpty {
            fullCaption = cardCaption
        } else {
            var aiCaptionParts: [String] = []
            func appendUnique(_ piece: String) {
                let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                let norm = trimmed.lowercased()
                if !aiCaptionParts.contains(where: { $0.lowercased() == norm }) {
                    aiCaptionParts.append(trimmed)
                }
            }
            appendUnique(titleOrig)
            appendUnique(summaryJa)
            if titleJa != summaryJa {
                appendUnique(titleJa)
            }
            if let dateNote = dateNoteForCaption {
                appendUnique(dateNote)
            }
            fullCaption = aiCaptionParts.joined(separator: " / ")
        }

        // ObjectName: 原文 titleOriginal を主軸にし、2B の訳揺れがある titleJa で上書きしない
        let objectName = !titleOrig.isEmpty ? titleOrig : ""

        let cardCredit = [leftMargin, rightMargin].filter { !$0.isEmpty }.joined(separator: " | ")
        let aiCredit = archivalMetadata?.publisher?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let creditText = !cardCredit.isEmpty ? cardCredit : aiCredit

        var commentParts: [String] = []
        if !fullCaption.isEmpty { commentParts.append(fullCaption) }
        if !creditText.isEmpty { commentParts.append(creditText) }
        if !summaryJa.isEmpty && !fullCaption.contains(summaryJa) {
            commentParts.append(summaryJa)
        }
        if let dateNote = dateNoteForCaption, !fullCaption.contains(dateNote) {
            commentParts.append(dateNote)
        }
        let userComment = commentParts.joined(separator: " — ")

        // Keywords: 既存キーワードがあれば保持しつつ、subjects をノイズ除外・重複排除してマージ
        var iptc = props[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:]
        var mergedKeywords: [String] = []
        var seenKeywords = Set<String>()
        func appendKeyword(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2 else { return }
            let hasSubstantiveChar = trimmed.unicodeScalars.contains {
                CharacterSet.alphanumerics.contains($0)
                    || (0x3040...0x30FF).contains($0.value)
                    || (0x4E00...0x9FFF).contains($0.value)
            }
            guard hasSubstantiveChar else { return }
            let key = trimmed.lowercased()
            if seenKeywords.insert(key).inserted {
                mergedKeywords.append(trimmed)
            }
        }
        if let existingArr = iptc[kCGImagePropertyIPTCKeywords] as? [String] {
            existingArr.forEach(appendKeyword)
        } else if let existingSingle = iptc[kCGImagePropertyIPTCKeywords] as? String {
            appendKeyword(existingSingle)
        }
        if let subjects = archivalMetadata?.subjects {
            subjects.forEach(appendKeyword)
        }

        let location = archivalMetadata?.locationOriginal?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawISO = archivalMetadata?.countryISO?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        let countryISO: String = {
            let isTwoUpperASCII = rawISO.count == 2 && rawISO.unicodeScalars.allSatisfy { $0.value >= 65 && $0.value <= 90 }
            return isTwoUpperASCII ? rawISO : ""
        }()

        let hasAnyPayload = !userComment.isEmpty
            || !objectName.isEmpty
            || !mergedKeywords.isEmpty
            || !location.isEmpty
            || !countryISO.isEmpty
            || exactIPTCDateCreated != nil

        guard hasAnyPayload else {
            return props
        }

        var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        if !fullCaption.isEmpty, (tiff[kCGImagePropertyTIFFImageDescription] as? String)?.isEmpty ?? true {
            tiff[kCGImagePropertyTIFFImageDescription] = fullCaption
        }
        tiff[kCGImagePropertyTIFFSoftware] = "ViewStereo"
        props[kCGImagePropertyTIFFDictionary] = tiff

        if !objectName.isEmpty, (iptc[kCGImagePropertyIPTCObjectName] as? String)?.isEmpty ?? true {
            iptc[kCGImagePropertyIPTCObjectName] = objectName
        }
        if !fullCaption.isEmpty, (iptc[kCGImagePropertyIPTCCaptionAbstract] as? String)?.isEmpty ?? true {
            iptc[kCGImagePropertyIPTCCaptionAbstract] = fullCaption
        }
        if !creditText.isEmpty {
            if (iptc[kCGImagePropertyIPTCCredit] as? String)?.isEmpty ?? true {
                iptc[kCGImagePropertyIPTCCredit] = creditText
            }
            if (iptc[kCGImagePropertyIPTCSource] as? String)?.isEmpty ?? true {
                iptc[kCGImagePropertyIPTCSource] = creditText
            }
        }
        if !mergedKeywords.isEmpty {
            iptc[kCGImagePropertyIPTCKeywords] = mergedKeywords
        }
        if !location.isEmpty, (iptc[kCGImagePropertyIPTCSubLocation] as? String)?.isEmpty ?? true {
            iptc[kCGImagePropertyIPTCSubLocation] = location
        }
        if !countryISO.isEmpty, (iptc[kCGImagePropertyIPTCCountryPrimaryLocationCode] as? String)?.isEmpty ?? true {
            iptc[kCGImagePropertyIPTCCountryPrimaryLocationCode] = countryISO
        }
        if let dateCreated = exactIPTCDateCreated, (iptc[kCGImagePropertyIPTCDateCreated] as? String)?.isEmpty ?? true {
            iptc[kCGImagePropertyIPTCDateCreated] = dateCreated
        }
        props[kCGImagePropertyIPTCDictionary] = iptc

        if !userComment.isEmpty || exactExifDateTimeOriginal != nil {
            var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            if !userComment.isEmpty, (exif[kCGImagePropertyExifUserComment] as? String)?.isEmpty ?? true {
                exif[kCGImagePropertyExifUserComment] = userComment
            }
            if let exifDate = exactExifDateTimeOriginal, (exif[kCGImagePropertyExifDateTimeOriginal] as? String)?.isEmpty ?? true {
                exif[kCGImagePropertyExifDateTimeOriginal] = exifDate
            }
            props[kCGImagePropertyExifDictionary] = exif
        }

        return props
    }

    @discardableResult
    static func saveRGBABuffer(
        _ rgba: [UInt8],
        width: Int,
        height: Int,
        to url: URL,
        hasAlpha: Bool,
        cardConfig: StereoCardMountConfig? = nil,
        archivalMetadata: VersoArchivalMetadata? = nil
    ) -> Bool {
        guard let cg = makeCGImageFromRGBA(rgba, width: width, height: height, hasAlpha: hasAlpha),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return false
        }
        let props = buildImageMetadataProperties(cardConfig: cardConfig, archivalMetadata: archivalMetadata)
        CGImageDestinationAddImage(dest, cg, props.isEmpty ? nil : (props as CFDictionary))
        return CGImageDestinationFinalize(dest)
    }

    @discardableResult
    static func saveRGBA(
        _ rgb: [UInt8],
        width: Int,
        height: Int,
        to url: URL,
        transparentCorners: Bool,
        isSBS: Bool = false,
        cardConfig: StereoCardMountConfig? = nil,
        archivalMetadata: VersoArchivalMetadata? = nil
    ) -> Bool {
        let rgba = StereoImageComposer.convertToRGBA(from: rgb, width: width, height: height, transparentCorners: transparentCorners, isSBS: isSBS)
        return saveRGBABuffer(
            rgba,
            width: width,
            height: height,
            to: url,
            hasAlpha: transparentCorners,
            cardConfig: cardConfig,
            archivalMetadata: archivalMetadata
        )
    }

    @discardableResult
    static func saveRGB(
        _ rgb: [UInt8],
        width: Int,
        height: Int,
        to url: URL,
        type: UTType,
        cardConfig: StereoCardMountConfig? = nil,
        archivalMetadata: VersoArchivalMetadata? = nil
    ) -> Bool {
        guard let cg = makeCGImage(from: rgb, width: width, height: height),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            return false
        }
        let baseProps: [CFString: Any] = (type == .jpeg) ? [kCGImageDestinationLossyCompressionQuality: 0.95] : [:]
        let props = buildImageMetadataProperties(
            baseProps: baseProps,
            cardConfig: cardConfig,
            archivalMetadata: archivalMetadata
        )
        CGImageDestinationAddImage(dest, cg, props.isEmpty ? nil : (props as CFDictionary))
        return CGImageDestinationFinalize(dest)
    }

    static func saveSpatialHEIC(
        left: [UInt8],
        right: [UInt8],
        width: Int,
        height: Int,
        to url: URL,
        cardConfig: StereoCardMountConfig? = nil,
        archivalMetadata: VersoArchivalMetadata? = nil
    ) -> Bool {
        guard let cgL = makeCGImage(from: left, width: width, height: height),
              let cgR = makeCGImage(from: right, width: width, height: height) else {
            return false
        }
        let metadataProps = buildImageMetadataProperties(
            baseProps: [:],
            cardConfig: cardConfig,
            archivalMetadata: archivalMetadata
        )
        return SpatialPhotoExporter.export(
            leftImage: cgL,
            rightImage: cgR,
            to: url,
            fovHorizontalDegrees: 60.0,
            baselineMM: 63.0,
            disparityAdjustment: 0.0,
            projectionKind: .rectilinear,
            additionalMetadata: metadataProps.isEmpty ? nil : metadataProps
        )
    }

    static func encodeJPEGData(
        from rgb: [UInt8],
        width: Int,
        height: Int,
        quality: Double = 0.95,
        cardConfig: StereoCardMountConfig? = nil,
        archivalMetadata: VersoArchivalMetadata? = nil
    ) -> Data? {
        guard let cg = makeCGImage(from: rgb, width: width, height: height) else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let props = buildImageMetadataProperties(
            baseProps: [kCGImageDestinationLossyCompressionQuality: quality],
            cardConfig: cardConfig,
            archivalMetadata: archivalMetadata
        )
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// CIPA DC-007 準拠 MPF (APP2) ヘッダ付き MPO ファイルを書き出す
    static func saveMPO(
        left: [UInt8],
        right: [UInt8],
        width: Int,
        height: Int,
        to url: URL,
        cardConfig: StereoCardMountConfig? = nil,
        archivalMetadata: VersoArchivalMetadata? = nil
    ) -> Bool {
        guard let jpg1 = encodeJPEGData(
                from: left,
                width: width,
                height: height,
                cardConfig: cardConfig,
                archivalMetadata: archivalMetadata
              ),
              let jpg2 = encodeJPEGData(
                from: right,
                width: width,
                height: height,
                cardConfig: nil,
                archivalMetadata: nil
              ),
              jpg1.count > 2, jpg1[0] == 0xFF, jpg1[1] == 0xD8 else {
            return false
        }

        // MPF APP2 ペイロード: "MPF\0" (4B) + TIFF Header (8B) + IFD (2 + 3*12 + 4 = 42B) + 2*MPEntry (32B) = 86B
        let app2PayloadSize = 86
        let app2SegmentSize = 2 + 2 + app2PayloadSize // FF E2 + len(2B) + payload = 90B
        let img1TotalSize = jpg1.count + app2SegmentSize
        // MPF TIFF Header 開始位置 ("MM") は先頭 SOI(2B) + FF E2(2B) + len(2B) + "MPF\0"(4B) = 10B
        let mpfBaseOffset = 10
        let img2DataOffset = UInt32(img1TotalSize - mpfBaseOffset)

        var app2 = Data()
        func appendU16(_ v: UInt16) {
            app2.append(UInt8((v >> 8) & 0xFF))
            app2.append(UInt8(v & 0xFF))
        }
        func appendU32(_ v: UInt32) {
            app2.append(UInt8((v >> 24) & 0xFF))
            app2.append(UInt8((v >> 16) & 0xFF))
            app2.append(UInt8((v >> 8) & 0xFF))
            app2.append(UInt8(v & 0xFF))
        }

        // APP2 マーカー & 長さ
        app2.append(contentsOf: [0xFF, 0xE2])
        appendU16(UInt16(2 + app2PayloadSize))
        // "MPF\0"
        app2.append(contentsOf: [0x4D, 0x50, 0x46, 0x00])
        // TIFF Header (Big-Endian "MM", 42, IFD offset = 8)
        app2.append(contentsOf: [0x4D, 0x4D, 0x00, 0x2A])
        appendU32(8)
        // MP Index IFD (3 entries)
        appendU16(3)
        // Entry 1: MPFVersion (0xB000, UNDEFINED=7, count=4, "0100")
        appendU16(0xB000); appendU16(7); appendU32(4); app2.append(contentsOf: [0x30, 0x31, 0x30, 0x30])
        // Entry 2: NumberOfImages (0xB001, LONG=4, count=1, value=2)
        appendU16(0xB001); appendU16(4); appendU32(1); appendU32(2)
        // Entry 3: MPEntry (0xB002, UNDEFINED=7, count=32, offset=50)
        appendU16(0xB002); appendU16(7); appendU32(32); appendU32(50)
        // Next IFD Offset = 0
        appendU32(0)

        // MP Entry 1 (Left: Representative + Multi-Frame Disparity + JPEG)
        appendU32(0x20030002)
        appendU32(UInt32(img1TotalSize))
        appendU32(0)
        appendU32(0)

        // MP Entry 2 (Right: Multi-Frame Disparity + JPEG)
        appendU32(0x00030002)
        appendU32(UInt32(jpg2.count))
        appendU32(img2DataOffset)
        appendU32(0)

        var mpoData = Data(capacity: img1TotalSize + jpg2.count)
        mpoData.append(jpg1.prefix(2))
        mpoData.append(app2)
        mpoData.append(jpg1.dropFirst(2))
        mpoData.append(jpg2)

        do {
            try mpoData.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
