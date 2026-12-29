import AppKit
import Foundation

/// Captured at the end of one request. Never read the clipboard, an editor draft,
/// local failure history, or a server error body when the user opens feedback.
struct QuickFeedback: Sendable, Identifiable {
    enum Kind: String, Sendable { case quality, failure, timeout, recognition, warning }
    enum RecognitionReason: String, Sendable {
        case unspecified = "ocr", empty = "ocr_empty", layout = "ocr_layout"
        case separation = "ocr_separation", engine = "ocr_engine"
    }
    let id: UUID
    let owner: QualityFeedbackOwner?
    let kind: Kind
    let screenshot: Bool
    let source: String
    let translation: String
    let target: TargetLanguage?
    let category: String
    let httpStatus: Int
    let networkCode: Int
    let warning: TranslationSoftWarning?
    let appVersion: String

    init(id: UUID, owner: QualityFeedbackOwner?, kind: Kind, screenshot: Bool,
         source: String, translation: String, target: TargetLanguage?, error: Error? = nil,
         warning: TranslationSoftWarning? = nil, recognition: RecognitionReason = .unspecified) {
        self.id = warning?.resultID ?? id
        self.owner = owner
        self.kind = kind
        self.screenshot = screenshot
        self.source = source
        self.translation = translation
        self.target = target
        self.warning = warning
        appVersion = FeedbackClient.appVersion.isEmpty ? "unknown" : FeedbackClient.appVersion
        let diagnostic = error.map { FailureEvent.feedbackDiagnostic($0) }
        switch kind {
        case .recognition: category = recognition.rawValue
        case .timeout: category = "timeout"
        case .quality, .warning: category = "quality"
        case .failure: category = diagnostic?.category ?? "unknown"
        }
        httpStatus = diagnostic?.http ?? 0
        networkCode = diagnostic?.network ?? 0
    }

    init(warning: TranslationSoftWarning, owner: QualityFeedbackOwner?) {
        self.init(id: warning.resultID, owner: owner, kind: .warning, screenshot: false,
                  source: warning.displaySources.joined(separator: "\n"), translation: warning.outputs.joined(separator: "\n"),
                  target: warning.target, warning: warning)
    }

    var origin: String { screenshot ? "screenshot" : "selection" }

    /// Created only when feedback opens. The immutable text is shared by preview,
    /// details and both wire formats, even after attachment changes or a retry.
    struct Preview: Sendable {
        fileprivate let request: QuickFeedback
        let previewSource: String
        let previewTranslation: String
        let warning: TranslationSoftWarning?
        var owner: QualityFeedbackOwner? { request.owner }
        var id: UUID { request.id }
        var screenshot: Bool { request.screenshot }
        var origin: String { request.origin }

        init(_ request: QuickFeedback) {
            self.request = request
            if let raw = request.warning {
                // Only display slots contain panel markup. Preserve provider diagnostics verbatim.
                let sources = raw.displaySources.map(DirectMarkdownDocument.visibleText)
                let outputs = raw.outputs.map(DirectMarkdownDocument.visibleText)
                warning = raw.replacingOutputs(outputs, displaySources: sources)
                previewSource = sources.joined(separator: "\n")
                previewTranslation = outputs.joined(separator: "\n")
            } else if request.kind == .recognition {
                // Failed recognition never passed through the Markdown renderer.
                warning = nil
                previewSource = request.source
                previewTranslation = request.translation
            } else {
                warning = nil
                previewSource = DirectMarkdownDocument.visibleText(request.source)
                previewTranslation = DirectMarkdownDocument.visibleText(request.translation)
            }
        }
    }

    func issue(english: Bool) -> String {
        func label(_ zh: String, _ en: String) -> String { english ? en : zh }
        switch kind {
        case .quality: return label("译文质量", "Translation quality")
        case .warning: return label("可能存在漏译", "Possible omissions")
        case .timeout: return label("翻译超时", "Translation timed out")
        case .recognition:
            switch RecognitionReason(rawValue: category) {
            case .empty: return label("未识别到可翻译的文字", "No translatable text")
            case .layout: return label("识别结果无法排版", "Unsupported layout")
            case .separation: return label("二维码与文字分离失败", "Could not isolate the QR code")
            case .engine: return label("文字识别出错", "Recognition error")
            default: return label("截图识别失败", "Text recognition failed")
            }
        case .failure:
            let reason: String
            switch category {
            case "network": reason = label("网络错误", "Network error")
            case "timeout": reason = label("请求超时", "Request timed out")
            case "quota": reason = label("额度不足", "Insufficient quota")
            case "rate_limit": reason = label("请求过于频繁", "Rate limit reached")
            case "permission": reason = label("权限不足", "Permission denied")
            case "config": reason = label("配置错误", "Configuration error")
            case "length": reason = label("字数超限", "Text too long")
            case "unavailable": reason = label("服务不可用", "Service unavailable")
            case "auth": reason = label("登录验证失败", "Sign-in failed")
            case "quality": reason = label("译文未通过质量检查", "Quality check failed")
            case "parse", "empty_output": reason = label("返回内容不完整", "Incomplete response")
            default: reason = label("翻译失败", "Translation failed")
            }
            return reason
        }
    }
}

extension QuickFeedback.Preview {
    var content: [String: Any] {
        if let warning {
            return ["kind": "warning", "warning": QualityFeedbackSnapshot.warningFields(warning, ownerID: owner?.accountID ?? "")]
        }
        return ["kind": request.kind.rawValue, "source": previewSource, "translation": previewTranslation,
                "target": request.target?.rawValue ?? "", "appVersion": request.appVersion,
                "category": request.category, "httpStatus": request.httpStatus, "networkCode": request.networkCode]
    }

    func details(english: Bool) -> String {
        func label(_ zh: String, _ en: String) -> String { english ? en : zh }
        var codes = [String]()
        if request.httpStatus != 0 { codes.append("HTTP \(request.httpStatus)") }
        if request.networkCode != 0 { codes.append(label("网络", "Network") + " \(request.networkCode)") }
        if codes.isEmpty && (request.kind == .recognition || request.kind == .failure || request.kind == .timeout) {
            codes.append(request.category)
        }
        var lines = [
            label("错误代码", "Error code") + "    " + (codes.isEmpty ? "—" : codes.joined(separator: " · ")),
            label("应用版本", "App version") + "    " + (warning?.appVersion ?? request.appVersion),
            label("诊断信息", "Diagnostics") + "    " + request.issue(english: english) +
                (codes.contains(request.category) ? "" : " · " + request.category),
            label("翻译方式", "Input") + "    " + (request.screenshot ? label("截图翻译", "Screenshot") : label("划词翻译", "Selection")),
            label("目标语言", "Target") + "    " + (request.target?.rawValue ?? "—"),
            label("提交账号", "Account") + "    " + (owner?.accountID ?? "—"),
            label("结果编号", "Result ID") + "    " + request.id.uuidString.lowercased()
        ]
        if let warning {
            lines.append("")
            lines.append(QualityFeedbackSnapshot.warningPreview(warning, english: english))
        } else {
            lines += ["", label("当次原文", "Original text"), previewSource.isEmpty ? "—" : previewSource,
                      "", request.kind == .quality ? label("译文", "Translation") : label("已有译文片段", "Partial translation"),
                      previewTranslation.isEmpty ? "—" : previewTranslation]
        }
        return lines.joined(separator:"\n")
    }
}

private extension DirectMarkdownDocument {
    /// Render each field once, exactly as DirectMarkdownText does. Tabs keep
    /// empty columns in place without exposing GFM separators or padding.
    static func visibleText(_ markdown: String) -> String {
        func field(_ text: String) -> String {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
            return String(MarkdownDisplay.panelContent(text).characters)
        }
        let source = markdown as NSString
        return blocks(markdown).map { block in
            guard let rows = block.rows else { return field(block.text) }
            return rows.map { cells in
                cells.map { field(source.substring(with: $0)) }.joined(separator: "\t")
            }.joined(separator: "\n")
        }.joined(separator: "\n")
    }
}

extension TranslationProgress {
    struct FeedbackRequest {
        let id: UUID
        let owner: QualityFeedbackOwner?
        let screenshot: Bool
        let source: String
        let target: TargetLanguage?
        let recognition: QuickFeedback.RecognitionReason

        func finish(_ state: State, previous: State, tablePreview: String?, error: Error?,
                    warning: TranslationSoftWarning?) -> QuickFeedback? {
            let kind: QuickFeedback.Kind
            let text: String
            switch state {
            case .loading, .streaming: return nil
            case .success(let pairs):
                guard !pairs.isEmpty else { return nil }
                kind = warning == nil ? .quality : .warning
                text = pairs.map(\.translated).joined(separator:"\n")
            case .failed, .timedOut:
                if case .timedOut = state { kind = .timeout }
                else { kind = target == nil && screenshot ? .recognition : .failure }
                if case .streaming(let partial) = previous { text = partial }
                else { text = tablePreview ?? "" }
            }
            return QuickFeedback(id:id, owner:owner, kind:kind, screenshot:screenshot, source:source,
                                 translation:text, target:target, error:error, warning:warning, recognition:recognition)
        }
    }
}
