import XCTest
@testable import ViewStereo

@MainActor
final class StereoWorkbenchPipelineTests: XCTestCase {

    private func makeSampleDewarp(thetaMaxDeg: Double = 16.0) -> CardDewarpParams {
        var p = CardDewarpParams()
        p.isEnabled = true
        p.autoThetaMax = false
        p.thetaMaxDeg = thetaMaxDeg
        p.topArch = 0.04
        p.bottomArch = 0.03
        return p
    }

    // MARK: - 1. 型レベル排他制御（二重回転の防止）

    func testCardGeometryModeExclusiveControl() {
        let flat = CardGeometryMode.flat(skewAngleDeg: -1.9)
        XCTAssertFalse(flat.isDewarped)
        XCTAssertEqual(flat.skewAngleDeg, -1.9, accuracy: 1e-6)
        XCTAssertTrue(flat.dewarpParams.isIdentity)

        let dewarp = CardGeometryMode.dewarped(makeSampleDewarp(thetaMaxDeg: 18.0))
        XCTAssertTrue(dewarp.isDewarped)
        XCTAssertEqual(dewarp.skewAngleDeg, 0.0, accuracy: 1e-6)
        XCTAssertTrue(dewarp.dewarpParams.isActive)

        // 非アクティブな Dewarp は正規化で .flat へフォールバックする
        let identityDewarp = CardGeometryMode.dewarped(CardDewarpParams())
        XCTAssertEqual(identityDewarp.normalized(fallbackSkewDeg: -1.9), .flat(skewAngleDeg: -1.9))
    }

    // MARK: - 2. 永続化の後方互換（ViewStereo_Settings.json / .vstereo 変換層）

    func testLegacyPersistenceAdapterRoundTrip() {
        let boxL = InteractivePromptBox(normMinX: 0.05, normMinY: 0.08, normMaxX: 0.48, normMaxY: 0.92)
        let boxR = InteractivePromptBox(normMinX: 0.52, normMinY: 0.08, normMaxX: 0.95, normMaxY: 0.92)

        // Case A: 平面カード + カスタム傾き (-1.9°)
        let flatGeo = CardGeometryRecipe(mode: .flat(skewAngleDeg: -1.9), autoDeskewAngleDeg: 0.0)
        let legacyFlat = WorkbenchLegacyPersistenceAdapter.toLegacyPersistence(
            geometry: flatGeo,
            boxL: boxL,
            boxR: boxR,
            topArchRatio: 0.306,
            botRoundRatio: 0.0,
            insetRatio: 0.006
        )
        XCTAssertNil(legacyFlat.cardDewarpParams)
        XCTAssertEqual(legacyFlat.maskGuideOverride.skewAngleDeg ?? 999, -1.9, accuracy: 1e-6)
        XCTAssertEqual(legacyFlat.maskGuideOverride.topArchRatio, 0.306, accuracy: 1e-6)
        XCTAssertEqual(legacyFlat.maskGuideOverride.botRoundRatio, 0.0, accuracy: 1e-6)

        let restoredFlat = WorkbenchLegacyPersistenceAdapter.makeGeometryRecipe(
            maskGuideOverride: legacyFlat.maskGuideOverride,
            cardDewarpParams: legacyFlat.cardDewarpParams,
            autoDeskewAngleDeg: 0.0
        )
        XCTAssertEqual(restoredFlat, flatGeo)

        // Case B: 湾曲カード（Dewarp ON）では skewAngleDeg が nil になり二重回転を防ぐ
        let dewarpGeo = CardGeometryRecipe(mode: .dewarped(makeSampleDewarp(thetaMaxDeg: 16.0)), autoDeskewAngleDeg: 0.0)
        let legacyDewarp = WorkbenchLegacyPersistenceAdapter.toLegacyPersistence(
            geometry: dewarpGeo,
            boxL: boxL,
            boxR: boxR,
            topArchRatio: 0.306,
            botRoundRatio: 0.0,
            insetRatio: 0.006
        )
        XCTAssertNotNil(legacyDewarp.cardDewarpParams)
        XCTAssertTrue(legacyDewarp.cardDewarpParams?.isActive ?? false)
        XCTAssertNil(legacyDewarp.maskGuideOverride.skewAngleDeg)

        let restoredDewarp = WorkbenchLegacyPersistenceAdapter.makeGeometryRecipe(
            maskGuideOverride: legacyDewarp.maskGuideOverride,
            cardDewarpParams: legacyDewarp.cardDewarpParams,
            autoDeskewAngleDeg: 0.0
        )
        XCTAssertTrue(restoredDewarp.isDewarped)
        XCTAssertEqual(restoredDewarp.skewAngleDeg, 0.0, accuracy: 1e-6)
    }

    // MARK: - 3. Stage 1 編集中の [キャンセル] は下流を一切傷つけず無傷復帰

    func testStage1CancelLeavesDownstreamIntact() {
        let vm = ViewStereoViewModel()
        let session = StereoWorkbenchSession(vm: vm)

        // 初期状態（上アーチ 30.6%・下角丸 0.0%・傾き -1.9°・windowShiftX = -12.5）
        session.guideTopArchRatio = 0.306
        session.guideBotRoundRatio = 0.0
        session.guideSkewAngleDeg = -1.9
        session.windowShiftX = -12.5

        let beforeRecipe = session.currentPipelineRecipe

        // Stage 1 編集開始 → ドラフトを Dewarp へ変更 → キャンセル
        session.beginStage1Edit()
        XCTAssertTrue(session.isEditingStage1)
        session.updateDraftGeometry(.dewarped(makeSampleDewarp(thetaMaxDeg: 20.0)))
        XCTAssertTrue(session.hasUnappliedDewarpChanges)

        session.cancelStage1Edit()

        XCTAssertFalse(session.isEditingStage1)
        XCTAssertNil(session.draftGeometry)
        XCTAssertEqual(session.currentPipelineRecipe, beforeRecipe)
        XCTAssertEqual(session.guideTopArchRatio, 0.306, accuracy: 1e-6)
        XCTAssertEqual(session.guideBotRoundRatio, 0.0, accuracy: 1e-6)
        XCTAssertEqual(session.guideSkewAngleDeg, -1.9, accuracy: 1e-6)
        XCTAssertEqual(session.windowShiftX, -12.5, accuracy: 1e-6)
        XCTAssertTrue(vm.cardDewarpParams.isIdentity)
    }

    // MARK: - 4. Stage 1 適用後の ⌘Z（Undo）はアトミックに適用前へ完全復帰

    func testStage1CommitAndUndoRestoresAtomicSnapshot() async {
        let vm = ViewStereoViewModel()
        let session = StereoWorkbenchSession(vm: vm)

        session.guideTopArchRatio = 0.306
        session.guideBotRoundRatio = 0.0
        session.guideSkewAngleDeg = -1.9
        session.windowShiftX = -12.5

        let beforeRecipe = session.currentPipelineRecipe

        // Stage 1 編集 → Dewarp 確定
        session.beginStage1Edit()
        session.updateDraftGeometry(.dewarped(makeSampleDewarp(thetaMaxDeg: 16.0)))
        await session.commitStage1Edit()

        XCTAssertFalse(session.isEditingStage1)
        XCTAssertTrue(session.appliedGeometry.isDewarped)
        XCTAssertEqual(session.guideSkewAngleDeg, 0.0, accuracy: 1e-6)
        XCTAssertTrue(session.canUndo)

        // ⌘Z（Undo）で適用前の傾き・上アーチ・下角丸 0.0%・ウィンドウへ完全復帰
        session.undoLastAction()

        XCTAssertFalse(session.appliedGeometry.isDewarped)
        XCTAssertEqual(session.currentPipelineRecipe, beforeRecipe)
        XCTAssertEqual(session.guideSkewAngleDeg, -1.9, accuracy: 1e-6)
        XCTAssertEqual(session.guideTopArchRatio, 0.306, accuracy: 1e-6)
        XCTAssertEqual(session.guideBotRoundRatio, 0.0, accuracy: 1e-6)
        XCTAssertEqual(session.windowShiftX, -12.5, accuracy: 1e-6)
    }

    // MARK: - 5. 明示的「リセット」は .flat(autoDeskew) へ戻り、1手前が Undo 履歴に積まれる

    func testExplicitResetToAutoFlatAndUndo() async {
        let vm = ViewStereoViewModel()
        let session = StereoWorkbenchSession(vm: vm)

        session.beginStage1Edit()
        session.updateDraftGeometry(.dewarped(makeSampleDewarp(thetaMaxDeg: 16.0)))
        await session.commitStage1Edit()
        XCTAssertTrue(session.appliedGeometry.isDewarped)

        // 明示的リセット
        await session.resetStage1Geometry()

        XCTAssertFalse(session.appliedGeometry.isDewarped)
        XCTAssertEqual(session.appliedGeometry.mode, .flat(skewAngleDeg: session.autoDeskewAngleDeg))
        XCTAssertTrue(session.canUndo)

        // リセット直後に Undo すれば Dewarp 状態へ戻せる
        session.undoLastAction()
        XCTAssertTrue(session.appliedGeometry.isDewarped)
    }

    // MARK: - 6. Combine 再入防止と Dewarp 適用直後の Stage 3 windowShiftX 更新保護

    func testCombineReentryProtectionAndWindowShiftAfterDewarp() async {
        let vm = ViewStereoViewModel()
        let session = StereoWorkbenchSession(vm: vm)

        // Dewarp を適用
        session.beginStage1Edit()
        session.updateDraftGeometry(.dewarped(makeSampleDewarp(thetaMaxDeg: 16.0)))
        await session.commitStage1Edit()
        XCTAssertTrue(session.appliedGeometry.isDewarped)

        // Dewarp 適用直後に Stage 3 の windowShiftX を操作
        session.adjustWindowShift(delta: -15.0)
        XCTAssertEqual(session.windowShiftX, -15.0, accuracy: 1e-6)
        XCTAssertEqual(vm.windowShiftX, -15.0, accuracy: 1e-6)

        // Combine の非同期イベントを1ターン回しても Stage 1 / Stage 3 が巻き戻らないことを確認
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(session.appliedGeometry.isDewarped)
        XCTAssertEqual(session.windowShiftX, -15.0, accuracy: 1e-6)
        XCTAssertEqual(vm.windowShiftX, -15.0, accuracy: 1e-6)
    }

    // MARK: - 7. Stage 1 表示ラベルの2軸対応（水平 θx / 垂直 θy）

    func testStage1StatusLabelTwoAxes() {
        // 平面
        let flat = CardGeometryRecipe(mode: .flat(skewAngleDeg: -1.9), autoDeskewAngleDeg: 0.0)
        XCTAssertEqual(flat.stage1StatusLabel, "平面 / 傾き -1.9°")

        // 水平 θx < 0.5° かつ 垂直 θy < 0.5°（4隅ホモグラフィのみ）
        var homographyOnly = CardDewarpParams()
        homographyOnly.isEnabled = true
        homographyOnly.autoThetaMax = false
        homographyOnly.thetaMaxDeg = 0.0
        homographyOnly.autoThetaYMax = false
        homographyOnly.thetaYMaxDeg = 0.0
        homographyOnly.corners = [
            CGPoint(x: 0.02, y: 0.01),
            CGPoint(x: 0.98, y: 0.02),
            CGPoint(x: 0.99, y: 0.99),
            CGPoint(x: 0.01, y: 0.98)
        ]
        XCTAssertEqual(
            CardGeometryRecipe(mode: .dewarped(homographyOnly), autoDeskewAngleDeg: 0.0).stage1StatusLabel,
            "台形・傾き補正 ON"
        )

        // 垂直湾曲のみ（θy >= 0.5°）
        var verticalOnly = CardDewarpParams()
        verticalOnly.isEnabled = true
        verticalOnly.autoThetaMax = false
        verticalOnly.thetaMaxDeg = 0.0
        verticalOnly.autoThetaYMax = false
        verticalOnly.thetaYMaxDeg = 7.0
        XCTAssertEqual(
            CardGeometryRecipe(mode: .dewarped(verticalOnly), autoDeskewAngleDeg: 0.0).stage1StatusLabel,
            "平面化 ON (垂直 7°)"
        )

        // 水平湾曲のみ（θx >= 0.5°）
        let horizOnly = makeSampleDewarp(thetaMaxDeg: 16.0)
        XCTAssertEqual(
            CardGeometryRecipe(mode: .dewarped(horizOnly), autoDeskewAngleDeg: 0.0).stage1StatusLabel,
            "平面化 ON (16°)"
        )
    }

    // MARK: - 8. .dewarped → .flat リセット時に Stage 0 基準枠へ復帰し、Stage 1 編集も自動折りたたみ

    func testDewarpToFlatResetRestoresStage0Boxes() async {
        let vm = ViewStereoViewModel()
        let session = StereoWorkbenchSession(vm: vm)

        let stage0BoxL = session.baseAnchorBoxL
        let stage0BoxR = session.baseAnchorBoxR

        // Stage 1 編集 → Dewarp 適用（適用後に自動で折りたたまれること）
        session.beginStage1Edit()
        XCTAssertTrue(session.isEditingStage1)
        session.updateDraftGeometry(.dewarped(makeSampleDewarp(thetaMaxDeg: 16.0)))
        await session.commitStage1Edit()
        XCTAssertFalse(session.isEditingStage1)
        XCTAssertTrue(session.appliedGeometry.isDewarped)

        // Dewarp 後座標系で枠がズレた状態を模擬
        session.baseAnchorBoxL = InteractivePromptBox(normMinX: 0.10, normMinY: 0.12, normMaxX: 0.45, normMaxY: 0.88)
        session.baseAnchorBoxR = InteractivePromptBox(normMinX: 0.55, normMinY: 0.12, normMaxX: 0.90, normMaxY: 0.88)

        // [OFF]（resetStage1Geometry）で .flat へ戻すと、Dewarp 後枠を流用せず Stage 0 基準枠へ復帰する
        await session.resetStage1Geometry(actionName: "湾曲 OFF")
        XCTAssertFalse(session.appliedGeometry.isDewarped)
        XCTAssertFalse(session.isEditingStage1)
        XCTAssertEqual(session.baseAnchorBoxL, stage0BoxL)
        XCTAssertEqual(session.baseAnchorBoxR, stage0BoxR)
        XCTAssertEqual(session.guideBotRoundRatio, 0.0, accuracy: 1e-6)
    }
}
