import Foundation

enum MOSSSpeechLanguage: String, Codable, Sendable {
    case chinese = "zh", english = "en"

    var sample: String {
        switch self {
        case .chinese: return "你好，今天的阳光很好，适合出去走走。"
        case .english: return "It's a beautiful afternoon. Let's take a walk by the river."
        }
    }
}

struct MOSSSpeechVoice: Decodable, Identifiable, Sendable {
    let id: String
    let language: MOSSSpeechLanguage
    let name: String
    private let detail: String
    private let detailEN: String

    // Static, bundled presets. Reading preferences never contacts the voice service.
    private static let catalog: [Self] = {
        guard let url = Bundle.main.url(forResource: "MOSSSpeechVoices", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let voices = try? JSONDecoder().decode([Self].self, from: data)
        else { return [] }
        return voices
    }()

    static func options(for language: MOSSSpeechLanguage) -> [Self] {
        catalog.filter { $0.language == language }
    }

    static func resolve(_ storedID: String?, for language: MOSSSpeechLanguage) -> Self {
        let voices = options(for: language)
        // First entry per language is the shipped default. Fail closed if a build lacks its catalog.
        return voices.first { $0.id == storedID } ?? voices.first
            ?? Self(id: "", language: language, name: "—", detail: "", detailEN: "")
    }

    func displayName(english: Bool) -> String {
        let title = english ? (["暖暖": "Nuannuan", "沐沐": "Mumu"][name] ?? name) : name
        return "\(title) · \(english ? detailEN : detail)"
    }
}

struct MOSSSpeechRequest: Encodable, Sendable {
    enum Model: String, Encodable, Sendable {
        case flash = "moss-tts-2.0-flash-preview"
        case pro = "moss-tts-2.0-pro-preview"
    }
    let input: String
    let voiceID: String
    let model: Model
    enum CodingKeys: String, CodingKey { case input, voiceID = "voice_id", model }

    // Count words, not Latin letters, so a long product name doesn't dominate a Chinese sentence.
    static func route(for text: String) -> (language: MOSSSpeechLanguage, model: Model) {
        var han = 0, words = 0, inWord = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3400...0x4dbf, 0x4e00...0x9fff, 0xf900...0xfaff, 0x20000...0x323af:
                han += 1
                inWord = false
            case 65...90, 97...122, 0xff21...0xff3a, 0xff41...0xff5a, 0xc0...0x24f:
                if !inWord && scalar.properties.isAlphabetic { words += 1; inWord = true }
            default:
                inWord = false
            }
        }
        if han == 0 { return (.english, .flash) }
        if words == 0 { return (.chinese, .flash) }
        return (words > han ? .english : .chinese, .pro)
    }

    /// Keep mixed passages in one voice. Split only at the input limit, preserving every scalar.
    static func parts(_ text: String, chinese: String, english: String,
                      preview: MOSSSpeechLanguage? = nil) throws -> [Self] {
        let route = route(for: text)
        let language = preview ?? route.language
        let voice = MOSSSpeechVoice.resolve(language == .chinese ? chinese : english, for: language)
        guard !voice.id.isEmpty else { throw SpeechServiceError.unavailable }
        var rest = text[...]
        var result: [Self] = []
        let limit = 1500
        while !rest.isEmpty {
            var end = rest.endIndex
            if let bound = rest.unicodeScalars.index(rest.startIndex, offsetBy: limit, limitedBy: rest.endIndex),
               bound != rest.endIndex {
                let window = rest.unicodeScalars[..<bound]
                let split = window.lastIndex(where: { "。！？\n.!?".unicodeScalars.contains($0) })
                    ?? window.lastIndex(where: { $0.properties.isWhitespace })
                end = split.map { window.index(after: $0) } ?? bound
            }
            let segment = String(rest.unicodeScalars[..<end])
            if !segment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result.append(Self(input: segment, voiceID: voice.id, model: route.model))
            }
            rest = Substring(rest.unicodeScalars[end...])
        }
        return result
    }
}
