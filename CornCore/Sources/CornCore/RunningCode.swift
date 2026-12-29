import Foundation
#if canImport(Security)
import Security
#endif

#if canImport(Security)

/// A running process's code against the file at its path. The production daemon checks every XPC connection
/// against our team's code requirement, and that check reads the code on disk: once an update replaced the
/// executable, or moved a whole new bundle over the old one (the old one deleted, as an updater does), the
/// running process no longer matches anything on disk and every request of it is refused.
public enum RunningCode {
    /// Whether the code that process `pid` runs no longer matches its file on disk, or its file is gone.
    /// False when it matches or can't be read for another reason.
    public static func changedOnDisk(pid: Int32) -> Bool {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        let copied = SecCodeCopyGuestWithAttributes(nil, attributes, [], &code)
        return changed(copied: copied, validity: code.map { SecCodeCheckValidity($0, [], nil) })
    }

    /// Whether this process's own code no longer matches its file on disk, or its file is gone.
    public static func ownChangedOnDisk() -> Bool {
        var code: SecCode?
        let copied = SecCodeCopySelf([], &code)
        return changed(copied: copied, validity: code.map { SecCodeCheckValidity($0, [], nil) })
    }

    /// `ENOENT` as a Security status (`kPOSIXErrorBase` + `ENOENT`): the code's file is not on disk.
    static let fileNotFound = OSStatus(100_000 + ENOENT)

    /// Reads the outcome of copying the code (`copied`) and checking it (`validity`, nil when not copied).
    public static func changed(copied: OSStatus, validity: OSStatus?) -> Bool {
        let gone: Set<OSStatus> = [fileNotFound, errSecCSStaticCodeNotFound]
        if gone.contains(copied) { return true }
        guard copied == errSecSuccess, let validity else { return false }
        return validity == errSecCSStaticCodeChanged || gone.contains(validity)
    }
}

#else

/// A running process's code against the file at its path. On Linux the kernel tells: once an update has
/// replaced or deleted the file a process runs from, `/proc/<pid>/exe` names it with a " (deleted)" suffix.
public enum RunningCode {
    /// Whether the code that process `pid` runs no longer matches its file on disk, or its file is gone.
    /// False when it matches or can't be read for another reason.
    public static func changedOnDisk(pid: Int32) -> Bool {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe") else {
            return false
        }
        return changed(exeLink: target)
    }

    /// Whether this process's own code no longer matches its file on disk, or its file is gone.
    public static func ownChangedOnDisk() -> Bool { changedOnDisk(pid: getpid()) }

    /// Reads the target of the `/proc/<pid>/exe` link.
    static func changed(exeLink target: String) -> Bool { target.hasSuffix(" (deleted)") }
}

#endif
