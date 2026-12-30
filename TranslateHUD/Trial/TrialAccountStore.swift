import Combine
import Foundation

@MainActor
final class TrialAccountStore: ObservableObject {
    static let shared = TrialAccountStore()

    @Published var loginIdentifier = ""
    @Published var code = ""
    @Published var inviteCode = ""
    @Published var statusMessage = ""
    @Published var isBusy = false
    @Published var codeCooldown = 0
    @Published private(set) var isLoggedIn = false
    @Published private(set) var savedLoginBlocked = false
    @Published private(set) var maskedPhone = ""
    @Published private(set) var userId = ""
    /// 设置里给用户看的短号，例如 00001。登录和扣费仍用 userId。
    @Published private(set) var displayId = ""
    @Published private(set) var balanceMicroYuan: Int?
    @Published private(set) var dailyQuota: DailyTranslationQuota?
    private(set) var sessionGeneration = UUID() {
        didSet {
            renewal = nil
            pendingSave = nil
        }
    }
    private var renewal: Task<String, Error>?
    private var pendingSave: CloudBaseSession?
    private var accountDataRevision = UUID()
    private var latestAccountRefresh = UUID()
    /// Fen shown in the UI. Half-up from the micro-yuan ledger, display only.
    var balanceFen: Int? {
        balanceMicroYuan.map { TrialPricing.displayFen(microYuan: $0) }
    }
    @Published private(set) var balanceState: BalanceState = .idle
    @Published private(set) var inviteRedeemed = false
    @Published private(set) var canRedeemInvite: Bool?

    enum BalanceState: Equatable {
        case idle
        case loading
        case loaded
        case failed
    }

    /// Shown beside「体验余额」. A missing number is never left on「读取中」after a failure.
    var balanceValueText: String {
        if let balanceFen { return TrialPricing.yuanString(fen: balanceFen) }
        switch balanceState {
        case .loading: return "读取中"
        case .failed: return "读取失败"
        case .idle, .loaded: return "尚未读取"
        }
    }

    /// Menu bar and panel footer. The per-request cost is not shown.
    var balanceTitle: String {
        if balanceMicroYuan == 0, let dailyQuota {
            return "每日免费额度：\(dailyQuota.used)/\(dailyQuota.limit)"
        }
        if let balanceFen {
            return "体验余额 \(TrialPricing.yuanString(fen: balanceFen))"
        }
        switch balanceState {
        case .loading: return "正在读取体验余额"
        case .failed: return "体验余额读取失败"
        default: return "体验账号已登录"
        }
    }

    var effectiveProxyBaseURL: String {
        proxyBaseURL
    }

    private var verificationId: String?
    private var isExistingUser = false
    private var pendingIdentifier: TrialLoginIdentifier?
    private var accessToken = ""
    private var refreshToken = ""
    private var expiresAt = Date.distantPast
    private var cooldownTask: Task<Void, Never>?
    private let networkSession: URLSession
    private let defaults: UserDefaults
    private let defaultsDomain: String
    private let keychain: KeychainStoring
    private let gatewayURL: URL
    private let proxyBaseURL: String
    private let deviceID: String

    private var auth: CloudBaseAuthAPI {
        CloudBaseAuthAPI(
            gateway: gatewayURL,
            session: networkSession,
            deviceId: deviceID
        )
    }

    init(networkSession: URLSession = .shared, defaults: UserDefaults = .standard,
         defaultsDomain: String = KeychainGate.appDefaultsDomain, keychain: KeychainStoring = SystemKeychain(),
         gatewayURL: URL = TrialConfig.gatewayURL, proxyBaseURL: String = TrialConfig.plistProxy,
         deviceID: String = TrialConfig.deviceId, startsQuotaRefresh: Bool = true) {
        self.networkSession = networkSession
        self.defaults = defaults
        self.defaultsDomain = defaultsDomain
        self.keychain = keychain
        self.gatewayURL = gatewayURL
        self.proxyBaseURL = proxyBaseURL
        self.deviceID = deviceID
        if startsQuotaRefresh {
            quotaRefreshTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    guard let self else { return }
                    if self.isLoggedIn, let quota = self.dailyQuota, Date() >= quota.resetsAt {
                        await self.refreshFromServer()
                    }
                }
            }
        }
    }

    private var quotaRefreshTask: Task<Void, Never>?

    func restore(refreshAccount: Bool = true) {
        let session = TrialKeychain.restore(
            defaults: defaults,
            domain: defaultsDomain,
            keychain: keychain
        )
        // A failed disk read cannot supersede a live session or its pending rotation.
        guard !(session.readBlocked && isLoggedIn) else { return }
        sessionGeneration = UUID()
        canRedeemInvite = nil
        savedLoginBlocked = session.readBlocked
        accessToken = session.accessToken
        refreshToken = session.refreshToken
        userId = session.userId
        maskedPhone = session.maskedPhone
        expiresAt = session.expiresAt
        isLoggedIn = session.isLoggedIn
        guard isLoggedIn else { return }
        balanceState = .loading
        if refreshAccount { Task { await refreshFromServer() } }
    }

    func sendCode() async {
        guard !isBusy, codeCooldown == 0 else { return }
        guard let identifier = TrialLoginIdentifier.parse(loginIdentifier) else {
            statusMessage = CloudBaseAuthError.invalidIdentifier.userMessage
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            let ticket = try await auth.sendCode(identifier: identifier)
            verificationId = ticket.verificationId
            isExistingUser = ticket.isExistingUser
            pendingIdentifier = identifier
            statusMessage = identifier.codeSentMessage
            startCooldown()
        } catch is CancellationError {
            return
        } catch {
            statusMessage = (error as? LocalizedError)?.errorDescription ?? "验证码没有发出，请稍后再试。"
            FailureReporter.report(error, surface: .login, path: .trial)
        }
    }

    func login() async {
        guard !isBusy else { return }
        guard let verificationId, let identifier = pendingIdentifier,
              TrialLoginIdentifier.parse(loginIdentifier) == identifier else {
            statusMessage = "请先获取验证码。"
            return
        }
        let digits = code.filter(\.isNumber)
        guard digits.count == 6 else {
            statusMessage = "请输入 6 位验证码。"
            return
        }
        isBusy = true
        sessionGeneration = UUID()
        canRedeemInvite = nil
        let generation = sessionGeneration
        defer { isBusy = false }
        do {
            let session = try await auth.completeLogin(
                identifier: identifier,
                code: digits,
                verificationId: verificationId,
                isExistingUser: isExistingUser
            )
            guard sessionGeneration == generation else { return }
            let masked = identifier.masked
            try persist(session, maskedPhone: masked)
            maskedPhone = masked
            code = ""
            self.verificationId = nil
            pendingIdentifier = nil
            AppLog.info("体验账号登录成功")
            balanceState = .loading
            await refreshFromServer(announceGift: true)
        } catch is CancellationError {
            return
        } catch {
            guard sessionGeneration == generation else { return }
            statusMessage = (error as? LocalizedError)?.errorDescription ?? "登录没有成功，请稍后再试。"
            FailureReporter.report(error, surface: .login, path: .trial)
        }
    }

    func logout() {
        logout(message: "已退出登录。")
    }

    func redeemInvite() async {
        guard isLoggedIn, !isBusy else { return }
        let entered = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entered.isEmpty else {
            statusMessage = "请输入邀请码。"
            return
        }
        let proxy = effectiveProxyBaseURL
        guard !proxy.isEmpty else {
            statusMessage = TrialCopy.needProxy
            return
        }
        isBusy = true
        let generation = sessionGeneration
        defer { isBusy = false }
        do {
            let token = try await validAccessToken()
            guard sessionGeneration == generation else { return }
            let snapshot: TrialAccountSnapshot
            do {
                snapshot = try await TrialProxyClient.redeem(
                    proxyBase: proxy, accessToken: token, code: entered, session: networkSession
                )
            } catch TrialProxyError.accessRejected {
                // Renewal belongs to the next request. Never replay an invite write.
                if sessionGeneration == generation, accessToken == token { expiresAt = .distantPast }
                throw TrialProxyError.accessRejected
            }
            guard sessionGeneration == generation else { return }
            try verifyOwner(snapshot)
            accountDataRevision = UUID()
            dailyQuota = snapshot.dailyQuota
            balanceMicroYuan = snapshot.balanceMicroYuan
            balanceState = .loaded
            inviteRedeemed = snapshot.inviteRedeemed
            canRedeemInvite = snapshot.canRedeemInvite
            if !snapshot.userId.isEmpty { userId = snapshot.userId }
            if !snapshot.displayId.isEmpty { displayId = snapshot.displayId }
            if snapshot.inviteRedeemed {
                inviteCode = ""
                let granted = snapshot.giftMicroYuan > 0 ? snapshot.giftMicroYuan : TrialPricing.giftMicroYuan
                statusMessage = TrialCopy.inviteGranted(microYuan: granted)
            }
        } catch is CancellationError {
            return
        } catch {
            guard sessionGeneration == generation else { return }
            let text = (error as? LocalizedError)?.errorDescription ?? "邀请码没有兑换成功，请稍后再试。"
            if text == TrialCopy.inviteClaimed {
                inviteRedeemed = true
                inviteCode = ""
            }
            if text == "该账号当前无法兑换体验余额，可使用每日免费额度。" {
                canRedeemInvite = false
            }
            statusMessage = text
            FailureReporter.report(error, surface: .inviteRedeem, path: .trial)
        }
    }

    /// Token for best-effort side requests. Does not refresh and does not log the user out.
    func freshAccessToken() -> String? {
        guard isLoggedIn, !accessToken.isEmpty, expiresAt.timeIntervalSinceNow > 30 else { return nil }
        if TrialToken.disagrees(accessToken: accessToken, refreshToken: refreshToken, envId: TrialConfig.envId) {
            return nil
        }
        return accessToken
    }

    func validAccessToken() async throws -> String {
        guard !savedLoginBlocked else { throw CloudBaseAuthError.message(TrialCopy.savedLoginUnavailable) }
        guard isLoggedIn else { throw CloudBaseAuthError.message(TrialCopy.needLogin) }
        let generation = sessionGeneration
        if let pendingSave {
            try persist(pendingSave)
            self.pendingSave = nil
        }
        if TrialToken.disagrees(accessToken: accessToken, refreshToken: refreshToken, envId: TrialConfig.envId) {
            throw CloudBaseAuthError.message(TrialCopy.envMismatch)
        }
        if !accessToken.isEmpty, expiresAt.timeIntervalSinceNow > 60 {
            return accessToken
        }
        guard !refreshToken.isEmpty else { throw CloudBaseAuthError.message(TrialCopy.authUnavailable) }
        // Refresh tokens rotate. The request owns the rotation even if a waiter
        // is cancelled. Another account cannot consume or clear the result.
        let task: Task<String, Error>
        if let renewal {
            task = renewal
        } else {
            task = Task { try await renew(generation: generation) }
            renewal = task
        }
        let token = try await task.value
        try Task.checkCancellation()
        guard generation == sessionGeneration, token == accessToken else { throw CancellationError() }
        return token
    }

    private func renew(generation: UUID) async throws -> String {
        guard sessionGeneration == generation, isLoggedIn else { throw CancellationError() }
        defer { if sessionGeneration == generation { renewal = nil } }
        let session: CloudBaseSession
        do {
            session = try await auth.refresh(refreshToken: refreshToken, userId: userId)
        } catch {
            guard sessionGeneration == generation else { throw CancellationError() }
            if case CloudBaseAuthError.refreshRejected = error {
                logout(message: TrialCopy.authExpired)
                throw error
            }
            if error is CancellationError { throw error }
            throw CloudBaseAuthError.message(TrialCopy.authUnavailable)
        }
        guard sessionGeneration == generation, isLoggedIn else { throw CancellationError() }
        guard !TrialToken.disagrees(accessToken: session.accessToken, refreshToken: session.refreshToken,
                                    envId: TrialConfig.envId) else { throw CloudBaseAuthError.message(TrialCopy.envMismatch) }
        // If the Keychain is temporarily unavailable, retry saving the new pair,
        // not exchanging the already consumed refresh token.
        pendingSave = session
        try persist(session)
        pendingSave = nil
        return session.accessToken
    }

    private func verifyOwner(_ snapshot: TrialAccountSnapshot) throws {
        guard snapshot.userId.isEmpty || snapshot.userId == userId else {
            throw TrialProxyError.message(TrialCopy.authUnavailable)
        }
    }

    func applySettlement(_ settlement: TrialSettlement, generation: UUID) {
        guard isLoggedIn, sessionGeneration == generation else { return }
        accountDataRevision = UUID()
        dailyQuota = settlement.dailyQuota ?? dailyQuota
        balanceMicroYuan = settlement.balanceMicroYuan
        balanceState = .loaded
    }

    func refreshFromServer(announceGift: Bool = false) async {
        guard isLoggedIn else { return }
        let generation = sessionGeneration
        let proxy = effectiveProxyBaseURL
        guard !proxy.isEmpty else {
            balanceState = .failed
            statusMessage = TrialCopy.needProxy
            return
        }
        let refreshID = UUID()
        latestAccountRefresh = refreshID
        let revision = accountDataRevision
        func isCurrent() -> Bool {
            sessionGeneration == generation && latestAccountRefresh == refreshID && accountDataRevision == revision
        }
        balanceState = .loading
        canRedeemInvite = nil
        do {
            let token = try await validAccessToken()
            try Task.checkCancellation()
            guard isCurrent() else { return }
            let snapshot: TrialAccountSnapshot
            do {
                snapshot = try await TrialProxyClient.syncAccount(proxyBase: proxy, accessToken: token, session: networkSession)
            } catch TrialProxyError.accessRejected {
                // Older proxies may also use 401 for temporary outages. Only
                // try the read-only account lookup once with a renewed session.
                try Task.checkCancellation()
                guard isCurrent() else { return }
                if token == accessToken { expiresAt = .distantPast }
                let renewed = try await validAccessToken()
                guard isCurrent() else { return }
                snapshot = try await TrialProxyClient.syncAccount(proxyBase: proxy, accessToken: renewed, session: networkSession)
            }
            try Task.checkCancellation()
            guard isCurrent() else { return }
            try verifyOwner(snapshot)
            accountDataRevision = UUID()
            dailyQuota = snapshot.dailyQuota
            balanceMicroYuan = snapshot.balanceMicroYuan
            balanceState = .loaded
            if !snapshot.userId.isEmpty { userId = snapshot.userId }
            if !snapshot.displayId.isEmpty { displayId = snapshot.displayId }
            inviteRedeemed = snapshot.inviteRedeemed
            canRedeemInvite = snapshot.canRedeemInvite
            if announceGift {
                statusMessage = snapshot.inviteRedeemed
                    ? "已登录。"
                    : "已登录。在下面输入邀请码，可兑换体验额度。"
            } else if statusMessage == TrialCopy.inviteClaimed || TrialCopy.isInviteGranted(statusMessage) {
                statusMessage = snapshot.inviteRedeemed ? statusMessage : ""
            } else {
                statusMessage = ""
            }
        } catch is CancellationError {
            guard isCurrent() else { return }
            balanceState = balanceFen == nil ? .failed : .loaded
            return
        } catch {
            guard isCurrent() else { return }
            if Task.isCancelled {
                balanceState = balanceFen == nil ? .failed : .loaded
                return
            }
            let text = (error as? LocalizedError)?.errorDescription ?? TrialCopy.store
            balanceState = .failed
            canRedeemInvite = nil
            statusMessage = text
            FailureReporter.report(error, surface: .login, path: .trial)
        }
    }

    private func persist(_ session: CloudBaseSession, maskedPhone: String? = nil) throws {
        let phone = maskedPhone ?? self.maskedPhone
        try TrialKeychain.write(
            accessToken: session.accessToken,
            refreshToken: session.refreshToken,
            userId: session.userId,
            maskedPhone: phone,
            expiresAt: session.expiresAt,
            defaults: defaults,
            keychain: keychain
        )
        accessToken = session.accessToken
        refreshToken = session.refreshToken
        userId = session.userId
        expiresAt = session.expiresAt
        savedLoginBlocked = false
        isLoggedIn = true
    }

    private func logout(message: String) {
        sessionGeneration = UUID()
        TrialKeychain.clear(defaults: defaults, keychain: keychain)
        accessToken = ""
        refreshToken = ""
        userId = ""
        displayId = ""
        maskedPhone = ""
        expiresAt = .distantPast
        dailyQuota = nil
        balanceMicroYuan = nil
        balanceState = .idle
        inviteRedeemed = false
        canRedeemInvite = nil
        inviteCode = ""
        savedLoginBlocked = false
        isLoggedIn = false
        verificationId = nil
        pendingIdentifier = nil
        statusMessage = message
    }

    private func startCooldown() {
        cooldownTask?.cancel()
        codeCooldown = 60
        cooldownTask = Task { [weak self] in
            while let self, self.codeCooldown > 0 {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                self.codeCooldown -= 1
            }
        }
    }
}

/// Signed-in accounts that have not redeemed can enter an invite code.
/// Email and phone use the same entry. `canRedeemInvite` is still stored from
/// the server, and it does not disable this entry. The server still enforces
/// one success per account, the shared pool, and an exact code match.
enum InviteRedeemEntry {
    static func fieldEnabled(isLoggedIn: Bool, inviteRedeemed: Bool, isBusy: Bool) -> Bool {
        isLoggedIn && !inviteRedeemed && !isBusy
    }

    static func submitEnabled(isLoggedIn: Bool, inviteRedeemed: Bool, isBusy: Bool, balanceLoading: Bool, code: String) -> Bool {
        fieldEnabled(isLoggedIn: isLoggedIn, inviteRedeemed: inviteRedeemed, isBusy: isBusy)
            && !balanceLoading
            && !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
