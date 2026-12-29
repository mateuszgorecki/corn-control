import Foundation

// systemd's journal takes the daemon's stdout and stderr (there is no `os.Logger` on Linux).

/// Logs a notice to stdout.
func say(_ message: String) {
    // Written at once, not through C's buffered stdout: the journal gets every line as it happens.
    FileHandle.standardOutput.write(Data((message + "\n").utf8))
}

/// Logs an error to stderr.
func logError(_ message: String) {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
}

/// Logs a detail that only matters when debugging; kept out of the journal unless `CORN_DEBUG` is set.
func logInfo(_ message: String) {
    if ProcessInfo.processInfo.environment["CORN_DEBUG"] != nil { say(message) }
}
