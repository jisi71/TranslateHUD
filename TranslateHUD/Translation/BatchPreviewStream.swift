import Foundation

/// Snapshots are presentation-only. A nil entry is not ready, an empty array
/// withdraws the preview (for example, when a different attempt takes over).
typealias BatchPreviewSink = @Sendable ([String?]) async -> Void

protocol BatchPreviewTranslator: Translator {
    var supportsBatchPreview: Bool { get }
    func translateWithPreview(
        _ texts: [String], to target: TargetLanguage, context: SelectionFetcher.TextContext?,
        onPreview: @escaping @Sendable (String) async -> Void
    ) async throws -> [String]
}

/// One connection per batch. Only closed JSON items may become previews.
/// The complete, unmodified response still goes through the normal batch decoder.
struct BatchPreviewStream {
    private let texts: [String]
    private let target: TargetLanguage
    private var decoder: BatchPreviewDecoder
    private var ready: [String?]
    private var lastUpdate: TimeInterval?
    private var content = ""

    private init(texts: [String], target: TargetLanguage, indexedPairs: Bool) {
        self.texts = texts
        self.target = target
        decoder = BatchPreviewDecoder(count: texts.count, indexedPairs: indexedPairs)
        ready = Array(repeating: nil, count: texts.count)
    }

    private mutating func append(_ fragment: String, preview: BatchPreviewSink) async {
        content += fragment
        guard !decoder.isInvalid else { return }
        let items = decoder.append(fragment)
        if decoder.isInvalid {
            if lastUpdate != nil { await preview([]) }
            return
        }
        var changed = false
        for (index, value) in items {
            let source = texts[index]
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  MarkdownStructureGuard.markers(in: source) == MarkdownStructureGuard.markers(in: value),
                  TranslationValidator.validate(input: source, output: value, target: target).isEmpty else { continue }
            if target == .chinese {
                if TranslationLexicon.shared.exact(source)?.role == .brand { continue }
                if TranslationLexicon.shared.missingBrand(in: source, output: value) { continue }
            }
            ready[index] = value
            changed = changed || source != value
        }
        // Coalesce before building and checking Markdown, not just before painting.
        guard changed, !Task.isCancelled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let lastUpdate, now - lastUpdate < 0.18 { return }
        lastUpdate = now
        await preview(ready)
    }

    static func receive(request: URLRequest, using session: URLSession, texts: [String],
                        target: TargetLanguage, indexedPairs: Bool, preview: BatchPreviewSink) async throws -> String {
        let diagnostics = TranslationTransportDiagnostics(request: request)
        var stream = BatchPreviewStream(texts: texts, target: target, indexedPairs: indexedPairs)
        var receivedHeaders = false
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: diagnostics)
            receivedHeaders = true
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard (200..<300).contains(status) else {
                var message = ""
                for try await line in bytes.lines {
                    message += line
                    if message.utf8.count >= 800 { break }
                }
                throw TranslationError.http(code: status, body: message)
            }
            var payload = ""
            for try await line in bytes.lines {
                try Task.checkCancellation()
                if line.isEmpty || line.hasPrefix(":") { continue }
                if line.hasPrefix("data:") {
                    payload += line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                } else if response.mimeType == "application/json" {
                    // A provider may answer with a regular completion despite stream=true.
                    payload += line
                } else { continue }
                if payload == "[DONE]" { break }
                guard let event = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else {
                    guard payload.utf8.count < 1_048_576 else {
                        throw TranslationError.service("翻译响应格式异常，请重试。")
                    }
                    payload += "\n"
                    continue
                }
                payload = ""
                if let error = event["error"], !(error is NSNull) {
                    throw TranslationError.service(ServiceErrorMessage.stream(error))
                }
                guard let choices = event["choices"] as? [[String: Any]] else {
                    throw TranslationError.service("无法读取表格翻译响应。")
                }
                guard let choice = choices.first else { continue }
                if let reason = choice["finish_reason"] as? String {
                    guard reason == "stop" else {
                        throw TranslationError.service(ServiceErrorMessage.incompleteOutput(reason: reason))
                    }
                }
                if let message = choice["message"] as? [String: Any], let text = message["content"] as? String,
                   stream.content.isEmpty { return text }
                if let delta = choice["delta"] as? [String: Any], let chunk = delta["content"] as? String, !chunk.isEmpty {
                    await stream.append(chunk, preview: preview)
                }
                if choice["finish_reason"] as? String == "stop" {
                    try Task.checkCancellation()
                    return stream.content
                }
            }
            throw TranslationError.service("连接在表格翻译完成前结束，结果不完整。")
        } catch {
            if stream.lastUpdate != nil { await preview([]) }
            throw diagnostics.annotate(error, receivedHeaders: receivedHeaders, receivedTranslation: !stream.content.isEmpty)
        }
    }
}
