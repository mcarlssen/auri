import Foundation

struct SessionSpeciesSummary: Identifiable, Hashable {
    let birdId: Int
    let birdName: String
    let scientificName: String
    let detectionCount: Int
    let lastSeen: Date

    var id: Int { birdId }
}

struct SpeciesHistorySummary: Identifiable, Hashable {
    let birdId: Int
    let birdName: String
    let scientificName: String
    let totalCount: Int
    let lastSeen: Date
    let firstSeen: Date
    let rarity: RarityInfo?

    var id: Int { birdId }
}

enum HistorySortOption: String, CaseIterable, Identifiable {
    case date
    case count
    case rarity
    case name
    case firstHeard

    var id: String { rawValue }

    var label: String {
        switch self {
        case .date: return "Most recent"
        case .count: return "Recognition count"
        case .rarity: return "Rarity"
        case .name: return "Name"
        case .firstHeard: return "First heard"
        }
    }
}

@MainActor
final class RecognitionHistoryStore: ObservableObject {
    @Published private(set) var entries: [BirdDetection] = [] {
        didSet { lifetimeCounts = nil }
    }
    /// Per-species totals behind `lifetimeCount(for:)`. Every visible card asks on
    /// every render, so scanning all entries each time gets slower as history grows.
    private var lifetimeCounts: [Int: Int]?

    private let maxEntries = 5_000
    private let fileURL: URL
    private var pendingSave: Task<Void, Never>?
    /// Serial, so an older snapshot can never overwrite a newer one. Encoding
    /// 5,000 entries is too slow to do on the main thread every few seconds.
    private let writeQueue = DispatchQueue(
        label: "com.x38.auri.history-write",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )
    private static let saveDebounceNanoseconds: UInt64 = 2_000_000_000

    init(directory: URL? = nil) {
        let resolvedDirectory: URL
        if let directory {
            resolvedDirectory = directory
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            resolvedDirectory = support.appendingPathComponent("Auri", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: resolvedDirectory, withIntermediateDirectories: true)
        fileURL = resolvedDirectory.appendingPathComponent("recognition-history.json")
        load()
    }

    func append(_ detection: BirdDetection) {
        entries.insert(detection, at: 0)
        if entries.count > maxEntries {
            entries = Array(entries.prefix(maxEntries))
        }
        scheduleSave()
    }

    /// Swap in a changed copy of an entry; no-op if it was deleted meanwhile.
    func update(_ detection: BirdDetection) {
        guard let index = entries.firstIndex(where: { $0.id == detection.id }) else { return }
        entries[index] = detection
        scheduleSave()
    }

    func clear() {
        entries.removeAll()
        scheduleSave()
    }

    func remove(id: UUID) {
        let originalCount = entries.count
        entries.removeAll { $0.id == id }
        guard entries.count != originalCount else { return }
        scheduleSave()
    }

    /// Apply a verification state to every entry whose id is in `ids` — a grouped
    /// feed entry confirms or rejects all its members at once. No-op (and no
    /// write) when nothing actually changes, mirroring `remove(id:)`.
    func setVerification(_ verification: DetectionVerification, forIds ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        var changed = false
        entries = entries.map { entry in
            guard ids.contains(entry.id), entry.verification != verification else { return entry }
            changed = true
            return entry.with(verification: verification)
        }
        guard changed else { return }
        scheduleSave()
    }

    /// Write any pending changes immediately; call before the app terminates.
    func flush() {
        if pendingSave != nil {
            pendingSave?.cancel()
            pendingSave = nil
            writeToDisk()
        }
        writeQueue.sync {}
    }

    func entries(forBirdId birdId: Int) -> [BirdDetection] {
        entries
            .filter { $0.birdId == birdId }
            .sorted { $0.timestamp > $1.timestamp }
    }

    func speciesSummaries(search: String, sort: HistorySortOption, since: Date? = nil) -> [SpeciesHistorySummary] {
        // Rejected entries are "not that bird", so they must not count toward the
        // heard species list, its counts, or first/last-seen. They stay in
        // `entries`, so the user can still see and un-reject them.
        var grouped: [Int: [BirdDetection]] = [:]
        for entry in entries where entry.verification != .rejected && (since == nil || entry.timestamp >= since!) {
            grouped[entry.birdId, default: []].append(entry)
        }

        let trimmedSearch = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var summaries = grouped.values.compactMap { detections -> SpeciesHistorySummary? in
            guard let first = detections.first else { return nil }
            let summary = SpeciesHistorySummary(
                birdId: first.birdId,
                birdName: first.birdName,
                scientificName: first.scientificName,
                totalCount: detections.count,
                lastSeen: detections.map(\.timestamp).max() ?? first.timestamp,
                firstSeen: detections.map(\.timestamp).min() ?? first.timestamp,
                rarity: detections.compactMap(\.rarity).first
            )
            return summary
        }

        if !trimmedSearch.isEmpty {
            summaries = summaries.filter {
                $0.birdName.localizedCaseInsensitiveContains(trimmedSearch)
                    || $0.scientificName.localizedCaseInsensitiveContains(trimmedSearch)
            }
        }

        switch sort {
        case .date:
            summaries.sort { $0.lastSeen > $1.lastSeen }
        case .count:
            summaries.sort { $0.totalCount > $1.totalCount }
        case .rarity:
            summaries.sort {
                let left = $0.rarity?.sortOrder ?? RarityInfo.Level.unknown.sortOrder
                let right = $1.rarity?.sortOrder ?? RarityInfo.Level.unknown.sortOrder
                if left == right { return $0.lastSeen > $1.lastSeen }
                return left < right
            }
        case .name:
            summaries.sort {
                $0.birdName.localizedCaseInsensitiveCompare($1.birdName) == .orderedAscending
            }
        case .firstHeard:
            summaries.sort { $0.firstSeen > $1.firstSeen }
        }

        return summaries
    }

    /// Lifetime detections of a species, excluding rejected ones — the "★ First"
    /// badge derives from this being 1, so it stays consistent as entries are
    /// confirmed or rejected.
    func lifetimeCount(for birdId: Int) -> Int {
        if lifetimeCounts == nil {
            lifetimeCounts = entries.reduce(into: [:]) { counts, entry in
                if entry.verification != .rejected { counts[entry.birdId, default: 0] += 1 }
            }
        }
        return lifetimeCounts?[birdId] ?? 0
    }

    /// How many of a species' entries the user has explicitly confirmed vs.
    /// rejected. Unlike the heard-count methods, this counts rejected entries —
    /// they are the whole point of the "· N rejected" summary.
    func verificationCounts(forBirdId birdId: Int) -> (confirmed: Int, rejected: Int) {
        var confirmed = 0
        var rejected = 0
        for entry in entries where entry.birdId == birdId {
            switch entry.verification {
            case .confirmed: confirmed += 1
            case .rejected: rejected += 1
            case .unverified: break
            }
        }
        return (confirmed, rejected)
    }

    /// Distinct species (by birdId) across all entries, optionally limited to
    /// those at or after `date`. Passing nil counts the whole lifetime list.
    func speciesCount(since date: Date?) -> Int {
        var ids = Set<Int>()
        for entry in entries where date == nil || entry.timestamp >= date! {
            ids.insert(entry.birdId)
        }
        return ids.count
    }

    /// Total recorded detections across both live and file sources.
    var totalDetectionCount: Int {
        entries.count
    }

    func uniqueSpecies(since date: Date) -> [SessionSpeciesSummary] {
        var grouped: [Int: [BirdDetection]] = [:]
        for entry in entries where entry.verification != .rejected && entry.timestamp >= date {
            grouped[entry.birdId, default: []].append(entry)
        }

        return grouped.values.compactMap { detections -> SessionSpeciesSummary? in
            guard let first = detections.first else { return nil }
            return SessionSpeciesSummary(
                birdId: first.birdId,
                birdName: first.birdName,
                scientificName: first.scientificName,
                detectionCount: detections.count,
                lastSeen: detections.map(\.timestamp).max() ?? first.timestamp
            )
        }
        .sorted {
            $0.birdName.localizedCaseInsensitiveCompare($1.birdName) == .orderedAscending
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        entries = (try? decoder.decode([BirdDetection].self, from: data)) ?? []
    }

    /// Serializing 5k pretty-printed entries per detection is wasteful during a
    /// burst of recognitions, so changes share one save. A pending save is never
    /// postponed: under constant song that would put it off indefinitely.
    private func scheduleSave() {
        guard pendingSave == nil else { return }
        pendingSave = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.saveDebounceNanoseconds)
            guard !Task.isCancelled, let self else { return }
            self.pendingSave = nil
            self.writeToDisk()
        }
    }

    private func writeToDisk() {
        writeQueue.async { [entries, fileURL] in
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? encoder.encode(entries) else { return }
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
