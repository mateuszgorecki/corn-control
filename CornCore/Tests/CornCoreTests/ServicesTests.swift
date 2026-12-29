#if canImport(ServiceManagement)
import ServiceManagement
#endif
import Testing
@testable import CornCore

@Suite struct ServiceStateTests {
    #if !canImport(ServiceManagement)
    // `SMAppService` is macOS-only: the same mapping by its documented raw values (0 not registered, 1 enabled,
    // 2 requires approval, 3 not found).
    @Test func mapsEverySMAppServiceStatus() {
        #expect(ServiceState(rawStatus: 0) == .notRegistered)
        #expect(ServiceState(rawStatus: 1) == .enabled)
        #expect(ServiceState(rawStatus: 2) == .requiresApproval)
        #expect(ServiceState(rawStatus: 3) == .notFound)
        #expect(ServiceState(rawStatus: 42) == .unknown(42))
    }
    #else
    @Test func mapsEverySMAppServiceStatus() {
        #expect(ServiceState(rawStatus: SMAppService.Status.notRegistered.rawValue) == .notRegistered)
        #expect(ServiceState(rawStatus: SMAppService.Status.enabled.rawValue) == .enabled)
        #expect(ServiceState(rawStatus: SMAppService.Status.requiresApproval.rawValue) == .requiresApproval)
        #expect(ServiceState(rawStatus: SMAppService.Status.notFound.rawValue) == .notFound)
        #expect(ServiceState(rawStatus: 42) == .unknown(42))
    }
    #endif

    @Test func registersOnlyWhatIsNotRegistered() {
        #expect(ServiceState.notRegistered.needsRegistration)
        #expect(ServiceState.notFound.needsRegistration)
        #expect(!ServiceState.enabled.needsRegistration)
        #expect(!ServiceState.requiresApproval.needsRegistration)
        #expect(!ServiceState.unknown(9).needsRegistration)
    }

    @Test func onlyRequiresApprovalAsksForLoginItems() {
        #expect(ServiceState.requiresApproval.needsApproval)
        for s in [ServiceState.notRegistered, .enabled, .notFound, .unknown(7)] { #expect(!s.needsApproval) }
        #expect(ServiceState.requiresApproval.summary.contains("Login Items"))
        #expect(ServiceState.enabled.summary == "running")
    }
}

@Suite struct ClientCheckTests {
    @Test func requirementPinsTheTeam() {
        #expect(ClientCheck.clientRequirement(team: "ABCDE12345")
            == "anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\"")
        #expect(ClientCheck.production(team: "ABCDE12345")
            == .requirement("anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\""))
    }

    // Needs `SecRequirementCreateWithString`, which Linux doesn't have.
    #if canImport(Security)
    @Test func requirementParsesAsCodeSigningRequirement() throws {
        var req: SecRequirement?
        let text = ClientCheck.clientRequirement(team: "ABCDE12345") as CFString
        #expect(SecRequirementCreateWithString(text, [], &req) == errSecSuccess)
        #expect(req != nil)
    }
    #endif

    @Test func unsignedOrMalformedTeamRefusesEveryone() {
        #expect(ClientCheck.production(team: nil) == .nobody)
        #expect(ClientCheck.production(team: "") == .nobody)
        #expect(ClientCheck.production(team: "abcde12345") == .nobody)
        #expect(ClientCheck.production(team: "ABCDE1234") == .nobody)
        #expect(ClientCheck.production(team: "ABCDE\" or 1") == .nobody)
    }
}

@Suite struct ServiceErrorTextTests {
    #if !canImport(ServiceManagement)
    // The `kSMError…` constants are macOS-only: the same codes by value (1 launch denied by user … 12 already
    // registered, as `serviceErrorText` lists them).
    @Test func everyRegistrationErrorHasWords() {
        for code in 1...12 { #expect(serviceErrorText(code: code) != nil, "code \(code)") }
        #expect(serviceErrorText(code: 3)!.contains("signature"))
        #expect(serviceErrorText(code: 1)!.contains("Login Items"))
        #expect(serviceErrorText(code: 0) == nil)
        #expect(serviceErrorText(code: 99) == nil)
    }
    #else
    @Test func everyRegistrationErrorHasWords() {
        let codes = [kSMErrorInternalFailure, kSMErrorInvalidSignature, kSMErrorAuthorizationFailure, kSMErrorToolNotValid,
                     kSMErrorJobNotFound, kSMErrorServiceUnavailable, kSMErrorJobPlistNotFound, kSMErrorJobMustBeEnabled,
                     kSMErrorInvalidPlist, kSMErrorLaunchDeniedByUser, kSMErrorAlreadyRegistered]
        for code in codes { #expect(serviceErrorText(code: Int(code)) != nil, "code \(code)") }
        #expect(serviceErrorText(code: Int(kSMErrorInvalidSignature))!.contains("signature"))
        #expect(serviceErrorText(code: Int(kSMErrorLaunchDeniedByUser))!.contains("Login Items"))
        #expect(serviceErrorText(code: 0) == nil)
        #expect(serviceErrorText(code: 99) == nil)
    }
    #endif
}

@Suite struct AgentRunTests {
    /// Trimmed `launchctl print gui/502/<label>` output, synthetic label.
    static let running = """
    gui/502/test.corn.agent = {
    \tactive count = 1
    \ttype = LaunchAgent
    \tstate = running

    \tprogram = /Applications/Test.app/Contents/MacOS/Agent
    \tendpoints = {
    \t\t"test.corn.agent.xpc" = {
    \t\t\tport = 0x1234
    \t\t\tactive = 0
    \t\t\tstate = not running
    \t\t}
    \t}
    \truns = 1
    \tpid = 509
    \timmediate reason = non-ipc demand
    }
    """

    @Test func readsARunningJobAndItsPid() {
        #expect(JobRun(printStatus: 0, output: Self.running) == .running(pid: 509))
        #expect(JobRun(printStatus: 0, output: Self.running).isRunning)
    }

    @Test func nestedStateDoesNotCount() {
        let stopped = Self.running.replacingOccurrences(of: "\tstate = running", with: "\tstate = not running")
            .replacingOccurrences(of: "\tpid = 509\n", with: "")
        #expect(JobRun(printStatus: 0, output: stopped) == .stopped)
        let noTop = Self.running.replacingOccurrences(of: "\tstate = running\n", with: "")
        #expect(JobRun(printStatus: 0, output: noTop) == .unknown("launchctl printed no state"))
    }

    @Test func aMissingJobIsNotLoaded() {
        let missing = "Bad request.\nCould not find service \"test.corn.agent\" in domain for user gui: 502\n"
        #expect(JobRun(printStatus: 113, output: missing) == .notLoaded)
        #expect(JobRun(printStatus: 1, output: "Bad request.\nsomething else\n") == .unknown("something else"))
        #expect(JobRun(printStatus: 5, output: "") == .unknown("launchctl exited with 5"))
    }

    @Test func startsAnAllowedAgentThatLaunchdLeftOut() {
        // Approved in Login Items, but not in the session until the next login: unregister and register it.
        #expect(AgentStart.next(service: .enabled, run: .notLoaded, tried: []) == .reregister)
        #expect(AgentStart.next(service: .enabled, run: .notLoaded, tried: [.reregister]) == nil)
        // Re-registered, loaded but no process yet: kickstart once.
        #expect(AgentStart.next(service: .enabled, run: .stopped, tried: [.reregister]) == .kickstart)
        #expect(AgentStart.next(service: .enabled, run: .stopped, tried: [.reregister, .kickstart]) == nil)
        #expect(AgentStart.next(service: .enabled, run: .notLoaded, tried: [.kickstart]) == .reregister)
    }

    @Test func leavesARunningOrUnapprovedAgentAlone() {
        #expect(AgentStart.next(service: .enabled, run: .running(pid: 7), tried: []) == nil)
        #expect(AgentStart.next(service: .enabled, run: .unknown("x"), tried: []) == nil)
        for s in [ServiceState.requiresApproval, .notRegistered, .notFound, .unknown(9)] {
            #expect(AgentStart.next(service: s, run: .notLoaded, tried: []) == nil)
        }
    }

    @Test func theLineSaysWhetherTheAgentRuns() {
        #expect(ServiceState.enabled.agentLine(run: .running(pid: 1)) == "running")
        #expect(ServiceState.enabled.agentLine(run: .stopped) == "allowed, but not running")
        #expect(ServiceState.enabled.agentLine(run: .notLoaded) == "allowed, but not started in this session")
        #expect(ServiceState.enabled.agentLine(run: .unknown("x")).contains("can't tell"))
        // Allowed, launchd not asked yet: checking, not running.
        #expect(ServiceState.enabled.agentLine(run: nil) == "allowed; checking whether it runs")
        #expect(ServiceState.requiresApproval.agentLine(run: nil) == ServiceState.requiresApproval.summary)
        #expect(ServiceState.requiresApproval.agentLine(run: .notLoaded) == ServiceState.requiresApproval.summary)
    }
}
