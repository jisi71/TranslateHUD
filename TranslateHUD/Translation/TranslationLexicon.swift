import Foundation

/// The app and trial proxy use the same static data. Do not fetch a dictionary
/// or copy arbitrary source fragments into the system prompt.
struct TranslationLexicon {
    private struct Catalog: Decodable {
        let version: Int
        let brands: [String: [String]]
        let ambiguous: [String: String]
        let abbreviations: [String: String]
        let aliases: [String: String]
        let standaloneAbbreviations: Set<String>
    }

    enum Role: Equatable {
        case brand
        case ambiguous(String)
        case abbreviation(String)
    }

    struct Entry {
        let name: String
        let role: Role

        func accepts(_ raw: String) -> Bool {
            if case .abbreviation = role { return raw == name }
            // Lowercase prose such as "go" must not imply a product.
            return raw == name || raw.contains(where: \.isUppercase)
        }
    }

    static let shared: TranslationLexicon = {
        guard let url = Bundle.main.url(forResource: "translationLexicon", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode(Catalog.self, from: data), catalog.version == 1 else {
            AppLog.info("品牌词表不可用，沿用常规翻译规则")
            return TranslationLexicon(index: [:], standaloneAbbreviations: [])
        }
        var index = [String: Entry]()
        for name in catalog.brands.values.joined() {
            index[name.lowercased()] = Entry(name: name, role: .brand)
        }
        for (name, hint) in catalog.ambiguous {
            index[name.lowercased()] = Entry(name: name, role: .ambiguous(hint))
        }
        for (name, hint) in catalog.abbreviations {
            index[name.lowercased()] = Entry(name: name, role: .abbreviation(hint))
        }
        for (alias, name) in catalog.aliases where index[name.lowercased()] != nil {
            index[alias.lowercased()] = Entry(name: alias, role: .brand)
        }
        return TranslationLexicon(index: index, standaloneAbbreviations: catalog.standaloneAbbreviations)
    }()

    private let index: [String: Entry]
    private let standaloneAbbreviations: Set<String>
    private let phraseStarts: Set<String>

    private init(index: [String: Entry], standaloneAbbreviations: Set<String>) {
        self.index = index
        self.standaloneAbbreviations = standaloneAbbreviations
        // Most words can't start a multi-token entry. Skip the substring
        // probes in that case without changing longest-match semantics.
        phraseStarts = Set(index.keys.compactMap { name in
            let first = name.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
            return first.count == name.count ? nil : String(first)
        })
    }

    func standaloneTranslation(_ text: String) -> String? {
        guard text.utf8.count <= 64, standaloneAbbreviations.contains(text),
              case .abbreviation(let term) = exact(text)?.role else { return nil }
        return term
    }

    private static let token = try! NSRegularExpression(
        pattern: #"(?i:https?://|www\.)\S+|[A-Za-z0-9_.+-]{1,128}@\S+|(?:~?/|[A-Za-z]:\\)\S+|`[^`\n]*`|⟦[^⟧\n]*⟧|([A-Za-z0-9_]+)"#
    )

    func exact(_ raw: String) -> Entry? {
        guard raw.utf8.count <= 64, let entry = index[raw.lowercased()], entry.accepts(raw) else { return nil }
        return entry
    }

    // Try the longest contiguous phrase first. Never join different input
    // cells, skip protected literals and cap the number of model hints.
    func matches(_ texts: [String], forPrompt: Bool = false) -> [Entry] {
        var result = [Entry]()
        var seen = Set<String>()
        for text in texts {
            let mixedChinese = forPrompt && text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
            let value = text as NSString
            let tokens = Self.token.matches(in: text, range: NSRange(location: 0, length: value.length))
            var i = 0
            while i < tokens.count {
                defer { i += 1 }
                guard tokens[i].range(at: 1).location != NSNotFound else { continue }
                let start = tokens[i].range.location
                let first = tokens[i].range
                guard first.length <= 48 else { continue }
                let phrase = phraseStarts.contains(value.substring(with: first).lowercased())
                var last = i
                while phrase, last + 1 < min(i + 6, tokens.count), tokens[last + 1].range(at: 1).location != NSNotFound,
                      NSMaxRange(tokens[last + 1].range) - start <= 48 { last += 1 }
                for j in stride(from: last, through: i, by: -1) {
                    let range = NSRange(location: start, length: NSMaxRange(tokens[j].range) - start)
                    guard range.length <= 48, let entry = exact(value.substring(with: range)) else { continue }
                    i = j
                    // Do not prompt the model to expand abbreviations in already-Chinese copy.
                    if case .abbreviation = entry.role, mixedChinese { break }
                    if seen.insert(entry.name).inserted { result.append(entry) }
                    if result.count == 12 { return result }
                    break
                }
            }
        }
        return result
    }

    func lookup(_ text: String) -> String? {
        guard let item = exact(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        switch item.role {
        case .abbreviation(let hint):
            return "This is an isolated term lookup. 专业缩写候选含义为" + hint + "。结合语境消歧，只输出规范中文术语，不附原词或介绍。"
        case .brand:
            return "这是单独选中的品牌或产品。严格按「原名 - 一句中文用途说明」输出，逐字保留用户原拼写和空格短横线分隔符。不要推测开发者、归属、版本或历史。"
        case .ambiguous(let hint):
            return "该词也指" + hint + "。无上下文时采用这一含义，严格输出「原名 - 一句中文用途说明」，逐字保留用户原拼写。只说用途，不写开发者、公司归属、版本或历史。若参考段明确是普通词，只译普通词义。"
        }
    }

    // Flag a missing distinctive name for review. Never perform substring
    // replacement inside prose, where a localized name may be intentional.
    func missingBrand(in source: String, output: String) -> Bool {
        matches([source]).contains { entry in
            entry.role == .brand && output.range(of: entry.name, options: .caseInsensitive) == nil
        }
    }

    func guidance(_ texts: [String]) -> String {
        var names = [String](), ambiguous = [String](), abbreviations = [String]()
        for entry in matches(texts, forPrompt: true) {
            switch entry.role {
            case .brand: names.append(entry.name)
            case .ambiguous(let hint): ambiguous.append(entry.name + "（" + hint + "）")
            case .abbreviation(let hint): abbreviations.append(entry.name + "（" + hint + "）")
            }
        }
        var rules = ""
        if !names.isEmpty { rules += "\n品牌按原文逐字保留，不换成中文名：" + names.joined(separator: "、") }
        if !ambiguous.isEmpty { rules += "\n按语境消歧，确指品牌时逐字保留原拼写，不改成中文品牌名，普通用法照常翻译：" + ambiguous.joined(separator: "、") }
        if !abbreviations.isEmpty { rules += "\n缩写仅在对应专业语境采用通行缩写或中文全称：" + abbreviations.joined(separator: "、") }
        return rules.isEmpty ? "" : rules + "。不添加词表注释。"
    }
}
