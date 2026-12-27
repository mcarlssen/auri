import AVFoundation
import XCTest
@testable import AuriCore

final class AudioFileLoaderTests: XCTestCase {

    // MARK: - AudioFileWindowReader

    private let window = AudioFileLoader.windowSamples

    /// Writes `samples` as Float32 WAV, then reads every window back.
    private func windows(
        from samples: [Float],
        sampleRate: Double = Double(AudioFileLoader.modelSampleRate),
        channels: AVAudioChannelCount = 1,
        hopSamples: Int = AudioFileLoader.windowSamples
    ) async throws -> [[Float]] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels))
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            guard !samples.isEmpty else { return }
            let buffer = try XCTUnwrap(
                AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
            )
            buffer.frameLength = buffer.frameCapacity
            for channel in 0..<Int(channels) {
                samples.withUnsafeBufferPointer {
                    buffer.floatChannelData![channel].update(from: $0.baseAddress!, count: samples.count)
                }
            }
            try file.write(from: buffer)
        }

        let reader = try AudioFileWindowReader(url: url, hopSamples: hopSamples)
        var result: [[Float]] = []
        while let data = try await reader.nextWindow() {
            result.append(data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) })
        }
        let progress = await reader.progress
        XCTAssertEqual(progress, 1)
        return result
    }

    /// Distinct values that Float32 holds exactly, inside ±1.
    private func ramp(_ count: Int) -> [Float] {
        (0..<count).map { Float($0) / 1_048_576 }
    }

    func testWindowsEmptyInputReturnsNoWindows() async throws {
        let result = try await windows(from: [])
        XCTAssertEqual(result, [])
    }

    func testWindowsFewerThanWindowSamplesZeroPadsWithPrefixIntact() async throws {
        let samples: [Float] = [0.1, 0.2, 0.3]
        let result = try await windows(from: samples)

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first, samples + [Float](repeating: 0, count: window - 3))
    }

    func testWindowsExactWindowSizeReturnsSingleUnpaddedWindow() async throws {
        let samples = ramp(window)
        for hop in [window, window / 2] {
            let result = try await windows(from: samples, hopSamples: hop)
            XCTAssertEqual(result, [samples])
        }
    }

    func testWindowsOneExtraSampleWithFullHopProducesTwoWindowsSecondZeroPadded() async throws {
        let samples = ramp(window + 1)
        let result = try await windows(from: samples)

        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.first, Array(samples.prefix(window)))
        XCTAssertEqual(result.last, [samples[window]] + [Float](repeating: 0, count: window - 1))
    }

    func testWindowsOverlapWithHalfHopProducesThreeWindows() async throws {
        let samples = ramp(window * 2)
        let result = try await windows(from: samples, hopSamples: window / 2)

        XCTAssertEqual(result.count, 3)
        for (index, start) in [0, window / 2, window].enumerated() where index < result.count {
            XCTAssertEqual(result[index], Array(samples[start..<start + window]))
        }
    }

    /// 10 s of 44.1 kHz stereo: 32 kHz mono output, same length and same level.
    func testResamplesAndDownmixes() async throws {
        let samples = (0..<441_000).map { 0.5 * sinf(2 * .pi * 1_000 * Float($0) / 44_100) }
        let result = try await windows(from: samples, sampleRate: 44_100, channels: 2)

        // 320,000 samples is 3 full windows and a padded one.
        XCTAssertEqual(result.count, 4)
        let middle = try XCTUnwrap(result.dropFirst().first)
        XCTAssertEqual(try XCTUnwrap(middle.max()), 0.5, accuracy: 0.02)
        let crossings = zip(middle, middle.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        XCTAssertEqual(crossings, 3_000, accuracy: 2, "1 kHz for 3 s")
    }

    // MARK: - offsetSeconds(forWindowIndex:hopSamples:)

    func testOffsetSecondsComputesFromIndexTimesHopOverSampleRate() {
        XCTAssertEqual(
            AudioFileLoader.offsetSeconds(forWindowIndex: 3, hopSamples: 48_000),
            4.5,
            accuracy: 1e-9
        )
    }
}
