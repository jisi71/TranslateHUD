import Foundation

struct ScreenshotTextRun: Equatable, Sendable {
    let text: String
    let isStrong: Bool
}

struct ScreenshotTextSpan: Equatable, Sendable {
    let start: Int
    let end: Int
}

struct ScreenshotStyledText: Equatable, Sendable {
    let text: String
    /// UTF-8 byte offsets, inclusive start and exclusive end.
    let boldRanges: [ScreenshotTextSpan]
    /// Local context for validation; this is never sent to the model.
    let isTableCell: Bool

    init(text: String, boldRanges: [ScreenshotTextSpan], isTableCell: Bool = false) {
        self.text = text
        self.boldRanges = boldRanges
        self.isTableCell = isTableCell
    }

    /// Small uppercase labels and letter-number codes can be table identifiers.
    var mayKeepTableLabel: Bool {
        guard isTableCell, text.utf8.count <= 32 else { return false }
        return text.range(
            of: #"\A(?:[A-Z]|[A-Z]{1,3}[0-9]{1,4})(?:[ \t]+(?:[A-Z]|[A-Z]{1,3}[0-9]{1,4})){0,7}\z"#,
            options: .regularExpression
        ) != nil
    }

    func ranges() throws -> [Range<String.Index>] {
        var previous = 0
        return try boldRanges.map { span in
            guard span.start >= previous, span.start < span.end, span.end <= text.utf8.count,
                  let start8 = text.utf8.index(text.utf8.startIndex, offsetBy: span.start, limitedBy: text.utf8.endIndex),
                  let end8 = text.utf8.index(text.utf8.startIndex, offsetBy: span.end, limitedBy: text.utf8.endIndex),
                  let start = String.Index(start8, within: text), let end = String.Index(end8, within: text),
                  (start == text.endIndex || text.indices.contains(start)),
                  (end == text.endIndex || text.indices.contains(end)),
                  text[start..<end].rangeOfCharacter(from: .newlines) == nil else {
                throw TranslationError.parse("粗体位置无法可靠对应，请重试。")
            }
            previous = span.end
            return start..<end
        }
    }
}

protocol ScreenshotStyledTranslator: Translator {
    func translateStyled(_ items: [ScreenshotStyledText], to target: TargetLanguage,
                         context: SelectionFetcher.TextContext?) async throws -> [ScreenshotStyledText]
}

struct ScreenshotTrialResult: Sendable {
    let items: [ScreenshotStyledText]
    let didSettle: Bool
}

/// Fixed diagnostic stages; never attach response text or provider messages.
enum ScreenshotFailureStage: String, Error, Sendable {
    case serverFormat, serverResponse, responseEnvelope, incompleteOutput
    case translationJSON, itemMapping, boldRanges, quality, rendering, unknown
}

struct ScreenshotSettledFailure: LocalizedError, Sendable {
    let stage: ScreenshotFailureStage

    var errorDescription: String? {
        switch stage {
        case .serverFormat: return "本次翻译用量已结算，译文格式无法可靠还原。"
        case .boldRanges: return "本次翻译用量已结算，未能可靠保留粗体位置。"
        case .serverResponse: return "本次翻译用量已结算，服务返回错误。"
        case .responseEnvelope: return "本次翻译用量已结算，服务响应无法读取。"
        case .incompleteOutput: return "本次翻译用量已结算，服务返回的译文不完整。"
        case .translationJSON: return "本次翻译用量已结算，译文格式无法读取。"
        case .itemMapping: return "本次翻译用量已结算，译文无法与截图内容逐项对应。"
        case .quality: return "本次翻译用量已结算，译文未通过质量检查。"
        case .rendering: return "本次翻译用量已结算，译文无法按截图结构显示。"
        case .unknown: return "本次翻译用量已结算，未能生成可用结果，原因暂未确定。"
        }
    }
}

struct ScreenshotUnconfirmedFailure: LocalizedError, Sendable {
    let stage: ScreenshotFailureStage
    var errorDescription: String? { "截图翻译未能完成，未收到用量结算确认。" }
}

func screenshotSettledFailure(_ stage: ScreenshotFailureStage) -> ScreenshotSettledFailure {
    AppLog.error("screenshot_translation_failure stage=\(stage.rawValue) settled=true")
    return ScreenshotSettledFailure(stage: stage)
}

func screenshotUnconfirmedFailure(_ stage: ScreenshotFailureStage) -> ScreenshotUnconfirmedFailure {
    AppLog.error("screenshot_translation_failure stage=\(stage.rawValue) settled=false")
    return ScreenshotUnconfirmedFailure(stage: stage)
}

protocol ScreenshotTrialBillingRoute: Translator {
    func translateScreenshot(_ items: [ScreenshotStyledText], to target: TargetLanguage,
                             context: SelectionFetcher.TextContext?) async throws -> ScreenshotTrialResult
}

struct ScreenshotTranslationPlan: Sendable {
    enum Block: Sendable {
        case text(runs: [ScreenshotTextRun], heading: Int?)
        case table(rows: [[String]], cellRuns: [[[ScreenshotTextRun]]] = [], spans: [ScreenshotCellSpan] = [])
    }

    let blocks: [Block]
    var tableStylesNeedReview = false
    var isCodeListing = false

    var sourceItems: [ScreenshotStyledText] {
        blocks.flatMap { block -> [ScreenshotStyledText] in
            switch block {
            case .text(let runs, _):
                let value = Self.styled(runs)
                return value.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [value]
            case .table(let rows, let cellRuns, _):
                return rows.enumerated().flatMap { rowIndex, row in
                    row.enumerated().compactMap { columnIndex, text -> ScreenshotStyledText? in
                        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                        let runs = cellRuns.indices.contains(rowIndex) && cellRuns[rowIndex].indices.contains(columnIndex)
                            ? cellRuns[rowIndex][columnIndex] : []
                        return Self.styled(runs.isEmpty ? [.init(text: text, isStrong: false)] : runs, isTableCell: true)
                    }
                }
            }
        }
    }

    private static func styled(_ runs: [ScreenshotTextRun], isTableCell: Bool = false) -> ScreenshotStyledText {
        var text = "", ranges: [ScreenshotTextSpan] = []
        for run in runs {
            let start = text.utf8.count
            text += run.text
            if run.isStrong && !run.text.isEmpty {
                if let last = ranges.last,
                   text.utf8.dropFirst(last.end).prefix(start - last.end).allSatisfy({ $0 == 0x20 || $0 == 0x09 }) {
                    ranges[ranges.count - 1] = .init(start: last.start, end: text.utf8.count)
                } else { ranges.append(.init(start: start, end: text.utf8.count)) }
            }
        }
        return .init(text: text, boldRanges: ranges, isTableCell: isTableCell)
    }

    private var structureIsValid: Bool {
        blocks.allSatisfy { block in
            guard case .table(let rows, let runs, let spans) = block else { return true }
            let table = ScreenshotTable(rows: rows, normalizedBox: .zero, hasMergedCells: !spans.isEmpty, spans: spans)
            guard table.hasValidSpans else { return false }
            guard !runs.isEmpty else { return true }
            guard runs.count == rows.count else { return false }
            return rows.indices.allSatisfy { row in
                runs[row].count == rows[row].count && rows[row].indices.allSatisfy { column in
                    runs[row][column].map(\.text).joined().utf8.elementsEqual(rows[row][column].utf8)
                }
            }
        }
    }

    var sourceTexts: [String] { sourceItems.map(\.text) }
    var tableSpans: [[ScreenshotCellSpan]] {
        blocks.compactMap { block in
            guard case .table(_, _, let spans) = block else { return nil }
            return spans
        }
    }
    var sourceForQuota: String { sourceTexts.joined(separator: "\n") }

    var supportsStreaming: Bool { streamingSource != nil }

    var streamingSource: String? {
        guard !blocks.isEmpty else { return nil }
        var paragraphs: [String] = []
        for block in blocks {
            guard case .text(let runs, heading: nil) = block else { return nil }
            let item = Self.styled(runs)
            guard item.boldRanges.isEmpty, Self.isStreamingParagraph(item.text) else { return nil }
            paragraphs.append(item.text)
        }
        return paragraphs.joined(separator: isCodeListing ? "\n" : "\n\n")
    }

    private static func isStreamingParagraph(_ text: String) -> Bool {
        !text.contains(where: \.isNewline) && !text.trimmingCharacters(in: .whitespaces).isEmpty
    }

    fileprivate func renderStreamingResult(_ text: String) throws -> String {
        if isCodeListing, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return Self.streamingMarkdown(text)
        }
        var paragraphs = Self.streamingParagraphs(from: text)
        guard !paragraphs.isEmpty else {
            throw TranslationError.parse("服务返回了空译文，请重试或更换模型。")
        }
        if blocks.count >= IndexedTranslationLines.minimumCount, paragraphs.count != blocks.count {
            throw TranslationError.qualityFailures([.lineStructureChanged])
        }
        if paragraphs.count > blocks.count {
            paragraphs = Self.mergeStreamingParagraphs(paragraphs, into: blocks.count)
        }
        if paragraphs.count == blocks.count,
           let rendered = try? render(paragraphs.map { .init(text: $0, boldRanges: []) }) {
            return rendered
        }
        // Keep a usable translation visible when paragraph counts still cannot be aligned.
        return Self.streamingMarkdown(paragraphs.joined(separator: "\n\n"))
    }

    /// Split model output into display paragraphs. Blank lines separate paragraphs;
    /// a single newline inside a paragraph is treated as a wrapped line and joined.
    private static func streamingParagraphs(from text: String) -> [String] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var paragraphs: [String] = []
        var lines: [String] = []
        func flush() {
            let joined = joinStreamingLines(lines)
            if !joined.isEmpty { paragraphs.append(joined) }
            lines = []
        }
        for line in normalized.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                flush()
            } else {
                lines.append(line.trimmingCharacters(in: .whitespaces))
            }
        }
        flush()
        return paragraphs
    }

    private static func mergeStreamingParagraphs(_ paragraphs: [String], into target: Int) -> [String] {
        var merged = paragraphs
        while merged.count > target {
            guard let index = bestStreamingMergeIndex(in: merged) else { break }
            merged[index] = joinStreamingFragments(merged[index], merged[index + 1])
            merged.remove(at: index + 1)
        }
        return merged
    }

    private static func bestStreamingMergeIndex(in paragraphs: [String]) -> Int? {
        var bestIndex: Int?
        var bestScore = 0
        for index in 0..<(paragraphs.count - 1) {
            let score = streamingMergeScore(left: paragraphs[index], right: paragraphs[index + 1])
            if score > bestScore {
                bestScore = score
                bestIndex = index
            }
        }
        return bestScore >= 4 ? bestIndex : nil
    }

    private static func streamingMergeScore(left: String, right: String) -> Int {
        let leftOpen = !endsWithSentenceTerminator(left)
        let rightFragment = right.trimmingCharacters(in: .whitespaces).count <= 8
        let continuation = startsWithContinuation(right)
        guard leftOpen || rightFragment || continuation else { return 0 }
        var score = 0
        if rightFragment && (leftOpen || continuation) { score += 4 }
        if continuation { score += 3 }
        if leftOpen { score += 2 }
        if endsWithClausePunctuation(left) { score += 1 }
        return score
    }

    private static func endsWithSentenceTerminator(_ text: String) -> Bool {
        let closers: Set<Character> = ["\"", "'", "”", "’", "」", "』", "）", ")", "]", "》", "〉"]
        var characters = Array(text.trimmingCharacters(in: .whitespaces))
        while let last = characters.last, closers.contains(last) { characters.removeLast() }
        guard let last = characters.last else { return false }
        return "。！？.!?…".contains(last)
    }

    private static func endsWithClausePunctuation(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespaces).last else { return false }
        return "，、,;；:：".contains(last)
    }

    private static func startsWithContinuation(_ text: String) -> Bool {
        guard let first = text.trimmingCharacters(in: .whitespaces).first else { return false }
        if first.isLowercase { return true }
        return "，、,.;；:：)）]".contains(first)
    }

    private static func joinStreamingLines(_ lines: [String]) -> String {
        lines.reduce(into: "") { partial, line in
            partial = partial.isEmpty ? line : joinStreamingFragments(partial, line)
        }
    }

    private static func joinStreamingFragments(_ left: String, _ right: String) -> String {
        guard let last = left.last, let first = right.first else { return left + right }
        if last.isWhitespace || first.isWhitespace { return left + right }
        return needsStreamingJoinSpace(last, first) ? left + " " + right : left + right
    }

    private static func needsStreamingJoinSpace(_ left: Character, _ right: Character) -> Bool {
        if isCJKCharacter(left) || isCJKCharacter(right) { return false }
        return (left.isLetter || left.isNumber) && (right.isLetter || right.isNumber)
    }

    private static func isCJKCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }
    }

    fileprivate static func streamingMarkdown(_ text: String) -> String {
        encodeEdgeSpaces(escape(text))
    }
    var sourceIsRepresentable: Bool { structureIsValid && (try? render(sourceItems)) != nil }
    var withoutStyles: ScreenshotTranslationPlan {
        let plainBlocks = blocks.map { block -> Block in
            switch block {
            case .text(let runs, let heading):
                return .text(runs: runs.map { .init(text: $0.text, isStrong: false) }, heading: heading)
            case .table(let rows, _, let spans): return .table(rows: rows, spans: spans)
            }
        }
        return ScreenshotTranslationPlan(blocks: plainBlocks, tableStylesNeedReview: tableStylesNeedReview, isCodeListing: isCodeListing)
    }

    var originalMarkdown: String {
        if let result = try? render(sourceItems) { return result }
        let plain = withoutStyles
        return (try? plain.render(plain.sourceItems)) ?? sourceTexts.map(Self.escape).joined(separator: "\n\n")
    }

    func render(_ translations: [ScreenshotStyledText]) throws -> String {
        guard structureIsValid else { throw TranslationError.parse("截图表格内容与粗体位置不一致，请核对。") }
        let sources = sourceItems
        guard translations.count == sources.count else {
            throw TranslationError.parse("译文数量与截图内容不一致，请重试。")
        }
        var index = 0
        func value(for original: String) throws -> ScreenshotStyledText {
            guard !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .init(text: original, boldRanges: [])
            }
            let translated = translations[index]
            let source = sources[index]
            index += 1
            guard !translated.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  translated.boldRanges.count == source.boldRanges.count else {
                throw TranslationError.parse("截图译文或粗体位置不完整，请重试。")
            }
            _ = try translated.ranges()
            return translated
        }
        var rendered: [String] = []
        var expected: [DisplayPiece] = []
        for block in blocks {
            switch block {
            case .text(let runs, let heading):
                let result = try value(for: runs.map(\.text).joined())
                let body = try Self.markdown(for: result)
                if let heading { rendered.append(String(repeating: "#", count: max(1, min(6, heading))) + " " + body) }
                else { rendered.append(body) }
                let text = DisplayText(value: result, heading: heading.map { max(1, min(6, $0)) })
                if case .text(let previous)? = expected.last {
                    expected[expected.count - 1] = .text(previous + [text])
                } else { expected.append(.text([text])) }
            case .table(let rows, _, _):
                guard let width = rows.map(\.count).max(), width >= 2 else {
                    throw TranslationError.parse("截图表格结构不完整，请重试。")
                }
                let translatedRows = try rows.map { row -> [ScreenshotStyledText] in
                    try (0..<width).map { column in
                        try Self.flattenLines(value(for: column < row.count ? row[column] : ""))
                    }
                }
                func row(_ cells: [String]) -> String { "| " + cells.joined(separator: " | ") + " |" }
                let formatted = try translatedRows.map { try $0.map(Self.markdown) }
                let separator = "| " + Array(repeating: "---", count: width).joined(separator: " | ") + " |"
                rendered.append(([row(formatted[0]), separator] + formatted.dropFirst().map(row)).joined(separator: "\n"))
                expected.append(.table(translatedRows))
            }
        }
        let markdown = rendered.joined(separator: "\n\n")
        try Self.verifyDisplay(markdown, expected: expected)
        return markdown
    }

    private struct DisplayText {
        let value: ScreenshotStyledText
        let heading: Int?
    }

    private enum DisplayPiece {
        case text([DisplayText])
        case table([[ScreenshotStyledText]])
    }

    /// Follow BlocksView's segmentation and its actual Markdown parser. The inline
    /// parser alone accepts text that the full parser later changes into a code block.
    private static func verifyDisplay(_ markdown: String, expected: [DisplayPiece]) throws {
        if expected.isEmpty && markdown.isEmpty { return }
        var actual: [MarkdownDisplay.ProsePiece] = []
        for segment in MarkdownDisplay.segments(from: markdown) {
            guard !segment.isQuote else { throw displayError() }
            let body = MarkdownDisplay.proseEdgeBlankCounts(segment.markdown).body
            actual.append(contentsOf: MarkdownDisplay.prosePieces(from: body))
        }
        guard actual.count == expected.count else { throw displayError() }
        for (piece, reference) in zip(actual, expected) {
            switch (piece, reference) {
            case (.markdown(let content), .text(let texts)):
                try verifyText(MarkdownDisplay.parse(content), expected: texts, trimEdgeNewlines: true)
            case (.table(let cells), .table(let rows)):
                guard cells.count == rows.count else { throw displayError() }
                for (actualRow, expectedRow) in zip(cells, rows) {
                    guard actualRow.count == expectedRow.count else { throw displayError() }
                    for (cell, value) in zip(actualRow, expectedRow) where !value.text.isEmpty || !cell.isEmpty {
                        try verifyText(MarkdownDisplay.parse(cell), expected: [DisplayText(value: value, heading: nil)], trimEdgeNewlines: false)
                    }
                }
            default: throw displayError()
            }
        }
    }

    private static func verifyText(_ attributed: AttributedString, expected: [DisplayText], trimEdgeNewlines: Bool) throws {
        struct Style: Equatable { let bold: Bool; let heading: Int? }
        var expectedText = "", expectedStyles: [Style?] = []
        for (index, item) in expected.enumerated() {
            if index > 0 { expectedText += "\n\n"; expectedStyles += [nil, nil] }
            guard item.value.text.first?.isNewline != true, item.value.text.last?.isNewline != true else { throw displayError() }
            let ranges = try item.value.ranges().map { range -> Range<String.Index> in
                let content = item.value.text[range]
                let leading = content.prefix(while: \.isWhitespace).count
                let trailing = content.reversed().prefix(while: \.isWhitespace).count
                return item.value.text.index(range.lowerBound, offsetBy: leading)..<item.value.text.index(range.upperBound, offsetBy: -trailing)
            }
            expectedText += item.value.text
            expectedStyles += item.value.text.indices.map { position in
                Style(bold: ranges.contains { $0.contains(position) }, heading: item.heading)
            }
        }
        var actualText = String(attributed.characters), actualStyles: [Style] = []
        for run in attributed.runs {
            let bold = run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
            var heading: Int?
            for component in run.presentationIntent?.components ?? [] {
                if case .header(let level) = component.kind { heading = level }
            }
            actualStyles += repeatElement(Style(bold: bold, heading: heading), count: attributed[run.range].characters.count)
        }
        if trimEdgeNewlines {
            while actualText.first == "\n" { actualText.removeFirst(); actualStyles.removeFirst() }
            while actualText.last == "\n" { actualText.removeLast(); actualStyles.removeLast() }
        }
        guard actualText == expectedText, actualStyles.count == expectedStyles.count else { throw displayError() }
        for (actual, expected) in zip(actualStyles, expectedStyles) {
            if let expected, actual != expected { throw displayError() }
        }
    }

    private static func displayError() -> TranslationError {
        .parse("截图文字或粗体无法在浮窗中可靠显示，请重新截图后重试。")
    }

    private static func flattenLines(_ value: ScreenshotStyledText) throws -> ScreenshotStyledText {
        _ = try value.ranges()
        var text = "", offsets = [0: 0], originalOffset = 0
        for character in value.text {
            originalOffset += String(character).utf8.count
            text += character.isNewline ? " " : String(character)
            offsets[originalOffset] = text.utf8.count
        }
        let ranges = try value.boldRanges.map { span -> ScreenshotTextSpan in
            guard let start = offsets[span.start], let end = offsets[span.end] else { throw displayError() }
            return .init(start: start, end: end)
        }
        return .init(text: text, boldRanges: ranges)
    }

    private static func markdown(for value: ScreenshotStyledText) throws -> String {
        var ranges: [Range<String.Index>] = []
        for range in try value.ranges() {
            if let previous = ranges.last, previous.upperBound == range.lowerBound {
                ranges[ranges.count - 1] = previous.lowerBound..<range.upperBound
            } else {
                ranges.append(range)
            }
        }
        var output = "", cursor = value.text.startIndex
        var expectedRanges: [Range<String.Index>] = []
        for range in ranges {
            output += escape(String(value.text[cursor..<range.lowerBound]))
            let content = String(value.text[range])
            let leading = String(content.prefix(while: \.isWhitespace))
            let trailing = String(content.reversed().prefix(while: \.isWhitespace).reversed())
            let inner = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !inner.isEmpty else { throw TranslationError.parse("粗体位置无法可靠对应，请重试。") }
            let start = value.text.index(range.lowerBound, offsetBy: leading.count)
            let end = value.text.index(range.upperBound, offsetBy: -trailing.count)
            expectedRanges.append(start..<end)
            output += escape(leading) + "**" + escape(inner) + "**" + escape(trailing)
            cursor = range.upperBound
        }
        output += escape(String(value.text[cursor...]))
        output = encodeEdgeSpaces(output)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let attributed = try AttributedString(markdown: output, options: options)
        guard String(attributed.characters) == value.text else {
            throw TranslationError.parse("粗体位置无法可靠对应，请重试。")
        }
        var actual: [Bool] = []
        for run in attributed.runs {
            let strong = run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
            actual.append(contentsOf: repeatElement(strong, count: attributed[run.range].characters.count))
        }
        let expected = value.text.indices.map { index in expectedRanges.contains { $0.contains(index) } }
        guard actual == expected else { throw TranslationError.parse("粗体位置无法可靠对应，请重试。") }
        return output
    }

    private static func encodeEdgeSpaces(_ markdown: String) -> String {
        var output = "", pending = "", atLineStart = true
        func flush(encoded: Bool) {
            for character in pending {
                output += encoded ? (character == " " ? "&#32;" : "&#9;") : String(character)
            }
            pending = ""
        }
        for character in markdown {
            if character == " " || character == "\t" { pending.append(character); continue }
            flush(encoded: atLineStart || character.isNewline)
            output.append(character)
            atLineStart = character.isNewline
        }
        flush(encoded: true)
        return output
    }

    static func plainClipboardText(_ markdown: String) -> String {
        guard markdown.range(of: #"(?i)https?&#58;//"#, options: .regularExpression) != nil else { return markdown }
        return MarkdownDisplay.plainText(from: markdown)
    }

    private static func escape(_ value: String) -> String {
        let escaped = value.reduce(into: "") { result, character in
            switch character {
            case "&": result += "&amp;"
            case "|": result += "&#124;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\\", "`", "*", "_", "{", "}", "[", "]", "(", ")", "#", "+", "-", ".", "!", "~":
                result += "\\" + String(character)
            default: result.append(character)
            }
        }
        // Bare URL parsing keeps Markdown escapes as visible backslashes.
        // Encoding the scheme's colon lets the text parser decode the escapes.
        return escaped.replacingOccurrences(of: #"(?i)(https?)://"#, with: "$1&#58;//", options: .regularExpression)
    }
}

struct ScreenshotPlanTranslator: BatchPreviewTranslator {
    let base: any Translator
    let plan: ScreenshotTranslationPlan

    var allowsAutomaticLineFallback: Bool { false }
    /// Paragraph alignment is handled by `renderStreamingResult`, including fallback display.
    var expectsLineAlignment: Bool { false }

    func translateStreaming(
        _ text: String,
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext?
    ) -> AsyncThrowingStream<TranslationStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let source = plan.streamingSource else {
                        throw TranslationError.parse("截图内容无法按纯文本流式翻译。")
                    }
                    let stream: AsyncThrowingStream<TranslationStreamEvent, Error>
                    if plan.isCodeListing {
                        stream = base.explainCodeStreaming(source, languageHint: nil, to: target, context: context)
                    } else {
                        stream = (base as? TrialProxyTranslator)?.translateScreenshotStreaming(source, to: target, context: context)
                            ?? base.translateStreaming(source, to: target, context: context)
                    }
                    var result = ""
                    do {
                        for try await event in stream {
                            try Task.checkCancellation()
                            switch event {
                            case .delta(let partial):
                                result = partial
                                continuation.yield(.delta(ScreenshotTranslationPlan.streamingMarkdown(partial)))
                            case .validated(let value):
                                result = value
                                if let rendered = try? plan.renderStreamingResult(value) {
                                    continuation.yield(.validated(rendered))
                                }
                            case .reset:
                                result = ""
                                continuation.yield(event)
                            }
                        }
                    } catch let warning as TranslationSoftWarning {
                        try Task.checkCancellation()
                        let lineBatchMatches = base is TrialProxyTranslator &&
                            warning.displaySources == [source] && TrialLineBatch(source)?.fields == warning.sourceItems
                        guard warning.hasOnlySoftFailures, warning.sourceItems == [source] || lineBatchMatches,
                              warning.target == target, warning.outputs.count == 1 else {
                            throw TranslationError.parse("流式截图候选不完整。")
                        }
                        let markdown = try plan.renderStreamingResult(warning.outputs[0])
                        throw warning.replacingOutputs([markdown], displaySources: [text])
                    }
                    try Task.checkCancellation()
                    let rendered = try plan.renderStreamingResult(result)
                    if rendered != ScreenshotTranslationPlan.streamingMarkdown(result) {
                        continuation.yield(.delta(rendered))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func translate(_ texts: [String], to target: TargetLanguage,
                   context: SelectionFetcher.TextContext?) async throws -> [String] {
        try await translatePlan(texts, to: target, context: context, preview: nil)
    }

    var supportsBatchPreview: Bool {
        guard (base as? OpenAICompatibleTranslator)?.supportsStructuredStream == true,
              !plan.supportsStreaming else { return false }
        let items = plan.sourceItems
        return items.count > 1 && items.allSatisfy { $0.boldRanges.isEmpty }
    }

    func translateWithPreview(
        _ texts: [String], to target: TargetLanguage, context: SelectionFetcher.TextContext?,
        onPreview: @escaping @Sendable (String) async -> Void
    ) async throws -> [String] {
        try await translatePlan(texts, to: target, context: context) { slots in
            guard !slots.isEmpty else { await onPreview(""); return }
            let draft = slots.map { ScreenshotStyledText(text: $0 ?? "…", boldRanges: []) }
            // Keep empty/covered cells out of the translated slots. The exact
            // same grid, escaping and display round-trip apply to every frame.
            if let markdown = try? plan.render(draft) { await onPreview(markdown) }
        }
    }

    private func translatePlan(_ texts: [String], to target: TargetLanguage,
                               context: SelectionFetcher.TextContext?, preview: BatchPreviewSink?) async throws -> [String] {
        guard texts.count == 1 else { throw TranslationError.parse("截图翻译输入不完整。") }
        guard plan.sourceIsRepresentable else { throw TranslationError.parse("粗体位置无法可靠对应，请重试。") }
        if base is TrialProxyTranslator && plan.sourceTexts.count > 600 {
            throw TranslationError.service("截图内容分段过多，请缩小截图范围后重试。")
        }
        let items = plan.sourceItems
        let translated: [ScreenshotStyledText]
        var didSettle = false
        do {
            if let trial = base as? any ScreenshotTrialBillingRoute {
                let result = try await trial.translateScreenshot(items, to: target, context: context)
                translated = result.items
                didSettle = result.didSettle
            } else if let client = base as? OpenAICompatibleTranslator, let preview, supportsBatchPreview {
                if items.contains(where: \.isTableCell) {
                    translated = try await client.translateStyled(items, to: target, context: context, preview: preview)
                } else {
                    translated = try await client.translateBatch(plan.sourceTexts, to: target, context: context, preview: preview)
                        .map { .init(text: $0, boldRanges: []) }
                }
            } else if let styled = base as? any ScreenshotStyledTranslator,
                      items.contains(where: { !$0.boldRanges.isEmpty }) || plan.blocks.contains(where: { block in
                          if case .table = block { return true }
                          return false
                      }) {
                translated = try await styled.translateStyled(items, to: target, context: context)
            } else if items.contains(where: { !$0.boldRanges.isEmpty }) {
                throw TranslationError.service("当前翻译服务暂不支持保留截图中的粗体。")
            } else {
                translated = try await base.translate(plan.sourceTexts, to: target, context: context)
                    .map { .init(text: $0, boldRanges: []) }
            }
        } catch let warning as TranslationSoftWarning {
            guard warning.hasOnlySoftFailures else {
                if warning.settled == true { throw screenshotSettledFailure(.quality) }
                throw TranslationError.qualityFailures(warning.itemFailures.flatMap { $0 } + warning.additionalFailures)
            }
            let sourcesMatch = warning.sourceItems.count == items.count && zip(warning.sourceItems, items).allSatisfy { pair in pair.0.utf8.elementsEqual(pair.1.text.utf8) }
            guard sourcesMatch, warning.target == target else {
                if warning.settled == true { throw screenshotSettledFailure(.itemMapping) }
                throw TranslationError.parse("截图候选原文无法逐项对应。")
            }
            let candidates: [ScreenshotStyledText]
            if let styled = warning.styledOutputs {
                candidates = styled
            } else {
                guard items.allSatisfy({ $0.boldRanges.isEmpty }), warning.outputs.count == items.count else {
                    if warning.settled == true { throw screenshotSettledFailure(.itemMapping) }
                    throw TranslationError.parse("截图候选无法逐项对应。")
                }
                candidates = warning.outputs.map { .init(text: $0, boldRanges: []) }
            }
            guard candidates.count == items.count else {
                if warning.settled == true { throw screenshotSettledFailure(.itemMapping) }
                throw TranslationError.parse("截图候选数量不完整。")
            }
            do {
                let markdown = try plan.render(candidates) // Same real render/structure guard before display.
                throw warning.replacingOutputs([markdown], displaySources: [plan.originalMarkdown])
            } catch let result as TranslationSoftWarning { throw result }
            catch {
                if warning.settled == true { throw screenshotSettledFailure(.rendering) }
                throw error
            }
        }
        do {
            return [try plan.render(translated)]
        } catch {
            if didSettle {
                throw screenshotSettledFailure(.rendering)
            }
            throw error
        }
    }
}
