import AppKit
import Foundation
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
        let windowShiftX: Double
        let isSwapped: Bool
        let exportTrainingData: Bool
        let trainingDatasetDirectoryPath: String
        let rootFolderURL: URL?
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
            mode: (job.baseSettings?.stereoCardModeRaw == "keepArchBlack" ? .keepArchBlack : .cropInner),
            overrideArchParams: job.overrideArchParams,
            overrideBoxes: job.overrideBoxes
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

        // 3. ViewStereo_Settings.json への反映はメインスレッド側の saveCurrentChangesToQueue() で即時実行済みのため、
        // バックグラウンドからの直接 load/save による競合（右ペイン変更の巻き戻し）を防ぐためここでは行わない。

        return .success(job.sourceFileName)
    }
}
