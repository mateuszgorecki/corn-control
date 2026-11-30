import AppKit
import CornCore

/// What one scan of a browser's tabs found and did.
struct ScanResult: Sendable {
    enum Status: Sendable {
        /// The browser answered (even "no window").
        case answered
        /// The browser didn't answer: not running, busy or the Automation prompt is still open.
        case noAnswer(String)
        /// Tier 1 can't work: the script doesn't compile or Automation was denied.
        case unavailable(String)
    }

    var status: Status
    /// `(original, block page)` for every tab that was sent to the block page.
    var redirected: [(String, String)] = []
}

/// Runs the compiled tier-1 scripts. Every script is compiled once per browser and only touched on
/// one serial queue, so the main thread never waits for an Apple Event.
final class TabScanner: @unchecked Sendable {
    private let queue = DispatchQueue(label: "pl.mateusz.corncontrol.agent.scripts")
    /// Compiled scripts per bundle ID; touched on `queue` only.
    private var scripts: [String: NSAppleScript] = [:]

    /// Reads the front tab (or all tabs) of `bundleID`, sends tabs that `policy` blocks to the block page
    /// and calls `done` on the main actor.
    func scan(bundleID: String, access: TabAccess, allTabs: Bool, policy: EffectivePolicy, page: BlockPage,
              done: @escaping @MainActor @Sendable (ScanResult) -> Void) {
        queue.async { [self] in
            let result = scanNow(bundleID: bundleID, access: access, allTabs: allTabs, policy: policy, page: page)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(result) } }
        }
    }

    private func scanNow(bundleID: String, access: TabAccess, allTabs: Bool, policy: EffectivePolicy, page: BlockPage) -> ScanResult {
        let script: NSAppleScript
        switch compiled(bundleID: bundleID, access: access) {
        case let .success(s): script = s
        case let .failure(e): return ScanResult(status: .unavailable("script doesn't compile: \(e)"))
        }
        var result = ScanResult(status: .answered)
        if allTabs {
            let urls: NSAppleEventDescriptor
            switch call(script, TabScript.allURLs, []) {
            case let .success(d): urls = d
            case let .failure(e): return ScanResult(status: e.status)
            }
            for w in stride(from: 1, through: urls.numberOfItems, by: 1) {
                guard let tabs = urls.atIndex(w) else { continue }
                for t in stride(from: 1, through: tabs.numberOfItems, by: 1) {
                    guard let url = tabs.atIndex(t)?.stringValue, let target = policy.redirect(url, to: page) else { continue }
                    let args = [NSAppleEventDescriptor(int32: Int32(w)), NSAppleEventDescriptor(int32: Int32(t)),
                                NSAppleEventDescriptor(string: url), NSAppleEventDescriptor(string: target)]
                    if case .success(let d) = call(script, TabScript.replaceTab, args), d.booleanValue {
                        result.redirected.append((url, target))
                    }
                }
            }
        } else {
            let url: String
            switch call(script, TabScript.frontURL, []) {
            case let .success(d): url = d.stringValue ?? ""
            case let .failure(e): return ScanResult(status: e.status)
            }
            if let target = policy.redirect(url, to: page),
               case .success(let d) = call(script, TabScript.replaceFront, [NSAppleEventDescriptor(string: url), NSAppleEventDescriptor(string: target)]),
               d.booleanValue {
                result.redirected.append((url, target))
            }
        }
        return result
    }

    private func compiled(bundleID: String, access: TabAccess) -> Result<NSAppleScript, ScriptError> {
        if let s = scripts[bundleID] { return .success(s) }
        guard let script = NSAppleScript(source: TabScript.source(bundleID: bundleID, access: access)) else {
            return .failure(ScriptError(number: 0, message: "NSAppleScript refused the source"))
        }
        var info: NSDictionary?
        guard script.compileAndReturnError(&info) else { return .failure(ScriptError(info)) }
        scripts[bundleID] = script
        return .success(script)
    }

    /// Calls a handler of `script` with positional parameters.
    private func call(_ script: NSAppleScript, _ handler: String, _ args: [NSAppleEventDescriptor]) -> Result<NSAppleEventDescriptor, ScriptError> {
        let params = NSAppleEventDescriptor.list()
        for (i, a) in args.enumerated() { params.insert(a, at: i + 1) }
        let event = NSAppleEventDescriptor(eventClass: fourCC("ascr"), eventID: fourCC("psbr"),
                                           targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: handler), forKeyword: fourCC("snam"))
        event.setParam(params, forKeyword: fourCC("----"))
        var info: NSDictionary?
        let reply = script.executeAppleEvent(event, error: &info)
        if let info { return .failure(ScriptError(info)) }
        return .success(reply)
    }
}

struct ScriptError: Error, CustomStringConvertible {
    var number: Int
    var message: String

    init(number: Int, message: String) {
        self.number = number
        self.message = message
    }

    init(_ info: NSDictionary?) {
        number = (info?[NSAppleScript.errorNumber] as? Int) ?? 0
        message = (info?[NSAppleScript.errorMessage] as? String) ?? "unknown error"
    }

    var description: String { "\(message) (\(number))" }

    /// errAEEventNotPermitted: the user denied Automation for this browser.
    static let notPermitted = -1743
    /// The target didn't answer in time, quit, or the connection broke.
    static let noAnswerCodes: Set<Int> = [-1712, -600, -609, -903]

    var status: ScanResult.Status {
        if number == Self.notPermitted { return .unavailable("Automation denied") }
        if Self.noAnswerCodes.contains(number) { return .noAnswer(description) }
        // Any other error (no window, odd tab) means the browser did answer.
        return .answered
    }
}

func fourCC(_ s: String) -> UInt32 {
    s.utf8.reduce(0) { $0 << 8 | UInt32($1) }
}
