import Foundation
import UniformTypeIdentifiers

/// What Cmd+C put on the pasteboard, using only the string value and type identifiers.
/// Image bytes are never read: a picture should open the screenshot picker, not OCR from the clipboard.
enum PasteboardContentClassifier {
    enum Reading: Equatable, Sendable {
        case readableText(String)
        case image
        case noReadableText
    }

    private static let invisibleScalars = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "\u{FFFC}\u{200B}\u{200C}\u{200D}\u{FEFF}"))

    private static let imageOnlyMarkdownRegex = try? NSRegularExpression(
        pattern: #"(?s)^(?:\s*(?:\[!\[(?:\\.|[^\]\n])*\]\([^)\n]+\)\]\([^)\n]+\)|!\[(?:\\.|[^\]\n])*\]\([^)\n]+\))\s*)+$"#
    )

    private static let imageMarkdownSearchRegex = try? NSRegularExpression(
        pattern: #"!\[(?:\\.|[^\]\n])*\]\([^)\n]+\)"#
    )

    /// Readable text wins, including when an image type is also present.
    /// An image type with no readable string is not a text selection.
    static func classify(string: String?, typeIdentifiers: [String]) -> Reading {
        let hasImageType = typeIdentifiers.contains(where: isImageTypeIdentifier)
        if let text = readableText(in: string) {
            if hasImageType && isBracketedMediaPlaceholder(text) {
                return .image
            }
            return .readableText(text)
        }
        if hasImageType {
            return .image
        }
        if let string, isImageOnlyMarkdown(string) || (!hasVisibleText(in: string) && containsImageMarkdown(string)) {
            return .image
        }
        return .noReadableText
    }

    /// Unified classification for rich HTML-converted Markdown + plain text + pasteboard UTIs.
    static func classify(plainString: String?, htmlMarkdown: String?, typeIdentifiers: [String]) -> Reading {
        let hasImageType = typeIdentifiers.contains(where: isImageTypeIdentifier)
        if let htmlMarkdown {
            if isImageOnlyMarkdown(htmlMarkdown) {
                // HTML converted purely to image markup (e.g. Feishu <img> or <a><img></a>):
                // avoid hijacking an image copy unless plain text provides actual non-URL prose.
                if !hasImageType, let plainReadable = readableText(in: plainString),
                   !isImageOnlyMarkdown(plainReadable),
                   !isBracketedMediaPlaceholder(plainReadable),
                   !TranslationValidator.isProtectedLiteral(plainReadable) {
                    return .readableText(plainReadable)
                }
                return .image
            }
            if let htmlReadable = readableText(in: htmlMarkdown) {
                if hasImageType && isBracketedMediaPlaceholder(htmlReadable) {
                    return .image
                }
                return .readableText(htmlReadable)
            }
            if containsImageMarkdown(htmlMarkdown) && !hasVisibleText(in: htmlMarkdown) {
                return .image
            }
        }
        return classify(string: plainString, typeIdentifiers: typeIdentifiers)
    }

    static func readableText(in string: String?) -> String? {
        guard let text = string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        guard hasVisibleText(in: text) else {
            return nil
        }
        return text
    }

    static func isPureInvisibleOrControlText(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy(invisibleScalars.contains)
    }

    /// True when Markdown rendering preserves at least one visible character outside `U+FFFC`
    /// attachment placeholders and zero-width characters.
    static func hasVisibleText(in text: String) -> Bool {
        guard !isPureInvisibleOrControlText(text) else { return false }
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .full
        options.failurePolicy = .returnPartiallyParsedIfPossible
        let rendered: String
        if let parsed = try? AttributedString(markdown: text, options: options) {
            rendered = String(parsed.characters)
        } else {
            rendered = text
        }
        return !isPureInvisibleOrControlText(rendered)
    }

    static func isImageOnlyMarkdown(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let regex = imageOnlyMarkdownRegex else { return false }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return regex.firstMatch(in: trimmed, range: range)?.range == range
    }

    static func acceptsPasteboardFallbackAfterConfirmedEmptyAX(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasVisibleText(in: trimmed),
              !isImageOnlyMarkdown(trimmed),
              !isBracketedMediaPlaceholder(trimmed) else { return false }
        // With an explicitly empty AX selection, a copied link alone can be
        // stale clipboard metadata. Actual selections still translate labels.
        if MarkdownStructureGuard.linkRanges(in: trimmed).first?.whole == trimmed.startIndex..<trimmed.endIndex {
            return false
        }
        let prepared = SelectionFormatPipeline.prepare(text)
        if !prepared.codeBlocksToExplain.isEmpty { return true }
        return !prepared.segmentsToTranslate.allSatisfy {
            TranslationValidator.isProtectedLiteral($0) && !TranslationValidator.isOnlyRetainedIdentifierText($0)
        }
    }

    /// Matches app-generated bracketed media placeholders such as `[图片]`, `【图片】`, `(图片)`, `[Image]`.
    static func isBracketedMediaPlaceholder(_ text: String) -> Bool {
        let normalized = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\\([\[\]])"#, with: "$1", options: .regularExpression)
        guard normalized.count >= 3 else { return false }
        let pairs: [(Character, Character)] = [("[", "]"), ("【", "】"), ("(", ")"), ("（", "）")]
        guard let first = normalized.first, let last = normalized.last,
              pairs.contains(where: { $0.0 == first && $0.1 == last }) else {
            return false
        }
        let inner = normalized.dropFirst().dropLast()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return mediaPlaceholderLabels.contains(inner)
    }

    private static let mediaPlaceholderLabels: Set<String> = [
        "图片", "image", "picture", "photo", "img",
        "表情", "动画表情", "sticker", "emoji",
        "视频", "video", "语音", "audio", "voice",
        "文件", "file", "附件", "attachment"
    ]

    private static func containsImageMarkdown(_ text: String) -> Bool {
        guard let regex = imageMarkdownSearchRegex else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func isImageTypeIdentifier(_ raw: String) -> Bool {
        if legacyImageTypes.contains(raw) { return true }
        guard let type = UTType(raw) else { return false }
        return type.conforms(to: .image)
    }

    private static let legacyImageTypes: Set<String> = [
        "NeXT TIFF v4.0 pasteboard type",
        "Apple PNG pasteboard type",
        "Apple PICT pasteboard type"
    ]
}
