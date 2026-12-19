import CoreGraphics
import Foundation
import StereoCore
import StereoStudioCore

/// 動画 2D→3D セッションのテスト容易性・Core ML 非依存化のための最小プロトコル
protocol StereoVideoDepthSessionManaging: AnyObject, Sendable {
    var activeEngineName: String { get }
    func startSession(preferredEngine: StudioDepthEngine)
    func resetTemporalState()
    func processVideoFrame(
        cgImage: CGImage,
        rgb24: [UInt8],
        width: Int,
        height: Int,
        targetDisparityPercent: Double,
        depthGamma: Double,
        temporalSmoothing: Double,
        lockDepthRange: Bool,
        autoCutDetection: Bool
    ) -> (disparityMap: [Float], depthW: Int, depthH: Int, focusRatio: Double, cutDetected: Bool, engineName: String)
    func endSession(releaseModel: Bool)
}

extension StudioVideoDepthSession: StereoVideoDepthSessionManaging {
    func processVideoFrame(
        cgImage: CGImage,
        rgb24: [UInt8],
        width: Int,
        height: Int,
        targetDisparityPercent: Double,
        depthGamma: Double,
        temporalSmoothing: Double,
        lockDepthRange: Bool,
        autoCutDetection: Bool
    ) -> (disparityMap: [Float], depthW: Int, depthH: Int, focusRatio: Double, cutDetected: Bool, engineName: String) {
        processFrame(
            cgImage: cgImage,
            rgb24: rgb24,
            width: width,
            height: height,
            targetDisparityPercent: targetDisparityPercent,
            depthGamma: depthGamma,
            temporalSmoothing: temporalSmoothing,
            lockDepthRange: lockDepthRange,
            autoCutDetection: autoCutDetection
        )
    }
}

/// 動画フレームデコード・ステレオ合成・セッション生成を抽象化するバックエンド（本番は ViewStereoVideoProcessor / ViewStereoDepthSynthesizer）
struct StereoVideoPlaybackBackend: Sendable {
    struct DecodedPreviewFrame: @unchecked Sendable {
        let rgb: [UInt8]
        let cgImage: CGImage
        let width: Int
        let height: Int
        let actualSeconds: Double
    }

    let makeSession: @Sendable () -> any StereoVideoDepthSessionManaging
    let loadMetadata: @Sendable (URL) async -> VideoClipMetadata?
    let decodePreviewFrame: @Sendable (URL, Double, Int, VideoInputStereoSource) async -> DecodedPreviewFrame?
    let synthesizeStereoPair: @Sendable (
        _ baseRGB: [UInt8],
        _ width: Int,
        _ height: Int,
        _ disparityMap: [Float],
        _ depthW: Int,
        _ depthH: Int,
        _ targetDisparityPercent: Double,
        _ depthGamma: Double,
        _ focusRatio: Double
    ) -> ([UInt8], [UInt8])

    static let live = StereoVideoPlaybackBackend(
        makeSession: { ViewStereoVideoDepthSession() },
        loadMetadata: { url in
            await ViewStereoVideoProcessor.shared.loadMetadata(url: url)
        },
        decodePreviewFrame: { url, seconds, maxDim, inputSource in
            guard let decoded = await ViewStereoVideoProcessor.shared.decodePreviewFrame(
                url: url,
                atSeconds: seconds,
                maxDimension: maxDim,
                inputSource: inputSource
            ) else {
                return nil
            }
            return DecodedPreviewFrame(
                rgb: decoded.rgb,
                cgImage: decoded.cgImage,
                width: decoded.width,
                height: decoded.height,
                actualSeconds: decoded.actualSeconds
            )
        },
        synthesizeStereoPair: { baseRGB, width, height, disparityMap, depthW, depthH, targetDisparityPercent, depthGamma, focusRatio in
            ViewStereoDepthSynthesizer.shared.synthesizeStereoPair(
                baseRGB: baseRGB,
                width: width,
                height: height,
                disparityMap: disparityMap,
                depthW: depthW,
                depthH: depthH,
                targetDisparityPercent: targetDisparityPercent,
                depthGamma: depthGamma,
                focusRatio: focusRatio
            )
        }
    )
}

/// 動画のインタラクティブ再生ループ・シーク推論・Depth Pro 2 直前2フレームウォームアップ・
/// `StudioVideoDepthSession` / `MLState` ライフサイクル管理を担う非 `ObservableObject` Coordinator（Phase A-5）。
/// UI 状態（`@Published`）は保持せず、`Sendable` な値型結果・イベント経由で `ViewStereoViewModel` へ通知する。
@MainActor
final class StereoVideoPlaybackCoordinator {

    // MARK: - Value Types (Sendable I/O)

    struct SeekRequest: Sendable {
        let url: URL
        let metadata: VideoClipMetadata
        let seconds: Double
        let resetSession: Bool
        let isPlaybackFrame: Bool
        let progressiveWarmup: Bool
        let preferredEngine: StudioDepthEngine
        let targetDisparityPercent: Double
        let depthGamma: Double
        let temporalSmoothing: Double
        let lockDepthRange: Bool
        let autoCutDetection: Bool
        let inputSource: VideoInputStereoSource
    }

    struct RenderedFrameResult: Sendable {
        let generation: Int
        let sourceURL: URL
        let actualSeconds: Double
        let baseRGB: [UInt8]
        let width: Int
        let height: Int
        let disparityMap: [Float]
        let depthW: Int
        let depthH: Int
        let leftRGB: [UInt8]
        let rightRGB: [UInt8]
        let focusRatio: Double
        let engineName: String
        let disparitySamples: [DisparitySample]
        let maxDisparityPercent: Double
        let nearParallaxPercent: Double
        let farParallaxPercent: Double
        let naturalWidth: Int
        let naturalHeight: Int
        let isWarmupRefined: Bool
    }

    enum LoadEvent: Sendable {
        case failed(url: URL)
        case ready(url: URL, metadata: VideoClipMetadata, activeEngineName: String)
    }

    struct ExportRequest: @unchecked Sendable {
        let sourceURL: URL
        let outputURL: URL
        let metadata: VideoClipMetadata
        let format: StereoVideoExportFormat
        let preferredEngine: StudioDepthEngine
        let virtualDepthBasePercent: Double
        let depthGamma: Double
        let temporalSmoothing: Double
        let lockDepthRange: Bool
        let autoCutDetection: Bool
        let isSwapped: Bool
        let inputSource: VideoInputStereoSource
        let preserveHDR: Bool
        let cardConfig: StereoCardMountConfig
        let toneOptions: VintageRestorationOptions
        let detailOptions: StereoDetailRestorationOptions
        let colorOptions: StereoColorizationOptions
        let releaseAfterExport: Bool
    }

    enum ExportEvent: Sendable {
        case progress(progress: Double, frameIndex: Int, totalFrames: Int, fps: Double)
        case completed(sourceURL: URL, savedURL: URL, format: StereoVideoExportFormat)
        case cancelled
        case failed(message: String)
    }

    // MARK: - Internal Lifecycle State

    private let backend: StereoVideoPlaybackBackend
    private var session: (any StereoVideoDepthSessionManaging)? = nil
    private var loadTask: Task<Void, Never>? = nil
    private var frameTask: Task<Void, Never>? = nil
    private var playbackTask: Task<Void, Never>? = nil
    private var exportTask: Task<Void, Never>? = nil

    private(set) var generation: Int = 0
    private(set) var activeURL: URL? = nil
    private(set) var isFrameInferring: Bool = false
    private(set) var isPlaying: Bool = false
    private(set) var isExporting: Bool = false

    var hasActiveSession: Bool { session != nil }
    var activeEngineName: String { session?.activeEngineName ?? "" }
    var hasRunningTasks: Bool {
        loadTask != nil || frameTask != nil || playbackTask != nil || exportTask != nil
    }

    init(backend: StereoVideoPlaybackBackend = .live) {
        self.backend = backend
    }

    // MARK: - Session Teardown Contract (MLState / キャッシュ確実解放)

    /// 動画→静止画切替・別動画ロード・`resetToInitialState()` の全経路から必ず呼ばれる一括解放契約。
    /// 進行中のロード／再生／シーク・ウォームアップ／書き出しタスクをすべてキャンセルし、
    /// `MLState` および推論モデルセッションを確実に解放する。
    func teardownSession(releaseModel: Bool) {
        generation += 1
        playbackTask?.cancel()
        playbackTask = nil
        frameTask?.cancel()
        frameTask = nil
        loadTask?.cancel()
        loadTask = nil
        exportTask?.cancel()
        exportTask = nil

        isFrameInferring = false
        isPlaying = false
        isExporting = false

        session?.endSession(releaseModel: releaseModel)
        session = nil
        activeURL = nil
    }

    // MARK: - Load & Session Initialization

    func startLoadVideo(
        url: URL,
        preferredEngine: StudioDepthEngine,
        releaseModelOnCancel: Bool,
        onEvent: @escaping @MainActor (LoadEvent) -> Void
    ) {
        teardownSession(releaseModel: releaseModelOnCancel)
        activeURL = url
        generation += 1
        let gen = generation
        let backend = self.backend

        loadTask = Task { [weak self] in
            guard let meta = await backend.loadMetadata(url) else {
                await MainActor.run {
                    guard let self, self.generation == gen, self.activeURL == url else { return }
                    self.loadTask = nil
                    self.activeURL = nil
                    onEvent(.failed(url: url))
                }
                return
            }
            if Task.isCancelled { return }

            let newSession = backend.makeSession()
            await Task.detached(priority: .userInitiated) {
                newSession.startSession(preferredEngine: preferredEngine)
            }.value

            await MainActor.run {
                guard let self, !Task.isCancelled, self.generation == gen, self.activeURL == url else {
                    newSession.endSession(releaseModel: releaseModelOnCancel)
                    return
                }
                self.loadTask = nil
                self.session = newSession
                onEvent(.ready(url: url, metadata: meta, activeEngineName: newSession.activeEngineName))
            }
        }
    }

    func attachPreparedSessionForTesting(_ mockSession: any StereoVideoDepthSessionManaging, url: URL) {
        session = mockSession
        activeURL = url
    }

    func refreshEngine(preferredEngine: StudioDepthEngine) -> String {
        session?.startSession(preferredEngine: preferredEngine)
        return session?.activeEngineName ?? ""
    }

    // MARK: - Seek & Progressive Warmup Rendering

    /// 指定秒数のフレームをデコードして 2D→3D プレビュー結果を生成し、最新世代のときだけ `onFrame` へ通知する。
    /// - 再生中 (`isPlaybackFrame == true`) は 720p 上限でフレームスキップ許容。
    /// - 停止／シーク確定時は 1280p ＋ Depth Pro 2 直前 2 フレームウォームアップ更新（世代 ID ガード付き）。
    @discardableResult
    func seekAndRender(
        request: SeekRequest,
        onFrame: @escaping @MainActor (RenderedFrameResult) -> Void
    ) -> Int? {
        // 再生中は前フレームの推論が完了していなければフレームスキップして UI フリーズを防止
        if request.isPlaybackFrame && isFrameInferring {
            return nil
        }

        activeURL = request.url
        generation += 1
        let gen = generation
        frameTask?.cancel()
        isFrameInferring = true

        let activeSession: any StereoVideoDepthSessionManaging
        if let existing = session {
            activeSession = existing
        } else {
            let created = backend.makeSession()
            created.startSession(preferredEngine: request.preferredEngine)
            session = created
            activeSession = created
        }

        let clampedTime = max(0.0, min(request.metadata.durationSeconds, request.seconds))
        let previewMaxDim = request.isPlaybackFrame ? 720 : 1280
        let shouldWarmup = request.progressiveWarmup
            && !request.isPlaybackFrame
            && request.preferredEngine.isDepthPro2Engine
            && clampedTime > (2.0 / max(1.0, request.metadata.nominalFPS))
        let backend = self.backend

        frameTask = Task { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    guard let self, self.generation == gen else { return }
                    self.isFrameInferring = false
                    self.frameTask = nil
                }
            }

            if request.resetSession {
                activeSession.resetTemporalState()
            }

            guard let decoded = await backend.decodePreviewFrame(
                request.url,
                clampedTime,
                previewMaxDim,
                request.inputSource
            ) else {
                return
            }
            if Task.isCancelled { return }

            let cgImg = ViewStereoDepthSynthesizer.createCGImage(
                from: decoded.rgb,
                width: decoded.width,
                height: decoded.height
            ) ?? decoded.cgImage

            let initialFrame = await Task.detached(priority: .userInitiated) { () -> RenderedFrameResult in
                Self.inferAndBuildFrameResult(
                    session: activeSession,
                    backend: backend,
                    cgImage: cgImg,
                    decoded: decoded,
                    request: request,
                    generation: gen,
                    isWarmupRefined: false
                )
            }.value

            if Task.isCancelled { return }
            await MainActor.run {
                guard let self, self.generation == gen, self.activeURL == request.url else { return }
                onFrame(initialFrame)
            }

            // プログレッシブ・ウォームアップ更新（Depth Pro 2 シーク確定時: 直前2フレームを非同期ウォームアップして再上書き）
            if shouldWarmup && !Task.isCancelled {
                let dt = 1.0 / max(1.0, request.metadata.nominalFPS)
                let warmupTimes = [max(0.0, clampedTime - 2.0 * dt), max(0.0, clampedTime - dt)]
                activeSession.resetTemporalState()
                for wt in warmupTimes {
                    if Task.isCancelled { return }
                    if let wDec = await backend.decodePreviewFrame(request.url, wt, 720, request.inputSource) {
                        let wCG = ViewStereoDepthSynthesizer.createCGImage(
                            from: wDec.rgb,
                            width: wDec.width,
                            height: wDec.height
                        ) ?? wDec.cgImage
                        _ = await Task.detached(priority: .utility) {
                            activeSession.processVideoFrame(
                                cgImage: wCG,
                                rgb24: wDec.rgb,
                                width: wDec.width,
                                height: wDec.height,
                                targetDisparityPercent: request.targetDisparityPercent,
                                depthGamma: request.depthGamma,
                                temporalSmoothing: request.temporalSmoothing,
                                lockDepthRange: request.lockDepthRange,
                                autoCutDetection: request.autoCutDetection
                            )
                        }.value
                    }
                }
                if Task.isCancelled { return }
                let refinedFrame = await Task.detached(priority: .utility) { () -> RenderedFrameResult in
                    Self.inferAndBuildFrameResult(
                        session: activeSession,
                        backend: backend,
                        cgImage: cgImg,
                        decoded: decoded,
                        request: request,
                        generation: gen,
                        isWarmupRefined: true
                    )
                }.value

                if Task.isCancelled { return }
                await MainActor.run {
                    guard let self, self.generation == gen, self.activeURL == request.url else { return }
                    onFrame(refinedFrame)
                }
            }
        }
        return gen
    }

    // MARK: - Playback Loop

    func stopPlayback() {
        playbackTask?.cancel()
        playbackTask = nil
        isPlaying = false
    }

    func startPlayback(
        durationSeconds: Double,
        nominalFPS: Double,
        resetTemporalStateIfNeeded: Bool,
        currentTimeProvider: @escaping @MainActor () -> Double,
        onAdvanceToTime: @escaping @MainActor (Double) -> Void,
        onPlaybackEnded: @escaping @MainActor () -> Void
    ) {
        stopPlayback()
        if resetTemporalStateIfNeeded {
            session?.resetTemporalState()
        }
        isPlaying = true
        let playGen = generation
        let stepSec = max(1.0 / 15.0, 1.0 / max(1.0, nominalFPS))

        playbackTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isPlaying else { break }
                let nextT = currentTimeProvider() + stepSec
                if nextT >= durationSeconds {
                    await MainActor.run {
                        guard self.isPlaying else { return }
                        self.isPlaying = false
                        self.playbackTask = nil
                        onPlaybackEnded()
                    }
                    break
                }
                onAdvanceToTime(nextT)
                try? await Task.sleep(nanoseconds: UInt64(stepSec * 1_000_000_000))
                if self.generation < playGen { break }
            }
        }
    }

    // MARK: - Video Export Task Management

    func startExport(
        request: ExportRequest,
        onEvent: @escaping @MainActor (ExportEvent) -> Void
    ) {
        exportTask?.cancel()
        isExporting = true
        let gen = generation

        exportTask = Task { [weak self] in
            do {
                let savedURL = try await ViewStereoVideoProcessor.shared.exportVideo(
                    sourceURL: request.sourceURL,
                    outputURL: request.outputURL,
                    metadata: request.metadata,
                    format: request.format,
                    preferredEngine: request.preferredEngine,
                    virtualDepthBasePercent: request.virtualDepthBasePercent,
                    depthGamma: request.depthGamma,
                    temporalSmoothing: request.temporalSmoothing,
                    lockDepthRange: request.lockDepthRange,
                    autoCutDetection: request.autoCutDetection,
                    isSwapped: request.isSwapped,
                    inputSource: request.inputSource,
                    preserveHDR: request.preserveHDR,
                    cardConfig: request.cardConfig,
                    toneOptions: request.toneOptions,
                    detailOptions: request.detailOptions,
                    colorOptions: request.colorOptions,
                    releaseAfterExport: request.releaseAfterExport
                ) { prog, frameIdx, totalFrames, fps in
                    Task { @MainActor [weak self] in
                        guard let self, self.isExporting else { return }
                        onEvent(.progress(progress: prog, frameIndex: frameIdx, totalFrames: totalFrames, fps: fps))
                    }
                }

                await MainActor.run {
                    guard let self else { return }
                    self.isExporting = false
                    self.exportTask = nil
                    if self.generation == gen {
                        onEvent(.completed(sourceURL: request.sourceURL, savedURL: savedURL, format: request.format))
                    }
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard let self else { return }
                    self.isExporting = false
                    self.exportTask = nil
                    onEvent(.cancelled)
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    self.isExporting = false
                    self.exportTask = nil
                    onEvent(.failed(message: error.localizedDescription))
                }
            }
        }
    }

    func cancelExport() {
        exportTask?.cancel()
        exportTask = nil
        isExporting = false
    }

    // MARK: - Pure Frame Result & Disparity Sample Grid Helpers

    nonisolated private static func inferAndBuildFrameResult(
        session: any StereoVideoDepthSessionManaging,
        backend: StereoVideoPlaybackBackend,
        cgImage: CGImage,
        decoded: StereoVideoPlaybackBackend.DecodedPreviewFrame,
        request: SeekRequest,
        generation: Int,
        isWarmupRefined: Bool
    ) -> RenderedFrameResult {
        let dOut = session.processVideoFrame(
            cgImage: cgImage,
            rgb24: decoded.rgb,
            width: decoded.width,
            height: decoded.height,
            targetDisparityPercent: request.targetDisparityPercent,
            depthGamma: request.depthGamma,
            temporalSmoothing: request.temporalSmoothing,
            lockDepthRange: request.lockDepthRange,
            autoCutDetection: request.autoCutDetection
        )
        let (leftRGB, rightRGB) = backend.synthesizeStereoPair(
            decoded.rgb,
            decoded.width,
            decoded.height,
            dOut.disparityMap,
            dOut.depthW,
            dOut.depthH,
            request.targetDisparityPercent,
            request.depthGamma,
            dOut.focusRatio
        )
        let dispPct = request.targetDisparityPercent
        let samples = makeDepthDisparitySamples(
            disparityMap: dOut.disparityMap,
            depthW: dOut.depthW,
            depthH: dOut.depthH,
            imageWidth: request.metadata.naturalWidth,
            imageHeight: request.metadata.naturalHeight,
            targetDisparityPercent: dispPct,
            depthGamma: request.depthGamma,
            focusRatio: dOut.focusRatio
        )
        return RenderedFrameResult(
            generation: generation,
            sourceURL: request.url,
            actualSeconds: decoded.actualSeconds,
            baseRGB: decoded.rgb,
            width: decoded.width,
            height: decoded.height,
            disparityMap: dOut.disparityMap,
            depthW: dOut.depthW,
            depthH: dOut.depthH,
            leftRGB: leftRGB,
            rightRGB: rightRGB,
            focusRatio: dOut.focusRatio,
            engineName: dOut.engineName,
            disparitySamples: samples,
            maxDisparityPercent: dispPct,
            nearParallaxPercent: -dispPct * (1.0 - dOut.focusRatio),
            farParallaxPercent: dispPct * dOut.focusRatio,
            naturalWidth: request.metadata.naturalWidth,
            naturalHeight: request.metadata.naturalHeight,
            isWarmupRefined: isWarmupRefined
        )
    }

    /// 動画等の 2D→3D 推論結果から軽量な 16×12 視差サンプル群を生成する（リアルタイムスライダー追従用）
    nonisolated static func makeDepthDisparitySamples(
        disparityMap: [Float],
        depthW: Int,
        depthH: Int,
        imageWidth w: Int,
        imageHeight h: Int,
        targetDisparityPercent: Double,
        depthGamma: Double,
        focusRatio: Double
    ) -> [DisparitySample] {
        guard w > 0, h > 0, depthW > 0, depthH > 0, disparityMap.count >= depthW * depthH else {
            return []
        }
        let maxBaselinePx = Double(w) * max(0.2, min(8.0, targetDisparityPercent)) / 100.0
        let cols = 16
        let rows = 12
        var samples: [DisparitySample] = []
        samples.reserveCapacity(cols * rows)
        for gy in 0..<rows {
            let v = 0.02 + 0.96 * Double(gy) / Double(rows - 1)
            let py = v * Double(h)
            for gx in 0..<cols {
                let u = 0.02 + 0.96 * Double(gx) / Double(cols - 1)
                let px = u * Double(w)
                let d = Double(ViewStereoDepthSynthesizer.sampleNormalizedDisparity(
                    disparityMap: disparityMap,
                    depthW: depthW,
                    depthH: depthH,
                    u: Float(u),
                    v: Float(v),
                    depthGamma: depthGamma
                ))
                samples.append(DisparitySample(
                    x: px,
                    y: py,
                    parallax: -(d - focusRatio) * maxBaselinePx,
                    saliency: 0.5,
                    foregroundWeight: 0.7
                ))
            }
        }
        return samples
    }
}
