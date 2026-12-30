import Foundation
import CoreFoundation

actor TrialQualityRetry {
    private let requestId = UUID().uuidString.lowercased()
    private var eligible = false

    func headers(attemptIndex: Int, qualityRetry: Bool) -> [String: String] {
        if attemptIndex == 0 { return ["X-TranslateHUD-Request-Id": requestId] }
        if attemptIndex == 1, qualityRetry, eligible { return ["X-TranslateHUD-Retry-Of": requestId] }
        return [:]
    }

    func note(_ settlement: TrialSettlement) {
        if settlement.retryRequestId == requestId { eligible = true }
    }

    var canRetryQuality: Bool { eligible }
}

struct TrialAccountSnapshot: Equatable, Sendable {
    var userId: String
    /// Short account number shown in Settings, such as "00001". Empty until the server sends one.
    var displayId: String
    var balanceMicroYuan: Int
    var giftedNow: Bool
    var inviteRedeemed: Bool
    /// Micro-yuan credited by this redeem. Zero when the call did not grant.
    var giftMicroYuan: Int
    var dailyQuota: DailyTranslationQuota? = nil
    var canRedeemInvite: Bool? = nil

    var balanceFen: Int { TrialPricing.displayFen(microYuan: balanceMicroYuan) }
}

enum TrialDisplayId {
    /// At least five digits. 1 is "00001". 100000 stays "100000".
    static func format(_ number: Int) -> String {
        guard number > 0 else { return "" }
        let text = String(number)
        if text.count >= 5 { return text }
        return String(repeating: "0", count: 5 - text.count) + text
    }

    static func parse(_ json: [String: Any]) -> String {
        if let text = json["displayId"] as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed.allSatisfy(\.isNumber), let number = Int(trimmed), number > 0 {
                return format(number)
            }
        }
        if let number = json["displayNo"] as? Int, number > 0 { return format(number) }
        if let number = json["displayNo"] as? NSNumber, number.intValue > 0 {
            return format(number.intValue)
        }
        return ""
    }
}

enum TrialProxyClient {
    private static func checkFailure(status: Int, data: Data) throws {
        guard !(200..<300).contains(status) else { return }
        let body = String(data: data, encoding: .utf8) ?? ""
        if status == 401, let code = ServiceErrorMessage.serviceCode(body),
           code == "trial_auth" || code == "trial_access_rejected" {
            throw TrialProxyError.accessRejected
        }
        if let message = ServiceErrorMessage.trialMessage(body) { throw TrialProxyError.message(message) }
    }

    static func accountURL(proxyBase: String) -> URL? {
        guard TranslationRoute.isUsableProxy(proxyBase),
              var components = URLComponents(string: proxyBase.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        while components.path.hasSuffix("/") { components.path.removeLast() }
        components.path += "/trial/account"
        return components.url
    }

    static func redeemURL(proxyBase: String) -> URL? {
        guard TranslationRoute.isUsableProxy(proxyBase),
              var components = URLComponents(string: proxyBase.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        while components.path.hasSuffix("/") { components.path.removeLast() }
        components.path += "/trial/redeem"
        return components.url
    }

    static func syncAccount(
        proxyBase: String,
        accessToken: String,
        session: URLSession = .shared
    ) async throws -> TrialAccountSnapshot {
        guard let url = accountURL(proxyBase: proxyBase) else {
            throw TrialProxyError.message(TrialCopy.needProxy)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data("{}".utf8)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw TrialProxyError.message("网络不通，暂时读不到体验余额。")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        try checkFailure(status: status, data: data)
        guard (200..<300).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let balance = microBalance(json) else {
            throw TrialProxyError.message("暂时读不到体验余额，请稍后再试。")
        }
        let userId = (json["userId"] as? String) ?? ""
        let giftedNow = boolValue(json["giftedNow"])
        return TrialAccountSnapshot(
            userId: userId,
            displayId: TrialDisplayId.parse(json),
            balanceMicroYuan: balance,
            giftedNow: giftedNow,
            inviteRedeemed: inviteRedeemed(json, giftedNow: giftedNow),
            giftMicroYuan: giftAmount(json),
            dailyQuota: DailyTranslationQuota.parse(json),
            canRedeemInvite: strictBool(json["canRedeemInvite"])
        )
    }

    static func redeem(
        proxyBase: String,
        accessToken: String,
        code: String,
        session: URLSession = .shared
    ) async throws -> TrialAccountSnapshot {
        guard let url = redeemURL(proxyBase: proxyBase) else {
            throw TrialProxyError.message(TrialCopy.needProxy)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["code": code])
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw TrialProxyError.message("网络不通，邀请码暂时兑不了。")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        try checkFailure(status: status, data: data)
        guard (200..<300).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let balance = microBalance(json) else {
            throw TrialProxyError.message("邀请码没有兑换成功，请稍后再试。")
        }
        let userId = (json["userId"] as? String) ?? ""
        let giftedNow = boolValue(json["giftedNow"])
        return TrialAccountSnapshot(
            userId: userId,
            displayId: TrialDisplayId.parse(json),
            balanceMicroYuan: balance,
            giftedNow: giftedNow,
            inviteRedeemed: inviteRedeemed(json, giftedNow: giftedNow),
            giftMicroYuan: giftAmount(json),
            dailyQuota: DailyTranslationQuota.parse(json),
            canRedeemInvite: strictBool(json["canRedeemInvite"])
        )
    }
}

private func strictBool(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
}

private func inviteRedeemed(_ json: [String: Any], giftedNow: Bool) -> Bool {
    if json["inviteRedeemed"] != nil { return boolValue(json["inviteRedeemed"]) }
    if json["giftGranted"] != nil { return boolValue(json["giftGranted"]) }
    return giftedNow
}

private func giftAmount(_ json: [String: Any]) -> Int {
    if let micro = intValue(json["giftMicroYuan"]), micro > 0 { return micro }
    if let fen = intValue(json["giftFen"]), fen > 0 { return fen * TrialPricing.microYuanPerFen }
    return 0
}

private func microBalance(_ json: [String: Any]) -> Int? {
    if let micro = intValue(json["balanceMicroYuan"]) { return micro }
    if let fen = intValue(json["balanceFen"]) { return fen * TrialPricing.microYuanPerFen }
    return nil
}

private func intValue(_ value: Any?) -> Int? {
    if let int = value as? Int { return int }
    if let number = value as? NSNumber {
        let wide = number.int64Value
        if wide > Int64(Int.max) || wide < Int64(Int.min) { return nil }
        return Int(wide)
    }
    return nil
}

private func boolValue(_ value: Any?) -> Bool {
    if let bool = value as? Bool { return bool }
    if let number = value as? NSNumber { return number.boolValue }
    return false
}

enum TrialProxyError: Error, LocalizedError {
    case accessRejected
    case message(String)
    var errorDescription: String? {
        switch self {
        case .accessRejected: return TrialCopy.authUnavailable
        case .message(let text): return text
        }
    }
}
