import Foundation

enum SpectrogramFFTSize: Int, CaseIterable, Identifiable, Codable {
    case size1024 = 1024
    case size2048 = 2048
    case size4096 = 4096
    case size8192 = 8192

    var id: Int { rawValue }

    var label: String { "\(rawValue)" }
}

enum SpectrogramOverlap: Double, CaseIterable, Identifiable, Codable {
    case half = 0.5
    case threeQuarters = 0.75
    case sevenEighths = 0.875

    var id: Double { rawValue }

    var label: String {
        switch self {
        case .half: return "50%"
        case .threeQuarters: return "75%"
        case .sevenEighths: return "87.5%"
        }
    }

    func hopSize(fftSize: Int) -> Int {
        max(1, Int(Double(fftSize) * (1 - rawValue)))
    }
}

/// Overlap between consecutive BirdNET analysis windows. The model's input is a
/// fixed 3-second window; overlap controls how often a new window is analyzed.
enum DetectionOverlap: String, CaseIterable, Identifiable, Codable {
    case off
    case half
    case twoThirds
    case threeQuarters
    case fiveSixths

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "None (every 3 s)"
        case .half: return "50% (every 1.5 s)"
        case .twoThirds: return "67% (every 1 s)"
        case .threeQuarters: return "75% (every 0.75 s)"
        case .fiveSixths: return "83% (every 0.5 s)"
        }
    }

    private var windowDivisor: Int {
        switch self {
        case .off: return 1
        case .half: return 2
        case .twoThirds: return 3
        case .threeQuarters: return 4
        case .fiveSixths: return 6
        }
    }

    func hopSamples(windowSamples: Int) -> Int {
        max(1, windowSamples / windowDivisor)
    }

    /// How many recent checks must agree before a live match is reported. More checks
    /// give false matches more chances, so when Auri checks more often than every
    /// 1.5 s, a weak match needs a second one. In 82 minutes of labeled recordings,
    /// this at 0.5 s was faster than single checks at 1.5 s, and as accurate.
    func requiredChecks(confidence: Double, alwaysConfirm: Bool) -> Int {
        switch self {
        case .off: return 1
        case .half: return alwaysConfirm ? 2 : 1
        case .twoThirds, .threeQuarters, .fiveSixths:
            return alwaysConfirm || confidence < Self.strongMatch ? 2 : 1
        }
    }

    static let strongMatch = 0.7
}

enum SpectrogramFrequencyScale: String, CaseIterable, Identifiable, Codable {
    case mel
    case linear
    case logarithmic

    var id: String { rawValue }

    var label: String {
        switch self {
        case .mel: return "Mel (perceptual)"
        case .linear: return "Linear"
        case .logarithmic: return "Logarithmic"
        }
    }

    /// Map frequency (Hz) to a 0…1 display position between min and max Hz.
    func displayPosition(for frequency: Float, minHz: Float, maxHz: Float) -> Float {
        switch self {
        case .linear:
            let span = max(maxHz - minHz, 1)
            return (frequency - minHz) / span
        case .logarithmic:
            let logMin = log10(max(minHz, 1))
            let logMax = log10(max(maxHz, 1))
            let logSpan = max(logMax - logMin, 1e-6)
            return (log10f(max(frequency, 1)) - logMin) / logSpan
        case .mel:
            let melMin = Self.hzToMel(minHz)
            let melMax = Self.hzToMel(maxHz)
            let melSpan = max(melMax - melMin, 1e-6)
            return (Self.hzToMel(frequency) - melMin) / melSpan
        }
    }

    /// Map a 0…1 display position back to frequency (Hz) for axis labels.
    func frequency(atPosition position: Float, minHz: Float, maxHz: Float) -> Float {
        let clamped = max(0, min(1, position))
        switch self {
        case .linear:
            return minHz + clamped * (maxHz - minHz)
        case .logarithmic:
            let logMin = log10(max(minHz, 1))
            let logMax = log10(max(maxHz, 1))
            return pow(10, logMin + clamped * (logMax - logMin))
        case .mel:
            let melMin = Self.hzToMel(minHz)
            let melMax = Self.hzToMel(maxHz)
            return Self.melToHz(melMin + clamped * (melMax - melMin))
        }
    }

    private static func hzToMel(_ hz: Float) -> Float {
        2595 * log10f(1 + hz / 700)
    }

    private static func melToHz(_ mel: Float) -> Float {
        700 * (powf(10, mel / 2595) - 1)
    }
}

enum AudioInputSource: String, CaseIterable, Identifiable, Codable {
    case defaultMic
    case blackhole
    case selectedDevice

    var id: String { rawValue }

    var label: String {
        switch self {
        case .defaultMic: return "Default Microphone"
        case .blackhole: return "BlackHole (System Audio)"
        case .selectedDevice: return "Selected Device"
        }
    }
}

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    /// BirdNET V3.0 scores run higher than V2.4's. In labeled recordings, 50% now gives
    /// the precision that 35% gave before, so a threshold saved for V2.4 moves up once.
    static func savedConfidenceThreshold(in defaults: UserDefaults) -> Double {
        if let saved = defaults.object(forKey: "confidenceThresholdV3") as? Double { return saved }
        guard let old = defaults.object(forKey: "confidenceThreshold") as? Double else { return 0.5 }
        return max(old, min(0.8, old + 0.15))
    }

    /// 50% was the default overlap, and it was saved along with every other setting, so
    /// it moves to the new default once. Any other saved choice stays.
    static func savedDetectionOverlap(in defaults: UserDefaults) -> DetectionOverlap {
        if let saved = defaults.string(forKey: "detectionOverlapV2").flatMap(DetectionOverlap.init) { return saved }
        let old = defaults.string(forKey: "detectionOverlap").flatMap(DetectionOverlap.init) ?? .half
        return old == .half ? .fiveSixths : old
    }

    @Published var confidenceThreshold: Double {
        didSet { save() }
    }

    @Published var autoGainEnabled: Bool {
        didSet { save() }
    }

    @Published var detectionOverlap: DetectionOverlap {
        didSet { save() }
    }

    /// Require every live detection, however strong, to clear threshold in more than
    /// one overlapping window before it surfaces. Off by default: then
    /// `DetectionOverlap.requiredChecks` asks that only of weak matches.
    @Published var corroborationEnabled: Bool {
        didSet { save() }
    }

    /// Skip BirdNET inference for windows whose peak stays below the silence threshold.
    @Published var silenceSkipEnabled: Bool {
        didSet { save() }
    }

    @Published var silenceSkipThresholdDB: Double {
        didSet { save() }
    }

    @Published var cooldownSeconds: Double {
        didSet { save() }
    }

    /// Minimum seconds between notifications for the same species.
    @Published var perSpeciesCooldownSeconds: Double {
        didSet { save() }
    }

    @Published var locationFilteringEnabled: Bool {
        didSet { save() }
    }

    /// Surface species reported to eBird near the user that they have not
    /// recorded themselves. Depends on regional filtering being enabled.
    @Published var expectedNearbyEnabled: Bool {
        didSet { save() }
    }

    /// Use a manually entered coordinate for regional filtering instead of Core
    /// Location. Lets regional filtering work without granting the system location
    /// permission.
    @Published var manualLocationEnabled: Bool {
        didSet { save() }
    }

    @Published var manualLatitude: Double {
        didSet { save() }
    }

    @Published var manualLongitude: Double {
        didSet { save() }
    }

    @Published var eBirdApiKey: String {
        didSet { save() }
    }

    @Published var notificationsEnabled: Bool {
        didSet { save() }
    }

    @Published var notifyNewSpeciesOnly: Bool {
        didSet { save() }
    }

    @Published var notificationSoundEnabled: Bool {
        didSet { save() }
    }

    @Published var maxNotificationsPerHour: Int {
        didSet { save() }
    }

    /// Opt-in once-daily summary of yesterday's live detections. Off by default:
    /// notification etiquette — Auri never adds a recurring notification unasked.
    @Published var digestEnabled: Bool {
        didSet { save() }
    }

    /// Earliest local hour (0–23) the daily digest may be delivered. It is sent
    /// on the first runtime tick at or after this hour.
    @Published var digestHour: Int {
        didSet { save() }
    }

    /// "yyyy-MM-dd" of the day the last digest SUMMARIZED (yesterday at send
    /// time), not the send date. Prevents a second digest for the same day; a
    /// quiet day still records its key so it is never retried. Empty until the
    /// first digest is evaluated.
    @Published var lastDigestDayKey: String {
        didSet { save() }
    }

    @Published var ignoredSpeciesIDs: Set<Int> {
        didSet { save() }
    }

    @Published var ignoredSpeciesNames: Set<String> {
        didSet { save() }
    }

    @Published var audioInputSource: AudioInputSource {
        didSet { save() }
    }

    @Published var selectedDeviceUID: String {
        didSet { save() }
    }

    @Published var recordingEnabled: Bool {
        didSet { save() }
    }

    @Published var startListeningAtLogin: Bool {
        didSet { save() }
    }

    @Published var launchAtLogin: Bool {
        didSet { save() }
    }

    @Published var debugLogging: Bool {
        didSet { save() }
    }

    /// Persist the highest-confidence clip per species to disk so it can be
    /// replayed and exported from the Heard tab. Turning this off stops new
    /// captures; it does not delete clips already saved.
    @Published var bestRecordingsEnabled: Bool {
        didSet { save() }
    }

    /// Software gain applied before BirdNET and spectrogram processing.
    @Published var inputGainDB: Double {
        didSet { save() }
    }

    /// Opt-in input noise reduction. Off by default: BirdNET tolerates real-world
    /// noise, so conditioning only helps machine-noisy laptop mics.
    @Published var noiseReductionEnabled: Bool {
        didSet { save() }
    }

    /// Low-cut (high-pass) corner frequency, in Hz, used when noise reduction is on.
    @Published var noiseReductionCutoffHz: Double {
        didSet { save() }
    }

    /// Opt-in, EXPERIMENTAL profile-based spectral noise reduction. Off by default:
    /// it learns the environment's steady noise spectrum and subtracts it per
    /// frequency bin, which can affect detection, so users should compare on/off on
    /// their own recordings (see NOISE_REDUCTION_EVAL.md). Independent of the
    /// high-pass toggle; when both are on the high-pass runs first as a pre-clean.
    @Published var spectralNoiseReductionEnabled: Bool {
        didSet { save() }
    }

    @Published var spectrogramFFTSize: SpectrogramFFTSize {
        didSet { save() }
    }

    @Published var spectrogramOverlap: SpectrogramOverlap {
        didSet { save() }
    }

    @Published var spectrogramFrequencyScale: SpectrogramFrequencyScale {
        didSet { save() }
    }

    @Published var spectrogramMinFrequency: Double {
        didSet {
            if spectrogramMinFrequency >= spectrogramMaxFrequency {
                spectrogramMaxFrequency = min(16_000, spectrogramMinFrequency + 100)
            }
            save()
        }
    }

    @Published var spectrogramMaxFrequency: Double {
        didSet {
            if spectrogramMaxFrequency <= spectrogramMinFrequency {
                spectrogramMinFrequency = max(20, spectrogramMaxFrequency - 100)
            }
            save()
        }
    }

    @Published var suppressedCounts: [String: Int] {
        didSet { save() }
    }

    /// Detections after this time count toward the eBird session species list.
    @Published var recentClearedAt: Date {
        didSet { save() }
    }

    var spectrogramHopSize: Int {
        spectrogramOverlap.hopSize(fftSize: spectrogramFFTSize.rawValue)
    }

    /// UserDefaults value, falling back to `EBIRD_API_KEY` in `.env` when unset.
    var resolvedEBirdApiKey: String {
        let trimmed = eBirdApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return DotEnv.value(for: "EBIRD_API_KEY") ?? ""
    }

    var eBirdApiKeySourceLabel: String? {
        let trimmed = eBirdApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return nil }
        return resolvedEBirdApiKey.isEmpty ? nil : "Loaded from .env"
    }

    private let defaults = UserDefaults.standard

    private init() {
        confidenceThreshold = Self.savedConfidenceThreshold(in: defaults)
        autoGainEnabled = defaults.object(forKey: "autoGainEnabled") as? Bool ?? true
        detectionOverlap = Self.savedDetectionOverlap(in: defaults)
        corroborationEnabled = defaults.object(forKey: "corroborationEnabled") as? Bool ?? false
        silenceSkipEnabled = defaults.object(forKey: "silenceSkipEnabled") as? Bool ?? true
        silenceSkipThresholdDB = defaults.object(forKey: "silenceSkipThresholdDB") as? Double ?? -65
        cooldownSeconds = defaults.object(forKey: "cooldownSeconds") as? Double ?? 5
        perSpeciesCooldownSeconds = defaults.object(forKey: "perSpeciesCooldownSeconds") as? Double ?? 3600
        locationFilteringEnabled = defaults.object(forKey: "locationFilteringEnabled") as? Bool ?? false
        expectedNearbyEnabled = defaults.object(forKey: "expectedNearbyEnabled") as? Bool ?? true
        manualLocationEnabled = defaults.object(forKey: "manualLocationEnabled") as? Bool ?? false
        manualLatitude = defaults.object(forKey: "manualLatitude") as? Double ?? 0
        manualLongitude = defaults.object(forKey: "manualLongitude") as? Double ?? 0
        eBirdApiKey = defaults.string(forKey: "eBirdApiKey") ?? ""
        notificationsEnabled = defaults.object(forKey: "notificationsEnabled") as? Bool ?? true
        notifyNewSpeciesOnly = defaults.object(forKey: "notifyNewSpeciesOnly") as? Bool ?? true
        notificationSoundEnabled = defaults.object(forKey: "notificationSoundEnabled") as? Bool ?? true
        maxNotificationsPerHour = defaults.object(forKey: "maxNotificationsPerHour") as? Int ?? 30
        digestEnabled = defaults.object(forKey: "digestEnabled") as? Bool ?? false
        digestHour = defaults.object(forKey: "digestHour") as? Int ?? 8
        lastDigestDayKey = defaults.string(forKey: "lastDigestDayKey") ?? ""
        ignoredSpeciesIDs = Set(defaults.array(forKey: "ignoredSpeciesIDs") as? [Int] ?? [])
        ignoredSpeciesNames = Set(defaults.array(forKey: "ignoredSpeciesNames") as? [String] ?? [])
        audioInputSource = AudioInputSource(rawValue: defaults.string(forKey: "audioInputSource") ?? "") ?? .defaultMic
        selectedDeviceUID = defaults.string(forKey: "selectedDeviceUID") ?? ""
        recordingEnabled = defaults.object(forKey: "recordingEnabled") as? Bool ?? true
        startListeningAtLogin = defaults.object(forKey: "startListeningAtLogin") as? Bool
            ?? (defaults.object(forKey: "recordingEnabled") as? Bool ?? true)
        launchAtLogin = defaults.object(forKey: "launchAtLogin") as? Bool ?? false
        debugLogging = defaults.object(forKey: "debugLogging") as? Bool ?? false
        bestRecordingsEnabled = defaults.object(forKey: "bestRecordingsEnabled") as? Bool ?? true
        inputGainDB = defaults.object(forKey: "inputGainDB") as? Double ?? 12
        noiseReductionEnabled = defaults.object(forKey: "noiseReductionEnabled") as? Bool ?? false
        noiseReductionCutoffHz = defaults.object(forKey: "noiseReductionCutoffHz") as? Double ?? 300
        spectralNoiseReductionEnabled = defaults.object(forKey: "spectralNoiseReductionEnabled") as? Bool ?? false
        let fftRaw = defaults.object(forKey: "spectrogramFFTSize") as? Int ?? SpectrogramFFTSize.size2048.rawValue
        spectrogramFFTSize = SpectrogramFFTSize(rawValue: fftRaw) ?? .size2048
        let overlapRaw = defaults.object(forKey: "spectrogramOverlap") as? Double ?? SpectrogramOverlap.sevenEighths.rawValue
        spectrogramOverlap = SpectrogramOverlap(rawValue: overlapRaw) ?? .sevenEighths
        spectrogramFrequencyScale = SpectrogramFrequencyScale(
            rawValue: defaults.string(forKey: "spectrogramFrequencyScale") ?? ""
        ) ?? .mel
        spectrogramMinFrequency = defaults.object(forKey: "spectrogramMinFrequency") as? Double ?? 100
        spectrogramMaxFrequency = min(16_000, defaults.object(forKey: "spectrogramMaxFrequency") as? Double ?? 15_000)
        suppressedCounts = defaults.dictionary(forKey: "suppressedCounts") as? [String: Int] ?? [:]
        recentClearedAt = defaults.object(forKey: "recentClearedAt") as? Date ?? Date()
    }

    func ignore(bird: Bird) {
        ignoredSpeciesIDs.insert(bird.id)
        ignoredSpeciesNames.insert(bird.commonName)
    }

    func ignore(speciesName: String) {
        let trimmed = speciesName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        ignoredSpeciesNames.insert(trimmed)
    }

    func ignore(detection: BirdDetection) {
        ignoredSpeciesIDs.insert(detection.birdId)
        ignoredSpeciesNames.insert(detection.birdName)
    }

    func isIgnored(detection: BirdDetection) -> Bool {
        ignoredSpeciesIDs.contains(detection.birdId) || ignoredSpeciesNames.contains(detection.birdName)
    }

    func recordSuppressed(birdName: String) {
        suppressedCounts[birdName, default: 0] += 1
    }

    func unignore(bird: Bird) {
        ignoredSpeciesIDs.remove(bird.id)
        ignoredSpeciesNames.remove(bird.commonName)
    }

    func unignore(speciesName: String, matchingSpecies: [Bird] = []) {
        ignoredSpeciesNames.remove(speciesName)
        suppressedCounts.removeValue(forKey: speciesName)
        for bird in matchingSpecies where bird.commonName == speciesName {
            ignoredSpeciesIDs.remove(bird.id)
        }
    }

    private func save() {
        defaults.set(confidenceThreshold, forKey: "confidenceThresholdV3")
        defaults.set(autoGainEnabled, forKey: "autoGainEnabled")
        defaults.set(detectionOverlap.rawValue, forKey: "detectionOverlapV2")
        defaults.set(corroborationEnabled, forKey: "corroborationEnabled")
        defaults.set(silenceSkipEnabled, forKey: "silenceSkipEnabled")
        defaults.set(silenceSkipThresholdDB, forKey: "silenceSkipThresholdDB")
        defaults.set(cooldownSeconds, forKey: "cooldownSeconds")
        defaults.set(perSpeciesCooldownSeconds, forKey: "perSpeciesCooldownSeconds")
        defaults.set(locationFilteringEnabled, forKey: "locationFilteringEnabled")
        defaults.set(expectedNearbyEnabled, forKey: "expectedNearbyEnabled")
        defaults.set(manualLocationEnabled, forKey: "manualLocationEnabled")
        defaults.set(manualLatitude, forKey: "manualLatitude")
        defaults.set(manualLongitude, forKey: "manualLongitude")
        defaults.set(eBirdApiKey, forKey: "eBirdApiKey")
        defaults.set(notificationsEnabled, forKey: "notificationsEnabled")
        defaults.set(notifyNewSpeciesOnly, forKey: "notifyNewSpeciesOnly")
        defaults.set(notificationSoundEnabled, forKey: "notificationSoundEnabled")
        defaults.set(maxNotificationsPerHour, forKey: "maxNotificationsPerHour")
        defaults.set(digestEnabled, forKey: "digestEnabled")
        defaults.set(digestHour, forKey: "digestHour")
        defaults.set(lastDigestDayKey, forKey: "lastDigestDayKey")
        defaults.set(Array(ignoredSpeciesIDs), forKey: "ignoredSpeciesIDs")
        defaults.set(Array(ignoredSpeciesNames), forKey: "ignoredSpeciesNames")
        defaults.set(audioInputSource.rawValue, forKey: "audioInputSource")
        defaults.set(selectedDeviceUID, forKey: "selectedDeviceUID")
        defaults.set(recordingEnabled, forKey: "recordingEnabled")
        defaults.set(startListeningAtLogin, forKey: "startListeningAtLogin")
        defaults.set(launchAtLogin, forKey: "launchAtLogin")
        defaults.set(debugLogging, forKey: "debugLogging")
        defaults.set(bestRecordingsEnabled, forKey: "bestRecordingsEnabled")
        defaults.set(inputGainDB, forKey: "inputGainDB")
        defaults.set(noiseReductionEnabled, forKey: "noiseReductionEnabled")
        defaults.set(noiseReductionCutoffHz, forKey: "noiseReductionCutoffHz")
        defaults.set(spectralNoiseReductionEnabled, forKey: "spectralNoiseReductionEnabled")
        defaults.set(spectrogramFFTSize.rawValue, forKey: "spectrogramFFTSize")
        defaults.set(spectrogramOverlap.rawValue, forKey: "spectrogramOverlap")
        defaults.set(spectrogramFrequencyScale.rawValue, forKey: "spectrogramFrequencyScale")
        defaults.set(spectrogramMinFrequency, forKey: "spectrogramMinFrequency")
        defaults.set(spectrogramMaxFrequency, forKey: "spectrogramMaxFrequency")
        defaults.set(suppressedCounts, forKey: "suppressedCounts")
        defaults.set(recentClearedAt, forKey: "recentClearedAt")
    }
}
