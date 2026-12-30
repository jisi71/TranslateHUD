import XCTest
@testable import TranslateHUD

@MainActor
final class UpdateVersionTests: XCTestCase {
    private let installed = UpdateVersion(number: "1.2.9", build: "99")!
    private let release = UpdateVersion(number: "1.2.10", build: "100")!

    private func feed(_ items: String) -> Data {
        Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <rss xmlns:s="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
          <channel>\(items)</channel>
        </rss>
        """.utf8)
    }

    private func item(_ version: String, _ build: String, channel: String = "", os: String = "macos") -> String {
        """
        <item><s:version>\(build)</s:version><s:shortVersionString>\(version)</s:shortVersionString>
        \(channel)<enclosure url="https://example.invalid/app.zip" s:os="\(os)" /></item>
        """
    }

    private func policy(_ flag: UpdatePolicy.AnyFlag = .text("NO"), signed: Bool = true,
                        debug: Bool = false, url: String = UpdatePolicy.defaultFeedURL) -> UpdatePolicy.Decision {
        UpdatePolicy.decide(.init(updatesEnabledFlag: flag, publicKey: "", feedURL: url,
                                  isDebugBuild: debug, isDeveloperIDSigned: signed))
    }

    func testReadOnlyVersionLookupCannotEnableInstallation() {
        let local = policy()
        XCTAssertFalse(local.isEnabled)
        XCTAssertNil(local.feedURL)
        XCTAssertEqual(local.versionInfoURL?.absoluteString, UpdatePolicy.defaultFeedURL)
        XCTAssertNil(policy(signed: false).versionInfoURL)
        XCTAssertNil(policy(debug: true).versionInfoURL)
        XCTAssertNil(policy(.missing).versionInfoURL)
        XCTAssertNil(policy(.text("invalid")).versionInfoURL)
        XCTAssertNil(policy(url: "https://user@example.invalid/appcast.xml").versionInfoURL)
        XCTAssertNil(policy(url: "http://example.invalid/appcast.xml").versionInfoURL)
        XCTAssertNil(policy(.bool(true)).versionInfoURL)
    }

    func testInstalledBuildAndReleaseFeedUseTheApplicationConfiguration() throws {
        let version = try XCTUnwrap(UpdateVersion.installed)
        let info = Bundle.main.infoDictionary
        XCTAssertEqual(version.number, info?["CFBundleShortVersionString"] as? String)
        XCTAssertEqual(String(version.build), info?["CFBundleVersion"] as? String)
        let signed = UpdatePolicy.decide(.init(
            updatesEnabledFlag: .bool(true), publicKey: Data(repeating: 1, count: 32).base64EncodedString(),
            feedURL: "https://example.invalid/releases.xml", isDebugBuild: false, isDeveloperIDSigned: true
        ))
        XCTAssertTrue(signed.isEnabled)
        XCTAssertEqual(signed.versionInfoURL?.absoluteString, "https://example.invalid/releases.xml")
    }

    func testLatestStableMacVersionUsesNumericBuildOrder() throws {
        let data = feed(item("2.0", "101", channel: "<s:channel>beta</s:channel>") +
                        item("1.2.9", "99") + item("1.2.10", "100") +
                        item("3.0", "130", os: "windows") + item("1.0", "5"))
        XCTAssertEqual(try UpdateVersionFeed.latest(in: data), release)
    }

    func testInvalidFeedDoesNotClaimAnOldBuildIsCurrent() {
        for data in [feed(""), Data("<html>offline</html>".utf8),
                     feed(item("1.2.10", "bad") + item("1.2.9", "99")),
                     feed(item("", "100")), feed("<item/>" + item("1.2.9", "99")),
                     feed(item("1.2.9", "99", channel: "<s:channel>beta</s:channel>"))] {
            XCTAssertThrowsError(try UpdateVersionFeed.latest(in: data))
        }
    }

    func testOnlyExactMatchShowsUpToDate() {
        let model = UpdateVersionModel(installed: installed, policy: policy())
        model.receive(installed)
        XCTAssertEqual(model.status, .current)
        for other in [release, UpdateVersion(number: "1.2.9", build: "100")!,
                      UpdateVersion(number: "1.2.8", build: "98")!] {
            model.receive(other)
            XCTAssertEqual(model.status, .different(other))
        }
        model.receive(nil)
        XCTAssertEqual(model.status, .failed)
        XCTAssertEqual(model.installed, installed)
    }

    func testFailureThenManualRetryAndConcurrentChecks() async {
        var calls = 0
        let model = UpdateVersionModel(installed: installed, policy: policy()) { [release] _ in
            calls += 1
            if calls == 1 { throw URLError(.timedOut) }
            return release
        }
        let first = model.refresh()
        model.refresh()
        XCTAssertEqual(model.status, .checking)
        await first?.value
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(model.status, .failed)
        await model.refresh()?.value
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(model.status, .different(release))
    }

    func testSparkleResultWinsOverObsoleteInFlightRequest() async {
        let model = UpdateVersionModel(installed: installed, policy: policy()) { [installed] _ in installed }
        let pending = model.refresh()
        model.receive(release)
        await pending?.value
        XCTAssertEqual(model.status, .different(release))
    }

    func testDisabledBuildDoesNotSendRequests() {
        let model = UpdateVersionModel(installed: installed, policy: policy(debug: true)) { _ in
            XCTFail("Unexpected network access")
            throw URLError(.badURL)
        }
        XCTAssertNil(model.refresh())
        XCTAssertEqual(model.status, .unavailable)
    }

    func testDisplayIncludesBuildAndLocalizesStatus() throws {
        let domain = "TranslateHUD.UpdateVersionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let language = InterfaceLanguageStore(defaults: defaults)
        language.language = .chinese
        XCTAssertEqual(installed.display(in: language), "1.2.9（构建 99）")
        language.language = .english
        XCTAssertEqual(installed.display(in: language), "1.2.9 (build 99)")
        XCTAssertEqual(language.text("已是最新版本"), "Up to date")
        XCTAssertEqual(language.text("最新版本"), "Latest version")
    }
}
