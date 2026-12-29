import XCTest
@testable import TranslateHUD

final class TranslationQualityTests: XCTestCase {
    func testLocalizedProperNounGlossesAreNotUnderTranslated() {
        XCTAssertTrue(TranslationValidator.validate(
            input: "Kubernetes Docker OpenAI",
            output: "Kubernetes（容器编排平台）、Docker（容器工具）、OpenAI（人工智能公司）",
            target: .chinese
        ).isEmpty)
    }

    func testEmbeddedURLsDoNotCountAsUntranslatedWords() {
        XCTAssertTrue(TranslationValidator.validate(
            input: "Read https://example.com/longreference/translationdocumentation/modelconfiguration",
            output: "阅读 https://example.com/longreference/translationdocumentation/modelconfiguration",
            target: .chinese
        ).isEmpty)
    }

    func testSourceRefusalSentenceCanBeTranslated() {
        XCTAssertTrue(TranslationValidator.validate(
            input: "I cannot translate this document.",
            output: "抱歉，我无法翻译这份文档。",
            target: .chinese
        ).isEmpty)
    }

    func testSourceCodeFenceMayBePreserved() {
        XCTAssertTrue(TranslationValidator.validate(
            input: "```\nhello world\n```",
            output: "```\n你好世界\n```",
            target: .chinese
        ).isEmpty)
    }

    func testUntranslatedCodeStillFails() {
        XCTAssertTrue(TranslationValidator.validate(
            input: "signals = detect_identity_confirm(anger_count)",
            output: "信号 = detect_identity_confirm(anger_count) signals",
            target: .chinese
        ).contains(.underTranslated))
    }

    func testEmptyEnglishOutputFails() {
        XCTAssertFalse(TranslationValidator.validate(input: "你好", output: "", target: .english).isEmpty)
    }

    func testURLPrefixDoesNotExemptFollowingUntranslatedSentence() {
        let text = "https://example.com/reference Hello world, read the documentation."
        XCTAssertTrue(TranslationValidator.validate(input: text, output: text, target: .chinese).contains(.echoedInput))
    }

    func testEarlyURLPrefixMayBePreservedWhileTranslationArrives() {
        let url = "https://example.com/documentation/reference"
        XCTAssertFalse(TranslationValidator.looksLikeEarlyEcho(accumulated: url, fullInput: url + " Hello world", target: .chinese))
    }

    func testChineseProperNounCannotReturnOnlySourceName() {
        let failures = TranslationValidator.validate(
            input: "Kubernetes",
            output: "Kubernetes",
            target: .chinese
        )

        XCTAssertTrue(failures.contains(.echoedInput))
        XCTAssertTrue(failures.contains(.missingTargetLanguageContent))
    }

    func testOriginalNameWithChineseCategoryIsAccepted() {
        let failures = TranslationValidator.validate(
            input: "Kubernetes",
            output: "Kubernetes（容器编排平台）",
            target: .chinese
        )

        XCTAssertTrue(failures.isEmpty)
    }

    func testProtectedURLMayRemainUnchanged() {
        let failures = TranslationValidator.validate(
            input: "https://example.com/docs",
            output: "https://example.com/docs",
            target: .chinese
        )

        XCTAssertTrue(failures.isEmpty)
    }

    func testRetryPolicyAllowsExactlyTwoAttempts() {
        XCTAssertEqual(TranslationAttemptPolicy.maximumAttempts, 2)
        XCTAssertTrue(TranslationAttemptPolicy.shouldRetry(afterAttempt: 0, hasFailures: true))
        XCTAssertFalse(TranslationAttemptPolicy.shouldRetry(afterAttempt: 1, hasFailures: true))
        XCTAssertFalse(TranslationAttemptPolicy.shouldRetry(afterAttempt: 0, hasFailures: false))
    }

    func testBarelyTranslatedErrorWordsStillFail() {
        let input = "Error: HTTP request failed: invalid password or missing credentials"
        let output = "错误：HTTP request 失败，invalid password 或 missing credentials 已被拒绝"
        let failures = TranslationValidator.validate(input: input, output: output, target: .chinese)
        XCTAssertTrue(failures.contains(.underTranslated))
        XCTAssertFalse(TranslationValidator.shouldPreserveReadableOutput(input: input, output: output, target: .chinese))
    }

    func testTranslatedErrorMayKeepEmailURLVersionPathAndOpaqueSecret() {
        let input = "Error: password update failed for alice@example.com. Open https://example.com/account/v1.2.0, read /var/log/app.log, version v2.3.1, and enter kQmNpLxRwTzY."
        let output = "错误：alice@example.com 的密码更新失败。打开 https://example.com/account/v1.2.0，阅读 /var/log/app.log，版本 v2.3.1，并输入 kQmNpLxRwTzY。"
        XCTAssertEqual(TranslationValidator.validate(input: input, output: output, target: .chinese), [])
    }

    func testOrdinaryWordsAreNotOpaqueSecrets() {
        XCTAssertTrue(TranslationValidator.validate(input: "password", output: "password", target: .chinese).contains(.echoedInput))
        XCTAssertTrue(TranslationValidator.validate(input: "Error", output: "Error", target: .chinese).contains(.echoedInput))
        XCTAssertEqual(TranslationValidator.validate(input: "kQmNpLxRwTzY", output: "kQmNpLxRwTzY", target: .chinese), [])
        XCTAssertEqual(TranslationValidator.validate(input: "kQmN-pLxR-wTzY8", output: "kQmN-pLxR-wTzY8", target: .chinese), [])
    }

    func testReverseGlossAroundOrdinaryWordsIsAccepted() {
        let input = "Error: HTTP 401 Unauthorized: invalid password or missing credentials"
        let output = "错误（Error）：HTTP 401 未授权（Unauthorized）：无效（invalid）的密码（password）或缺失（missing）的凭据（credentials）"
        XCTAssertEqual(TranslationValidator.validate(input: input, output: output, target: .chinese), [])
    }

    func testChineseParentheticalWrappingSeveralTermsIsAccepted() {
        let input = "password authentication failed"
        let output = "密码认证失败（password authentication failed）"
        XCTAssertEqual(TranslationValidator.validate(input: input, output: output, target: .chinese), [])
    }

    func testEchoedTerminalErrorStillFails() {
        let input = """
        Error: HTTP 401 Unauthorized
        password authentication failed
        invalid credentials
        """
        XCTAssertTrue(TranslationValidator.validate(input: input, output: input, target: .chinese).contains(.echoedInput))
    }

    func testCaptionAroundUntranslatedErrorStillFails() {
        let input = "Error: the password and credentials were rejected by the server"
        let output = "错误：" + input
        let failures = TranslationValidator.validate(input: input, output: output, target: .chinese)
        XCTAssertTrue(failures.contains(.underTranslated))
        XCTAssertFalse(TranslationValidator.shouldPreserveReadableOutput(input: input, output: output, target: .chinese))
    }

    func testEmptyAndRefusalStillFailAndAreNotPreserved() {
        XCTAssertTrue(TranslationValidator.validate(input: "Hello", output: "   ", target: .chinese).contains(.emptyOutput))
        let refusal = "抱歉，我无法翻译这段内容。"
        let input = "Deploy the service."
        XCTAssertTrue(TranslationValidator.validate(input: input, output: refusal, target: .chinese).contains(.refusalDetected))
        XCTAssertFalse(TranslationValidator.shouldPreserveReadableOutput(input: input, output: refusal, target: .chinese))
        XCTAssertFalse(TranslationValidator.shouldPreserveReadableOutput(input: input, output: "   ", target: .chinese))
    }

    func testReadableChineseDraftIsPreservedWhenOnlyASoftCheckFails() {
        let input = "Please update the configuration before restarting the service today"
        let fenced = "```\n请先更新配置，然后再重启这项服务\n```"
        let halfEnglish = "请更新后再看 update configuration before restarting service"
        XCTAssertTrue(TranslationValidator.validate(input: input, output: fenced, target: .chinese).contains(.codeFenceWrapped))
        XCTAssertTrue(TranslationValidator.shouldPreserveReadableOutput(input: input, output: fenced, target: .chinese))
        XCTAssertTrue(TranslationValidator.validate(input: input, output: halfEnglish, target: .chinese).contains(.underTranslated))
        XCTAssertFalse(TranslationValidator.shouldPreserveReadableOutput(input: input, output: halfEnglish, target: .chinese))
    }

    func testProtectedPathEmailAndVersionMayRemainUnchanged() {
        for literal in ["/usr/local/bin/translatehud", "dev@example.com", "v1.2.0", "a1b2c3d4e5"] {
            XCTAssertEqual(
                TranslationValidator.validate(input: literal, output: literal, target: .chinese),
                [],
                literal
            )
        }
    }

    func testWikiCodeSectionPreservesFencedAndInlineCode() {
        let input = """
        七、代码
        行内示例：`let x = 1`
        ```swift
        func hello() {
            print("Hello, TranslateHUD")
        }
        ```
        ```
        plain fence
        ```
        """
        let output = """
        七、代码
        行内示例：`let x = 1`
        ```swift
        func hello() {
            print("Hello, TranslateHUD")
        }
        ```
        ```
        plain fence
        ```
        """
        // 说明已是中文，代码故意保留 → 不应 underTranslated，也不应丢掉可读草稿
        XCTAssertEqual(TranslationValidator.validate(input: input, output: output, target: .chinese), [])
        XCTAssertTrue(TranslationValidator.shouldPreserveReadableOutput(input: input, output: output, target: .chinese))
    }

    func testWikiCodeSectionTranslatedCaptionsKeepCode() {
        let input = """
        Code samples
        Inline: `let x = 1`
        ```swift
        func hello() {
            print("Hello, TranslateHUD")
        }
        ```
        ```
        plain fence
        ```
        """
        let output = """
        代码示例
        行内：`let x = 1`
        ```swift
        func hello() {
            print("Hello, TranslateHUD")
        }
        ```
        ```
        plain fence
        ```
        """
        XCTAssertEqual(TranslationValidator.validate(input: input, output: output, target: .chinese), [])
        XCTAssertTrue(TranslationValidator.shouldPreserveReadableOutput(input: input, output: output, target: .chinese))
    }

    func testWikiLinkAndImageMarkdownAreNotUnderTranslated() {
        let input = """
        八、链接与图片
        See [official repository](https://github.com/jisi71/TranslateHUD) and ![icon sketch](https://example.com/icon.png) for details.
        """
        let output = """
        八、链接与图片
        详见 [官方仓库](https://github.com/jisi71/TranslateHUD) 与 ![图标示意](https://example.com/icon.png)。
        """
        XCTAssertEqual(TranslationValidator.validate(input: input, output: output, target: .chinese), [])
        XCTAssertTrue(TranslationValidator.shouldPreserveReadableOutput(input: input, output: output, target: .chinese))
    }

    func testMarkdownStructurePlaceholdersDoNotCountAsUntranslated() {
        let input = "说明 ⟦MD:fence:0⟧ 与 ⟦MD:icode:1⟧ 还有 ⟦MD:link:2⟧ 请保留结构。"
        let output = "说明 ⟦MD:fence:0⟧ 与 ⟦MD:icode:1⟧ 还有 ⟦MD:link:2⟧ 请保留结构。"
        XCTAssertEqual(TranslationValidator.validate(input: input, output: output, target: .chinese), [])
        XCTAssertTrue(TranslationValidator.shouldPreserveReadableOutput(input: input, output: output, target: .chinese))
    }

    func testLocalHeadingAndLabelsCannotHideBehindChineseBody() {
        let body = "\n\n这是已经翻译的中文正文，中文密度不能掩盖普通英文标题。"
        for unit in ["## Ordinary heading", "[Official repository](https://example.com/docs)", "![Example illustration](https://example.com/icon.png)"] {
            let input = unit + body
            for output in [input, "说明：\n" + input] {
                XCTAssertTrue(TranslationValidator.validate(input: input, output: output, target: .chinese).contains(.underTranslated))
                XCTAssertFalse(TranslationValidator.shouldPreserveReadableOutput(input: input, output: output, target: .chinese))
            }
        }
        let input = "[Official repository](https://example.com/docs)" + body
        let output = "[官方仓库](https://example.com/docs)" + body
        XCTAssertEqual(TranslationValidator.validate(input: input, output: output, target: .chinese), [])
        XCTAssertTrue(TranslationValidator.shouldPreserveReadableOutput(input: input, output: output, target: .chinese))
        let protected = "## 说明\n\n`Ordinary heading`\n\n```Plain Text\nOfficial repository\n```\n\nhttps://example.com/docs /usr/local/bin/tool dev@example.com v1.2.0 kQmNpLxRwTzY"
        XCTAssertEqual(TranslationValidator.validate(input: protected, output: protected, target: .chinese), [])
        XCTAssertTrue(TranslationValidator.shouldPreserveReadableOutput(input: protected, output: protected, target: .chinese))
        // A protected literal elsewhere must not exempt ordinary prose, labels or alt text.
        for unit in ["## Ordinary heading", "[Official repository](https://example.com/docs)",
                     "![Example illustration](https://example.com/icon.png)", "Please translate this ordinary explanation."] {
            let mixed = protected + "\n\n" + unit
            for candidate in [mixed, "说明：\n" + mixed] {
                XCTContext.runActivity(named: "protected body / rejects \(unit) / \(candidate == mixed ? "echo" : "Chinese shell")") { _ in
                    XCTAssertTrue(TranslationValidator.validate(input: mixed, output: candidate, target: .chinese).contains(.underTranslated))
                    XCTAssertFalse(TranslationValidator.shouldPreserveReadableOutput(input: mixed, output: candidate, target: .chinese))
                }
            }
        }
        XCTContext.runActivity(named: "restore helper / standalone Han link / English rejects") { _ in
            XCTAssertTrue(TranslationValidator.hasUntranslatedProseUnit(
                input: "[官方仓库](https://example.com/docs)",
                output: "[官方仓库](https://example.com/docs)", target: .english))
        }
    }

}

extension TranslationQualityTests {
    func testSoftDisplayPolicyRequiresFullNonemptyUnderTranslatedOnlySet() {
        let hard: [TranslationValidator.Failure] = [.emptyOutput, .echoedInput, .refusalDetected, .codeFenceWrapped, .missingTargetLanguageContent]
        XCTAssertFalse(TranslationSoftWarning.isOnlyUnderTranslated([]))
        XCTAssertTrue(TranslationSoftWarning.isOnlyUnderTranslated([.underTranslated, .underTranslated]))
        for failure in hard {
            for failures in [[failure, .underTranslated], [.underTranslated, failure], [failure]] {
                XCTAssertFalse(TranslationSoftWarning.isOnlyUnderTranslated(failures))
                XCTAssertNil(TranslationSoftWarning.make(sources: ["source"], candidates: ["candidate"], target: .chinese,
                    failures: [failures], model: "MANUAL", origin: "unit-policy"))
            }
        }
        XCTAssertNil(TranslationSoftWarning.make(sources: ["source"], candidates: ["candidate"], target: .chinese,
            failures: [[]], model: "MANUAL", origin: "unit-policy"))
        XCTAssertNil(TranslationSoftWarning.make(sources: ["source", "missing"], candidates: ["candidate"], target: .chinese,
            failures: [[.underTranslated]], model: "MANUAL", origin: "unit-policy"))
        XCTAssertNil(TranslationSoftWarning.make(sources: ["source"], candidates: [""], target: .chinese,
            failures: [[.underTranslated]], model: "MANUAL", origin: "unit-policy"))
        let source = "alpha bravo charlie delta", output = "alpha bravo charlie 德尔塔"
        XCTAssertEqual(TranslationValidator.validate(input: source, output: output, target: .chinese), [.underTranslated], "Validator still rejects ordinary omissions")
    }
}


extension TranslationQualityTests {
    func testSoftSnapshotRequiresRealNonemptyItemsButAllowsRenderedSingleDisplaySlot() throws {
        XCTAssertNil(TranslationSoftWarning.make(sources: [], candidates: [], target: .chinese, failures: [],
            additional: [.underTranslated], model: "MANUAL", origin: "no-provider-items",
            outputs: ["显示内容"], displaySources: ["原文"]))
        let fabricated = TranslationSoftWarning(resultID: UUID(), sourceItems: [], providerCandidates: [], target: .chinese,
            itemFailures: [], additionalFailures: [.underTranslated], providerModel: "MANUAL-STUB", origin: "malformed-zero-items",
            appVersion: "test", outputs: ["显示内容"], displaySources: ["原文"], styledOutputs: nil, settled: nil)
        XCTAssertFalse(fabricated.hasCompleteSnapshot)
        XCTAssertFalse(fabricated.hasOnlySoftFailures, "existing final acceptance gates must reject a manually fabricated empty snapshot")
        XCTAssertNil(TranslationSoftWarning.make(sources: [" "], candidates: ["候选"], target: .chinese,
            failures: [[.underTranslated]], model: "MANUAL", origin: "empty-source"))
        XCTAssertNil(TranslationSoftWarning.make(sources: ["source"], candidates: ["候选"], target: .chinese, failures: [],
            additional: [.underTranslated], model: "MANUAL", origin: "missing-failure-group"))
        let mapped = try XCTUnwrap(TranslationSoftWarning.make(sources: ["heading", "cell"], candidates: ["标题", "cell 单元"],
            target: .chinese, failures: [[], [.underTranslated]], model: "MANUAL", origin: "rendered-items",
            outputs: ["## 标题\n\n| cell 单元 |"], displaySources: ["## heading\n\n| cell |"]))
        XCTAssertTrue(mapped.hasCompleteSnapshot)
        XCTAssertTrue(mapped.hasOnlySoftFailures)
        XCTAssertEqual(mapped.sourceItems.count, 2)
        XCTAssertEqual(mapped.outputs.count, 1, "raw item count must not be confused with final display slots")
        XCTAssertFalse(mapped.replacingOutputs([]).hasOnlySoftFailures)
        XCTAssertFalse(mapped.replacingOutputs([" "]).hasOnlySoftFailures)
        XCTAssertFalse(mapped.replacingOutputs(mapped.outputs, displaySources: []).hasOnlySoftFailures)
        XCTAssertFalse(mapped.replacingOutputs(mapped.outputs, additional: [.refusalDetected]).hasOnlySoftFailures)
    }

    func testMultiTokenProtectedLiteralsAndStandardCodesMayRemainUnchanged() {
        for literal in [
            "ops@example.invalid /var/log/app.log",
            "2026-05-12 v1.2.0",
            "https://example.invalid/a?b=2 qZk7mX91V",
            "DIN 52328",
            "DIN 53482",
            "20 x 10°"
        ] {
            XCTAssertEqual(
                TranslationValidator.validate(input: literal, output: literal, target: .chinese),
                [],
                literal
            )
        }
    }

    func testEverydayMeasurementUnitsAreNotExemptedAsPureNumericExpressions() {
        XCTAssertTrue(
            TranslationValidator.validate(
                input: "255 x 580 x 685mm",
                output: "255 x 580 x 685mm",
                target: .chinese
            ).contains(.missingTargetLanguageContent)
        )
    }

    func testChineseSentenceWithOnlyProtectedFilenameAndShortAcronymMayRemainUnchanged() {
        let input = "管「页面布局 + URL 映射」……page.tsx……"
        XCTAssertEqual(
            TranslationValidator.validate(input: input, output: input, target: .chinese),
            []
        )
    }

    func testAlreadyChineseCaptionWithOneAllCapsWordIsNotFullEcho() {
        let input = "在 LOLLIPOP 里的例子"
        let failures = TranslationValidator.validate(input: input, output: input, target: .chinese)
        XCTAssertFalse(failures.contains(.echoedInput), "already-Chinese caption is not a full echo: \(failures)")
        XCTAssertFalse(failures.contains(.missingTargetLanguageContent), "\(failures)")
        XCTAssertFalse(failures.contains(.underTranslated), "one embedded name is not majority 漏译: \(failures)")
    }
}

extension TranslationQualityTests {
    func testCodeIdentifiersFileNamesAndShortLabelsAreNotUnderTranslation() {
        let kept = [
            "PageHeader MessageInput ChatBubble Modal Toast",
            "useAudioCapture useResumeAutoSave useStreamingMessage useScrollLock",
            "assistantStore interviewStore",
            "utils.ts storage.ts track.ts companyLogo.ts",
            "/jobs /resume /interview /history /report",
            "archive-assistant",
            "detect_identity_confirm(anger_count)",
            "kQmNpLxRwTzY",
            "L1·最外页面 Page",
            "L2 组件 Component",
            "L3 钩子 Hook（逻辑）",
            "L5·最里工具库 lib",
        ]
        for text in kept {
            XCTAssertEqual(
                TranslationValidator.validate(input: text, output: text, target: .chinese),
                [],
                text
            )
        }
    }

    func testOrdinaryProseStillFailsWhenCodeIdentifiersAreKept() {
        XCTAssertTrue(TranslationValidator.validate(
            input: "signals = detect_identity_confirm(anger_count)",
            output: "信号 = detect_identity_confirm(anger_count) signals",
            target: .chinese
        ).contains(.underTranslated), "the ordinary word signals must still fail")
        XCTAssertEqual(TranslationValidator.validate(
            input: "signals = detect_identity_confirm(anger_count)",
            output: "信号 = detect_identity_confirm(anger_count)",
            target: .chinese
        ), [], "translating the ordinary word and keeping the code identifier is valid")
        XCTAssertTrue(TranslationValidator.validate(
            input: "invalid password or missing credentials",
            output: "invalid password or missing credentials",
            target: .chinese
        ).contains(.echoedInput))
        XCTAssertTrue(TranslationValidator.validate(
            input: "PageHeader please translate this label",
            output: "PageHeader please translate this label",
            target: .chinese
        ).contains(.echoedInput), "ordinary words beside a code identifier still fail")
        XCTAssertTrue(TranslationValidator.validate(
            input: "OpenAI",
            output: "OpenAI",
            target: .chinese
        ).contains(.echoedInput), "a short internal-cap brand is not a code identifier")
        XCTAssertTrue(TranslationValidator.validate(
            input: "iPhone",
            output: "iPhone",
            target: .chinese
        ).contains(.missingTargetLanguageContent))
    }

    func testTranslatedTerminalTextMayKeepPathAndPasswordLikeToken() {
        let input = "Error: HTTP status code: 401. Invalid credentials. Read /var/log/app.log and enter kQmNpLxRwTzY."
        let output = "错误：HTTP 状态码 401。凭据无效。请阅读 /var/log/app.log，并输入 kQmNpLxRwTzY。"
        XCTAssertEqual(TranslationValidator.validate(input: input, output: output, target: .chinese), [])
        XCTAssertTrue(TranslationValidator.validate(input: input, output: input, target: .chinese).contains(.echoedInput))
        XCTAssertTrue(TranslationValidator.validate(input: input, output: "   ", target: .chinese).contains(.emptyOutput))
    }

    func testShortUILabelsShowWhenTranslatedAndStillFailWhenFullyEchoed() {
        let input = "FOLDERS\nMAC\nON THIS"
        XCTAssertEqual(
            TranslationValidator.validate(input: input, output: "文件夹\nMAC\n在这台", target: .chinese),
            []
        )
        let echoed = TranslationValidator.validate(input: input, output: input, target: .chinese)
        XCTAssertTrue(echoed.contains(.echoedInput), "\(echoed)")
        XCTAssertFalse(TranslationSoftWarning.isOnlyUnderTranslated(echoed))
    }

    func testCodeFenceURLAndInlineIdentifierDoNotFalseFail() {
        let input = """
        七、代码
        行内：`archive-assistant`
        详见 https://example.com/docs/archive-assistant
        ```swift
        func hello() {
            print("Hello, TranslateHUD")
        }
        ```
        """
        XCTAssertEqual(TranslationValidator.validate(input: input, output: input, target: .chinese), [])
        let translated = """
        代码示例
        行内：`archive-assistant`
        详见 https://example.com/docs/archive-assistant
        ```swift
        func hello() {
            print("Hello, TranslateHUD")
        }
        ```
        """
        let english = """
        Code samples
        Inline: `archive-assistant`
        See https://example.com/docs/archive-assistant
        ```swift
        func hello() {
            print("Hello, TranslateHUD")
        }
        ```
        """
        XCTAssertEqual(TranslationValidator.validate(input: english, output: translated, target: .chinese), [])
    }

    func testBatchAggregateSkipsCellsThatAreAlreadyChinese() {
        let kept = [
            "层级",
            "在 LOLLIPOP 里的例子",
            "L2 组件 Component",
            "PageHeader MessageInput ChatBubble Modal Toast",
            "/jobs /resume /interview /history /report",
            "utils.ts storage.ts track.ts companyLogo.ts",
        ]
        XCTAssertFalse(TranslationValidator.isBatchUnderTranslated(originals: kept, translations: kept, target: .chinese))
        let echoed = [
            "Please restart the background service",
            "Open the settings panel again",
            "Invalid credentials were rejected",
            "Read the guide before continuing",
        ]
        XCTAssertTrue(TranslationValidator.isBatchUnderTranslated(originals: echoed, translations: echoed, target: .chinese))
        let mixed = kept + ["Please restart the background service today"]
        XCTAssertTrue(
            TranslationValidator.isBatchUnderTranslated(originals: mixed, translations: mixed, target: .chinese),
            "one ordinary English cell must stay visible to the aggregate; the table policy softens it"
        )
    }

    func testScreenshotStylePathAndChineseLabelAreNotFullEcho() {
        let input = "desktop welcome: Web RPC failed 诊断报告： /var/log/app.log"
        let translated = "桌面欢迎：Web 远程调用失败。诊断报告： /var/log/app.log"
        XCTAssertEqual(TranslationValidator.validate(input: input, output: translated, target: .chinese), [])
        let unchanged = TranslationValidator.validate(input: input, output: input, target: .chinese)
        XCTAssertEqual(unchanged, [.underTranslated], "Chinese label plus an untranslated sentence is 漏译, not a hard echo: \(unchanged)")
        XCTAssertTrue(TranslationSoftWarning.isOnlyUnderTranslated(unchanged))
    }
}

extension TranslationQualityTests {
    func testStandaloneBrandIntroductionIsShownInsteadOfQualityFailure() {
        let introduction = "Stripe - 一家做在线支付的公司"
        let sources = [
            "Stripe",
            "Stripe\u{201D}",
            "\u{201C}Stripe\u{201D}",
            "\"Stripe\"",
            "Stripe."
        ]
        for source in sources {
            let failures = TranslationValidator.validate(input: source, output: introduction, target: .chinese)
            XCTAssertEqual(failures, [], source)
            XCTAssertTrue(TranslationValidator.shouldPreserveReadableOutput(input: source, output: introduction, target: .chinese), source)
        }
        let variants = [
            "Stripe-一家做在线支付的公司",
            "Stripe\u{2014}一家做在线支付的公司",
            "Stripe \u{2013} 一家做在线支付的公司",
            "Stripe\u{FF0D}一家做在线支付的公司",
            "Stripe\u{201D} - 一家做在线支付的公司",
            "Stripe - Stripe 是一家做在线支付的公司"
        ]
        for output in variants {
            XCTAssertEqual(
                TranslationValidator.validate(input: "Stripe\u{201D}", output: output, target: .chinese),
                [],
                output
            )
        }
        XCTAssertEqual(
            TranslationValidator.validate(
                input: "OpenAI",
                output: "OpenAI - 一家研究人工智能的公司",
                target: .chinese
            ),
            []
        )
        XCTAssertEqual(
            TranslationValidator.validate(
                input: "iPhone",
                output: "iPhone - 苹果公司推出的智能手机",
                target: .chinese
            ),
            []
        )
        XCTAssertEqual(
            TranslationValidator.validate(
                input: "Bank of America",
                output: "Bank of America - 一家总部位于美国的银行",
                target: .chinese
            ),
            []
        )
    }

    func testBareBrandEchoStillFailsQualityCheck() {
        for source in ["Stripe", "Stripe\u{201D}", "OpenAI"] {
            let failures = TranslationValidator.validate(input: source, output: source, target: .chinese)
            XCTAssertTrue(failures.contains(.echoedInput), source)
            XCTAssertTrue(failures.contains(.missingTargetLanguageContent), source)
            XCTAssertFalse(TranslationSoftWarning.isOnlyUnderTranslated(failures), source)
            XCTAssertFalse(TranslationValidator.shouldPreserveReadableOutput(input: source, output: source, target: .chinese), source)
        }
        let englishIntro = TranslationValidator.validate(
            input: "Stripe",
            output: "Stripe - a company that processes online payments",
            target: .chinese
        )
        XCTAssertTrue(englishIntro.contains(.missingTargetLanguageContent), "\(englishIntro)")
        XCTAssertFalse(TranslationSoftWarning.isOnlyUnderTranslated(englishIntro))
    }

    func testEstablishedPlaceAndPersonNamesDoNotNeedAnIntroduction() {
        let accepted = [
            ("London", "伦敦"),
            ("Musk", "马斯克"),
            ("New York", "纽约"),
            ("Elon Musk", "埃隆·马斯克")
        ]
        for (input, output) in accepted {
            let failures = TranslationValidator.validate(input: input, output: output, target: .chinese)
            XCTAssertEqual(failures, [], input)
            XCTAssertFalse(output.contains(" - "), input)
        }
        let echoed = TranslationValidator.validate(input: "London", output: "London", target: .chinese)
        XCTAssertTrue(echoed.contains(.echoedInput))
        XCTAssertTrue(echoed.contains(.missingTargetLanguageContent))
    }

    func testMedicalTermsAndAbbreviationsAreNotExemptedAsNameIntroductions() {
        XCTAssertEqual(
            TranslationValidator.validate(input: "Aspirin", output: "阿司匹林", target: .chinese),
            []
        )
        XCTAssertEqual(
            TranslationValidator.validate(input: "Metformin", output: "二甲双胍", target: .chinese),
            []
        )
        XCTAssertEqual(
            TranslationValidator.validate(
                input: "Take aspirin after breakfast.",
                output: "早餐后服用阿司匹林。",
                target: .chinese
            ),
            []
        )
        for echoed in ["Aspirin", "Metformin", "HTTP", "HIV"] {
            let failures = TranslationValidator.validate(input: echoed, output: echoed, target: .chinese)
            XCTAssertTrue(
                failures.contains(.echoedInput) || failures.contains(.missingTargetLanguageContent),
                "\(echoed) \(failures)"
            )
            XCTAssertFalse(TranslationSoftWarning.isOnlyUnderTranslated(failures), echoed)
        }
    }

    func testOrdinaryProseEchoIsStillAHardFailure() {
        let prose = "Please update the configuration before restarting the service today"
        let echoed = TranslationValidator.validate(input: prose, output: prose, target: .chinese)
        XCTAssertTrue(echoed.contains(.echoedInput), "\(echoed)")
        XCTAssertFalse(TranslationSoftWarning.isOnlyUnderTranslated(echoed))
        XCTAssertFalse(TranslationValidator.shouldPreserveReadableOutput(input: prose, output: prose, target: .chinese))

        let mentioned = "Stripe bought a company and then expanded into Europe last year with several new products."
        let mentionedEcho = TranslationValidator.validate(input: mentioned, output: mentioned, target: .chinese)
        XCTAssertTrue(mentionedEcho.contains(.echoedInput), "\(mentionedEcho)")
        XCTAssertFalse(TranslationSoftWarning.isOnlyUnderTranslated(mentionedEcho))
        XCTAssertEqual(
            TranslationValidator.validate(
                input: mentioned,
                output: "Stripe 收购了一家公司，随后在去年带着几款新产品扩展到了欧洲。",
                target: .chinese
            ),
            [],
            "a name inside a translated sentence does not need an introduction"
        )

        for literal in ["https://stripe.com", "billing@stripe.com", "/var/log/stripe.log", "v1.2.0"] {
            XCTAssertEqual(
                TranslationValidator.validate(input: literal, output: literal, target: .chinese),
                [],
                literal
            )
        }
    }

    func testStandaloneNamePromptAsksForDashIntroductionWithoutChineseLeakage() {
        let stream = OpenAICompatibleTranslator.streamSystemPrompt(target: .chinese, strict: false)
        XCTAssertTrue(stream.contains("原名 - 一句简明介绍"))
        XCTAssertTrue(stream.contains("`London` → `伦敦`"))
        XCTAssertTrue(stream.contains("`Musk` → `马斯克`"))
        XCTAssertTrue(stream.contains("` - ` (space, hyphen, space)"))
        XCTAssertTrue(stream.contains("medical terms, drug names, or abbreviations"))
        XCTAssertTrue(stream.contains("Do not rewrite a sentence or paragraph"))
        XCTAssertFalse(stream.contains("explanations, or preamble"))

        let strict = OpenAICompatibleTranslator.streamSystemPrompt(target: .chinese, strict: true)
        XCTAssertTrue(strict.contains("do not echo it and do not translate it as a dictionary word"))
        XCTAssertTrue(strict.contains("原名 - 一句简明介绍"))

        let batch = OpenAICompatibleTranslator.batchSystemPrompt(target: .chinese, strict: true)
        XCTAssertTrue(batch.contains("Batch names"))
        XCTAssertTrue(batch.contains("screenshot table cells"))
        XCTAssertTrue(batch.contains("Do not add a one-sentence introduction"))
        XCTAssertTrue(batch.contains("exact original name only"))
        XCTAssertTrue(batch.contains("`London` → `伦敦`"))
        XCTAssertTrue(batch.contains("`Musk` → `马斯克`"))
        XCTAssertTrue(batch.contains("NEVER translate outer protocol keys"))
        XCTAssertFalse(batch.contains("Standalone name"))
        XCTAssertFalse(batch.contains("原名 - 一句简明介绍"))
        XCTAssertFalse(batch.contains("one JSON item's text"))

        for target in [TargetLanguage.japanese, .german, .korean, .arabic] {
            let streamPrompt = OpenAICompatibleTranslator.streamSystemPrompt(target: target, strict: true)
            XCTAssertTrue(streamPrompt.contains("Standalone name"), target.rawValue)
            XCTAssertFalse(streamPrompt.contains("一家做在线支付"), target.rawValue)
            XCTAssertFalse(streamPrompt.contains("伦敦"), target.rawValue)
            XCTAssertFalse(
                streamPrompt.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) },
                target.rawValue
            )

            let batchPrompt = OpenAICompatibleTranslator.batchSystemPrompt(target: target, strict: false)
            XCTAssertTrue(batchPrompt.contains("Batch names"), target.rawValue)
            XCTAssertFalse(batchPrompt.contains("Standalone name"), target.rawValue)
            XCTAssertFalse(batchPrompt.contains("一家做在线支付"), target.rawValue)
            XCTAssertFalse(batchPrompt.contains("在线支付"), target.rawValue)
            XCTAssertFalse(batchPrompt.contains("伦敦"), target.rawValue)
            XCTAssertFalse(
                batchPrompt.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) },
                target.rawValue
            )
        }

        let terms = OpenAICompatibleTermExplainer.systemPrompt(language: .chinese, strict: true)
        XCTAssertFalse(terms.contains("Standalone name"))
        XCTAssertFalse(terms.contains("Stripe -"))
    }
}

extension TranslationQualityTests {
    func testEmbeddedInitialsDoNotSwitchUnrelatedBatchItemsToLabelRules() {
        let source = ["Project overview", "Export PDF to ⟦MD:link:0⟧"]
        for strict in [false, true] {
            let prose = OpenAICompatibleTranslator.batchSystemPrompt(target: .chinese, strict: strict, texts: source)
            let labels = OpenAICompatibleTranslator.batchSystemPrompt(target: .chinese, strict: strict, texts: source + ["ADD"])
            XCTAssertFalse(prose.contains("大写词在此处"))
            XCTAssertTrue(labels.contains("大写词在此处"))
            XCTAssertTrue(labels.contains("Copy each ⟦MD:"))
        }
    }
}
