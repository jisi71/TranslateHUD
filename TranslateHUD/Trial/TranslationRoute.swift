import Foundation

struct TranslationRouteInput: Equatable {
    var hasOwnAPIKey: Bool
    var baseURL: String
    var isLoggedIn: Bool
    var proxyBaseURL: String
    var balanceFen: Int?
    /// Precise ledger. When present, exhaustion uses this rather than the fen shown on screen.
    var balanceMicroYuan: Int? = nil
    /// Nil when the text is not known yet, for example before a screenshot is recognized.
    var sourceText: String?
    /// False until this account has received the ¥2 invite gift or an older automatic gift.
    var inviteRedeemed: Bool = true
    var dailyQuota: DailyTranslationQuota? = nil
    var savedLoginBlocked = false
}

enum TranslationEndpoint: Equatable {
    case ownKey
    case trial
    case unavailable
}

enum TranslationGate: Equatable {
    case allowOwnKey
    case allowTrial
    case block(title: String, message: String)
}

enum TranslationRoute {
    static func prefersOwnEndpoint(hasOwnAPIKey: Bool, baseURL: String) -> Bool {
        if hasOwnAPIKey { return true }
        return isLocalHost(baseURL)
    }

    static func isLocalHost(_ baseURL: String) -> Bool {
        guard let host = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() else {
            return false
        }
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return bare == "localhost" || bare == "127.0.0.1" || bare == "::1"
    }

    static func isUsableProxy(_ value: String) -> Bool {
        guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else { return false }
        return true
    }

    static func endpoint(_ input: TranslationRouteInput) -> TranslationEndpoint {
        if prefersOwnEndpoint(hasOwnAPIKey: input.hasOwnAPIKey, baseURL: input.baseURL) {
            return .ownKey
        }
        if !input.savedLoginBlocked, input.isLoggedIn, isUsableProxy(input.proxyBaseURL) {
            return .trial
        }
        return .unavailable
    }

    static func gate(_ input: TranslationRouteInput) -> TranslationGate {
        // Count emoji for pricing in mixed text, but never send a symbols-only selection.
        if let source = input.sourceText, !source.isEmpty,
           !source.contains(where: { ($0.isLetter || $0.isNumber) && !$0.unicodeScalars.contains("\u{20E3}") }) {
            return .block(title: "没有可翻译的文字", message: TrialCopy.empty)
        }
        if prefersOwnEndpoint(hasOwnAPIKey: input.hasOwnAPIKey, baseURL: input.baseURL) {
            return .allowOwnKey
        }
        if input.savedLoginBlocked {
            return .block(title: TrialCopy.savedLoginTitle, message: TrialCopy.savedLoginUnavailable)
        }
        guard input.isLoggedIn else {
            return .block(title: "需要登录", message: TrialCopy.needLogin)
        }
        if input.proxyBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .block(title: "体验服务还没填好", message: TrialCopy.needProxy)
        }
        guard isUsableProxy(input.proxyBaseURL) else {
            return .block(title: "体验服务地址不对", message: TrialCopy.badProxy)
        }
        if let source = input.sourceText {
            // Same rule as the trial service: English words and Chinese characters,
            // with link destinations and bare URLs left out. Own-key users return
            // above and are not subject to this cap.
            let count = TrialPricing.sourceUnitCount(source)
            if count > TrialPricing.maximumSourceUnits {
                return .block(title: "超出单次翻译上限", message: TrialCopy.lengthLimit)
            }
            if count <= 0 {
                return .block(title: "没有可翻译的文字", message: TrialCopy.empty)
            }
            if let blocked = blockedForEmptyTrial(input) { return blocked }
        } else if let blocked = blockedForEmptyTrial(input) {
            return blocked
        }
        return .allowTrial
    }

    private static func blockedForEmptyTrial(_ input: TranslationRouteInput) -> TranslationGate? {
        guard trialBalanceIsEmpty(input) else { return nil }
        if input.dailyQuota != nil { return nil }
        if input.inviteRedeemed {
            return .block(title: "体验额度已用完", message: TrialCopy.balanceExhausted)
        }
        return .block(title: "还没有体验额度", message: TrialCopy.inviteRequired)
    }

    /// A displayed ¥0.00 can still be a sub-fen remainder. Only a precise balance
    /// of zero, or a legacy fen balance of zero, blocks the call.
    private static func trialBalanceIsEmpty(_ input: TranslationRouteInput) -> Bool {
        if let micro = input.balanceMicroYuan { return micro <= 0 }
        if let fen = input.balanceFen { return fen <= 0 }
        return false
    }
}
