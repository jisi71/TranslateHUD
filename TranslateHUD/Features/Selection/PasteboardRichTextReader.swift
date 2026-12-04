import AppKit
import UniformTypeIdentifiers

/// 从剪贴板优先取 HTML 并转成 Markdown；没有可用 HTML 时退回纯文本。
enum PasteboardRichTextReader {
    /// Apple / UTI HTML 类型（含历史名）。
    static let htmlPasteboardTypes: [NSPasteboard.PasteboardType] = {
        // `.html` → public.html；另保留历史 Apple HTML 类型名。
        let types: [NSPasteboard.PasteboardType] = [
            .html,
            NSPasteboard.PasteboardType(UTType.html.identifier),
            NSPasteboard.PasteboardType("Apple HTML pasteboard type")
        ]
        var seen = Set<String>()
        return types.filter { seen.insert($0.rawValue).inserted }
    }()

    /// 统一判定剪贴板读取结果：HTML→Markdown 优先（但过滤纯图/空链接占位），否则纯文本或图片类型。
    static func reading(from pasteboard: NSPasteboard, typeIdentifiers: [String]? = nil) -> PasteboardContentClassifier.Reading {
        let resolvedTypes = typeIdentifiers ?? self.typeIdentifiers(on: pasteboard)
        let htmlMarkdown = htmlString(from: pasteboard).flatMap(HTMLToMarkdownConverter.convert)
        return PasteboardContentClassifier.classify(
            plainString: pasteboard.string(forType: .string),
            htmlMarkdown: htmlMarkdown,
            typeIdentifiers: resolvedTypes
        )
    }

    static func typeIdentifiers(on pasteboard: NSPasteboard) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        func append(_ types: [NSPasteboard.PasteboardType]) {
            for type in types where seen.insert(type.rawValue).inserted {
                ordered.append(type.rawValue)
            }
        }
        append(pasteboard.types ?? [])
        // `types` is the first item. A multi-item copy can put the picture on a later item.
        // `NSPasteboardItem.types` does not load the item's data.
        for item in pasteboard.pasteboardItems ?? [] {
            append(item.types)
        }
        return ordered
    }

    /// 可读文字：HTML→Markdown 优先，否则 `public.utf8-plain-text` / `.string`。
    static func preferredReadableText(from pasteboard: NSPasteboard) -> String? {
        if case .readableText(let text) = reading(from: pasteboard) {
            return text
        }
        return nil
    }

    /// 读取剪贴板中的 HTML 字符串（若有）。
    static func htmlString(from pasteboard: NSPasteboard) -> String? {
        for type in htmlPasteboardTypes {
            if let s = pasteboard.string(forType: type),
               !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return s
            }
            if let data = pasteboard.data(forType: type),
               let s = decodeHTMLData(data),
               !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return s
            }
        }
        // 多 item：在后续 item 上再找一次
        for item in pasteboard.pasteboardItems ?? [] {
            for type in htmlPasteboardTypes {
                if let s = item.string(forType: type),
                   !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return s
                }
                if let data = item.data(forType: type),
                   let s = decodeHTMLData(data),
                   !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return s
                }
            }
        }
        return nil
    }

    private static func decodeHTMLData(_ data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        if let utf16 = String(data: data, encoding: .utf16) { return utf16 }
        return String(data: data, encoding: .isoLatin1)
    }
}
