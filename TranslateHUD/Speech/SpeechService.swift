import Foundation

enum SpeechServiceError: Error {
    case signIn, unavailable, throttled, network

    var message: String {
        switch self {
        case .signIn: return "请先登录，再使用在线朗读。"
        case .unavailable: return "朗读服务暂不可用，请稍后再试。"
        case .throttled: return "朗读请求过于频繁，请稍后再试。"
        case .network: return "朗读失败，请检查网络连接后再试。"
        }
    }
}

protocol SpeechStreaming {
    func stream(_ request: MOSSSpeechRequest,
                receive: @escaping @MainActor (Data) async throws -> Void) async throws
}

struct SpeechService: SpeechStreaming {
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private let endpoint: URL
    private let token: @MainActor () async throws -> String

    // No contact with a server, including credential refresh, until an explicit play action.
    @MainActor static func configured() throws -> Self {
        #if DEBUG || TRANSLATEHUD_OFFLINE_TEST_HOST
        if let local = ProcessInfo.processInfo.environment["TRANSLATEHUD_LOCAL_SPEECH_TOKEN"] {
            return try localRelay(token: local)
        }
        #endif
        // A release must explicitly opt in to the dedicated, authenticated speech service.
        // Never use a translation provider URL or a user-entered proxy for speech.
        guard let value = Bundle.main.object(forInfoDictionaryKey: "SpeechServiceURL") as? String,
              let endpoint = URL(string: value), endpoint.scheme == "https",
              endpoint.host != nil, endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil, endpoint.path == "/v1/audio/speech"
        else { throw SpeechServiceError.unavailable }
        let account = TrialAccountStore.shared
        let generation = account.sessionGeneration
        return Self(endpoint: endpoint) {
            guard account.isLoggedIn else { throw SpeechServiceError.signIn }
            guard account.sessionGeneration == generation else { throw CancellationError() }
            let auth = try await TrialActor.accessToken()
            guard auth.generation == generation else { throw CancellationError() }
            return auth.token
        }
    }

    #if DEBUG || TRANSLATEHUD_OFFLINE_TEST_HOST
    static func localRelay(token: String, port: UInt16 = 18786) throws -> Self {
        guard port > 0, token.range(of: #"^[A-Za-z0-9_-]{32,128}\z"#, options: .regularExpression) != nil,
              let url = URL(string: "http://127.0.0.1:\(port)/v1/audio/speech")
        else { throw SpeechServiceError.unavailable }
        return Self(endpoint: url) { token }
    }
    #endif

    static func validate(_ response: HTTPURLResponse) throws {
        switch response.statusCode {
        case 401, 403: throw SpeechServiceError.signIn
        case 429: throw SpeechServiceError.throttled
        case 200: break
        default: throw SpeechServiceError.unavailable
        }
        guard response.mimeType == "audio/pcm",
              response.value(forHTTPHeaderField: "X-PCM-Sample-Rate") == "48000",
              response.value(forHTTPHeaderField: "X-PCM-Channels") == "2",
              response.value(forHTTPHeaderField: "X-PCM-Format")?.lowercased() == "s16le"
        else { throw SpeechServiceError.unavailable }
    }

    func stream(_ request: MOSSSpeechRequest,
                receive: @escaping @MainActor (Data) async throws -> Void) async throws {
        try Task.checkCancellation()
        let bearer = try await token()
        var http = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        http.httpMethod = "POST"
        http.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        http.setValue("application/json", forHTTPHeaderField: "Content-Type")
        http.setValue("audio/pcm", forHTTPHeaderField: "Accept")
        http.httpBody = try JSONEncoder().encode(request)
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let (bytes, response) = try await session.bytes(for: http)
            guard let status = response as? HTTPURLResponse else { throw SpeechServiceError.unavailable }
            try Self.validate(status)
            // Batch away from the main actor; never dispatch individual bytes to SwiftUI.
            var block = Data()
            let blockSize = 7_680
            block.reserveCapacity(blockSize)
            var byteCount = 0
            for try await byte in bytes {
                block.append(byte)
                if block.count == blockSize {
                    try Task.checkCancellation()
                    try await receive(block)
                    byteCount += block.count
                    block.removeAll(keepingCapacity: true)
                }
            }
            try Task.checkCancellation()
            byteCount += block.count
            guard byteCount > 0, byteCount.isMultiple(of: 4) else { throw SpeechServiceError.unavailable }
            if !block.isEmpty { try await receive(block) }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }
}
