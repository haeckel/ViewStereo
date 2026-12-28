import Foundation

// MARK: - Verso (Card Back) File Pairing Engine

/// 裏面サフィックスのトークン種別（タイブレーク優先度: verso > back > b）
enum VersoTokenKind: Int, Comparable, Sendable {
    case verso = 3
    case back = 2
    case shortB = 1

    static func < (lhs: VersoTokenKind, rhs: VersoTokenKind) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// 前段（裏面分離）の出力結果
struct VersoSeparationResult: Sendable {
    /// 裏面として退避されなかったステレオ候補ファイル配列（元の順序を維持）
    let primaryStereoFiles: [URL]
    /// 表面の正規化ベース名（小文字・NFC） -> 決定論的に選定された裏面候補群（優先度解決済み）
    let autoVersoCandidatesByBaseKey: [String: [VersoCandidate]]
    /// 明示的な front/recto/f/a サフィックスを持つ表面 URL -> その正規化ベース名（小文字・NFC）
    let explicitFrontBaseKeyByURL: [URL: String]

    struct VersoCandidate: Sendable {
        let url: URL
        let tokenKind: VersoTokenKind
        let pathExtensionLowercased: String
    }

    /// 表面ファイルの拡張子を考慮して、決定論的タイブレーク（同一拡張子優先 → verso > back > b → ファイル名昇順）で裏面 URL を 1 件選定する
    func bestVersoURL(forBaseKey baseKey: String, frontExtensionLowercased: String) -> URL? {
        guard let candidates = autoVersoCandidatesByBaseKey[baseKey], !candidates.isEmpty else {
            return nil
        }
        return candidates.min { lhs, rhs in
            let lhsSameExt = (lhs.pathExtensionLowercased == frontExtensionLowercased)
            let rhsSameExt = (rhs.pathExtensionLowercased == frontExtensionLowercased)
            if lhsSameExt != rhsSameExt {
                return lhsSameExt
            }
            if lhs.tokenKind != rhs.tokenKind {
                return lhs.tokenKind > rhs.tokenKind
            }
            return lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent) == .orderedAscending
        }?.url
    }
}

/// 19〜20世紀ステレオカードの裏面（Verso）ファイル自動ペアリング＆手動設定統合エンジン。
///
/// 適用規則（英語標準のみ・大文字小文字無視・セパレータ `_` / `-` / ` `・拡張子違い許容）:
/// 1. 表面無印 + 明示裏面: `<base>.*` + `<base><sep>back.*` / `<base><sep>verso.*`
/// 2. 明示表裏ペア: `<base><sep>front.*` + `<base><sep>back.*`, `<base><sep>recto.*` + `<base><sep>verso.*`
/// 3. L/R 分離 3 ファイル構成: `<base><sep>L.*` + `<base><sep>R.*` + `<base><sep>back.*` / `<base><sep>verso.*`
/// 4. 短縮 1 文字ペア（厳格条件）: `<base><sep>f.*` / `<base><sep>a.*` / `<base>.*` + `<base><sep>b.*`
///    （同一フォルダ内に対応する表面が実在する場合のみ成立）
///
/// 禁止トークン（自動検出対象外）:
/// - `_r` / `-r`（`_R` 右目衝突）
/// - `_v` 単体（版数誤認）
/// - セパレータ直結 1 文字（`0001A` / `0001B`）
/// - 単純連番（`consecutiveLR` 衝突）
/// - 日本語サフィックス（`_裏` / `_ura` 等）
enum VersoPairMatcher {
    private static let separators: [Character] = ["_", "-", " "]

    /// 既存 `WorkspaceScanner.pairImageFiles` と同一の L/R サフィックス（規則 3 の 3 ファイル構成判定用）
    private static let lrSuffixesLowercased: [String] = [
        "_l", "_r",
        "-l", "-r",
        "_left", "_right",
        "-left", "-right",
        " left", " right"
    ]

    /// 正規化キー（小文字・NFC）を生成する
    static func normalizedKey(_ raw: String) -> String {
        raw.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// 相対パスキーの正規化（NFC）
    static func normalizedRelKey(_ relKey: String) -> String {
        relKey.precomposedStringWithCanonicalMapping
    }

    /// ファイル名ステムが裏面トークンを持つ場合、`(baseKey, tokenKind)` を返す。
    /// 禁止トークン（`_r`, `_v`, セパレータ無し 1 文字, 日本語等）は必ず `nil` を返す。
    static func parseVersoSuffix(stem: String) -> (baseKey: String, tokenKind: VersoTokenKind)? {
        let nfcStem = stem.precomposedStringWithCanonicalMapping
        let lower = nfcStem.lowercased()

        let tokenSpecs: [(suffix: String, kind: VersoTokenKind)] = [
            ("verso", .verso),
            ("back", .back),
            ("b", .shortB)
        ]

        for spec in tokenSpecs {
            for sep in separators {
                let fullSuffix = "\(sep)\(spec.suffix)"
                if lower.hasSuffix(fullSuffix) {
                    let baseLen = lower.count - fullSuffix.count
                    guard baseLen > 0 else { continue }
                    let base = String(lower.prefix(baseLen))
                    return (baseKey: base, tokenKind: spec.kind)
                }
            }
        }
        return nil
    }

    /// ファイル名ステムが明示的表面トークン（`front` / `recto` / `f` / `a`）を持つ場合、ベース名（小文字・NFC）を返す
    static func parseExplicitFrontSuffix(stem: String) -> String? {
        let lower = stem.precomposedStringWithCanonicalMapping.lowercased()
        let frontTokens = ["front", "recto", "f", "a"]
        for tok in frontTokens {
            for sep in separators {
                let fullSuffix = "\(sep)\(tok)"
                if lower.hasSuffix(fullSuffix) {
                    let baseLen = lower.count - fullSuffix.count
                    guard baseLen > 0 else { continue }
                    return String(lower.prefix(baseLen))
                }
            }
        }
        return nil
    }

    /// ファイル名ステムが L/R サフィックスを持つ場合、そのベース名（小文字・NFC）を返す（規則 3 用）
    static func parseLRSuffixBaseKey(stem: String) -> String? {
        let lower = stem.precomposedStringWithCanonicalMapping.lowercased()
        for suf in lrSuffixesLowercased {
            if lower.hasSuffix(suf) {
                let baseLen = lower.count - suf.count
                guard baseLen > 0 else { continue }
                return String(lower.prefix(baseLen))
            }
        }
        // `Left` / `Right`（既存 `WorkspaceScanner.pairImageFiles` の CamelCase 形式）
        let nfc = stem.precomposedStringWithCanonicalMapping
        for camel in ["Left", "Right"] {
            if nfc.hasSuffix(camel) && nfc.count > camel.count {
                return String(nfc.dropLast(camel.count)).lowercased()
            }
        }
        return nil
    }

    /// フォルダ設定辞書から「手動紐付け済みの実在かつ自己参照でない裏面相対パス集合」および「自動ペアリング明示拒否キー集合」を抽出する
    static func collectManualVersoConstraints(
        rootFolder: URL?,
        folderSettingsByRelKey: [String: FolderItemSettings]
    ) -> (disabledRelKeys: Set<String>, assignedVersoRelKeys: Set<String>) {
        var disabled = Set<String>()
        var assigned = Set<String>()
        let fm = FileManager.default

        for (rawKey, settings) in folderSettingsByRelKey {
            let normKey = normalizedRelKey(rawKey)
            if settings.versoPairingDisabled == true {
                disabled.insert(normKey)
            }
            if let rawVersoPath = settings.versoRelativePath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawVersoPath.isEmpty {
                let normVersoRel = normalizedRelKey(rawVersoPath)
                guard normVersoRel != normKey else { continue }
                if let root = rootFolder {
                    let resolvedURL = resolveVersoURL(relativePath: rawVersoPath, rootFolder: root)
                    guard fm.fileExists(atPath: resolvedURL.path) else { continue }
                    if let canonicalRel = WorkspaceFolderSettingsStore.relativeKey(for: resolvedURL, in: root) {
                        let normCanonical = normalizedRelKey(canonicalRel)
                        if normCanonical != normKey {
                            assigned.insert(normCanonical)
                        }
                    } else {
                        assigned.insert(normVersoRel)
                    }
                } else {
                    assigned.insert(normVersoRel)
                }
            }
        }
        return (disabled, assigned)
    }

    /// 相対パス（同一フォルダ内・`backs/...` サブフォルダ・`../...` を含む）から標準化 URL を解決する
    static func resolveVersoURL(relativePath: String, rootFolder: URL) -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL
        }
        return rootFolder.standardizedFileURL
            .appendingPathComponent(trimmed, isDirectory: false)
            .standardizedFileURL
    }

    /// 前段：フォルダ内の画像ファイル群から、対応する表面が実在する裏面ファイルおよび
    /// 手動紐付け済みの裏面ファイルをステレオ候補配列から退避する。
    static func separateVersoFiles(
        from files: [URL],
        manualDisabledRelKeys: Set<String> = [],
        manualAssignedVersoRelKeys: Set<String> = [],
        relativeKeyProvider: ((URL) -> String?)? = nil
    ) -> VersoSeparationResult {
        let normDisabled = Set(manualDisabledRelKeys.map { normalizedRelKey($0) })
        let normAssigned = Set(manualAssignedVersoRelKeys.map { normalizedRelKey($0) })

        // 1. 全ファイルから「表面ベース名候補」を収集する
        //    - 無印ファイル（裏面サフィックスを持たないファイル）: stem 小文字
        //    - 明示表面（_front/_recto/_f/_a）: サフィックス除去後ベース名
        //    - L/R 分離ファイル（_L/_R 等）: L/R 除去後ベース名（左右両方が揃う場合、または L が存在する場合）
        var frontURLsByBaseKey: [String: [URL]] = [:]
        var explicitFrontBaseKeyByURL: [URL: String] = [:]
        var lrLeftBases = Set<String>()
        var lrRightBases = Set<String>()
        var lrFilesByBaseKey: [String: [URL]] = [:]

        for url in files {
            // 手動紐付け済み裏面は表面候補にしない
            if let rel = relativeKeyProvider?(url).map(normalizedRelKey), normAssigned.contains(rel) {
                continue
            }
            let stem = url.deletingPathExtension().lastPathComponent
            // 裏面サフィックスを持つファイルは表面候補から除外
            if parseVersoSuffix(stem: stem) != nil {
                continue
            }

            let lowerStem = normalizedKey(stem)
            frontURLsByBaseKey[lowerStem, default: []].append(url)

            if let explicitBase = parseExplicitFrontSuffix(stem: stem) {
                explicitFrontBaseKeyByURL[url] = explicitBase
                frontURLsByBaseKey[explicitBase, default: []].append(url)
            }

            if let lrBase = parseLRSuffixBaseKey(stem: stem) {
                let isRight = lowerStem.hasSuffix("_r") || lowerStem.hasSuffix("-r")
                    || lowerStem.hasSuffix("_right") || lowerStem.hasSuffix("-right")
                    || lowerStem.hasSuffix(" right") || stem.hasSuffix("Right")
                if isRight {
                    lrRightBases.insert(lrBase)
                } else {
                    lrLeftBases.insert(lrBase)
                }
                lrFilesByBaseKey[lrBase, default: []].append(url)
            }
        }

        // L/R 両方が揃う 3 ファイル構成のベース名を表面候補へ登録（規則 3）
        for lrBase in lrLeftBases.intersection(lrRightBases) {
            if let lrURLs = lrFilesByBaseKey[lrBase] {
                frontURLsByBaseKey[lrBase, default: []].append(contentsOf: lrURLs)
            }
        }

        // 2. 各ファイルを走査し、退避すべき裏面を分離
        var primaryFiles: [URL] = []
        var candidatesByBaseKey: [String: [VersoSeparationResult.VersoCandidate]] = [:]

        for url in files {
            // (A) いずれかの表面へ手動紐付け済みの裏面ファイルは独立一覧・バッチから除外
            if let rel = relativeKeyProvider?(url).map(normalizedRelKey), normAssigned.contains(rel) {
                continue
            }

            let stem = url.deletingPathExtension().lastPathComponent
            guard let parsed = parseVersoSuffix(stem: stem) else {
                primaryFiles.append(url)
                continue
            }

            // (B) 対応する表面が同一フォルダ内に実在するか確認
            guard let matchingFronts = frontURLsByBaseKey[parsed.baseKey], !matchingFronts.isEmpty else {
                // 孤立裏面（対応表面なし）は隠さず通常一覧へ残す
                primaryFiles.append(url)
                continue
            }

            // (C) 対応する表面すべてが `versoPairingDisabled == true` なら自動吸収せず通常一覧へ残す
            let hasAnyEnabledFront: Bool
            if normDisabled.isEmpty || relativeKeyProvider == nil {
                hasAnyEnabledFront = true
            } else {
                hasAnyEnabledFront = matchingFronts.contains { frontURL in
                    guard let rel = relativeKeyProvider?(frontURL).map(normalizedRelKey) else { return true }
                    return !normDisabled.contains(rel)
                }
            }

            guard hasAnyEnabledFront else {
                primaryFiles.append(url)
                continue
            }

            // 自動裏面として退避
            let cand = VersoSeparationResult.VersoCandidate(
                url: url,
                tokenKind: parsed.tokenKind,
                pathExtensionLowercased: url.pathExtension.lowercased()
            )
            candidatesByBaseKey[parsed.baseKey, default: []].append(cand)
        }

        return VersoSeparationResult(
            primaryStereoFiles: primaryFiles,
            autoVersoCandidatesByBaseKey: candidatesByBaseKey,
            explicitFrontBaseKeyByURL: explicitFrontBaseKeyByURL
        )
    }

    /// 後段：既存ペアリング済み `StereoBatchItem` 群へ、手動設定最優先（`versoRelativePath` → `versoPairingDisabled`）＋
    /// 自動保留マップから `versoURL` を再結合する。`StereoBatchItem.id` は一切変化しない。
    static func attachVersoURLs(
        to items: [StereoBatchItem],
        separation: VersoSeparationResult,
        rootFolder: URL?,
        folderSettingsByRelKey: [String: FolderItemSettings]
    ) -> [StereoBatchItem] {
        let fm = FileManager.default
        // NFC 正規化キーで設定を引けるように辞書を構築
        var normalizedSettings: [String: FolderItemSettings] = [:]
        normalizedSettings.reserveCapacity(folderSettingsByRelKey.count)
        for (k, v) in folderSettingsByRelKey {
            normalizedSettings[normalizedRelKey(k)] = v
        }

        return items.map { item in
            let leftStdPath = item.leftURL.standardizedFileURL.path
            let rightStdPath = item.rightURL?.standardizedFileURL.path

            let relKey: String? = rootFolder.flatMap {
                WorkspaceFolderSettingsStore.relativeKey(for: item.leftURL, in: $0)
            }.map(normalizedRelKey)
            let settings = relKey.flatMap { normalizedSettings[$0] }

            // 1. 手動紐付け（versoRelativePath）を最優先評価
            if let rawPath = settings?.versoRelativePath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawPath.isEmpty {
                let baseFolder = rootFolder ?? item.leftURL.deletingLastPathComponent()
                let resolved = resolveVersoURL(relativePath: rawPath, rootFolder: baseFolder)
                let resolvedPath = resolved.standardizedFileURL.path
                if resolvedPath != leftStdPath,
                   resolvedPath != rightStdPath,
                   fm.fileExists(atPath: resolvedPath) {
                    return StereoBatchItem(
                        baseName: item.baseName,
                        displayLabel: item.displayLabel,
                        leftURL: item.leftURL,
                        rightURL: item.rightURL,
                        reelOrigin: item.reelOrigin,
                        versoURL: resolved
                    )
                }
            }

            // 2. 自動ペアリング明示拒否
            if settings?.versoPairingDisabled == true {
                return item
            }

            // 3. 自動保留マップから照合（明示表面ベース名 → item.baseName → leftURL ステム）
            let frontExt = item.leftURL.pathExtension.lowercased()
            var candidateKeys: [String] = []
            if let explicitKey = separation.explicitFrontBaseKeyByURL[item.leftURL] {
                candidateKeys.append(explicitKey)
            }
            let normItemBase = normalizedKey(item.baseName)
            if !candidateKeys.contains(normItemBase) {
                candidateKeys.append(normItemBase)
            }
            let normLeftStem = normalizedKey(item.leftURL.deletingPathExtension().lastPathComponent)
            if !candidateKeys.contains(normLeftStem) {
                candidateKeys.append(normLeftStem)
            }

            var matchedVerso: URL? = nil
            for key in candidateKeys {
                if let url = separation.bestVersoURL(forBaseKey: key, frontExtensionLowercased: frontExt) {
                    let std = url.standardizedFileURL.path
                    if std != leftStdPath && std != rightStdPath {
                        matchedVerso = url
                        break
                    }
                }
            }

            guard let matchedVerso else { return item }
            return StereoBatchItem(
                baseName: item.baseName,
                displayLabel: item.displayLabel,
                leftURL: item.leftURL,
                rightURL: item.rightURL,
                reelOrigin: item.reelOrigin,
                versoURL: matchedVerso
            )
        }
    }

    /// 2 ファイル同時ドロップ時：規則 1〜4 の表裏ペアが成立する場合のみ `(front, verso)` を返す。
    /// 非一致（通常の L/R ペアや無関係な 2 枚）の場合は `nil` を返し、既存の L/R ロードへフォールバックさせる。
    static func matchTwoDroppedFiles(_ a: URL, _ b: URL) -> (front: URL, verso: URL)? {
        guard a.standardizedFileURL != b.standardizedFileURL else { return nil }

        func check(frontCandidate: URL, versoCandidate: URL) -> (front: URL, verso: URL)? {
            let fStem = frontCandidate.deletingPathExtension().lastPathComponent
            let vStem = versoCandidate.deletingPathExtension().lastPathComponent

            // 表面候補側が裏面トークンを持つ場合は不成立
            guard parseVersoSuffix(stem: fStem) == nil else { return nil }
            guard let parsedVerso = parseVersoSuffix(stem: vStem) else { return nil }

            let frontKeys: [String] = {
                var keys = [normalizedKey(fStem)]
                if let explicit = parseExplicitFrontSuffix(stem: fStem) {
                    keys.append(explicit)
                }
                return keys
            }()

            if frontKeys.contains(parsedVerso.baseKey) {
                return (front: frontCandidate, verso: versoCandidate)
            }
            return nil
        }

        if let match = check(frontCandidate: a, versoCandidate: b) {
            return match
        }
        if let match = check(frontCandidate: b, versoCandidate: a) {
            return match
        }
        return nil
    }
}
