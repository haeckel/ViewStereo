import Foundation

public enum ViewStereoLLMXPCConstants {
    public static let serviceName = "jp.p-media.ViewStereo.LLMService"
}

/// XPC 境界で安全に受け渡す推論リクエストペイロード（Codable JSON Data）
public struct ViewStereoLLMXPCRequestPayload: Codable, Sendable {
    public let systemPrompt: String
    public let userPrompt: String
    public let jsonSchema: String?
    public let maxOutputTokens: Int
    public let temperature: Float
    public let topK: Int

    public init(
        systemPrompt: String,
        userPrompt: String,
        jsonSchema: String?,
        maxOutputTokens: Int,
        temperature: Float,
        topK: Int
    ) {
        self.systemPrompt = systemPrompt
        self.userPrompt = userPrompt
        self.jsonSchema = jsonSchema
        self.maxOutputTokens = maxOutputTokens
        self.temperature = temperature
        self.topK = topK
    }
}

/// XPC 境界で安全に受け渡す推論レスポンスペイロード（Codable JSON Data）
public struct ViewStereoLLMXPCResponsePayload: Codable, Sendable {
    public let ok: Bool
    public let text: String
    public let finishReason: String
    public let elapsedSeconds: Double
    public let errorMessage: String

    public init(
        ok: Bool,
        text: String,
        finishReason: String,
        elapsedSeconds: Double,
        errorMessage: String
    ) {
        self.ok = ok
        self.text = text
        self.finishReason = finishReason
        self.elapsedSeconds = elapsedSeconds
        self.errorMessage = errorMessage
    }
}

/// `ViewStereo`（macOS 14.0+）と `ViewStereoLLMService.xpc`（macOS 27.0+）間の XPC 契約。
/// すべて `NSString` / `NSData` / スカラー型のみを使用し `NSSecureCoding` 要件を満たす。
@objc(ViewStereoLLMXPCProtocol)
public protocol ViewStereoLLMXPCProtocol {
    func ping(withReply reply: @escaping (String, Int32) -> Void)

    func warmUp(
        modelPath: String,
        cacheDir: String,
        maxNumTokens: Int,
        withReply reply: @escaping (Bool, Double, String) -> Void
    )

    func generate(
        requestJSONData: Data,
        withReply reply: @escaping (Data) -> Void
    )

    func cancelCurrentGeneration(withReply reply: @escaping (Bool) -> Void)

    func shutdown(withReply reply: @escaping (Bool) -> Void)
}
