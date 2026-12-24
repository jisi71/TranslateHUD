import Foundation

struct OpenAICompatibleTranslator: ScreenshotStyledTranslator {
    let config: ProviderConfig
    let session: URLSession
    let extraHTTPHeaders: [String: String]
    let onTrialSettlement: (@Sendable (TrialSettlement) async -> Void)?

    init(
        config: ProviderConfig,
        session: URLSession = .shared,
        extraHTTPHeaders: [String: String] = [:],
        onTrialSettlement: (@Sendable (TrialSettlement) async -> Void)? = nil
    ) {
        self.config = config
        self.session = session
        self.extraHTTPHeaders = extraHTTPHeaders
        self.onTrialSettlement = onTrialSettlement
    }

    private struct QualityRejected: Error {
        let failures: [TranslationValidator.Failure]
        let output: String
        var complete = false
    }

    private struct ConnectionInterrupted: Error {
        let underlying: Error
    }

    // MARK: - 批量

    func translate(
        _ texts: [String],
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext? = nil
    ) async throws -> [String] {
        guard !texts.isEmpty else { throw TranslationError.empty }

        var strict = false
        let billing = onTrialSettlement == nil ? nil : TrialQualityRetry()
        var retrySession: URLSession?
        defer { retrySession?.invalidateAndCancel() }
        for attemptIndex in 0..<TranslationAttemptPolicy.maximumAttempts {
            try Task.checkCancellation()
            let result: [String]
            do {
                result = try await performBatch(
                    texts: texts,
                    to: target,
                    strict: strict,
                    context: context,
                    using: retrySession ?? session,
                    attemptHeaders: await billing?.headers(attemptIndex: attemptIndex, qualityRetry: strict) ?? [:],
                    billing: billing
                ).map(\.text)
            } catch TranslationError.parse where !strict && TranslationAttemptPolicy.shouldRetry(afterAttempt: attemptIndex, hasFailures: true) {
                guard await billing?.canRetryQuality != false else { throw TranslationError.quality("译文未通过质量检查，请重试。") }
                AppLog.info("批量响应结构不完整，执行一次严格重试")
                strict = true
                continue
            } catch where TranslationAttemptPolicy.isTransientTLSFailure(error)
                && TranslationAttemptPolicy.shouldRetry(afterAttempt: attemptIndex, hasFailures: true) {
                AppLog.info("批量安全连接暂时中断，使用剩余请求次数重试")
                retrySession = URLSession(configuration: session.configuration)
                try await Task.sleep(for: .milliseconds(300))
                continue
            }
            let failures = batchValidate(originals: texts, translations: result, target: target)
            let batchUnder = TranslationValidator.isBatchUnderTranslated(originals: texts, translations: result, target: target)
            if failures.applied.flatMap({ $0 }).isEmpty && !batchUnder { return result }
            if let warning = TranslationSoftWarning.make(sources: texts, candidates: result, target: target,
                failures: failures.warningFailures, additional: batchUnder ? [.underTranslated] : [], model: config.model, origin: "provider.batch") {
                throw warning // Entire mapped batch has completed; no extra paid quality retry.
            }
            if TranslationAttemptPolicy.shouldRetryQuality(
                afterAttempt: attemptIndex, hasFailures: true, trialEligible: await billing?.canRetryQuality
            ) {
                AppLog.info("批量第 \(attemptIndex + 1) 轮质量校验失败 → 最后一次严格重试")
                strict = true
                continue
            }
            if attemptIndex == 0 { throw TranslationError.service("译文未通过质量检查，请重试。") }
            throw TranslationError.quality("已尝试两次，仍有未翻译内容；请缩短原文或更换模型后重试")
        }
        throw TranslationError.quality("翻译未能在请求次数上限内完成，请重新发起；若持续失败，请更换模型。")
    }

    private func performBatch(
        texts: [String],
        to target: TargetLanguage,
        strict: Bool,
        context: SelectionFetcher.TextContext?,
        using session: URLSession,
        boldRanges: [[ScreenshotTextSpan]]? = nil,
        markerRules: String? = nil,
        screenshotDiagnostics: Bool = false,
        attemptHeaders: [String: String] = [:],
        billing: TrialQualityRetry? = nil
    ) async throws -> [ScreenshotStyledText] {
        guard config.isUsable, let endpoint = config.chatCompletionsURL else {
            throw TranslationError.missingConfig(config.validationMessage ?? "请打开设置检查 Base URL 和 Model。")
        }

        func responseError(_ stage: ScreenshotFailureStage, _ message: String) -> any Error {
            screenshotDiagnostics ? stage : TranslationError.parse(message)
        }

        let systemPrompt = Self.batchSystemPrompt(target: target, strict: strict)

        let inputArr: [[String: Any]] = texts.enumerated().map { index, text in
            var item: [String: Any] = ["i": index, "text": text]
            if let boldRanges, boldRanges.indices.contains(index), !boldRanges[index].isEmpty {
                item["boldRanges"] = boldRanges[index].map { [$0.start, $0.end] }
            }
            return item
        }
        let inputData = try JSONSerialization.data(withJSONObject: inputArr)
        let inputStr  = String(data: inputData, encoding: .utf8) ?? "[]"
        let framed = TranslationContextPrompt.frame(
            marked: texts.joined(separator: "\n"),
            translating: inputStr,
            context: context
        )
        let systemContent = (framed.map { systemPrompt + $0.translationAddendum } ?? systemPrompt) + (markerRules ?? "")
        let userContent = framed?.userMessage ?? inputStr

        var body: [String: Any] = [
            "model": config.model.trimmingCharacters(in: .whitespacesAndNewlines),
            "messages": [
                ["role": "system", "content": systemContent],
                ["role": "user",   "content": userContent]
            ],
            "temperature": strict ? 0.4 : 0.2
        ]
        applyVendorParams(into: &body)
        applyJSONResponseFormat(into: &body)

        let req = try makeRequest(url: endpoint, timeout: 60, accept: nil, body: body, attemptHeaders: attemptHeaders)

        let started = DispatchTime.now().uptimeNanoseconds
        let transport = TranslationTransportDiagnostics(request: req)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req, delegate: transport)
        } catch {
            throw transport.annotate(error)
        }
        let received = DispatchTime.now().uptimeNanoseconds
        defer {
            if screenshotDiagnostics {
                let httpMs = (received - started) / 1_000_000
                let parseMs = (DispatchTime.now().uptimeNanoseconds - received) / 1_000_000
                AppLog.notice("screenshot_batch_response http_ms=\(httpMs) parse_and_settle_ms=\(parseMs)")
            }
        }
        try Task.checkCancellation()
        let http = response as? HTTPURLResponse
        guard let code = http?.statusCode, (200..<300).contains(code) else {
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let settlement = TrialSettlement.parse(json: json) {
                await onTrialSettlement?(settlement)
                if let error = json["error"] as? [String: Any], error["code"] as? String == "trial_format_invalid" {
                    if screenshotDiagnostics { throw ScreenshotFailureStage.serverFormat }
                    throw TranslationError.service("粗体位置未能可靠保留，翻译用量已结算，请重试。")
                }
            } else if let http, let settlement = TrialSettlement.parse(response: http) {
                await onTrialSettlement?(settlement)
            }
            let bodyStr = String(data: data, encoding: .utf8) ?? "<binary>"
            throw TranslationError.http(code: http?.statusCode ?? -1, body: bodyStr)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if let http, let settlement = TrialSettlement.parse(response: http) {
                await onTrialSettlement?(settlement)
            }
            throw responseError(.responseEnvelope, "服务响应格式无法读取，请确认接口兼容性或更换服务后重试。")
        }
        if let settlement = TrialSettlement.parse(json: json) {
            await billing?.note(settlement)
            await onTrialSettlement?(settlement)
        } else if let http, let settlement = TrialSettlement.parse(response: http) {
            await onTrialSettlement?(settlement)
        }
        if let error = json["error"], !(error is NSNull) {
            if screenshotDiagnostics { throw ScreenshotFailureStage.serverResponse }
            throw TranslationError.service(ServiceErrorMessage.stream(error))
        }
        guard
            let choices = json["choices"] as? [[String: Any]],
            let first = choices.first,
            let message = first["message"] as? [String: Any],
            let content = message["content"] as? String
        else {
            throw responseError(.responseEnvelope, "服务响应中没有译文，请重试或更换模型。")
        }
        if let reason = first["finish_reason"] as? String, reason != "stop" {
            throw responseError(.incompleteOutput, ServiceErrorMessage.incompleteOutput(reason: reason))
        }

        let cleaned = stripCodeFence(content)
        guard let cData = cleaned.data(using: .utf8) else {
            throw responseError(.translationJSON, "服务返回的译文无法读取，请重试或更换模型。")
        }

        let parsed: Any
        do { parsed = try JSONSerialization.jsonObject(with: cData) }
        catch { throw responseError(.translationJSON, "模型返回的译文格式不符合要求，请重试或更换模型。") }
        let arr: [[String: Any]]
        if let direct = parsed as? [[String: Any]] {
            arr = direct
        } else if let dict = parsed as? [String: Any] {
            if let inner = dict["results"] as? [[String: Any]] { arr = inner }
            else if let inner = dict["data"] as? [[String: Any]] { arr = inner }
            else if let firstArr = dict.values.first(where: { $0 is [[String: Any]] }) as? [[String: Any]] { arr = firstArr }
            else { throw responseError(.itemMapping, "模型没有按要求返回译文列表，请重试或更换模型。") }
        } else {
            throw responseError(.itemMapping, "模型返回的译文列表格式不正确，请重试或更换模型。")
        }

        var out = Array(repeating: ScreenshotStyledText(text: "", boldRanges: []), count: texts.count)
        var seen = Set<Int>()
        for item in arr {
            guard let i = item["i"] as? Int, i >= 0, i < texts.count,
                  seen.insert(i).inserted, let t = item["t"] as? String,
                  texts[i].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw responseError(.itemMapping, "译文与原文未能正确对应，部分内容缺失或重复。请重试或缩短原文。")
            }
            var spans: [ScreenshotTextSpan] = []
            if let boldRanges, boldRanges.contains(where: { !$0.isEmpty }) {
                guard let fields = item["boldRanges"] as? [[Int]], fields.allSatisfy({ $0.count == 2 }),
                      fields.count == boldRanges[i].count else {
                    throw responseError(.boldRanges, "粗体位置无法可靠对应，请重试。")
                }
                spans = fields.map { .init(start: $0[0], end: $0[1]) }
            } else if let fields = item["boldRanges"] as? [[Int]], !fields.isEmpty {
                throw responseError(.boldRanges, "译文出现了未请求的粗体，请重试。")
            }
            let styled = ScreenshotStyledText(text: t, boldRanges: spans)
            do { _ = try styled.ranges() }
            catch { throw responseError(.boldRanges, "粗体位置无法可靠对应，请重试。") }
            out[i] = styled
        }
        guard seen.count == texts.count else {
            throw responseError(.itemMapping, "译文数量与原文不一致，结果不完整。请重试或缩短原文。")
        }
        return out
    }

    /// The trial server validates the original text and annotates the model request.
    func translateStyledTrial(_ items: [ScreenshotStyledText], to target: TargetLanguage,
                              context: SelectionFetcher.TextContext?, screenshotDiagnostics: Bool = false) async throws -> [ScreenshotStyledText] {
        guard !items.isEmpty else { throw TranslationError.empty }
        for item in items { _ = try item.ranges() }
        let results = try await performBatch(texts: items.map(\.text), to: target, strict: false,
                                             context: context, using: session,
                                             boldRanges: items.map(\.boldRanges), screenshotDiagnostics: screenshotDiagnostics)
        return try validateStyledBatch(items, results: results, target: target, screenshotDiagnostics: screenshotDiagnostics)
    }

    func translateStyled(_ items: [ScreenshotStyledText], to target: TargetLanguage,
                         context: SelectionFetcher.TextContext?) async throws -> [ScreenshotStyledText] {
        guard !items.isEmpty else { throw TranslationError.empty }
        let markers = try ScreenshotStyleMarkers(items)
        let rules = items.contains(where: { !$0.boldRanges.isEmpty })
            ? "\nKeep every ⟦TH…:S⟧ and ⟦TH…:E⟧ marker exactly once, unchanged, around the translation of the enclosed words. Do not move any marker to another input item or nest markers."
            : nil
        let response = try await performBatch(texts: markers.inputs, to: target, strict: false,
                                              context: context, using: session, markerRules: rules)
        let results = try markers.restore(response.map(\.text))
        return try validateStyledBatch(items, results: results, target: target)
    }

    private func validateStyledBatch(
        _ items: [ScreenshotStyledText], results: [ScreenshotStyledText],
        target: TargetLanguage, screenshotDiagnostics: Bool = false
    ) throws -> [ScreenshotStyledText] {
        let originals = items.map(\.text)
        let outputs = results.map(\.text)
        let failures = batchValidate(originals: originals, translations: outputs, target: target, screenshotItems: items)
        let batchUnder = TranslationValidator.isBatchUnderTranslated(originals: originals, translations: outputs, target: target)
        // Aggregate 漏译 used to replace the table policy. A readable Chinese table then
        // either gained a warning with no bad cell, or kept one cell's echo / missing-target
        // flag and the settled result was discarded. The table policy runs first. Aggregate
        // only adds a soft flag when some cell is still marked, and only if that mark is
        // already 漏译. Hard flags that the table policy keeps still fail below.
        let (warningFlags, retainedCells) = failures.warningFlagsForTable(items: items, outputs: outputs, target: target)
        var displayResults = results
        for i in retainedCells { displayResults[i] = items[i] }
        let cellFlags = warningFlags.flatMap { $0 }
        let aggregateSoft = batchUnder && !cellFlags.isEmpty && cellFlags.allSatisfy { $0 == .underTranslated }
        if let warning = TranslationSoftWarning.make(sources: originals, candidates: outputs, target: target,
            failures: warningFlags, additional: aggregateSoft ? [.underTranslated] : [], model: config.model,
            origin: "provider.styledBatch", styled: displayResults) {
            throw warning
        }
        let flaggedCount = failures.applied.filter { !$0.isEmpty }.count
        if flaggedCount > 0 || aggregateSoft {
            if screenshotDiagnostics {
                AppLog.notice("screenshot_batch_quality target=\(target.rawValue) items=\(items.count) flagged=\(flaggedCount) aggregate_undertranslated=\(batchUnder)")
                throw ScreenshotFailureStage.quality
            }
            throw TranslationError.quality("译文未通过质量检查，请重试。")
        }
        return results
    }

    private struct BatchQuality {
        let raw: [[TranslationValidator.Failure]]
        let applied: [[TranslationValidator.Failure]]
        var warningFailures: [[TranslationValidator.Failure]] {
            // Union raw flags with context-added hard flags; neither removal nor later
            // table checks may hide a hard failure from the new warning policy.
            zip(raw, applied).map { pair in pair.0 + pair.1.filter { !pair.0.contains($0) } }
        }

        func warningFlagsForTable(
            items: [ScreenshotStyledText], outputs: [String], target: TargetLanguage
        ) -> (flags: [[TranslationValidator.Failure]], retainedCells: [Int]) {
            var flags = warningFailures
            guard target == .english || target == .chinese else { return (flags, []) }
            let issue: TranslationValidator.Failure = target == .english ? .echoedInput : .missingTargetLanguageContent
            let languageFailures: Set<TranslationValidator.Failure> = [.echoedInput, .underTranslated, .missingTargetLanguageContent]
            let suspect = flags.indices.filter { flags[$0].contains(issue) }
            guard !suspect.isEmpty, suspect.allSatisfy({ i in
                guard items[i].isTableCell, applied[i].contains(issue),
                      flags[i].allSatisfy(languageFailures.contains) else { return false }
                if items[i].text.utf8.elementsEqual(outputs[i].utf8) { return true }
                if target == .english { return TranslationValidator.containsHan(items[i].text) }
                return suspect.count == 1 && flags[i] == [.missingTargetLanguageContent]
            }) else { return (flags, []) }

            let translated = flags.indices.compactMap { i -> String? in
                guard items[i].isTableCell, flags[i].isEmpty else { return nil }
                let sourceHasHan = TranslationValidator.containsHan(items[i].text)
                let outputHasHan = TranslationValidator.containsHan(outputs[i])
                // 已是中文的格子也算「这张表已经能读」。只统计「原文没汉字、译文新出现汉字」
                // 会让整表本来就是中文时，软保留条件永远凑不齐，最后整表打成已结算硬失败。
                if target == .chinese { return outputHasHan ? outputs[i] : nil }
                let hasLatin = outputs[i].unicodeScalars.contains { $0.isASCII && CharacterSet.letters.contains($0) }
                return sourceHasHan && !outputHasHan && hasLatin ? outputs[i] : nil
            }
            guard translated.count >= 2, translated.count > suspect.count else { return (flags, []) }
            if target == .english,
               !TranslationValidator.isAlreadyInTarget(text: translated.joined(separator: "\n"), target: target) {
                return (flags, [])
            }
            // Keep the source cell if the model has not produced a reliable translation for it.
            for i in suspect { flags[i] = [.underTranslated] }
            return (flags, suspect)
        }
    }

    private func batchValidate(originals: [String], translations: [String], target: TargetLanguage,
                               screenshotItems: [ScreenshotStyledText] = []) -> BatchQuality {
        var raw: [[TranslationValidator.Failure]] = []
        var all: [[TranslationValidator.Failure]] = []
        for (i, (o, t)) in zip(originals, translations).enumerated() {
            var r = TranslationValidator.validate(input: o, output: t, target: target)
            raw.append(r) // Never discard hard flags when deciding eligibility for a new soft warning.
            if screenshotItems.indices.contains(i), screenshotItems[i].isTableCell {
                if screenshotItems[i].mayKeepTableLabel, o.utf8.elementsEqual(t.utf8) {
                    r.removeAll { $0 == .echoedInput || $0 == .missingTargetLanguageContent }
                }
                if target == .english {
                    // Short brand names are too ambiguous for language detection; keep only known full-cell names.
                    if TranslationValidator.isKnownEnglishTableBrand(o), o.utf8.elementsEqual(t.utf8) {
                        r.removeAll { $0 == .echoedInput }
                    }
                    if TranslationValidator.isUntranslatedHanTableCell(input: o, output: t),
                       !r.contains(.echoedInput) {
                        r.append(.echoedInput)
                    }
                }
            }
            if !r.isEmpty {
                AppLog.info("批量第 \(i) 条校验失败：\(r)")
            }
            all.append(r)
        }
        return BatchQuality(raw: raw, applied: all)
    }

    // MARK: - 流式与代码说明

    private enum StreamMode: Sendable {
        case translate
        case explainCode(languageHint: String?)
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
        runStream(text: code, to: target, context: context, mode: .explainCode(languageHint: languageHint))
    }

    func translateStreaming(
        _ text: String,
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext? = nil
    ) -> AsyncThrowingStream<TranslationStreamEvent, Error> {
        runStream(text: text, to: target, context: context, mode: .translate)
    }

    private func runStream(
        text: String,
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext?,
        mode: StreamMode
    ) -> AsyncThrowingStream<TranslationStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var strict = false
                let billing = onTrialSettlement == nil ? nil : TrialQualityRetry()
                var retrySession: URLSession?
                defer { retrySession?.invalidateAndCancel() }
                do {
                    for attemptIndex in 0..<TranslationAttemptPolicy.maximumAttempts {
                        try Task.checkCancellation()
                        do {
                            _ = try await streamOnce(
                                text: text,
                                to: target,
                                strict: strict,
                                context: context,
                                mode: mode,
                                using: retrySession ?? session,
                                continuation: continuation,
                                attemptHeaders: await billing?.headers(attemptIndex: attemptIndex, qualityRetry: strict) ?? [:],
                                billing: billing
                            )
                            continuation.finish()
                            return
                        } catch let rejection as QualityRejected {
                            if case .translate = mode,
                               rejection.complete,
                               let warning = TranslationSoftWarning.make(sources: [text], candidates: [rejection.output], target: target,
                                   failures: [rejection.failures], model: config.model, origin: "provider.completedStream") {
                                throw warning
                            }
                            let shouldRetry = TranslationAttemptPolicy.shouldRetryQuality(
                                afterAttempt: attemptIndex,
                                hasFailures: !rejection.failures.isEmpty,
                                trialEligible: await billing?.canRetryQuality
                            )
                            if shouldRetry {
                                strict = true
                                AppLog.info("流式最后一次严格重试")
                                continuation.yield(.reset(reason: "首轮译文未通过校验，重试中"))
                                continue
                            }
                            if attemptIndex == 0 { throw TranslationError.service("译文未通过质量检查，请重试。") }
                            throw TranslationError.qualityFailures(rejection.failures)
                        } catch let failure as ConnectionInterrupted {
                            guard TranslationAttemptPolicy.shouldRetry(afterAttempt: attemptIndex, hasFailures: true) else {
                                throw failure.underlying
                            }
                            AppLog.info("流式安全连接暂时中断，使用剩余请求次数重试")
                            continuation.yield(.reset(reason: "安全连接暂时中断，重试中"))
                            retrySession = URLSession(configuration: session.configuration)
                            try await Task.sleep(for: .milliseconds(300))
                        }
                    }
                    throw TranslationError.quality("翻译未能在请求次数上限内完成，请重新发起；若持续失败，请更换模型。")
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 单轮流式请求。终末质量不合格时抛 `QualityRejected`，由外层决定是否严格重试。
    private func streamOnce(
        text: String,
        to target: TargetLanguage,
        strict: Bool,
        context: SelectionFetcher.TextContext?,
        mode: StreamMode,
        using session: URLSession,
        continuation: AsyncThrowingStream<TranslationStreamEvent, Error>.Continuation,
        attemptHeaders: [String: String],
        billing: TrialQualityRetry?
    ) async throws -> String {
        guard config.isUsable, let endpoint = config.chatCompletionsURL else {
            throw TranslationError.missingConfig(config.validationMessage ?? "请打开设置检查 Base URL 和 Model。")
        }
        let framed = TranslationContextPrompt.frame(marked: text, translating: text, context: context)
        let logPrefix: String
        switch mode {
        case .translate: logPrefix = "流式请求"
        case .explainCode: logPrefix = "代码说明流式请求"
        }
        var requestNote = "\(logPrefix)(strict=\(strict)) target=\(target.rawValue) inLen=\(text.count)"
        if let framed {
            requestNote += " ctx=\(framed.before.count)+\(framed.after.count)"
        }
        AppLog.info(requestNote)

        // 普通翻译（含单独品牌名「原文 - 一句话介绍」）与代码作用说明是两条提示词。
        // 不能把代码说明分支里那份没有品牌名规则的旧翻译提示词盖回来。
        let systemPrompt: String
        switch mode {
        case .translate:
            systemPrompt = Self.streamSystemPrompt(target: target, strict: strict)
        case .explainCode(let languageHint):
            systemPrompt = Self.codeExplainSystemPrompt(
                target: target,
                strict: strict,
                languageHint: languageHint
            )
        }
        // `text` remains the raw selection for echo checks. The user message may also carry the passage.
        // 代码说明不能再接 “Translate ONLY …”：那条指令会要求逐字翻译，和说明作用冲突。
        let systemContent: String
        if let framed {
            switch mode {
            case .translate:
                systemContent = systemPrompt + framed.translationAddendum
            case .explainCode:
                systemContent = systemPrompt + framed.codeExplanationAddendum
            }
        } else {
            systemContent = systemPrompt
        }
        let userContent = framed?.userMessage ?? text

        var body: [String: Any] = [
            "model": config.model.trimmingCharacters(in: .whitespacesAndNewlines),
            "messages": [
                ["role": "system", "content": systemContent],
                ["role": "user",   "content": userContent]
            ],
            "temperature": strict ? 0.4 : 0.2,
            "stream": true
        ]
        applyVendorParams(into: &body)

        let req = try makeRequest(url: endpoint, timeout: 60, accept: "text/event-stream", body: body, attemptHeaders: attemptHeaders)

        var accumulated = ""
        var receivedHeaders = false
        let transport = TranslationTransportDiagnostics(request: req)
        do {
            let (bytes, response) = try await session.bytes(for: req, delegate: transport)
            receivedHeaders = response is HTTPURLResponse
            let http = response as? HTTPURLResponse
            guard let code = http?.statusCode, (200..<300).contains(code) else {
                var err = ""
                for try await line in bytes.lines {
                    err += line + "\n"
                    if err.count > 800 { break }
                }
                throw TranslationError.http(code: http?.statusCode ?? -1, body: err)
            }

            var completed = false
            var dataLines: [String] = []
            var eventCount = 0
            var contentChunkCount = 0
            var earlyEcho = false
            var validatedOutput: String?

            func validateOutput() throws {
                var failures: [TranslationValidator.Failure]
                switch mode {
                case .translate:
                    failures = TranslationValidator.validate(input: text, output: accumulated, target: target)
                    if billing != nil {
                        let lines = text.filter { $0 == "\n" }.count
                        if lines >= 2 && lines != accumulated.filter({ $0 == "\n" }).count {
                            failures.append(.lineStructureChanged)
                        }
                    }
                case .explainCode:
                    failures = TranslationValidator.validateCodeExplanation(input: text, output: accumulated, target: target)
                }
                if !failures.isEmpty {
                    throw QualityRejected(failures: failures, output: accumulated, complete: true)
                }
            }

            // 处理一个完整的 SSE event（多个 data: 行用 "\n" 拼接成 payload）。
            // Own-key streams can stop at the final choice; trial streams must also
            // read the trailing settlement event before [DONE].
            func emitEvent() async throws -> Bool {
                let payload = dataLines.joined(separator: "\n")
                dataLines.removeAll(keepingCapacity: true)
                eventCount += 1

                if payload == "[DONE]" { completed = true; return true }
                if payload.isEmpty { return false }

                guard
                    let data = payload.data(using: .utf8),
                    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else {
                    throw TranslationError.parse("服务发送的流式数据无法读取，请重试或更换服务。")
                }
                if json["translatehud_trial"] != nil {
                    if let settlement = TrialSettlement.parse(json: json) {
                        await billing?.note(settlement)
                        await onTrialSettlement?(settlement)
                    }
                    if (json["choices"] as? [[String: Any]])?.first == nil {
                        return false
                    }
                }
                if let error = json["error"], !(error is NSNull) { throw TranslationError.service(ServiceErrorMessage.stream(error)) }
                guard let choices = json["choices"] as? [[String: Any]] else {
                    throw TranslationError.parse("服务响应不符合流式翻译接口格式，请确认接口兼容性或更换服务。")
                }
                guard let first = choices.first else { return false }
                let finishReason = first["finish_reason"] as? String
                var stopHere = false
                if let reason = finishReason {
                    guard reason == "stop" else {
                        throw TranslationError.parse(ServiceErrorMessage.incompleteOutput(reason: reason))
                    }
                    completed = true
                    stopHere = onTrialSettlement == nil
                }
                let dlt = first["delta"] as? [String: Any] ?? first["message"] as? [String: Any]
                if let chunk = dlt?["content"] as? String, !chunk.isEmpty {
                    contentChunkCount += 1
                    accumulated += chunk

                    if !strict, !earlyEcho,
                       TranslationValidator.looksLikeEarlyEcho(accumulated: accumulated, fullInput: text, target: target) {
                        AppLog.info("流式早期检测到原文回吐（累积 \(accumulated.count) 字符匹配原文前缀），中断重试")
                        if billing == nil { throw QualityRejected(failures: [.echoedInput], output: accumulated) }
                        earlyEcho = true
                    }
                    if !earlyEcho { continuation.yield(.delta(accumulated)) }
                }
                // Report a validated final choice, then keep reading the trial receipt.
                if billing != nil, finishReason == "stop", contentChunkCount > 0,
                   (try? validateOutput()) != nil {
                    validatedOutput = accumulated
                    continuation.yield(.validated(accumulated))
                }
                return stopHere
            }

            func bufferedPayloadIsComplete() -> Bool {
                let payload = dataLines.joined(separator: "\n")
                if payload == "[DONE]" { return true }
                guard let data = payload.data(using: .utf8) else { return false }
                return (try? JSONSerialization.jsonObject(with: data)) != nil
            }

            for try await line in bytes.lines {
                try Task.checkCancellation()

                // SSE 事件以空行结束：把已缓存的 data: 行拼成完整 payload
                if line.isEmpty {
                    if !dataLines.isEmpty {
                        if try await emitEvent() { break }
                    }
                    continue
                }
                // 注释行
                if line.hasPrefix(":") { continue }
                // data: 行（支持多行；每行 SSE 规范允许一个 leading space）
                if line.hasPrefix("data:") {
                    var value = String(line.dropFirst("data:".count))
                    if value.hasPrefix(" ") { value.removeFirst() }

                    dataLines.append(value)
                    // Some providers omit event separators, including after their last event.
                    if bufferedPayloadIsComplete(), try await emitEvent() { break }
                }
                // 其他字段（event:/id:/retry:）忽略
            }
            // 流结束但末尾没有空行收尾 → 把残留的 data 行兜底 emit 一次
            if !dataLines.isEmpty {
                _ = try await emitEvent()
            }

            AppLog.info("流式完结(strict=\(strict)): events=\(eventCount) contentChunks=\(contentChunkCount) outLen=\(accumulated.count)")

            guard contentChunkCount > 0 else {
                throw TranslationError.parse("服务未输出任何译文，请重试或更换模型。")
            }
            guard completed else { throw TranslationError.parse("连接在译文完成前结束，结果不完整。请检查网络或代理后重试。") }
            if validatedOutput != accumulated { try validateOutput() }
            if earlyEcho && validatedOutput != accumulated { continuation.yield(.delta(accumulated)) }
            return accumulated
        } catch {
            let diagnosed = transport.annotate(error, receivedHeaders: receivedHeaders, receivedTranslation: !accumulated.isEmpty)
            if TranslationAttemptPolicy.isTransientTLSFailure(error, hasOutput: !accumulated.isEmpty) {
                throw ConnectionInterrupted(underlying: diagnosed)
            }
            throw diagnosed
        }
    }

    // MARK: - response_format（json_object）

    /// 已知支持 OpenAI 风格 `response_format: {"type": "json_object"}` 的服务商。
    /// 仅对批量请求添加；流式 + json_object 在某些厂商上有问题。
    private func applyJSONResponseFormat(into body: inout [String: Any]) {
        let host = config.chatCompletionsURL?.host?.lowercased() ?? ""
        let supporters = [
            "api.openai.com",
            "api.deepseek.com",
            "api.moonshot.cn",
            "open.bigmodel.cn",
            "dashscope.aliyuncs.com",
            "openrouter.ai"
        ]
        if supporters.contains(host) {
            body["response_format"] = ["type": "json_object"]
        }
    }

    // MARK: - 提示词
    // 试用后端 backend/src/trialMessages.js 有一份相同规则。改这里时两边一起改。
    // 中文例子只放在中文目标的 example 里，避免非中文目标的提示词串进汉字。

    /// 只在普通划词单独选中一个名字时使用。分隔符是空格、连字符、空格：` - `。
    /// 截图按条目批量翻译（表格单元格或单行）不用这条规则。
    static let standaloneNameRule = """
    Standalone name — use this ONLY when the entire selection being translated, ignoring surrounding quotes and punctuation, is one name. Do not rewrite a sentence or paragraph to insert an introduction for every name inside it. This overrides the TitleCase dictionary-word rule and the parenthetical category rule for that standalone name only.
    - Brand, product, company, organization, or uncommon person name: keep the original name, then ` - ` (space, hyphen, space), then one sentence in L introducing what it is. Do not return the bare name, and do not translate that name as an ordinary dictionary word.
    - Common place or famous person who already has an established name in L: output only that established name. Do not add ` - ` or an introduction.
    - Do not use the `original - one sentence` form for medical terms, drug names, or abbreviations. Translate medical terms and drug names into L normally. Leave abbreviations under the other rules, with no introduction.
    - URLs, emails, file paths, code, and version numbers stay verbatim and never get an introduction.
    """

    static let standaloneNameRetry = """
    If the entire selection is one standalone name, do not echo it and do not translate it as a dictionary word. A brand, product, company, organization, or uncommon person name must be the original name, then ` - `, then one sentence in L. A common place or famous person with an established L name must be only that L name. Never use that introduction for medical terms, drug names, abbreviations, URLs, emails, file paths, code, or version numbers.
    """

    /// 批量翻译用于截图表格单元格和截图单行，也用于划词的多段批量。这里禁止一句话介绍，避免撑乱表格。
    static let batchNameRule = """
    Batch names — this request translates JSON items, including screenshot table cells and screenshot lines. Do not add a one-sentence introduction to any item.
    - If one item's entire text, ignoring surrounding quotes and punctuation, is one brand, product, company, organization, or uncommon person name: keep the original name. Do not add ` - ` and a sentence. Do not translate that name as an ordinary dictionary word. If it has no established name in L, keep the original and append a short L category in parentheses.
    - If one item's entire text is a common place or famous person who already has an established name in L: output only that established name. Do not add an introduction.
    - Medical terms, drug names, and abbreviations: translate normally. Do not add an introduction.
    - A name inside a phrase or sentence follows the ordinary rules above. Do not insert an introduction for it.
    """

    static let batchNameRetry = """
    Do not add a one-sentence introduction to any JSON item, including a screenshot table cell or a screenshot line that is only a brand name. A common place or famous person with an established L name must be only that L name. A brand, product, company, organization, or uncommon person name with no established L name stays the original name, and may add a short L category in parentheses. Never use the `original - one sentence` form. Medical terms, drug names, and abbreviations follow the normal translation rules, with no introduction.
    """

    static func batchSystemPrompt(target: TargetLanguage, strict: Bool) -> String {
        let strictPrefix = strict ? """
        CRITICAL RETRY: A previous attempt failed because translatable non-L text was echoed unchanged.
        Translate EVERY meaningful non-L word and identifier inside each item's "text" value—including non-L words embedded in L sentences, ALL-CAPS or TitleCase dictionary words used as project/product names, bare function/variable/component names, camelCase/PascalCase/snake_case identifiers, and JSON keys *inside* cell text.
        STILL keep all Priority 1 items strictly verbatim: URLs, file paths, emails, random/opaque alphanumeric strings, hashes, numbers, dates, versions, structural punctuation, and text already in L.
        NEVER translate outer protocol keys (`results`, `i`, `t`).
        \(batchNameRetry)

        """ : ""
        return """
        Translate into \(target.promptName). Call that language L. Write naturally for an L reader.
        \(strictPrefix)The input is a JSON array of objects, each with an index and a "text" string. Translate only each item's "text" value into L.

        Priority 1 — Keep strictly verbatim (character-for-character; never translate, split, or alter):
        - URLs, file/URI paths, email addresses
        - Random or opaque alphanumeric IDs/strings, hashes, hex tokens (e.g. `qZk7mX91V`, `a3f9c2e1`)
        - Numbers, dates (e.g. `2026-05-12`), version strings (e.g. `v0.4.12`), standard ISO/technical/model codes (e.g. `UTF-8`, `USD`, `DIN 52328`)
        - Structural punctuation (`{}`, `[]`, `()`, quotes, commas, colons, semicolons, `=`)
        - Text already in L

        Priority 2 — Translate EVERY remaining non-L token with clear meaning into L:
        - Ordinary words, phrases, sentences, and common everyday measurement units (translate units naturally into L when idiomatic for L readers), including non-L words embedded inside L sentences (never leave a mixed L + non-L cell unchanged).
        - Inside a phrase or sentence, ALL-CAPS or TitleCase dictionary words in the source language, even when used as a project, product, or codename: always translate their word meaning. A JSON item that is only one name follows the batch-name rule instead.
        - Code identifiers and UI/code labels: `camelCase`, `PascalCase`, `snake_case`, `kebab-case`, function/variable/component names, and JSON keys appearing *inside* a cell's text value (translate into L when L differs from the identifier's language).
        - Mixed cells: when a cell combines translatable text with Priority 1 items, translate only the meaningful non-L text and keep every Priority 1 item verbatim.
        - Only for proper nouns with NO ordinary dictionary meaning that appear inside a phrase or sentence: use the established L name; if none exists, keep the original and append a short L category in parentheses.

        \(batchNameRule)

        \(compactExample(for: target, standaloneIntroduction: false))

        Output protocol:
        - Output ONLY a strict JSON object: {"results":[{"i": <index>, "t": <translated>}]}.
        - Include every input index exactly once.
        - NEVER translate or rename outer protocol keys (`results`, `i`, `t`); only translate keys found *inside* a cell's `"text"` string.
        - No markdown code fences, and no notes outside the JSON. Do not add a one-sentence introduction to any item.
        """
    }

    static func streamSystemPrompt(target: TargetLanguage, strict: Bool) -> String {
        let strictPrefix = strict ? """
        CRITICAL RETRY: A previous attempt failed because translatable non-L text was returned unchanged.
        Translate EVERY meaningful non-L word and identifier—including non-L words embedded in L sentences, ALL-CAPS dictionary words used as names, JSON keys, bare names, and snake_case/camelCase identifiers.
        STILL keep all Priority 1 items strictly verbatim: URLs, file paths, emails, random/opaque alphanumeric strings, hashes, numbers, dates, versions, structural punctuation, line breaks, indentation, and text already in L.
        \(standaloneNameRetry)

        """ : ""
        return """
        Translate into \(target.promptName). Call that language L. Write naturally for an L reader.
        \(strictPrefix)Priority 1 — Keep strictly verbatim (character-for-character; never translate, split, or alter):
        - URLs, file/URI paths, email addresses
        - Random or opaque alphanumeric IDs/strings, hashes, hex tokens (e.g. `qZk7mX91V`, `a3f9c2e1`)
        - Numbers, dates (e.g. `2026-05-12`), version strings (e.g. `v1.2.0`), standard ISO/technical codes (e.g. `UTF-8`, `USD`, `HTTP`, `DIN 52328`)
        - Structural punctuation (`{}`, `[]`, `()`, `"`, `,`, `:`, `;`, `=`), all line breaks, indentation, whitespace, and existing Markdown code fences
        - Text already in L

        Priority 2 — Translate EVERY remaining non-L token with clear meaning into L:
        - Ordinary words, phrases, sentences, common everyday measurement units (translate units naturally into L when idiomatic for L readers), comments, and enum-style strings (e.g. `"self_claimed"`, `"pending"`), including non-L words embedded inside L sentences.
        - Inside a phrase or sentence, ALL-CAPS or TitleCase dictionary words in the source language, even when used as a project or product name: always translate their word meaning. A selection that is only one standalone name follows the standalone-name rule instead.
        - Code identifiers (`camelCase`, `PascalCase`, `snake_case`, `kebab-case`, function/variable/component names, JSON keys) when L differs from the identifier's language.
        - Only for proper nouns with NO ordinary dictionary meaning that appear inside a phrase or sentence: use the established L name; if none exists, keep the original and append a short L category in parentheses.

        \(standaloneNameRule)

        \(compactExample(for: target, standaloneIntroduction: true))

        Line & format protocol:
        - Preserve the EXACT number of input lines (one-to-one line alignment; never merge or split lines).
        - Do NOT add missing code lines, closing brackets, summaries, outer quotes, or preamble. The one-sentence introduction for a standalone brand, product, company, organization, or uncommon person name is the translation itself.
        - Preserve Markdown code fences only when they already exist in the input; never add new fences.
        - Output ONLY the translated text.
        """
    }

    /// 代码作用说明。与 `backend/src/trialMessages.js` 的 `codeExplainSystem` 对齐。
    /// 这里不放单独品牌名规则；品牌名、地名、人名和普通句子走 `streamSystemPrompt`。
    static func codeExplainSystemPrompt(
        target: TargetLanguage,
        strict: Bool,
        languageHint: String?
    ) -> String {
        let strictPrefix = strict ? """
        CRITICAL RETRY: A previous attempt echoed the raw code, used the wrong language, or wrapped the output in code fences.
        You MUST write a concise plain-text explanation of what the code does strictly in \(target.promptName), with NO code fences and NO verbatim code dump.

        """ : ""
        let hintLine = languageHint.flatMap { hint in
            let trimmed = hint.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : "Code language hint: \(trimmed).\n"
        } ?? ""
        return """
        Explain what the following code does and its runtime effect in \(target.promptName). Call that language L.
        \(strictPrefix)\(hintLine)Rules:
        - Summarize the purpose, behavior, and key execution effect clearly and concisely in L (typically 1–4 short sentences or concise bullet points for multi-step logic).
        - Do NOT translate the code word-for-word or line-by-line into translated pseudo-code.
        - Do NOT echo the original code back verbatim or wrap your response in Markdown code fences (```).
        - You may refer to key function, variable, API, or command names in their original spelling when helpful for clarity.
        - Output ONLY the explanation in L, with no preamble like "Here is an explanation:".
        """
    }

    static func compactExample(for target: TargetLanguage, standaloneIntroduction: Bool = true) -> String {
        switch target {
        case .chinese:
            let nameExample = standaloneIntroduction
                ? "standalone `Stripe` → `Stripe - 一家做在线支付的公司`"
                : "a table cell or batch line that is only `Stripe` → `Stripe（在线支付）`"
            return "Examples: `在 LOLLIPOP 里的例子` → `在棒棒糖里的例子`; `PageHeader MessageInput` → `页面头部 消息输入`; `useAudioCapture` → `使用音频捕获`; `350mm` → `350毫米`; `See https://example.invalid/a?b=2 for qZk7mX91V` → `查看 https://example.invalid/a?b=2 了解 qZk7mX91V`; \(nameExample); `London` → `伦敦`; `Musk` → `马斯克`."
        case .english:
            return "Examples: `CLTC续航（km）` → `CLTC Range (km)`; `73.6kWh 弗迪刀片电池` → `73.6kWh FinDreams Blade Battery`; `查看 https://example.invalid/a?b=2 了解 qZk7mX91V` → `See https://example.invalid/a?b=2 for qZk7mX91V`."
        default:
            return "Write all translated text strictly in L; never output another language except Priority 1 verbatim tokens."
        }
    }

    // MARK: - 厂商专属参数

    private func makeRequest(url: URL, timeout: TimeInterval, accept: String?, body: [String: Any],
                             attemptHeaders: [String: String] = [:]) throws -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let accept { req.setValue(accept, forHTTPHeaderField: "Accept") }
        if !config.apiKey.isEmpty {
            req.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        }
        for (field, value) in extraHTTPHeaders where !value.isEmpty {
            req.setValue(value, forHTTPHeaderField: field)
        }
        for (field, value) in attemptHeaders { req.setValue(value, forHTTPHeaderField: field) }
        if onTrialSettlement != nil {
            req.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: TranslationTransportDiagnostics.header)
        }
        var payload = body
        if attemptHeaders["X-TranslateHUD-Retry-Of"] != nil {
            // Older workers reject this field before billing if a rollout removes retry support.
            payload["translatehud_quality_retry"] = true
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return req
    }

    private func applyVendorParams(into body: inout [String: Any]) {
        let host = config.chatCompletionsURL?.host?.lowercased() ?? ""
        if host == "api.deepseek.com" {
            body["thinking"] = ["type": "disabled"]
        }
    }

    // MARK: - 工具

    private func stripCodeFence(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("```") else { return t }
        if let nl = t.firstIndex(of: "\n") {
            t = String(t[t.index(after: nl)...])
        }
        if t.hasSuffix("```") {
            t = String(t.dropLast(3))
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}


final class TranslationTransportDiagnostics: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let header = "X-TranslateHUD-Trace-Id"
    static let errorInfoKey = "TranslateHUD.TranslationTransport"
    private let traceId: String?
    private let lock = NSLock()
    private var requestSent: Bool?
    private var receivedResponseHeaders = false

    init(request: URLRequest) {
        traceId = request.value(forHTTPHeaderField: Self.header)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.withLock {
            let transactions = metrics.transactionMetrics.filter { $0.resourceFetchType == .networkLoad }
            if !transactions.isEmpty {
                if transactions.contains(where: { $0.countOfRequestHeaderBytesSent > 0 || $0.countOfRequestBodyBytesSent > 0 }) {
                    requestSent = true
                } else if transactions.allSatisfy({ $0.requestStartDate == nil }) {
                    requestSent = false
                }
            }
            receivedResponseHeaders = metrics.transactionMetrics.contains { $0.response is HTTPURLResponse }
        }
    }

    func annotate(_ error: Error, receivedHeaders: Bool = false, receivedTranslation: Bool = false) -> Error {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain, nsError.code != URLError.cancelled.rawValue else { return error }
        let fields = lock.withLock {
            FailureEvent.NetworkDiagnostics(
                urlErrorCode: nsError.code,
                requestSent: receivedHeaders || receivedResponseHeaders ? true : requestSent,
                responseHeadersReceived: receivedHeaders || receivedResponseHeaders,
                translationReceived: receivedTranslation,
                traceId: traceId
            )
        }
        let sent = fields.requestSent.map { String($0) } ?? "unknown"
        AppLog.notice("translation_transport_failure code=\(fields.urlErrorCode) request_sent=\(sent) response_headers=\(fields.responseHeadersReceived) translation_received=\(fields.translationReceived) trace_id=\(fields.traceId ?? "none")")
        var userInfo = nsError.userInfo
        userInfo[Self.errorInfoKey] = fields
        return NSError(domain: nsError.domain, code: nsError.code, userInfo: userInfo)
    }
}
