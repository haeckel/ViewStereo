import Foundation
import CryptoKit

/// Lightroom 的な一元管理ライブラリ（~/Pictures/ViewStereo Library.vslib）を管理するマネージャー
final class ViewStereoLibraryManager: @unchecked Sendable {
    static let shared = ViewStereoLibraryManager()

    private let lock = NSLock()
    private let manifestFilename = "library_manifest.json"

    private struct LibraryManifest: Codable {
        var version: Int = 1
        var updatedAt: Date
        var folders: [String: String] // [folderHash: standardizedFolderPath]
    }

    private init() {}

    /// 一元管理ライブラリを使用するか（未設定時は true）
    var useCentralLibrary: Bool {
        get {
            if UserDefaults.standard.object(forKey: "VS.useCentralLibrary") == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: "VS.useCentralLibrary")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "VS.useCentralLibrary")
        }
    }

    /// ライブラリのルート URL（デフォルト: ~/Pictures/ViewStereo Library.vslib）
    var libraryRootURL: URL {
        get {
            if let customPath = UserDefaults.standard.string(forKey: "VS.libraryURLPath"),
               !customPath.isEmpty {
                return URL(fileURLWithPath: customPath, isDirectory: true).standardizedFileURL
            }
            let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
            return pictures.appendingPathComponent("ViewStereo Library.vslib", isDirectory: true).standardizedFileURL
        }
        set {
            UserDefaults.standard.set(newValue.standardizedFileURL.path, forKey: "VS.libraryURLPath")
        }
    }

    func folderHash(for folderURL: URL) -> String {
        let normalizedPath = folderURL.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        let digest = SHA256.hash(data: Data(normalizedPath.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func itemHash(for relKey: String) -> String {
        let normalized = relKey.precomposedStringWithCanonicalMapping
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func settingsDirectory(for folderURL: URL) -> URL {
        libraryRootURL
            .appendingPathComponent("Settings", isDirectory: true)
            .appendingPathComponent(folderHash(for: folderURL), isDirectory: true)
    }

    func settingsFileURL(for folderURL: URL) -> URL {
        settingsDirectory(for: folderURL)
            .appendingPathComponent(WorkspaceFolderSettingsStore.filename, isDirectory: false)
    }

    func migratedSettingsFileURL(for folderURL: URL) -> URL {
        settingsDirectory(for: folderURL)
            .appendingPathComponent("ViewStereo_Settings.migrated.json", isDirectory: false)
    }

    func settingsItemsDirectory(for folderURL: URL) -> URL {
        settingsDirectory(for: folderURL)
            .appendingPathComponent("items", isDirectory: true)
    }

    func itemSettingsFileURL(for relKey: String, in folderURL: URL) -> URL {
        settingsItemsDirectory(for: folderURL)
            .appendingPathComponent("\(itemHash(for: relKey)).json", isDirectory: false)
    }

    func previewsRootURL() -> URL {
        libraryRootURL.appendingPathComponent("Previews", isDirectory: true)
    }

    func previewsDirectory(for folderURL: URL) -> URL {
        previewsRootURL().appendingPathComponent(folderHash(for: folderURL), isDirectory: true)
    }

    func ensureLibraryStructure() {
        let fm = FileManager.default
        let root = libraryRootURL
        let settings = root.appendingPathComponent("Settings", isDirectory: true)
        let previews = previewsRootURL()
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        try? fm.createDirectory(at: settings, withIntermediateDirectories: true)
        try? fm.createDirectory(at: previews, withIntermediateDirectories: true)
    }

    /// フォルダのアクセス履歴を library_manifest.json に記録する
    func recordFolderAccess(_ folderURL: URL) {
        let stdPath = folderURL.standardizedFileURL.path
        let hash = folderHash(for: folderURL)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }

            self.ensureLibraryStructure()
            let manifestURL = self.libraryRootURL.appendingPathComponent(self.manifestFilename, isDirectory: false)
            var manifest = LibraryManifest(version: 1, updatedAt: Date(), folders: [:])
            if let data = try? Data(contentsOf: manifestURL) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                if let existing = try? decoder.decode(LibraryManifest.self, from: data) {
                    manifest = existing
                }
            }
            if manifest.folders[hash] == stdPath {
                return
            }
            manifest.folders[hash] = stdPath
            manifest.updatedAt = Date()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            if let out = try? encoder.encode(manifest) {
                try? out.write(to: manifestURL, options: [.atomic])
            }
        }
    }

    /// Phase 2（リンク切れ防止）向け：ファイルサイズ＋先頭64KB・末尾64KBの高速指紋
    static func fastFingerprint(for fileURL: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? UInt64 else {
            return nil
        }

        let chunkSize = 64 * 1024
        var hasher = SHA256()
        var sizeLE = size.littleEndian
        withUnsafeBytes(of: &sizeLE) { hasher.update(bufferPointer: $0) }

        if let head = try? handle.read(upToCount: chunkSize) {
            hasher.update(data: head)
        }
        if size > UInt64(chunkSize) {
            let tailOffset = size - UInt64(chunkSize)
            if (try? handle.seek(toOffset: tailOffset)) != nil,
               let tail = try? handle.read(upToCount: chunkSize) {
                hasher.update(data: tail)
            }
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
