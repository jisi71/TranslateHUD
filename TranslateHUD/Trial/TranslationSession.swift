import Foundation

struct FailingTranslator: Translator {
    let message: String

    func translate(
        _ texts: [String],
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext?
    ) async throws -> [String] {
        _ = (texts, target, context)
        throw TranslationError.service(message)
    }
}

struct FailingTermExplainer: TermExplainer {
    let message: String

    func explain(
        texts: [String],
        in language: TargetLanguage,
        context: SelectionFetcher.TextContext?
    ) async throws -> [TermExplanation] {
        _ = (texts, language, context)
        throw TermExplanationError.service(message)
    }
}

struct TrialStreamingAccount: Sendable {
    let accessToken: @Sendable () async throws -> TrialActor.Credential
    let applySettlement: @Sendable (TrialSettlement, UUID) async -> Void
    let refreshBalance: @Sendable (UUID) async -> Void

    static let live = TrialStreamingAccount(
        accessToken: { try await TrialActor.accessToken() },
        applySettlement: { await TrialActor.apply($0, generation: $1) },
        refreshBalance: { await TrialActor.refreshBalance(generation: $0) }
    )

    func refreshInBackground(generation: UUID, timeoutSeconds: TimeInterval = 25) {
        Task {
            _ = try? await withTimeout(seconds: timeoutSeconds) {
                await refreshBalance(generation)
            }
        }
    }
}

/// The current billed proxy rebuilds its own prompt and need not support wire
/// numbering. Map long unframed input to its existing indexed JSON contract
/// before the first request. Never switch protocols after a paid attempt.
struct TrialLineBatch {
    let fields: [String]
    private let rows: [String]
    private let positions: [Int]

    init?(_ text: String) {
        guard text.utf8.contains(0x0a), !text.contains("⟦MD:") else { return nil }
        let rows = (text as NSString).components(separatedBy: "\n")
        let positions = rows.indices.filter { !rows[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard (IndexedTranslationLines.minimumCount...600).contains(positions.count) else { return nil }
        // The server validates fields.joined(separator: "\n") against the raw
        // source header. Keep gaps inside fields without asking for empty translations.
        var start = 0
        var fields = [String]()
        for position in positions {
            let end = position == positions.last ? rows.count : position + 1
            fields.append(rows[start..<end].joined(separator: "\n"))
            start = end
        }
        guard fields.joined(separator: "\n").utf8.elementsEqual(text.utf8) else { return nil }
        self.fields = fields
        self.positions = positions
        self.rows = rows
    }

    func restore(_ values: [String]) throws -> String {
        guard values.count == positions.count else { throw TranslationError.qualityFailures([.lineStructureChanged]) }
        var restored = rows
        for (position, value) in zip(positions, values) {
            let content = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty, !content.contains(where: \.isNewline) else {
                throw TranslationError.qualityFailures([.lineStructureChanged])
            }
            let line = rows[position]
            let prefix = line.prefix(while: \.isWhitespace)
            let suffix = line.reversed().prefix(while: \.isWhitespace).reversed()
            restored[position] = String(prefix) + content + String(suffix)
        }
        return restored.joined(separator: "\n")
    }
}

struct TrialProxyTranslator: ScreenshotStyledTranslator, ScreenshotTrialBillingRoute {
    var allowsAutomaticLineFallback: Bool { false }
    let proxyBaseURL: String
    let session: URLSession
    private let streamingAccount: TrialStreamingAccount

    init(proxyBaseURL: String, session: URLSession = .shared,
         streamingAccount: TrialStreamingAccount = .live) {
        self.proxyBaseURL = proxyBaseURL
        self.session = session
        self.streamingAccount = streamingAccount
    }

    func translate(
        _ texts: [String],
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext?
    ) async throws -> [String] {
        let credential = try await streamingAccount.accessToken()
        let inner = OpenAICompatibleTranslator(
            config: ProviderConfig(baseURL: proxyBaseURL, model: "trial", apiKey: credential.token),
            session: session,
            extraHTTPHeaders: TrialHeaders.source(texts.joined(separator: "\n")),
            onTrialSettlement: { settlement in
                await streamingAccount.applySettlement(settlement, credential.generation)
            }
        )
        do {
            let result = try await inner.translate(texts, to: target, context: context)
            try Task.checkCancellation()
            // 划词界面等的是这次返回值。用量回执已经随响应处理完，账户刷新放到后台。
            streamingAccount.refreshInBackground(generation: credential.generation)
            return result
        } catch {
            if !Task.isCancelled, !(error is CancellationError) {
                streamingAccount.refreshInBackground(generation: credential.generation)
            }
            throw error
        }
    }

    func translateStyled(_ items: [ScreenshotStyledText], to target: TargetLanguage,
                         context: SelectionFetcher.TextContext?) async throws -> [ScreenshotStyledText] {
        let credential = try await TrialActor.accessToken()
        let source = items.map(\.text).joined(separator: "\n")
        let inner = OpenAICompatibleTranslator(
            config: ProviderConfig(baseURL: proxyBaseURL, model: "trial", apiKey: credential.token),
            session: session,
            extraHTTPHeaders: TrialHeaders.source(source),
            onTrialSettlement: { settlement in
                await TrialActor.apply(settlement, generation: credential.generation)
            }
        )
        do {
            let result = try await inner.translateStyledTrial(items, to: target, context: context)
            await TrialActor.refreshBalance(generation: credential.generation)
            return result
        } catch {
            await TrialActor.refreshBalance(generation: credential.generation, unless: error)
            throw error
        }
    }

    func translateScreenshot(_ items: [ScreenshotStyledText], to target: TargetLanguage,
                             context: SelectionFetcher.TextContext?) async throws -> ScreenshotTrialResult {
        let started = DispatchTime.now().uptimeNanoseconds
        let credential = try await streamingAccount.accessToken()
        try Task.checkCancellation()
        let elapsed = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        AppLog.notice("screenshot_auth_ready elapsed_ms=\(elapsed)")
        let request = ScreenshotTrialRequest(
            config: ProviderConfig(baseURL: TrialConfig.screenshotProxy(for: proxyBaseURL),
                                   model: "trial", apiKey: credential.token),
            session: session,
            applySettlement: { value in await streamingAccount.applySettlement(value, credential.generation) }
        )
        do {
            let result = try await request.translate(items, to: target, context: context)
            try Task.checkCancellation()
            streamingAccount.refreshInBackground(generation: credential.generation)
            return result
        } catch {
            if !Task.isCancelled, !(error is CancellationError) {
                streamingAccount.refreshInBackground(generation: credential.generation)
            }
            throw error
        }
    }

    func explainCode(
        _ code: String,
        languageHint: String?,
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext? = nil
    ) async throws -> String {
        var latest = ""
        for try await event in explainCodeStreaming(code, languageHint: languageHint, to: target, context: context) {
            switch event {
            case .delta(let partial): latest = partial
            case .validated(let value): latest = value
            case .reset: latest = ""
            }
        }
        guard !latest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TranslationError.parse("服务返回了空代码说明，请重试或更换模型。")
        }
        return latest
    }

    func explainCodeStreaming(
        _ code: String,
        languageHint: String?,
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext? = nil
    ) -> AsyncThrowingStream<TranslationStreamEvent, Error> {
        let session = session
        let account = streamingAccount
        let proxyBaseURL = proxyBaseURL
        return AsyncThrowingStream { continuation in
            let task = Task {
                var generation: UUID?
                do {
                    let credential = try await account.accessToken()
                    try Task.checkCancellation()
                    generation = credential.generation
                    let inner = OpenAICompatibleTranslator(
                        config: ProviderConfig(baseURL: proxyBaseURL, model: "trial", apiKey: credential.token),
                        session: session,
                        extraHTTPHeaders: TrialHeaders.source(code),
                        onTrialSettlement: { settlement in
                            await account.applySettlement(settlement, credential.generation)
                        }
                    )
                    for try await event in inner.explainCodeStreaming(code, languageHint: languageHint, to: target, context: context) {
                        continuation.yield(event)
                    }
                    try Task.checkCancellation()
                    account.refreshInBackground(generation: credential.generation)
                    continuation.finish()
                } catch {
                    if let generation, !Task.isCancelled, !(error is CancellationError) {
                        account.refreshInBackground(generation: generation)
                    }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func translateStreaming(
        _ text: String,
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext?
    ) -> AsyncThrowingStream<TranslationStreamEvent, Error> {
        translateStreaming(text, to: target, context: context, proxyBaseURL: proxyBaseURL)
    }

    func translateScreenshotStreaming(
        _ text: String,
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext?
    ) -> AsyncThrowingStream<TranslationStreamEvent, Error> {
        translateStreaming(text, to: target, context: context, proxyBaseURL: TrialConfig.screenshotProxy(for: proxyBaseURL))
    }

    private func translateStreaming(
        _ text: String,
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext?,
        proxyBaseURL: String
    ) -> AsyncThrowingStream<TranslationStreamEvent, Error> {
        let session = session
        let account = streamingAccount
        return AsyncThrowingStream { continuation in
            let task = Task {
                var generation: UUID?
                do {
                    let credential = try await account.accessToken()
                    try Task.checkCancellation()
                    generation = credential.generation
                    let inner = OpenAICompatibleTranslator(
                        config: ProviderConfig(baseURL: proxyBaseURL, model: "trial", apiKey: credential.token),
                        session: session,
                        extraHTTPHeaders: TrialHeaders.source(text),
                        onTrialSettlement: { settlement in
                            await account.applySettlement(settlement, credential.generation)
                        }
                    )
                    if context == nil, let batch = TrialLineBatch(text) {
                        do {
                            let translated = try await inner.translate(batch.fields, to: target, context: nil)
                            try Task.checkCancellation()
                            continuation.yield(.delta(try batch.restore(translated)))
                        } catch let warning as TranslationSoftWarning {
                            guard warning.hasOnlySoftFailures, warning.sourceItems == batch.fields,
                                  warning.target == target else { throw TranslationError.parse("逐行候选与原文不一致。") }
                            throw warning.replacingOutputs([try batch.restore(warning.outputs)], displaySources: [text])
                        }
                    } else {
                        for try await event in inner.translateStreaming(text, to: target, context: context) {
                            continuation.yield(event)
                        }
                    }
                    try Task.checkCancellation()
                    // The stream and any received settlement have been processed.
                    // finish() cancels this task; the bounded refresh runs separately.
                    account.refreshInBackground(generation: credential.generation)
                    continuation.finish()
                } catch {
                    if let generation, !Task.isCancelled, !(error is CancellationError) {
                        account.refreshInBackground(generation: generation)
                    }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

}

private actor ScreenshotReceiptFlag {
    private(set) var received = false
    func mark() { received = true }
}

struct ScreenshotTrialRequest {
    let config: ProviderConfig
    let session: URLSession
    let applySettlement: @Sendable (TrialSettlement) async -> Void

    func translate(_ items: [ScreenshotStyledText], to target: TargetLanguage,
                   context: SelectionFetcher.TextContext?) async throws -> ScreenshotTrialResult {
        let receipt = ScreenshotReceiptFlag()
        let source = items.map(\.text).joined(separator: "\n")
        let inner = OpenAICompatibleTranslator(
            config: config, session: session, extraHTTPHeaders: TrialHeaders.source(source),
            onTrialSettlement: { value in
                await receipt.mark()
                await applySettlement(value)
            }
        )
        do {
            let result = try await inner.translateStyledTrial(items, to: target, context: context, screenshotDiagnostics: true)
            return ScreenshotTrialResult(items: result, didSettle: await receipt.received)
        } catch let warning as TranslationSoftWarning {
            // Receipt was already applied; this never refunds or repeats the request.
            throw warning.replacingOutputs(warning.outputs, settled: await receipt.received)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if !(await receipt.received) {
                if let stage = error as? ScreenshotFailureStage { throw screenshotUnconfirmedFailure(stage) }
                throw error
            }
            let stage: ScreenshotFailureStage
            if let issue = error as? ScreenshotFailureStage {
                stage = issue
            } else if let failure = error as? TranslationError, case .http = failure {
                stage = .serverResponse
            } else {
                stage = .unknown
            }
            throw screenshotSettledFailure(stage)
        }
    }
}

enum TrialActor {
    struct Credential: Sendable {
        let token: String
        let generation: UUID
    }

    static func accessToken() async throws -> Credential {
        try await withCheckedThrowingContinuation { continuation in
            Task { @MainActor in
                do {
                    let store = TrialAccountStore.shared
                    let generation = store.sessionGeneration
                    let token = try await store.validAccessToken()
                    guard store.sessionGeneration == generation else { throw CancellationError() }
                    continuation.resume(returning: Credential(token: token, generation: generation))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func apply(_ settlement: TrialSettlement, generation: UUID) async {
        await MainActor.run {
            TrialAccountStore.shared.applySettlement(settlement, generation: generation)
        }
    }

    @MainActor
    static func refreshBalance(generation: UUID, unless error: Error? = nil) async {
        if error is CancellationError { return }
        let store = TrialAccountStore.shared
        if store.sessionGeneration == generation { await store.refreshFromServer() }
    }
}

struct TrialProxyTermExplainer: TermExplainer {
    let proxyBaseURL: String
    let session: URLSession
    private let account: TrialStreamingAccount

    init(proxyBaseURL: String, session: URLSession = .shared,
         account: TrialStreamingAccount = .live) {
        self.proxyBaseURL = proxyBaseURL
        self.session = session
        self.account = account
    }

    func explain(
        texts: [String],
        in language: TargetLanguage,
        context: SelectionFetcher.TextContext?
    ) async throws -> [TermExplanation] {
        let credential = try await account.accessToken()
        let inner = OpenAICompatibleTermExplainer(
            config: ProviderConfig(baseURL: proxyBaseURL, model: "trial", apiKey: credential.token),
            session: session,
            extraHTTPHeaders: TrialHeaders.source(texts.joined(separator: "\n")),
            onTrialSettlement: { settlement in
                await account.applySettlement(settlement, credential.generation)
            }
        )
        do {
            let terms = try await inner.explain(texts: texts, in: language, context: context)
            try Task.checkCancellation()
            account.refreshInBackground(generation: credential.generation)
            return terms
        } catch {
            if !Task.isCancelled, !(error is CancellationError) {
                account.refreshInBackground(generation: credential.generation)
            }
            throw error
        }
    }
}

@MainActor
enum TranslationSession {
    struct Ready {
        var translator: any Translator
        var explainer: any TermExplainer
    }

    enum Outcome {
        case ready(Ready)
        case blocked(title: String, message: String)
    }

    static func prepare(sourceText: String?) -> Outcome {
        switch TranslationRoute.gate(currentInput(sourceText: sourceText)) {
        case .allowOwnKey:
            let config = SettingsStore.shared.providerConfig
            guard config.isUsable else {
                return .blocked(
                    title: "翻译服务配置需要检查",
                    message: config.validationMessage ?? "请打开设置检查 Base URL 和 Model。"
                )
            }
            return .ready(Ready(
                translator: OpenAICompatibleTranslator(config: config),
                explainer: OpenAICompatibleTermExplainer(config: config)
            ))
        case .allowTrial:
            let proxy = TrialAccountStore.shared.effectiveProxyBaseURL
            return .ready(Ready(
                translator: TrialProxyTranslator(proxyBaseURL: proxy),
                explainer: TrialProxyTermExplainer(proxyBaseURL: proxy)
            ))
        case .block(let title, let message):
            return .blocked(title: title, message: message)
        }
    }

    static func explainer(for sourceText: String) -> any TermExplainer {
        switch prepare(sourceText: sourceText) {
        case .ready(let ready):
            return ready.explainer
        case .blocked(_, let message):
            return FailingTermExplainer(message: message)
        }
    }

    static func currentInput(sourceText: String?) -> TranslationRouteInput {
        let settings = SettingsStore.shared
        let trial = TrialAccountStore.shared
        return TranslationRouteInput(
            hasOwnAPIKey: settings.hasOwnAPIKey,
            baseURL: settings.baseURL,
            isLoggedIn: trial.isLoggedIn,
            proxyBaseURL: trial.effectiveProxyBaseURL,
            balanceFen: trial.balanceFen,
            balanceMicroYuan: trial.balanceMicroYuan,
            sourceText: sourceText,
            inviteRedeemed: trial.inviteRedeemed,
            dailyQuota: trial.dailyQuota,
            savedLoginBlocked: trial.savedLoginBlocked
        )
    }
}
