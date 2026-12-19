import Foundation
import StereoStudioCore
import UniformTypeIdentifiers

/// アナグリフ合成方式
enum AnaglyphType: Sendable {
    case dubois
    case color
    case gray
}

/// プレビュー表示モード（Trilogy 立体視方式準拠）
enum StereoDisplayMode: Int, CaseIterable, Identifiable {
    case stereoviewCard = 0
    case sbs
    case lrrl
    case dubois
    case colorAnaglyph
    case grayAnaglyph
    case polarized
    case twoD

    var id: Int { rawValue }

    static var stereoModes: [StereoDisplayMode] {
        allCases
    }

    var label: String {
        switch self {
        case .stereoviewCard: return "StereoView"
        case .sbs: return "SBS"
        case .lrrl: return "LR/RL"
        case .dubois: return "Dubois"
        case .colorAnaglyph: return "Color Anaglyph"
        case .grayAnaglyph: return "Gray Anaglyph"
        case .polarized: return "Polarized"
        case .twoD: return "2D"
        }
    }

    var iconName: String {
        switch self {
        case .stereoviewCard: return "photo.artframe"
        case .sbs: return "rectangle.split.2x1"
        case .lrrl: return "square.grid.2x2"
        case .dubois, .colorAnaglyph, .grayAnaglyph: return "eyeglasses"
        case .polarized: return "polarized.glasses"
        case .twoD: return "square"
        }
    }

    var correspondingExportLayout: StereoExportLayout? {
        switch self {
        case .stereoviewCard: return .stereoviewCard
        case .sbs: return .sbs
        case .lrrl: return .lrrl
        case .dubois: return .dubois
        case .colorAnaglyph: return .colorAnaglyph
        case .grayAnaglyph: return .grayAnaglyph
        case .polarized: return .polarized
        case .twoD: return .twoD
        }
    }

    var correspondingVideoExportFormat: StereoVideoExportFormat {
        switch self {
        case .stereoviewCard: return .stereoviewCard
        case .sbs: return .sbs
        case .lrrl: return .lrrl
        case .dubois: return .dubois
        case .colorAnaglyph: return .colorAnaglyph
        case .grayAnaglyph: return .grayAnaglyph
        case .polarized: return .polarized
        case .twoD: return .twoD
        }
    }
}

extension StereoVideoExportFormat {
    var correspondingDisplayMode: StereoDisplayMode? {
        switch self {
        case .stereoviewCard: return .stereoviewCard
        case .sbs: return .sbs
        case .lrrl: return .lrrl
        case .dubois: return .dubois
        case .colorAnaglyph: return .colorAnaglyph
        case .grayAnaglyph: return .grayAnaglyph
        case .polarized: return .polarized
        case .twoD: return .twoD
        case .separateLR, .spatialVideo: return nil
        }
    }
}

/// 書き出し立体視方式
enum StereoExportLayout: String, CaseIterable, Identifiable {
    case stereoviewCard = "Stereoview Card"
    case sbs = "SBS"
    case lrrl = "LR/RL (4-Way)"
    case dubois = "Dubois"
    case colorAnaglyph = "Color Anaglyph"
    case grayAnaglyph = "Gray Anaglyph"
    case polarized = "Polarized"
    case twoD = "2D"
    case separateLR = "Separate L/R"
    case spatialPhoto = "Spatial Photo (HEIC)"
    case mpo = "MPO (3D Camera)"

    var id: String { rawValue }

    var supportsCustomImageFormat: Bool {
        switch self {
        case .spatialPhoto, .mpo: return false
        default: return true
        }
    }

    var fixedFormatLabel: String {
        switch self {
        case .spatialPhoto: return "HEIC (MV-HEVC)"
        case .mpo: return "MPO"
        default: return ""
        }
    }

    var correspondingDisplayMode: StereoDisplayMode? {
        switch self {
        case .twoD: return .twoD
        case .sbs: return .sbs
        case .lrrl: return .lrrl
        case .dubois: return .dubois
        case .colorAnaglyph: return .colorAnaglyph
        case .grayAnaglyph: return .grayAnaglyph
        case .polarized: return .polarized
        case .stereoviewCard: return .stereoviewCard
        case .separateLR, .spatialPhoto, .mpo: return nil
        }
    }
}

/// 書き出し画像フォーマット
enum StereoExportImageFormat: String, CaseIterable, Identifiable {
    case jpeg = "JPEG"
    case png = "PNG"

    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .jpeg: return "jpg"
        case .png: return "png"
        }
    }

    var utType: UTType {
        switch self {
        case .jpeg: return .jpeg
        case .png: return .png
        }
    }
}

/// 自動カラーマッチング設定
enum StereoAutoColorMode: String, CaseIterable, Identifiable {
    case off = "Off"
    case left = "Match to Left"
    case right = "Match to Right"

    var id: String { rawValue }
}

/// バッチ処理のペアリング方式
enum StereoBatchPairingMode: String, CaseIterable, Identifiable {
    case auto = "Auto (L/R Pairs + SBS)"
    case sbsOnly = "SBS Images Only"
    case consecutiveLR = "Consecutive L/R Pairs"

    var id: String { rawValue }
}

/// ステレオ警告・整準失敗時のバッチ書き出しポリシー
enum BatchWarningPolicy: String, CaseIterable, Identifiable {
    case exportAll = "Export All Normally"
    case skipWarnings = "Skip Warnings"
    case convertWarningsTo3D = "Convert Warnings to 2D-3D"
    case onlyConvertWarningsTo3D = "Only Convert Warnings to 2D-3D"

    var id: String { rawValue }
}

/// 単一画像の入力解釈モード（2D自動判定 / 強制ステレオ / 強制2D→3D）
enum StereoInputInterpretation: String, CaseIterable, Identifiable {
    case auto = "Auto (Stereo / 2D)"
    case forceStereo = "Force Stereo (SBS / Card)"
    case force2D = "Force 2D Photo → 3D"

    var id: String { rawValue }
}

/// アプリ全体の操作モード（ライブラリー閲覧 / 編集）
enum AppInteractionMode: String, CaseIterable, Identifiable {
    case library = "Library"
    case edit = "Edit"

    var id: String { rawValue }
}

/// アプリ全体の作業モード（ステレオ修復 / 2D→3D 専用）
enum ViewStereoWorkspaceMode: String, CaseIterable, Identifiable {
    case stereoRestore = "Stereo Restore"
    case convert2DTo3D = "2D → 3D"

    var id: String { rawValue }
}

/// Stereo 修復モード内の作業タイプ（目的別プリセット）
enum StereoRestoreTaskType: String, CaseIterable, Identifiable {
    case stereoCard = "Stereo Card Restore"
    case stereoPhoto = "Stereo Photo Align"
    case chaCha = "Cha-Cha (Sequential)"

    var id: String { rawValue }
}

/// ステレオカード自動切り出しモード
enum StereoCardMode: String, CaseIterable, Identifiable {
    case off = "Off"
    case cropInner = "Crop Inner"
    case keepArchBlack = "Keep Arch (Black)"

    var id: String { rawValue }
}

/// 現代写真向けの角丸・アーチ枠スタイル
enum StereoFrameStyle: String, CaseIterable, Identifiable {
    case off = "Off"
    case rounded = "Rounded"
    case arch = "Arch"

    var id: String { rawValue }
}

/// 片側画像選択 (Left / Right)
public enum StereoSingleEyeSide: String, CaseIterable, Identifiable, Sendable {
    case left = "Left"
    case right = "Right"

    public var id: String { rawValue }
}

/// ステレオ構築モード
public enum StereoReconstructionMode: Equatable, Sendable {
    case trueStereo
    case singleEyeDepth(StereoSingleEyeSide)
    case fullFrame2DDepth

    public var isSingleEyeDepth: Bool {
        switch self {
        case .trueStereo, .fullFrame2DDepth: return false
        case .singleEyeDepth: return true
        }
    }

    public var isDepthSynthesized: Bool {
        switch self {
        case .trueStereo: return false
        case .singleEyeDepth, .fullFrame2DDepth: return true
        }
    }

    public var activeSide: StereoSingleEyeSide? {
        switch self {
        case .trueStereo, .fullFrame2DDepth: return nil
        case .singleEyeDepth(let s): return s
        }
    }

    public var storageKey: String {
        switch self {
        case .trueStereo: return "trueStereo"
        case .singleEyeDepth(.left): return "singleEyeLeft"
        case .singleEyeDepth(.right): return "singleEyeRight"
        case .fullFrame2DDepth: return "fullFrame2DDepth"
        }
    }

    public init?(storageKey: String) {
        switch storageKey {
        case "trueStereo": self = .trueStereo
        case "singleEyeLeft": self = .singleEyeDepth(.left)
        case "singleEyeRight": self = .singleEyeDepth(.right)
        case "fullFrame2DDepth": self = .fullFrame2DDepth
        default: return nil
        }
    }
}

/// ステレオペアの3大異常診断サマリー（ユーザー判断支援用）
public struct StereoSalvageAdvisory: Sendable, Equatable {
    public let isMismatchSuspected: Bool          // ① 貼り間違い・別テイク・特徴点不足
    public let mismatchReasonText: String?

    public let isUnilateralDamageSuspected: Bool  // ② 片側の大面積損傷・劣化
    public let damagedSide: StereoSingleEyeSide?  // 損傷が検出された側
    public let leftDefectPercent: Double          // 左画像の推定欠損率 (%)
    public let rightDefectPercent: Double         // 右画像の推定欠損率 (%)
    public let leftSharpnessScore: Double         // 左画像の鮮鋭度スコア (0..100)
    public let rightSharpnessScore: Double        // 右画像の鮮鋭度スコア (0..100)

    public let isExcessiveDisparity: Bool         // ③ ステレオベース過大 (maxDisparityPercent > 6.5%)
    public let disparityPercent: Double

    public var shouldShowSalvagePrompt: Bool {
        isMismatchSuspected || isUnilateralDamageSuspected || isExcessiveDisparity
    }

    public var suggestedSide: StereoSingleEyeSide {
        if let damaged = damagedSide {
            return damaged == .left ? .right : .left
        }
        return leftSharpnessScore >= rightSharpnessScore ? .left : .right
    }
}

/// バッチ処理完了サマリー
struct BatchCompletionSummary: Equatable {
    let succeeded: Int
    let failed: Int
    let warningCount: Int
    let total: Int
    let wasCancelled: Bool
    let isVerifyOnly: Bool
    let outputDirectory: URL
}

/// バッチ処理・ブラウザ対象アイテム
struct StereoBatchItem: Identifiable, Sendable {
    var id: String {
        if let origin = reelOrigin {
            return "\(origin.sourceURL.standardizedFileURL.path)#vm=r\(origin.reelIndex + 1)p\(origin.pairIndex + 1)"
        }
        return leftURL.path + (rightURL?.path ?? "")
    }
    let baseName: String
    let displayLabel: String
    let leftURL: URL
    let rightURL: URL? // nil の場合は SBS 単体画像または動画
    let reelOrigin: ViewMasterReelOrigin?

    init(
        baseName: String,
        displayLabel: String,
        leftURL: URL,
        rightURL: URL?,
        reelOrigin: ViewMasterReelOrigin? = nil
    ) {
        self.baseName = baseName
        self.displayLabel = displayLabel
        self.leftURL = leftURL
        self.rightURL = rightURL
        self.reelOrigin = reelOrigin
    }

    var isVideo: Bool {
        rightURL == nil && WorkspaceScanner.supportedVideoExtensions.contains(leftURL.pathExtension.lowercased())
    }

    var isViewMasterScene: Bool {
        reelOrigin != nil || ViewMasterReelProcessor.isViewMasterExtractedURL(leftURL)
    }
}
