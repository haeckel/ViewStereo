import Foundation
import StereoCore
import StereoStudioCore
import XCTest
@testable import ViewStereo

final class StereoWAFTHandoffAndFallbackTests: XCTestCase {

    // MARK: - Synthetic Helpers

    private func makeSolidRGB(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: width * height * 3)
        for i in 0..<(width * height) {
            buf[i * 3] = r
            buf[i * 3 + 1] = g
            buf[i * 3 + 2] = b
        }
        return buf
    }

    private func makeSplitHorizontalRAFTFlow(
        width: Int,
        height: Int,
        topDX: Float,
        bottomDX: Float
    ) -> StudioRAFTFlowResult {
        let count = width * height
        var fx = [Float](repeating: 0, count: count)
        var bx = [Float](repeating: 0, count: count)
        for y in 0..<height {
            let dx = (y < height / 2) ? topDX : bottomDX
            for x in 0..<width {
                let idx = y * width + x
                fx[idx] = dx
                bx[idx] = -dx
            }
        }
        let geom = StudioRAFTResamplingGeometry(
            sourceWidth: width,
            sourceHeight: height,
            bucketWidth: width,
            bucketHeight: height
        )
        return StudioRAFTFlowResult(
            flowWidth: width,
            flowHeight: height,
            sourceWidth: width,
            sourceHeight: height,
            geometry: geom,
            forwardX: fx,
            forwardY: [Float](repeating: 0, count: count),
            backwardX: bx,
            backwardY: [Float](repeating: 0, count: count),
            fbConsistencyError: [Float](repeating: 0, count: count),
            usedMetalCorrelation: false,
            elapsedMs: 1.0
        )
    }

    private func makeSyntheticWAFTResult(
        width: Int,
        height: Int,
        topDisparityPx: Float,
        bottomDisparityPx: Float,
        isReliable: Bool = true,
        unreliableReason: String? = nil
    ) -> StudioWAFTStereoResult {
        let geom = StudioWAFTStereoResamplingGeometry(
            sourceWidth: width,
            sourceHeight: height,
            bucketWidth: 640,
            bucketHeight: 640,
            shiftBucket: 52
        )
        let vw = geom.validWidth
        let vh = geom.validHeight
        var disp = [Float](repeating: 0, count: vw * vh)
        for y in 0..<vh {
            let d = (y < vh / 2) ? topDisparityPx : bottomDisparityPx
            for x in 0..<vw {
                disp[y * vw + x] = d
            }
        }
        let unc = [Float](repeating: 0.35, count: vw * vh)
        let diag = StudioWAFTStereoDiagnostics(
            usedComputeUnitsLabel: "mock",
            usedRetryShift: false,
            appliedShiftBucket: 52,
            zeroClippedRatio: 0.0,
            nonFiniteRatio: 0.0,
            mixLapMedianBucketPx: 0.35,
            mixLapHighUncRatio: 0.0,
            disparitySpanSourcePx: Double(abs(topDisparityPx - bottomDisparityPx)),
            precheckRAFTBucketDYP50: nil,
            precheckRAFTBucketDYP90: nil,
            unreliableReason: unreliableReason
        )
        return StudioWAFTStereoResult(
            width: vw,
            height: vh,
            sourceWidth: width,
            sourceHeight: height,
            geometry: geom,
            disparitySourcePx: disp,
            uncertaintyBucketPx: unc,
            uncertaintySourcePx: unc,
            isReliable: isReliable,
            diagnostics: diag,
            elapsedMs: 4.2
        )
    }

    // MARK: - 1. Preference Persistence & Deterministic Resolution

    func testStereoDepthEnginePreferencePersistenceAndResolution() {
        let suiteName = "ViewStereo.WAFTStereoTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(
            ViewStereoSettings.currentStereoDepthEnginePreference(defaults: defaults),
            .auto
        )

        defaults.set(StereoDepthEnginePreference.raft.rawValue, forKey: ViewStereoSettings.stereoDepthEngineDefaultsKey)
        XCTAssertEqual(
            ViewStereoSettings.currentStereoDepthEnginePreference(defaults: defaults),
            .raft
        )

        defaults.set(StereoDepthEnginePreference.waftStereo.rawValue, forKey: ViewStereoSettings.stereoDepthEngineDefaultsKey)
        XCTAssertEqual(
            ViewStereoSettings.currentStereoDepthEnginePreference(defaults: defaults),
            .waftStereo
        )

        // 不正文字列は安全側既定値 (.auto) へフォールバック
        defaults.set("invalid_engine_value", forKey: ViewStereoSettings.stereoDepthEngineDefaultsKey)
        XCTAssertEqual(
            ViewStereoSettings.currentStereoDepthEnginePreference(defaults: defaults),
            .auto
        )

        // 未導入時はすべての設定で WAFT-Stereo 無効（既存 RAFT768 と 100% 同一）
        for pref in StereoDepthEnginePreference.allCases {
            XCTAssertFalse(
                ViewStereoSettings.resolveShouldPreferWAFTStereo(preference: pref, isWAFTInstalled: false),
                "Uninstalled WAFT-Stereo must never activate for preference \(pref.rawValue)"
            )
        }

        // 導入済み時は .auto / .waftStereo のみ有効、.raft は無効
        XCTAssertTrue(ViewStereoSettings.resolveShouldPreferWAFTStereo(preference: .auto, isWAFTInstalled: true))
        XCTAssertTrue(ViewStereoSettings.resolveShouldPreferWAFTStereo(preference: .waftStereo, isWAFTInstalled: true))
        XCTAssertFalse(ViewStereoSettings.resolveShouldPreferWAFTStereo(preference: .raft, isWAFTInstalled: true))
    }

    // MARK: - 2. RAFT Prefetch Skip Logic (Avoid Double Inference)

    func testShouldPrefetchRAFTFlowSkipsDoubleInferenceWhenWAFTPreferred() {
        // 単眼 2D->3D モードでは常に不要
        XCTAssertFalse(ViewStereoViewModel.shouldPrefetchRAFTFlowForDepthPath(
            needsDepth: true, needsCrossEye: true, isDepthSynthesized: true,
            preference: .auto, isWAFTInstalled: false
        ))

        // Cross-Eye Patching 有効時は WAFT 導入済みでも RAFT 2D フローが必須
        XCTAssertTrue(ViewStereoViewModel.shouldPrefetchRAFTFlowForDepthPath(
            needsDepth: true, needsCrossEye: true, isDepthSynthesized: false,
            preference: .auto, isWAFTInstalled: true
        ))
        XCTAssertTrue(ViewStereoViewModel.shouldPrefetchRAFTFlowForDepthPath(
            needsDepth: false, needsCrossEye: true, isDepthSynthesized: false,
            preference: .auto, isWAFTInstalled: true
        ))

        // 深度のみ必要 + WAFT 導入済み + .auto / .waftStereo -> 事前 RAFT 推論をスキップ
        XCTAssertFalse(ViewStereoViewModel.shouldPrefetchRAFTFlowForDepthPath(
            needsDepth: true, needsCrossEye: false, isDepthSynthesized: false,
            preference: .auto, isWAFTInstalled: true
        ))
        XCTAssertFalse(ViewStereoViewModel.shouldPrefetchRAFTFlowForDepthPath(
            needsDepth: true, needsCrossEye: false, isDepthSynthesized: false,
            preference: .waftStereo, isWAFTInstalled: true
        ))

        // 深度のみ必要 + WAFT 未導入 or .raft 固定 -> 従来通り事前 RAFT 推論
        XCTAssertTrue(ViewStereoViewModel.shouldPrefetchRAFTFlowForDepthPath(
            needsDepth: true, needsCrossEye: false, isDepthSynthesized: false,
            preference: .auto, isWAFTInstalled: false
        ))
        XCTAssertTrue(ViewStereoViewModel.shouldPrefetchRAFTFlowForDepthPath(
            needsDepth: true, needsCrossEye: false, isDepthSynthesized: false,
            preference: .raft, isWAFTInstalled: true
        ))

        // 深度も Cross-Eye も不要
        XCTAssertFalse(ViewStereoViewModel.shouldPrefetchRAFTFlowForDepthPath(
            needsDepth: false, needsCrossEye: false, isDepthSynthesized: false,
            preference: .raft, isWAFTInstalled: false
        ))
    }

    // MARK: - 3. WAFT-Stereo Success Path, Swap Alignment & Zero Double-Shift

    func testResolveFullResDepthUsesWAFTStereoWithZeroDoubleShiftAndSwappedInputs() {
        let w = 64
        let h = 64
        let physL = makeSolidRGB(width: w, height: h, r: 210, g: 30, b: 30)
        let physR = makeSolidRGB(width: w, height: h, r: 30, g: 40, b: 220)
        var cardMask = [UInt8](repeating: 255, count: w * h)
        for y in 0..<8 {
            for x in 0..<w {
                cardMask[y * w + x] = 0
            }
        }
        let existingFlow = makeSplitHorizontalRAFTFlow(width: w, height: h, topDX: -10.0, bottomDX: 2.0)

        var capturedLeftR: UInt8 = 0
        var capturedRightB: UInt8 = 0
        var capturedHadFlow = false
        var fallbackCount = 0

        // (A) isSwapped = false, raftShiftDeltaX = 0.0
        let resZeroShift = StereoExportCoordinator.resolveFullResDepthForExportOrHandoff(
            physicalLeftRGB: physL,
            physicalRightRGB: physR,
            guidePrimaryRGB: physL,
            width: w,
            height: h,
            isSwapped: false,
            cardAlphaMask: cardMask,
            raftFlow: existingFlow,
            raftShiftDeltaX: 0.0,
            stereoDepthPreference: .auto,
            waftInstalledOverride: true,
            waftEstimatorOverride: { left, right, width, height, opts in
                capturedLeftR = left[0]
                capturedRightB = right[2]
                capturedHadFlow = (opts.existingRAFTFlowForDYGuard != nil)
                return self.makeSyntheticWAFTResult(
                    width: width,
                    height: height,
                    topDisparityPx: 12.0,
                    bottomDisparityPx: -4.0
                )
            },
            onFallbackNotice: { _ in fallbackCount += 1 }
        )

        guard let r0 = resZeroShift else {
            XCTFail("Expected WAFT-Stereo depth result")
            return
        }
        XCTAssertEqual(r0.sourceLabel, "WAFT-Stereo")
        XCTAssertEqual(fallbackCount, 0)
        XCTAssertEqual(capturedLeftR, 210)
        XCTAssertEqual(capturedRightB, 220)
        XCTAssertTrue(capturedHadFlow)
        XCTAssertEqual(r0.depthValues.count, w * h)

        // マスク外 (y < 8) は 0.0
        for y in 0..<8 {
            for x in 0..<w {
                XCTAssertEqual(r0.depthValues[y * w + x], 0.0, accuracy: 1e-6)
            }
        }
        // 前景 (上側 y=16..28) > 背景 (下側 y=40..56)
        var fgSum: Float = 0
        var bgSum: Float = 0
        var cnt = 0
        for y in 16..<28 {
            for x in 16..<48 {
                fgSum += r0.depthValues[y * w + x]
                bgSum += r0.depthValues[(y + 24) * w + x]
                cnt += 1
            }
        }
        XCTAssertGreaterThan(fgSum / Float(cnt), bgSum / Float(cnt) + 0.35)

        // (B) raftShiftDeltaX = 24.0 を渡しても WAFT 経路は二重シフトしない（zeroDisparityPlane 完全一致）
        let resNonZeroShift = StereoExportCoordinator.resolveFullResDepthForExportOrHandoff(
            physicalLeftRGB: physL,
            physicalRightRGB: physR,
            guidePrimaryRGB: physL,
            width: w,
            height: h,
            isSwapped: false,
            cardAlphaMask: cardMask,
            raftFlow: existingFlow,
            raftShiftDeltaX: 24.0,
            stereoDepthPreference: .auto,
            waftInstalledOverride: true,
            waftEstimatorOverride: { _, _, width, height, _ in
                self.makeSyntheticWAFTResult(
                    width: width,
                    height: height,
                    topDisparityPx: 12.0,
                    bottomDisparityPx: -4.0
                )
            }
        )
        XCTAssertEqual(resNonZeroShift?.sourceLabel, "WAFT-Stereo")
        XCTAssertEqual(resNonZeroShift?.zeroDisparityPlane ?? -1, r0.zeroDisparityPlane ?? -2, accuracy: 1e-6)

        // (C) isSwapped = true 時は物理 R が WAFT 左入力、物理 L が WAFT 右入力へスワップされる
        var swappedLeftB: UInt8 = 0
        var swappedRightR: UInt8 = 0
        let resSwapped = StereoExportCoordinator.resolveFullResDepthForExportOrHandoff(
            physicalLeftRGB: physL,
            physicalRightRGB: physR,
            guidePrimaryRGB: physR,
            width: w,
            height: h,
            isSwapped: true,
            cardAlphaMask: cardMask,
            raftFlow: existingFlow,
            raftShiftDeltaX: 0.0,
            stereoDepthPreference: .auto,
            waftInstalledOverride: true,
            waftEstimatorOverride: { left, right, width, height, _ in
                swappedLeftB = left[2]
                swappedRightR = right[0]
                return self.makeSyntheticWAFTResult(
                    width: width,
                    height: height,
                    topDisparityPx: 12.0,
                    bottomDisparityPx: -4.0
                )
            }
        )
        XCTAssertEqual(resSwapped?.sourceLabel, "WAFT-Stereo")
        XCTAssertEqual(swappedLeftB, 220, "When isSwapped == true, physical R must feed WAFT left input")
        XCTAssertEqual(swappedRightR, 210, "When isSwapped == true, physical L must feed WAFT right input")
    }

    // MARK: - 4. Automatic Fallback on Gate Anomaly & Inference Error

    func testResolveFullResDepthFallsBackToRAFTWhenWAFTUnreliable() {
        let w = 64
        let h = 64
        let rgb = makeSolidRGB(width: w, height: h, r: 120, g: 120, b: 120)
        // RAFT 規約: forwardX = x_R - x_L = -disparity (負が大きいほど手前; 物理妥当レンジ内 ±10% W)
        let raftFlow = makeSplitHorizontalRAFTFlow(width: w, height: h, topDX: -4.0, bottomDX: 2.0)
        var fallbackReasons: [String] = []

        let resolved = StereoExportCoordinator.resolveFullResDepthForExportOrHandoff(
            physicalLeftRGB: rgb,
            physicalRightRGB: rgb,
            guidePrimaryRGB: rgb,
            width: w,
            height: h,
            isSwapped: false,
            cardAlphaMask: nil,
            raftFlow: raftFlow,
            raftShiftDeltaX: 0.0,
            stereoDepthPreference: .auto,
            waftInstalledOverride: true,
            waftEstimatorOverride: { _, _, width, height, _ in
                self.makeSyntheticWAFTResult(
                    width: width,
                    height: height,
                    topDisparityPx: 10.0,
                    bottomDisparityPx: -2.0,
                    isReliable: false,
                    unreliableReason: "Gate 1: excessive vertical error"
                )
            },
            onFallbackNotice: { reason in fallbackReasons.append(reason) }
        )

        guard let out = resolved else {
            XCTFail("Expected fallback to RAFT depth")
            return
        }
        XCTAssertEqual(out.sourceLabel, "RAFT")
        XCTAssertEqual(fallbackReasons, ["Gate 1: excessive vertical error"])
        XCTAssertEqual(out.depthValues.count, w * h)
        XCTAssertGreaterThan(out.depthValues[16 * w + 32], out.depthValues[48 * w + 32] + 0.3)
    }

    func testResolveFullResDepthFallsBackToRAFTWhenWAFTThrowsError() {
        enum DummyError: LocalizedError {
            case simulatedFailure
            var errorDescription: String? { "Simulated WAFT failure" }
        }

        let w = 48
        let h = 48
        let rgb = makeSolidRGB(width: w, height: h, r: 100, g: 110, b: 120)
        let raftFlow = makeSplitHorizontalRAFTFlow(width: w, height: h, topDX: -8.0, bottomDX: 4.0)
        var fallbackReasons: [String] = []

        let resolved = StereoExportCoordinator.resolveFullResDepthForExportOrHandoff(
            physicalLeftRGB: rgb,
            physicalRightRGB: rgb,
            guidePrimaryRGB: rgb,
            width: w,
            height: h,
            isSwapped: false,
            cardAlphaMask: nil,
            raftFlow: raftFlow,
            raftShiftDeltaX: 0.0,
            stereoDepthPreference: .waftStereo,
            waftInstalledOverride: true,
            waftEstimatorOverride: { _, _, _, _, _ in
                throw DummyError.simulatedFailure
            },
            onFallbackNotice: { reason in fallbackReasons.append(reason) }
        )

        XCTAssertEqual(resolved?.sourceLabel, "RAFT")
        XCTAssertEqual(fallbackReasons, ["Simulated WAFT failure"])
    }

    // MARK: - 5. Explicit RAFT Mode & Monocular Bypass

    func testResolveFullResDepthRespectsRAFTPreferenceAndMonocularBypass() {
        let w = 48
        let h = 48
        let rgb = makeSolidRGB(width: w, height: h, r: 128, g: 128, b: 128)
        let raftFlow = makeSplitHorizontalRAFTFlow(width: w, height: h, topDX: -6.0, bottomDX: 2.0)
        var waftInvocations = 0

        let raftResult = StereoExportCoordinator.resolveFullResDepthForExportOrHandoff(
            physicalLeftRGB: rgb,
            physicalRightRGB: rgb,
            guidePrimaryRGB: rgb,
            width: w,
            height: h,
            isSwapped: false,
            cardAlphaMask: nil,
            raftFlow: raftFlow,
            stereoDepthPreference: .raft,
            waftInstalledOverride: true,
            waftEstimatorOverride: { _, _, width, height, _ in
                waftInvocations += 1
                return self.makeSyntheticWAFTResult(width: width, height: height, topDisparityPx: 8.0, bottomDisparityPx: -2.0)
            }
        )
        XCTAssertEqual(raftResult?.sourceLabel, "RAFT")
        XCTAssertEqual(waftInvocations, 0, ".raft preference must never invoke WAFT-Stereo")

        // 単眼 2D->3D 深度がある場合は WAFT も RAFT もバイパス
        let mono = [Float](repeating: 0.75, count: w * h)
        let monoResult = StereoExportCoordinator.resolveFullResDepthForExportOrHandoff(
            physicalLeftRGB: rgb,
            physicalRightRGB: rgb,
            guidePrimaryRGB: rgb,
            width: w,
            height: h,
            isSwapped: false,
            cardAlphaMask: nil,
            precomputedDepthValues: mono,
            precomputedDepthW: w,
            precomputedDepthH: h,
            raftFlow: raftFlow,
            stereoDepthPreference: .auto,
            waftInstalledOverride: true,
            waftEstimatorOverride: { _, _, width, height, _ in
                waftInvocations += 1
                return self.makeSyntheticWAFTResult(width: width, height: height, topDisparityPx: 8.0, bottomDisparityPx: -2.0)
            }
        )
        XCTAssertEqual(monoResult?.sourceLabel, "MonocularDepth")
        XCTAssertEqual(waftInvocations, 0)
    }

    // MARK: - 6. EN / JA Localization Keys Integrity

    func testStereoDepthLocalizationKeysExistAndHaveNoDuplicates() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let enURL = packageRoot.appendingPathComponent("Sources/ViewStereo/Resources/en.lproj/Localizable.strings")
        let jaURL = packageRoot.appendingPathComponent("Sources/ViewStereo/Resources/ja.lproj/Localizable.strings")

        let requiredKeys: [String] = [
            "stereo_depth_section_title",
            "stereo_depth_section_description",
            "stereo_depth_engine_picker_label",
            "stereo_depth_engine_auto",
            "stereo_depth_engine_waft",
            "stereo_depth_engine_raft",
            "stereo_depth_state_uninstalled",
            "stereo_depth_state_downloading",
            "stereo_depth_state_prewarming",
            "stereo_depth_state_ready_ane",
            "stereo_depth_state_ready_gpu",
            "stereo_depth_download_button",
            "stereo_depth_prewarm_button",
            "stereo_depth_prewarm_help",
            "stereo_depth_skip_prewarm_button",
            "stereo_depth_storage_format",
            "stereo_depth_gpu_fallback_hint",
            "stereo_depth_uninstalled_hint",
            "stereo_depth_delete_title",
            "stereo_depth_delete_message",
            "stereo_depth_deleted_notice",
            "stereo_depth_installed_notice",
            "stereo_depth_raft_fallback_suffix",
            "stereo_depth_raft_fallback_notice"
        ]

        let regex = try NSRegularExpression(pattern: #"^\s*"((?:\\.|[^"\\])*)"\s*="#, options: [.anchorsMatchLines])

        for (lang, url) in [("en", enURL), ("ja", jaURL)] {
            let text = try String(contentsOf: url, encoding: .utf8)
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            let matches = regex.matches(in: text, range: range)
            var counts: [String: Int] = [:]
            for m in matches {
                guard let keyRange = Range(m.range(at: 1), in: text) else { continue }
                let key = String(text[keyRange])
                counts[key, default: 0] += 1
            }
            let duplicates = counts.filter { $0.value > 1 }.keys.sorted()
            XCTAssertTrue(duplicates.isEmpty, "Duplicate keys in \(lang) Localizable.strings: \(duplicates)")

            guard let dict = NSDictionary(contentsOf: url) as? [String: String] else {
                XCTFail("Failed to parse \(lang) Localizable.strings as property list")
                return
            }
            for key in requiredKeys {
                let value = dict[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                XCTAssertFalse(value.isEmpty, "Missing or empty localization key '\(key)' in \(lang)")
            }
            XCTAssertTrue(dict["stereo_depth_storage_format"]?.contains("%@") == true)
        }
    }
}
