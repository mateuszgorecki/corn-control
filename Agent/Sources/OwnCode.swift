import Security

/// This process's code signature against its file on disk.
enum OwnCode {
    /// Whether the code that runs no longer matches the executable on disk (an update replaced it). The daemon
    /// checks every XPC connection against our team's code requirement, which reads the file, so it refuses
    /// every request of such a process.
    static func changedOnDisk() -> Bool {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        return SecCodeCheckValidity(code, [], nil) == errSecCSStaticCodeChanged
    }
}
