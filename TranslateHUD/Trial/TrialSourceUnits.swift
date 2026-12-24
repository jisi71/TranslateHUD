import Foundation

/// Trial single-request length. Keep this identical to `backend/src/sourceUnits.js`.
///
/// The cap is 1000 units. One English word is 1. One Chinese character is 1.
/// One Japanese kana, one Korean syllable, one other non-Latin letter, and one
/// emoji are also 1. Punctuation and whitespace are 0.
///
/// An English word is a run of Latin letters and decimal digits. An apostrophe
/// (`'`, `’`, `ʼ`) or hyphen (`-`, `‐`, `‑`, soft hyphen) counts as part of
/// that word only when a letter or digit sits on both sides. `don't`,
/// `well-known`, `COVID-19`, `café`, and `2024` are each 1. `3.14` and `1,000`
/// are 2. `foo_bar` is 2.
///
/// Han characters use Unicode Script=Han. Hiragana, katakana, and Hangul are
/// counted one grapheme at a time, including the prolonged-sound mark `ー`.
/// Cyrillic, Greek, Arabic, Hebrew, Thai, and other letters stay one grapheme
/// each. A base letter plus a combining mark is one grapheme.
///
/// Script checks use Unicode scalar ranges that match
/// `backend/src/sourceUnits.js` (`\p{Script=Latin|Han|Hiragana|Katakana|Hangul}`).
/// Letter, mark, and emoji checks keep using `generalCategory`, `isEmoji`,
/// and `isEmojiPresentation`. Han detection follows Script=Han ranges so the
/// counted set stays identical to the backend.
///
/// The destination of a Markdown link or image is not counted. The visible
/// label or alt text is. Bare `http://` and `https://` URLs, `www.` hostnames
/// with another dot, and `<https://…>` autolinks are not counted. A URL stuck
/// to a Latin word is left as words. Structure placeholders `⟦MD:kind:n⟧`
/// are not counted, so a guarded selection cannot grow past the text the user
/// copied. A string with nothing left to count is empty.
enum TrialSourceUnits {
    static func count(_ text: String) -> Int {
        countUnits(stripUncounted(text))
    }

    private static let openBracket: UInt32 = 0x27E6
    private static let closeBracket: UInt32 = 0x27E7
    private static let connectors: Set<UInt32> = [0x27, 0x2019, 0x02BC, 0x2D, 0x2010, 0x2011, 0xAD]
    private static let placeholderKinds = ["fence", "icode", "link", "table", "bound", "pipe"]

    /// Unicode Script=Latin ranges, matching `\p{Script=Latin}` in the backend.
    private static let latinScriptRanges: [ClosedRange<UInt32>] = [
        0x41...0x5A, 0x61...0x7A, 0xAA...0xAA, 0xBA...0xBA, 0xC0...0xD6, 0xD8...0xF6,
        0xF8...0x2B8, 0x2E0...0x2E4, 0x1D00...0x1D25, 0x1D2C...0x1D5C, 0x1D62...0x1D65,
        0x1D6B...0x1D77, 0x1D79...0x1DBE, 0x1E00...0x1EFF, 0x2071...0x2071, 0x207F...0x207F,
        0x2090...0x209C, 0x212A...0x212B, 0x2132...0x2132, 0x214E...0x214E, 0x2160...0x2188,
        0x2C60...0x2C7F, 0xA722...0xA787, 0xA78B...0xA7DC, 0xA7F1...0xA7FF, 0xAB30...0xAB5A,
        0xAB5C...0xAB64, 0xAB66...0xAB69, 0xFB00...0xFB06, 0xFF21...0xFF3A, 0xFF41...0xFF5A,
        0x10780...0x10785, 0x10787...0x107B0, 0x107B2...0x107BA, 0x1DF00...0x1DF1E,
        0x1DF25...0x1DF2A
    ]

    /// Unicode Script=Han ranges, matching `\p{Script=Han}` in the backend.
    private static let hanScriptRanges: [ClosedRange<UInt32>] = [
        0x2E80...0x2E99, 0x2E9B...0x2EF3, 0x2F00...0x2FD5, 0x3005...0x3005, 0x3007...0x3007,
        0x3021...0x3029, 0x3038...0x303B, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFA6D,
        0xFA70...0xFAD9, 0x16FE2...0x16FE3, 0x16FF0...0x16FF6, 0x20000...0x2A6DF,
        0x2A700...0x2B81D, 0x2B820...0x2CEAD, 0x2CEB0...0x2EBE0, 0x2EBF0...0x2EE5D,
        0x2F800...0x2FA1D, 0x30000...0x3134A, 0x31350...0x33479
    ]

    /// Unicode Script=Hiragana ranges, matching `\p{Script=Hiragana}` in the backend.
    private static let hiraganaScriptRanges: [ClosedRange<UInt32>] = [
        0x3041...0x3096, 0x309D...0x309F, 0x1B001...0x1B11F, 0x1B132...0x1B132,
        0x1B150...0x1B152, 0x1F200...0x1F200
    ]

    /// Unicode Script=Katakana ranges, matching `\p{Script=Katakana}` in the backend.
    private static let katakanaScriptRanges: [ClosedRange<UInt32>] = [
        0x30A1...0x30FA, 0x30FD...0x30FF, 0x31F0...0x31FF, 0x32D0...0x32FE, 0x3300...0x3357,
        0xFF66...0xFF6F, 0xFF71...0xFF9D, 0x1AFF0...0x1AFF3, 0x1AFF5...0x1AFFB,
        0x1AFFD...0x1AFFE, 0x1B000...0x1B000, 0x1B120...0x1B122, 0x1B155...0x1B155,
        0x1B164...0x1B167
    ]

    /// Unicode Script=Hangul ranges, matching `\p{Script=Hangul}` in the backend.
    private static let hangulScriptRanges: [ClosedRange<UInt32>] = [
        0x1100...0x11FF, 0x302E...0x302F, 0x3131...0x318E, 0x3200...0x321E, 0x3260...0x327E,
        0xA960...0xA97C, 0xAC00...0xD7A3, 0xD7B0...0xD7C6, 0xD7CB...0xD7FB, 0xFFA0...0xFFBE,
        0xFFC2...0xFFC7, 0xFFCA...0xFFCF, 0xFFD2...0xFFD7, 0xFFDA...0xFFDC
    ]

    private static func codePoints(_ text: String) -> [UInt32] {
        text.unicodeScalars.map(\.value)
    }

    private static func string(from codes: [UInt32]) -> String {
        var view = String.UnicodeScalarView()
        view.reserveCapacity(codes.count)
        for code in codes {
            if let scalar = Unicode.Scalar(code) { view.append(scalar) }
        }
        return String(view)
    }

    private static func scalar(_ code: UInt32) -> Unicode.Scalar? {
        Unicode.Scalar(code)
    }

    private static func isWhitespace(_ code: UInt32) -> Bool {
        switch code {
        case 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0x2028, 0x2029:
            return true
        default:
            return scalar(code)?.properties.generalCategory == .spaceSeparator
        }
    }

    private static func isMarkOrFormat(_ code: UInt32) -> Bool {
        switch scalar(code)?.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark, .format:
            return true
        default:
            return false
        }
    }

    private static func isDecimal(_ code: UInt32) -> Bool {
        scalar(code)?.properties.generalCategory == .decimalNumber
    }

    private static func isLetter(_ code: UInt32) -> Bool {
        switch scalar(code)?.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
            return true
        default:
            return false
        }
    }

    private static func isInScript(_ code: UInt32, ranges: [ClosedRange<UInt32>]) -> Bool {
        ranges.contains { $0.contains(code) }
    }

    private static func isLatinScript(_ code: UInt32) -> Bool {
        isInScript(code, ranges: latinScriptRanges)
    }

    private static func isLatinLetter(_ code: UInt32) -> Bool {
        isLatinScript(code) && isLetter(code)
    }

    private static func isCJKLetter(_ code: UInt32) -> Bool {
        isInScript(code, ranges: hanScriptRanges)
            || isInScript(code, ranges: hiraganaScriptRanges)
            || isInScript(code, ranges: katakanaScriptRanges)
            || isInScript(code, ranges: hangulScriptRanges)
    }

    private static func isOtherLetter(_ code: UInt32) -> Bool {
        isLetter(code) && !isLatinScript(code)
    }

    private static func starts(_ codes: [UInt32], at index: Int, with ascii: String) -> Bool {
        let expected = Array(ascii.utf8)
        guard index + expected.count <= codes.count else { return false }
        for (offset, byte) in expected.enumerated() {
            var code = codes[index + offset]
            if code >= 65 && code <= 90 { code += 32 }
            if code != UInt32(byte) { return false }
        }
        return true
    }

    private static func hasScheme(_ codes: [UInt32], at index: Int) -> Bool {
        starts(codes, at: index, with: "https://") || starts(codes, at: index, with: "http://")
    }

    private static func matchPlaceholder(_ codes: [UInt32], at index: Int) -> Int {
        guard codes[index] == openBracket, starts(codes, at: index + 1, with: "md:") else { return 0 }
        var cursor = index + 4
        var kindLength = 0
        for kind in placeholderKinds where starts(codes, at: cursor, with: kind) && codes.indices.contains(cursor + kind.count) && codes[cursor + kind.count] == 0x3A {
            kindLength = kind.count
            break
        }
        guard kindLength > 0 else { return 0 }
        cursor += kindLength + 1
        guard codes.indices.contains(cursor), codes[cursor] >= 48, codes[cursor] <= 57 else { return 0 }
        while codes.indices.contains(cursor), codes[cursor] >= 48, codes[cursor] <= 57 { cursor += 1 }
        guard codes.indices.contains(cursor), codes[cursor] == closeBracket else { return 0 }
        return cursor + 1
    }

    private static func matchAutolink(_ codes: [UInt32], at index: Int) -> Int {
        guard codes[index] == 0x3C, hasScheme(codes, at: index + 1) else { return 0 }
        var cursor = index + 1
        while codes.indices.contains(cursor), codes[cursor] != 0x3E, !isWhitespace(codes[cursor]) { cursor += 1 }
        guard codes.indices.contains(cursor), codes[cursor] == 0x3E else { return 0 }
        return cursor + 1
    }

    private static func matchLink(_ codes: [UInt32], at index: Int) -> (label: [UInt32], next: Int)? {
        var cursor = index
        if codes[cursor] == 0x21, codes.indices.contains(cursor + 1), codes[cursor + 1] == 0x5B {
            cursor += 2
        } else if codes[cursor] == 0x5B {
            cursor += 1
        } else {
            return nil
        }
        let labelStart = cursor
        while codes.indices.contains(cursor) {
            if codes[cursor] == 0x5C, codes.indices.contains(cursor + 1) {
                cursor += 2
                continue
            }
            if codes[cursor] == 0x5D { break }
            if codes[cursor] == 0x0A || codes[cursor] == 0x0D { return nil }
            cursor += 1
        }
        guard codes.indices.contains(cursor), codes[cursor] == 0x5D else { return nil }
        let label = Array(codes[labelStart..<cursor])
        cursor += 1
        guard codes.indices.contains(cursor), codes[cursor] == 0x28 else { return nil }
        cursor += 1
        while codes.indices.contains(cursor), codes[cursor] != 0x29, codes[cursor] != 0x0A, codes[cursor] != 0x0D {
            cursor += 1
        }
        guard codes.indices.contains(cursor), codes[cursor] == 0x29 else { return nil }
        return (label, cursor + 1)
    }

    private static func isURLStop(_ code: UInt32) -> Bool {
        isWhitespace(code) || code == 0x3C || code == 0x3E || isCJKLetter(code)
    }

    private static func matchBareURL(_ codes: [UInt32], at index: Int) -> Int {
        let scheme = hasScheme(codes, at: index)
        let www = starts(codes, at: index, with: "www.")
        guard scheme || www else { return 0 }
        if index > 0, isLatinLetter(codes[index - 1]) || isDecimal(codes[index - 1]) { return 0 }
        var cursor = index
        while codes.indices.contains(cursor), !isURLStop(codes[cursor]) { cursor += 1 }
        if www {
            var dot = false
            var letter = false
            var probe = index + 4
            while probe < cursor {
                if codes[probe] == 0x2E { dot = true }
                if isLatinLetter(codes[probe]) { letter = true }
                probe += 1
            }
            if !dot || !letter { return 0 }
        }
        return cursor > index ? cursor : 0
    }

    private static func stripUncounted(_ text: String) -> String {
        let codes = codePoints(text)
        var kept: [UInt32] = []
        kept.reserveCapacity(codes.count)
        var index = 0
        while index < codes.count {
            let placeholder = matchPlaceholder(codes, at: index)
            if placeholder > 0 {
                index = placeholder
                continue
            }
            if codes[index] == 0x5C, codes.indices.contains(index + 1),
               (codes[index + 1] == 0x5B || codes[index + 1] == 0x21) {
                kept.append(codes[index])
                kept.append(codes[index + 1])
                index += 2
                continue
            }
            let autolink = matchAutolink(codes, at: index)
            if autolink > 0 {
                index = autolink
                continue
            }
            if let link = matchLink(codes, at: index) {
                kept.append(contentsOf: link.label)
                index = link.next
                continue
            }
            kept.append(codes[index])
            index += 1
        }
        var out: [UInt32] = []
        out.reserveCapacity(kept.count)
        index = 0
        while index < kept.count {
            let url = matchBareURL(kept, at: index)
            if url > 0 {
                index = url
                continue
            }
            out.append(kept[index])
            index += 1
        }
        return string(from: out)
    }

    private static func significant(_ grapheme: Character) -> [Unicode.Scalar] {
        let scalars = Array(grapheme.unicodeScalars)
        let significant = scalars.filter { !isMarkOrFormat($0.value) }
        return significant.isEmpty ? scalars : significant
    }

    private static func isWordCharacter(_ grapheme: Character) -> Bool {
        guard let code = significant(grapheme).first?.value else { return false }
        return isDecimal(code) || isLatinLetter(code)
    }

    private static func isConnector(_ grapheme: Character) -> Bool {
        let scalars = Array(grapheme.unicodeScalars)
        return scalars.count == 1 && connectors.contains(scalars[0].value)
    }

    private static func isEmoji(_ grapheme: Character) -> Bool {
        let scalars = Array(grapheme.unicodeScalars)
        var emoji = false
        var presentation = false
        var variation = false
        var joiner = false
        var regional = false
        for scalar in scalars {
            if scalar.properties.isEmojiPresentation { presentation = true }
            if scalar.properties.isEmoji { emoji = true }
            if scalar.value == 0xFE0F { variation = true }
            if scalar.value == 0x200D { joiner = true }
            if (0x1F1E6...0x1F1FF).contains(scalar.value) { regional = true }
        }
        if presentation || regional { return true }
        return emoji && (variation || joiner)
    }

    private static func isStandalone(_ grapheme: Character) -> Bool {
        if isConnector(grapheme) { return false }
        if significant(grapheme).contains(where: { isCJKLetter($0.value) || isOtherLetter($0.value) }) { return true }
        return isEmoji(grapheme)
    }

    private static func countUnits(_ text: String) -> Int {
        let parts = Array(text)
        var count = 0
        var index = 0
        while index < parts.count {
            if isWordCharacter(parts[index]) {
                index += 1
                while index < parts.count {
                    if isWordCharacter(parts[index]) {
                        index += 1
                        continue
                    }
                    if isConnector(parts[index]), index + 1 < parts.count, isWordCharacter(parts[index + 1]) {
                        index += 2
                        continue
                    }
                    break
                }
                count += 1
                continue
            }
            if isStandalone(parts[index]) { count += 1 }
            index += 1
        }
        return count
    }
}
