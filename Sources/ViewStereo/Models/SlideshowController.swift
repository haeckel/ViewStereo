import AppKit
import Combine
import Foundation
import IOKit.pwr_mgt
import SwiftUI

/// 全画面・マルチモニタースライドショーの再生状態、先読みキャッシュ、タイマー、スリープ抑止を管理するコントローラ
@MainActor
final class SlideshowController: ObservableObject {
    // MARK: - Published State

    @Published private(set) var isActive: Bool = false
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var slides: [SlideshowSlide] = []
    @Published private(set) var currentIndex: Int = 0
    @Published private(set) var currentImage: NSImage? = nil
    @Published private(set) var isLoadingCurrentSlide: Bool = false
    @Published private(set) var progress: Double = 0.0
    @Published private(set) var transitionOpacity: Double = 1.0

    @Published var displayMode: StereoDisplayMode = .stereoviewCard
    @Published var sbsLayout: SlideshowSBSLayout = .standard
    @Published var isSwappedOverride: Bool = false
    @Published var isNegativeOverride: Bool = false
    @Published var intervalSeconds: Double = 5.0
    @Published var transition: SlideshowTransition = .dipToBlack
    @Published var isLooping: Bool = true
    @Published var isShuffled: Bool = false
    @Published var showOverlayInfo: Bool = true
    @Published var targetDisplay: SlideshowTargetDisplay = .currentScreen

    @Published private(set) var isExternalDisplayMode: Bool = false
    @Published private(set) var activeScreenName: String = ""
    @Published private(set) var activeTargetDisplayID: CGDirectDisplayID = 0
    @Published private(set) var isHiDPIScaledWarning: Bool = false
    @Published private(set) var isLibraryOriginalMode: Bool = false
    @Published private(set) var availableTargets: [SlideshowTargetDisplay] = [.currentScreen]

    var currentSlide: SlideshowSlide? {
        guard slides.indices.contains(currentIndex) else { return nil }
        return slides[currentIndex]
    }

    var onDidStop: ((SlideshowSlide?) -> Void)?

    // MARK: - Internal Context

    private weak var sourceViewModel: ViewStereoViewModel?
    private var folderRootURL: URL?
    private var folderSettingsSnapshot: [String: FolderItemSettings] = [:]
    private var defaultCardMountConfig: StereoCardMountConfig = StereoCardMountConfig()
    private var defaultFrameStyle: StereoFrameStyle = .off
    private var targetPixelSize: CGSize = CGSize(width: 1920, height: 1080)
    private var targetBackingScale: CGFloat = 2.0

    private var windowController: SlideshowWindowController?
    private var playbackTimer: Timer?
    private var screenObserver: NSObjectProtocol?
    private var sleepAssertionID: IOPMAssertionID = 0
    private var hasSleepAssertion: Bool = false

    private var renderGeneration: Int = 0
    private var prefetchedImages: [String: NSImage] = [:]
    private var prefetchTasks: [String: Task<Void, Never>] = [:]
    private var unshuffledSlides: [SlideshowSlide] = []

    init() {
        loadSettingsFromUserDefaults()
        refreshAvailableTargets()
    }

    deinit {
        if hasSleepAssertion {
            IOPMAssertionRelease(sleepAssertionID)
        }
    }

    // MARK: - Public Lifecycle

    func refreshAvailableTargets() {
        let targets = SlideshowTargetDisplay.availableTargets()
        availableTargets = targets
        if !targets.contains(targetDisplay) {
            targetDisplay = .currentScreen
        }
    }

    func start(
        from vm: ViewStereoViewModel,
        scope: SlideshowScope,
        target: SlideshowTargetDisplay? = nil,
        displayModeOverride: StereoDisplayMode? = nil
    ) {
        if isActive {
            stop(syncMainSelection: false)
        }

        refreshAvailableTargets()
        if let target {
            targetDisplay = target
        }

        let sourceItems: [StereoBatchItem]
        switch scope {
        case .selectedOnly:
            let selected = vm.browserStore.resolveBatchItems()
            sourceItems = selected.isEmpty ? vm.browserStore.allVisibleItems() : selected
        case .allInWorkspace:
            let visible = vm.browserStore.allVisibleItems()
            sourceItems = visible.isEmpty ? vm.browserStore.resolveBatchItems() : visible
        }

        var built = SlideshowQueueBuilder.buildSlides(
            from: sourceItems,
            activeItemID: vm.workspaceActiveItemID,
            shuffle: isShuffled
        )

        // フォルダ未選択でも単体画像が開かれていれば1枚で全画面表示する
        if built.slides.isEmpty, let singleURL = vm.leftURL, !vm.isVideoLoaded {
            let singleSlide = SlideshowSlide(
                id: singleURL.standardizedFileURL.path,
                leftURL: singleURL,
                rightURL: vm.rightURL,
                displayName: singleURL.lastPathComponent,
                batchItemID: vm.workspaceActiveItemID
            )
            built = ([singleSlide], 0)
        }

        guard !built.slides.isEmpty else { return }

        guard let screen = targetDisplay.resolveNSScreen() ?? SlideshowTargetDisplay.resolveCurrentScreen() else {
            return
        }

        sourceViewModel = vm
        folderRootURL = vm.workspaceRootFolder
        folderSettingsSnapshot = vm.folderSettingsMap
        defaultCardMountConfig = vm.appliedCardMountConfig
        defaultFrameStyle = vm.frameStyle
        isLibraryOriginalMode = (vm.interactionMode == .library)
        displayMode = displayModeOverride ?? vm.displayMode
        isSwappedOverride = false
        isNegativeOverride = false

        unshuffledSlides = sourceItems.filter { !$0.isVideo }.map { SlideshowSlide(item: $0) }
        if unshuffledSlides.isEmpty {
            unshuffledSlides = built.slides
        }
        slides = built.slides
        currentIndex = built.startIndex
        progress = 0.0
        transitionOpacity = 1.0
        prefetchedImages.removeAll()
        cancelAllPrefetches()

        configureTargetScreenMetrics(screen)

        isActive = true
        isPlaying = (slides.count > 1 && intervalSeconds > 0)

        let wc = SlideshowWindowController(controller: self, screen: screen, isExternal: isExternalDisplayMode)
        wc.onWindowClosed = { [weak self] in
            Task { @MainActor in
                self?.stop(syncMainSelection: true)
            }
        }
        windowController = wc
        wc.present()

        installScreenDisconnectObserver()
        loadCurrentSlide(animated: false)
        updatePlaybackTimer()
        updateSleepAssertion()
    }

    func stop(syncMainSelection: Bool = true) {
        guard isActive else { return }
        let lastSlide = currentSlide

        playbackTimer?.invalidate()
        playbackTimer = nil
        cancelAllPrefetches()
        prefetchedImages.removeAll()
        endPreventDisplaySleep()

        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }

        isActive = false
        isPlaying = false
        currentImage = nil
        isLoadingCurrentSlide = false
        progress = 0.0
        transitionOpacity = 1.0

        let wc = windowController
        windowController = nil
        wc?.dismiss()

        if syncMainSelection {
            onDidStop?(lastSlide)
        }
    }

    /// 再生中に出力先ディスプレイを切り替える
    func switchTargetDisplay(to newTarget: SlideshowTargetDisplay) {
        targetDisplay = newTarget
        guard isActive, let screen = newTarget.resolveNSScreen() else { return }
        configureTargetScreenMetrics(screen)
        windowController?.moveToScreen(screen, isExternal: isExternalDisplayMode)
        invalidateRenderedCacheAndReload()
    }

    // MARK: - Playback Controls

    func togglePlayPause() {
        guard isActive else { return }
        if intervalSeconds <= 0 {
            intervalSeconds = 5.0
            saveSettingsToUserDefaults()
            isPlaying = true
        } else {
            isPlaying.toggle()
        }
        updatePlaybackTimer()
        updateSleepAssertion()
    }

    func nextSlide(manual: Bool = false) {
        guard isActive, !slides.isEmpty else { return }
        guard let next = SlideshowQueueBuilder.nextIndex(
            current: currentIndex,
            delta: 1,
            count: slides.count,
            isLooping: isLooping
        ) else {
            if !manual {
                isPlaying = false
                updatePlaybackTimer()
                updateSleepAssertion()
            }
            return
        }
        jumpToSlide(index: next, animated: true)
    }

    func previousSlide() {
        guard isActive, !slides.isEmpty else { return }
        guard let prev = SlideshowQueueBuilder.nextIndex(
            current: currentIndex,
            delta: -1,
            count: slides.count,
            isLooping: isLooping
        ) else {
            return
        }
        jumpToSlide(index: prev, animated: true)
    }

    func jumpToSlide(index: Int, animated: Bool = true) {
        guard slides.indices.contains(index) else { return }
        currentIndex = index
        progress = 0.0
        loadCurrentSlide(animated: animated)
    }

    /// 外部モニター投影中にメイン画面のブラウザ選択へ追従させる
    func jumpToSlide(matchingItemID itemID: String) {
        guard isActive, isExternalDisplayMode else { return }
        if let idx = slides.firstIndex(where: { $0.batchItemID == itemID || $0.id == itemID }) {
            jumpToSlide(index: idx, animated: true)
        }
    }

    // MARK: - Live Settings Mutators

    func setDisplayMode(_ mode: StereoDisplayMode) {
        guard displayMode != mode else { return }
        displayMode = mode
        if isActive {
            invalidateRenderedCacheAndReload()
        }
    }

    func setSBSLayout(_ layout: SlideshowSBSLayout) {
        guard sbsLayout != layout else { return }
        sbsLayout = layout
        saveSettingsToUserDefaults()
        if isActive && displayMode == .sbs {
            invalidateRenderedCacheAndReload()
        }
    }

    func toggleSwapOverride() {
        isSwappedOverride.toggle()
        if isActive {
            invalidateRenderedCacheAndReload()
        }
    }

    func toggleNegativeOverride() {
        isNegativeOverride.toggle()
        if isActive {
            invalidateRenderedCacheAndReload()
        }
    }

    func setIntervalSeconds(_ seconds: Double) {
        intervalSeconds = seconds
        saveSettingsToUserDefaults()
        progress = 0.0
        if seconds <= 0 {
            isPlaying = false
        }
        updatePlaybackTimer()
        updateSleepAssertion()
    }

    func setTransition(_ newTransition: SlideshowTransition) {
        transition = newTransition
        saveSettingsToUserDefaults()
    }

    func toggleLooping() {
        isLooping.toggle()
        saveSettingsToUserDefaults()
    }

    func toggleShuffle() {
        isShuffled.toggle()
        saveSettingsToUserDefaults()
        guard isActive, slides.count > 1, let cur = currentSlide else { return }
        if isShuffled {
            var rest = slides.filter { $0.id != cur.id }
            rest.shuffle()
            slides = [cur] + rest
            currentIndex = 0
        } else {
            slides = unshuffledSlides
            currentIndex = slides.firstIndex(where: { $0.id == cur.id }) ?? 0
        }
        schedulePrefetch()
    }

    func toggleOverlayInfo() {
        showOverlayInfo.toggle()
        saveSettingsToUserDefaults()
    }

    // MARK: - Persistence

    private func loadSettingsFromUserDefaults() {
        let d = UserDefaults.standard
        if d.object(forKey: "VS.slideshow.intervalSeconds") != nil {
            intervalSeconds = d.double(forKey: "VS.slideshow.intervalSeconds")
        }
        if let raw = d.string(forKey: "VS.slideshow.transition"),
           let t = SlideshowTransition(rawValue: raw) {
            transition = t
        }
        if let raw = d.string(forKey: "VS.slideshow.sbsLayout"),
           let l = SlideshowSBSLayout(rawValue: raw) {
            sbsLayout = l
        }
        if d.object(forKey: "VS.slideshow.isLooping") != nil {
            isLooping = d.bool(forKey: "VS.slideshow.isLooping")
        }
        if d.object(forKey: "VS.slideshow.isShuffled") != nil {
            isShuffled = d.bool(forKey: "VS.slideshow.isShuffled")
        }
        if d.object(forKey: "VS.slideshow.showOverlayInfo") != nil {
            showOverlayInfo = d.bool(forKey: "VS.slideshow.showOverlayInfo")
        }
    }

    func saveSettingsToUserDefaults() {
        let d = UserDefaults.standard
        d.set(intervalSeconds, forKey: "VS.slideshow.intervalSeconds")
        d.set(transition.rawValue, forKey: "VS.slideshow.transition")
        d.set(sbsLayout.rawValue, forKey: "VS.slideshow.sbsLayout")
        d.set(isLooping, forKey: "VS.slideshow.isLooping")
        d.set(isShuffled, forKey: "VS.slideshow.isShuffled")
        d.set(showOverlayInfo, forKey: "VS.slideshow.showOverlayInfo")
    }

    // MARK: - Screen & Timer Helpers

    private func configureTargetScreenMetrics(_ screen: NSScreen) {
        let currentScreenID = SlideshowTargetDisplay.resolveCurrentScreen()
            .map { SlideshowTargetDisplay.screenDisplayID(for: $0) } ?? 0
        let targetID = SlideshowTargetDisplay.screenDisplayID(for: screen)
        activeTargetDisplayID = targetID
        activeScreenName = screen.localizedName
        isExternalDisplayMode = (targetID != 0 && currentScreenID != 0 && targetID != currentScreenID)
        targetBackingScale = max(1.0, screen.backingScaleFactor)
        targetPixelSize = CGSize(
            width: round(screen.frame.width * targetBackingScale),
            height: round(screen.frame.height * targetBackingScale)
        )
        // HiDPI 擬似スケーリング（整数でない倍率や Retina スケーリング）時の Polarized 1:1 注意判定
        isHiDPIScaledWarning = (targetBackingScale != 1.0)
    }

    private func installScreenDisconnectObserver() {
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isActive else { return }
                self.refreshAvailableTargets()
                let stillExists = NSScreen.screens.contains {
                    SlideshowTargetDisplay.screenDisplayID(for: $0) == self.activeTargetDisplayID
                }
                if !stillExists {
                    self.stop(syncMainSelection: true)
                }
            }
        }
    }

    private func updatePlaybackTimer() {
        playbackTimer?.invalidate()
        playbackTimer = nil
        guard isActive, isPlaying, intervalSeconds > 0, slides.count > 1 else { return }

        let tick: TimeInterval = 0.05
        playbackTimer = Timer.scheduledTimer(withTimeInterval: tick, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isActive, self.isPlaying, !self.isLoadingCurrentSlide else { return }
                let step = tick / max(0.5, self.intervalSeconds)
                self.progress += step
                if self.progress >= 1.0 {
                    self.progress = 0.0
                    self.nextSlide(manual: false)
                }
            }
        }
    }

    private func updateSleepAssertion() {
        if isActive && isPlaying {
            beginPreventDisplaySleep()
        } else {
            endPreventDisplaySleep()
        }
    }

    private func beginPreventDisplaySleep() {
        guard !hasSleepAssertion else { return }
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypeNoDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "ViewStereo Fullscreen Slideshow" as CFString,
            &id
        )
        if result == kIOReturnSuccess {
            sleepAssertionID = id
            hasSleepAssertion = true
        }
    }

    private func endPreventDisplaySleep() {
        guard hasSleepAssertion else { return }
        IOPMAssertionRelease(sleepAssertionID)
        sleepAssertionID = 0
        hasSleepAssertion = false
    }

    // MARK: - Rendering & Prefetch Pipeline

    private func invalidateRenderedCacheAndReload() {
        prefetchedImages.removeAll()
        cancelAllPrefetches()
        loadCurrentSlide(animated: false)
    }

    private func cancelAllPrefetches() {
        for task in prefetchTasks.values {
            task.cancel()
        }
        prefetchTasks.removeAll()
    }

    private func loadCurrentSlide(animated: Bool) {
        guard let slide = currentSlide else { return }
        renderGeneration &+= 1
        let gen = renderGeneration

        if let cached = prefetchedImages[slide.id] {
            applyRenderedImage(cached, animated: animated)
            isLoadingCurrentSlide = false
            schedulePrefetch()
            return
        }

        isLoadingCurrentSlide = true
        let ctx = makeRenderSnapshot(for: slide)

        Task {
            let img = await Task.detached(priority: .userInitiated) {
                Self.renderSlideImage(ctx: ctx)
            }.value

            guard gen == self.renderGeneration, self.isActive else { return }
            self.isLoadingCurrentSlide = false
            if let img {
                self.prefetchedImages[slide.id] = img
                self.applyRenderedImage(img, animated: animated)
            }
            self.schedulePrefetch()
        }
    }

    private func applyRenderedImage(_ image: NSImage, animated: Bool) {
        guard animated, transition != .cut, currentImage != nil else {
            transitionOpacity = 1.0
            currentImage = image
            return
        }

        let dur = transition.fadeDuration
        if transition == .dipToBlack {
            withAnimation(.easeIn(duration: dur * 0.5)) {
                transitionOpacity = 0.0
            }
            let gen = renderGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + dur * 0.52) { [weak self] in
                guard let self, self.renderGeneration == gen, self.isActive else { return }
                self.currentImage = image
                withAnimation(.easeOut(duration: dur * 0.5)) {
                    self.transitionOpacity = 1.0
                }
            }
        } else {
            // Short crossfade
            withAnimation(.easeInOut(duration: dur)) {
                currentImage = image
                transitionOpacity = 1.0
            }
        }
    }

    private func schedulePrefetch() {
        guard isActive else { return }
        let indices = SlideshowQueueBuilder.prefetchIndices(
            current: currentIndex,
            count: slides.count,
            isLooping: isLooping,
            maxAhead: 2
        )
        let keepIDs = Set(([currentIndex] + indices).compactMap { slides.indices.contains($0) ? slides[$0].id : nil })
        prefetchedImages = prefetchedImages.filter { keepIDs.contains($0.key) }

        for idx in indices {
            let slide = slides[idx]
            if prefetchedImages[slide.id] != nil || prefetchTasks[slide.id] != nil {
                continue
            }
            let ctx = makeRenderSnapshot(for: slide)
            let gen = renderGeneration
            prefetchTasks[slide.id] = Task { [weak self] in
                let img = await Task.detached(priority: .utility) {
                    Self.renderSlideImage(ctx: ctx)
                }.value
                await MainActor.run {
                    guard let self else { return }
                    self.prefetchTasks[slide.id] = nil
                    guard self.isActive, self.renderGeneration == gen, let img else { return }
                    self.prefetchedImages[slide.id] = img
                }
            }
        }
    }

    private struct SlideRenderSnapshot: Sendable {
        let slide: SlideshowSlide
        let folderRootURL: URL?
        let relKey: String?
        let itemSettings: FolderItemSettings?
        let isLibraryOriginalMode: Bool
        let displayMode: StereoDisplayMode
        let sbsLayout: SlideshowSBSLayout
        let isSwappedOverride: Bool
        let isNegativeOverride: Bool
        let defaultCardConfig: StereoCardMountConfig
        let defaultFrameStyle: StereoFrameStyle
        let targetPixelWidth: Int
        let targetPixelHeight: Int
        let targetBackingScale: CGFloat
    }

    private func makeRenderSnapshot(for slide: SlideshowSlide) -> SlideRenderSnapshot {
        let relKey: String? = folderRootURL.flatMap {
            WorkspaceFolderSettingsStore.relativeKey(for: slide.leftURL, in: $0)
        }
        let itemSettings = relKey.flatMap { folderSettingsSnapshot[$0] }
        return SlideRenderSnapshot(
            slide: slide,
            folderRootURL: folderRootURL,
            relKey: relKey,
            itemSettings: itemSettings,
            isLibraryOriginalMode: isLibraryOriginalMode,
            displayMode: displayMode,
            sbsLayout: sbsLayout,
            isSwappedOverride: isSwappedOverride,
            isNegativeOverride: isNegativeOverride,
            defaultCardConfig: defaultCardMountConfig,
            defaultFrameStyle: defaultFrameStyle,
            targetPixelWidth: max(2, Int(targetPixelSize.width)),
            targetPixelHeight: max(2, Int(targetPixelSize.height)),
            targetBackingScale: targetBackingScale
        )
    }

    nonisolated private static func renderSlideImage(ctx: SlideRenderSnapshot) -> NSImage? {
        let maxDim = min(2560, max(1440, max(ctx.targetPixelWidth, ctx.targetPixelHeight)))

        // 1. ライブラリーモード（元画像表示）
        if ctx.isLibraryOriginalMode {
            if let rURL = ctx.slide.rightURL,
               let (lRGB, lw, lh) = ViewStereoViewModel.loadNormalizedRGB(url: ctx.slide.leftURL),
               let (rRGB, rw, rh) = ViewStereoViewModel.loadNormalizedRGB(url: rURL),
               lw == rw, lh == rh {
                let (pL, pw, ph) = ViewStereoViewModel.downsampleForPreview(lRGB, width: lw, height: lh, maxDim: maxDim / 2)
                let (pR, _, _) = ViewStereoViewModel.downsampleForPreview(rRGB, width: lw, height: lh, maxDim: maxDim / 2)
                let combined = ViewStereoViewModel.combineSBS(left: pL, right: pR, width: pw, height: ph)
                return ViewStereoViewModel.makeNSImage(from: combined, width: pw * 2, height: ph)
            }
            guard let (rgb, w, h) = ViewStereoViewModel.loadNormalizedRGB(url: ctx.slide.leftURL) else {
                return nil
            }
            let (pRGB, pw, ph) = ViewStereoViewModel.downsampleForPreview(rgb, width: w, height: h, maxDim: maxDim)
            return ViewStereoViewModel.makeNSImage(from: pRGB, width: pw, height: ph)
        }

        // 2. 編集・ステレオ鑑賞モード（まず StereoPreviewCache を優先参照）
        var leftRGB: [UInt8]?
        var rightRGB: [UInt8]?
        var cardMask: [UInt8]?
        var width = 0
        var height = 0
        var mountHint: StereoCardMountRenderer.MountAppearanceHint?
        var baseSwapped = ctx.itemSettings?.isSwapped ?? false
        var baseNegative = ctx.itemSettings?.isNegativeInverted ?? false
        var preserveArch = false

        if let root = ctx.folderRootURL,
           let key = ctx.relKey,
           let cached = StereoPreviewCache.load(folderURL: root, relKey: key) {
            leftRGB = cached.leftRGB
            rightRGB = cached.rightRGB
            cardMask = cached.cardMask
            width = cached.metadata.width
            height = cached.metadata.height
            mountHint = cached.metadata.mountAppearanceHint
            baseSwapped = cached.metadata.isSwapped
            baseNegative = cached.metadata.isNegativeInverted ?? baseNegative
            preserveArch = cached.metadata.preservedArch
        } else {
            // キャッシュ未生成時の高速フォールバック読み込み
            if let rURL = ctx.slide.rightURL,
               let (lRaw, lw, lh) = ViewStereoViewModel.loadNormalizedRGB(url: ctx.slide.leftURL),
               let (rRaw, rw, rh) = ViewStereoViewModel.loadNormalizedRGB(url: rURL),
               lw == rw, lh == rh {
                let (pL, pw, ph) = ViewStereoViewModel.downsampleForPreview(lRaw, width: lw, height: lh, maxDim: maxDim)
                let (pR, _, _) = ViewStereoViewModel.downsampleForPreview(rRaw, width: lw, height: lh, maxDim: maxDim)
                leftRGB = pL
                rightRGB = pR
                width = pw
                height = ph
            } else if let (lRaw, rRaw, pw0, ph0) = ViewStereoViewModel.loadStereoPairFromContainer(url: ctx.slide.leftURL) {
                let (pL, pw, ph) = ViewStereoViewModel.downsampleForPreview(lRaw, width: pw0, height: ph0, maxDim: maxDim)
                let (pR, _, _) = ViewStereoViewModel.downsampleForPreview(rRaw, width: pw0, height: ph0, maxDim: maxDim)
                leftRGB = pL
                rightRGB = pR
                width = pw
                height = ph
            } else if let (rgb, w0, h0) = ViewStereoViewModel.loadNormalizedRGB(url: ctx.slide.leftURL) {
                if Double(w0) > Double(h0) * 1.15 {
                    let halfW = w0 / 2
                    var lSplit = [UInt8](repeating: 0, count: halfW * h0 * 3)
                    var rSplit = [UInt8](repeating: 0, count: halfW * h0 * 3)
                    for y in 0..<h0 {
                        let srcRow = y * w0 * 3
                        let dstRow = y * halfW * 3
                        let rowBytes = halfW * 3
                        lSplit[dstRow..<(dstRow + rowBytes)] = rgb[srcRow..<(srcRow + rowBytes)]
                        rSplit[dstRow..<(dstRow + rowBytes)] = rgb[(srcRow + rowBytes)..<(srcRow + rowBytes * 2)]
                    }
                    let (pL, pw, ph) = ViewStereoViewModel.downsampleForPreview(lSplit, width: halfW, height: h0, maxDim: maxDim)
                    let (pR, _, _) = ViewStereoViewModel.downsampleForPreview(rSplit, width: halfW, height: h0, maxDim: maxDim)
                    leftRGB = pL
                    rightRGB = pR
                    width = pw
                    height = ph
                } else {
                    let (p2D, pw, ph) = ViewStereoViewModel.downsampleForPreview(rgb, width: w0, height: h0, maxDim: maxDim)
                    leftRGB = p2D
                    rightRGB = p2D
                    width = pw
                    height = ph
                }
            }
        }

        guard var dispL = leftRGB, var dispR = rightRGB, width > 0, height > 0 else {
            return nil
        }

        let effectiveSwapped = baseSwapped != ctx.isSwappedOverride
        let effectiveNegative = baseNegative != ctx.isNegativeOverride

        if effectiveNegative {
            ViewStereoViewModel.invertNegativeRGB(&dispL)
            ViewStereoViewModel.invertNegativeRGB(&dispR)
        }

        if ctx.displayMode != .stereoviewCard {
            ViewStereoViewModel.applyFrameStyleIfNeeded(
                left: &dispL,
                right: &dispR,
                width: width,
                height: height,
                style: ctx.defaultFrameStyle
            )
        }

        let trimmed = ViewStereoViewModel.trimToTightBoundingBox(
            left: dispL,
            right: dispR,
            mask: (ctx.displayMode == .stereoviewCard || preserveArch) ? cardMask : nil,
            width: width,
            height: height
        )

        // 3. Polarized 物理ピクセル 1:1 出力
        if ctx.displayMode == .polarized {
            return SlideshowImageComposer.composePhysicalPolarized(
                leftRGB: trimmed.left,
                rightRGB: trimmed.right,
                width: trimmed.width,
                height: trimmed.height,
                targetPixelWidth: ctx.targetPixelWidth,
                targetPixelHeight: ctx.targetPixelHeight,
                backingScaleFactor: ctx.targetBackingScale,
                isSwapped: effectiveSwapped
            )
        }

        // 4. Full-SBS / Half-SBS 画面フィット出力
        if ctx.displayMode == .sbs && ctx.sbsLayout != .standard {
            return SlideshowImageComposer.composeScreenSBS(
                leftRGB: trimmed.left,
                rightRGB: trimmed.right,
                width: trimmed.width,
                height: trimmed.height,
                targetPixelWidth: ctx.targetPixelWidth,
                targetPixelHeight: ctx.targetPixelHeight,
                backingScaleFactor: ctx.targetBackingScale,
                layout: ctx.sbsLayout,
                isSwapped: effectiveSwapped
            )
        }

        // 5. 標準のステレオ方式（StereoView / SBS / LRRL / Dubois / Anaglyph / 2D）
        return ViewStereoViewModel.renderPreviewNSImage(
            left: trimmed.left,
            right: trimmed.right,
            width: trimmed.width,
            height: trimmed.height,
            mode: ctx.displayMode,
            isSwapped: effectiveSwapped,
            transparentCorners: true,
            cardConfig: ctx.defaultCardConfig,
            mountContext: nil,
            mountHint: mountHint,
            cardAlphaMask: trimmed.mask
        )
    }
}
