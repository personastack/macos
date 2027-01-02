import AppKit
import Foundation
import PersonaStackCore
import ServiceManagement
import Testing
@testable import PersonaStack

@MainActor private final class SettingsRegistration: AgentBridgeServiceRegistration {
    var status = SMAppService.Status.enabled
    func register() throws { Issue.record("A helper is already registered") }
    func unregister() async throws { status = .notRegistered }
}

private actor SettingsAgentTransport: AgentBridgeControlTransport {
    private(set) var operations: [String] = []
    private var localRunning = true
    private var preparing = false
    func setPreparing(_ value: Bool) { preparing = value }
    func exchange(_ request: Data) throws -> Data {
        let envelope = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let operation = try #require(envelope["operation"] as? String)
        operations.append(operation)
        let result: [String: Any]
        switch operation {
        case "status": result = ["connections": [], "local_cluster_control_version": 1]
        case "quiesce":
            // First attempt refuses to stop while work remains. A retry succeeds.
            let busy = operations.filter { $0 == "quiesce" }.count == 1
            result = ["quiesced": true, "active_run_ids": busy ? ["run"] : []]
        case "resume": result = ["quiesced": false, "active_run_ids": []]
        case "stop_background": result = ["disabled": true, "keep_service": true]
        case "local_cluster_runtime_stop":
            localRunning = false
            result = ["active": false]
        case "local_cluster_runtime_status":
            result = ["installed": true, "running": localRunning, "enabled": localRunning,
                      "kubernetes_available": localRunning, "installer_active": preparing]
        default: throw AgentBridgeFailure.invalidRequest
        }
        return try JSONSerialization.data(withJSONObject: [
            "version": 1, "request_id": envelope["request_id"]!, "result": result,
        ])
    }
}

@MainActor
struct BackgroundSettingsTests {
    @Test func menuObservesCompletionAfterSetupClosesAndPreservesOfflineRecovery() async throws {
        let transport = SettingsAgentTransport()
        let registration = SettingsRegistration()
        let service = AgentBridgeService(registration: registration, client: .init(transport: transport))
        let controls = AgentBridgeControls(service: service)
        let menu = NSMenu()
        await controls.refreshForMenu(menu)
        #expect(await transport.operations.isEmpty)
        menu.addItem(withTitle: "Run Agent Personas on This Mac…", action: nil, keyEquivalent: "")
        await transport.setPreparing(true)
        await controls.refreshForMenu(menu)
        #expect(controls.localState == .preparing)
        await transport.setPreparing(false)
        await controls.refreshForMenu(menu)
        #expect(controls.localState == .running && !controls.localState.needsRecoveryControls)
        let reads = await transport.operations
        registration.status = .notRegistered
        let reopened = AgentBridgeControls(service: service)
        await reopened.refreshForMenu(menu)
        #expect(reopened.localState.needsRecoveryControls)
        #expect(await transport.operations == reads)
        #expect(registration.status == .notRegistered)
    }

    @Test func independentStopsAndBlockedAdmissionUseOneControlOwner() async throws {
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = SettingsAgentTransport()
        let registration = SettingsRegistration()
        let service = AgentBridgeService(registration: registration, client: .init(transport: transport),
            preferences: preferences, requireSignature: {}, clearDisabledPreference: {},
            removeUsingBundledHelper: { Issue.record("Removal was canceled") })
        var updateCalls: [String] = []
        let controls = AgentBridgeControls(service: service, prepareUpdater: { updateCalls.append("prepare") },
                                           restoreUpdater: { updateCalls.append("restore") })
        await controls.local(.remove) { action in
            #expect(controls.busy && action == .remove)
            return false
        }
        #expect(!controls.busy)
        #expect(await transport.operations.isEmpty)
        await controls.refreshIfEnabled()
        #expect(await transport.operations == ["status", "local_cluster_runtime_status"])
        #expect(controls.localState == .running)
        await controls.local(.stop) { _ in false }
        #expect(await transport.operations == ["status", "local_cluster_runtime_status"])
        #expect(controls.localState == .running)
        #expect(controls.localMessage.contains("running"))
        await controls.external(.stop)
        #expect(controls.admissionPaused && !controls.busy)
        #expect(!preferences.bool(forKey: AgentBridgeService.disabledKey))
        #expect(await transport.operations.last == "quiesce")
        await controls.external(.resume)
        #expect(!controls.admissionPaused)
        #expect(await transport.operations.last == "resume")
        await controls.external(.stop)
        #expect(preferences.bool(forKey: AgentBridgeService.disabledKey))
        #expect(controls.localMessage.contains("running"))
        let afterExternalStop = await transport.operations
        #expect(registration.status == .enabled)
        #expect(afterExternalStop.last == "stop_background")
        #expect(!afterExternalStop.contains("local_cluster_runtime_stop"))
        await controls.local(.stop) { $0 == .stop }
        #expect(controls.localMessage.contains("stopped"))
        #expect(controls.localState == .stopped)
        await controls.refreshIfEnabled()
        #expect(controls.localState == .stopped)
        #expect(registration.status == .notRegistered)
        #expect(preferences.bool(forKey: AgentBridgeService.disabledKey))
        let operations = await transport.operations
        #expect(operations.filter { $0 == "local_cluster_runtime_stop" }.count == 1)
        #expect(operations.filter { $0 == "stop_background" }.count == 1)
        #expect(updateCalls == ["prepare", "restore", "restore"])
    }

    @Test func iMessageSetupAndOfflineControlsFollowLocalPauseIntent() async throws {
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        var opened: [URL] = []
        var dependencies = IMessageSetupManager.Dependencies()
        dependencies.preferences = preferences
        dependencies.currentConfiguration = { .production }
        dependencies.configuredMenuAvailability = { .offline }
        dependencies.admitsOperations = { false }
        dependencies.refreshRelayPolicy = {}
        dependencies.navigate = { opened.append($0) }
        let setup = IMessageSetupManager(dependencies: dependencies)
        #expect(IMessageQuickCommand(setup) == nil)
        setup.reviewConnection()
        #expect(opened.map(\.path) == ["/user/imessage"])
        preferences.set(true, forKey: IMessagePreferenceKeys.relayEnabled(.production))
        let manager = IMessageSetupManager(dependencies: dependencies)
        #expect(manager.menuState == .offline)
        let pause = try #require(IMessageQuickCommand(manager))
        #expect(pause == .pause)
        await pause.perform(using: manager)
        #expect(manager.menuState == .syncPending)
        #expect(preferences.bool(forKey: IMessagePreferenceKeys.relayPaused(.production)))
        let resume = try #require(IMessageQuickCommand(manager))
        #expect(resume == .resume)
        await resume.perform(using: manager)
        #expect(manager.menuState == .resumePending)
        #expect(opened.map(\.path) == ["/user/imessage", "/user/imessage"])
    }
}
