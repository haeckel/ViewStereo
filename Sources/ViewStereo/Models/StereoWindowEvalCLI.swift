import Foundation
import StereoCore

/// CLI ステレオウィンドウ評価ランナー (`--eval-window-dir`)
enum StereoWindowEvalCLI {

    static func runWindowEvalFromCLI(arguments: [String]) -> Int32 {
        guard let idx = arguments.firstIndex(of: "--eval-window-dir"), idx + 2 < arguments.count else {
            fputs("Usage: ViewStereo --eval-window-dir <inputDir> <outputDir>\n", stderr)
            return 1
        }
        let inputDir = URL(fileURLWithPath: arguments[idx + 1], isDirectory: true)
        let outputDir = URL(fileURLWithPath: arguments[idx + 2], isDirectory: true)
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        var items = WorkspaceScanner.collectBatchItems(
            from: [],
            rootFolder: inputDir,
            pairingMode: .auto,
            includeSubfolders: false,
            customOutputFolder: outputDir
        ).filter { !$0.isVideo }
        if let sIdx = arguments.firstIndex(of: "--stems"), sIdx + 1 < arguments.count {
            let filters = arguments[sIdx + 1].split(separator: ",").map { String($0) }
            items = items.filter { item in filters.contains(where: { item.baseName.contains($0) }) }
        }

        guard let renderer = try? MetalWarpRenderer() else {
            fputs("[WindowEval] ERROR: MetalWarpRenderer unavailable\n", stderr)
            return 1
        }

        print("[WindowEval] Processing \(items.count) items -> \(outputDir.path)...")
        fflush(stdout)

        var okCnt = 0, wvRiskCnt = 0, fwReqCnt = 0, failCnt = 0
        var sumMs = 0.0
        for (i, item) in items.enumerated() {
            autoreleasepool {
                guard let loaded = StereoBatchProcessor.loadBatchPair(item: item, cardMode: .keepArchBlack, useCoreML: true, interpretation: .auto) else {
                    failCnt += 1
                    return
                }
                if loaded.is2DPhoto {
                    failCnt += 1
                    return
                }
                let res = StereoAlignmentEngine.executeAlignmentPipeline(
                    lRGB: loaded.left,
                    rRGB: loaded.right,
                    width: loaded.width,
                    height: loaded.height,
                    useMask: true,
                    useSaliency: true,
                    keepAR: true,
                    colorMode: .left,
                    removeNoise: true,
                    preserveArch: loaded.preservedArch,
                    isCardSource: loaded.preservedArch || (loaded.mountContext != nil),
                    mountContext: loaded.mountContext,
                    renderer: renderer
                )
                switch res {
                case .failure:
                    failCnt += 1
                case .success(let out):
                    sumMs += out.elapsedMs
                    if out.windowDecision.hasWindowViolationRisk { wvRiskCnt += 1 }
                    if out.windowDecision.requiresFloatingWindow { fwReqCnt += 1 }
                    let saved = StereoExportCoordinator.saveBatchOutput(
                        out: out,
                        item: item,
                        srcWidth: loaded.width,
                        srcHeight: loaded.height,
                        outDir: outputDir,
                        layout: .grayAnaglyph,
                        imageFormat: .jpeg,
                        isSwapped: false,
                        frameStyle: .off,
                        cardConfig: StereoCardMountConfig(),
                        mountContext: loaded.mountContext,
                        restorationOptions: VintageRestorationOptions(),
                        detailOptions: StereoDetailRestorationOptions(deblurStrength: 0.0, textureProtection: 0.60),
                        colorOptions: StereoColorizationOptions(),
                        saveReport: false
                    )
                    if saved { okCnt += 1 } else { failCnt += 1 }
                    if (i + 1) % 30 == 0 || i + 1 == items.count {
                        print(String(format: "[WindowEval] %d/%d done (ok=%d fail=%d wvRisk=%d fwReq=%d avgAlign=%.1fms)",
                                     i + 1, items.count, okCnt, failCnt, wvRiskCnt, fwReqCnt, sumMs / Double(max(1, okCnt))))
                        fflush(stdout)
                    }
                }
            }
        }
        return 0
    }
}
