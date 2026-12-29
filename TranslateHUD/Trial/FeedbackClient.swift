import AppKit
import Foundation
import CryptoKit
import Combine

enum FeedbackLimits {
    static let maxImages = 4
    static let maxTitle = 80
    static let maxBody = 2000
    /// Decoded JPEG the app will send. The service accepts up to 2 MB.
    static let maxImageBytes = 1_500_000
    static let maxSourceBytes = 20 * 1024 * 1024
    static let maxPixel: CGFloat = 1600
}

enum FeedbackCopy {
    static let success = "已提交，谢谢。"
    static let failed = "提交没有成功，请稍后再试。"
    static let needTitle = "请填写标题。"
    static let needBody = "请填写问题描述。"
    static let titleLong = "标题太长了，请缩短后再提交。"
    static let bodyLong = "描述太长了，请缩短后再提交。"
    static let tooManyImages = "最多添加 4 张图片。"
    static let imageBad = "图片格式无法使用，请换一张。"
    static let imageLarge = "有图片太大了，请换一张小一点的。"
    static let tooLarge = "这次提交太大了，请少传几张图片。"
    static let needLogin = "请先登录后再提交反馈。"
    static let auth = "登录已失效。请重新登录后再提交反馈。"
    static let dailyLimit = "今日反馈次数已达上限。"
    static let badJson = "提交内容无法读取，请稍后再试。"
    static let network = "网络不通，请稍后再试。"
    static let needProxy = "体验服务地址还没有，暂时交不了反馈。"
    static let badImagePick = "没有读到图片，请再选一次。"

    /// Codes match `backend/src/feedbackService.js`. The response sentence is not shown.
    static func message(for code: String?) -> String? {
        switch code?.lowercased() {
        case "feedback_title": return needTitle
        case "feedback_body": return needBody
        case "feedback_title_long": return titleLong
        case "feedback_body_long": return bodyLong
        case "feedback_image_count": return tooManyImages
        case "feedback_image_type": return imageBad
        case "feedback_image_large": return imageLarge
        case "feedback_too_large": return tooLarge
        case "feedback_store": return failed
        case "feedback_login": return needLogin
        case "feedback_auth": return auth
        case "feedback_daily_limit": return dailyLimit
        case "feedback_bad_json": return badJson
        default: return nil
        }
    }
}

struct FeedbackImagePayload: Equatable, Sendable {
    var jpeg: Data
}

struct FeedbackDraft: Equatable, Sendable {
    var title: String
    var body: String
    var appVersion: String
    var deviceId: String
    var images: [FeedbackImagePayload]
}

enum FeedbackValidation: Equatable {
    case ok
    case title
    case body
    case titleLong
    case bodyLong
    case images
}

struct FeedbackClientError: Error, Equatable {
    var message: String
}

enum FeedbackClient {
    static var appVersion: String {
        let short = bundleValue("CFBundleShortVersionString")
        let build = bundleValue("CFBundleVersion")
        if short.isEmpty { return build }
        if build.isEmpty || build == short { return short }
        return "\(short) (\(build))"
    }

    static func endpoint(proxyBase: String) -> URL? {
        guard TranslationRoute.isUsableProxy(proxyBase),
              var components = URLComponents(string: proxyBase.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        while components.path.hasSuffix("/") { components.path.removeLast() }
        components.path += "/trial/feedback"
        return components.url
    }

    static func validate(_ draft: FeedbackDraft) -> FeedbackValidation {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = draft.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { return .title }
        if title.count > FeedbackLimits.maxTitle { return .titleLong }
        if body.isEmpty { return .body }
        if body.count > FeedbackLimits.maxBody { return .bodyLong }
        if draft.images.count > FeedbackLimits.maxImages { return .images }
        return .ok
    }

    static func bodyData(for draft: FeedbackDraft) throws -> Data {
        let payload: [String: Any] = [
            "title": draft.title.trimmingCharacters(in: .whitespacesAndNewlines),
            "body": draft.body.trimmingCharacters(in: .whitespacesAndNewlines),
            "appVersion": draft.appVersion,
            "deviceId": draft.deviceId,
            "images": draft.images.map { image in
                [
                    "contentType": "image/jpeg",
                    "data": image.jpeg.base64EncodedString()
                ]
            }
        ]
        return try JSONSerialization.data(withJSONObject: payload)
    }

    static func submit(
        proxyBase: String,
        accessToken: String?,
        draft: FeedbackDraft,
        session: URLSession = .shared
    ) async throws {
        switch validate(draft) {
        case .ok:
            break
        case .title:
            throw FeedbackClientError(message: FeedbackCopy.needTitle)
        case .body:
            throw FeedbackClientError(message: FeedbackCopy.needBody)
        case .titleLong:
            throw FeedbackClientError(message: FeedbackCopy.titleLong)
        case .bodyLong:
            throw FeedbackClientError(message: FeedbackCopy.bodyLong)
        case .images:
            throw FeedbackClientError(message: FeedbackCopy.tooManyImages)
        }
        guard let accessToken, !accessToken.isEmpty else {
            throw FeedbackClientError(message: FeedbackCopy.needLogin)
        }
        guard let url = endpoint(proxyBase: proxyBase) else {
            throw FeedbackClientError(message: FeedbackCopy.needProxy)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try bodyData(for: draft)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw FeedbackClientError(message: FeedbackCopy.network)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else {
            throw FeedbackClientError(message: failureMessage(data: data))
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["ok"] as? Bool == true else {
            throw FeedbackClientError(message: FeedbackCopy.failed)
        }
    }

    static func failureMessage(data: Data) -> String {
        guard data.count <= 65_536,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = json["error"] as? [String: Any] else {
            return FeedbackCopy.failed
        }
        let code = error["code"] as? String
        return FeedbackCopy.message(for: code) ?? FeedbackCopy.failed
    }

    private static func bundleValue(_ key: String) -> String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: key) as? String) ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.contains("$(") { return "" }
        return trimmed
    }
}

enum FeedbackImagePrep {
    struct Prepared: Equatable {
        var filename: String
        var jpeg: Data
    }

    enum Result: Equatable {
        case image(Prepared)
        case unreadable
        case tooLarge
    }

    static func classify(data: Data, filename: String) -> Result {
        if data.count > FeedbackLimits.maxSourceBytes { return .tooLarge }
        switch encode(data) {
        case .jpeg(let jpeg):
            let name = filename.trimmingCharacters(in: .whitespacesAndNewlines)
            return .image(Prepared(filename: name.isEmpty ? "图片.jpg" : name, jpeg: jpeg))
        case .tooLarge:
            return .tooLarge
        case .unreadable:
            return .unreadable
        }
    }

    private enum Encoded {
        case jpeg(Data)
        case tooLarge
        case unreadable
    }

    private static func encode(_ data: Data) -> Encoded {
        guard let image = NSImage(data: data), image.isValid else { return .unreadable }
        let pixels = pixelSize(of: image)
        guard pixels.width >= 1, pixels.height >= 1 else { return .unreadable }
        var quality: CGFloat = 0.72
        var longestCap = FeedbackLimits.maxPixel
        var last: Data?
        for _ in 0..<4 {
            guard let jpeg = render(image, pixelSize: pixels, longestCap: longestCap, quality: quality) else {
                return .unreadable
            }
            last = jpeg
            if jpeg.count <= FeedbackLimits.maxImageBytes { return .jpeg(jpeg) }
            quality = max(0.35, quality - 0.15)
            longestCap *= 0.7
        }
        if let last, last.count <= FeedbackLimits.maxImageBytes { return .jpeg(last) }
        return last == nil ? .unreadable : .tooLarge
    }

    private static func pixelSize(of image: NSImage) -> CGSize {
        var widest: CGFloat = 0
        var tallest: CGFloat = 0
        for rep in image.representations {
            if rep.pixelsWide > 0, rep.pixelsHigh > 0 {
                widest = max(widest, CGFloat(rep.pixelsWide))
                tallest = max(tallest, CGFloat(rep.pixelsHigh))
            }
        }
        if widest >= 1, tallest >= 1 { return CGSize(width: widest, height: tallest) }
        return image.size
    }

    private static func render(_ image: NSImage, pixelSize: CGSize, longestCap: CGFloat, quality: CGFloat) -> Data? {
        let longest = max(pixelSize.width, pixelSize.height)
        guard longest > 0 else { return nil }
        let scale = min(1, longestCap / longest)
        let width = max(1, Int((pixelSize.width * scale).rounded()))
        let height = max(1, Int((pixelSize.height * scale).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 32
        ) else { return nil }
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        rep.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        image.draw(
            in: NSRect(x: 0, y: 0, width: width, height: height),
            from: NSRect(origin: .zero, size: image.size),
            operation: .sourceOver,
            fraction: 1
        )
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
    }
}

// Quality feedback is separate from generic image feedback. No startup collection,
// provider requests, file reads, persistence, or automatic submission/retry.
struct QualityFeedbackOwner: Equatable, Sendable {
    let accountID: String
    let generation: UUID
}

extension TrialAccountStore {
    var qualityFeedbackOwner: QualityFeedbackOwner? {
        guard isLoggedIn, !userId.isEmpty else { return nil }
        return .init(accountID: userId, generation: sessionGeneration)
    }
}

extension FeedbackImagePrep {
    // Render fresh pixels in memory only when opening the preview. Do not forward
    // source metadata, local filenames or a second capture of the current screen.
    @MainActor
    static func quickJPEG(_ image: NSImage) -> Data? {
        let size = pixelSize(of:image)
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let options: [(CGFloat, CGFloat)] = [(1600,0.82),(1400,0.68),(1152,0.62),(900,0.55),(650,0.52)]
        for (cap, quality) in options {
            if let bytes = render(image,pixelSize:size,longestCap:cap,quality:quality),
               !bytes.isEmpty, bytes.count <= 150 * 1024 {
                return bytes
            }
        }
        return nil
    }
}

struct QualityFeedbackSnapshot: Sendable {
    let resultID: String
    let owner: QualityFeedbackOwner
    let body: Data
    let digest: String
    let requiresQuickSupport: Bool

    static func warningFields(_ warning: TranslationSoftWarning, ownerID: String) -> [String:Any] {
        ["schemaVersion":1, "resultID":warning.resultID.uuidString.lowercased(), "ownerID":ownerID,
         "sourceItems":warning.sourceItems, "providerCandidates":warning.providerCandidates,
         "displaySources":warning.displaySources, "displayCandidates":warning.outputs,
         "target":warning.target.rawValue, "itemFailures":warning.itemFailures.map { $0.map { String(describing:$0) } },
         "additionalFailures":warning.additionalFailures.map { String(describing:$0) },
         "appVersion":warning.appVersion, "origin":warning.origin, "providerModel":warning.providerModel]
    }

    static func warningPreview(_ warning: TranslationSoftWarning, english: Bool) -> String {
        func label(_ zh: String, _ en: String) -> String { english ? en : zh }
        var lines = [label("入口","Source") + " · " + warning.origin,
                     label("模型","Model") + " · " + warning.providerModel]
        for (i, item) in zip(warning.sourceItems, warning.providerCandidates).enumerated() {
            let flags = warning.itemFailures.indices.contains(i) ? warning.itemFailures[i].map { String(describing:$0) } : []
            lines += ["",label("原文","Original") + " \(i+1)", item.0, label("候选译文","Candidate"), item.1,
                      "QC · " + flags.joined(separator:", ")]
        }
        for (i,pair) in zip(warning.displaySources,warning.outputs).enumerated() {
            lines += ["",label("浮窗原文","Displayed source") + " \(i+1)", pair.0, label("浮窗译文","Displayed translation"),pair.1]
        }
        lines.append("QC · " + warning.additionalFailures.map { String(describing:$0) }.joined(separator:", "))
        return lines.joined(separator:"\n")
    }

    init(warning: TranslationSoftWarning, owner: QualityFeedbackOwner) throws {
        try self.init(report: .init(QuickFeedback(warning: warning, owner: owner)),
                      owner: owner, jpeg: nil, comment: "")
    }

    init(report: QuickFeedback.Preview, owner: QualityFeedbackOwner, jpeg: Data?, comment: String) throws {
        guard report.owner == owner, comment.count <= 500, comment.utf8.count <= 8192, !comment.contains("\0"),
              (jpeg == nil || report.screenshot), report.warning?.hasOnlySoftFailures != false else {
            throw QualityFeedbackError.unavailable
        }
        if let warning = report.warning, jpeg == nil, comment.isEmpty {
            // Existing installations keep the old receiver contract.
            try self.init(payload:Self.warningFields(warning,ownerID:owner.accountID),
                          id:warning.resultID,owner:owner,requiresQuickSupport:false)
            return
        }
        var payload: [String:Any] = [
            "schemaVersion":2,"resultID":report.id.uuidString.lowercased(),"ownerID":owner.accountID,
            "origin":report.origin, "content":report.content, "comment":comment, "screenshot":NSNull()
        ]
        if let jpeg {
            guard jpeg.count <= 150 * 1024 else { throw QualityFeedbackError.tooLarge }
            payload["screenshot"] = ["type":"image/jpeg","data":jpeg.base64EncodedString()]
        }
        try self.init(payload:payload,id:report.id,owner:owner,requiresQuickSupport:true)
    }

    private init(payload: [String:Any],id: UUID,owner: QualityFeedbackOwner,requiresQuickSupport: Bool) throws {
        let data = try JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys,.withoutEscapingSlashes])
        guard data.count <= 256 * 1024 else { throw QualityFeedbackError.tooLarge }
        resultID = id.uuidString.lowercased()
        self.owner = owner
        self.requiresQuickSupport = requiresQuickSupport
        body = data
        digest = SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
    }
}

enum QualityFeedbackError: Error { case unavailable, ownerChanged, tooLarge, invalidAck, rejected(Int) }
struct QualityFeedbackCapability: Decodable, Sendable {
    let schemaVersion: Int
    let enabled: Bool
    let ownerID: String
    let maxBytes: Int
    let hourlyLimit: Int
    let retentionDays: Int
    let contentTrust: String
    var quickFeedback: Bool? = nil
}
private struct QualityFeedbackAck: Decodable {
    let schemaVersion: Int
    let resultID: String
    let snapshotSHA256: String
    let ownerID: String
    let status: String
    let expiresAt: Double
}
protocol QualityFeedbackTransport: Sendable {
    func capability(token: String) async throws -> QualityFeedbackCapability
    func submit(_ snapshot: QualityFeedbackSnapshot, token: String) async throws
}
private final class QualityFeedbackNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
struct QualityFeedbackHTTPClient: QualityFeedbackTransport {
    let proxyBase: String
    let session: URLSession
    init(proxyBase: String = TrialConfig.plistProxy, session: URLSession? = nil) {
        self.proxyBase = proxyBase
        self.session = session ?? URLSession(configuration: .ephemeral, delegate: QualityFeedbackNoRedirect(), delegateQueue: nil)
    }
    private func endpoint(capability: Bool) throws -> URL {
        guard var url = URLComponents(string: proxyBase), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { throw QualityFeedbackError.unavailable }
        while url.path.hasSuffix("/") { url.path.removeLast() }
        url.path += "/trial/quality-feedback" + (capability ? "/capability" : "")
        guard let result = url.url else { throw QualityFeedbackError.unavailable }
        return result
    }
    private func request(token: String, capability: Bool) throws -> URLRequest {
        guard !token.isEmpty else { throw QualityFeedbackError.unavailable }
        var request = URLRequest(url: try endpoint(capability: capability), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = capability ? "GET" : "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }
    func capability(token: String) async throws -> QualityFeedbackCapability {
        let request = try request(token: token, capability: true)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == request.url, data.count <= 4096,
              let value = try? JSONDecoder().decode(QualityFeedbackCapability.self, from: data),
              value.schemaVersion == 1, value.enabled, value.maxBytes > 0, value.maxBytes <= 256 * 1024,
              (1...100).contains(value.hourlyLimit), (1...90).contains(value.retentionDays),
              value.contentTrust == "authenticated-submitter" else { throw QualityFeedbackError.unavailable }
        return value
    }
    func submit(_ snapshot: QualityFeedbackSnapshot, token: String) async throws {
        var request = try request(token: token, capability: false)
        request.httpBody = snapshot.body
        request.setValue(snapshot.digest, forHTTPHeaderField: "X-Feedback-Snapshot")
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, http.url == request.url,
           [400, 401, 403, 409, 413, 429].contains(http.statusCode) {
            throw QualityFeedbackError.rejected(http.statusCode)
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == request.url, data.count <= 4096,
              let ack = try? JSONDecoder().decode(QualityFeedbackAck.self, from: data),
              ack.schemaVersion == 1, ack.status == "submitted", ack.resultID == snapshot.resultID,
              ack.snapshotSHA256 == snapshot.digest, ack.ownerID == snapshot.owner.accountID,
              ack.expiresAt > Date().timeIntervalSince1970 * 1000 else { throw QualityFeedbackError.invalidAck }
    }
}

/// Public builds offer quick reports only to accounts enabled by the receiver.
/// Internal builds can preview the UI offline. Submission is always authorized
/// again against the live session and capability, irrespective of this cache.
@MainActor
final class FeedbackAvailability: ObservableObject {
    #if TRANSLATEHUD_DISTRIBUTION
    static let shared = FeedbackAvailability(transport: QualityFeedbackHTTPClient())
    #else
    static let shared = FeedbackAvailability(transport: nil)
    #endif

    private let transport: (any QualityFeedbackTransport)?
    @Published private var allowed: QualityFeedbackOwner?
    private var checked: QualityFeedbackOwner?
    private var deadline = Date.distantPast
    private var task: Task<Void, Never>?

    init(transport: (any QualityFeedbackTransport)?) { self.transport = transport }

    func refresh(owner: QualityFeedbackOwner?, token: () -> String?) {
        guard let transport else { return }
        if let owner, checked == owner, Date() < deadline { return }
        task?.cancel()
        checked = nil
        allowed = nil
        guard let owner, let access = token(), !access.isEmpty else { return }
        checked = owner
        deadline = Date().addingTimeInterval(30)
        task = Task { [weak self] in
            guard let cap = try? await transport.capability(token: access),
                  !Task.isCancelled, let self, self.checked == owner,
                  cap.schemaVersion == 1, cap.ownerID == owner.accountID else { return }
            deadline = Date().addingTimeInterval(600)
            if cap.enabled && cap.quickFeedback == true { allowed = owner }
        }
    }

    enum Entry { case quick, legacy, hidden }
    func entry(for result: QuickFeedback, current: QualityFeedbackOwner?) -> Entry {
        if transport == nil { return .quick }
        guard let current, current == result.owner else { return .hidden }
        if allowed == current { return .quick }
        return result.warning == nil ? .hidden : .legacy
    }
}

@MainActor
final class QualityFeedbackPreview: ObservableObject, Identifiable {
    enum Phase: Equatable { case preview, capabilityUnavailable, adjust, ready, submitting, submitted, failed }
    let report: QuickFeedback.Preview
    let id: UUID
    private let jpeg: Data?
    let hasScreenshot: Bool
    @Published private(set) var includesScreenshot: Bool
    @Published private(set) var comment = ""
    @Published private(set) var snapshot: QualityFeedbackSnapshot?
    @Published private(set) var phase: Phase = .preview
    @Published private(set) var message = ""
    private let currentOwner: @MainActor () -> QualityFeedbackOwner?
    private let token: @MainActor () async throws -> String
    private let transport: any QualityFeedbackTransport
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var capability: QualityFeedbackCapability?
    private var invalidated = false
    private var english: Bool { InterfaceLanguageStore.shared.locale.language.languageCode?.identifier == "en" }
    private func copy(_ zh: String, _ en: String) -> String { english ? en : zh }

    convenience init(warning: TranslationSoftWarning, owner: QualityFeedbackOwner?,
         transport: any QualityFeedbackTransport = QualityFeedbackHTTPClient(),
         currentOwner: @escaping @MainActor () -> QualityFeedbackOwner? = { TrialAccountStore.shared.qualityFeedbackOwner },
         token: @escaping @MainActor () async throws -> String = { try await TrialAccountStore.shared.validAccessToken() }) {
        let report = QuickFeedback(warning: warning, owner: owner)
        self.init(report:report, image:nil, transport:transport, currentOwner:currentOwner, token:token)
    }

    init(report: QuickFeedback, image: NSImage?,
         transport: any QualityFeedbackTransport = QualityFeedbackHTTPClient(),
         currentOwner: @escaping @MainActor () -> QualityFeedbackOwner? = { TrialAccountStore.shared.qualityFeedbackOwner },
         token: @escaping @MainActor () async throws -> String = { try await TrialAccountStore.shared.validAccessToken() }) {
        self.id = report.id
        self.report = QuickFeedback.Preview(report)
        self.currentOwner = currentOwner
        self.token = token
        self.transport = transport
        hasScreenshot = report.screenshot && image != nil
        includesScreenshot = report.screenshot && image != nil
        jpeg = report.screenshot ? image.flatMap(FeedbackImagePrep.quickJPEG) : nil
        refresh()
    }

    var canChange: Bool { !invalidated && (phase == .preview || phase == .ready || phase == .adjust) }
    var previewText: String {
        // The precise immutable request content, not a reread of the current editor.
        var details = report.details(english: english)
        details += "\n\n" + copy("上传原始当次快照，不含后续编辑。","This captures the original request, excluding later edits.")
        if let days = capability?.retentionDays {
            details += copy("保留 \(days) 天。", " Kept for \(days) days.")
        }
        return details
    }

    func setScreenshot(_ included: Bool) {
        guard hasScreenshot, canChange else { return }
        includesScreenshot = included
        refresh()
    }
    func setComment(_ comment: String) {
        guard canChange else { return }
        self.comment = String(comment.replacingOccurrences(of:"\0", with:"").prefix(500))
        refresh()
    }

    private func refresh() {
        snapshot = nil
        if let owner = report.owner, !includesScreenshot || jpeg != nil {
            snapshot = try? QualityFeedbackSnapshot(report:report, owner:owner,
                jpeg:includesScreenshot ? jpeg : nil, comment:comment.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard let cap = capability else { return }
        guard let snapshot, snapshot.body.count <= cap.maxBytes else {
            phase = .adjust
            message = includesScreenshot
                ? copy("截图无法编码或反馈过大。请取消附图后再检查。","Cannot attach the screenshot. Deselect it to check again.")
                : copy("本次反馈过大或格式不支持，未上传。","The report is too large or unsupported. Nothing was sent.")
            return
        }
        guard !snapshot.requiresQuickSupport || cap.quickFeedback == true else {
            phase = .adjust
            message = report.warning != nil
                ? copy("请取消附图后提交漏译反馈。","Deselect the screenshot to report omissions.")
                : copy("服务暂未支持快捷反馈，未上传任何内容。","Quick feedback is unavailable. Nothing was sent.")
            return
        }
        phase = .ready
        message = copy("确认后上传，反馈内容保留 \(cap.retentionDays) 天。",
                       "Only sent after confirmation. Feedback is kept for \(cap.retentionDays) days.")
    }

    func open() {
        guard !invalidated, phase == .preview, task == nil else { return }
        guard let owner = report.owner, currentOwner() == owner else {
            phase = .capabilityUnavailable
            message = copy("请登录后重新翻译再反馈。","Sign in and translate again to send feedback.")
            return
        }
        let run = generation
        message = copy("正在检查服务，仅核对提交权限…","Checking permissions without sending content…")
        task = Task { [weak self] in
            guard let self else { return }
            defer { if generation == run { task = nil } }
            do {
                let access = try await token()
                guard generation == run, currentOwner() == owner, !Task.isCancelled else { return invalidate() }
                let cap = try await transport.capability(token:access)
                guard generation == run, currentOwner() == owner, !Task.isCancelled else { return invalidate() }
                guard cap.schemaVersion == 1, cap.enabled, cap.contentTrust == "authenticated-submitter",
                      cap.ownerID == owner.accountID, cap.maxBytes > 0, cap.maxBytes <= 256 * 1024,
                      (1...100).contains(cap.hourlyLimit), (1...90).contains(cap.retentionDays)
                else { throw QualityFeedbackError.unavailable }
                capability = cap
                refresh()
            } catch {
                guard generation == run, !Task.isCancelled else { return }
                phase = .capabilityUnavailable
                message = copy("反馈服务不可用，未上传正文或截图。","Feedback is unavailable. No text or screenshot was sent.")
            }
        }
    }

    // On a missed acknowledgement, a user-initiated retry reuses the exact bytes.
    func confirm() {
        guard !invalidated, phase == .ready || phase == .failed, let snapshot, let cap = capability,
              snapshot.body.count <= cap.maxBytes, currentOwner() == snapshot.owner, task == nil
        else { invalidateIfOwnerChanged(); return }
        phase = .submitting
        message = copy("正在提交…","Sending…")
        let run = generation
        task = Task { [weak self] in
            guard let self else { return }
            defer { if generation == run { task = nil } }
            do {
                let access = try await token()
                guard generation == run, currentOwner() == snapshot.owner, !Task.isCancelled else { return invalidate() }
                try await transport.submit(snapshot, token:access)
                guard generation == run, currentOwner() == snapshot.owner, !Task.isCancelled else { return invalidate() }
                phase = .submitted
                message = copy("已反馈","Feedback sent")
            } catch QualityFeedbackError.rejected(let code) {
                guard generation == run, !Task.isCancelled else { return }
                phase = .capabilityUnavailable
                switch code {
                case 401, 403:
                    message = copy("提交权限已失效，请重新登录后再翻译。", "Sign in and translate again before reporting.")
                case 409:
                    message = copy("该次翻译已提交过不同的反馈，未覆盖原记录。", "Another report already exists for this translation. It was not overwritten.")
                case 429:
                    message = copy("已达到反馈次数上限，请稍后再试。", "Feedback limit reached. Please try later.")
                case 413:
                    phase = includesScreenshot ? .adjust : .capabilityUnavailable
                    message = includesScreenshot
                        ? copy("服务拒收过大的反馈，请取消附图再试。", "The server rejected this size. Deselect the screenshot to try again.")
                        : copy("本次反馈超过服务大小限制。", "This report exceeds the server size limit.")
                default:
                    message = copy("服务未接受这份反馈，请检查版本和内容。", "The service rejected this report. Check the version and content.")
                }
            } catch {
                guard generation == run, !Task.isCancelled else { return }
                phase = .failed
                message = copy("提交结果未确认。只会在你重试时发送同一份内容。","Delivery unconfirmed. A manual retry sends the same report.")
            }
        }
    }
    func invalidateIfOwnerChanged() {
        if currentOwner() != report.owner { invalidate() }
    }
    func invalidate() {
        invalidated = true
        generation = UUID()
        task?.cancel()
        task = nil
        guard phase != .submitted else { return }
        phase = .capabilityUnavailable
        message = copy("预览已关闭或登录状态已变化，已停止提交。","Preview closed or account changed. Submission stopped.")
    }
}
