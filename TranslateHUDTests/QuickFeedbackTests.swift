import AppKit
import SwiftUI
import XCTest
@testable import TranslateHUD

@MainActor
final class QuickFeedbackTests: XCTestCase {
    private let owner = QualityFeedbackOwner(accountID: "offline-test-account", generation: UUID())

    private func screenshot() -> NSImage {
        NSImage(size: NSSize(width: 820, height: 360), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            ("Review the final draft before Friday." as NSString).draw(at: NSPoint(x: 40, y: 140),
                withAttributes: [.font: NSFont.systemFont(ofSize: 30), .foregroundColor: NSColor.black])
            return true
        }
    }

    private func result(_ owner: QualityFeedbackOwner?, screenshot: Bool = true) -> QuickFeedback {
        let text = "Review the final draft before Friday."
        let plan = ScreenshotTranslationPlan(blocks: [.text(runs: [.init(text: text, isStrong: false)], heading: nil)])
        return QuickFeedback(id: UUID(), owner: owner, kind: .quality, screenshot: screenshot,
                             source: screenshot ? plan.originalMarkdown : text,
                             translation: "请在周五前审阅终稿。", target: .chinese)
    }

    private func waitUntil(_ check: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<250 {
            if check() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Expected local state not reached", file: file, line: line)
    }

    private func transport(_ enabled: Bool = true, fail: Bool = false, rejection: Int? = nil) -> ReportTransport {
        ReportTransport(owner: owner.accountID, enabled: enabled, fail: fail, rejection: rejection)
    }

    private func preview(_ report: QuickFeedback, image: NSImage?, fake: ReportTransport) -> QualityFeedbackPreview {
        let account = owner
        return QualityFeedbackPreview(report: report, image: image, transport: fake, currentOwner: { account },
                                      token: { "synthetic-test-token" })
    }

    private func packet(_ model: QualityFeedbackPreview) throws -> [String: Any] {
        let data = try XCTUnwrap(model.snapshot).body
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testAllSignedInAccountsCanConfirmOnlyAfterOpeningTheirOwnPreview() async throws {
        for account in [owner, QualityFeedbackOwner(accountID: "another-account", generation: UUID())] {
            let service = ReportTransport(owner: account.accountID, enabled: true, fail: false, rejection: nil)
            let model = QualityFeedbackPreview(report: result(account), image: screenshot(), transport: service,
                currentOwner: { account }, token: { "offline" })
            let before = await service.checkCount
            XCTAssertEqual(before, 0)
            model.confirm()
            XCTAssertEqual(model.phase, .preview)
            model.open()
            await waitUntil { model.phase == .ready }
            let opened = await service.posts
            XCTAssertTrue(opened.isEmpty)
            XCTAssertEqual(try packet(model)["ownerID"] as? String, account.accountID)
            model.setScreenshot(false)
            model.confirm()
            await waitUntil { model.phase == .submitted }
            let posts = await service.posts
            XCTAssertEqual(posts.count, 1)
        }
    }

    func testLockedLoginFeedbackDoesNotCheckPermissionsOrRequestSignIn() async {
        let service = transport()
        let model = QualityFeedbackPreview(report: result(nil), image: screenshot(), transport: service,
            currentOwner: { nil }, token: { XCTFail("No credentials available"); return "" })
        model.open(savedLoginBlocked: true)
        XCTAssertEqual(model.phase, .capabilityUnavailable)
        XCTAssertEqual(model.message, InterfaceLanguageStore.shared.text(TrialCopy.savedLoginUnavailable))
        model.confirm()
        let checks = await service.checkCount
        let posts = await service.posts
        XCTAssertEqual(checks, 0)
        XCTAssertTrue(posts.isEmpty)
    }

    func testUnsignedOrStaleFeedbackCannotAdoptAnotherLoginOrSubmit() async {
        let service = transport()
        let current = QualityFeedbackOwner(accountID: owner.accountID, generation: UUID())
        for session in [nil, owner] as [QualityFeedbackOwner?] {
            let model = QualityFeedbackPreview(report: result(session), image: screenshot(), transport: service,
                currentOwner: { session == nil ? nil : current }, token: { XCTFail("Wrong login"); return "" })
            model.open()
            XCTAssertEqual(model.phase, .capabilityUnavailable)
            XCTAssertTrue(model.message.contains("登录") || model.message.contains("Sign in"))
            model.confirm()
        }
        let checks = await service.checkCount
        let posts = await service.posts
        XCTAssertEqual(checks, 0)
        XCTAssertTrue(posts.isEmpty)
        for wrongOwner in [true, false] {
            let unavailable = ReportTransport(owner: wrongOwner ? "different" : owner.accountID, enabled: true,
                                              fail: false, rejection: nil, offline: !wrongOwner)
            let model = preview(result(owner), image: nil, fake: unavailable)
            model.open()
            await waitUntil { model.phase == .capabilityUnavailable }
            model.confirm()
            let sent = await unavailable.posts
            XCTAssertTrue(sent.isEmpty)
        }
    }

    func testLegacyWarningWithoutAnAttachmentUsesTheOriginalContract() async throws {
        let service = transport(false)
        let warning = try XCTUnwrap(TranslationSoftWarning.make(sources: ["Open the files and review the changes."],
            candidates: ["打开文件。"], target: .chinese, failures: [[.underTranslated]], model: "offline", origin: "test"))
        let report = QuickFeedback(id: warning.resultID, owner: owner, kind: .warning, screenshot: true,
            source: warning.displaySources[0], translation: warning.outputs[0], target: .chinese, warning: warning)
        let model = preview(report, image: nil, fake: service)
        model.open()
        await waitUntil { model.phase == .ready }
        XCTAssertFalse(model.includesScreenshot)
        XCTAssertEqual(try packet(model)["schemaVersion"] as? Int, 1)
        XCTAssertNil(try packet(model)["screenshot"])
        model.confirm()
        await waitUntil { model.phase == .submitted }
        let posts = await service.posts
        XCTAssertEqual(posts.count, 1)
    }

    func testScreenshotPathsPatternsAndEntitiesSurviveOneDisplayPass() async throws {
        let original = #"Open C:\work\file_v2.txt or \\host\share. Match \d+\. [A]* &amp; | <tag>."#
        let translation = #"打开 C:\工作\file_v2.txt 或 \\host\share。匹配 \d+\. [A]* &amp; | <tag>。"#
        let plan = ScreenshotTranslationPlan(blocks: [.text(runs: [.init(text: original, isStrong: false)], heading: nil)])
        let source = ScreenshotSourceState(plan: plan)
        let account = owner
        source.progress.feedbackOwnerAtStart = { account }
        let translator = ScreenshotPlanTranslator(base: ReportTranslator(output: translation), plan: plan)
        source.progress.startStreaming(translator: translator, original: plan.originalMarkdown, target: .chinese)
        await waitUntil { source.progress.feedbackResult != nil }
        let result = try XCTUnwrap(source.progress.feedbackResult)
        XCTAssertEqual(result.kind, .quality)
        let model = preview(result, image: nil, fake: transport())
        XCTAssertEqual(model.report.previewSource, original)
        XCTAssertEqual(model.report.previewTranslation, translation)
        let comment = #"literal \. and **text**"#
        model.setComment(comment)
        let data = try packet(model)
        let content = try XCTUnwrap(data["content"] as? [String: Any])
        XCTAssertEqual(content["source"] as? String, original)
        XCTAssertEqual(content["translation"] as? String, translation)
        XCTAssertEqual(data["comment"] as? String, comment)
        XCTAssertEqual(result.source, plan.originalMarkdown)
        XCTAssertEqual(result.translation, source.progress.displayedTranslation)
        try exportSynthetic(XCTUnwrap(model.snapshot), suffix: "-literal")
    }

    func testTableFeedbackKeepsVisibleCellOrderBlanksAndLiteralPipes() throws {
        let rows = [["🔎 Name", "File", "Flag"], ["A|B", #"C:\x\a_b.txt"#, ""], ["", #"\."#, "v2.0"]]
        let translated = [["🔎 名称", "文件", "标记"], ["甲|乙", #"C:\x\a_b.txt"#, ""], ["", #"\."#, "v2.0"]]
        func markdown(_ cells: [[String]]) -> String {
            ScreenshotTranslationPlan(blocks: [.table(rows: cells, spans: [
                .init(row: 1, column: 0, rowCount: 2, columnCount: 1)
            ])]).originalMarkdown
        }
        func expected(_ cells: [[String]]) -> String {
            cells.map { $0.joined(separator: "\t") }.joined(separator: "\n")
        }
        let original = markdown(rows)
        let output = markdown(translated)
        XCTAssertTrue(original.contains("| --- |"))
        let report = QuickFeedback(id: UUID(), owner: owner, kind: .quality, screenshot: true,
                                   source: original, translation: output, target: .chinese)
        let model = preview(report, image: nil, fake: transport())
        let content = try XCTUnwrap(packet(model)["content"] as? [String: Any])
        XCTAssertEqual(content["source"] as? String, expected(rows))
        XCTAssertEqual(content["translation"] as? String, expected(translated))
        XCTAssertEqual(model.report.previewSource, expected(rows))
        XCTAssertEqual(model.report.previewTranslation, expected(translated))
        XCTAssertEqual(report.source, original)
        XCTAssertEqual(report.translation, output)
    }

    func testSelectionFeedbackIncludesListMarkersAndCodeButExcludesHiddenLinkTarget() throws {
        let original = #"""
        # Check **paths**
        - [Read](https://invalid.example/private)
        - Use `\d+\.`
        ```text
        C:\dir\a_b.txt | x\.y
        ```
        """#
        let output = #"**查看** `\\server\docs` 和 [帮助](https://invalid.example/hidden)"#
        let report = QuickFeedback(id: UUID(), owner: owner, kind: .quality, screenshot: false,
                                   source: original, translation: output, target: .chinese)
        let model = preview(report, image: nil, fake: transport())
        let content = try XCTUnwrap(packet(model)["content"] as? [String: Any])
        let text = try XCTUnwrap(content["source"] as? String)
        XCTAssertTrue(text.hasPrefix("Check paths"))
        XCTAssertTrue(text.contains("• Read"))
        XCTAssertTrue(text.contains(#"• Use \d+\."#))
        XCTAssertTrue(text.contains(#"C:\dir\a_b.txt | x\.y"#))
        XCTAssertFalse(text.contains("`"))
        XCTAssertEqual(content["translation"] as? String, #"查看 \\server\docs 和 帮助"#)
        XCTAssertFalse(model.previewText.contains("invalid.example"))
        XCTAssertFalse(String(decoding: try XCTUnwrap(model.snapshot).body, as: UTF8.self).contains("invalid.example"))
    }

    func testUnformattedRecognitionFailurePreservesEveryOriginalBackslash() throws {
        let p = TranslationProgress()
        let account = owner
        p.failureSurface = .screenshotOCRTranslate
        p.feedbackOwnerAtStart = { account }
        let raw = #"**OCR** \. \\server\share \[1\] &amp; &#124;"#
        p.finishWithoutTranslation(error: "private", recognizedText: raw, reason: .separation)
        let model = preview(try XCTUnwrap(p.feedbackResult), image: nil, fake: transport())
        XCTAssertEqual(model.report.previewSource, raw)
        let content = try XCTUnwrap(packet(model)["content"] as? [String: Any])
        XCTAssertEqual(content["source"] as? String, raw)
        XCTAssertEqual(content["translation"] as? String, "")
    }

    func testPartialFeedbackRendersStreamAndTableDraftOnlyOnce() throws {
        let request = TranslationProgress.FeedbackRequest(id: UUID(), owner: owner, screenshot: true,
            source: #"**Build** 1\.2"#, target: .chinese, recognition: .unspecified)
        let stream = try XCTUnwrap(request.finish(.timedOut, previous: .streaming(partial: #"版本 1\.2，路径 C:\\tmp"#),
            tablePreview: nil, error: TranslationTimeoutError(), warning: nil))
        let table = try XCTUnwrap(request.finish(.failed("private"), previous: .loading,
            tablePreview: "| 项目 | 值 |\n| --- | --- |\n| **甲** | 1\\.2 |", error: nil, warning: nil))
        for (report, expected) in [(stream, #"版本 1.2，路径 C:\tmp"#), (table, "项目\t值\n甲\t1.2")] {
            let model = preview(report, image: nil, fake: transport())
            let content = try XCTUnwrap(packet(model)["content"] as? [String: Any])
            XCTAssertEqual(content["source"] as? String, "Build 1.2")
            XCTAssertEqual(content["translation"] as? String, expected)
            XCTAssertTrue(model.previewText.contains(expected))
            XCTAssertFalse(model.previewText.contains("private"))
        }
    }

    func testWarningBothSchemasUseVisibleSlotsAndUnmodifiedProviderDiagnostics() throws {
        let warning = try XCTUnwrap(TranslationSoftWarning.make(
            sources: [#"input \. **raw**"#], candidates: [#"output \. **raw**"#], target: .chinese,
            failures: [[.underTranslated]], model: "synthetic", origin: "test",
            outputs: [#"**输出** \\\. 1\.2"#], displaySources: [#"**Input** \\\. 1\.2"#]))
        let report = QuickFeedback(id: warning.resultID, owner: owner, kind: .warning, screenshot: true,
                                   source: warning.displaySources[0], translation: warning.outputs[0],
                                   target: .chinese, warning: warning)
        let model = preview(report, image: screenshot(), fake: transport())
        let content = try XCTUnwrap(packet(model)["content"] as? [String: Any])
        let nested = try XCTUnwrap(content["warning"] as? [String: Any])
        XCTAssertEqual(model.report.previewSource, #"Input \. 1.2"#)
        XCTAssertEqual(model.report.previewTranslation, #"输出 \. 1.2"#)
        XCTAssertEqual(nested["displaySources"] as? [String], [#"Input \. 1.2"#])
        XCTAssertEqual(nested["displayCandidates"] as? [String], [#"输出 \. 1.2"#])
        XCTAssertEqual(nested["sourceItems"] as? [String], warning.sourceItems)
        XCTAssertEqual(nested["providerCandidates"] as? [String], warning.providerCandidates)
        model.setScreenshot(false)
        XCTAssertEqual(try packet(model) as NSDictionary, nested as NSDictionary)
        XCTAssertEqual(model.snapshot?.body, try QualityFeedbackSnapshot(warning: warning, owner: owner).body)
        model.setScreenshot(true)
        model.setScreenshot(false)
        XCTAssertEqual(try packet(model) as NSDictionary, nested as NSDictionary)
    }

    func testScreenshotIsOptOutAndPreviewCannotSubmit() async throws {
        let service = transport()
        let model = preview(result(owner), image: screenshot(), fake: service)
        XCTAssertTrue(model.includesScreenshot)
        XCTAssertNotNil(model.snapshot)
        model.open()
        await waitUntil { model.phase == .ready }
        let before = await service.posts
        XCTAssertEqual(before.count, 0)
        let attached = try XCTUnwrap(model.snapshot)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: attached.body) as? [String: Any])
        let jpeg = try XCTUnwrap(json["screenshot"] as? [String:String])
        let data = try XCTUnwrap(jpeg["data"].flatMap { Data(base64Encoded: $0) })
        XCTAssertLessThanOrEqual(data.count,150 * 1024)
        XCTAssertNotNil(NSImage(data:data))
        XCTAssertEqual(json["schemaVersion"] as? Int, 2)
        model.setComment("One term was missed")
        model.setScreenshot(false)
        let removed = try XCTUnwrap(model.snapshot)
        model.confirm()
        model.confirm()
        await waitUntil { model.phase == .submitted }
        let sent = await service.posts
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first, removed.body)
        XCTAssertNotEqual(attached.digest, removed.digest)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: removed.body) as? [String:Any])
        XCTAssertTrue(body["screenshot"] is NSNull)
        XCTAssertEqual(body["comment"] as? String,"One term was missed")
        XCTAssertFalse(String(decoding: removed.body, as: UTF8.self).contains(jpeg["data"]!))
    }

    func testScreenshotPreviewAndSentBytesAreIdenticalEvenOnManualRetry() async throws {
        let service = transport(fail:true)
        let model = preview(result(owner),image:screenshot(),fake:service)
        model.open()
        await waitUntil { model.phase == .ready }
        let approved = try XCTUnwrap(model.snapshot)
        model.confirm()
        await waitUntil { model.phase == .failed }
        model.setScreenshot(false)
        model.setComment("different")
        XCTAssertTrue(model.includesScreenshot)
        XCTAssertEqual(model.comment,"")
        let sent = await service.posts
        XCTAssertEqual(sent,[approved.body])
        model.confirm()
        await waitUntil { model.phase == .submitted }
        let retried = await service.posts
        XCTAssertEqual(retried,[approved.body,approved.body])
        try exportSynthetic(approved, suffix: "")
    }

    private func exportSynthetic(_ approved: QualityFeedbackSnapshot, suffix: String) throws {
        // Optional cross-language verification of synthetic tests only.
        if let path = ProcessInfo.processInfo.environment["TRANSLATEHUD_SYNTHETIC_REPORT_OUTPUT"] {
            XCTAssertTrue(path.hasSuffix(".json"))
            guard path.hasSuffix(".json") else { return }
            let output = URL(fileURLWithPath: String(path.dropLast(5)) + suffix + ".json").standardizedFileURL
            try approved.body.write(to:output,options:.withoutOverwriting)
        }
    }

    func testSelectionStreamUsesVisibleSourceAndExcludesContext() async throws {
        let p = TranslationProgress()
        let account = owner
        p.feedbackOwnerAtStart = { account }
        p.startStreaming(translator: ReportPartial(), original: "Internal marker", target: .chinese,
                         context: .init(before: "private-before", after: "private-after"),
                         feedbackSource: "The selected phrase.")
        await waitUntil { p.feedbackResult != nil }
        let model = preview(try XCTUnwrap(p.feedbackResult), image: nil, fake: transport())
        let approved = try XCTUnwrap(model.snapshot)
        let body = String(decoding: approved.body, as: UTF8.self)
        XCTAssertTrue(body.contains("The selected phrase."))
        XCTAssertFalse(body.contains("private-"))
        XCTAssertFalse(body.contains("Internal marker"))
        try exportSynthetic(approved, suffix: "-selection")
    }

    func testDefinitiveRejectionPreventsBlindRetry() async {
        for status in [400, 401, 403, 409, 413, 429] {
            let fake = transport(rejection: status)
            let model = preview(result(owner), image: screenshot(), fake: fake)
            model.open()
            await waitUntil { model.phase == .ready }
            model.confirm()
            await waitUntil { model.phase != .submitting }
            XCTAssertEqual(model.phase, status == 413 ? .adjust : .capabilityUnavailable)
            model.confirm()
            let posts = await fake.posts
            XCTAssertEqual(posts.count, 1)
            if status == 413 {
                model.setScreenshot(false)
                XCTAssertEqual(model.phase, .ready)
            }
        }
    }

    func testRecognitionDiagnosticsNeverIncludeRawExceptions() throws {
        let source = ScreenshotSourceState(plan: .init(blocks: []))
        let account = owner
        source.progress.feedbackOwnerAtStart = { account }
        source.beginRecognition()
        source.finishRecognition(plan: nil, error: "private error body", recognizedText: "", reason: .layout)
        let result = try XCTUnwrap(source.progress.feedbackResult)
        let model = preview(result, image: screenshot(), fake: transport())
        XCTAssertEqual(result.category, "ocr_layout")
        XCTAssertTrue(model.includesScreenshot)
        let approved = try XCTUnwrap(model.snapshot)
        XCTAssertFalse(String(decoding: approved.body, as: UTF8.self).contains("private error body"))
        try exportSynthetic(approved, suffix: "-recognition")
    }

    func testSelectionNoScreenshotOrLaterDraft() async throws {
        let progress = TranslationProgress()
        let account = owner
        progress.feedbackOwnerAtStart = { account }
        progress.start(translator: ReportTranslator(), originals:["Initial text"],target:.chinese)
        await waitUntil { progress.feedbackResult != nil }
        progress.editSource("Later source")
        progress.editTranslation("Later translation")
        let service = transport()
        let model = preview(try XCTUnwrap(progress.feedbackResult), image:screenshot(), fake:service)
        XCTAssertFalse(model.hasScreenshot)
        XCTAssertFalse(model.includesScreenshot)
        model.setScreenshot(true)
        XCTAssertFalse(model.includesScreenshot)
        model.open()
        await waitUntil { model.phase == .ready }
        XCTAssertTrue(model.previewText.contains("Initial text"))
        XCTAssertTrue(model.previewText.contains("已翻译"))
        XCTAssertFalse(model.previewText.contains("Later"))
        model.invalidate()
        model.confirm()
        let posts = await service.posts
        XCTAssertTrue(posts.isEmpty)
    }

    func testFailedTranslationPreservesOnlySanitizedReason() async throws {
        let account = owner
        let p = TranslationProgress()
        p.feedbackOwnerAtStart = { account }
        p.start(translator: ReportTranslator(error: .http(code: 429,body: "Bearer PRIVATE_KEY")),
                originals:["real input"],target:.chinese)
        await waitUntil { p.feedbackResult != nil }
        let report = try XCTUnwrap(p.feedbackResult)
        XCTAssertEqual(report.kind,.failure)
        XCTAssertEqual(report.httpStatus,429)
        let preview = preview(report,image:nil,fake:transport())
        let wire = String(decoding:try XCTUnwrap(preview.snapshot).body,as:UTF8.self)
        XCTAssertTrue(wire.contains("real input"))
        XCTAssertTrue(wire.contains("429"))
        XCTAssertFalse(wire.contains("PRIVATE_KEY"))
        XCTAssertFalse(wire.contains("Bearer"))
        XCTAssertFalse(preview.previewText.contains("PRIVATE_KEY"))
    }

    func testPartialStreamTimeoutAndNewResultAreSeparated() async throws {
        let progress = TranslationProgress()
        let account = owner
        progress.feedbackOwnerAtStart = { account }
        progress.startStreaming(translator: ReportPartial(),original:"Long paragraph",target:.chinese)
        await waitUntil { progress.feedbackResult != nil }
        let failure = try XCTUnwrap(progress.feedbackResult)
        XCTAssertEqual(failure.kind,.timeout)
        XCTAssertEqual(failure.category,"timeout")
        XCTAssertEqual(failure.translation,"部分结果")
        progress.start(translator:ReportTranslator(), originals:["next"],target:.chinese)
        XCTAssertNil(progress.feedbackResult)
        await waitUntil { progress.feedbackResult != nil }
        XCTAssertNotEqual(progress.feedbackResult?.id,failure.id)
        XCTAssertEqual(progress.feedbackResult?.source,"next")
    }

    func testRecognitionFailureKeepsOriginalSession() async throws {
        let progress = TranslationProgress()
        progress.failureSurface = .screenshotOCRTranslate
        var active = owner
        progress.feedbackOwnerAtStart = { active }
        progress.beginFeedbackRecognition()
        active = QualityFeedbackOwner(accountID:"changed",generation:UUID())
        progress.finishWithoutTranslation(error:"untrusted private message",recognizedText:"readable portion")
        let report = try XCTUnwrap(progress.feedbackResult)
        XCTAssertEqual(report.owner,owner)
        XCTAssertEqual(report.kind,.recognition)
        XCTAssertEqual(report.source,"readable portion")
        let service = transport()
        let model = QualityFeedbackPreview(report:report,image:screenshot(),transport:service,
            currentOwner:{active},token:{ XCTFail("Must not adopt result"); return "" })
        model.open()
        model.confirm()
        XCTAssertEqual(model.phase,.capabilityUnavailable)
        XCTAssertFalse(model.previewText.contains("untrusted private"))
        let calls = await service.posts
        XCTAssertTrue(calls.isEmpty)
    }

    func testOldReceiverAndLoggedOutUserNeverGetNewPayload() async {
        let old = transport(false)
        let model = preview(result(owner), image:screenshot(), fake:old)
        model.open()
        await waitUntil { model.phase == .adjust }
        model.confirm()
        let loggedOut = preview(result(nil),image:nil,fake:old)
        loggedOut.open()
        loggedOut.confirm()
        XCTAssertEqual(loggedOut.phase,.capabilityUnavailable)
        let calls = await old.posts
        XCTAssertTrue(calls.isEmpty)
    }

    func testCancelOrQRCodeDoesNotPrepareFeedback() async {
        let p = TranslationProgress()
        p.startStreaming(translator:ReportPartial(),original:"a",target:.english)
        p.cancel()
        await Task.yield()
        XCTAssertNil(p.feedbackResult)
        p.finishWithoutTranslation()
        XCTAssertNil(p.feedbackResult)
    }

    func testWarningCanOptOutAndUseLegacyReceiver() async throws {
        let warning = try XCTUnwrap(TranslationSoftWarning.make(
            sources:["First sentence. Second sentence."], candidates:["第一句话。"], target:.chinese,
            failures:[[.underTranslated]], model:"synthetic", origin:"test"))
        let r = QuickFeedback(id:warning.resultID,owner:owner,kind:.warning,screenshot:true,source:"text",
                              translation:"translation",target:.chinese,warning:warning)
        let service = transport(false)
        let model = preview(r,image:screenshot(),fake:service)
        try exportSynthetic(XCTUnwrap(model.snapshot), suffix: "-warning")
        model.open()
        await waitUntil { model.phase == .adjust }
        model.confirm()
        let empty = await service.posts
        XCTAssertTrue(empty.isEmpty)
        model.setScreenshot(false)
        XCTAssertEqual(model.phase,.ready)
        let expected = try QualityFeedbackSnapshot(warning:warning,owner:owner)
        XCTAssertEqual(model.snapshot?.body,expected.body)
        model.confirm()
        await waitUntil { model.phase == .submitted }
        let sent = await service.posts
        XCTAssertEqual(sent,[expected.body])
    }

    func testOversizeSourceDoesNotSilentlyTruncateOrUpload() async {
        let service = transport()
        let r = QuickFeedback(id:UUID(), owner:owner, kind:.failure, screenshot:true,
                              source:String(repeating:"文",count:100_000),translation:"",target:.english)
        let model = preview(r,image:screenshot(),fake:service)
        model.open()
        await waitUntil { model.phase == .adjust }
        model.setScreenshot(false)
        model.confirm()
        XCTAssertNil(model.snapshot)
        XCTAssertEqual(model.phase,.adjust)
        let posts = await service.posts
        XCTAssertTrue(posts.isEmpty)
    }

    private func buttons(_ view: NSView) -> [NSButton] {
        if let button = view as? NSButton { return [button] }
        return view.subviews.flatMap(buttons)
    }

    private func capture(_ window: NSWindow, _ suffix: String) throws {
        guard let raw = ProcessInfo.processInfo.environment["TRANSLATEHUD_SYNTHETIC_REPORT_OUTPUT"] else { return }
        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let path = String(raw.dropLast(5)) + suffix + ".png"
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
            to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    }

    private func feedbackControls(in host: NSView) throws -> [NSButton] {
        host.layoutSubtreeIfNeeded()
        let section = try XCTUnwrap(PanelAreaView.find(.feedback, in: host))
        let area = section.convert(section.bounds, to: nil)
        return buttons(host).filter {
            let rect = $0.convert($0.bounds, to: nil)
            return !$0.isHiddenOrHasHiddenAncestor && area.contains(NSPoint(x: rect.midX, y: rect.midY))
        }.sorted { $0.convert($0.bounds, to: nil).midX < $1.convert($1.bounds, to: nil).midX }
    }

    /// Check the onscreen hit target, then activate that native control exactly once.
    private func click(_ button: NSButton, in window: NSWindow) async throws {
        // Wait for the hit target to settle after a fitted window or scroll view
        // changes height. Each gesture is dispatched only once.
        var previous: NSRect?
        await waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
            defer { previous = frame }
            return button.window === window && button.isEnabled && !button.isHiddenOrHasHiddenAncestor &&
                frame == previous && !frame.isEmpty && window.frame.contains(frame) &&
                window.screen?.visibleFrame.contains(frame) == true
        }
        try requireLivePanel(window, during: "feedback interaction")
        XCTAssertTrue(button.window === window)
        let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        let host = try XCTUnwrap(window.contentView)
        let hit = host.hitTest(host.superview?.convert(point, from: nil) ?? point)
        guard hit === button else { return XCTFail("The click must land on the visible button") }
        button.performClick(nil)
    }

    private func show(_ panel: FloatingScreenshotWindow) throws -> NSWindow {
        let previous = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        panel.show()
        return try XCTUnwrap(NSApp.windows.first {
            $0.isVisible && !previous.contains(ObjectIdentifier($0)) && $0.identifier?.rawValue == "screenshot-translation-panel"
        })
    }

    func testFeedbackButtonOpensPreviewFromActualFailedScreenshotPanel() async throws {
        let source = ScreenshotSourceState(plan: .init(blocks: []))
        source.progress.feedbackOwnerAtStart = { nil }
        source.beginRecognition()
        source.finishRecognition(plan: nil, error: "未识别到文字，请重新框选包含清晰文字的区域。", reason: .empty)
        let events = ControlledPanelEvents()
        let panel = FloatingScreenshotWindow(image: screenshot(), source: source, dismissEvents: events)
        defer { panel.dismiss() }
        let window = try show(panel)
        let host = try XCTUnwrap(window.contentView)
        await waitUntil { PanelAreaView.find(.content, in: host) != nil }
        host.layoutSubtreeIfNeeded()
        let area = try XCTUnwrap(PanelAreaView.find(.content, in: host))
        let content = area.convert(area.bounds, to: nil)
        let bannerControls = buttons(host).filter {
            let rect = $0.convert($0.bounds, to: nil)
            return !$0.isHiddenOrHasHiddenAncestor && rect.midX > content.midX &&
                content.contains(NSPoint(x: rect.midX, y: rect.midY))
        }
        XCTAssertEqual(bannerControls.count, 1)
        let button = try XCTUnwrap(bannerControls.first)
        XCTAssertTrue(button.isEnabled)
        let before = window.frame
        try capture(window, "-panel")
        button.performClick(nil)
        await waitUntil { source.progress.feedbackPreview?.phase == .capabilityUnavailable &&
            window.frame.height > before.height + 70 && PanelAreaView.find(.feedback, in: host) != nil }
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(window.frame.width, before.width)
        XCTAssertLessThan(window.frame.height - before.height, 165)
        events.emit(.localMouseDown(window))
        try requireLivePanel(window, during: "feedback preview")
        XCTAssertFalse(source.isCancelled)
        let controls = try feedbackControls(in: host)
        XCTAssertTrue(controls.contains { $0.state == .on && !$0.isEnabled })
        XCTAssertNil(source.progress.feedbackResult?.owner)
        try capture(window, "-logged-out")
        source.beginRecognition()
        await waitUntil { source.progress.feedbackPreview == nil && PanelAreaView.find(.feedback, in: host) == nil }
        try requireLivePanel(window, during: "replacing a result")
        XCTAssertFalse(source.isCancelled)
    }

    func testInlineReportUsesCurrentWindowAndEscRestoresOriginalHeightWithoutPosting() async throws {
        let text = "Review the final draft before Friday."
        let source = ScreenshotSourceState(plan: .init(blocks: [.text(runs: [.init(text: text, isStrong: false)], heading: nil)]))
        let account = owner
        let p = source.progress
        p.feedbackOwnerAtStart = { account }
        p.start(translator: ReportTranslator(error: .http(code: 429, body: "private server response")),
                originals: [text], target: .chinese)
        await waitUntil { p.feedbackResult != nil }
        let events = ControlledPanelEvents()
        let panel = FloatingScreenshotWindow(image: screenshot(), source: source, dismissEvents: events)
        defer { panel.dismiss() }
        let window = try show(panel)
        let host = try XCTUnwrap(window.contentView)
        await waitUntil { PanelAreaView.find(.body, in: host) != nil }
        host.layoutSubtreeIfNeeded()
        if let screen = window.screen {
            window.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.minX + 48, y: screen.visibleFrame.maxY - 32))
        }
        let before = window.frame
        let service = transport()
        let result = try XCTUnwrap(p.feedbackResult)
        let model = preview(result, image: screenshot(), fake: service)
        try capture(window, "-closed")
        p.presentFeedback(model)
        await waitUntil { model.phase == .ready && window.frame.height > before.height + 70 }
        XCTAssertTrue(model.includesScreenshot)
        XCTAssertTrue(model.previewText.contains("HTTP 429"))
        XCTAssertTrue(model.previewText.contains(result.appVersion))
        XCTAssertTrue(model.previewText.contains("rate_limit"))
        XCTAssertFalse(model.previewText.contains("private server response"))
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(window.frame.width, before.width, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, before.maxY, accuracy: 1)
        let compact = window.frame
        XCTAssertLessThan(compact.height - before.height, 128)
        let controls = try feedbackControls(in: host)
        XCTAssertEqual(controls.count, 4)
        try capture(window, "")
        let toggle = try XCTUnwrap(controls.first { $0.state == .on })
        try await click(toggle, in: window)
        XCTAssertEqual(toggle.state, .off)
        XCTAssertFalse(model.includesScreenshot)
        try capture(window, "-no-image")
        let body = try XCTUnwrap(model.snapshot).body
        let packet = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String:Any])
        XCTAssertTrue(packet["screenshot"] is NSNull)
        XCTAssertEqual(packet["comment"] as? String, "")
        let details = try XCTUnwrap(controls.first { $0 !== toggle })
        try await click(details, in: window)
        await waitUntil { window.frame.height > compact.height + 70 }
        XCTAssertLessThan(window.frame.height - compact.height, 150)
        try capture(window, "-details")
        try await click(details, in: window)
        await waitUntil { abs(window.frame.height - compact.height) < 1 }
        events.emit(.keyDown(FloatingPanelDismissPolicy.escapeKeyCode))
        await waitUntil { p.feedbackPreview == nil && abs(window.frame.height - before.height) < 1 }
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(source.isCancelled)
        model.confirm()
        let posts = await service.posts
        XCTAssertTrue(posts.isEmpty)
    }

    func testSendButtonPostsOnlyTheDisplayedResultWithoutUncheckedImage() async throws {
        let text = "Review the final draft before Friday."
        let source = ScreenshotSourceState(plan: .init(blocks: [.text(runs: [.init(text: text, isStrong: false)], heading: nil)]))
        let account = owner
        let progress = source.progress
        progress.feedbackOwnerAtStart = { account }
        let output = "请在周五前审阅终稿 (v1.2)。"
        let translator = ScreenshotPlanTranslator(base: ReportTranslator(output: output), plan: source.plan)
        progress.startStreaming(translator: translator, original: source.plan.originalMarkdown, target: .chinese)
        await waitUntil { progress.feedbackResult != nil }
        XCTAssertNotEqual(source.plan.originalMarkdown, text)
        XCTAssertNotEqual(progress.displayedTranslation, output)
        let panel = FloatingScreenshotWindow(image: screenshot(), source: source, dismissEvents: ControlledPanelEvents())
        defer { panel.dismiss() }
        let window = try show(panel)
        let host = try XCTUnwrap(window.contentView)
        let before = window.frame
        let service = transport()
        let model = preview(try XCTUnwrap(progress.feedbackResult), image: screenshot(), fake: service)
        let visible = panel.contentTextSnapshot()
        XCTAssertTrue(visible.contains(text))
        XCTAssertTrue(visible.contains(output))
        XCTAssertEqual(model.report.previewSource, text)
        XCTAssertEqual(model.report.previewTranslation, output)
        XCTAssertTrue(model.previewText.contains(text))
        XCTAssertTrue(model.previewText.contains(output))
        try capture(window, "-translated-before")
        progress.presentFeedback(model)
        await waitUntil { model.phase == .ready && window.frame.height > before.height + 70 }
        let controls = try feedbackControls(in: host)
        XCTAssertEqual(controls.count, 4)
        XCTAssertNil(window.attachedSheet)
        let toggle = try XCTUnwrap(controls.first { $0.state == .on })
        try capture(window, "-translated")
        try await click(toggle, in: window)
        XCTAssertEqual(toggle.state, .off)
        XCTAssertFalse(model.includesScreenshot)
        try await click(toggle, in: window)
        XCTAssertEqual(toggle.state, .on)
        XCTAssertTrue(model.includesScreenshot)
        let checked = try XCTUnwrap(model.snapshot)
        let checkedBody = try XCTUnwrap(JSONSerialization.jsonObject(with: checked.body) as? [String: Any])
        XCTAssertNotNil(checkedBody["screenshot"] as? [String: Any])
        try await click(toggle, in: window)
        guard !model.includesScreenshot && toggle.state == .off else {
            return XCTFail("The checkbox and request must both exclude the screenshot before submission")
        }
        let submitted = try XCTUnwrap(model.snapshot)
        let prior = await service.posts
        XCTAssertTrue(prior.isEmpty)
        let send = try XCTUnwrap(controls.last)
        try await click(send, in: window)
        await waitUntil { model.phase == .submitted && progress.feedbackPreview == nil &&
            abs(window.frame.height - before.height) < 1 }
        let posts = await service.posts
        XCTAssertEqual(posts, [submitted.body])
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(posts.first)) as? [String: Any])
        XCTAssertTrue(payload["screenshot"] is NSNull)
        let content = try XCTUnwrap(payload["content"] as? [String: Any])
        XCTAssertEqual(content["source"] as? String, text)
        XCTAssertEqual(content["translation"] as? String, output)
        XCTAssertEqual(checkedBody["content"] as? NSDictionary, content as NSDictionary)
        XCTAssertEqual(source.plan.originalMarkdown, #"Review the final draft before Friday\."#)
        XCTAssertTrue(progress.displayedTranslation.contains(#"v1\.2"#))
        try exportSynthetic(submitted, suffix: "-no-image")
        try requireLivePanel(window, during: "feedback submitted")
        try capture(window, "-sent")
    }

    func testNarrowSelectionPanelKeepsLongTextAndRestoresManualFrameAfterCancel() async throws {
        let progress = TranslationProgress()
        let account = owner
        progress.feedbackOwnerAtStart = { account }
        let text = String(repeating: "Please check the measurements on the drawing. ", count: 35) + "End of source."
        let translation = String(repeating: "请检查图纸上的尺寸。", count: 35) + "译文结尾。"
        progress.start(translator: ReportTranslator(output: translation), originals: [text], target: .chinese)
        await waitUntil { progress.feedbackResult != nil }
        let previous = Set(NSApp.windows.map(ObjectIdentifier.init))
        let popover = FloatingTranslationPopover(original: text, progress: progress,
            termProgress: TermExplanationProgress(explainer: FailingTermExplainer(message: "unused"), texts: []),
            rectTopLeft: nil, fallbackPoint: NSPoint(x: 500, y: 500), dismissEvents: ControlledPanelEvents())
        popover.show()
        defer { popover.close() }
        let window = try XCTUnwrap(NSApp.windows.first {
            !previous.contains(ObjectIdentifier($0)) && $0.identifier?.rawValue == "selection-translation-panel"
        })
        let host = try XCTUnwrap(window.contentView)
        let fitter = try XCTUnwrap(window.delegate as? ContentFittingWindow)
        let screen = try XCTUnwrap(window.screen).visibleFrame
        let manual = NSRect(x: screen.minX + 32, y: screen.minY + 12, width: 420, height: 330)
        fitter.windowWillStartLiveResize(Notification(name: NSWindow.willStartLiveResizeNotification, object: window))
        window.setFrame(manual, display: true)
        fitter.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification, object: window))
        await waitUntil { window.frame == manual }
        let service = transport()
        let model = preview(try XCTUnwrap(progress.feedbackResult), image: nil, fake: service)
        progress.presentFeedback(model)
        await waitUntil { model.phase == .ready && window.frame.height > manual.height + 70 &&
            window.frame.minY >= screen.minY + 7 }
        XCTAssertFalse(model.hasScreenshot)
        XCTAssertEqual(window.frame.width, 420)
        XCTAssertGreaterThanOrEqual(window.frame.minY, screen.minY + 7)
        let controls = try feedbackControls(in: host)
        XCTAssertEqual(controls.count, 3)
        guard controls.count == 3 else { return }
        XCTAssertFalse(controls.contains { $0.state == .on })
        for control in controls {
            let rect = control.convert(control.bounds, to: host)
            XCTAssertTrue(host.bounds.contains(rect))
        }
        XCTAssertTrue(model.previewText.contains("End of source."))
        XCTAssertTrue(model.previewText.contains("译文结尾。"))
        try capture(window, "-narrow")
        let compactHeight = window.frame.height
        try await click(controls[0], in: window)
        await waitUntil { window.frame.height > compactHeight + 70 && window.frame.minY >= screen.minY + 7 }
        XCTAssertGreaterThanOrEqual(window.frame.minY, screen.minY + 7)
        XCTAssertLessThanOrEqual(window.frame.maxY, screen.maxY)
        let expanded = try feedbackControls(in: host)
        XCTAssertEqual(expanded.count, 3)
        guard expanded.count == 3 else { return }
        try await click(expanded[1], in: window)
        await waitUntil { progress.feedbackPreview == nil }
        await waitUntil { window.frame == manual }
        XCTAssertEqual(window.frame, manual)
        try capture(window, "-narrow-after")
        try requireLivePanel(window, during: "feedback cancelled")
        XCTAssertEqual(progress.displayedTranslation, translation)
        model.confirm()
        let sent = await service.posts
        XCTAssertTrue(sent.isEmpty)
    }
}

private actor ReportTransport: QualityFeedbackTransport {
    let owner: String
    let enabled: Bool
    var fail: Bool
    private(set) var posts: [Data] = []
    let rejection: Int?
    private let offline: Bool
    private(set) var checkCount = 0
    init(owner:String,enabled:Bool,fail:Bool,rejection:Int?,offline:Bool = false) {
        self.owner = owner
        self.enabled = enabled
        self.fail = fail
        self.rejection = rejection
        self.offline = offline
    }
    func capability(token:String) async throws -> QualityFeedbackCapability {
        checkCount += 1
        if offline { throw URLError(.notConnectedToInternet) }
        return .init(schemaVersion:1,enabled:true,ownerID:owner,maxBytes:262144,hourlyLimit:10,retentionDays:30,
              contentTrust:"authenticated-submitter",quickFeedback:enabled)
    }
    func submit(_ snapshot:QualityFeedbackSnapshot,token:String) async throws {
        posts.append(snapshot.body)
        if let rejection { throw QualityFeedbackError.rejected(rejection) }
        if fail { fail = false; throw URLError(.networkConnectionLost) }
    }
}

private struct ReportTranslator: Translator {
    var error: TranslationError?
    var output = "已翻译"
    func translate(_ texts:[String],to target:TargetLanguage,context:SelectionFetcher.TextContext?) async throws -> [String] {
        if let error { throw error }
        return texts.map { _ in output }
    }
}

private struct ReportPartial: Translator {
    func translate(_ texts:[String],to target:TargetLanguage,context:SelectionFetcher.TextContext?) async throws -> [String] {
        throw TranslationTimeoutError()
    }
    func translateStreaming(_ text:String,to target:TargetLanguage,context:SelectionFetcher.TextContext?)
    -> AsyncThrowingStream<TranslationStreamEvent,Error> {
        AsyncThrowingStream { stream in
            stream.yield(.delta("部分结果"))
            stream.finish(throwing:TranslationTimeoutError())
        }
    }
}
