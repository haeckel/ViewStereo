import CLiteRTLM
import Foundation

/// `CLiteRTLM_mac.xcframework`（v0.21.0、arm64 thin）を直接ラップする macOS 27.0+ 専用 XPC Service。
/// - テキスト専用（`vision=nil, audio=nil`）、Apple Core AI (`.npu`)、MTP ON、Thinking OFF
/// - `cache_dir` に `":memory"` / `":nocache"` を渡すことを厳格に拒否（Issue #5219 回避）
/// - `ViewStereo` 本体と完全にプロセス隔離されており、`shutdown` / `invalidate()` で Unified Memory を 0 MB へリセットする
final class ViewStereoLLMServiceImpl: NSObject, ViewStereoLLMXPCProtocol {
    private let engineQueue = DispatchQueue(label: "jp.p-media.ViewStereo.LLMService.engine")
    private let activeConvLock = NSLock()
    private var activeConversation: OpaquePointer? = nil

    private var engine: OpaquePointer? = nil
    private var loadedSignature: String = ""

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
        withReply reply: @escaping (Bool, Double, String) -> Void
    ) {
        engineQueue.async {
            guard self.isValidCacheDir(cacheDir) else {
                reply(false, 0.0, "Invalid cacheDir (':memory' or relative path forbidden): \(cacheDir)")
                return
            }

            let effectiveMaxTokens = maxNumTokens > 0 ? maxNumTokens : 32_768
            let sig = "\(modelPath)|\(cacheDir)|\(effectiveMaxTokens)"
            if self.engine != nil && self.loadedSignature == sig {
                reply(true, 0.0, "reused")
                return
            }

            if let existing = self.engine {
                litert_lm_engine_delete(existing)
                self.engine = nil
                self.loadedSignature = ""
            }

            let t0 = CFAbsoluteTimeGetCurrent()
            _ = litert_lm_set_min_log_level(kLiteRtLmLogSeverityWarning)

            var settings: OpaquePointer? = nil
            // テキスト専用（vision=nil, audio=nil）で不要な XNNPACK キャッシュ生成と起動遅延を回避
            var st = litert_lm_engine_settings_create(modelPath, "npu", nil, nil, &settings)
            guard st == kLiteRtLmStatusOk, let settings else {
                reply(false, CFAbsoluteTimeGetCurrent() - t0, self.lastError("engine_settings_create failed", status: st))
                return
            }
            defer { litert_lm_engine_settings_delete(settings) }

            st = litert_lm_engine_settings_set_max_num_tokens(settings, Int32(effectiveMaxTokens))
            if st != kLiteRtLmStatusOk {
                reply(false, CFAbsoluteTimeGetCurrent() - t0, self.lastError("set_max_num_tokens failed", status: st))
                return
            }

            st = litert_lm_engine_settings_set_cache_dir(settings, cacheDir)
            if st != kLiteRtLmStatusOk {
                reply(false, CFAbsoluteTimeGetCurrent() - t0, self.lastError("set_cache_dir failed", status: st))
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
                reply(false, elapsed, self.lastError("engine_create failed", status: st))
                return
            }

            self.engine = newEngine
            self.loadedSignature = sig
            reply(true, elapsed, "ok (pid=\(getpid()))")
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

            guard let engine = self.engine else {
                replyError("Engine is not initialized. Call warmUp first.")
                return
            }

            guard let req = try? JSONDecoder().decode(ViewStereoLLMXPCRequestPayload.self, from: requestJSONData) else {
                replyError("Invalid request JSON payload.")
                return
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

            let msgObj: [String: Any] = [
                "role": "user",
                "content": [["type": "text", "text": req.userPrompt]]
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
        engineQueue.async {
            if let existing = self.engine {
                litert_lm_engine_delete(existing)
                self.engine = nil
                self.loadedSignature = ""
            }
            reply(true)
            // XPC reply ブロックがクライアントへ完全に配送されてからプロセスを終了する
            self.onShutdownCompleted?()
        }
    }

    var onShutdownCompleted: (() -> Void)? = nil
}

final class ViewStereoLLMServiceDelegate: NSObject, NSXPCListenerDelegate {
    private let service = ViewStereoLLMServiceImpl()
    private let connectionLock = NSLock()
    private var activeConnectionCount: Int = 0
    private var connectionGeneration: UInt64 = 0

    override init() {
        super.init()
        service.onShutdownCompleted = { [weak self] in
            guard let self else { return }
            let genAtShutdown = self.connectionLock.withLock { self.connectionGeneration }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                let shouldExit = self.connectionLock.withLock {
                    self.connectionGeneration == genAtShutdown && self.activeConnectionCount == 0
                }
                if shouldExit {
                    exit(0)
                }
            }
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        newConnection.exportedInterface = NSXPCInterface(with: ViewStereoLLMXPCProtocol.self)
        newConnection.exportedObject = service
        connectionLock.withLock {
            activeConnectionCount += 1
            connectionGeneration &+= 1
        }
        newConnection.invalidationHandler = { [weak self] in
            guard let self else { return }
            let (remaining, genAtInvalidate) = self.connectionLock.withLock { () -> (Int, UInt64) in
                self.activeConnectionCount = max(0, self.activeConnectionCount - 1)
                return (self.activeConnectionCount, self.connectionGeneration)
            }
            if remaining == 0 {
                // クライアント側 invalidate() / terminateImmediatelySync() 配送完了後に終了し、
                // Unified Memory（neural / IOSurface / phys_footprint）を 0 MB へ完全リセットする。
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self else { return }
                    let stillIdle = self.connectionLock.withLock {
                        self.activeConnectionCount == 0 && self.connectionGeneration == genAtInvalidate
                    }
                    if stillIdle {
                        exit(0)
                    }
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
