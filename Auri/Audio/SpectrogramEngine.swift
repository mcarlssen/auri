import Accelerate
import CoreGraphics
import Foundation

struct SpectrogramConfiguration: Equatable {
    let sampleRate: Int
    let fftSize: Int
    let hopSize: Int
    let historySeconds: Float
    let minFrequency: Float
    let maxFrequency: Float
    let frequencyScale: SpectrogramFrequencyScale

    init(
        sampleRate: Int = BirdNetCoreMLRecognizer.modelSampleRate,
        fftSize: Int,
        hopSize: Int,
        historySeconds: Float = 5,
        minFrequency: Float,
        maxFrequency: Float,
        frequencyScale: SpectrogramFrequencyScale
    ) {
        self.sampleRate = sampleRate
        self.fftSize = fftSize
        self.hopSize = hopSize
        self.historySeconds = historySeconds
        self.minFrequency = minFrequency
        self.maxFrequency = maxFrequency
        self.frequencyScale = frequencyScale
    }

    @MainActor
    static func displayMonitor(settings: AppSettings, sampleRate: Int = BirdNetCoreMLRecognizer.modelSampleRate) -> SpectrogramConfiguration {
        SpectrogramConfiguration(
            sampleRate: sampleRate,
            fftSize: SpectrogramEngine.displayFFTSize,
            hopSize: SpectrogramEngine.displayHopSize(sampleRate: sampleRate),
            historySeconds: SpectrogramEngine.historySeconds,
            minFrequency: Float(settings.spectrogramMinFrequency),
            maxFrequency: Float(settings.spectrogramMaxFrequency),
            frequencyScale: settings.spectrogramFrequencyScale
        )
    }

    static let `default` = SpectrogramConfiguration(
        fftSize: SpectrogramEngine.displayFFTSize,
        hopSize: SpectrogramEngine.displayHopSize(),
        minFrequency: 100,
        maxFrequency: 15_000,
        frequencyScale: .mel
    )

    func requiresAnalysisRebuild(comparedTo other: SpectrogramConfiguration?) -> Bool {
        guard let other else { return true }
        return sampleRate != other.sampleRate
            || fftSize != other.fftSize
            || hopSize != other.hopSize
    }
}

/// Fast display-only scrolling spectrogram (BirdNET uses a separate audio path).
final class SpectrogramEngine {
    static let displayFFTSize = 1024
    static let displayWidth = 512
    static let displayHeight = 192
    static let historySeconds: Float = 5

    static func displayHopSize(
        sampleRate: Int = BirdNetCoreMLRecognizer.modelSampleRate,
        historySeconds: Float = historySeconds,
        displayWidth: Int = displayWidth
    ) -> Int {
        max(1, Int((Float(sampleRate) * historySeconds) / Float(displayWidth)))
    }

    struct Snapshot {
        let cgImage: CGImage
        let width: Int
        let height: Int
        let version: UInt64
        let historySeconds: Float
        let minFrequency: Float
        let maxFrequency: Float
        let frequencyScale: SpectrogramFrequencyScale
    }

    private let sampleRate: Int
    private let sampleCount: Int
    private let hopCount: Int
    private let displayWidth: Int
    private let displayHeight: Int
    private let historySeconds: Float
    private var minFrequency: Float
    private var maxFrequency: Float
    private var frequencyScale: SpectrogramFrequencyScale
    private let maxRawBacklogSamples: Int
    private let minDB: Float = -120
    private let maxDB: Float = -20

    private let fftLog2n: vDSP_Length
    private let fftSetup: FFTSetup
    private let hanningWindow: [Float]
    private var fftInput: [Float]
    private var fftReal: [Float]
    private var fftImag: [Float]
    private var powerSpectrum: [Float]

    private var rawAudioData: [Float] = []
    private var rawAudioReadIndex = 0
    /// Display row for each FFT bin, or -1 when it's outside the shown range.
    /// Fixed until the display settings change, so it isn't recomputed per column.
    private var displayRowForBin: [Int] = []
    /// Low rows are narrower than an FFT bin, so some get no bin of their own.
    /// They show the nearest one instead of a black line.
    private var gapRows: [(row: Int, bin: Int)] = []
    private var column: [Float]
    /// Opaque BGRA pixels, one image row per frequency row, highest frequency first
    /// because an image's first row is its top. Columns form a ring:
    /// the next one to overwrite (`columnWriteIndex`) is also the oldest shown.
    private var pixelRing: [UInt32]
    private static let blankPixel = pixel(shade: 0)
    private var columnWriteIndex = 0
    private var columnsFilled = 0
    private var totalColumnsWritten: UInt64 = 0
    private var version: UInt64 = 0
    private let rgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    init(configuration: SpectrogramConfiguration) {
        self.sampleRate = configuration.sampleRate
        self.sampleCount = configuration.fftSize
        self.hopCount = max(1, configuration.hopSize)
        self.displayWidth = Self.displayWidth
        self.displayHeight = Self.displayHeight
        self.historySeconds = configuration.historySeconds
        self.minFrequency = configuration.minFrequency
        self.maxFrequency = configuration.maxFrequency
        self.frequencyScale = configuration.frequencyScale
        self.maxRawBacklogSamples = self.hopCount * self.displayWidth + self.sampleCount

        let log2n = vDSP_Length(log2(Double(sampleCount)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            fatalError("Unsupported FFT length: \(sampleCount)")
        }
        self.fftLog2n = log2n
        self.fftSetup = setup
        self.hanningWindow = vDSP.window(
            ofType: Float.self,
            usingSequence: .hanningDenormalized,
            count: sampleCount,
            isHalfWindow: false
        )
        self.fftInput = [Float](repeating: 0, count: sampleCount)
        self.fftReal = [Float](repeating: 0, count: sampleCount / 2)
        self.fftImag = [Float](repeating: 0, count: sampleCount / 2)
        self.powerSpectrum = [Float](repeating: 0, count: sampleCount / 2)
        self.column = [Float](repeating: 0, count: Self.displayHeight)
        self.pixelRing = [UInt32](
            repeating: Self.blankPixel,
            count: Self.displayWidth * Self.displayHeight
        )
        rebuildDisplayRows()
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    var filledColumnCount: Int {
        columnsFilled
    }

    /// Monotonic count of columns written; used to detect ring-buffer scroll updates after `columnsFilled` caps.
    var columnGeneration: UInt64 {
        totalColumnsWritten
    }

    func resetBuffer() {
        rawAudioData.removeAll(keepingCapacity: true)
        rawAudioReadIndex = 0
        columnWriteIndex = 0
        columnsFilled = 0
        totalColumnsWritten = 0
        for index in pixelRing.indices { pixelRing[index] = Self.blankPixel }
    }

    func discardBacklogIfBehind() {
        let unread = availableRawSamples
        guard unread > maxRawBacklogSamples else { return }
        rawAudioReadIndex += unread - maxRawBacklogSamples
        clampReadIndex()
        compactRawAudioIfNeeded()
    }

    func ingest(samples: [Float]) -> Int {
        guard !samples.isEmpty else { return 0 }
        rawAudioData.append(contentsOf: samples)
        clampReadIndex()
        compactRawAudioIfNeeded()
        discardBacklogIfBehind()

        var columnsWritten = 0
        while availableRawSamples >= sampleCount {
            processFrame(startIndex: rawAudioReadIndex)
            rawAudioReadIndex += hopCount
            clampReadIndex()
            compactRawAudioIfNeeded()
            columnsWritten += 1
        }

        return columnsWritten
    }

    func applyDisplayConfiguration(_ configuration: SpectrogramConfiguration) {
        minFrequency = configuration.minFrequency
        maxFrequency = configuration.maxFrequency
        frequencyScale = configuration.frequencyScale
        rebuildDisplayRows()
    }

    func makeSnapshot() -> Snapshot {
        version &+= 1
        return Snapshot(
            cgImage: makeImage(),
            width: displayWidth,
            height: displayHeight,
            version: version,
            historySeconds: historySeconds,
            minFrequency: minFrequency,
            maxFrequency: maxFrequency,
            frequencyScale: frequencyScale
        )
    }

    private var availableRawSamples: Int {
        max(0, rawAudioData.count - rawAudioReadIndex)
    }

    private func clampReadIndex() {
        if rawAudioReadIndex > rawAudioData.count {
            compactConsumedPrefix()
        }
    }

    private func compactConsumedPrefix() {
        guard rawAudioReadIndex > 0, !rawAudioData.isEmpty else {
            rawAudioReadIndex = 0
            return
        }
        let removable = min(rawAudioReadIndex, rawAudioData.count)
        rawAudioData.removeFirst(removable)
        rawAudioReadIndex -= removable
    }

    private func compactRawAudioIfNeeded() {
        guard rawAudioReadIndex > 32_768 else { return }
        compactConsumedPrefix()
    }

    private func processFrame(startIndex: Int) {
        guard startIndex >= 0, startIndex + sampleCount <= rawAudioData.count else { return }
        rawAudioData.withUnsafeBufferPointer { raw in
            fftInput.withUnsafeMutableBufferPointer { input in
                guard let rawBase = raw.baseAddress, let inputBase = input.baseAddress else { return }
                memcpy(inputBase, rawBase.advanced(by: startIndex), sampleCount * MemoryLayout<Float>.size)
            }
        }

        vDSP.multiply(fftInput, hanningWindow, result: &fftInput)

        fftInput.withUnsafeBufferPointer { input in
            fftReal.withUnsafeMutableBufferPointer { real in
                fftImag.withUnsafeMutableBufferPointer { imag in
                    guard let inputBase = input.baseAddress,
                          let realBase = real.baseAddress,
                          let imagBase = imag.baseAddress else { return }
                    var split = DSPSplitComplex(realp: realBase, imagp: imagBase)
                    inputBase.withMemoryRebound(to: DSPComplex.self, capacity: sampleCount / 2) { complex in
                        vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(sampleCount / 2))
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, fftLog2n, FFTDirection(FFT_FORWARD))
                    var scale = Float(1.0 / Float(sampleCount))
                    vDSP_vsmul(realBase, 1, &scale, realBase, 1, vDSP_Length(sampleCount / 2))
                    vDSP_vsmul(imagBase, 1, &scale, imagBase, 1, vDSP_Length(sampleCount / 2))
                    vDSP_zvmags(&split, 1, &powerSpectrum, 1, vDSP_Length(sampleCount / 2))
                }
            }
        }

        let binCount = vDSP_Length(sampleCount / 2)
        var floorPower: Float = 1e-16
        var reference: Float = 1
        powerSpectrum.withUnsafeMutableBufferPointer { power in
            guard let base = power.baseAddress else { return }
            vDSP_vthr(base, 1, &floorPower, base, 1, binCount)
            vDSP_vdbcon(base, 1, &reference, base, 1, binCount, 0)
        }

        for row in column.indices { column[row] = 0 }
        for (bin, row) in displayRowForBin.enumerated() where row >= 0 {
            column[row] = max(column[row], normalizedPower(powerSpectrum[bin]))
        }
        for gap in gapRows { column[gap.row] = normalizedPower(powerSpectrum[gap.bin]) }

        normalizeColumnPeak(&column)
        storeColumn()
    }

    private func rebuildDisplayRows() {
        let binCount = sampleCount / 2
        let nyquist = Float(sampleRate) / 2
        let displayMaxFrequency = min(maxFrequency, nyquist * 0.98)
        displayRowForBin = (0..<binCount).map { bin in
            let frequency = Float(bin) * nyquist / Float(binCount)
            guard frequency >= minFrequency, frequency <= displayMaxFrequency else { return -1 }
            return displayBinIndex(for: frequency, maxFrequency: displayMaxFrequency)
        }
        let filled = Set(displayRowForBin)
        gapRows = (0..<displayHeight).filter { !filled.contains($0) }.map { row in
            let frequency = frequencyScale.frequency(
                atPosition: Float(row) / Float(displayHeight - 1), minHz: minFrequency, maxHz: displayMaxFrequency
            )
            return (row, min(binCount - 1, Int((frequency / nyquist * Float(binCount)).rounded())))
        }
    }

    private func normalizeColumnPeak(_ column: inout [Float]) {
        guard let peak = column.max(), peak > 1e-6 else { return }
        let invPeak = 1 / peak
        for index in column.indices {
            column[index] *= invPeak
        }
    }

    private func normalizedPower(_ db: Float) -> Float {
        max(0, min(1, (db - minDB) / (maxDB - minDB)))
    }

    private static func pixel(shade: UInt8) -> UInt32 {
        UInt32(shade) * 0x0001_0101 | 0xFF00_0000
    }

    private func storeColumn() {
        for row in 0..<displayHeight {
            pixelRing[(displayHeight - 1 - row) * displayWidth + columnWriteIndex] =
                Self.pixel(shade: UInt8(clamping: Int(column[row] * 255)))
        }
        columnWriteIndex = (columnWriteIndex + 1) % displayWidth
        columnsFilled = min(columnsFilled + 1, displayWidth)
        totalColumnsWritten &+= 1
    }

    private func displayBinIndex(for frequency: Float, maxFrequency: Float) -> Int {
        let position = frequencyScale.displayPosition(
            for: frequency,
            minHz: minFrequency,
            maxHz: maxFrequency
        )
        return Int(max(0, min(1, position)) * Float(displayHeight - 1))
    }

    /// Unrolls the ring so the oldest column is on the left and the newest on the right.
    private func makeImage() -> CGImage {
        let width = displayWidth
        let pixelBytes = MemoryLayout<UInt32>.size
        let olderColumns = width - columnWriteIndex
        var data = Data(count: width * displayHeight * pixelBytes)
        data.withUnsafeMutableBytes { destination in
            pixelRing.withUnsafeBytes { source in
                guard let to = destination.baseAddress, let from = source.baseAddress else { return }
                for row in 0..<displayHeight {
                    let rowStart = row * width * pixelBytes
                    memcpy(
                        to + rowStart,
                        from + rowStart + columnWriteIndex * pixelBytes,
                        olderColumns * pixelBytes
                    )
                    memcpy(
                        to + rowStart + olderColumns * pixelBytes,
                        from + rowStart,
                        columnWriteIndex * pixelBytes
                    )
                }
            }
        }
        // Only invalid dimensions can make this nil, and these are constants.
        return CGImage(
            width: width,
            height: displayHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * pixelBytes,
            space: rgbColorSpace,
            // Core Animation's native layout. In any other, it re-renders and
            // color-converts every frame on the main thread before showing it.
            bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)],
            provider: CGDataProvider(data: data as CFData)!,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
    }
}
