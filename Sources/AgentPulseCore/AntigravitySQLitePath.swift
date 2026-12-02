import Darwin
import Foundation

enum AntigravitySQLitePath {
    /// SQLite's NOFOLLOW checks directory components as well as the database.
    /// macOS exposes system paths such as /var through symlinks. Resolve the
    /// parent directory while still requiring the database leaf to be real.
    static func resolvingParent(of file: URL) -> URL? {
        resolvingDirectory(file.deletingLastPathComponent())?.appendingPathComponent(file.lastPathComponent)
    }

    static func resolvingDirectory(_ directory: URL) -> URL? {
        guard let resolved = realpath(directory.path, nil) else { return nil }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }
}
