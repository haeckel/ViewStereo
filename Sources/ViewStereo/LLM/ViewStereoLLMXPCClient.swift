import Foundation
import StereoStudioCore

/// ホストアプリ（`MACOSX_DEPLOYMENT_TARGET = 14.0`）側から XPC 言語 AI ランタイムの利用可否を判定し、
/// macOS 27.0+ のみ XPC クライアントを生成するファクトリ。
/// `ViewStereo` 本体は `CLiteRTLM` / `CoreAI.framework` に一切リンクせず、起動時の自動接続も行わない。
public enum ViewStereoLLMRuntimeFactory {
    public static func currentAvailability(
        model: StudioLanguageModel = .gemma4E2BCoreAI32K,
        preferredAppFolder: String = "ViewStereo",
        overrideAppSupportBaseURL: URL? = nil
    ) -> StudioLLMRuntimeAvailability {
        guard #available(macOS 27.0, *) else {
            let v = ProcessInfo.processInfo.operatingSystemVersion
            let current = "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
            return .unsupportedOS(current: current, required: "macOS 27.0")
        }

        guard model.isInstalled(
            preferredAppFolder: preferredAppFolder,
            overrideAppSupportBaseURL: overrideAppSupportBaseURL
        ) else {
            return .modelNotInstalled
        }

        return .available
    }

    /// macOS 27.0+ のみ XPC クライアントを返す（macOS 14〜26 では `nil`）。
    /// 生成時点では XPC プロセスを起動せず、最初の `warmUp` / `generate` で遅延接続する。
    public static func makeServingClient() -> (any StudioLLMServing)? {
        guard #available(macOS 27.0, *) else {
            return nil
        }
        return ViewStereoLLMXPCClient()
    }
}

/// `ViewStereoLLMService.xpc`（macOS 27.0+）と通信するホスト側 `StudioLLMServing` 実装。
@available(macOS 27.0, *)
public final class ViewStereoLLMXPCClient: StudioLLMServing, @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NSXPCConnection? = nil

    public init() {}

    deinit {
        terminateImmediatelySync()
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
            }
        }
    }

    public func warmUp(
        modelPath: String,
        cacheDir: String,
        maxNumTokens: Int,
        timeoutSeconds: Double
    ) async throws -> Double {
        guard StudioLanguageModel.validateCacheDirectoryPath(cacheDir) else {
            throw StudioLLMError.invalidCacheDirectory(cacheDir)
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
                    maxNumTokens: maxNumTokens
                ) { ok, elapsed, message in
                    timer.cancel()
                    if ok {
                        finishOnce(.success(elapsed))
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
            topK: request.topK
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
        let conn: NSXPCConnection? = lock.withLock {
            let c = connection
            connection = nil
            return c
        }
        guard let conn else { return }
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

    public func terminateImmediatelySync() {
        let conn: NSXPCConnection? = lock.withLock {
            let c = connection
            connection = nil
            return c
        }
        conn?.invalidate()
    }
}
