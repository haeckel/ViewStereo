import Foundation
import StereoStudioCore
import XCTest
@testable import ViewStereo

@MainActor
final class StereoBatchArchivalPrepassTests: XCTestCase {
    private var tempBaseDir: URL!
    private var tempWorkspaceDir: URL!
    private var tempLibraryDir: URL!
    private var tempAppSupportDir: URL!
    private var savedUseCentral: Any?
    private var savedLibraryPath: Any?
    private var savedReleaseAfterGen: Any?

    override func setUp() async throws {
        try await super.setUp()
        let ud = UserDefaults.standard
        savedUseCentral = ud.object(forKey: "VS.useCentralLibrary")
        savedLibraryPath = ud.object(forKey: "VS.libraryURLPath")
        savedReleaseAfterGen = ud.object(forKey: "VS.releaseAIModelsAfterGeneration")

        tempBaseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StereoBatchArchivalPrepassTests-\(UUID().uuidString)", isDirectory: true)
        tempWorkspaceDir = tempBaseDir.appendingPathComponent("Workspace", isDirectory: true)
        tempLibraryDir = tempBaseDir.appendingPathComponent("Library.vslib", isDirectory: true)
        tempAppSupportDir = tempBaseDir.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWorkspaceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempLibraryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempAppSupportDir, withIntermediateDirectories: true)

        ud.set(true, forKey: "VS.useCentralLibrary")
        ud.set(tempLibraryDir.path, forKey: "VS.libraryURLPath")
        // releaseAfterGeneration == false でも Phase 1B 終了時に必ず 1 回シャットダウンされることを検証
        ud.set(false, forKey: "VS.releaseAIModelsAfterGeneration")

        // テスト用ダミーモデルを配置して availability.isAvailable == true にする
        let modelDir = tempAppSupportDir
            .appendingPathComponent("StereoStudio/Models", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        let dummyModelURL = modelDir.appendingPathComponent(StudioLanguageModel.gemma4E2BCoreAI32K.primaryFileName)
        try Data("dummy-gemma4".utf8).write(to: dummyModelURL)
    }

    override func tearDown() async throws {
        let ud = UserDefaults.standard
        if let v = savedUseCentral { ud.set(v, forKey: "VS.useCentralLibrary") } else { ud.removeObject(forKey: "VS.useCentralLibrary") }
        if let v = savedLibraryPath { ud.set(v, forKey: "VS.libraryURLPath") } else { ud.removeObject(forKey: "VS.libraryURLPath") }
        if let v = savedReleaseAfterGen { ud.set(v, forKey: "VS.releaseAIModelsAfterGeneration") } else { ud.removeObject(forKey: "VS.releaseAIModelsAfterGeneration") }
        if let tempBaseDir {
            try? FileManager.default.removeItem(at: tempBaseDir)
        }
        try await super.tearDown()
    }

    private final class MockBatchLLMServer: StudioLLMServing, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var warmUpCount: Int = 0
        private(set) var generateCount: Int = 0
        private(set) var terminateCount: Int = 0
        private(set) var receivedPrompts: [String] = []
        var onGenerate: (@Sendable (Int) -> Void)?

        func warmUp(
            modelPath: String,
            cacheDir: String,
            maxNumTokens: Int,
            timeoutSeconds: Double
        ) async throws -> Double {
            lock.withLock { warmUpCount += 1 }
            return 0.01
        }

        func warmUp(
            modelPath: String,
            cacheDir: String,
            maxNumTokens: Int,
            visionBackend: String?,
            maxVisionTokens: Int?,
            timeoutSeconds: Double
        ) async throws -> Double {
            lock.withLock { warmUpCount += 1 }
            return 0.01
        }

        func generate(_ request: StudioLLMGenerationRequest) async throws -> StudioLLMGenerationResponse {
            let count = lock.withLock { () -> Int in
                generateCount += 1
                receivedPrompts.append(request.userPrompt)
                return generateCount
            }
            onGenerate?(count)
            let json = """
            {"schemaVersion":1,"catalogNumber":null,"seriesName":null,"titleOriginal":"Card Title \(count)","titleJa":"カード題名 \(count)","captionSummaryJa":"説明 \(count)","locationOriginal":"Kyoto, Japan","countryISO":"JP","dateRange":null,"publisher":{"name":"Underwood & Underwood","offices":[],"patentOrCopyright":null},"subjects":["京都"],"languageDetected":"en","ocrCorrections":[],"evidence":{"titleSpan":"Front Caption","dateSpan":null,"publisherSpan":"Underwood","locationSpan":"Kyoto"}}
            """
            return StudioLLMGenerationResponse(text: json, finishReason: "stop", elapsedSeconds: 0.01)
        }

        func cancelCurrentGeneration() async {}

        func terminate() async {
            lock.withLock { terminateCount += 1 }
        }

        func terminateImmediatelySync() {
            lock.withLock { terminateCount += 1 }
        }
    }

    private func makeBatchItems(count: Int) throws -> [StereoBatchItem] {
        var items: [StereoBatchItem] = []
        for i in 1...count {
            let frontURL = tempWorkspaceDir.appendingPathComponent("card_\(i).jpg")
            let versoURL = tempWorkspaceDir.appendingPathComponent("card_\(i)_back.jpg")
            try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: frontURL)
            try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: versoURL)
            items.append(
                StereoBatchItem(
                    baseName: "card_\(i)",
                    displayLabel: "card_\(i).jpg",
                    leftURL: frontURL,
                    rightURL: nil,
                    versoURL: versoURL
                )
            )
        }
        return items
    }

    private func makeService(server: MockBatchLLMServer) -> ViewStereoLLMService {
        ViewStereoLLMService(
            model: .gemma4E2BCoreAI32K,
            preferredAppFolder: "ViewStereo",
            overrideAppSupportBaseURL: tempAppSupportDir,
            injectedServer: server,
            isSharedInstance: false
        )
    }

    func testPrepassMultipleCardsWarmsUpAndTerminatesOnceAndPropagatesVersoAndFrontOCR() async throws {
        let items = try makeBatchItems(count: 3)
        let server = MockBatchLLMServer()
        let service = makeService(server: server)
        let vm = ViewStereoViewModel()

        let result = await vm.runArchivalBatchPrepass(
            items: items,
            folder: tempWorkspaceDir,
            llmService: service,
            frontOCRProvider: { item, _, _, _, _ in
                ViewStereoViewModel.BatchFrontOCRResult(
                    bottomCaption: "Front Caption for \(item.baseName)",
                    leftMargin: "Underwood & Underwood",
                    rightMargin: ""
                )
            },
            versoOCRProvider: { versoURL, _ in
                VersoOCRAnalysisResult(
                    rawText: "Verso historical description from \(versoURL.lastPathComponent)",
                    detectedRotationDeg: 0,
                    appliedRotationDeg: 0,
                    averageConfidence: 0.95,
                    isLikelyCatalogList: false,
                    detectedColumnCount: 1,
                    elapsedMilliseconds: 10
                )
            }
        )

        XCTAssertFalse(result.wasCancelled)
        XCTAssertTrue(result.didStartLLMSession)
        XCTAssertEqual(result.frontOCRCount, 3)
        XCTAssertEqual(result.versoOCRCount, 3)
        XCTAssertEqual(result.llmExtractedCount, 3)
        XCTAssertEqual(result.cacheHitCount, 0)

        // 複数枚でも warmUp 1 回・terminate 1 回のみ（カード毎リロード 0 回）
        XCTAssertEqual(server.warmUpCount, 1)
        XCTAssertEqual(server.generateCount, 3)
        XCTAssertEqual(server.terminateCount, 1)

        // 裏面テキスト＋表面テキストが LLM へ渡り、.vslib/auto/ へ保存されていること
        XCTAssertEqual(server.receivedPrompts.count, 3)
        XCTAssertTrue(server.receivedPrompts[0].contains("Verso historical description from card_1_back.jpg"))
        XCTAssertTrue(server.receivedPrompts[0].contains("Front Caption for card_1"))

        for i in 1...3 {
            let key = "card_\(i).jpg"
            let cachedLLM = vm.archivalLLMMap[key]
            XCTAssertNotNil(cachedLLM)
            XCTAssertTrue(cachedLLM?.sourceInputText?.contains("card_\(i)_back.jpg") == true)
            // 初見カードの表面 OCR は "ocr_only" で保存され、未検証ステータスを汚さないこと
            let ver = vm.initialVerificationsMap[key]
            XCTAssertEqual(ver?.statusKind, "ocr_only")
            XCTAssertNil(ver.flatMap { StereoBatchProcessor.workspaceStatus(for: $0) })
        }

        // ディスク (.vslib/auto/) からの再読み込み確認
        let reloaded = WorkspaceFolderSettingsStore.load(from: tempWorkspaceDir)
        XCTAssertEqual(reloaded?.archivalLLMByKey?.count, 3)
        XCTAssertEqual(reloaded?.versoOCRByKey?.count, 3)
    }

    func testPrepassAllCachedSkipsLLMStartupAndShutdownCompletely() async throws {
        let items = try makeBatchItems(count: 2)
        let firstServer = MockBatchLLMServer()
        let firstService = makeService(server: firstServer)
        let vm = ViewStereoViewModel()

        // 1 回目: 全件解析してキャッシュを作成
        _ = await vm.runArchivalBatchPrepass(
            items: items,
            folder: tempWorkspaceDir,
            llmService: firstService,
            frontOCRProvider: { item, _, _, _, _ in
                ViewStereoViewModel.BatchFrontOCRResult(
                    bottomCaption: "Cached Front \(item.baseName)",
                    leftMargin: "",
                    rightMargin: ""
                )
            },
            versoOCRProvider: { versoURL, _ in
                VersoOCRAnalysisResult(
                    rawText: "Cached Verso \(versoURL.lastPathComponent)",
                    detectedRotationDeg: 0,
                    appliedRotationDeg: 0,
                    averageConfidence: 0.95,
                    isLikelyCatalogList: false,
                    detectedColumnCount: 1,
                    elapsedMilliseconds: 10
                )
            }
        )
        XCTAssertEqual(firstServer.warmUpCount, 1)
        XCTAssertEqual(firstServer.terminateCount, 1)

        // 2 回目: 全件キャッシュ済みなら LLM 起動・推論・終了すべて 0 回
        let secondServer = MockBatchLLMServer()
        let secondService = makeService(server: secondServer)
        let secondResult = await vm.runArchivalBatchPrepass(
            items: items,
            folder: tempWorkspaceDir,
            llmService: secondService,
            frontOCRProvider: { _, _, _, _, _ in
                XCTFail("Front OCR should not run when cached")
                return nil
            },
            versoOCRProvider: { _, _ in
                XCTFail("Verso OCR should not run when cached")
                throw CancellationError()
            }
        )

        XCTAssertFalse(secondResult.wasCancelled)
        XCTAssertFalse(secondResult.didStartLLMSession)
        XCTAssertEqual(secondResult.cacheHitCount, 2)
        XCTAssertEqual(secondResult.llmExtractedCount, 0)
        XCTAssertEqual(secondServer.warmUpCount, 0)
        XCTAssertEqual(secondServer.generateCount, 0)
        XCTAssertEqual(secondServer.terminateCount, 0)
    }

    func testPrepassCancellationShutsDownSessionOnceAndPreservesCompletedCards() async throws {
        let items = try makeBatchItems(count: 3)
        let server = MockBatchLLMServer()
        let service = makeService(server: server)
        let vm = ViewStereoViewModel()

        final class TaskBox: @unchecked Sendable {
            private let lock = NSLock()
            private var task: Task<ViewStereoViewModel.ArchivalBatchPrepassResult, Never>?
            func set(_ t: Task<ViewStereoViewModel.ArchivalBatchPrepassResult, Never>) {
                lock.withLock { task = t }
            }
            func cancel() {
                lock.withLock { task?.cancel() }
            }
        }
        let taskBox = TaskBox()
        server.onGenerate = { callIndex in
            if callIndex == 1 {
                taskBox.cancel()
            }
        }

        let task = Task { @MainActor in
            await vm.runArchivalBatchPrepass(
                items: items,
                folder: tempWorkspaceDir,
                llmService: service,
                frontOCRProvider: { item, _, _, _, _ in
                    ViewStereoViewModel.BatchFrontOCRResult(
                        bottomCaption: "Front \(item.baseName)",
                        leftMargin: "",
                        rightMargin: ""
                    )
                },
                versoOCRProvider: { versoURL, _ in
                    VersoOCRAnalysisResult(
                        rawText: "Verso \(versoURL.lastPathComponent)",
                        detectedRotationDeg: 0,
                        appliedRotationDeg: 0,
                        averageConfidence: 0.95,
                        isLikelyCatalogList: false,
                        detectedColumnCount: 1,
                        elapsedMilliseconds: 10
                    )
                }
            )
        }
        taskBox.set(task)
        let result = await task.value

        XCTAssertTrue(result.wasCancelled)
        XCTAssertTrue(result.didStartLLMSession)
        XCTAssertEqual(result.llmExtractedCount, 1)
        // 途中キャンセルでも必ず 1 回シャットダウンされること
        XCTAssertEqual(server.warmUpCount, 1)
        XCTAssertEqual(server.generateCount, 1)
        XCTAssertEqual(server.terminateCount, 1)

        // 1 枚目は .vslib/auto/ に永続化済みで、2・3 枚目は未処理
        XCTAssertNotNil(vm.archivalLLMMap["card_1.jpg"])
        XCTAssertNil(vm.archivalLLMMap["card_2.jpg"])
        XCTAssertNil(vm.archivalLLMMap["card_3.jpg"])
        let reloaded = WorkspaceFolderSettingsStore.load(from: tempWorkspaceDir)
        XCTAssertNotNil(reloaded?.archivalLLMByKey?["card_1.jpg"])
        XCTAssertNil(reloaded?.archivalLLMByKey?["card_2.jpg"])
    }
}
