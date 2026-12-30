import AppKit
import StereoStudioCore
import SwiftUI
import UniformTypeIdentifiers

extension AboutBrandInfo {
    static let viewStereo = AboutBrandInfo(
        prefixTitle: "View",
        suffixTitle: "Stereo",
        badgeLetter: "V",
        subtitleKey: nil,
        engineTagline: "19th Century Stereoview Restoration & Intelligent Stereo Window Studio",
        fallbackVersion: "0.8.1",
        fallbackBuild: "1",
        websiteURL: URL(string: "https://viewstereo.p-media.jp/"),
        websiteLabel: "viewstereo.p-media.jp",
        copyrightText: "© 2026 StereoStudio Labs / P-Media. All rights reserved.",
        windowWidth: 540,
        windowHeight: 390
    )
}

final class ViewStereoAppDelegate: NSObject, NSApplicationDelegate {
    weak var vm: ViewStereoViewModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSWindow.allowsAutomaticWindowTabbing = false
        UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")
    }

    func applicationWillTerminate(_ notification: Notification) {
        ViewStereoLLMService.terminateSharedImmediatelySync()
        MainActor.assumeIsolated {
            vm?.saveWorkspaceFolderSettings(silent: true)
        }
    }
}

@main
struct ViewStereoApp: App {
    @NSApplicationDelegateAdaptor(ViewStereoAppDelegate.self) var appDelegate
    @StateObject private var vm = ViewStereoViewModel()
    @ObservedObject private var settings = ViewStereoSettings.shared
    @Environment(\.openWindow) private var openWindow

    init() {
        if CommandLine.arguments.contains("--export-draft-dataset") {
            let code = StereoCardBatchDatasetBuilder.runFromCLI(arguments: CommandLine.arguments)
            exit(code)
        }
        if CommandLine.arguments.contains("--eval-v3-gates") {
            let code = StereoCardSegV3Benchmark.runFromCLI(arguments: CommandLine.arguments)
            exit(code)
        }
        if CommandLine.arguments.contains("--eval-window-dir") {
            let code = StereoWindowEvalCLI.runWindowEvalFromCLI(arguments: CommandLine.arguments)
            exit(code)
        }
        StudioUpdateManager.shared.configure(brand: .viewStereo)
    }

    private var isJapanese: Bool {
        StudioDocumentationSupport.prefersJapanese()
    }

    var body: some Scene {
        // 1. メインウィンドウ
        WindowGroup(id: "main") {
            ContentView(vm: vm)
                .onAppear {
                    appDelegate.vm = vm
                }
                .onOpenURL { url in
                    if url.pathExtension.lowercased() == "vslib" {
                        vm.switchLibraryPackage(to: url)
                    } else {
                        vm.handleDroppedURLs([url])
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 860)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About ViewStereo") {
                    openWindow(id: "about")
                }
                Button("Check for Updates...") {
                    StudioUpdateManager.shared.checkForUpdates(isUserInitiated: true)
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Session") {
                    vm.resetToInitialState()
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!vm.canStartNewSessionFromMenu)

                Button("Open Workspace Folder...") {
                    vm.openWorkspaceFolderPanel()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(vm.isBatchRunning)

                Menu(String(localized: "Open Recent Folder")) {
                    let recentPaths = Array(settings.recentWorkspaceFolderPaths.prefix(ViewStereoSettings.maxRecentWorkspaceFolderCount))
                    if recentPaths.isEmpty {
                        Text(String(localized: "No Recent Folders"))
                    } else {
                        ForEach(recentPaths, id: \.self) { path in
                            let url = URL(fileURLWithPath: path, isDirectory: true)
                            Button(url.lastPathComponent) {
                                if FileManager.default.fileExists(atPath: path) {
                                    vm.setWorkspaceRootFolder(url)
                                    vm.isShowingFileBrowser = true
                                }
                            }
                            .disabled(vm.isBatchRunning || vm.isProcessing)
                        }
                    }
                }
                .disabled(vm.isBatchRunning)

                Button("Open Image...") {
                    vm.openImagesPanel()
                }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(vm.isBatchRunning)

                Button(vm.fileMenuBatchExportTitle) {
                    vm.startBatchProcessingFromBrowser()
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(!vm.canRunBatchExportFromMenu)

                Button("Verify Selected Stereo") {
                    vm.startStereoVerificationFromBrowser()
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])
                .disabled(!vm.canRunPreAnalyzeFromMenu)

                Divider()

                Button("Select All Files in Browser") {
                    if NSApp.keyWindow?.firstResponder is NSTextView {
                        NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                    } else {
                        vm.selectAllBrowserFiles()
                    }
                }
                .keyboardShortcut("a", modifiers: .command)
                .disabled(!vm.canSelectAllBrowserFilesFromMenu)

                Button("Deselect All") {
                    vm.deselectAllBrowserNodes()
                }
                .keyboardShortcut("a", modifiers: [.option, .command])
                .disabled(!vm.canDeselectAllBrowserNodesFromMenu)

                Divider()

                Button("Quick Export to Output Folder") {
                    vm.quickExportToWorkspaceOutput()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!vm.hasLoadedImages || vm.isProcessing || vm.isBatchRunning)

                Button(String(localized: "Export Image...")) {
                    vm.exportImage()
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(!vm.hasLoadedImages || vm.isProcessing || vm.isBatchRunning)

                Button("Save Adjustments") {
                    vm.saveWorkspaceFolderSettings()
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!vm.canSaveAdjustmentsFromMenu)

                Button("Import and Merge .vstereo...") {
                    vm.openImportSidecarPanel()
                }
                .disabled(!vm.canImportSidecarFromMenu)

                Button("Open Stereo Workbench...") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        _ = vm.toggleWorkbenchMode()
                    }
                }
                .keyboardShortcut("m", modifiers: [.command, .option])
                .disabled((!vm.canEnterWorkbench && vm.surfaceMode != .workbench) || !vm.hasLoadedImages || vm.isProcessing)

                Divider()

                Menu("Send to Studio") {
                    Button("Send to SplatStereo (3DGS)...") {
                        vm.sendToStudioApp(.splatstereo)
                    }
                    .disabled(!vm.canSendToStudioFromMenu)

                    Button("Send to DepthStereo (2.5D)...") {
                        vm.sendToStudioApp(.depthstereo)
                    }
                    .disabled(!vm.canSendToStudioFromMenu)

                    Button("Send to PanorStereo (360°)...") {
                        vm.sendToStudioApp(.panorstereo)
                    }
                    .disabled(!vm.canSendToStudioFromMenu)

                    Button("Send to 2DtoStereo (2D→3D)...") {
                        vm.sendToStudioApp(.twoDToStereo)
                    }
                    .disabled(!vm.canSendToStudioFromMenu)
                }
                .disabled(!vm.canSendToStudioFromMenu)
            }
            CommandGroup(replacing: .undoRedo) {
                Button(vm.undoMenuTitle) {
                    vm.performUndo()
                }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!vm.canPerformUndo || vm.isProcessing || vm.isBatchRunning)

                Button(vm.redoMenuTitle) {
                    vm.performRedo()
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!vm.canPerformRedo || vm.isProcessing || vm.isBatchRunning)
            }
            CommandMenu("Stereo") {
                Button("Auto Align & Window") {
                    vm.runAutoAlignment()
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(!vm.hasLoadedImages || vm.isProcessing)

                Button("Swap Left / Right") {
                    vm.swapLeftRight()
                }
                .keyboardShortcut("x", modifiers: [])
                .disabled(vm.isProcessing)

                Button("Invert Negative / Positive") {
                    vm.toggleNegativeInvert()
                }
                .keyboardShortcut("i", modifiers: [])
                .disabled(!vm.hasLoadedImages || vm.isProcessing)

                Divider()

                Button("StereoView") { vm.displayMode = .stereoviewCard }
                    .keyboardShortcut("1", modifiers: .command)
                Button("SBS") { vm.displayMode = .sbs }
                    .keyboardShortcut("2", modifiers: .command)
                Button("LR/RL") { vm.displayMode = .lrrl }
                    .keyboardShortcut("3", modifiers: .command)
                Button("Dubois") { vm.displayMode = .dubois }
                    .keyboardShortcut("4", modifiers: .command)
                Button("Color Anaglyph") { vm.displayMode = .colorAnaglyph }
                    .keyboardShortcut("5", modifiers: .command)
                Button("Gray Anaglyph") { vm.displayMode = .grayAnaglyph }
                    .keyboardShortcut("6", modifiers: .command)
                Button("Polarized") { vm.displayMode = .polarized }
                    .keyboardShortcut("7", modifiers: .command)
                Button("2D") { vm.displayMode = .twoD }
                    .keyboardShortcut("8", modifiers: .command)
            }
            CommandMenu("Slideshow") {
                Button(vm.isSlideshowActive
                    ? String(localized: "Stop Slideshow")
                    : String(localized: "Start Slideshow")) {
                    vm.toggleSlideshow()
                }
                .keyboardShortcut("p", modifiers: [.option, .command])
                .disabled(!vm.isSlideshowActive && !vm.canStartSlideshow)

                Button(String(localized: "Play / Pause Slideshow")) {
                    vm.slideshowController.togglePlayPause()
                }
                .disabled(!vm.isSlideshowActive)

                Divider()

                Button(String(localized: "Previous Slide")) {
                    vm.slideshowController.previousSlide()
                }
                .disabled(!vm.isSlideshowActive)

                Button(String(localized: "Next Slide")) {
                    vm.slideshowController.nextSlide(manual: true)
                }
                .disabled(!vm.isSlideshowActive)

                Divider()

                Menu(String(localized: "Target Display")) {
                    ForEach(vm.slideshowController.availableTargets) { target in
                        Button(target.displayName) {
                            if vm.isSlideshowActive {
                                vm.slideshowController.switchTargetDisplay(to: target)
                            } else {
                                vm.startSlideshow(target: target)
                            }
                        }
                    }
                }
                .disabled(!vm.isSlideshowActive && !vm.canStartSlideshow)
            }
            CommandMenu("Panels") {
                Button(isJapanese ? "ライブラリーモード (L / G)" : "Library Mode (L / G)") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        vm.enterLibraryMode()
                    }
                }
                .disabled(vm.isProcessing || vm.isBatchRunning)

                Button(isJapanese ? "編集モード (E / D)" : "Edit Mode (E / D)") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        vm.enterEditMode()
                    }
                }
                .disabled(vm.isProcessing || vm.isBatchRunning)

                Divider()

                Button("Toggle File Browser") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        vm.isShowingFileBrowser.toggle()
                    }
                }
                .keyboardShortcut("l", modifiers: [.option, .command])

                Button("Toggle Sidebar") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        vm.isShowingInspector.toggle()
                    }
                }
                .keyboardShortcut("0", modifiers: [.option, .command])

                Divider()

                Button("Toggle Basic Recipe Panel") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        if vm.interactionMode == .library { vm.enterEditMode() }
                        if !vm.isShowingInspector { vm.isShowingInspector = true }
                        vm.selectedInspectorTab = 0
                    }
                }
                .keyboardShortcut("1", modifiers: [.option, .command])

                Button("Toggle Stereoview Card Mount Panel") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        if vm.interactionMode == .library { vm.enterEditMode() }
                        if !vm.isShowingInspector { vm.isShowingInspector = true }
                        vm.selectedInspectorTab = 1
                    }
                }
                .keyboardShortcut("2", modifiers: [.option, .command])

                Button("Toggle Vintage Restoration Panel") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        if vm.interactionMode == .library { vm.enterEditMode() }
                        if !vm.isShowingInspector { vm.isShowingInspector = true }
                        vm.selectedInspectorTab = 2
                    }
                }
                .keyboardShortcut("3", modifiers: [.option, .command])

                Button("Toggle Colorization Panel") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        if vm.interactionMode == .library { vm.enterEditMode() }
                        if !vm.isShowingInspector { vm.isShowingInspector = true }
                        vm.selectedInspectorTab = 3
                    }
                }
                .keyboardShortcut("4", modifiers: [.option, .command])

                Button("Toggle Export Panel") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        if vm.interactionMode == .library { vm.enterEditMode() }
                        if !vm.isShowingInspector { vm.isShowingInspector = true }
                        vm.selectedInspectorTab = 4
                    }
                }
                .keyboardShortcut("5", modifiers: [.option, .command])
            }
            CommandGroup(replacing: .help) {
                Button("ViewStereo Help") {
                    openWindow(id: "help")
                }
                .keyboardShortcut("?", modifiers: .command)

                Button(isJapanese ? "オンラインマニュアル..." : "Online Manual...") {
                    if let url = StudioDocumentationSupport.onlineManualURL(forAppName: "ViewStereo", isJapanese: isJapanese) {
                        NSWorkspace.shared.open(url)
                    }
                }

                Divider()

                Button(isJapanese ? "アップデートを確認..." : "Check for Updates...") {
                    StudioUpdateManager.shared.checkForUpdates(isUserInitiated: true)
                }
            }
        }

        // 2. ヘルプウィンドウ
        Window("ViewStereo Help", id: "help") {
            HelpView(isJapanese: isJapanese, fallbackAppName: "ViewStereo")
        }
        .defaultSize(width: 900, height: 680)

        // 3. アバウトウィンドウ
        Window("About ViewStereo", id: "about") {
            AboutView(brand: .viewStereo)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)

        // 4. 設定ウィンドウ
        Settings {
            AppSettingsView()
        }
    }
}

struct AppSettingsView: View {
    @ObservedObject private var settings = ViewStereoSettings.shared
    @StateObject private var downloader = StudioDepthModelDownloader(appFolder: "ViewStereo")

    var body: some View {
        TabView(selection: $settings.selectedSettingsTab) {
            // タブ1: 全般
            Form {
                Section("Workspace & Startup") {
                    Picker("On Launch", selection: $settings.startupFolderActionRaw) {
                        ForEach(StartupFolderAction.allCases) { action in
                            Text(LocalizedStringKey(action.rawValue)).tag(action.rawValue)
                        }
                    }

                    Toggle("Keep Restoration Recipe Across Images", isOn: $settings.keepRecipeAcrossImages)
                }

                Section("Auto Correction") {
                    Toggle("Auto-Swap Reversed Stereo (Pseudoscopic)", isOn: $settings.autoSwapPseudoscopic)
                    Picker("Color Match Method", selection: $settings.defaultAutoColorEngineRaw) {
                        Text("RAFT AI (Spatial)").tag(StereoAutoColorEngine.raftSpatial.rawValue)
                        Text("Fast Histogram").tag(StereoAutoColorEngine.histogramFast.rawValue)
                    }
                    Text("Color Match Method Description")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section("Export") {
                    Toggle(String(localized: "Embed Archival Metadata (IPTC) on Export"), isOn: $settings.embedArchivalMetadataOnExport)
                }

                Section("Appearance & Accessibility") {
                    Toggle("Large Text Mode (1.2x UI Scale)", isOn: $settings.useLargeTextMode)
                }
            }
            .formStyle(.grouped)
            .tabItem {
                Label("General", systemImage: "gearshape")
            }
            .tag(ViewStereoSettingsTab.general)

            // タブ2: AI モデル
            AIModelsSettingsTab(settings: settings, downloader: downloader)
                .tabItem {
                    Label("AI Models", systemImage: "cpu")
                }
                .tag(ViewStereoSettingsTab.aiModels)

            // タブ3: ライブラリ管理
            LibrarySettingsTab(settings: settings)
                .tabItem {
                    Label("Library", systemImage: "books.vertical")
                }
                .tag(ViewStereoSettingsTab.library)
        }
        .frame(width: 620, height: 700)
        .preferredColorScheme(.dark)
    }
}

private struct AIModelsSettingsTab: View {
    private enum PendingDeleteAlert: Identifiable {
        case sam3
        case auxiliary(model: StudioAuxiliaryModel, ownerFolder: String)
        case stereoDepth(model: StudioStereoDepthModel)
        case languageModel

        var id: String {
            switch self {
            case .sam3: return "sam3"
            case .auxiliary(let model, let owner): return "aux_\(model.rawValue)_\(owner)"
            case .stereoDepth(let model): return "stereoDepth_\(model.rawValue)"
            case .languageModel: return "languageModel"
            }
        }
    }

    @StateObject private var sam3Downloader = SAM3ModelDownloader()
    @StateObject private var auxDownloader = StudioAuxiliaryModelDownloader(appFolder: "ViewStereo")
    @StateObject private var stereoDepthDownloader = StudioStereoDepthModelDownloader(appFolder: "ViewStereo")
    @ObservedObject private var llmService = ViewStereoLLMService.shared
    @AppStorage(StereoCardSAM3Fallback.modeDefaultsKey) private var sam3ModeRaw: String = SAM3SegmentationMode.fallback.rawValue
    @ObservedObject var settings: ViewStereoSettings
    @ObservedObject var downloader: StudioDepthModelDownloader
    @State private var memoryReleasedNotice: String? = nil
    @State private var llmActionNotice: String? = nil
    @State private var auxActionNotice: String? = nil
    @State private var auxStatusTick: Int = 0
    @State private var stereoDepthActionNotice: String? = nil
    @State private var stereoDepthStatusTick: Int = 0
    @State private var pendingDeleteAlert: PendingDeleteAlert? = nil

    private var isJapanese: Bool {
        StudioDocumentationSupport.prefersJapanese()
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 14) {
                // MARK: - 深度推定 AI エンジン ヘッダー
                HStack(spacing: 12) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.title2)
                        .foregroundColor(.palestineGreen)
                        .frame(width: 32)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "Depth Estimation AI Engine"))
                            .font(.headline)

                        let ready = StudioDepthEngine.isAnyModelInstalled(preferredAppFolder: "ViewStereo")
                        Text(ready ? String(localized: "Model Ready") : String(localized: "Apple Vision Fallback Active (No Core ML Model)"))
                            .font(.subheadline.bold())
                            .foregroundColor(ready ? .palestineGreen : .orange)
                    }

                    Spacer()

                    Button(String(localized: "Open Models Folder")) {
                        let dir = StudioModelLocator.sharedModelsDirectory(subpath: "Models", createIfMissing: true)
                        NSWorkspace.shared.open(dir)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Picker(String(localized: "Preferred Engine"), selection: $settings.depthModelEngineRaw) {
                        ForEach(StudioDepthEngine.allCases) { engine in
                            Text(engine.shortLabel).tag(engine.rawValue)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: 210)
                }

                Text(String(localized: "depth_ai_engine_description"))
                    .font(.system(.subheadline, design: .rounded))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                // MARK: - 使用可能な深度モデル一覧
                VStack(alignment: .leading, spacing: 10) {
                    Text(String(localized: "Available Depth Models (MoGe-2 / Depth Anything / Apple Depth Pro 2)"))
                        .font(.system(.subheadline, design: .rounded).bold())

                    ForEach(StudioDepthEngine.allCases) { engine in
                        DepthModelRowCard(
                            engine: engine,
                            isActive: settings.depthModelEngineRaw == engine.rawValue,
                            located: engine.locateInstalledModel(preferredAppFolder: "ViewStereo"),
                            isJapanese: isJapanese,
                            downloader: downloader,
                            onSelect: {
                                settings.depthModelEngineRaw = engine.rawValue
                            },
                            onDownload: {
                                downloader.downloadModel(for: engine) { _ in
                                    settings.depthModelEngineRaw = engine.rawValue
                                }
                            }
                        )
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.05)))

                if downloader.isDownloading {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(downloader.statusMessage)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Button(String(localized: "Cancel")) {
                                downloader.cancelDownload()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        ProgressView(value: downloader.progress)
                    }
                }

                if let err = downloader.errorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.palestineRed)
                }

                Divider()

                // MARK: - メモリ管理
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(String(localized: "Release depth AI models after inference"), isOn: $settings.releaseAIModelsAfterGeneration)
                        .font(.system(.headline, design: .rounded))
                        .tint(.palestineGreen)

                    Text(String(localized: "release_depth_ai_models_description"))
                        .font(.system(.subheadline, design: .rounded))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 10) {
                        Button(action: {
                            ViewStereoDepthSynthesizer.shared.releaseCachedModels()
                            memoryReleasedNotice = String(localized: "Cached AI models released from memory.")
                        }) {
                            Label(String(localized: "Release Memory Now"), systemImage: "arrow.counterclockwise.circle")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        if let notice = memoryReleasedNotice {
                            Text(notice)
                                .font(.caption)
                                .foregroundColor(.palestineGreen)
                        }
                    }
                    .padding(.top, 2)
                }

                Divider()

                // MARK: - 補助 AI モデル（AI 彩色・LaMa 背景補完・全アプリ共有）
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Image(systemName: "paintpalette.fill")
                            .font(.title3)
                            .foregroundColor(.pink)
                            .frame(width: 28)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(localized: "Shared Auxiliary AI Models (Colorization & LaMa)"))
                                .font(.headline)
                            Text(String(localized: "shared_aux_models_description"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    ForEach(StudioAuxiliaryModel.allCases) { model in
                        auxiliaryModelRow(model)
                    }

                    if auxDownloader.isDownloading {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(auxDownloader.statusMessage)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Button(String(localized: "Cancel")) {
                                    auxDownloader.cancelDownload()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                            ProgressView(value: auxDownloader.progress)
                        }
                    }

                    if let err = auxDownloader.errorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundColor(.palestineRed)
                    }
                    if let notice = auxActionNotice {
                        Text(notice)
                            .font(.caption)
                            .foregroundColor(.palestineGreen)
                    }
                }
                .id(auxStatusTick)
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.05)))

                Divider()

                // MARK: - 実写ステレオ深度 AI（WAFT-Stereo オンデマンド導入）
                stereoDepthSection

                Divider()

                // MARK: - 内蔵修復・解析 AI モデル
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles")
                            .font(.title3)
                            .foregroundColor(.indigo)
                            .frame(width: 28)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(localized: "Bundled Restoration & Segmentation Models"))
                                .font(.headline)
                            Text(String(localized: "bundled_models_description"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    bundledModelRow(name: "StereoCardSeg", desc: String(localized: "Stereoview card mount & L/R panel segmentation"))
                    bundledModelRow(name: "SAM2_1TinyImageEncoderFLOAT16", title: "SAM 2.1 Tiny", desc: String(localized: "Subject foreground mask & occlusion boundary"))
                    bundledModelRow(name: "NAFNetDeblur", title: "NAFNet Deblur", desc: String(localized: "Optical deblurring & vintage focus restoration"))
                    bundledModelRow(
                        name: "RAFT768",
                        title: "RAFT-Large (768×768)",
                        desc: String(localized: "RAFT optical flow for dense stereo color & exposure matching"),
                        isPresentOverride: StereoRAFTColorMatcher.isRAFTModelAvailable
                    )
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.05)))

                // MARK: - Optional High-Precision Segmentation (SAM 3)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.title3)
                            .foregroundColor(.brightAmber)
                            .frame(width: 28)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Optional High-Precision Segmentation (SAM 3)")
                                .font(.headline)
                            HStack(spacing: 6) {
                                Text("~1.69 GB · SAM License")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                if let licenseURL = URL(string: "https://huggingface.co/heypatkay/solume-sam3-coreml/blob/main/sam3/LICENSE") {
                                    Link("License", destination: licenseURL)
                                        .font(.caption)
                                }
                            }
                        }

                        Spacer()

                        if sam3Downloader.isInstalled {
                            Text("Installed")
                                .font(.system(.caption, design: .rounded).bold())
                                .foregroundColor(.brightTeal)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.brightTeal.opacity(0.14)))
                        }
                    }

                    if sam3Downloader.isDownloading {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: sam3Downloader.progress)
                                .tint(.brightAmber)
                            Text(sam3Downloader.statusText)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    } else if sam3Downloader.isInstalled {
                        HStack {
                            Picker("SAM 3 Mode", selection: $sam3ModeRaw) {
                                ForEach(SAM3SegmentationMode.allCases) { mode in
                                    Text(mode.rawValue).tag(mode.rawValue)
                                }
                            }
                            .pickerStyle(.menu)
                            .frame(maxWidth: 260)
                            Spacer()
                            Button("Delete", role: .destructive) {
                                pendingDeleteAlert = .sam3
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    } else {
                        HStack {
                            Text("Used as high-precision fallback when StereoCardSeg / SAM 2.1 fails, or via Workbench \"Re-detect with SAM 3\".")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Spacer()
                            Button("Download (~1.69 GB)") {
                                sam3Downloader.downloadModels()
                            }
                            .buttonStyle(StereoTintedButtonStyle(accent: .brightAmber, compact: true))
                        }
                    }

                    if let err = sam3Downloader.errorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.05)))
                .onAppear {
                    sam3Downloader.refreshStatus()
                }

                Divider()

                // MARK: - 第 3 セクション: 言語 AI（OCR 構造化・翻訳 / Gemma 4 E2B Core AI）
                languageAISection
            }
            .padding(18)
        }
        .alert(item: $pendingDeleteAlert) { item in
            switch item {
            case .sam3:
                return Alert(
                    title: Text(isJapanese ? "SAM 3 モデルを削除" : "Delete SAM 3 Models"),
                    message: Text(isJapanese
                                  ? "ダウンロード済みの SAM 3 モデル（~1.69 GB）を削除しますか？必要な場合は再度ダウンロードできます。"
                                  : "Are you sure you want to delete the downloaded SAM 3 models (~1.69 GB)? You can re-download them later if needed."),
                    primaryButton: .destructive(Text(isJapanese ? "削除" : "Delete")) {
                        sam3Downloader.deleteModels()
                    },
                    secondaryButton: .cancel()
                )
            case .auxiliary(let model, let ownerFolder):
                let isCrossAppShared = (ownerFolder != "ViewStereo")
                let msgJA = isCrossAppShared
                    ? "「\(ownerFolder)」に保存されている共有モデル（\(model.shortLabel)）を削除しますか？2DtoStereo や DepthStereo など他の StereoStudio アプリからも利用できなくなります。"
                    : "ダウンロード済みの \(model.shortLabel) を削除しますか？必要な場合は再度ダウンロードできます。"
                let msgEN = isCrossAppShared
                    ? "Delete the shared model (\(model.shortLabel)) stored in \"\(ownerFolder)\"? It will no longer be available to other StereoStudio apps (such as 2DtoStereo or DepthStereo) until re-downloaded."
                    : "Delete the downloaded \(model.shortLabel) model? You can re-download it later if needed."
                return Alert(
                    title: Text(isJapanese ? "共有 AI モデルを削除" : "Delete Shared AI Model"),
                    message: Text(isJapanese ? msgJA : msgEN),
                    primaryButton: .destructive(Text(isJapanese ? "削除" : "Delete")) {
                        performDeleteAuxiliaryModel(model)
                    },
                    secondaryButton: .cancel()
                )
            case .stereoDepth(let model):
                return Alert(
                    title: Text(String(localized: "stereo_depth_delete_title")),
                    message: Text(String(localized: "stereo_depth_delete_message")),
                    primaryButton: .destructive(Text(isJapanese ? "削除" : "Delete")) {
                        performDeleteStereoDepthModel(model)
                    },
                    secondaryButton: .cancel()
                )
            case .languageModel:
                return Alert(
                    title: Text(String(localized: "llm_delete_model_and_cache_title")),
                    message: Text(String(localized: "llm_delete_model_and_cache_message")),
                    primaryButton: .destructive(Text(isJapanese ? "削除" : "Delete")) {
                        Task {
                            do {
                                try await llmService.deleteModelAndCache()
                                llmActionNotice = String(localized: "llm_deleted_notice")
                            } catch {
                                llmService.downloader.errorMessage = error.localizedDescription
                            }
                        }
                    },
                    secondaryButton: .cancel()
                )
            }
        }
    }

    @ViewBuilder
    private var languageAISection: some View {
        let langModel = StudioLanguageModel.gemma4E2BCoreAI32K
        let byteFmt: (Int64) -> String = { bytes in
            StudioLanguageModel.formatStorageBytes(bytes)
        }

        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                Image(systemName: "text.viewfinder")
                    .font(.title3)
                    .foregroundColor(.brightAmber)
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Language AI (OCR Structuring & Translation)"))
                        .font(.headline)
                    Text(String(localized: "llm_section_description"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                if llmService.isOSSupported {
                    languageAIStateBadge
                }
            }

            if !llmService.isOSSupported {
                HStack(spacing: 10) {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.brightAmber)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "llm_macos27_required_notice"))
                            .font(.subheadline.bold())
                        Text(String(localized: "llm_macos27_required_detail"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.brightAmber.opacity(0.08)))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(langModel.displayName)
                                .font(.system(.subheadline, design: .rounded).bold())

                            if llmService.isModelInstalled {
                                Text(String(
                                    format: String(localized: "llm_storage_info_format"),
                                    byteFmt(llmService.modelStorageBytes),
                                    byteFmt(llmService.cacheStorageBytes)
                                ))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                                if llmService.needsInitialOptimization {
                                    Text(String(localized: llmService.hasPhysicalCacheFiles
                                                ? "llm_revalidation_needed_hint"
                                                : "llm_initial_optimization_hint"))
                                        .font(.caption2)
                                        .foregroundColor(.brightAmber.opacity(0.92))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            } else {
                                Text(String(localized: "llm_storage_uninstalled_hint"))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        Spacer(minLength: 8)

                        if llmService.downloader.isDownloading {
                            HStack(spacing: 6) {
                                Button(isJapanese ? "一時停止" : "Pause") {
                                    llmService.downloader.pauseDownload()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button(String(localized: "Cancel")) {
                                    llmService.downloader.cancelDownload()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        } else if llmService.isModelInstalled {
                            HStack(spacing: 6) {
                                if llmService.needsInitialOptimization {
                                    Button(action: {
                                        llmActionNotice = nil
                                        Task {
                                            let ok = await llmService.warmUpModelNow()
                                            if ok {
                                                llmActionNotice = String(localized: "llm_optimization_completed_notice")
                                            }
                                        }
                                    }) {
                                        Label(String(localized: "llm_optimize_now_button"), systemImage: "bolt.fill")
                                    }
                                    .buttonStyle(StereoTintedButtonStyle(accent: .brightAmber, compact: true))
                                    .disabled(llmService.isBusy)
                                    .help(String(localized: "llm_optimize_now_help"))
                                }

                                Button(action: {
                                    Task {
                                        await llmService.shutdownAsync()
                                        llmActionNotice = String(localized: "llm_memory_released_notice")
                                    }
                                }) {
                                    Label(String(localized: "llm_release_memory_button"), systemImage: "arrow.counterclockwise.circle")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(llmService.lifecycleState == .unloaded && !llmService.isBusy)

                                Button(role: .destructive) {
                                    pendingDeleteAlert = .languageModel
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help(String(localized: "llm_delete_model_and_cache_title"))
                            }
                        } else if llmService.downloader.isPaused {
                            HStack(spacing: 6) {
                                Button(String(localized: "llm_resume_download_button")) {
                                    llmActionNotice = nil
                                    llmService.downloader.resumeDownload { _ in
                                        Task { @MainActor in
                                            llmService.refreshModelStatus()
                                        }
                                    }
                                }
                                .buttonStyle(StereoTintedButtonStyle(accent: .brightAmber, compact: true))

                                Button(String(localized: "Cancel")) {
                                    llmService.downloader.cancelDownload()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        } else {
                            Button(String(localized: "llm_download_button")) {
                                llmActionNotice = nil
                                llmService.downloader.downloadModel(langModel) { _ in
                                    Task { @MainActor in
                                        llmService.refreshModelStatus()
                                    }
                                }
                            }
                            .buttonStyle(StereoTintedButtonStyle(accent: .brightAmber, compact: true))
                            .disabled(downloader.isDownloading || auxDownloader.isDownloading || stereoDepthDownloader.isDownloading)
                        }
                    }

                    if llmService.downloader.isDownloading || (llmService.downloader.isPaused && llmService.downloader.downloadedBytes > 0) {
                        VStack(alignment: .leading, spacing: 3) {
                            ProgressView(value: llmService.downloader.progress)
                                .tint(.brightAmber)
                            HStack(spacing: 6) {
                                let totalForDisplay = llmService.downloader.totalBytes > 0
                                    ? llmService.downloader.totalBytes
                                    : langModel.expectedBytes
                                let numericProgress = StudioLanguageModel.formatDownloadProgress(
                                    downloadedBytes: llmService.downloader.downloadedBytes,
                                    totalBytes: totalForDisplay,
                                    bytesPerSecond: llmService.downloader.isDownloading ? llmService.downloader.bytesPerSecond : 0.0,
                                    isJapanese: isJapanese
                                )
                                Text(llmService.downloader.isPaused
                                     ? "\(numericProgress) \(String(localized: "llm_paused_progress_suffix"))"
                                     : numericProgress)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                                Spacer(minLength: 4)
                                if llmService.downloader.progress >= 0.97 && llmService.downloader.isDownloading {
                                    Text(llmService.downloader.statusMessage)
                                        .font(.caption2)
                                        .foregroundColor(.brightAmber)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }

                    if let banner = llmService.statusBannerMessage {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(banner)
                                .font(.caption)
                                .foregroundColor(.brightAmber)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button(String(localized: "Cancel")) {
                                llmService.cancelCurrentOperation()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        .padding(7)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.brightAmber.opacity(0.10)))
                    }

                    if let dlErr = llmService.downloader.errorMessage ?? llmService.lastErrorMessage {
                        Text(dlErr)
                            .font(.caption)
                            .foregroundColor(.palestineRed)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let notice = llmActionNotice {
                        Text(notice)
                            .font(.caption)
                            .foregroundColor(.palestineGreen)
                    }

                    Divider().opacity(0.4)

                    HStack(spacing: 12) {
                        Picker(String(localized: "llm_idle_unload_label"), selection: $settings.llmIdleUnloadSeconds) {
                            Text(String(localized: "llm_idle_30s")).tag(30)
                            Text(String(localized: "llm_idle_180s")).tag(180)
                            Text(String(localized: "llm_idle_manual_only")).tag(0)
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: 280)

                        Spacer()
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Toggle(String(localized: "llm_auto_extract_on_ocr_toggle"), isOn: $settings.llmAutoExtractOnOCR)
                            .font(.system(.subheadline, design: .rounded))
                            .tint(.brightAmber)

                        Text(String(localized: "llm_auto_extract_on_ocr_help"))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.05)))
        .onAppear {
            llmService.refreshModelStatus()
        }
    }

    @ViewBuilder
    private var languageAIStateBadge: some View {
        let (label, color): (String, Color) = {
            switch llmService.lifecycleState {
            case .unloaded:
                return (String(localized: "llm_state_unloaded"), .secondary)
            case .warmingUp(let isFirst):
                return (
                    isFirst ? String(localized: "llm_state_first_compile") : String(localized: "llm_state_warming"),
                    .brightAmber
                )
            case .active:
                return (String(localized: "llm_state_active"), .brightAmber)
            case .idleWarm:
                return (String(localized: "llm_state_idle_warm"), .palestineGreen)
            }
        }()

        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundColor(color)
    }

    private func performDeleteStereoDepthModel(_ model: StudioStereoDepthModel) {
        do {
            _ = try stereoDepthDownloader.deleteModel(model)
            stereoDepthActionNotice = String(localized: "stereo_depth_deleted_notice")
            stereoDepthStatusTick += 1
        } catch {
            stereoDepthDownloader.errorMessage = isJapanese
                ? "削除に失敗しました: \(error.localizedDescription)"
                : "Failed to delete: \(error.localizedDescription)"
        }
    }

    private func stereoDepthEngineDisplayLabel(_ pref: StereoDepthEnginePreference) -> String {
        switch pref {
        case .auto:
            return String(localized: "stereo_depth_engine_auto")
        case .waftStereo:
            return String(localized: "stereo_depth_engine_waft")
        case .raft:
            return String(localized: "stereo_depth_engine_raft")
        }
    }

    @ViewBuilder
    private var stereoDepthSection: some View {
        let model = StudioStereoDepthModel.waftStereoDAv2S640FP16
        let installed = model.isInstalled(preferredAppFolder: "ViewStereo")
        let aneValid = installed && model.isANEPrewarmCacheValid()
        let totalBytes = installed ? model.installedTotalBytes(preferredAppFolder: "ViewStereo") : 0

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "cube.transparent")
                    .font(.title3)
                    .foregroundColor(.brightTeal)
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "stereo_depth_section_title"))
                        .font(.headline)
                    Text(String(localized: "stereo_depth_section_description"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 6)

                stereoDepthStateBadge(
                    isDownloading: stereoDepthDownloader.isDownloading,
                    isPrewarming: stereoDepthDownloader.isPrewarmingANE,
                    isInstalled: installed,
                    isANEValid: aneValid
                )
            }

            HStack(spacing: 10) {
                Picker(String(localized: "stereo_depth_engine_picker_label"), selection: $settings.stereoDepthEngineRaw) {
                    ForEach(StereoDepthEnginePreference.allCases) { pref in
                        Text(stereoDepthEngineDisplayLabel(pref)).tag(pref.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 420)
                Spacer()
            }

            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(isJapanese ? model.displayName : model.displayNameEN)
                        .font(.system(.subheadline, design: .rounded).bold())

                    Text(isJapanese ? model.badgeSummary : model.badgeSummaryEN)
                        .font(.system(.caption2, design: .rounded))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if installed {
                        Text(String(
                            format: String(localized: "stereo_depth_storage_format"),
                            StudioLanguageModel.formatStorageBytes(totalBytes)
                        ))
                        .font(.caption2)
                        .foregroundColor(.secondary)

                        if !aneValid && !stereoDepthDownloader.isPrewarmingANE {
                            Text(String(localized: "stereo_depth_gpu_fallback_hint"))
                                .font(.caption2)
                                .foregroundColor(.brightAmber.opacity(0.92))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text(String(localized: "stereo_depth_uninstalled_hint"))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 8)

                if stereoDepthDownloader.isDownloading {
                    Button(String(localized: "Cancel")) {
                        stereoDepthDownloader.cancelDownload()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else if stereoDepthDownloader.isPrewarmingANE {
                    Button(String(localized: "stereo_depth_skip_prewarm_button")) {
                        stereoDepthDownloader.cancelPrewarm()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else if installed {
                    HStack(spacing: 6) {
                        if !aneValid {
                            Button(action: {
                                stereoDepthActionNotice = nil
                                stereoDepthDownloader.startBackgroundANEPrewarm(for: model)
                            }) {
                                Label(String(localized: "stereo_depth_prewarm_button"), systemImage: "bolt.fill")
                            }
                            .buttonStyle(StereoTintedButtonStyle(accent: .brightTeal, compact: true))
                            .help(String(localized: "stereo_depth_prewarm_help"))
                        }

                        Button(role: .destructive) {
                            pendingDeleteAlert = .stereoDepth(model: model)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help(String(localized: "stereo_depth_delete_title"))
                    }
                } else {
                    Button(String(localized: "stereo_depth_download_button")) {
                        stereoDepthActionNotice = nil
                        stereoDepthDownloader.downloadModel(model, prewarmANEAfterInstall: true) { _ in
                            DispatchQueue.main.async {
                                stereoDepthActionNotice = String(localized: "stereo_depth_installed_notice")
                                stereoDepthStatusTick += 1
                            }
                        }
                    }
                    .buttonStyle(StereoTintedButtonStyle(accent: .brightTeal, compact: true))
                    .disabled(downloader.isDownloading || auxDownloader.isDownloading || llmService.downloader.isDownloading)
                }
            }

            if stereoDepthDownloader.isDownloading {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: stereoDepthDownloader.progress)
                        .tint(.brightTeal)
                    HStack {
                        Text(stereoDepthDownloader.statusMessage)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Text(String(format: "%.0f%%", stereoDepthDownloader.progress * 100.0))
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                }
            } else if stereoDepthDownloader.isPrewarmingANE {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(stereoDepthDownloader.statusMessage)
                        .font(.caption)
                        .foregroundColor(.brightAmber)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.brightAmber.opacity(0.10)))
            }

            if let err = stereoDepthDownloader.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.palestineRed)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let notice = stereoDepthActionNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundColor(.palestineGreen)
            }
        }
        .id(stereoDepthStatusTick)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.05)))
    }

    @ViewBuilder
    private func stereoDepthStateBadge(
        isDownloading: Bool,
        isPrewarming: Bool,
        isInstalled: Bool,
        isANEValid: Bool
    ) -> some View {
        let (label, color): (String, Color) = {
            if isDownloading {
                return (String(localized: "stereo_depth_state_downloading"), .brightAmber)
            }
            if isPrewarming {
                return (String(localized: "stereo_depth_state_prewarming"), .brightAmber)
            }
            if isInstalled {
                return isANEValid
                    ? (String(localized: "stereo_depth_state_ready_ane"), .palestineGreen)
                    : (String(localized: "stereo_depth_state_ready_gpu"), .brightTeal)
            }
            return (String(localized: "stereo_depth_state_uninstalled"), .secondary)
        }()

        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundColor(color)
    }

    private func performDeleteAuxiliaryModel(_ model: StudioAuxiliaryModel) {
        do {
            if model.isColorizerModel {
                StereoVintageRestorationEngine.releaseCachedModels()
            } else if model == .lamaInpaint {
                StudioCleanPlateGenerator.releaseCachedModel()
            }
            _ = try auxDownloader.deleteModel(model)
            auxActionNotice = isJapanese
                ? "\(model.shortLabel) を削除しました。"
                : "Deleted \(model.shortLabel)."
            auxStatusTick += 1
        } catch {
            auxDownloader.errorMessage = isJapanese
                ? "削除に失敗しました: \(error.localizedDescription)"
                : "Failed to delete: \(error.localizedDescription)"
        }
    }

    private func auxiliaryModelTitle(_ model: StudioAuxiliaryModel) -> String {
        switch model {
        case .ddColorLarge:
            return isJapanese ? "DDColor Large (高品位 FP16)" : "DDColor Large (FP16)"
        case .ddColorTiny:
            return isJapanese ? "DDColor Tiny (軽量高速)" : "DDColor Tiny (Fast)"
        case .lamaInpaint:
            return isJapanese ? "LaMa Clean-Plate (背景補完)" : "LaMa Clean-Plate"
        }
    }

    @ViewBuilder
    private func auxiliaryModelRow(_ model: StudioAuxiliaryModel) -> some View {
        let located = model.locateInstalledModel(preferredAppFolder: "ViewStereo")
        let installed = (located != nil)
        let isPreferredColorizer = model.isColorizerModel && (settings.preferredColorizerModel == model)

        HStack(spacing: 10) {
            Image(systemName: model.isColorizerModel ? "paintpalette.fill" : "wand.and.stars")
                .foregroundColor(model.isColorizerModel ? .pink : .brightTeal)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(auxiliaryModelTitle(model))
                        .font(.system(.subheadline, design: .rounded).bold())
                        .lineLimit(1)
                        .layoutPriority(1)

                    if isPreferredColorizer && installed {
                        Text(String(localized: "Preferred"))
                            .font(.system(size: 9.5, weight: .bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.pink.opacity(0.22), in: Capsule())
                            .foregroundColor(.pink)
                    }

                    if let owner = located?.ownerFolder {
                        Text(isJapanese ? "共有: \(owner)" : "Shared: \(owner)")
                            .font(.system(size: 9.5, weight: .medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.brightTeal.opacity(0.16), in: Capsule())
                            .foregroundColor(.brightTeal)
                    }
                }
                Text(isJapanese ? model.badgeSummary : model.badgeSummaryEN)
                    .font(.system(.caption2, design: .rounded))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 6)

            if installed, let owner = located?.ownerFolder {
                HStack(spacing: 6) {
                    if model.isColorizerModel {
                        Button(isPreferredColorizer ? String(localized: "Selected") : String(localized: "Use")) {
                            settings.preferredColorizerModel = model
                            StereoVintageRestorationEngine.releaseCachedModels()
                            auxStatusTick += 1
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isPreferredColorizer)
                    } else {
                        Text(String(localized: "Ready"))
                            .font(.system(.caption, design: .rounded).bold())
                            .foregroundColor(.brightTeal)
                    }

                    Button(role: .destructive) {
                        if owner != "ViewStereo" {
                            pendingDeleteAlert = .auxiliary(model: model, ownerFolder: owner)
                        } else {
                            performDeleteAuxiliaryModel(model)
                        }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(String(localized: "Delete model from shared folder"))
                    .disabled(auxDownloader.isDownloading)
                }
            } else {
                Button(String(localized: "Download")) {
                    auxActionNotice = nil
                    auxDownloader.downloadModel(model) { _ in
                        DispatchQueue.main.async {
                            if model.isColorizerModel {
                                settings.preferredColorizerModel = model
                                StereoVintageRestorationEngine.releaseCachedModels()
                            } else if model == .lamaInpaint {
                                StudioCleanPlateGenerator.releaseCachedModel()
                            }
                            auxActionNotice = isJapanese
                                ? "\(model.shortLabel) を導入しました。"
                                : "Installed \(model.shortLabel)."
                            auxStatusTick += 1
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(model.isColorizerModel ? .pink : .brightTeal)
                .controlSize(.small)
                .disabled(auxDownloader.isDownloading || downloader.isDownloading || stereoDepthDownloader.isDownloading)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func bundledModelRow(name: String, title: String? = nil, desc: String, isPresentOverride: Bool? = nil) -> some View {
        let present = isPresentOverride ?? (Bundle.main.url(forResource: name, withExtension: "mlmodelc") != nil)
        HStack(spacing: 10) {
            Image(systemName: "checkmark.seal.fill")
                .foregroundColor(present ? .brightTeal : .secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(title ?? name)
                    .font(.system(.subheadline, design: .rounded).bold())
                Text(desc)
                    .font(.system(.caption, design: .rounded))
                    .foregroundColor(.secondary)
            }
            Spacer()
            Text(present ? String(localized: "Bundled") : String(localized: "Missing"))
                .font(.system(.caption, design: .rounded).bold())
                .foregroundColor(present ? .brightTeal : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill((present ? Color.brightTeal : Color.secondary).opacity(0.12)))
        }
        .padding(.vertical, 4)
    }
}

private struct DepthModelRowCard: View {
    let engine: StudioDepthEngine
    let isActive: Bool
    let located: StudioModelLocator.LocatedModel?
    let isJapanese: Bool
    @ObservedObject var downloader: StudioDepthModelDownloader
    let onSelect: () -> Void
    let onDownload: () -> Void

    private var installed: Bool { located != nil }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: engine.isAppleEngine ? "apple.logo" : (engine.isMoGeEngine ? "gyroscope" : "cube.transparent"))
                .foregroundColor(engine.isAppleEngine ? .primary : (engine.isMoGeEngine ? .brightTeal : .blue))
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(isJapanese ? engine.displayName : engine.displayNameEN)
                        .font(.system(.subheadline, design: .rounded).bold())
                    if isActive {
                        Text(String(localized: "Selected"))
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundColor(.brightBlue)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.brightBlue.opacity(0.14)))
                    }
                }
                HStack(spacing: 4) {
                    Text(isJapanese ? engine.badgeSummary : engine.badgeSummaryEN)
                        .font(.system(.caption, design: .rounded))
                        .foregroundColor(.secondary)
                    if let loc = located, loc.ownerFolder != "ViewStereo" {
                        Text(String(format: String(localized: "· Shared from %@"), loc.ownerFolder))
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundColor(.brightBlue.opacity(0.9))
                    }
                }
            }

            Spacer()

            if installed {
                Text(String(localized: "Available"))
                    .font(.system(.caption, design: .rounded).bold())
                    .foregroundColor(.palestineGreen)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.palestineGreen.opacity(0.12)))
            } else if downloader.isDownloading && downloader.downloadingEngine == engine {
                ProgressView(value: downloader.progress)
                    .frame(width: 60)
            } else {
                Button(String(localized: "Download")) {
                    onDownload()
                }
                .buttonStyle(StereoTintedButtonStyle(accent: .brightBlue, compact: true))
                .disabled(downloader.isDownloading)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.secondary.opacity(isActive ? 0.12 : 0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(isActive ? Color.brightBlue.opacity(0.4) : Color.clear, lineWidth: 1)
                )
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if installed {
                onSelect()
            }
        }
    }
}

// MARK: - ライブラリ管理タブ (.vslib)

private struct LibrarySettingsTab: View {
    @ObservedObject var settings: ViewStereoSettings

    @State private var useCentralLibrary: Bool = ViewStereoLibraryManager.shared.useCentralLibrary
    @State private var libraryPath: String = ViewStereoLibraryManager.shared.libraryRootURL.path
    @State private var entries: [LibraryFolderEntry] = []
    @State private var summary: LibraryStorageSummary = LibraryStorageSummary(
        totalFolders: 0,
        missingFolders: 0,
        orphanFolders: 0,
        totalItems: 0,
        settingsBytes: 0,
        previewBytes: 0
    )
    @State private var isLoading: Bool = false
    @State private var isOperating: Bool = false
    @State private var statusBanner: String? = nil
    @State private var errorBanner: String? = nil

    @State private var activeAlert: LibraryAlertAction? = nil

    private enum LibraryAlertAction: Identifiable {
        case deleteFolder(LibraryFolderEntry)
        case clearAllPreviews
        case cleanupMissing
        case cleanupOrphans

        var id: String {
            switch self {
            case .deleteFolder(let entry): return "deleteFolder:\(entry.hash)"
            case .clearAllPreviews: return "clearAllPreviews"
            case .cleanupMissing: return "cleanupMissing"
            case .cleanupOrphans: return "cleanupOrphans"
            }
        }
    }

    private var isJapanese: Bool {
        StudioDocumentationSupport.prefersJapanese()
    }

    private var isDefaultLocation: Bool {
        ViewStereoLibraryManager.shared.libraryRootURL.standardizedFileURL
            == ViewStereoLibraryManager.shared.defaultLibraryRootURL.standardizedFileURL
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 14) {
                if let msg = statusBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.palestineGreen)
                        Text(msg)
                            .font(.caption)
                        Spacer()
                        Button {
                            statusBanner = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.palestineGreen.opacity(0.12)))
                }

                if let err = errorBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text(err)
                            .font(.caption)
                        Spacer()
                        Button {
                            errorBanner = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.14)))
                }

                // MARK: - 1. ライブラリ保存場所 & モード
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Image(systemName: "books.vertical.fill")
                            .font(.title3)
                            .foregroundColor(.brightAmber)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(isJapanese ? "ViewStereo ライブラリ (.vslib)" : "ViewStereo Library (.vslib)")
                                .font(.headline)
                            Text(isJapanese
                                 ? "画像フォルダを汚さずに、調整設定・検証結果・高速プレビューキャッシュを一元管理します。"
                                 : "Centrally manages adjustments, verification records, and preview caches without cluttering image folders.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }

                    Toggle(isOn: $useCentralLibrary) {
                        Text(isJapanese ? "一元管理ライブラリを使用する（推奨）" : "Use Central Library (Recommended)")
                            .font(.subheadline)
                    }
                    .onChange(of: useCentralLibrary) { _, newValue in
                        ViewStereoLibraryManager.shared.useCentralLibrary = newValue
                        statusBanner = newValue
                            ? (isJapanese ? "一元管理ライブラリを有効にしました" : "Central Library enabled")
                            : (isJapanese ? "元フォルダ直下（ViewStereo_Settings.json）モードに切り替えました" : "Switched to per-folder ViewStereo_Settings.json mode")
                    }

                    Divider().opacity(0.25)

                    VStack(alignment: .leading, spacing: 6) {
                        Text(isJapanese ? "現在のライブラリ保存先" : "Current Library Location")
                            .font(.caption.bold())
                            .foregroundColor(.secondary)

                        HStack(spacing: 8) {
                            Text(libraryPath)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(libraryPath)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.25)))

                            Button(isJapanese ? "Finder で表示" : "Show in Finder") {
                                let url = ViewStereoLibraryManager.shared.libraryRootURL
                                ViewStereoLibraryManager.shared.ensureLibraryStructure()
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        HStack(spacing: 8) {
                            Button(isJapanese ? "ライブラリを移動..." : "Move Library...") {
                                chooseMoveLibraryDestination()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isOperating)

                            Button(isJapanese ? "別のライブラリに切り替え..." : "Switch Library...") {
                                chooseSwitchLibraryTarget()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isOperating)

                            if !isDefaultLocation {
                                Button(isJapanese ? "デフォルトに戻す" : "Reset to Default") {
                                    let def = ViewStereoLibraryManager.shared.resetLibraryLocationToDefault()
                                    libraryPath = def.path
                                    statusBanner = isJapanese
                                        ? "ライブラリ保存先をデフォルトに戻しました"
                                        : "Library location reset to default"
                                    refreshLibraryState()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(isOperating)
                            }
                            Spacer()
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.06)))

                // MARK: - 2. ストレージ使用状況 & キャッシュ管理
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Image(systemName: "internaldrive")
                            .font(.title3)
                            .foregroundColor(.brightTeal)
                        Text(isJapanese ? "ストレージ使用状況" : "Storage Breakdown")
                            .font(.headline)
                        Spacer()
                        if isLoading || isOperating {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Button {
                            refreshLibraryState()
                        } label: {
                            Label(isJapanese ? "再スキャン" : "Rescan", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isLoading || isOperating)
                    }

                    HStack(spacing: 12) {
                        storageMetricBox(
                            title: isJapanese ? "設定データ (Settings)" : "Settings Data",
                            value: ByteCountFormatter.string(fromByteCount: summary.settingsBytes, countStyle: .file),
                            sub: isJapanese
                                ? "\(summary.totalFolders) フォルダ / \(summary.totalItems) 項目"
                                : "\(summary.totalFolders) folders / \(summary.totalItems) items",
                            accent: .brightAmber
                        )
                        storageMetricBox(
                            title: isJapanese ? "プレビューキャッシュ" : "Preview Cache",
                            value: ByteCountFormatter.string(fromByteCount: summary.previewBytes, countStyle: .file),
                            sub: isJapanese ? "削除しても設定は保持されます" : "Safe to delete anytime",
                            accent: .brightTeal
                        )
                        storageMetricBox(
                            title: isJapanese ? "合計容量" : "Total Size",
                            value: ByteCountFormatter.string(fromByteCount: summary.totalBytes, countStyle: .file),
                            sub: isJapanese
                                ? (summary.missingFolders + summary.orphanFolders > 0
                                    ? "要整理: \(summary.missingFolders + summary.orphanFolders) 件"
                                    : "健全な状態")
                                : (summary.missingFolders + summary.orphanFolders > 0
                                    ? "Cleanup needed: \(summary.missingFolders + summary.orphanFolders)"
                                    : "Healthy"),
                            accent: (summary.missingFolders + summary.orphanFolders > 0) ? .orange : .palestineGreen
                        )
                    }

                    HStack(spacing: 8) {
                        Button(isJapanese ? "プレビューキャッシュをすべて削除" : "Clear All Preview Caches", role: .destructive) {
                            activeAlert = .clearAllPreviews
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(summary.previewBytes == 0 || isOperating)

                        Spacer()

                        Button {
                            exportSettingsBackup()
                        } label: {
                            Label(isJapanese ? "設定のみバックアップ..." : "Backup Settings...", systemImage: "archivebox")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(summary.totalItems == 0 || isOperating)

                        Button {
                            restoreSettingsBackup()
                        } label: {
                            Label(isJapanese ? "バックアップから復元..." : "Restore Backup...", systemImage: "arrow.down.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isOperating)
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.06)))

                // MARK: - 3. 登録フォルダ一覧 & クリーンアップ
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "folder.badge.gearshape")
                            .font(.title3)
                            .foregroundColor(.brightAmber)
                        Text(isJapanese ? "登録フォルダ一覧" : "Registered Folders")
                            .font(.headline)
                        Spacer()

                        if summary.missingFolders > 0 {
                            Button(isJapanese
                                   ? "リンク切れを削除 (\(summary.missingFolders))"
                                   : "Remove Missing (\(summary.missingFolders))",
                                   role: .destructive) {
                                activeAlert = .cleanupMissing
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isOperating)
                        }

                        if summary.orphanFolders > 0 {
                            Button(isJapanese
                                   ? "孤立データを削除 (\(summary.orphanFolders))"
                                   : "Remove Orphans (\(summary.orphanFolders))",
                                   role: .destructive) {
                                activeAlert = .cleanupOrphans
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isOperating)
                        }
                    }

                    if entries.isEmpty && !isLoading {
                        Text(isJapanese
                             ? "ライブラリに登録されたフォルダはまだありません。"
                             : "No folders are currently registered in this library.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 24)
                    } else {
                        ScrollView(.vertical, showsIndicators: true) {
                            LazyVStack(spacing: 6) {
                                ForEach(entries) { entry in
                                    folderEntryRow(entry)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .frame(minHeight: 180, maxHeight: 240)
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.06)))
            }
            .padding(18)
        }
        .onAppear {
            useCentralLibrary = ViewStereoLibraryManager.shared.useCentralLibrary
            libraryPath = ViewStereoLibraryManager.shared.libraryRootURL.path
            refreshLibraryState()
        }
        .alert(item: $activeAlert) { action in
            switch action {
            case .deleteFolder(let entry):
                return Alert(
                    title: Text(isJapanese ? "ライブラリからフォルダデータを削除" : "Remove Folder Data from Library"),
                    message: Text(isJapanese
                                  ? "「\(entry.displayName)」の調整設定とプレビューキャッシュをライブラリから削除します。\n（※ 元の画像フォルダや画像ファイル自体は削除されません）"
                                  : "Removes saved adjustments and preview caches for \"\(entry.displayName)\" from the library.\n(Original image files will NOT be deleted.)"),
                    primaryButton: .destructive(Text(isJapanese ? "削除" : "Remove")) {
                        ViewStereoLibraryManager.shared.removeFolderData(hash: entry.hash)
                        statusBanner = isJapanese
                            ? "「\(entry.displayName)」のライブラリデータを削除しました"
                            : "Removed library data for \"\(entry.displayName)\""
                        refreshLibraryState()
                    },
                    secondaryButton: .cancel()
                )
            case .clearAllPreviews:
                return Alert(
                    title: Text(isJapanese ? "プレビューキャッシュをすべて削除" : "Clear All Preview Caches"),
                    message: Text(isJapanese
                                  ? "すべての高速プレビューキャッシュを削除します。調整済みの設定データは保持されます。"
                                  : "Deletes all low-resolution preview caches. Your saved adjustments remain intact."),
                    primaryButton: .destructive(Text(isJapanese ? "すべて削除" : "Clear All")) {
                        StereoPreviewCache.clearAll()
                        statusBanner = isJapanese ? "プレビューキャッシュを削除しました" : "All preview caches cleared"
                        refreshLibraryState()
                    },
                    secondaryButton: .cancel()
                )
            case .cleanupMissing:
                return Alert(
                    title: Text(isJapanese ? "リンク切れフォルダを一括削除" : "Remove Missing Folders"),
                    message: Text(isJapanese
                                  ? "元のフォルダが見つからない \(summary.missingFolders) 件の設定とキャッシュをライブラリから削除します。移動・リネームしたフォルダを残したい場合は先に「再接続...」を行ってください。"
                                  : "Removes \(summary.missingFolders) missing folder entries from the library. If you moved or renamed a folder, use \"Reconnect...\" first."),
                    primaryButton: .destructive(Text(isJapanese ? "一括削除" : "Remove All")) {
                        let count = ViewStereoLibraryManager.shared.cleanupMissingFolders()
                        statusBanner = isJapanese
                            ? "リンク切れフォルダ \(count) 件を削除しました"
                            : "Removed \(count) missing folder(s)"
                        refreshLibraryState()
                    },
                    secondaryButton: .cancel()
                )
            case .cleanupOrphans:
                return Alert(
                    title: Text(isJapanese ? "孤立データを一括削除" : "Remove Orphan Data"),
                    message: Text(isJapanese
                                  ? "マニフェストに未登録の孤立ディレクトリ \(summary.orphanFolders) 件を削除します。"
                                  : "Removes \(summary.orphanFolders) unreferenced orphan directories."),
                    primaryButton: .destructive(Text(isJapanese ? "一括削除" : "Remove All")) {
                        let count = ViewStereoLibraryManager.shared.cleanupOrphanFolders()
                        statusBanner = isJapanese
                            ? "孤立データ \(count) 件を削除しました"
                            : "Removed \(count) orphan directory(ies)"
                        refreshLibraryState()
                    },
                    secondaryButton: .cancel()
                )
            }
        }
    }

    @ViewBuilder
    private func storageMetricBox(title: String, value: String, sub: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2.bold())
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(.headline, design: .rounded).bold())
                .foregroundColor(accent)
            Text(sub)
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.22)))
    }

    @ViewBuilder
    private func folderEntryRow(_ entry: LibraryFolderEntry) -> some View {
        HStack(spacing: 10) {
            Image(systemName: entry.isOrphan
                  ? "questionmark.folder"
                  : (entry.exists ? "folder.fill" : "folder.badge.questionmark"))
                .font(.system(size: 16))
                .foregroundColor(entry.isOrphan ? .secondary : (entry.exists ? .brightAmber : .orange))
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.displayName)
                        .font(.system(.subheadline, design: .rounded).bold())
                        .lineLimit(1)

                    if entry.isOrphan {
                        Text(isJapanese ? "孤立データ" : "Orphan")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.18)))
                    } else if !entry.exists {
                        Text(isJapanese ? "リンク切れ" : "Missing")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.18)))
                    }
                }

                Text(entry.path ?? (isJapanese ? "ハッシュ: \(entry.hash)" : "Hash: \(entry.hash)"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(entry.path ?? entry.hash)

                HStack(spacing: 10) {
                    Text(isJapanese ? "\(entry.itemCount) 項目" : "\(entry.itemCount) items")
                    Text(isJapanese
                         ? "設定: \(ByteCountFormatter.string(fromByteCount: entry.settingsBytes, countStyle: .file))"
                         : "Settings: \(ByteCountFormatter.string(fromByteCount: entry.settingsBytes, countStyle: .file))")
                    if entry.previewBytes > 0 {
                        Text(isJapanese
                             ? "キャッシュ: \(ByteCountFormatter.string(fromByteCount: entry.previewBytes, countStyle: .file))"
                             : "Cache: \(ByteCountFormatter.string(fromByteCount: entry.previewBytes, countStyle: .file))")
                    }
                }
                .font(.caption2)
                .foregroundColor(.secondary)
            }

            Spacer()

            HStack(spacing: 6) {
                if !entry.isOrphan && !entry.exists {
                    Button(isJapanese ? "再接続..." : "Reconnect...") {
                        reconnectMissingFolder(entry)
                    }
                    .buttonStyle(StereoTintedButtonStyle(accent: .orange, compact: true))
                    .disabled(isOperating)
                } else if entry.exists, let path = entry.path {
                    if entry.itemCount > 0 {
                        Button {
                            exportPortableSettings(for: entry, path: path)
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isOperating)
                        .help(isJapanese
                              ? "元フォルダ直下へ ViewStereo_Settings.json を逆書き出し"
                              : "Export ViewStereo_Settings.json into source folder")
                    }

                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path, isDirectory: true)])
                    } label: {
                        Image(systemName: "arrow.up.forward.square")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(isJapanese ? "Finder で表示" : "Show in Finder")
                }

                Button(role: .destructive) {
                    activeAlert = .deleteFolder(entry)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isOperating)
                .help(isJapanese ? "ライブラリから削除" : "Remove from Library")
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.black.opacity(entry.exists || entry.isOrphan ? 0.18 : 0.28))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke((!entry.exists && !entry.isOrphan) ? Color.orange.opacity(0.35) : Color.clear, lineWidth: 1)
                )
        )
    }

    private func refreshLibraryState() {
        isLoading = true
        Task.detached(priority: .utility) {
            let list = ViewStereoLibraryManager.shared.listRegisteredFolders()
            let sum = ViewStereoLibraryManager.shared.computeStorageSummary(from: list)
            await MainActor.run {
                self.entries = list
                self.summary = sum
                self.isLoading = false
            }
        }
    }

    private func reconnectMissingFolder(_ entry: LibraryFolderEntry) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = isJapanese ? "このフォルダへ再接続" : "Reconnect to Folder"
        panel.message = isJapanese
            ? "移動または名称変更された「\(entry.displayName)」の新しい場所を選択してください。"
            : "Select the new location for \"\(entry.displayName)\"."

        if panel.runModal() == .OK, let newURL = panel.url {
            isOperating = true
            errorBanner = nil
            do {
                let res = try ViewStereoLibraryManager.shared.reconnectFolder(oldHash: entry.hash, to: newURL)
                if let oldPath = res.oldPath {
                    settings.migrateWorkspaceFolderPath(from: oldPath, to: res.newPath)
                }
                statusBanner = isJapanese
                    ? "「\(newURL.lastPathComponent)」へ再接続し、設定とキャッシュを引き継ぎました"
                    : "Reconnected to \"\(newURL.lastPathComponent)\" and migrated settings"
                refreshLibraryState()
            } catch {
                errorBanner = error.localizedDescription
            }
            isOperating = false
        }
    }

    private func chooseMoveLibraryDestination() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = isJapanese ? "ここへ移動" : "Move Here"
        panel.message = isJapanese
            ? "ViewStereo Library.vslib の新しい保存先フォルダを選択してください。"
            : "Select a destination folder for ViewStereo Library.vslib."

        if panel.runModal() == .OK, let destURL = panel.url {
            isOperating = true
            errorBanner = nil
            Task.detached(priority: .userInitiated) {
                do {
                    let movedURL = try ViewStereoLibraryManager.shared.moveLibrary(to: destURL)
                    await MainActor.run {
                        self.libraryPath = movedURL.path
                        self.isOperating = false
                        self.statusBanner = isJapanese
                            ? "ライブラリを移動しました: \(movedURL.path)"
                            : "Library moved to: \(movedURL.path)"
                        self.refreshLibraryState()
                    }
                } catch {
                    await MainActor.run {
                        self.isOperating = false
                        self.errorBanner = error.localizedDescription
                    }
                }
            }
        }
    }

    private func chooseSwitchLibraryTarget() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        let vslibType = UTType(filenameExtension: "vslib") ?? UTType.package
        panel.allowedContentTypes = [vslibType, .folder]
        panel.prompt = isJapanese ? "ライブラリを選択" : "Select Library"
        panel.message = isJapanese
            ? "既存の .vslib ライブラリ、または新しいライブラリを作成する親フォルダを選択してください。"
            : "Select an existing .vslib library package or a parent folder to create a new library."

        if panel.runModal() == .OK, let targetURL = panel.url {
            let switched = ViewStereoLibraryManager.shared.switchLibrary(to: targetURL)
            libraryPath = switched.path
            statusBanner = isJapanese
                ? "ライブラリを切り替えました: \(switched.lastPathComponent)"
                : "Switched library to: \(switched.lastPathComponent)"
            refreshLibraryState()
        }
    }

    private func exportSettingsBackup() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmm"
        panel.nameFieldStringValue = "ViewStereo_Settings_Backup_\(formatter.string(from: Date())).zip"
        panel.prompt = isJapanese ? "バックアップを保存" : "Save Backup"
        panel.message = isJapanese
            ? "プレビューキャッシュを除いた設定データのみの軽量バックアップ (.zip) を保存します。"
            : "Save a lightweight ZIP backup of settings only (excluding preview caches)."

        if panel.runModal() == .OK, let destURL = panel.url {
            isOperating = true
            errorBanner = nil
            Task.detached(priority: .userInitiated) {
                do {
                    let res = try ViewStereoLibraryManager.shared.exportSettingsBackupZip(to: destURL)
                    await MainActor.run {
                        self.isOperating = false
                        self.statusBanner = self.isJapanese
                            ? "設定バックアップを保存しました（\(res.folderCount) フォルダ / \(res.itemCount) 項目）"
                            : "Saved settings backup (\(res.folderCount) folders / \(res.itemCount) items)"
                    }
                } catch {
                    await MainActor.run {
                        self.isOperating = false
                        self.errorBanner = error.localizedDescription
                    }
                }
            }
        }
    }

    private func restoreSettingsBackup() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.zip]
        panel.prompt = isJapanese ? "バックアップから復元" : "Restore Backup"
        panel.message = isJapanese
            ? "復元する設定バックアップ (.zip) を選択してください。現在のライブラリ設定とマージされます。"
            : "Select a settings backup (.zip) to merge into the current library."

        if panel.runModal() == .OK, let zipURL = panel.url {
            isOperating = true
            errorBanner = nil
            Task.detached(priority: .userInitiated) {
                do {
                    let res = try ViewStereoLibraryManager.shared.restoreSettingsBackupZip(from: zipURL)
                    await MainActor.run {
                        self.isOperating = false
                        self.statusBanner = self.isJapanese
                            ? "バックアップから復元しました（\(res.restoredFolders) フォルダ / \(res.restoredItems) 項目を更新）"
                            : "Restored from backup (\(res.restoredFolders) folders / \(res.restoredItems) items)"
                        self.refreshLibraryState()
                    }
                } catch {
                    await MainActor.run {
                        self.isOperating = false
                        self.errorBanner = error.localizedDescription
                    }
                }
            }
        }
    }

    private func exportPortableSettings(for entry: LibraryFolderEntry, path: String) {
        isOperating = true
        errorBanner = nil
        do {
            let folderURL = URL(fileURLWithPath: path, isDirectory: true)
            let res = try WorkspaceFolderSettingsStore.exportPortableSettings(for: folderURL)
            statusBanner = isJapanese
                ? "「\(entry.displayName)」直下に ViewStereo_Settings.json を書き出しました（\(res.itemCount) 項目）"
                : "Exported ViewStereo_Settings.json to \"\(entry.displayName)\" (\(res.itemCount) items)"
        } catch {
            errorBanner = error.localizedDescription
        }
        isOperating = false
    }
}

extension Bundle {
    /// SwiftPM の自動生成 `Bundle.module` はリソースバンドルが見つからない場合に fatalError で即死するため、
    /// `.app` バンドル実行時（`Bundle.main` で完結する構成）でも安全に nil を返す代替アクセサ。
    static let safeViewStereoModule: Bundle? = {
        let bundleName = "ViewStereo_ViewStereo"
        var candidates: [URL] = [
            Bundle.main.resourceURL,
            Bundle.main.bundleURL,
            Bundle.main.executableURL?.deletingLastPathComponent(),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        ].compactMap { $0 }
        for b in Bundle.allBundles {
            if let r = b.resourceURL { candidates.append(r) }
            candidates.append(b.bundleURL.deletingLastPathComponent())
        }
        for base in candidates {
            let candidate = base.appendingPathComponent("\(bundleName).bundle")
            if let b = Bundle(url: candidate) {
                return b
            }
        }
        return nil
    }()
}
