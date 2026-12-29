import CoreGraphics
import Foundation

/// Groups the text-only OCR results without inferring document styles.
enum ScreenshotPlainText {
    // Per-call opt-in observation only; no persistence or global OCR sink.
    struct JoinDecision: Codable {
        let previousVisualOrdinal: Int
        let nextVisualOrdinal: Int
        let gap: CGFloat
        let xOffset: CGFloat
        let medianHeight: CGFloat
        let gapLimit: CGFloat
        let aligned: Bool
        let similarSize: Bool
        let nextStartsList: Bool? // nil when geometry short-circuited that predicate
        let previousEndsEarly: Bool
        let joined: Bool
    }
    struct Observation {
        let input: [OCRService.Line]
        let visual: [OCRService.Line]
        let decisions: [JoinDecision]
        let blocks: [ScreenshotTextBlock]
    }

    static func plan(from lines: [OCRService.Line], observe: ((Observation) throws -> Void)? = nil) -> ScreenshotTranslationPlan {
        let text = blocks(from: lines, document: true, observe: observe)
        return ScreenshotTranslationPlan(blocks: text.map { .text(runs: [.init(text: $0.text, isStrong: false)], heading: nil) })
    }

    static func paragraphs(from lines: [OCRService.Line], document: Bool = false) -> [String] {
        blocks(from: lines, document: document).map(\.text)
    }

    static func blocks(from lines: [OCRService.Line], document: Bool = false, observe: ((Observation) throws -> Void)? = nil) -> [ScreenshotTextBlock] {
        let ordered = visualLines(from: lines, document: document)
        var decisions: [JoinDecision] = []
        var result: [ScreenshotTextBlock] = []
        defer { try? observe?(Observation(input: lines, visual: ordered, decisions: decisions, blocks: result)) }
        guard let first = ordered.first else { return [] }
        let heights = ordered.map { $0.normalizedBox.height }.filter { $0 > 0 }.sorted()
        guard !heights.isEmpty else { result = ordered.map { ScreenshotTextBlock(text: $0.text, box: $0.normalizedBox) }; return result }
        let median = heights[heights.count / 2]
        // Keep table-adjacent text on the existing assembly path. A paragraph
        // model needs at least three lines for a local pitch and width baseline.
        let rhythm = document && ordered.count >= 3 ? Rhythm(ordered, height: median) : nil
        var current = first.text
        var currentBox = first.normalizedBox
        var previous = first

        for (offset, line) in ordered.dropFirst().enumerated() {
            let a = previous.normalizedBox.standardized
            let b = line.normalizedBox.standardized
            let gap = a.minY - b.maxY
            let xOffset = abs(a.minX - b.minX)
            let wraps = rhythm?.wraps(previous, line) ?? false
            let titleTail = rhythm?.titleTail(previous, line) ?? false
            let aligned = wraps || titleTail || xOffset <= max(0.015, min(a.width, b.width) * 0.2)
            let similarSize = abs(a.height - b.height) <= median * 0.6
            let continues = isContinuation(previous.text, line.text)
            let limit = continues ? median * 1.5 : median * 0.8
            let geometryAllowsJoin = gap >= -median * (wraps ? 0.45 : 0.15) && gap <= limit && aligned && similarSize
            let listStart: Bool? = geometryAllowsJoin ? startsListItem(line.text, document: document) : nil
            let previousEndsEarly = geometryAllowsJoin && !continues && !wraps && !titleTail && endsEarly(at: offset, in: ordered)
            let boundary = rhythm?.separates(previous, line, current: current) ?? false
            let joined = geometryAllowsJoin && listStart == false && !previousEndsEarly && !boundary
            if observe != nil {
                decisions.append(.init(previousVisualOrdinal: offset, nextVisualOrdinal: offset + 1,
                    gap: gap, xOffset: xOffset, medianHeight: median, gapLimit: limit,
                    aligned: aligned, similarSize: similarSize, nextStartsList: listStart,
                    previousEndsEarly: previousEndsEarly, joined: joined))
            }
            if joined {
                current = wraps ? joinWrapped(current, line.text) : join(current, line.text)
                currentBox = currentBox.union(line.normalizedBox)
            } else {
                result.append(ScreenshotTextBlock(text: current, box: currentBox))
                current = line.text
                currentBox = line.normalizedBox
            }
            previous = line
        }
        result.append(ScreenshotTextBlock(text: current, box: currentBox))
        return result
    }

    private static func visualLines(from lines: [OCRService.Line], document: Bool) -> [OCRService.Line] {
        let sorted = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.normalizedBox.midY > $1.normalizedBox.midY }
        var rows: [[OCRService.Line]] = []
        for line in sorted {
            let start = max(0, rows.count - 8)
            let row = (start..<rows.count).reversed().first { index in
                guard let first = rows[index].first else { return false }
                return sharesRow(first.normalizedBox, line.normalizedBox)
            }
            if let row { rows[row].append(line) }
            else { rows.append([line]) }
        }

        var result: [OCRService.Line] = []
        for row in rows {
            let ordered = row.sorted { $0.normalizedBox.minX < $1.normalizedBox.minX }
            guard var current = ordered.first else { continue }
            for line in ordered.dropFirst() {
                let separatedList = document && current.text.last == "," &&
                    line.normalizedBox.minX - current.normalizedBox.maxX < 0.1
                if areNeighbors(current, line) || separatedList {
                    current = OCRService.Line(text: join(current.text, line.text),
                                              normalizedBox: current.normalizedBox.union(line.normalizedBox),
                                              confidence: min(current.confidence, line.confidence))
                } else {
                    result.append(current)
                    current = line
                }
            }
            result.append(current)
        }
        return result
    }

    private static func sharesRow(_ first: CGRect, _ second: CGRect) -> Bool {
        let a = first.standardized, b = second.standardized
        guard a.height > 0, b.height > 0 else { return false }
        let overlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        return overlap >= min(a.height, b.height) * 0.6 &&
            max(a.height, b.height) <= min(a.height, b.height) * 1.8 &&
            abs(a.midY - b.midY) <= max(a.height, b.height) * 0.4
    }

    private static func areNeighbors(_ left: OCRService.Line, _ right: OCRService.Line) -> Bool {
        let a = left.normalizedBox.standardized, b = right.normalizedBox.standardized
        guard a.width > 0, b.width > 0 else { return false }
        let leftWidth = a.width / CGFloat(max(left.text.count, 1))
        let rightWidth = b.width / CGFloat(max(right.text.count, 1))
        let glyph = min(leftWidth, rightWidth)
        let gap = b.minX - a.maxX
        return gap >= -glyph * 0.3 && gap <= min(0.06, max(0.003, glyph * 2.5))
    }

    private static func isContinuation(_ previous: String, _ next: String) -> Bool {
        guard let last = previous.trimmingCharacters(in: .whitespacesAndNewlines).last,
              let first = next.trimmingCharacters(in: .whitespacesAndNewlines).first else { return false }
        if ",;:，；：、".contains(last) { return true }
        guard !".!?。！？".contains(last) else { return false }
        return first.isLowercase
    }

    private static func endsEarly(at index: Int, in lines: [OCRService.Line]) -> Bool {
        let line = lines[index].normalizedBox.standardized
        let nearby = lines[max(0, index - 3)..<min(lines.count, index + 4)]
        // A much wider nearby row with the same left edge shows that this row had room to continue.
        return nearby.contains { row in
            let box = row.normalizedBox.standardized
            return abs(box.minX - line.minX) <= max(0.015, line.width * 0.1)
                && line.width < (box.maxX - line.minX) * 0.6
        }
    }

    private struct Rhythm {
        let height: CGFloat
        let pitch: CGFloat
        let width: CGFloat
        let margin: CGFloat

        init(_ rows: [OCRService.Line], height: CGFloat) {
            self.height = height
            let boxes = rows.map(\.normalizedBox)
            let deltas = zip(boxes, boxes.dropFirst()).map { $0.midY - $1.midY }
                .filter { $0 > height * 0.7 && $0 < height * 2.5 }.sorted()
            pitch = deltas.isEmpty ? 1.25 * height : deltas[(deltas.count - 1) / 3]
            margin = boxes.map(\.minX).sorted()[boxes.count / 5]
            width = boxes.map(\.maxX).sorted()[boxes.count * 4 / 5] - margin
        }

        func wraps(_ previous: OCRService.Line, _ next: OCRService.Line) -> Bool {
            let a = previous.normalizedBox, b = next.normalizedBox
            let hyphenated = previous.text.last == "-" || previous.text.last == "\u{00ad}"
            guard width > 0, a.maxX >= margin + width * (hyphenated ? 0.72 : 0.86),
                  abs(a.minX - b.minX) <= width * 0.16,
                  a.midY - b.midY < pitch * 1.38,
                  !Self.terminated(previous.text) else { return false }
            return next.text.first?.isLowercase == true || hyphenated ||
                next.text.first.map(ScreenshotPlainText.isCJK) == true
        }

        func titleTail(_ previous: OCRService.Line, _ next: OCRService.Line) -> Bool {
            let a = previous.normalizedBox, b = next.normalizedBox
            return a.width > width * 0.85 && b.width < width * 0.65 &&
                b.minX > a.minX && b.minX - a.minX < width * 0.18 && a.midY - b.midY < 1.15 * pitch &&
                previous.text.range(of: #"^\d+(?:\.\d+)+\.?\s+"#, options: .regularExpression) != nil
        }

        private static func terminated(_ text: String) -> Bool {
            text.last.map { ".!?。！？；;".contains($0) } ?? false
        }

        func separates(_ previous: OCRService.Line, _ next: OCRService.Line, current: String) -> Bool {
            guard width > 0 else { return false }
            let a = previous.normalizedBox, b = next.normalizedBox
            let distance = a.midY - b.midY
            let newSentence = next.text.first.map { $0.isUppercase || ScreenshotPlainText.isCJK($0) } == true
            let indented = b.minX > a.minX + width * 0.027 && b.minX > margin + width * 0.027
            let afterStop = Self.terminated(previous.text)
            // Tightly stacked lines of a quotation often use a hanging indent.
            if afterStop && distance <= max(a.height, b.height) * 1.1 && next.text.last.map({ "\"”」』".contains($0) }) == true {
                return false
            }
            if previous.text.count <= 48 && previous.text.hasPrefix("**") &&
                (previous.text.hasSuffix("**：") || previous.text.hasSuffix("**:")) { return true }
            if afterStop && newSentence && (indented && distance > pitch * 1.08 || distance > pitch * 1.26 ||
                    a.maxX < margin + width * 0.75) { return true }
            if distance > pitch * 1.45 && (afterStop || newSentence) { return true }
            // A heading can itself wrap. Use the pitch change or reset from a
            // hanging indent to distinguish a new paragraph from the title's tail.
            if newSentence && current.count < 110 && !afterStop {
                let numbered = current.range(of: #"^\d+(?:\.\d+)+\.?\s+"#, options: .regularExpression) != nil
                if numbered && (distance > pitch * 1.15 || b.minX + width * 0.05 < a.minX) { return true }
                if a.height > height * 1.16 && a.height > b.height * 1.15 && distance > pitch * 1.1 { return true }
                if a.maxX < margin + width * 0.72 && b.width > width * 0.75 && distance > pitch * 1.12 { return true }
            }
            return false
        }
    }

    private static func startsListItem(_ text: String, document: Bool) -> Bool {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = value.first, "•▪‣◦".contains(first) { return true }
        if document && value.range(of: #"^(?:\d{1,3}、|\d{1,3}[.)](?=[\p{Han}])|\d+(?:\.\d+)+\.?\s+\p{Lu})"#, options: .regularExpression) != nil { return true }
        return value.range(of: #"^(?:[-*]|\d{1,3}[.)、])\s+"#, options: .regularExpression) != nil
    }

    // Only process a visual wrap, never two cells or two fragments on one row.
    static func joinWrapped(_ left: String, _ right: String) -> String {
        guard let start = right.first, start.isASCII && start.isLowercase else { return join(left, right) }
        if left.last == "\u{00ad}" { return String(left.dropLast()) + right }
        guard left.last == "-" else { return join(left, right) }
        let head = String(left.dropLast().reversed().prefix { $0.isASCII && $0.isLetter }.reversed())
        let tail = String(right.prefix { $0.isASCII && $0.isLetter })
        guard head.count >= 2, tail.count >= 2, head.last?.isLowercase == true else { return join(left, right) }
        // Leave compounds intact when uncertain, but never add a space after the hyphen.
        let headToken = left.reversed().prefix { !$0.isWhitespace }
        let tailToken = right.prefix { !$0.isWhitespace }
        guard headToken.count == head.count + 1,
              tailToken.dropFirst(tail.count).allSatisfy({ ".,;:!?)".contains($0) }) else { return left + right }
        let word = (head + tail).lowercased()
        if word.count <= 40, head.count >= 3, SystemWords.recognizes(word),
           CFStringGetHyphenationLocationBeforeIndex(word as CFString, head.count + 1,
               CFRange(location: 0, length: word.utf16.count), 0, SystemWords.english, nil) == head.count {
            return String(left.dropLast()) + right
        }
        return left + right
    }

    /// Optional macOS word list. Lazy, read-only, binary search without loading a
    /// vocabulary into RAM. No suggestions, replacements or network requests.
    private enum SystemWords {
        static let bytes = try? Data(contentsOf: URL(fileURLWithPath: "/usr/share/dict/words"), options: .mappedIfSafe)
        static let english = NSLocale(localeIdentifier: "en_US") as CFLocale
        static func recognizes(_ word: String) -> Bool {
            if contains(word) { return true }
            if word.hasSuffix("ies") { return contains(String(word.dropLast(3)) + "y") }
            return word.hasSuffix("s") && contains(String(word.dropLast()))
        }

        private static func contains(_ word: String) -> Bool {
            guard let bytes else { return false }
            var low = 0, high = bytes.count
            while low < high {
                var start = low + (high - low) / 2
                while start > low && bytes[start - 1] != 10 { start -= 1 }
                var end = start
                while end < high && bytes[end] != 10 { end += 1 }
                let entry = String(decoding: bytes[start..<end], as: UTF8.self).lowercased()
                if entry == word { return true }
                if entry < word { low = end + 1 } else { high = start }
            }
            return false
        }
    }

    static func join(_ left: String, _ right: String) -> String {
        guard let last = left.last, let first = right.first else { return left + right }
        if last.isWhitespace || first.isWhitespace || "([{（【「『".contains(last) ||
            ",.;:!?)]}，。！？；：、）】」』".contains(first) || (isCJK(last) && isCJK(first)) {
            return left + right
        }
        return left + " " + right
    }

    private static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            (0x3400...0x9FFF).contains(scalar.value) || (0x3040...0x30FF).contains(scalar.value) ||
                (0xAC00...0xD7AF).contains(scalar.value)
        }
    }
}
