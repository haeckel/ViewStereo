import Combine
import Foundation
import StereoStudioCore

/// 設定ウィンドウのタブ識別子
enum ViewStereoSettingsTab: Int, Hashable {
    case general = 0
    case aiModels = 1
    case library = 2
}

/// アプリ設定（UI大文字モード・AI深度モデル・メモリ管理等）
final class ViewStereoSettings: ObservableObject {
    static let shared = ViewStereoSettings()

    @Published var selectedSettingsTab: ViewStereoSettingsTab = .general

    @Published var autoSwapPseudoscopic: Bool = UserDefaults.standard.object(forKey: "VS.autoSwapPseudoscopic") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoSwapPseudoscopic, forKey: "VS.autoSwapPseudoscopic")
        }
    }

    @Published var useLargeTextMode: Bool = UserDefaults.standard.object(forKey: "VS.useLargeTextMode") as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(useLargeTextMode, forKey: "VS.useLargeTextMode")
            StudioAccessibilityState.shared.useLargeTextMode = useLargeTextMode
        }
    }

    @Published var depthModelEngineRaw: Int {
        didSet {
            UserDefaults.standard.set(depthModelEngineRaw, forKey: "VS.depthModelEngine")
        }
    }

    var preferredDepthEngine: StudioDepthEngine {
        get { StudioDepthEngine(rawValue: depthModelEngineRaw) ?? .depthAnythingV2Small }
        set { depthModelEngineRaw = newValue.rawValue }
    }

    @Published var releaseAIModelsAfterGeneration: Bool = UserDefaults.standard.object(forKey: "VS.releaseAIModelsAfterGeneration") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(releaseAIModelsAfterGeneration, forKey: "VS.releaseAIModelsAfterGeneration")
        }
    }

    @Published var startupFolderActionRaw: String = UserDefaults.standard.string(forKey: "VS.startupFolderAction") ?? StartupFolderAction.reopenLastFolder.rawValue {
        didSet {
            UserDefaults.standard.set(startupFolderActionRaw, forKey: "VS.startupFolderAction")
        }
    }

    var startupFolderAction: StartupFolderAction {
        get { StartupFolderAction(rawValue: startupFolderActionRaw) ?? .reopenLastFolder }
        set { startupFolderActionRaw = newValue.rawValue }
    }

    @Published var keepRecipeAcrossImages: Bool = UserDefaults.standard.object(forKey: "VS.keepRecipeAcrossImages") as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(keepRecipeAcrossImages, forKey: "VS.keepRecipeAcrossImages")
        }
    }

    static let maxRecentWorkspaceFolderCount: Int = 10

    @Published var lastWorkspaceFolderPath: String? = UserDefaults.standard.string(forKey: "VS.lastWorkspaceFolderPath") {
        didSet {
            UserDefaults.standard.set(lastWorkspaceFolderPath, forKey: "VS.lastWorkspaceFolderPath")
        }
    }

    @Published var lastStereoRestoreFolderPath: String? = UserDefaults.standard.string(forKey: "VS.lastStereoRestoreFolderPath") {
        didSet {
            UserDefaults.standard.set(lastStereoRestoreFolderPath, forKey: "VS.lastStereoRestoreFolderPath")
        }
    }

    @Published var lastConvert2DTo3DFolderPath: String? = UserDefaults.standard.string(forKey: "VS.lastConvert2DTo3DFolderPath") {
        didSet {
            UserDefaults.standard.set(lastConvert2DTo3DFolderPath, forKey: "VS.lastConvert2DTo3DFolderPath")
        }
    }

    @Published var recentWorkspaceFolderPaths: [String] = UserDefaults.standard.stringArray(forKey: "VS.recentWorkspaceFolderPaths") ?? [] {
        didSet {
            UserDefaults.standard.set(recentWorkspaceFolderPaths, forKey: "VS.recentWorkspaceFolderPaths")
        }
    }

    /// フォルダ単位の最終処理モード（正規化パス → ViewStereoWorkspaceMode.rawValue）
    @Published var workspaceFolderModes: [String: String] = (UserDefaults.standard.dictionary(forKey: "VS.recentWorkspaceFolderModes") as? [String: String]) ?? [:] {
        didSet {
            UserDefaults.standard.set(workspaceFolderModes, forKey: "VS.recentWorkspaceFolderModes")
        }
    }

    static func normalizedFolderKey(for url: URL) -> String {
        url.standardizedFileURL.path.precomposedStringWithCanonicalMapping
    }

    static func normalizedFolderKey(forPath path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path.precomposedStringWithCanonicalMapping
    }

    func lastWorkspaceFolderPath(for mode: ViewStereoWorkspaceMode) -> String? {
        switch mode {
        case .stereoRestore:
            return lastStereoRestoreFolderPath
        case .convert2DTo3D:
            return lastConvert2DTo3DFolderPath
        }
    }

    func setLastWorkspaceFolderPath(_ path: String?, for mode: ViewStereoWorkspaceMode) {
        switch mode {
        case .stereoRestore:
            lastStereoRestoreFolderPath = path
        case .convert2DTo3D:
            lastConvert2DTo3DFolderPath = path
        }
    }

    /// フォルダ選択シート（NSOpenPanel）の初期ディレクトリ URL を解決する
    /// - モード指定あり: 該当モードの最終フォルダ（存在確認）→ 未記憶時のみ共通の最終フォルダへフォールバック
    /// - モード指定なし: 共通の最終フォルダ（存在確認）
    func preferredInitialFolderURL(
        for mode: ViewStereoWorkspaceMode?,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> URL? {
        if let mode,
           let modePath = lastWorkspaceFolderPath(for: mode),
           !modePath.isEmpty,
           fileExists(modePath) {
            return URL(fileURLWithPath: modePath, isDirectory: true)
        }
        if let lastPath = lastWorkspaceFolderPath,
           !lastPath.isEmpty,
           fileExists(lastPath) {
            return URL(fileURLWithPath: lastPath, isDirectory: true)
        }
        return nil
    }

    func savedWorkspaceMode(for url: URL) -> ViewStereoWorkspaceMode? {
        savedWorkspaceMode(forPath: url.standardizedFileURL.path)
    }

    func savedWorkspaceMode(forPath path: String) -> ViewStereoWorkspaceMode? {
        let key = Self.normalizedFolderKey(forPath: path)
        if let raw = workspaceFolderModes[key],
           let mode = ViewStereoWorkspaceMode(rawValue: raw) {
            return mode
        }
        // 正規化前パスで保存されたエントリへのフォールバック
        if let raw = workspaceFolderModes[path],
           let mode = ViewStereoWorkspaceMode(rawValue: raw) {
            return mode
        }
        return nil
    }

    func setWorkspaceMode(_ mode: ViewStereoWorkspaceMode, for url: URL) {
        let key = Self.normalizedFolderKey(for: url)
        guard workspaceFolderModes[key] != mode.rawValue else { return }
        var map = workspaceFolderModes
        map[key] = mode.rawValue
        workspaceFolderModes = map
    }

    func recordWorkspaceFolder(_ url: URL, mode: ViewStereoWorkspaceMode? = nil) {
        let path = url.standardizedFileURL.path
        lastWorkspaceFolderPath = path
        var list = recentWorkspaceFolderPaths.filter {
            Self.normalizedFolderKey(forPath: $0) != Self.normalizedFolderKey(forPath: path)
        }
        list.insert(path, at: 0)
        if list.count > Self.maxRecentWorkspaceFolderCount {
            list = Array(list.prefix(Self.maxRecentWorkspaceFolderCount))
        }
        recentWorkspaceFolderPaths = list
        if let mode {
            setWorkspaceMode(mode, for: url)
            setLastWorkspaceFolderPath(path, for: mode)
        }
    }

    func migrateWorkspaceFolderPath(from oldPath: String, to newPath: String) {
        let oldKey = Self.normalizedFolderKey(forPath: oldPath)
        let newKey = Self.normalizedFolderKey(forPath: newPath)
        if let last = lastWorkspaceFolderPath, Self.normalizedFolderKey(forPath: last) == oldKey {
            lastWorkspaceFolderPath = newPath
        }
        if let lastStereo = lastStereoRestoreFolderPath, Self.normalizedFolderKey(forPath: lastStereo) == oldKey {
            lastStereoRestoreFolderPath = newPath
        }
        if let last2D3D = lastConvert2DTo3DFolderPath, Self.normalizedFolderKey(forPath: last2D3D) == oldKey {
            lastConvert2DTo3DFolderPath = newPath
        }
        if recentWorkspaceFolderPaths.contains(where: { Self.normalizedFolderKey(forPath: $0) == oldKey }) {
            recentWorkspaceFolderPaths = recentWorkspaceFolderPaths.map {
                Self.normalizedFolderKey(forPath: $0) == oldKey ? newPath : $0
            }
        }
        if let existing = workspaceFolderModes[oldKey] ?? workspaceFolderModes[oldPath] {
            var map = workspaceFolderModes
            map.removeValue(forKey: oldKey)
            map.removeValue(forKey: oldPath)
            map[newKey] = existing
            workspaceFolderModes = map
        }
    }

    private init() {
        if let saved = UserDefaults.standard.object(forKey: "VS.depthModelEngine") as? Int,
           StudioDepthEngine(rawValue: saved) != nil {
            self.depthModelEngineRaw = saved
        } else {
            // 初回起動時はシリーズ他アプリに既に導入済みの高精度エンジンがあれば優先選択する
            let priorityOrder: [StudioDepthEngine] = [
                .depthPro2Large, .depthPro2Base, .moge2ViTL, .depthPro,
                .depthAnythingV3Mono, .depthAnythingV2Large, .moge2ViTB,
                .depthPro2Small, .depthAnythingV2Small
            ]
            let detected = priorityOrder.first { $0.isInstalled(preferredAppFolder: "ViewStereo") }
            self.depthModelEngineRaw = (detected ?? .depthAnythingV2Small).rawValue
        }
    }
}
