import Foundation
import SQLite3

/// Polls only native generation metadata. The accounting ledger and its
/// collection schedule are independent of the live TPS sample.
struct AntigravityTPSReader {
    struct Result {
        let samples: [TPSSample]
        let latestSignalAt: Date?
        let sourceAvailable: Bool
    }

    private struct Candidate {
        let file: DatabaseFile
        let revision: AntigravityUsageCollector.Revision

        var url: URL { file.url }
    }

    private struct DatabaseFile {
        let url: URL
        let source: PulseSource
    }

    private struct Observation {
        let identity: String
        let sample: TPSSample

        func preferred(over other: Self) -> Bool {
            // Prefer the original timing when a mirror's timestamps differ;
            // for equal end times take the most complete output count.
            if sample.timestamp != other.sample.timestamp { return sample.timestamp < other.sample.timestamp }
            if sample.tokenCount != other.sample.tokenCount { return sample.tokenCount > other.sample.tokenCount }
            if sample.durationSeconds != other.sample.durationSeconds {
                return sample.durationSeconds > other.sample.durationSeconds
            }
            return (sample.model ?? "") < (other.sample.model ?? "")
        }
    }

    private struct Cache {
        var revision: AntigravityUsageCollector.Revision
        var highestIndex: Int64?
        var observations: [Int64: Observation] = [:]
        var pending: [ClosedRange<Int64>] = []

        mutating func apply(_ page: Page) {
            observations = observations.filter { !page.covered.contains($0.key) }
            observations.merge(page.observations) { _, newer in newer }
        }
    }

    private struct Page {
        var covered: ClosedRange<Int64>
        var observations: [Int64: Observation] = [:]
        var highestIndex: Int64?
        var remaining: ClosedRange<Int64>?
    }

    private typealias Native = AntigravityUsageCollector
    private static let maximumDatabasesPerPoll = 8
    private static let maximumRowsPerRead = 256
    private static let rowRewriteOverlap: Int64 = 16
    private static let signalHistorySeconds = CodexRuntimeMetricsConfiguration.staleAfterSeconds
    private static let responseIdentityRetention: TimeInterval = 15 * 60
    private static let maximumNonWindowResponsesPerDatabase = 2_048
    private static let maximumPendingRangesPerDatabase = 16
    private static let modifiedTimeGrace: TimeInterval = 60
    private static let discoveryInterval: TimeInterval = 5
    private var previousRoots: [URL] = []
    private var lastDiscovery: Date?
    private var recentFiles: [DatabaseFile] = []
    private var cached: [URL: Cache] = [:]
    private var lastAttempt: [URL: Date] = [:]

    mutating func scan(roots: [URL], now: Date) -> Result {
        let oldestObservation = now.addingTimeInterval(-Self.responseIdentityRetention)
        let latestObservation = now.addingTimeInterval(Self.responseIdentityRetention)
        let oldestModification = now.addingTimeInterval(-Self.signalHistorySeconds - Self.modifiedTimeGrace)
        let farthestFuture = now.addingTimeInterval(CodexRuntimeMetricsConfiguration.futureTimestampToleranceSeconds)
        let windowStart = now.addingTimeInterval(-TPSWindow.windowSeconds)
        let candidates = candidates(roots: roots, now: now, oldestModification: oldestModification)
        let changes = candidates.filter { candidate in
            guard let prior = cached[candidate.url] else { return true }
            return !prior.pending.isEmpty || !candidate.revision.hasSameContent(as: prior.revision)
        }.sorted { left, right in
            let leftAttempt = lastAttempt[left.url] ?? .distantPast
            let rightAttempt = lastAttempt[right.url] ?? .distantPast
            if leftAttempt != rightAttempt { return leftAttempt < rightAttempt }
            return Self.newer(left, than: right)
        }
        for candidate in changes.prefix(Self.maximumDatabasesPerPoll) {
            lastAttempt[candidate.url] = now
            do {
                try refresh(candidate, observationDates: oldestObservation...latestObservation)
            } catch {
                // The old coherent snapshot stays usable for the current
                // window. A failed revision is eligible again next poll.
                continue
            }
        }

        var unique: [String: Observation] = [:]
        for url in Array(cached.keys) {
            guard var cache = cached[url] else { continue }
            Self.retainRecentObservations(&cache.observations, since: oldestObservation)
            if cache.observations.count > Self.maximumNonWindowResponsesPerDatabase {
                let outsideWindow = cache.observations.keys.filter { index in
                    cache.observations[index].map {
                        $0.sample.timestamp < windowStart || $0.sample.timestamp > farthestFuture
                    } ?? false
                }
                for index in outsideWindow.sorted(by: >).dropFirst(Self.maximumNonWindowResponsesPerDatabase) {
                    cache.observations.removeValue(forKey: index)
                }
            }
            for row in cache.observations.values {
                Self.updateUnique(&unique, with: row, farthestFuture: farthestFuture)
            }
            cached[url] = cache
        }
        let latestSignal = unique.values.map { $0.sample.timestamp }.max()
        let samples = unique.values.map(\.sample).filter { $0.timestamp >= windowStart }
        return Result(samples: samples, latestSignalAt: latestSignal, sourceAvailable: !cached.isEmpty)
    }

    private static func updateUnique(
        _ observations: inout [String: Observation], with row: Observation, farthestFuture: Date
    ) {
        guard row.sample.timestamp <= farthestFuture else { return }
        if let previous = observations[row.identity], !row.preferred(over: previous) { return }
        observations[row.identity] = row
    }

    private mutating func candidates(roots: [URL], now: Date, oldestModification: Date) -> [Candidate] {
        let discoveryAge = lastDiscovery.map { now.timeIntervalSince($0) }
        let discover = roots != previousRoots
            || (discoveryAge.map { $0 < 0 || $0 >= Self.discoveryInterval } ?? true)
        let files: [DatabaseFile]
        if discover {
            lastDiscovery = now
            previousRoots = roots
            var paths = Set<URL>()
            files = roots.flatMap { root -> [DatabaseFile] in
                let source: PulseSource = root.lastPathComponent == "antigravity-cli" ? .cli : .desktop
                let directory = root.appendingPathComponent(Native.conversationDirectory, isDirectory: true)
                guard let resolved = AntigravitySQLitePath.resolvingDirectory(directory) else { return [] }
                return Self.databaseFiles(in: resolved)
                    .filter { paths.insert($0).inserted }
                    .map { DatabaseFile(url: $0, source: source) }
            }
            cached = cached.filter { paths.contains($0.key) }
            lastAttempt = lastAttempt.filter { paths.contains($0.key) }
        } else {
            files = recentFiles
        }

        var candidates: [Candidate] = []
        var newestBySource: [PulseSource: Candidate] = [:]
        recentFiles.removeAll(keepingCapacity: true)
        for file in files {
            // A WAL may briefly appear before its shared-memory sidecar;
            // retry it on the next poll while keeping the last usable cache.
            guard let revision = try? Native.Revision(file.url) else {
                recentFiles.append(file)
                continue
            }
            let candidate = Candidate(file: file, revision: revision)
            if revision.modifiedAt >= oldestModification {
                candidates.append(candidate)
                recentFiles.append(file)
            } else if var cache = cached[file.url], !cache.pending.isEmpty {
                // Any unobserved rows from this revision are already too old
                // for live attribution. Stop paging until the store changes.
                cache.pending.removeAll()
                cached[file.url] = cache
            }
            if discover, newestBySource[file.source].map({ Self.newer(candidate, than: $0) }) ?? true {
                newestBySource[file.source] = candidate
            }
        }
        // Seed a stale signal even if all conversations are currently idle.
        if discover {
            candidates.append(contentsOf: newestBySource.values.filter { $0.revision.modifiedAt < oldestModification })
        }
        return candidates
    }

    private static func databaseFiles(in directory: URL) -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                               options: [.skipsHiddenFiles])
                .filter { $0.pathExtension == "db" }
        } catch {
            return []
        }
    }

    private static func newer(_ left: Candidate, than right: Candidate) -> Bool {
        if left.revision.modifiedAt != right.revision.modifiedAt {
            return left.revision.modifiedAt > right.revision.modifiedAt
        }
        return left.url.path < right.url.path
    }

    private mutating func refresh(_ candidate: Candidate, observationDates: ClosedRange<Date>) throws {
        let prior = cached[candidate.url].flatMap {
            $0.revision.database.identity == candidate.revision.database.identity ? $0 : nil
        }
        let requiresHead = prior.map { !candidate.revision.hasSameContent(as: $0.revision) } ?? true
        var cache = prior ?? Cache(revision: candidate.revision)
        try Native.withSnapshot(candidate.url, revision: candidate.revision) { database in
            func read(_ indices: ClosedRange<Int64>) throws -> Page {
                try Self.readPage(database, indices: indices, source: candidate.file.source,
                                  observationDates: observationDates)
            }
            if requiresHead,
               let high = cache.highestIndex,
               let latest = cache.observations.max(by: { $0.value.sample.timestamp < $1.value.sample.timestamp }),
               latest.key < max(0, high - Self.rowRewriteOverlap) {
                // Verify the remembered signal when a rewrite may remove it
                // outside the ordinary overlap.
                cache.apply(try read(latest.key...latest.key))
            }
            if let range = cache.pending.first {
                let backfill = try read(range)
                cache.apply(backfill)
                cache.pending.removeFirst()
                if let remaining = backfill.remaining { cache.pending.insert(remaining, at: 0) }
            }
            if requiresHead {
                let high = cache.highestIndex
                let lower = high.map { max(0, $0 - Self.rowRewriteOverlap) } ?? 0
                var head = try read(lower...Int64.max)
                if let high, (head.highestIndex ?? -1) < high {
                    // An in-place truncation invalidates the retained rows
                    // and queued index ranges.
                    cache = Cache(revision: candidate.revision)
                    if lower > 0 { head = try read(0...Int64.max) }
                }
                cache.apply(head)
                cache.highestIndex = head.highestIndex
                if let remaining = head.remaining {
                    Self.schedule(remaining, cache: &cache)
                }
            }
        }
        cache.revision = candidate.revision
        Self.retainRecentObservations(&cache.observations, since: observationDates.lowerBound)
        cached[candidate.url] = cache
    }

    private static func schedule(_ range: ClosedRange<Int64>, cache: inout Cache) {
        if cache.pending.count >= maximumPendingRangesPerDatabase, let newest = cache.pending.popLast() {
            cache.pending.append(min(newest.lowerBound, range.lowerBound)...max(newest.upperBound, range.upperBound))
        } else {
            cache.pending.append(range)
        }
    }

    private static func retainRecentObservations(_ observations: inout [Int64: Observation], since oldest: Date) {
        let fallback = observations.lazy.filter { $0.value.sample.timestamp < oldest }
            .max { $0.value.sample.timestamp < $1.value.sample.timestamp }
        observations = observations.filter { $0.value.sample.timestamp >= oldest }
        if let fallback { observations[fallback.key] = fallback.value }
    }

    private static func readPage(
        _ database: OpaquePointer, indices: ClosedRange<Int64>, source: PulseSource,
        observationDates: ClosedRange<Date>
    ) throws -> Page {
        var generations: OpaquePointer?
        var steps: OpaquePointer?
        defer {
            sqlite3_finalize(generations)
            sqlite3_finalize(steps)
        }
        let generationSQL = "SELECT idx,data FROM gen_metadata WHERE idx BETWEEN ?1 AND ?2 ORDER BY idx DESC LIMIT ?3;"
        guard sqlite3_prepare_v2(database, generationSQL, -1, &generations, nil) == SQLITE_OK,
              sqlite3_bind_int64(generations, 1, indices.lowerBound) == SQLITE_OK,
              sqlite3_bind_int64(generations, 2, indices.upperBound) == SQLITE_OK,
              sqlite3_bind_int64(generations, 3, Int64(maximumRowsPerRead + 1)) == SQLITE_OK,
              sqlite3_prepare_v2(database, "SELECT metadata FROM steps WHERE idx=?;", -1, &steps, nil) == SQLITE_OK
        else { throw Native.ReadError.sqlite }

        var result = Page(covered: indices)
        var rows = 0
        var lastReadIndex = indices.upperBound
        var stale: (index: Int64, observation: Observation)?
        while true {
            let step = sqlite3_step(generations)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, sqlite3_column_type(generations, 0) == SQLITE_INTEGER
            else { throw Native.ReadError.sqlite }
            let index = sqlite3_column_int64(generations, 0)
            if rows == maximumRowsPerRead {
                result.covered = lastReadIndex...indices.upperBound
                result.remaining = indices.lowerBound...(lastReadIndex - 1)
                break
            }
            rows += 1
            lastReadIndex = index
            result.highestIndex = result.highestIndex ?? index
            guard sqlite3_column_type(generations, 1) != SQLITE_NULL else { continue }
            do {
                guard let row = try readObservation(generations, steps: steps, source: source),
                      row.sample.timestamp <= observationDates.upperBound else { continue }
                if row.sample.timestamp >= observationDates.lowerBound {
                    result.observations[index] = row
                } else if stale.map({ row.sample.timestamp > $0.observation.sample.timestamp }) ?? true {
                    stale = (index, row)
                }
            } catch is AntigravityUsageMetadata.DecodeError {
                continue
            } catch Native.ReadError.invalidMetadata {
                continue
            }
        }
        if let stale { result.observations[stale.index] = stale.observation }
        return result
    }

    private static func readObservation(
        _ generationRow: OpaquePointer?, steps: OpaquePointer?, source: PulseSource
    ) throws -> Observation? {
        let bytes = try Native.blob(generationRow, column: 1, maximumBytes: Native.maximumMetadataBytes)
        guard let generation = try AntigravityUsageMetadata.generation(bytes),
              generation.counts.output > 0 else { return nil }
        guard sqlite3_reset(steps) == SQLITE_OK,
              sqlite3_bind_int64(steps, 1, generation.firstStep) == SQLITE_OK else { throw Native.ReadError.sqlite }
        let status = sqlite3_step(steps)
        if status == SQLITE_DONE { throw Native.ReadError.invalidMetadata }
        guard status == SQLITE_ROW else { throw Native.ReadError.sqlite }
        let metadata = try Native.blob(steps, column: 0, maximumBytes: Native.maximumStepMetadataBytes)
        let interval = try AntigravityUsageMetadata.generationInterval(metadata)
        let sample = TPSSample(timestamp: interval.end, tokenCount: Int(generation.counts.output),
                               durationSeconds: interval.end.timeIntervalSince(interval.start),
                               source: source, model: generation.model)
        return Observation(identity: ContentDigest.sha256(generation.responseID), sample: sample)
    }
}
