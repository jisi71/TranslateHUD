import Foundation
import NaturalLanguage

/// 翻译输出 sanity check：探测「模型偷懒回吐原文」「拒绝翻译」「代码块包裹」等异常。
enum TranslationValidator {

    enum Failure: Equatable, Sendable {
        case emptyOutput
        case lineStructureChanged
        case echoedInput        // 输出与输入完全相同，且原文不是目标语言 → 模型没翻译
        case refusalDetected    // 输出含「I cannot translate / 抱歉无法...」之类拒绝词
        case codeFenceWrapped   // 整段被 ``` 包裹（应当只有内层译文）
        case underTranslated    // 部分翻译：bare identifier 没翻译（snake_case 或长 ASCII 单词大量保留）
        case missingTargetLanguageContent // 短拉丁名字只返回原文，没有任何目标语言信息

        var explanation: String {
            switch self {
            case .emptyOutput: return "译文为空"
            case .lineStructureChanged: return "译文的换行结构无法对应"
            case .echoedInput: return "模型返回了未翻译的原文"
            case .refusalDetected: return "模型拒绝翻译"
            case .codeFenceWrapped: return "模型额外包裹了代码围栏"
            case .underTranslated: return "多数需要翻译的词仍被保留"
            case .missingTargetLanguageContent: return "译文缺少目标语言内容"
            }
        }
    }

    /// Numeric metadata only, emitted solely to an explicit per-call observer.
    struct Observation: Codable {
        struct Event: Codable {
            let phase: String
            let outcome: String
            var total: Int? = nil
            var unresolved: Int? = nil
            var unitOrdinal: Int? = nil
            var unitUTF16: Int? = nil
            var result: Bool? = nil
            var targetScriptCount: Int? = nil
            var targetDensity: Double? = nil
        }
        var events: [Event] = []
        var failures: [String] = []
    }

    /// 单条文本验证。
    static func validate(input: String, output: String, target: TargetLanguage,
                         observe: ((Observation) throws -> Void)? = nil) -> [Failure] {
        var failures: [Failure] = []
        var observation = Observation()
        let record: ((Observation.Event) throws -> Void)?
        if observe != nil {
            record = { event in observation.events.append(event) }
        } else {
            record = nil
        }
        defer {
            observation.failures = failures.map { String(describing: $0) }
            try? observe?(observation)
        }

        let trimmedIn  = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOut = output.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmedIn.isEmpty, trimmedOut.isEmpty {
            failures = [.emptyOutput]
            observation.events.append(.init(phase: "whole/local", outcome: "notReached_emptyOutput"))
            return failures
        }

        if isEcho(input: trimmedIn, output: trimmedOut, target: target) {
            failures.append(.echoedInput)
        }
        if isRefusal(output: trimmedOut), !isRefusal(output: trimmedIn) {
            failures.append(.refusalDetected)
        }
        if trimmedOut.hasPrefix("```") && trimmedOut.hasSuffix("```") && trimmedOut.count > 6,
           !trimmedIn.hasPrefix("```") {
            failures.append(.codeFenceWrapped)
        }
        let whole = isUnderTranslated(input: trimmedIn, output: trimmedOut, target: target, observe: record)
        // Keep the original OR short-circuit: never invent a local result not reached.
        let local: Bool?
        if whole {
            local = nil
            if observe != nil { observation.events.append(.init(phase: "local", outcome: "notReached_wholeTrue")) }
        } else {
            local = hasUntranslatedProseUnit(input: trimmedIn, output: trimmedOut, target: target, observe: record)
            if observe != nil { observation.events.append(.init(phase: "local", outcome: "completed", result: local)) }
        }
        if whole || local == true {
            failures.append(.underTranslated)
        }
        if isMissingTargetLanguageContent(input: trimmedIn, output: trimmedOut, target: target) {
            failures.append(.missingTargetLanguageContent)
        }

        return failures
    }

    /// 独立校验「代码作用说明」输出：允许说明中自然引用原代码里的英文标识符，
    /// 不要求行数对齐，但仍严格拦截空输出、原样回吐代码、拒绝回答、代码围栏包裹或缺少目标语言文字。
    static func validateCodeExplanation(
        input: String,
        output: String,
        target: TargetLanguage
    ) -> [Failure] {
        let trimmedIn = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOut = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedIn.isEmpty, trimmedOut.isEmpty {
            return [.emptyOutput]
        }

        var failures: [Failure] = []
        let normalizedIn = trimmedIn.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let normalizedOut = trimmedOut.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        if !normalizedIn.isEmpty, normalizedIn == normalizedOut {
            failures.append(.echoedInput)
        }
        if isRefusal(output: trimmedOut), !isRefusal(output: trimmedIn) {
            failures.append(.refusalDetected)
        }
        if trimmedOut.hasPrefix("```") && trimmedOut.hasSuffix("```") && trimmedOut.count > 6 {
            failures.append(.codeFenceWrapped)
        }
        let nonLatinTargets: Set<TargetLanguage> = [.chinese, .japanese, .korean, .russian, .arabic]
        if nonLatinTargets.contains(target) {
            let script = targetScriptCount(in: trimmedOut, target: target)
            if script < 2 {
                failures.append(.missingTargetLanguageContent)
            }
        }
        return failures
    }

    /// 「翻了一半」：大量像普通英文词的片段原样留在译文里，而且几乎没有目标语言。
    /// 不靠词表。不算进去的：围栏代码（``` / ~~~）、行内代码（`…`）、Markdown 结构占位符
    /// （⟦MD:fence|icode|link|table|bound|pipe:N⟧）、邮箱、网址、路径、版本号、文件名、
    /// 驼峰/蛇形代码标识符，以及无序字母串、密码类随机串。
    /// 「原名（中文）」、「中文（原名）」或「原名 - 一句目标语介绍」算这个名字已经翻译。
    /// 介绍格式只认名字本身（整段就是这个名字，或名字紧挨着介绍），不放过整段没译的散文。
    /// 原文里已经有汉字时，零星英文词不再单独凑成「翻了一半」。
    static func isUnderTranslated(input: String, output: String, target: TargetLanguage,
                                  observe: ((Observation.Event) throws -> Void)? = nil) -> Bool {
        var measuredScript: Int? = nil
        var measuredDensity: Double? = nil
        func finish(_ result: Bool, _ reason: String, _ counts: (unresolved: Int, total: Int)? = nil) -> Bool {
            try? observe?(.init(phase: "whole", outcome: reason, total: counts?.total, unresolved: counts?.unresolved,
                               result: result, targetScriptCount: measuredScript, targetDensity: measuredDensity))
            return result
        }
        let nonLatinTargets: Set<TargetLanguage> = [.chinese, .japanese, .korean, .russian, .arabic]
        guard nonLatinTargets.contains(target) else { return finish(false, "targetUnsupported") }
        guard !isProtectedLiteral(input) else { return finish(false, "wholeInputProtected") }

        let counts = unresolvedOrdinaryWords(input: input, output: output, target: target)
        // 已是中文的句子里夹一两个专名，不当作整段没翻。
        // 原文没有目标文字时，代码名已经被剔除，剩下的普通词即使只有一个也算没译。
        let minimumTokens = containsHan(input) ? 3 : 1
        guard counts.total >= minimumTokens else { return finish(false, "insufficientTokens", counts) }
        guard Double(counts.unresolved) / Double(counts.total) >= 0.7 else { return finish(false, "belowUnresolvedFraction", counts) }
        // 主体已经是目标语言时，不把这轮判成没翻。要抓的是普通词大多没动、几乎没有中文。
        let script = targetScriptCount(in: output, target: target)
        let density = Double(script) / Double(max(output.count, 1))
        measuredScript = script
        measuredDensity = density
        if script >= 12 && density >= 0.34 { return finish(false, "targetDensitySufficient", counts) }
        return finish(true, "underTranslated", counts)
    }

    /// 质量检查偏严时，是否仍把这段译文留给用户看。
    /// 空译文、整段回吐原文、明确拒绝翻译不保留。
    /// 大量普通英文词还在、中文很少的草稿也不保留。
    static func shouldPreserveReadableOutput(input: String, output: String, target: TargetLanguage) -> Bool {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let failures = validate(input: input, output: trimmed, target: target)
        if failures.contains(.emptyOutput) || failures.contains(.echoedInput) || failures.contains(.refusalDetected) {
            return false
        }
        if hasUntranslatedProseUnit(input: input, output: trimmed, target: target) { return false }
        if failures.isEmpty { return true }
        guard targetScriptCount(in: trimmed, target: target) >= 8 else { return false }
        if isNearVerbatim(input: input, output: trimmed, target: target) { return false }
        let counts = unresolvedOrdinaryWords(input: input, output: trimmed, target: target)
        if counts.total >= 2, Double(counts.unresolved) / Double(counts.total) >= 0.5 { return false }
        return true
    }

    /// 两轮都只有软失败时，留下目标语言更多的那一轮。
    static func preferredReadableOutput(
        current: String?,
        candidate: String,
        input: String,
        target: TargetLanguage
    ) -> String? {
        guard shouldPreserveReadableOutput(input: input, output: candidate, target: target) else { return current }
        guard let current else { return candidate }
        if readableScore(input: input, output: candidate, target: target)
            > readableScore(input: input, output: current, target: target) {
            return candidate
        }
        return current
    }

    static func readableScore(input: String, output: String, target: TargetLanguage) -> Int {
        let script = targetScriptCount(in: output, target: target)
        return script * 1000 + output.count
    }

    /// 批量级别的「翻了一半」检测：把仍不是目标语言的格子拼成一段再判。
    /// 用途：截图 OCR 把普通英文切成多行，每行单独看不够，合起来能看出大部分词没译。
    /// 原文和译文都已经有汉字的格子不参加拼接。否则「在 LOLLIPOP 里的例子」
    /// 「L2 组件 Component」和代码名格子各自都通过，拼在一起却会被 Modal / Page 这类词判成整表漏译。
    static func isBatchUnderTranslated(originals: [String], translations: [String], target: TargetLanguage) -> Bool {
        let nonLatinTargets: Set<TargetLanguage> = [.chinese, .japanese, .korean, .russian, .arabic]
        guard nonLatinTargets.contains(target), !originals.isEmpty, originals.count == translations.count else { return false }
        var inputs: [String] = []
        var outputs: [String] = []
        for (input, output) in zip(originals, translations) {
            if target == .chinese, containsHan(input), containsHan(output) { continue }
            if target == .chinese, input == output, TranslationLexicon.shared.exact(input)?.role == .brand { continue }
            inputs.append(input)
            outputs.append(output)
        }
        guard !inputs.isEmpty else { return false }
        return isUnderTranslated(input: inputs.joined(separator: "\n"), output: outputs.joined(separator: "\n"), target: target)
    }

    private static let englishTableBrands: Set<String> = ["icloud", "onedrive"]

    static func isKnownEnglishTableBrand(_ text: String) -> Bool {
        englishTableBrands.contains(text.lowercased())
    }

    /// Short Chinese table cells need a check even when the generic echo threshold is not met.
    static func isUntranslatedHanTableCell(input: String, output: String) -> Bool {
        guard !isProtectedLiteral(input) else { return false }
        let original = maskingLexicalProtection(input)
        let translated = maskingLexicalProtection(output)
        guard containsHan(original), containsHan(translated) else { return false }

        // A changed number or unit alone does not translate the surrounding words.
        func withoutNumbers(_ text: String) -> String {
            text.replacingOccurrences(
                of: #"\d+(?:[.,]\d+)?[ \t]*[a-zA-Z]{0,5}"#,
                with: " ", options: .regularExpression
            )
        }
        func comparable(_ text: String) -> String {
            String(String.UnicodeScalarView(text.unicodeScalars.filter(CharacterSet.alphanumerics.contains))).lowercased()
        }
        let source = withoutNumbers(original)
        let result = withoutNumbers(translated)
        let units: Set<String> = ["kb", "mb", "gb", "tb", "pb", "hz", "khz", "mhz", "ghz",
                                  "mm", "cm", "km", "kg", "mg", "ms", "kbps", "mbps", "gbps"]
        let hasEnglishWord = source.split { character in
            !character.unicodeScalars.allSatisfy { (65...90).contains($0.value) || (97...122).contains($0.value) }
        }.contains { word in
            let name = word.lowercased()
            return !englishTableBrands.contains(name) && !units.contains(name)
        }
        if !hasEnglishWord, comparable(source) == comparable(result) { return true }
        return !translated.unicodeScalars.contains { (65...90).contains($0.value) || (97...122).contains($0.value) }
    }

    /// 抽取输入里的「英文 identifier 候选」：长度 ≥4 的连续 [a-zA-Z_] 串。
    /// 去重，只看 unique tokens。围栏/行内代码、MD 占位符与 protectedSpans 内的内容先抹掉。
    private static func extractIdentifierTokens(from text: String) -> Set<String> {
        var tokens = Set<String>()
        var current = ""
        let lexicalText = maskingLexicalProtection(text)
        for ch in lexicalText {
            if ch.isLetter && ch.isASCII || ch == "_" {
                current.append(ch)
            } else {
                if current.count >= 4 { tokens.insert(current) }
                current = ""
            }
        }
        if current.count >= 4 { tokens.insert(current) }
        return tokens
    }

    // 邮箱、网址、路径、日期、版本号、工业标准号、带常见后缀的文件名可以原样留下，不拿来衡量译文质量。
    private static let protectedSpans = try! NSRegularExpression(
        pattern: #"https?://[^\s<>"']+|[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}|(?:^|\s)(?:~/|/)[^\s]+|[A-Za-z]:\\[^\s]+|(?:^|\s)(?:[\w.-]+/){2,}[\w.-]+|(?:^|\s)[\w.-]+/[\w.-]+\.[A-Za-z0-9]{1,8}|\b\d{4}[-/]\d{1,2}[-/]\d{1,2}\b|\bv?\d+(?:\.\d+){1,}(?:[-+][0-9A-Za-z.]+)?\b|\b(?:ISO|DIN|EN|IEC|ASTM|ANSI|IEEE|GB(?:/T)?)\s+\d+(?:[-.:]\d+)*\b|\b[A-Za-z0-9_-]+\.(?:tsx?|jsx?|mjs|cjs|py|swift|json|ya?ml|log|md|html?|css|scss|env|sh|go|rs|java|kt|rb|php|sql|xml|toml|ini|csv|txt|png|jpe?g|webp|svg|pdf|zip|dmg|app)\b"#,
        options: [.caseInsensitive]
    )

    /// 抹掉围栏代码、行内代码、Markdown 结构占位符，再抹邮箱/网址/路径/版本号。
    /// underTranslated 抽/搜 token 与 isEcho 判回吐共用，避免「故意保留的代码/链接」被当成没译或整段回吐。
    private static func maskingLexicalProtection(_ text: String) -> String {
        var work = text
        // 成对围栏 ``` / ~~~（含语言标签）
        work = replaceMatchesWithSpaces(
            in: work,
            pattern: #"(?m)^(```|~~~)[^\n]*\n.*?^\1[ \t]*$"#,
            options: [.dotMatchesLineSeparators]
        )
        // 未闭合围栏到文末
        work = replaceMatchesWithSpaces(
            in: work,
            pattern: #"(?m)^(```|~~~)[^\n]*\n.*\z"#,
            options: [.dotMatchesLineSeparators]
        )
        // 行内代码 `…`
        work = replaceMatchesWithSpaces(in: work, pattern: #"`[^`\n]+`"#)
        // MarkdownStructureGuard 占位（还原前/还原后都不应当未翻译词）
        work = replaceMatchesWithSpaces(
            in: work,
            pattern: #"⟦MD:(fence|icode|link|table|bound|pipe):\d+⟧"#
        )
        // Mask Markdown destinations separately so a URL cannot consume the closing
        // delimiter (or its title); the label remains available to local prose QC.
        if let links = try? NSRegularExpression(pattern: #"(!?\[[^\]\n]*\])\([^\n)]*\)"#) {
            work = links.stringByReplacingMatches(in: work,
                range: NSRange(work.startIndex..<work.endIndex, in: work), withTemplate: "$1( )")
        }
        let range = NSRange(work.startIndex..<work.endIndex, in: work)
        return protectedSpans.stringByReplacingMatches(in: work, range: range, withTemplate: " ")
    }

    /// Companion inspection for explicit local replay only; uses the same mask helper.
    /// Not evidence that a short-circuited decision stage was reached.
    static func lexicalMaskForLocalReplay(_ text: String) -> String { maskingLexicalProtection(text) }

    /// Check local prose before whole-document language/density can hide an unchanged
    /// heading or link label. Reuse lexical protection; code and destinations never count.
    /// Two ordinary words (or Han text for English) avoid treating isolated brands as prose.
    static func hasUntranslatedProseUnit(input: String, output: String, target: TargetLanguage,
                                         observe: ((Observation.Event) throws -> Void)? = nil) -> Bool {
        // Classify units after masking destinations. A complete Markdown link can
        // look like a standalone path to isProtectedLiteral because it contains '/'.
        guard target == .chinese || target == .english else { return false }
        let source = maskingLexicalProtection(input)
        let result = maskingResolvedSpans(maskingLexicalProtection(output), target: target)
        var units = source.components(separatedBy: .newlines).map {
            $0.replacingOccurrences(of: #"^[ \t]*(?:#{1,6}[ \t]+|>[ \t]*|[-*+][ \t]+|\d+\.[ \t]+)"#,
                                   with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Destination masking leaves brackets intact; ordinary labels/alt text remain prose.
        if let regex = try? NSRegularExpression(pattern: #"!?\[([^\]\n]+)\]\([^\n)]*\)"#) {
            let ns = source as NSString
            units += regex.matches(in: source, range: NSRange(location: 0, length: ns.length)).map {
                ns.substring(with: $0.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return units.enumerated().contains { ordinal, unit in
            func finish(_ value: Bool, _ reason: String, _ counts: (unresolved: Int, total: Int)? = nil) -> Bool {
                try? observe?(.init(phase: "localUnit", outcome: reason, total: counts?.total,
                                   unresolved: counts?.unresolved, unitOrdinal: ordinal, unitUTF16: unit.utf16.count, result: value))
                return value
            }
            guard !unit.isEmpty else { return finish(false, "emptyUnit") }
            guard !isProtectedLiteral(unit) else { return finish(false, "protectedUnit") }
            guard result.contains(unit) else { return finish(false, "unitNotRetainedVerbatim") }
            if target == .english { return finish(containsHan(unit), "englishTargetHanCheck") }
            guard !containsHan(unit) else { return finish(false, "unitHasHan") }
            let counts = unresolvedOrdinaryWords(input: unit, output: result, target: target)
            return finish(counts.total >= 2 && counts.unresolved == counts.total, "ordinaryTokenCheck", counts)
        }
    }

    private static func replaceMatchesWithSpaces(
        in text: String,
        pattern: String,
        options: NSRegularExpression.Options = []
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return text
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var result = text
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            // NSRange.length 是 UTF-16；用 Swift Character 数会错位。这里用空格覆盖匹配段即可。
            let spaceCount = result[range].count
            result.replaceSubrange(range, with: String(repeating: " ", count: max(spaceCount, 1)))
        }
        return result
    }

    private static func unresolvedOrdinaryWords(
        input: String,
        output: String,
        target: TargetLanguage
    ) -> (unresolved: Int, total: Int) {
        let tokens = extractIdentifierTokens(from: input).filter { !isOpaqueSecret($0) && !isRetainedCodeToken($0) }
        // 整段就是一个名字，而且译文是「原名 - 一句介绍」时，名字里的每个词都算已经交代过。
        if isStandaloneNameIntroduction(input: input, output: output, target: target) {
            return (0, tokens.count)
        }
        guard !tokens.isEmpty else { return (0, 0) }
        // 输出侧同样先抹代码/占位/URL 等，再抹「中文（原名）」括注，再查 identifier 是否仍在正文。
        let searchable = maskingResolvedSpans(maskingLexicalProtection(output), target: target)
        var unresolved = 0
        for token in tokens {
            if hasLocalizedGloss(token, in: output, target: target) { continue }
            if containsIdentifier(token, in: searchable) { unresolved += 1 }
        }
        return (unresolved, tokens.count)
    }

    /// 无序字母串、密码类随机串。外形像普通英文词的不算。
    private static func isOpaqueSecret(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return false }
        guard trimmed.count >= 4 else { return false }
        if isWordIdentifier(trimmed) { return false }

        let runs = letterRuns(in: trimmed).filter { $0.count >= 4 }
        if runs.contains(where: { isWordIdentifier($0) }) { return false }

        let hasUpper = trimmed.contains { $0.isASCII && $0.isUppercase }
        let hasLower = trimmed.contains { $0.isASCII && $0.isLowercase }
        let hasDigit = trimmed.contains(where: \.isNumber)
        let mixedCase = hasUpper && hasLower
        let lettersAndDigits = (hasUpper || hasLower) && hasDigit
        let vowelless = !hasVowel(trimmed) && trimmed.count >= 6
        return mixedCase || lettersAndDigits || vowelless
    }

    /// 外形像普通词，所以不能当成随机密码。代码标识符是否允许原样留下，另见 isRetainedCodeToken。
    private static func isWordIdentifier(_ token: String) -> Bool {
        if isOrdinaryWord(token) { return true }
        if token.contains("_") {
            let parts = token.split(separator: "_").map(String.init).filter { $0.count >= 4 }
            return !parts.isEmpty && parts.allSatisfy(isOrdinaryWord)
        }
        let parts = camelParts(token)
        if parts.count >= 2 {
            let meaningful = parts.filter { $0.count >= 4 || ($0.count >= 2 && $0.allSatisfy(\.isUppercase)) }
            return !meaningful.isEmpty && meaningful.allSatisfy { part in
                isOrdinaryWord(part) || (part.count <= 6 && part.allSatisfy(\.isUppercase))
            }
        }
        return isOrdinaryWord(token)
    }

    private static func isOrdinaryWord(_ token: String) -> Bool {
        guard token.count >= 4, token.allSatisfy({ $0.isLetter && $0.isASCII }) else { return false }
        let isAllUpper = token.allSatisfy(\.isUppercase)
        let isAllLower = token.allSatisfy(\.isLowercase)
        let isCapitalized = token.first?.isUppercase == true && token.dropFirst().allSatisfy(\.isLowercase)
        guard isAllUpper || isAllLower || isCapitalized else { return false }
        if isAllUpper && token.count <= 6 { return true }
        return hasVowel(token)
    }

    private static func camelParts(_ token: String) -> [String] {
        var parts: [String] = []
        var current = ""
        for character in token where character.isLetter {
            if character.isUppercase, !current.isEmpty {
                parts.append(current)
                current = String(character)
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// 代码标识符外形，不使用词表。
    /// 要有真正的驼峰边界（小写字母后面又出现大写），并且整词够长，或能拆出两段不少于 4 个字母的部分。
    /// 蛇形要至少两段，且有一段不少于 4 个字母。连字符标识符同样处理。
    /// `PageHeader`、`useAudioCapture`、`assistantStore`、`detect_identity_confirm`、`archive-assistant` 算。
    /// 短品牌或单个普通词不算：`OpenAI`、`iPhone`、`GitHub`、`Component`、`LOLLIPOP`、`password`、`Error`。
    private static func isRetainedCodeToken(_ token: String) -> Bool {
        if token.contains("_") || token.contains("-") {
            let parts = token.split { $0 == "_" || $0 == "-" }.map(String.init).filter { !$0.isEmpty }
            guard parts.count >= 2, parts.contains(where: { $0.count >= 4 }) else { return false }
            return parts.allSatisfy { part in
                part.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
            }
        }
        guard token.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else { return false }
        var sawLower = false
        var sawBoundary = false
        for character in token {
            if character.isUppercase && sawLower { sawBoundary = true }
            if character.isLowercase { sawLower = true }
        }
        guard sawBoundary else { return false }
        if token.count >= 8 { return true }
        let parts = camelParts(token)
        guard token.count >= 6, parts.count >= 2, parts.contains(where: { $0.count >= 4 }) else { return false }
        // 末尾或开头只有一两个字母时，更像 OpenAI / MacOS / iPhone，不像 PageHeader / onClick。
        if let last = parts.last, last.count <= 2 { return false }
        if let first = parts.first, first.count <= 1 { return false }
        return true
    }

    /// 跟在代码标识符旁边、本身不像一句小写散文的短标签。`Modal`、`Toast`、`HTTP` 算，`password` 不算。
    private static func isShortIdentifierCompanion(_ token: String) -> Bool {
        guard (2...12).contains(token.count), token.allSatisfy(\.isLetter) else { return false }
        if token.allSatisfy(\.isLowercase) { return false }
        if token.allSatisfy(\.isUppercase) { return true }
        return token.first?.isUppercase == true && token.dropFirst().allSatisfy(\.isLowercase)
    }

    /// 整段只有代码标识符、已被保护规则抹掉的文件名/路径，以及紧挨着的短标签。
    /// `PageHeader MessageInput ChatBubble Modal Toast` 算故意保留。
    /// `invalid password or missing credentials` 里是小写普通词，必须继续翻译。
    static func isOnlyRetainedIdentifierText(_ text: String) -> Bool {
        guard !text.isEmpty, !containsHan(text) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let stripped = protectedSpans.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
        var token = ""
        var sawCode = false
        var rejected = false
        func flush() {
            let piece = token
            token = ""
            guard !piece.isEmpty, piece.contains(where: \.isLetter) else { return }
            if isRetainedCodeToken(piece) || isOpaqueSecret(piece) {
                sawCode = true
                return
            }
            if isShortIdentifierCompanion(piece) { return }
            rejected = true
        }
        for character in stripped {
            if character.isLetter || character.isNumber || character == "_" || character == "-" {
                token.append(character)
            } else {
                flush()
            }
        }
        flush()
        return sawCode && !rejected
    }

    private static func letterRuns(in text: String) -> [String] {
        var runs: [String] = []
        var current = ""
        for character in text {
            if character.isLetter && character.isASCII {
                current.append(character)
            } else if !current.isEmpty {
                runs.append(current)
                current = ""
            }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    private static func hasVowel(_ text: String) -> Bool {
        text.contains { "aeiouyAEIOUY".contains($0) }
    }

    private static func hasLocalizedGloss(_ token: String, in output: String, target: TargetLanguage) -> Bool {
        hasParentheticalGloss(token, in: output, target: target)
            || hasDashIntroduction(token, in: output, target: target)
    }

    private static func hasParentheticalGloss(_ token: String, in output: String, target: TargetLanguage) -> Bool {
        let pattern = NSRegularExpression.escapedPattern(for: token) + #"\s*[（(]([^）)]+)[）)]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(output.startIndex..<output.endIndex, in: output)
        return regex.matches(in: output, range: range).contains { match in
            guard let glossRange = Range(match.range(at: 1), in: output) else { return false }
            let gloss = String(output[glossRange])
            return target == .chinese ? containsHan(gloss) : isAlreadyInTarget(text: gloss, target: target)
        }
    }

    /// 整段选区（可带外层引号或标点）是一个名字，译文以这个名字开头，再用破折号接一句目标语介绍。
    /// 分隔符用 ` - `。也认紧贴的连字符、短破折号和长破折号，避免模型少打空格就被红条丢掉。
    private static func isStandaloneNameIntroduction(input: String, output: String, target: TargetLanguage) -> Bool {
        guard let core = standaloneNameCore(input) else { return false }
        let rendered = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let nameEnd = namePrefixEnd(core, in: rendered) else { return false }
        return dashIntroductionFollows(rendered, from: nameEnd, target: target, repeatedName: core)
    }

    /// 去掉外层引号和标点后，看起来像一个名字，而不是一句话。
    /// 单词不论大小写都算（`Stripe`、`iPhone`）。多个词必须是首字母大写或全大写，
    /// 中间可以有 of/the 这类虚词，这样 `Bank of America` 算名字，`please restart the service` 不算。
    private static func standaloneNameCore(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isNewline) else { return nil }
        let core = strippingEdgePunctuation(trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !core.isEmpty, !core.contains(where: { "?!？！;；。".contains($0) }) else { return nil }
        let words = core.split(whereSeparator: \.isWhitespace).map(String.init)
        guard (1...6).contains(words.count) else { return nil }
        let letterCount = core.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        guard letterCount >= 2 else { return nil }
        if isProtectedLiteral(core) || isOnlyRetainedIdentifierText(core) { return nil }
        if words.count == 1 {
            return isRetainedCodeToken(words[0]) ? nil : core
        }
        for word in words {
            let bare = strippingEdgePunctuation(word)
            guard !bare.isEmpty else { continue }
            if nameParticles.contains(bare.lowercased()) { continue }
            if !bare.contains(where: { $0.isASCII && $0.isUppercase }) { return nil }
        }
        return core
    }

    private static let nameParticles: Set<String> = [
        "of", "the", "and", "de", "da", "del", "van", "von", "di", "la", "le", "du", "bin", "al"
    ]

    private static func strippingEdgePunctuation(_ text: String) -> String {
        func isEdge(_ character: Character) -> Bool {
            character.unicodeScalars.allSatisfy { scalar in
                CharacterSet.punctuationCharacters.contains(scalar) || CharacterSet.symbols.contains(scalar)
            }
        }
        var core = text
        while let first = core.first, isEdge(first) { core.removeFirst() }
        while let last = core.last, isEdge(last) { core.removeLast() }
        return core
    }

    private static func namePrefixEnd(_ name: String, in text: String) -> String.Index? {
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character.isWhitespace || nameIntroClosers.contains(character) {
                index = text.index(after: index)
                continue
            }
            break
        }
        guard index < text.endIndex, text[index...].hasPrefix(name) else { return nil }
        let end = text.index(index, offsetBy: name.count)
        if end < text.endIndex, isIdentifierCharacter(text[end]) { return nil }
        return end
    }

    private static let nameIntroDashes: Set<Character> = ["-", "\u{2013}", "\u{2014}", "\u{2015}", "\u{2212}", "\u{FF0D}"]
    private static let nameIntroClosers: Set<Character> = [
        "\"", "“", "”", "„", "‟", "«", "»", "「", "」", "『", "』", "'", "‘", "’", "(", ")", "（", "）"
    ]

    private static func hasDashIntroduction(_ token: String, in output: String, target: TargetLanguage) -> Bool {
        var search = output.startIndex
        while let found = output.range(of: token, range: search..<output.endIndex) {
            let beforeOK = found.lowerBound == output.startIndex
                || !isIdentifierCharacter(output[output.index(before: found.lowerBound)])
            let afterOK = found.upperBound == output.endIndex
                || !isIdentifierCharacter(output[found.upperBound])
            if beforeOK && afterOK,
               dashIntroductionFollows(output, from: found.upperBound, target: target, repeatedName: token) {
                return true
            }
            search = found.upperBound
        }
        return false
    }

    /// 破折号后面要有一句目标语，至少 4 个目标文字，而且目标文字要比夹带的拉丁字母多。
    /// 名字可以在破折号后再出现一次（`Stripe - Stripe 是一家……`）。后面如果又接回大段英文，这句介绍仍然算数，其余英文词另计。
    private static func dashIntroductionFollows(
        _ text: String,
        from start: String.Index,
        target: TargetLanguage,
        repeatedName: String?
    ) -> Bool {
        let nonLatin: Set<TargetLanguage> = [.chinese, .japanese, .korean, .russian, .arabic]
        guard nonLatin.contains(target) else { return false }
        var index = start
        while index < text.endIndex {
            let character = text[index]
            if character.isWhitespace || nameIntroClosers.contains(character) {
                index = text.index(after: index)
                continue
            }
            break
        }
        guard index < text.endIndex, nameIntroDashes.contains(text[index]) else { return false }
        index = text.index(after: index)
        while index < text.endIndex, text[index].isWhitespace {
            index = text.index(after: index)
        }
        if let repeatedName, !repeatedName.isEmpty {
            index = skippingRepeatedName(repeatedName, in: text, from: index)
        }
        var script = 0
        var asciiLetters = 0
        var latinRun = 0
        var counted = 0
        while index < text.endIndex, counted < 80 {
            let character = text[index]
            if character.isNewline { break }
            if character.isASCII, character.isLetter {
                latinRun += 1
                if latinRun >= 4 {
                    // 连续 4 个拉丁字母算另一个英文词，不把它算进介绍。
                    asciiLetters = max(0, asciiLetters - 3)
                    break
                }
                asciiLetters += 1
            } else {
                latinRun = 0
                if isTargetScriptCharacter(character, target: target) { script += 1 }
            }
            index = text.index(after: index)
            counted += 1
        }
        return script >= 4 && script > asciiLetters
    }

    private static func skippingRepeatedName(_ name: String, in text: String, from index: String.Index) -> String.Index {
        guard text[index...].hasPrefix(name) else { return index }
        let end = text.index(index, offsetBy: name.count)
        if end < text.endIndex, isIdentifierCharacter(text[end]) { return index }
        var cursor = end
        while cursor < text.endIndex, text[cursor].isWhitespace { cursor = text.index(after: cursor) }
        return cursor
    }

    /// 抹掉「中文（原名）」和括注里的目标语言，避免把已经解释过的专名再算成没翻译。
    /// 代码实参如 `fn(anger_count)` 前面不是目标文字、括号里也没有目标文字，不会被抹掉。
    private static func maskingResolvedSpans(_ output: String, target: TargetLanguage) -> String {
        var chars = Array(output)
        var index = 0
        while index < chars.count {
            let opener = chars[index]
            let closer: Character
            if opener == "（" { closer = "）" }
            else if opener == "(" { closer = ")" }
            else { index += 1; continue }

            guard let end = chars[(index + 1)...].firstIndex(of: closer) else {
                index += 1
                continue
            }
            let precededByTarget = previousNonSpace(chars, before: index)
                .map { isTargetScriptCharacter($0, target: target) } ?? false
            let interiorHasTarget = chars[(index + 1)..<end].contains {
                isTargetScriptCharacter($0, target: target)
            }
            if precededByTarget || interiorHasTarget {
                for cursor in index...end { chars[cursor] = " " }
                index = end + 1
            } else {
                index += 1
            }
        }
        return String(chars)
    }

    private static func previousNonSpace(_ chars: [Character], before index: Int) -> Character? {
        var cursor = index - 1
        while cursor >= 0 {
            if !chars[cursor].isWhitespace { return chars[cursor] }
            cursor -= 1
        }
        return nil
    }

    /// 整词匹配，避免 `user` 撞上 `username` 这类更长的标识符。
    private static func containsIdentifier(_ token: String, in text: String) -> Bool {
        guard !token.isEmpty else { return false }
        var search = text.startIndex
        while let found = text.range(of: token, range: search..<text.endIndex) {
            let beforeOK = found.lowerBound == text.startIndex
                || !isIdentifierCharacter(text[text.index(before: found.lowerBound)])
            let afterOK = found.upperBound == text.endIndex
                || !isIdentifierCharacter(text[found.upperBound])
            if beforeOK && afterOK { return true }
            search = found.upperBound
        }
        return false
    }

    private static func isIdentifierCharacter(_ character: Character) -> Bool {
        character == "_" || (character.isLetter && character.isASCII)
    }

    /// 几乎把原文搬回来，只在前面加了几个字。这种不算可读译文。
    private static func isNearVerbatim(input: String, output: String, target: TargetLanguage) -> Bool {
        let source = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let rendered = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty, !rendered.isEmpty else { return false }

        let script = targetScriptCount(in: rendered, target: target)
        let density = Double(script) / Double(max(rendered.count, 1))
        // 先写出整段译文、再引用原文时，目标文字本身已经够读，不当作回吐。
        if script >= 12, density >= 0.22 { return false }

        if source.count >= 16, rendered.contains(source) {
            let added = rendered.count - source.count
            if added <= max(24, source.count / 3) { return true }
        }

        let tokens = extractIdentifierTokens(from: source).filter { !isOpaqueSecret($0) && !isRetainedCodeToken($0) }
        guard tokens.count >= 3 else { return false }
        let searchable = maskingLexicalProtection(rendered)
        let kept = tokens.filter { containsIdentifier($0, in: searchable) }.count
        let keptRatio = Double(kept) / Double(tokens.count)
        return keptRatio >= 0.85 && density < 0.28 && script < 12
    }

    private static func targetScriptCount(in text: String, target: TargetLanguage) -> Int {
        text.reduce(into: 0) { count, character in
            if isTargetScriptCharacter(character, target: target) { count += 1 }
        }
    }

    private static func isTargetScriptCharacter(_ character: Character, target: TargetLanguage) -> Bool {
        character.unicodeScalars.contains { isTargetScript($0, target: target) }
    }

    private static func isTargetScript(_ scalar: Unicode.Scalar, target: TargetLanguage) -> Bool {
        switch target {
        case .chinese:
            return isHanScalar(scalar)
        case .japanese:
            return isHanScalar(scalar) || (0x3040...0x30FF).contains(scalar.value)
        case .korean:
            return (0xAC00...0xD7AF).contains(scalar.value)
        case .russian:
            return (0x0400...0x04FF).contains(scalar.value)
        case .arabic:
            return (0x0600...0x06FF).contains(scalar.value)
        default:
            return false
        }
    }

    private static func isHanScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
            return true
        default:
            return false
        }
    }

    /// 早期 echo 探测（用于流式：边 stream 边判断，发现即可中断）。
    /// `accumulated` 是当前累积的输出，`fullInput` 是原文。
    /// 返回 true 表示已经累积了足够长的字符且都是原文前缀 → 大概率是 echo，应中断重试。
    static func looksLikeEarlyEcho(accumulated: String, fullInput: String, target: TargetLanguage) -> Bool {
        // 只在累积 30..120 字符这个早期窗口内检测，避免全文跑完才判断
        let n = accumulated.count
        guard n >= 30, n <= 120 else { return false }
        guard fullInput.count >= n else { return false }
        guard !isProtectedLiteral(fullInput) else { return false }
        guard !isProtectedLiteral(accumulated) else { return false }

        // accumulated 必须是 fullInput 的前缀
        guard fullInput.hasPrefix(accumulated) else { return false }

        // 原文如果本身就是目标语言，输出 == 输入是正确行为，不算 echo
        if isAlreadyInTarget(text: fullInput, target: target) { return false }

        return true
    }

    /// 中文目标下，短拉丁名字不允许只返回原文。品牌应写成「原名 - 一句中文介绍」，
    /// 已有中文译名的地名和名人应写成译名。两种合格译文里都至少有一个汉字。
    private static func isMissingTargetLanguageContent(
        input: String,
        output: String,
        target: TargetLanguage
    ) -> Bool {
        guard target == .chinese else { return false }
        guard input.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) && $0.isASCII }) else {
            return false
        }
        guard !containsHan(input), !isProtectedLiteral(input) else { return false }
        return !containsHan(output)
    }

    static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isHanScalar)
    }

    static func isProtectedLiteral(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if (lower.hasPrefix("http://") || lower.hasPrefix("https://")),
           !trimmed.contains(where: { $0.isWhitespace }) { return true }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") { return true }
        if !trimmed.contains(" "), trimmed.contains("@"), trimmed.contains(".") { return true }
        if matches(#"^v?\d+(\.\d+)+$"#, text: trimmed) { return true }
        if matches(#"^[A-Za-z]{2,3}[-_][A-Z]{2}$"#, text: trimmed) { return true }
        if trimmed.count >= 8, trimmed.allSatisfy({ $0.isHexDigit }) { return true }
        if isStandalonePath(trimmed) { return true }
        if isOpaqueSecret(trimmed) { return true }
        if isPureNumericExpression(trimmed) { return true }
        if isOnlyProtectedContent(trimmed) { return true }
        if isOnlyRetainedIdentifierText(trimmed) { return true }
        return false
    }

    /// 纯数字与乘号表达式（如 `20 x 10°`、`10 x 20 x 30`）：含数字，且唯一出现的字母仅为独立乘号 `x`/`X`。
    private static func isPureNumericExpression(_ text: String) -> Bool {
        guard text.contains(where: \.isNumber) else { return false }
        let delimiters = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(.symbols)
        let tokens = text.components(separatedBy: delimiters).filter { !$0.isEmpty }
        var sawLetter = false
        for token in tokens {
            let hasLetter = token.unicodeScalars.contains { CharacterSet.letters.contains($0) }
            if !hasLetter { continue }
            if token == "x" || token == "X" {
                sawLetter = true
                continue
            }
            return false
        }
        return sawLetter
    }

    /// 整格仅由多个受保护项（如邮箱+路径、日期+版本、网址+随机串、工业标准号）及标点/数字组成时，允许原样保留。
    private static func isOnlyProtectedContent(_ text: String) -> Bool {
        guard !text.isEmpty, !containsHan(text) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let hasProtectedSpan = protectedSpans.firstMatch(in: text, range: range) != nil
        let stripped = protectedSpans.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
        let delimiters = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(.symbols)
        let tokens = stripped.components(separatedBy: delimiters).filter { !$0.isEmpty }
        var hasOpaqueOrHex = false
        for token in tokens {
            let hasLetter = token.unicodeScalars.contains { CharacterSet.letters.contains($0) }
            if !hasLetter { continue }
            if isOpaqueSecret(token) || (token.count >= 8 && token.allSatisfy({ $0.isHexDigit })) {
                hasOpaqueOrHex = true
                continue
            }
            return false
        }
        return hasProtectedSpan || hasOpaqueOrHex
    }

    private static func isStandalonePath(_ text: String) -> Bool {
        guard !text.contains(where: \.isWhitespace) else { return false }
        if text.hasPrefix("/") || text.hasPrefix("~/") { return true }
        if text.contains("/") || text.contains("\\") { return true }
        return false
    }

    private static func matches(_ pattern: String, text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range)?.range == range
    }

    // MARK: - 内部判断

    /// 整段 input==output 时：先按 underTranslated 同一套抹法去掉围栏/行内/⟦MD:…⟧/URL 等，
    /// 再看剩余可译正文。剩余已是目标语言、或几乎没有可译字母 → 不算 echoedInput（代码/链接故意保留）。
    /// 真正把普通英文正文原样回吐仍会失败。
    private static func isEcho(input: String, output: String, target: TargetLanguage) -> Bool {
        guard input == output else { return false }
        guard !isProtectedLiteral(input) else { return false }
        var lexical = maskingLexicalProtection(input)
        // Opaque identifiers are legal retained literals too. Do not let them
        // dominate language recognition of a short already-target caption.
        if let regex = try? NSRegularExpression(pattern: #"[A-Za-z_][A-Za-z_0-9]*"#) {
            let ns = lexical as NSString
            for match in regex.matches(in: lexical, range: NSRange(location: 0, length: ns.length)).reversed() {
                let token = ns.substring(with: match.range)
                if (isOpaqueSecret(token) || isRetainedCodeToken(token)), let range = Range(match.range, in: lexical) {
                    lexical.replaceSubrange(range, with: String(repeating: " ", count: token.count))
                }
            }
        }
        lexical = lexical.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // 必须有足够字母才考虑「该被翻译」——纯数字 / 纯标点 / 版本号 / 仅剩代码结构原样返回是正常的
        let letterCount = lexical.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        guard letterCount >= 3 else { return false }
        // 已经有汉字，就不是「模型把一段非目标语言原文原样吐回来」。
        // 短中文标题里留下 Page / Component / LOLLIPOP，按保留处理，不能升级成整段回吐。
        if target == .chinese, containsHan(lexical) {
            return false
        }
        if target == .chinese,
           targetScriptCount(in: lexical, target: .chinese) < 16,
           !extractIdentifierTokens(from: lexical).filter({ !isOpaqueSecret($0) && !isRetainedCodeToken($0) }).isEmpty {
            return true
        }
        if isAlreadyInTarget(text: lexical, target: target) { return false }
        // 短中文说明 + 大量被抹掉的代码时，NL 可能不稳；目标文字密度够高也不当回吐
        let script = targetScriptCount(in: lexical, target: target)
        let density = Double(script) / Double(max(lexical.count, 1))
        if script >= 4, density >= 0.34 { return false }
        return true
    }

    static func isAlreadyInTarget(text: String, target: TargetLanguage) -> Bool {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let hyp = recognizer.languageHypotheses(withMaximum: 4)

        switch target {
        case .chinese:
            let zh = (hyp[.simplifiedChinese] ?? 0) + (hyp[.traditionalChinese] ?? 0)
            return zh >= 0.7
        case .english:
            return (hyp[.english] ?? 0) >= 0.7
        case .japanese:
            return (hyp[.japanese] ?? 0) >= 0.7
        case .korean:
            return (hyp[.korean] ?? 0) >= 0.7
        case .french:
            return (hyp[.french] ?? 0) >= 0.7
        case .german:
            return (hyp[.german] ?? 0) >= 0.7
        case .spanish:
            return (hyp[.spanish] ?? 0) >= 0.7
        case .italian:
            return (hyp[.italian] ?? 0) >= 0.7
        case .portuguese:
            return (hyp[.portuguese] ?? 0) >= 0.7
        case .russian:
            return (hyp[.russian] ?? 0) >= 0.7
        case .arabic:
            return (hyp[.arabic] ?? 0) >= 0.7
        }
    }

    private static let refusalPatterns: [String] = [
        "i cannot translate", "i can't translate", "i'm unable to translate",
        "i'm sorry, but i can",
        "抱歉，我无法", "对不起，我无法", "很抱歉，无法翻译",
        "申し訳ありませんが、翻訳"
    ]

    static func isRefusal(output: String) -> Bool {
        let lower = output.lowercased()
        return refusalPatterns.contains { lower.contains($0) }
    }
}
