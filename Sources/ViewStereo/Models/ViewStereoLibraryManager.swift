import Foundation
import CryptoKit

/// ライブラリに登録・保存されているフォルダ1件分のメタ情報
struct LibraryFolderEntry: Identifiable, Sendable, Equatable {
    var id: String { hash }
    let hash: String
    let path: String?
    let displayName: String
    let exists: Bool
    let isOrphan: Bool
    let itemCount: Int
    let settingsBytes: Int64
    let previewBytes: Int64
    let updatedAt: Date?

    var totalBytes: Int64 { settingsBytes + previewBytes }
}

/// ライブラリ全体のストレージ使用状況サマリー
struct LibraryStorageSummary: Sendable, Equatable {
    let totalFolders: Int
    let missingFolders: Int
    let orphanFolders: Int
    let totalItems: Int
    let settingsBytes: Int64
    let previewBytes: Int64

    var totalBytes: Int64 { settingsBytes + previewBytes }
}

/// 自動再接続の成立結果
struct LibraryAutoReconnectResult: Sendable, Equatable {
    enum Method: String, Sendable {
        case bookmark
        case fingerprint
    }
    let method: Method
    let oldPath: String
    let newPath: String
    let matchedCount: Int
}

/// Lightroom 的な一元管理ライブラリ（~/Pictures/ViewStereo Library.vslib）を管理するマネージャー
final class ViewStereoLibraryManager: @unchecked Sendable {
    static let shared = ViewStereoLibraryManager()

    private let lock = NSLock()
    private let manifestFilename = "library_manifest.json"

    private struct FolderMetadataRecord: Codable {
        var path: String
        var bookmarkBase64: String?
        var sampleFingerprints: [String]?
        var workspaceModeRaw: String? = nil
        var updatedAt: Date?
    }

    private struct LibraryManifest: Codable {
        var version: Int = 2
        var updatedAt: Date
        var folders: [String: String] // [folderHash: standardizedFolderPath]
        var folderMeta: [String: FolderMetadataRecord]? = nil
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

    /// デフォルトのライブラリルート URL（~/Pictures/ViewStereo Library.vslib）
    var defaultLibraryRootURL: URL {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
        return pictures.appendingPathComponent("ViewStereo Library.vslib", isDirectory: true).standardizedFileURL
    }

    /// ライブラリのルート URL（デフォルト: ~/Pictures/ViewStereo Library.vslib）
    var libraryRootURL: URL {
        get {
            if let customPath = UserDefaults.standard.string(forKey: "VS.libraryURLPath"),
               !customPath.isEmpty {
                return URL(fileURLWithPath: customPath, isDirectory: true).standardizedFileURL
            }
            return defaultLibraryRootURL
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

    func settingsRootURL() -> URL {
        libraryRootURL.appendingPathComponent("Settings", isDirectory: true)
    }

    func settingsDirectory(for folderURL: URL) -> URL {
        settingsRootURL().appendingPathComponent(folderHash(for: folderURL), isDirectory: true)
    }

    func settingsDirectory(forHash hash: String) -> URL {
        settingsRootURL().appendingPathComponent(hash, isDirectory: true)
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

    func settingsAutoDirectory(for folderURL: URL) -> URL {
        settingsDirectory(for: folderURL)
            .appendingPathComponent("auto", isDirectory: true)
    }

    func itemAutoSettingsFileURL(for relKey: String, in folderURL: URL) -> URL {
        settingsAutoDirectory(for: folderURL)
            .appendingPathComponent("\(itemHash(for: relKey)).json", isDirectory: false)
    }

    func previewsRootURL() -> URL {
        libraryRootURL.appendingPathComponent("Previews", isDirectory: true)
    }

    func previewsDirectory(for folderURL: URL) -> URL {
        previewsRootURL().appendingPathComponent(folderHash(for: folderURL), isDirectory: true)
    }

    func previewsDirectory(forHash hash: String) -> URL {
        previewsRootURL().appendingPathComponent(hash, isDirectory: true)
    }

    /// View-Master リール展開キャッシュのルートディレクトリ（元フォルダを汚さず管理）
    func viewMasterCacheRootURL() -> URL {
        if useCentralLibrary {
            return libraryRootURL.appendingPathComponent("ViewMasterCache", isDirectory: true)
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches
            .appendingPathComponent("ViewStereo", isDirectory: true)
            .appendingPathComponent("ViewMasterCache", isDirectory: true)
    }

    func ensureLibraryStructure() {
        ensureLibraryStructure(at: libraryRootURL)
    }

    private func ensureLibraryStructure(at root: URL) {
        let fm = FileManager.default
        let settings = root.appendingPathComponent("Settings", isDirectory: true)
        let previews = root.appendingPathComponent("Previews", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        try? fm.createDirectory(at: settings, withIntermediateDirectories: true)
        try? fm.createDirectory(at: previews, withIntermediateDirectories: true)
    }

    // MARK: - Manifest I/O (Lock Protected)

    private func readManifestLocked() -> LibraryManifest {
        let manifestURL = libraryRootURL.appendingPathComponent(manifestFilename, isDirectory: false)
        if let data = try? Data(contentsOf: manifestURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let existing = try? decoder.decode(LibraryManifest.self, from: data) {
                return existing
            }
        }
        return LibraryManifest(version: 1, updatedAt: Date(), folders: [:])
    }

    private func writeManifestLocked(_ manifest: LibraryManifest) {
        ensureLibraryStructure()
        let manifestURL = libraryRootURL.appendingPathComponent(manifestFilename, isDirectory: false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let out = try? encoder.encode(manifest) {
            try? out.write(to: manifestURL, options: [.atomic])
        }
    }

    /// フォルダのアクセス履歴（パス・macOS Bookmark・代表指紋）を library_manifest.json に記録する
    func recordFolderAccess(_ folderURL: URL) {
        let stdURL = folderURL.standardizedFileURL
        let stdPath = stdURL.path
        let hash = folderHash(for: stdURL)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }

            // 先にロック外で Bookmark と代表指紋（未記録時のみ必要な可能性）を準備
            self.lock.lock()
            let currentManifest = self.readManifestLocked()
            let existingMeta = currentManifest.folderMeta?[hash]
            let needsBookmark = (existingMeta?.bookmarkBase64 == nil)
            let needsSamples = (existingMeta?.sampleFingerprints?.isEmpty ?? true)
            let pathChanged = (currentManifest.folders[hash] != stdPath)
            self.lock.unlock()

            if !pathChanged && !needsBookmark && !needsSamples {
                return
            }

            let bookmarkB64: String? = (needsBookmark || pathChanged)
                ? (try? stdURL.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil).base64EncodedString())
                : existingMeta?.bookmarkBase64

            let samples: [String]? = needsSamples
                ? Self.collectSampleFingerprints(in: stdURL, limit: 8)
                : existingMeta?.sampleFingerprints

            self.lock.lock()
            defer { self.lock.unlock() }

            var manifest = self.readManifestLocked()
            manifest.folders[hash] = stdPath
            var metaMap = manifest.folderMeta ?? [:]
            var record = metaMap[hash] ?? FolderMetadataRecord(path: stdPath, bookmarkBase64: nil, sampleFingerprints: nil, workspaceModeRaw: nil, updatedAt: Date())
            record.path = stdPath
            if let b64 = bookmarkB64 {
                record.bookmarkBase64 = b64
            }
            if let s = samples, !s.isEmpty {
                record.sampleFingerprints = s
            }
            record.updatedAt = Date()
            metaMap[hash] = record
            manifest.folderMeta = metaMap
            manifest.updatedAt = Date()
            self.writeManifestLocked(manifest)
        }
    }

    /// ライブラリマニフェストに記録されたフォルダ別の最終処理モードを取得する
    func savedWorkspaceMode(for folderURL: URL) -> ViewStereoWorkspaceMode? {
        guard useCentralLibrary else { return nil }
        let hash = folderHash(for: folderURL)
        lock.lock()
        defer { lock.unlock() }
        let manifest = readManifestLocked()
        guard let raw = manifest.folderMeta?[hash]?.workspaceModeRaw else { return nil }
        return ViewStereoWorkspaceMode(rawValue: raw)
    }

    /// フォルダ別の最終処理モードをライブラリマニフェストへ永続化する
    func setWorkspaceMode(_ mode: ViewStereoWorkspaceMode, for folderURL: URL) {
        guard useCentralLibrary else { return }
        let stdURL = folderURL.standardizedFileURL
        let stdPath = stdURL.path
        let hash = folderHash(for: stdURL)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            var manifest = self.readManifestLocked()
            manifest.folders[hash] = stdPath
            var metaMap = manifest.folderMeta ?? [:]
            var record = metaMap[hash] ?? FolderMetadataRecord(
                path: stdPath,
                bookmarkBase64: nil,
                sampleFingerprints: nil,
                workspaceModeRaw: nil,
                updatedAt: Date()
            )
            guard record.workspaceModeRaw != mode.rawValue else { return }
            record.path = stdPath
            record.workspaceModeRaw = mode.rawValue
            record.updatedAt = Date()
            metaMap[hash] = record
            manifest.folderMeta = metaMap
            manifest.updatedAt = Date()
            self.writeManifestLocked(manifest)
        }
    }

    // MARK: - Library Management & Inspection

    private func directoryStats(at url: URL) -> (bytes: Int64, latestModification: Date?) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return (0, nil) }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (0, nil)
        }
        var total: Int64 = 0
        var latest: Date? = nil
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                  vals.isRegularFile == true else {
                continue
            }
            if let size = vals.fileSize {
                total += Int64(size)
            }
            if let mod = vals.contentModificationDate {
                if latest == nil || mod > latest! {
                    latest = mod
                }
            }
        }
        return (total, latest)
    }

    private func countItemJSONs(in settingsDir: URL) -> Int {
        var uniqueNames = Set<String>()
        for sub in ["items", "auto"] {
            let subDir = settingsDir.appendingPathComponent(sub, isDirectory: true)
            if let contents = try? FileManager.default.contentsOfDirectory(
                at: subDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                for url in contents where url.pathExtension.lowercased() == "json" {
                    uniqueNames.insert(url.lastPathComponent)
                }
            }
        }
        return uniqueNames.count
    }

    /// 登録フォルダおよび孤立ディレクトリの一覧を取得する
    func listRegisteredFolders() -> [LibraryFolderEntry] {
        lock.lock()
        let manifest = readManifestLocked()
        let settingsRoot = settingsRootURL()
        let previewsRoot = previewsRootURL()
        lock.unlock()

        let fm = FileManager.default
        var seenHashes = Set<String>()
        var entries: [LibraryFolderEntry] = []

        for (hash, path) in manifest.folders {
            seenHashes.insert(hash)
            let sDir = settingsRoot.appendingPathComponent(hash, isDirectory: true)
            let pDir = previewsRoot.appendingPathComponent(hash, isDirectory: true)
            let (sBytes, sDate) = directoryStats(at: sDir)
            let (pBytes, pDate) = directoryStats(at: pDir)
            let itemCount = countItemJSONs(in: sDir)
            let exists = fm.fileExists(atPath: path)
            let name = URL(fileURLWithPath: path).lastPathComponent
            let latest = [sDate, pDate].compactMap { $0 }.max()

            entries.append(LibraryFolderEntry(
                hash: hash,
                path: path,
                displayName: name.isEmpty ? path : name,
                exists: exists,
                isOrphan: false,
                itemCount: itemCount,
                settingsBytes: sBytes,
                previewBytes: pBytes,
                updatedAt: latest
            ))
        }

        // Settings / Previews 内に存在するが manifest に未登録の孤立ディレクトリ（オーファン）を検出
        var orphanHashes = Set<String>()
        for root in [settingsRoot, previewsRoot] {
            if let dirs = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) {
                for dir in dirs {
                    let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    let name = dir.lastPathComponent
                    if isDir && !seenHashes.contains(name) {
                        orphanHashes.insert(name)
                    }
                }
            }
        }

        for hash in orphanHashes {
            let sDir = settingsRoot.appendingPathComponent(hash, isDirectory: true)
            let pDir = previewsRoot.appendingPathComponent(hash, isDirectory: true)
            let (sBytes, sDate) = directoryStats(at: sDir)
            let (pBytes, pDate) = directoryStats(at: pDir)
            let itemCount = countItemJSONs(in: sDir)
            let latest = [sDate, pDate].compactMap { $0 }.max()

            entries.append(LibraryFolderEntry(
                hash: hash,
                path: nil,
                displayName: String(hash.prefix(12)) + "...",
                exists: false,
                isOrphan: true,
                itemCount: itemCount,
                settingsBytes: sBytes,
                previewBytes: pBytes,
                updatedAt: latest
            ))
        }

        // リンク切れ・孤立データを先頭に、以降は更新日時の新しい順
        return entries.sorted { a, b in
            let aIssue = !a.exists || a.isOrphan
            let bIssue = !b.exists || b.isOrphan
            if aIssue != bIssue { return aIssue && !bIssue }
            if a.isOrphan != b.isOrphan { return !a.isOrphan && b.isOrphan }
            let dA = a.updatedAt ?? .distantPast
            let dB = b.updatedAt ?? .distantPast
            if dA != dB { return dA > dB }
            return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        }
    }

    /// ライブラリ全体のストレージ使用状況サマリーを取得する
    func computeStorageSummary(from entries: [LibraryFolderEntry]? = nil) -> LibraryStorageSummary {
        let list = entries ?? listRegisteredFolders()
        var missing = 0
        var orphans = 0
        var items = 0
        var sBytes: Int64 = 0
        var pBytes: Int64 = 0

        for e in list {
            if e.isOrphan {
                orphans += 1
            } else if !e.exists {
                missing += 1
            }
            items += e.itemCount
            sBytes += e.settingsBytes
            pBytes += e.previewBytes
        }

        return LibraryStorageSummary(
            totalFolders: list.filter { !$0.isOrphan }.count,
            missingFolders: missing,
            orphanFolders: orphans,
            totalItems: items,
            settingsBytes: sBytes,
            previewBytes: pBytes
        )
    }

    /// 指定ハッシュのライブラリ内データ（Settings / Previews / manifest）を削除する（元画像フォルダには触れない）
    func removeFolderData(hash: String) {
        lock.lock()
        defer { lock.unlock() }

        let fm = FileManager.default
        let sDir = settingsDirectory(forHash: hash)
        let pDir = previewsDirectory(forHash: hash)
        try? fm.removeItem(at: sDir)
        try? fm.removeItem(at: pDir)

        var manifest = readManifestLocked()
        let removedFolder = manifest.folders.removeValue(forKey: hash) != nil
        let removedMeta = manifest.folderMeta?.removeValue(forKey: hash) != nil
        if removedFolder || removedMeta {
            manifest.updatedAt = Date()
            writeManifestLocked(manifest)
        }
    }

    /// リンク切れ（元フォルダが存在しない）フォルダのライブラリデータを一括削除する
    @discardableResult
    func cleanupMissingFolders() -> Int {
        let entries = listRegisteredFolders().filter { !$0.isOrphan && !$0.exists }
        for e in entries {
            removeFolderData(hash: e.hash)
        }
        return entries.count
    }

    /// マニフェスト未登録の孤立ディレクトリ（オーファン）を一括削除する
    @discardableResult
    func cleanupOrphanFolders() -> Int {
        let entries = listRegisteredFolders().filter { $0.isOrphan }
        for e in entries {
            removeFolderData(hash: e.hash)
        }
        return entries.count
    }

    /// リンク切れフォルダを新しいフォルダパスへ再接続（設定とプレビューキャッシュを移行）する
    @discardableResult
    func reconnectFolder(oldHash: String, to newFolderURL: URL) throws -> (newHash: String, oldPath: String?, newPath: String) {
        lock.lock()
        defer { lock.unlock() }
        return try reconnectFolderLocked(oldHash: oldHash, to: newFolderURL)
    }

    private func reconnectFolderLocked(oldHash: String, to newFolderURL: URL) throws -> (newHash: String, oldPath: String?, newPath: String) {
        let stdNew = newFolderURL.standardizedFileURL
        let newPath = stdNew.path
        let newHash = folderHash(for: stdNew)

        var manifest = readManifestLocked()
        let oldPath = manifest.folders[oldHash]
        let oldMeta = manifest.folderMeta?[oldHash]

        if oldHash == newHash {
            manifest.folders[newHash] = newPath
            var metaMap = manifest.folderMeta ?? [:]
            var rec = metaMap[newHash] ?? FolderMetadataRecord(path: newPath, bookmarkBase64: nil, sampleFingerprints: nil, updatedAt: Date())
            rec.path = newPath
            rec.bookmarkBase64 = (try? stdNew.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil).base64EncodedString()) ?? rec.bookmarkBase64
            rec.updatedAt = Date()
            metaMap[newHash] = rec
            manifest.folderMeta = metaMap
            manifest.updatedAt = Date()
            writeManifestLocked(manifest)
            return (newHash, oldPath, newPath)
        }

        let fm = FileManager.default
        let oldSettings = settingsDirectory(forHash: oldHash)
        let newSettings = settingsDirectory(forHash: newHash)
        if fm.fileExists(atPath: oldSettings.path) {
            if !fm.fileExists(atPath: newSettings.path) {
                try fm.createDirectory(at: newSettings.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: oldSettings, to: newSettings)
            } else {
                // 既に新ハッシュ先に設定が存在する場合は未存在アイテムのみマージして旧ディレクトリを削除
                for sub in ["items", "auto"] {
                    let oldSubDir = oldSettings.appendingPathComponent(sub, isDirectory: true)
                    let newSubDir = newSettings.appendingPathComponent(sub, isDirectory: true)
                    if fm.fileExists(atPath: oldSubDir.path) {
                        try fm.createDirectory(at: newSubDir, withIntermediateDirectories: true)
                        if let files = try? fm.contentsOfDirectory(at: oldSubDir, includingPropertiesForKeys: nil) {
                            for file in files {
                                let dst = newSubDir.appendingPathComponent(file.lastPathComponent)
                                if !fm.fileExists(atPath: dst.path) {
                                    try? fm.copyItem(at: file, to: dst)
                                }
                            }
                        }
                    }
                }
                try? fm.removeItem(at: oldSettings)
            }
        }

        let oldPreviews = previewsDirectory(forHash: oldHash)
        let newPreviews = previewsDirectory(forHash: newHash)
        if fm.fileExists(atPath: oldPreviews.path) {
            if !fm.fileExists(atPath: newPreviews.path) {
                try fm.createDirectory(at: newPreviews.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: oldPreviews, to: newPreviews)
            } else {
                if let files = try? fm.contentsOfDirectory(at: oldPreviews, includingPropertiesForKeys: nil) {
                    for file in files {
                        let dst = newPreviews.appendingPathComponent(file.lastPathComponent)
                        if !fm.fileExists(atPath: dst.path) {
                            try? fm.copyItem(at: file, to: dst)
                        }
                    }
                }
                try? fm.removeItem(at: oldPreviews)
            }
        }

        manifest.folders.removeValue(forKey: oldHash)
        manifest.folderMeta?.removeValue(forKey: oldHash)
        manifest.folders[newHash] = newPath

        var metaMap = manifest.folderMeta ?? [:]
        let newBookmark = try? stdNew.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil).base64EncodedString()
        metaMap[newHash] = FolderMetadataRecord(
            path: newPath,
            bookmarkBase64: newBookmark ?? oldMeta?.bookmarkBase64,
            sampleFingerprints: oldMeta?.sampleFingerprints,
            updatedAt: Date()
        )
        manifest.folderMeta = metaMap
        manifest.updatedAt = Date()
        writeManifestLocked(manifest)

        return (newHash, oldPath, newPath)
    }

    /// 新しく開いたフォルダに対して、Bookmark → fastFingerprint の順でリンク切れ旧フォルダからの自動再接続を試みる
    func attemptAutoReconnectIfNeeded(for newFolderURL: URL) -> LibraryAutoReconnectResult? {
        guard useCentralLibrary else { return nil }
        let stdNew = newFolderURL.standardizedFileURL
        let fm = FileManager.default

        // 既に新パス側に設定が存在するか、元フォルダ直下に ViewStereo_Settings.json / ViewStereo_AutoSettings.json がある場合は再接続不要
        for existingDir in [settingsItemsDirectory(for: stdNew), settingsAutoDirectory(for: stdNew)] {
            if let existingFiles = try? fm.contentsOfDirectory(at: existingDir, includingPropertiesForKeys: nil),
               existingFiles.contains(where: { $0.pathExtension.lowercased() == "json" }) {
                return nil
            }
        }
        if fm.fileExists(atPath: WorkspaceFolderSettingsStore.legacyFileURL(in: stdNew).path) ||
           fm.fileExists(atPath: WorkspaceFolderSettingsStore.legacyAutoFileURL(in: stdNew).path) {
            return nil
        }

        lock.lock()
        let manifest = readManifestLocked()
        lock.unlock()

        let missingCandidates = manifest.folders.filter { !fm.fileExists(atPath: $0.value) }
        if missingCandidates.isEmpty {
            return nil
        }

        // 第1段: macOS Bookmark 解決（同一ボリューム内での移動・リネームをゼロクリック追跡）
        for (oldHash, oldPath) in missingCandidates {
            guard let b64 = manifest.folderMeta?[oldHash]?.bookmarkBase64,
                  let data = Data(base64Encoded: b64) else {
                continue
            }
            var isStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: data,
                options: [.withoutUI, .withoutMounting],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ), resolved.standardizedFileURL == stdNew {
                if let _ = try? reconnectFolder(oldHash: oldHash, to: stdNew) {
                    return LibraryAutoReconnectResult(
                        method: .bookmark,
                        oldPath: oldPath,
                        newPath: stdNew.path,
                        matchedCount: 1
                    )
                }
            }
        }

        // 第2段: fastFingerprint 照合（別ドライブへのコピーやフォルダ再作成にも対応）
        let newSamples = Set(Self.collectSampleFingerprints(in: stdNew, limit: 10))
        guard !newSamples.isEmpty else { return nil }

        var bestMatch: (hash: String, oldPath: String, count: Int, ratio: Double)? = nil

        for (oldHash, oldPath) in missingCandidates {
            var savedSet = Set(manifest.folderMeta?[oldHash]?.sampleFingerprints ?? [])
            if savedSet.isEmpty {
                savedSet = collectRecordedFingerprints(forHash: oldHash)
            }
            guard !savedSet.isEmpty else { continue }

            let matchCount = newSamples.intersection(savedSet).count
            let denom = max(1, min(newSamples.count, savedSet.count))
            let ratio = Double(matchCount) / Double(denom)

            let minRequired = (newSamples.count == 1) ? 1 : 2
            if matchCount >= minRequired && ratio >= 0.5 {
                if bestMatch == nil || matchCount > bestMatch!.count || (matchCount == bestMatch!.count && ratio > bestMatch!.ratio) {
                    bestMatch = (oldHash, oldPath, matchCount, ratio)
                }
            }
        }

        if let best = bestMatch,
           let _ = try? reconnectFolder(oldHash: best.hash, to: stdNew) {
            return LibraryAutoReconnectResult(
                method: .fingerprint,
                oldPath: best.oldPath,
                newPath: stdNew.path,
                matchedCount: best.count
            )
        }

        return nil
    }

    private func collectRecordedFingerprints(forHash hash: String) -> Set<String> {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var result = Set<String>()
        let baseDir = settingsDirectory(forHash: hash)

        let itemsDir = baseDir.appendingPathComponent("items", isDirectory: true)
        if let files = try? FileManager.default.contentsOfDirectory(
            at: itemsDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for file in files.prefix(30) where file.pathExtension.lowercased() == "json" {
                if let data = try? Data(contentsOf: file),
                   let rec = try? decoder.decode(LibraryItemRecord.self, from: data),
                   let fp = rec.fingerprint, !fp.isEmpty {
                    result.insert(fp)
                }
            }
        }

        if result.count < 10 {
            let autoDir = baseDir.appendingPathComponent("auto", isDirectory: true)
            if let files = try? FileManager.default.contentsOfDirectory(
                at: autoDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                for file in files.prefix(30) where file.pathExtension.lowercased() == "json" {
                    if let data = try? Data(contentsOf: file),
                       let rec = try? decoder.decode(LibraryAutoItemRecord.self, from: data),
                       let fp = rec.fingerprint, !fp.isEmpty {
                        result.insert(fp)
                    }
                }
            }
        }
        return result
    }

    private static var supportedImageExtensions: Set<String> {
        WorkspaceScanner.supportedImageExtensions
    }

    private static func collectSampleFingerprints(in folderURL: URL, limit: Int) -> [String] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }
        var fps: [String] = []
        for case let fileURL as URL in enumerator {
            if fileURL.lastPathComponent == "ViewStereo_Output" || fileURL.lastPathComponent == "ViewMaster_Extracted" {
                enumerator.skipDescendants()
                continue
            }
            let ext = fileURL.pathExtension.lowercased()
            guard supportedImageExtensions.contains(ext) else { continue }
            if let fp = fastFingerprint(for: fileURL) {
                fps.append(fp)
                if fps.count >= limit {
                    break
                }
            }
        }
        return fps
    }

    // MARK: - Settings-Only Lightweight Backup & Restore

    /// Previews を除外し、Settings と library_manifest.json だけを ZIP バックアップとして書き出す
    @discardableResult
    func exportSettingsBackupZip(to destinationZipURL: URL) throws -> (folderCount: Int, itemCount: Int) {
        lock.lock()
        ensureLibraryStructure()
        let manifest = readManifestLocked()
        let settingsRoot = settingsRootURL()
        let manifestFile = libraryRootURL.appendingPathComponent(manifestFilename)
        lock.unlock()

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ViewStereoBackup-\(UUID().uuidString)", isDirectory: true)
        let stageDir = tempDir.appendingPathComponent("ViewStereo_Settings_Backup", isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }

        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: manifestFile.path) {
            try fm.copyItem(at: manifestFile, to: stageDir.appendingPathComponent(manifestFilename))
        }
        let stageSettings = stageDir.appendingPathComponent("Settings", isDirectory: true)
        if fm.fileExists(atPath: settingsRoot.path) {
            try fm.copyItem(at: settingsRoot, to: stageSettings)
        } else {
            try fm.createDirectory(at: stageSettings, withIntermediateDirectories: true)
        }

        if fm.fileExists(atPath: destinationZipURL.path) {
            try fm.removeItem(at: destinationZipURL)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", stageDir.path, destinationZipURL.path]
        try proc.run()
        proc.waitUntilExit()

        guard proc.terminationStatus == 0 else {
            throw NSError(
                domain: "ViewStereoLibrary",
                code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "Failed to create settings backup archive (exit code \(proc.terminationStatus))."]
            )
        }

        let summary = computeStorageSummary()
        return (max(manifest.folders.count, summary.totalFolders), summary.totalItems)
    }

    /// 設定のみの ZIP バックアップを展開し、現在のライブラリへマージ復元する
    @discardableResult
    func restoreSettingsBackupZip(from zipURL: URL) throws -> (restoredFolders: Int, restoredItems: Int) {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ViewStereoRestore-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-x", "-k", zipURL.path, tempDir.path]
        try proc.run()
        proc.waitUntilExit()

        guard proc.terminationStatus == 0 else {
            throw NSError(
                domain: "ViewStereoLibrary",
                code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "Failed to extract backup archive (exit code \(proc.terminationStatus))."]
            )
        }

        // ルートまたは 1 階層下のサブフォルダから Settings / library_manifest.json を探す
        var sourceRoot = tempDir
        if !fm.fileExists(atPath: tempDir.appendingPathComponent("Settings").path),
           let children = try? fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for child in children {
                if fm.fileExists(atPath: child.appendingPathComponent("Settings").path) ||
                   fm.fileExists(atPath: child.appendingPathComponent(manifestFilename).path) {
                    sourceRoot = child
                    break
                }
            }
        }

        let srcSettings = sourceRoot.appendingPathComponent("Settings", isDirectory: true)
        let srcManifestURL = sourceRoot.appendingPathComponent(manifestFilename)
        guard fm.fileExists(atPath: srcSettings.path) || fm.fileExists(atPath: srcManifestURL.path) else {
            throw NSError(
                domain: "ViewStereoLibrary",
                code: 422,
                userInfo: [NSLocalizedDescriptionKey: "The selected archive does not contain valid ViewStereo settings."]
            )
        }

        lock.lock()
        defer { lock.unlock() }

        ensureLibraryStructure()
        var currentManifest = readManifestLocked()

        // マニフェストのマージ
        if let data = try? Data(contentsOf: srcManifestURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let backupManifest = try? decoder.decode(LibraryManifest.self, from: data) {
                for (hash, path) in backupManifest.folders where currentManifest.folders[hash] == nil {
                    currentManifest.folders[hash] = path
                }
                if let backupMeta = backupManifest.folderMeta {
                    var mergedMeta = currentManifest.folderMeta ?? [:]
                    for (hash, rec) in backupMeta where mergedMeta[hash] == nil {
                        mergedMeta[hash] = rec
                    }
                    currentManifest.folderMeta = mergedMeta
                }
            }
        }

        var restoredFolders = 0
        var restoredItems = 0
        let dstSettings = settingsRootURL()

        if let folderDirs = try? fm.contentsOfDirectory(at: srcSettings, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for srcDir in folderDirs {
                let isDir = (try? srcDir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }
                let hash = srcDir.lastPathComponent
                let dstDir = dstSettings.appendingPathComponent(hash, isDirectory: true)
                let srcItemsDir = srcDir.appendingPathComponent("items", isDirectory: true)
                let dstItemsDir = dstDir.appendingPathComponent("items", isDirectory: true)
                try fm.createDirectory(at: dstItemsDir, withIntermediateDirectories: true)

                var folderTouched = false
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601

                if let files = try? fm.contentsOfDirectory(at: srcItemsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    for srcFile in files where srcFile.pathExtension.lowercased() == "json" {
                        let dstFile = dstItemsDir.appendingPathComponent(srcFile.lastPathComponent)
                        if !fm.fileExists(atPath: dstFile.path) {
                            try? fm.copyItem(at: srcFile, to: dstFile)
                            restoredItems += 1
                            folderTouched = true
                        } else if let srcData = try? Data(contentsOf: srcFile),
                                  let dstData = try? Data(contentsOf: dstFile),
                                  let srcRec = try? decoder.decode(LibraryItemRecord.self, from: srcData),
                                  let dstRec = try? decoder.decode(LibraryItemRecord.self, from: dstData),
                                  srcRec.updatedAt > dstRec.updatedAt {
                            try? fm.removeItem(at: dstFile)
                            try? fm.copyItem(at: srcFile, to: dstFile)
                            restoredItems += 1
                            folderTouched = true
                        }
                    }
                }

                let srcAutoDir = srcDir.appendingPathComponent("auto", isDirectory: true)
                let dstAutoDir = dstDir.appendingPathComponent("auto", isDirectory: true)
                if fm.fileExists(atPath: srcAutoDir.path),
                   let autoFiles = try? fm.contentsOfDirectory(at: srcAutoDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    try fm.createDirectory(at: dstAutoDir, withIntermediateDirectories: true)
                    for srcFile in autoFiles where srcFile.pathExtension.lowercased() == "json" {
                        let dstFile = dstAutoDir.appendingPathComponent(srcFile.lastPathComponent)
                        if !fm.fileExists(atPath: dstFile.path) {
                            try? fm.copyItem(at: srcFile, to: dstFile)
                            restoredItems += 1
                            folderTouched = true
                        } else if let srcData = try? Data(contentsOf: srcFile),
                                  let dstData = try? Data(contentsOf: dstFile),
                                  let srcRec = try? decoder.decode(LibraryAutoItemRecord.self, from: srcData),
                                  let dstRec = try? decoder.decode(LibraryAutoItemRecord.self, from: dstData),
                                  srcRec.updatedAt > dstRec.updatedAt {
                            try? fm.removeItem(at: dstFile)
                            try? fm.copyItem(at: srcFile, to: dstFile)
                            restoredItems += 1
                            folderTouched = true
                        }
                    }
                }
                if folderTouched {
                    restoredFolders += 1
                }
            }
        }

        currentManifest.updatedAt = Date()
        writeManifestLocked(currentManifest)
        return (restoredFolders, restoredItems)
    }

    /// 現在のライブラリを指定先へ移動し、ライブラリ参照先を更新する
    @discardableResult
    func moveLibrary(to destinationURL: URL) throws -> URL {
        lock.lock()
        defer { lock.unlock() }

        let stdDest = destinationURL.standardizedFileURL
        let targetRoot: URL
        if stdDest.pathExtension.lowercased() == "vslib" {
            targetRoot = stdDest
        } else {
            targetRoot = stdDest.appendingPathComponent("ViewStereo Library.vslib", isDirectory: true).standardizedFileURL
        }

        let currentRoot = libraryRootURL.standardizedFileURL
        if targetRoot == currentRoot {
            return currentRoot
        }

        let fm = FileManager.default
        ensureLibraryStructure(at: currentRoot)
        try fm.createDirectory(at: targetRoot.deletingLastPathComponent(), withIntermediateDirectories: true)

        if !fm.fileExists(atPath: targetRoot.path) {
            // コピー後に旧ディレクトリを削除（ボリューム跨ぎでも安全に動作させるため）
            try fm.copyItem(at: currentRoot, to: targetRoot)
            try? fm.removeItem(at: currentRoot)
        } else {
            // 既存の空フォルダまたはマージ先が存在する場合
            ensureLibraryStructure(at: targetRoot)
            for sub in ["Settings", "Previews"] {
                let srcSub = currentRoot.appendingPathComponent(sub, isDirectory: true)
                let dstSub = targetRoot.appendingPathComponent(sub, isDirectory: true)
                if let items = try? fm.contentsOfDirectory(at: srcSub, includingPropertiesForKeys: nil) {
                    for item in items {
                        let dst = dstSub.appendingPathComponent(item.lastPathComponent)
                        if !fm.fileExists(atPath: dst.path) {
                            try? fm.copyItem(at: item, to: dst)
                        }
                    }
                }
            }
            let srcManifest = currentRoot.appendingPathComponent(manifestFilename)
            let dstManifest = targetRoot.appendingPathComponent(manifestFilename)
            if fm.fileExists(atPath: srcManifest.path) && !fm.fileExists(atPath: dstManifest.path) {
                try? fm.copyItem(at: srcManifest, to: dstManifest)
            }
            try? fm.removeItem(at: currentRoot)
        }

        libraryRootURL = targetRoot
        return targetRoot
    }

    /// 別のライブラリフォルダへ切り替える（または新規作成）
    @discardableResult
    func switchLibrary(to selectedURL: URL) -> URL {
        lock.lock()
        defer { lock.unlock() }

        let std = selectedURL.standardizedFileURL
        let targetRoot: URL
        if std.pathExtension.lowercased() == "vslib" {
            targetRoot = std
        } else {
            targetRoot = std.appendingPathComponent("ViewStereo Library.vslib", isDirectory: true).standardizedFileURL
        }
        ensureLibraryStructure(at: targetRoot)
        libraryRootURL = targetRoot
        return targetRoot
    }

    /// ライブラリの保存先をデフォルト（~/Pictures/ViewStereo Library.vslib）に戻す
    @discardableResult
    func resetLibraryLocationToDefault() -> URL {
        lock.lock()
        defer { lock.unlock() }

        UserDefaults.standard.removeObject(forKey: "VS.libraryURLPath")
        let def = defaultLibraryRootURL
        ensureLibraryStructure(at: def)
        return def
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
