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

        let configuration = CodexRuntimeMetricsConfiguration(
            sessionsDirectories: [], automationRoots: [], databaseURL: root.appendingPathComponent("pulse.sqlite"),
            claudeSessionsDirectory: root.appendingPathComponent("claude-sessions", isDirectory: true),
            claudeProjectsDirectory: root.appendingPathComponent("claude", isDirectory: true),
            antigravityUsageRoots: [cliRoot, desktopRoot]
        )
        let collector = try CodexRuntimeMetricsCollector(
            configuration: configuration, processScanner: NoRuntimeProcesses(), fileChangeMonitor: NoRuntimeFileChanges()
        )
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
