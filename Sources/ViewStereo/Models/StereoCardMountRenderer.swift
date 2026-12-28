import AppKit
import CoreGraphics
import CoreML
import CoreText
import Foundation
import StereoCore
import StereoStudioCore
import Vision

// MARK: - 19世紀ステレオカード（Stereoview Card）仕様定義（レポート準拠）

/// 台紙（マウント）の年代・様式プリセット
enum StereoCardMountPreset: String, CaseIterable, Identifiable, Sendable {
    case autoSampleColor = "Auto Sample Source Color"
    case keystoneDark    = "1900s Keystone Dark"
    case classicBuff     = "1880s Classic Buff"
    case vividTerracotta = "1870s Cabinet Terracotta"
    case victorianGreen  = "1870s Victorian Green"
    case chromeYellow    = "1860s Chrome Yellow"
    case earlyIvory      = "1850s Early Ivory"

    var id: String { rawValue }

    /// プリセットの標準台紙RGBカラー
    var baseRGB: (r: UInt8, g: UInt8, b: UInt8) {
        switch self {
        case .autoSampleColor:
            return (54, 56, 58) // サンプルがない場合のフォールバック（Keystone Dark）
        case .keystoneDark:
            return (52, 54, 57)   // チャコール・スレートグレー（1890s–1920s Keystone / Underwood）
        case .classicBuff:
            return (207, 182, 144) // バフ・黄褐色（1880s–1890s）
        case .vividTerracotta:
            return (208, 102, 64)  // テラコッタオレンジ（1870s）
        case .victorianGreen:
            return (52, 92, 70)    // フォレストグリーン（1870s）
        case .chromeYellow:
            return (232, 184, 56)  // カナリア〜クロームイエロー（1860s）
        case .earlyIvory:
            return (242, 237, 226) // アイボリー・ブリストル紙（1850s）
        }
    }

    /// 1870年代バイカラー（裏面色が縁にわずかに覗く仕様）のエッジ色
    var bicolorEdgeRGB: (r: UInt8, g: UInt8, b: UInt8)? {
        switch self {
        case .vividTerracotta:
            return (226, 200, 214) // 裏面ペールラベンダー／ピンク
        case .victorianGreen:
            return (212, 182, 110) // ゴールド／バフ縁
        default:
            return nil
        }
    }

    /// 曲面マウント（1879年以降の水平方向湾曲シェーディング）の有無
    var hasCurvedMountShading: Bool {
        switch self {
        case .keystoneDark, .classicBuff, .autoSampleColor:
            return true
        case .vividTerracotta, .victorianGreen, .chromeYellow:
            return true
        case .earlyIvory:
            return false
        }
    }

    /// 台紙の四隅が角丸（1868年以降）か直角（1850s〜1860s前半）か
    var hasRoundedMountCorners: Bool {
        switch self {
        case .earlyIvory:
            return false
        default:
            return true
        }
    }

    /// プリセットに応じた標準の印画カット形状
    var defaultPrintCutStyle: StereoCardPrintCutStyle {
        switch self {
        case .chromeYellow, .vividTerracotta, .victorianGreen, .keystoneDark, .autoSampleColor:
            return .archTop
        case .classicBuff:
            return .roundedCorners
        case .earlyIvory:
            return .square
        }
    }

    /// プリセットに応じた左右プリント間の隙間有無
    var defaultHasCenterGap: Bool {
        switch self {
        case .earlyIvory, .chromeYellow:
            return true // 1850s–1860s は中央に 2〜4mm の台紙隙間あり
        default:
            return false // 1870s 以降は密着
        }
    }
}

/// 台紙のサイズ規格（横幅 7.0 インチ基準）
enum StereoCardSizeSpec: String, CaseIterable, Identifiable, Sendable {
    case standard = "Standard (7 × 3.5 in)"
    case cabinet  = "Cabinet (7 × 4.0 in)"
    case imperial = "Imperial (7 × 4.5 in)"

    var id: String { rawValue }

    var heightInches: Double {
        switch self {
        case .standard: return 3.5
        case .cabinet:  return 4.0
        case .imperial: return 4.5
        }
    }

    var aspectRatio: Double {
        7.0 / heightInches
    }
}

/// 印画（プリント）のカット形状
enum StereoCardPrintCutStyle: String, CaseIterable, Identifiable, Sendable {
    case autoFromPreset = "Auto (Match Era)"
    case archTop        = "Arched Top"
    case roundedCorners = "Rounded Corners"
    case square         = "Square"

    var id: String { rawValue }
}

/// 左右プリント間の境界スタイル
enum StereoCardCenterGapStyle: String, CaseIterable, Identifiable, Sendable {
    case autoFromPreset = "Auto"
    case joined         = "Joined (Seamless)"
    case separated      = "Separated (3mm)"

    var id: String { rawValue }
}

/// 台紙テキスト・クレジットの再現モード
enum StereoCardTextMode: String, CaseIterable, Identifiable, Sendable {
    case bottomDigest       = "Bottom Digest (AI / OCR)"
    case classicLetterpress = "Classic 3-Side Letterpress"
    case none               = "No Text"

    var id: String { rawValue }

    /// 旧バージョン（v0.6.0 以前）の保存値を含む後方互換デコード
    static func fromPersistedRaw(_ raw: String) -> StereoCardTextMode {
        if let exact = StereoCardTextMode(rawValue: raw) {
            return exact
        }
        switch raw {
        case "Letterpress (Auto OCR)", "OCR Auto":
            return .bottomDigest
        case "Letterpress (Manual)":
            return .classicLetterpress
        case "None", "No Text":
            return .none
        default:
            return .bottomDigest
        }
    }
}

/// 下部ダイジェストの言語モード
enum CardDigestLanguage: String, CaseIterable, Identifiable, Sendable {
    case originalOnly        = "Original"
    case japaneseOnly        = "Japanese"
    case originalAndJapanese = "Original + Japanese"

    var id: String { rawValue }

    var localizationKey: String {
        switch self {
        case .originalOnly:        return "card_digest_lang_original"
        case .japaneseOnly:        return "card_digest_lang_japanese"
        case .originalAndJapanese: return "card_digest_lang_both"
        }
    }

    /// OS / アプリ起動言語に基づく初期デフォルト言語
    /// - 日本語起動 (`ja*`) → `.originalAndJapanese`
    /// - その他言語 → `.originalOnly`
    static func defaultForLaunchLanguage(
        preferredLocalizations: [String] = Bundle.main.preferredLocalizations,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> CardDigestLanguage {
        if let firstLoc = preferredLocalizations.first?.lowercased(), !firstLoc.isEmpty {
            return firstLoc.hasPrefix("ja") ? .originalAndJapanese : .originalOnly
        }
        if let firstLang = preferredLanguages.first?.lowercased(), !firstLang.isEmpty {
            return firstLang.hasPrefix("ja") ? .originalAndJapanese : .originalOnly
        }
        return .originalOnly
    }
}

/// 下部ダイジェストの単一解決ヘルパー（プレビュー・静止画書き出し・バッチ書き出しで 100% 共有）
enum StereoCardDigestResolver {
    struct ResolvedDigest: Equatable, Sendable {
        let primaryLine: String
        let secondaryLine: String

        var isEmpty: Bool {
            primaryLine.isEmpty && secondaryLine.isEmpty
        }
    }

    static func resolve(
        language: CardDigestLanguage,
        manualPrimary: String?,
        manualSecondary: String?,
        archivalMetadataOverride: VersoArchivalMetadata?,
        archivalLLMCache: ArchivalLLMCacheRecord?,
        frontBottomCaption: String,
        frontLeftMargin: String,
        useFilenameAsCaption: Bool,
        sourceFilename: String
    ) -> ResolvedDigest {
        let auto = resolveAuto(
            language: language,
            archivalMetadataOverride: archivalMetadataOverride,
            archivalLLMCache: archivalLLMCache,
            frontBottomCaption: frontBottomCaption,
            frontLeftMargin: frontLeftMargin,
            useFilenameAsCaption: useFilenameAsCaption,
            sourceFilename: sourceFilename
        )
        let manualP = trimmed(manualPrimary)
        let manualS = trimmed(manualSecondary)
        return ResolvedDigest(
            primaryLine: manualP.isEmpty ? auto.primaryLine : manualP,
            secondaryLine: manualS.isEmpty ? auto.secondaryLine : manualS
        )
    }

    static func resolveAuto(
        language: CardDigestLanguage,
        archivalMetadataOverride: VersoArchivalMetadata?,
        archivalLLMCache: ArchivalLLMCacheRecord?,
        frontBottomCaption: String,
        frontLeftMargin: String,
        useFilenameAsCaption: Bool,
        sourceFilename: String
    ) -> ResolvedDigest {
        let meta = archivalMetadataOverride ?? archivalLLMCache?.metadata
        let ocrBottom = trimmed(frontBottomCaption)
        let ocrLeftShort = extractShortLeftMarginPhrase(frontLeftMargin)

        if let meta, hasUsableMetadata(meta) {
            let titleOrig = trimmed(meta.titleOriginal)
            let titleJa = trimmed(meta.titleJa)
            let publisher = trimmed(meta.publisher?.name)
            let seriesName = trimmed(meta.seriesName)
            let locationDate = formatLocationAndDate(
                location: trimmed(meta.locationOriginal),
                dateRange: formatDateRange(meta.dateRange)
            )

            let primary: String
            var secondaryParts: [String] = []

            switch language {
            case .originalAndJapanese:
                primary = !titleOrig.isEmpty ? titleOrig : (!ocrBottom.isEmpty ? ocrBottom : titleJa)
                if !titleJa.isEmpty && !isSubstantiallySame(titleJa, primary) {
                    secondaryParts.append(titleJa)
                }
                appendUnique(&secondaryParts, publisher, avoiding: primary)
                appendUnique(&secondaryParts, locationDate, avoiding: primary)
                if secondaryParts.isEmpty {
                    appendUnique(&secondaryParts, seriesName, avoiding: primary)
                }

            case .originalOnly:
                primary = !titleOrig.isEmpty ? titleOrig : ocrBottom
                appendUnique(&secondaryParts, publisher, avoiding: primary)
                appendUnique(&secondaryParts, seriesName, avoiding: primary)
                appendUnique(&secondaryParts, locationDate, avoiding: primary)

            case .japaneseOnly:
                primary = !titleJa.isEmpty ? titleJa : (!titleOrig.isEmpty ? titleOrig : ocrBottom)
                appendUnique(&secondaryParts, publisher, avoiding: primary)
                appendUnique(&secondaryParts, locationDate, avoiding: primary)
                if secondaryParts.isEmpty {
                    appendUnique(&secondaryParts, seriesName, avoiding: primary)
                }
            }

            if !primary.isEmpty || !secondaryParts.isEmpty {
                return ResolvedDigest(
                    primaryLine: primary,
                    secondaryLine: secondaryParts.joined(separator: " · ")
                )
            }
        }

        // 4. 表面 OCR フォールバック（右マージンの長文宣伝文は入れない）
        if !ocrBottom.isEmpty || !ocrLeftShort.isEmpty {
            let primary = !ocrBottom.isEmpty ? ocrBottom : ocrLeftShort
            let secondary = (!ocrBottom.isEmpty && !ocrLeftShort.isEmpty && !isSubstantiallySame(ocrLeftShort, ocrBottom))
                ? ocrLeftShort
                : ""
            return ResolvedDigest(primaryLine: primary, secondaryLine: secondary)
        }

        // 5. ファイル名フォールバック
        if useFilenameAsCaption {
            let stem = trimmed((sourceFilename as NSString).deletingPathExtension)
            if !stem.isEmpty {
                return ResolvedDigest(primaryLine: stem, secondaryLine: "")
            }
        }

        return ResolvedDigest(primaryLine: "", secondaryLine: "")
    }

    private static func trimmed(_ value: String?) -> String {
        guard let value else { return "" }
        return value
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func hasUsableMetadata(_ meta: VersoArchivalMetadata) -> Bool {
        return !trimmed(meta.titleOriginal).isEmpty
            || !trimmed(meta.titleJa).isEmpty
            || !trimmed(meta.publisher?.name).isEmpty
            || !trimmed(meta.seriesName).isEmpty
            || !trimmed(meta.locationOriginal).isEmpty
            || !formatDateRange(meta.dateRange).isEmpty
    }

    private static func formatDateRange(_ range: VersoArchivalMetadata.DateRange?) -> String {
        guard let range else { return "" }
        let prefix = range.circa ? "c. " : ""
        switch (range.startYear, range.endYear) {
        case let (s?, e?):
            if s == e {
                return "\(prefix)\(s)"
            }
            if s % 10 == 0 && e == s + 9 {
                return "\(prefix)\(s)s"
            }
            return "\(prefix)\(s)–\(e)"
        case let (s?, nil):
            return "\(prefix)\(s)"
        case let (nil, e?):
            return "\(prefix)\(e)"
        case (nil, nil):
            return ""
        }
    }

    private static func formatLocationAndDate(location: String, dateRange: String) -> String {
        if !location.isEmpty && !dateRange.isEmpty {
            return "\(location), \(dateRange)"
        }
        return !location.isEmpty ? location : dateRange
    }

    private static func isSubstantiallySame(_ a: String, _ b: String) -> Bool {
        let normA = a.lowercased().filter { $0.isLetter || $0.isNumber }
        let normB = b.lowercased().filter { $0.isLetter || $0.isNumber }
        guard !normA.isEmpty, !normB.isEmpty else { return false }
        return normA == normB
    }

    private static func appendUnique(_ parts: inout [String], _ candidate: String, avoiding primary: String) {
        guard !candidate.isEmpty else { return }
        if isSubstantiallySame(candidate, primary) { return }
        if parts.contains(where: { isSubstantiallySame($0, candidate) }) { return }
        parts.append(candidate)
    }

    static func extractShortLeftMarginPhrase(_ rawLeftMargin: String) -> String {
        let components = rawLeftMargin
            .components(separatedBy: CharacterSet(charactersIn: "/\n;"))
            .map { trimmed($0) }
            .filter { !$0.isEmpty }
        guard let first = components.first else { return "" }
        if first.count <= 48 {
            return first
        }
        let prefix = String(first.prefix(47)).trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix + "…"
    }
}

/// ステレオカード合成の設定一式
struct StereoCardMountConfig: Equatable, Sendable {
    var preset: StereoCardMountPreset = .autoSampleColor
    var sizeSpec: StereoCardSizeSpec = .standard
    var printCutStyle: StereoCardPrintCutStyle = .autoFromPreset
    var centerGapStyle: StereoCardCenterGapStyle = .autoFromPreset
    var textMode: StereoCardTextMode = .bottomDigest
    var digestLanguage: CardDigestLanguage = CardDigestLanguage.defaultForLaunchLanguage()
    var digestPrimaryText: String = ""
    var digestSecondaryText: String = ""
    var bottomCaption: String = ""
    var leftMarginText: String = ""
    var rightMarginText: String = ""
    var useFilenameAsCaption: Bool = false
    var sourceFilename: String = ""
    var preservedArchFromAI: Bool = false
    var uniformSlotFill: Bool = false

    /// 印字すべきテキスト（ダイジェストまたはクラシック 3 面活版）が存在するかどうか
    var hasPrintableText: Bool {
        switch textMode {
        case .none:
            return false
        case .bottomDigest:
            let p = digestPrimaryText.trimmingCharacters(in: .whitespacesAndNewlines)
            let s = digestSecondaryText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !p.isEmpty || !s.isEmpty { return true }
            let trimmedCap = bottomCaption.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedCap.isEmpty { return true }
            return useFilenameAsCaption && !sourceFilename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .classicLetterpress:
            let trimmedCap = bottomCaption.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasCap = !trimmedCap.isEmpty || (useFilenameAsCaption && !sourceFilename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            let hasLeft = !leftMarginText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasRight = !rightMarginText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return hasCap || hasLeft || hasRight
        }
    }
}

// MARK: - ステレオカード・マウント合成 & 活版タイポグラフィエンジン

enum StereoCardMountRenderer {

    /// キャッシュロード時など `OriginalCardMountContext` 未保持時に台紙色・形状を復元するための軽量ヒント
    struct MountAppearanceHint: Sendable, Equatable {
        let sampledR: UInt8
        let sampledG: UInt8
        let sampledB: UInt8
        let centerGapRatio: Double?
        let archParams: StereoCardSegmenter.ArchShapeParams?

        var sampledCardRGB: (r: UInt8, g: UInt8, b: UInt8) {
            (sampledR, sampledG, sampledB)
        }

        init(
            sampledCardRGB: (r: UInt8, g: UInt8, b: UInt8),
            centerGapRatio: Double? = nil,
            archParams: StereoCardSegmenter.ArchShapeParams? = nil
        ) {
            self.sampledR = sampledCardRGB.r
            self.sampledG = sampledCardRGB.g
            self.sampledB = sampledCardRGB.b
            self.centerGapRatio = centerGapRatio
            self.archParams = archParams
        }

        init(from ctx: StereoCardSegmenter.OriginalCardMountContext) {
            self.sampledR = ctx.sampledCardRGB.r
            self.sampledG = ctx.sampledCardRGB.g
            self.sampledB = ctx.sampledCardRGB.b
            self.centerGapRatio = Double(max(0, ctx.rightBox.x0 - ctx.leftBox.x1)) / Double(max(1, ctx.cardWidth))
            self.archParams = ctx.archParams
        }
    }

    /// 左右の整準済みプリントからステレオカード（台紙付き）RGBA 画像を生成する
    /// - Returns: `(rgba: [UInt8], width: Int, height: Int)`
    static func renderCardRGBA(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        printWidth: Int,
        printHeight: Int,
        config: StereoCardMountConfig,
        mountContext: StereoCardSegmenter.OriginalCardMountContext?,
        mountHint: MountAppearanceHint? = nil,
        transparentOuterCorners: Bool,
        printAlphaMask: [UInt8]? = nil
    ) -> (rgba: [UInt8], width: Int, height: Int) {
        guard printWidth >= 16, printHeight >= 16,
              leftRGB.count >= printWidth * printHeight * 3,
              rightRGB.count >= printWidth * printHeight * 3 else {
            return ([UInt8](repeating: 0, count: 64 * 32 * 4), 64, 32)
        }

        // プロシージャル年代別台紙（または元カード色スポイト台紙）の生成
        return renderProceduralMount(
            leftRGB: leftRGB,
            rightRGB: rightRGB,
            printWidth: printWidth,
            printHeight: printHeight,
            config: config,
            mountContext: mountContext,
            mountHint: mountHint,
            transparentOuterCorners: transparentOuterCorners,
            printAlphaMask: printAlphaMask
        )
    }

    /// RGB 3チャンネル配列として取得（JPEG 書き出し等向け）
    static func renderCardRGB(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        printWidth: Int,
        printHeight: Int,
        config: StereoCardMountConfig,
        mountContext: StereoCardSegmenter.OriginalCardMountContext?,
        mountHint: MountAppearanceHint? = nil,
        backgroundColor: (r: UInt8, g: UInt8, b: UInt8) = (18, 18, 20),
        printAlphaMask: [UInt8]? = nil
    ) -> (rgb: [UInt8], width: Int, height: Int) {
        let (rgba, cw, ch) = renderCardRGBA(
            leftRGB: leftRGB,
            rightRGB: rightRGB,
            printWidth: printWidth,
            printHeight: printHeight,
            config: config,
            mountContext: mountContext,
            mountHint: mountHint,
            transparentOuterCorners: true,
            printAlphaMask: printAlphaMask
        )
        let count = cw * ch
        var rgb = [UInt8](repeating: 0, count: count * 3)
        for i in 0..<count {
            let si = i * 4
            let di = i * 3
            let a = Int(rgba[si + 3])
            if a >= 255 {
                rgb[di]     = rgba[si]
                rgb[di + 1] = rgba[si + 1]
                rgb[di + 2] = rgba[si + 2]
            } else if a <= 0 {
                rgb[di]     = backgroundColor.r
                rgb[di + 1] = backgroundColor.g
                rgb[di + 2] = backgroundColor.b
            } else {
                let invA = 255 - a
                rgb[di]     = UInt8((Int(rgba[si])     * a + Int(backgroundColor.r) * invA + 127) / 255)
                rgb[di + 1] = UInt8((Int(rgba[si + 1]) * a + Int(backgroundColor.g) * invA + 127) / 255)
                rgb[di + 2] = UInt8((Int(rgba[si + 2]) * a + Int(backgroundColor.b) * invA + 127) / 255)
            }
        }
        return (rgb, cw, ch)
    }

    // MARK: - 年代別プロシージャル台紙生成 + 4領域インク転写 / 活版組版印字

    private static func renderProceduralMount(
        leftRGB: [UInt8],
        rightRGB: [UInt8],
        printWidth: Int,
        printHeight: Int,
        config: StereoCardMountConfig,
        mountContext: StereoCardSegmenter.OriginalCardMountContext?,
        mountHint: MountAppearanceHint? = nil,
        transparentOuterCorners: Bool,
        printAlphaMask: [UInt8]? = nil
    ) -> (rgba: [UInt8], width: Int, height: Int) {
        let effectivePreset: StereoCardMountPreset = config.preset
        let baseRGB: (r: UInt8, g: UInt8, b: UInt8)
        if effectivePreset == .autoSampleColor {
            if let ctx = mountContext {
                baseRGB = ctx.sampledCardRGB
            } else if let hint = mountHint {
                baseRGB = hint.sampledCardRGB
            } else {
                baseRGB = effectivePreset.baseRGB
            }
        } else {
            baseRGB = effectivePreset.baseRGB
        }

        // 1. 7インチ物理規格（Keystone 実測黄金比：左右マージン各 0.49"、上マージン 0.095"、下マージン 0.345"）
        let hasGap: Bool
        switch config.centerGapStyle {
        case .autoFromPreset:
            let resolvedGapRatio: Double? = mountContext.map {
                Double(max(0, $0.rightBox.x0 - $0.leftBox.x1)) / Double(max(1, $0.cardWidth))
            } ?? mountHint?.centerGapRatio
            if let gapRatio = resolvedGapRatio {
                // 元カードが月カードのように中央分離のない密着カード（隙間1.5%未満）なら密着を自動選択
                if gapRatio < 0.015 {
                    hasGap = false
                } else {
                    hasGap = effectivePreset.defaultHasCenterGap
                }
            } else {
                hasGap = effectivePreset.defaultHasCenterGap
            }
        case .joined:         hasGap = false
        case .separated:      hasGap = true
        }
        let gapInches = hasGap ? 0.09 : 0.008 // 分離時は約 2.3mm、密着時は 0.2mm
        let sideMarginInches = 0.49
        let singleSlotWidthInches = (7.0 - sideMarginInches * 2.0 - gapInches) * 0.5 // 約 3.00 inch
        let cardHeightInches = config.sizeSpec.heightInches
        let hasText = config.hasPrintableText
        let topMarginInches: Double
        let bottomMarginInches: Double
        if hasText {
            topMarginInches = 0.095
            bottomMarginInches = 0.345
        } else {
            // OCR等で文字がない場合：上下マージンを均等にして垂直軸の中央に配置
            let totalVerticalMargin = 0.095 + 0.345
            topMarginInches = totalVerticalMargin * 0.5
            bottomMarginInches = totalVerticalMargin * 0.5
        }
        let slotHeightInches = cardHeightInches - topMarginInches - bottomMarginInches // Standard 3.5" 時に 3.06 inch

        let ppiFromW = Double(printWidth) / singleSlotWidthInches
        let ppiFromH = Double(printHeight) / slotHeightInches
        let ppi = max(140.0, min(650.0, max(ppiFromW, ppiFromH)))

        let cardW = max(560, Int((7.0 * ppi).rounded()))
        let cardH = max(280, Int((cardHeightInches * ppi).rounded()))

        let sideMarginPx = Int((sideMarginInches * ppi).rounded())
        let topMarginPx = Int((topMarginInches * ppi).rounded())
        let bottomMarginPx = Int((bottomMarginInches * ppi).rounded())
        let gapPx = max(hasGap ? 4 : 1, Int((gapInches * ppi).rounded()))

        let availTotalW = cardW - sideMarginPx * 2 - gapPx
        let slotW = max(32, availTotalW / 2)
        let slotH = max(32, cardH - topMarginPx - bottomMarginPx)

        // SBS表示のアスペクト比・全構図を維持（Aspect Fit）するか、スロット枠に合わせて余白を統一（Aspect Fill）するかを決定
        let printAspect = Double(printWidth) / Double(printHeight)
        let slotAspect = Double(slotW) / Double(slotH)

        let srcCropX: Int
        let srcCropY: Int
        let srcCropW: Int
        let srcCropH: Int
        let dstPrintW: Int
        let dstPrintH: Int

        if config.uniformSlotFill {
            dstPrintW = slotW
            dstPrintH = slotH
            if printAspect > slotAspect {
                srcCropH = printHeight
                srcCropW = max(16, min(printWidth, Int((Double(printHeight) * slotAspect).rounded())))
                srcCropX = (printWidth - srcCropW) / 2
                srcCropY = 0
            } else {
                srcCropW = printWidth
                srcCropH = max(16, min(printHeight, Int((Double(printWidth) / slotAspect).rounded())))
                srcCropX = 0
                srcCropY = (printHeight - srcCropH) / 2
            }
        } else {
            srcCropX = 0
            srcCropY = 0
            srcCropW = printWidth
            srcCropH = printHeight
            if printAspect > slotAspect {
                dstPrintW = slotW
                dstPrintH = max(16, Int((Double(slotW) / printAspect).rounded()))
            } else {
                dstPrintH = slotH
                dstPrintW = max(16, Int((Double(slotH) * printAspect).rounded()))
            }
        }

        let centerX = cardW / 2
        let pasteLX = centerX - gapPx / 2 - dstPrintW
        let pasteRX = centerX + (gapPx + 1) / 2
        let pasteY: Int
        if hasText {
            pasteY = topMarginPx + max(0, (slotH - dstPrintH) / 2)
        } else {
            pasteY = max(0, (cardH - dstPrintH) / 2)
        }

        // 2. 台紙ベース（カラー + 曲面マウント陰影 + 紙質グレイン + 1870sバイカラーベベル）の生成
        var canvasRGB = generateMountBoardSurface(
            width: cardW,
            height: cardH,
            baseRGB: baseRGB,
            curvedShading: effectivePreset.hasCurvedMountShading,
            bicolorEdge: effectivePreset.bicolorEdgeRGB
        )

        // 3. 左右プリントの変倍 & 実輪郭（または指定カット）貼付合成
        let croppedL = (srcCropW == printWidth && srcCropH == printHeight)
            ? leftRGB
            : cropRectRGB(leftRGB, sw: printWidth, sh: printHeight, x0: srcCropX, y0: srcCropY, cw: srcCropW, ch: srcCropH)
        let croppedR = (srcCropW == printWidth && srcCropH == printHeight)
            ? rightRGB
            : cropRectRGB(rightRGB, sw: printWidth, sh: printHeight, x0: srcCropX, y0: srcCropY, cw: srcCropW, ch: srcCropH)
        let scaledL = resizeBilinearRGB(croppedL, sw: srcCropW, sh: srcCropH, dw: dstPrintW, dh: dstPrintH)
        let scaledR = resizeBilinearRGB(croppedR, sw: srcCropW, sh: srcCropH, dw: dstPrintW, dh: dstPrintH)
        let scaledAlphaMask: [UInt8]? = (printAlphaMask.flatMap { mask in
            guard mask.count >= printWidth * printHeight else { return nil }
            let croppedMask = (srcCropW == printWidth && srcCropH == printHeight)
                ? mask
                : cropRectMask8(mask, sw: printWidth, sh: printHeight, x0: srcCropX, y0: srcCropY, cw: srcCropW, ch: srcCropH)
            return resizeBilinearMask8(croppedMask, sw: srcCropW, sh: srcCropH, dw: dstPrintW, dh: dstPrintH)
        })
        let combineWithParametric = (config.printCutStyle != .autoFromPreset)

        let hasPreservedOriginalMask = (mountContext != nil || mountHint != nil) && (config.preservedArchFromAI || scaledAlphaMask != nil)
        let cutStyle: StereoCardPrintCutStyle
        if config.printCutStyle == .autoFromPreset {
            if effectivePreset == .autoSampleColor && !hasPreservedOriginalMask {
                // 元カードの色を継承モードで元枠がない（2D写真・通常SBS・矩形クロップ等）場合はスクエア（直角）
                cutStyle = .square
            } else {
                cutStyle = effectivePreset.defaultPrintCutStyle
            }
        } else {
            cutStyle = config.printCutStyle
        }
        let useAIArch = (config.printCutStyle == .autoFromPreset) && hasPreservedOriginalMask
        let archParams = resolveArchParams(
            cutStyle: cutStyle,
            aiArchParams: mountContext?.archParams ?? mountHint?.archParams,
            useAIArch: useAIArch
        )

        pastePrintOntoMount(
            canvasRGB: &canvasRGB,
            cardW: cardW,
            cardH: cardH,
            printRGB: scaledL,
            pw: dstPrintW,
            ph: dstPrintH,
            dstX: pasteLX,
            dstY: pasteY,
            archParams: archParams,
            alphaMask: scaledAlphaMask,
            combineWithParametric: combineWithParametric
        )

        pastePrintOntoMount(
            canvasRGB: &canvasRGB,
            cardW: cardW,
            cardH: cardH,
            printRGB: scaledR,
            pw: dstPrintW,
            ph: dstPrintH,
            dstX: pasteRX,
            dstY: pasteY,
            archParams: archParams,
            alphaMask: scaledAlphaMask,
            combineWithParametric: combineWithParametric
        )

        // 4. 台紙テキスト・クレジットの再現（活版2行組版タイポグラフィ印字）
        let leftRect = CGRect(x: pasteLX, y: pasteY, width: dstPrintW, height: dstPrintH)
        let rightRect = CGRect(x: pasteRX, y: pasteY, width: dstPrintW, height: dstPrintH)

        switch config.textMode {
        case .none:
            break
        case .bottomDigest:
            drawBottomDigestTypography(
                canvasRGB: &canvasRGB,
                cardW: cardW,
                cardH: cardH,
                leftPrintRect: leftRect,
                rightPrintRect: rightRect,
                mountBaseRGB: baseRGB,
                config: config
            )
        case .classicLetterpress:
            drawClassicLetterpressTypography(
                canvasRGB: &canvasRGB,
                cardW: cardW,
                cardH: cardH,
                leftPrintRect: leftRect,
                rightPrintRect: rightRect,
                mountBaseRGB: baseRGB,
                config: config
            )
        }

        // 5. 台紙の四隅コーナー処理（1868年以降の角丸マウント / 1850s直角マウント）
        let rgba = convertMountToRGBA(
            canvasRGB: canvasRGB,
            width: cardW,
            height: cardH,
            roundedCorners: effectivePreset.hasRoundedMountCorners,
            transparentCorners: transparentOuterCorners
        )
        return (rgba, cardW, cardH)
    }

    // MARK: - 台紙サーフェス生成（年代別カラー + 曲面マウント陰影 + 紙質グレイン）

    private static func generateMountBoardSurface(
        width: Int,
        height: Int,
        baseRGB: (r: UInt8, g: UInt8, b: UInt8),
        curvedShading: Bool,
        bicolorEdge: (r: UInt8, g: UInt8, b: UInt8)?
    ) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: width * height * 3)
        let br = Double(baseRGB.r)
        let bg = Double(baseRGB.g)
        let bb = Double(baseRGB.b)

        var xShade = [Double](repeating: 1.0, count: width)
        if curvedShading {
            for x in 0..<width {
                let nx = (Double(x) / Double(max(1, width - 1))) * 2.0 - 1.0
                let curve = 1.0 + 0.032 * cos(nx * .pi * 0.65) - 0.040 * (nx * nx)
                xShade[x] = curve
            }
        }

        let borderBevelPx = max(2, min(width, height) / 220)

        for y in 0..<height {
            let ny = (Double(y) / Double(max(1, height - 1))) * 2.0 - 1.0
            let yShade = curvedShading ? (1.0 - 0.016 * (ny * ny)) : 1.0
            let rowOff = y * width * 3

            for x in 0..<width {
                let shade = xShade[x] * yShade
                let grain = paperGrainNoise(x: x, y: y, seed: 777) * 2.0

                var r = br * shade + grain
                var g = bg * shade + grain
                var b = bb * shade + grain * 0.85

                let distEdge = min(min(x, width - 1 - x), min(y, height - 1 - y))
                if distEdge < borderBevelPx {
                    let t = 1.0 - Double(distEdge) / Double(borderBevelPx)
                    if let bi = bicolorEdge {
                        let blend = t * 0.65
                        r = r * (1.0 - blend) + Double(bi.r) * blend
                        g = g * (1.0 - blend) + Double(bi.g) * blend
                        b = b * (1.0 - blend) + Double(bi.b) * blend
                    } else {
                        let isTopLeft = (y < borderBevelPx || x < borderBevelPx)
                        let delta = (isTopLeft ? 7.0 : -9.0) * t
                        r += delta; g += delta; b += delta
                    }
                }

                let idx = rowOff + x * 3
                out[idx]     = UInt8(max(0, min(255, Int(r.rounded()))))
                out[idx + 1] = UInt8(max(0, min(255, Int(g.rounded()))))
                out[idx + 2] = UInt8(max(0, min(255, Int(b.rounded()))))
            }
        }
        return out
    }

    // MARK: - プリントの貼付合成（ドームアーチ + 下辺フラット直角 + 虫食いゼロ保証）

    private static func resolveArchParams(
        cutStyle: StereoCardPrintCutStyle,
        aiArchParams: StereoCardSegmenter.ArchShapeParams?,
        useAIArch: Bool
    ) -> StereoCardSegmenter.ArchShapeParams {
        if useAIArch, let ai = aiArchParams {
            let topRx = (ai.topRxRatio < 0.02 || ai.topRyRatio < 0.02) ? 0.0 : min(0.50, ai.topRxRatio)
            let topRy = (ai.topRxRatio < 0.02 || ai.topRyRatio < 0.02) ? 0.0 : min(0.45, ai.topRyRatio)
            let botRx = (ai.botRxRatio < 0.04 || ai.botRyRatio < 0.04) ? 0.0 : min(0.24, ai.botRxRatio)
            let botRy = (ai.botRxRatio < 0.04 || ai.botRyRatio < 0.04) ? 0.0 : min(0.18, ai.botRyRatio)
            return StereoCardSegmenter.ArchShapeParams(
                topRxRatio: topRx,
                topRyRatio: topRy,
                botRxRatio: botRx,
                botRyRatio: botRy,
                topArchExp: max(2.0, min(3.5, ai.topArchExp))
            )
        }
        switch cutStyle {
        case .autoFromPreset, .archTop:
            // 19世紀ステレオカード & Keystone 標準「上部アーチ角丸（中央フラット） + 下部フラット直角」
            return StereoCardSegmenter.ArchShapeParams(
                topRxRatio: 0.26,
                topRyRatio: 0.14,
                botRxRatio: 0.0,
                botRyRatio: 0.0,
                topArchExp: 2.0
            )
        case .roundedCorners:
            return StereoCardSegmenter.ArchShapeParams(
                topRxRatio: 0.08,
                topRyRatio: 0.08,
                botRxRatio: 0.08,
                botRyRatio: 0.08
            )
        case .square:
            return StereoCardSegmenter.ArchShapeParams(
                topRxRatio: 0.0,
                topRyRatio: 0.0,
                botRxRatio: 0.0,
                botRyRatio: 0.0
            )
        }
    }

    private static func pastePrintOntoMount(
        canvasRGB: inout [UInt8],
        cardW: Int,
        cardH: Int,
        printRGB: [UInt8],
        pw: Int,
        ph: Int,
        dstX: Int,
        dstY: Int,
        archParams: StereoCardSegmenter.ArchShapeParams,
        alphaMask: [UInt8]? = nil,
        combineWithParametric: Bool = false
    ) {
        let hasDirectMask = (alphaMask != nil && (alphaMask?.count ?? 0) >= pw * ph)
        let w = Double(pw)
        let h = Double(ph)

        // Keep Arch 適用済み（外周黒マスク済み）のプリントでは黒フリンジや元台紙残りをゼロにするため同一インセット & 内側オフセットで切り抜く
        let hasKeepArchBlackFrame: Bool = {
            if hasDirectMask { return false }
            guard pw >= 16, ph >= 16, printRGB.count >= pw * ph * 3 else { return false }
            let xs = [pw / 4, pw / 2, (pw * 3) / 4]
            for x in xs {
                let tOff = x * 3
                let bOff = ((ph - 1) * pw + x) * 3
                if printRGB[tOff] > 8 || printRGB[tOff + 1] > 8 || printRGB[tOff + 2] > 8 { return false }
                if printRGB[bOff] > 8 || printRGB[bOff + 1] > 8 || printRGB[bOff + 2] > 8 { return false }
            }
            return true
        }()

        let hasTopRound = (archParams.topRxRatio > 0.005 && archParams.topRyRatio > 0.005)
        let hasBotRound = (archParams.botRxRatio > 0.005 && archParams.botRyRatio > 0.005)
        let isFullTopArch = hasTopRound && archParams.topRxRatio >= 0.48

        // 黒マスク済みプリントの縁に残った追加黒帯（residualBorderInsets 由来等）の厚みを実測して内側に寄せる
        var blackEdgeTop = 0, blackEdgeBot = 0, blackEdgeLeft = 0, blackEdgeRight = 0
        if hasKeepArchBlackFrame && pw >= 32 && ph >= 32 && printRGB.count >= pw * ph * 3 {
            let maxEdgeScanY = max(4, Int(h * 0.035))
            let maxEdgeScanX = max(4, Int(w * 0.035))
            func isBlackRow(_ y: Int) -> Bool {
                let x0 = pw / 5, x1 = (pw * 4) / 5
                var b = 0, n = 0
                for x in stride(from: x0, to: x1, by: max(1, (x1 - x0) / 48)) {
                    let i = (y * pw + x) * 3
                    n += 1
                    if printRGB[i] <= 12 && printRGB[i + 1] <= 12 && printRGB[i + 2] <= 12 { b += 1 }
                }
                return n > 0 && Double(b) / Double(n) >= 0.90
            }
            func isBlackCol(_ x: Int) -> Bool {
                let y0 = ph / 4, y1 = (ph * 3) / 4
                var b = 0, n = 0
                for y in stride(from: y0, to: y1, by: max(1, (y1 - y0) / 48)) {
                    let i = (y * pw + x) * 3
                    n += 1
                    if printRGB[i] <= 12 && printRGB[i + 1] <= 12 && printRGB[i + 2] <= 12 { b += 1 }
                }
                return n > 0 && Double(b) / Double(n) >= 0.90
            }
            for dy in 0..<maxEdgeScanY { if isBlackRow(dy) { blackEdgeTop = dy + 1 } else { break } }
            for dy in 0..<maxEdgeScanY { if isBlackRow(ph - 1 - dy) { blackEdgeBot = dy + 1 } else { break } }
            for dx in 0..<maxEdgeScanX { if isBlackCol(dx) { blackEdgeLeft = dx + 1 } else { break } }
            for dx in 0..<maxEdgeScanX { if isBlackCol(pw - 1 - dx) { blackEdgeRight = dx + 1 } else { break } }
        }

        let insetX: Double
        let insetXRight: Double
        let insetYTop: Double
        let insetYBot: Double
        let archOff: Double
        if hasDirectMask {
            // 直接マスク利用時も、整準後の片側元台紙混入や黒線ズレを防ぐため左右共通の微細インセット (1.2%) を適用
            insetX = max(2.0, w * 0.012)
            insetXRight = max(2.0, w * 0.012)
            insetYTop = max(2.0, h * 0.012)
            insetYBot = max(2.0, h * 0.010)
            archOff = hasTopRound ? 1.5 : 0.0
        } else if hasKeepArchBlackFrame {
            insetX = max(Double(blackEdgeLeft) + 1.0, w * 0.009 + 1.2)
            insetXRight = max(Double(blackEdgeRight) + 1.0, w * 0.009 + 1.2)
            insetYTop = max(Double(blackEdgeTop) + 1.0, h * 0.009 + 1.2)
            insetYBot = max(Double(blackEdgeBot) + 1.0, (hasBotRound ? (h * 0.009) : max(2.2, h * 0.005)) + 1.2)
            archOff = hasTopRound ? 2.6 : 0.0
        } else {
            insetX = 0.0
            insetXRight = 0.0
            insetYTop = 0.0
            insetYBot = 0.0
            archOff = 0.0
        }

        let x0 = insetX
        let x1 = w - insetXRight
        let y0 = insetYTop
        let y1 = h - insetYBot
        let innerW = max(8.0, x1 - x0)
        let innerH = max(8.0, y1 - y0)
        let ax0 = x0 + archOff
        let ax1 = x1 - archOff
        let ay0 = y0 + archOff

        let topRx = hasTopRound ? max(2.0, innerW * archParams.topRxRatio) : 0.0
        let topRy = hasTopRound ? max(2.0, innerH * archParams.topRyRatio) : 0.0
        let botRx = hasBotRound ? max(2.0, innerW * archParams.botRxRatio) : 0.0
        let botRy = hasBotRound ? max(2.0, innerH * archParams.botRyRatio) : 0.0

        @inline(__always)
        func printAlphaAt(_ px: Double, _ py: Double) -> Double {
            if let mask = alphaMask, hasDirectMask {
                let ipx = min(pw - 1, max(0, Int(px)))
                let ipy = min(ph - 1, max(0, Int(py)))
                let realAlpha = Double(mask[ipy * pw + ipx]) / 255.0
                let d = StereoCardSegmenter.signedArchShapeDistance(
                    px: px, py: py,
                    ax0: ax0, ax1: ax1, ay0: ay0, y1: y1,
                    rxTop: topRx, ryTop: topRy, rxBot: botRx, ryBot: botRy,
                    hasTopRound: hasTopRound, hasBotRound: hasBotRound,
                    isFullTopArch: isFullTopArch, topArchExp: archParams.topArchExp
                )
                if d <= -1.2 { return 0.0 }
                if d >= 1.2 { return realAlpha }
                let t = (d + 1.2) / 2.4
                let paramAlpha = t * t * (3.0 - 2.0 * t)
                return min(realAlpha, paramAlpha)
            }

            let d = StereoCardSegmenter.signedArchShapeDistance(
                px: px, py: py,
                ax0: ax0, ax1: ax1, ay0: ay0, y1: y1,
                rxTop: topRx, ryTop: topRy, rxBot: botRx, ryBot: botRy,
                hasTopRound: hasTopRound, hasBotRound: hasBotRound,
                isFullTopArch: isFullTopArch, topArchExp: archParams.topArchExp
            )
            if d <= -1.2 { return 0.0 }
            if hasKeepArchBlackFrame && d < 3.5 {
                let ipx = min(pw - 1, max(0, Int(px)))
                let ipy = min(ph - 1, max(0, Int(py)))
                let pOff = (ipy * pw + ipx) * 3
                if printRGB[pOff] <= 10 && printRGB[pOff + 1] <= 10 && printRGB[pOff + 2] <= 10 {
                    return 0.0
                }
            }
            if d >= 1.2 { return 1.0 }
            let t = (d + 1.2) / 2.4
            return t * t * (3.0 - 2.0 * t)
        }

        // 1. 印画の紙厚を表現する微細なドロップシャドウ（右下へ 1〜2px）
        let shadowOff = max(1, min(2, cardW / 1000))
        for py in 0..<ph {
            let cy = dstY + py + shadowOff
            guard cy >= 0 && cy < cardH else { continue }
            for px in 0..<pw {
                let cx = dstX + px + shadowOff
                guard cx >= 0 && cx < cardW else { continue }
                let alpha = printAlphaAt(Double(px) + 0.5, Double(py) + 0.5)
                if alpha > 0.25 {
                    let shade = 1.0 - 0.16 * alpha
                    let cIdx = (cy * cardW + cx) * 3
                    canvasRGB[cIdx]     = UInt8(Double(canvasRGB[cIdx]) * shade)
                    canvasRGB[cIdx + 1] = UInt8(Double(canvasRGB[cIdx + 1]) * shade)
                    canvasRGB[cIdx + 2] = UInt8(Double(canvasRGB[cIdx + 2]) * shade)
                }
            }
        }

        // 2. プリント本体のアンチエイリアス貼付合成（フラッドフィルを使わず幾何学的アーチのみで抜くため宇宙背景でも虫食いゼロ）
        for py in 0..<ph {
            let cy = dstY + py
            guard cy >= 0 && cy < cardH else { continue }
            for px in 0..<pw {
                let cx = dstX + px
                guard cx >= 0 && cx < cardW else { continue }
                let alpha = printAlphaAt(Double(px) + 0.5, Double(py) + 0.5)
                guard alpha > 0.0 else { continue }

                let pIdx = (py * pw + px) * 3
                let cIdx = (cy * cardW + cx) * 3
                if alpha >= 0.995 {
                    canvasRGB[cIdx]     = printRGB[pIdx]
                    canvasRGB[cIdx + 1] = printRGB[pIdx + 1]
                    canvasRGB[cIdx + 2] = printRGB[pIdx + 2]
                } else {
                    let inv = 1.0 - alpha
                    canvasRGB[cIdx]     = UInt8(max(0, min(255, Int((Double(printRGB[pIdx])     * alpha + Double(canvasRGB[cIdx])     * inv).rounded()))))
                    canvasRGB[cIdx + 1] = UInt8(max(0, min(255, Int((Double(printRGB[pIdx + 1]) * alpha + Double(canvasRGB[cIdx + 1]) * inv).rounded()))))
                    canvasRGB[cIdx + 2] = UInt8(max(0, min(255, Int((Double(printRGB[pIdx + 2]) * alpha + Double(canvasRGB[cIdx + 2]) * inv).rounded()))))
                }
            }
        }
    }

    private static func archCornerAlpha(
        x: Double, y: Double, w: Double, h: Double,
        topRx: Double, topRy: Double, botRx: Double, botRy: Double
    ) -> Double {
        if topRx > 1.0 && topRy > 1.0 && y < topRy {
            let dy = (topRy - y) / topRy
            if x < topRx {
                let dx = (topRx - x) / topRx
                let dist = sqrt(dx * dx + dy * dy)
                let feather = 1.2 / max(topRx, topRy)
                if dist > 1.0 + feather { return 0.0 }
                if dist > 1.0 - feather { return (1.0 + feather - dist) / (2.0 * feather) }
            } else if x > w - topRx {
                let dx = (x - (w - topRx)) / topRx
                let dist = sqrt(dx * dx + dy * dy)
                let feather = 1.2 / max(topRx, topRy)
                if dist > 1.0 + feather { return 0.0 }
                if dist > 1.0 - feather { return (1.0 + feather - dist) / (2.0 * feather) }
            }
        }
        if botRx > 1.0 && botRy > 1.0 && y > h - botRy {
            let dy = (y - (h - botRy)) / botRy
            if x < botRx {
                let dx = (botRx - x) / botRx
                let dist = sqrt(dx * dx + dy * dy)
                let feather = 1.2 / max(botRx, botRy)
                if dist > 1.0 + feather { return 0.0 }
                if dist > 1.0 - feather { return (1.0 + feather - dist) / (2.0 * feather) }
            } else if x > w - botRx {
                let dx = (x - (w - botRx)) / botRx
                let dist = sqrt(dx * dx + dy * dy)
                let feather = 1.2 / max(botRx, botRy)
                if dist > 1.0 + feather { return 0.0 }
                if dist > 1.0 - feather { return (1.0 + feather - dist) / (2.0 * feather) }
            }
        }
        return 1.0
    }

    // MARK: - CoreGraphics / CoreText 活版タイポグラフィ印字（下部ダイジェスト & クラシック 3 面活版）

    private static func letterpressInkColors(
        for mountBaseRGB: (r: UInt8, g: UInt8, b: UInt8)
    ) -> (primary: NSColor, secondary: NSColor) {
        // Keystone のチャコールグレー台紙や 1870s ヴィクトリアン・グリーンを含め、
        // 台紙明度に応じた自然な活版インクトーンに統一（副行も主行比 0.87〜0.88 の高視認性を確保）
        let luma = 0.299 * Double(mountBaseRGB.r) + 0.587 * Double(mountBaseRGB.g) + 0.114 * Double(mountBaseRGB.b)
        if luma < 36.0 {
            return (
                primary: NSColor(calibratedRed: 0.86, green: 0.84, blue: 0.80, alpha: 0.90),
                secondary: NSColor(calibratedRed: 0.86, green: 0.84, blue: 0.80, alpha: 0.79)
            )
        } else {
            return (
                primary: NSColor(calibratedRed: 0.08, green: 0.075, blue: 0.07, alpha: 0.88),
                secondary: NSColor(calibratedRed: 0.08, green: 0.075, blue: 0.07, alpha: 0.77)
            )
        }
    }

    private static func containsJapaneseGlyphs(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x309F, // ひらがな
                 0x30A0...0x30FF, // カタカナ
                 0x4E00...0x9FFF, // CJK 統合漢字
                 0x3400...0x4DBF: // CJK 拡張 A
                return true
            default:
                continue
            }
        }
        return false
    }

    private static func makeDigestPrimaryFont(size: CGFloat) -> NSFont {
        return NSFont(name: "Baskerville-SemiBold", size: size)
            ?? NSFont(name: "HiraMinProN-W6", size: size)
            ?? NSFont(name: "Hiragino Mincho ProN W6", size: size)
            ?? NSFont.systemFont(ofSize: size, weight: .semibold)
    }

    private static func makeDigestSecondaryFont(size: CGFloat, containsJapanese: Bool) -> NSFont {
        if containsJapanese {
            return NSFont(name: "HiraMinProN-W6", size: size)
                ?? NSFont(name: "Hiragino Mincho ProN W6", size: size)
                ?? NSFont.systemFont(ofSize: size, weight: .medium)
        }
        return NSFont(name: "Baskerville-SemiBold", size: size)
            ?? NSFont(name: "Baskerville", size: size)
            ?? NSFont.systemFont(ofSize: size, weight: .medium)
    }

    private static func makeFittedCTLine(
        text: String,
        fontBuilder: (CGFloat) -> NSFont,
        initialSize: CGFloat,
        minSize: CGFloat,
        maxWidth: CGFloat,
        color: NSColor,
        kernRatio: CGFloat
    ) -> (line: CTLine, bounds: CGRect, fontSize: CGFloat) {
        var fontSize = initialSize
        func buildLine(_ str: String, _ size: CGFloat) -> (CTLine, CGRect) {
            let font = fontBuilder(size)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
                .kern: size * kernRatio
            ]
            let attrStr = NSAttributedString(string: str, attributes: attrs)
            let line = CTLineCreateWithAttributedString(attrStr)
            let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
            return (line, bounds)
        }

        var (line, bounds) = buildLine(text, fontSize)
        if bounds.width > maxWidth, bounds.width > 0 {
            let scaled = max(minSize, fontSize * (maxWidth / bounds.width) * 0.98)
            if scaled < fontSize {
                fontSize = scaled
                (line, bounds) = buildLine(text, fontSize)
            }
        }

        if bounds.width > maxWidth {
            // 文字切れ防止：末尾を安全に省略記号（…）でトリム
            let chars = Array(text)
            var lo = 1
            var hi = chars.count
            var best = "…"
            while lo <= hi {
                let mid = (lo + hi) / 2
                let candidate = String(chars.prefix(mid)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
                let (_, b) = buildLine(candidate, fontSize)
                if b.width <= maxWidth {
                    best = candidate
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            (line, bounds) = buildLine(best, fontSize)
        }
        return (line, bounds, fontSize)
    }

    private static func makeFittedSecondaryDigestLine(
        text: String,
        initialSize: CGFloat,
        minSize: CGFloat,
        maxWidth: CGFloat,
        color: NSColor
    ) -> (line: CTLine, bounds: CGRect, fontSize: CGFloat) {
        // 横幅超過時は豆粒サイズまで無制限に縮小せず、ベースサイズの 85% 下限に達した段階で
        // 「·」区切りの末尾項目から優先省略してサイズ感と可読性を保つ
        let minSizeBeforeDrop = max(minSize, initialSize * 0.85)
        var parts = text.components(separatedBy: " · ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if parts.isEmpty {
            parts = [text]
        }
        while parts.count > 1 {
            let candidate = parts.joined(separator: " · ")
            let hasJa = containsJapaneseGlyphs(candidate)
            let font = makeDigestSecondaryFont(size: initialSize, containsJapanese: hasJa)
            let attrStr = NSAttributedString(string: candidate, attributes: [
                .font: font,
                .foregroundColor: color,
                .kern: initialSize * 0.022
            ])
            let line = CTLineCreateWithAttributedString(attrStr)
            let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
            if bounds.width <= maxWidth {
                return (line, bounds, initialSize)
            }
            // 85% 縮小で収まるなら省略せず縮小採用
            if bounds.width > 0 {
                let neededSize = initialSize * (maxWidth / bounds.width) * 0.98
                if neededSize >= minSizeBeforeDrop {
                    let scaledFont = makeDigestSecondaryFont(size: neededSize, containsJapanese: hasJa)
                    let scaledAttr = NSAttributedString(string: candidate, attributes: [
                        .font: scaledFont,
                        .foregroundColor: color,
                        .kern: neededSize * 0.022
                    ])
                    let scaledLine = CTLineCreateWithAttributedString(scaledAttr)
                    let scaledBounds = CTLineGetBoundsWithOptions(scaledLine, .useOpticalBounds)
                    if scaledBounds.width <= maxWidth {
                        return (scaledLine, scaledBounds, neededSize)
                    }
                }
            }
            parts.removeLast()
        }
        let finalText = parts.joined(separator: " · ")
        let finalHasJa = containsJapaneseGlyphs(finalText)
        return makeFittedCTLine(
            text: finalText,
            fontBuilder: { makeDigestSecondaryFont(size: $0, containsJapanese: finalHasJa) },
            initialSize: initialSize,
            minSize: minSizeBeforeDrop,
            maxWidth: maxWidth,
            color: color,
            kernRatio: 0.022
        )
    }

    /// 新デフォルト：下部余白 1 ヶ所への書誌ダイジェスト印字（最大 2 行・狭余白自動縮小＆1 行フォールバック・厳格クリップ）
    private static func drawBottomDigestTypography(
        canvasRGB: inout [UInt8],
        cardW: Int,
        cardH: Int,
        leftPrintRect: CGRect,
        rightPrintRect: CGRect,
        mountBaseRGB: (r: UInt8, g: UInt8, b: UInt8),
        config: StereoCardMountConfig
    ) {
        let resolved: StereoCardDigestResolver.ResolvedDigest = {
            let p = config.digestPrimaryText.trimmingCharacters(in: .whitespacesAndNewlines)
            let s = config.digestSecondaryText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !p.isEmpty || !s.isEmpty {
                return StereoCardDigestResolver.ResolvedDigest(primaryLine: p, secondaryLine: s)
            }
            return StereoCardDigestResolver.resolveAuto(
                language: config.digestLanguage,
                archivalMetadataOverride: nil,
                archivalLLMCache: nil,
                frontBottomCaption: config.bottomCaption,
                frontLeftMargin: config.leftMarginText,
                useFilenameAsCaption: config.useFilenameAsCaption,
                sourceFilename: config.sourceFilename
            )
        }()

        let primaryText = resolved.primaryLine.isEmpty ? resolved.secondaryLine : resolved.primaryLine
        let secondaryText = resolved.primaryLine.isEmpty ? "" : resolved.secondaryLine
        guard !primaryText.isEmpty else { return }

        // 厳格な下部余白帯の算出（印画紙下端 printBottomY ..< cardH の安全パディング内側）
        let printBottomY = max(leftPrintRect.maxY, rightPrintRect.maxY)
        let availH = CGFloat(cardH) - printBottomY
        guard availH >= 10.0 else { return }

        // 2 行合計で下余白高さの約 68〜78% をバランス良く使えるよう上下パディングを過大にしない
        let topPad = max(2.0, availH * 0.08)
        let bottomPad = max(2.0, availH * 0.08)
        let innerH = availH - topPad - bottomPad
        guard innerH >= 6.0 else { return }

        let sidePad = max(8.0, CGFloat(cardW) * 0.025)
        let safeMinX = max(sidePad, leftPrintRect.minX)
        let safeMaxX = min(CGFloat(cardW) - sidePad, rightPrintRect.maxX)
        let maxW = safeMaxX - safeMinX
        guard maxW >= 24.0 else { return }

        var rgba = [UInt8](repeating: 255, count: cardW * cardH * 4)
        for i in 0..<(cardW * cardH) {
            let si = i * 3
            let di = i * 4
            rgba[di]     = canvasRGB[si]
            rgba[di + 1] = canvasRGB[si + 1]
            rgba[di + 2] = canvasRGB[si + 2]
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: cardW,
            height: cardH,
            bitsPerComponent: 8,
            bytesPerRow: cardW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)

        let inks = letterpressInkColors(for: mountBaseRGB)
        // CoreGraphics bottom-up 座標での厳格クリップ領域（y=0 がカード下端、y=availH が印画紙下端）
        let clipRect = CGRect(x: safeMinX, y: bottomPad, width: maxW, height: innerH)

        let minReadablePrimary = max(8.0, CGFloat(cardH) * 0.013)
        let minReadableSecondary = max(7.5, CGFloat(cardH) * 0.012)
        var useTwoLines = !secondaryText.isEmpty && innerH >= 18.0
        // 1 行目（主行）：旧 0.0235 比で約 1.40 倍、2 行目（副行）：主行比 0.75（旧比 約 1.45 倍）
        var primarySize: CGFloat
        var secondarySize: CGFloat

        if useTwoLines {
            primarySize = min(max(12.0, CGFloat(cardH) * 0.033), innerH * 0.56)
            secondarySize = primarySize * 0.75
            // 2 行の合計高さを下余白の 76%（かつ innerH）以内へ自動フィット
            let targetTwoLineH = min(innerH, availH * 0.76)
            let lineGap = max(2.0, primarySize * 0.18)
            let estTotalH = primarySize * 1.05 + lineGap + secondarySize * 1.05
            if estTotalH > targetTwoLineH {
                let scale = targetTwoLineH / estTotalH
                let candidatePrimary = primarySize * scale
                let candidateSecondary = secondarySize * scale
                if candidateSecondary < minReadableSecondary || candidatePrimary < minReadablePrimary {
                    useTwoLines = false
                    primarySize = min(max(13.0, CGFloat(cardH) * 0.036), availH * 0.52)
                    secondarySize = primarySize * 0.75
                } else {
                    primarySize = candidatePrimary
                    secondarySize = candidateSecondary
                }
            }
        } else {
            // 1 行のみ表示時は下余白高さの約 45〜55% を目安に堂々と配置
            primarySize = min(max(13.0, CGFloat(cardH) * 0.036), availH * 0.52)
            secondarySize = primarySize * 0.75
        }

        ctx.saveGState()
        ctx.clip(to: clipRect)
        ctx.textMatrix = .identity

        let fittedPrimary = makeFittedCTLine(
            text: primaryText,
            fontBuilder: makeDigestPrimaryFont(size:),
            initialSize: primarySize,
            minSize: minReadablePrimary,
            maxWidth: maxW,
            color: inks.primary,
            kernRatio: 0.025
        )

        if useTwoLines {
            let fittedSecondary = makeFittedSecondaryDigestLine(
                text: secondaryText,
                initialSize: secondarySize,
                minSize: minReadableSecondary,
                maxWidth: maxW,
                color: inks.secondary
            )
            let pH = max(fittedPrimary.bounds.height, fittedPrimary.fontSize * 0.85)
            let sH = max(fittedSecondary.bounds.height, fittedSecondary.fontSize * 0.85)
            let gap = max(2.0, min(innerH - pH - sH, fittedPrimary.fontSize * 0.24))
            let blockH = pH + max(0, gap) + sH
            let blockBottomY = clipRect.midY - blockH * 0.5

            // 2 行目（下側・副行）
            let secX = clipRect.midX - fittedSecondary.bounds.width * 0.5 - fittedSecondary.bounds.minX
            let secY = blockBottomY - fittedSecondary.bounds.minY
            ctx.textPosition = CGPoint(x: secX, y: secY)
            CTLineDraw(fittedSecondary.line, ctx)

            // 1 行目（上側・主行）
            let priX = clipRect.midX - fittedPrimary.bounds.width * 0.5 - fittedPrimary.bounds.minX
            let priY = blockBottomY + sH + max(0, gap) - fittedPrimary.bounds.minY
            ctx.textPosition = CGPoint(x: priX, y: priY)
            CTLineDraw(fittedPrimary.line, ctx)
        } else {
            let priX = clipRect.midX - fittedPrimary.bounds.width * 0.5 - fittedPrimary.bounds.minX
            let priY = clipRect.midY - fittedPrimary.bounds.height * 0.5 - fittedPrimary.bounds.minY
            ctx.textPosition = CGPoint(x: priX, y: priY)
            CTLineDraw(fittedPrimary.line, ctx)
        }

        ctx.restoreGState()

        for i in 0..<(cardW * cardH) {
            let si = i * 4
            let di = i * 3
            canvasRGB[di]     = rgba[si]
            canvasRGB[di + 1] = rgba[si + 1]
            canvasRGB[di + 2] = rgba[si + 2]
        }
    }

    /// クラシック 3 面活版（下部タイトル ＋ 左マージン縦書 ＋ 右マージン縦書のみ。中央上番号は廃止）
    private static func drawClassicLetterpressTypography(
        canvasRGB: inout [UInt8],
        cardW: Int,
        cardH: Int,
        leftPrintRect: CGRect,
        rightPrintRect: CGRect,
        mountBaseRGB: (r: UInt8, g: UInt8, b: UInt8),
        config: StereoCardMountConfig
    ) {
        let captionText: String
        let trimmedCap = config.bottomCaption.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCap.isEmpty {
            captionText = trimmedCap
        } else if config.useFilenameAsCaption && !config.sourceFilename.isEmpty {
            captionText = (config.sourceFilename as NSString).deletingPathExtension
        } else {
            captionText = ""
        }

        let leftText = config.leftMarginText.trimmingCharacters(in: .whitespacesAndNewlines)
        let rightText = config.rightMarginText.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !captionText.isEmpty || !leftText.isEmpty || !rightText.isEmpty else { return }

        var rgba = [UInt8](repeating: 255, count: cardW * cardH * 4)
        for i in 0..<(cardW * cardH) {
            let si = i * 3
            let di = i * 4
            rgba[di]     = canvasRGB[si]
            rgba[di + 1] = canvasRGB[si + 1]
            rgba[di + 2] = canvasRGB[si + 2]
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: cardW,
            height: cardH,
            bitsPerComponent: 8,
            bytesPerRow: cardW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)

        let inkColor = letterpressInkColors(for: mountBaseRGB).primary

        let captionFontSize = max(12.5, CGFloat(cardH) * 0.0315)
        let marginOuterFontSize = max(13.0, CGFloat(cardH) * 0.0325)
        let marginInnerFontSize = max(11.0, CGFloat(cardH) * 0.025)

        let marginOuterBuilder: (CGFloat) -> NSFont = { size in
            NSFont(name: "Baskerville-SemiBoldItalic", size: size)
                ?? NSFont(name: "Baskerville-Bold", size: size)
                ?? NSFont.systemFont(ofSize: size, weight: .semibold)
        }
        let marginInnerBuilder: (CGFloat) -> NSFont = { size in
            NSFont(name: "Baskerville-SemiBold", size: size)
                ?? NSFont.systemFont(ofSize: size, weight: .medium)
        }

        // 1. 下部タイトル（右プリント直下の中央：Keystone 規格・厳格クリップ＆幅フィット）
        if !captionText.isEmpty {
            let printBottomY = max(leftPrintRect.maxY, rightPrintRect.maxY)
            let availH = CGFloat(cardH) - printBottomY
            if availH >= 10.0 {
                let pad = max(2.0, availH * 0.09)
                let innerH = max(6.0, availH - pad * 2.0)
                let sidePad = max(8.0, CGFloat(cardW) * 0.025)
                let maxCapW = max(24.0, CGFloat(cardW) - sidePad * 2.0)
                let effFontSize = min(captionFontSize, availH * 0.52)
                let fitted = makeFittedCTLine(
                    text: captionText,
                    fontBuilder: makeDigestPrimaryFont(size:),
                    initialSize: effFontSize,
                    minSize: max(7.0, CGFloat(cardH) * 0.011),
                    maxWidth: maxCapW,
                    color: inkColor,
                    kernRatio: 0.03
                )
                let clipRect = CGRect(x: sidePad, y: pad, width: maxCapW, height: innerH)
                var cgX = rightPrintRect.midX - fitted.bounds.width * 0.5 - fitted.bounds.minX
                cgX = min(max(cgX, clipRect.minX), clipRect.maxX - fitted.bounds.width)
                let cgY = clipRect.midY - fitted.bounds.height * 0.5 - fitted.bounds.minY

                ctx.saveGState()
                ctx.clip(to: clipRect)
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: cgX, y: cgY)
                CTLineDraw(fitted.line, ctx)
                ctx.restoreGState()
            }
        }

        // 2. 左マージン縦書き（下から上へ 90°回転：印画紙高に合わせて自動フィット＆上下端はみ出し防止）
        if !leftText.isEmpty {
            let lines = leftText.components(separatedBy: CharacterSet(charactersIn: "/\n"))
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let centerY = CGFloat(cardH) - leftPrintRect.midY
            let marginW = leftPrintRect.minX
            let maxSpan = max(32.0, leftPrintRect.height * 0.94)
            let minMarginFont = max(6.5, CGFloat(cardH) * 0.011)

            if lines.count >= 2, marginW >= 12.0 {
                let outerFitted = makeFittedCTLine(
                    text: lines[0],
                    fontBuilder: marginOuterBuilder,
                    initialSize: marginOuterFontSize,
                    minSize: minMarginFont,
                    maxWidth: maxSpan,
                    color: inkColor,
                    kernRatio: 0.04
                )
                let innerFitted = makeFittedCTLine(
                    text: lines.dropFirst().joined(separator: "   "),
                    fontBuilder: marginInnerBuilder,
                    initialSize: marginInnerFontSize,
                    minSize: minMarginFont,
                    maxWidth: maxSpan,
                    color: inkColor,
                    kernRatio: 0.03
                )

                ctx.saveGState()
                ctx.translateBy(x: marginW * 0.36, y: centerY)
                ctx.rotate(by: .pi * 0.5)
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: -outerFitted.bounds.width * 0.5, y: -outerFitted.bounds.height * 0.35)
                CTLineDraw(outerFitted.line, ctx)
                ctx.restoreGState()

                ctx.saveGState()
                ctx.translateBy(x: marginW * 0.72, y: centerY)
                ctx.rotate(by: .pi * 0.5)
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: -innerFitted.bounds.width * 0.5, y: -innerFitted.bounds.height * 0.35)
                CTLineDraw(innerFitted.line, ctx)
                ctx.restoreGState()
            } else if let first = lines.first, marginW >= 12.0 {
                let singleFitted = makeFittedCTLine(
                    text: first,
                    fontBuilder: marginOuterBuilder,
                    initialSize: marginOuterFontSize,
                    minSize: minMarginFont,
                    maxWidth: maxSpan,
                    color: inkColor,
                    kernRatio: 0.04
                )
                ctx.saveGState()
                ctx.translateBy(x: marginW * 0.52, y: centerY)
                ctx.rotate(by: .pi * 0.5)
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: -singleFitted.bounds.width * 0.5, y: -singleFitted.bounds.height * 0.35)
                CTLineDraw(singleFitted.line, ctx)
                ctx.restoreGState()
            }
        }

        // 3. 右マージン縦書き（上から下へ 90°回転：長文も印画紙高へ自動フィット＆安全トランケート）
        if !rightText.isEmpty {
            let lines = rightText.components(separatedBy: CharacterSet(charactersIn: "/\n"))
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let centerY = CGFloat(cardH) - rightPrintRect.midY
            let rightMarginW = CGFloat(cardW) - rightPrintRect.maxX
            let maxSpan = max(32.0, rightPrintRect.height * 0.94)
            let minMarginFont = max(6.5, CGFloat(cardH) * 0.011)

            if lines.count >= 2, rightMarginW >= 12.0 {
                let innerFitted = makeFittedCTLine(
                    text: lines[0],
                    fontBuilder: marginInnerBuilder,
                    initialSize: marginInnerFontSize,
                    minSize: minMarginFont,
                    maxWidth: maxSpan,
                    color: inkColor,
                    kernRatio: 0.03
                )
                let outerFitted = makeFittedCTLine(
                    text: lines.dropFirst().joined(separator: " "),
                    fontBuilder: marginInnerBuilder,
                    initialSize: marginInnerFontSize,
                    minSize: minMarginFont,
                    maxWidth: maxSpan,
                    color: inkColor,
                    kernRatio: 0.03
                )

                ctx.saveGState()
                ctx.translateBy(x: rightPrintRect.maxX + rightMarginW * 0.62, y: centerY)
                ctx.rotate(by: -.pi * 0.5)
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: -innerFitted.bounds.width * 0.5, y: -innerFitted.bounds.height * 0.35)
                CTLineDraw(innerFitted.line, ctx)
                ctx.restoreGState()

                ctx.saveGState()
                ctx.translateBy(x: rightPrintRect.maxX + rightMarginW * 0.28, y: centerY)
                ctx.rotate(by: -.pi * 0.5)
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: -outerFitted.bounds.width * 0.5, y: -outerFitted.bounds.height * 0.35)
                CTLineDraw(outerFitted.line, ctx)
                ctx.restoreGState()
            } else if let first = lines.first, rightMarginW >= 12.0 {
                let singleFitted = makeFittedCTLine(
                    text: first,
                    fontBuilder: marginInnerBuilder,
                    initialSize: marginInnerFontSize,
                    minSize: minMarginFont,
                    maxWidth: maxSpan,
                    color: inkColor,
                    kernRatio: 0.03
                )
                ctx.saveGState()
                ctx.translateBy(x: rightPrintRect.maxX + rightMarginW * 0.48, y: centerY)
                ctx.rotate(by: -.pi * 0.5)
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: -singleFitted.bounds.width * 0.5, y: -singleFitted.bounds.height * 0.35)
                CTLineDraw(singleFitted.line, ctx)
                ctx.restoreGState()
            }
        }

        for i in 0..<(cardW * cardH) {
            let si = i * 4
            let di = i * 3
            canvasRGB[di]     = rgba[si]
            canvasRGB[di + 1] = rgba[si + 1]
            canvasRGB[di + 2] = rgba[si + 2]
        }
    }

    // MARK: - Apple Vision OCR による元台紙の4領域テキスト自動抽出（両回転・タイル分割・マルチパスアンサンブル）

    struct MarginOrientationChoice: Equatable, Sendable {
        let text: String
        let score: Double
        let usedClockwise: Bool
    }

    static func recognizeTextsFromOriginalMount(
        ctx: StereoCardSegmenter.OriginalCardMountContext
    ) async -> (bottomCaption: String, topCenter: String, leftMargin: String, rightMargin: String) {
        await Task.detached(priority: .userInitiated) {
            let w = ctx.cardWidth
            let h = ctx.cardHeight
            let rgb = ctx.cardRGB
            guard w >= 32, h >= 32, rgb.count >= w * h * 3 else {
                return ("", "", "", "")
            }

            let printH = max(1, max(ctx.leftBox.y1 - ctx.leftBox.y0, ctx.rightBox.y1 - ctx.rightBox.y0))
            let midX = (ctx.leftBox.x1 + ctx.rightBox.x0) / 2

            // 1. 下部キャプション領域
            // 旧実装の `max(0.85 * h, y1 + 4)` 下限クランプを撤廃し、プリント直下からカード下端まで確実に覆う。
            // さらに超横長帯（16:1〜28:1）による Vision 小活字見落としを防ぐため、左・右オーバーラップタイルへ分割 OCR する。
            let rawBotY0 = max(0, min(ctx.leftBox.y1, ctx.rightBox.y1) - max(4, h / 220))
            let rawBotY1 = h
            let botH = rawBotY1 - rawBotY0
            let capX0 = max(0, ctx.leftBox.x0 - max(8, w / 160))
            let capX1 = min(w, ctx.rightBox.x1 + max(8, w / 160))
            var bottomText = ""

            if botH >= max(20, Int(Double(h) * 0.025)), capX1 - capX0 >= 32 {
                bottomText = recognizeBottomCaptionStrip(
                    rgb: rgb,
                    srcW: w,
                    srcH: h,
                    x0: capX0,
                    x1: capX1,
                    midX: midX,
                    y0: rawBotY0,
                    y1: rawBotY1,
                    allowInverted: false,
                    minLineConfidence: 0.35,
                    minAlnumCount: 3
                )
            }

            // プリント下辺の内側（例: 暗帯上の白抜きキャプション `5441 Galveston Flood, Sept., 1900.`）へのフォールバック。
            // 下余白で十分なキャプションが得られなかった場合、または下余白が極端に狭い（カード高の 5.5% 未満）場合、
            // 高信頼度しきい値でプリント下端内側バンドを追加スキャンしてより充実した方を採用する。
            let bottomAlnumCount = bottomText.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
            if bottomText.isEmpty || bottomAlnumCount < 14 || botH < Int(Double(h) * 0.055) {
                let innerBandH = max(24, Int(Double(printH) * 0.068))
                let maxPrintY1 = max(ctx.leftBox.y1, ctx.rightBox.y1)
                let innerY0 = max(0, maxPrintY1 - innerBandH)
                let innerY1 = min(h, maxPrintY1 + max(8, h / 180))
                if innerY1 - innerY0 >= 20 {
                    let innerText = recognizeBottomCaptionStrip(
                        rgb: rgb,
                        srcW: w,
                        srcH: h,
                        x0: ctx.leftBox.x0,
                        x1: ctx.rightBox.x1,
                        midX: midX,
                        y0: innerY0,
                        y1: innerY1,
                        allowInverted: true,
                        minLineConfidence: 0.48,
                        minAlnumCount: 5
                    )
                    let innerAlnumCount = innerText.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
                    if innerAlnumCount >= 12 && innerAlnumCount > bottomAlnumCount {
                        bottomText = innerText
                    } else if bottomAlnumCount < 8 && botH < Int(Double(h) * 0.055) {
                        // 極狭下余白の紙フチノイズ（例: "TOO NO!"）は採用しない
                        bottomText = ""
                    }
                }
            }

            // 2. 中央上部のアーチ谷間領域 OCR は廃止（写真内部の看板文字誤採取を防止）
            let topCenterText = ""

            // 3. 左マージン領域（印画紙境界の被写体文字混入を防ぐため安全マージンを手前で止める）
            var leftText = ""
            let marginInset = max(2, w / 250)
            let leftMarginW = max(0, ctx.leftBox.x0 - marginInset)
            let marginY0 = max(0, min(ctx.leftBox.y0, Int(Double(h) * 0.025)))
            let marginY1 = min(h, max(ctx.leftBox.y1, Int(Double(h) * 0.975)))
            let marginH = marginY1 - marginY0
            if leftMarginW >= 16, marginH >= 32 {
                let sub = cropSubRectRGB(rgb, srcW: w, srcH: h, x0: 0, y0: marginY0, cw: leftMarginW, ch: marginH)
                let trimmed = trimDarkOuterScanBorder(sub.rgb, width: sub.w, height: sub.h, trimLeft: true, trimRight: false, trimTop: true, trimBottom: true)
                let choice = recognizeVerticalMarginBothOrientations(
                    rgb: trimmed.rgb,
                    width: trimmed.w,
                    height: trimmed.h,
                    preferClockwiseOnTie: true
                )
                leftText = choice.text
            }

            // 4. 右マージン領域（印画紙境界の被写体文字混入を防ぐため安全マージンを外側へオフセット）
            var rightText = ""
            let rightMarginX0 = min(w, ctx.rightBox.x1 + marginInset)
            let rightMarginW = max(0, w - rightMarginX0)
            if rightMarginW >= 16, marginH >= 32 {
                let sub = cropSubRectRGB(rgb, srcW: w, srcH: h, x0: rightMarginX0, y0: marginY0, cw: rightMarginW, ch: marginH)
                let trimmed = trimDarkOuterScanBorder(sub.rgb, width: sub.w, height: sub.h, trimLeft: false, trimRight: true, trimTop: true, trimBottom: true)
                let choice = recognizeVerticalMarginBothOrientations(
                    rgb: trimmed.rgb,
                    width: trimmed.w,
                    height: trimmed.h,
                    preferClockwiseOnTie: false
                )
                rightText = choice.text
            }

            return (bottomText, topCenterText, leftText, rightText)
        }.value
    }

    /// 縦書きマージン画像を時計回り（+90°）と反時計回り（-90°）の両回転で OCR し、
    /// confidence 合計・有効英字比率・辞書語スコアの高い方を採用する（単体テスト可能）。
    static func recognizeVerticalMarginBothOrientations(
        rgb: [UInt8],
        width: Int,
        height: Int,
        preferClockwiseOnTie: Bool = true
    ) -> MarginOrientationChoice {
        guard width >= 8, height >= 8, rgb.count >= width * height * 3 else {
            return MarginOrientationChoice(text: "", score: 0, usedClockwise: preferClockwiseOnTie)
        }

        let cw = rotate90ClockwiseRGB(rgb, width: width, height: height)
        let ccw = rotate90CounterClockwiseRGB(rgb, width: width, height: height)

        let cwRes = performEnhancedVisionOCRWithScore(
            rgb: cw.rgb,
            width: cw.w,
            height: cw.h,
            joinSeparator: " / ",
            minAlnumCount: 3,
            minLineConfidence: 0.30,
            allowInverted: false
        )
        let ccwRes = performEnhancedVisionOCRWithScore(
            rgb: ccw.rgb,
            width: ccw.w,
            height: ccw.h,
            joinSeparator: " / ",
            minAlnumCount: 3,
            minLineConfidence: 0.30,
            allowInverted: false
        )

        if cwRes.text.isEmpty && ccwRes.text.isEmpty {
            return MarginOrientationChoice(text: "", score: 0, usedClockwise: preferClockwiseOnTie)
        }
        if cwRes.text.isEmpty {
            return MarginOrientationChoice(text: ccwRes.text, score: ccwRes.score, usedClockwise: false)
        }
        if ccwRes.text.isEmpty {
            return MarginOrientationChoice(text: cwRes.text, score: cwRes.score, usedClockwise: true)
        }

        let tieBias = preferClockwiseOnTie ? 0.04 : -0.04
        if cwRes.score + tieBias >= ccwRes.score {
            return MarginOrientationChoice(text: cwRes.text, score: cwRes.score, usedClockwise: true)
        } else {
            return MarginOrientationChoice(text: ccwRes.text, score: ccwRes.score, usedClockwise: false)
        }
    }

    /// 下部キャプション帯を左・右のオーバーラップタイルへ分割して OCR し、重複を排除して結合する。
    /// 19 世紀ステレオカードでは右半分のみに小さな活字キャプションが置かれることが多く、
    /// 全幅 5000px をそのまま Vision に渡すと小活字が縮小消失するためタイル分割が不可欠。
    private static func recognizeBottomCaptionStrip(
        rgb: [UInt8],
        srcW: Int,
        srcH: Int,
        x0: Int,
        x1: Int,
        midX: Int,
        y0: Int,
        y1: Int,
        allowInverted: Bool,
        minLineConfidence: Double,
        minAlnumCount: Int
    ) -> String {
        let totalW = x1 - x0
        let stripH = y1 - y0
        guard totalW >= 24, stripH >= 12 else { return "" }

        let overlap = max(totalW / 7, stripH * 3)
        let splitMid = max(x0 + totalW / 3, min(x1 - totalW / 3, midX))

        // 右半分（ステレオカードキャプション最頻出）と左半分を個別に OCR
        let rightX0 = max(x0, splitMid - overlap)
        let rightSub = cropSubRectRGB(rgb, srcW: srcW, srcH: srcH, x0: rightX0, y0: y0, cw: x1 - rightX0, ch: stripH)
        let rightTrim = allowInverted
            ? rightSub
            : trimDarkOuterScanBorder(rightSub.rgb, width: rightSub.w, height: rightSub.h, trimLeft: false, trimRight: false, trimTop: false, trimBottom: true)
        let rightRes = performEnhancedVisionOCRWithScore(
            rgb: rightTrim.rgb,
            width: rightTrim.w,
            height: rightTrim.h,
            joinSeparator: " ",
            minAlnumCount: minAlnumCount,
            minLineConfidence: minLineConfidence,
            allowInverted: allowInverted
        )

        let leftX1 = min(x1, splitMid + overlap)
        let leftSub = cropSubRectRGB(rgb, srcW: srcW, srcH: srcH, x0: x0, y0: y0, cw: leftX1 - x0, ch: stripH)
        let leftTrim = allowInverted
            ? leftSub
            : trimDarkOuterScanBorder(leftSub.rgb, width: leftSub.w, height: leftSub.h, trimLeft: false, trimRight: false, trimTop: false, trimBottom: true)
        let leftRes = performEnhancedVisionOCRWithScore(
            rgb: leftTrim.rgb,
            width: leftTrim.w,
            height: leftTrim.h,
            joinSeparator: " ",
            minAlnumCount: minAlnumCount,
            minLineConfidence: minLineConfidence,
            allowInverted: allowInverted
        )

        // 中央をまたぐ単一行キャプション（例: 中央揃え）も漏らさないよう、左右が薄い場合または両方ある場合に中央タイルも確認
        let centerHalfW = max(totalW / 3, stripH * 4)
        let centerX0 = max(x0, splitMid - centerHalfW)
        let centerX1 = min(x1, splitMid + centerHalfW)
        var centerRes: (text: String, score: Double) = ("", 0)
        if (leftRes.text.isEmpty && rightRes.text.isEmpty) || (!leftRes.text.isEmpty && !rightRes.text.isEmpty) {
            let centerSub = cropSubRectRGB(rgb, srcW: srcW, srcH: srcH, x0: centerX0, y0: y0, cw: centerX1 - centerX0, ch: stripH)
            let centerTrim = allowInverted
                ? centerSub
                : trimDarkOuterScanBorder(centerSub.rgb, width: centerSub.w, height: centerSub.h, trimLeft: false, trimRight: false, trimTop: false, trimBottom: true)
            centerRes = performEnhancedVisionOCRWithScore(
                rgb: centerTrim.rgb,
                width: centerTrim.w,
                height: centerTrim.h,
                joinSeparator: " ",
                minAlnumCount: minAlnumCount,
                minLineConfidence: minLineConfidence,
                allowInverted: allowInverted
            )
        }

        // 重複排除して最良候補を選択・結合
        let lText = leftRes.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let rText = rightRes.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cText = centerRes.text.trimmingCharacters(in: .whitespacesAndNewlines)

        if lText.isEmpty && rText.isEmpty {
            return cText
        }
        if lText.isEmpty {
            return (cText.count > rText.count + 8 && centerRes.score > rightRes.score + 0.1) ? cText : rText
        }
        if rText.isEmpty {
            return (cText.count > lText.count + 8 && centerRes.score > leftRes.score + 0.1) ? cText : lText
        }

        let lLower = lText.lowercased()
        let rLower = rText.lowercased()
        if rLower.contains(lLower) { return rText }
        if lLower.contains(rLower) { return lText }
        // オーバーラップ境界で左タイルに右キャプション先頭断片（例: "72021-Joss Bell C"）が重複した場合を除去
        let lWords = lLower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 3 }
        let rWords = Set(rLower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 3 })
        if !lWords.isEmpty && lText.count < rText.count {
            let sharedCount = lWords.filter { rWords.contains($0) }.count
            if Double(sharedCount) / Double(lWords.count) >= 0.5 {
                return rText
            }
        }
        // 左側が単なる短い番号（例: "2" やノイズ）で右側が本格的なキャプションなら右を優先
        if lText.count <= 4 && rText.count >= 16 {
            return rText
        }
        if !cText.isEmpty && centerRes.score > max(leftRes.score, rightRes.score) + 0.15 && cText.count >= max(lText.count, rText.count) {
            return cText
        }
        return "\(lText) \(rText)"
    }

    /// フラットベッドスキャン（LoC 等）のカード外周にある暗い黒背景帯をトリミングする。
    /// 暗帯が残っていると 2%tile 正規化とテキスト検出が黒境界に引っ張られて文字が消失するため、最大 22% まで自動除去する。
    private static func trimDarkOuterScanBorder(
        _ rgb: [UInt8],
        width: Int,
        height: Int,
        trimLeft: Bool,
        trimRight: Bool,
        trimTop: Bool,
        trimBottom: Bool
    ) -> (rgb: [UInt8], w: Int, h: Int) {
        guard width >= 16, height >= 16, rgb.count >= width * height * 3 else {
            return (rgb, width, height)
        }

        // 中央領域の中央値輝度から台紙の明るさを推定
        var centerLumas: [Double] = []
        let cx0 = width / 4, cx1 = max(cx0 + 1, (width * 3) / 4)
        let cy0 = height / 4, cy1 = max(cy0 + 1, (height * 3) / 4)
        let stepX = max(1, (cx1 - cx0) / 16)
        let stepY = max(1, (cy1 - cy0) / 16)
        var y = cy0
        while y < cy1 {
            var x = cx0
            while x < cx1 {
                let i = (y * width + x) * 3
                let l = 0.299 * Double(rgb[i]) + 0.587 * Double(rgb[i + 1]) + 0.114 * Double(rgb[i + 2])
                centerLumas.append(l)
                x += stepX
            }
            y += stepY
        }
        guard !centerLumas.isEmpty else { return (rgb, width, height) }
        centerLumas.sort()
        let mountLuma = centerLumas[centerLumas.count / 2]
        // 台紙自体が非常に暗いカード（黒台紙）では外周トリミングしない
        guard mountLuma >= 65.0 else { return (rgb, width, height) }
        let darkThreshold = min(58.0, mountLuma * 0.42)

        func colMedianLuma(_ col: Int) -> Double {
            var vals: [Double] = []
            let sy = max(1, height / 32)
            var r = height / 10
            let rEnd = max(r + 1, height - height / 10)
            while r < rEnd {
                let i = (r * width + col) * 3
                vals.append(0.299 * Double(rgb[i]) + 0.587 * Double(rgb[i + 1]) + 0.114 * Double(rgb[i + 2]))
                r += sy
            }
            vals.sort()
            return vals.isEmpty ? mountLuma : vals[vals.count / 2]
        }

        func rowMedianLuma(_ row: Int) -> Double {
            var vals: [Double] = []
            let sx = max(1, width / 32)
            var c = width / 10
            let cEnd = max(c + 1, width - width / 10)
            while c < cEnd {
                let i = (row * width + c) * 3
                vals.append(0.299 * Double(rgb[i]) + 0.587 * Double(rgb[i + 1]) + 0.114 * Double(rgb[i + 2]))
                c += sx
            }
            vals.sort()
            return vals.isEmpty ? mountLuma : vals[vals.count / 2]
        }

        let maxTrimX = Int(Double(width) * 0.28)
        let maxTrimY = Int(Double(height) * 0.22)
        var x0 = 0
        var x1 = width
        var y0 = 0
        var y1 = height

        if trimLeft {
            while x0 < maxTrimX && colMedianLuma(x0) < darkThreshold { x0 += 1 }
            if x0 > 0 { x0 = min(maxTrimX, x0 + 4) }
        }
        if trimRight {
            var trimmed = 0
            while trimmed < maxTrimX && colMedianLuma(x1 - 1) < darkThreshold {
                x1 -= 1
                trimmed += 1
            }
            if trimmed > 0 { x1 = max(x0 + 12, x1 - 4) }
        }
        if trimTop {
            while y0 < maxTrimY && rowMedianLuma(y0) < darkThreshold { y0 += 1 }
            if y0 > 0 { y0 = min(maxTrimY, y0 + 3) }
        }
        if trimBottom {
            var trimmed = 0
            while trimmed < maxTrimY && rowMedianLuma(y1 - 1) < darkThreshold {
                y1 -= 1
                trimmed += 1
            }
            if trimmed > 0 { y1 = max(y0 + 12, y1 - 3) }
        }

        guard x1 - x0 >= 12, y1 - y0 >= 12 else { return (rgb, width, height) }
        if x0 == 0 && y0 == 0 && x1 == width && y1 == height {
            return (rgb, width, height)
        }
        return cropSubRectRGB(rgb, srcW: width, srcH: height, x0: x0, y0: y0, cw: x1 - x0, ch: y1 - y0)
    }

    private static let stereoCardCustomWords: [String] = [
        "Keystone View Company", "Underwood & Underwood", "H. C. White Co.",
        "Strohmeyer & Wyman", "B. W. Kilburn", "Berry, Kelley & Chadwick",
        "Griffith & Griffith", "Universal Photo Art Co.", "The Universal Photo Art Co.",
        "C. H. Graves", "International View Co.", "American Stereoscopic",
        "Meadville, Pa.", "Decatur, Ill.", "Naperville, Ill.", "Philadelphia",
        "Hamburg", "St. Louis", "Galveston", "Tien-Tsin", "China",
        "Manufacturers", "Publishers", "Works and Studios", "Studios & Offices",
        "Supply and Distributing Offices", "Publisher and General Manager",
        "Littleton, N. H.", "Westwood, N. J.", "Arlington, N. J.", "Washington, D. C.",
        "Toronto-Canada", "Ottawa-Kansas", "B. L. Singley", "C. L. Wasson",
        "New York", "London", "Toronto", "Ottawa", "Kan.", "Pa.", "N. H.", "N. Y.", "R. I.", "U. S. A.",
        "Copyright", "Copyrighted", "Printed in England", "Printed in U. S. A.",
        "Made in U. S. A.", "Yerkes Observatory", "Thompson's Falls", "Conway",
        "Providence", "The Arcade", "Interior", "Stereoscopic", "Views"
    ]

    private static let stereoCardDictionaryTokens: Set<String> = [
        "underwood", "keystone", "company", "publishers", "manufacturers", "studios", "works",
        "universal", "photo", "graves", "international", "view", "copyright", "copyrighted",
        "philadelphia", "new", "york", "london", "hamburg", "toronto", "canada", "ottawa",
        "kansas", "arlington", "littleton", "washington", "meadville", "decatur", "naperville",
        "louis", "galveston", "flood", "china", "japan", "kyoto", "paris", "berlin", "usa",
        "singley", "wasson", "white", "kilburn", "griffith", "strohmeyer", "wyman", "offices",
        "supply", "distributing", "general", "manager", "admiral", "parade", "church", "temple",
        "bell", "captured", "allied", "forces", "sept", "july", "may", "disaster", "commissary"
    ]

    /// 暗いグレー台紙・淡い筆記体・白抜き活字でも高精度に認識できるよう、
    /// パス0（無加工自然画像）＋パス1（穏やか輝度正規化 γ=1.15）＋パス2（色差強調）＋必要時パス3（反転）の
    /// マルチパスアンサンブルで Vision OCR を実行し、テキストと品質スコアを返す。
    private static func performEnhancedVisionOCRWithScore(
        rgb: [UInt8],
        width: Int,
        height: Int,
        joinSeparator: String,
        minAlnumCount: Int = 2,
        minLineConfidence: Double = 0.28,
        allowInverted: Bool = false
    ) -> (text: String, score: Double) {
        guard let stats = StereoCardOCRPreprocessor.analyzeMountAndRedWatermark(rgb: rgb, width: width, height: height) else {
            return ("", 0)
        }
        let count = width * height
        let luma = stats.luma
        let rArr = stats.rArr
        let gArr = stats.gArr
        let bArr = stats.bArr
        let watermarkMask = stats.watermarkMask
        let my = stats.marginY
        let mx = stats.marginX
        let sampleStride = stats.sampleStride
        let fallbackLuma = stats.sortedInnerLuma
        let bg = stats.bgLuma
        let fg = stats.fgLuma
        let span = stats.span
        let bgR = stats.bgR
        let bgG = stats.bgG
        let bgB = stats.bgB
        let fillBG = stats.fillBG

        // 十分な余白を付与して細長アスペクト比による Vision テキスト検出失敗を防ぐ
        let padX = max(40, min(100, height / 3))
        let padY = max(48, min(140, height / 2))
        let pw = width + padX * 2
        let ph = height + padY * 2

        func makePaddedRGBCGImage(bgFill: (UInt8, UInt8, UInt8), pixelAt: (Int) -> (UInt8, UInt8, UInt8)) -> CGImage? {
            var rgba = [UInt8](repeating: 255, count: pw * ph * 4)
            for i in 0..<(pw * ph) {
                let o = i * 4
                rgba[o]     = bgFill.0
                rgba[o + 1] = bgFill.1
                rgba[o + 2] = bgFill.2
                rgba[o + 3] = 255
            }
            for y in 0..<height {
                let srcRow = y * width
                let dstRow = (y + padY) * pw + padX
                for x in 0..<width {
                    let p = pixelAt(srcRow + x)
                    let di = (dstRow + x) * 4
                    rgba[di]     = p.0
                    rgba[di + 1] = p.1
                    rgba[di + 2] = p.2
                    rgba[di + 3] = 255
                }
            }
            guard let cfData = CFDataCreate(kCFAllocatorDefault, rgba, rgba.count),
                  let provider = CGDataProvider(data: cfData),
                  let baseCG = CGImage(
                      width: pw,
                      height: ph,
                      bitsPerComponent: 8,
                      bitsPerPixel: 32,
                      bytesPerRow: pw * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                      provider: provider,
                      decode: nil,
                      shouldInterpolate: true,
                      intent: .defaultIntent
                  ) else { return nil }

            // 小文字・クラシック活字の潰れを防ぐため、低解像度 ROI は最大 3 倍までアップサンプリング
            let maxSide = max(pw, ph)
            let scale = min(3, max(1, 2200 / max(1, maxSide)))
            guard scale > 1 else { return baseCG }
            let upW = pw * scale
            let upH = ph * scale
            guard let ctx = CGContext(
                data: nil,
                width: upW,
                height: upH,
                bitsPerComponent: 8,
                bytesPerRow: upW * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return baseCG }
            ctx.interpolationQuality = .high
            ctx.draw(baseCG, in: CGRect(x: 0, y: 0, width: upW, height: upH))
            return ctx.makeImage() ?? baseCG
        }

        func runVisionOCR(on cgImage: CGImage) -> (text: String, score: Double) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = ["en-US", "fr-FR", "de-DE"]
            request.customWords = stereoCardCustomWords
            // 小さい活字キャプション（帯高さの数 %）を見落とさないよう最小文字高さを低めに設定
            request.minimumTextHeight = 0.012

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
                guard let observations = request.results else { return ("", 0) }
                let sortedObs = observations.sorted { $0.boundingBox.midY > $1.boundingBox.midY }
                var validLines: [String] = []
                var confSum = 0.0
                for obs in sortedObs {
                    guard let cand = obs.topCandidates(1).first else { continue }
                    let line = cand.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !line.isEmpty else { continue }
                    let alnumCount = line.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
                    guard alnumCount >= minAlnumCount else { continue }
                    let conf = Double(cand.confidence)
                    if conf < minLineConfidence { continue }
                    let upper = line.uppercased()
                    if upper.contains("PROTECTED") || upper.contains("TED IMAG") || upper.contains("WATERMARK") || upper.contains("CONTENT COPY") {
                        continue
                    }
                    validLines.append(line)
                    confSum += conf
                }
                guard !validLines.isEmpty else { return ("", 0) }
                let text = validLines.joined(separator: joinSeparator)
                let score = scoreRecognizedText(text: text, confSum: confSum, lineCount: validLines.count)
                return (text, score)
            } catch {
                return ("", 0)
            }
        }

        var bestText = ""
        var bestScore = -1.0

        func consider(_ candidate: (text: String, score: Double), bias: Double = 0.0) {
            guard !candidate.text.isEmpty else { return }
            if candidate.score + bias > bestScore {
                bestText = candidate.text
                bestScore = candidate.score + bias
            }
        }

        // パス 0: 自然な元カラー画像（赤透かしのみ背景埋め・細線筆記体や鮮明活字でストローク欠損ゼロ）
        if let naturalCG = makePaddedRGBCGImage(bgFill: fillBG, pixelAt: { idx in
            if watermarkMask[idx] { return fillBG }
            let si = idx * 3
            return (rgb[si], rgb[si + 1], rgb[si + 2])
        }) {
            consider(runVisionOCR(on: naturalCG), bias: 0.04)
        }

        // パス 1: 穏やかな輝度正規化（γ=1.15 で暗い細線インクを飛ばさず強調）
        if let lumaCG = makePaddedRGBCGImage(bgFill: (248, 248, 248), pixelAt: { idx in
            let v = watermarkMask[idx] ? bg : luma[idx]
            let norm = min(1.0, max(0.0, (v - fg) / span))
            let u8 = UInt8(min(248.0, max(0.0, pow(norm, 1.15) * 248.0)))
            return (u8, u8, u8)
        }) {
            consider(runVisionOCR(on: lumaCG))
        }

        // パス 2: 色差強調（青緑スタンプ・淡色インク・鉛筆手書き向け。パス 0/1 で高スコアが出ていない場合のみ実行して高速化）
        if bestScore < 1.35 {
            var colorDist = [Double](repeating: 0, count: count)
            var innerDists: [Double] = []
            var dsy = my
            while dsy < height - my {
                var dsx = mx
                while dsx < width - mx {
                    let idx = dsy * width + dsx
                    if !watermarkMask[idx] && luma[idx] > 36.0 {
                        let dr = rArr[idx] - bgR, dg = gArr[idx] - bgG, db = bArr[idx] - bgB
                        innerDists.append(sqrt(dr * dr + dg * dg + db * db))
                    }
                    dsx += sampleStride
                }
                dsy += sampleStride
            }
            for i in 0..<count where !watermarkMask[i] {
                let dr = rArr[i] - bgR, dg = gArr[i] - bgG, db = bArr[i] - bgB
                colorDist[i] = sqrt(dr * dr + dg * dg + db * db)
            }
            let sortedDists = innerDists.sorted()
            let distPeak = sortedDists.isEmpty ? 40.0 : sortedDists[min(sortedDists.count - 1, Int(Double(sortedDists.count) * 0.985))]
            let distSpan = max(18.0, distPeak)

            if let colorCG = makePaddedRGBCGImage(bgFill: (250, 250, 250), pixelAt: { idx in
                if watermarkMask[idx] { return (250, 250, 250) }
                let norm = min(1.0, max(0.0, colorDist[idx] / distSpan))
                let inv = 1.0 - pow(norm, 0.95)
                let u8 = UInt8(min(250.0, max(0.0, inv * 250.0)))
                return (u8, u8, u8)
            }) {
                consider(runVisionOCR(on: colorCG), bias: -0.02)
            }
        }

        // パス 3: 反転パス（暗帯上の白抜き文字専用、例: `5441 Galveston Flood...`）
        if allowInverted {
            let hi = fallbackLuma[min(fallbackLuma.count - 1, Int(Double(fallbackLuma.count) * 0.98))]
            let lo = fallbackLuma[max(0, Int(Double(fallbackLuma.count) * 0.25))]
            let invSpan = max(24.0, hi - lo)
            if let invCG = makePaddedRGBCGImage(bgFill: (248, 248, 248), pixelAt: { idx in
                let norm = min(1.0, max(0.0, (luma[idx] - lo) / invSpan))
                let inv = 1.0 - pow(norm, 1.1)
                let u8 = UInt8(min(248.0, max(0.0, inv * 248.0)))
                return (u8, u8, u8)
            }) {
                consider(runVisionOCR(on: invCG), bias: 0.02)
            }
        }

        return (bestText, max(0, bestScore))
    }

    /// OCR 候補文字列の品質スコア（confidence 合計＋有効英数字比率＋単語/辞書マッチ）を算出する
    private static func scoreRecognizedText(text: String, confSum: Double, lineCount: Int) -> Double {
        guard !text.isEmpty, lineCount > 0 else { return 0 }
        let scalars = Array(text.unicodeScalars)
        let nonSpaceCount = scalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count
        guard nonSpaceCount > 0 else { return 0 }

        let letterCount = scalars.filter { CharacterSet.letters.contains($0) }.count
        let alnumCount = scalars.filter { CharacterSet.alphanumerics.contains($0) }.count
        let validRatio = Double(alnumCount) / Double(nonSpaceCount)
        let letterRatio = Double(letterCount) / Double(nonSpaceCount)

        // 英数字・記号まみれのゴミ（例: "17 / = %"）を抑え、意味のある語・辞書一致を高く評価
        let words = text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
        let dictHits = words.filter { stereoCardDictionaryTokens.contains($0) }.count
        let longWordHits = words.filter { $0.count >= 4 }.count

        let avgConf = confSum / Double(lineCount)
        let confBonus = min(1.2, confSum * 0.35)
        let lenBonus = min(0.75, Double(alnumCount) / 48.0)
        let dictBonus = min(0.90, Double(dictHits) * 0.18)
        let wordBonus = min(0.35, Double(longWordHits) * 0.05)

        return avgConf + confBonus + (validRatio * 0.35) + (letterRatio * 0.25) + lenBonus + dictBonus + wordBonus
    }

    // MARK: - 画像変換・ユーティリティ

    /// プリント枠 (dw × dh) に対してアスペクト比を維持しつつ中央クロップ充填（Aspect Fill）でリサイズする
    private static func resizeAspectFillRGB(_ src: [UInt8], sw: Int, sh: Int, dw: Int, dh: Int) -> [UInt8] {
        guard dw > 0, dh > 0, sw > 0, sh > 0 else { return [] }
        if sw == dw && sh == dh { return src }
        let scale = max(Double(dw) / Double(sw), Double(dh) / Double(sh))
        let cropW = min(Double(sw), Double(dw) / scale)
        let cropH = min(Double(sh), Double(dh) / scale)
        let startX = (Double(sw) - cropW) * 0.5
        let startY = (Double(sh) - cropH) * 0.5

        var dst = [UInt8](repeating: 0, count: dw * dh * 3)
        let scaleX = Float(cropW) / Float(dw)
        let scaleY = Float(cropH) / Float(dh)
        let offX = Float(startX)
        let offY = Float(startY)

        src.withUnsafeBufferPointer { sPtr in
            dst.withUnsafeMutableBufferPointer { dPtr in
                guard let s = sPtr.baseAddress, let d = dPtr.baseAddress else { return }
                for y in 0..<dh {
                    let fy = min(Float(sh - 1), max(0.0, offY + (Float(y) + 0.5) * scaleY - 0.5))
                    let y0 = Int(fy), y1 = min(y0 + 1, sh - 1)
                    let ay = fy - Float(y0)
                    let row0 = y0 * sw * 3
                    let row1 = y1 * sw * 3
                    let dRow = y * dw * 3
                    for x in 0..<dw {
                        let fx = min(Float(sw - 1), max(0.0, offX + (Float(x) + 0.5) * scaleX - 0.5))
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

    private static func convertMountToRGBA(
        canvasRGB: [UInt8],
        width: Int,
        height: Int,
        roundedCorners: Bool,
        transparentCorners: Bool
    ) -> [UInt8] {
        let count = width * height
        var rgba = [UInt8](repeating: 255, count: count * 4)
        let cornerR = roundedCorners ? (Double(height) * 0.045) : 0.0
        let w = Double(width)
        let h = Double(height)

        for y in 0..<height {
            let fy = Double(y) + 0.5
            for x in 0..<width {
                let fx = Double(x) + 0.5
                let si = (y * width + x) * 3
                let di = (y * width + x) * 4

                var alpha = 1.0
                if roundedCorners && cornerR > 1.0 {
                    alpha = archCornerAlpha(x: fx, y: fy, w: w, h: h, topRx: cornerR, topRy: cornerR, botRx: cornerR, botRy: cornerR)
                }

                if transparentCorners {
                    rgba[di]     = canvasRGB[si]
                    rgba[di + 1] = canvasRGB[si + 1]
                    rgba[di + 2] = canvasRGB[si + 2]
                    rgba[di + 3] = UInt8(max(0, min(255, Int((alpha * 255.0).rounded()))))
                } else {
                    let bg: Double = 18.0
                    let inv = 1.0 - alpha
                    rgba[di]     = UInt8(max(0, min(255, Int((Double(canvasRGB[si])     * alpha + bg * inv).rounded()))))
                    rgba[di + 1] = UInt8(max(0, min(255, Int((Double(canvasRGB[si + 1]) * alpha + bg * inv).rounded()))))
                    rgba[di + 2] = UInt8(max(0, min(255, Int((Double(canvasRGB[si + 2]) * alpha + bg * inv).rounded()))))
                    rgba[di + 3] = 255
                }
            }
        }
        return rgba
    }

    private static func paperGrainNoise(x: Int, y: Int, seed: UInt64) -> Double {
        var h = UInt64(bitPattern: Int64(x &* 374761393 &+ y &* 668265263)) ^ seed
        h = (h ^ (h >> 13)) &* 1274126177
        h = h ^ (h >> 16)
        return (Double(h & 0xFFFF) / 32767.5) - 1.0 // -1.0 ... +1.0
    }

    private static func cropSubRectRGB(_ src: [UInt8], srcW: Int, srcH: Int, x0: Int, y0: Int, cw: Int, ch: Int) -> (rgb: [UInt8], w: Int, h: Int) {
        let sx0 = max(0, min(srcW - 1, x0))
        let sy0 = max(0, min(srcH - 1, y0))
        let sx1 = max(sx0 + 1, min(srcW, x0 + cw))
        let sy1 = max(sy0 + 1, min(srcH, y0 + ch))
        let w = sx1 - sx0
        let h = sy1 - sy0
        var out = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            let sRow = ((sy0 + y) * srcW + sx0) * 3
            let dRow = y * w * 3
            out[dRow..<(dRow + w * 3)] = src[sRow..<(sRow + w * 3)]
        }
        return (out, w, h)
    }

    private static func rotate90ClockwiseRGB(_ src: [UInt8], width: Int, height: Int) -> (rgb: [UInt8], w: Int, h: Int) {
        let nw = height
        let nh = width
        var out = [UInt8](repeating: 0, count: nw * nh * 3)
        for y in 0..<height {
            for x in 0..<width {
                let sIdx = (y * width + x) * 3
                let nx = height - 1 - y
                let ny = x
                let dIdx = (ny * nw + nx) * 3
                out[dIdx]     = src[sIdx]
                out[dIdx + 1] = src[sIdx + 1]
                out[dIdx + 2] = src[sIdx + 2]
            }
        }
        return (out, nw, nh)
    }

    private static func rotate90CounterClockwiseRGB(_ src: [UInt8], width: Int, height: Int) -> (rgb: [UInt8], w: Int, h: Int) {
        let nw = height
        let nh = width
        var out = [UInt8](repeating: 0, count: nw * nh * 3)
        for y in 0..<height {
            for x in 0..<width {
                let sIdx = (y * width + x) * 3
                let nx = y
                let ny = width - 1 - x
                let dIdx = (ny * nw + nx) * 3
                out[dIdx]     = src[sIdx]
                out[dIdx + 1] = src[sIdx + 1]
                out[dIdx + 2] = src[sIdx + 2]
            }
        }
        return (out, nw, nh)
    }

    private static func resizeBilinearRGB(_ src: [UInt8], sw: Int, sh: Int, dw: Int, dh: Int) -> [UInt8] {
        guard dw > 0, dh > 0, sw > 0, sh > 0 else { return [] }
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

    private static func resizeBilinearMask8(_ src: [UInt8], sw: Int, sh: Int, dw: Int, dh: Int) -> [UInt8] {
        guard dw > 0, dh > 0, sw > 0, sh > 0, src.count >= sw * sh else { return [] }
        if sw == dw && sh == dh { return Array(src.prefix(dw * dh)) }
        var dst = [UInt8](repeating: 0, count: dw * dh)
        let scaleX = Float(sw) / Float(dw), scaleY = Float(sh) / Float(dh)
        src.withUnsafeBufferPointer { sPtr in
            dst.withUnsafeMutableBufferPointer { dPtr in
                guard let s = sPtr.baseAddress, let d = dPtr.baseAddress else { return }
                for y in 0..<dh {
                    let fy = max(0.0, min(Float(sh - 1), (Float(y) + 0.5) * scaleY - 0.5))
                    let y0 = Int(fy), y1 = min(y0 + 1, sh - 1)
                    let ay = fy - Float(y0)
                    let row0 = y0 * sw
                    let row1 = y1 * sw
                    let dRow = y * dw
                    for x in 0..<dw {
                        let fx = max(0.0, min(Float(sw - 1), (Float(x) + 0.5) * scaleX - 0.5))
                        let x0 = Int(fx), x1 = min(x0 + 1, sw - 1)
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

    private static func cropRectRGB(_ src: [UInt8], sw: Int, sh: Int, x0: Int, y0: Int, cw: Int, ch: Int) -> [UInt8] {
        guard cw > 0, ch > 0, x0 >= 0, y0 >= 0, x0 + cw <= sw, y0 + ch <= sh else { return src }
        var dst = [UInt8](repeating: 0, count: cw * ch * 3)
        let rowBytes = cw * 3
        src.withUnsafeBytes { sRaw in
            dst.withUnsafeMutableBytes { dRaw in
                guard let sBase = sRaw.baseAddress, let dBase = dRaw.baseAddress else { return }
                for y in 0..<ch {
                    let sOff = ((y0 + y) * sw + x0) * 3
                    let dOff = y * rowBytes
                    memcpy(dBase.advanced(by: dOff), sBase.advanced(by: sOff), rowBytes)
                }
            }
        }
        return dst
    }

    private static func cropRectMask8(_ src: [UInt8], sw: Int, sh: Int, x0: Int, y0: Int, cw: Int, ch: Int) -> [UInt8] {
        guard cw > 0, ch > 0, x0 >= 0, y0 >= 0, x0 + cw <= sw, y0 + ch <= sh else { return src }
        var dst = [UInt8](repeating: 0, count: cw * ch)
        src.withUnsafeBytes { sRaw in
            dst.withUnsafeMutableBytes { dRaw in
                guard let sBase = sRaw.baseAddress, let dBase = dRaw.baseAddress else { return }
                for y in 0..<ch {
                    let sOff = (y0 + y) * sw + x0
                    let dOff = y * cw
                    memcpy(dBase.advanced(by: dOff), sBase.advanced(by: sOff), cw)
                }
            }
        }
        return dst
    }
}

// MARK: - Shared Warm-Mount-Safe OCR Preprocessor (Front & Verso)

/// 表面 4 領域 OCR と裏面専用 OCR（`StereoCardVersoAnalyzer`）で共有する
/// 暖色台紙セーフ赤透かし除去（台紙中央値偏差＋面積比 12% 未満ガード）および穏やか輝度正規化ユーティリティ。
enum StereoCardOCRPreprocessor {
    struct MountStats {
        let luma: [Double]
        let rArr: [Double]
        let gArr: [Double]
        let bArr: [Double]
        let watermarkMask: [Bool]
        let marginX: Int
        let marginY: Int
        let sampleStride: Int
        let sortedInnerLuma: [Double]
        let bgLuma: Double
        let fgLuma: Double
        let span: Double
        let bgR: Double
        let bgG: Double
        let bgB: Double
        let fillBG: (UInt8, UInt8, UInt8)
    }

    static func analyzeMountAndRedWatermark(
        rgb: [UInt8],
        width: Int,
        height: Int
    ) -> MountStats? {
        guard width >= 8, height >= 8, rgb.count >= width * height * 3 else { return nil }
        let count = width * height
        var luma = [Double](repeating: 0, count: count)
        var rArr = [Double](repeating: 0, count: count)
        var gArr = [Double](repeating: 0, count: count)
        var bArr = [Double](repeating: 0, count: count)

        for i in 0..<count {
            let si = i * 3
            let r = Double(rgb[si])
            let g = Double(rgb[si + 1])
            let b = Double(rgb[si + 2])
            rArr[i] = r
            gArr[i] = g
            bArr[i] = b
            luma[i] = 0.299 * r + 0.587 * g + 0.114 * b
        }

        // 先に内部ピクセルのサブサンプルから台紙の代表 RGB（中央値）を推定する。
        // 19 世紀のバフ・サーモン・黄土色・黄色・ピンク台紙自体を赤透かしと誤認しないため、
        // 赤透かし検出は「台紙中央値からの明確な赤色偏差」かつ「高彩度赤」かつ「面積比 12% 未満」に厳格限定する。
        let mx = max(1, width / 20)
        let my = max(1, height / 10)
        let sampleStride = max(1, Int(sqrt(Double(count) / 16000.0)))
        var sampleRs: [Double] = []
        var sampleGs: [Double] = []
        var sy0 = my
        while sy0 < height - my {
            var sx0 = mx
            while sx0 < width - mx {
                let idx = sy0 * width + sx0
                if luma[idx] > 36.0 {
                    sampleRs.append(rArr[idx])
                    sampleGs.append(gArr[idx])
                }
                sx0 += sampleStride
            }
            sy0 += sampleStride
        }
        let prelimBgR = sampleRs.isEmpty ? 200.0 : sampleRs.sorted()[sampleRs.count / 2]
        let prelimBgG = sampleGs.isEmpty ? 190.0 : sampleGs.sorted()[sampleGs.count / 2]

        var isRedWatermark = [Bool](repeating: false, count: count)
        var redHitCount = 0
        for i in 0..<count {
            let r = rArr[i], g = gArr[i], b = bArr[i]
            let isVividRed = r >= 150.0 && (r - g) >= 75.0 && (r - b) >= 75.0 && g <= 125.0
            let isRedShiftFromMount = (r - prelimBgR) >= 20.0 && (prelimBgG - g) >= 45.0
            if isVividRed && isRedShiftFromMount {
                isRedWatermark[i] = true
                redHitCount += 1
            }
        }
        // 面積比が 12% 以上なら台紙そのものの色の可能性が高いため透かしマスクを無効化する
        var watermarkMask = [Bool](repeating: false, count: count)
        if redHitCount > 0 && Double(redHitCount) / Double(max(1, count)) < 0.12 {
            watermarkMask = isRedWatermark
            for y in 0..<height {
                let y0 = max(0, y - 2), y1 = min(height - 1, y + 2)
                for x in 0..<width {
                    guard isRedWatermark[y * width + x] else { continue }
                    let x0 = max(0, x - 2), x1 = min(width - 1, x + 2)
                    for ny in y0...y1 {
                        let rowOff = ny * width
                        for nx in x0...x1 {
                            watermarkMask[rowOff + nx] = true
                        }
                    }
                }
            }
        }

        // 外周の黒フチ・赤透かしを除いた内部ピクセルから背景RGB・背景輝度（75%tile）と文字輝度（2%tile）を推定
        var innerLumas: [Double] = []
        var innerRs: [Double] = []
        var innerGs: [Double] = []
        var innerBs: [Double] = []
        var sy = my
        while sy < height - my {
            var sx = mx
            while sx < width - mx {
                let idx = sy * width + sx
                if !watermarkMask[idx] {
                    let v = luma[idx]
                    if v > 36.0 {
                        innerLumas.append(v)
                        innerRs.append(rArr[idx])
                        innerGs.append(gArr[idx])
                        innerBs.append(bArr[idx])
                    }
                }
                sx += sampleStride
            }
            sy += sampleStride
        }
        let sorted = (innerLumas.isEmpty ? luma.filter { $0 > 12.0 } : innerLumas).sorted()
        let fallbackLuma = sorted.isEmpty ? [180.0] : sorted
        let bg = fallbackLuma[min(fallbackLuma.count - 1, Int(Double(fallbackLuma.count) * 0.75))]
        let fg = fallbackLuma[max(0, Int(Double(fallbackLuma.count) * 0.02))]
        let span = max(20.0, bg - fg)

        let bgR = innerRs.isEmpty ? bg : innerRs.sorted()[innerRs.count / 2]
        let bgG = innerGs.isEmpty ? bg : innerGs.sorted()[innerGs.count / 2]
        let bgB = innerBs.isEmpty ? bg : innerBs.sorted()[innerBs.count / 2]
        let fillBG = (
            UInt8(min(255, max(0, Int(bgR.rounded())))),
            UInt8(min(255, max(0, Int(bgG.rounded())))),
            UInt8(min(255, max(0, Int(bgB.rounded()))))
        )

        return MountStats(
            luma: luma,
            rArr: rArr,
            gArr: gArr,
            bArr: bArr,
            watermarkMask: watermarkMask,
            marginX: mx,
            marginY: my,
            sampleStride: sampleStride,
            sortedInnerLuma: fallbackLuma,
            bgLuma: bg,
            fgLuma: fg,
            span: span,
            bgR: bgR,
            bgG: bgG,
            bgB: bgB,
            fillBG: fillBG
        )
    }

    /// 赤透かし・赤スタンプのみ台紙色で安全に埋めた自然カラー CGImage を生成する
    static func makeWatermarkCleanedNaturalCGImage(
        rgb: [UInt8],
        stats: MountStats,
        width: Int,
        height: Int
    ) -> CGImage? {
        let count = width * height
        guard rgb.count >= count * 3 else { return nil }
        var rgba = [UInt8](repeating: 255, count: count * 4)
        let fill = stats.fillBG
        for i in 0..<count {
            let d = i * 4
            if stats.watermarkMask[i] {
                rgba[d]     = fill.0
                rgba[d + 1] = fill.1
                rgba[d + 2] = fill.2
            } else {
                let s = i * 3
                rgba[d]     = rgb[s]
                rgba[d + 1] = rgb[s + 1]
                rgba[d + 2] = rgb[s + 2]
            }
            rgba[d + 3] = 255
        }
        return makeCGImage(fromRGBA: rgba, width: width, height: height)
    }

    /// 穏やか輝度正規化（γ=1.15・赤透かし背景埋め済み）のグレースケール風 CGImage を生成する
    static func makeNormalizedLumaCGImage(
        stats: MountStats,
        width: Int,
        height: Int,
        gamma: Double = 1.15
    ) -> CGImage? {
        let count = width * height
        guard stats.luma.count >= count else { return nil }
        var rgba = [UInt8](repeating: 255, count: count * 4)
        for i in 0..<count {
            let v = stats.watermarkMask[i] ? stats.bgLuma : stats.luma[i]
            let norm = min(1.0, max(0.0, (v - stats.fgLuma) / stats.span))
            let u8 = UInt8(min(248.0, max(0.0, pow(norm, gamma) * 248.0)))
            let d = i * 4
            rgba[d]     = u8
            rgba[d + 1] = u8
            rgba[d + 2] = u8
            rgba[d + 3] = 255
        }
        return makeCGImage(fromRGBA: rgba, width: width, height: height)
    }

    private static func makeCGImage(fromRGBA rgba: [UInt8], width: Int, height: Int) -> CGImage? {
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
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
