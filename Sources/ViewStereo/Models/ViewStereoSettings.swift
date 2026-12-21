import Combine
import Foundation
import StereoStudioCore

/// アプリ設定（UI大文字モード・AI深度モデル・メモリ管理等）
final class ViewStereoSettings: ObservableObject {
    static let shared = ViewStereoSettings()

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

    @Published var lastWorkspaceFolderPath: String? = UserDefaults.standard.string(forKey: "VS.lastWorkspaceFolderPath") {
        didSet {
            UserDefaults.standard.set(lastWorkspaceFolderPath, forKey: "VS.lastWorkspaceFolderPath")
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
        if list.count > 8 {
            list = Array(list.prefix(8))
        }
        recentWorkspaceFolderPaths = list
        if let mode {
            setWorkspaceMode(mode, for: url)
        }
    }

    func migrateWorkspaceFolderPath(from oldPath: String, to newPath: String) {
        let oldKey = Self.normalizedFolderKey(forPath: oldPath)
        let newKey = Self.normalizedFolderKey(forPath: newPath)
        if let last = lastWorkspaceFolderPath, Self.normalizedFolderKey(forPath: last) == oldKey {
            lastWorkspaceFolderPath = newPath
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
