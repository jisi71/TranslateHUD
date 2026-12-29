import Foundation

/// Conservative detector for standalone code selections and Markdown fenced code blocks.
/// When uncertain, always returns `false` so ordinary prose stays on the normal translation path.
enum CodeSnippetDetector {
    private static let plainTextFenceLanguages: Set<String> = [
        "plain text", "plaintext", "text", "txt", "markdown", "md"
    ]

    private static let knownCodeFenceLanguages: Set<String> = [
        "swift", "python", "py", "javascript", "js", "typescript", "ts", "tsx", "jsx",
        "go", "golang", "rust", "rs", "java", "kotlin", "kt", "c", "cpp", "c++", "cc", "h", "hpp",
        "objc", "objective-c", "objectivec", "csharp", "cs", "c#", "ruby", "rb", "php",
        "sql", "sh", "bash", "zsh", "shell", "fish", "powershell", "ps1",
        "html", "xml", "css", "scss", "sass", "less", "json", "jsonc", "yaml", "yml", "toml",
        "dockerfile", "docker", "makefile", "make", "cmake", "graphql", "gql",
        "dart", "lua", "perl", "r", "scala", "zig", "elixir", "ex", "erlang", "haskell", "hs",
        "clojure", "clj", "vue", "svelte", "groovy", "gradle", "proto", "protobuf", "hcl", "terraform", "tf"
    ]

    private static let keywordPrefixRegex = try! NSRegularExpression(
        pattern: #"^(?:func|def|class|struct|enum|interface|type|protocol|extension|import|from|export|const|let|var|return|if|else|elif|for|while|switch|case|default|try|catch|finally|throw|throws|async|await|public|private|protected|internal|fileprivate|open|static|final|override|fn|pub|impl|mod|use|package|using|namespace|template|typedef|void|int|float|double|bool|char|auto|echo|local|function|SELECT|INSERT|UPDATE|DELETE|CREATE|ALTER|DROP|WITH|FROM|WHERE|JOIN|GROUP\s+BY|ORDER\s+BY)\b"#,
        options: []
    )

    private static let preprocessorOrShebangRegex = try! NSRegularExpression(
        pattern: #"^(?:#!/|#(?:include|define|ifdef|ifndef|endif|pragma|import)\b|@[A-Za-z_]\w*)"#,
        options: []
    )

    private static let callOrMemberRegex = try! NSRegularExpression(
        pattern: #"(?:\b[A-Za-z_]\w*\.[A-Za-z_]\w*(?:\s*\(|\b)|\b[A-Za-z_]\w*\([^)\n]*\)|[A-Za-z_]\w*\[[^\]\n]+\])"#,
        options: []
    )

    private static let operatorRegex = try! NSRegularExpression(
        pattern: #"(?:===|!==|==|!=|<=|>=|=>|->|:=|\+=|-=|\*=|/=|&&|\|\||::|\s=\s)"#,
        options: []
    )

    private static let jsonOrKeyValueRegex = try! NSRegularExpression(
        pattern: #"^"[^"\n]+"\s*:\s*\S"#,
        options: []
    )

    private static let htmlOrXmlTagRegex = try! NSRegularExpression(
        pattern: #"^</?[A-Za-z][A-Za-z0-9-]*(?:\s+[^>\n]*)?/?>\s*$"#,
        options: []
    )

    private static let markdownProseLineRegex = try! NSRegularExpression(
        pattern: #"^(?:#{1,6}\s+\S|>\s|[-*+]\s+\S|\d+\.\s+\S|\|.*\|)"#,
        options: []
    )

    /// Decides whether a Markdown fenced code block (` ```lang\n...\n``` `) should be explained as code.
    static func shouldExplainFence(language: String, body: String) -> Bool {
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBody.isEmpty else { return false }

        let normalizedLang = language
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if plainTextFenceLanguages.contains(normalizedLang) {
            return false
        }
        if !normalizedLang.isEmpty, knownCodeFenceLanguages.contains(normalizedLang) {
            return true
        }
        return looksLikeCodeLines(trimmedBody, requireMultipleLines: false)
    }

    /// Look for syntax, never execute input or compile user-supplied expressions.
    static func syntaxHint(_ text: String) -> String? {
        func matches(_ pattern: String) -> Bool {
            text.range(of: pattern, options: .regularExpression) != nil
        }
        if text.contains("\n") {
            if matches(#"(?m)^(?:diff --git .+\n(?:[^\n]*\n){0,8})?--- [^\n]+\n\+\+\+ [^\n]+\n@@ -\d+(?:,\d+)? \+\d+(?:,\d+)? @@"#),
               text.hasPrefix("diff --git ") || text.hasPrefix("--- ") { return "diff" }
            let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            if lines.contains(where: { $0.range(of: #"(?i)^FROM\s+(?:--platform=\S+\s+)?\S+(?:\s+AS\s+\S+)?$"#, options: .regularExpression) != nil }),
               lines.contains(where: { $0.range(of: #"(?i)^(RUN|WORKDIR|COPY|CMD|ENTRYPOINT|EXPOSE|ENV|ADD)\s+\S"#, options: .regularExpression) != nil }),
               lines.allSatisfy({ $0.range(of: #"(?i)^(FROM|ARG|RUN|WORKDIR|COPY|CMD|ENTRYPOINT|EXPOSE|ENV|ADD|USER|LABEL|VOLUME|HEALTHCHECK|ONBUILD|STOPSIGNAL|SHELL|MAINTAINER)\s+"#, options: .regularExpression) != nil }) {
                return "dockerfile"
            }
            return nil
        }
        if (text.hasPrefix("^") && text.hasSuffix("$") || matches(#"^/.+/[gimsuy]*$"#)),
           matches(#"\[[^\]]+\]|\\[dwsDWS]|\(\?[=!<:]"#),
           matches(#"\{\d+(?:,\d*)?\}|[+*?]"#) { return "regex" }

        // Require executable shape plus shell evidence. Bare names, URLs and
        // ambiguous short pairs stay on the ordinary translation path.
        guard matches(#"^(?:\$\s+)?(?:sudo\s+)?(?:[./~\w-]+/)?[a-zA-Z_][\w.-]*[ \t]+\S"#),
              !matches(#"[。！？]|[.!?]\s+[A-Z]"#) else { return nil }
        let option = matches(#"\s--?[a-zA-Z][\w-]*(?:[=\s]|$)"#)
        let operand = matches(#"\s(?:\.{1,2}(?:/|\s)|[~/]|https?://|\$[\w{]|\S+\.[a-zA-Z0-9]{1,8}(?:\s|$)|\S+[~^]\d*)"#)
        let pipe = matches(#"\s(?:\|{1,2}|&&|>>?)\s*[/\w.$~-]+"#)
        let tool = matches(#"^(?:\$\s+)?(?:sudo\s+)?(?:[./~\w-]+/)?(?:git|hg|svn|rm|mv|cp|chmod|chown|sed|awk|grep|find|tar|curl|wget|rsync|docker|kubectl|npm|pnpm|yarn|pip|brew|python\d*|bash|sh|zsh|ls|cat|echo|printf|dd|truncate)\s"#)
        if (tool && (option || operand || pipe)) || (option && (pipe || operand) && matches(#"^(?:[./~\w-]+/)?[a-z_][\w.-]*\s+--?\w"#)) {
            return "shell"
        }
        return nil
    }

    /// Conservative check for an unfenced selection (must be called BEFORE `SmartPurify`).

    static func isStandaloneCode(_ text: String) -> Bool {
        let normalized = SmartPurify.normalizeNewlines(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        // Selections containing explicit Markdown fences are handled by the fence pipeline.
        if normalized.range(of: #"(?m)^[ \t]{0,3}(`{3,}|~{3,})"#, options: .regularExpression) != nil {
            return false
        }
        return syntaxHint(normalized) != nil || looksLikeCodeLines(normalized, requireMultipleLines: true)
    }

    /// Splits a fenced block (` ```lang\nbody\n``` `) into its language header and inner body.
    static func parseFence(_ fenceText: String) -> (language: String, body: String)? {
        let lines = SmartPurify.normalizeNewlines(fenceText)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        guard let opening = lines.first else { return nil }
        let trimmedOpen = opening.trimmingCharacters(in: .whitespaces)
        guard let markerChar = trimmedOpen.first, markerChar == "`" || markerChar == "~" else {
            return nil
        }
        let marker = String(trimmedOpen.prefix(while: { $0 == markerChar }))
        guard marker.count >= 3 else { return nil }
        let language = String(trimmedOpen.dropFirst(marker.count))
            .trimmingCharacters(in: .whitespaces)

        var bodyLines = Array(lines.dropFirst())
        if let last = bodyLines.last,
           last.trimmingCharacters(in: .whitespaces).hasPrefix(marker),
           last.trimmingCharacters(in: .whitespaces).allSatisfy({ $0 == markerChar }) {
            bodyLines.removeLast()
        }
        return (language, bodyLines.joined(separator: "\n"))
    }

    // MARK: - Internals

    private static func looksLikeCodeLines(_ text: String, requireMultipleLines: Bool) -> Bool {
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let nonEmpty = rawLines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

        if requireMultipleLines {
            guard nonEmpty.count >= 2 else { return false }
        } else {
            guard !nonEmpty.isEmpty else { return false }
        }

        // Reject pure protected literals (URLs, paths, emails, versions, hashes) on every line.
        if nonEmpty.allSatisfy({ TranslationValidator.isProtectedLiteral($0.trimmingCharacters(in: .whitespaces)) }) {
            return false
        }

        var strongSyntaxLines = 0
        var commentLines = 0
        var indentedLines = 0
        var proseLines = 0
        var markdownStructureLines = 0

        for line in nonEmpty {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("  ") || line.hasPrefix("\t") {
                indentedLines += 1
            }
            if isCommentLine(trimmed) {
                commentLines += 1
                continue
            }
            if requireMultipleLines && matches(markdownProseLineRegex, in: trimmed) && !isPreprocessorOrShebang(trimmed) {
                markdownStructureLines += 1
            }
            let hasStrongSyntax = hasStrongCodeSyntax(trimmed)
            if hasStrongSyntax {
                strongSyntaxLines += 1
            } else if looksLikeProseLine(trimmed) {
                proseLines += 1
            }
        }

        if requireMultipleLines && markdownStructureLines > 0 && strongSyntaxLines <= markdownStructureLines {
            return false
        }

        let codeCandidateLines = nonEmpty.count - commentLines
        guard codeCandidateLines > 0 else { return false }

        if requireMultipleLines {
            guard strongSyntaxLines >= 2 else { return false }
            let syntaxRatio = Double(strongSyntaxLines) / Double(codeCandidateLines)
            let proseRatio = Double(proseLines) / Double(codeCandidateLines)
            if proseRatio >= 0.45 { return false }
            // Accept when >= 50% of non-comment lines have strong syntax, or >= 40% with indentation/brace structure.
            if syntaxRatio >= 0.5 { return true }
            if syntaxRatio >= 0.4 && indentedLines >= 1 { return true }
            return false
        } else {
            // Inside an untagged ``` fence: single-line strong code (e.g. `func foo() { return 1 }`) is allowed,
            // while ordinary prose sentences inside an untagged fence stay translated as text.
            if nonEmpty.count == 1 {
                return strongSyntaxLines == 1 && !looksLikeProseLine(nonEmpty[0].trimmingCharacters(in: .whitespaces))
            }
            let syntaxRatio = Double(strongSyntaxLines) / Double(codeCandidateLines)
            let proseRatio = Double(proseLines) / Double(codeCandidateLines)
            return strongSyntaxLines >= 1 && syntaxRatio >= 0.45 && proseRatio < 0.5
        }
    }

    private static func isCommentLine(_ trimmed: String) -> Bool {
        trimmed.hasPrefix("//") || trimmed.hasPrefix("/*") || trimmed.hasPrefix("*/")
            || (trimmed.hasPrefix("* ") && trimmed.count > 2)
            || trimmed.hasPrefix("-- ")
    }

    private static func isPreprocessorOrShebang(_ trimmed: String) -> Bool {
        matches(preprocessorOrShebangRegex, in: trimmed)
    }

    private static func hasStrongCodeSyntax(_ trimmed: String) -> Bool {
        if trimmed == "{" || trimmed == "}" || trimmed == "};" || trimmed == "});" || trimmed == "}," || trimmed == ");" || trimmed == "]" || trimmed == "]," {
            return true
        }
        if isPreprocessorOrShebang(trimmed) {
            return true
        }
        if matches(jsonOrKeyValueRegex, in: trimmed) || matches(htmlOrXmlTagRegex, in: trimmed) {
            return true
        }

        var score = 0
        if matches(keywordPrefixRegex, in: trimmed) { score += 2 }
        if matches(operatorRegex, in: trimmed) { score += 2 }
        if matches(callOrMemberRegex, in: trimmed) { score += 1 }
        if trimmed.hasSuffix("{") || trimmed.hasSuffix(";") || trimmed.hasSuffix("=>") || trimmed.hasSuffix("->") {
            score += 2
        }
        if trimmed.hasSuffix(":") && matches(keywordPrefixRegex, in: trimmed) {
            score += 2
        }
        if trimmed.contains("{") && trimmed.contains("}") {
            score += 1
        }

        // Guard against a long natural-language sentence that merely mentions one function call like `fetchUser()`.
        if score < 2 && looksLikeProseLine(trimmed) {
            return false
        }
        return score >= 2
    }

    private static func looksLikeProseLine(_ trimmed: String) -> Bool {
        // Presence of CJK outside string quotes strongly indicates prose rather than code syntax.
        if TranslationValidator.containsHan(trimmed), !trimmed.contains("\""), !trimmed.contains("'") {
            return true
        }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard words.count >= 5 else { return false }
        let plainWords = words.filter { word in
            let cleaned = word.trimmingCharacters(in: CharacterSet(charactersIn: ",.!?;:\"'()"))
            return cleaned.count >= 2 && cleaned.allSatisfy { $0.isLetter && $0.isASCII }
        }
        return Double(plainWords.count) / Double(words.count) >= 0.7
    }

    private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }
}
