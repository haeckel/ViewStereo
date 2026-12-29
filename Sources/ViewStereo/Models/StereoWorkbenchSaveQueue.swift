import AppKit
import Foundation
import StereoCore
import StereoStudioCore

/// ワークベンチからのフル解像度マスク仕上げ・ワープ・データセット書き出しを順次直列実行するバックグラウンドキュー
@MainActor
final class StereoWorkbenchSaveQueue: ObservableObject {
    static let shared = StereoWorkbenchSaveQueue()

    struct SaveJob: Sendable {
        let id: UUID
        let itemURL: URL
        let sourceFileName: String
        let mountContext: StereoCardSegmenter.OriginalCardMountContext
        let maskL: [Bool]
        let softProbL: [Float]
        let maskR: [Bool]
        let softProbR: [Float]
        let maskW: Int
        let maskH: Int
        let points: [InteractivePromptPoint]
        let overrideArchParams: StereoCardSegmenter.ArchShapeParams?
        let overrideBoxes: (left: InteractivePromptBox, right: InteractivePromptBox)?
        let overrideInsetRatio: Double?
        let windowShiftX: Double
        let isSwapped: Bool
        let exportTrainingData: Bool
        let trainingDatasetDirectoryPath: String
        let rootFolderURL: URL?
        let relKey: String?
        let recipeSignature: String
        let useMask: Bool
        let useSaliency: Bool
        let keepAR: Bool
        let colorMode: StereoAutoColorMode
        let colorEngine: StereoAutoColorEngine
        let colorStrength: Double
        let baselineScale: Double
        let removeNoise: Bool
        let isSingleEyeDepth: Bool
        let renderer: MetalWarpRenderer?
        let baseSettings: FolderItemSettings?
    }

    @Published private(set) var pendingCount: Int = 0
    @Published private(set) var isProcessing: Bool = false
    @Published private(set) var lastCompletedFileName: String? = nil
    @Published private(set) var lastErrorMessage: String? = nil

    private var jobQueue: [SaveJob] = []
    private var isWorkerRunning = false

    private init() {}

    func enqueue(job: SaveJob) {
        jobQueue.append(job)
        pendingCount = jobQueue.count
        processNextIfNeeded()
    }

    private func processNextIfNeeded() {
        guard !isWorkerRunning, !jobQueue.isEmpty else { return }
        isWorkerRunning = true
        isProcessing = true
        let job = jobQueue.removeFirst()
        pendingCount = jobQueue.count

        Task.detached(priority: .utility) {
            let result = await Self.executeJob(job)
            await MainActor.run {
                StereoWorkbenchSaveQueue.shared.handleJobCompletion(result)
            }
        }
    }

    private func handleJobCompletion(_ result: Result<String, Error>) {
        isWorkerRunning = false
        switch result {
        case .success(let name):
            lastCompletedFileName = name
            lastErrorMessage = nil
        case .failure(let err):
            lastErrorMessage = err.localizedDescription
        }
        pendingCount = jobQueue.count
        if jobQueue.isEmpty {
            isProcessing = false
        } else {
            processNextIfNeeded()
        }
    }

    nonisolated private static func executeJob(_ job: SaveJob) async -> Result<String, Error> {
        let ctx = job.mountContext
        let wasEdited = !job.points.isEmpty || job.overrideBoxes != nil || job.overrideArchParams != nil

        // 1. フル解像度マスク仕上げ & クロップ
        guard let finalized = StereoCardSegmenter.shared.finalizeInteractiveMasks(
            mountContext: ctx,
            maskL: job.maskL,
            softProbL: job.softProbL,
            maskR: job.maskR,
            softProbR: job.softProbR,
            maskW: job.maskW,
            maskH: job.maskH,
            mode: (job.baseSettings.flatMap { StereoCardMode(rawValue: $0.stereoCardModeRaw) } == .keepArchBlack ? .keepArchBlack : .cropInner),
            overrideArchParams: job.overrideArchParams,
            overrideBoxes: job.overrideBoxes,
            overrideInsetRatio: job.overrideInsetRatio
        ) else {
            return .failure(NSError(domain: "StereoWorkbenchSaveQueue", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize masks for \(job.sourceFileName)"]))
        }

        // 2. 3クラス教師データ書き出し (オプション)
        if job.exportTrainingData {
            let rootURL = URL(fileURLWithPath: job.trainingDatasetDirectoryPath, isDirectory: true)
            _ = try? StereoCardDatasetExporter.export(
                cardRGB: ctx.cardRGB,
                width: ctx.cardWidth,
                height: ctx.cardHeight,
                fullAlphaL: finalized.fullAlphaL,
                fullAlphaR: finalized.fullAlphaR,
                sourceFileURL: job.itemURL,
                outputRootURL: rootURL,
                points: job.points,
                wasManuallyEdited: wasEdited
            )
        }

        // 3. バックグラウンドで編集済みプレビューキャッシュ (StereoPreviewCache) を更新
        if !job.isSingleEyeDepth,
           let rootFolderURL = job.rootFolderURL,
           let relKey = job.relKey {
            let crop = finalized.cropResult
            let res = StereoAlignmentEngine.executeAlignmentPipeline(
                lRGB: crop.leftRGB,
                rRGB: crop.rightRGB,
                width: crop.width,
                height: crop.height,
                useMask: job.useMask,
                useSaliency: job.useSaliency,
                keepAR: job.keepAR,
                colorMode: job.colorMode,
                colorEngine: job.colorEngine,
                colorStrength: job.colorStrength,
                baselineScale: job.baselineScale,
                releaseRAFTAfterInference: ViewStereoSettings.shared.releaseAIModelsAfterGeneration,
                removeNoise: job.removeNoise,
                preserveArch: crop.preservedArch,
                isCardSource: true,
                mountContext: finalized.mountContext,
                renderer: job.renderer,
                explicitShiftX: job.windowShiftX
            )
            if case .success(let out) = res {
                var meta = StereoPreviewCache.Metadata(
                    width: out.prevCW,
                    height: out.prevCH,
                    windowShiftX: job.windowShiftX,
                    isSwapped: job.isSwapped,
                    preservedArch: crop.preservedArch,
                    verticalRMSE: out.rectRes.verticalRMSEPixels,
                    disparityRangePercent: out.dispRangePct,
                    nearParallaxPercent: out.nearPct,
                    farParallaxPercent: out.farPct,
                    hasWindowViolationRisk: out.windowDecision.hasWindowViolationRisk,
                    savedAt: Date(),
                    recipeSignature: job.recipeSignature
                )
                meta.applyMountContext(finalized.mountContext)
                StereoPreviewCache.save(
                    folderURL: rootFolderURL,
                    relKey: relKey,
                    leftRGB: out.prevWarpedL,
                    rightRGB: out.prevWarpedR,
                    cardMask: out.prevWarpedCardMask,
                    metadata: meta
                )
            }
        }

        // 4. ViewStereo_Settings.json への反映はメインスレッド側の saveCurrentChangesToQueue() で即時実行済みのため、
        // バックグラウンドからの直接 load/save による競合（右ペイン変更の巻き戻し）を防ぐためここでは行わない。

        return .success(job.sourceFileName)
    }
}
