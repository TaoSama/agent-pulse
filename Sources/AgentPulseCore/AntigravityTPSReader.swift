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
        let revision: AntigravityUsageCollector.Revision
        let highestIndex: Int64?
        var observations: [Int64: Observation]
        let latestObservation: Observation?
    }

    private struct Tail {
        var observations: [Int64: Observation] = [:]
        var highestIndex: Int64?
        var lowestIndex: Int64?
        var latestObservation: Observation?
    }

    private typealias Native = AntigravityUsageCollector
    private static let maximumDatabasesPerPoll = 8
    private static let maximumRowsPerRead = 256
    private static let rowRewriteOverlap: Int64 = 16
    private static let signalHistorySeconds = CodexRuntimeMetricsConfiguration.staleAfterSeconds
    private static let responseIdentityRetention: TimeInterval = 15 * 60
    private static let maximumCachedResponsesPerDatabase = 2_048
    private static let modifiedTimeGrace: TimeInterval = 60
    private static let discoveryInterval: TimeInterval = 5
    private var previousRoots: [URL] = []
    private var lastDiscovery: Date?
    private var recentFiles: [DatabaseFile] = []
    private var cached: [URL: Cache] = [:]
    private var lastAttempt: [URL: Date] = [:]

    mutating func scan(roots: [URL], now: Date) -> Result {
        let oldestObservation = now.addingTimeInterval(-Self.responseIdentityRetention)
        let oldestModification = now.addingTimeInterval(-Self.signalHistorySeconds - Self.modifiedTimeGrace)
        let farthestFuture = now.addingTimeInterval(CodexRuntimeMetricsConfiguration.futureTimestampToleranceSeconds)
        let candidates = candidates(roots: roots, now: now, oldestModification: oldestModification)
        let changes = candidates.filter { candidate in
            guard let prior = cached[candidate.url] else { return true }
            return !candidate.revision.hasSameContent(as: prior.revision)
        }.sorted { left, right in
            let leftAttempt = lastAttempt[left.url] ?? .distantPast
            let rightAttempt = lastAttempt[right.url] ?? .distantPast
            if leftAttempt != rightAttempt { return leftAttempt < rightAttempt }
            return Self.newer(left, than: right)
        }
        for candidate in changes.prefix(Self.maximumDatabasesPerPoll) {
            lastAttempt[candidate.url] = now
            do {
                try refresh(candidate, oldestObservation: oldestObservation, farthestFuture: farthestFuture)
            } catch {
                // The old coherent snapshot stays usable for the current
                // window. A failed revision is eligible again next poll.
                continue
            }
        }

        var unique: [String: Observation] = [:]
        for url in Array(cached.keys) {
            guard var cache = cached[url] else { continue }
            if let observation = cache.latestObservation {
                Self.updateUnique(&unique, with: observation, farthestFuture: farthestFuture)
            }
            cache.observations = cache.observations.filter { $0.value.sample.timestamp >= oldestObservation }
            for row in cache.observations.values {
                Self.updateUnique(&unique, with: row, farthestFuture: farthestFuture)
            }
            cached[url] = cache
        }
        let windowStart = now.addingTimeInterval(-TPSWindow.windowSeconds)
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

    private mutating func refresh(_ candidate: Candidate, oldestObservation: Date, farthestFuture: Date) throws {
        var prior = cached[candidate.url].flatMap {
            $0.revision.database.identity == candidate.revision.database.identity ? $0 : nil
        }
        let tail = try Native.withSnapshot(candidate.url, revision: candidate.revision) { database in
            if let high = prior?.highestIndex, high >= Self.rowRewriteOverlap {
                let rows = try Self.readTail(database, startingAt: high - Self.rowRewriteOverlap, source: candidate.file.source,
                                             oldestObservation: oldestObservation, farthestFuture: farthestFuture)
                if let latest = rows.highestIndex, latest >= high { return rows }
                // The same inode can be truncated or rewritten in place.
                prior = nil
            }
            return try Self.readTail(database, startingAt: 0, source: candidate.file.source,
                                     oldestObservation: oldestObservation, farthestFuture: farthestFuture)
        }
        let retained = prior?.observations.filter { index, _ in
            tail.lowestIndex.map { index < $0 } ?? false
        } ?? [:]
        var observations = retained.merging(tail.observations) { _, new in new }
        if observations.count > Self.maximumCachedResponsesPerDatabase {
            let keep = Set(observations.keys.sorted(by: >).prefix(Self.maximumCachedResponsesPerDatabase))
            observations = observations.filter { keep.contains($0.key) }
        }
        let latest = tail.latestObservation ?? prior?.latestObservation
        cached[candidate.url] = Cache(revision: candidate.revision, highestIndex: tail.highestIndex,
                                      observations: observations, latestObservation: latest)
    }

    private static func readTail(
        _ database: OpaquePointer, startingAt lowerIndex: Int64, source: PulseSource,
        oldestObservation: Date, farthestFuture: Date
    ) throws -> Tail {
        var generations: OpaquePointer?
        var steps: OpaquePointer?
        defer {
            sqlite3_finalize(generations)
            sqlite3_finalize(steps)
        }
        let generationSQL = "SELECT idx,data FROM gen_metadata WHERE idx >= ?1 ORDER BY idx DESC LIMIT ?2;"
        guard sqlite3_prepare_v2(database, generationSQL, -1, &generations, nil) == SQLITE_OK,
              sqlite3_bind_int64(generations, 1, lowerIndex) == SQLITE_OK,
              sqlite3_bind_int64(generations, 2, Int64(maximumRowsPerRead)) == SQLITE_OK,
              sqlite3_prepare_v2(database, "SELECT metadata FROM steps WHERE idx=?;", -1, &steps, nil) == SQLITE_OK
        else { throw Native.ReadError.sqlite }

        var result = Tail()
        while true {
            let step = sqlite3_step(generations)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW, sqlite3_column_type(generations, 0) == SQLITE_INTEGER
            else { throw Native.ReadError.sqlite }
            let index = sqlite3_column_int64(generations, 0)
            result.highestIndex = result.highestIndex ?? index
            result.lowestIndex = index
            guard sqlite3_column_type(generations, 1) != SQLITE_NULL else { continue }
            do {
                guard let row = try readObservation(generations, steps: steps, source: source),
                      row.sample.timestamp <= farthestFuture else { continue }
                if result.latestObservation.map({ row.sample.timestamp > $0.sample.timestamp }) ?? true {
                    result.latestObservation = row
                }
                if row.sample.timestamp >= oldestObservation { result.observations[index] = row }
            } catch is AntigravityUsageMetadata.DecodeError {
                continue
            } catch Native.ReadError.invalidMetadata {
                continue
            }
        }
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
