import Foundation
import StereoCore
import StereoStudioCore

/// 19 世紀ステレオ写真の退色・階調復元、赤スタンプ除去、AI 鮮鋭化（NAFNetDeblur）、
/// AI 彩色（StereoColorizer）を統合実行するステートレスな計算エンジン（Phase A-6a）。
enum StereoVintageRestorationEngine {

    struct ResolvedColorizerModel: Equatable, Sendable {
        let url: URL
        let model: StudioAuxiliaryModel?
        let ownerFolder: String?
    }

    static var isCoreMLDeblurAvailable: Bool {
        resolveDeblurModelURL() != nil
    }

    static var isCoreMLColorizerAvailable: Bool {
        resolveColorizerModel() != nil
    }

    /// キャッシュ済みの復元・彩色 Core ML モデル（NAFNetDeblur / StereoColorizer）をメモリから一括解放する
    static func releaseCachedModels() {
        StereoColorizer.releaseCachedModel()
        StereoDetailRestorer.releaseCachedModel()
    }

    static func resolveDeblurModelURL() -> URL? {
        if let u = Bundle.main.url(forResource: "NAFNetDeblur", withExtension: "mlmodelc") { return u }
        if let u = Bundle.main.url(forResource: "NAFNetDeblur", withExtension: "mlpackage") { return u }
        #if SWIFT_PACKAGE
        if let u = Bundle.safeViewStereoModule?.url(forResource: "NAFNetDeblur", withExtension: "mlmodelc") { return u }
        if let u = Bundle.safeViewStereoModule?.url(forResource: "NAFNetDeblur", withExtension: "mlpackage") { return u }
        #endif
        return nil
    }

    /// AI 彩色モデルを探索する。
    /// 優先順位: `StudioModelLocator` 共有フォルダ（優先設定モデル → 他方の DDColor モデルへ自動フォールバック）→ `Bundle`（後方互換）
    static func resolveColorizerModel(
        preferred: StudioAuxiliaryModel = ViewStereoSettings.shared.preferredColorizerModel,
        overrideAppSupportBaseURL: URL? = nil,
        includeBundleFallback: Bool = true
    ) -> ResolvedColorizerModel? {
        let primary: StudioAuxiliaryModel = preferred.isColorizerModel ? preferred : .ddColorLarge
        let secondary: StudioAuxiliaryModel = (primary == .ddColorLarge) ? .ddColorTiny : .ddColorLarge

        for candidate in [primary, secondary] {
            if let hit = candidate.locateInstalledModel(
                preferredAppFolder: "ViewStereo",
                overrideAppSupportBaseURL: overrideAppSupportBaseURL
            ) {
                return ResolvedColorizerModel(url: hit.url, model: candidate, ownerFolder: hit.ownerFolder)
            }
        }

        if includeBundleFallback {
            if let u = Bundle.main.url(forResource: "StereoColorizer", withExtension: "mlmodelc") {
                return ResolvedColorizerModel(url: u, model: .ddColorLarge, ownerFolder: nil)
            }
            if let u = Bundle.main.url(forResource: "StereoColorizer", withExtension: "mlpackage") {
                return ResolvedColorizerModel(url: u, model: .ddColorLarge, ownerFolder: nil)
            }
            #if SWIFT_PACKAGE
            if let u = Bundle.safeViewStereoModule?.url(forResource: "StereoColorizer", withExtension: "mlmodelc") {
                return ResolvedColorizerModel(url: u, model: .ddColorLarge, ownerFolder: nil)
            }
            if let u = Bundle.safeViewStereoModule?.url(forResource: "StereoColorizer", withExtension: "mlpackage") {
                return ResolvedColorizerModel(url: u, model: .ddColorLarge, ownerFolder: nil)
            }
            #endif
        }
        return nil
    }

    static func resolveColorizerModelURL() -> URL? {
        resolveColorizerModel()?.url
    }

    /// Cross-Eye 相互補完 → 赤スタンプ除去 → 鮮鋭化（NAFNetDeblur / フォールバック）→ 退色・階調・プリントトーン復元 → 彩色（StereoColorizer / フォールバック）
    static func applyVintagePipeline(
        left: [UInt8],
        right: [UInt8],
        width: Int,
        height: Int,
        toneOptions: VintageRestorationOptions,
        detailOptions: StereoDetailRestorationOptions,
        colorOptions: StereoColorizationOptions = StereoColorizationOptions(),
        removeRedStamp: Bool = false,
        crossEyeOptions: StereoCrossEyePatchOptions = StereoCrossEyePatchOptions(),
        crossEyeFlow: StudioRAFTFlowResult? = nil,
        crossEyeIsSwapped: Bool = false,
        crossEyeShiftDeltaX: Double = 0.0,
        crossEyeCardMask: [UInt8]? = nil,
        stageChanged: (@Sendable (String) -> Void)? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) -> (left: [UInt8], right: [UInt8]) {
        var curL = left
        var curR = right
        let hasColor = !colorOptions.isIdentity
        // カラー化が有効な場合は、先に Auto-Level / CLAHE で輝度階調を正規化し、プリントトーンによる上書きは抑止する
        var effectiveTone = toneOptions
        if hasColor {
            effectiveTone.printTone = .original
        }
        let hasCrossEye = !crossEyeOptions.isIdentity
        let hasDetail = !detailOptions.isIdentity
        let hasTone = !effectiveTone.isIdentity
        if hasDetail || hasColor {
            // NAFNet / DDColor Large 推論前に言語 AI（XPC）のメモリを必要に応じて退避する
            ViewStereoLLMService.evictSharedForHeavyWorkloadIfNeeded(estimatedBytes: 2_500 * 1024 * 1024)
        }
        let totalSteps = (hasCrossEye ? 1 : 0) + (removeRedStamp ? 1 : 0) + (hasDetail ? 1 : 0) + (hasTone ? 1 : 0) + (hasColor ? 1 : 0)
        var currentStep = 0
        let isJa = Locale.preferredLanguages.first?.hasPrefix("ja") ?? true
        func nextStageLabel(_ ja: String, _ en: String) -> String {
            currentStep += 1
            let prefix = totalSteps > 1 ? "[\(currentStep)/\(totalSteps)] " : ""
            return prefix + (isJa ? ja : en)
        }

        if hasCrossEye {
            stageChanged?(nextStageLabel("片側破損を相互補完中...", "Cross-eye patching unilateral damage..."))
            let effectiveFlow: StudioRAFTFlowResult?
            if let existing = crossEyeFlow {
                effectiveFlow = existing
            } else if let modelsDir = StereoRAFTColorMatcher.resolveRAFTModelsDirectory() {
                ViewStereoLLMService.evictSharedForHeavyWorkloadIfNeeded(estimatedBytes: 600 * 1024 * 1024)
                effectiveFlow = try? StudioRAFTFlowEngine.shared.estimateFlow(
                    leftRGB: curL,
                    rightRGB: curR,
                    width: width,
                    height: height,
                    modelsDirectory: modelsDir,
                    options: StudioRAFTFlowOptions(
                        iterations: 12,
                        computeUnits: .all,
                        bidirectional: true,
                        releaseAfterInference: ViewStereoSettings.shared.releaseAIModelsAfterGeneration
                    )
                )
            } else {
                effectiveFlow = nil
            }
            let patched = StereoCrossEyePatcher.patch(
                leftRGB: curL,
                rightRGB: curR,
                width: width,
                height: height,
                flow: effectiveFlow,
                isSwapped: crossEyeIsSwapped,
                shiftDeltaX: crossEyeShiftDeltaX,
                cardMask: crossEyeCardMask,
                options: crossEyeOptions
            )
            curL = patched.leftRGB
            curR = patched.rightRGB
        }

        if removeRedStamp {
            stageChanged?(nextStageLabel("赤いスタンプを自動除去中...", "Removing red stamps..."))
            let cleaned = StereoRedStampRemover.removeRedStamp(
                leftRGB: curL,
                rightRGB: curR,
                width: width,
                height: height
            )
            curL = cleaned.left
            curR = cleaned.right
        }
        let detailWeight = (toneOptions.isIdentity && !hasColor) ? 1.0 : (hasColor ? 0.55 : 0.85)

        if hasDetail {
            let deblurURL = resolveDeblurModelURL()
            if deblurURL != nil {
                stageChanged?(nextStageLabel("鮮鋭感・ぼけを AI 復元中...", "Restoring sharpness with AI..."))
            } else {
                stageChanged?(nextStageLabel("鮮鋭感を補正中...", "Enhancing sharpness..."))
            }
            let detailed = StereoDetailRestorer.restorePair(
                leftRGB: curL,
                rightRGB: curR,
                width: width,
                height: height,
                options: detailOptions,
                modelURL: deblurURL,
                progress: { p in
                    progress?(p * detailWeight)
                }
            )
            curL = detailed.left
            curR = detailed.right
        }
        if hasTone {
            stageChanged?(nextStageLabel("退色・階調を復元中...", "Restoring tone & fading..."))
            let toned = VintageToneRestorer.restorePair(
                leftRGB: curL,
                rightRGB: curR,
                width: width,
                height: height,
                options: effectiveTone
            )
            curL = toned.left
            curR = toned.right
            if !hasColor {
                progress?(1.0)
            }
        }
        if hasColor {
            stageChanged?(nextStageLabel("AI でカラー化（彩色）中...", "Colorizing with AI..."))
            let baseProg = detailOptions.isIdentity ? 0.15 : 0.60
            let colored = StereoColorizer.colorizePair(
                leftRGB: curL,
                rightRGB: curR,
                width: width,
                height: height,
                options: colorOptions,
                modelURL: resolveColorizerModelURL(),
                progress: { p in
                    progress?(baseProg + p * (1.0 - baseProg))
                }
            )
            curL = colored.left
            curR = colored.right
            progress?(1.0)
        }
        return (curL, curR)
    }
}
