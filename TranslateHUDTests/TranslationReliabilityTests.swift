import XCTest
import Network
import CryptoKit
import Darwin
@testable import TranslateHUD

@MainActor
final class TranslationReliabilityTests: XCTestCase {
    func testInlineCodeStreamingUsesBodyForHTTPQualityChecks() async throws {
        let prepared = SelectionFormatPipeline.prepare("`hello world`")
        let client = mockTranslator(responses: [streamResult("hello world"), streamResult("你好世界")])
        let translator = FormatPreservingTranslator(base: client, prepared: prepared)
        var result = ""
        var resets = 0
        for try await event in translator.translateStreaming(prepared.streamingSourceText, to: .chinese, context: nil) {
            switch event {
            case .delta(let value): result = value
            case .validated: break
            case .reset: resets += 1
            }
        }
        XCTAssertEqual(result, "`你好世界`")
        XCTAssertEqual(resets, 1, "untranslated code text must trigger the existing quality retry")
        let requests = TranslationURLProtocol.requests()
        XCTAssertEqual(requests.count, 2)
        let body = try XCTUnwrap(requests.first?.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        XCTAssertEqual(messages.first(where: { $0["role"] == "user" })?["content"], "hello world")
    }

    func testInlineCodeBatchHTTPBodyMatchesBilledSource() async throws {
        let source = "Run `hello world` now.\n\nCheck the result."
        let prepared = SelectionFormatPipeline.prepare(source)
        XCTAssertEqual(prepared.segmentsToTranslate, ["Run ⟦MD:icode:0⟧ now.", "Check the result."])
        let response = #"{"results":[{"i":0,"t":"现在运行 ⟦MD:icode:0⟧。"},{"i":1,"t":"检查结果。"}]}"#
        TranslationURLProtocol.reset([.batch(response)])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let billed = prepared.segmentsToTranslate.joined(separator: "\n")
        let client = OpenAICompatibleTranslator(
            config: ProviderConfig(baseURL: "https://example.com/v1", model: "trial", apiKey: ""),
            session: URLSession(configuration: configuration),
            extraHTTPHeaders: TrialHeaders.source(billed)
        )
        let translator = FormatPreservingTranslator(base: client, prepared: prepared)
        let result = try await translator.translate([source], to: .chinese, context: nil)
        XCTAssertEqual(result, ["现在运行 `hello world`。\n\n检查结果。"])
        let request = try XCTUnwrap(TranslationURLProtocol.requests().first)
        let header = try XCTUnwrap(request.value(forHTTPHeaderField: TrialHeaders.source))
        XCTAssertEqual(String(data: try XCTUnwrap(Data(base64Encoded: header)), encoding: .utf8), billed)
        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        let message = try XCTUnwrap(messages.first(where: { $0["role"] == "user" })?["content"])
        let items = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(message.utf8)) as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["text"] as? String }.joined(separator: "\n"), billed)
    }

    func testCompleteSyntheticScreenshotRestoresServerResponseAndRetainsLabel() async throws {
        let plan = syntheticScreenshotPlan()
        XCTAssertTrue(plan.sourceIsRepresentable)
        XCTAssertEqual(plan.sourceItems.count, 15)
        XCTAssertTrue(plan.sourceItems[7].mayKeepTableLabel)
        XCTAssertTrue(TranslationValidator.validate(input: "A B", output: "A B", target: .chinese).contains(.missingTargetLanguageContent))
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ScreenshotTables/synthetic-structured-response.json")
        let body = try String(contentsOf: fixture, encoding: .utf8)
        TranslationURLProtocol.reset([.init(status: 200, body: body)])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let received = SettlementCollector()
        let client = OpenAICompatibleTranslator(config: ProviderConfig(baseURL: "https://example.com/v1", model: "trial", apiKey: ""),
                                                session: URLSession(configuration: configuration),
                                                onTrialSettlement: { value in await received.add(value) })
        let output = try await ScreenshotPlanTranslator(base: ScreenshotTrialHTTPClient(client: client), plan: plan)
            .translate([plan.originalMarkdown], to: .chinese, context: nil)
        let markdown = try XCTUnwrap(output.first)
        XCTAssertTrue(markdown.contains("# **产品状态报告**"))
        let pieces = MarkdownDisplay.segments(from: markdown).flatMap { MarkdownDisplay.prosePieces(from: $0.markdown) }
        let tables = pieces.compactMap { piece -> [[String]]? in
            if case .table(let rows) = piece { return rows }; return nil
        }
        let rows = try XCTUnwrap(tables.first)
        XCTAssertEqual(rows.count, 4)
        XCTAssertTrue(rows.allSatisfy { $0.count == 3 })
        XCTAssertEqual(String(MarkdownDisplay.parse(rows[1][0]).characters), "A B")
        XCTAssertEqual(String(MarkdownDisplay.parse(rows[2][2]).characters), "")
        XCTAssertTrue(MarkdownDisplay.parse(rows[1][0]).runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
        let settlements = await received.values
        XCTAssertEqual(settlements.count, 1)
        let request = try XCTUnwrap(TranslationURLProtocol.requests().first)
        let requestBody = try XCTUnwrap(request.httpBody)
        XCTAssertFalse(String(decoding: requestBody, as: UTF8.self).contains("isTableCell"))
    }

    func testOnlyTableCellsCanKeepShortLabelsUnchanged() {
        let plan = ScreenshotTranslationPlan(blocks: [
            .text(runs: [.init(text: "A B", isStrong: false)], heading: nil),
            .table(rows: [["A", "A B", "A1", "ABC123", "Beta", "a", "ABCD1"]])
        ])
        XCTAssertEqual(plan.sourceItems.map(\.mayKeepTableLabel), [false, true, true, true, true, false, false, false])
    }

    func testEnglishTablePreservesKnownBrandsWithoutAcceptingUntranslatedCells() async throws {
        enum Outcome { case pass, quality, parse }
        let scenarios: [(String, [String], [String], TargetLanguage, Bool, Outcome)] = [
            ("translated header", ["云盘", "百度网盘", "腾讯微云", "115网盘", "icloud", "onedrive"],
             ["Cloud drive", "Baidu Netdisk", "Tencent Weiyun", "115 Drive", "icloud", "onedrive"], .english, true, .pass),
            ("base model with variant", ["型号", "ZX42", "ZX42 Ultra"], ["Model", "ZX42", "ZX42 Ultra"], .english, true, .pass),
            ("unrelated untranslated words", ["ZX42", "Bonjour Monde"], ["ZX42", "Bonjour Monde"], .english, true, .quality),
            ("brand and numbers", ["iCloud", "OneDrive", "123"], ["iCloud", "OneDrive", "123"], .english, true, .pass),
            ("links and paths", ["https://example.com/文档", "/Users/资料/a.txt"],
             ["https://example.com/文档", "/Users/资料/a.txt"], .english, true, .pass),
            ("path with spaces", ["/Users/共享 资料/a.txt"], ["/Users/共享 资料/a.txt"], .english, true, .pass),
            ("translated text and link", ["资料 https://example.com/文档"], ["Files https://example.com/文档"], .english, true, .pass),
            ("translated text and path", ["资料 /Users/共享 资料/a.txt"], ["Files /Users/共享 资料/a.txt"], .english, true, .pass),
            ("translated text and unit", ["容量 3T"], ["Capacity 3 TB"], .english, true, .pass),
            ("translated text with gloss", ["iCloud 价格"], ["iCloud price（价格）"], .english, true, .pass),
            ("existing English gloss", ["价格（Price）"], ["Price（价格）"], .english, true, .pass),
            ("name in translated label", ["负责人 / Owner：张伟"], ["Owner: 张伟"], .english, true, .pass),
            ("existing English label and name", ["Owner：张伟"], ["Owner: 张伟"], .english, true, .pass),
            ("single-letter group and name", ["A：张伟"], ["A: 张伟"], .english, true, .pass),
            ("all unchanged", ["云盘", "百度网盘", "腾讯微云", "115网盘", "icloud", "onedrive"],
             ["云盘", "百度网盘", "腾讯微云", "115网盘", "icloud", "onedrive"], .english, true, .quality),
            ("only punctuation changed", ["云盘", "百度网盘", "icloud"], ["云盘。", "百度网盘。", "icloud"], .english, true, .quality),
            ("only Chinese changed", ["产品"], ["商品"], .english, true, .quality),
            ("only unit changed", ["容量 3T", "icloud"], ["容量 3TB", "icloud"], .english, true, .quality),
            ("unit separated by space", ["容量 3T"], ["容量 3 TB"], .english, true, .quality),
            ("short heading unchanged", ["云盘", "icloud"], ["云盘", "icloud"], .english, true, .quality),
            ("one character unchanged", ["表"], ["表"], .english, true, .quality),
            ("foreign word", ["bonjour"], ["bonjour"], .english, true, .quality),
            ("brand with unchanged Chinese", ["icloud 价格"], ["icloud 价格"], .english, true, .quality),
            ("brand with untranslated Chinese", ["icloud 价格"], ["iCloud 价格。"], .english, true, .quality),
            ("outside table", ["icloud"], ["icloud"], .english, false, .quality),
            ("different target", ["icloud"], ["icloud"], .chinese, true, .quality),
            ("empty output", ["icloud"], [""], .english, true, .parse)
        ]
        for (name, source, output, target, isTableCell, expected) in scenarios {
            for trial in [false, true] {
                let payload: [String: Any] = ["results": output.enumerated().reversed().map { ["i": $0.offset, "t": $0.element] }]
                let content = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
                let translator = mockTranslator(responses: [.batch(content)])
                let items = source.map { ScreenshotStyledText(text: $0, boldRanges: [], isTableCell: isTableCell) }
                do {
                    let result = try await (trial
                        ? translator.translateStyledTrial(items, to: target, context: nil)
                        : translator.translateStyled(items, to: target, context: nil))
                    XCTAssertEqual(expected, .pass, "\(name), trial=\(trial)")
                    XCTAssertEqual(result.map(\.text), output, "\(name), trial=\(trial)")
                } catch TranslationError.quality { XCTAssertEqual(expected, .quality, "\(name), trial=\(trial)") }
                catch TranslationError.parse { XCTAssertEqual(expected, .parse, "\(name), trial=\(trial)") }
                catch { XCTFail("\(name), trial=\(trial): \(error)") }
                XCTAssertEqual(TranslationURLProtocol.requests().count, 1, "\(name), trial=\(trial)")
            }
        }
    }

    func testEnglishTableBrandsDoNotHideMissingOrDuplicatedResults() async throws {
        let items = ["云盘", "icloud"].map { ScreenshotStyledText(text: $0, boldRanges: [], isTableCell: true) }
        for content in [#"{"results":[{"i":0,"t":"Cloud"}]}"#,
                        #"{"results":[{"i":0,"t":"Cloud"},{"i":0,"t":"icloud"}]}"#] {
            for trial in [false, true] {
                let translator = mockTranslator(responses: [.batch(content)])
                do {
                    _ = try await (trial
                        ? translator.translateStyledTrial(items, to: .english, context: nil)
                        : translator.translateStyled(items, to: .english, context: nil))
                    XCTFail("Missing or duplicate indices must fail")
                } catch TranslationError.parse {} catch { XCTFail("Unexpected error: \(error)") }
                XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
            }
        }
    }

    func testOwnKeyUnboldedTableLabelsUseOneRequestAndKeepQualityChecks() async throws {
        let plan = ScreenshotTranslationPlan(blocks: [.table(rows: [["Name", "ID"], ["Alpha", "A B"]])])
        let good = "{\"results\":[{\"i\":0,\"t\":\"名称\"},{\"i\":1,\"t\":\"编号\"},{\"i\":2,\"t\":\"阿尔法\"},{\"i\":3,\"t\":\"A B\"}]}"
        let client = mockTranslator(responses: [.batch(good)])
        let result = try await ScreenshotPlanTranslator(base: client, plan: plan)
            .translate([plan.originalMarkdown], to: .chinese, context: nil)
        XCTAssertTrue(try XCTUnwrap(result.first).contains("| 阿尔法 | A B |"))
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)

        let bad = "{\"results\":[{\"i\":0,\"t\":\"名称\"},{\"i\":1,\"t\":\"编号\"},{\"i\":2,\"t\":\"Alpha\"},{\"i\":3,\"t\":\"A B\"}]}"
        let failing = mockTranslator(responses: [.batch(bad), .batch(good)])
        do {
            _ = try await ScreenshotPlanTranslator(base: failing, plan: plan).translate([plan.originalMarkdown], to: .chinese, context: nil)
            XCTFail("An untranslated ordinary word must fail")
        } catch {}
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testOwnKeyUnboldedTextKeepsExistingRetryPolicy() async throws {
        let plan = ScreenshotTranslationPlan(blocks: [.text(runs: [.init(text: "Hello", isStrong: false)], heading: nil)])
        let client = mockTranslator(responses: [.batch("{\"results\":[{\"i\":0,\"t\":\"Hello\"}]}"),
                                                .batch("{\"results\":[{\"i\":0,\"t\":\"你好\"}]}")])
        let output = try await ScreenshotPlanTranslator(base: client, plan: plan)
            .translate([plan.originalMarkdown], to: .chinese, context: nil)
        XCTAssertEqual(output, ["你好"])
        XCTAssertEqual(TranslationURLProtocol.requests().count, 2)
    }

    func testSyntheticScreenshotRejectsUntranslatedWordEmptyOrDuplicateCell() async throws {
        let plan = syntheticScreenshotPlan()
        for (index, field, value, expected) in [(10, "t", "Beta", ScreenshotFailureStage.quality),
                                                (7, "t", "", .itemMapping),
                                                (7, "i", 8, .itemMapping)] as [(Int, String, Any, ScreenshotFailureStage)] {
            let body = try syntheticResponse { results in results[index][field] = value }
            TranslationURLProtocol.reset([.init(status: 200, body: body), .init(status: 200, body: body)])
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [TranslationURLProtocol.self]
            let client = OpenAICompatibleTranslator(config: ProviderConfig(baseURL: "https://example.com/v1", model: "trial", apiKey: ""),
                                                    session: URLSession(configuration: configuration))
            do {
                _ = try await ScreenshotPlanTranslator(base: ScreenshotTrialHTTPClient(client: client), plan: plan)
                    .translate([plan.originalMarkdown], to: .chinese, context: nil)
                XCTFail("Invalid result must fail")
            } catch let failure as ScreenshotSettledFailure {
                XCTAssertEqual(failure.stage, expected)
            } catch { XCTFail("Unexpected error type") }
            XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
        }
    }

    func testSettledScreenshotFailuresHaveFixedStagesWithoutProviderTextOrRetry() async throws {
        let secret = "SYNTHETIC_PRIVATE_PROVIDER_MESSAGE"
        let item = ScreenshotStyledText(text: "A B", boldRanges: [.init(start: 2, end: 3)], isTableCell: true)
        let receipt: [String: Int] = ["costMicroYuan": 10, "chargedMicroYuan": 10, "balanceMicroYuan": 100]
        func response(content: String, reason: String = "stop") throws -> String {
            let value: [String: Any] = ["choices": [["message": ["content": content], "finish_reason": reason]], "translatehud_trial": receipt]
            return String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        }
        let cases: [(TranslationURLProtocol.Response, ScreenshotFailureStage)] = [
            (.init(status: 200, body: "bad", headers: ["X-Trial-Cost-Micro-Yuan": "10", "X-Trial-Charged-Micro-Yuan": "10", "X-Trial-Balance-Micro-Yuan": "100"]), .responseEnvelope),
            (.init(status: 200, body: try response(content: "bad JSON \(secret)")), .translationJSON),
            (.init(status: 200, body: try response(content: "{\"results\":[{\"i\":0,\"t\":\"A B\",\"boldRanges\":[[2,3]]}]}", reason: "length")), .incompleteOutput),
            (.init(status: 200, body: try response(content: "{\"results\":[{\"i\":1,\"t\":\"A B\",\"boldRanges\":[[2,3]]}]}")), .itemMapping),
            (.init(status: 200, body: try response(content: "{\"results\":[{\"i\":0,\"t\":\"A B\",\"boldRanges\":[[2,99]]}]}")), .boldRanges),
            (.init(status: 200, body: try response(content: "{\"results\":[{\"i\":0,\"t\":\"A C\",\"boldRanges\":[[2,3]]}]}")), .quality),
            (.init(status: 422, body: "{\"error\":{\"code\":\"trial_format_invalid\",\"message\":\"\(secret)\"},\"translatehud_trial\":{\"costMicroYuan\":10,\"chargedMicroYuan\":10,\"balanceMicroYuan\":100}}"), .serverFormat)
        ]
        for (stub, stage) in cases {
            TranslationURLProtocol.reset([stub, stub])
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [TranslationURLProtocol.self]
            let received = SettlementCollector()
            let request = ScreenshotTrialRequest(config: ProviderConfig(baseURL: "https://example.com/v1", model: "trial", apiKey: ""),
                                                 session: URLSession(configuration: configuration),
                                                 applySettlement: { value in await received.add(value) })
            do {
                _ = try await request.translate([item], to: .chinese, context: nil)
                XCTFail("Expected a settled screenshot failure")
            } catch let failure as ScreenshotSettledFailure {
                XCTAssertEqual(failure.stage, stage)
                XCTAssertTrue(failure.localizedDescription.contains("已结算"))
                XCTAssertFalse(failure.localizedDescription.contains(secret))
            } catch { XCTFail("Unexpected error type") }
            XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
            let settlements = await received.values
            XCTAssertEqual(settlements.count, 1)
        }
    }

    func testUnconfirmedScreenshotFailureIsClassifiedWithoutRetry() async throws {
        let item = ScreenshotStyledText(text: "A B", boldRanges: [.init(start: 2, end: 3)], isTableCell: true)
        TranslationURLProtocol.reset([.batch("not JSON"), .batch("{\"results\":[]}")])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let received = SettlementCollector()
        let request = ScreenshotTrialRequest(config: ProviderConfig(baseURL: "https://example.com/v1", model: "trial", apiKey: ""),
                                             session: URLSession(configuration: configuration),
                                             applySettlement: { value in await received.add(value) })
        do {
            _ = try await request.translate([item], to: .chinese, context: nil)
            XCTFail("Invalid response must fail")
        } catch let failure as ScreenshotUnconfirmedFailure {
            XCTAssertEqual(failure.stage, .translationJSON)
            XCTAssertTrue(failure.localizedDescription.contains("未收到用量结算确认"))
        } catch { XCTFail("Unexpected error type") }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
        let settlements = await received.values
        XCTAssertTrue(settlements.isEmpty)
    }

    func testCorrectedTableBoldFlowsThroughTrialRequestAndPopoverGrid() async throws {
        let initial = ScreenshotTranslationPlan(blocks: [.table(rows: [["City", "Condition"], ["New York", "A B"]])])
        var edit = try ScreenshotProofreadModel(plan: initial)
        let id = try XCTUnwrap(edit.items.first?.id)
        try edit.editTable(id) { table in
            try table.setStrong(true, in: NSRange(location: 4, length: 4), at: .init(row: 1, column: 0))
            try table.setStrong(true, in: NSRange(location: 2, length: 1), at: .init(row: 1, column: 1))
        }
        let plan = try edit.plan()
        let content = "{\"results\":[{\"i\":0,\"t\":\"城市\",\"boldRanges\":[]},{\"i\":1,\"t\":\"状况\",\"boldRanges\":[]},{\"i\":2,\"t\":\"纽约\",\"boldRanges\":[[0,6]]},{\"i\":3,\"t\":\"甲 乙\",\"boldRanges\":[[4,7]]}]}"
        let json: [String: Any] = ["choices": [["message": ["content": content]]],
                                   "translatehud_trial": ["costMicroYuan": 1, "chargedMicroYuan": 1, "balanceMicroYuan": 50]]
        TranslationURLProtocol.reset([.init(status: 200, body: String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self))])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let client = OpenAICompatibleTranslator(config: ProviderConfig(baseURL: "https://example.com/v1", model: "trial", apiKey: ""),
                                                session: URLSession(configuration: configuration))
        let rendered = try await ScreenshotPlanTranslator(base: ScreenshotTrialHTTPClient(client: client), plan: plan)
            .translate([plan.originalMarkdown], to: .chinese, context: nil)
        guard case .table(let rows) = try XCTUnwrap(MarkdownDisplay.prosePieces(from: XCTUnwrap(rendered.first)).first) else {
            return XCTFail("Expected a table")
        }
        XCTAssertEqual(rows.count, 2)
        for (column, expected) in [(0, "纽约"), (1, "甲 乙")] {
            let cell = MarkdownDisplay.parse(rows[1][column])
            XCTAssertEqual(String(cell.characters), expected)
            XCTAssertTrue(cell.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        }
        let request = try XCTUnwrap(TranslationURLProtocol.requests().first)
        let header = try XCTUnwrap(request.value(forHTTPHeaderField: TrialHeaders.source))
        XCTAssertEqual(String(data: try XCTUnwrap(Data(base64Encoded: header)), encoding: .utf8), "City\nCondition\nNew York\nA B")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        let input = try XCTUnwrap(messages.first { $0["role"] == "user" }?["content"]?.data(using: .utf8))
        let items = try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["text"] as? String }.joined(separator: "\n"), plan.sourceForQuota)
        XCTAssertEqual(items[2]["boldRanges"] as? [[Int]], [[4, 8]])
        XCTAssertEqual(items[3]["boldRanges"] as? [[Int]], [[2, 3]])
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testTrialHeaderReceiptIsAppliedEvenWhenResponseIsNotJSON() async throws {
        TranslationURLProtocol.reset([.init(status: 200, body: "bad response", headers: [
            "X-Trial-Cost-Micro-Yuan": "10", "X-Trial-Charged-Micro-Yuan": "10",
            "X-Trial-Balance-Micro-Yuan": "100"
        ])])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let collector = SettlementCollector()
        let request = ScreenshotTrialRequest(
            config: ProviderConfig(baseURL: "https://example.com/v1", model: "trial", apiKey: ""),
            session: URLSession(configuration: configuration),
            applySettlement: { value in await collector.add(value) })
        do {
            _ = try await request.translate([.init(text: "Warning", boldRanges: [])], to: .chinese, context: nil)
            XCTFail("An invalid response must fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("已结算")) }
        let settlements = await collector.values
        XCTAssertEqual(settlements.count, 1)
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testTrialResponseFailuresReportOnlyReceiptsActuallyReceived() async throws {
        let item = ScreenshotStyledText(text: "A warning", boldRanges: [.init(start: 2, end: 9)])
        let receipt: [String: Int] = ["costMicroYuan": 10, "chargedMicroYuan": 10, "balanceMicroYuan": 100]
        let responses: [(String, Bool)] = [
            ("not JSON", true),
            ("{\"results\":[{\"i\":0,\"t\":\"危险\",\"boldRanges\":[[0,100]]}]}", true),
            ("{\"results\":[{\"i\":0,\"t\":\"A warning\",\"boldRanges\":[[2,9]]}]}", true),
            ("not JSON", false)
        ]
        for (content, hasReceipt) in responses {
            var json: [String: Any] = ["choices": [["message": ["content": content]]]]
            if hasReceipt { json["translatehud_trial"] = receipt }
            let body = String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)
            TranslationURLProtocol.reset([.init(status: 200, body: body)])
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [TranslationURLProtocol.self]
            let collector = SettlementCollector()
            let request = ScreenshotTrialRequest(
                config: ProviderConfig(baseURL: "https://example.com/v1", model: "trial", apiKey: ""),
                session: URLSession(configuration: configuration),
                applySettlement: { value in await collector.add(value) })
            do {
                _ = try await request.translate([item], to: .chinese, context: nil)
                XCTFail("Invalid results must fail")
            } catch {
                XCTAssertEqual(error.localizedDescription.contains("已结算"), hasReceipt, error.localizedDescription)
            }
            XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
            let settlements = await collector.values
            XCTAssertEqual(settlements.count, hasReceipt ? 1 : 0)
        }
    }

    func testSettledTrialHTTPResponseThatCannotRenderWarnsWithoutRetry() async throws {
        let plan = ScreenshotTranslationPlan(blocks: [.text(runs: [
            .init(text: "A ", isStrong: false), .init(text: "warning", isStrong: true)
        ], heading: nil)])
        let result = "{\"results\":[{\"i\":0,\"t\":\"这是危险!信息\",\"boldRanges\":[[12,13]]}]}"
        let json: [String: Any] = [
            "choices": [["message": ["content": result]]],
            "translatehud_trial": ["costMicroYuan": 10, "chargedMicroYuan": 10,
                                   "balanceMicroYuan": 100, "promptTokens": 20, "completionTokens": 10]
        ]
        let body = String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)
        TranslationURLProtocol.reset([.init(status: 200, body: body)])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let received = SettlementCollector()
        let client = OpenAICompatibleTranslator(
            config: ProviderConfig(baseURL: "https://example.com/v1", model: "trial", apiKey: ""),
            session: URLSession(configuration: configuration), extraHTTPHeaders: TrialHeaders.source(plan.sourceForQuota),
            onTrialSettlement: { value in await received.add(value) })
        let translator = ScreenshotPlanTranslator(base: ScreenshotTrialHTTPClient(client: client), plan: plan)
        do {
            _ = try await translator.translate([plan.originalMarkdown], to: .chinese, context: nil)
            XCTFail("An unrenderable result must fail")
        } catch let failure as ScreenshotSettledFailure {
            XCTAssertEqual(failure.stage, .rendering)
            XCTAssertTrue(failure.localizedDescription.contains("已结算"))
        } catch {
            XCTFail("Unexpected error type")
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
        let settlements = await received.values
        XCTAssertEqual(settlements.first?.chargedMicroYuan, 10)
    }

    func testStyledTrialSendsPlainSourceAndReturnsReorderedUTF8Range() async throws {
        let item = ScreenshotStyledText(text: "I don't recommend this.", boldRanges: [.init(start: 2, end: 7)])
        let response = "{\"results\":[{\"i\":0,\"t\":\"我不建议这样做。\",\"boldRanges\":[[3,6]]}]}"
        TranslationURLProtocol.reset([.batch(response)])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let client = OpenAICompatibleTranslator(
            config: ProviderConfig(baseURL: "https://example.com/v1", model: "trial", apiKey: ""),
            session: URLSession(configuration: configuration), extraHTTPHeaders: TrialHeaders.source(item.text))
        let result = try await client.translateStyledTrial([item], to: .chinese, context: nil)
        XCTAssertEqual(result, [.init(text: "我不建议这样做。", boldRanges: [.init(start: 3, end: 6)])])
        let request = try XCTUnwrap(TranslationURLProtocol.requests().first)
        let header = try XCTUnwrap(request.value(forHTTPHeaderField: TrialHeaders.source))
        XCTAssertEqual(String(data: try XCTUnwrap(Data(base64Encoded: header)), encoding: .utf8), item.text)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        let content = try XCTUnwrap(messages.first(where: { $0["role"] == "user" })?["content"])
        let input = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(content.data(using: .utf8))) as? [[String: Any]])
        XCTAssertEqual(input.first?["text"] as? String, item.text)
        XCTAssertEqual(input.first?["boldRanges"] as? [[Int]], [[2, 7]])
    }

    func testStyledTrialFormatFailureAppliesSettlementAndDoesNotRetry() async throws {
        let item = ScreenshotStyledText(text: "Hello world", boldRanges: [.init(start: 0, end: 5)])
        let body = "{\"error\":{\"code\":\"trial_format_invalid\"},\"translatehud_trial\":{\"costMicroYuan\":10,\"chargedMicroYuan\":10,\"balanceMicroYuan\":100,\"promptTokens\":20,\"completionTokens\":10}}"
        TranslationURLProtocol.reset([.init(status: 422, body: body)])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let received = SettlementCollector()
        let client = OpenAICompatibleTranslator(
            config: ProviderConfig(baseURL: "https://example.com/v1", model: "trial", apiKey: ""),
            session: URLSession(configuration: configuration), extraHTTPHeaders: TrialHeaders.source(item.text),
            onTrialSettlement: { value in await received.add(value) })
        do {
            _ = try await client.translateStyledTrial([item], to: .chinese, context: nil)
            XCTFail("A damaged marker result must fail")
        } catch TranslationError.service(let message) {
            XCTAssertTrue(message.contains("已结算"))
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
        let values = await received.values
        XCTAssertEqual(values.first?.chargedMicroYuan, 10)
    }

    func testScreenshotPlanBindsBatchBodyAndTrialSourceHeader() async throws {
        let plan = ScreenshotTranslationPlan(blocks: [
            .text(runs: [.init(text: "Weather forecast", isStrong: false)], heading: 1),
            .table(rows: [["City", "Weather"], ["Paris", "Sunny"], ["Oslo", ""]])
        ])
        let result = "{\"results\":[{\"i\":0,\"t\":\"天气预报\"},{\"i\":1,\"t\":\"城市\"},{\"i\":2,\"t\":\"天气\"},{\"i\":3,\"t\":\"巴黎\"},{\"i\":4,\"t\":\"晴天\"},{\"i\":5,\"t\":\"奥斯陆\"}]}"
        TranslationURLProtocol.reset([.batch(result)])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let client = OpenAICompatibleTranslator(
            config: ProviderConfig(baseURL: "https://example.com/v1", model: "trial", apiKey: ""),
            session: URLSession(configuration: configuration),
            extraHTTPHeaders: TrialHeaders.source(plan.sourceForQuota)
        )
        let output = try await ScreenshotPlanTranslator(base: client, plan: plan)
            .translate([plan.originalMarkdown], to: .chinese, context: nil)
        XCTAssertTrue(try XCTUnwrap(output.first).contains("| 奥斯陆 |  |"))
        let request = try XCTUnwrap(TranslationURLProtocol.requests().first)
        let encoded = try XCTUnwrap(request.value(forHTTPHeaderField: TrialHeaders.source))
        let source = try XCTUnwrap(String(data: XCTUnwrap(Data(base64Encoded: encoded)), encoding: .utf8))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        let userContent = try XCTUnwrap(messages.first(where: { $0["role"] == "user" })?["content"])
        let items = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(userContent.data(using: .utf8))) as? [[String: Any]])
        let texts = try items.map { try XCTUnwrap($0["text"] as? String) }
        XCTAssertEqual(source, texts.joined(separator: "\n"))
        XCTAssertEqual(source, plan.sourceForQuota)
    }

    func testEndpointAcceptsRootAndFullEndpointWithoutDuplicatingPath() {
        for base in [" https://example.com/v1/ ", "https://example.com/v1/chat/completions"] {
            let config = ProviderConfig(baseURL: base, model: "test", apiKey: "")
            XCTAssertTrue(config.isUsable)
            XCTAssertEqual(config.chatCompletionsURL?.absoluteString, "https://example.com/v1/chat/completions")
        }
        XCTAssertFalse(ProviderConfig(baseURL: "file:///tmp/private", model: "test", apiKey: "").isUsable)
        XCTAssertFalse(ProviderConfig(baseURL: "https://example.com", model: "  ", apiKey: "").isUsable)
    }

    func testBatchReordersIndicesAndRequestsAnObject() async throws {
        let translator = mockTranslator(responses: [.batch("{\"results\":[{\"i\":1,\"t\":\"世界\"},{\"i\":0,\"t\":\"你好\"}]}")])
        let result = try await translator.translate(["Hello", "World"], to: .chinese)
        XCTAssertEqual(result, ["你好", "世界"])
        let request = try XCTUnwrap(TranslationURLProtocol.requests().first)
        let data = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        XCTAssertTrue(messages[0]["content"]?.contains("{\"results\":") == true)
    }

    func testMissingIndicesRetryOnceInsteadOfReturningOriginal() async throws {
        let translator = mockTranslator(responses: [.batch("[]"), .batch("[{\"i\":0,\"t\":\"你好\"}]")])
        let result = try await translator.translate(["Hello"], to: .chinese)
        XCTAssertEqual(result, ["你好"])
        XCTAssertEqual(TranslationURLProtocol.requests().count, 2)
    }

    func testDuplicateIndicesRemainAnErrorAfterTwoAttempts() async {
        let invalid = "[{\"i\":0,\"t\":\"你好\"},{\"i\":0,\"t\":\"世界\"}]"
        let translator = mockTranslator(responses: [.batch(invalid), .batch(invalid)])
        do {
            _ = try await translator.translate(["Hello", "World"], to: .chinese)
            XCTFail("A duplicate index must not count as successful translation")
        } catch TranslationError.parse {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 2)
    }

    func testHTTPAuthenticationFailureIsNotRetriedAndDoesNotExposeBody() async {
        let translator = mockTranslator(responses: [.init(status: 401, body: "private-source secret-key")])
        do {
            _ = try await translator.translate(["Hello"], to: .chinese)
            XCTFail("Expected authentication error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("API Key"))
            XCTAssertFalse(error.localizedDescription.contains("private-source"))
            XCTAssertFalse(error.localizedDescription.contains("secret-key"))
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testHTTP200QuotaEnvelopeIsNotRetriedAsAFormatFailure() async {
        let body = "{\"error\":{\"type\":\"insufficient_quota\",\"message\":\"private-source secret-key\"}}"
        let translator = mockTranslator(responses: [.init(body: body)])
        do { _ = try await translator.translate(["Hello"], to: .chinese); XCTFail("Expected quota error") }
        catch {
            XCTAssertTrue(error.localizedDescription.contains("额度不足"))
            XCTAssertFalse(error.localizedDescription.contains("private-source"))
            XCTAssertFalse(error.localizedDescription.contains("secret-key"))
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testNullErrorFieldDoesNotRejectValidBatchOrStream() async throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "error": NSNull(),
            "choices": [["message": ["content": "[{\"i\":0,\"t\":\"你好\"}]"]]]
        ])
        let batch = mockTranslator(responses: [.init(body: String(data: data, encoding: .utf8)!)])
        let result = try await batch.translate(["Hello"], to: .chinese)
        XCTAssertEqual(result, ["你好"])
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)

        let stream = mockTranslator(responses: [.init(body: "data: {\"error\":null,\"choices\":[{\"delta\":{\"content\":\"你好\"},\"finish_reason\":\"stop\"}]}\n\n")])
        let translated = try await collect(stream)
        XCTAssertEqual(translated, "你好")
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testStreamQuotaErrorUsesTheSameMessageAndDoesNotRetry() async {
        let translator = mockTranslator(responses: [.init(body: "data: {\"error\":{\"code\":\"insufficient_quota\",\"message\":\"private-source secret-key\"}}\n\n")])
        do { _ = try await collect(translator); XCTFail("Expected quota error") }
        catch {
            XCTAssertTrue(error.localizedDescription.contains("额度不足"))
            XCTAssertFalse(error.localizedDescription.contains("private-source"))
            XCTAssertFalse(error.localizedDescription.contains("secret-key"))
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testStreamRetriesInterruptedTLSWithTheSamePrompt() async throws {
        let translator = mockTranslator(responses: [
            .init(body: "", error: interruptedTLS),
            .init(body: successfulStream)
        ])
        var resets: [String] = []
        var result = ""
        for try await event in translator.translateStreaming("Hello", to: .chinese) {
            switch event {
            case .validated: break
            case .reset(let reason): resets.append(reason)
            case .delta(let partial): result = partial
            }
        }
        XCTAssertEqual(result, "你好")
        XCTAssertEqual(resets, ["安全连接暂时中断，重试中"])
        let requests = TranslationURLProtocol.requests()
        XCTAssertEqual(requests.count, 2)
        let prompts = try requests.map { request in
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
            let messages = try XCTUnwrap(body?["messages"] as? [[String: String]])
            return messages.first?["content"]
        }
        XCTAssertEqual(prompts.first, prompts.last)
    }

    func testRepeatedTLSFailureStopsAfterTwoRequests() async {
        let failure = TranslationURLProtocol.Response(body: "", error: interruptedTLS)
        let translator = mockTranslator(responses: [failure, failure])
        do { _ = try await collect(translator); XCTFail("Expected TLS failure") }
        catch { XCTAssertEqual((error as NSError).code, URLError.secureConnectionFailed.rawValue) }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 2)
    }

    func testTLSAndQualityFailuresShareTheTwoRequestLimit() async {
        let translator = mockTranslator(responses: [
            .init(body: "", error: interruptedTLS),
            .init(body: "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}\n\ndata: [DONE]\n\n"),
            .init(body: successfulStream)
        ])
        do { _ = try await collect(translator); XCTFail("The quality failure must exhaust the request limit") }
        catch TranslationError.qualityFailures(let failures) { XCTAssertFalse(failures.isEmpty) }
        catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 2)
    }

    func testCertificateFailureIsNotRetried() async {
        let failure = NSError(domain: NSURLErrorDomain, code: URLError.serverCertificateUntrusted.rawValue,
                              userInfo: ["_kCFStreamErrorCodeKey": -9820])
        let translator = mockTranslator(responses: [.init(body: "", error: failure)])
        do { _ = try await collect(translator); XCTFail("Expected certificate failure") }
        catch { XCTAssertEqual((error as NSError).code, URLError.serverCertificateUntrusted.rawValue) }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testTLSRecoveryRequiresNoOutputAndTheObservedErrorCode() {
        XCTAssertTrue(TranslationAttemptPolicy.isTransientTLSFailure(interruptedTLS))
        XCTAssertFalse(TranslationAttemptPolicy.isTransientTLSFailure(interruptedTLS, hasOutput: true))
        XCTAssertFalse(TranslationAttemptPolicy.isTransientTLSFailure(URLError(.secureConnectionFailed)))
        XCTAssertFalse(TranslationAttemptPolicy.isTransientTLSFailure(URLError(.cancelled)))
    }

    func testQualityRetryCannotAddAnotherTLSRetry() async {
        let translator = mockTranslator(responses: [
            .init(body: "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}\n\ndata: [DONE]\n\n"),
            .init(body: "", error: interruptedTLS),
            .init(body: successfulStream)
        ])
        do { _ = try await collect(translator); XCTFail("Expected exhausted retry limit") }
        catch { XCTAssertEqual((error as NSError).code, URLError.secureConnectionFailed.rawValue) }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 2)
    }

    func testBatchRetriesInterruptedTLS() async throws {
        let translator = mockTranslator(responses: [
            .init(body: "", error: interruptedTLS),
            .batch("[{\"i\":0,\"t\":\"你好\"}]")
        ])
        let result = try await translator.translate(["Hello"], to: .chinese)
        XCTAssertEqual(result, ["你好"])
        XCTAssertEqual(TranslationURLProtocol.requests().count, 2)
    }

    func testCancellingDuringTLSRetryDoesNotSendAnotherRequest() async throws {
        let translator = mockTranslator(responses: [
            .init(body: "", error: interruptedTLS), .init(body: successfulStream)
        ])
        let task = Task { try await collect(translator) }
        for _ in 0..<50 {
            if !TranslationURLProtocol.requests().isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        _ = try? await task.value
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testProgressShowsAndClearsTLSRetryReason() async throws {
        let translator = mockTranslator(responses: [
            .init(body: "", error: interruptedTLS), .init(body: successfulStream)
        ])
        let progress = TranslationProgress()
        progress.startStreaming(translator: translator, original: "Hello", target: .chinese)
        for _ in 0..<50 {
            if progress.retryReason != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(progress.retryReason, "安全连接暂时中断，重试中")
        for _ in 0..<100 {
            if case .success = progress.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .success = progress.state else { return XCTFail("Expected recovered translation") }
        XCTAssertNil(progress.retryReason)
        XCTAssertEqual(TranslationURLProtocol.requests().count, 2)
    }

    private var interruptedTLS: NSError {
        NSError(domain: NSURLErrorDomain, code: URLError.secureConnectionFailed.rawValue,
                userInfo: ["_kCFStreamErrorCodeKey": -9820])
    }

    private var successfulStream: String {
        "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\ndata: [DONE]\n\n"
    }

    func testLocalizedGlossBatchSucceedsWithoutQualityRetry() async throws {
        let output = "Kubernetes（容器编排平台）、Docker（容器工具）、OpenAI（人工智能公司）"
        let content = try JSONSerialization.data(withJSONObject: ["results": [["i": 0, "t": output]]])
        let translator = mockTranslator(responses: [.batch(String(data: content, encoding: .utf8)!)])
        let result = try await translator.translate(["Kubernetes Docker OpenAI"], to: .chinese)
        XCTAssertEqual(result, [output])
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testStreamQualityRetryResetsAndSucceedsExactlyOnce() async throws {
        let translator = mockTranslator(responses: [
            .init(body: "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}\n\ndata: [DONE]\n\n"),
            .init(body: "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\ndata: [DONE]\n\n")
        ])
        var resets = 0
        var result = ""
        for try await event in translator.translateStreaming("Hello", to: .chinese) {
            switch event {
            case .validated: break
            case .reset: resets += 1; result = ""
            case .delta(let partial): result = partial
            }
        }
        XCTAssertEqual(result, "你好")
        XCTAssertEqual(resets, 1)
        XCTAssertEqual(TranslationURLProtocol.requests().count, 2)
    }

    func testStreamRejectsEchoAfterExactlyTwoAttempts() async {
        let invalid = TranslationURLProtocol.Response(body: "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}\n\ndata: [DONE]\n\n")
        let translator = mockTranslator(responses: [invalid, invalid])
        do { _ = try await collect(translator); XCTFail("An untranslated echo must remain an error") }
        catch TranslationError.qualityFailures(let failures) { XCTAssertTrue(failures.contains(.echoedInput)) }
        catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 2)
    }

    func testStreamAcceptsTranslationThatKeepsOnlyLiterals() async throws {
        let source = "Error: password update failed for alice@example.com. Open https://example.com/account/v1.2.0, read /var/log/app.log, version v2.3.1, and enter kQmNpLxRwTzY."
        let translated = "错误：alice@example.com 的密码更新失败。打开 https://example.com/account/v1.2.0，阅读 /var/log/app.log，版本 v2.3.1，并输入 kQmNpLxRwTzY。"
        let translator = mockTranslator(responses: [streamResult(translated), streamResult("不应该再请求")])
        var resets = 0
        var result = ""
        for try await event in translator.translateStreaming(source, to: .chinese) {
            switch event {
            case .validated: break
            case .reset: resets += 1
            case .delta(let partial): result = partial
            }
        }
        XCTAssertEqual(result, translated)
        XCTAssertEqual(resets, 0)
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testStreamRejectsBarelyTranslatedErrorWords() async {
        let source = "Error: HTTP request failed: invalid password or missing credentials"
        let output = "错误：HTTP request 失败，invalid password 或 missing credentials 已被拒绝"
        let translator = mockTranslator(responses: [streamResult(output), streamResult(output)])
        do {
            _ = try await collect(translator, source: source)
            XCTFail("Ordinary words left in English must remain an error")
        } catch let warning as TranslationSoftWarning {
            XCTAssertTrue(warning.hasOnlySoftFailures)
            XCTAssertEqual(warning.outputs, [output])
            XCTAssertTrue(TranslationValidator.validate(input: source, output: warning.outputs[0], target: .chinese).contains(.underTranslated))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testStreamAcceptsChineseGlossAroundTechnicalTerms() async throws {
        let source = "Error: HTTP 401 Unauthorized: invalid password or missing credentials"
        let translated = "错误（Error）：HTTP 401 未授权（Unauthorized）：无效（invalid）的密码（password）或缺失（missing）的凭据（credentials）"
        let translator = mockTranslator(responses: [streamResult(translated)])
        let result = try await collect(translator, source: source)
        XCTAssertEqual(result, translated)
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testStreamHardFenceCannotOutrankFinalSoftWarning() async throws {
        let source = "Please update the configuration before restarting the service today"
        let richer = "```\n请先更新配置，然后再重启这项服务\n```"
        let thinner = "请更新后再看 update configuration before restarting service"
        let translator = mockTranslator(responses: [streamResult(richer), streamResult(thinner)])
        var resets = 0
        var result = ""
        do {
            for try await event in translator.translateStreaming(source, to: .chinese) {
                switch event { case .reset: resets += 1; case .delta(let partial): result = partial; case .validated: break }
            }
            XCTFail("Complete underTranslated output must carry warning metadata")
        } catch let warning as TranslationSoftWarning {
            XCTAssertEqual(warning.outputs, [thinner])
            XCTAssertNotEqual(warning.outputs, [richer], "A codeFenceWrapped result cannot be retained as fallback")
            XCTAssertTrue(warning.hasOnlySoftFailures)
        }
        XCTAssertEqual(result, thinner)
        XCTAssertEqual(resets, 1)
        XCTAssertEqual(TranslationURLProtocol.requests().count, 2)
    }

    func testStreamStillRejectsCaptionAroundTheOriginal() async {
        let source = "Error: the password and credentials were rejected by the server"
        let caption = "错误：" + source
        let translator = mockTranslator(responses: [streamResult(caption), streamResult(caption)])
        do {
            _ = try await collect(translator, source: source)
            XCTFail("A caption around the original must remain an error")
        } catch let warning as TranslationSoftWarning {
            XCTAssertTrue(warning.hasOnlySoftFailures)
            XCTAssertEqual(warning.outputs, [caption])
            XCTAssertTrue(TranslationValidator.validate(input: source, output: warning.outputs[0], target: .chinese).contains(.underTranslated))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testStreamStillRejectsBarelyTranslatedCode() async {
        let source = "signals = detect_identity_confirm(anger_count)"
        let output = "信号 = detect_identity_confirm(anger_count) signals"
        let translator = mockTranslator(responses: [streamResult(output), streamResult(output)])
        do {
            _ = try await collect(translator, source: source)
            XCTFail("Barely translated code must remain an error")
        } catch let warning as TranslationSoftWarning {
            XCTAssertTrue(warning.hasOnlySoftFailures)
            XCTAssertEqual(warning.outputs, [output])
            XCTAssertTrue(TranslationValidator.validate(input: source, output: warning.outputs[0], target: .chinese).contains(.underTranslated))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testBatchCompleteSoftWarningDoesNotRetryIntoHardFence() async throws {
        let source = "Please update the configuration before restarting the service today"
        let thinner = "请更新后再看 update configuration before restarting service"
        let richer = "```\n请先更新配置，然后再重启这项服务\n```"
        let translator = mockTranslator(responses: [batchResult(thinner), batchResult(richer)])
        do {
            _ = try await translator.translate([source], to: .chinese)
            XCTFail("Complete underTranslated output must carry warning metadata")
        } catch let warning as TranslationSoftWarning {
            XCTAssertEqual(warning.outputs, [thinner])
            XCTAssertTrue(warning.hasOnlySoftFailures)
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1, "No quality retry for a complete soft-only result")
    }

    func testBatchRejectsEchoAfterTwoAttempts() async {
        let source = "Please restart the background service"
        let translator = mockTranslator(responses: [batchResult(source), batchResult(source)])
        do {
            _ = try await translator.translate([source], to: .chinese)
            XCTFail("An echoed batch result must remain an error")
        } catch TranslationError.quality(let message) {
            XCTAssertTrue(message.contains("已尝试两次"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 2)
    }

    func testLineFallbackHardFailureCannotRetainPriorStream() async throws {
        let original = "Error: HTTP 401 Unauthorized\npassword authentication failed\ninvalid credentials"
        let streamed = "错误：HTTP 401 未授权。密码认证失败。凭据无效。"
        let lines = original.components(separatedBy: "\n")
        let echo = try JSONSerialization.data(withJSONObject: [
            "results": lines.enumerated().map { ["i": $0.offset, "t": $0.element] }
        ])
        let echoBody = try XCTUnwrap(String(data: echo, encoding: .utf8))
        let translator = mockTranslator(responses: [
            streamResult(streamed),
            .batch(echoBody),
            .batch(echoBody)
        ])
        let progress = TranslationProgress()
        progress.startStreaming(translator: translator, original: original, target: .chinese)
        for _ in 0..<100 {
            if case .success = progress.state { break }
            if case .failed = progress.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed = progress.state else { return XCTFail("A hard echo in structural fallback must remain hard") }
        XCTAssertNil(progress.qualityWarning)
        XCTAssertEqual(progress.displayedTranslation, "")
        XCTAssertEqual(TranslationURLProtocol.requests().count, 3)
    }

    func testStreamSupportsMissingBlankSeparatorsAndDone() async throws {
        let translator = mockTranslator(responses: [.init(body: "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\ndata: [DONE]\n")])
        let result = try await collect(translator)
        XCTAssertEqual(result, "你好")
    }

    func testStreamAcceptsStopWithoutDone() async throws {
        let translator = mockTranslator(responses: [.init(body: "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"},\"finish_reason\":\"stop\"}]}\n\n")])
        let result = try await collect(translator)
        XCTAssertEqual(result, "你好")
    }

    func testStreamStillJoinsMultilineSSEData() async throws {
        let body = "data: {\"choices\":\n" +
                   "data: [{\"delta\":{\"content\":\"你好\"},\"finish_reason\":\"stop\"}]}\n\n"
        let result = try await collect(mockTranslator(responses: [.init(body: body)]))
        XCTAssertEqual(result, "你好")
    }

    func testOwnKeyStreamFinishesOnStopWhenConnectionStaysOpen() async throws {
        let variants = [
            "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\n" +
            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n" +
            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n"
        ]
        for body in variants {
            let server = try HoldingSSEServer(body: body)
            defer { server.stop() }
            await fulfillment(of: [server.ready], timeout: 5)
            let port = try XCTUnwrap(server.port)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.connectionProxyDictionary = [:]
            let session = URLSession(configuration: configuration)
            let translator = OpenAICompatibleTranslator(
                config: ProviderConfig(baseURL: "http://127.0.0.1:\(port)/v1", model: "test", apiKey: "key"), session: session
            )
            let progress = TranslationProgress(timeoutSeconds: 10)
            progress.startStreaming(translator: translator, original: "Hello", target: .chinese)
            var sawPartial = false
            for _ in 0..<200 {
                if case .success = progress.state { break }
                if case .failed = progress.state { break }
                if case .streaming = progress.state { sawPartial = true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            if case .success(let pairs) = progress.state {
                XCTAssertEqual(pairs.first?.translated, "你好")
            } else {
                XCTFail("A stop event should finish a self-hosted stream without waiting for the connection to close")
            }
            XCTAssertTrue(sawPartial || { if case .success = progress.state { return true }; return false }(),
                          "The test server must deliver the text while its connection is open")
            XCTAssertFalse(server.didFinish)
            progress.cancel()
            server.stop()
            session.invalidateAndCancel()
        }
    }

    func testTrialQualityRetryUsesSameRequestIdAndRequiresWaiverInBody() async throws {
        let source = "Restart the service after checking the network connection."
        let data = try JSONSerialization.data(withJSONObject: [
            "choices": [["message": ["content": "{\"results\":[{\"i\":0,\"t\":\"\(source)\"}]}"]]],
            "translatehud_trial": ["costMicroYuan": 10, "chargedMicroYuan": 10, "balanceMicroYuan": 100,
                                   "retryRequestId": "<first-request-id>"]
        ])
        let translator = mockTranslator(responses: [
            .init(body: String(decoding: data, as: UTF8.self)),
            batchResult("检查网络连接后重启服务。")
        ], trial: true)
        let output = try await translator.translate([source], to: .chinese)
        XCTAssertEqual(output, ["检查网络连接后重启服务。"])

        let requests = TranslationURLProtocol.requests()
        XCTAssertEqual(requests.count, 2)
        let first = try XCTUnwrap(requests.first)
        let second = try XCTUnwrap(requests.dropFirst().first)
        let id = try XCTUnwrap(first.value(forHTTPHeaderField: "X-TranslateHUD-Request-Id"))
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertNil(first.value(forHTTPHeaderField: "X-TranslateHUD-Retry-Of"))
        XCTAssertEqual(second.value(forHTTPHeaderField: "X-TranslateHUD-Retry-Of"), id)
        XCTAssertNil(second.value(forHTTPHeaderField: "X-TranslateHUD-Request-Id"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(second.httpBody)) as? [String: Any])
        XCTAssertEqual(body["translatehud_quality_retry"] as? Bool, true)
    }

    func testTrialQualityFailureWithoutMatchingReceiptDoesNotSendBillableRetry() async throws {
        let source = "Restart the service after checking the network connection."
        let translator = mockTranslator(responses: [batchResult(source)], trial: true)
        do {
            _ = try await translator.translate([source], to: .chinese)
            XCTFail("Expected quality failure")
        } catch TranslationError.service {}
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testTrialStreamWaitsForWaiverReceiptBeforeRetryingEarlyEcho() async throws {
        let source = "Restart the service after checking the network connection."
        let first = streamResult(source).body.replacingOccurrences(
            of: "data: [DONE]",
            with: """
            data: {"choices":[],"translatehud_trial":{"costMicroYuan":10,"chargedMicroYuan":10,"balanceMicroYuan":100,"retryRequestId":"<first-request-id>"}}

            data: [DONE]
            """
        )
        let translator = mockTranslator(responses: [.init(body: first), streamResult("检查网络连接后重启服务。")], trial: true)
        var output: [String] = []
        var resets = 0
        for try await event in translator.translateStreaming(source, to: .chinese) {
            switch event {
            case .delta(let value): output.append(value)
            case .validated: break
            case .reset: resets += 1
            }
        }
        XCTAssertEqual(output, ["检查网络连接后重启服务。"])
        XCTAssertEqual(resets, 1)
        let requests = TranslationURLProtocol.requests()
        XCTAssertEqual(requests.count, 2)
        let id = try XCTUnwrap(requests.first?.value(forHTTPHeaderField: "X-TranslateHUD-Request-Id"))
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "X-TranslateHUD-Retry-Of"), id)
    }

    func testPureScreenshotUsesTrialStreamAndKeepsWaivedRetryOnScreenshotRoute() async throws {
        let source = "Restart the service after checking the network connection."
        let plan = ScreenshotTranslationPlan(blocks: [.text(runs: [.init(text: source, isStrong: false)], heading: nil)])
        let first = streamResult(source).body.replacingOccurrences(
            of: "data: [DONE]",
            with: """
            data: {"choices":[],"translatehud_trial":{"costMicroYuan":10,"chargedMicroYuan":10,"balanceMicroYuan":100,"retryRequestId":"<first-request-id>"}}

            data: [DONE]
            """
        )
        let final = "检查网络连接后重启服务。"
        let second = streamResult(final).body.replacingOccurrences(
            of: "data: [DONE]",
            with: """
            data: {"choices":[],"translatehud_trial":{"costMicroYuan":9,"chargedMicroYuan":0,"balanceMicroYuan":100}}

            data: [DONE]
            """
        )
        TranslationURLProtocol.reset([.init(body: first), .init(body: second)])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let generation = UUID()
        let receipts = SettlementCollector()
        let refresh = TrialStreamGate()
        defer { Task { await refresh.release() } }
        let account = TrialStreamingAccount(
            accessToken: { TrialActor.Credential(token: "unit-test-token", generation: generation) },
            applySettlement: { receipt, _ in await receipts.add(receipt) },
            refreshBalance: { generation in await refresh.wait(generation: generation) }
        )
        let base = TrialProxyTranslator(proxyBaseURL: TrialConfig.defaultProxyBaseURL,
                                        session: URLSession(configuration: configuration), streamingAccount: account)
        let translator = ScreenshotPlanTranslator(base: base, plan: plan)
        var output: [String] = []
        var resets = 0
        for try await event in translator.translateStreaming(plan.originalMarkdown, to: .chinese, context: nil) {
            switch event {
            case .delta(let partial): output.append(partial)
            case .validated: break
            case .reset: resets += 1
            }
        }
        XCTAssertEqual(output, [final])
        XCTAssertEqual(resets, 1)
        let requests = TranslationURLProtocol.requests()
        XCTAssertEqual(requests.compactMap { $0.url?.path }, Array(repeating: "/v1-screenshot/chat/completions", count: 2))
        let id = try XCTUnwrap(requests.first?.value(forHTTPHeaderField: "X-TranslateHUD-Request-Id"))
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "X-TranslateHUD-Retry-Of"), id)
        for request in requests {
            XCTAssertEqual(request.value(forHTTPHeaderField: TrialHeaders.source), Data(source.utf8).base64EncodedString())
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertEqual(body["stream"] as? Bool, true)
        }
        let retryBody = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(requests.last?.httpBody)) as? [String: Any])
        XCTAssertEqual(retryBody["translatehud_quality_retry"] as? Bool, true)
        let settlements = await receipts.values
        XCTAssertEqual(settlements.map(\.chargedMicroYuan), [10, 0])
        for _ in 0..<100 {
            if await refresh.started { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let refreshGeneration = await refresh.generation
        XCTAssertEqual(refreshGeneration, generation)
    }

    func testTrialStreamShowsValidatedContentWhileWaitingForSettlement() async throws {
        let body = "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\n" +
                   "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
        let server = try HoldingSSEServer(body: body)
        defer { server.stop() }
        await fulfillment(of: [server.ready], timeout: 5)
        let port = try XCTUnwrap(server.port)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        let settlements = SettlementCollector()
        let translator = OpenAICompatibleTranslator(
            config: ProviderConfig(baseURL: "http://127.0.0.1:\(port)/v1", model: "trial", apiKey: "key"),
            session: session, onTrialSettlement: { await settlements.add($0) }
        )
        let progress = TranslationProgress(timeoutSeconds: 10)
        progress.startStreaming(translator: translator, original: "Hello", target: .chinese)
        for _ in 0..<200 {
            if case .streaming = progress.state { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(progress.streamContentComplete)
        XCTAssertTrue(progress.isTranslating)
        let beforeSettlement = await settlements.values
        XCTAssertTrue(beforeSettlement.isEmpty)
        if case .streaming(let partial) = progress.state {
            XCTAssertEqual(partial, "你好")
        } else {
            XCTFail("A trial stream must stay streaming before settlement, got \(progress.state)")
        }
        server.end(with:
            "data: {\"choices\":[],\"translatehud_trial\":{\"costMicroYuan\":10,\"chargedMicroYuan\":0,\"balanceMicroYuan\":100}}\n\n" +
            "data: [DONE]\n\n"
        )
        for _ in 0..<200 {
            if case .success = progress.state { break }
            if case .failed = progress.state { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        if case .success(let pairs) = progress.state {
            XCTAssertEqual(pairs.first?.translated, "你好")
        } else {
            XCTFail("Trial stream did not finish after settlement and terminal event")
        }
        let received = await settlements.values
        XCTAssertEqual(received.count, 1)
        progress.cancel()
        server.stop()
        session.invalidateAndCancel()
    }

    func testCompleteTrialTranslationSurvivesLateSettlementError() async throws {
        let body = "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"},\"finish_reason\":\"stop\"}]}\n\n" +
            "data: {\"error\":{\"code\":\"trial_store\",\"message\":\"settlement error\"}}\n\n"
        TranslationURLProtocol.reset([.init(body: body)])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let progress = TranslationProgress(timeoutSeconds: 5)
        let translator = OpenAICompatibleTranslator(
            config: ProviderConfig(baseURL: "https://example.com/v1", model: "trial", apiKey: "key"),
            session: session, onTrialSettlement: { _ in XCTFail("No receipt should be fabricated") }
        )
        progress.startStreaming(translator: translator, original: "Hello", target: .chinese)
        for _ in 0..<200 {
            if !progress.isTranslating { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .success = progress.state else { return XCTFail("Keep a complete, validated translation") }
        XCTAssertEqual(progress.displayedTranslation, "你好")
        XCTAssertNotNil(progress.displayError)
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testTrialTermExplanationReturnsBeforeBackgroundAccountRefresh() async throws {
        let refresh = TrialStreamGate()
        let receipts = SettlementCollector()
        defer { Task { await refresh.release() } }
        var response = TranslationURLProtocol.Response.batch(
            #"{"terms":[{"term":"API","explanation":"应用程序接口"}]}"#
        )
        response.headers = ["X-Trial-Cost-Micro-Yuan": "10", "X-Trial-Charged-Micro-Yuan": "0",
                            "X-Trial-Balance-Micro-Yuan": "100"]
        TranslationURLProtocol.reset([response])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TranslationURLProtocol.self]
        let generation = UUID()
        let account = TrialStreamingAccount(
            accessToken: { .init(token: "unit-test", generation: generation) },
            applySettlement: { receipt, _ in await receipts.add(receipt) },
            refreshBalance: { await refresh.wait(generation: $0) }
        )
        let explainer = TrialProxyTermExplainer(proxyBaseURL: "https://example.com/v1",
                                               session: URLSession(configuration: config), account: account)
        let terms = try await withTimeout(seconds: 3) {
            try await explainer.explain(texts: ["API"], in: .chinese, context: nil)
        }
        XCTAssertEqual(terms, [.init(term: "API", explanation: "应用程序接口")])
        for _ in 0..<100 {
            if await refresh.started { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let seenGeneration = await refresh.generation
        let finished = await refresh.finished
        let settlements = await receipts.values
        XCTAssertEqual(seenGeneration, generation)
        XCTAssertFalse(finished)
        XCTAssertEqual(settlements.map(\.chargedMicroYuan), [0])
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testStreamRejectsTruncatedConnection() async {
        let translator = mockTranslator(responses: [.init(body: "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\n")])
        do { _ = try await collect(translator); XCTFail("Expected incomplete stream error") }
        catch TranslationError.parse {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testStreamRejectsLengthLimitAndErrorEnvelope() async {
        for body in [
            "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"},\"finish_reason\":\"length\"}]}\n\n",
            "data: {\"error\":{\"message\":\"private-source\"}}\n\n"
        ] {
            let translator = mockTranslator(responses: [.init(body: body)])
            do { _ = try await collect(translator); XCTFail("Expected stream error") }
            catch { XCTAssertFalse(error.localizedDescription.contains("private-source")) }
        }
    }

    func testCancelledOldRequestCannotOverwriteNewSuccess() async throws {
        let progress = TranslationProgress()
        let old = LateFailureTranslator()
        progress.start(translator: old, originals: ["Old"], target: .chinese)
        while !(await old.started) { await Task.yield() }
        progress.start(translator: FixedTranslator(), originals: ["Hello"], target: .chinese)
        try await Task.sleep(for: .milliseconds(150))
        guard case .success(let pairs) = progress.state else { return XCTFail("Old request overwrote new state") }
        XCTAssertEqual(pairs.first?.translated, "你好")
    }

    func testTrialStreamWaitsForSettlementButNotSlowBalanceRefresh() async {
        let generation = UUID()
        let settlement = TrialStreamGate()
        let refresh = TrialStreamGate()
        defer { Task { await settlement.release(); await refresh.release() } }
        let translator = trialStreamTranslator(body: settledTrialStream, generation: generation,
                                               settlement: settlement, refresh: refresh)
        let progress = TranslationProgress(timeoutSeconds: 10)
        progress.startStreaming(translator: translator, original: "Hello", target: .chinese)

        for _ in 0..<500 {
            if await settlement.started { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let settlementStarted = await settlement.started
        XCTAssertTrue(settlementStarted)
        guard case .streaming(let partial) = progress.state else {
            return XCTFail("An unsettled stream must not report completion")
        }
        XCTAssertEqual(partial, "你好")
        let refreshStartedBeforeSettlement = await refresh.started
        XCTAssertFalse(refreshStartedBeforeSettlement)

        await settlement.release()
        for _ in 0..<500 {
            if case .success = progress.state, await refresh.started { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard case .success(let pairs) = progress.state else {
            return XCTFail("Completed translation must not wait for the account refresh")
        }
        XCTAssertEqual(pairs.first?.translated, "你好")
        let refreshStarted = await refresh.started
        let refreshFinished = await refresh.finished
        let refreshGeneration = await refresh.generation
        let refreshWasCancelled = await refresh.wasCancelled
        XCTAssertTrue(refreshStarted)
        XCTAssertFalse(refreshFinished)
        XCTAssertEqual(refreshGeneration, generation)
        XCTAssertFalse(refreshWasCancelled)
        await refresh.release()
        for _ in 0..<500 {
            if await refresh.finished { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let refreshed = await refresh.finished
        XCTAssertTrue(refreshed)
    }

    func testScreenshotResultWaitsForSettlementButNotSlowBalanceRefresh() async throws {
        XCTAssertEqual(TrialConfig.screenshotProxy(for: TrialConfig.defaultProxyBaseURL + "/"),
                       TrialConfig.defaultProxyBaseURL + "-screenshot")
        XCTAssertEqual(TrialConfig.screenshotProxy(for: "https://example.com/custom/v1"),
                       "https://example.com/custom/v1")
        let generation = UUID()
        let settlement = TrialStreamGate()
        let refresh = TrialStreamGate()
        defer { Task { await settlement.release(); await refresh.release() } }
        var response = TranslationURLProtocol.Response.batch(#"{"results":[{"i":0,"t":"你好"}]}"#)
        response.headers = ["X-Trial-Cost-Micro-Yuan": "10", "X-Trial-Charged-Micro-Yuan": "0",
                            "X-Trial-Balance-Micro-Yuan": "100"]
        TranslationURLProtocol.reset([response])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let account = TrialStreamingAccount(
            accessToken: { TrialActor.Credential(token: "unit-test-token", generation: generation) },
            applySettlement: { _, generation in await settlement.wait(generation: generation) },
            refreshBalance: { generation in await refresh.wait(generation: generation) }
        )
        let base = TrialProxyTranslator(proxyBaseURL: TrialConfig.defaultProxyBaseURL,
                                        session: URLSession(configuration: configuration), streamingAccount: account)
        let plan = ScreenshotTranslationPlan(blocks: [.text(runs: [.init(text: "Hello", isStrong: false)], heading: nil)])
        let progress = TranslationProgress(timeoutSeconds: 12)
        defer { progress.cancel() }
        progress.start(translator: ScreenshotPlanTranslator(base: base, plan: plan),
                       originals: [plan.originalMarkdown], target: .chinese)

        for _ in 0..<500 {
            if await settlement.started { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let settlementStarted = await settlement.started
        let refreshStartedBeforeSettlement = await refresh.started
        XCTAssertTrue(settlementStarted)
        XCTAssertFalse(refreshStartedBeforeSettlement)
        guard case .loading = progress.state else { return XCTFail("Expected the settlement to finish first") }

        await settlement.release()
        for _ in 0..<500 {
            if case .success = progress.state, await refresh.started { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(progress.displayedTranslation, "你好")
        let refreshGeneration = await refresh.generation
        let refreshFinished = await refresh.finished
        XCTAssertEqual(refreshGeneration, generation)
        XCTAssertFalse(refreshFinished)
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
        XCTAssertEqual(TranslationURLProtocol.requests().first?.url?.path, "/v1-screenshot/chat/completions")
    }

    func testFormatPreservingSelectionShowsTranslationBeforeTrialAccountRefresh() async throws {
        let source = "Run `hello world` now.\n\nCheck the result."
        let prepared = SelectionFormatPipeline.prepare(source)
        XCTAssertEqual(prepared.segmentsToTranslate, ["Run ⟦MD:icode:0⟧ now.", "Check the result."])
        let translations = ["现在运行 ⟦MD:icode:0⟧。", "检查结果。"]
        let expected = prepared.restore(translatedSegments: translations)
        XCTAssertEqual(expected, "现在运行 `hello world`。\n\n检查结果。")
        let generation = UUID()
        let refresh = TrialStreamGate()
        let receipts = SettlementCollector()
        defer { Task { await refresh.release() } }
        let base = trialSelectionTranslator(
            response: selectionBatchResponse(translations),
            generation: generation,
            refresh: refresh,
            receipts: receipts
        )
        XCTAssertFalse(base.allowsAutomaticLineFallback)
        let progress = TranslationProgress(timeoutSeconds: 12)
        defer { progress.cancel() }
        progress.start(
            translator: FormatPreservingTranslator(base: base, prepared: prepared),
            originals: [source],
            target: .chinese
        )

        for _ in 0..<500 {
            if case .success = progress.state, await refresh.started { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .success(let pairs) = progress.state else {
            return XCTFail("A multi-segment selection must show its translation before the account refresh finishes, got \(progress.state)")
        }
        XCTAssertEqual(pairs.map(\.translated), [expected])
        let refreshGeneration = await refresh.generation
        let refreshFinished = await refresh.finished
        XCTAssertEqual(refreshGeneration, generation)
        XCTAssertFalse(refreshFinished)
        let requests = TranslationURLProtocol.requests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.url?.path, "/v1/chat/completions")
        let header = try XCTUnwrap(requests.first?.value(forHTTPHeaderField: TrialHeaders.source))
        XCTAssertEqual(String(data: try XCTUnwrap(Data(base64Encoded: header)), encoding: .utf8),
                       prepared.segmentsToTranslate.joined(separator: "\n"))
        let settlements = await receipts.values
        XCTAssertEqual(settlements.map(\.chargedMicroYuan), [0])
        await refresh.release()
        for _ in 0..<500 {
            if await refresh.finished { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let awaitedAssertion1 = await refresh.finished
        XCTAssertTrue(awaitedAssertion1)
    }

    func testSelectionLineBatchShowsTranslationBeforeTrialAccountRefresh() async throws {
        let generation = UUID()
        let refresh = TrialStreamGate()
        let receipts = SettlementCollector()
        defer { Task { await refresh.release() } }
        let base = trialSelectionTranslator(
            response: selectionBatchResponse(["你好", "世界"]),
            generation: generation,
            refresh: refresh,
            receipts: receipts
        )
        let progress = TranslationProgress(timeoutSeconds: 12)
        defer { progress.cancel() }
        // Line-count fallback calls translate() with one item per line. Official trial turns that
        // fallback off; this still locks the call it would make, and any direct multi-line batch.
        progress.start(
            translator: FormatPreservingTranslator(base: base, prepared: SelectionFormatPipeline.prepare("Hello")),
            originals: ["Hello", "World"],
            target: .chinese
        )

        for _ in 0..<500 {
            if case .success = progress.state, await refresh.started { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .success(let pairs) = progress.state else {
            return XCTFail("A line batch must show its translation before the account refresh finishes, got \(progress.state)")
        }
        XCTAssertEqual(pairs.map(\.translated), ["你好", "世界"])
        let awaitedAssertion2 = await refresh.generation
        XCTAssertEqual(awaitedAssertion2, generation)
        let awaitedAssertion3 = await refresh.finished
        XCTAssertFalse(awaitedAssertion3)
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
        let awaitedAssertion4 = await receipts.values.map(\.chargedMicroYuan)
        XCTAssertEqual(awaitedAssertion4, [0])
    }

    func testEditedSelectionRetranslateShowsTranslationBeforeTrialAccountRefresh() async throws {
        let source = "Run `hello world` now.\n\nCheck the result."
        let options = SelectionFormatOptions(smartPurify: false, preserveMarkdown: true)
        let prepared = SelectionFormatPipeline.prepare(source, options: options)
        XCTAssertEqual(prepared.segmentsToTranslate, ["Run ⟦MD:icode:0⟧ now.", "Check the result."])
        let expected = prepared.restore(translatedSegments: ["现在运行 ⟦MD:icode:0⟧。", "检查结果。"])
        let generation = UUID()
        let refresh = TrialStreamGate()
        let receipts = SettlementCollector()
        defer { Task { await refresh.release() } }
        let base = trialSelectionTranslator(
            response: selectionBatchResponse(["现在运行 ⟦MD:icode:0⟧。", "检查结果。"]),
            generation: generation,
            refresh: refresh,
            receipts: receipts
        )
        let progress = TranslationProgress(timeoutSeconds: 12)
        defer { progress.cancel() }
        progress.prepareRetry = { _ in
            .ready(.init(translator: base, explainer: FailingTermExplainer(message: "unused")))
        }
        progress.start(translator: FixedTranslator(), originals: ["Previous"], target: .chinese)
        for _ in 0..<100 {
            if case .success = progress.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .success(let setup) = progress.state else {
            return XCTFail("Expected the previous translation before editing, got \(progress.state)")
        }
        XCTAssertEqual(setup.first?.translated, "你好")
        let awaitedAssertion5 = await refresh.started
        XCTAssertFalse(awaitedAssertion5)
        progress.editSource(source)
        progress.retry()

        for _ in 0..<500 {
            if case .success(let pairs) = progress.state, pairs.first?.translated == expected, await refresh.started {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .success(let pairs) = progress.state else {
            return XCTFail("Editing the source and retranslating must show the new translation before the account refresh finishes, got \(progress.state)")
        }
        XCTAssertEqual(pairs.map(\.translated), [expected])
        let awaitedAssertion6 = await refresh.generation
        XCTAssertEqual(awaitedAssertion6, generation)
        let awaitedAssertion7 = await refresh.finished
        XCTAssertFalse(awaitedAssertion7)
        let requests = TranslationURLProtocol.requests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.url?.path, "/v1/chat/completions")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(requests.first?.httpBody)) as? [String: Any])
        XCTAssertNil(body["stream"])
    }

    func testFailedSelectionTranslationDoesNotWaitForTrialAccountRefresh() async throws {
        let generation = UUID()
        let refresh = TrialStreamGate()
        let receipts = SettlementCollector()
        defer { Task { await refresh.release() } }
        let translator = trialSelectionTranslator(
            response: .init(status: 500, body: #"{"error":{"message":"upstream"}}"#),
            generation: generation,
            refresh: refresh,
            receipts: receipts
        )
        let progress = TranslationProgress(timeoutSeconds: 12)
        defer { progress.cancel() }
        progress.start(translator: translator, originals: ["Hello"], target: .chinese)

        for _ in 0..<500 {
            if case .failed = progress.state, await refresh.started { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed = progress.state else {
            return XCTFail("A failed selection translation must surface without waiting for the account refresh, got \(progress.state)")
        }
        let awaitedAssertion8 = await refresh.generation
        XCTAssertEqual(awaitedAssertion8, generation)
        let awaitedAssertion9 = await refresh.finished
        XCTAssertFalse(awaitedAssertion9)
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
        let awaitedAssertion10 = await receipts.values.isEmpty
        XCTAssertTrue(awaitedAssertion10)
        await refresh.release()
        for _ in 0..<500 {
            if await refresh.finished { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let awaitedAssertion11 = await refresh.finished
        XCTAssertTrue(awaitedAssertion11)
    }

    func testTrialStreamFailureDoesNotWaitForSlowBalanceRefresh() async {
        let settlement = TrialStreamGate()
        let refresh = TrialStreamGate()
        defer { Task { await settlement.release(); await refresh.release() } }
        let truncated = "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\n"
        let translator = trialStreamTranslator(body: truncated, generation: UUID(), settlement: settlement, refresh: refresh)
        let progress = TranslationProgress(timeoutSeconds: 10)
        progress.startStreaming(translator: translator, original: "Hello", target: .chinese)
        for _ in 0..<500 {
            if case .failed = progress.state, await refresh.started { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed = progress.state else {
            return XCTFail("A truncated stream must fail without waiting for account refresh")
        }
        let refreshStarted = await refresh.started
        let refreshFinished = await refresh.finished
        XCTAssertTrue(refreshStarted)
        XCTAssertFalse(refreshFinished)
        await refresh.release()
        for _ in 0..<500 {
            if await refresh.finished { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let refreshed = await refresh.finished
        XCTAssertTrue(refreshed)
    }

    func testCancelledTrialStreamCannotOverwriteNewRequestOrRefreshOldAccount() async {
        let settlement = TrialStreamGate()
        let refresh = TrialStreamGate()
        defer { Task { await settlement.release(); await refresh.release() } }
        let translator = trialStreamTranslator(body: settledTrialStream, generation: UUID(),
                                               settlement: settlement, refresh: refresh)
        let progress = TranslationProgress(timeoutSeconds: 10)
        progress.startStreaming(translator: translator, original: "Hello", target: .chinese)
        for _ in 0..<500 {
            if await settlement.started { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let settlementStarted = await settlement.started
        XCTAssertTrue(settlementStarted)
        progress.start(translator: FixedTranslator(), originals: ["New"], target: .chinese)
        await settlement.release()
        for _ in 0..<500 {
            if case .success = progress.state { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(100))
        guard case .success(let pairs) = progress.state else {
            return XCTFail("Cancelled old request replaced the new result")
        }
        XCTAssertEqual(pairs.first?.original, "New")
        let refreshStarted = await refresh.started
        XCTAssertFalse(refreshStarted)
    }

    func testBackgroundBalanceRefreshIsCancelledAtDeadline() async {
        let refresh = CancellableTrialRefresh()
        let account = TrialStreamingAccount(
            accessToken: { throw CancellationError() },
            applySettlement: { _, _ in },
            refreshBalance: { _ in await refresh.run() }
        )
        account.refreshInBackground(generation: UUID(), timeoutSeconds: 0.05)
        for _ in 0..<500 {
            if await refresh.cancelled { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let started = await refresh.started
        let cancelled = await refresh.cancelled
        XCTAssertTrue(started)
        XCTAssertTrue(cancelled)
    }

    private var settledTrialStream: String {
        "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\n" +
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" +
        "data: {\"choices\":[],\"translatehud_trial\":{\"costMicroYuan\":10,\"chargedMicroYuan\":0,\"balanceMicroYuan\":100}}\n\n" +
        "data: [DONE]\n\n"
    }

    private func selectionBatchResponse(_ translations: [String]) -> TranslationURLProtocol.Response {
        let results = translations.enumerated().map { ["i": $0.offset, "t": $0.element] }
        let content = String(decoding: try! JSONSerialization.data(withJSONObject: ["results": results]), as: UTF8.self)
        var response = TranslationURLProtocol.Response.batch(content)
        response.headers = ["X-Trial-Cost-Micro-Yuan": "10", "X-Trial-Charged-Micro-Yuan": "0",
                            "X-Trial-Balance-Micro-Yuan": "100"]
        return response
    }

    private func trialSelectionTranslator(
        response: TranslationURLProtocol.Response,
        generation: UUID,
        refresh: TrialStreamGate,
        receipts: SettlementCollector
    ) -> TrialProxyTranslator {
        TranslationURLProtocol.reset([response])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let account = TrialStreamingAccount(
            accessToken: { TrialActor.Credential(token: "unit-test-token", generation: generation) },
            applySettlement: { receipt, _ in await receipts.add(receipt) },
            refreshBalance: { generation in await refresh.wait(generation: generation) }
        )
        return TrialProxyTranslator(proxyBaseURL: "https://example.com/v1",
                                    session: URLSession(configuration: configuration),
                                    streamingAccount: account)
    }

    private func trialStreamTranslator(body: String, generation: UUID, settlement: TrialStreamGate,
                                       refresh: TrialStreamGate) -> TrialProxyTranslator {
        TranslationURLProtocol.reset([.init(body: body)])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let account = TrialStreamingAccount(
            accessToken: { TrialActor.Credential(token: "unit-test-token", generation: generation) },
            applySettlement: { _, generation in await settlement.wait(generation: generation) },
            refreshBalance: { generation in await refresh.wait(generation: generation) }
        )
        return TrialProxyTranslator(proxyBaseURL: "https://example.com/v1",
                                    session: URLSession(configuration: configuration), streamingAccount: account)
    }

    func testStreamingOutputRenewsIdleTimeout() async throws {
        let value = try await withStreamingTimeout(idleSeconds: 0.08, totalSeconds: 1) { activity in
            for _ in 0..<6 {
                try await Task.sleep(for: .milliseconds(30))
                await activity.touch()
            }
            return "complete"
        }
        XCTAssertEqual(value, "complete")
    }

    func testSilentStreamTimesOut() async {
        do {
            _ = try await withStreamingTimeout(idleSeconds: 0.03, totalSeconds: 1) { _ in
                try await Task.sleep(for: .seconds(2))
                return "late"
            }
            XCTFail("Expected idle timeout")
        } catch is TranslationTimeoutError {} catch { XCTFail("Unexpected error: \(error)") }
    }

    func testHardTimeoutBoundsActiveStream() async {
        do {
            _ = try await withStreamingTimeout(idleSeconds: 1, totalSeconds: 0.08) { activity in
                for _ in 0..<20 {
                    try await Task.sleep(for: .milliseconds(20))
                    await activity.touch()
                }
                return "late"
            }
            XCTFail("Expected total timeout")
        } catch is TranslationTimeoutError {} catch { XCTFail("Unexpected error: \(error)") }
    }

    func testEmptyOCRFinishesWithoutNetwork() async throws {
        let progress = TranslationProgress()
        progress.start(translator: FixedTranslator(), originals: [], target: .chinese)
        try await Task.sleep(for: .milliseconds(30))
        guard case .success(let pairs) = progress.state else { return XCTFail("Expected empty result") }
        XCTAssertTrue(pairs.isEmpty)
    }

    private func syntheticResponse(_ edit: (inout [[String: Any]]) -> Void) throws -> String {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ScreenshotTables/synthetic-structured-response.json")
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [String: Any])
        var choices = try XCTUnwrap(body["choices"] as? [[String: Any]])
        var message = try XCTUnwrap(choices[0]["message"] as? [String: Any])
        let content = try XCTUnwrap(message["content"] as? String)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        var results = try XCTUnwrap(payload["results"] as? [[String: Any]])
        edit(&results)
        payload["results"] = results
        message["content"] = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        choices[0]["message"] = message
        body["choices"] = choices
        return String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
    }

    private func syntheticScreenshotPlan() -> ScreenshotTranslationPlan {
        let rows = [["Name", "Region", "Notes"], ["A B", "New York", "slow response"],
                    ["Beta", "Los Angeles", ""], ["人工智能系统", "大模型", "处理中"]]
        var cellRuns = rows.map { $0.map { [ScreenshotTextRun(text: $0, isStrong: false)] } }
        cellRuns[1][0] = [.init(text: "A ", isStrong: false), .init(text: "B", isStrong: true)]
        cellRuns[1][1] = [.init(text: "New ", isStrong: false), .init(text: "York", isStrong: true)]
        cellRuns[1][2] = [.init(text: "slow", isStrong: true), .init(text: " response", isStrong: false)]
        cellRuns[3][0] = [.init(text: "人工", isStrong: false), .init(text: "智能", isStrong: true), .init(text: "系统", isStrong: false)]
        return ScreenshotTranslationPlan(blocks: [
            .text(runs: [.init(text: "Product Status Report", isStrong: true)], heading: 1),
            .text(runs: [.init(text: "Quarterly Overview", isStrong: true)], heading: 2),
            .text(runs: [.init(text: "Please check the ", isStrong: false), .init(text: "highlighted details", isStrong: true),
                         .init(text: " before review.", isStrong: false)], heading: nil),
            .text(runs: [.init(text: "Empty cells must remain empty.", isStrong: false)], heading: nil),
            .table(rows: rows, cellRuns: cellRuns)
        ])
    }

    private func collect(_ translator: OpenAICompatibleTranslator, source: String = "Hello") async throws -> String {
        var result = ""
        for try await event in translator.translateStreaming(source, to: .chinese) {
            if case .delta(let partial) = event { result = partial }
        }
        return result
    }

    private func streamResult(_ text: String) -> TranslationURLProtocol.Response {
        let payload: [String: Any] = ["choices": [["delta": ["content": text]]]]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        let json = String(data: data, encoding: .utf8)!
        return .init(body: "data: \(json)\n\ndata: [DONE]\n\n")
    }

    private func batchResult(_ text: String) -> TranslationURLProtocol.Response {
        let data = try! JSONSerialization.data(withJSONObject: ["results": [["i": 0, "t": text]]])
        return .batch(String(data: data, encoding: .utf8)!)
    }

    private func mockTranslator(responses: [TranslationURLProtocol.Response], trial: Bool = false) -> OpenAICompatibleTranslator {
        TranslationURLProtocol.reset(responses)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        return OpenAICompatibleTranslator(
            config: ProviderConfig(baseURL: "https://example.com/v1", model: "test", apiKey: ""),
            session: URLSession(configuration: configuration),
            onTrialSettlement: trial ? { _ in } : nil
        )
    }
}

private struct ScreenshotTrialHTTPClient: ScreenshotStyledTranslator, ScreenshotTrialBillingRoute {
    let client: OpenAICompatibleTranslator

    func translateScreenshot(_ items: [ScreenshotStyledText], to target: TargetLanguage, context: SelectionFetcher.TextContext?) async throws -> ScreenshotTrialResult {
        try await ScreenshotTrialRequest(config: client.config, session: client.session,
                                         applySettlement: client.onTrialSettlement ?? { _ in })
            .translate(items, to: target, context: context)
    }

    func translate(_ texts: [String], to target: TargetLanguage, context: SelectionFetcher.TextContext?) async throws -> [String] {
        try await client.translate(texts, to: target, context: context)
    }

    func translateStyled(_ items: [ScreenshotStyledText], to target: TargetLanguage, context: SelectionFetcher.TextContext?) async throws -> [ScreenshotStyledText] {
        try await client.translateStyledTrial(items, to: target, context: context)
    }
}

private actor SettlementCollector {
    private(set) var values: [TrialSettlement] = []
    func add(_ value: TrialSettlement) { values.append(value) }
}

private actor TrialStreamGate {
    private(set) var started = false
    private(set) var finished = false
    private(set) var wasCancelled = false
    private(set) var generation: UUID?
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait(generation: UUID) async {
        started = true
        wasCancelled = Task.isCancelled
        self.generation = generation
        if !released {
            await withCheckedContinuation { continuation = $0 }
        }
        finished = true
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor CancellableTrialRefresh {
    private(set) var started = false
    private(set) var cancelled = false

    func run() async {
        started = true
        do { try await Task.sleep(for: .seconds(5)) }
        catch { cancelled = Task.isCancelled }
    }
}

private struct FixedTranslator: Translator {
    func translate(
        _ texts: [String],
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext?
    ) async throws -> [String] {
        texts.map { _ in "你好" }
    }
}

private actor LateFailureTranslator: Translator {
    private(set) var started = false
    func translate(
        _ texts: [String],
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext?
    ) async throws -> [String] {
        started = true
        do { try await Task.sleep(for: .seconds(2)) }
        catch {
            // Some transports report URLError after cancellation instead of CancellationError.
            throw URLError(.cancelled)
        }
        return []
    }
}

private final class TranslationURLProtocol: URLProtocol, @unchecked Sendable {
    struct Response {
        var status = 200
        let body: String
        var error: NSError? = nil
        var headers: [String: String]? = nil
        static func batch(_ content: String) -> Response {
            let data = try! JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content]]]])
            return Response(body: String(data: data, encoding: .utf8)!)
        }
    }

    private static let lock = NSLock()
    private static var responses: [Response] = []
    private static var received: [URLRequest] = []

    static func reset(_ responses: [Response]) {
        lock.lock()
        defer { lock.unlock() }
        self.responses = responses
        received = []
    }

    static func requests() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var captured = request
        if captured.httpBody == nil, let stream = captured.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            captured.httpBody = data
        }
        Self.lock.lock()
        Self.received.append(captured)
        let response = Self.responses.isEmpty ? Response(status: 500, body: "No fixture") : Self.responses.removeFirst()
        Self.lock.unlock()
        if let error = response.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: response.status, httpVersion: nil, headerFields: response.headers)!, cacheStoragePolicy: .notAllowed)
        let body = response.body.replacingOccurrences(
            of: "<first-request-id>",
            with: request.value(forHTTPHeaderField: "X-TranslateHUD-Request-Id") ?? ""
        )
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class HoldingSSEServer: @unchecked Sendable {
    let ready = XCTestExpectation(description: "local SSE listener ready")
    private let listener: NWListener
    private let queue = DispatchQueue(label: "translatehud.sse-test")
    private let lock = NSLock()
    private var connection: NWConnection?
    private var finished = false

    var port: UInt16? { listener.port?.rawValue }
    var didFinish: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    init(body: String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host("127.0.0.1"), port: .any)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [ready] state in
            if case .ready = state { ready.fulfill() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.lock.lock()
            self.connection = connection
            self.lock.unlock()
            connection.start(queue: self.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                let headers = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: keep-alive\r\n\r\n"
                var bytes = Data(headers.utf8)
                // Keep-alive comments also fill URLSession's receive buffer without ending the stream.
                bytes.append(Self.chunk(body + String(repeating: ": keepalive\n", count: 8_192)))
                connection.send(content: bytes, completion: .contentProcessed { _ in })
            }
        }
        listener.start(queue: queue)
    }

    func end(with body: String) {
        lock.lock()
        finished = true
        let connection = connection
        lock.unlock()
        var bytes = Self.chunk(body)
        bytes.append(Data("0\r\n\r\n".utf8))
        connection?.send(content: bytes, completion: .contentProcessed { _ in })
    }

    func stop() {
        lock.lock()
        let connection = connection
        self.connection = nil
        lock.unlock()
        connection?.cancel()
        listener.cancel()
    }

    private static func chunk(_ text: String) -> Data {
        let bytes = Data(text.utf8)
        var chunk = Data("\(String(bytes.count, radix: 16))\r\n".utf8)
        chunk.append(bytes)
        chunk.append(Data("\r\n".utf8))
        return chunk
    }
}

extension TranslationReliabilityTests {
    private struct LocalQCFixture: Codable {
        let id: String
        let source: String
        let candidate: String
        let humanExpectation: String
    }

    private func localQCFixtures() -> [LocalQCFixture] {
        let prefix = "desktop welcome: Web RPC failed 诊断报告："
        let translated = "桌面欢迎界面：网页远程调用失败。诊断报告："
        let path = "/Users/demo/Project Files/logs/run.log"
        return [
            .init(id: "space_in_component", source: prefix + " " + path, candidate: translated + " " + path, humanExpectation: "positive: translated prose, retained complete spaced path"),
            .init(id: "slash_space", source: prefix + " " + path.replacingOccurrences(of: "/logs", with: "/ logs"), candidate: translated + " " + path.replacingOccurrences(of: "/logs", with: "/ logs"), humanExpectation: "positive intent; deliberately supplied slash-space bytes, NOT a visual wrap"),
            .init(id: "adjacent_label", source: prefix + path, candidate: translated + path, humanExpectation: "positive: no whitespace between label and path"),
            .init(id: "hard_newline", source: prefix + " " + path.replacingOccurrences(of: "Files/", with: "Files/\n"), candidate: translated + " " + path.replacingOccurrences(of: "Files/", with: "Files/\n"), humanExpectation: "positive intent; explicit LF inside supplied literal, NOT inferred visual wrapping"),
            .init(id: "protected_inline", source: "Open report `" + path + "` and https://example.com/a", candidate: "打开报告 `" + path + "` 和 https://example.com/a", humanExpectation: "positive: code, URL, complete spaced path retained"),
            .init(id: "echo", source: prefix + " " + path, candidate: prefix + " " + path, humanExpectation: "negative: ordinary English echo"),
            .init(id: "chinese_shell", source: prefix + " " + path, candidate: "以下为诊断信息：" + prefix + " " + path, humanExpectation: "negative: Chinese shell does not translate prose"),
            .init(id: "heading", source: "desktop welcome failed\n正文说明", candidate: "desktop welcome failed\n正文已经完整翻译并有足够的中文说明文字。", humanExpectation: "negative: unchanged English heading despite Chinese body")
        ]
    }

    func testQCObservationIsEquivalentAndDoesNotWeakenProtectedOrProseContracts() throws {
        for fixture in localQCFixtures() {
            let baseline = TranslationValidator.validate(input: fixture.source, output: fixture.candidate, target: .chinese)
            var observation: TranslationValidator.Observation?
            let observed = TranslationValidator.validate(input: fixture.source, output: fixture.candidate, target: .chinese, observe: {
                observation = $0
                throw NSError(domain: "intentional-local-QC-observer", code: 1)
            })
            XCTAssertEqual(observed, baseline)
            XCTAssertNotNil(observation)
            if !["echo", "chinese_shell", "heading"].contains(fixture.id) {
                XCTAssertTrue(baseline.isEmpty, "All five previously observed MANUAL positives retain their real validator contract")
            }
            if ["echo", "chinese_shell", "heading"].contains(fixture.id) { XCTAssertTrue(baseline.contains(.underTranslated)) }
            // Unquoted spaced-path positives are measurements, not manufactured passing assertions.
        }
        var empty: TranslationValidator.Observation?
        XCTAssertEqual(TranslationValidator.validate(input: "source", output: "", target: .chinese, observe: { empty = $0 }), [.emptyOutput])
        XCTAssertEqual(empty?.events.first?.outcome, "notReached_emptyOutput")
    }

    func testExportOptInLocalSpacedLiteralQCReplay() async throws {
        let env = ProcessInfo.processInfo.environment
        let outputKey = "TRANSLATEHUD_QC_REPLAY_OUTPUT"
        let fixtureKey = "TRANSLATEHUD_QC_REPLAY_FIXTURE"
        guard let outputPath = env[outputKey] else {
            if env[fixtureKey] != nil { throw NSError(domain: "QCReplay output required", code: 1) }
            throw XCTSkip("Local QC replay not explicitly requested")
        }
        guard outputPath.hasPrefix("/") else { throw NSError(domain: "QCReplay absolute output required", code: 2) }
        func rejectAliases(_ url: URL) throws {
            var component = URL(fileURLWithPath: "/", isDirectory: true)
            for part in url.pathComponents.dropFirst() {
                component.appendPathComponent(part)
                let values = try component.resourceValues(forKeys: [.isSymbolicLinkKey, .isAliasFileKey])
                guard values.isSymbolicLink != true, values.isAliasFile != true else { throw NSError(domain: "QCReplay alias refused", code: 3) }
            }
        }
        let output = URL(fileURLWithPath: outputPath).standardizedFileURL
        try rejectAliases(output.deletingLastPathComponent())
        var fixtures = localQCFixtures()
        var provenance = "HUMAN/MANUAL fixed synthetic fixtures; not historical source/candidate or model responses"
        if let path = env[fixtureKey] {
            guard path.hasPrefix("/") else { throw NSError(domain: "QCReplay absolute fixture required", code: 4) }
            let url = URL(fileURLWithPath: path).standardizedFileURL
            try rejectAliases(url)
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.referenceCount] as? NSNumber)?.intValue == 1,
                  ((attrs[.size] as? NSNumber)?.intValue ?? 65_537) <= 65_536 else { throw NSError(domain: "QCReplay single regular bounded fixture required", code: 5) }
            let data = try Data(contentsOf: url)
            guard data.count <= 65_536 else { throw NSError(domain: "QCReplay fixture size", code: 6) }
            fixtures = [try JSONDecoder().decode(LocalQCFixture.self, from: data)]
            provenance = "EXPLICIT caller-supplied single local fixture; source/candidate provenance is caller's claim, NOT recovered historical response"
        }
        guard fixtures.count <= 8,
              (try? FileManager.default.attributesOfItem(atPath: output.path)) == nil,
              Darwin.mkdir(output.path, 0o700) == 0 else { throw NSError(domain: "QCReplay fresh exclusive output required", code: 7) }
        try await writeLocalQCReplay(fixtures: fixtures, output: output, provenance: provenance)
        print("LOCAL_QC_REPLAY_EVIDENCE=VALID; offline observations, NOT historical reproduction or acceptance")
    }

    private func qcError(_ error: Error) -> [String: Any] {
        var result: [String: Any] = ["outcome": "otherError", "errorType": String(reflecting: type(of: error))]
        if let failure = error as? ScreenshotSettledFailure {
            result["outcome"] = "settledFailure"
            result["stage"] = String(describing: failure.stage)
        } else if let failure = error as? ScreenshotUnconfirmedFailure {
            result["outcome"] = "unconfirmedFailure"
            result["stage"] = String(describing: failure.stage)
        } else if let failure = error as? TranslationError {
            switch failure {
            case .parse: result["outcome"] = "parseError"
            case .quality: result["outcome"] = "qualityError"
            default: result["outcome"] = "otherTranslationError"
            }
        } else if let failure = error as? URLError {
            result["outcome"] = "transportError"
            result["urlErrorCode"] = failure.code.rawValue
        }
        return result // No arbitrary localized descriptions or provider bodies.
    }

    private func captureQCTrial(_ operation: @MainActor () async throws -> [String: Any]) async -> [String: Any] {
        do { return try await operation() } catch { return qcError(error) }
    }

    private func localQCTrial(_ fixture: LocalQCFixture) async throws -> [String: Any] {
        // Raw constructor is a separate representability probe, NEVER the primary trial plan.
        let raw = ScreenshotTranslationPlan(blocks: [.text(runs: [.init(text: fixture.source, isStrong: false)], heading: nil)])
        XCTAssertEqual(raw.sourceTexts, [fixture.source])
        var rawRender: [String: Any]
        do { rawRender = ["outcome": "rendered", "markdown": try raw.render(raw.sourceItems)] }
        catch { rawRender = qcError(error) }
        var planning: [String: Any] = [
            "primaryRoute": "ScreenshotPlainText.plan(from:) -- same text-only planner used by ScreenshotTablePipeline.plainPlan; NOT Vision/image/table routing",
            "rawConstructorProbe_NOT_primary": ["sourceItems": raw.sourceTexts, "sourceIsRepresentable": raw.sourceIsRepresentable, "render": rawRender] as [String: Any],
            "geometryProvenance": "SYNTHETIC: LF-separated source components, x=.1,width=.8,height=.02,y=.94-.055*ordinal; LF separators are not line text. CR remains in component bytes. Max16 lines."]
        let components = fixture.source.components(separatedBy: "\n")
        planning["inputLFComponentCount"] = components.count
        func notReached(_ reason: String) -> [String: Any] {
            var result = planning
            result["outcome"] = "notReached"
            result["reason"] = reason
            result["trialReach"] = "notReached"
            result["transportReach"] = "notReached"
            result["responseReach"] = "notReached"
            result["requestCount"] = 0
            result["fakeReceiptCount"] = 0
            return result
        }
        guard components.count <= 16 else { return notReached("syntheticGeometryLimit_noPlannerInvocation") }
        let lines = components.enumerated().map { ordinal, text in
            OCRService.Line(text: text, normalizedBox: CGRect(x: 0.1, y: CGFloat(0.94 - Double(ordinal) * 0.055), width: 0.8, height: 0.02), confidence: 1)
        }
        var normalization: ScreenshotPlainText.Observation?
        let plan = ScreenshotPlainText.plan(from: lines, observe: { normalization = $0 })
        planning["syntheticLineInputs"] = lines.enumerated().map { ordinal, line in
            ["ordinal": ordinal, "text": line.text, "boxXYWH": [Double(line.normalizedBox.minX), Double(line.normalizedBox.minY), Double(line.normalizedBox.width), Double(line.normalizedBox.height)]] as [String: Any]
        }
        planning["planSourceItems"] = plan.sourceTexts
        let representable = plan.sourceIsRepresentable
        planning["planSourceIsRepresentable"] = representable
        let exactSingleItem = plan.sourceTexts.count == 1 && plan.sourceTexts[0].utf8.elementsEqual(fixture.source.utf8)
        planning["exactSingleItemSourcePreserved"] = exactSingleItem
        if let normalization {
            planning["actualPlannerBlocks"] = normalization.blocks.map(\.text)
            planning["actualJoinDecisions"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(normalization.decisions))
        }
        var renderProbe: [String: Any]
        do { renderProbe = ["outcome": "rendered", "markdown": try plan.render(plan.sourceItems)] }
        catch { renderProbe = qcError(error) }
        planning["actualPlanRenderProbe"] = renderProbe
        guard !plan.sourceItems.isEmpty else { return notReached("productionTextPlannerEmpty") }
        guard representable else { return notReached("productionTextPlannerUnrenderable_noGuardBypass") }
        // An arbitrary whole-candidate fixture has no trusted item alignment after splitting/joining.
        // Only byte-identical one-item input permits using the unchanged supplied candidate.
        guard exactSingleItem else { return notReached("unmappableCandidateAfterPlanning_noInventedPerItemTranslation") }
        planning["candidateMapping"] = ["method": "byte-identical single source item; whole supplied candidate maps to item0", "candidates": [fixture.candidate]] as [String: Any]
        XCTAssertEqual(plan.sourceTexts, [fixture.source])
        // Harness setup/schema failures remain fatal, outside the trial-error catch.
        let content = try JSONSerialization.data(withJSONObject: ["results": [["i": 0, "t": fixture.candidate, "boldRanges": []]]])
        let receipt: [String: Int] = ["costMicroYuan": 10, "chargedMicroYuan": 10, "balanceMicroYuan": 100]
        let body = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": String(decoding: content, as: UTF8.self)], "finish_reason": "stop"]], "translatehud_trial": receipt])
        TranslationURLProtocol.reset([.init(status: 200, body: String(decoding: body, as: UTF8.self))])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let settlements = SettlementCollector()
        let client = OpenAICompatibleTranslator(config: ProviderConfig(baseURL: "https://example.invalid/v1", model: "offline-fixture", apiKey: ""), session: session, onTrialSettlement: { value in await settlements.add(value) })
        var chain = await captureQCTrial {
            let values = try await ScreenshotPlanTranslator(base: ScreenshotTrialHTTPClient(client: client), plan: plan).translate([plan.originalMarkdown], to: .chinese, context: nil)
            return ["outcome": "accepted", "renderedMarkdown": values]
        }
        let receipts = await settlements.values
        let requests = TranslationURLProtocol.requests().count
        chain.merge(planning) { _, new in new }
        chain["planSourceIsRepresentable"] = representable
        chain["actualPlanRenderProbe"] = renderProbe
        chain["requestCount"] = requests
        chain["fakeReceiptCount"] = receipts.count
        chain["transportReach"] = requests == 0 ? "notReached" : "URLProtocolIntercepted"
        chain["responseReach"] = receipts.isEmpty ? "notIndependentlyObserved" : "settlementParsed"
        chain["trialReach"] = "ScreenshotPlanTranslatorCalled_afterPlannerAndExactMapping_seeTypedOutcomeForDownstreamStage"
        if ["accepted", "settledFailure"].contains(chain["outcome"] as? String ?? "") {
            XCTAssertEqual(requests, 1)
            XCTAssertEqual(receipts.count, 1)
        }
        XCTAssertLessThanOrEqual(requests, 1)
        XCTAssertLessThanOrEqual(receipts.count, 1)
        return chain
    }

    private func writeLocalQCReplay(
        fixtures: [LocalQCFixture], output: URL, provenance: String,
        trialOverride: (@MainActor (Int, LocalQCFixture) async throws -> [String: Any])? = nil
    ) async throws {
        guard !fixtures.isEmpty, fixtures.count <= 8 else { throw NSError(domain: "QCReplay case bound", code: 9) }
        var totalBytes = 0, written: [String] = []
        func write(_ object: [String: Any], _ name: String) throws {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            guard written.count < 18, data.count <= 1_000_000, totalBytes + data.count <= 4_000_000 else { throw NSError(domain: "QCReplay artifact bound", code: 10) }
            try data.write(to: output.appendingPathComponent(name), options: .withoutOverwriting)
            written.append(name)
            totalBytes += data.count
        }
        func identity(_ text: String) -> [String: Any] {
            ["utf8Bytes": text.utf8.count, "sha256": SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined(),
             "spaces": text.filter { $0 == " " }.count, "LF": text.filter { $0 == "\n" }.count, "CR": text.filter { $0 == "\r" }.count, "tabs": text.filter { $0 == "\t" }.count]
        }
        var index: [[String: Any]] = []
        for (ordinal, fixture) in fixtures.enumerated() {
            let validatorName = String(format: "%02d-validator.json", ordinal)
            let trialName = String(format: "%02d-trial.json", ordinal)
            var observation: TranslationValidator.Observation?
            let failures = TranslationValidator.validate(input: fixture.source, output: fixture.candidate, target: .chinese, observe: { observation = $0 })
            let actual = try XCTUnwrap(observation)
            // This immutable artifact MUST exist before plan/transport/trial work.
            try write(["ordinal": ordinal, "caseID": fixture.id, "provenance": provenance,
                "fixture": try JSONSerialization.jsonObject(with: JSONEncoder().encode(fixture)), "target": "zh-Hans", "itemIndex": 0,
                "sourceIdentity": identity(fixture.source), "candidateIdentity": identity(fixture.candidate),
                "decisionProvenance": "direct actual validate (trimmed); independent trial validation is not this observer",
                "actualValidate": try JSONSerialization.jsonObject(with: JSONEncoder().encode(actual)),
                "failures": failures.map { String(describing: $0) },
                "independentPredicateProbes_NOT_stage_reach": ["whole": TranslationValidator.isUnderTranslated(input: fixture.source, output: fixture.candidate, target: .chinese), "local": TranslationValidator.hasUntranslatedProseUnit(input: fixture.source, output: fixture.candidate, target: .chinese)],
                "companionSharedMasks_NOT_stage_reach": ["source": TranslationValidator.lexicalMaskForLocalReplay(fixture.source), "candidate": TranslationValidator.lexicalMaskForLocalReplay(fixture.candidate)]], validatorName)
            let chain: [String: Any]
            if let trialOverride {
                var value = await captureQCTrial { try await trialOverride(ordinal, fixture) }
                value["provenance"] = "DELIBERATE harness-test stub; NOT production observation"
                value["requestCount"] = 0
                value["fakeReceiptCount"] = 0
                value["trialReach"] = "deliberateStubOnly_noHTTP"
                chain = value
            } else {
                chain = try await localQCTrial(fixture)
            }
            // I/O/schema errors occur outside trial catch and are fatal to completion.
            try write(["ordinal": ordinal, "caseID": fixture.id, "actualOfflineTrial": chain], trialName)
            index.append(["ordinal": ordinal, "caseID": fixture.id, "validatorFile": validatorName, "trialFile": trialName])
        }
        try write(["schema": "local-qc-replay-v2", "provenance": provenance, "records": index,
                   "meaning": "All intended cases accounted, NOT semantic success or historical reproduction"], "replay.json")
        try write(["complete": true, "caseCount": fixtures.count, "validatorArtifactCount": fixtures.count,
                   "trialArtifactCount": fixtures.count, "externalProviderCalls": 0, "filesBeforeCompletion": written], "complete.json")
    }

    func testQCReplayTrialErrorPreservesValidatorAndContinues() async throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("qc-harness-" + UUID().uuidString)
        guard Darwin.mkdir(output.path, 0o700) == 0 else { throw NSError(domain: "QC harness fresh mkdir", code: 11) }
        defer { try? FileManager.default.removeItem(at: output) }
        let fixtures = Array(localQCFixtures().prefix(2)) // invariant test only, no user-case matrix expansion
        var visited: [Int] = []
        try await writeLocalQCReplay(fixtures: fixtures, output: output, provenance: "MANUAL harness invariant test") { ordinal, _ in
            XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent(String(format: "%02d-validator.json", ordinal)).path))
            visited.append(ordinal)
            if ordinal == 0 { throw URLError(.cannotConnectToHost) } // deliberate synthetic error, never a real request
            return ["outcome": "deliberateStubReturn", "requestCount": 0, "fakeReceiptCount": 0]
        }
        XCTAssertEqual(visited, [0, 1])
        let files = try FileManager.default.contentsOfDirectory(atPath: output.path)
        XCTAssertEqual(files.count, 6)
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: output.appendingPathComponent("00-trial.json"))) as? [String: Any])
        let firstTrial = try XCTUnwrap(first["actualOfflineTrial"] as? [String: Any])
        XCTAssertEqual(firstTrial["outcome"] as? String, "transportError")
        let second = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: output.appendingPathComponent("01-validator.json"))) as? [String: Any])
        XCTAssertNotNil(second["actualValidate"])
        XCTAssertEqual(second["caseID"] as? String, fixtures[1].id)
        XCTAssertThrowsError(try Data().write(to: output.appendingPathComponent("00-validator.json"), options: .withoutOverwriting))
    }
}

extension TranslationReliabilityTests {
    func testCompleteBatchWarnsOnlyAfterAllItemsAndKeepsHardPriorityInBothOrders() async throws {
        let softSource = "alpha bravo charlie delta", softOutput = "alpha bravo charlie 德尔塔"
        for hardFirst in [false, true] {
            let sources = hardFirst ? ["Hello welcome again", softSource] : [softSource, "Hello welcome again"]
            let outputs = hardFirst ? ["Hello welcome again", softOutput] : [softOutput, "Hello welcome again"]
            let data = try JSONSerialization.data(withJSONObject: ["results": outputs.enumerated().map { ["i": $0.offset, "t": $0.element] }])
            let fixture = TranslationURLProtocol.Response.batch(String(decoding: data, as: UTF8.self))
            let client = mockTranslator(responses: [fixture, fixture])
            do {
                _ = try await client.translate(sources, to: .chinese)
                XCTFail("Later/earlier hard failures must prevent soft display of the whole batch")
            } catch is TranslationSoftWarning { XCTFail("Mixed hard+soft cannot be a warning") }
            catch is TranslationError {}
            XCTAssertEqual(TranslationURLProtocol.requests().count, 2)
        }
        let client = mockTranslator(responses: [batchResult(softOutput)])
        do {
            _ = try await client.translate([softSource], to: .chinese)
            XCTFail("Soft result carries metadata instead of losing the validator verdict")
        } catch let warning as TranslationSoftWarning {
            XCTAssertEqual(warning.itemFailures, [[.underTranslated]])
            XCTAssertEqual(warning.sourceItems, [softSource])
            XCTAssertEqual(warning.providerCandidates, [softOutput])
            XCTAssertEqual(warning.outputs, [softOutput])
            XCTAssertTrue(warning.hasOnlySoftFailures)
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testSoftPolicyCannotAdmitMissingDuplicateOrUnparseableBatchMappings() async throws {
        for body in [#"{"results":[{"i":0,"t":"alpha bravo charlie 德尔塔"}]}"#,
                     #"{"results":[{"i":0,"t":"alpha bravo charlie 德尔塔"},{"i":0,"t":"你好"}]}"#,
                     "not JSON"] {
            let client = mockTranslator(responses: [.batch(body), .batch(body)])
            do {
                _ = try await client.translate(["alpha bravo charlie delta", "Hello"], to: .chinese)
                XCTFail("Incomplete mapping/JSON cannot become a warning")
            } catch is TranslationSoftWarning { XCTFail("Parse is hard") }
            catch is TranslationError {}
            XCTAssertLessThanOrEqual(TranslationURLProtocol.requests().count, 2)
        }
    }

    func testScreenshotCompleteHeadingAndTableCellsRenderSoftWarningWithTrueReceipt() async throws {
        let source = "alpha bravo charlie delta", candidate = "alpha bravo charlie 德尔塔"
        let plan = ScreenshotTranslationPlan(blocks: [
            .text(runs: [.init(text: source, isStrong: false)], heading: 1),
            .table(rows: [["Label", "Value"], [source, "Count"]])
        ])
        XCTAssertEqual(plan.sourceTexts, [source, "Label", "Value", source, "Count"])
        let outputs = [candidate, "标签", "值", candidate, "数量"]
        let content = try JSONSerialization.data(withJSONObject: ["results": outputs.enumerated().map { ["i": $0.offset, "t": $0.element, "boldRanges": []] as [String: Any] }])
        let receipt = ["costMicroYuan": 10, "chargedMicroYuan": 10, "balanceMicroYuan": 100]
        let envelope = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": String(decoding: content, as: UTF8.self)]]], "translatehud_trial": receipt])
        TranslationURLProtocol.reset([.init(status: 200, body: String(decoding: envelope, as: UTF8.self))])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranslationURLProtocol.self]
        let received = SettlementCollector()
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = OpenAICompatibleTranslator(config: ProviderConfig(baseURL: "https://example.invalid/v1", model: "OFFLINE-MANUAL", apiKey: ""),
            session: session, onTrialSettlement: { value in await received.add(value) })
        do {
            _ = try await ScreenshotPlanTranslator(base: ScreenshotTrialHTTPClient(client: client), plan: plan).translate([plan.originalMarkdown], to: .chinese, context: nil)
            XCTFail("Expected structured soft warning")
        } catch let warning as TranslationSoftWarning {
            XCTAssertEqual(warning.settled, true)
            XCTAssertEqual(warning.sourceItems, plan.sourceTexts)
            XCTAssertEqual(warning.providerCandidates, outputs)
            let expected = try plan.render(outputs.map { .init(text: $0, boldRanges: []) })
            XCTAssertEqual(warning.outputs, [expected])
            XCTAssertTrue(expected.contains("# " + candidate))
            XCTAssertTrue(expected.contains("| " + candidate + " | 数量 |"))
            XCTAssertTrue(warning.hasOnlySoftFailures)
        }
        let receipts = await received.values
        XCTAssertEqual(receipts.count, 1)
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1, "Soft warning neither refunds nor repeats billing")
    }

    func testSettledTableKeepsTranslationWhenOneCellLacksChinese() async throws {
        let plan = ScreenshotTranslationPlan(blocks: [.table(rows: [
            ["Product", "Amount", "Unit"],
            ["Milk Tea", "37", "oz"],
            ["Coffee", "32", ""],
        ])])
        let outputs = ["产品", "数量", "单位", "奶茶", "37", "oz", "咖啡", "32"]
        XCTAssertEqual(TranslationValidator.validate(input: "oz", output: "oz", target: .chinese),
                       [.missingTargetLanguageContent])

        let batch = try JSONSerialization.data(withJSONObject: ["results": outputs.enumerated().map {
            ["i": $0.offset, "t": $0.element, "boldRanges": []] as [String: Any]
        }])
        var response = TranslationURLProtocol.Response.batch(String(decoding: batch, as: UTF8.self))
        response.headers = ["X-Trial-Cost-Micro-Yuan": "10", "X-Trial-Charged-Micro-Yuan": "10",
                            "X-Trial-Balance-Micro-Yuan": "100"]
        let client = mockTranslator(responses: [response], trial: true)
        let translator = ScreenshotPlanTranslator(base: ScreenshotTrialHTTPClient(client: client), plan: plan)
        do {
            _ = try await translator.translate([plan.originalMarkdown], to: .chinese, context: nil)
            XCTFail("Expected the complete table to be displayed with a warning")
        } catch let warning as TranslationSoftWarning {
            XCTAssertEqual(warning.settled, true)
            XCTAssertEqual(warning.itemFailures[5], [.underTranslated])
            XCTAssertEqual(warning.sourceItems, plan.sourceTexts)
            XCTAssertEqual(warning.providerCandidates, outputs)
            XCTAssertEqual(warning.outputs, ["| 产品 | 数量 | 单位 |\n| --- | --- | --- |\n| 奶茶 | 37 | oz |\n| 咖啡 | 32 |  |"])
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testSettledEnglishTableKeepsMappedTranslationsWhenFourCellsEcho() async throws {
        let plan = ScreenshotTranslationPlan(blocks: [.table(rows: [
            ["季度报告", "CX7 Pro", "CX7 Max", "计划完成数量"],
            ["客户增长", "12", "32", "44"],
            ["现场服务", "16", "20", "36"],
            ["渠道推广", "18", "22", "40"],
            ["人员培训", "13", "14", "27"],
            ["预算分配", "东部门店 12", "西部门店", ""],
        ])])
        let outputs = [
            "Quarterly report", "CX7 Pro", "CX7 Max", "Planned number to complete",
            "Customer growth", "12", "32", "44",
            "On-site services", "16", "20", "36",
            "Channel marketing", "18", "22", "40",
            "Staff training", "13", "14", "27",
            "Budget allocation", "东部门店 13", "西部门店",
        ]
        let retainedCells = [1, 2, 21, 22]
        XCTAssertTrue(TranslationValidator.isUntranslatedHanTableCell(input: plan.sourceTexts[21], output: outputs[21]))

        func response(for outputs: [String]) throws -> TranslationURLProtocol.Response {
            let content = try JSONSerialization.data(withJSONObject: ["results": outputs.enumerated().map {
                ["i": $0.offset, "t": $0.element, "boldRanges": []] as [String: Any]
            }])
            var response = TranslationURLProtocol.Response.batch(String(decoding: content, as: UTF8.self))
            response.headers = ["X-Trial-Cost-Micro-Yuan": "10", "X-Trial-Charged-Micro-Yuan": "10",
                                "X-Trial-Balance-Micro-Yuan": "100"]
            return response
        }

        let client = mockTranslator(responses: [try response(for: outputs)], trial: true)
        let translator = ScreenshotPlanTranslator(base: ScreenshotTrialHTTPClient(client: client), plan: plan)
        do {
            _ = try await translator.translate([plan.originalMarkdown], to: .english, context: nil)
            XCTFail("Expected the complete table with a warning")
        } catch let warning as TranslationSoftWarning {
            XCTAssertTrue(warning.hasOnlySoftFailures)
            XCTAssertEqual(warning.settled, true)
            XCTAssertEqual(warning.itemFailures.indices.filter { !warning.itemFailures[$0].isEmpty }, retainedCells)
            XCTAssertEqual(warning.providerCandidates, outputs)
            var displayed = outputs
            displayed[21] = plan.sourceTexts[21]
            XCTAssertEqual(warning.outputs, [try plan.render(displayed.map { .init(text: $0, boldRanges: []) })])
            XCTAssertTrue(warning.outputs[0].contains("| Budget allocation | 东部门店 12 | 西部门店 |  |"))
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)

        var mostlyUntranslated = outputs
        for i in [0, 3, 4, 8] { mostlyUntranslated[i] = plan.sourceTexts[i] }
        let rejectionClient = mockTranslator(responses: [try response(for: mostlyUntranslated)], trial: true)
        do {
            _ = try await ScreenshotPlanTranslator(base: ScreenshotTrialHTTPClient(client: rejectionClient), plan: plan)
                .translate([plan.originalMarkdown], to: .english, context: nil)
            XCTFail("Unchanged numeric cells cannot make a mostly untranslated table readable")
        } catch let failure as ScreenshotSettledFailure {
            XCTAssertEqual(failure.stage, .quality)
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testSettledChineseTableStandardCodesAndNumericExpressionsPassWithoutWarning() async throws {
        let plan = ScreenshotTranslationPlan(blocks: [.table(rows: [
            ["Material", "Test method", "Dimensions"],
            ["Tempered glass", "DIN 52328", "20 x 10°"],
            ["Steel plate", "DIN 53482", ""],
        ])])
        let outputs = ["材料", "测试方法", "尺寸", "钢化玻璃", "DIN 52328", "20 x 10°", "钢板", "DIN 53482"]
        let content = try JSONSerialization.data(withJSONObject: ["results": outputs.enumerated().map {
            ["i": $0.offset, "t": $0.element, "boldRanges": []] as [String: Any]
        }])
        var response = TranslationURLProtocol.Response.batch(String(decoding: content, as: UTF8.self))
        response.headers = ["X-Trial-Cost-Micro-Yuan": "10", "X-Trial-Charged-Micro-Yuan": "10",
                            "X-Trial-Balance-Micro-Yuan": "100"]
        let client = mockTranslator(responses: [response], trial: true)
        let translated = try await ScreenshotPlanTranslator(base: ScreenshotTrialHTTPClient(client: client), plan: plan)
            .translate([plan.originalMarkdown], to: .chinese, context: nil)
        XCTAssertEqual(translated, [try plan.render(outputs.map { .init(text: $0, boldRanges: []) })])
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testSettledChineseTableKeepsOriginalTechnicalLabelsWithWarning() async throws {
        let plan = ScreenshotTranslationPlan(blocks: [.table(rows: [
            ["Protocol", "OS Support", "Board"],
            ["NFS、CIFS、HTTP", "Microsoft Windows/Linux/MacOS", "Mini ITX/ATX"],
            ["Management", "Web UI", ""],
        ])])
        let outputs = ["协议", "系统支持", "主板", "NFS、CIFS、HTTP", "Microsoft Windows/Linux/MacOS", "Mini ITX/ATX", "管理", "网页界面"]
        let content = try JSONSerialization.data(withJSONObject: ["results": outputs.enumerated().map {
            ["i": $0.offset, "t": $0.element, "boldRanges": []] as [String: Any]
        }])
        var response = TranslationURLProtocol.Response.batch(String(decoding: content, as: UTF8.self))
        response.headers = ["X-Trial-Cost-Micro-Yuan": "10", "X-Trial-Charged-Micro-Yuan": "10",
                            "X-Trial-Balance-Micro-Yuan": "100"]
        let client = mockTranslator(responses: [response], trial: true)
        do {
            _ = try await ScreenshotPlanTranslator(base: ScreenshotTrialHTTPClient(client: client), plan: plan)
                .translate([plan.originalMarkdown], to: .chinese, context: nil)
            XCTFail("Expected the mapped table with a warning")
        } catch let warning as TranslationSoftWarning {
            XCTAssertEqual(warning.settled, true)
            XCTAssertEqual(warning.itemFailures.indices.filter { !warning.itemFailures[$0].isEmpty }, [3, 4, 5])
            XCTAssertEqual(warning.outputs, [try plan.render(outputs.map { .init(text: $0, boldRanges: []) })])
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testMultipleTableCellsMissingChineseStillFailQualityCheck() async throws {
        let items = ["Product", "Unit", "oz", "ml"].map { ScreenshotStyledText(text: $0, boldRanges: [], isTableCell: true) }
        let outputs = ["产品", "单位", "oz", "ml"]
        let batch = try JSONSerialization.data(withJSONObject: ["results": outputs.enumerated().map {
            ["i": $0.offset, "t": $0.element, "boldRanges": []] as [String: Any]
        }])
        let client = mockTranslator(responses: [.batch(String(decoding: batch, as: UTF8.self))])
        do {
            _ = try await client.translateStyledTrial(items, to: .chinese, context: nil, screenshotDiagnostics: true)
            XCTFail("Multiple untranslated cells still fail quality validation")
        } catch let failure as ScreenshotFailureStage {
            XCTAssertEqual(failure, .quality)
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testPlainScreenshotUsesRealRenderBeforeDisplayingWarning() async throws {
        let source = "alpha bravo charlie delta", output = "alpha bravo charlie 德尔塔"
        let plan = ScreenshotTranslationPlan(blocks: [.text(runs: [.init(text: source, isStrong: false)], heading: nil)])
        let client = mockTranslator(responses: [batchResult(output)])
        do {
            _ = try await ScreenshotPlanTranslator(base: client, plan: plan).translate([plan.originalMarkdown], to: .chinese, context: nil)
            XCTFail("Expected warning")
        } catch let warning as TranslationSoftWarning {
            XCTAssertEqual(warning.outputs, [try plan.render([.init(text: output, boldRanges: [])])])
        }
    }
}

extension TranslationReliabilityTests {
    func testStructuredSoftCarrierCannotBypassRealRenderOrSourceMapping() async throws {
        let source = "alpha bravo charlie delta", candidate = "alpha bravo charlie 德尔塔"
        let plan = ScreenshotTranslationPlan(blocks: [.text(runs: [.init(text: source, isStrong: true)], heading: nil)])
        let badRange = try XCTUnwrap(TranslationSoftWarning.make(sources: [source], candidates: [candidate], target: .chinese,
            failures: [[.underTranslated]], model: "MANUAL", origin: "DELIBERATE styled carrier corruption",
            styled: [.init(text: candidate, boldRanges: [.init(start: 0, end: 9999)])]))
        let wrongSource = try XCTUnwrap(TranslationSoftWarning.make(sources: ["different source"], candidates: [candidate], target: .chinese,
            failures: [[.underTranslated]], model: "MANUAL", origin: "DELIBERATE source mismatch",
            styled: [.init(text: candidate, boldRanges: [.init(start: 0, end: candidate.utf8.count)])]))
        for (warning, stage) in [(badRange, ScreenshotFailureStage.rendering), (wrongSource, .itemMapping)] {
            do {
                _ = try await ScreenshotPlanTranslator(base: ManualStyledWarningStub(warning: warning.replacingOutputs(warning.outputs, settled: true)), plan: plan)
                    .translate([plan.originalMarkdown], to: .chinese, context: nil)
                XCTFail("Malformed structured candidate must stay hard")
            } catch let failure as ScreenshotSettledFailure { XCTAssertEqual(failure.stage, stage) }
            catch is TranslationSoftWarning { XCTFail("No display warning may bypass render or mapping") }
        }
    }
}
private struct ManualStyledWarningStub: ScreenshotStyledTranslator {
    let warning: TranslationSoftWarning
    func translate(_ texts: [String], to target: TargetLanguage, context: SelectionFetcher.TextContext?) async throws -> [String] { throw warning }
    func translateStyled(_ items: [ScreenshotStyledText], to target: TargetLanguage, context: SelectionFetcher.TextContext?) async throws -> [ScreenshotStyledText] { throw warning }
}

extension TranslationReliabilityTests {
    func testContextualTableLabelCannotHideHardFlagsFromSoftEligibility() async throws {
        let source = "alpha bravo charlie delta", candidate = "alpha bravo charlie 德尔塔"
        let label = ScreenshotStyledText(text: "A B", boldRanges: [], isTableCell: true)
        let soft = ScreenshotStyledText(text: source, boldRanges: [], isTableCell: true)
        XCTAssertTrue(TranslationValidator.validate(input: "A B", output: "A B", target: .chinese).contains(.missingTargetLanguageContent))
        let content = try JSONSerialization.data(withJSONObject: ["results": [
            ["i": 0, "t": "A B", "boldRanges": []] as [String: Any],
            ["i": 1, "t": candidate, "boldRanges": []] as [String: Any]]])
        let client = mockTranslator(responses: [.batch(String(decoding: content, as: UTF8.self))])
        do {
            _ = try await client.translateStyledTrial([label, soft], to: .chinese, context: nil)
            XCTFail("A raw hard flag must not disappear behind the soft item")
        } catch is TranslationSoftWarning { XCTFail("Hard flag vetoes warning eligibility") }
        catch TranslationError.quality {}
        let onlyLabel = try JSONSerialization.data(withJSONObject: ["results": [["i": 0, "t": "A B", "boldRanges": []] as [String: Any]]])
        let control = mockTranslator(responses: [.batch(String(decoding: onlyLabel, as: UTF8.self))])
        let result = try await control.translateStyledTrial([label], to: .chinese, context: nil)
        XCTAssertEqual(result.map(\.text), ["A B"], "The pre-existing protected table-label success contract remains intact")
    }
}

extension TranslationReliabilityTests {
    func testCompletedSoftStreamWithBrokenLineMappingIsHardWithoutExtraRequest() async throws {
        let source = "alpha bravo\ncharlie delta\nomega sigma", candidate = "alpha bravo charlie delta 其他"
        XCTAssertTrue(TranslationValidator.validate(input: source, output: candidate, target: .chinese).contains(.underTranslated))
        let client = mockTranslator(responses: [streamResult(candidate)])
        let progress = TranslationProgress()
        progress.startStreaming(translator: client, original: source, target: .chinese)
        for _ in 0..<100 {
            if case .failed = progress.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed = progress.state else { return XCTFail("Broken complete-result line mapping remains hard") }
        XCTAssertNil(progress.qualityWarning)
        XCTAssertEqual(progress.displayedTranslation, "")
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1, "Soft display policy cannot create another paid request")
        progress.cancel()
    }
}

extension TranslationReliabilityTests {
    private func alreadyChineseLayerRows() -> [[String]] {
        [
            ["层级", "功能·管什么", "在 LOLLIPOP 里的例子"],
            ["L1·最外页面 Page", "管页面布局和网址映射。代码里是一个 page.tsx 文件，框架会自动连上。", "/jobs /resume /interview /history /report"],
            ["L2 组件 Component", "管界面上可以单独看成一块的东西，按钮、对话框和卡片都能做成组件。", "PageHeader MessageInput ChatBubble Modal Toast"],
            ["L3 钩子 Hook（逻辑）", "管一种可复用的能力，录音、自动保存和流式输出写一次就能调用。", "useAudioCapture useResumeAutoSave useStreamingMessage useScrollLock"],
            ["L4 状态仓库 Store", "管全局共享的记忆仓库，组件都能读写，刷新之后数据就没了。", "assistantStore interviewStore"],
            ["L5·最里工具库 lib", "管全局通用的小工具，违禁词检测和日期格式化都集中在这里。", "utils.ts storage.ts track.ts companyLogo.ts"],
        ]
    }

    private func settledStyledBatch(_ texts: [String]) throws -> TranslationURLProtocol.Response {
        let content = try JSONSerialization.data(withJSONObject: ["results": texts.enumerated().map {
            ["i": $0.offset, "t": $0.element, "boldRanges": []] as [String: Any]
        }])
        var response = TranslationURLProtocol.Response.batch(String(decoding: content, as: UTF8.self))
        response.headers = ["X-Trial-Cost-Micro-Yuan": "10", "X-Trial-Charged-Micro-Yuan": "10",
                            "X-Trial-Balance-Micro-Yuan": "100"]
        return response
    }

    func testSettledAlreadyChineseTableKeepsCodeCellsInsteadOfDiscarding() async throws {
        let plan = ScreenshotTranslationPlan(blocks: [.table(rows: alreadyChineseLayerRows())])
        for cell in plan.sourceTexts {
            XCTAssertEqual(TranslationValidator.validate(input: cell, output: cell, target: .chinese), [], cell)
        }
        XCTAssertFalse(
            TranslationValidator.isBatchUnderTranslated(originals: plan.sourceTexts, translations: plan.sourceTexts, target: .chinese),
            "already-Chinese cells and code names must not become an aggregate 漏译"
        )
        let client = mockTranslator(responses: [try settledStyledBatch(plan.sourceTexts)], trial: true)
        let translated = try await ScreenshotPlanTranslator(base: ScreenshotTrialHTTPClient(client: client), plan: plan)
            .translate([plan.originalMarkdown], to: .chinese, context: nil)
        let markdown = try XCTUnwrap(translated.first)
        XCTAssertTrue(markdown.contains("层级"))
        XCTAssertTrue(markdown.contains("PageHeader"))
        XCTAssertTrue(markdown.contains("useAudioCapture"))
        XCTAssertTrue(markdown.contains("assistantStore"))
        XCTAssertTrue(markdown.contains("companyLogo"))
        XCTAssertTrue(markdown.contains("storage"))
        XCTAssertTrue(markdown.contains("/jobs"))
        XCTAssertFalse(markdown.contains("可能存在漏译"))
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testSettledAlreadyChineseTableSoftKeepsOneOrdinaryMiss() async throws {
        for suspect in ["Please restart the background service today", "FOLDERS"] {
            var rows = alreadyChineseLayerRows()
            rows[1][1] = suspect
            let plan = ScreenshotTranslationPlan(blocks: [.table(rows: rows)])
            let index = try XCTUnwrap(plan.sourceTexts.firstIndex(of: suspect))
            let failures = TranslationValidator.validate(input: suspect, output: suspect, target: .chinese)
            XCTAssertTrue(failures.contains(.echoedInput) || failures.contains(.missingTargetLanguageContent), "\(failures)")
            XCTAssertFalse(TranslationSoftWarning.isOnlyUnderTranslated(failures), "the cell itself is still a hard language miss")
            if suspect.contains(" ") {
                XCTAssertTrue(
                    TranslationValidator.isBatchUnderTranslated(originals: plan.sourceTexts, translations: plan.sourceTexts, target: .chinese),
                    "aggregate 漏译 must not skip the table soft-keep"
                )
            }
            let client = mockTranslator(responses: [try settledStyledBatch(plan.sourceTexts)], trial: true)
            do {
                _ = try await ScreenshotPlanTranslator(base: ScreenshotTrialHTTPClient(client: client), plan: plan)
                    .translate([plan.originalMarkdown], to: .chinese, context: nil)
                XCTFail("\(suspect) should surface as a soft warning, not a clean pass")
            } catch let warning as TranslationSoftWarning {
                XCTAssertEqual(warning.settled, true)
                XCTAssertTrue(warning.hasOnlySoftFailures)
                XCTAssertEqual(warning.itemFailures[index], [.underTranslated])
                XCTAssertTrue(warning.itemFailures.enumerated().allSatisfy { $0.offset == index || $0.element.isEmpty })
                XCTAssertTrue(warning.outputs[0].contains(suspect))
                XCTAssertTrue(warning.outputs[0].contains("PageHeader"))
                XCTAssertTrue(warning.outputs[0].contains("层级"))
            } catch {
                XCTFail("\(suspect) was discarded: \(error)")
            }
            XCTAssertEqual(TranslationURLProtocol.requests().count, 1, suspect)
        }
    }

    func testSettledFullEnglishEchoStillHardFails() async throws {
        let plan = ScreenshotTranslationPlan(blocks: [.table(rows: [
            ["Please restart the background service", "Open the settings panel again"],
            ["Invalid credentials were rejected", "Read the guide before continuing"],
        ])])
        XCTAssertTrue(
            TranslationValidator.isBatchUnderTranslated(originals: plan.sourceTexts, translations: plan.sourceTexts, target: .chinese),
            "a fully echoed English table is still an aggregate miss"
        )
        let client = mockTranslator(responses: [try settledStyledBatch(plan.sourceTexts), try settledStyledBatch(plan.sourceTexts)], trial: true)
        do {
            _ = try await ScreenshotPlanTranslator(base: ScreenshotTrialHTTPClient(client: client), plan: plan)
                .translate([plan.originalMarkdown], to: .chinese, context: nil)
            XCTFail("A fully echoed English table must stay a settled quality failure")
        } catch let failure as ScreenshotSettledFailure {
            XCTAssertEqual(failure.stage, .quality)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testStreamKeepsChineseLabelPathAndSuspectedEnglishInsteadOfBlanking() async throws {
        let source = "desktop welcome: Web RPC failed while the session was loading credentials. 诊断报告： /var/log/DeepSeekHarness/crash-2026-11-16T02-31-11-720Z-main.log"
        XCTAssertGreaterThan(source.count, 120, "stay outside the early-echo window when the whole chunk arrives at once")
        XCTAssertFalse(TranslationValidator.looksLikeEarlyEcho(accumulated: source, fullInput: source, target: .chinese))
        let translated = "桌面欢迎：Web 远程调用失败，会话加载凭据时出错。诊断报告： /var/log/DeepSeekHarness/crash-2026-11-16T02-31-11-720Z-main.log"
        XCTAssertEqual(TranslationValidator.validate(input: source, output: translated, target: .chinese), [])
        let kept = mockTranslator(responses: [streamResult(translated)])
        let shown = try await collect(kept, source: source)
        XCTAssertEqual(shown, translated)
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)

        let unchanged = TranslationValidator.validate(input: source, output: source, target: .chinese)
        XCTAssertEqual(unchanged, [.underTranslated], "\(unchanged)")
        let echoed = mockTranslator(responses: [streamResult(source)])
        do {
            _ = try await collect(echoed, source: source)
            XCTFail("Suspected missing translation must stay visible with warning metadata")
        } catch let warning as TranslationSoftWarning {
            XCTAssertEqual(warning.outputs, [source])
            XCTAssertTrue(warning.hasOnlySoftFailures)
            XCTAssertEqual(warning.itemFailures, [[.underTranslated]])
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }
}

extension TranslationReliabilityTests {
    func testIndexedStreamRequiresOneNonemptyFieldPerID() throws {
        let source = (1...9).map { "item \($0)" }.joined(separator: "\n\n")
        let rows = (1...9).map { "[\($0)] 项目\($0)" }
        for bad in [Array(rows.dropLast()), [rows[1], rows[0]] + Array(rows.dropFirst(2)),
                    Array(rows.dropLast()) + [rows[7]], Array(rows.dropLast()) + ["[9] "], rows + ["extra"]] {
            var decoder = try XCTUnwrap(IndexedTranslationLines(source))
            _ = decoder.append(bad.joined(separator: "\n"))
            XCTAssertNil(decoder.result)
        }
        var decoder = try XCTUnwrap(IndexedTranslationLines(source))
        for char in rows.joined(separator: "\r\n").unicodeScalars {
            XCTAssertFalse(decoder.append(String(char))?.contains("[") ?? false)
        }
        XCTAssertEqual(decoder.result, (1...9).map { "项目\($0)" }.joined(separator: "\n\n"))
    }

    func testIndexedStreamRetriesMissingRowWithoutLeakingIDs() async throws {
        let source = (1...9).map { "Apple tree \($0)" }.joined(separator: "\n\n")
        func response(_ count: Int) -> TranslationURLProtocol.Response {
            let wire = (1...count).map { "[\($0)] 苹果树\($0)" }.joined(separator: "\\n")
            return .init(body: "data: {\"choices\":[{\"delta\":{\"content\":\"\(wire)\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n")
        }
        for trial in [false, true] {
            let translator = mockTranslator(responses: trial ? [response(9)] : [response(8), response(9)], trial: trial)
            var result = ""
            for try await event in translator.translateStreaming(source, to: .chinese) {
                switch event {
                case .delta(let s), .validated(let s): result = s
                case .reset: result = ""
                }
                XCTAssertFalse(result.contains("["))
            }
            XCTAssertEqual(result, (1...9).map { "苹果树\($0)" }.joined(separator: "\n\n"))
            XCTAssertEqual(TranslationURLProtocol.requests().count, trial ? 1 : 2)
        }
    }

    func testTrialLegacyMultilineStreamPreservesPlainRowsAndSourceNumbering() async throws {
        for prefix in ["", "[", "2026. "] {
            let source = (1...10).map { prefix == "[" ? "[\($0)] Open section \($0)" : "\(prefix)Open section \($0)" }
            let target = (1...10).map { prefix == "[" ? "[\($0)] 打开第 \($0) 节" : "\(prefix)打开第 \($0) 节" }
            let text = source.joined(separator: "\n\n")
            let expected = target.joined(separator: "\n\n")
            let client = mockTranslator(responses: [streamResult(expected)], trial: true)
            var final = ""
            for try await event in client.translateStreaming(text, to: .chinese) {
                if case .delta(let value) = event { final = value }
            }
            XCTAssertEqual(final, expected)
            let requests = TranslationURLProtocol.requests()
            XCTAssertEqual(requests.count, 1)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(requests.first?.httpBody)) as? [String:Any])
            let messages = try XCTUnwrap(body["messages"] as? [[String:String]])
            XCTAssertEqual(messages.last?["content"], text)
        }
    }

    func testBilledLineBatchBindsOriginalBytesAndRestoresGapsExactly() throws {
        for separator in ["\n", "\n\n", "\n \t\n", "\r\n"] {
            let source = "\t" + (1...11).map { "Read section \($0)" }.joined(separator: separator) + " \n\n"
            let batch = try XCTUnwrap(TrialLineBatch(source))
            XCTAssertEqual(Array(batch.fields.joined(separator: "\n").utf8), Array(source.utf8))
            XCTAssertEqual(batch.fields.count, 11)
            let translations = (1...11).map { "阅读章节 \($0)" }
            XCTAssertEqual(try batch.restore(translations), "\t" + translations.joined(separator: separator) + " \n\n")
            XCTAssertThrowsError(try batch.restore(Array(translations.dropLast())))
            XCTAssertThrowsError(try batch.restore(["\t"] + translations.dropFirst()))
            XCTAssertThrowsError(try batch.restore(["跨\n行"] + translations.dropFirst()))
        }
        XCTAssertNil(TrialLineBatch(String(repeating: "Short\n", count: 7)))
        XCTAssertNil(TrialLineBatch(String(repeating: "With ⟦MD:code:0⟧\n", count: 8)))
        XCTAssertNil(TrialLineBatch(String(repeating: "Extra\n", count: 601)))
    }

    func testLongTrialScreenshotUsesOneBoundRequestAndKeepsSettlement() async throws {
        let rows = (1...12).map { "Review chapter \($0)." }
        let output = (1...12).map { "审阅第\($0)章。" }
        let plan = ScreenshotTranslationPlan(blocks: rows.map { .text(runs: [.init(text: $0, isStrong: false)], heading: nil) })
        let results = output.indices.reversed().map { ["i": $0, "t": output[$0]] as [String: Any] }
        let json = try JSONSerialization.data(withJSONObject: ["results": results])
        var response = TranslationURLProtocol.Response.batch(String(decoding: json, as: UTF8.self))
        response.headers = ["X-Trial-Cost-Micro-Yuan":"12", "X-Trial-Charged-Micro-Yuan":"12", "X-Trial-Balance-Micro-Yuan":"100"]
        TranslationURLProtocol.reset([response])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TranslationURLProtocol.self]
        let settled = expectation(description: "One accepted table settlement")
        settled.assertForOverFulfill = true
        let account = TrialStreamingAccount(
            accessToken: { .init(token: "offline-token", generation: UUID()) },
            applySettlement: { receipt, _ in
                XCTAssertEqual(receipt.chargedMicroYuan, 12)
                settled.fulfill()
            }, refreshBalance: { _ in })
        let proxy = TrialProxyTranslator(proxyBaseURL: TrialConfig.defaultProxyBaseURL,
            session: URLSession(configuration: config), streamingAccount: account)
        let translator = ScreenshotPlanTranslator(base: proxy, plan: plan)
        var final = ""
        for try await event in translator.translateStreaming(plan.originalMarkdown, to: .chinese, context: nil) {
            if case .delta(let s) = event { final = s }
        }
        await fulfillment(of: [settled], timeout: 2)
        XCTAssertEqual(MarkdownDisplay.plainText(from: final), output.joined(separator: "\n\n"))
        let requests = TranslationURLProtocol.requests()
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.url?.path, "/v1-screenshot/chat/completions")
        let header = try XCTUnwrap(request.value(forHTTPHeaderField: TrialHeaders.source))
        let original = try XCTUnwrap(plan.streamingSource)
        XCTAssertEqual(Data(base64Encoded: header), Data(original.utf8))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String:Any])
        XCTAssertNotEqual(body["stream"] as? Bool, true)
        let messages = try XCTUnwrap(body["messages"] as? [[String:String]])
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(messages.last?["content"]).utf8)) as? [[String:Any]])
        XCTAssertEqual(fields.compactMap { $0["text"] as? String }.joined(separator: "\n"), original)
    }

    func testTrialMultilineCompatibilityRejectsDroppedRowsAndBrokenNumberingWithoutReceipt() async throws {
        let text = (1...10).map { "Restart node \($0)" }.joined(separator: "\n")
        let rows = (1...10).map { "重启节点 \($0)" }
        let indexed = rows.enumerated().map { "[\($0.offset + 1)] \($0.element)" }
        for corrupt in [Array(rows.dropLast()), [""] + Array(rows.dropFirst()), [indexed[0]] + Array(rows.dropFirst()),
                        [rows[0]] + Array(indexed.dropFirst()),
                        [indexed[1], indexed[0]] + Array(indexed.dropFirst(2)), rows + ["额外一行"]] {
            let client = mockTranslator(responses: [streamResult(corrupt.joined(separator: "\n"))], trial: true)
            do {
                for try await _ in client.translateStreaming(text, to: .chinese) {}
                XCTFail("Incomplete or misnumbered content must fail validation")
            } catch TranslationError.service {}
            XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
        }
    }

    func testTrialNegotiatesFragmentedLinePrefixesBeforeDisplayingThem() async throws {
        let source = (1...8).map { "Press key \($0)" }.joined(separator: "\n")
        let rows = (1...8).map { "按下按钮 \($0)" }
        let numbered = rows.enumerated().map { "[\($0.offset + 1)] \($0.element)" }.joined(separator: "\n")
        for chunks in [["[", "1", "]", String(numbered.dropFirst(3))],
                       ["[", "提示] ", rows.joined(separator: "\n")]] {
            let body = chunks.map { streamResult($0).body.replacingOccurrences(of: "data: [DONE]\n\n", with: "") }
                .joined() + "data: [DONE]\n\n"
            let translator = mockTranslator(responses: [.init(body: body)], trial: true)
            var final = ""
            for try await event in translator.translateStreaming(source, to: .chinese) {
                if case .delta(let value) = event {
                    XCTAssertFalse(["[", "[1", "[1]"].contains(value))
                    XCTAssertFalse(value.contains("[1] "))
                    final = value
                }
            }
            let lead = chunks.count == 3 ? "[提示] " : ""
            XCTAssertEqual(final, lead + rows.joined(separator: "\n"))
        }
    }
}

extension TranslationReliabilityTests {
    func testUppercaseBatchKeepsInputAndFormattingOnRetry() async throws {
        let originals = ["下载POSTER模板", "View ⟦MD:link:0⟧"]
        let client = mockTranslator(responses: [
            .batch(#"{"results":[]}"#),
            .batch(#"{"results":[{"i":0,"t":"下载海报模板"},{"i":1,"t":"查看 ⟦MD:link:0⟧"}]}"#)
        ])
        let result = try await client.translate(originals, to: .chinese)
        XCTAssertEqual(result, ["下载海报模板", "查看 ⟦MD:link:0⟧"])
        let requests = TranslationURLProtocol.requests()
        XCTAssertEqual(requests.count, 2)
        for (index, request) in requests.enumerated() {
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
            let system = try XCTUnwrap(messages.first?["content"])
            XCTAssertTrue(system.contains("大写词在此处"))
            XCTAssertTrue(system.contains("Copy each ⟦MD:"))
            XCTAssertFalse(system.contains("POSTER"))
            XCTAssertEqual(system.contains("CRITICAL RETRY"), index == 1)
            let user = try XCTUnwrap(messages.last?["content"])
            let items = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(user.utf8)) as? [[String: Any]])
            XCTAssertEqual(items.compactMap { $0["text"] as? String }, originals)
        }
    }
}

extension TranslationReliabilityTests {
    func testShippedLexiconKeepsWordsAndCodeSeparate() throws {
        let lexicon = TranslationLexicon.shared
        XCTAssertNotNil(Bundle.main.url(forResource: "translationLexicon", withExtension: "json"))
        XCTAssertEqual(lexicon.matches(["请用VS Code和GitHub Copilot", "VS Code"]).map(\.name),
                       ["VS Code", "GitHub Copilot"])
        XCTAssertEqual(lexicon.exact("Spotify")?.role, .brand)
        XCTAssertEqual(lexicon.exact("Arc")?.role, .ambiguous("浏览器"))
        XCTAssertEqual(lexicon.exact("RAM")?.role, .abbreviation("随机存取存储器"))
        XCTAssertNil(lexicon.exact("ram"))
        XCTAssertTrue(lexicon.matches(["exampleDocker NEXT_ID foo@Slack.com /tmp/Spotify",
                                      "https://host.invalid/Apple/Zoom `GitHub` ⟦MD:link:0⟧"]).isEmpty)
        XCTAssertFalse(lexicon.matches(["Google", "Drive"]).contains { $0.name == "Google Drive" })
    }

    func testBrandCorrectionIsLimitedToWholeBatchItems() async throws {
        let client = mockTranslator(responses: [
            .batch(#"{"results":[{"i":0,"t":"索尼"},{"i":1,"t":"苹果"},{"i":2,"t":"下载 Spotify 的报告。"},{"i":3,"t":"内存容量"}]}"#)
        ])
        let translated = try await client.translate(["SONY", "Apple", "Download the report from Spotify.", "RAM capacity"], to: .chinese)
        XCTAssertEqual(translated, ["SONY", "苹果", "下载 Spotify 的报告。", "内存容量"])
        let requests = TranslationURLProtocol.requests()
        XCTAssertEqual(requests.count, 1)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests[0].httpBody)) as? [String: Any])
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        let system = try XCTUnwrap(messages.first?["content"])
        XCTAssertTrue(system.contains("Spotify"))
        XCTAssertFalse(system.contains("Samsung"))
        XCTAssertTrue(system.contains("Apple（苹果公司）"))
        XCTAssertTrue(system.contains("RAM（随机存取存储器）"))
        XCTAssertTrue(TranslationValidator.validate(input: "Spotify", output: "Spotify", target: .chinese)
            .contains(.missingTargetLanguageContent), "A standalone lookup still needs an introduction")
    }
}

extension TranslationReliabilityTests {
    func testMissingDistinctiveBrandLeavesVisibleTranslationWithoutAnotherRequest() async throws {
        let client = mockTranslator(responses: [.batch(#"{"results":[{"i":0,"t":"请在此处查看图表。"}]}"#)])
        do {
            _ = try await client.translate(["View the diagram in Figma."], to: .chinese)
            XCTFail("A missing brand should be reported")
        } catch let warning as TranslationSoftWarning {
            XCTAssertEqual(warning.outputs, ["请在此处查看图表。"])
            XCTAssertTrue(warning.hasOnlySoftFailures)
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
        XCTAssertFalse(TranslationLexicon.shared.missingBrand(in: "Pick an Apple.", output: "摘一个苹果。"))
        XCTAssertEqual(TranslationLexicon.shared.guidance(["检查 CPU 状态"]), "")
    }
}

extension TranslationReliabilityTests {
    func testPlainTermAvoidsNetworkOnlyForUnambiguousContextFreeSelection() async throws {
        let base = mockTranslator(responses: [streamResult("原文里的域名系统")])
        let prepared = SelectionFormatPipeline.prepare("DNS")
        let translator = FormatPreservingTranslator(base: base, prepared: prepared)
        let result = try await translator.translate(["DNS"], to: .chinese, context: nil)
        XCTAssertEqual(result, ["域名系统"])
        var visible = ""
        for try await event in translator.translateStreaming("DNS", to: .chinese, context: nil) {
            if case .delta(let value) = event { visible = value }
        }
        XCTAssertEqual(visible, "域名系统")
        XCTAssertTrue(TranslationURLProtocol.requests().isEmpty)
        for try await _ in translator.translateStreaming("DNS", to: .chinese, context: .init(before: "Check ", after: " records")) {}
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
        for term in ["RAM", "CAN", "IT", "dns", "DNS server", "DNS/UDP", "Figma"] {
            XCTAssertNil(TranslationLexicon.shared.standaloneTranslation(term))
        }
        let blocked = FormatPreservingTranslator(base: FailingTranslator(message: "blocked"), prepared: prepared)
        do {
            _ = try await blocked.translate(["DNS"], to: .chinese, context: nil)
            XCTFail("Blocked routes must stay blocked")
        } catch { XCTAssertTrue(error.localizedDescription.contains("blocked")) }
    }

    func testShortSentencePromptScopeAndProtectedInputs() {
        XCTAssertTrue(OpenAICompatibleTranslator.isPlainSentence("The parcel arrived before noon."))
        XCTAssertTrue(OpenAICompatibleTranslator.isPlainSentence("Please visit us Monday."))
        for input in ["Please check the CAN bus.", "The parcel arrived.\nTry again.", "An ID of ABC123 is required.", "Reset **all** fields!",
                      "Museum of Modern Art.", "State-of-the-art.", "Send well-written replies.",
                      "See https://example.invalid/help now please.", "New York", "Keep ⟦MD:link:1⟧ in place."] {
            XCTAssertFalse(OpenAICompatibleTranslator.isPlainSentence(input), input)
        }
    }

    private var plainTable: [ScreenshotStyledText] {
        ["Name", "Color", "Height", "Width", "Price", "Weight", "Size", "Quantity"].map {
            ScreenshotStyledText(text: $0, boldRanges: [], isTableCell: true)
        }
    }

    private func requestedIndexedPairs() throws -> Bool {
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
        let data = try XCTUnwrap(TranslationURLProtocol.requests().first?.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        return try XCTUnwrap(messages.first { $0["role"] == "system" }?["content"]).contains("indexed pairs")
    }

    func testPlainTableReordersIndexedPairsAndAcceptsLegacyObjects() async throws {
        let expected = ["名称", "颜色", "高度", "宽度", "价格", "重量", "尺寸", "数量"]
        let pairs: [[Any]] = expected.indices.reversed().map { [$0, expected[$0]] }
        let legacy: [[String: Any]] = expected.indices.map { ["i": $0, "t": expected[$0]] }
        for rows: Any in [pairs as Any, legacy as Any] {
            let data = try JSONSerialization.data(withJSONObject: ["results": rows])
            let client = mockTranslator(responses: [.batch(String(decoding: data, as: UTF8.self))])
            let result = try await client.translateStyled(plainTable, to: .chinese, context: nil)
            XCTAssertEqual(result.map(\.text), expected)
            XCTAssertTrue(try requestedIndexedPairs())
        }
    }

    func testPlainTableRejectsInvalidIndexedPairs() async throws {
        let rest = (1...7).map { "[\($0),\"译文\"]" }.joined(separator: ",")
        for first in ["", "[1,\"重复\"],", "[\"0\",\"字符串\"],", "[false,\"布尔\"],",
                      "[0.5,\"小数\"],", "[0],", "[0,\"多一项\",0],", "[8,\"越界\"],"] {
            let client = mockTranslator(responses: [.batch("{\"results\":[\(first)\(rest)]}")])
            do {
                _ = try await client.translateStyled(plainTable, to: .chinese, context: nil)
                XCTFail("Accepted invalid pair \(first)")
            } catch TranslationError.parse {}
            XCTAssertTrue(try requestedIndexedPairs())
        }
    }

    func testIndexedPairsExcludeSmallStyledMixedContextCapsAndTrialBatches() async throws {
        var bold = plainTable, mixed = plainTable, labels = plainTable
        bold[0] = .init(text: "Name", boldRanges: [.init(start: 0, end: 4)], isTableCell: true)
        mixed[0] = .init(text: "Name", boldRanges: [])
        labels[1] = .init(text: "COLOR", boldRanges: [], isTableCell: true)
        let context = SelectionFetcher.TextContext(before: "Products", after: "")
        let cases: [([ScreenshotStyledText], SelectionFetcher.TextContext?, Bool)] = [
            (Array(plainTable.dropLast()), nil, false), (bold, nil, false), (mixed, nil, false),
            (plainTable, context, false), (labels, nil, false), (plainTable, nil, true)
        ]
        for (items, reference, trial) in cases {
            let client = mockTranslator(responses: [.batch(#"{"results":[]}"#)], trial: trial)
            do {
                _ = try await (trial
                    ? client.translateStyledTrial(items, to: .chinese, context: reference)
                    : client.translateStyled(items, to: .chinese, context: reference))
                XCTFail("An empty response must fail")
            } catch TranslationError.parse {}
            XCTAssertFalse(try requestedIndexedPairs())
        }
    }
}

private actor BatchPreviewRecorder {
    var snapshots: [String] = []
    func record(_ value: String) { snapshots.append(value) }
}

@MainActor
final class BatchPreviewTransportTests: XCTestCase {
    private func client(_ body: String, mime: String = "text/event-stream") -> OpenAICompatibleTranslator {
        TranslationURLProtocol.reset([.init(body: body, headers: ["Content-Type": mime])])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TranslationURLProtocol.self]
        return OpenAICompatibleTranslator(
            config: .init(baseURL: "https://api.deepseek.com/v1", model: "fixture", apiKey: ""),
            session: URLSession(configuration: config)
        )
    }

    private func event(_ content: String, finish: String? = nil) throws -> String {
        var choice: [String: Any] = ["delta": ["content": content]]
        if let finish { choice["finish_reason"] = finish }
        let data = try JSONSerialization.data(withJSONObject: ["choices": [choice]])
        return "data: " + String(decoding: data, as: UTF8.self) + "\n\n"
    }

    private var plan: ScreenshotTranslationPlan {
        .init(blocks: [.table(rows: [["Product", "Price"], ["Lamp", ""]])])
    }

    func testOutOfOrderCellsPreserveColumnsAndDoNotLeakJSON() async throws {
        let fixture = try event(#"{"results":[{"i":1,"t":"价格"},"#)
            + event(#"{"i":0,"t":"商品"},{"i":2,"t":"台灯"}]}"#, finish: "stop")
        let translator = ScreenshotPlanTranslator(base: client(fixture), plan: plan)
        let recorder = BatchPreviewRecorder()
        let result = try await translator.translateWithPreview([plan.originalMarkdown], to: .chinese, context: nil) {
            await recorder.record($0)
        }
        let values = await recorder.snapshots
        XCTAssertEqual(values.first, "| … | 价格 |\n| --- | --- |\n| … |  |")
        XCTAssertEqual(result, ["| 商品 | 价格 |\n| --- | --- |\n| 台灯 |  |"])
        let requests = TranslationURLProtocol.requests()
        XCTAssertEqual(requests.count, 1)
        let data = try XCTUnwrap(requests.first?.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual((body["response_format"] as? [String: String])?["type"], "json_object")
    }

    func testTruncationInvalidIndexAndEarlyDoneNeverBecomeAResult() async throws {
        let head = try event(#"{"results":[{"i":0,"t":"商品"},"#)
        let rest = #"{"i":1,"t":"价格"},{"i":2,"t":"台灯"}]}"#
        let bad = try [head, head + "data: [DONE]\n\n", head + event(rest, finish: "length"),
                       head + event(#"{"i":0,"t":"重复"},{"i":2,"t":"台灯"}]}"#, finish: "stop"),
                       head + event(#"{"i":true,"t":"价格"},{"i":2,"t":"台灯"}]}"#, finish: "stop"),
                       head + event(#"{"i":1,"t":"价格"}]}"#, finish: "stop")]
        for sse in bad {
            let translator = ScreenshotPlanTranslator(base: client(sse), plan: plan)
            let recorder = BatchPreviewRecorder()
            do {
                _ = try await translator.translateWithPreview([plan.originalMarkdown], to: .chinese, context: nil) {
                    await recorder.record($0)
                }
                XCTFail("Incomplete response was accepted")
            } catch is TranslationError {}
            let values = await recorder.snapshots
            XCTAssertEqual(values.first, "| 商品 | … |\n| --- | --- |\n| … |  |")
            XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
        }
    }

    func testNonStreamingReplyUsesTheSameValidationWithoutASecondRequest() async throws {
        let content = #"{"results":[{"i":0,"t":"商品"},{"i":1,"t":"价格"},{"i":2,"t":"台灯"}]}"#
        let api = client(TranslationURLProtocol.Response.batch(content).body, mime: "application/json")
        let translator = ScreenshotPlanTranslator(base: api, plan: plan)
        let result = try await translator.translateWithPreview([plan.originalMarkdown], to: .chinese, context: nil) { _ in
            XCTFail("A buffered reply cannot generate a partial table")
        }
        XCTAssertEqual(result, ["| 商品 | 价格 |\n| --- | --- |\n| 台灯 |  |"])
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
    }

    func testTrialOtherHostsAndStyledSourcesKeepTheirProtocol() {
        let api = client("")
        XCTAssertTrue(ScreenshotPlanTranslator(base: api, plan: plan).supportsBatchPreview)
        let trial = OpenAICompatibleTranslator(config: api.config, onTrialSettlement: { _ in })
        let custom = OpenAICompatibleTranslator(config: .init(baseURL: "https://example.org/v1", model: "fixture", apiKey: ""))
        XCTAssertFalse(ScreenshotPlanTranslator(base: trial, plan: plan).supportsBatchPreview)
        XCTAssertFalse(ScreenshotPlanTranslator(base: custom, plan: plan).supportsBatchPreview)
        let styled = ScreenshotTranslationPlan(blocks: [.text(runs: [.init(text: "Details", isStrong: true)], heading: 2)] + plan.blocks)
        XCTAssertFalse(ScreenshotPlanTranslator(base: api, plan: styled).supportsBatchPreview)
    }
}

extension BatchPreviewTransportTests {
    func testLiteralCellSeparatorsAreRestoredBeforePreviewAndCompletion() async throws {
        let sheet = ScreenshotTranslationPlan(blocks: [.table(rows: [["Option", "Left | Right"], ["Note", ""]])])
        let body = try event(#"{"results":[{"i":1,"t":"左 ⟦MD:pipe:1⟧ 右"},"#)
            + event(#"{"i":0,"t":"选项"},{"i":2,"t":"备注"}]}"#, finish: "stop")
        let translator = ScreenshotPlanTranslator(base: client(body), plan: sheet)
        let recorder = BatchPreviewRecorder()
        let result = try await translator.translateWithPreview([sheet.originalMarkdown], to: .chinese, context: nil) {
            await recorder.record($0)
        }
        let values = await recorder.snapshots
        let render = { (cells: [String]) in
            try sheet.render(cells.map { ScreenshotStyledText(text: $0, boldRanges: []) })
        }
        XCTAssertEqual(values.first, try render(["…", "左 | 右", "…"]))
        XCTAssertEqual(result[0], try render(["选项", "左 | 右", "备注"]))
        XCTAssertFalse(result[0].contains("⟦MD:"))
        let protected = try ScreenshotStyleMarkers(sheet.sourceItems)
        XCTAssertThrowsError(try protected.restore(["选项", "左或右", "备注"]))
        XCTAssertThrowsError(try protected.restore(["选项", "左⟦MD:pipe:0⟧右", "备注"]))
    }
}

// The replay runner hashes both the recorded bytes and their original OCR inputs.
// Feed the old (unindexed) stream at the paragraph boundary. Current requests use
// indexed lines, so pretending this was a response to a new request is invalid.
private struct RecordedParagraphs: Translator {
    let output: String

    func translate(_ texts: [String], to target: TargetLanguage,
                   context: SelectionFetcher.TextContext?) async throws -> [String] {
        throw TranslationError.parse("Unexpected batch in paragraph replay")
    }

    func translateStreaming(_ text: String, to target: TargetLanguage,
                            context: SelectionFetcher.TextContext?) -> AsyncThrowingStream<TranslationStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.delta(output))
            continuation.finish()
        }
    }
}

extension TranslationReliabilityTests {
    private struct Recording: Decodable {
        struct Span: Decodable { let row, column, rowCount, columnCount: Int }
        let id, target: String
        let paragraphs: [String]?
        let output: String?
        let rows: [[String]]?
        let spans: [Span]?
        let response: String?
        let headers: [String: String]?
        let expected: [String]?
    }

    func testReplayRecordedScreenshotResponses() async throws {
        guard let path = ProcessInfo.processInfo.environment["TRANSLATEHUD_RECORDED_FIXTURES"] else {
            throw XCTSkip("Run scripts/test-history.py with the local golden archive")
        }
        let fixtures = try JSONDecoder().decode([Recording].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        XCTAssertEqual(fixtures.count, 5)
        XCTAssertEqual(Set(fixtures.map(\.id)), ["RP-15", "RP-37", "RP-39", "RP-40", "RP-42"])
        for item in fixtures {
            do {
                let target = try XCTUnwrap(TargetLanguage(rawValue: item.target))
                if let paragraphs = item.paragraphs {
                    let output = try XCTUnwrap(item.output)
                    let plan = ScreenshotTranslationPlan(blocks: paragraphs.map {
                        .text(runs: [.init(text: $0, isStrong: false)], heading: nil)
                    })
                    let source = try XCTUnwrap(plan.streamingSource)
                    let translator = ScreenshotPlanTranslator(base: RecordedParagraphs(output: output), plan: plan)
                    let count = output.components(separatedBy: "\n\n").count
                    XCTAssertLessThan(count, paragraphs.count)
                    do {
                        for try await _ in translator.translateStreaming(source, to: target, context: nil) {}
                        XCTFail("Incomplete stream was accepted")
                    } catch TranslationError.qualityFailures(let failures) {
                        XCTAssertTrue(failures.contains(.lineStructureChanged))
                        print("RECORDED \(item.id) rejected \(count)/\(paragraphs.count)")
                    }
                } else {
                    try await checkRecordedTable(item, target: target)
                }
            } catch {
                XCTFail("Replay failed for \(item.id) at \(type(of: error))")
            }
        }
    }

    private func checkRecordedTable(_ item: Recording, target: TargetLanguage) async throws {
        let rows = try XCTUnwrap(item.rows)
        let spans = try XCTUnwrap(item.spans).map {
            ScreenshotCellSpan(row: $0.row, column: $0.column, rowCount: $0.rowCount, columnCount: $0.columnCount)
        }
        let plan = ScreenshotTranslationPlan(blocks: [.table(rows: rows, spans: spans)])
        let body = try XCTUnwrap(item.response)
        let expected = try XCTUnwrap(item.expected)
        XCTAssertEqual(expected.count, plan.sourceItems.count)
        let client = mockTranslator(responses: [.init(status: 200, body: body, headers: item.headers)], trial: true)
        let translator = ScreenshotPlanTranslator(base: ScreenshotTrialHTTPClient(client: client), plan: plan)
        let outputs: [String]
        let status: String
        do {
            outputs = try await translator.translate([plan.originalMarkdown], to: target, context: nil)
            status = "rendered"
        } catch let warning as TranslationSoftWarning {
            XCTAssertTrue(warning.hasOnlySoftFailures)
            outputs = warning.outputs
            status = "warning"
        }
        XCTAssertEqual(TranslationURLProtocol.requests().count, 1)
        XCTAssertEqual(outputs.count, 1)
        let tables = MarkdownDisplay.segments(from: try XCTUnwrap(outputs.first))
            .flatMap { MarkdownDisplay.prosePieces(from: $0.markdown) }
            .compactMap { piece -> [[String]]? in if case .table(let rows) = piece { return rows }; return nil }
        XCTAssertEqual(tables.count, 1)
        let actual = try XCTUnwrap(tables.first)
        guard actual.map(\.count) == rows.map(\.count) else { return XCTFail("Grid changed for \(item.id)") }
        var index = 0
        for r in rows.indices {
            for c in rows[r].indices {
                let source = rows[r][c]
                let visible = String(MarkdownDisplay.parse(actual[r][c]).characters)
                if source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    XCTAssertTrue(visible.isEmpty)
                    continue
                }
                guard expected.indices.contains(index) else { return XCTFail("Missing cell") }
                XCTAssertFalse(visible.isEmpty)
                // Table display folds a line break to one space. Preserve all other characters.
                let reference = String(expected[index].map { $0.isNewline ? " " : $0 })
                XCTAssertTrue(visible == reference, "\(item.id) r\(r) c\(c) changed")
                // Swift isNumber includes words like 四 and 五. Compare decimal digits.
                func digits(_ text: String) -> [String] {
                    text.components(separatedBy: CharacterSet.decimalDigits.inverted).filter { !$0.isEmpty }.sorted()
                }
                XCTAssertTrue(digits(visible) == digits(source), "\(item.id) r\(r) c\(c) number changed")
                index += 1
            }
        }
        XCTAssertEqual(index, expected.count)
        print("RECORDED \(item.id) \(status) \(index) cells")
    }
}
