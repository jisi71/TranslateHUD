import Foundation
import CoreGraphics

/// A pair of prose columns, possibly below a shared title. All coordinates remain
/// in the original Vision coordinate space, even when checking one column again.
struct ScreenshotProseColumns {
    typealias Line = OCRService.Line
    let title: [Line]
    let left: [Line]
    let right: [Line]
    let split: CGFloat
    let spanning: [Line]

    private static func prose(_ line: Line) -> Bool {
        let w = line.normalizedBox.width
        guard (0.17...0.63).contains(w), line.text.count >= 9 else { return false }
        let letters = line.text.filter(\.isLetter)
        guard letters.count * 2 >= line.text.count else { return false }
        return line.text.split(whereSeparator: \.isWhitespace).count >= 4 ||
            letters.filter { !$0.isASCII }.count >= 8
    }

    static func detect(_ lines: [Line], image: CGImage) -> Self? {
        guard (6...400).contains(lines.count),
              lines.allSatisfy({ $0.normalizedBox.width > 0 && $0.normalizedBox.height > 0 }) else { return nil }
        let body = lines.filter(prose)
        guard body.count >= 5 else { return nil }
        let first = body.filter { $0.normalizedBox.minX < 0.25 && $0.normalizedBox.maxX < 0.68 }
        let second = body.filter { $0.normalizedBox.minX > 0.32 && $0.normalizedBox.maxX > 0.70 }
        guard first.count >= 2, second.count >= 2 else { return nil }

        // A clipped glyph can distort one extreme box. Find the *pixel* valley
        // near the typical right and left edges, not the midpoint of two outliers.
        let a = first.map(\.normalizedBox.maxX).sorted()[first.count * 3 / 4]
        let b = second.map(\.normalizedBox.minX).sorted()[second.count / 4]
        guard (-0.015...0.16).contains(b - a), (0.32...0.68).contains((a+b)/2) else { return nil }
        let top = (first + second).map(\.normalizedBox.maxY).max() ?? 1
        guard let x = gutter(in: image, from: a, to: b, top: top) else { return nil }
        var left: [Line] = [], right: [Line] = [], title: [Line] = [], spanning: [Line] = []
        for line in lines {
            let box = line.normalizedBox
            if box.maxX <= x + 0.02 && box.midX < x { left.append(line) }
            else if box.minX >= x - 0.02 && box.midX >= x { right.append(line) }
            else if box.midY > top { title.append(line) }
            else { spanning.append(line) }
        }
        guard title.count <= 3, spanning.count * 6 <= body.count else { return nil }
        let lhs = left.filter(prose), rhs = right.filter(prose)
        // Short captions can have only two long lines and one short tail.
        // Admit that exception only with independent visual evidence of a figure.
        let pairedProse = plausible(lhs, among: left) && plausible(rhs, among: right) && overlapping(lhs, rhs)
        if !pairedProse {
            guard plausible(lhs, among: left, minimum: 2), plausible(rhs, among: right),
                  illustrated(lhs, rhs, image: image, split: x) else { return nil }
        }
        // Two equal lists of aligned, independent cells are not evidence of
        // wrapped prose, even without visible rules.
        if alignedCells(left, right) { return nil }
        return Self(title: title, left: left, right: right, split: x, spanning: spanning)
    }

    private static func plausible(_ rows: [Line], among column: [Line], minimum: Int = 3) -> Bool {
        guard column.count >= 3, rows.count >= minimum, rows.count * 3 >= column.count,
              rows.contains(where: { $0.normalizedBox.width > 0.24 }) else { return false }
        return rows.filter { $0.text.count >= 18 || !$0.text.contains(where: \.isASCII) }.count >= minimum
    }

    static func overlapping(_ a: [Line], _ b: [Line]) -> Bool {
        func span(_ rows: [Line]) -> CGRect {
            rows.reduce(CGRect.null) { $0.union($1.normalizedBox) }
        }
        let l = span(a), r = span(b)
        return min(l.maxY, r.maxY) - max(l.minY, r.minY) >= min(l.height, r.height) * 0.28
    }

    static func alignedCells(_ left: [Line], _ right: [Line]) -> Bool {
        guard left.count >= 3, right.count >= 3 else { return false }
        let paired = left.filter { l in
            right.contains { r in
                abs(l.normalizedBox.midY - r.normalizedBox.midY) < min(l.normalizedBox.height,r.normalizedBox.height) * 0.35
            }
        }.count
        guard paired * 5 >= max(left.count,right.count) * 4 else { return false }
        func containsWraps(_ rows: [Line]) -> Bool {
            let sorted = rows.sorted { $0.normalizedBox.midY > $1.normalizedBox.midY }
            return zip(sorted, sorted.dropFirst()).filter { prev, next in
                guard let last = prev.text.last, !".!?。！？；;".contains(last) else { return false }
                return next.text.first?.isLowercase == true || (prev.text.count >= 12 && !last.isASCII)
            }.count >= 2
        }
        return !containsWraps(left) || !containsWraps(right)
    }

    // A chart may have no recognized lines above its caption. Without substantial
    // ink in that area, two diagonally offset paragraphs stay in vertical order.
    private static func illustrated(_ a: [Line], _ b: [Line], image: CGImage, split: CGFloat) -> Bool {
        guard let top = a.map(\.normalizedBox.maxY).max(), top < 0.65,
              b.contains(where: { $0.normalizedBox.midY > top }),
              let crop = image.cropping(to: CGRect(x: 0, y: 0, width: CGFloat(image.width) * split,
                                                   height: CGFloat(image.height) * (1-top))) else { return false }
        let size = 64
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                  bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue), let data = ctx.data else { return false }
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: size, height: size))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        return (0..<size*size).filter { abs(Int(pixels[$0]) - Int(pixels[0])) > 36 }.count > size*size / 14
    }

    private static func gutter(in image: CGImage, from a: CGFloat, to b: CGFloat, top: CGFloat) -> CGFloat? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let area = CGRect(x: (a-0.022)*w, y: (1-top)*h, width: (b-a+0.044)*w, height: top*h).integral
        guard let crop = image.cropping(to: area), crop.width >= 3 else { return nil }
        let width = min(crop.width, 160), height = min(crop.height, 1800)
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue), let data = ctx.data else { return nil }
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var run = 0, longest = 0, end = 0
        for x in 0..<width {
            let base = Int(pixels[x])
            let clear = (0..<height).allSatisfy { abs(Int(pixels[$0 * width + x]) - base) < 32 }
            run = clear ? run + 1 : 0
            if run > longest { longest = run; end = x + 1 }
        }
        let unit = area.width / CGFloat(width)
        guard longest >= 3, CGFloat(longest) * unit > w * 0.009 else { return nil }
        return (area.minX + (CGFloat(end) - CGFloat(longest)/2) * unit) / w
    }

    private static func suspects(_ lines: [Line]) -> Set<Int> {
        let indices = lines.indices.filter { prose(lines[$0]) }
        guard indices.count >= 3 else { return [] }
        let origins = indices.map { lines[$0].normalizedBox.minX }.sorted()
        let baseline = origins[origins.count/5]
        return Set(indices.filter { i in
            let line = lines[i], box = line.normalizedBox
            let glyph = box.width / CGFloat(line.text.count)
            let offset = (box.minX - baseline) / glyph
            // A displaced lower-case continuation can be a clipped first word.
            guard (0.60...3.5).contains(offset), line.text.first?.isLowercase == true else { return false }
            // Do not re-read an intentional hanging indent repeated on several lines.
            return origins.filter { abs($0 - box.minX) < glyph * 0.35 }.count <= 2
        })
    }

    /// Accept only an insertion of leading letters, never an OCR rewrite. A change
    /// elsewhere in a symbol, identifier or formula must not replace the original.
    static func restoringPrefix(_ line: Line, from alternate: Line) -> Line {
        let a = line.normalizedBox, b = alternate.normalizedBox
        guard abs(a.midY - b.midY) < min(a.height,b.height) * 0.48,
              b.minX < a.minX, a.minX - b.minX <= a.width * 0.20, line.text.count >= 12,
              alternate.text.first?.isLetter == true else { return line }
        let anchor = String(line.text.prefix(12))
        guard let position = alternate.text.range(of: anchor) else { return line }
        let prefix = alternate.text[..<position.lowerBound]
        guard (1...4).contains(prefix.count), prefix.allSatisfy(\.isLetter),
              line.text.first?.isLowercase == true else { return line }
        let remainder = alternate.text[position.lowerBound...]
        guard remainder == line.text[...] ||
            (abs(remainder.count - line.text.count) <= 2 && remainder.suffix(8) == line.text.suffix(8))
        else { return line }
        let expanded = CGRect(x: b.minX, y: a.minY, width: a.maxX - b.minX, height: a.height)
        return Line(text: String(prefix) + line.text, normalizedBox: expanded,
                    confidence: min(line.confidence, alternate.confidence))
    }

    private func reread(_ image: CGImage, leftSide: Bool) async -> [Line] {
        let width = CGFloat(image.width), boundary = (width * split).rounded()
        let rect = CGRect(x: leftSide ? 0 : boundary, y: 0, width: leftSide ? boundary : width-boundary,
                          height: CGFloat(image.height))
        guard !Task.isCancelled, let crop = image.cropping(to: rect) else { return [] }
        ScreenshotOCRMetrics.current?.count("column")
        guard let lines = try? await OCRService.recognizePlain(cgImage: crop) else { return [] }
        return lines.map { line in
            var box = line.normalizedBox
            box.origin.x = (rect.minX + box.minX * rect.width) / width
            box.size.width *= rect.width / width
            return Line(text: line.text, normalizedBox: box, confidence: line.confidence)
        }
    }

    private func column(_ lines: [Line], image: CGImage, leftSide: Bool) async -> [Line] {
        let check = Self.suspects(lines)
        guard !check.isEmpty || !spanning.isEmpty else { return lines }
        let candidates = await reread(image, leftSide: leftSide)
        var result = lines
        for index in check {
            let box = lines[index].normalizedBox
            let matches = candidates.filter { abs($0.normalizedBox.midY - box.midY) < box.height * 0.48 }
            if matches.count == 1 { result[index] = Self.restoringPrefix(lines[index], from: matches[0]) }
        }
        // A line crossing the gutter can contain the end of one column and
        // the start of the other. Retain only corroborated line correspondences.
        for row in spanning {
            let box = row.normalizedBox
            let matches = candidates.filter { candidate in
                let rect = candidate.normalizedBox
                return abs(rect.midY - box.midY) < box.height * 0.60 &&
                    rect.intersection(box).width >= rect.width * 0.55
            }
            guard matches.count == 1, let match = matches.first,
                  !lines.contains(where: { $0.normalizedBox.intersection(match.normalizedBox).width > match.normalizedBox.width / 2
                      && abs($0.normalizedBox.midY - match.normalizedBox.midY) < match.normalizedBox.height * 0.4 })
            else { return [] }
            result.append(match)
        }
        return result
    }

    func paragraphs(image: CGImage) async -> [String]? {
        async let lhs = column(left, image: image, leftSide: true)
        async let rhs = column(right, image: image, leftSide: false)
        let (a,b) = await (lhs,rhs)
        guard !a.isEmpty, !b.isEmpty, !Task.isCancelled else { return nil }
        for (index, line) in spanning.enumerated() {
            let l = a[left.count + index].text, r = b[right.count + index].text
            let content = line.text.filter { !$0.isWhitespace }
            guard content == (l + r).filter({ !$0.isWhitespace }) else { return nil }
        }
        return [title, a, b].flatMap { ScreenshotPlainText.paragraphs(from: $0, document: true) }
    }
}
