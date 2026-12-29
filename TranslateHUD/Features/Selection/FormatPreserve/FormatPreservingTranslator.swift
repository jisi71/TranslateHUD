import Foundation

/// 把划词保格式管线接到现有 Translator：按真分段送译，再拼回并还原 Markdown 占位。
struct FormatPreservingTranslator: BatchPreviewTranslator, @unchecked Sendable {
    let base: any Translator
    let prepared: SelectionFormatPrepared
    var allowsAutomaticLineFallback: Bool { base.allowsAutomaticLineFallback && prepared.codeBlocksToExplain.isEmpty }
    var expectsLineAlignment: Bool { prepared.codeBlocksToExplain.isEmpty }

    // Only plain selections on a ready translation route are eligible. A
    // reference passage, formatting or a provider error must retain its own flow.
    private func localTerm(target: TargetLanguage, context: SelectionFetcher.TextContext?) -> String? {
        guard target == .chinese, context == nil, prepared.codeBlocksToExplain.isEmpty,
              prepared.segmentsToTranslate.count == 1,
              let source = prepared.segmentsToTranslate.first, source == prepared.displayOriginal,
              (base as? OpenAICompatibleTranslator)?.config.isUsable == true || base is TrialProxyTranslator,
              let term = TranslationLexicon.shared.standaloneTranslation(source) else { return nil }
        return try? checkedRestored([term], target: target)
    }

    func translate(
        _ texts: [String],
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext?
    ) async throws -> [String] {
        // 选区主路径只占一个「整段译文」槽位。
        if texts.count == 1 {
            if let term = localTerm(target: target, context: context) {
                try Task.checkCancellation()
                return [term]
            }
            let restored = try await translatePrepared(to: target, context: context)
            return [restored]
        }
        // 流式换行兜底等把原文拆成多行时，交给底层逐条译，避免长度对不齐。
        return try await base.translate(texts, to: target, context: context)
    }

    func translateStreaming(
        _ text: String,
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext?
    ) -> AsyncThrowingStream<TranslationStreamEvent, Error> {
        if prepared.isStandaloneCodeExplanation, let block = prepared.codeBlocksToExplain.first {
            return AsyncThrowingStream { continuation in
                Task {
                    do {
                        var lastPartial = ""
                        let hint = block.language.isEmpty ? nil : block.language
                        for try await event in base.explainCodeStreaming(block.code, languageHint: hint, to: target, context: context) {
                            switch event {
                            case .delta(let partial):
                                lastPartial = partial
                                continuation.yield(.delta(partial))
                            case .validated(let value):
                                lastPartial = value
                                let failures = TranslationValidator.validateCodeExplanation(input: block.code, output: value, target: target)
                                if failures.isEmpty {
                                    continuation.yield(.validated(value))
                                }
                            case .reset(let reason):
                                lastPartial = ""
                                continuation.yield(.reset(reason: reason))
                            }
                        }
                        let failures = TranslationValidator.validateCodeExplanation(input: block.code, output: lastPartial, target: target)
                        if !failures.isEmpty {
                            throw TranslationError.qualityFailures(failures)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
        }

        let segments = prepared.segmentsToTranslate
        if !prepared.codeBlocksToExplain.isEmpty || segments.count > 1 {
            return AsyncThrowingStream { continuation in
                Task {
                    do {
                        let restored = try await translatePrepared(to: target, context: context)
                        continuation.yield(.delta(restored))
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
        }
        if segments.isEmpty {
            return AsyncThrowingStream { continuation in
                do {
                    continuation.yield(.delta(try checkedRestored([], target: target)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }

        if let term = localTerm(target: target, context: context) {
            return AsyncThrowingStream { continuation in
                if Task.isCancelled { continuation.finish(throwing: CancellationError()); return }
                continuation.yield(.delta(term))
                continuation.finish()
            }
        }
        let segment = segments[0]
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    var lastPartial = ""
                    var inherited: TranslationSoftWarning?
                    do {
                        for try await event in base.translateStreaming(segment, to: target, context: context) {
                            switch event {
                            case .delta(let partial):
                                lastPartial = partial
                                continuation.yield(.delta(prepared.restore(translatedSegments: [partial])))
                            case .validated(let value):
                                lastPartial = value
                                if let restored = try? checkedRestored([value], target: target) {
                                    continuation.yield(.validated(restored))
                                }
                            case .reset(let reason):
                                lastPartial = ""
                                continuation.yield(.reset(reason: reason))
                            }
                        }
                    } catch let warning as TranslationSoftWarning {
                        guard warning.outputs.count == 1 else { throw TranslationError.parse("保格式候选数量不一致。") }
                        inherited = warning
                        lastPartial = warning.outputs[0]
                    }
                    _ = try checkedRestored([lastPartial], target: target, inherited: inherited)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    var supportsBatchPreview: Bool {
        prepared.codeBlocksToExplain.isEmpty && prepared.segmentsToTranslate.count > 1
            && (base as? OpenAICompatibleTranslator)?.supportsStructuredStream == true
    }

    func translateWithPreview(
        _ texts: [String], to target: TargetLanguage, context: SelectionFetcher.TextContext?,
        onPreview: @escaping @Sendable (String) async -> Void
    ) async throws -> [String] {
        guard texts.count == 1, supportsBatchPreview else {
            return try await translate(texts, to: target, context: context)
        }
        let result = try await translatePrepared(to: target, context: context) { slots in
            guard !slots.isEmpty else { await onPreview(""); return }
            let parts = slots.map { $0 ?? "…" }
            await onPreview(prepared.restore(translatedSegments: parts))
        }
        return [result]
    }

    private func translatePrepared(
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext?,
        preview: BatchPreviewSink? = nil
    ) async throws -> String {
        let segments = prepared.segmentsToTranslate
        let codeBlocks = prepared.codeBlocksToExplain

        if segments.isEmpty && codeBlocks.isEmpty {
            return try checkedRestored([], target: target)
        }

        if codeBlocks.isEmpty {
            let translated: [String]
            let inherited: TranslationSoftWarning?
            do {
                if let preview, let client = base as? OpenAICompatibleTranslator {
                    translated = try await client.translateBatch(segments, to: target, context: context, preview: preview)
                } else {
                    translated = try await base.translate(segments, to: target, context: context)
                }
                inherited = nil
            } catch let warning as TranslationSoftWarning {
                translated = warning.outputs
                inherited = warning
            }
            return try checkedRestored(translated, target: target, inherited: inherited)
        }

        // Pure standalone code block (batch entry point).
        if segments.isEmpty && codeBlocks.count == 1 {
            let block = codeBlocks[0]
            let hint = block.language.isEmpty ? nil : block.language
            let explanation = try await base.explainCode(block.code, languageHint: hint, to: target, context: context)
            let failures = TranslationValidator.validateCodeExplanation(input: block.code, output: explanation, target: target)
            if !failures.isEmpty { throw TranslationError.qualityFailures(failures) }
            return prepared.restore(translatedSegments: [], codeExplanations: [explanation])
        }

        // Mixed prose + fenced code block(s): run prose translation and code explanations concurrently.
        async let proseTask: (translated: [String], warning: TranslationSoftWarning?) = {
            guard !segments.isEmpty else { return ([], nil) }
            do {
                return (try await base.translate(segments, to: target, context: context), nil)
            } catch let warning as TranslationSoftWarning {
                return (warning.outputs, warning)
            }
        }()

        async let explanationsTask: [String] = try await withThrowingTaskGroup(of: (Int, String).self) { group in
            for (idx, block) in codeBlocks.enumerated() {
                group.addTask {
                    let hint = block.language.isEmpty ? nil : block.language
                    let explanation = try await base.explainCode(block.code, languageHint: hint, to: target, context: context)
                    let failures = TranslationValidator.validateCodeExplanation(input: block.code, output: explanation, target: target)
                    if !failures.isEmpty { throw TranslationError.qualityFailures(failures) }
                    return (idx, explanation)
                }
            }
            var ordered = Array(repeating: "", count: codeBlocks.count)
            for try await (idx, explanation) in group {
                ordered[idx] = explanation
            }
            return ordered
        }

        let (proseResult, explanations) = try await (proseTask, explanationsTask)
        return try checkedRestored(
            proseResult.translated,
            codeExplanations: explanations,
            target: target,
            inherited: proseResult.warning
        )
    }

    /// Validate the complete restored display, including prose hidden from base segments.
    /// Preserve every base flag; restoration cannot downgrade a hard failure.
    private func checkedRestored(_ translations: [String], codeExplanations: [String] = [], target: TargetLanguage,
                                 inherited: TranslationSoftWarning? = nil) throws -> String {
        let segments = prepared.segmentsToTranslate
        guard translations.count == segments.count,
              translations.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw TranslationError.parse("保格式译文数量不一致或包含空项，结果不完整。")
        }
        for (source, output) in zip(segments, translations) {
            guard MarkdownStructureGuard.markers(in: source) == MarkdownStructureGuard.markers(in: output) else {
                throw TranslationError.parse("译文缺少或重复了原文中的受保护内容，请重试。")
            }
        }
        guard codeExplanations.count == prepared.codeBlocksToExplain.count,
              codeExplanations.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw TranslationError.parse("代码说明数量不一致或包含空项，结果不完整。")
        }
        if let inherited {
            guard inherited.hasCompleteSnapshot, inherited.target == target,
                  inherited.sourceItems.count == segments.count,
                  zip(inherited.sourceItems, segments).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) }) else {
                throw TranslationError.parse("保格式候选原文或质量结果无法对应。")
            }
        }
        let restored = prepared.restore(translatedSegments: translations, codeExplanations: codeExplanations)
        // A standalone mail URI has no translatable label. Keep its query
        // intact and use Markdown's explicit link form for the entire address.
        if segments.isEmpty, codeExplanations.isEmpty, restored == prepared.displayOriginal,
           restored.range(of: #"(?i)^mailto:[^\s<>]+$"#, options: .regularExpression) != nil {
            return "<" + restored + ">"
        }
        var complete: [TranslationValidator.Failure] = []
        if let prosePair = prepared.proseOnlyPair(translatedSegments: translations) {
            complete = TranslationValidator.validate(input: prosePair.original, output: prosePair.restored, target: target)
            if TranslationValidator.hasUntranslatedProseUnit(input: prosePair.original, output: prosePair.restored, target: target),
               !complete.contains(.underTranslated) {
                complete.append(.underTranslated)
            }
        } else if prepared.codeBlocksToExplain.isEmpty {
            complete = TranslationValidator.validate(input: prepared.displayOriginal, output: restored, target: target)
            if TranslationValidator.hasUntranslatedProseUnit(input: prepared.displayOriginal, output: restored, target: target),
               !complete.contains(.underTranslated) {
                complete.append(.underTranslated)
            }
        }
        let baseFailures: [TranslationValidator.Failure] = inherited.map { warning in
            warning.itemFailures.flatMap { $0 } + warning.additionalFailures
        } ?? []
        let all = baseFailures + complete
        guard !all.isEmpty else { return restored }
        guard TranslationSoftWarning.isOnlyUnderTranslated(all) else { throw TranslationError.qualityFailures(all) }
        if let inherited {
            throw inherited.replacingOutputs([restored], additional: complete, displaySources: [prepared.displayOriginal])
        }
        // No provider items means no actual provider snapshot to attach to a soft result.
        guard let warning = TranslationSoftWarning.make(sources: segments,
            candidates: translations, target: target, failures: translations.map { _ in [] }, additional: complete,
            model: (base as? OpenAICompatibleTranslator)?.config.model ?? "abstract-translator",
            origin: "selection.restore.completeQC", outputs: [restored], displaySources: [prepared.displayOriginal]) else {
            throw TranslationError.qualityFailures(all)
        }
        throw warning
    }
}
