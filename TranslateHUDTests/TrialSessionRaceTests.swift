import Foundation
import XCTest
@testable import TranslateHUD

@MainActor
final class TrialSessionRaceTests: XCTestCase {
    // These tests use their own in-memory vault. The offline host may already
    // have recorded a denied system Keychain read while building its menu.
    override func setUp() {
        super.setUp()
        KeychainGate.resetUserDeniedAccessForTests()
    }

    override func tearDown() {
        KeychainGate.resetUserDeniedAccessForTests()
        super.tearDown()
    }

    private func withSavedLogin(expired: Bool = false, replies: [(Int, String)],
                                check: (TrialAccountStore, RaceKeychain, AuthReplies) async throws -> Void) async throws {
        let name = "TrialAuthRecovery.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let keychain = RaceKeychain()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RaceURLProtocol.self]
        let session = URLSession(configuration: config)
        let server = AuthReplies(replies)
        RaceURLProtocol.handler = { server.handle($0) }
        defer {
            RaceURLProtocol.handler = nil
            session.invalidateAndCancel()
            defaults.removePersistentDomain(forName: name)
        }
        let store = TrialAccountStore(networkSession: session, defaults: defaults, defaultsDomain: name,
            keychain: keychain, gatewayURL: URL(string: "https://auth.example")!,
            proxyBaseURL: "https://proxy.example/v1", deviceID: "isolated", startsQuotaRefresh: false)
        try save("A", defaults: defaults, keychain: keychain, expiresAt: expired ? .distantPast : Date().addingTimeInterval(3600))
        store.restore(refreshAccount: false)
        try await check(store, keychain, server)
        let saved = TrialKeychain.restore(defaults: defaults, domain: name, keychain: keychain)
        XCTAssertEqual(saved.isLoggedIn, store.isLoggedIn)
        XCTAssertEqual(saved.userId, store.userId)
    }

    private let refreshed = (200, #"{"access_token":"renewed","refresh_token":"rotated","sub":"A","expires_in":7200}"#)
    private let account = (200, #"{"userId":"A","displayId":"00037","balanceMicroYuan":45678,"dailyTokens":378,"dailyLimit":3000,"dailyResetsAt":4102444800000,"inviteRedeemed":true}"#)

    func testLockedKeychainAtLaunchDoesNotRequestAnotherLogin() async throws {
        let name = "TrialLockedLaunch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let vault = RaceKeychain()
        try save("A", defaults: defaults, keychain: vault)
        let original = vault.values
        let store = TrialAccountStore(defaults: defaults, defaultsDomain: name, keychain: vault,
                                      deviceID: "isolated", startsQuotaRefresh: false)
        KeychainGate.noteUserDeniedAccess()
        store.restore(refreshAccount: false)
        XCTAssertFalse(store.isLoggedIn)
        XCTAssertTrue(store.savedLoginBlocked)
        XCTAssertNil(store.qualityFeedbackOwner)
        do { _ = try await store.validAccessToken(); XCTFail("No access while locked") }
        catch { XCTAssertEqual(error.localizedDescription, TrialCopy.savedLoginUnavailable) }
        XCTAssertEqual(vault.values, original)
        KeychainGate.resetUserDeniedAccessForTests() // next launch, after unlocking
        store.restore(refreshAccount: false)
        XCTAssertFalse(store.savedLoginBlocked)
        let token = try await store.validAccessToken()
        XCTAssertEqual(token, "access-A")
        XCTAssertEqual(store.userId, "A")
        let generation = store.sessionGeneration
        KeychainGate.noteUserDeniedAccess()
        store.restore(refreshAccount: false)
        XCTAssertEqual(store.sessionGeneration, generation)
        XCTAssertTrue(store.isLoggedIn)
        XCTAssertFalse(store.savedLoginBlocked)
        XCTAssertEqual(vault.values, original)
    }

    func testUncertainRefreshPreservesSavedSession() async throws {
        for response in [(401, "{}"), (401, #"{"error":"unauthorized"}"#), (400, #"{"error":"unknown","error_description":"invalid_grant"}"#),
                         (429, #"{"error":"invalid_grant"}"#), (503, #"{"error":"invalid_grant"}"#),
                         (200, "{"), (200, #"{"access_token":"missing-rotation"}"#),
                         (200, #"{"access_token":"wrong","refresh_token":"wrong","sub":"B"}"#),
                         (0, "")] {
            try await withSavedLogin(expired: true, replies: [response]) { store, vault, server in
                let old = vault.values
                do { _ = try await store.validAccessToken(); XCTFail("must fail closed") }
                catch { XCTAssertFalse(error.localizedDescription.contains("重新登录")) }
                XCTAssertTrue(store.isLoggedIn)
                XCTAssertEqual(store.userId, "A")
                XCTAssertEqual(vault.values, old)
                XCTAssertEqual(server.paths, ["/auth/v1/token"])
            }
        }
    }

    func testOnlyExplicitRefreshRejectionClearsCurrentLogin() async throws {
        for error in ["invalid_grant", "invalid_refresh_token"] {
            try await withSavedLogin(expired: true, replies: [(400, "{\"error\":\"\(error)\"}")]) { store, vault, _ in
                await store.refreshFromServer()
                XCTAssertFalse(store.isLoggedIn)
                XCTAssertTrue(vault.values.isEmpty)
                XCTAssertEqual(store.statusMessage, TrialCopy.authExpired)
            }
        }
    }

    func testDeniedAccountRefreshRotatesOnceAndKeepsTheSameAccount() async throws {
        for code in ["trial_auth", "trial_access_rejected"] {
            let denial = (401, "{\"error\":{\"code\":\"\(code)\"}}")
            try await withSavedLogin(replies: [denial, refreshed, account]) { store, vault, server in
                await store.refreshFromServer()
                XCTAssertEqual(server.paths, ["/v1/trial/account", "/auth/v1/token", "/v1/trial/account"])
                XCTAssertEqual(server.authorizations, ["Bearer access-A", "", "Bearer renewed"])
                XCTAssertEqual(store.userId, "A")
                XCTAssertEqual(store.displayId, "00037")
                XCTAssertEqual(store.balanceMicroYuan, 45678)
                XCTAssertEqual(store.dailyQuota?.used, 378)
                XCTAssertTrue(store.inviteRedeemed)
                XCTAssertTrue(vault.values.values.first?.contains("rotated") == true)
            }
            try await withSavedLogin(replies: [denial, refreshed, denial]) { store, _, server in
                await store.refreshFromServer()
                XCTAssertEqual(server.paths.count, 3)
                XCTAssertTrue(store.isLoggedIn)
                XCTAssertFalse(store.statusMessage.contains("重新登录"))
            }
        }
    }

    func testTransientAccountFailuresPreserveBalanceAndLoginWithoutRefresh() async throws {
        for fail in [(503, #"{"error":{"code":"trial_auth"}}"#), (503, #"{"error":{"code":"trial_auth_unavailable"}}"#),
                     (401, "unrecognized"), (403, "{}"), (429, "{}"), (0, ""),
                     (200, #"{"userId":"B","balanceMicroYuan":1,"displayId":"00999"}"#)] {
            try await withSavedLogin(replies: [account, fail, account]) { store, vault, server in
                await store.refreshFromServer()
                let saved = vault.values
                await store.refreshFromServer()
                XCTAssertTrue(store.isLoggedIn)
                XCTAssertEqual(store.userId, "A")
                XCTAssertEqual(store.balanceMicroYuan, 45678)
                XCTAssertTrue(store.inviteRedeemed)
                XCTAssertEqual(store.dailyQuota?.used, 378)
                XCTAssertEqual(store.displayId, "00037")
                XCTAssertFalse(store.statusMessage.contains("重新登录"))
                XCTAssertEqual(vault.values, saved)
                await store.refreshFromServer()
                XCTAssertEqual(store.balanceState, .loaded)
                XCTAssertEqual(server.paths, Array(repeating: "/v1/trial/account", count: 3))
            }
        }
    }

    func testRedeemRejectionDoesNotResubmitOrDiscardSession() async throws {
        try await withSavedLogin(replies: [(401, #"{"error":{"code":"trial_auth"}}"#), refreshed, account]) { store, _, server in
            store.inviteCode = "original"
            await store.redeemInvite()
            XCTAssertTrue(store.isLoggedIn)
            XCTAssertFalse(store.statusMessage.contains("重新登录"))
            await store.refreshFromServer()
            XCTAssertEqual(server.paths, ["/v1/trial/redeem", "/auth/v1/token", "/v1/trial/account"])
            XCTAssertEqual(store.balanceMicroYuan, 45678)
        }
    }

    func testConcurrentAccessSharesRotatingRefresh() async throws {
        try await withSavedLogin(expired: true, replies: [refreshed]) { store, _, server in
            let group = (0..<12).map { _ in Task { try await store.validAccessToken() } }
            for task in group {
                let value = try await task.value
                XCTAssertEqual(value, "renewed")
            }
            XCTAssertEqual(server.paths, ["/auth/v1/token"])
            XCTAssertTrue(store.isLoggedIn)
        }
    }

    func testRotatedSessionIsNotReusedIfSavingNeedsAnotherAttempt() async throws {
        try await withSavedLogin(expired: true, replies: [refreshed]) { store, vault, server in
            vault.denyWrites = true
            let old = vault.values
            _ = try? await store.validAccessToken()
            XCTAssertTrue(store.isLoggedIn)
            XCTAssertEqual(vault.values, old)
            vault.denyWrites = false
            let value = try await store.validAccessToken()
            XCTAssertEqual(value, "renewed")
            XCTAssertTrue(vault.values.values.first?.contains("rotated") == true)
            XCTAssertEqual(server.paths, ["/auth/v1/token"])
        }
    }

    func testEligibilityDoesNotCarryOverOnAccountSwitchOrRefreshFailure() async throws {
        let name = "TrialEligibility.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let keychain = RaceKeychain()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RaceURLProtocol.self]
        let session = URLSession(configuration: config)
        let server = RaceServer()
        RaceURLProtocol.handler = { server.handle($0) }
        defer { RaceURLProtocol.handler = nil; session.invalidateAndCancel() }
        let store = TrialAccountStore(networkSession: session, defaults: defaults, defaultsDomain: name,
                                      keychain: keychain, gatewayURL: URL(string: "https://auth.example")!,
                                      proxyBaseURL: "https://proxy.example/v1", deviceID: "test", startsQuotaRefresh: false)
        try save("A", defaults: defaults, keychain: keychain)
        store.restore(refreshAccount: false)
        await store.refreshFromServer()
        XCTAssertEqual(store.canRedeemInvite, true)
        try save("B", defaults: defaults, keychain: keychain)
        store.restore(refreshAccount: false)
        XCTAssertNil(store.canRedeemInvite)
        await store.refreshFromServer()
        XCTAssertEqual(store.canRedeemInvite, false)

        try save("A", defaults: defaults, keychain: keychain)
        store.restore(refreshAccount: false)
        await store.refreshFromServer()
        XCTAssertEqual(store.canRedeemInvite, true)
        let seen = expectation(description: "refresh pending")
        server.holdNextPath("/v1/trial/account", seen)
        let refresh = Task { await store.refreshFromServer() }
        await fulfillment(of: [seen], timeout: 5)
        XCTAssertNil(store.canRedeemInvite)
        server.releasePath(status: 503, body: "{}")
        await refresh.value
        XCTAssertNil(store.canRedeemInvite)
    }

    func testChangingIdentifierAfterSendingCodeRequiresNewCode() async throws {
        let name = "TrialCodeChange.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RaceURLProtocol.self]
        let session = URLSession(configuration: config)
        let server = RaceServer()
        RaceURLProtocol.handler = { server.handle($0) }
        defer { RaceURLProtocol.handler = nil; session.invalidateAndCancel() }
        let store = TrialAccountStore(networkSession: session, defaults: defaults, defaultsDomain: name,
                                      keychain: RaceKeychain(), gatewayURL: URL(string: "https://auth.example")!,
                                      proxyBaseURL: "https://proxy.example/v1", deviceID: "test", startsQuotaRefresh: false)
        store.loginIdentifier = "a@example.com"
        await store.sendCode()
        store.loginIdentifier = "b@example.com"
        store.code = "123456"
        await store.login()
        XCTAssertFalse(store.isLoggedIn)
        XCTAssertEqual(store.statusMessage, "请先获取验证码。")
    }

    func testLateSnapshotAndSettlementDoNotReplaceNewAccount() async throws {
        let name = "TrialSessionRaceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let keychain = RaceKeychain()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RaceURLProtocol.self]
        let session = URLSession(configuration: config)
        let server = RaceServer()
        RaceURLProtocol.handler = { server.handle($0) }
        defer { RaceURLProtocol.handler = nil; session.invalidateAndCancel() }
        let store = TrialAccountStore(networkSession: session, defaults: defaults, defaultsDomain: name,
                                      keychain: keychain, gatewayURL: URL(string: "https://auth.example")!,
                                      proxyBaseURL: "https://proxy.example/v1", deviceID: "test", startsQuotaRefresh: false)
        try save("A", defaults: defaults, keychain: keychain)
        store.restore()
        let loadedA = await waitFor { store.userId == "A" && store.balanceState == .loaded }
        XCTAssertTrue(loadedA)
        XCTAssertEqual(store.canRedeemInvite, true)
        let oldGeneration = store.sessionGeneration
        let seen = expectation(description: "A refresh reached server")
        server.holdNextA(seen)
        let oldRefresh = Task { await store.refreshFromServer() }
        await fulfillment(of: [seen], timeout: 5)
        store.logout()
        try save("B", defaults: defaults, keychain: keychain)
        store.restore()
        let loadedB = await waitFor { store.userId == "B" && store.balanceState == .loaded }
        XCTAssertTrue(loadedB)
        XCTAssertEqual(store.canRedeemInvite, false)
        server.releaseA()
        await oldRefresh.value
        XCTAssertEqual(store.userId, "B")
        XCTAssertEqual(store.canRedeemInvite, false)
        XCTAssertEqual(store.balanceMicroYuan, 200)
        XCTAssertEqual(store.dailyQuota?.used, 20)
        let oldQuota = DailyTranslationQuota(used: 99, limit: 2000, resetsAt: .distantFuture)
        store.applySettlement(TrialSettlement(costMicroYuan: 1, chargedMicroYuan: 0, balanceMicroYuan: 7, promptTokens: 1, completionTokens: 1, dailyQuota: oldQuota), generation: oldGeneration)
        XCTAssertEqual(store.balanceMicroYuan, 200)
        XCTAssertEqual(store.dailyQuota?.used, 20)
        store.applySettlement(TrialSettlement(costMicroYuan: 1, chargedMicroYuan: 0, balanceMicroYuan: 190, promptTokens: 1, completionTokens: 1), generation: store.sessionGeneration)
        XCTAssertEqual(store.balanceMicroYuan, 190)
    }

    func testOlderRefreshCannotOverwriteLaterSettlementOrRefresh() async throws {
        let name = "TrialSameAccountRace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let keychain = RaceKeychain()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RaceURLProtocol.self]
        let session = URLSession(configuration: config)
        let server = RaceServer()
        RaceURLProtocol.handler = { server.handle($0) }
        defer { RaceURLProtocol.handler = nil; session.invalidateAndCancel() }
        let store = TrialAccountStore(networkSession: session, defaults: defaults, defaultsDomain: name,
                                      keychain: keychain, gatewayURL: URL(string: "https://auth.example")!,
                                      proxyBaseURL: "https://proxy.example/v1", deviceID: "test", startsQuotaRefresh: false)
        try save("A", defaults: defaults, keychain: keychain)
        store.restore(refreshAccount: false)
        await store.refreshFromServer()

        let beforeSettlement = expectation(description: "older refresh pending before settlement")
        server.holdNextPath("/v1/trial/account", beforeSettlement)
        let staleBeforeSettlement = Task { await store.refreshFromServer() }
        await fulfillment(of: [beforeSettlement], timeout: 5)
        let quota = DailyTranslationQuota(used: 77, limit: 2000, resetsAt: .distantFuture)
        store.applySettlement(TrialSettlement(costMicroYuan: 1, chargedMicroYuan: 0, balanceMicroYuan: 75,
                                              promptTokens: 1, completionTokens: 1, dailyQuota: quota),
                              generation: store.sessionGeneration)
        server.releaseA()
        await staleBeforeSettlement.value
        XCTAssertEqual(store.balanceMicroYuan, 75)
        XCTAssertEqual(store.dailyQuota?.used, 77)
        XCTAssertEqual(store.balanceState, .loaded)

        let beforeRefresh = expectation(description: "older refresh pending before newer refresh")
        server.holdNextPath("/v1/trial/account", beforeRefresh)
        let staleBeforeRefresh = Task { await store.refreshFromServer() }
        await fulfillment(of: [beforeRefresh], timeout: 5)
        await store.refreshFromServer()
        server.releasePath(status: 200, body: "{\"userId\":\"A\",\"balanceMicroYuan\":7,\"dailyTokens\":5,\"dailyLimit\":2000,\"dailyResetsAt\":4102444800000}")
        await staleBeforeRefresh.value
        XCTAssertEqual(store.balanceMicroYuan, 100)
        XCTAssertEqual(store.dailyQuota?.used, 10)
        XCTAssertEqual(store.balanceState, .loaded)

        let beforeFailure = expectation(description: "older refresh pending before newer failure")
        server.holdNextPath("/v1/trial/account", beforeFailure)
        let staleBeforeFailure = Task { await store.refreshFromServer() }
        await fulfillment(of: [beforeFailure], timeout: 5)
        RaceURLProtocol.handler = { $0.respond(status: 503, body: "{}") }
        await store.refreshFromServer()
        XCTAssertEqual(store.balanceState, .failed)
        server.releaseA()
        await staleBeforeFailure.value
        XCTAssertEqual(store.balanceMicroYuan, 100)
        XCTAssertEqual(store.balanceState, .failed)
    }

    func testCancellingLatestRefreshDoesNotLeaveBalanceLoading() async throws {
        let name = "TrialRefreshCancel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let keychain = RaceKeychain()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RaceURLProtocol.self]
        let session = URLSession(configuration: config)
        let server = RaceServer()
        RaceURLProtocol.handler = { server.handle($0) }
        defer { RaceURLProtocol.handler = nil; session.invalidateAndCancel() }
        let store = TrialAccountStore(networkSession: session, defaults: defaults, defaultsDomain: name,
                                      keychain: keychain, gatewayURL: URL(string: "https://auth.example")!,
                                      proxyBaseURL: "https://proxy.example/v1", deviceID: "test", startsQuotaRefresh: false)
        try save("A", defaults: defaults, keychain: keychain)
        store.restore(refreshAccount: false)
        await store.refreshFromServer()
        XCTAssertEqual(store.balanceState, .loaded)
        let pending = expectation(description: "latest refresh pending")
        server.holdNextPath("/v1/trial/account", pending)
        let refresh = Task { await store.refreshFromServer() }
        await fulfillment(of: [pending], timeout: 5)
        refresh.cancel()
        await refresh.value
        XCTAssertEqual(store.balanceState, .loaded)
        XCTAssertEqual(store.balanceMicroYuan, 100)
        server.releaseA()
    }

    func testLateTokenRefreshCannotRestoreOrLogOutAnotherAccount() async throws {
        for status in [200, 401] {
            let name = "TrialRefreshRace.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let keychain = RaceKeychain()
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [RaceURLProtocol.self]
            let session = URLSession(configuration: config)
            let server = RaceServer()
            RaceURLProtocol.handler = { server.handle($0) }
            let store = TrialAccountStore(networkSession: session, defaults: defaults, defaultsDomain: name,
                                          keychain: keychain, gatewayURL: URL(string: "https://auth.example")!,
                                          proxyBaseURL: "https://proxy.example/v1", deviceID: "test", startsQuotaRefresh: false)
            try save("A", defaults: defaults, keychain: keychain, expiresAt: .distantPast)
            store.restore(refreshAccount: false)
            let seen = expectation(description: "token refresh pending \(status)")
            server.holdNextPath("/auth/v1/token", seen)
            let task = Task { try await store.validAccessToken() }
            await fulfillment(of: [seen], timeout: 5)
            store.logout()
            try save("B", defaults: defaults, keychain: keychain)
            store.restore(refreshAccount: false)
            server.releasePath(status: status, body: "{\"access_token\":\"new-A\",\"refresh_token\":\"new-refresh-A\",\"sub\":\"A\",\"expires_in\":3600}")
            do { _ = try await task.value; XCTFail("stale refresh should be cancelled") } catch is CancellationError {} catch { XCTFail("unexpected error: \(error)") }
            XCTAssertTrue(store.isLoggedIn)
            XCTAssertEqual(store.userId, "B")
            XCTAssertEqual(TrialKeychain.restore(defaults: defaults, domain: name, keychain: keychain).userId, "B")
            session.invalidateAndCancel()
            RaceURLProtocol.handler = nil
        }
    }

    func testLateLoginResponseCannotUndoLogout() async throws {
        let name = "TrialLoginRace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let keychain = RaceKeychain()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RaceURLProtocol.self]
        let session = URLSession(configuration: config)
        let server = RaceServer()
        RaceURLProtocol.handler = { server.handle($0) }
        defer { RaceURLProtocol.handler = nil; session.invalidateAndCancel() }
        let store = TrialAccountStore(networkSession: session, defaults: defaults, defaultsDomain: name,
                                      keychain: keychain, gatewayURL: URL(string: "https://auth.example")!,
                                      proxyBaseURL: "https://proxy.example/v1", deviceID: "test", startsQuotaRefresh: false)
        store.loginIdentifier = "13800138000"
        await store.sendCode()
        store.code = "123456"
        let seen = expectation(description: "login pending")
        server.holdNextPath("/auth/v1/signin", seen)
        let task = Task { await store.login() }
        await fulfillment(of: [seen], timeout: 5)
        store.logout()
        server.releasePath(status: 200, body: "{\"access_token\":\"access-A\",\"refresh_token\":\"refresh-A\",\"sub\":\"A\",\"expires_in\":3600}")
        await task.value
        XCTAssertFalse(store.isLoggedIn)
        XCTAssertEqual(store.userId, "")
        XCTAssertFalse(TrialKeychain.restore(defaults: defaults, domain: name, keychain: keychain).isLoggedIn)
    }

    private func save(_ id: String, defaults: UserDefaults, keychain: RaceKeychain, expiresAt: Date = Date().addingTimeInterval(3600)) throws {
        try TrialKeychain.write(accessToken: "access-\(id)", refreshToken: "refresh-\(id)", userId: id,
                                maskedPhone: "", expiresAt: expiresAt, defaults: defaults, keychain: keychain)
    }

    private func waitFor(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

private final class AuthReplies: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [(Int, String)]
    private var calls: [(String, String)] = []
    init(_ replies: [(Int, String)]) { self.replies = replies }
    var paths: [String] { lock.withLock { calls.map(\.0) } }
    var authorizations: [String] { lock.withLock { calls.map(\.1) } }
    func handle(_ r: RaceURLProtocol) {
        let (status, body) = lock.withLock {
            calls.append((r.request.url!.path, r.request.value(forHTTPHeaderField: "Authorization") ?? ""))
            return replies.isEmpty ? (500, "{}") : replies.removeFirst()
        }
        if status == 0 {
            r.client?.urlProtocol(r, didFailWithError: URLError(.timedOut))
        } else {
            r.respond(status: status, body: body)
        }
    }
}

private final class RaceKeychain: KeychainStoring {
    var values: [String: String] = [:]
    var denyWrites = false
    func lookup(_ key: String) -> KeychainLookup { values[key].map(KeychainLookup.found) ?? .missing }
    func set(_ value: String, forKey key: String) throws {
        if denyWrites { throw TrialKeychainError.incompleteSession }
        values[key] = value
    }
    func delete(_ key: String) { values.removeValue(forKey: key) }
}

private final class RaceServer: @unchecked Sendable {
    private let lock = NSLock()
    private var holdA = false
    private var pending: RaceURLProtocol?
    private var seen: XCTestExpectation?
    private var heldPath: String?
    func holdNextA(_ expectation: XCTestExpectation) { lock.lock(); holdA = true; seen = expectation; lock.unlock() }
    func releaseA() { lock.lock(); let item = pending; pending = nil; lock.unlock(); item?.respond(id: "A") }
    func holdNextPath(_ path: String, _ expectation: XCTestExpectation) { lock.lock(); heldPath = path; seen = expectation; lock.unlock() }
    func releasePath(status: Int, body: String) { lock.lock(); let item = pending; pending = nil; lock.unlock(); item?.respond(status: status, body: body) }
    func handle(_ request: RaceURLProtocol) {
        let id = request.request.value(forHTTPHeaderField: "Authorization") == "Bearer access-B" ? "B" : "A"
        let path = request.request.url?.path ?? ""
        lock.lock()
        if (id == "A" && holdA) || heldPath == path {
            holdA = false; heldPath = nil; pending = request; let expectation = seen; seen = nil
            lock.unlock(); expectation?.fulfill(); return
        }
        lock.unlock()
        if path == "/auth/v1/verification" { request.respond(status: 200, body: "{\"verification_id\":\"ticket\",\"is_user\":true}"); return }
        if path == "/auth/v1/verification/verify" { request.respond(status: 200, body: "{\"verification_token\":\"verified\"}"); return }
        request.respond(id: id)
    }
}

private final class RaceURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((RaceURLProtocol) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.handler?(self) }
    override func stopLoading() {}
    func respond(id: String) {
        let amount = id == "B" ? 200 : 100
        let used = id == "B" ? 20 : 10
        let eligible = id == "A" ? "true" : "false"
        let body = "{\"userId\":\"\(id)\",\"balanceMicroYuan\":\(amount),\"dailyTokens\":\(used),\"dailyLimit\":2000,\"dailyResetsAt\":4102444800000,\"canRedeemInvite\":\(eligible)}"
        respond(status: 200, body: body)
    }
    func respond(status: Int, body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
