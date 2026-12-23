import AppKit
import AVFoundation
import Combine
import Foundation
import ImageIO
import SwiftUI

/// フォルダ選択パネル用：作業モード選択状態
final class WorkspacePanelModeSelection: ObservableObject {
    @Published var selectedMode: ViewStereoWorkspaceMode

    init(selectedMode: ViewStereoWorkspaceMode) {
        self.selectedMode = selectedMode
    }
}

/// NSOpenPanel の accessoryView として表示する作業モード選択ビュー
struct WorkspacePanelModeAccessoryView: View {
    @ObservedObject var selection: WorkspacePanelModeSelection

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(LocalizedStringKey("Processing Mode"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)

                Picker("", selection: $selection.selectedMode) {
                    ForEach(ViewStereoWorkspaceMode.allCases) { mode in
                        Text(LocalizedStringKey(mode.rawValue)).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 260)
            }

            Text(LocalizedStringKey(
                selection.selectedMode == .stereoRestore
                    ? "mode_desc_stereo_restore"
                    : "mode_desc_2d_to_3d"
            ))
            .font(.system(size: 11))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(width: 520, alignment: .leading)
        .preferredColorScheme(.dark)
    }
}

/// 起動時の作業フォルダ動作設定
enum StartupFolderAction: String, CaseIterable, Identifiable {
    case showSheet = "Ask for Workspace Folder"
    case reopenLastFolder = "Reopen Last Folder"
    case doNothing = "Show Welcome Screen"

    var id: String { rawValue }
}

/// ブラウザ表示モード
enum WorkspaceBrowserViewMode: String, CaseIterable, Identifiable {
    case compactList = "List"
    case largeThumbnail = "Thumbnails"

    var id: String { rawValue }
}

/// ファイルブラウザ上の各アイテム処理状態
enum WorkspaceItemStatus: Equatable {
    case idle
    case processing
    case completed
    case aiConverted(String)
    case warning(String)
    case failed(String)

    var isWarningOrError: Bool {
        switch self {
        case .warning, .failed: return true
        default: return false
        }
    }
}

/// 左ペイン・ツリー型ファイルブラウザのノード（NSOutlineView で安定参照できるよう参照型）
final class WorkspaceBrowserNode: NSObject, Identifiable {
    let id: String
    let url: URL
    let displayName: String
    let isDirectory: Bool
    let isOutputFolder: Bool
    /// 出力フォルダ自体、または出力フォルダ（ViewStereo_Output / カスタム出力先）配下のノードか
    let isInsideOutputFolder: Bool
    let isReelContainer: Bool
    let reelIndex: Int
    let reelCount: Int
    let reelChildren: [WorkspaceBrowserNode]
    let item: StereoBatchItem?

    var isExpandableContainer: Bool {
        isDirectory || isReelContainer
    }

    init(
        id: String,
        url: URL,
        displayName: String,
        isDirectory: Bool,
        isOutputFolder: Bool,
        item: StereoBatchItem?,
        isInsideOutputFolder: Bool = false,
        isReelContainer: Bool = false,
        reelIndex: Int = 0,
        reelCount: Int = 1,
        reelChildren: [WorkspaceBrowserNode] = []
    ) {
        self.id = id
        self.url = url
        self.displayName = displayName
        self.isDirectory = isDirectory
        self.isOutputFolder = isOutputFolder
        self.isInsideOutputFolder = isOutputFolder || isInsideOutputFolder
        self.isReelContainer = isReelContainer
        self.reelIndex = reelIndex
        self.reelCount = reelCount
        self.reelChildren = reelChildren
        self.item = item
        super.init()
    }

    override var hash: Int {
        id.hashValue
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? WorkspaceBrowserNode else { return false }
        return id == other.id
    }
}

/// 同時実行数制限付き・キャンセル対応・EXIF優先の高速サムネイルキャッシュ
final class WorkspaceThumbnailCache {
    static let shared = WorkspaceThumbnailCache()
    private let cache = NSCache<NSString, NSImage>()
    private let opQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "jp.p-media.ViewStereo.thumbQueue"
        q.maxConcurrentOperationCount = 3
        q.qualityOfService = .utility
        return q
    }()

    private init() {
        cache.countLimit = 500
    }

    private func cacheKey(url: URL, maxPixelSize: Int) -> NSString {
        let bucket = maxPixelSize <= 120 ? 120 : 280
        return "\(url.path)#\(bucket)" as NSString
    }

    func cachedThumbnail(for url: URL, maxPixelSize: Int = 120) -> NSImage? {
        cache.object(forKey: cacheKey(url: url, maxPixelSize: maxPixelSize))
    }

    @discardableResult
    func loadThumbnail(
        for url: URL,
        maxPixelSize: Int = 120,
        completion: @escaping @MainActor (NSImage?) -> Void
    ) -> Operation? {
        let key = cacheKey(url: url, maxPixelSize: maxPixelSize)
        if let hit = cache.object(forKey: key) {
            Task { @MainActor in
                completion(hit)
            }
            return nil
        }

        let bucket = maxPixelSize <= 120 ? 120 : 280
        let op = BlockOperation()
        op.addExecutionBlock { [weak self, weak op] in
            guard let op, !op.isCancelled else { return }
            if WorkspaceScanner.supportedVideoExtensions.contains(url.pathExtension.lowercased()) {
                let asset = AVURLAsset(url: url)
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: bucket, height: bucket)
                let t = CMTime(seconds: 0.25, preferredTimescale: 600)
                if let cgThumb = (try? gen.copyCGImage(at: t, actualTime: nil))
                    ?? (try? gen.copyCGImage(at: .zero, actualTime: nil)) {
                    let nsImage = NSImage(cgImage: cgThumb, size: NSSize(width: cgThumb.width, height: cgThumb.height))
                    self?.cache.setObject(nsImage, forKey: key)
                    if !op.isCancelled {
                        Task { @MainActor in completion(nsImage) }
                    }
                    return
                }
                if !op.isCancelled {
                    Task { @MainActor in completion(nil) }
                }
                return
            }

            let opts: [CFString: Any] = [
                kCGImageSourceShouldCache: false
            ]
            guard let src = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary) else {
                if !op.isCancelled {
                    Task { @MainActor in completion(nil) }
                }
                return
            }
            guard !op.isCancelled else { return }
            // 埋め込み EXIF サムネイルがあれば 0.5ms 程度で即時生成、なければ縮小デコード
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: bucket,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else {
                if !op.isCancelled {
                    Task { @MainActor in completion(nil) }
                }
                return
            }
            guard !op.isCancelled else { return }
            let nsImage = NSImage(cgImage: cgThumb, size: NSSize(width: cgThumb.width, height: cgThumb.height))
            self?.cache.setObject(nsImage, forKey: key)
            if !op.isCancelled {
                Task { @MainActor in
                    completion(nsImage)
                }
            }
        }
        opQueue.addOperation(op)
        return op
    }

    func invalidateAll() {
        opQueue.cancelAllOperations()
        cache.removeAllObjects()
    }
}

/// フォルダ走査・L/Rペア統合・バッチ対象解決ヘルパー（1パス I/O）
enum WorkspaceScanner {
    static let supportedImageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "tif", "tiff", "bmp", "heic", "heif", "avif", "jxl",
        "mpo", "webp",
        "dng", "cr2", "cr3", "nef", "arw", "orf", "rw2", "raf", "pef", "srw", "raw"
    ]

    static let supportedVideoExtensions: Set<String> = [
        "mp4", "mov", "m4v"
    ]

    static func isOutputFolder(_ url: URL, customOutputFolder: URL?) -> Bool {
        let name = url.lastPathComponent
        if name == "ViewStereo_Output" { return true }
        if let custom = customOutputFolder, url.standardizedFileURL == custom.standardizedFileURL {
            return true
        }
        return false
    }

    /// URL 自体が出力フォルダ、または出力フォルダ配下の子孫かどうかを判定する
    static func isInsideOutputFolder(_ url: URL, customOutputFolder: URL?) -> Bool {
        let stdURL = url.standardizedFileURL
        if stdURL.pathComponents.contains("ViewStereo_Output") {
            return true
        }
        if let custom = customOutputFolder {
            let outPath = custom.standardizedFileURL.path
            let urlPath = stdURL.path
            if urlPath == outPath || urlPath.hasPrefix(outPath + "/") {
                return true
            }
        }
        return false
    }

    /// 1 回の FileManager 列挙でサブフォルダとペア統合済み画像アイテムを同時に構築（2重 I/O を排除）
    static func scanDirectory(
        _ dir: URL,
        pairingMode: StereoBatchPairingMode,
        customOutputFolder: URL?
    ) -> [WorkspaceBrowserNode] {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let dirInsideOutput = isInsideOutputFolder(dir, customOutputFolder: customOutputFolder)
        var dirNodes: [WorkspaceBrowserNode] = []
        var reelNodes: [WorkspaceBrowserNode] = []
        var imageFiles: [URL] = []
        var videoFiles: [URL] = []
        let cacheRoot = ViewStereoLibraryManager.shared.viewMasterCacheRootURL()
        let allowMultiReel = UserDefaults.standard.bool(forKey: "VS.viewMasterMultiReelScan")
        let overridesByName = ViewMasterReelOverrideStore.loadAll(in: dir)

        for url in contents {
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if vals?.isDirectory == true {
                if url.lastPathComponent == "ViewMaster_Extracted" {
                    continue
                }
                let isOut = isOutputFolder(url, customOutputFolder: customOutputFolder)
                dirNodes.append(
                    WorkspaceBrowserNode(
                        id: "dir::" + url.standardizedFileURL.path,
                        url: url,
                        displayName: url.lastPathComponent,
                        isDirectory: true,
                        isOutputFolder: isOut,
                        item: nil,
                        isInsideOutputFolder: dirInsideOutput || isOut
                    )
                )
            } else if vals?.isRegularFile == true {
                let ext = url.pathExtension.lowercased()
                if supportedImageExtensions.contains(ext) {
                    let ov = overridesByName[url.lastPathComponent]
                    if !dirInsideOutput,
                       ov?.disabled != true,
                       let expandedReels = ViewMasterReelProcessor.expandReels(
                           fileURL: url,
                           cacheRoot: cacheRoot,
                           allowMultiReel: allowMultiReel,
                           override: ov
                       ) {
                        reelNodes.append(contentsOf: makeReelContainerNodes(from: expandedReels))
                    } else {
                        imageFiles.append(url)
                    }
                } else if supportedVideoExtensions.contains(ext) {
                    videoFiles.append(url)
                }
            }
        }

        dirNodes.sort {
            if $0.isOutputFolder != $1.isOutputFolder {
                return !$0.isOutputFolder
            }
            return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }

        reelNodes.sort {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }

        imageFiles.sort {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        videoFiles.sort {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }

        let videoItems = videoFiles.map { url in
            StereoBatchItem(
                baseName: url.deletingPathExtension().lastPathComponent,
                displayLabel: url.lastPathComponent,
                leftURL: url,
                rightURL: nil
            )
        }
        let batchItems = (pairImageFiles(imageFiles, mode: pairingMode) + videoItems)
            .sorted { $0.baseName.localizedStandardCompare($1.baseName) == .orderedAscending }
        let fileNodes = batchItems.map { item in
            WorkspaceBrowserNode(
                id: "item::" + item.id,
                url: item.leftURL,
                displayName: item.displayLabel,
                isDirectory: false,
                isOutputFolder: false,
                item: item,
                isInsideOutputFolder: dirInsideOutput
            )
        }

        return dirNodes + reelNodes + fileNodes
    }

    /// 展開済み View-Master リール群からツリー用の親コンテナノード＋7子シーンノードを構築する
    static func makeReelContainerNodes(from expandedReels: [ViewMasterExpandedReel]) -> [WorkspaceBrowserNode] {
        expandedReels.map { reel in
            let baseName = reel.sourceURL.deletingPathExtension().lastPathComponent
            let containerTitle: String = {
                if let title = reel.reelTitle, !title.isEmpty {
                    return reel.reelCount > 1 ? "\(title) [Reel \(reel.reelIndex + 1)]" : title
                }
                return reel.reelCount > 1 ? "\(baseName) [Reel \(reel.reelIndex + 1)]" : baseName
            }()
            let childNodes: [WorkspaceBrowserNode] = reel.pairs.map { pair in
                let stem = pair.url.deletingPathExtension().lastPathComponent
                let label: String
                if let cap = pair.origin.sceneCaption, !cap.isEmpty {
                    label = String(format: "%02d · %@", pair.origin.sceneNumber, cap)
                } else {
                    label = String(format: "Scene %02d", pair.origin.sceneNumber)
                }
                let batchItem = StereoBatchItem(
                    baseName: stem,
                    displayLabel: label,
                    leftURL: pair.url,
                    rightURL: nil,
                    reelOrigin: pair.origin
                )
                return WorkspaceBrowserNode(
                    id: "item::" + batchItem.id,
                    url: pair.url,
                    displayName: label,
                    isDirectory: false,
                    isOutputFolder: false,
                    item: batchItem
                )
            }
            return WorkspaceBrowserNode(
                id: "reel::\(reel.sourceURL.standardizedFileURL.path)#r\(reel.reelIndex + 1)",
                url: reel.sourceURL,
                displayName: containerTitle,
                isDirectory: false,
                isOutputFolder: false,
                item: nil,
                isReelContainer: true,
                reelIndex: reel.reelIndex,
                reelCount: reel.reelCount,
                reelChildren: childNodes
            )
        }
    }

    static func pairImageFiles(_ files: [URL], mode: StereoBatchPairingMode) -> [StereoBatchItem] {
        switch mode {
        case .sbsOnly:
            return files.map { url in
                let stem = url.deletingPathExtension().lastPathComponent
                return StereoBatchItem(baseName: stem, displayLabel: url.lastPathComponent, leftURL: url, rightURL: nil)
            }

        case .consecutiveLR:
            var items: [StereoBatchItem] = []
            var i = 0
            while i + 1 < files.count {
                let l = files[i], r = files[i + 1]
                let stem = l.deletingPathExtension().lastPathComponent
                items.append(StereoBatchItem(baseName: stem, displayLabel: "\(l.lastPathComponent) + \(r.lastPathComponent)", leftURL: l, rightURL: r))
                i += 2
            }
            return items

        case .auto:
            let suffixPairs: [(String, String)] = [
                ("_L", "_R"), ("_l", "_r"),
                ("-L", "-R"), ("-l", "-r"),
                ("_left", "_right"), ("_LEFT", "_RIGHT"), ("_Left", "_Right"),
                ("Left", "Right")
            ]
            var byKey: [String: URL] = [:]
            var byLowerKey: [String: URL] = [:]
            for f in files {
                let key = "\(f.deletingPathExtension().lastPathComponent).\(f.pathExtension.lowercased())"
                byKey[key] = f
                byLowerKey[key.lowercased()] = f
            }

            var used = Set<URL>()
            var items: [StereoBatchItem] = []

            for f in files {
                if used.contains(f) { continue }
                let stem = f.deletingPathExtension().lastPathComponent
                let ext = f.pathExtension.lowercased()
                var matchedRight: URL? = nil
                var cleanBase = stem

                for (lSuf, rSuf) in suffixPairs {
                    if stem.hasSuffix(lSuf) {
                        let base = String(stem.dropLast(lSuf.count))
                        let rKey = "\(base)\(rSuf).\(ext)"
                        if let rURL = byKey[rKey] ?? byLowerKey[rKey.lowercased()], !used.contains(rURL), rURL != f {
                            matchedRight = rURL
                            cleanBase = base.isEmpty ? stem : base
                            break
                        }
                    }
                }

                if let rURL = matchedRight {
                    used.insert(f)
                    used.insert(rURL)
                    items.append(StereoBatchItem(
                        baseName: cleanBase,
                        displayLabel: "\(f.lastPathComponent) + \(rURL.lastPathComponent)",
                        leftURL: f,
                        rightURL: rURL
                    ))
                }
            }

            for f in files where !used.contains(f) {
                let stem = f.deletingPathExtension().lastPathComponent
                items.append(StereoBatchItem(
                    baseName: stem,
                    displayLabel: f.lastPathComponent,
                    leftURL: f,
                    rightURL: nil
                ))
            }

            return items.sorted { $0.baseName.localizedStandardCompare($1.baseName) == .orderedAscending }
        }
    }

    /// バッチ対象アイテムを収集（選択ノード群・再帰オプション対応・ViewStereo_Output除外・重複排除）
    static func collectBatchItems(
        from selectedNodes: [WorkspaceBrowserNode],
        rootFolder: URL?,
        pairingMode: StereoBatchPairingMode,
        includeSubfolders: Bool,
        customOutputFolder: URL?
    ) -> [StereoBatchItem] {
        var collected: [StereoBatchItem] = []
        var seenIDs = Set<String>()

        func appendUnique(_ items: [StereoBatchItem]) {
            for item in items {
                if seenIDs.insert(item.id).inserted {
                    collected.append(item)
                }
            }
        }

        func scanFolder(_ folder: URL) {
            if isOutputFolder(folder, customOutputFolder: customOutputFolder) {
                return
            }
            let nodes = scanDirectory(folder, pairingMode: pairingMode, customOutputFolder: customOutputFolder)
            for node in nodes {
                if node.isReelContainer {
                    appendUnique(node.reelChildren.compactMap(\.item))
                } else if let item = node.item {
                    appendUnique([item])
                }
            }

            if includeSubfolders {
                for node in nodes where node.isDirectory && !node.isOutputFolder {
                    scanFolder(node.url)
                }
            }
        }

        if selectedNodes.isEmpty {
            if let root = rootFolder {
                scanFolder(root)
            }
            return collected
        }

        for node in selectedNodes {
            if node.isOutputFolder || node.isInsideOutputFolder || isInsideOutputFolder(node.url, customOutputFolder: customOutputFolder) {
                continue
            }
            if node.isDirectory {
                scanFolder(node.url)
            } else if node.isReelContainer {
                appendUnique(node.reelChildren.compactMap(\.item))
            } else if let item = node.item {
                appendUnique([item])
            }
        }

        return collected
    }
}

/// 左ファイルブラウザ専用の状態ストア（ViewStereoViewModel から完全分離し、選択操作でアプリ全体を再描画させない）
@MainActor
final class WorkspaceBrowserStore: ObservableObject {
    /// 一括書出／事前解析ボタンの対象スコープ（見た目・文言・件数の単一真実ソース）
    enum BatchTargetScope: Equatable {
        /// 明示的な選択なし（フォルダ全件フォールバック）
        case folderAll
        /// 1 件以上の有効ノードが明示選択されている
        case selectedItems
    }

    @Published var rootFolder: URL? = nil
    @Published private(set) var isVirtualSelection: Bool = false
    @Published private(set) var virtualTitle: String? = nil

    var displayTitle: String? {
        if isVirtualSelection {
            return virtualTitle
        }
        return rootFolder?.lastPathComponent
    }
    @Published var viewMode: WorkspaceBrowserViewMode = .compactList
    @Published var searchText: String = "" {
        didSet {
            if oldValue != searchText {
                rebuildFilteredCacheIfNeeded()
            }
        }
    }
    @Published var showWarningsOnly: Bool = false {
        didSet {
            if oldValue != showWarningsOnly {
                rebuildFilteredCacheIfNeeded()
            }
        }
    }
    @Published var isScanning: Bool = false

    /// ツリー構造のバージョン（ディレクトリ再スキャン・展開時のみインクリメント）
    @Published private(set) var treeRevision: Int = 0
    /// 選択中ノード ID（updateSelection / selectAllVisibleFiles / deselectAll の単一経路でのみ更新）
    @Published private(set) var selectedNodeIDs: Set<String> = []
    /// 選択から即時計算されるバッチ対象件数
    @Published private(set) var selectedBatchCount: Int = 0
    /// バッチ対象が「明示選択」か「未選択時のフォルダ全件フォールバック」か（単一真実ソース）
    @Published private(set) var selectedBatchScope: BatchTargetScope = .folderAll
    /// 非同期バッチ件数計算の世代トークン（遅延完了タスクによる stale 上書きを防止）
    private var batchCountGeneration: Int = 0

    /// 現在有効な選択ノードが 1 件以上あるか
    var hasExplicitSelection: Bool {
        selectedBatchScope == .selectedItems
    }
    /// 現在中央キャンバスで開いているアイテム ID
    @Published var activeItemID: String? = nil {
        didSet {
            if oldValue != activeItemID {
                syncSelectionToActiveItem(activeItemID)
            }
        }
    }
    /// 各アイテムの処理ステータス
    @Published var itemStatuses: [String: WorkspaceItemStatus] = [:] {
        didSet {
            if showWarningsOnly && oldValue != itemStatuses {
                rebuildFilteredCacheIfNeeded()
            }
        }
    }
    /// 手動調整済みの相対キー一覧（ViewStereo_Settings.json に保存されているアイテム）
    @Published var adjustedItemKeys: Set<String> = []

    /// フォルダ選択・ツリー・選択状態を初期状態（フォルダ未選択）へリセットする
    func clearFolder() {
        rootFolder = nil
        isVirtualSelection = false
        virtualTitle = nil
        searchText = ""
        showWarningsOnly = false
        isScanning = false
        selectedNodeIDs = []
        selectedBatchCount = 0
        selectedBatchScope = .folderAll
        batchCountGeneration &+= 1
        activeItemID = nil
        itemStatuses = [:]
        adjustedItemKeys = []
        treeRevision &+= 1
    }
    /// 各アイテムの再構成モード（片目3D変換など）の相対キーマップ
    @Published var itemReconstructionModes: [String: StereoReconstructionMode] = [:]
    /// OCR テキスト検索用インデックス（相対キー -> 小文字化統合テキスト）
    var ocrSearchTextsByKey: [String: String] = [:] {
        didSet {
            if isFilterActive {
                rebuildFilteredCacheIfNeeded()
            }
        }
    }
    /// 展開中フォルダ ID
    @Published var expandedFolderIDs: Set<String> = []

    /// ディレクトリパス -> 子ノード一覧（描画副作用を起こさないキャッシュ）
    private(set) var childrenCache: [String: [WorkspaceBrowserNode]] = [:]
    /// フィルタ有効時の事前計算済みキャッシュ（O(1) 参照用）
    private var filteredChildrenCache: [String: [WorkspaceBrowserNode]] = [:]
    /// ID -> ノード高速ルックアップ
    private var nodesByID: [String: WorkspaceBrowserNode] = [:]
    /// 非同期スキャン世代管理
    private var scanGeneration: Int = 0
    private var includeSubfolders: Bool = false
    private var currentPairingMode: StereoBatchPairingMode = .auto
    private var currentOutputFolder: URL? = nil
    private var virtualSourceURLs: [URL] = []
    private static let virtualRootURL = URL(fileURLWithPath: "/__viewstereo_virtual_selection__", isDirectory: true)

    func configureOptions(
        pairingMode: StereoBatchPairingMode,
        includeSubfolders: Bool,
        outputFolder: URL?
    ) {
        let pairingChanged = currentPairingMode != pairingMode
        let recursiveChanged = self.includeSubfolders != includeSubfolders
        let outputFolderChanged = currentOutputFolder?.standardizedFileURL != outputFolder?.standardizedFileURL
        currentPairingMode = pairingMode
        self.includeSubfolders = includeSubfolders
        currentOutputFolder = outputFolder

        if pairingChanged || outputFolderChanged {
            refreshAsync()
        } else if recursiveChanged {
            recomputeSelectedBatchCount()
        }
    }

    func setRootFolder(_ folder: URL, pairingMode: StereoBatchPairingMode, outputFolder: URL?, includeSubfolders: Bool) {
        let stdFolder = folder.standardizedFileURL
        isVirtualSelection = false
        virtualTitle = nil
        virtualSourceURLs = []
        rootFolder = stdFolder
        currentPairingMode = pairingMode
        currentOutputFolder = outputFolder
        self.includeSubfolders = includeSubfolders
        selectedNodeIDs.removeAll()
        expandedFolderIDs.removeAll()
        childrenCache.removeAll()
        nodesByID.removeAll()
        selectedBatchCount = 0
        selectedBatchScope = .folderAll
        batchCountGeneration &+= 1
        treeRevision += 1
        refreshAsync()
    }

    func setVirtualSelection(
        urls: [URL],
        pairingMode: StereoBatchPairingMode,
        outputFolder: URL?,
        includeSubfolders: Bool
    ) {
        scanGeneration += 1
        isVirtualSelection = true
        virtualSourceURLs = urls
        rootFolder = Self.virtualRootURL
        currentPairingMode = pairingMode
        currentOutputFolder = outputFolder
        self.includeSubfolders = includeSubfolders
        selectedNodeIDs.removeAll()
        expandedFolderIDs.removeAll()
        childrenCache.removeAll()
        nodesByID.removeAll()
        isScanning = false
        rebuildVirtualNodes()
    }

    private func rebuildVirtualNodes() {
        let existing = virtualSourceURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
        let sortedFiles = existing.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        let cacheRoot = ViewStereoLibraryManager.shared.viewMasterCacheRootURL()
        let allowMultiReel = UserDefaults.standard.bool(forKey: "VS.viewMasterMultiReelScan")

        var reelNodes: [WorkspaceBrowserNode] = []
        var normalFiles: [URL] = []
        for url in sortedFiles {
            let ov = ViewMasterReelOverrideStore.override(for: url)
            if ov?.disabled != true,
               let expandedReels = ViewMasterReelProcessor.expandReels(
                   fileURL: url,
                   cacheRoot: cacheRoot,
                   allowMultiReel: allowMultiReel,
                   override: ov
               ) {
                let containers = WorkspaceScanner.makeReelContainerNodes(from: expandedReels)
                for c in containers {
                    expandedFolderIDs.insert(c.id)
                }
                reelNodes.append(contentsOf: containers)
            } else {
                normalFiles.append(url)
            }
        }

        let batchItems = WorkspaceScanner.pairImageFiles(normalFiles, mode: currentPairingMode)
        let fileNodes = batchItems.map { item in
            WorkspaceBrowserNode(
                id: "item::" + item.id,
                url: item.leftURL,
                displayName: item.displayLabel,
                isDirectory: false,
                isOutputFolder: false,
                item: item
            )
        }
        let nodes = reelNodes + fileNodes
        let totalSceneCount = reelNodes.reduce(0) { $0 + $1.reelChildren.count } + fileNodes.count
        let key = Self.virtualRootURL.standardizedFileURL.path
        childrenCache = [key: nodes]
        virtualTitle = String(format: String(localized: "Selected Photos (%lld)"), Int64(totalSceneCount))
        rebuildNodeIndex()
        treeRevision += 1
        recomputeSelectedBatchCount()
    }

    func refreshAsync() {
        guard let root = rootFolder else {
            childrenCache.removeAll()
            nodesByID.removeAll()
            selectedNodeIDs = []
            selectedBatchCount = 0
            selectedBatchScope = .folderAll
            batchCountGeneration &+= 1
            treeRevision += 1
            return
        }
        if isVirtualSelection {
            rebuildVirtualNodes()
            return
        }
        scanGeneration += 1
        let gen = scanGeneration
        let expanded = expandedFolderIDs
        let pairing = currentPairingMode
        let outDir = currentOutputFolder
        isScanning = true

        Task {
            let scanned = await Task.detached(priority: .userInitiated) { () -> [String: [WorkspaceBrowserNode]] in
                var map: [String: [WorkspaceBrowserNode]] = [:]
                map[root.standardizedFileURL.path] = WorkspaceScanner.scanDirectory(
                    root,
                    pairingMode: pairing,
                    customOutputFolder: outDir
                )
                for folderID in expanded where folderID.hasPrefix("dir::") {
                    let path = String(folderID.dropFirst("dir::".count))
                    let url = URL(fileURLWithPath: path, isDirectory: true)
                    map[path] = WorkspaceScanner.scanDirectory(
                        url,
                        pairingMode: pairing,
                        customOutputFolder: outDir
                    )
                }
                return map
            }.value

            guard gen == self.scanGeneration else { return }
            self.childrenCache = scanned
            self.rebuildNodeIndex()
            self.isScanning = false
            self.treeRevision += 1
            self.recomputeSelectedBatchCount()
        }
    }

    func loadChildrenIfNeeded(for folderNode: WorkspaceBrowserNode) {
        guard folderNode.isDirectory else { return }
        let path = folderNode.url.standardizedFileURL.path
        if childrenCache[path] != nil { return }
        let pairing = currentPairingMode
        let outDir = currentOutputFolder
        let gen = scanGeneration

        // 同期展開を軽く見せるためまず空キャッシュを入れて二重起動を防止し、非同期でロード
        childrenCache[path] = []
        Task {
            let nodes = await Task.detached(priority: .userInitiated) {
                WorkspaceScanner.scanDirectory(
                    folderNode.url,
                    pairingMode: pairing,
                    customOutputFolder: outDir
                )
            }.value
            guard gen == self.scanGeneration else { return }
            self.childrenCache[path] = nodes
            self.rebuildNodeIndex()
            self.treeRevision += 1
            self.recomputeSelectedBatchCount()
        }
    }

    private var isFilterActive: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || showWarningsOnly
    }

    private func rebuildNodeIndex() {
        var idx: [String: WorkspaceBrowserNode] = [:]
        for list in childrenCache.values {
            for n in list {
                idx[n.id] = n
                if n.isReelContainer {
                    for child in n.reelChildren {
                        idx[child.id] = child
                    }
                }
            }
        }
        nodesByID = idx
        // ツリー再構築後に存在しない stale 選択 ID が残ると「選択あり扱いなのに全件フォールバック」となるため必ず除去する
        if !selectedNodeIDs.isEmpty {
            let pruned = selectedNodeIDs.filter { idx[$0] != nil }
            if pruned != selectedNodeIDs {
                selectedNodeIDs = pruned
            }
        }
        rebuildFilteredCacheIfNeeded()
    }

    private func rebuildFilteredCacheIfNeeded() {
        guard isFilterActive else {
            if !filteredChildrenCache.isEmpty {
                filteredChildrenCache.removeAll()
            }
            return
        }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let warnOnly = showWarningsOnly
        var next: [String: [WorkspaceBrowserNode]] = [:]
        next.reserveCapacity(childrenCache.count)
        for (path, nodes) in childrenCache {
            next[path] = filterNodes(nodes, query: query, warnOnly: warnOnly)
        }
        filteredChildrenCache = next
    }

    func rootNodes() -> [WorkspaceBrowserNode] {
        guard let root = rootFolder else { return [] }
        let path = root.standardizedFileURL.path
        if isFilterActive {
            return filteredChildrenCache[path] ?? []
        }
        return childrenCache[path] ?? []
    }

    func childNodes(of folderNode: WorkspaceBrowserNode) -> [WorkspaceBrowserNode] {
        if folderNode.isReelContainer {
            if isFilterActive {
                let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                // 親リール名がクエリに一致していれば全 7 シーンを表示
                if !query.isEmpty && folderNode.displayName.lowercased().contains(query) && !showWarningsOnly {
                    return folderNode.reelChildren
                }
                return filterNodes(folderNode.reelChildren, query: query, warnOnly: showWarningsOnly)
            }
            return folderNode.reelChildren
        }
        guard folderNode.isDirectory else { return [] }
        let path = folderNode.url.standardizedFileURL.path
        if isFilterActive {
            return filteredChildrenCache[path] ?? []
        }
        return childrenCache[path] ?? []
    }

    /// ノードが手動調整済み（ViewStereo_Settings.json に設定が存在する）かどうかを判定する
    func isNodeAdjusted(_ node: WorkspaceBrowserNode) -> Bool {
        guard !node.isExpandableContainer, let root = rootFolder else { return false }
        guard let key = WorkspaceFolderSettingsStore.relativeKey(for: node.url, in: root) else { return false }
        return adjustedItemKeys.contains(key)
    }

    /// ノードの再構成モード（片目3D変換など）を返す
    func nodeReconstructionMode(_ node: WorkspaceBrowserNode) -> StereoReconstructionMode {
        guard !node.isExpandableContainer, let root = rootFolder else { return .trueStereo }
        guard let key = WorkspaceFolderSettingsStore.relativeKey(for: node.url, in: root) else { return .trueStereo }
        return itemReconstructionModes[key] ?? .trueStereo
    }

    private func filterNodes(_ nodes: [WorkspaceBrowserNode], query: String, warnOnly: Bool) -> [WorkspaceBrowserNode] {
        if query.isEmpty && !warnOnly {
            return nodes
        }
        return nodes.filter { node in
            if node.isDirectory {
                return true
            }
            if node.isReelContainer {
                if !query.isEmpty && node.displayName.lowercased().contains(query) && !warnOnly {
                    return true
                }
                return !filterNodes(node.reelChildren, query: query, warnOnly: warnOnly).isEmpty
            }
            if warnOnly {
                let st = node.item.flatMap { itemStatuses[$0.id] } ?? .idle
                if !st.isWarningOrError { return false }
            }
            if !query.isEmpty {
                let m1 = node.displayName.lowercased().contains(query)
                let m2 = node.item?.rightURL?.lastPathComponent.lowercased().contains(query) ?? false
                let m3: Bool = {
                    guard let root = rootFolder,
                          let key = WorkspaceFolderSettingsStore.relativeKey(for: node.url, in: root),
                          let ocrText = ocrSearchTextsByKey[key] else {
                        return false
                    }
                    return ocrText.contains(query)
                }()
                if !m1 && !m2 && !m3 { return false }
            }
            return true
        }
    }

    func updateSelection(_ newSelection: Set<String>) {
        // nodesByID 構築済みの場合は存在する有効ノード ID のみに正規化し、stale ID による件数・文言乖離を構造的に防ぐ
        let normalized: Set<String> = nodesByID.isEmpty
            ? newSelection
            : newSelection.filter { nodesByID[$0] != nil }
        let changed = (normalized != selectedNodeIDs)
        if changed {
            selectedNodeIDs = normalized
        }
        recomputeSelectedBatchCount()
    }

    /// 中央キャンバスで開いているアイテムに合わせてブラウザの選択状態を同期する
    func syncSelectionToActiveItem(_ itemID: String?) {
        guard let itemID else { return }
        guard let targetNode = nodesByID.values.first(where: { !$0.isDirectory && $0.item?.id == itemID }) else {
            return
        }
        // 複数選択中にその中のファイルを開いている場合は複数選択を維持する
        if selectedNodeIDs.count > 1 && selectedNodeIDs.contains(targetNode.id) {
            return
        }
        updateSelection([targetNode.id])
    }

    func selectedSingleFileItem() -> StereoBatchItem? {
        guard selectedNodeIDs.count == 1,
              let id = selectedNodeIDs.first,
              let node = nodesByID[id],
              !node.isDirectory else {
            return nil
        }
        return node.item
    }

    func firstVisibleFileNode() -> WorkspaceBrowserNode? {
        guard let root = rootFolder else { return nil }
        let path = root.standardizedFileURL.path
        let nodes = isFilterActive ? (filteredChildrenCache[path] ?? []) : (childrenCache[path] ?? [])
        for n in nodes {
            if !n.isExpandableContainer && n.item != nil {
                return n
            }
            if n.isReelContainer, let firstChild = childNodes(of: n).first(where: { $0.item != nil }) {
                return firstChild
            }
        }
        return nil
    }

    func selectAllVisibleFiles() {
        guard rootFolder != nil else { return }
        var ids = Set<String>()
        func walk(_ nodes: [WorkspaceBrowserNode]) {
            for n in nodes {
                if n.isOutputFolder || n.isInsideOutputFolder {
                    continue
                }
                if n.isExpandableContainer {
                    if expandedFolderIDs.contains(n.id) {
                        walk(childNodes(of: n))
                    } else if n.isReelContainer {
                        ids.insert(n.id)
                    }
                } else {
                    ids.insert(n.id)
                }
            }
        }
        walk(rootNodes())
        updateSelection(ids)
    }

    func deselectAll() {
        updateSelection([])
    }

    func selectedNodes() -> [WorkspaceBrowserNode] {
        selectedNodeIDs.compactMap { nodesByID[$0] }
    }

    func twoSelectedUnpairedFiles() -> (URL, URL)? {
        guard selectedNodeIDs.count == 2 else { return nil }
        let nodes = selectedNodes().filter { !$0.isDirectory && $0.item?.rightURL == nil }
        guard nodes.count == 2,
              let first = nodes[0].item?.leftURL,
              let second = nodes[1].item?.leftURL else {
            return nil
        }
        return (first, second)
    }

    /// 単一のバッチ対象件数計算（resolveBatchItems と同一の除外・重複排除ルールを適用）
    func recomputeSelectedBatchCount() {
        batchCountGeneration &+= 1
        let gen = batchCountGeneration
        let selected = selectedNodes()
        let nextScope: BatchTargetScope = selected.isEmpty ? .folderAll : .selectedItems
        if selectedBatchScope != nextScope {
            selectedBatchScope = nextScope
        }

        // 出力フォルダ自体・配下ノードを除いた有効選択ノード群
        let eligibleSelected = selected.filter {
            !$0.isOutputFolder
                && !$0.isInsideOutputFolder
                && !WorkspaceScanner.isInsideOutputFolder($0.url, customOutputFolder: currentOutputFolder)
        }

        // 明示選択があり、有効選択ノードに通常ディレクトリが含まれない場合は同期的に厳密カウント
        // （例: 単一ファイル選択は最大 1、ViewStereo_Output 本体または配下ファイルのみ選択は 0）
        if !selected.isEmpty {
            let selectedNormalDirs = eligibleSelected.filter { $0.isDirectory }
            if selectedNormalDirs.isEmpty {
                var seen = Set<String>()
                var c = 0
                for n in eligibleSelected {
                    if n.isReelContainer {
                        for child in n.reelChildren {
                            if let item = child.item, !item.isVideo, seen.insert(item.id).inserted { c += 1 }
                        }
                    } else if let item = n.item, !item.isVideo, seen.insert(item.id).inserted {
                        c += 1
                    }
                }
                if selectedBatchCount != c { selectedBatchCount = c }
                return
            }
        }

        if isVirtualSelection {
            let key = Self.virtualRootURL.standardizedFileURL.path
            let c = (childrenCache[key] ?? []).reduce(0) { acc, n in
                if n.isOutputFolder || n.isInsideOutputFolder { return acc }
                if n.isReelContainer { return acc + n.reelChildren.filter { $0.item?.isVideo == false }.count }
                return acc + (n.item.map { !$0.isVideo } == true ? 1 : 0)
            }
            if selectedBatchCount != c { selectedBatchCount = c }
            return
        }

        if !includeSubfolders {
            let dir: URL? = eligibleSelected.first(where: { $0.isDirectory })?.url ?? rootFolder
            if eligibleSelected.count <= 1, let dir {
                if WorkspaceScanner.isInsideOutputFolder(dir, customOutputFolder: currentOutputFolder) {
                    if selectedBatchCount != 0 { selectedBatchCount = 0 }
                    return
                }
                if let cached = childrenCache[dir.standardizedFileURL.path] {
                    let c = cached.reduce(0) { acc, n in
                        if n.isOutputFolder || n.isInsideOutputFolder { return acc }
                        if n.isReelContainer { return acc + n.reelChildren.filter { $0.item?.isVideo == false }.count }
                        return acc + (!n.isDirectory && n.item.map { !$0.isVideo } == true ? 1 : 0)
                    }
                    if selectedBatchCount != c { selectedBatchCount = c }
                    return
                }
            }
        }

        // 非同期フォールバック前に、前回の古いカウント（例: 15）が過渡表示されないよう同期解決分で初期化
        if !selected.isEmpty {
            var seen = Set<String>()
            var immediateCount = 0
            for n in eligibleSelected where !n.isDirectory {
                if n.isReelContainer {
                    for child in n.reelChildren {
                        if let item = child.item, !item.isVideo, seen.insert(item.id).inserted { immediateCount += 1 }
                    }
                } else if let item = n.item, !item.isVideo, seen.insert(item.id).inserted {
                    immediateCount += 1
                }
            }
            if selectedBatchCount != immediateCount { selectedBatchCount = immediateCount }
        }

        // 未キャッシュのフォルダや再帰ONのときだけ非同期カウント（世代トークンで古いタスクの上書きを防止）
        let root = rootFolder
        let pairing = currentPairingMode
        let rec = includeSubfolders
        let out = currentOutputFolder
        let snapshot = selectedNodeIDs
        let targetNodes = selected.isEmpty ? [] : eligibleSelected
        Task {
            let count = await Task.detached(priority: .utility) {
                WorkspaceScanner.collectBatchItems(
                    from: targetNodes,
                    rootFolder: root,
                    pairingMode: pairing,
                    includeSubfolders: rec,
                    customOutputFolder: out
                ).filter { !$0.isVideo }.count
            }.value
            if self.batchCountGeneration == gen && self.selectedNodeIDs == snapshot && self.selectedBatchCount != count {
                self.selectedBatchCount = count
            }
        }
    }

    func resolveBatchItems() -> [StereoBatchItem] {
        if isVirtualSelection {
            var selected: [StereoBatchItem] = []
            for n in selectedNodes() where !n.isOutputFolder && !n.isInsideOutputFolder {
                if n.isReelContainer {
                    selected.append(contentsOf: n.reelChildren.compactMap(\.item))
                } else if let it = n.item {
                    selected.append(it)
                }
            }
            if !selected.isEmpty {
                var seen = Set<String>()
                return selected.filter { seen.insert($0.id).inserted }
            }
            let key = Self.virtualRootURL.standardizedFileURL.path
            return (childrenCache[key] ?? []).flatMap { n -> [StereoBatchItem] in
                if n.isOutputFolder || n.isInsideOutputFolder { return [] }
                if n.isReelContainer { return n.reelChildren.compactMap(\.item) }
                return n.item.map { [$0] } ?? []
            }
        }
        return WorkspaceScanner.collectBatchItems(
            from: selectedNodes(),
            rootFolder: rootFolder,
            pairingMode: currentPairingMode,
            includeSubfolders: includeSubfolders,
            customOutputFolder: currentOutputFolder
        )
    }

    /// ツリー全体からバッチ／編集対象の全アイテムをフラットに抽出する
    func allFlattenedItems() -> [StereoBatchItem] {
        allVisibleItems()
    }

    /// 現在のフィルタ・展開状態を反映した表示アイテム一覧をフラットに返す
    func allVisibleItems() -> [StereoBatchItem] {
        var items: [StereoBatchItem] = []
        var seenIDs = Set<String>()
        func walk(_ nodes: [WorkspaceBrowserNode]) {
            for n in nodes {
                if n.isOutputFolder || n.isInsideOutputFolder {
                    continue
                }
                if let it = n.item, !seenIDs.contains(it.id) {
                    seenIDs.insert(it.id)
                    items.append(it)
                }
                if n.isExpandableContainer {
                    walk(childNodes(of: n))
                }
            }
        }
        walk(rootNodes())
        return items
    }
}
