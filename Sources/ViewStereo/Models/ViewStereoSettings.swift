import Combine
import Foundation
import StereoStudioCore

/// 設定ウィンドウのタブ識別子
enum ViewStereoSettingsTab: Int, Hashable {
    case general = 0
    case aiModels = 1
    case library = 2
}

/// 実写ステレオ深度マップ（16-bit 深度 / RGB+D / Studio ハンドオフ）のエンジン選択ポリシー
enum StereoDepthEnginePreference: String, CaseIterable, Identifiable, Sendable {
    /// 既定：WAFT-Stereo 導入済みなら優先、未導入または異常検知時は RAFT768 へ自動フォールバック
    case auto = "auto"
    /// WAFT-Stereo を優先（未導入・異常時は安全に RAFT768 へフォールバック）
    case waftStereo = "waft_stereo"
    /// 従来の RAFT768（同梱 2D 光フロー）を常に使用
    case raft = "raft"

    var id: String { rawValue }
}

/// アプリ設定（UI大文字モード・AI深度モデル・メモリ管理等）
final class ViewStereoSettings: ObservableObject {
    static let shared = ViewStereoSettings()
    static let stereoDepthEngineDefaultsKey = "VS.stereoDepthEngine"

    @Published var selectedSettingsTab: ViewStereoSettingsTab = .general

    @Published var stereoDepthEngineRaw: String = UserDefaults.standard.string(forKey: ViewStereoSettings.stereoDepthEngineDefaultsKey) ?? StereoDepthEnginePreference.auto.rawValue {
        didSet {
            UserDefaults.standard.set(stereoDepthEngineRaw, forKey: Self.stereoDepthEngineDefaultsKey)
        }
    }

    var preferredStereoDepthEngine: StereoDepthEnginePreference {
        get { StereoDepthEnginePreference(rawValue: stereoDepthEngineRaw) ?? .auto }
        set { stereoDepthEngineRaw = newValue.rawValue }
    }

    static func currentStereoDepthEnginePreference(defaults: UserDefaults = .standard) -> StereoDepthEnginePreference {
        guard let raw = defaults.string(forKey: stereoDepthEngineDefaultsKey),
              let pref = StereoDepthEnginePreference(rawValue: raw) else {
            return .auto
        }
        return pref
    }

    /// 選択ポリシーとモデル導入状態から WAFT-Stereo 優先実行すべきか決定論的に判定する
    static func resolveShouldPreferWAFTStereo(
        preference: StereoDepthEnginePreference,
        isWAFTInstalled: Bool
    ) -> Bool {
        switch preference {
        case .raft:
            return false
        case .auto, .waftStereo:
            return isWAFTInstalled
        }
    }

    @Published var autoSwapPseudoscopic: Bool = UserDefaults.standard.object(forKey: "VS.autoSwapPseudoscopic") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoSwapPseudoscopic, forKey: "VS.autoSwapPseudoscopic")
        }
    }

    @Published var defaultAutoColorEngineRaw: String = UserDefaults.standard.string(forKey: "VS.defaultAutoColorEngine") ?? StereoAutoColorEngine.raftSpatial.rawValue {
        didSet {
            UserDefaults.standard.set(defaultAutoColorEngineRaw, forKey: "VS.defaultAutoColorEngine")
        }
    }

    var defaultAutoColorEngine: StereoAutoColorEngine {
        get { StereoAutoColorEngine(rawValue: defaultAutoColorEngineRaw) ?? .raftSpatial }
        set { defaultAutoColorEngineRaw = newValue.rawValue }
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

    @Published var preferredColorizerModelRaw: String = UserDefaults.standard.string(forKey: "VS.preferredColorizerModel") ?? StudioAuxiliaryModel.ddColorLarge.rawValue {
        didSet {
            UserDefaults.standard.set(preferredColorizerModelRaw, forKey: "VS.preferredColorizerModel")
        }
    }

    var preferredColorizerModel: StudioAuxiliaryModel {
        get {
            if let model = StudioAuxiliaryModel(rawValue: preferredColorizerModelRaw), model.isColorizerModel {
                return model
            }
            return .ddColorLarge
        }
        set {
            guard newValue.isColorizerModel else { return }
            preferredColorizerModelRaw = newValue.rawValue
        }
    }

    @Published var releaseAIModelsAfterGeneration: Bool = UserDefaults.standard.object(forKey: "VS.releaseAIModelsAfterGeneration") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(releaseAIModelsAfterGeneration, forKey: "VS.releaseAIModelsAfterGeneration")
        }
    }

    /// 言語 AI（XPC Service）のアイドル自動停止秒数（既定 180 秒、0 = 手動のみ）
    @Published var llmIdleUnloadSeconds: Int = {
        if let saved = UserDefaults.standard.object(forKey: "VS.llmIdleUnloadSeconds") as? Int {
            return max(0, saved)
        }
        return 180
    }() {
        didSet {
            let clamped = max(0, llmIdleUnloadSeconds)
            if clamped != llmIdleUnloadSeconds {
                llmIdleUnloadSeconds = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: "VS.llmIdleUnloadSeconds")
        }
    }

    /// 表面 OCR 実行時に自動で AI 構造化（Pass 1）を走らせるか（既定 false = オンデマンド手動／一括実行）
    @Published var llmAutoExtractOnOCR: Bool = UserDefaults.standard.object(forKey: "VS.llmAutoExtractOnOCR") as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(llmAutoExtractOnOCR, forKey: "VS.llmAutoExtractOnOCR")
        }
    }

    /// 書き出し画像（JPEG / PNG / MPO / Separate L/R）へアーカイブメタデータ（IPTC / EXIF）を埋め込むか（既定 true）
    @Published var embedArchivalMetadataOnExport: Bool = UserDefaults.standard.object(forKey: "VS.embedArchivalMetadataOnExport") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(embedArchivalMetadataOnExport, forKey: "VS.embedArchivalMetadataOnExport")
        }
    }

    /// フォルダ一括処理（バッチ書き出し）の前に、未解析カードの表面・裏面 Vision OCR と
    /// Gemma Text Pass 1 構造化抽出をまとめて先行実行し、完了後に Gemma XPC を 1 回だけ終了してから
    /// 深度・整準・書き出しフェーズへ進むか（既定 false = 安全側オフ）
    @Published var batchPreExtractArchivalMetadata: Bool = UserDefaults.standard.object(forKey: "VS.batchPreExtractArchivalMetadata") as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(batchPreExtractArchivalMetadata, forKey: "VS.batchPreExtractArchivalMetadata")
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

    @Published var recentWorkspaceFolderPaths: [String] = UserDefaults.standard.stringArray(forKey: "VS.recentWorkspaceFolderPaths") ?? [] {
        didSet {
            UserDefaults.standard.set(recentWorkspaceFolderPaths, forKey: "VS.recentWorkspaceFolderPaths")
        }
    }

    static func normalizedFolderKey(for url: URL) -> String {
        url.standardizedFileURL.path.precomposedStringWithCanonicalMapping
    }

    static func normalizedFolderKey(forPath path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path.precomposedStringWithCanonicalMapping
    }

    /// フォルダ選択シート（NSOpenPanel）の初期ディレクトリ URL を解決する
    func preferredInitialFolderURL(
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> URL? {
        if let lastPath = lastWorkspaceFolderPath,
           !lastPath.isEmpty,
           fileExists(lastPath) {
            return URL(fileURLWithPath: lastPath, isDirectory: true)
        }
        return nil
    }

    func recordWorkspaceFolder(_ url: URL) {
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
    }

    func migrateWorkspaceFolderPath(from oldPath: String, to newPath: String) {
        let oldKey = Self.normalizedFolderKey(forPath: oldPath)
        if let last = lastWorkspaceFolderPath, Self.normalizedFolderKey(forPath: last) == oldKey {
            lastWorkspaceFolderPath = newPath
        }
        if recentWorkspaceFolderPaths.contains(where: { Self.normalizedFolderKey(forPath: $0) == oldKey }) {
            recentWorkspaceFolderPaths = recentWorkspaceFolderPaths.map {
                Self.normalizedFolderKey(forPath: $0) == oldKey ? newPath : $0
            }
        }
    }

    private init() {
        if let saved = UserDefaults.standard.object(forKey: "VS.depthModelEngine") as? Int,
           StudioDepthEngine(rawValue: saved) != nil {
            self.depthModelEngineRaw = saved
        } else {
            // 初回起動時はシリーズ他アプリに既に導入済みの高精度エンジンがあれば優先選択する
            let priorityOrder: [StudioDepthEngine] = [
                .depthPro2Huge, .depthPro2Large, .depthPro2Base, .moge2ViTL, .depthPro,
                .depthAnythingV3Mono, .depthAnythingV2Large, .moge2ViTB,
                .depthPro2Small, .depthAnythingV2Small
            ]
            let detected = priorityOrder.first { $0.isInstalled(preferredAppFolder: "ViewStereo") }
            self.depthModelEngineRaw = (detected ?? .depthAnythingV2Small).rawValue
        }
    }
}
