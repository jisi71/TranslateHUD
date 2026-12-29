import Foundation

/// Tentative cells only. The final response still requires the full batch parser and validator.
struct BatchPreviewDecoder {
    private enum Phase { case prefix, item, body, separator, end, done, invalid }
    private static let prefix = Array(#"{"results":["#.utf8)
    private let count: Int
    private let indexedPairs: Bool
    private var phase: Phase = .prefix
    private var offset = 0
    private var remainingBytes = 1 << 20
    private var seen = Set<Int>()
    private var pairs: Bool?
    private var body = Data()
    private var quoted = false
    private var escaped = false
    private var hasComma = false

    var isInvalid: Bool { phase == .invalid }

    init(count: Int, indexedPairs: Bool) {
        self.count = count
        self.indexedPairs = indexedPairs
        if count < 0 { phase = .invalid }
    }

    mutating func append(_ fragment: String) -> [(index: Int, text: String)] {
        guard !isInvalid else { return [] }
        var cells: [(index: Int, text: String)] = []
        for byte in fragment.utf8 {
            guard remainingBytes > 0 else { return invalidate() }
            remainingBytes -= 1
            let c = UnicodeScalar(byte)
            let whitespace = c == " " || c == "\n" || c == "\r" || c == "\t"
            if whitespace && !quoted && phase != .body { continue }
            switch phase {
            case .prefix:
                guard byte == Self.prefix[offset] else { return invalidate() }
                if c == "\"" { quoted.toggle() }
                offset += 1
                if offset == Self.prefix.count { phase = .item }
            case .item:
                if c == "]" && count == 0 { phase = .end; continue }
                // A pair request can also return a homogeneous legacy object array.
                guard seen.count < count, c == "{" || (indexedPairs && c == "["),
                      pairs == nil || pairs == (c == "[") else { return invalidate() }
                pairs = c == "["
                body.append(byte)
                phase = .body
            case .body:
                guard body.count < 64 * 1024 else { return invalidate() }
                body.append(byte)
                if quoted {
                    if escaped { escaped = false }
                    else if c == "\\" { escaped = true }
                    else if c == "\"" { quoted = false }
                } else if c == "\"" {
                    quoted = true
                } else if c == "," && !hasComma {
                    hasComma = true
                } else if c == "}" || c == "]" {
                    guard let cell = decodeCell(), seen.insert(cell.index).inserted else { return invalidate() }
                    cells.append(cell)
                    body.removeAll(keepingCapacity: true)
                    hasComma = false
                    phase = .separator
                } else if !whitespace && c != ":" && !("0"..."9").contains(c) {
                    // No nesting, duplicate fields, booleans or non-integer indices.
                    return invalidate()
                }
            case .separator:
                let complete = seen.count == count
                guard c == (complete ? "]" : ",") else { return invalidate() }
                phase = complete ? .end : .item
            case .end:
                guard c == "}" else { return invalidate() }
                phase = .done
            case .done, .invalid:
                return invalidate()
            }
        }
        return cells
    }

    private func decodeCell() -> (index: Int, text: String)? {
        guard let value = try? JSONSerialization.jsonObject(with: body) else { return nil }
        let index: Int?, text: String?
        if let object = value as? [String: Any], object.count == 2 {
            index = object["i"] as? Int
            text = object["t"] as? String
        } else if let pair = value as? [Any], pair.count == 2 {
            index = pair[0] as? Int
            text = pair[1] as? String
        } else { return nil }
        guard let index, (0..<count).contains(index), let text,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return (index, text)
    }

    private mutating func invalidate() -> [(index: Int, text: String)] {
        phase = .invalid
        return []
    }
}
