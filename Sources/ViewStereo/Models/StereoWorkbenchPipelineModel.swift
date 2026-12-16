import Foundation

// MARK: - Stage 1: Card Geometry Recipe (型レベル排他制御)

/// Stage 1 のカード幾何モード。
/// 平面カードの傾き補正（`.flat`）と曲面カードのホモグラフィ・湾曲平面化（`.dewarped`）を
/// 型レベルで排他表現し、二重回転（傾き + Dewarp ロールの競合）を構造的に防止する。
enum CardGeometryMode: Equatable {
    case flat(skewAngleDeg: Double)
    case dewarped(CardDewarpParams)

    var isDewarped: Bool {
        if case .dewarped(let params) = self {
            return params.isActive
        }
        return false
    }

    /// `.flat` 時のみ有効な傾き角度（`.dewarped` 時は常に 0.0）
    var skewAngleDeg: Double {
        switch self {
        case .flat(let deg):
            return deg
        case .dewarped:
            return 0.0
        }
    }

    /// `.dewarped` 時のみ有効な Dewarp パラメータ（`.flat` 時は identity）
    var dewarpParams: CardDewarpParams {
        switch self {
        case .flat:
            return CardDewarpParams()
        case .dewarped(let params):
            return params
        }
    }

    /// 正規化（`.dewarped` で非アクティブな場合は `.flat` へ落とす）
    func normalized(fallbackSkewDeg: Double) -> CardGeometryMode {
        switch self {
        case .flat(let deg):
            return .flat(skewAngleDeg: deg)
        case .dewarped(let params):
            if let norm = params.normalizedForPersistence, norm.isActive {
                return .dewarped(norm)
            }
            return .flat(skewAngleDeg: fallbackSkewDeg)
        }
    }
}

/// Stage 1 の確定レシピ
struct CardGeometryRecipe: Equatable {
    var mode: CardGeometryMode
    var autoDeskewAngleDeg: Double

    static func autoFlat(autoDeskewAngleDeg: Double) -> CardGeometryRecipe {
        CardGeometryRecipe(
            mode: .flat(skewAngleDeg: autoDeskewAngleDeg),
            autoDeskewAngleDeg: autoDeskewAngleDeg
        )
    }

    var isDewarped: Bool { mode.isDewarped }
    var skewAngleDeg: Double { mode.skewAngleDeg }
    var dewarpParams: CardDewarpParams { mode.dewarpParams }

    /// Stage 1 折りたたみサマリーおよび上段パイプラインチップ用の2軸対応表示ラベル
    var stage1StatusLabel: String {
        switch mode {
        case .flat(let deg):
            return abs(deg) < 0.05 ? "平面 / 傾き 0.0°" : String(format: "平面 / 傾き %+.1f°", deg)
        case .dewarped(let p):
            let tx = p.effectiveThetaMaxDeg
            let ty = p.effectiveThetaYMaxDeg
            if tx < 0.5 && ty < 0.5 {
                return "台形・傾き補正 ON"
            } else if tx < 0.5 {
                return String(format: "平面化 ON (垂直 %.0f°)", ty)
            } else if ty < 0.5 {
                return String(format: "平面化 ON (%.0f°)", tx)
            } else {
                return String(format: "平面化 ON (%.0f° / 垂直 %.0f°)", tx, ty)
            }
        }
    }
}

// MARK: - Stage 2: Print Crop & Arch Recipe

/// Stage 2 の印画紙クロップ＆アーチ枠レシピ（常に Stage 1 確定後の平面化済み座標系で定義）
struct PrintCropRecipe: Equatable {
    var baseAnchorBoxL: InteractivePromptBox
    var baseAnchorBoxR: InteractivePromptBox
    var effectiveBoxL: InteractivePromptBox?
    var effectiveBoxR: InteractivePromptBox?
    var hasCustomBoxL: Bool
    var hasCustomBoxR: Bool
    var topArchRatio: Double
    var botRoundRatio: Double
    var insetRatio: Double
    var isDirectGuideMaskActive: Bool
    var points: [InteractivePromptPoint]
}

// MARK: - Stage 3: Stereo Window Recipe

/// Stage 3 のステレオウィンドウ・最終立体視レシピ
struct StereoWindowRecipe: Equatable {
    var windowShiftX: Double
    var isSwapped: Bool
    var isNegativeInverted: Bool
}

// MARK: - 3-Stage Unified Pipeline Recipe

/// 単方向3ステージパイプラインの全レシピ（Undo/Redo スナップショットの正規表現）
struct WorkbenchPipelineRecipe: Equatable {
    var geometry: CardGeometryRecipe
    var crop: PrintCropRecipe
    var window: StereoWindowRecipe
}

// MARK: - Legacy Persistence Adapter (ViewStereo_Settings.json / .vstereo 後方互換)

/// 既存の永続化スキーマ（`FolderMaskGuideOverride` + `CardDewarpParams?`）と
/// 3ステージレシピ（`CardGeometryRecipe` / `PrintCropRecipe`）の相互変換を担う。
enum WorkbenchLegacyPersistenceAdapter {

    /// 既存スキーマから Stage 1 (`CardGeometryRecipe`) を復元する。
    static func makeGeometryRecipe(
        maskGuideOverride: FolderMaskGuideOverride?,
        cardDewarpParams: CardDewarpParams?,
        autoDeskewAngleDeg: Double
    ) -> CardGeometryRecipe {
        if let dewarp = cardDewarpParams?.normalizedForPersistence, dewarp.isActive {
            return CardGeometryRecipe(
                mode: .dewarped(dewarp),
                autoDeskewAngleDeg: autoDeskewAngleDeg
            )
        }
        let skew = maskGuideOverride?.skewAngleDeg ?? autoDeskewAngleDeg
        return CardGeometryRecipe(
            mode: .flat(skewAngleDeg: skew),
            autoDeskewAngleDeg: autoDeskewAngleDeg
        )
    }

    /// Stage 1 + Stage 2 レシピを既存永続化スキーマへ変換する。
    /// - `.dewarped` の場合: `cardDewarpParams` に正規化パラメータを出力し、`maskGuideOverride.skewAngleDeg` は `nil`（二重回転防止）
    /// - `.flat` の場合: `cardDewarpParams` は `nil`、傾きが自動補正値から 0.01° 以上異なる場合のみ `skewAngleDeg` を出力
    static func toLegacyPersistence(
        geometry: CardGeometryRecipe,
        boxL: InteractivePromptBox,
        boxR: InteractivePromptBox,
        topArchRatio: Double,
        botRoundRatio: Double,
        insetRatio: Double
    ) -> (maskGuideOverride: FolderMaskGuideOverride, cardDewarpParams: CardDewarpParams?) {
        switch geometry.mode {
        case .dewarped(let params):
            let persistedDewarp = params.normalizedForPersistence
            let ov = FolderMaskGuideOverride(
                boxL: boxL,
                boxR: boxR,
                topArchRatio: topArchRatio,
                botRoundRatio: botRoundRatio,
                insetRatio: insetRatio,
                skewAngleDeg: nil
            )
            return (ov, persistedDewarp)

        case .flat(let skewDeg):
            let customSkew: Double? = abs(skewDeg - geometry.autoDeskewAngleDeg) >= 0.01 ? skewDeg : nil
            let ov = FolderMaskGuideOverride(
                boxL: boxL,
                boxR: boxR,
                topArchRatio: topArchRatio,
                botRoundRatio: botRoundRatio,
                insetRatio: insetRatio,
                skewAngleDeg: customSkew
            )
            return (ov, nil)
        }
    }
}
