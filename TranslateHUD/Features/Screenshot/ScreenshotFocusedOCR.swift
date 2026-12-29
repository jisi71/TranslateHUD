import Foundation
import Vision

/// A spelling match can request a second look. It cannot change the text by itself.
enum ScreenshotFocusedOCR {
    typealias Line = OCRService.Line

    struct Candidate: Sendable {
        let line: Line
        let replacement: String
        let brand: Bool
        let weak: Bool
        let edge: Bool
        var priority: Int { (brand ? 4 : 0) + (weak ? 2 : 0) + (edge ? 1 : 0) }
    }

    private static let alternatives: [Character: [Character]] = [
        "I": ["l"], "l": ["I"], "1": ["I", "l"], "0": ["O"]
    ]
    private static let word = try! NSRegularExpression(pattern: #"[A-Za-z0-9_]+"#)
    private static let protected = CharacterSet(charactersIn: "\\/@_=<>[]{}$#:+-.")

    private static func tokens(in line: Line) -> [Range<String.Index>] {
        let text = line.text
        guard text.utf8.count <= 384, !text.contains("://"), !text.contains("@"),
              !text.contains("\u{60}"), !text.contains("\\"), !text.contains("⟦") else { return [] }
        return word.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard (5...32).contains(match.range.length), let r = Range(match.range, in: text) else { return nil }
            let a = text[..<r.lowerBound], b = text[r.upperBound...]
            if let ch = a.unicodeScalars.last, protected.contains(ch) { return nil }
            if a.last?.isLetter == true || b.first?.isLetter == true { return nil }
            if let ch = b.unicodeScalars.first, protected.contains(ch) {
                guard (ch == "." || ch == ":") && (b.count == 1 || b.dropFirst().first?.isWhitespace == true)
                else { return nil }
            }
            guard !text[r].contains("_"), !b.hasPrefix("(") else { return nil }
            return r
        }
    }

    // Keep case. Folding a whole token would conflate real acronyms. Never
    // introduce a digit, normalize a serial number or expand an abbreviation.
    private static func suggestion(_ raw: String, witnesses: Set<String>) -> (word: String, brand: Bool)? {
        guard raw.contains(where: \.isLowercase), raw.contains(where: { alternatives[$0] != nil }),
              TranslationLexicon.shared.exact(raw) == nil else { return nil }
        var unique: (String, Bool)?
        for i in raw.indices {
            for glyph in alternatives[raw[i]] ?? [] {
                var candidate = raw
                candidate.replaceSubrange(i...i, with: String(glyph))
                let entry = TranslationLexicon.shared.exact(candidate)
                let brand = entry?.role == .brand && entry?.name == candidate
                let repeated = entry == nil && candidate.allSatisfy(\.isLowercase) &&
                    raw.first?.isLowercase == true && raw.last?.isLowercase == true && witnesses.contains(candidate)
                guard brand || repeated else { continue }
                guard unique == nil else { return nil }
                unique = (candidate, brand)
            }
        }
        return unique
    }

    static func candidates(_ lines: [Line], width: Int, height: Int, cells: [CGRect] = []) -> [Candidate] {
        guard width > 0, height > 0, lines.count <= 600 else { return [] }
        let words = lines.map(tokens)
        var witnesses = Set<String>()
        for i in lines.indices where lines[i].confidence >= 0.95 {
            for r in words[i] where lines[i].text[r].allSatisfy(\.isLowercase) {
                witnesses.insert(String(lines[i].text[r]))
            }
        }
        var picks = [Candidate]()
        for i in lines.indices where !words[i].isEmpty {
            let line = lines[i], box = line.normalizedBox
            let w = CGFloat(width), h = CGFloat(height), pixels = box.height * h
            guard pixels >= 9, box.width * w >= 22, box.minX >= 0, box.maxX <= 1,
                  box.minY >= 0, box.maxY <= 1 else { continue }
            let weak = line.confidence < 0.8
            let center = CGPoint(x: box.midX, y: box.midY)
            let bounds = cells.first { $0.contains(center) } ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            let gapX = min(box.minX - bounds.minX, bounds.maxX - box.maxX) * w
            let gapY = min(box.minY - bounds.minY, bounds.maxY - box.maxY) * h
            let edge = min(gapX, gapY) < pixels * 0.4
            var best: Candidate?
            for range in words[i] {
                let raw = String(line.text[range])
                guard weak || edge || raw.contains(where: \.isUppercase) || raw.contains(where: \.isNumber),
                      let choice = suggestion(raw, witnesses: witnesses),
                      choice.brand || weak || edge else { continue }
                var replacement = line.text
                replacement.replaceSubrange(range, with: choice.word)
                let item = Candidate(line: line, replacement: replacement, brand: choice.brand, weak: weak, edge: edge)
                if item.priority > (best?.priority ?? -1) { best = item }
            }
            if let best { picks.append(best) }
        }
        return picks.sorted { $0.priority > $1.priority }
    }

    static func agrees(_ item: Candidate, reading: String, confidence: Float) -> Bool {
        confidence >= 0.5 && reading == item.replacement
    }

    private static func uniqueRange(_ text: String, in source: String) -> Range<String.Index>? {
        guard let r = source.range(of: text, options: .literal),
              source[r.upperBound...].range(of: text, options: .literal) == nil,
              r.lowerBound == source.startIndex || source[source.index(before: r.lowerBound)].isWhitespace,
              r.upperBound == source.endIndex || source[r.upperBound].isWhitespace else { return nil }
        return r
    }

    /// Work after assembly. Skip anything already corrected by table OCR and
    /// never let a new reading influence layout, code or merged-cell ownership.
    static func verify(_ result: ScreenshotAutoPlan.Outcome, lines: [Line],
                       image: CGImage, cells: [CGRect]) async -> ScreenshotAutoPlan.Outcome {
        guard case .ready(let ready) = result, !ready.plan.isCodeListing, !Task.isCancelled else { return result }
        let proposals = candidates(lines, width: image.width, height: image.height, cells: cells)
        guard !proposals.isEmpty else { return result }
        let items = ready.plan.sourceTexts
        let chosen = Array(proposals.lazy.filter { candidate in
            let source = candidate.line.text
            return lines.lazy.filter({ $0.text == source }).prefix(2).count == 1 &&
                items.lazy.filter({ uniqueRange(source, in: $0) != nil }).prefix(2).count == 1
        }.prefix(2))
        guard !chosen.isEmpty else { return result }
        let metrics = ScreenshotOCRMetrics.current
        let confirmed = await Task.detached(priority: .userInitiated) { () -> [Candidate] in
            let start = ProcessInfo.processInfo.systemUptime
            var verified = [Candidate]()
            for item in chosen {
                guard ProcessInfo.processInfo.systemUptime - start < 0.035 else { break }
                let box = item.line.normalizedBox, w = CGFloat(image.width), h = CGFloat(image.height)
                let rect = CGRect(x: box.minX * w, y: (1 - box.maxY) * h, width: box.width * w, height: box.height * h)
                let padded = rect.insetBy(dx: -rect.height * 0.30, dy: -rect.height * 0.22).integral
                    .intersection(CGRect(x: 0, y: 0, width: w, height: h))
                guard let crop = image.cropping(to: padded) else { continue }
                let check = VNRecognizeTextRequest()
                check.recognitionLevel = .fast
                check.usesLanguageCorrection = false
                check.recognitionLanguages = ["en-US"]
                metrics?.count(item.brand ? "brand" : "risk")
                if item.weak { metrics?.count("lowConfidence") }
                if item.edge { metrics?.count("nearEdge") }
                do { try VNImageRequestHandler(cgImage: crop).perform([check]) }
                catch { continue }
                guard let rows = check.results, rows.count == 1,
                      let reading = rows.first?.topCandidates(1).first,
                      agrees(item, reading: reading.string, confidence: reading.confidence) else { continue }
                verified.append(item)
            }
            return verified
        }.value
        var plan = ready.plan
        for item in confirmed where !Task.isCancelled {
            if let adjusted = apply(item, to: plan) {
                metrics?.count("corrected")
                plan = adjusted
            }
        }
        return .ready(.init(plan: plan, notice: ready.notice))
    }

    static func apply(_ item: Candidate, to plan: ScreenshotTranslationPlan) -> ScreenshotTranslationPlan? {
        guard !plan.isCodeListing, item.line.text.utf8.count == item.replacement.utf8.count,
              plan.sourceIsRepresentable else { return nil }
        var changes = 0
        func replace(_ text: String) -> String {
            guard let range = uniqueRange(item.line.text, in: text) else { return text }
            changes += 1
            var updated = text
            updated.replaceSubrange(range, with: item.replacement)
            return updated
        }
        func changedRuns(_ runs: [ScreenshotTextRun]) -> [ScreenshotTextRun] {
            let original = runs.map(\.text).joined()
            let updated = replace(original)
            guard updated != original else { return runs }
            // Every permitted substitution is one ASCII byte for one byte.
            // Reuse the original byte boundaries, including changes inside bold terms.
            var start = updated.utf8.startIndex
            return runs.map { run in
                let end = updated.utf8.index(start, offsetBy: run.text.utf8.count)
                defer { start = end }
                return ScreenshotTextRun(text: String(decoding: updated.utf8[start..<end], as: UTF8.self),
                                         isStrong: run.isStrong)
            }
        }
        let blocks = plan.blocks.map { block -> ScreenshotTranslationPlan.Block in
            switch block {
            case .text(let runs, let heading):
                return .text(runs: changedRuns(runs), heading: heading)
            case .table(var rows, var styles, let spans):
                for r in rows.indices { for c in rows[r].indices {
                    if styles.isEmpty { rows[r][c] = replace(rows[r][c]) }
                    else {
                        styles[r][c] = changedRuns(styles[r][c])
                        rows[r][c] = styles[r][c].map(\.text).joined()
                    }
                } }
                return .table(rows: rows, cellRuns: styles, spans: spans)
            }
        }
        let revised = ScreenshotTranslationPlan(blocks: blocks, tableStylesNeedReview: plan.tableStylesNeedReview,
                                                isCodeListing: plan.isCodeListing)
        return changes == 1 && revised.sourceIsRepresentable ? revised : nil
    }
}
