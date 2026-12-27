import Foundation
import ImageIO
import StereoStudioCore
import XCTest
@testable import ViewStereo

final class StereoRAFTDisparityAndDepthTests: XCTestCase {

    private func makeSyntheticFlowAndRGB(
        width w: Int,
        height h: Int,
        isPseudoscopicPhysical: Bool = false
    ) -> (leftRGB: [UInt8], rightRGB: [UInt8], flow: StudioRAFTFlowResult) {
        var leftRGB = [UInt8](repeating: 0, count: w * h * 3)
        var rightRGB = [UInt8](repeating: 0, count: w * h * 3)
        let n = w * h
        let bgSign: Float = isPseudoscopicPhysical ? -1.0 : 1.0
        let fgParallax: Float = -10.0 * bgSign
        let bgParallax: Float = +8.0 * bgSign

        var fX = [Float](repeating: bgParallax, count: n)
        let fY = [Float](repeating: 0.0, count: n)
        var bX = [Float](repeating: -bgParallax, count: n)
        let bY = [Float](repeating: 0.0, count: n)
        let fb = [Float](repeating: 0.1, count: n)

        for y in 0..<h {
            for x in 0..<w {
                let isFG = (x >= w / 3 && x < (2 * w) / 3 && y >= h / 4 && y < (3 * h) / 4)
                let idx = (y * w + x) * 3
                leftRGB[idx] = isFG ? 225 : 40
                leftRGB[idx + 1] = isFG ? 90 : 75
                leftRGB[idx + 2] = isFG ? 65 : 150
                rightRGB[idx] = leftRGB[idx]
                rightRGB[idx + 1] = leftRGB[idx + 1]
                rightRGB[idx + 2] = leftRGB[idx + 2]

                if isFG {
                    if isPseudoscopicPhysical {
                        // 擬立体: 物理 R（＝スワップ後表示左眼）の中央に前景を配置
                        bX[y * w + x] = -10.0
                        let xL = x - 10
                        if xL >= 0 && xL < w {
                            fX[y * w + xL] = +10.0
                        }
                    } else {
                        fX[y * w + x] = fgParallax
                        let xR = x + Int(fgParallax)
                        if xR >= 0 && xR < w {
                            bX[y * w + xR] = -fgParallax
                        }
                    }
                }
            }
        }
        let geom = StudioRAFTResamplingGeometry(sourceWidth: w, sourceHeight: h, bucketWidth: w, bucketHeight: h)
        let flow = StudioRAFTFlowResult(
            flowWidth: w, flowHeight: h, sourceWidth: w, sourceHeight: h,
            geometry: geom, forwardX: fX, forwardY: fY, backwardX: bX, backwardY: bY,
            fbConsistencyError: fb, usedMetalCorrelation: false, elapsedMs: 0
        )
        return (leftRGB, rightRGB, flow)
    }

    @MainActor
    func testSharedRAFTFlowCacheDisparityMetricsAndSwapNoDoubleInversion() {
        let w = 192, h = 192

        // (A) 正立体 (isSwapped == false): 近景 = -10px, 遠景 = +8px
        let normal = makeSyntheticFlowAndRGB(width: w, height: h, isPseudoscopicPhysical: false)
        let vm = ViewStereoViewModel()
        vm.configureAlignedStateForColorTesting(leftRGB: normal.leftRGB, rightRGB: normal.rightRGB, width: w, height: h)
        vm.isSwapped = false
        vm.storeCachedRAFTFlow(normal.flow, refWidth: w, refHeight: h, refWindowShiftX: 0.0)
        XCTAssertTrue(vm.refreshRAFTDisparityMetricsIfAvailable())
        XCTAssertEqual(vm.nearParallaxPercent, -10.0 / Double(w) * 100.0, accuracy: 0.4)
        XCTAssertEqual(vm.farParallaxPercent, 8.0 / Double(w) * 100.0, accuracy: 0.4)

        // Δtx = +6.0 で奥へシフト（near=-4px, far=+14px）
        vm.windowShiftX = 6.0
        XCTAssertTrue(vm.refreshRAFTDisparityMetricsIfAvailable())
        XCTAssertEqual(vm.nearParallaxPercent, -4.0 / Double(w) * 100.0, accuracy: 0.4)
        XCTAssertEqual(vm.farParallaxPercent, 14.0 / Double(w) * 100.0, accuracy: 0.4)

        // (B) 擬立体をスワップ補正 (isSwapped == true): 二重反転せず近景 = -10px, 遠景 = +8px のまま！
        let pseudo = makeSyntheticFlowAndRGB(width: w, height: h, isPseudoscopicPhysical: true)
        vm.configureAlignedStateForColorTesting(leftRGB: pseudo.leftRGB, rightRGB: pseudo.rightRGB, width: w, height: h)
        vm.isSwapped = true
        vm.storeCachedRAFTFlow(pseudo.flow, refWidth: w, refHeight: h, refWindowShiftX: 0.0)
        XCTAssertTrue(vm.refreshRAFTDisparityMetricsIfAvailable())
        XCTAssertEqual(vm.nearParallaxPercent, -10.0 / Double(w) * 100.0, accuracy: 0.4)
        XCTAssertEqual(vm.farParallaxPercent, 8.0 / Double(w) * 100.0, accuracy: 0.4)
    }

    func testExportDepthMap16AndRGBD16SideBySideAndStudioHandoff() throws {
        let w = 192, h = 192
        let sample = makeSyntheticFlowAndRGB(width: w, height: h, isPseudoscopicPhysical: false)

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ViewStereoDepthExport_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 1. Depth Map (16-bit PNG) 書き出し
        let depthURL = tmpDir.appendingPathComponent("card_depth.png")
        let okDepth = StereoExportCoordinator.renderAndSaveSingleFile(
            left: sample.leftRGB, right: sample.rightRGB,
            width: w, height: h,
            style: .off, layout: .depthMap16, imageFormat: .png, isSwapped: false,
            raftFlow: sample.flow,
            to: depthURL
        )
        XCTAssertTrue(okDepth)
        guard let dSrc = CGImageSourceCreateWithURL(depthURL as CFURL, nil),
              let dCG = CGImageSourceCreateImageAtIndex(dSrc, 0, nil),
              let decodedDepth = RGBDImageCodec.extractNormalizedDisparity(from: dCG) else {
            XCTFail("Failed to decode exported 16-bit depth PNG")
            return
        }
        XCTAssertEqual(dCG.bitsPerComponent, 16)
        XCTAssertGreaterThan(decodedDepth[(h / 2) * w + (w / 2)], 0.85, "Foreground center must be white (~1.0)")
        XCTAssertLessThan(decodedDepth[12 * w + 12], 0.15, "Background corner must be black (~0.0)")

        // 2. RGB+D (16-bit SBS PNG) 書き出し → RGBDImageCodec 自動分離互換チェック
        let rgbdURL = tmpDir.appendingPathComponent("card_rgbd.png")
        let okRGBD = StereoExportCoordinator.renderAndSaveSingleFile(
            left: sample.leftRGB, right: sample.rightRGB,
            width: w, height: h,
            style: .off, layout: .rgbd, imageFormat: .png, isSwapped: false,
            raftFlow: sample.flow,
            to: rgbdURL
        )
        XCTAssertTrue(okRGBD)
        guard let split = RGBDImageCodec.autoSplitRGBDFileIfApplicable(url: rgbdURL) else {
            XCTFail("Exported *_rgbd.png must pass RGBDImageCodec.autoSplitRGBDFileIfApplicable")
            return
        }
        XCTAssertEqual(split.width, w)
        XCTAssertEqual(split.height, h)
        XCTAssertGreaterThan(split.disparityValues[(h / 2) * w + (w / 2)], 0.85)
        XCTAssertLessThan(split.disparityValues[12 * w + 12], 0.15)

        // 3. Studio Handoff パッケージ書き出し → DepthStereo / SplatStereo 極性自動変換確認
        guard let resolved = StereoExportCoordinator.resolveFullResDepthForExportOrHandoff(
            physicalLeftRGB: sample.leftRGB,
            physicalRightRGB: sample.rightRGB,
            guidePrimaryRGB: sample.leftRGB,
            width: w, height: h,
            isSwapped: false,
            cardAlphaMask: nil,
            raftFlow: sample.flow
        ) else {
            XCTFail("Expected resolved RAFT depth for Handoff")
            return
        }
        XCTAssertEqual(resolved.sourceLabel, "RAFT")
        let written = try StereoExportCoordinator.writeStudioHandoffPackage(
            primaryRGB: sample.leftRGB, width: w, height: h,
            title: "Card01", windowShiftX: 0.0, isDepthSynthesized: false,
            depthValues: resolved.depthValues,
            zeroDisparityPlaneOverride: resolved.zeroDisparityPlane,
            depthSourceLabel: resolved.sourceLabel,
            stagingRootURL: tmpDir
        )

        let dsPkg = try StudioHandoffManager.readPackage(id: written.id, targetConvention: .depthNearLow, stagingRootURL: tmpDir)
        let ssPkg = try StudioHandoffManager.readPackage(id: written.id, targetConvention: .disparityNearHigh, stagingRootURL: tmpDir)
        XCTAssertEqual(dsPkg.payload.metadata?["depthSource"], "RAFT")
        XCTAssertLessThan(dsPkg.depthValues?[(h / 2) * w + (w / 2)] ?? 1.0, 0.15, "DepthStereo expects foreground near 0.0")
        XCTAssertGreaterThan(ssPkg.depthValues?[(h / 2) * w + (w / 2)] ?? 0.0, 0.85, "SplatStereo expects foreground near 1.0")
    }

    @MainActor
    func testSingleEyeDepthModeBypassesRAFTAndUsesMonocularDepth() async {
        let w = 64, h = 64
        let rgb = [UInt8](repeating: 120, count: w * h * 3)
        let vm = ViewStereoViewModel()
        vm.configureAlignedStateForColorTesting(
            leftRGB: rgb, rightRGB: rgb, width: w, height: h,
            reconstructionMode: .singleEyeDepth(.left)
        )
        let flow = await vm.resolveOrEstimateRAFTFlowForCurrentAlignedPair(releaseAfterInference: true)
        XCTAssertNil(flow, "Single-eye 2D->3D mode must not run RAFT flow")

        let monoDepth = [Float](repeating: 0.72, count: 32 * 32)
        let resolved = StereoExportCoordinator.resolveFullResDepthForExportOrHandoff(
            physicalLeftRGB: rgb, physicalRightRGB: rgb, guidePrimaryRGB: rgb,
            width: w, height: h, isSwapped: false, cardAlphaMask: nil,
            precomputedDepthValues: monoDepth, precomputedDepthW: 32, precomputedDepthH: 32,
            raftFlow: nil
        )
        XCTAssertEqual(resolved?.sourceLabel, "MonocularDepth")
        XCTAssertEqual(resolved?.depthValues.count, w * h)
        XCTAssertEqual(resolved?.depthValues[100] ?? 0, 0.72, accuracy: 1e-4)
    }
}
