#if TRANSLATEHUD_LOCAL_FAILURES
import AppKit
import XCTest
@testable import TranslateHUD

@MainActor
final class LocalFailureStoreTests: XCTestCase {
    func testRecordingRequiresInstalledTestBuildAndMatchingHost() async {
        let build = UUID().uuidString
        func enabled(_ local: String?, updates: String? = "NO", path: String = "/Applications/TranslateHUD.app") -> Bool {
            LocalFailureStore.permitted(bundleID: "com.qi.TranslateHUD", path: path, updates: updates, build: build, local: local)
        }
        XCTAssertNil(LocalFailureStore.live)
        XCTAssertTrue(enabled(build))
        XCTAssertFalse(enabled(UUID().uuidString))
        XCTAssertFalse(enabled(nil))
        XCTAssertFalse(enabled(build, updates: nil))
        XCTAssertFalse(enabled(build, updates: "YES"))
        XCTAssertFalse(enabled(build, path: "/tmp/TranslateHUD.app"))
        XCTAssertFalse(LocalFailureStore.permitted(bundleID: "com.qi.TranslateHUD",
            path: "/Applications/TranslateHUD.app", updates: "NO", build: "", local: ""))
    }

    func testAttemptSnapshotsArePrivateRetainedAndDoNotEmbedProviderMessages() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let store = LocalFailureStore(root: root)
        let input = String(repeating: "Long text.\n", count: 5000)
        let session = LocalFailureSession(store: store, original: input)
        let secret = "PROVIDER_PRIVATE_MARKER"
        let failures: [(Error, String)] = [
            (TranslationError.http(code: 429, body: "{\"error\":{\"code\":\"trial_daily_limit\",\"message\":\"\(secret)\"}}"), "quota"),
            (TranslationError.service(secret), "unavailable"),
            (TranslationError.qualityFailures([.echoedInput]), "quality"),
            (TranslationError.http(code: 413, body: secret), "length"),
            (TranslationError.parse("译文数量与原文不一致"), "invariant"),
            (TranslationError.parse("空译文"), "empty_output"),
            (ScreenshotUnconfirmedFailure(stage: .itemMapping), "parse"),
            (URLError(.networkConnectionLost), "network"),
            (TranslationTimeoutError(reason: .total), "timeout")
        ]
        for (error, _) in failures {
            let id = UUID()
            for _ in 0..<2 {
                session.translation(error, id: id, surface: .selectionTranslate, target: .chinese)
            }
        }
        session.translation(URLError(.cancelled), id: UUID(), surface: .selectionTranslate, target: .chinese)
        store.flush()
        let folder = try XCTUnwrap(fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
        func permissions(_ file: URL) throws -> Int? {
            try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        }
        XCTAssertEqual(try permissions(root), 0o700)
        XCTAssertEqual(try permissions(folder), 0o700)
        let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, failures.count)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let records = try files.map { path in
            XCTAssertEqual(try permissions(path), 0o600)
            let bytes = try Data(contentsOf: path)
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(secret))
            let record = try decoder.decode(LocalFailureRecord.self, from: bytes)
            XCTAssertEqual(record.original, input)
            XCTAssertFalse(record.hasScreenshot)
            XCTAssertFalse(record.reason.isEmpty)
            return record
        }
        XCTAssertEqual(records.map(\.category).sorted(), failures.map(\.1).sorted())
        XCTAssertTrue(records.contains { $0.reason == TranslationValidator.Failure.echoedInput.explanation })
        let old = try XCTUnwrap(files.first)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: old.path)
        let reopened = LocalFailureStore(root: root)
        LocalFailureSession(store: reopened).capture(ScreenCaptureService.CaptureError.noScreenRecordingPermission)
        reopened.flush()
        XCTAssertTrue(fm.fileExists(atPath: old.path))
        XCTAssertEqual(try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).count, 2)
    }

    func testPreflightSkipsFallbackAndCancellationAndNeverFollowsLinkedRoot() async throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: parent) }
        let root = parent.appendingPathComponent("history")
        let store = LocalFailureStore(root: root)
        let session = LocalFailureSession(store: store)
        session.selection(.confirmedEmpty)
        session.selection(.cancelled)
        session.capture(ScreenCaptureService.CaptureError.userCancelled)
        store.flush()
        XCTAssertFalse(fm.fileExists(atPath: root.path))
        let unrelated = parent.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: unrelated, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: root, withDestinationURL: unrelated)
        session.selection(.timedOut)
        store.flush()
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: unrelated.path).isEmpty)
    }
}
#endif
