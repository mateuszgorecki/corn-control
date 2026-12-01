import ServiceManagement
import Testing
@testable import CornCore

@Suite struct ServiceStateTests {
    @Test func mapsEverySMAppServiceStatus() {
        #expect(ServiceState(rawStatus: SMAppService.Status.notRegistered.rawValue) == .notRegistered)
        #expect(ServiceState(rawStatus: SMAppService.Status.enabled.rawValue) == .enabled)
        #expect(ServiceState(rawStatus: SMAppService.Status.requiresApproval.rawValue) == .requiresApproval)
        #expect(ServiceState(rawStatus: SMAppService.Status.notFound.rawValue) == .notFound)
        #expect(ServiceState(rawStatus: 42) == .unknown(42))
    }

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

    @Test func requirementParsesAsCodeSigningRequirement() throws {
        var req: SecRequirement?
        let text = ClientCheck.clientRequirement(team: "ABCDE12345") as CFString
        #expect(SecRequirementCreateWithString(text, [], &req) == errSecSuccess)
        #expect(req != nil)
    }

    @Test func unsignedOrMalformedTeamRefusesEveryone() {
        #expect(ClientCheck.production(team: nil) == .nobody)
        #expect(ClientCheck.production(team: "") == .nobody)
        #expect(ClientCheck.production(team: "abcde12345") == .nobody)
        #expect(ClientCheck.production(team: "ABCDE1234") == .nobody)
        #expect(ClientCheck.production(team: "ABCDE\" or 1") == .nobody)
    }
}

@Suite struct ServiceErrorTextTests {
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
}
