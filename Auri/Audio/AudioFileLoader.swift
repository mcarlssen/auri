import AVFoundation
import Foundation

enum AudioFileLoaderError: Error, LocalizedError {
    case noChannels
    case bufferAllocationFailed
    case noFloatData

    var errorDescription: String? {
        switch self {
        case .noChannels: return "Audio file has no channels."
        case .bufferAllocationFailed: return "Could not allocate PCM buffer."
        case .noFloatData: return "Could not read float channel data."
        }
    }
}

enum AudioFileLoader {
    static let modelSampleRate = BirdNetCoreMLRecognizer.modelSampleRate
    static let windowSamples = BirdNetCoreMLRecognizer.windowSamples

    static func offsetSeconds(forWindowIndex index: Int, hopSamples: Int) -> Double {
        Double(index * hopSamples) / Double(modelSampleRate)
    }
}

/// Reads an audio file as overlapping 3-second windows of 32 kHz mono Float32 PCM.
///
/// Decodes about a second at a time, so memory use doesn't depend on the length of
/// the recording. (Decoding everything first took gigabytes for a 90-minute file.)
actor AudioFileWindowReader {
    private let file: AVAudioFile
    private let converter: AVAudioConverter
    private let input: AVAudioPCMBuffer
    private let output: AVAudioPCMBuffer
    private let hopSamples: Int
    private var accumulator: WindowAccumulator
    private var samplesDecoded = 0
    private var windowsReturned = 0
    private var reachedEnd = false

    init(url: URL, hopSamples: Int) throws {
        file = try AVAudioFile(forReading: url)
        let sourceFormat = file.processingFormat
        guard sourceFormat.channelCount >= 1 else { throw AudioFileLoaderError.noChannels }

        // AVAudioConverter does anti-aliased rate conversion (a naive linear resample
        // would fold high-frequency energy into the analyzed band) and the downmix.
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(AudioFileLoader.modelSampleRate),
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw AudioFileLoaderError.noFloatData
        }
        guard let input = AVAudioPCMBuffer(
            pcmFormat: sourceFormat,
            frameCapacity: AVAudioFrameCount(max(1, sourceFormat.sampleRate))
        ), let output = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: AVAudioFrameCount(AudioFileLoader.modelSampleRate)
        ) else {
            throw AudioFileLoaderError.bufferAllocationFailed
        }
        self.converter = converter
        self.input = input
        self.output = output
        self.hopSamples = max(1, min(hopSamples, AudioFileLoader.windowSamples))
        accumulator = WindowAccumulator(
            windowSampleCount: AudioFileLoader.windowSamples,
            hopByteCount: self.hopSamples * MemoryLayout<Float>.size
        )
    }

    /// Fraction of the file decoded so far, 0…1.
    var progress: Double {
        file.length > 0 ? min(1, Double(file.framePosition) / Double(file.length)) : 1
    }

    /// The next window, or nil at the end. The last one is zero-padded if needed.
    func nextWindow() throws -> Data? {
        while true {
            if let window = accumulator.nextWindow() {
                windowsReturned += 1
                return window
            }
            if reachedEnd { return paddedLastWindow() }
            try autoreleasepool { try decodeMore() }
        }
    }

    /// Audio after the end of the last full window, or nil if every sample has
    /// already been in one.
    private func paddedLastWindow() -> Data? {
        let windowSamples = AudioFileLoader.windowSamples
        let samplesCovered = windowsReturned == 0 ? 0 : (windowsReturned - 1) * hopSamples + windowSamples
        guard samplesDecoded > samplesCovered else { return nil }
        let samplesBuffered = samplesDecoded - windowsReturned * hopSamples
        accumulator.append(Data(count: (windowSamples - samplesBuffered) * MemoryLayout<Float>.size))
        windowsReturned += 1
        return accumulator.nextWindow()
    }

    private func decodeMore() throws {
        var readError: Error?
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { [file, input] _, inputStatus in
            do {
                if file.framePosition < file.length {
                    try file.read(into: input)
                    if input.frameLength > 0 {
                        inputStatus.pointee = .haveData
                        return input
                    }
                }
            } catch {
                readError = error
            }
            inputStatus.pointee = .endOfStream
            return nil
        }
        if let readError { throw readError }
        guard status != .error, let samples = output.floatChannelData?[0] else {
            throw (conversionError as Error?) ?? AudioFileLoaderError.noFloatData
        }

        let count = Int(output.frameLength)
        accumulator.append(Data(bytes: samples, count: count * MemoryLayout<Float>.size))
        samplesDecoded += count
        reachedEnd = status == .endOfStream || count == 0
    }
}
