#if TRANSLATEHUD_LOCAL_FAILURES
#if TRANSLATEHUD_DISTRIBUTION
#error("Personal failure archives cannot be included in a distribution build.")
#endif
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Independent offline fixtures. Never a FailureEvent, support attachment or upload queue.
struct LocalFailureRecord: Codable, Sendable {
    let schemaVersion: Int
    let caseID: UUID
    let id: UUID
    let occurredAt: Date
    let surface: String
    let stage: String
    let original: String
    let target: String?
    let category: String
    let reason: String
    var hasScreenshot: Bool
}

final class LocalFailureStore: Sendable {
    private let queue = DispatchQueue(label: "com.qi.TranslateHUD.local-failures", qos: .utility)
    private let root: URL

    init(root: URL) { self.root = root }

    static var historyRoot: URL {
        URL.applicationSupportDirectory.appending(path: "TranslateHUD/LocalFailureRegression", directoryHint: .isDirectory)
    }

    static func permitted(bundleID: String?, path: String, updates: String?, build: String?, local: String?) -> Bool {
        guard let build, UUID(uuidString: build) != nil else { return false }
        return bundleID == "com.qi.TranslateHUD" && path == "/Applications/TranslateHUD.app" &&
            updates == "NO" && build == local
    }

    static let live: LocalFailureStore? = {
        let app = Bundle.main
        guard NSClassFromString("XCTestCase") == nil,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              permitted(bundleID: app.bundleIdentifier, path: app.bundlePath,
                        updates: app.object(forInfoDictionaryKey: "TranslateHUDUpdatesEnabled") as? String,
                        build: app.object(forInfoDictionaryKey: "TranslateHUDLocalFailureBuild") as? String,
                        local: CFPreferencesCopyValue("LocalFailureRecordingBuild" as CFString,
                            "com.qi.TranslateHUD" as CFString, kCFPreferencesCurrentUser,
                            kCFPreferencesCurrentHost) as? String) else { return nil }
        return LocalFailureStore(root: historyRoot)
    }()

    func flush() { queue.sync {} }

    func enqueue(_ record: LocalFailureRecord, screenshot: CGImage?) {
        queue.async { [self] in
            do {
                try persist(record, screenshot: screenshot)
            } catch {
                // No paths, message bodies, archive content or fallback transports.
                AppLog.error("本机失败样本写入失败")
            }
        }
    }

    private func directory(_ url: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let attrs = try fm.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              attrs[.ownerAccountID] as? UInt32 == getuid() else { throw CocoaError(.fileWriteNoPermission) }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func write(_ bytes: Data, at url: URL) throws {
        let fm = FileManager.default
        let temp = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
        defer { try? fm.removeItem(at: temp) }
        try bytes.write(to: temp, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        try fm.moveItem(at: temp, to: url)
    }

    private func persist(_ input: LocalFailureRecord, screenshot: CGImage?) throws {
        let fm = FileManager.default
        let parent = root.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        guard try fm.attributesOfItem(atPath: parent.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try directory(root)
        var directoryURL = root
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try directoryURL.setResourceValues(flags)
        // Commit the first screenshot and record together. Later attempts append only
        // a JSON file, leaving the existing group untouched even if the disk fills.
        let final = root.appendingPathComponent(input.caseID.uuidString, isDirectory: true)
        let isNew = !fm.fileExists(atPath: final.path)
        let folder = isNew ? root.appendingPathComponent("." + UUID().uuidString, isDirectory: true) : final
        try directory(folder)
        defer { if isNew { try? fm.removeItem(at: folder) } }
        var record = input
        if let screenshot {
            do {
                let file = folder.appendingPathComponent("screenshot.png")
                if !fm.fileExists(atPath: file.path) {
                    let bytes = NSMutableData()
                    guard let dest = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil)
                    else { throw CocoaError(.fileWriteUnknown) }
                    CGImageDestinationAddImage(dest, screenshot, nil)
                    guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
                    try write(bytes as Data, at: file)
                }
                record.hasScreenshot = try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeRegular
            } catch {
                AppLog.error("本机失败样本未能保存截图")
            }
        }
        // JSON is the commit marker. A partial image alone is never a regression input.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try write(encoder.encode(record), at: folder.appendingPathComponent(record.id.uuidString + ".json"))
        if isNew { try fm.moveItem(at: folder, to: final) }
    }
}

/// One HUD owns one captured image. Each failed user attempt gets its own source snapshot.
@MainActor
final class LocalFailureSession {
    private let store: LocalFailureStore
    private let image: NSImage?
    private let caseID = UUID()
    private var lastID: UUID?
    var original: String
    var recognitionReason = "截图文字识别失败"

    init(store: LocalFailureStore, original: String = "", image: NSImage? = nil) {
        self.store = store
        self.original = original
        self.image = image
    }

    static func live(original: String = "", image: NSImage? = nil) -> LocalFailureSession? {
        LocalFailureStore.live.map { LocalFailureSession(store: $0, original: original, image: image) }
    }

    func selection(_ result: SelectionFetchResult) {
        guard let category = FailureEvent.localSelectionCategory(result) else { return }
        let reason: String
        switch result {
        case .permissionDenied: reason = "缺少辅助功能权限"
        case .applicationChanged: reason = "读取选区时前台应用已切换"
        case .timedOut: reason = "读取选区超时"
        case .noReadableText: reason = "选区没有可读文字"
        case .failed: reason = "无法读取选区"
        default: return
        }
        save(surface: .selectionTranslate, stage: "selection", category: category, reason: reason)
    }

    func capture(_ error: Error) {
        guard let category = FailureEvent.localCategory(error) else { return }
        save(surface: .screenshotOCRTranslate, stage: "capture", category: category,
             reason: (error as? ScreenCaptureService.CaptureError)?.errorDescription ?? "系统截图失败")
    }

    func recognition() {
        save(surface: .screenshotOCRTranslate, stage: "recognition", category: "ocr", reason: recognitionReason)
    }

    func invalidScreenshotDraft(_ text: String, target: TargetLanguage?) {
        save(surface: .screenshotOCRTranslate, stage: "translation", target: target, category: "parse",
             reason: "修改的原文为空或排版结构无法对应，未送译", source: text)
    }

    func translation(_ error: Error, id: UUID, surface: FailureEvent.Surface, target: TargetLanguage?) {
        guard var category = FailureEvent.localCategory(error) else { return }
        // Only use fixed descriptions. Provider messages can include credentials or context.
        var detail: String?
        if let timeout = error as? TranslationTimeoutError {
            detail = ServiceErrorMessage.timeout(timeout, operation: "翻译")
        } else if let failure = error as? TranslationError {
            var trial: String?
            switch failure {
            case .http(let code, let body):
                detail = ServiceErrorMessage.http(code: code, body: body)
                trial = ServiceErrorMessage.trialMessage(body)
            case .service(let message):
                trial = message
            case .qualityFailures(let failures):
                if !failures.isEmpty { detail = Set(failures.map(\.explanation)).sorted().joined(separator: "、") }
            case .parse where category == "length": detail = "译文被模型长度限制截断"
            default: break
            }
            if trial?.contains("今日免费额度已用完") == true { category = "quota" }
            if trial?.contains("免费翻译正在进行") == true { category = "rate_limit" }
        } else if let stage = (error as? ScreenshotSettledFailure)?.stage ?? (error as? ScreenshotUnconfirmedFailure)?.stage {
            detail = "截图译文校验失败（\(stage.rawValue)）"
        } else if (error as NSError).domain == NSURLErrorDomain {
            detail = ServiceErrorMessage.network(error as NSError)
        }
        let reasons = [
            "quality": "译文未通过质量检查", "length": "原文或请求长度超限", "quota": "翻译额度不足",
            "rate_limit": "请求频率或并发超限", "network": "网络连接失败", "timeout": "翻译超时",
            "config": "翻译配置缺失或无效", "permission": "无访问权限", "auth": "身份验证失败",
            "empty_input": "原文为空", "empty_output": "译文为空", "invariant": "译文数量与原文不一致",
            "parse": "返回格式错误或结果不完整", "invite": "体验授权不可用", "unavailable": "翻译服务不可用"
        ]
        save(id: id, surface: surface, stage: "translation", target: target, category: category,
             reason: detail ?? reasons[category] ?? "翻译失败，原因未知")
    }

    private func save(id: UUID = UUID(), surface: FailureEvent.Surface, stage: String,
                      target: TargetLanguage? = nil, category: String, reason: String, source: String? = nil) {
        guard lastID != id else { return }
        lastID = id
        let record = LocalFailureRecord(schemaVersion: 1, caseID: caseID, id: id, occurredAt: Date(),
            surface: surface.rawValue, stage: stage, original: source ?? original, target: target?.rawValue,
            category: category, reason: reason, hasScreenshot: false)
        store.enqueue(record, screenshot: image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
    }
}
#endif
