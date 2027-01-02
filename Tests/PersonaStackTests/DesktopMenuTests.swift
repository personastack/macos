import Foundation
import PersonaStackCore
import ServiceManagement
import Testing
@testable import PersonaStack

@Suite struct DesktopMenuTests {
    @Test(arguments: [false, true])
    func credentialFailureKeepsRetryReachableWithoutChangingRelayState(relayEnabled: Bool) throws {
        let action = try #require(DesktopMenuRelayAction(
            relayEnabled: relayEnabled, relayPaused: false, hasError: true,
            hasTrustedConfiguration: true, environmentSwitchPending: false))
        #expect(action.title == "Retry Desktop Control Connection")
        #expect(action.isEnabled)
        #expect(action.requiresConfirmation == !relayEnabled)
    }

    @Test(arguments: [false, true])
    func activeRelayKeepsItsPauseAndResumeActions(paused: Bool) throws {
        let action = try #require(DesktopMenuRelayAction(
            relayEnabled: true, relayPaused: paused, hasError: false,
            hasTrustedConfiguration: true, environmentSwitchPending: false))
        #expect(action.title == (paused ? "Resume Desktop Control" : "Pause Desktop Control"))
        #expect(action.isEnabled)
        #expect(!action.requiresConfirmation)
    }

    @Test(arguments: [false, true])
    func startingDesktopControlStillRequiresTrustedServerConfiguration(trusted: Bool) throws {
        let action = try #require(DesktopMenuRelayAction(
            relayEnabled: false, relayPaused: false, hasError: false,
            hasTrustedConfiguration: trusted, environmentSwitchPending: false))
        #expect(action.title == "Enable Desktop Control…")
        #expect(action.isEnabled == trusted)
        #expect(action.requiresConfirmation == trusted)
    }

    @Test(arguments: [false, true])
    func serverSwitchKeepsTheSameActionFence(hasError: Bool) throws {
        #expect(DesktopMenuRelayAction(
            relayEnabled: false, relayPaused: false, hasError: hasError,
            hasTrustedConfiguration: true, environmentSwitchPending: true) == nil)
        let action = try #require(DesktopMenuRelayAction(
            relayEnabled: true, relayPaused: false, hasError: hasError,
            hasTrustedConfiguration: true, environmentSwitchPending: true))
        #expect(action.title == (hasError ? "Retry Desktop Control Connection" : "Pause Desktop Control"))
        #expect(!action.isEnabled)
    }

    @Test func untrustedConfigurationCannotAuthorizeAStoredCredentialFromRetry() throws {
        let action = try #require(DesktopMenuRelayAction(
            relayEnabled: false, relayPaused: true, hasError: true,
            hasTrustedConfiguration: false, environmentSwitchPending: false))
        #expect(action.title == "Retry Desktop Control Connection")
        #expect(!action.isEnabled)
    }

    @Test func liveActivityOffersStopWithoutSavedRelayPreference() throws {
        let action = try #require(DesktopMenuRelayAction(
            relayEnabled: false, relayPaused: false, hasError: false,
            hasTrustedConfiguration: false, environmentSwitchPending: false,
            activelyControlling: true))
        #expect(action.title == "Stop Desktop Control")
        #expect(action.isEnabled)
        #expect(!action.requiresConfirmation)
    }

    @Test func cleanupPendingDisablesControlStopAction() throws {
        let action = try #require(DesktopMenuRelayAction(
            relayEnabled: true, relayPaused: true, hasError: false,
            hasTrustedConfiguration: true, environmentSwitchPending: false,
            activelyControlling: true, cleanupPending: true))
        #expect(action.title == "Stopping Desktop Control…")
        #expect(!action.isEnabled)
    }
}

@Test(arguments: ["enabled", "approval", "terminal", "signature"]) @MainActor
func launchAtLoginMenuUsesSharedCurrentExecutableOwnerAndPreservesSettingsFeedback(outcome: String) async throws {
    let name = "LaunchAtLoginMenu.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: name))
    defer { preferences.removePersistentDomain(forName: name) }
    preferences.set("old", forKey: DesktopLoginItemRegistration.registeredExecutableKey)
    var status = SMAppService.Status.notRegistered
    var registrations = 0, settings = 0
    let service = DesktopLoginItemRegistration.Service(status: { status },
        unregister: { Issue.record("Already absent") }, legacyStatus: { .notRegistered },
        unregisterLegacy: { Issue.record("No legacy entry") }, register: {
            registrations += 1
            status = outcome == "approval" ? .requiresApproval : .enabled
        })
    if outcome == "terminal" { service.stopAdmission(terminal: true) }
    let error = await GeneralSettingsView.requestLaunchAtLogin(register: {
        try await DesktopLoginItemRegistration.registerCurrentExecutable(preferences: preferences,
            bundleURL: URL(fileURLWithPath: "/Applications/PersonaStack.app"), volumeIsReadOnly: false,
            signatureValid: { _ in outcome != "signature" }, identity: { _ in "current" }, service: service)
    }, openSettings: { settings += 1 })
    if outcome == "terminal" || outcome == "signature" {
        #expect(registrations == 0 && settings == 0)
        #expect(preferences.string(forKey: DesktopLoginItemRegistration.registeredExecutableKey) == "old")
        #expect(outcome == "terminal" ? error.isEmpty : error == DesktopLoginItemRegistration.invalidSignatureMessage)
    } else {
        #expect(registrations == 1)
        #expect(settings == (outcome == "approval" ? 1 : 0))
        #expect(error == (outcome == "approval" ? DesktopLoginItemRegistration.approvalMessage : ""))
        #expect(preferences.string(forKey: DesktopLoginItemRegistration.registeredExecutableKey) == "current")
    }
}

@Test(arguments: ["current", "legacy", "pending", "both"]) @MainActor
func launchAtLoginOffSurvivesReopenAndStillAllowsExplicitSetup(owner: String) async throws {
    let name = "LaunchAtLoginOff.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: name))
    defer { preferences.removePersistentDomain(forName: name) }
    let bundle = URL(fileURLWithPath: "/Applications/PersonaStack.app")
    preferences.set("old", forKey: DesktopLoginItemRegistration.registeredExecutableKey)
    preferences.set(DesktopLoginItemRegistration.approvalMessage, forKey: DesktopLoginItemRegistration.errorKey)
    var agent: SMAppService.Status = owner == "legacy" ? .notFound : (owner == "pending" ? .requiresApproval : .enabled)
    var legacy: SMAppService.Status = owner == "legacy" || owner == "both" ? .enabled : .notRegistered
    var registrations = 0
    let service = DesktopLoginItemRegistration.Service(status: { agent },
        unregister: { agent = .notRegistered }, legacyStatus: { legacy }, unregisterLegacy: { legacy = .notRegistered },
        register: { registrations += 1; agent = .enabled },
        prepareFirstLaunch: { defaults, url, readOnly in
            DesktopLoginItemRegistration.enableOnFirstLaunch(preferences: defaults, bundleURL: url,
                volumeIsReadOnly: readOnly, status: { agent }, register: { registrations += 1; agent = .enabled },
                legacyStatus: { legacy }, unregisterLegacy: { legacy = .notRegistered })
            return false
        })
    #expect(service.launchAtLoginEnabled == (owner != "pending"))
    #expect(service.awaitingApproval == (owner == "pending"))
    let error = await GeneralSettingsView.requestLaunchAtLogin(false, register: {
        Issue.record("Disabling must never register a login item")
        return .enabled
    }, disable: {
        try await DesktopLoginItemRegistration.disableLaunchAtLogin(preferences: preferences, bundleURL: bundle,
            volumeIsReadOnly: false, signatureValid: { _ in true }, service: service)
    }, openSettings: { Issue.record("Off needs no macOS approval") })
    #expect(error.isEmpty)
    #expect(!service.launchAtLoginEnabled && !service.awaitingApproval)
    #expect(preferences.string(forKey: DesktopLoginItemRegistration.registeredExecutableKey) == nil)
    #expect(preferences.string(forKey: DesktopLoginItemRegistration.errorKey) == "")
    #expect(preferences.bool(forKey: DesktopLoginItemRegistration.crashRecoveryMigrationHandledKey))

    let reopened = try #require(UserDefaults(suiteName: name))
    await DesktopLoginItemRegistration.reconcileAtLaunch(preferences: reopened, bundleURL: bundle,
        volumeIsReadOnly: false, signatureValid: { _ in true }, identity: { _ in "new" }, service: service)
    #expect(!service.launchAtLoginEnabled && registrations == 0)
    let result = try await DesktopLoginItemRegistration.registerCurrentExecutable(preferences: reopened,
        bundleURL: bundle, volumeIsReadOnly: false, signatureValid: { _ in true }, identity: { _ in "new" }, service: service)
    #expect(result == .enabled && registrations == 1 && service.launchAtLoginEnabled)
    #expect(reopened.string(forKey: DesktopLoginItemRegistration.registeredExecutableKey) == "new")
}

@Test(arguments: ["stale", "legacy", "signature", "terminal"]) @MainActor
func launchAtLoginOffDoesNotClaimUnconfirmedRemoval(failure: String) async throws {
    let name = "LaunchAtLoginFailure.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: name))
    defer { preferences.removePersistentDomain(forName: name) }
    var agent = SMAppService.Status.enabled
    var attempts = 0
    let service = DesktopLoginItemRegistration.Service(status: { agent }, unregister: {
        attempts += 1
        if failure != "stale" { agent = .notRegistered }
    }, legacyStatus: { failure == "legacy" ? .enabled : .notFound },
        unregisterLegacy: { throw CocoaError(.fileWriteUnknown) }, register: { Issue.record("No registration on Off") })
    if failure == "terminal" { service.stopAdmission(terminal: true) }
    let error = await GeneralSettingsView.requestLaunchAtLogin(false, disable: {
        try await DesktopLoginItemRegistration.disableLaunchAtLogin(preferences: preferences,
            bundleURL: URL(fileURLWithPath: "/Applications/PersonaStack.app"), volumeIsReadOnly: false,
            signatureValid: { _ in failure != "signature" }, service: service)
    }, openSettings: { Issue.record("Never request permission to disable") })
    #expect(service.launchAtLoginEnabled)
    #expect(!service.hasPendingRegistration)
    #expect(attempts == (failure == "signature" || failure == "terminal" ? 0 : 1))
    #expect(error.isEmpty == (failure == "terminal"))
    #expect(!preferences.bool(forKey: DesktopLoginItemRegistration.firstLaunchHandledKey))
}
