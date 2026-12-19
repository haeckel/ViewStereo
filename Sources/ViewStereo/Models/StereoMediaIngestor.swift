import Foundation
import StereoCore

/// 検出された立体メディア種別（UI バッジ・ワークベンチ手動補正パネルの切替キーにも使用）
enum StereoDetectedMediaKind: String, Codable, Equatable, Sendable {
    case separateLRPair         // 2ファイル L/R ペア
    case stereoContainer        // MPO / Apple Spatial Photo HEIC
    case viewMasterScene        // View-Master リール展開済みシーン
    case stereoRealistSlide     // Stereo Realist (5P/7P) ポジスライドマウント
    case verascopeGlassPlate    // 【次期トラック③】Vérascope (45x107mm / 6x13cm) ガラス乾板
    case stereoviewCard         // 19〜20世紀 紙台紙ステレオカード（平面 / 湾曲）
    case rawSideBySide          // 切り出し済み SBS 画像
    case monocular2DPhoto       // 単眼 2D 写真
}

/// ガラス乾板やネガフィルム等の初期極性・向き推定ヒント（自動適用または手動トグル初期値に使用）
struct StereoPolarityHint: Codable, Equatable, Sendable {
    var isNegativeSuspected: Bool = false       // ネガ階調（白黒反転が必要）
    var isPseudoscopicSuspected: Bool = false   // L/R 転置（未裁断ガラス乾板ネガ等）
    var isPerEyeMirroredSuspected: Bool = false // 乳剤面裏スキャンによる各眼の水平鏡像
}

/// Stage 0 抽出後に適用する手動ガイド／湾曲カード補正オーバーライド
struct StereoIngestionOverrides: Sendable {
    let maskGuideOverride: FolderMaskGuideOverride?
    let dewarpParams: CardDewarpParams?

    init(
        maskGuideOverride: FolderMaskGuideOverride? = nil,
        dewarpParams: CardDewarpParams? = nil
    ) {
        self.maskGuideOverride = maskGuideOverride
        self.dewarpParams = dewarpParams
    }

    init(settings: FolderItemSettings?) {
        self.maskGuideOverride = settings?.maskGuideOverride
        self.dewarpParams = settings?.cardDewarpParams
    }
}

/// 単体ロード・バッチ処理・バックグラウンド初期検証の統一出力。
/// Stage 0 無加工 `rawMountContext`（ワークベンチ非破壊編集・リセット基準）と、
/// 後段 7-DoF 整準へ渡す実効抽出ペア（Dewarp / Override 反映後）を明確に分離して保持する。
struct StereoIngestedMedia: Sendable {
    let detectedKind: StereoDetectedMediaKind
    /// 後段 7-DoF 整準へ渡す実効抽出左眼 RGB（Dewarp / マスクオーバーライド反映後）
    let leftRGB: [UInt8]
    /// 後段 7-DoF 整準へ渡す実効抽出右眼 RGB（Dewarp / マスクオーバーライド反映後）
    let rightRGB: [UInt8]
    let width: Int
    let height: Int
    let preservedArch: Bool
    /// Stage 0 抽出直後・Dewarp 前の無加工マウントコンテキスト（`cardRGB` / `rawSegMaskL/R` 保持）
    let rawMountContext: StereoCardSegmenter.OriginalCardMountContext?
    /// 実効マウントコンテキスト（Dewarp / Override 適用時は無加工 `cardRGB`/`rawSegMask` を保全しつつ
    /// `unmaskedLeftRGB/RightRGB/AlphaL/AlphaR` を最新化した `preservedBaseContext`）
    let mountContext: StereoCardSegmenter.OriginalCardMountContext?
    let is2DPhoto: Bool
    let isContainerStereo: Bool
    let polarityHint: StereoPolarityHint
    let segGateReport: SegV3GateReport?
    let didApplyDewarpOrOverride: Bool
}

/// 2 段階入力（URL / コンテナ層 → 遅延デコード RGB 層）を提供する入力コンテキスト。
/// `SeparateLRPairAdapter` や `StereoContainerAdapter`（MPO / Spatial HEIC）では
/// 単一フレーム RGB デコードを一切走らせず、必要になったアダプタだけが初回 1 回のみ EXIF 正規化 RGB をデコードする。
final class StereoIngestionContext {
    let leftURL: URL
    let rightURL: URL?
    let isViewMasterScene: Bool
    let interpretation: StereoInputInterpretation

    private let singleRGBDecoder: @Sendable (URL) -> ([UInt8], Int, Int)?
    private let separatePairDecoder: @Sendable (URL, URL) -> ([UInt8], [UInt8], Int, Int)?
    private let containerPairDecoder: @Sendable (URL) -> ([UInt8], [UInt8], Int, Int)?

    private var cachedSingleRGB: (rgb: [UInt8], width: Int, height: Int)? = nil
    private var hasAttemptedSingleDecode: Bool = false

    private(set) var singleFrameDecodeCount: Int = 0
    private(set) var separatePairDecodeCount: Int = 0
    private(set) var containerDecodeCount: Int = 0

    init(
        leftURL: URL,
        rightURL: URL? = nil,
        isViewMasterScene: Bool? = nil,
        interpretation: StereoInputInterpretation = .auto,
        singleRGBDecoder: (@Sendable (URL) -> ([UInt8], Int, Int)?)? = nil,
        separatePairDecoder: (@Sendable (URL, URL) -> ([UInt8], [UInt8], Int, Int)?)? = nil,
        containerPairDecoder: (@Sendable (URL) -> ([UInt8], [UInt8], Int, Int)?)? = nil
    ) {
        self.leftURL = leftURL
        self.rightURL = rightURL
        self.isViewMasterScene = isViewMasterScene ?? ViewMasterReelProcessor.isViewMasterExtractedURL(leftURL)
        self.interpretation = interpretation
        self.singleRGBDecoder = singleRGBDecoder ?? { url in
            StereoImageIO.loadNormalizedRGB(url: url)
        }
        self.separatePairDecoder = separatePairDecoder ?? { lURL, rURL in
            guard let (lRGB, lw, lh) = StereoImageIO.loadNormalizedRGB(url: lURL),
                  let (rRGBRaw, rw, rh) = StereoImageIO.loadNormalizedRGB(url: rURL) else {
                return nil
            }
            let rRGB = (lw == rw && lh == rh)
                ? rRGBRaw
                : StereoImageComposer.resizeBilinearRGB(rRGBRaw, sw: rw, sh: rh, dw: lw, dh: lh)
            return (lRGB, rRGB, lw, lh)
        }
        self.containerPairDecoder = containerPairDecoder ?? { url in
            StereoImageIO.loadStereoPairFromContainer(url: url)
        }
    }

    /// URL 層：2 ファイル L/R ペアの直接デコード（単一フレーム RGB デコードは一切走らない）
    func decodedSeparatePairRGB() -> (left: [UInt8], right: [UInt8], width: Int, height: Int)? {
        guard let rURL = rightURL else { return nil }
        separatePairDecodeCount += 1
        return separatePairDecoder(leftURL, rURL)
    }

    /// コンテナ層：MPO / Apple Spatial Photo HEIC の直接抽出（単一フレーム RGB デコードは一切走らない）
    func decodedContainerStereoPair() -> (left: [UInt8], right: [UInt8], width: Int, height: Int)? {
        containerDecodeCount += 1
        return containerPairDecoder(leftURL)
    }

    /// 遅延デコード RGB 層：初回 1 回だけ EXIF 正規化 RGB をデコードしてキャッシュする
    func decodedSingleRGB() -> (rgb: [UInt8], width: Int, height: Int)? {
        if hasAttemptedSingleDecode {
            return cachedSingleRGB
        }
        hasAttemptedSingleDecode = true
        singleFrameDecodeCount += 1
        guard let (rgb, fw, fh) = singleRGBDecoder(leftURL), fw >= 64 else {
            cachedSingleRGB = nil
            return nil
        }
        let decoded = (rgb: rgb, width: fw, height: fh)
        cachedSingleRGB = decoded
        return decoded
    }
}

/// 2 段階入力で左右ペアとマウント情報を抽出するプラガブル・アダプタ（Open-Closed Principle）
protocol StereoPairExtractorAdapter: Sendable {
    var kind: StereoDetectedMediaKind { get }
    func tryExtract(
        context: StereoIngestionContext,
        cardMode: StereoCardMode,
        useCoreML: Bool,
        overrides: StereoIngestionOverrides?
    ) -> StereoIngestedMedia?
}

// MARK: - Built-in Adapters (固定優先順)

/// 1. 2 ファイル L/R ペア（単一フレーム RGB デコード 0 回）
struct SeparateLRPairAdapter: StereoPairExtractorAdapter {
    let kind: StereoDetectedMediaKind = .separateLRPair

    func tryExtract(
        context: StereoIngestionContext,
        cardMode: StereoCardMode,
        useCoreML: Bool,
        overrides: StereoIngestionOverrides?
    ) -> StereoIngestedMedia? {
        guard context.rightURL != nil else { return nil }
        guard let pair = context.decodedSeparatePairRGB() else { return nil }
        return StereoIngestedMedia(
            detectedKind: .separateLRPair,
            leftRGB: pair.left,
            rightRGB: pair.right,
            width: pair.width,
            height: pair.height,
            preservedArch: false,
            rawMountContext: nil,
            mountContext: nil,
            is2DPhoto: false,
            isContainerStereo: false,
            polarityHint: StereoPolarityHint(),
            segGateReport: nil,
            didApplyDewarpOrOverride: false
        )
    }
}

/// 2. 明示的 2D 強制モード（`.force2D` 指定時のみ発火）
struct Force2DOverrideAdapter: StereoPairExtractorAdapter {
    let kind: StereoDetectedMediaKind = .monocular2DPhoto

    func tryExtract(
        context: StereoIngestionContext,
        cardMode: StereoCardMode,
        useCoreML: Bool,
        overrides: StereoIngestionOverrides?
    ) -> StereoIngestedMedia? {
        guard context.rightURL == nil, context.interpretation == .force2D else { return nil }
        guard let decoded = context.decodedSingleRGB() else { return nil }
        return StereoIngestedMedia(
            detectedKind: .monocular2DPhoto,
            leftRGB: decoded.rgb,
            rightRGB: decoded.rgb,
            width: decoded.width,
            height: decoded.height,
            preservedArch: false,
            rawMountContext: nil,
            mountContext: nil,
            is2DPhoto: true,
            isContainerStereo: false,
            polarityHint: StereoPolarityHint(),
            segGateReport: nil,
            didApplyDewarpOrOverride: false
        )
    }
}

/// 3. MPO / Apple Spatial Photo HEIC マルチイメージコンテナ（単一フレーム RGB デコード 0 回）
struct StereoContainerAdapter: StereoPairExtractorAdapter {
    let kind: StereoDetectedMediaKind = .stereoContainer

    func tryExtract(
        context: StereoIngestionContext,
        cardMode: StereoCardMode,
        useCoreML: Bool,
        overrides: StereoIngestionOverrides?
    ) -> StereoIngestedMedia? {
        guard context.rightURL == nil, context.interpretation != .force2D else { return nil }
        guard let pair = context.decodedContainerStereoPair() else { return nil }
        return StereoIngestedMedia(
            detectedKind: .stereoContainer,
            leftRGB: pair.left,
            rightRGB: pair.right,
            width: pair.width,
            height: pair.height,
            preservedArch: false,
            rawMountContext: nil,
            mountContext: nil,
            is2DPhoto: false,
            isContainerStereo: true,
            polarityHint: StereoPolarityHint(),
            segGateReport: nil,
            didApplyDewarpOrOverride: false
        )
    }
}

/// 4. View-Master リール展開済みシーン（StereoCardSeg / MountAnalyzer を確実にバイパス）
struct ViewMasterExtractedSceneAdapter: StereoPairExtractorAdapter {
    let kind: StereoDetectedMediaKind = .viewMasterScene

    func tryExtract(
        context: StereoIngestionContext,
        cardMode: StereoCardMode,
        useCoreML: Bool,
        overrides: StereoIngestionOverrides?
    ) -> StereoIngestedMedia? {
        guard context.rightURL == nil, context.interpretation != .force2D, context.isViewMasterScene else { return nil }
        guard let decoded = context.decodedSingleRGB() else { return nil }
        let split = StereoMediaIngestor.splitSideBySideHalf(
            rgb: decoded.rgb,
            width: decoded.width,
            height: decoded.height
        )
        return StereoIngestedMedia(
            detectedKind: .viewMasterScene,
            leftRGB: split.left,
            rightRGB: split.right,
            width: split.width,
            height: split.height,
            preservedArch: false,
            rawMountContext: nil,
            mountContext: nil,
            is2DPhoto: false,
            isContainerStereo: false,
            polarityHint: StereoPolarityHint(),
            segGateReport: nil,
            didApplyDewarpOrOverride: false
        )
    }
}

/// 5. Stereo Realist (41x101mm 横長マウント) 専用高速幾何検出（常に矩形窓: `preservedArch == false`）
struct StereoRealistSlideAdapter: StereoPairExtractorAdapter {
    let kind: StereoDetectedMediaKind = .stereoRealistSlide

    func tryExtract(
        context: StereoIngestionContext,
        cardMode: StereoCardMode,
        useCoreML: Bool,
        overrides: StereoIngestionOverrides?
    ) -> StereoIngestedMedia? {
        guard context.rightURL == nil, context.interpretation != .force2D, cardMode != .off, !context.isViewMasterScene else { return nil }
        guard let decoded = context.decodedSingleRGB() else { return nil }
        let extMode: StereoCardCropper.ExtractionMode = (cardMode == .keepArchBlack) ? .keepArchBlack : .cropInner

        StereoCardSegmenter.shared.clearCurrentContext()
        guard let baseCard = StereoCardSegmenter.shared.extractRealistSlidePair(
            from: decoded.rgb,
            width: decoded.width,
            height: decoded.height,
            mode: extMode
        ) else {
            return nil
        }

        let segReport = StereoCardSegmenter.shared.latestGateReport
        let rawMountCtx = StereoCardSegmenter.shared.currentMountContext
        let finalized = StereoMediaIngestor.finalizeCardExtraction(
            baseCard: baseCard,
            rawMountContext: rawMountCtx,
            overrides: overrides,
            mode: extMode
        )
        return StereoIngestedMedia(
            detectedKind: .stereoRealistSlide,
            leftRGB: finalized.card.leftRGB,
            rightRGB: finalized.card.rightRGB,
            width: finalized.card.width,
            height: finalized.card.height,
            preservedArch: finalized.card.preservedArch,
            rawMountContext: rawMountCtx,
            mountContext: finalized.effectiveMountContext,
            is2DPhoto: false,
            isContainerStereo: false,
            polarityHint: StereoPolarityHint(),
            segGateReport: segReport,
            didApplyDewarpOrOverride: finalized.didApplyDewarpOrOverride
        )
    }
}

/// 6. 19〜20世紀 紙台紙ステレオカード（StereoCardSegmenter 3 段カスケード ＋ Stage 0.5 Dewarp）
struct StereoviewCardAdapter: StereoPairExtractorAdapter {
    let kind: StereoDetectedMediaKind = .stereoviewCard

    func tryExtract(
        context: StereoIngestionContext,
        cardMode: StereoCardMode,
        useCoreML: Bool,
        overrides: StereoIngestionOverrides?
    ) -> StereoIngestedMedia? {
        guard context.rightURL == nil, context.interpretation != .force2D, cardMode != .off, !context.isViewMasterScene else { return nil }
        guard let decoded = context.decodedSingleRGB() else { return nil }
        let extMode: StereoCardCropper.ExtractionMode = (cardMode == .keepArchBlack) ? .keepArchBlack : .cropInner

        StereoCardSegmenter.shared.clearCurrentContext()
        var extracted: StereoCardCropper.CropResult? = nil
        if useCoreML,
           let res = StereoCardSegmenter.shared.extractPhotoPair(
               from: decoded.rgb,
               width: decoded.width,
               height: decoded.height,
               mode: extMode
           ) {
            extracted = res
        } else if let res = StereoCardSegmenter.shared.extractPhotoPairHeuristic(
            from: decoded.rgb,
            width: decoded.width,
            height: decoded.height,
            mode: extMode
        ) {
            extracted = res
        } else {
            StereoCardSegmenter.shared.clearCurrentContext()
            extracted = StereoCardCropper.extractPhotoPair(
                from: decoded.rgb,
                width: decoded.width,
                height: decoded.height,
                mode: extMode
            )
        }
        guard let baseCard = extracted else { return nil }

        let segReport = StereoCardSegmenter.shared.latestGateReport
        let rawMountCtx = StereoCardSegmenter.shared.currentMountContext
        let finalized = StereoMediaIngestor.finalizeCardExtraction(
            baseCard: baseCard,
            rawMountContext: rawMountCtx,
            overrides: overrides,
            mode: extMode
        )
        return StereoIngestedMedia(
            detectedKind: .stereoviewCard,
            leftRGB: finalized.card.leftRGB,
            rightRGB: finalized.card.rightRGB,
            width: finalized.card.width,
            height: finalized.card.height,
            preservedArch: finalized.card.preservedArch,
            rawMountContext: rawMountCtx,
            mountContext: finalized.effectiveMountContext,
            is2DPhoto: false,
            isContainerStereo: false,
            polarityHint: StereoPolarityHint(),
            segGateReport: segReport,
            didApplyDewarpOrOverride: finalized.didApplyDewarpOrOverride
        )
    }
}

/// 7. 自動 2D 判定または中央等分 SBS フォールバック
struct Auto2DOrRawSBSFallbackAdapter: StereoPairExtractorAdapter {
    let kind: StereoDetectedMediaKind = .rawSideBySide

    func tryExtract(
        context: StereoIngestionContext,
        cardMode: StereoCardMode,
        useCoreML: Bool,
        overrides: StereoIngestionOverrides?
    ) -> StereoIngestedMedia? {
        guard context.rightURL == nil, context.interpretation != .force2D else { return nil }
        guard let decoded = context.decodedSingleRGB() else { return nil }
        if context.interpretation == .auto
            && ViewStereoViewModel.detectIs2DPhoto(rgb: decoded.rgb, width: decoded.width, height: decoded.height) {
            return StereoIngestedMedia(
                detectedKind: .monocular2DPhoto,
                leftRGB: decoded.rgb,
                rightRGB: decoded.rgb,
                width: decoded.width,
                height: decoded.height,
                preservedArch: false,
                rawMountContext: nil,
                mountContext: nil,
                is2DPhoto: true,
                isContainerStereo: false,
                polarityHint: StereoPolarityHint(),
                segGateReport: nil,
                didApplyDewarpOrOverride: false
            )
        }
        let split = StereoMediaIngestor.splitSideBySideHalf(
            rgb: decoded.rgb,
            width: decoded.width,
            height: decoded.height
        )
        return StereoIngestedMedia(
            detectedKind: .rawSideBySide,
            leftRGB: split.left,
            rightRGB: split.right,
            width: split.width,
            height: split.height,
            preservedArch: false,
            rawMountContext: nil,
            mountContext: nil,
            is2DPhoto: false,
            isContainerStereo: false,
            polarityHint: StereoPolarityHint(),
            segGateReport: nil,
            didApplyDewarpOrOverride: false
        )
    }
}

// MARK: - StereoMediaIngestor

/// 単体ロード・バッチ処理・バックグラウンド初期検証の唯一のメディア入口（Phase B-1）。
/// 固定優先順のアダプタチェーンを評価し、将来の Vérascope アダプタ等も既存アダプタ無改修で差し込み可能。
final class StereoMediaIngestor: Sendable {

    static let shared = StereoMediaIngestor()

    let adapters: [any StereoPairExtractorAdapter]

    static func defaultAdapters(
        insertingBeforeStereoviewCard customAdapters: [any StereoPairExtractorAdapter] = []
    ) -> [any StereoPairExtractorAdapter] {
        var list: [any StereoPairExtractorAdapter] = [
            SeparateLRPairAdapter(),
            Force2DOverrideAdapter(),
            StereoContainerAdapter(),
            ViewMasterExtractedSceneAdapter(),
            StereoRealistSlideAdapter()
        ]
        list.append(contentsOf: customAdapters)
        list.append(StereoviewCardAdapter())
        list.append(Auto2DOrRawSBSFallbackAdapter())
        return list
    }

    init(adapters: [any StereoPairExtractorAdapter] = StereoMediaIngestor.defaultAdapters()) {
        self.adapters = adapters
    }

    func ingest(
        context: StereoIngestionContext,
        cardMode: StereoCardMode,
        useCoreML: Bool,
        overrides: StereoIngestionOverrides? = nil
    ) -> StereoIngestedMedia? {
        for adapter in adapters {
            if let media = adapter.tryExtract(
                context: context,
                cardMode: cardMode,
                useCoreML: useCoreML,
                overrides: overrides
            ) {
                return media
            }
        }
        return nil
    }

    func ingest(
        leftURL: URL,
        rightURL: URL? = nil,
        isViewMasterScene: Bool? = nil,
        cardMode: StereoCardMode,
        useCoreML: Bool,
        interpretation: StereoInputInterpretation = .auto,
        overrides: StereoIngestionOverrides? = nil
    ) -> StereoIngestedMedia? {
        let context = StereoIngestionContext(
            leftURL: leftURL,
            rightURL: rightURL,
            isViewMasterScene: isViewMasterScene,
            interpretation: interpretation
        )
        return ingest(
            context: context,
            cardMode: cardMode,
            useCoreML: useCoreML,
            overrides: overrides
        )
    }

    func ingest(
        item: StereoBatchItem,
        cardMode: StereoCardMode,
        useCoreML: Bool,
        interpretation: StereoInputInterpretation = .auto,
        maskGuideOverride: FolderMaskGuideOverride? = nil,
        dewarpParams: CardDewarpParams? = nil
    ) -> StereoIngestedMedia? {
        ingest(
            leftURL: item.leftURL,
            rightURL: item.rightURL,
            isViewMasterScene: item.isViewMasterScene,
            cardMode: cardMode,
            useCoreML: useCoreML,
            interpretation: interpretation,
            overrides: StereoIngestionOverrides(
                maskGuideOverride: maskGuideOverride,
                dewarpParams: dewarpParams
            )
        )
    }

    // MARK: - Shared Pure Helpers

    /// Stage 0 無加工 `rawMountContext` を保持したまま、Dewarp / マスクガイドオーバーライドがあれば
    /// 実効抽出ペアと `preservedBaseContext` を構築する
    static func finalizeCardExtraction(
        baseCard: StereoCardCropper.CropResult,
        rawMountContext: StereoCardSegmenter.OriginalCardMountContext?,
        overrides: StereoIngestionOverrides?,
        mode: StereoCardCropper.ExtractionMode
    ) -> (
        card: StereoCardCropper.CropResult,
        effectiveMountContext: StereoCardSegmenter.OriginalCardMountContext?,
        didApplyDewarpOrOverride: Bool
    ) {
        let activeDewarp = overrides?.dewarpParams?.normalizedForPersistence
        let maskGuide = overrides?.maskGuideOverride
        if let baseCtx = rawMountContext, (activeDewarp != nil || maskGuide != nil) {
            if let resDew = StereoCardSegmenter.shared.applyDewarpAndFinalizePair(
                baseContext: baseCtx,
                dewarpParams: activeDewarp,
                maskGuideOverride: maskGuide,
                mode: mode
            ) {
                return (resDew.cropResult, resDew.preservedBaseContext, true)
            }
        }
        return (baseCard, rawMountContext, false)
    }

    /// 単一フレーム SBS 画像を中央で等分し左右 RGB バッファへ分割する
    static func splitSideBySideHalf(
        rgb: [UInt8],
        width fw: Int,
        height fh: Int
    ) -> (left: [UInt8], right: [UInt8], width: Int, height: Int) {
        let w = fw / 2
        var l = [UInt8](repeating: 0, count: w * fh * 3)
        var r = [UInt8](repeating: 0, count: w * fh * 3)
        for y in 0..<fh {
            let srcRow = y * fw * 3
            let dstRow = y * w * 3
            l[dstRow..<(dstRow + w * 3)] = rgb[srcRow..<(srcRow + w * 3)]
            r[dstRow..<(dstRow + w * 3)] = rgb[(srcRow + w * 3)..<(srcRow + w * 6)]
        }
        return (l, r, w, fh)
    }
}
