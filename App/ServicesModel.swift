import AppKit
import CornCore
import ServiceManagement
import SwiftUI

/// The daemon and the agent as `SMAppService` services: registers them on launch when they aren't yet,
/// and re-reads their state whenever the app becomes active (e.g. back from System Settings) and every few
/// seconds. `enabled` only means allowed: macOS may leave an approved agent unstarted until the next login,
/// so the app asks launchd whether the agent runs and, when it doesn't, starts it (`AgentStart`).
/// Dev mode (`--dev DIR`) manages nothing: the dev daemon and agent are started by hand.
/// Both are unregistered only once the daemon says it is uninstalled (`UninstallStatus.done`): removing
/// the daemon any earlier would bypass the locks.
@MainActor @Observable
final class ServicesModel {
    struct Service: Identifiable {
        let id: String
        /// What the user sees: "Daemon" or "Agent".
        let title: String
        let service: SMAppService
        var state: ServiceState
        /// Why the last registration (or, for the agent, the last start) failed, in words; `nil` after a success.
        var problem: String?
        /// The agent only: whether launchd runs it, `nil` before the app asked.
        var run: JobRun?

        /// The line after the title: the `SMAppService` state, for the agent also whether it runs.
        var line: String { id == "agent" ? state.agentLine(run: run) : state.summary }
        /// Allowed and, for the agent, running.
        var isUp: Bool { state == .enabled && (id != "agent" || run?.isRunning == true) }
    }

    /// Whether this app instance manages the services (production) or not (dev mode).
    let managed: Bool
    private(set) var services: [Service] = []
    private var didLogStates = false
    /// This launch registered a service that wasn't registered: then a daemon that says it is uninstalled
    /// is one the user started again, and the app waits for them instead of unregistering it at once.
    private(set) var registeredThisLaunch = false
    /// Why the last unregister failed, per service; empty after a success.
    private(set) var unregisterProblems: [String] = []
    /// Both services were unregistered after the uninstall.
    private(set) var unregistered = false

    /// Ways of starting the agent tried since it last ran (cleared when it runs or the user asks again).
    private var startsTried: Set<AgentStart> = []
    private var poll: Timer?
    /// The agent check running off the main thread (launchctl, a start and its wait), if any.
    private var agentCheck: Task<Void, Never>?
    /// A refresh came in while a check ran: check once more when it ends.
    private var checkAgain = false

    nonisolated static let daemonPlist = "pl.mateusz.corncontrol.daemon.plist"
    nonisolated static let agentPlist = "pl.mateusz.corncontrol.agent.plist"
    /// The agent's launchd label (`Label` in its plist).
    nonisolated static let agentLabel = "pl.mateusz.corncontrol.agent"
    /// How often the app re-reads the services' state while its process runs.
    static let pollInterval: TimeInterval = 5

    init(managed: Bool) {
        self.managed = managed
        guard managed else { return }
        services = [
            Service(id: "daemon", title: "Daemon", service: .daemon(plistName: Self.daemonPlist), state: .notRegistered),
            Service(id: "agent", title: "Agent", service: .agent(plistName: Self.agentPlist), state: .notRegistered),
        ]
        refresh()
        registerMissing()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        // Approval happens in System Settings, often without coming back to this app: keep looking.
        poll = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    /// Every managed service is allowed to run, and the agent runs.
    var allRunning: Bool { services.allSatisfy(\.isUp) }

    /// The agent is allowed but launchd doesn't run it.
    var agentStalled: Bool { services.contains { $0.id == "agent" && $0.state == .enabled && $0.run?.isRunning == false } }

    /// Some service waits for the user in System Settings → Login Items.
    var needsApproval: Bool { services.contains { $0.state.needsApproval } }

    /// Re-reads each service's state, then (off the main thread) asks launchd whether the agent runs and
    /// starts an allowed agent that doesn't; the result is published here on the main actor.
    func refresh() {
        guard managed else { return }
        readStates()
        checkAgent()
    }

    /// The `SMAppService` states only; the agent's launchd state comes from `checkAgent()`.
    private func readStates() {
        for i in services.indices {
            let state = ServiceState(rawStatus: services[i].service.status.rawValue)
            if state != services[i].state || !didLogStates {
                Self.note("service \(services[i].id): \(state.summary)")
            }
            // A new agent state (approval above all) starts a fresh round of attempts; the daemon's doesn't.
            if services[i].id == "agent", state != services[i].state { startsTried = [] }
            services[i].state = state
            if services[i].id == "agent", state != .enabled { services[i].run = nil }
            if services[i].state == .requiresApproval || (services[i].state == .enabled && services[i].run?.isRunning != false) {
                services[i].problem = nil
            }
        }
        didLogStates = true
    }

    /// Starts one agent check, or asks for another one after the check that is running.
    private func checkAgent() {
        guard agentCheck == nil else { checkAgain = true; return }
        agentCheck = Task { [weak self] in
            await self?.runAgentCheck()
            guard let self else { return }
            agentCheck = nil
            if checkAgain {
                checkAgain = false
                checkAgent()
            }
        }
    }

    /// Reads launchd off the main thread and, for an allowed agent that doesn't run, tries the next way of
    /// starting it, one per check, so the following check sees its effect; once every way was tried, the
    /// line says to log out and back in.
    private func runAgentCheck() async {
        guard let i = services.firstIndex(where: { $0.id == "agent" }), services[i].state == .enabled else { return }
        let run = await Self.offMain { Self.agentRun() }
        publish(run, at: i)
        guard let run = services[i].run else { return }  // no longer enabled meanwhile
        guard let step = AgentStart.next(service: services[i].state, run: run, tried: startsTried) else {
            if !run.isRunning, !startsTried.isEmpty, services[i].problem == nil {
                services[i].problem = "macOS didn't start it; log out and back in"
            }
            return
        }
        startsTried.insert(step)
        let result = await Self.offMain { Self.perform(step) }
        readStates()
        publish(result.run, at: i)
        if !(services[i].run?.isRunning ?? false), let failure = result.failure {
            services[i].problem = "couldn't start it: \(failure); log out and back in"
        }
    }

    /// Takes launchd's word on the agent, unless its service stopped being allowed while launchd was asked.
    private func publish(_ run: JobRun, at i: Int) {
        guard services[i].state == .enabled else { services[i].run = nil; return }
        if run != services[i].run, !(run.isRunning && services[i].run?.isRunning == true) {
            Self.note("agent run: \(services[i].state.agentLine(run: run))")
        }
        if run.isRunning {
            startsTried = []
            services[i].problem = nil
        }
        services[i].run = run
    }

    /// Starts the agent again from the first way, after the user asked to.
    func startAgent() {
        startsTried = []
        refresh()
    }

    /// Runs blocking work (launchctl, ServiceManagement calls, the wait for the agent) off the main thread.
    nonisolated static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .userInitiated) { work() }.value
    }

    /// Runs one way of starting the agent and waits up to 3 s for launchd to run it; returns why it failed,
    /// in words (`nil` when the way itself went through), and launchd's state afterwards. Blocks: call it off
    /// the main thread. Each step goes to the log and stdout (`--restart-agent-service`).
    nonisolated static func perform(_ step: AgentStart) -> (failure: String?, run: JobRun) {
        note("agent start: \(step.rawValue)")
        var failure: String?
        switch step {
        case .reregister:
            // The agent only, never the daemon: unregistering the daemon would bypass the locks.
            let agent = SMAppService.agent(plistName: agentPlist)
            do {
                try agent.unregister()
                note("agent start: unregistered; now \(ServiceState(rawStatus: agent.status.rawValue).summary)")
            } catch {
                // Go on: register() alone may still load it.
                note("agent start: unregister failed: \(describe(error)) (\(error))", error: true)
            }
            do {
                try agent.register()
                note("agent start: registered; now \(ServiceState(rawStatus: agent.status.rawValue).summary)")
            } catch {
                failure = describe(error)
            }
        case .kickstart:
            let r = launchctl("kickstart", "\(guiDomain)/\(agentLabel)")
            if r.status != 0 { failure = "launchctl kickstart: \(lastLine(r.output, status: r.status))" }
        }
        if let failure {
            note("agent start \(step.rawValue) failed: \(failure)", error: true)
            return (failure, agentRun())
        }
        let run = waitForAgent(seconds: 3)
        note("agent start \(step.rawValue): launchd says \(ServiceState.enabled.agentLine(run: run))")
        return (nil, run)
    }

    /// Polls launchd for up to `seconds` until the agent runs; returns the last state it read. Blocks.
    nonisolated static func waitForAgent(seconds: Double) -> JobRun {
        var run = agentRun()
        let until = Date().addingTimeInterval(seconds)
        while !run.isRunning, Date() < until {
            Thread.sleep(forTimeInterval: 0.25)
            run = agentRun()
        }
        return run
    }

    /// Whether launchd runs the agent in this user's session. Blocks on launchctl.
    nonisolated static func agentRun() -> JobRun {
        let r = launchctl("print", "\(guiDomain)/\(agentLabel)")
        return JobRun(printStatus: r.status, output: r.output)
    }

    /// The live check's start path (`--restart-agent-service`): reads the agent's state, runs each way of
    /// starting it that applies, once, and prints every step to stdout; `true` only when the agent runs.
    static func restartAgentService() -> Bool {
        let agent = SMAppService.agent(plistName: agentPlist)
        var tried: Set<AgentStart> = []
        while true {
            let state = ServiceState(rawStatus: agent.status.rawValue)
            let run = agentRun()
            note("restart-agent-service: service \(state.summary); launchd: \(ServiceState.enabled.agentLine(run: run))")
            if run.isRunning { return true }
            guard let step = AgentStart.next(service: state, run: run, tried: tried) else {
                let why = state == .enabled ? "nothing left to try" : "the agent isn't allowed to run (\(state.summary))"
                note("restart-agent-service: \(why); the agent doesn't run", error: true)
                return false
            }
            tried.insert(step)
            _ = perform(step)
        }
    }

    /// The user's launchd session domain.
    nonisolated static var guiDomain: String { "gui/\(getuid())" }

    /// Runs `/bin/launchctl` and returns its exit status and combined output.
    nonisolated static func launchctl(_ args: String...) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private nonisolated static func lastLine(_ output: String, status: Int32) -> String {
        output.split(whereSeparator: \.isNewline).last.map(String.init) ?? "exit \(status)"
    }

    /// Registers each service that isn't registered yet; a failure is kept in words next to its service.
    func registerMissing() {
        for i in services.indices where services[i].state.needsRegistration {
            do {
                try services[i].service.register()
                registeredThisLaunch = true
                services[i].problem = nil
                Self.note("registered \(services[i].id)")
            } catch {
                let text = Self.describe(error)
                services[i].problem = text
                Self.note("register \(services[i].id) failed: \(text) (\(error))", error: true)
            }
        }
        refresh()
    }

    /// Unregisters both services after the daemon said it is uninstalled (never call it before: removing
    /// the daemon would bypass the locks).
    func unregisterAfterUninstall() {
        guard managed, !unregistered else { return }
        unregisterProblems = Self.unregisterAll()
        unregistered = unregisterProblems.isEmpty
        refresh()
    }

    /// Unregisters the daemon and the agent; returns what failed, in words (empty when both went). Each
    /// result is also written to stdout for the live test (`App/Tests/services-live.sh`).
    static func unregisterAll() -> [String] {
        var problems: [String] = []
        for (name, service) in [("daemon", SMAppService.daemon(plistName: daemonPlist)), ("agent", SMAppService.agent(plistName: agentPlist))] {
            do {
                try service.unregister()
                let after = ServiceState(rawStatus: service.status.rawValue)
                note("unregister \(name): done; now \(after.summary)")
                // Still enabled or waiting for approval means macOS kept it registered.
                if !after.needsRegistration { problems.append("\(name): still \(after.summary)") }
            } catch {
                note("unregister \(name): \(describe(error)) (\(error)); now \(ServiceState(rawStatus: service.status.rawValue).summary)",
                     error: true)
                problems.append("\(name): \(describe(error))")
            }
        }
        return problems
    }

    /// Logs a service event, and writes it to stdout unbuffered (the live test reads it through `open --stdout`).
    nonisolated static func note(_ text: String, error: Bool = false) {
        if error { log.error("\(text, privacy: .public)") } else { log.notice("\(text, privacy: .public)") }
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    /// Opens System Settings → Login Items, where the user allows the daemon and the agent.
    func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// The error in words: ServiceManagement codes get our text, anything else macOS's own description.
    nonisolated static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == "SMAppServiceErrorDomain" || ns.domain == NSOSStatusErrorDomain, let text = serviceErrorText(code: ns.code) {
            return text
        }
        return ns.localizedDescription
    }
}

/// One line per service with its state, its last error and, while approval is pending, a way to System Settings;
/// then whether `cornctl` works in Terminal, as the daemon's polled status reports it.
struct ServicesView: View {
    let model: ServicesModel
    /// The link state from the daemon's last status, `nil` before it answered.
    let commandLink: CommandLink.State?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(model.services) { s in
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: s.isUp ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .foregroundStyle(s.isUp ? .green : .orange)
                    Text("\(s.title): \(s.line)")
                        .accessibilityIdentifier("service.\(s.id)")
                    if let problem = s.problem {
                        Text("(\(problem))").foregroundStyle(.red)
                    }
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: commandLink == .linked ? "terminal.fill" : "terminal")
                    .foregroundStyle(commandLink == .linked ? .green : .secondary)
                Text(verbatim: CommandLink.State.line(reported: commandLink))
                    .accessibilityIdentifier("service.cornctl")
            }
            if model.needsApproval || !model.allRunning {
                HStack {
                    if model.needsApproval {
                        Button("Open Login Items…") { model.openLoginItems() }
                            .accessibilityIdentifier("service.openLoginItems")
                    }
                    if model.services.contains(where: { $0.state.needsRegistration }) {
                        Button("Register Again") { model.registerMissing() }
                    }
                    if model.agentStalled {
                        Button("Start Agent") { model.startAgent() }
                            .accessibilityIdentifier("service.startAgent")
                    }
                    Button("Check Again") { model.refresh() }
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
