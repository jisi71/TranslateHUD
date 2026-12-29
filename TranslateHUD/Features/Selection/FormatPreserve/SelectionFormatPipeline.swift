import Foundation

struct SelectionFormatOptions: Equatable, Sendable {
    var smartPurify: Bool = true
    var preserveMarkdown: Bool = true

    static let `default` = SelectionFormatOptions()
}

/// 划词保格式管线：MD 占位 → 假换行净化 → 按真分段切开 → 译后拼回 → 还原占位。
/// 独立实现，未使用 CopyTranslator 或其他 GPL 源码。
struct SelectionFormatPrepared: Sendable {
    struct CodeBlockItem: Equatable, Sendable {
        /// Index into `placeholderStore` for fenced blocks; `nil` when the entire selection is unfenced code.
        let storeIndex: Int?
        let language: String
        let code: String
        let rawSource: String
    }

    /// 浮窗展示用的原始选区。
    let displayOriginal: String
    /// 送进翻译 API 的真分段（已去掉不可译占位段）。
    let segmentsToTranslate: [String]
    /// 需要走「代码作用说明」通道的代码块（纯代码或混排中的围栏代码块）。
    let codeBlocksToExplain: [CodeBlockItem]
    /// 整段选区均为单个待说明代码块（可走流式说明）。
    let isStandaloneCodeExplanation: Bool
    /// 净化+占位后的工作文本（调试/对账用）。
    let workingText: String

    fileprivate let parts: [String]
    fileprivate let partMaps: [PartMap]
    fileprivate let placeholderStore: [String]
    fileprivate let fragmentMaps: [Int: [Fragment]]

    fileprivate enum Fragment: Sendable {
        case literal(String)
        case translated(index: Int, original: String, leading: String, trailing: String)

        func render(_ translations: [String]) -> String {
            switch self {
            case .literal(let text):
                return text
            case .translated(let index, let original, let leading, let trailing):
                let text = translations.indices.contains(index) ? translations[index] : original
                return leading + text.trimmingCharacters(in: .whitespaces) + trailing
            }
        }
    }

    fileprivate enum PartMap: Sendable {
        /// 整段不可译（空行、纯占位等），原样保留。
        case keep
        /// 普通行：一个译段下标。
        case single(Int)
        /// GFM 表头/数据行：每格保留各自的文本片段。
        case tableCells([[Fragment]])
    }

    /// 流式路径用来估换行兜底的源文本（已净化，避免假换行触发误 fallback）。
    var streamingSourceText: String {
        if isStandaloneCodeExplanation, let block = codeBlocksToExplain.first {
            return block.code
        }
        if segmentsToTranslate.count == 1 {
            return segmentsToTranslate[0]
        }
        return workingText
    }

    func restore(translatedSegments: [String], codeExplanations: [String] = []) -> String {
        if isStandaloneCodeExplanation, let explanation = codeExplanations.first {
            return explanation
        }
        var outParts: [String] = []
        outParts.reserveCapacity(parts.count)
        for (i, part) in parts.enumerated() {
            switch partMaps[i] {
            case .keep:
                outParts.append(part)
            case .single(let idx):
                if translatedSegments.indices.contains(idx) {
                    // 送译前会剥掉 bound；这里把行首 #/-/> 占位拼回译文，避免模型剥标记后骨架丢失。
                    let bounds = MarkdownStructureGuard.leadingBoundPlaceholders(in: part)
                    outParts.append(bounds + translatedSegments[idx])
                } else {
                    outParts.append(part)
                }
            case .tableCells(let cellMaps):
                let cells = cellMaps.map { fragments in
                    MarkdownTableCells.escapingCellPipes(fragments.map { $0.render(translatedSegments) }.joined())
                }
                outParts.append(MarkdownStructureGuard.rebuildPipeProtectedRow(part, cells: cells))
            }
        }
        var translatedStore = placeholderStore
        for (index, fragments) in fragmentMaps {
            translatedStore[index] = fragments.map { $0.render(translatedSegments) }.joined()
        }
        for (offset, block) in codeBlocksToExplain.enumerated() {
            if let storeIndex = block.storeIndex, codeExplanations.indices.contains(offset) {
                // 混排要留下原代码块和围栏，作用说明写在代码块下面，不能用说明替换原代码。
                let original = block.rawSource.trimmingCharacters(in: .newlines)
                let explanation = codeExplanations[offset].trimmingCharacters(in: .whitespacesAndNewlines)
                translatedStore[storeIndex] = original + "\n\n" + explanation
            }
        }
        let body = outParts.joined(separator: "\n")
        return MarkdownStructureGuard.restore(body, store: translatedStore, delimitURLs: translatedSegments != segmentsToTranslate)
    }

    /// Reconstructs only the prose portions (omitting explained code blocks) so mixed-content
    /// quality checks still validate ordinary prose strictly without being weakened by code blocks.
    func proseOnlyPair(translatedSegments: [String]) -> (original: String, restored: String)? {
        guard !segmentsToTranslate.isEmpty else { return nil }
        let explainedIndices = Set(codeBlocksToExplain.compactMap(\.storeIndex))
        guard !explainedIndices.isEmpty else {
            return (displayOriginal, restore(translatedSegments: translatedSegments))
        }
        var origStore = placeholderStore
        var transStore = placeholderStore
        for (index, fragments) in fragmentMaps {
            transStore[index] = fragments.map { $0.render(translatedSegments) }.joined()
        }
        for index in explainedIndices {
            origStore[index] = ""
            transStore[index] = ""
        }
        var outParts: [String] = []
        outParts.reserveCapacity(parts.count)
        for (i, part) in parts.enumerated() {
            switch partMaps[i] {
            case .keep:
                outParts.append(part)
            case .single(let idx):
                if translatedSegments.indices.contains(idx) {
                    let bounds = MarkdownStructureGuard.leadingBoundPlaceholders(in: part)
                    outParts.append(bounds + translatedSegments[idx])
                } else {
                    outParts.append(part)
                }
            case .tableCells(let cellMaps):
                let cells = cellMaps.map { fragments in
                    MarkdownTableCells.escapingCellPipes(fragments.map { $0.render(translatedSegments) }.joined())
                }
                outParts.append(MarkdownStructureGuard.rebuildPipeProtectedRow(part, cells: cells))
            }
        }
        let origProse = MarkdownStructureGuard.restore(parts.joined(separator: "\n"), store: origStore)
        let transProse = MarkdownStructureGuard.restore(outParts.joined(separator: "\n"), store: transStore)
        return (origProse, transProse)
    }
}

enum SelectionFormatPipeline {
    static func prepare(
        _ text: String,
        options: SelectionFormatOptions = .default
    ) -> SelectionFormatPrepared {
        var working = SmartPurify.normalizeNewlines(text)
        let trimmedWorking = working.trimmingCharacters(in: .whitespacesAndNewlines)

        // Check unfenced standalone multi-line code BEFORE SmartPurify collapses newlines/indentation.
        if CodeSnippetDetector.isStandaloneCode(trimmedWorking) {
            let block = SelectionFormatPrepared.CodeBlockItem(
                storeIndex: nil,
                language: CodeSnippetDetector.syntaxHint(trimmedWorking) ?? "",
                code: trimmedWorking,
                rawSource: text
            )
            return SelectionFormatPrepared(
                displayOriginal: text,
                segmentsToTranslate: [],
                codeBlocksToExplain: [block],
                isStandaloneCodeExplanation: true,
                workingText: trimmedWorking,
                parts: [trimmedWorking],
                partMaps: [.keep],
                placeholderStore: [],
                fragmentMaps: [:]
            )
        }

        var store: [String] = []
        var kinds: [String] = []

        if options.preserveMarkdown {
            let protected = MarkdownStructureGuard.protect(working)
            working = protected.text
            store = protected.store
            kinds = protected.kinds
        }

        if options.smartPurify {
            working = SmartPurify.purify(
                working,
                protectMarkdownBoundaries: options.preserveMarkdown
            )
        } else {
            working = SmartPurify.lightClean(working)
        }

        let parts = working.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var segments: [String] = []
        var partMaps: [SelectionFormatPrepared.PartMap] = []
        partMaps.reserveCapacity(parts.count)

        for part in parts {
            if MarkdownStructureGuard.isPipeProtectedRow(part) {
                let cells = MarkdownStructureGuard.cellsFromPipeProtectedRow(part)
                let cellMaps = cells.map { fragments(for: $0, segments: &segments) }
                partMaps.append(.tableCells(cellMaps))
            } else if MarkdownStructureGuard.isNonTranslatableSegment(part) {
                partMaps.append(.keep)
            } else {
                partMaps.append(.single(segments.count))
                let send = part.replacingOccurrences(
                    of: #"⟦MD:bound:\d+⟧"#,
                    with: "",
                    options: .regularExpression
                )
                segments.append(send)
            }
        }

        var fragmentMaps: [Int: [SelectionFormatPrepared.Fragment]] = [:]
        var codeBlocks: [SelectionFormatPrepared.CodeBlockItem] = []
        // Preserve code as data in prose and table cells. A selection containing
        // only one quoted phrase may still be translated on its own.
        for (index, kind) in kinds.enumerated() {
            if kind == "link", let pair = MarkdownStructureGuard.linkRanges(in: store[index]).first {
                let raw = store[index]
                let label = String(raw[pair.label])
                guard !label.isEmpty, !TranslationValidator.isProtectedLiteral(label) else { continue }
                var pieces: [SelectionFormatPrepared.Fragment] = [.literal(String(raw[..<pair.label.lowerBound]))]
                appendText(label, to: &pieces, segments: &segments)
                pieces.append(.literal(String(raw[pair.label.upperBound...])))
                fragmentMaps[index] = pieces
                continue
            }
            let solo = working.trimmingCharacters(in: .whitespacesAndNewlines) == "⟦MD:icode:\(index)⟧"
            guard kind == "fence" || (kind == "icode" && solo && store[index].hasPrefix("`")) else { continue }
            if kind == "fence",
               let parsed = CodeSnippetDetector.parseFence(store[index]),
               CodeSnippetDetector.shouldExplainFence(language: parsed.language, body: parsed.body) {
                codeBlocks.append(SelectionFormatPrepared.CodeBlockItem(
                    storeIndex: index,
                    language: parsed.language,
                    code: parsed.body.trimmingCharacters(in: .whitespacesAndNewlines),
                    rawSource: store[index]
                ))
            } else {
                fragmentMaps[index] = codeFragments(store[index], kind: kind, segments: &segments)
            }
        }

        let isStandaloneFenceCode: Bool = {
            guard segments.isEmpty, codeBlocks.count == 1, let storeIndex = codeBlocks[0].storeIndex else {
                return false
            }
            let token = "⟦MD:fence:\(storeIndex)⟧"
            let nonEmptyParts = parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return nonEmptyParts == [token]
        }()

        // workingText 给调试/对账看还原后的可读形态；parts 仍保留占位供译后拼回。
        let readableWorking = MarkdownStructureGuard.restore(working, store: store)
        return SelectionFormatPrepared(
            displayOriginal: text,
            segmentsToTranslate: segments,
            codeBlocksToExplain: codeBlocks,
            isStandaloneCodeExplanation: isStandaloneFenceCode,
            workingText: readableWorking,
            parts: parts,
            partMaps: partMaps,
            placeholderStore: store,
            fragmentMaps: fragmentMaps
        )
    }

    /// Keep each cell together so surrounding prose retains context.
    private static func fragments(
        for text: String,
        segments: inout [String]
    ) -> [SelectionFormatPrepared.Fragment] {
        var result: [SelectionFormatPrepared.Fragment] = []
        // Shortcut chords are labels, not phrases to translate.
        if text.range(of: #"(?i)^\s*(?:(?:cmd|command|ctrl|control|shift|option|alt|meta|win)\s*\+\s*)+\S+\s*$"#, options: .regularExpression) != nil {
            return [.literal(text)]
        }
        appendText(text, to: &result, segments: &segments)
        return result
    }

    private static func appendText(
        _ text: String,
        to fragments: inout [SelectionFormatPrepared.Fragment],
        segments: inout [String]
    ) {
        let bounds = MarkdownStructureGuard.leadingBoundPlaceholders(in: text)
        if !bounds.isEmpty { fragments.append(.literal(bounds)) }
        let unbound = String(text.dropFirst(bounds.count))
        let leading = String(unbound.prefix(while: { $0 == " " || $0 == "\t" }))
        let trailing = String(unbound.dropFirst(leading.count).reversed().prefix(while: { $0 == " " || $0 == "\t" }).reversed())
        let body = String(unbound.dropFirst(leading.count).dropLast(trailing.count))
        guard !MarkdownStructureGuard.isNonTranslatableSegment(body) else {
            fragments.append(.literal(unbound))
            return
        }
        let index = segments.count
        segments.append(body)
        fragments.append(.translated(index: index, original: body, leading: leading, trailing: trailing))
    }

    private static func codeFragments(
        _ code: String,
        kind: String,
        segments: inout [String]
    ) -> [SelectionFormatPrepared.Fragment] {
        var result: [SelectionFormatPrepared.Fragment] = []
        if kind == "icode" {
            let delimiter = String(code.prefix(while: { $0 == "`" }))
            let content = String(code.dropFirst(delimiter.count).dropLast(delimiter.count))
            result.append(.literal(delimiter))
            appendCodeText(content, to: &result, segments: &segments)
            result.append(.literal(delimiter))
        } else {
            let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            let opening = lines.first ?? ""
            let marker = String(opening.drop(while: { $0 == " " || $0 == "\t" }).prefix(while: { $0 == "`" || $0 == "~" }))
            for (index, line) in lines.enumerated() {
                if index > 0 { result.append(.literal("\n")) }
                let lastIsClosing = index == lines.count - 1
                    && line.trimmingCharacters(in: .whitespaces) == marker
                if index == 0 || lastIsClosing {
                    result.append(.literal(line))
                } else {
                    appendCodeText(line, to: &result, segments: &segments)
                }
            }
        }
        return result
    }

    private static func appendCodeText(
        _ text: String,
        to fragments: inout [SelectionFormatPrepared.Fragment],
        segments: inout [String]
    ) {
        // 纯符号和空白原样保留，避免将结构标记当成待译内容。
        guard text.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else {
            fragments.append(.literal(text))
            return
        }
        appendText(text, to: &fragments, segments: &segments)
    }
}
