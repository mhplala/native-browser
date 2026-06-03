import Foundation

/// Streaming page-summary client talking to zhiwenai.cc (OpenAI-compat
/// proxy fronting Volcengine Ark doubao-seed-2-0-mini-260428).
///
/// Networking goes through CEF's native URL stack (CefURLRequest) — the
/// same chromium net code that loads every page in the browser. That
/// means we automatically inherit chromium's system-proxy handling, TLS
/// trust store, HTTP/2, and whatever workarounds Google ships for the
/// long tail of cert / DPI / GFW edge cases. URLSession's behavior here
/// is inconsistent on macOS for .cc TLDs hosted on PRC-IDC IPs — TLS
/// ClientHello gets reset mid-handshake, even though the same connection
/// works fine through the browser's net stack.
@MainActor
enum SummaryService {

    /// Bearer token for the LLM endpoint. Read at request time from
    /// (in priority order):
    ///   1. UserDefaults key `LLMBearerToken`
    ///   2. Environment variable `LLM_BEARER_TOKEN`
    ///
    /// Configure once via Terminal:
    ///   defaults write app.steve.nativebrowser LLMBearerToken 'sk-...'
    ///
    /// Hardcoding is deliberately avoided so the source repo can be
    /// public without leaking a usable key.
    private static var bearerToken: String? {
        if let saved = UserDefaults.standard.string(forKey: "LLMBearerToken"),
           !saved.isEmpty {
            return saved
        }
        if let env = ProcessInfo.processInfo.environment["LLM_BEARER_TOKEN"],
           !env.isEmpty {
            return env
        }
        return nil
    }

    /// OpenAI-compatible Chat Completions endpoint. Override via
    /// UserDefaults key `LLMEndpoint`.
    private static var endpoint: String {
        UserDefaults.standard.string(forKey: "LLMEndpoint")
            ?? "https://api.openai.com/v1/chat/completions"
    }

    /// Model name. Override via UserDefaults key `LLMModel`.
    private static var model: String {
        UserDefaults.standard.string(forKey: "LLMModel")
            ?? "gpt-4o-mini"
    }

    /// Cap on how much page text we send. doubao-seed-2-0-mini supports
    /// a big context but sending megabytes is wasteful for a short
    /// summary. 32k chars ≈ first 8-12k tokens, plenty for the
    /// leading-paragraphs heuristic where the gist lives.
    private static let maxInputChars = 32_000

    static func summarize(pageText: String) -> AsyncStream<String> {
        AsyncStream { continuation in
            guard let token = bearerToken else {
                continuation.yield(
                    "⚠️ 未配置 LLM API token。在 Terminal 跑：\n\n" +
                    "defaults write app.steve.nativebrowser LLMBearerToken 'sk-...'\n\n" +
                    "可选项（默认 OpenAI gpt-4o-mini）：\n" +
                    "defaults write app.steve.nativebrowser LLMEndpoint 'https://...'\n" +
                    "defaults write app.steve.nativebrowser LLMModel 'model-name'"
                )
                continuation.finish()
                return
            }
            let trimmed = String(pageText.prefix(maxInputChars))
            guard let body = buildBody(pageText: trimmed) else {
                continuation.yield("⚠️ 内部错误：JSON body 编码失败")
                continuation.finish()
                return
            }

            // Byte buffer for incremental SSE parsing. CEF hands us
            // arbitrary-sized chunks; SSE frames are delimited by "\n\n"
            // and any frame may straddle multiple chunks.
            var buffer = Data()

            CEFApplicationBridge.streamPOST(
                endpoint,
                bearerToken: token,
                body: body,
                onChunk: { chunk in
                    buffer.append(chunk)
                    while let delta = consumeFrame(from: &buffer) {
                        if let text = delta, !text.isEmpty {
                            continuation.yield(text)
                        }
                    }
                },
                onComplete: { error in
                    // Flush any trailing partial frame on the off chance
                    // the server skipped the final blank-line terminator.
                    if !buffer.isEmpty {
                        buffer.append(0x0A); buffer.append(0x0A)
                        while let delta = consumeFrame(from: &buffer) {
                            if let text = delta, !text.isEmpty {
                                continuation.yield(text)
                            }
                        }
                    }
                    if let error {
                        continuation.yield("⚠️ 网络错误：\(error.localizedDescription)")
                    }
                    continuation.finish()
                }
            )
        }
    }

    // MARK: - Internals

    private static func buildBody(pageText: String) -> Data? {
        let body: [String: Any] = [
            "model": model,
            "stream": true,
            "temperature": 0.3,
            "messages": [
                [
                    "role": "system",
                    "content": """
                    你是网页摘要助手。用户给你一段网页正文，请用中文输出 \
                    3-5 段精炼摘要：第一段一句话概括，后续段落分点列举核心\
                    观点 / 关键事实 / 重要数字。不要复述原文，不要加客套话\
                    （"以下是摘要" 这种），直接开始正文。
                    """
                ],
                [
                    "role": "user",
                    "content": "请总结这页网页：\n\n\(pageText)"
                ]
            ]
        ]
        return try? JSONSerialization.data(withJSONObject: body)
    }

    /// Try to pull one complete SSE frame off the front of `buffer`.
    /// Returns:
    ///   - `nil`        — no complete frame yet (need more bytes)
    ///   - `.some(nil)` — frame consumed but had no content delta (role
    ///                    delta / finish_reason / [DONE] / heartbeat)
    ///   - `.some(s)`   — extracted delta.content text
    ///
    /// `buffer` is mutated to drop the consumed frame on every successful
    /// call so the next call sees the next frame.
    private static func consumeFrame(from buffer: inout Data) -> String?? {
        // SSE frame separator is "\n\n" (and on some servers "\r\n\r\n",
        // but chromium normalizes — we tolerate either).
        guard let range = buffer.firstRange(of: Data([0x0A, 0x0A])) ??
                          buffer.firstRange(of: Data([0x0D, 0x0A, 0x0D, 0x0A]))
        else {
            return nil
        }
        let frame = buffer.subdata(in: 0..<range.lowerBound)
        buffer.removeSubrange(0..<range.upperBound)

        guard let frameStr = String(data: frame, encoding: .utf8) else {
            return .some(nil)
        }
        // A frame can contain multiple `data:` lines for one event;
        // OpenAI-compat servers stick to one. We parse the first.
        for rawLine in frameStr.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst("data:".count).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { return .some(nil) }
            if let delta = parseDelta(payload) {
                return .some(delta)
            }
            return .some(nil)
        }
        return .some(nil)
    }

    private static func parseDelta(_ payload: String) -> String? {
        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first,
              let delta = first["delta"] as? [String: Any],
              let content = delta["content"] as? String
        else { return nil }
        return content
    }
}
