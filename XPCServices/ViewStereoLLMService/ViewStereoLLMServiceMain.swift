import CLiteRTLM
import Foundation

/// `CLiteRTLM_mac.xcframework`（v0.21.0、arm64 thin）を直接ラップする macOS 27.0+ 専用 XPC Service。
/// - 既定はテキスト専用（`vision=nil, audio=nil`）、オンデマンド時のみ `vision="gpu"`（Metal 3 / MLDrift, 280 tokens 固定）
/// - 同一 XPC プロセス内でのモード切替（`engine_delete` → 再生成）は GPU 領域 ~681 MB 残留を防ぐため禁止
/// - `cache_dir` に `":memory"` / `":nocache"` を渡すことを厳格に拒否（Issue #5219 回避）
/// - `shutdown` 時は即座に新規接続・新規リクエストを拒否し、reply 配送直後に無条件即時 `exit(0)` で 0 MB へリセットする
final class ViewStereoLLMServiceImpl: NSObject, ViewStereoLLMXPCProtocol {
    private static let fixedGemma4VisionTokens: Int32 = 280

    private let engineQueue = DispatchQueue(label: "jp.p-media.ViewStereo.LLMService.engine")
    private let activeConvLock = NSLock()
    private var activeConversation: OpaquePointer? = nil
    private let shutdownStateLock = NSLock()
    private var shuttingDown: Bool = false

    private var engine: OpaquePointer? = nil
    private var loadedSignature: String = ""
    private var loadedVisionBackend: String = ""

    var onShutdownRequested: (() -> Void)? = nil
    var onShutdownCompleted: (() -> Void)? = nil

    private func isShuttingDown() -> Bool {
        shutdownStateLock.withLock { shuttingDown }
    }

    private func lastError(_ fallback: String, status: LiteRtLmStatusCode) -> String {
        if let cStr = litert_lm_get_last_error_message() {
            return "status=\(status.rawValue): \(String(cString: cStr))"
        }
        return "status=\(status.rawValue): \(fallback)"
    }

    private func isValidCacheDir(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.hasPrefix("/") else { return false }
        if trimmed == ":memory" || trimmed == ":nocache" || trimmed.hasPrefix(":") {
            return false
        }
        return true
    }

    func ping(withReply reply: @escaping (String, Int32) -> Void) {
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        reply("pong from ViewStereoLLMService (macOS \(osVer))", getpid())
    }

    func warmUp(
        modelPath: String,
        cacheDir: String,
        maxNumTokens: Int,
        visionBackend: String,
        maxVisionTokens: Int,
        withReply reply: @escaping (Bool, Double, Int32, String) -> Void
    ) {
        let pid = getpid()
        guard !isShuttingDown() else {
            reply(false, 0.0, pid, "SHUTTING_DOWN: Service is terminating; reconnect for a new process.")
            return
        }

        let normalizedVision = visionBackend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalizedVision.isEmpty || normalizedVision == "gpu" else {
            reply(false, 0.0, pid, "UNSUPPORTED_VISION_BACKEND: Only empty (text_only) or 'gpu' is supported, got '\(visionBackend)'.")
            return
        }

        if normalizedVision == "gpu" {
            // 現行モデル＋v0.21.0 の制約により 280 固定（140 はプリプロセッサ不整合、560 はモデル未内蔵）
            if maxVisionTokens != 0 && maxVisionTokens != Int(Self.fixedGemma4VisionTokens) {
                reply(false, 0.0, pid, "INVALID_VISION_TOKEN_BUDGET: Gemma 4 CoreAI requires fixed 280 vision tokens (got \(maxVisionTokens)).")
                return
            }
        }

        engineQueue.async {
            guard !self.isShuttingDown() else {
                reply(false, 0.0, pid, "SHUTTING_DOWN: Service is terminating.")
                return
            }

            guard self.isValidCacheDir(cacheDir) else {
                reply(false, 0.0, pid, "Invalid cacheDir (':memory' or relative path forbidden): \(cacheDir)")
                return
            }

            let effectiveMaxTokens = maxNumTokens > 0 ? maxNumTokens : 32_768
            let effectiveVisionTokens = normalizedVision == "gpu" ? Int(Self.fixedGemma4VisionTokens) : 0
            let sig = "\(modelPath)|\(cacheDir)|\(effectiveMaxTokens)|\(normalizedVision)|\(effectiveVisionTokens)"
            if self.engine != nil && self.loadedSignature == sig {
                reply(true, 0.0, pid, "reused (pid=\(pid))")
                return
            }

            // 同一プロセス内でのモード切替（engine_delete → 再生成）は GPU 領域 ~681 MB 残留を防ぐため厳禁
            if self.engine != nil {
                reply(
                    false,
                    0.0,
                    pid,
                    "MODE_SWITCH_REQUIRES_NEW_PROCESS: Loaded vision='\(self.loadedVisionBackend)' cannot switch in-process to '\(normalizedVision)'."
                )
                return
            }

            let t0 = CFAbsoluteTimeGetCurrent()
            _ = litert_lm_set_min_log_level(kLiteRtLmLogSeverityWarning)

            var settings: OpaquePointer? = nil
            let visionArg: String? = normalizedVision.isEmpty ? nil : normalizedVision
            var st: LiteRtLmStatusCode
            if let visionArg {
                st = visionArg.withCString { vPtr in
                    litert_lm_engine_settings_create(modelPath, "npu", vPtr, nil, &settings)
                }
            } else {
                st = litert_lm_engine_settings_create(modelPath, "npu", nil, nil, &settings)
            }
            guard st == kLiteRtLmStatusOk, let settings else {
                reply(false, CFAbsoluteTimeGetCurrent() - t0, pid, self.lastError("engine_settings_create failed", status: st))
                return
            }
            defer { litert_lm_engine_settings_delete(settings) }

            st = litert_lm_engine_settings_set_max_num_tokens(settings, Int32(effectiveMaxTokens))
            if st != kLiteRtLmStatusOk {
                reply(false, CFAbsoluteTimeGetCurrent() - t0, pid, self.lastError("set_max_num_tokens failed", status: st))
                return
            }

            if normalizedVision == "gpu" {
                st = litert_lm_engine_settings_set_max_vision_tokens_per_image(settings, Self.fixedGemma4VisionTokens)
                if st != kLiteRtLmStatusOk {
                    reply(false, CFAbsoluteTimeGetCurrent() - t0, pid, self.lastError("set_max_vision_tokens_per_image failed", status: st))
                    return
                }
            }

            st = litert_lm_engine_settings_set_cache_dir(settings, cacheDir)
            if st != kLiteRtLmStatusOk {
                reply(false, CFAbsoluteTimeGetCurrent() - t0, pid, self.lastError("set_cache_dir failed", status: st))
                return
            }

            var specCfg: OpaquePointer? = nil
            if litert_lm_speculative_decoding_config_create(&specCfg) == kLiteRtLmStatusOk, let specCfg {
                defer { litert_lm_speculative_decoding_config_delete(specCfg) }
                _ = litert_lm_speculative_decoding_config_set_mode(specCfg, kLiteRtLmSpeculativeDecodingModeOn)
                _ = litert_lm_engine_settings_set_speculative_decoding_config(settings, specCfg)
            }

            var newEngine: OpaquePointer? = nil
            st = litert_lm_engine_create(settings, &newEngine)
            let elapsed = CFAbsoluteTimeGetCurrent() - t0
            guard st == kLiteRtLmStatusOk, let newEngine else {
                reply(false, elapsed, pid, self.lastError("engine_create failed", status: st))
                return
            }

            self.engine = newEngine
            self.loadedSignature = sig
            self.loadedVisionBackend = normalizedVision
            reply(true, elapsed, pid, "ok (pid=\(pid), vision=\(normalizedVision.isEmpty ? "nil" : normalizedVision))")
        }
    }

    func generate(
        requestJSONData: Data,
        withReply reply: @escaping (Data) -> Void
    ) {
        engineQueue.async {
            func replyError(_ message: String, elapsed: Double = 0.0) {
                let payload = ViewStereoLLMXPCResponsePayload(
                    ok: false,
                    text: "",
                    finishReason: "error",
                    elapsedSeconds: elapsed,
                    errorMessage: message
                )
                let data = (try? JSONEncoder().encode(payload)) ?? Data()
                reply(data)
            }

            guard !self.isShuttingDown() else {
                replyError("SHUTTING_DOWN: Service is terminating.")
                return
            }

            guard let engine = self.engine else {
                replyError("Engine is not initialized. Call warmUp first.")
                return
            }

            guard let req = try? JSONDecoder().decode(ViewStereoLLMXPCRequestPayload.self, from: requestJSONData) else {
                replyError("Invalid request JSON payload.")
                return
            }

            let trimmedImagePath = req.imagePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hasImage = !trimmedImagePath.isEmpty
            if hasImage {
                guard self.loadedVisionBackend == "gpu" else {
                    replyError("MODE_SWITCH_REQUIRES_NEW_PROCESS: Image request received while engine is in text_only mode.")
                    return
                }
                if let reqTokens = req.maxVisionTokens, reqTokens != Int(Self.fixedGemma4VisionTokens) {
                    replyError("INVALID_VISION_TOKEN_BUDGET: Gemma 4 CoreAI requires 280 vision tokens (got \(reqTokens)).")
                    return
                }
                guard FileManager.default.isReadableFile(atPath: trimmedImagePath) else {
                    replyError("Image file is not readable at path: \(trimmedImagePath)")
                    return
                }
            }

            let t0 = CFAbsoluteTimeGetCurrent()

            var sessionCfg: OpaquePointer? = nil
            var st = litert_lm_session_config_create(&sessionCfg)
            guard st == kLiteRtLmStatusOk, let sessionCfg else {
                replyError(self.lastError("session_config_create failed", status: st))
                return
            }
            defer { litert_lm_session_config_delete(sessionCfg) }

            var sampler: OpaquePointer? = nil
            if litert_lm_sampler_params_create(kLiteRtLmSamplerTypeUnspecified, &sampler) == kLiteRtLmStatusOk, let sampler {
                defer { litert_lm_sampler_params_delete(sampler) }
                if req.topK > 0 {
                    _ = litert_lm_sampler_params_set_top_k(sampler, Int32(req.topK))
                }
                if req.temperature >= 0 {
                    _ = litert_lm_sampler_params_set_temperature(sampler, req.temperature)
                }
                _ = litert_lm_session_config_set_sampler_params(sessionCfg, sampler)
            }

            if req.maxOutputTokens > 0 {
                _ = litert_lm_session_config_set_max_output_tokens(sessionCfg, Int32(req.maxOutputTokens))
            }

            var convCfg: OpaquePointer? = nil
            st = litert_lm_conversation_config_create(&convCfg)
            guard st == kLiteRtLmStatusOk, let convCfg else {
                replyError(self.lastError("conversation_config_create failed", status: st))
                return
            }
            defer { litert_lm_conversation_config_delete(convCfg) }

            _ = litert_lm_conversation_config_set_session_config(convCfg, sessionCfg)

            if !req.systemPrompt.isEmpty {
                let sysArr: [[String: Any]] = [["type": "text", "text": req.systemPrompt]]
                if let data = try? JSONSerialization.data(withJSONObject: sysArr),
                   let str = String(data: data, encoding: .utf8) {
                    st = litert_lm_conversation_config_set_system_message(convCfg, str)
                    if st != kLiteRtLmStatusOk {
                        replyError(self.lastError("set_system_message failed", status: st))
                        return
                    }
                }
            }

            var thinkingCfg: OpaquePointer? = nil
            if litert_lm_thinking_config_create(&thinkingCfg) == kLiteRtLmStatusOk, let thinkingCfg {
                defer { litert_lm_thinking_config_delete(thinkingCfg) }
                _ = litert_lm_thinking_config_set_enable_thinking(thinkingCfg, false)
                _ = litert_lm_thinking_config_set_thinking_token_budget(thinkingCfg, 0)
                _ = litert_lm_conversation_config_set_thinking_config(convCfg, thinkingCfg)
            }

            let schemaStr = req.jsonSchema?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let useSchema = !schemaStr.isEmpty
            if useSchema {
                _ = litert_lm_conversation_config_set_constraint_provider(convCfg, kLiteRtLmConstraintProviderTypeLlGuidance)
                _ = litert_lm_conversation_config_set_enable_constrained_decoding(convCfg, true)
            } else {
                _ = litert_lm_conversation_config_set_enable_constrained_decoding(convCfg, false)
            }

            var conv: OpaquePointer? = nil
            st = litert_lm_conversation_create(engine, convCfg, &conv)
            guard st == kLiteRtLmStatusOk, let conv else {
                replyError(self.lastError("conversation_create failed", status: st), elapsed: CFAbsoluteTimeGetCurrent() - t0)
                return
            }
            self.activeConvLock.withLock { self.activeConversation = conv }
            defer {
                self.activeConvLock.withLock {
                    if self.activeConversation == conv {
                        self.activeConversation = nil
                    }
                }
                litert_lm_conversation_delete(conv)
            }

            var optArgs: OpaquePointer? = nil
            st = litert_lm_conversation_optional_args_create(&optArgs)
            guard st == kLiteRtLmStatusOk, let optArgs else {
                replyError(self.lastError("optional_args_create failed", status: st))
                return
            }
            defer { litert_lm_conversation_optional_args_delete(optArgs) }

            if req.maxOutputTokens > 0 {
                _ = litert_lm_conversation_optional_args_set_max_output_tokens(optArgs, Int32(req.maxOutputTokens))
            }
            if useSchema {
                st = litert_lm_conversation_optional_args_set_constraint(optArgs, kLiteRtLmConstraintTypeJsonSchema, schemaStr)
                if st != kLiteRtLmStatusOk {
                    replyError(self.lastError("set_constraint failed", status: st))
                    return
                }
            }

            var contentItems: [[String: Any]] = []
            if hasImage {
                contentItems.append(["type": "image", "path": trimmedImagePath])
            }
            contentItems.append(["type": "text", "text": req.userPrompt])
            let msgObj: [String: Any] = [
                "role": "user",
                "content": contentItems
            ]
            guard let msgData = try? JSONSerialization.data(withJSONObject: msgObj),
                  let msgStr = String(data: msgData, encoding: .utf8) else {
                replyError("Failed to serialize user message JSON.")
                return
            }

            var resp: OpaquePointer? = nil
            st = litert_lm_conversation_send_message(conv, msgStr, nil, optArgs, &resp)
            let elapsed = CFAbsoluteTimeGetCurrent() - t0
            guard st == kLiteRtLmStatusOk, let resp else {
                replyError(self.lastError("send_message failed", status: st), elapsed: elapsed)
                return
            }
            defer { litert_lm_json_response_delete(resp) }

            var outCStr: UnsafePointer<CChar>? = nil
            st = litert_lm_json_response_get_string(resp, &outCStr)
            guard st == kLiteRtLmStatusOk, let outCStr else {
                replyError(self.lastError("json_response_get_string failed", status: st), elapsed: elapsed)
                return
            }

            let rawJson = String(cString: outCStr)
            var extractedText = rawJson
            var finishReason = "stop"
            if let data = rawJson.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let content = obj["content"] as? [[String: Any]] {
                    extractedText = content.compactMap { $0["text"] as? String }.joined()
                }
                if let fr = obj["finish_reason"] as? String {
                    finishReason = fr
                }
            }

            let payload = ViewStereoLLMXPCResponsePayload(
                ok: true,
                text: extractedText,
                finishReason: finishReason,
                elapsedSeconds: elapsed,
                errorMessage: ""
            )
            let outData = (try? JSONEncoder().encode(payload)) ?? Data()
            reply(outData)
        }
    }

    func cancelCurrentGeneration(withReply reply: @escaping (Bool) -> Void) {
        let conv = activeConvLock.withLock { activeConversation }
        if let conv {
            let st = litert_lm_conversation_cancel_process(conv)
            reply(st == kLiteRtLmStatusOk)
        } else {
            reply(false)
        }
    }

    func shutdown(withReply reply: @escaping (Bool) -> Void) {
        shutdownStateLock.withLock { shuttingDown = true }
        // 新規接続を即座に拒否し、0.15s / 0.25s 待機窓への新接続吸い込みレースを遮断する
        onShutdownRequested?()
        engineQueue.async {
            if let existing = self.engine {
                litert_lm_engine_delete(existing)
                self.engine = nil
                self.loadedSignature = ""
                self.loadedVisionBackend = ""
            }
            reply(true)
            // XPC reply 配送直後に activeConnectionCount を待たず無条件即時 exit(0) する
            self.onShutdownCompleted?()
        }
    }
}

final class ViewStereoLLMServiceDelegate: NSObject, NSXPCListenerDelegate {
    private let service = ViewStereoLLMServiceImpl()
    private let connectionLock = NSLock()
    private var activeConnectionCount: Int = 0
    private var isShuttingDown: Bool = false

    override init() {
        super.init()
        service.onShutdownRequested = { [weak self] in
            self?.connectionLock.withLock {
                self?.isShuttingDown = true
            }
        }
        service.onShutdownCompleted = {
            // reply フラッシュ後に無条件でプロセス終了（GPU 681 MB 残留を確実に 0 MB 化）
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.04) {
                exit(0)
            }
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        let accepted = connectionLock.withLock { () -> Bool in
            if isShuttingDown {
                return false
            }
            activeConnectionCount += 1
            return true
        }
        guard accepted else {
            return false
        }

        newConnection.exportedInterface = NSXPCInterface(with: ViewStereoLLMXPCProtocol.self)
        newConnection.exportedObject = service
        newConnection.invalidationHandler = { [weak self] in
            guard let self else { return }
            let shouldExit = self.connectionLock.withLock { () -> Bool in
                self.activeConnectionCount = max(0, self.activeConnectionCount - 1)
                if self.activeConnectionCount == 0 {
                    self.isShuttingDown = true
                    return true
                }
                return false
            }
            if shouldExit {
                // クライアント側 invalidate() / terminateImmediatelySync() 受信後は新規接続を拒否して即終了
                DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.03) {
                    exit(0)
                }
            }
        }
        newConnection.resume()
        return true
    }
}

@main
enum ViewStereoLLMServiceApp {
    static func main() {
        let delegate = ViewStereoLLMServiceDelegate()
        let listener = NSXPCListener.service()
        listener.delegate = delegate
        listener.resume()
        RunLoop.main.run()
    }
}
