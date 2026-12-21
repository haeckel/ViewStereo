import AppKit
import Combine
import StereoStudioCore
import SwiftUI

@MainActor
private final class BrowserRootFlagObserver: ObservableObject {
    @Published private(set) var hasRootFolder: Bool
    private var cancellable: AnyCancellable?

    init(store: WorkspaceBrowserStore) {
        self.hasRootFolder = store.rootFolder != nil
        self.cancellable = store.$rootFolder
            .map { $0 != nil }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] next in
                guard let self, self.hasRootFolder != next else { return }
                self.hasRootFolder = next
            }
    }
}

struct WorkspaceFileBrowserView: View {
    let vm: ViewStereoViewModel
    let store: WorkspaceBrowserStore
    let width: CGFloat
    @StateObject private var rootObserver: BrowserRootFlagObserver

    @MainActor
    init(vm: ViewStereoViewModel, store: WorkspaceBrowserStore, width: CGFloat) {
        self.vm = vm
        self.store = store
        self.width = width
        _rootObserver = StateObject(wrappedValue: BrowserRootFlagObserver(store: store))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            BrowserHeaderView(vm: vm, store: store)
                .frame(width: width, alignment: .leading)
                .background(Color.black.opacity(0.24))

            Divider().opacity(0.35)

            if !rootObserver.hasRootFolder {
                EmptyWorkspaceView(vm: vm)
                    .frame(width: width)
                    .frame(maxHeight: .infinity)
            } else {
                BrowserTreeContainerView(vm: vm, store: store)
                    .frame(width: width)
                    .frame(maxHeight: .infinity)

                Divider().opacity(0.35)

                BrowserBottomActionBar(vm: vm, store: store)
                    .frame(width: width, alignment: .leading)
                    .background(Color.black.opacity(0.28))
            }
        }
        .frame(width: width, alignment: .topLeading)
        .clipped()
    }
}

// MARK: - Header

private struct BrowserHeaderView: View {
    @ObservedObject var vm: ViewStereoViewModel
    @ObservedObject var store: WorkspaceBrowserStore
    @ObservedObject private var settings = ViewStereoSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(vm.workspaceMode == .stereoRestore ? .brightAmber : .brightBlue)

                if store.rootFolder != nil && !settings.recentWorkspaceFolderPaths.isEmpty {
                    Menu {
                        Section(String(localized: "RECENT FOLDERS")) {
                            ForEach(settings.recentWorkspaceFolderPaths.prefix(ViewStereoSettings.maxRecentWorkspaceFolderCount), id: \.self) { path in
                                let url = URL(fileURLWithPath: path, isDirectory: true)
                                let savedMode = settings.savedWorkspaceMode(forPath: path)
                                let isCurrent = store.rootFolder.map {
                                    ViewStereoSettings.normalizedFolderKey(for: $0) == ViewStereoSettings.normalizedFolderKey(forPath: path)
                                } ?? false
                                Button {
                                    if FileManager.default.fileExists(atPath: path) {
                                        vm.setWorkspaceRootFolder(url)
                                    }
                                } label: {
                                    let suffix = savedMode.map { " · " + String(localized: String.LocalizationValue($0.rawValue)) } ?? ""
                                    let icon = savedMode == .convert2DTo3D ? "cube.transparent" : (savedMode == .stereoRestore ? "rectangle.split.2x1" : "folder")
                                    Label(url.lastPathComponent + suffix, systemImage: isCurrent ? "checkmark" : icon)
                                }
                                .disabled(vm.isBatchRunning || vm.isProcessing || isCurrent)
                            }
                        }
                        Divider()
                        Button {
                            vm.openWorkspaceFolderPanel()
                        } label: {
                            Label(String(localized: "Open Workspace Folder..."), systemImage: "folder.badge.plus")
                        }
                        .disabled(vm.isBatchRunning)
                    } label: {
                        HStack(spacing: 3) {
                            Text(store.displayTitle ?? String(localized: "No Folder Open"))
                                .appSystemFont(size: 12.5, weight: .bold)
                                .foregroundColor(.white)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundColor(.secondary)
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .disabled(vm.isBatchRunning)
                    .customTooltip(String(localized: "Open Recent Folder"))
                } else {
                    Text(store.displayTitle ?? String(localized: "No Folder Open"))
                        .appSystemFont(size: 12.5, weight: .bold)
                        .foregroundColor(store.rootFolder == nil ? .secondary : .white)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if store.rootFolder != nil {
                    Menu {
                        ForEach(ViewStereoWorkspaceMode.allCases) { mode in
                            Button {
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    vm.switchPipelineMode(
                                        to: StudioPipelineMode.from(workspaceMode: mode, restoreTaskType: vm.restoreTaskType)
                                    )
                                }
                            } label: {
                                if vm.workspaceMode == mode {
                                    Label(LocalizedStringKey(mode.rawValue), systemImage: "checkmark")
                                } else {
                                    Text(LocalizedStringKey(mode.rawValue))
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: vm.workspaceMode == .stereoRestore ? "rectangle.split.2x1.fill" : "cube.transparent.fill")
                                .font(.system(size: 9.5, weight: .bold))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 7.5, weight: .bold))
                        }
                        .foregroundColor(vm.workspaceMode == .stereoRestore ? .brightAmber : .brightBlue)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2.5)
                        .background(
                            Capsule()
                                .fill((vm.workspaceMode == .stereoRestore ? Color.brightAmber : Color.brightBlue).opacity(0.16))
                        )
                        .overlay(
                            Capsule()
                                .stroke((vm.workspaceMode == .stereoRestore ? Color.brightAmber : Color.brightBlue).opacity(0.45), lineWidth: 0.8)
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(vm.isBatchRunning || vm.isProcessing)
                    .overlay(
                        FloatingButtonTooltipOverlay(text: String(localized: "Switch Processing Mode"))
                    )
                }

                if store.isScanning {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                }

                Spacer(minLength: 4)

                Button {
                    vm.openWorkspaceFolderPanel()
                } label: {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .foregroundColor(.brightAmber)
                .disabled(vm.isBatchRunning)
                .customTooltip(String(localized: "Open Workspace Folder...") + " (⇧⌘O)")

                Menu {
                    Button {
                        vm.buildPreviewCacheForWorkspace(forceRebuild: false)
                    } label: {
                        Label(String(localized: "Build Missing Preview Cache"), systemImage: "photo.stack")
                    }
                    Button {
                        vm.buildPreviewCacheForWorkspace(forceRebuild: true)
                    } label: {
                        Label(String(localized: "Rebuild All Preview Cache"), systemImage: "arrow.triangle.2.circlepath")
                    }
                } label: {
                    if vm.isRunningInitialVerification && !vm.isBlockingInitialVerification {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.75)
                    } else {
                        Image(systemName: "photo.stack")
                            .font(.system(size: 12))
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundColor(.brightTeal)
                .disabled(store.rootFolder == nil || vm.isBatchRunning || vm.isProcessing || vm.isRunningInitialVerification)
                .customTooltip(String(localized: "Build Preview Cache"))

                Button {
                    vm.saveWorkspaceFolderSettings()
                } label: {
                    Image(systemName: vm.hasUnsavedFolderSettings ? "square.and.arrow.down.fill" : "square.and.arrow.down")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .foregroundColor(vm.hasUnsavedFolderSettings ? .brightAmber : .secondary)
                .disabled(store.rootFolder == nil || store.isVirtualSelection || vm.isBatchRunning)
                .customTooltip(String(localized: "Save Adjustments") + " (⌘S) · \(vm.folderSettingsMap.count)")

                Button {
                    vm.openImportSidecarPanel()
                } label: {
                    Image(systemName: "square.and.arrow.down.on.square")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.borderless)
                .foregroundColor(.secondary)
                .disabled(store.rootFolder == nil || vm.isBatchRunning)
                .customTooltip(String(localized: "Import and Merge .vstereo...") + " (⇧⌘I)")

                Button {
                    WorkspaceThumbnailCache.shared.invalidateAll()
                    vm.refreshWorkspaceBrowser()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.borderless)
                .foregroundColor(.secondary)
                .disabled(store.rootFolder == nil || vm.isBatchRunning)
                .customTooltip(String(localized: "Refresh Folder"))
            }

            if store.rootFolder != nil {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                        TextField(LocalizedStringKey("Filter files..."), text: $store.searchText)
                            .textFieldStyle(.plain)
                            .appSystemFont(size: 11)
                        if !store.searchText.isEmpty {
                            Button {
                                store.searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))

                    Button {
                        store.showWarningsOnly.toggle()
                    } label: {
                        Image(systemName: store.showWarningsOnly ? "exclamationmark.triangle.fill" : "exclamationmark.triangle")
                            .font(.system(size: 11))
                            .foregroundColor(store.showWarningsOnly ? .brightAmber : .secondary)
                            .padding(5)
                            .background(
                                store.showWarningsOnly ? Color.brightAmber.opacity(0.18) : Color.white.opacity(0.05),
                                in: RoundedRectangle(cornerRadius: 5)
                            )
                    }
                    .buttonStyle(.plain)
                    .customTooltip(String(localized: "Show Warnings & Errors Only"))

                    Button {
                        store.viewMode = (store.viewMode == .compactList) ? .largeThumbnail : .compactList
                    } label: {
                        Image(systemName: store.viewMode == .compactList ? "square.grid.2x2" : "list.bullet")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .padding(5)
                            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .customTooltip(store.viewMode == .compactList ? String(localized: "Switch to Large Thumbnails") : String(localized: "Switch to Compact List"))
                }

                HStack(spacing: 6) {
                    Button {
                        vm.selectAllBrowserFiles()
                    } label: {
                        Label("Select All", systemImage: "checkmark.square")
                            .appSystemFont(size: 10.5, weight: .medium)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .customTooltip(String(localized: "Select All Files in Browser") + " (⌘A)")

                    Button {
                        vm.deselectAllBrowserNodes()
                    } label: {
                        Label("Deselect", systemImage: "square")
                            .appSystemFont(size: 10.5, weight: .medium)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(store.selectedNodeIDs.isEmpty)
                    .customTooltip(String(localized: "Deselect All") + " (⌥⌘A)")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

// MARK: - Empty State

private struct EmptyWorkspaceView: View {
    let vm: ViewStereoViewModel
    @ObservedObject private var settings = ViewStereoSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if settings.recentWorkspaceFolderPaths.isEmpty {
                Spacer()
            } else {
                Spacer(minLength: 16)
                    .frame(maxHeight: 40)
            }

            VStack(spacing: 10) {
                Image(systemName: "folder.badge.questionmark")
                    .font(.system(size: 30))
                    .foregroundColor(.brightAmber.opacity(0.85))
                Text(LocalizedStringKey("Select or drop a working folder to browse stereoviews and batch process."))
                    .appSystemFont(size: 11.5)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    vm.openWorkspaceFolderPanel(initialMode: .stereoRestore)
                } label: {
                    Label("Open Stereo Folder...", systemImage: "rectangle.split.2x1")
                        .appSystemFont(size: 11.5, weight: .semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(StereoTintedButtonStyle(accent: .brightAmber, compact: true, fullWidth: true))

                Button {
                    vm.openWorkspaceFolderPanel(initialMode: .convert2DTo3D)
                } label: {
                    Label("Open 2D → 3D Folder...", systemImage: "cube.transparent")
                        .appSystemFont(size: 11.5, weight: .semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(StereoTintedButtonStyle(accent: .brightPurple, compact: true, fullWidth: true))
            }
            .padding(.horizontal, 16)

            if !settings.recentWorkspaceFolderPaths.isEmpty {
                Divider().opacity(0.25).padding(.horizontal, 12)
                VStack(alignment: .leading, spacing: 4) {
                    Text(LocalizedStringKey("RECENT FOLDERS"))
                        .appSystemFont(size: 10, weight: .bold)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 14)

                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(settings.recentWorkspaceFolderPaths.prefix(ViewStereoSettings.maxRecentWorkspaceFolderCount), id: \.self) { path in
                                let url = URL(fileURLWithPath: path, isDirectory: true)
                                let savedMode = settings.savedWorkspaceMode(forPath: path)
                                let accent: Color = (savedMode == .convert2DTo3D) ? .brightBlue : .brightAmber
                                let iconName: String = (savedMode == .convert2DTo3D)
                                    ? "cube.transparent.fill"
                                    : (savedMode == .stereoRestore ? "rectangle.split.2x1.fill" : "clock.arrow.circlepath")
                                Button {
                                    if FileManager.default.fileExists(atPath: path) {
                                        vm.setWorkspaceRootFolder(url)
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: iconName)
                                            .font(.system(size: 10))
                                            .foregroundColor(accent.opacity(0.9))
                                        Text(url.lastPathComponent)
                                            .appSystemFont(size: 11.5, weight: .medium)
                                            .foregroundColor(.white)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 4)
                                        if let savedMode {
                                            Text(LocalizedStringKey(savedMode.rawValue))
                                                .appSystemFont(size: 9, weight: .semibold)
                                                .foregroundColor(accent)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(
                                                    Capsule()
                                                        .fill(accent.opacity(0.16))
                                                )
                                                .overlay(
                                                    Capsule()
                                                        .stroke(accent.opacity(0.4), lineWidth: 0.7)
                                                )
                                                .fixedSize()
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 3.5)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .customTooltip(
                                    savedMode.map { "\(path) (\(String(localized: String.LocalizationValue($0.rawValue))))" } ?? path
                                )
                            }
                        }
                        .padding(.bottom, 10)
                    }
                    .frame(maxHeight: 290)
                }
            }
            Spacer(minLength: 8)
        }
    }
}

// MARK: - Tree List (Native NSOutlineView isolated from SwiftUI selection re-evaluation)

private struct BrowserTreeContainerView: View {
    let vm: ViewStereoViewModel
    let store: WorkspaceBrowserStore
    @ObservedObject private var settings = ViewStereoSettings.shared

    var body: some View {
        ZStack {
            WorkspaceOutlineView(
                store: store,
                isLargeText: settings.useLargeTextMode,
                currentWorkspaceMode: { vm.workspaceMode },
                isBatchRunning: { vm.isBatchRunning },
                onOpenItem: { item in
                    if vm.interactionMode == .library {
                        vm.openBrowserItem(item)
                        withAnimation(.easeInOut(duration: 0.2)) {
                            vm.enterEditMode()
                        }
                        return
                    }
                    let alreadyLoaded = (vm.leftURL == item.leftURL && vm.rightURL == item.rightURL && (vm.hasLoadedImages || vm.isVideoLoaded))
                    if !alreadyLoaded {
                        vm.openBrowserItem(item)
                    }
                    if !item.isVideo && vm.canEnterWorkbench {
                        vm.onOpenWorkbenchRequested?()
                    }
                },
                onOpenForce2D: { url in
                    if vm.interactionMode == .library {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            vm.enterEditMode()
                        }
                    }
                    vm.loadSingleSBSImage(url: url, interpretationOverride: .force2D)
                },
                onOpenForceStereo: { url in
                    if vm.interactionMode == .library {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            vm.enterEditMode()
                        }
                    }
                    vm.loadSingleSBSImage(url: url, interpretationOverride: .forceStereo)
                },
                onOpenLRPair: { left, right in
                    if vm.interactionMode == .library {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            vm.enterEditMode()
                        }
                    }
                    vm.loadSeparateImages(left: left, right: right)
                },
                onRequestRenameLRPair: { left, right in
                    vm.pendingPairRenameFiles = (left, right)
                },
                onBatchSelection: {
                    vm.startBatchProcessingFromBrowser()
                },
                onVerifySelection: {
                    vm.startStereoVerificationFromBrowser()
                },
                onSetRootFolder: { folder in
                    vm.setWorkspaceRootFolder(folder)
                },
                onPlayReelSlideshow: { reelNode in
                    vm.playViewMasterReelSlideshow(for: reelNode)
                },
                onToggleReelBackScanned: { reelURL in
                    vm.toggleViewMasterBackScanned(for: reelURL)
                },
                onShiftReelStartScene: { reelURL, delta in
                    vm.shiftViewMasterStartScene(for: reelURL, delta: delta)
                },
                onDisableReelDetection: { reelURL in
                    vm.disableViewMasterReelDetection(for: reelURL)
                },
                onReenableReelDetection: { reelURL in
                    vm.reenableViewMasterReelDetection(for: reelURL)
                },
                onExportReelPairs: { reelURL in
                    vm.exportViewMasterReelPairs(for: reelURL)
                }
            )

            BrowserEmptyOverlayView(store: store)
                .allowsHitTesting(false)
        }
    }
}

private struct BrowserEmptyOverlayView: View {
    @ObservedObject var store: WorkspaceBrowserStore

    var body: some View {
        if store.rootNodes().isEmpty && !store.isScanning {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 28))
                    .foregroundColor(.secondary.opacity(0.6))
                Text(LocalizedStringKey(store.showWarningsOnly ? "No warnings or errors recorded." : "No stereo images found in this folder."))
                    .appSystemFont(size: 11.5)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                Spacer()
            }
        }
    }
}

// MARK: - Bottom Action Bar

private struct BrowserBottomActionBar: View {
    @ObservedObject var vm: ViewStereoViewModel
    @ObservedObject var store: WorkspaceBrowserStore
    @State private var pairBaseName: String = ""
    @State private var pairSwapOrder: Bool = false
    @State private var pairRenameError: String? = nil

    private var isJapanese: Bool {
        Locale.preferredLanguages.first?.hasPrefix("ja") ?? true
    }

    var body: some View {
        let batchCount = store.selectedBatchCount
        let selectedCount = store.selectedNodeIDs.count

        VStack(alignment: .leading, spacing: 8) {
            if vm.isRunningInitialVerification && !vm.isBlockingInitialVerification {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(vm.initialVerificationProgressText.isEmpty
                             ? String(localized: "Generating preview cache...")
                             : vm.initialVerificationProgressText)
                            .appSystemFont(size: 10.5, weight: .semibold, design: .monospaced)
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Button {
                            vm.cancelPreviewCacheBuild()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundColor(.palestineRed)
                        }
                        .buttonStyle(.borderless)
                        .customTooltip(String(localized: "Cancel"))
                    }
                    if vm.initialVerificationTotalCount > 0 {
                        ProgressView(
                            value: Double(vm.initialVerificationCompletedCount),
                            total: Double(vm.initialVerificationTotalCount)
                        )
                        .progressViewStyle(.linear)
                        .tint(.brightTeal)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.brightTeal.opacity(0.14))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(Color.brightTeal.opacity(0.65), lineWidth: 1)
                )
            }

            if selectedCount == 2, let (l, r) = store.twoSelectedUnpairedFiles() {
                VStack(spacing: 5) {
                    Button {
                        pairSwapOrder = false
                        pairRenameError = nil
                        pairBaseName = Self.suggestedBaseName(from: l)
                        vm.pendingPairRenameFiles = (l, r)
                    } label: {
                        Label(
                            isJapanese ? "_L / _R にリネームしてペア化..." : "Rename as _L / _R Pair...",
                            systemImage: "link.badge.plus"
                        )
                        .appSystemFont(size: 11, weight: .bold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(StereoTintedButtonStyle(accent: .brightTeal, compact: true, fullWidth: true))
                    .disabled(vm.isBatchRunning)
                    .popover(
                        isPresented: Binding(
                            get: { vm.pendingPairRenameFiles != nil },
                            set: { if !$0 { vm.pendingPairRenameFiles = nil } }
                        ),
                        arrowEdge: .trailing
                    ) {
                        pairRenamePopoverContent
                    }

                    Button {
                        vm.openTwoSelectedAsLRPair()
                    } label: {
                        Label("Open 2 Selected as L/R Pair", systemImage: "square.split.2x1")
                            .appSystemFont(size: 10.5, weight: .medium)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 2)
                    }
                    .buttonStyle(.bordered)
                    .tint(.brightBlue)
                    .disabled(vm.isBatchRunning)
                }
            }

            if vm.workspaceMode == .stereoRestore && vm.workspaceRootFolder != nil && !vm.isBatchRunning {
                Button {
                    vm.startManualAutoRestore(selectedOnly: batchCount > 0)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "wand.and.stars")
                        Text(batchCount > 0
                             ? String(format: String(localized: "Auto-Restore Selected (%lld)"), Int64(batchCount))
                             : String(localized: "Auto-Restore All in Folder"))
                            .appSystemFont(size: 11.5, weight: .bold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                }
                .buttonStyle(StereoTintedButtonStyle(accent: .brightAmber, compact: true, fullWidth: true))
                .disabled(vm.isRunningInitialVerification || vm.isProcessing)
                .overlay(
                    FloatingButtonTooltipOverlay(text: String(localized: "Auto-Restore Tooltip"))
                )
            }

            if vm.isBatchRunning {
                Button {
                    vm.cancelBatchProcessing()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "xmark.circle.fill")
                        Text("\(vm.isBatchVerifyOnly ? String(localized: "Cancel Verify") : String(localized: "Cancel Batch")) (\(vm.batchCompletedCount)/\(vm.batchTotalCount))")
                            .appSystemFont(size: 11.5, weight: .bold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                }
                .buttonStyle(StereoTintedButtonStyle(accent: .palestineRed, compact: true, fullWidth: true))
            } else {
                VStack(spacing: 6) {
                    let is2D3D = vm.workspaceDefaultPipelineMode.isMonocular2DTo3D
                    let isBatchDisabled = batchCount == 0 || vm.isProcessing
                    let batchTooltipText: String = {
                        if batchCount == 0 {
                            return String(localized: "Batch Photos Only Disabled Tooltip")
                        }
                        return is2D3D
                            ? String(localized: "Batch 2D→3D Tooltip")
                            : String(localized: "Batch Export Tooltip")
                    }()

                    Button {
                        vm.startBatchProcessingFromBrowser()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: is2D3D ? "cube.transparent.fill" : "square.and.arrow.up.fill")
                            Text(batchButtonTitle(itemCount: batchCount, selectionCount: selectedCount))
                                .appSystemFont(size: 11.5, weight: .bold)
                                .lineLimit(1)
                        }
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(StereoTintedButtonStyle(accent: is2D3D ? .brightBlue : .brightTeal, compact: true, fullWidth: true))
                    .disabled(isBatchDisabled)
                    .overlay(
                        FloatingButtonTooltipOverlay(text: batchTooltipText)
                    )
                }
            }
            if vm.workspaceRootFolder != nil {
                HStack(spacing: 5) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary.opacity(0.8))
                    Text(vm.workspaceDefaultPipelineMode.isMonocular2DTo3D
                         ? String(localized: "Sidebar 2D3D Tip")
                         : (isJapanese
                             ? "ヒント: 同名ファイル末尾に _L / _R を付けると自動でペア認識されます"
                             : "Tip: Files ending with _L / _R are automatically paired"))
                        .appSystemFont(size: 10)
                        .foregroundColor(.secondary.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .onChange(of: vm.pendingPairRenameFiles?.left) { _, newLeft in
            if let l = newLeft {
                pairSwapOrder = false
                pairRenameError = nil
                pairBaseName = Self.suggestedBaseName(from: l)
            }
        }
    }

    private static func suggestedBaseName(from url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
        for suf in ["_L", "_l", "-L", "-l", "_R", "_r", "-R", "-r", "_left", "_right", "_LEFT", "_RIGHT", "_Left", "_Right"] {
            if stem.hasSuffix(suf), stem.count > suf.count {
                return String(stem.dropLast(suf.count))
            }
        }
        return stem
    }

    @ViewBuilder
    private var pairRenamePopoverContent: some View {
        if let pair = vm.pendingPairRenameFiles {
            let effL = pairSwapOrder ? pair.right : pair.left
            let effR = pairSwapOrder ? pair.left : pair.right
            let extL = effL.pathExtension
            let extR = effR.pathExtension
            let trimmed = pairBaseName.trimmingCharacters(in: .whitespacesAndNewlines)
            let previewL = extL.isEmpty ? "\(trimmed)_L" : "\(trimmed)_L.\(extL)"
            let previewR = extR.isEmpty ? "\(trimmed)_R" : "\(trimmed)_R.\(extR)"

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "link.badge.plus")
                        .foregroundColor(.brightTeal)
                    Text(isJapanese ? "_L / _R にリネームしてペア化" : "Rename as _L / _R Pair")
                        .appSystemFont(size: 13, weight: .bold)
                }

                Text(isJapanese
                     ? "ファイル名末尾に _L / _R を付与して自動ペア認識を確定します（推奨）。"
                     : "Adds _L / _R suffixes so the pair is automatically recognized (Recommended).")
                    .appSystemFont(size: 11)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(isJapanese ? "共通ベース名" : "Base Filename")
                        .appSystemFont(size: 11, weight: .semibold)
                    TextField(isJapanese ? "ベース名を入力" : "Enter base filename", text: $pairBaseName)
                        .textFieldStyle(.roundedBorder)
                        .appSystemFont(size: 12)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(isJapanese ? "変換プレビュー" : "Preview")
                            .appSystemFont(size: 11, weight: .semibold)
                        Spacer()
                        Button {
                            pairSwapOrder.toggle()
                        } label: {
                            Label(isJapanese ? "L ⇄ R 入替" : "Swap L ⇄ R", systemImage: "arrow.left.arrow.right")
                                .appSystemFont(size: 10.5, weight: .semibold)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text("L:")
                                .appSystemFont(size: 10.5, weight: .bold, design: .monospaced)
                                .foregroundColor(.brightTeal)
                            Text("\(effL.lastPathComponent) → \(previewL)")
                                .appSystemFont(size: 10.5, design: .monospaced)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        HStack(spacing: 6) {
                            Text("R:")
                                .appSystemFont(size: 10.5, weight: .bold, design: .monospaced)
                                .foregroundColor(.brightAmber)
                            Text("\(effR.lastPathComponent) → \(previewR)")
                                .appSystemFont(size: 10.5, design: .monospaced)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.25)))
                }

                if let err = pairRenameError {
                    Text(err)
                        .appSystemFont(size: 11)
                        .foregroundColor(.palestineRed)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Button(isJapanese ? "キャンセル" : "Cancel") {
                        vm.pendingPairRenameFiles = nil
                    }
                    .keyboardShortcut(.cancelAction)

                    Spacer()

                    Button(isJapanese ? "リネームしてペア化" : "Rename & Pair") {
                        if let err = vm.renameSelectedTwoFilesAsLRPair(leftURL: effL, rightURL: effR, baseName: pairBaseName) {
                            pairRenameError = err
                        } else {
                            vm.pendingPairRenameFiles = nil
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.brightTeal)
                    .disabled(trimmed.isEmpty)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
            .frame(width: 340)
        }
    }

    private func verifyButtonTitle(itemCount: Int, selectionCount: Int) -> String {
        if selectionCount == 0 {
            return String(format: String(localized: "Verify Folder (%lld)"), Int64(itemCount))
        }
        return String(format: String(localized: "Verify Selected (%lld)"), Int64(itemCount))
    }

    private func batchButtonTitle(itemCount: Int, selectionCount: Int) -> String {
        if vm.workspaceMode == .convert2DTo3D {
            if selectionCount == 0 {
                return String(format: String(localized: "Batch 2D→3D (%lld)"), Int64(itemCount))
            }
            return String(format: String(localized: "Convert Selected 2D→3D (%lld)"), Int64(itemCount))
        }
        if selectionCount == 0 {
            return String(format: String(localized: "Batch Folder (%lld)"), Int64(itemCount))
        }
        return String(format: String(localized: "Batch Selected (%lld)"), Int64(itemCount))
    }
}

/// カスタムボタンスタイルや `.clipped()` 配下でも確実にホバーツールチップを表示する AppKit オーバーレイ
/// （`hitTest` を透過しつつ `NSTrackingArea` でホバーを検知し、非アクティブなフローティング `NSPanel` を表示）
private struct FloatingButtonTooltipOverlay: NSViewRepresentable {
    let text: String
    var delay: TimeInterval = 0.5

    func makeNSView(context: Context) -> TooltipTrackingNSView {
        let view = TooltipTrackingNSView()
        view.tooltipText = text
        view.hoverDelay = delay
        return view
    }

    func updateNSView(_ nsView: TooltipTrackingNSView, context: Context) {
        nsView.tooltipText = text
        nsView.hoverDelay = delay
    }

    final class TooltipTrackingNSView: NSView {
        var tooltipText: String = ""
        var hoverDelay: TimeInterval = 0.5

        private var trackingArea: NSTrackingArea?
        private var hoverTimer: Timer?
        private var tooltipPanel: NSPanel?

        override func hitTest(_ point: NSPoint) -> NSView? {
            return nil
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingArea {
                removeTrackingArea(existing)
            }
            let options: NSTrackingArea.Options = [
                .mouseEnteredAndExited,
                .activeInActiveApp,
                .inVisibleRect
            ]
            let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            super.mouseEntered(with: event)
            scheduleShow()
        }

        override func mouseExited(with event: NSEvent) {
            super.mouseExited(with: event)
            hideTooltip()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                hideTooltip()
            }
            super.viewWillMove(toWindow: newWindow)
        }

        deinit {
            hoverTimer?.invalidate()
            tooltipPanel?.orderOut(nil)
        }

        private func scheduleShow() {
            hoverTimer?.invalidate()
            guard !tooltipText.isEmpty else { return }
            hoverTimer = Timer.scheduledTimer(withTimeInterval: hoverDelay, repeats: false) { [weak self] _ in
                DispatchQueue.main.async {
                    self?.showTooltip()
                }
            }
        }

        private func showTooltip() {
            guard let window = self.window, !tooltipText.isEmpty else { return }
            hideTooltip()

            let contentView = Text(tooltipText)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(.white)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 260, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color(nsColor: NSColor(calibratedWhite: 0.12, alpha: 0.96)))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(Color.white.opacity(0.18), lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.45), radius: 8, y: 3)

            let hosting = NSHostingView(rootView: contentView)
            let fitting = hosting.fittingSize
            hosting.frame = NSRect(origin: .zero, size: fitting)

            let rectInWindow = convert(bounds, to: nil)
            let rectInScreen = window.convertToScreen(rectInWindow)

            var originX = rectInScreen.minX
            var originY = rectInScreen.maxY + 6

            if let screenFrame = window.screen?.visibleFrame {
                if originX + fitting.width > screenFrame.maxX - 8 {
                    originX = max(screenFrame.minX + 8, screenFrame.maxX - fitting.width - 8)
                }
                if originY + fitting.height > screenFrame.maxY - 8 {
                    originY = rectInScreen.minY - fitting.height - 6
                }
            }

            let panel = NSPanel(
                contentRect: NSRect(x: originX, y: originY, width: fitting.width, height: fitting.height),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.level = .floating
            panel.collectionBehavior = [.transient, .ignoresCycle]
            panel.contentView = hosting
            panel.orderFront(nil)
            tooltipPanel = panel
        }

        private func hideTooltip() {
            hoverTimer?.invalidate()
            hoverTimer = nil
            tooltipPanel?.orderOut(nil)
            tooltipPanel = nil
        }
    }
}
