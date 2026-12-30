import Combine
import Foundation

/// Sparkle orders releases by the numeric build. Two builds can share a display version.
struct UpdateVersion: Equatable, Sendable {
    let number: String
    let build: Int

    init?(number: String?, build: String?) {
        guard let number, !number.isEmpty, number.count <= 40,
              number.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber }
              }),
              let build, build.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(build), value > 0 else { return nil }
        self.number = number
        self.build = value
    }

    static let installed = UpdateVersion(
        number: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    )

    func display(in language: InterfaceLanguageStore) -> String {
        language.format("%@（构建 %@）", number, String(build))
    }
}

/// Read only the version metadata. Never pass an enclosure or URL from here to the installer.
enum UpdateVersionFeed {
    private static let namespace = "http://www.andymatuschak.org/xml-namespaces/sparkle"
    private static let maximumBytes = 1_048_576

    static func latest(in data: Data) throws -> UpdateVersion {
        guard data.count <= maximumBytes, let xml = String(data: data, encoding: .utf8),
              !xml.contains("<!DOCTYPE") else { throw URLError(.cannotParseResponse) }
        let document = try XMLDocument(xmlString: xml, options: .nodeLoadExternalEntitiesNever)
        guard let root = document.rootElement(), root.name == "rss",
              let channel = root.elements(forName: "channel").first else { throw URLError(.cannotParseResponse) }

        var latest: UpdateVersion?
        for item in channel.elements(forName: "item") {
            func field(_ name: String) -> String? {
                item.elements(forLocalName: name, uri: namespace).first?.stringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard (field("channel") ?? "").isEmpty else { continue }
            guard let enclosure = item.elements(forName: "enclosure").first else {
                throw URLError(.cannotParseResponse)
            }
            if let os = enclosure.attribute(forLocalName: "os", uri: namespace)?.stringValue, os != "macos" { continue }
            guard let version = UpdateVersion(number: field("shortVersionString"), build: field("version")) else {
                throw URLError(.cannotParseResponse)
            }
            if version.build > (latest?.build ?? 0) { latest = version }
        }
        guard let latest else { throw URLError(.cannotParseResponse) }
        return latest
    }

    static func fetch(_ url: URL) async throws -> UpdateVersion {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 12
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme == "https", http.expectedContentLength <= maximumBytes else {
            throw URLError(.badServerResponse)
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return try latest(in: data)
    }
}

@MainActor
final class UpdateVersionModel: ObservableObject {
    static let shared = UpdateVersionModel()

    enum Status: Equatable {
        case checking, current, different(UpdateVersion), failed, unavailable
    }

    let installed: UpdateVersion?
    let policy: UpdatePolicy.Decision
    @Published private(set) var status: Status = .checking
    private var check: Task<Void, Never>?
    private let fetch: (URL) async throws -> UpdateVersion

    init(installed: UpdateVersion? = .installed, policy: UpdatePolicy.Decision = UpdatePolicy.current,
         fetch: @escaping (URL) async throws -> UpdateVersion = UpdateVersionFeed.fetch) {
        self.installed = installed
        self.policy = policy
        self.fetch = fetch
        if policy.versionInfoURL == nil { status = .unavailable }
    }

    @discardableResult
    func refresh() -> Task<Void, Never>? {
        guard check == nil, let url = policy.versionInfoURL else { return check }
        status = .checking
        check = Task { [weak self, fetch] in
            let latest = try? await fetch(url)
            guard !Task.isCancelled else { return }
            self?.check = nil
            self?.receive(latest)
        }
        return check
    }

    /// A manual Sparkle check may finish before the settings request.
    func receive(_ latest: UpdateVersion?) {
        check?.cancel()
        check = nil
        guard let latest else { status = .failed; return }
        status = installed == latest ? .current : .different(latest)
    }
}
