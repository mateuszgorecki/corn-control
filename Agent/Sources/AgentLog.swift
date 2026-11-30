import Foundation
import os

let logger = Logger(subsystem: "pl.mateusz.corncontrol", category: "agent")

/// Logs to the unified log and, in dev mode, to `agent.log` in the dev directory.
enum AgentLog {
    nonisolated(unsafe) private static var file: FileHandle?
    private static let lock = NSLock()

    static func useFile(_ url: URL) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        lock.withLock { file = FileHandle(forWritingAtPath: url.path) }
    }

    static func say(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        lock.withLock {
            guard let file else { return }
            let stamp = Date().formatted(.iso8601.time(includingFractionalSeconds: true))
            file.seekToEndOfFile()
            file.write(Data("\(stamp) \(message)\n".utf8))
        }
    }
}
