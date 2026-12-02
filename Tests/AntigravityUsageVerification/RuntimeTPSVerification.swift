import AgentPulseCore
import Foundation
import SQLite3

extension AntigravityUsageVerification {
    static func verifyRuntimeTPS() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("antigravity-runtime-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: root) }
            catch { NSLog("Antigravity runtime fixture cleanup failed: %@", String(describing: error)) }
        }
        let cliRoot = root.appendingPathComponent("antigravity-cli", isDirectory: true)
        let desktopRoot = root.appendingPathComponent("antigravity", isDirectory: true)
        let cli = try fixtureDatabase(in: cliRoot, name: "cli")
        defer { sqlite3_close(cli) }
        let desktop = try fixtureDatabase(in: desktopRoot, name: "desktop")
        defer { sqlite3_close(desktop) }
        let base = UInt64(Date().timeIntervalSince1970)
        let now = Date(timeIntervalSince1970: Double(base))
        let cliModel = "fixture-antigravity-cli"
        let desktopModel = "fixture-antigravity-desktop"
        try insertGeneration(cli, index: 1, response: "old-response", input: 1_000,
                             model: cliModel, createdAt: base - 361, responseOutput: 20_000,
                             generationInterval: (base - 361)...(base - 360))
        for (database, index) in [(cli, UInt64(2)), (desktop, UInt64(1))] {
            try insertGeneration(database, index: index, response: "mirrored-response", input: 2_000,
                                 model: cliModel, createdAt: base - 6, responseOutput: 120,
                                 generationInterval: (base - 5)...(base - 1))
        }

        let collector = try runtimeCollector(in: root, profiles: [cliRoot, desktopRoot])
        let cold = try await collector.scan(at: now).liveRate
        try requireTPS(cold.state == .live && cold.tokensInWindow == 120
                       && cold.tps == 120.0 / Double(LiveRateSample.windowSeconds),
                       "cold sampling includes recent visible output only and folds mirrors")
        try requireTPS(cold.modelTokensInWindow == [cliModel: 120] && cold.tokensInShortWindow == 120
                       && cold.tokensInLastSecond == 0,
                       "the native generation interval controls attribution and short/strict windows")

        try insertGeneration(desktop, index: 2, response: "new-response", input: 3_000,
                             model: desktopModel, createdAt: base - 10, responseOutput: 60,
                             generationInterval: base...(base + 1))
        let next = now.addingTimeInterval(1)
        let changed = try await collector.scan(at: next).liveRate
        try requireTPS(changed.tokensInWindow == 180 && changed.tps == 1
                       && changed.modelTokensInWindow == [cliModel: 120, desktopModel: 60],
                       "a new WAL generation contributes immediately to the total and its model")
        try requireTPS(changed.tokensInShortWindow == 150
                       && changed.modelTokensInShortWindow == [cliModel: 90, desktopModel: 60]
                       && changed.tokensInLastSecond == 60
                       && changed.modelTokensInLastSecond == [desktopModel: 60],
                       "the five-second window apportions overlap and the preceding second avoids replay")
        let repeated = try await collector.scan(at: next).liveRate
        try requireTPS(repeated == changed, "repeated SQLite observations cannot duplicate output")

        try insertGeneration(cli, index: 3, response: "timestamp-only-response", input: 4_000,
                             model: cliModel, createdAt: base + 1, responseOutput: 30)
        let fallbackTime = next.addingTimeInterval(1)
        let fallback = try await collector.scan(at: fallbackTime)
        try requireTPS(fallback.liveRate.modelTokensInWindow == [cliModel: 150, desktopModel: 60]
                       && fallback.liveRate.modelTokensInLastSecond == [cliModel: 30]
                       && fallback.history.last == fallback.liveRate,
                       "older metadata uses its creation instant and reaches the chart history")
        let expired = try await collector.scan(
            at: fallbackTime.addingTimeInterval(Double(LiveRateSample.windowSeconds + 1))
        ).liveRate
        try requireTPS(expired.state == .zero && expired.tokensInWindow == 0
                       && expired.modelTokensInWindow.isEmpty,
                       "a completed Antigravity generation ages out of the fixed TPS window")
    }

    static func verifyRuntimeScannerRegressions() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("antigravity-runtime-updates-" + UUID().uuidString, isDirectory: true)
        defer {
            do { try FileManager.default.removeItem(at: root) }
            catch { NSLog("Antigravity runtime fixture cleanup failed: %@", String(describing: error)) }
        }
        let cliRoot = root.appendingPathComponent("antigravity-cli", isDirectory: true)
        let database = try fixtureDatabase(in: cliRoot, name: "updates")
        defer { sqlite3_close(database) }
        let base = UInt64(Date().timeIntervalSince1970)
        let now = Date(timeIntervalSince1970: Double(base))
        let collector = try runtimeCollector(in: root, profiles: [cliRoot])
        let model = "fixture-antigravity-update"

        try insertGeneration(database, index: 1, response: "discarded-response", input: 100,
                             model: model, createdAt: base - 3, responseOutput: 12,
                             generationInterval: (base - 2)...(base - 1))
        let original = try await collector.scan(at: now).liveRate
        try requireTPS(original.tokensInWindow == 12, "the deleted-response fixture must first be observed")
        try exec(database, "DELETE FROM gen_metadata WHERE idx=1; DELETE FROM steps WHERE idx=1;")
        let deleted = try await collector.scan(at: now.addingTimeInterval(1)).liveRate
        try requireTPS(deleted.state == .noData && deleted.latestSignalAt == nil,
                       "deleting the only generation removes both output and signal freshness")

        try insertGeneration(database, index: 32, response: "future-response", input: 100,
                             model: model, createdAt: base + 13, responseOutput: 40,
                             generationInterval: (base + 14)...(base + 15))
        let tooEarly = try await collector.scan(at: now.addingTimeInterval(2)).liveRate
        try requireTPS(tooEarly.state == .noData && tooEarly.latestSignalAt == nil,
                       "output beyond the future tolerance cannot appear early")
        let nowEligible = try await collector.scan(at: now.addingTimeInterval(16)).liveRate
        try requireTPS(nowEligible.modelTokensInWindow == [model: 40]
                       && nowEligible.latestSignalAt == now.addingTimeInterval(15),
                       "a future generation becomes eligible without a SQLite revision change")

        let burstCount: UInt64 = 300
        let first = UInt64(33)
        let last = first + burstCount - 1
        let firstModel = "fixture-antigravity-burst-early"
        let lastModel = "fixture-antigravity-burst-late"
        let boundaryModels = [first: firstModel, last: lastModel]
        for index in first...last {
            try insertGeneration(database, index: index, response: "burst-\(index)", input: 100,
                                 model: boundaryModels[index] ?? model, createdAt: base + 15, responseOutput: 1,
                                 generationInterval: (base + 16)...(base + 17))
        }
        let immediate = try await collector.scan(at: now.addingTimeInterval(17)).liveRate
        try requireTPS(immediate.modelTokensInWindow[lastModel] == 1,
                       "the newest generation surfaces on the next poll during a burst")
        let caughtUp = try await collector.scan(at: now.addingTimeInterval(18)).liveRate
        let expectedModels = [model: 40 + Double(burstCount - 2), firstModel: 1, lastModel: 1]
        try requireTPS(caughtUp.tokensInWindow == 40 + Double(burstCount)
                       && caughtUp.modelTokensInWindow == expectedModels,
                       "bounded scans must resume through every new generation when a burst exceeds one page")
        let unchanged = try await collector.scan(at: now.addingTimeInterval(19)).liveRate
        try requireTPS(unchanged.modelTokensInWindow == caughtUp.modelTokensInWindow,
                       "a completed burst must not be added again on an unchanged database")

        let additionalCount: UInt64 = 1_800
        for index in (last + 1)...(last + additionalCount) {
            try insertGeneration(database, index: index, response: "burst-\(index)", input: 100,
                                 model: model, createdAt: base + 19, responseOutput: 1,
                                 generationInterval: (base + 20)...(base + 21))
        }
        var denseWindow = unchanged
        for second in 21...30 {
            denseWindow = try await collector.scan(at: now.addingTimeInterval(Double(second))).liveRate
        }
        try requireTPS(denseWindow.tokensInWindow == 40 + Double(burstCount + additionalCount),
                       "identity cache limits must not evict responses from the live window")
    }

    private static func runtimeCollector(in root: URL, profiles: [URL]) throws -> CodexRuntimeMetricsCollector {
        let configuration = CodexRuntimeMetricsConfiguration(
            sessionsDirectories: [], automationRoots: [], databaseURL: root.appendingPathComponent("pulse.sqlite"),
            claudeSessionsDirectory: root.appendingPathComponent("claude-sessions", isDirectory: true),
            claudeProjectsDirectory: root.appendingPathComponent("claude", isDirectory: true),
            antigravityUsageRoots: profiles
        )
        return try CodexRuntimeMetricsCollector(
            configuration: configuration, processScanner: NoRuntimeProcesses(), fileChangeMonitor: NoRuntimeFileChanges()
        )
    }

    private static func requireTPS(_ value: Bool, _ message: String) throws {
        guard value else { throw AntigravityRuntimeFailure.assertion(message) }
    }
}

private enum AntigravityRuntimeFailure: Error {
    case assertion(String)
}

private struct NoRuntimeProcesses: ProcessScanning {
    func scan() throws -> [RunningProcess] { [] }
}

private struct NoRuntimeFileChanges: RuntimeFileChangeMonitoring {
    func takeChanges() -> RuntimeFileChanges { RuntimeFileChanges() }
}
