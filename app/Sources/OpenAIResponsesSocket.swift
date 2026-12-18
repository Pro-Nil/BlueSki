import CoreGraphics
import Foundation

/// Persistent WebSocket client for OpenAI's Responses API (`wss://api.openai.com/v1/responses`).
/// Keeps ONE connection open across continuous frames and speech turns, disables reasoning (`effort: "none"`)
/// with automatic compatibility fallback, sets `prompt_cache_key`, and chains `previous_response_id`
/// with `store: false` so each loop tick transmits ONLY the latest delta instead of re-sending full history.
final class OpenAIResponsesSocket: @unchecked Sendable {
    static let shared = OpenAIResponsesSocket()

    /// Rotate sockets before OpenAI's 60-minute WebSocket ceiling.
    static let socketMaxLifetime: TimeInterval = 55 * 60

    struct SocketEvent: Equatable, Sendable {
        var deltaText: String?
        var completedResponseID: String?
        var completed = false
        var errorMessage: String?
        var chainInvalidated = false
        var reasoningUnsupported = false
    }

    private let lock = NSLock()
    private lazy var session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    private var ws: URLSessionWebSocketTask?
    private var openedAt: TimeInterval = 0
    private var activeKeyHash: Int = 0
    private var activeModel = ""
    private var activeInstructions = ""
    private var activeCacheKey = ""
    private var activeReasoningEffort: String? = "none"
    private var previousResponseID: String?
    private var responseInFlight = false

    private init() {}

    // MARK: - Pure Wire Protocol Builders & Parsers

    static func endpointRequest(apiKey: String) throws -> URLRequest {
        let clean = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.contains(where: { $0.isWhitespace }) else {
            throw ModelFailure(description: "Enter your OpenAI API key.")
        }
        guard let url = URL(string: "wss://api.openai.com/v1/responses") else {
            throw AgentError.invalid
        }
        var req = URLRequest(url: url, timeoutInterval: 45)
        req.setValue("Bearer " + clean, forHTTPHeaderField: "Authorization")
        return req
    }

    static func buildRequestFrame(
        model: String,
        instructions: String,
        promptText: String,
        imageBase64JPEG: String?,
        previousResponseID: String?,
        promptCacheKey: String?,
        reasoningEffort: String? = "none"
    ) throws -> Data {
        var content: [[String: Any]] = [["type": "input_text", "text": promptText]]
        if let imageBase64JPEG, !imageBase64JPEG.isEmpty {
            content.append([
                "type": "input_image",
                "image_url": "data:image/jpeg;base64," + imageBase64JPEG
            ])
        }
        var frame: [String: Any] = [
            "type": "response.create",
            "model": model,
            "store": false,
            "instructions": instructions,
            "input": [["role": "user", "content": content]]
        ]
        if let cacheKey = promptCacheKey, !cacheKey.isEmpty {
            frame["prompt_cache_key"] = cacheKey
        }
        if let effort = reasoningEffort, !effort.isEmpty {
            frame["reasoning"] = ["effort": effort]
        }
        if let prev = previousResponseID, !prev.isEmpty {
            frame["previous_response_id"] = prev
        }
        return try JSONSerialization.data(withJSONObject: frame)
    }

    static func parseSocketEvent(_ rawText: String) -> SocketEvent {
        var ev = SocketEvent()
        guard let data = rawText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ev
        }
        let type = obj["type"] as? String ?? ""
        switch type {
        case "response.output_text.delta":
            ev.deltaText = obj["delta"] as? String

        case "response.completed":
            let resp = obj["response"] as? [String: Any]
            ev.completedResponseID = resp?["id"] as? String
            ev.completed = true

        case "response.failed", "error":
            let errObj = (obj["response"] as? [String: Any])?["error"] as? [String: Any]
                ?? (obj["error"] as? [String: Any])
            let msg = (errObj?["message"] as? String)
                ?? (obj["message"] as? String)
                ?? "OpenAI WebSocket error."
            let lower = msg.lowercased()
            ev.errorMessage = msg
            ev.chainInvalidated = lower.contains("previous_response") || lower.contains("not found") || lower.contains("expired")
            ev.reasoningUnsupported = lower.contains("reasoning") || lower.contains("effort")

        default:
            break
        }
        return ev
    }

    // MARK: - Persistent Connection Lifecycle

    func resetChain() {
        lock.withLock {
            previousResponseID = nil
        }
    }

    func close() {
        let task: URLSessionWebSocketTask? = lock.withLock {
            let t = ws
            ws = nil
            openedAt = 0
            activeKeyHash = 0
            activeModel = ""
            activeInstructions = ""
            activeCacheKey = ""
            previousResponseID = nil
            responseInFlight = false
            return t
        }
        task?.cancel(with: .goingAway, reason: nil)
    }

    /// Stream text deltas for a continuous-loop tick using an open persistent WebSocket.
    /// Automatically maintains `previous_response_id` delta chaining and retries cleanly on chain eviction or effort fallback.
    func streamTurn(
        apiKey: String,
        model: String,
        instructions: String,
        promptText: String,
        image: CGImage?,
        promptCacheKey: String,
        preferNoReasoning: Bool = true
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let runner = Task {
                do {
                    try await self.executeWithFallback(
                        apiKey: apiKey,
                        model: model,
                        instructions: instructions,
                        promptText: promptText,
                        image: image,
                        promptCacheKey: promptCacheKey,
                        preferNoReasoning: preferNoReasoning
                    ) { delta in
                        continuation.yield(delta)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in
                runner.cancel()
            }
        }
    }

    private func ensureSocket(apiKey: String, model: String, instructions: String, cacheKey: String) throws -> (task: URLSessionWebSocketTask, chainID: String?, effort: String?) {
        let keyHash = apiKey.hashValue
        let now = ProcessInfo.processInfo.systemUptime
        return try lock.withLock {
            let expired = ws != nil && (now - openedAt >= Self.socketMaxLifetime)
            let authChanged = ws != nil && activeKeyHash != keyHash
            let contextChanged = activeModel != model || activeInstructions != instructions || activeCacheKey != cacheKey
            if expired || authChanged {
                let old = ws
                ws = nil
                previousResponseID = nil
                old?.cancel(with: .goingAway, reason: nil)
            } else if contextChanged {
                previousResponseID = nil
                activeReasoningEffort = "none"
            }

            if ws == nil {
                let req = try Self.endpointRequest(apiKey: apiKey)
                let task = session.webSocketTask(with: req)
                task.resume()
                ws = task
                openedAt = now
                activeKeyHash = keyHash
                activeReasoningEffort = "none"
            }
            activeModel = model
            activeInstructions = instructions
            activeCacheKey = cacheKey
            responseInFlight = true
            return (ws!, previousResponseID, activeReasoningEffort)
        }
    }

    private func executeWithFallback(
        apiKey: String,
        model: String,
        instructions: String,
        promptText: String,
        image: CGImage?,
        promptCacheKey: String,
        preferNoReasoning: Bool,
        onDelta: (String) -> Void
    ) async throws {
        let imgB64 = image.flatMap { WindowReader.jpegData($0, quality: 0.82)?.base64EncodedString() }
        var attempts = 0
        while attempts < 3 {
            attempts += 1
            let conn = try ensureSocket(apiKey: apiKey, model: model, instructions: instructions, cacheKey: promptCacheKey)
            let effort = preferNoReasoning ? conn.effort : nil
            let frameData = try Self.buildRequestFrame(
                model: model,
                instructions: instructions,
                promptText: promptText,
                imageBase64JPEG: imgB64,
                previousResponseID: conn.chainID,
                promptCacheKey: promptCacheKey,
                reasoningEffort: effort
            )
            guard let frameString = String(data: frameData, encoding: .utf8) else {
                throw AgentError.invalid
            }

            do {
                try await conn.task.send(.string(frameString))
                while true {
                    try Task.checkCancellation()
                    let message = try await conn.task.receive()
                    let raw: String
                    switch message {
                    case .string(let s): raw = s
                    case .data(let d): raw = String(data: d, encoding: .utf8) ?? ""
                    @unknown default: raw = ""
                    }
                    let ev = Self.parseSocketEvent(raw)
                    if let d = ev.deltaText, !d.isEmpty {
                        onDelta(d)
                    }
                    if ev.completed {
                        lock.withLock {
                            if let rid = ev.completedResponseID { previousResponseID = rid }
                            responseInFlight = false
                        }
                        return
                    }
                    if let err = ev.errorMessage {
                        if ev.chainInvalidated && conn.chainID != nil {
                            lock.withLock { previousResponseID = nil; responseInFlight = false }
                            throw RetryableSocketError.chainExpired
                        }
                        if ev.reasoningUnsupported && effort != nil {
                            lock.withLock {
                                activeReasoningEffort = (effort == "none") ? "minimal" : nil
                                responseInFlight = false
                            }
                            throw RetryableSocketError.reasoningAdjusted
                        }
                        throw ModelFailure(description: SecretRedactor.redact(err, extraSecrets: [apiKey]))
                    }
                }
            } catch RetryableSocketError.chainExpired, RetryableSocketError.reasoningAdjusted {
                continue
            } catch is CancellationError {
                // Close only the in-flight interrupted turn cleanly so next turn starts fresh.
                close()
                throw CancellationError()
            } catch {
                close()
                if attempts == 1 && !(error is ModelFailure) {
                    continue
                }
                throw error
            }
        }
        throw ModelFailure(description: "OpenAI WebSocket failed after retries.")
    }

    private enum RetryableSocketError: Error {
        case chainExpired
        case reasoningAdjusted
    }
}
