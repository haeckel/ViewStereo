import Foundation
import StereoStudioCore

/// ホストアプリ（`MACOSX_DEPLOYMENT_TARGET = 27.0`）側から XPC 言語 AI ランタイムの利用可否を判定し、
/// XPC クライアントを生成するファクトリ。
/// `ViewStereo` 本体は `CLiteRTLM` / `CoreAI.framework` に一切リンクせず、起動時の自動接続も行わない。
public enum ViewStereoLLMRuntimeFactory {
    public static func currentAvailability(
        model: StudioLanguageModel = .gemma4E2BCoreAI32K,
        preferredAppFolder: String = "ViewStereo",
        overrideAppSupportBaseURL: URL? = nil
    ) -> StudioLLMRuntimeAvailability {
        guard model.isInstalled(
            preferredAppFolder: preferredAppFolder,
            overrideAppSupportBaseURL: overrideAppSupportBaseURL
        ) else {
            return .modelNotInstalled
        }

        return .available
    }

    /// XPC クライアントを返す。
    /// 生成時点では XPC プロセスを起動せず、最初の `warmUp` / `generate` で遅延接続する。
    public static func makeServingClient() -> (any StudioLLMServing)? {
        ViewStereoLLMXPCClient()
    }
}

/// `ViewStereoLLMService.xpc`（macOS 27.0+）と通信するホスト側 `StudioLLMServing` 実装。
/// - `text_only` ⇔ `vision="gpu"` 切替時および `terminate()` 時は必ず旧 XPC プロセスを終了し、
///   `kill(pid, 0) == ESRCH`（タイムアウト付き）で旧 PID 消滅を確認してから新接続を起動する。
public final class ViewStereoLLMXPCClient: StudioLLMServing, @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NSXPCConnection? = nil
    private var activeServicePID: Int32? = nil
    private var loadedModeKey: String? = nil

    public init() {}

    deinit {
        terminateImmediatelySync()
    }

    public var lastKnownServicePID: Int32? {
        lock.withLock { activeServicePID }
    }

    private func ensureConnection() -> NSXPCConnection {
        lock.withLock {
            if let existing = connection {
                return existing
            }
            let conn = NSXPCConnection(serviceName: ViewStereoLLMXPCConstants.serviceName)
            conn.remoteObjectInterface = NSXPCInterface(with: ViewStereoLLMXPCProtocol.self)
            conn.interruptionHandler = { [weak self] in
                self?.clearConnectionReference(conn)
            }
            conn.invalidationHandler = { [weak self] in
                self?.clearConnectionReference(conn)
            }
            conn.resume()
            connection = conn
            return conn
        }
    }

    private func clearConnectionReference(_ target: NSXPCConnection) {
        lock.withLock {
            if connection === target {
                connection = nil
                loadedModeKey = nil
            }
        }
    }

    /// 旧 XPC プロセス PID が完全に終了（`ESRCH`）するまで最大 `timeoutSeconds` 待機する
    private static func waitForProcessExit(pid: Int32, timeoutSeconds: Double = 2.0) async {
        guard pid > 0 else { return }
        let deadline = CFAbsoluteTimeGetCurrent() + max(0.1, timeoutSeconds)
        while CFAbsoluteTimeGetCurrent() < deadline {
            errno = 0
            let rc = kill(pid, 0)
            if rc != 0 && errno == ESRCH {
                return
            }
            try? await Task.sleep(nanoseconds: 20_000_000) // 20 ms
        }
    }

    public func warmUp(
        modelPath: String,
        cacheDir: String,
        maxNumTokens: Int,
        timeoutSeconds: Double
    ) async throws -> Double {
        try await warmUp(
            modelPath: modelPath,
            cacheDir: cacheDir,
            maxNumTokens: maxNumTokens,
            visionBackend: nil,
            maxVisionTokens: nil,
            timeoutSeconds: timeoutSeconds
        )
    }

    public func warmUp(
        modelPath: String,
        cacheDir: String,
        maxNumTokens: Int,
        visionBackend: String?,
        maxVisionTokens: Int?,
        timeoutSeconds: Double
    ) async throws -> Double {
        guard StudioLanguageModel.validateCacheDirectoryPath(cacheDir) else {
            throw StudioLLMError.invalidCacheDirectory(cacheDir)
        }

        let normalizedVision = visionBackend?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let requestedModeKey = "\(normalizedVision)|\(maxVisionTokens ?? 0)"
        let needsRestartForModeSwitch: Bool = lock.withLock {
            guard let loaded = loadedModeKey else { return false }
            return loaded != requestedModeKey
        }
        if needsRestartForModeSwitch {
            await terminate()
        }

        let conn = ensureConnection()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let resumeLock = NSLock()
                var resumed = false
                func finishOnce(_ result: Result<Double, Error>) {
                    let shouldResume = resumeLock.withLock { () -> Bool in
                        if resumed { return false }
                        resumed = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(with: result)
                    }
                }

                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + max(1.0, timeoutSeconds))
                timer.setEventHandler { [weak self] in
                    timer.cancel()
                    self?.terminateImmediatelySync()
                    finishOnce(.failure(StudioLLMError.warmupTimedOut(seconds: Int(timeoutSeconds))))
                }
                timer.resume()

                guard let proxy = conn.remoteObjectProxyWithErrorHandler({ err in
                    timer.cancel()
                    finishOnce(.failure(StudioLLMError.xpcConnectionFailed(err.localizedDescription)))
                }) as? ViewStereoLLMXPCProtocol else {
                    timer.cancel()
                    finishOnce(.failure(StudioLLMError.xpcConnectionFailed("Failed to obtain XPC proxy")))
                    return
                }

                proxy.warmUp(
                    modelPath: modelPath,
                    cacheDir: cacheDir,
                    maxNumTokens: maxNumTokens,
                    visionBackend: normalizedVision,
                    maxVisionTokens: maxVisionTokens ?? 0
                ) { [weak self] ok, elapsed, servicePID, message in
                    timer.cancel()
                    if ok {
                        self?.lock.withLock {
                            if servicePID > 0 {
                                self?.activeServicePID = servicePID
                            }
                            self?.loadedModeKey = requestedModeKey
                        }
                        finishOnce(.success(elapsed))
                    } else if message.hasPrefix("MODE_SWITCH_REQUIRES_NEW_PROCESS") {
                        finishOnce(.failure(StudioLLMError.visionModeSwitchRequired(message)))
                    } else {
                        finishOnce(.failure(StudioLLMError.generationFailed(message)))
                    }
                }
            }
        } onCancel: {
            self.terminateImmediatelySync()
        }
    }

    public func generate(_ request: StudioLLMGenerationRequest) async throws -> StudioLLMGenerationResponse {
        let payload = ViewStereoLLMXPCRequestPayload(
            systemPrompt: request.systemPrompt,
            userPrompt: request.userPrompt,
            jsonSchema: request.jsonSchema,
            maxOutputTokens: request.maxOutputTokens,
            temperature: request.temperature,
            topK: request.topK,
            imagePath: request.imagePath,
            maxVisionTokens: request.maxVisionTokens
        )
        let reqData = try JSONEncoder().encode(payload)
        let conn = ensureConnection()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let resumeLock = NSLock()
                var resumed = false
                func finishOnce(_ result: Result<StudioLLMGenerationResponse, Error>) {
                    let shouldResume = resumeLock.withLock { () -> Bool in
                        if resumed { return false }
                        resumed = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(with: result)
                    }
                }

                guard let proxy = conn.remoteObjectProxyWithErrorHandler({ err in
                    finishOnce(.failure(StudioLLMError.xpcConnectionFailed(err.localizedDescription)))
                }) as? ViewStereoLLMXPCProtocol else {
                    finishOnce(.failure(StudioLLMError.xpcConnectionFailed("Failed to obtain XPC proxy")))
                    return
                }

                proxy.generate(requestJSONData: reqData) { respData in
                    do {
                        let resp = try JSONDecoder().decode(ViewStereoLLMXPCResponsePayload.self, from: respData)
                        if resp.ok {
                            finishOnce(.success(StudioLLMGenerationResponse(
                                text: resp.text,
                                finishReason: resp.finishReason,
                                elapsedSeconds: resp.elapsedSeconds
                            )))
                        } else if resp.errorMessage.hasPrefix("MODE_SWITCH_REQUIRES_NEW_PROCESS") {
                            finishOnce(.failure(StudioLLMError.visionModeSwitchRequired(resp.errorMessage)))
                        } else {
                            finishOnce(.failure(StudioLLMError.generationFailed(resp.errorMessage)))
                        }
                    } catch {
                        finishOnce(.failure(StudioLLMError.generationFailed("Invalid XPC response payload: \(error.localizedDescription)")))
                    }
                }
            }
        } onCancel: {
            Task { await self.cancelCurrentGeneration() }
        }
    }

    public func cancelCurrentGeneration() async {
        let conn: NSXPCConnection? = lock.withLock { connection }
        guard let conn else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ _ in
                continuation.resume()
            }) as? ViewStereoLLMXPCProtocol else {
                continuation.resume()
                return
            }
            proxy.cancelCurrentGeneration { _ in
                continuation.resume()
            }
        }
    }

    public func terminate() async {
        let (conn, oldPID): (NSXPCConnection?, Int32?) = lock.withLock {
            let c = connection
            let p = activeServicePID
            connection = nil
            activeServicePID = nil
            loadedModeKey = nil
            return (c, p)
        }
        if let conn {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeLock = NSLock()
                var done = false
                func finish() {
                    let go = resumeLock.withLock { () -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    if go { continuation.resume() }
                }
                if let proxy = conn.remoteObjectProxyWithErrorHandler({ _ in
                    finish()
                }) as? ViewStereoLLMXPCProtocol {
                    proxy.shutdown { _ in
                        finish()
                    }
                } else {
                    finish()
                }
            }
            conn.invalidate()
        }
        if let oldPID, oldPID > 0 {
            await Self.waitForProcessExit(pid: oldPID, timeoutSeconds: 2.0)
        }
    }

    public func terminateImmediatelySync() {
        let conn: NSXPCConnection? = lock.withLock {
            let c = connection
            connection = nil
            activeServicePID = nil
            loadedModeKey = nil
            return c
        }
        conn?.invalidate()
    }
}
