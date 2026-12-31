import Combine
import Foundation

@MainActor
protocol SpeechAudioPlaying: AnyObject {
    func enqueue(_ pcm: Data, rate: Double) async throws
    func finish() async throws
    func stop()
}

@MainActor
final class SpeechController: ObservableObject {
    @Published private(set) var speakingID: String?
    @Published private(set) var loadingID: String?

    // Panels and Settings own their own controllers. Only the current owner can stop its audio.
    private static weak var current: SpeechController?
    private var playback: Task<Void, Never>?
    private var player: SpeechAudioPlaying?
    private var generation = UUID()
    private let makeService: @MainActor () throws -> SpeechStreaming
    private let makePlayer: @MainActor () -> SpeechAudioPlaying
    private let report: (String) -> Void

    init(makeService: @escaping @MainActor () throws -> SpeechStreaming = { try SpeechService.configured() },
         makePlayer: @escaping @MainActor () -> SpeechAudioPlaying = { SpeechPCMPlayer() },
         report: @escaping (String) -> Void = { ToastCenter.shared.show(title: "朗读", message: $0) }) {
        self.makeService = makeService
        self.makePlayer = makePlayer
        self.report = report
    }

    func preview(_ language: MOSSSpeechLanguage) {
        play(language.sample, id: "settings." + language.rawValue, preview: language)
    }

    func toggle(text: String, id: String) {
        play(text, id: id, preview: nil)
    }

    private func play(_ text: String, id: String, preview: MOSSSpeechLanguage?) {
        if speakingID == id { stop(); return }
        let snapshot = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snapshot.isEmpty else { return }
        Self.current?.stop()
        let settings = SettingsStore.shared
        let rate = settings.speechRate
        let requests: [MOSSSpeechRequest]
        let service: SpeechStreaming
        do {
            requests = try MOSSSpeechRequest.parts(snapshot, chinese: settings.chineseVoiceIdentifier,
                                                   english: settings.englishVoiceIdentifier, preview: preview)
            service = try makeService()
        } catch {
            report((error as? SpeechServiceError ?? .unavailable).message)
            return
        }

        Self.current = self
        let run = UUID()
        generation = run
        speakingID = id
        loadingID = id
        let output = makePlayer()
        player = output
        playback = Task { [weak self] in
            defer { if self?.generation == run { self?.stop() } }
            do {
                for request in requests {
                    try Task.checkCancellation()
                    guard self?.generation == run else { throw CancellationError() }
                    try await service.stream(request) { [weak self] data in
                        guard let self, self.generation == run else { throw CancellationError() }
                        try Task.checkCancellation()
                        try await output.enqueue(data, rate: rate)
                        if self.generation == run, self.loadingID != nil { self.loadingID = nil }
                    }
                }
                try await output.finish()
            } catch {
                guard !Task.isCancelled, !(error is CancellationError), self?.generation == run else { return }
                self?.report((error as? SpeechServiceError ?? .network).message)
            }
        }
    }

    func stop() {
        guard speakingID != nil else { return }
        generation = UUID()
        if Self.current === self { Self.current = nil }
        playback?.cancel()
        playback = nil
        player?.stop()
        player = nil
        speakingID = nil
        loadingID = nil
    }
}
