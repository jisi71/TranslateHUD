import AVFoundation
import XCTest
@testable import TranslateHUD

@MainActor
final class SpeechPCMPlayerTests: XCTestCase {
    private final class Output: SpeechPCMPlayer.Output {
        var buffers = [AVAudioPCMBuffer]()
        var speed: Float?
        var played: AsyncStream<Void>.Continuation?
        var onSchedule: (() -> Void)?
        var stopped = false

        func schedule(_ audio: AVAudioPCMBuffer, speed: Float, played: AsyncStream<Void>.Continuation) {
            buffers.append(audio)
            self.speed = speed
            self.played = played
            onSchedule?()
        }

        func stop() { stopped = true }
    }

    func testShortTailCombinesSplitStereoFramesAndWaitsForPlayback() async throws {
        let output = Output()
        let player = SpeechPCMPlayer(output: output)
        let queued = expectation(description: "Short final buffer scheduled")
        output.onSchedule = { queued.fulfill() }
        try await player.enqueue(Data([0x00, 0x80, 0xff]), rate: 0.46)
        try await player.enqueue(Data([0x7f, 0x00, 0x40, 0x00, 0xc0]), rate: 0.46)
        let finish = Task { try await player.finish() }
        await fulfillment(of: [queued], timeout: 2)
        defer { player.stop() }
        XCTAssertFalse(output.stopped)
        let buffer = try XCTUnwrap(output.buffers.first)
        XCTAssertEqual(buffer.frameLength, 2)
        XCTAssertEqual(buffer.format.sampleRate, 48_000)
        XCTAssertEqual(buffer.format.channelCount, 2)
        XCTAssertEqual(output.speed, 1)
        let samples = try XCTUnwrap(buffer.floatChannelData)
        XCTAssertEqual(samples[0][0], -1)
        XCTAssertEqual(samples[1][0], 32767.0 / 32768.0)
        XCTAssertEqual(samples[0][1], 0.5)
        XCTAssertEqual(samples[1][1], -0.5)
        output.played?.yield(())
        try await finish.value
        XCTAssertTrue(output.stopped)
    }

    func testStopInterruptsProducerWhenQueueIsFull() async throws {
        let output = Output()
        let player = SpeechPCMPlayer(output: output)
        let full = expectation(description: "One second of data reached the player")
        output.onSchedule = { [weak output] in
            if output?.buffers.count == 25 { full.fulfill() }
        }
        let producer = Task { try await player.enqueue(Data(count: 2 * 48_000 * 4), rate: 0.55) }
        await fulfillment(of: [full], timeout: 2)
        player.stop()
        do {
            try await producer.value
            XCTFail("Playback queue exceeded one second without applying backpressure")
        } catch is CancellationError {}
        XCTAssertTrue(output.stopped)
        XCTAssertEqual(output.buffers.reduce(0) { $0 + $1.frameLength }, 48_000)
        XCTAssertGreaterThan(try XCTUnwrap(output.speed), 1)
    }

    func testInterruptedDeviceOrCancelledTaskEndsDrainWithoutPlaybackCallback() async throws {
        for cancelled in [false, true] {
            let output = Output()
            let player = SpeechPCMPlayer(output: output)
            let queued = expectation(description: "Playback started")
            output.onSchedule = { queued.fulfill() }
            try await player.enqueue(Data(count: 400), rate: 0.35)
            let finish = Task { try await player.finish() }
            await fulfillment(of: [queued], timeout: 2)
            XCTAssertLessThan(try XCTUnwrap(output.speed), 1)
            if cancelled { finish.cancel() }
            else { output.played?.finish() }
            do {
                try await finish.value
                XCTFail("Incomplete playback must not signal success")
            } catch is CancellationError where cancelled {
            } catch SpeechPCMPlayer.PlaybackError.outputUnavailable where !cancelled {}
            XCTAssertTrue(output.stopped)
        }
    }

    func testEmptyAndTruncatedResponsesFailWithoutRendering() async throws {
        for bytes in [Data(), Data([1, 2, 3, 4, 5])] {
            let output = Output()
            let player = SpeechPCMPlayer(output: output)
            try await player.enqueue(bytes, rate: 0.35)
            do {
                try await player.finish()
                XCTFail("Expected a complete, nonempty stereo stream")
            } catch SpeechPCMPlayer.PlaybackError.invalidAudio {}
            XCTAssertTrue(output.buffers.isEmpty)
            XCTAssertTrue(output.stopped)
        }
    }
}
