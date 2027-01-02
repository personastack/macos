import Foundation
import PersonaStackCore
import ServiceManagement
import Testing
import WebKit
@testable import PersonaStack

private actor AgentBridgeFixtureTransport: AgentBridgeControlTransport {
    private var expected: [(String, String)]
    private let selectedTarget: AgentBridgeTargetFixture?
    private let expectedAgentChoice: String?
    private let repairRuntime: String?
    private(set) var operations: [String] = []
    init(_ expected: [(String, String)], selectedTarget: AgentBridgeTargetFixture? = nil, agentChoice: String? = nil, repairRuntime: String? = nil) { self.expected = expected; self.selectedTarget = selectedTarget; self.expectedAgentChoice = agentChoice; self.repairRuntime = repairRuntime }
    func exchange(_ request: Data) async throws -> Data {
        let object = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        #expect(object["version"] as? Int == 1)
        let operation = try #require(object["operation"] as? String)
        operations.append(operation)
        if operation == "repair" {
            let payload = try #require(object["payload"] as? [String: Any])
            #expect(Set(payload.keys) == ["binding_key", "connection_generation", "target_selection_revision", "restart_confirmed", "openclaw_apps_confirmed", "hermes_host_confirmed"])
            #expect(payload["connection_generation"] as? Int == 7)
            #expect(payload["target_selection_revision"] as? Int == 1)
            #expect(payload["restart_confirmed"] as? Bool == true)
            #expect(payload["openclaw_apps_confirmed"] as? Bool == (repairRuntime == "openclaw"))
            #expect(payload["hermes_host_confirmed"] as? Bool == (repairRuntime == "hermes"))
        }
        if operation == "prepare", let expectedAgentChoice {
            let payload = try #require(object["payload"] as? [String: Any])
            #expect(payload["openclaw_agent_candidate_id"] as? String == expectedAgentChoice)
        }
        if operation == "check", let selectedTarget, expected.first?.1.contains("target_selection_required") != true { #expect(await selectedTarget.isSelected()) }
        guard !expected.isEmpty else { throw AgentBridgeFailure.invalidRequest }
        let next = expected.removeFirst()
        #expect(operation == next.0)
        guard operation == next.0 else { throw AgentBridgeFailure.invalidRequest }
        let result = try JSONSerialization.jsonObject(with: Data(next.1.utf8))
        return try JSONSerialization.data(withJSONObject: ["version": 1, "request_id": object["request_id"]!, "result": result])
    }
}

@MainActor
private final class AgentBridgeFixtureRegistration: AgentBridgeServiceRegistration {
    var status: SMAppService.Status = .notRegistered
    var registrationResult: SMAppService.Status = .enabled
    private(set) var calls: [String] = []
    func register() throws { calls.append("register"); status = registrationResult }
    func unregister() async throws { calls.append("unregister"); status = .notRegistered }
}

@MainActor
private final class AgentBridgeFixtureLifecycle: AgentBridgeUpdateLifecycle {
    var hasRegisteredService = true
    var canQuiesce = true
    var busy = true
    var log: [String] = []
    func localRuntimeSnapshot() async throws -> AgentBridgeLocalRuntimeSnapshot {
        try JSONDecoder().decode(AgentBridgeLocalRuntimeSnapshot.self, from: Data(#"{"installed":false,"running":false,"kubernetes_available":false,"enabled":false,"installer_active":false}"#.utf8))
    }
    func stopLocalRuntime() async throws { Issue.record("Existing external lifecycle never stops a cluster") }
    func resumeLocalRuntime() async throws { Issue.record("Existing external lifecycle never resumes a cluster") }
    func quiesce() async throws -> AgentBridgeAdmission {
        log.append("quiesce")
        guard canQuiesce else { throw AgentBridgeFailure.serviceUnavailable }
        let json = busy ? #"{"quiesced":true,"active_run_ids":["run-a"]}"# : #"{"quiesced":true,"active_run_ids":[]}"#
        return try JSONDecoder().decode(AgentBridgeAdmission.self, from: Data(json.utf8))
    }
    func resume() async throws { log.append("resume") }
    func retireForReplacement() async throws { log.append("retire"); hasRegisteredService = false }
    func restoreAfterReplacement() async throws { log.append("restore-readback"); hasRegisteredService = true }
}

@Suite struct AgentBridgeTests {
    @Test @MainActor func updateCanRetireAHelperWaitingForMacOSApproval() async throws {
        let registration = AgentBridgeFixtureRegistration()
        registration.status = .requiresApproval
        let transport = AgentBridgeFixtureTransport([])
        let preferences = UserDefaults(suiteName: "AgentBridgeTests." + UUID().uuidString)!
        let lifecycle = AgentBridgeService(registration: registration,
            client: AgentBridgeControlClient(transport: transport), preferences: preferences,
            requireSignature: {}, clearDisabledPreference: {})
        let handoff = AgentBridgeUpdateHandoff(service: lifecycle, preferences: preferences)
        try await handoff.prepareReplacement()
        #expect(registration.calls == ["unregister"])
        #expect(await transport.operations.isEmpty)
        #expect(preferences.bool(forKey: AgentBridgeUpdateHandoff.restoreKey))
    }

    @Test func finitePageBoundaryRejectsNativeOnlyCommandsAndRawAuthority() throws {
        let valid: [String: Any] = ["version": "2", "action": "prepare", "scope": "native-document",
            "runtime_kind": "hermes", "workspace_id": "ws_11111111111111111111111111111111",
            "persona_id": "persona-a", "profile_candidate_id": "rt_profile_a"]
        _ = try AgentBridgePageCommand.parse(valid)
        var oldBridge = valid; oldBridge["version"] = "1"
        #expect(throws: AgentBridgeFailure.invalidRequest) { _ = try AgentBridgePageCommand.parse(oldBridge) }
        for extra in ["gateway_url", "token", "path", "command", "document_id", "restart_confirmed", "openclaw_apps_confirmed", "hermes_host_confirmed", "target_selection_revision", "session_key", "expected_existing_session_id"] {
            var input = valid; input[extra] = "untrusted"
            #expect(throws: AgentBridgeFailure.invalidRequest) { try AgentBridgePageCommand.parse(input) }
        }
        for field in ["openclaw_apps_confirmed", "hermes_host_confirmed"] {
            var privateGrant = valid; privateGrant[field] = true
            #expect(throws: AgentBridgeFailure.invalidRequest) { try AgentBridgePageCommand.parse(privateGrant) }
        }
        for action in ["quiesce", "resume", "stop_background", "register", "execute", "migration_prepare", "migration_help", "migration_repair", "migration_cancel"] {
            #expect(throws: AgentBridgeFailure.invalidRequest) {
                try AgentBridgePageCommand.parse(["version": "2", "action": action, "scope": "native-document"])
            }
        }
        var path = valid; path["profile_candidate_id"] = "/Users/example/.hermes"
        #expect(throws: AgentBridgeFailure.invalidRequest) { try AgentBridgePageCommand.parse(path) }
    }

    @Test func clusterCredentialsStayWithTheirOwnInstallation() {
        #expect(DesktopBuild.production.clusterInstallationService == "ai.personastack.desktop.local-cluster-installation")
        #expect(DesktopBuild.production.clusterCustodyService == "ai.personastack.desktop.local-cluster-custody")
        #expect(DesktopBuild.dev.clusterInstallationService == "ai.personastack.desktop.dev.local-cluster-installation")
        #expect(DesktopBuild.dev.clusterCustodyService == "ai.personastack.desktop.dev.local-cluster-custody")
    }

    @Test func responseEnvelopeRejectsForeignIDAndAmbiguousResults() throws {
        let id = UUID()
        let json: [String: Any] = ["version": 1, "request_id": id.uuidString,
                                   "result": ["connections": []]]
        _ = try AgentBridgeResponse.decode(AgentBridgeConnections.self,
            data: JSONSerialization.data(withJSONObject: json), requestID: id)
        #expect(throws: AgentBridgeFailure.invalidRequest) {
            try AgentBridgeResponse.decode(AgentBridgeConnections.self, data: JSONSerialization.data(withJSONObject: json), requestID: UUID())
        }
        var ambiguous = json; ambiguous["error"] = ["code": "busy", "message": "busy"]
        #expect(throws: AgentBridgeFailure.invalidRequest) {
            try AgentBridgeResponse.decode(AgentBridgeConnections.self, data: JSONSerialization.data(withJSONObject: ambiguous), requestID: id)
        }
        var extra = json; extra["token"] = "fixture-secret"
        #expect(throws: AgentBridgeFailure.invalidRequest) {
            try AgentBridgeResponse.decode(AgentBridgeConnections.self, data: JSONSerialization.data(withJSONObject: extra), requestID: id)
        }
    }

    @Test func documentPreparationExpiresAndCannotCrossDocumentOrReplay() throws {
        var scope = AgentBridgeDocumentScope()
        scope.synchronize("native-document")
        let document = scope.documentID
        let id = UUID(), now = Date(timeIntervalSince1970: 123)
        try scope.retain(id, now: now)
        #expect(throws: AgentBridgeFailure.scopeChanged) {
            try scope.consume(id, scope: scope.scope, documentID: UUID(), now: now)
        }
        try scope.consume(id, scope: scope.scope, documentID: document, now: now)
        #expect(throws: AgentBridgeFailure.scopeChanged) {
            try scope.consume(id, scope: scope.scope, documentID: document, now: now)
        }
        let expired = UUID(); try scope.retain(expired, now: now)
        let current = UUID()
        try scope.retain(current, now: now.addingTimeInterval(300))
        #expect(scope.retainedPreparations == Set([current]))
        #expect(throws: AgentBridgeFailure.scopeChanged) {
            try scope.consume(expired, scope: scope.scope, documentID: document, now: now.addingTimeInterval(300))
        }
        scope.invalidate()
        #expect(scope.documentID != document)
    }

    @Test @MainActor func serviceRegistersBeforeControlReadbackAndApprovalCannotEnroll() async throws {
        let registration = AgentBridgeFixtureRegistration()
        registration.registrationResult = .requiresApproval
        let transport = AgentBridgeFixtureTransport([])
        let preferences = UserDefaults(suiteName: "AgentBridgeTests." + UUID().uuidString)!
        let service = AgentBridgeService(registration: registration, client: AgentBridgeControlClient(transport: transport),
                                         preferences: preferences, requireSignature: {}, clearDisabledPreference: {})
        await #expect(throws: AgentBridgeFailure.backgroundApprovalRequired) { try await service.ensureEnabled() }
        #expect(registration.calls == ["register"])
        #expect(await transport.operations.isEmpty)
        registration.status = .notRegistered; registration.registrationResult = .enabled
        let readyTransport = AgentBridgeFixtureTransport([("status", #"{"connections":[]}"#)])
        let ready = AgentBridgeService(registration: registration, client: AgentBridgeControlClient(transport: readyTransport),
                                      preferences: preferences, requireSignature: {}, clearDisabledPreference: {})
        try await ready.ensureEnabled()
        #expect(await readyTransport.operations == ["status"])
        #expect(registration.status == .enabled)
        // Normal Quit has no service callback and cannot unregister this owner.
        #expect(registration.calls == ["register", "register"])
    }

    @Test @MainActor func busyUpdateDoesNotCancelOrReplaceAndCancellationResumes() async throws {
        let lifecycle = AgentBridgeFixtureLifecycle()
        let preferences = UserDefaults(suiteName: "AgentBridgeTests." + UUID().uuidString)!
        let handoff = AgentBridgeUpdateHandoff(service: lifecycle, preferences: preferences)
        await #expect(throws: AgentBridgeFailure.busy) { try await handoff.prepareReplacement() }
        #expect(lifecycle.log == ["quiesce"])
        try await handoff.cancelReplacement()
        #expect(lifecycle.log == ["quiesce", "resume"])
        // Explicit API Stop is outside this owner. Its authoritative idle
        // readback permits the next quiesce, rather than invoking Pause here.
        lifecycle.busy = false
        try await handoff.prepareReplacement()
        #expect(lifecycle.log == ["quiesce", "resume", "quiesce", "retire"])
        #expect(preferences.bool(forKey: AgentBridgeUpdateHandoff.restoreKey))
        try await handoff.restoreAtLaunch()
        #expect(lifecycle.log.suffix(2) == ["restore-readback", "resume"])
        #expect(!preferences.bool(forKey: AgentBridgeUpdateHandoff.restoreKey))
    }

    @Test @MainActor func nativeStateIssuesScopeAndForeignDocumentHasNoHelperCalls() async throws {
        let transport = AgentBridgeFixtureTransport([])
        let client = AgentBridgeControlClient(transport: transport)
        let service = AgentBridgeService(registration: AgentBridgeFixtureRegistration(), client: client, preferences: UserDefaults(suiteName: "AgentBridgeTests." + UUID().uuidString)!, requireSignature: {}, clearDisabledPreference: {})
        let manager = AgentBridgeSetupManager(service: service, client: client, configuration: { _ in .production },
            approveEnvironment: { _ in }, prepareBackgroundEnable: {}, cookieReader: { _, _ in "personastack_session=fixture" })
        let first = WKWebView(), second = WKWebView()
        manager.register(first, appURL: DesktopEnvironmentConfiguration.production.appURL)
        manager.register(second, appURL: DesktopEnvironmentConfiguration.production.appURL)
        let state = try AgentBridgePageCommand.parse(["version": "2", "action": "state", "scope": ""])
        let response = try await manager.apply(state, view: first)
        let scope = try #require(response["scope"] as? String)
        #expect((response["capability"] as? [String: Any])?["version"] as? String == "2")
        #expect(UUID(uuidString: scope) != nil)
        let discover = try AgentBridgePageCommand.parse(["version": "2", "action": "discover", "scope": scope, "runtime_kind": "hermes"])
        await #expect(throws: AgentBridgeFailure.scopeChanged) { _ = try await manager.apply(discover, view: second) }
        #expect(await transport.operations.isEmpty)
        manager.invalidate(first)
        await #expect(throws: AgentBridgeFailure.scopeChanged) { _ = try await manager.apply(discover, view: first) }
    }

    @Test @MainActor func lateCookieReadCannotSeedOrInvalidateANewerDocument() async throws {
        let transport = AgentBridgeFixtureTransport([
            ("status", #"{"connections":[]}"#),
            ("discover", #"{"profiles":[],"discovery_status":"complete"}"#)
        ])
        let client = AgentBridgeControlClient(transport: transport)
        let service = AgentBridgeService(registration: AgentBridgeFixtureRegistration(), client: client,
            preferences: UserDefaults(suiteName: "AgentBridgeTests." + UUID().uuidString)!, requireSignature: {}, clearDisabledPreference: {})
        let view = WKWebView()
        let state = try AgentBridgePageCommand.parse(["version": "2", "action": "state", "scope": ""])
        var manager: AgentBridgeSetupManager!
        var freshScope = "", firstRead = true
        manager = AgentBridgeSetupManager(service: service, client: client, configuration: { _ in .production },
            approveEnvironment: { _ in }, prepareBackgroundEnable: {}, cookieReader: { _, _ in
                if firstRead {
                    firstRead = false
                    manager.invalidateSession()
                    let fresh = try await manager.apply(state, view: view)
                    freshScope = try #require(fresh["scope"] as? String)
                    return "personastack_session=previous-account"
                }
                return "personastack_session=fixture"
            })
        manager.register(view, appURL: DesktopEnvironmentConfiguration.production.appURL)
        let initial = try await manager.apply(state, view: view)
        let scope = try #require(initial["scope"] as? String)
        func discover(_ scope: String) throws -> AgentBridgePageCommand {
            try AgentBridgePageCommand.parse(["version": "2", "action": "discover", "scope": scope, "runtime_kind": "hermes"])
        }
        await #expect(throws: AgentBridgeFailure.scopeChanged) { _ = try await manager.apply(discover(scope), view: view) }
        #expect(!freshScope.isEmpty && freshScope != scope)
        let result = try await manager.apply(discover(freshScope), view: view)
        #expect(result["discovery_status"] as? String == "complete")
        #expect(await transport.operations == ["status", "discover"])
    }

    @Test(arguments: [false, true], ["hermes", "openclaw"]) @MainActor func registeredDocumentDiscoveryPreparationAndEnrollmentAreOrderedAndRedacted(_ staleInventory: Bool, _ runtimeKind: String) async throws {
        try await enrollmentWorkflow(staleInventory: staleInventory, runtimeKind: runtimeKind, reopen: false)
    }
    @Test(arguments: ["hermes", "openclaw"]) @MainActor func interruptedEnrollmentReopensAndRepairsWithoutNewPairing(_ runtimeKind: String) async throws {
        try await enrollmentWorkflow(staleInventory: true, runtimeKind: runtimeKind, reopen: true)
    }
    @Test(arguments: [false, true], ["hermes", "openclaw"]) @MainActor func enrollmentAndReopenedCompletionRefuseUnverifiedGatewayScope(_ reopen: Bool, _ runtimeKind: String) async throws {
        try await enrollmentWorkflow(staleInventory: reopen, runtimeKind: runtimeKind, reopen: reopen, missingScope: true)
    }
    @Test(arguments: [false, true], [false, true]) @MainActor func enrollmentAndReopenedCompletionRequireExplicitAppsConsent(_ reopen: Bool, _ approveApps: Bool) async throws {
        try await enrollmentWorkflow(staleInventory: reopen, runtimeKind: "openclaw", reopen: reopen, approveApps: approveApps)
    }
    @Test(arguments: [false, true], [false, true]) @MainActor func enrollmentAndReopenedCompletionRequireDistinctHermesHostConsent(_ reopen: Bool, _ approveHost: Bool) async throws {
        try await enrollmentWorkflow(staleInventory: reopen, runtimeKind: "hermes", reopen: reopen, approveHost: approveHost)
    }
    @MainActor private func enrollmentWorkflow(staleInventory: Bool, runtimeKind: String, reopen: Bool, missingScope: Bool = false, approveApps: Bool? = nil, approveHost: Bool? = nil) async throws {
        let featureApproval = approveApps ?? approveHost
        let id = UUID()
        let key = Data(repeating: 1, count: 32).base64EncodedString()
        let prepared = "{\"preparation_id\":\"\(id.uuidString)\",\"device_public_key\":\"\(key)\",\"profile_candidate_id\":\"rt_profile_a\",\"expires_at\":\"2026-10-10T12:00:00Z\"}"
        let targetFixture = AgentBridgeTargetFixture()
        await targetFixture.configure(pending: true, stale: staleInventory, runtime: runtimeKind)
        let discoveryJSON = "{\"profiles\":[{\"profile_candidate_id\":\"rt_profile_a\",\"account_candidate_id\":\"rt_account_a\",\"label\":\"Default profile\",\"runtime_kind\":\"\(runtimeKind)\",\"openclaw_agents\":[{\"agent_candidate_id\":\"rt_agent_a\",\"label\":\"Research\"},{\"agent_candidate_id\":\"rt_agent_b\",\"label\":\"Writer\"}]}],\"discovery_status\":\"complete\"}"
        var readinessJSON = "{\"connections\":[{\"binding_key\":{\"environment_id\":\"https://my.personastack.ai\",\"connection_id\":\"conn-a\"},\"persona_id\":\"persona-a\",\"runtime_kind\":\"\(runtimeKind)\",\"readiness_state\":\"mcp_verified\",\"connection_generation\":7,\"prepared_target\":{\"workspace_id\":\"ws_11111111111111111111111111111111\",\"account_candidate_id\":\"rt_account_a\",\"profile_candidate_id\":\"rt_profile_a\",\"runtime_kind\":\"\(runtimeKind)\"}}]}"
        if missingScope {
            readinessJSON = readinessJSON.replacingOccurrences(of: "\"readiness_state\":\"mcp_verified\"", with: "\"readiness_state\":\"unavailable\",\"diagnostic_code\":\"runtime_conflict\",\"diagnostic_message\":\"" + (runtimeKind == "hermes" ? AgentBridgeSetupManager.hermesHostHelpMessage : AgentBridgeSetupManager.profileScopeHelpMessage) + "\"")
        }
        var expected: [(String, String)] = [
            ("status", #"{"connections":[]}"#),
            ("discover", discoveryJSON),
            ("status", #"{"connections":[]}"#), ("prepare", prepared),
            ("enroll", #"{"binding_key":{"environment_id":"https://my.personastack.ai","connection_id":"conn-a"},"persona_id":"persona-a"}"#)
        ]
        if reopen {
            let pending = "{\"connections\":[{\"binding_key\":{\"environment_id\":\"https://my.personastack.ai\",\"connection_id\":\"conn-a\"},\"persona_id\":\"persona-a\",\"runtime_kind\":\"\(runtimeKind)\",\"readiness_state\":\"target_selection_required\",\"connection_generation\":7,\"prepared_target\":{\"workspace_id\":\"ws_11111111111111111111111111111111\",\"account_candidate_id\":\"rt_account_a\",\"profile_candidate_id\":\"rt_profile_a\",\"runtime_kind\":\"\(runtimeKind)\"}}]}"
            expected.append(("check", pending))
        }
        let featureDiagnostic = runtimeKind == "hermes" ? "hermes_host_consent_required" : "mcp_apps_disabled"
        let featureDisabled = readinessJSON.replacingOccurrences(of: "\"readiness_state\":\"mcp_verified\"", with: "\"readiness_state\":\"unavailable\",\"diagnostic_code\":\"" + featureDiagnostic + "\"")
        expected.append(("check", featureApproval == nil ? readinessJSON : featureDisabled))
        if featureApproval == true { expected.append(("repair", readinessJSON)) }
        if !missingScope && featureApproval != false { expected.append(("check", readinessJSON)) }
        if reopen && !missingScope && featureApproval != false { expected.append(("status", readinessJSON)) }
        let transport = AgentBridgeFixtureTransport(expected, selectedTarget: targetFixture, agentChoice: runtimeKind == "openclaw" ? "rt_agent_b" : nil, repairRuntime: featureApproval == true ? runtimeKind : nil)
        let client = AgentBridgeControlClient(transport: transport)
        let registration = AgentBridgeFixtureRegistration()
        let service = AgentBridgeService(registration: registration, client: client, preferences: UserDefaults(suiteName: "AgentBridgeTests." + UUID().uuidString)!, requireSignature: {}, clearDisabledPreference: {})
        var helpCount = 0, confirmCount = 0, appsCount = 0, hostCount = 0
        let manager = AgentBridgeSetupManager(service: service, client: client, hosted: AgentBridgeHostedAuthority(transport: targetFixture), configuration: { _ in .production },
            approveEnvironment: { _ in }, prepareBackgroundEnable: {}, cookieReader: { _, _ in "personastack_session=fixture" },
            chooseOpenClawAgent: { _, _ in "rt_agent_b" },
            confirmRuntimeStart: { _, _ in confirmCount += 1; return true },
            confirmOpenClawApps: { _ in appsCount += 1; return approveApps == true },
            confirmHermesHost: { _ in hostCount += 1; return approveHost == true },
            showProfileScopeHelp: { helpCount += 1 }, showHermesHostHelp: { helpCount += 1 },
            waitForSettlement: {}, csrfReader: { _ in "csrf-fixture" })
        let view = WKWebView()
        manager.register(view, appURL: DesktopEnvironmentConfiguration.production.appURL)
        func command(_ action: String, scope: String = "", fields: [String: Any] = [:]) throws -> AgentBridgePageCommand {
            var value = fields; value["version"] = "2"; value["action"] = action; value["scope"] = scope
            return try AgentBridgePageCommand.parse(value)
        }
        let state = try await manager.apply(command("state"), view: view)
        let scope = try #require(state["scope"] as? String)
        let discovered = try await manager.apply(command("discover", scope: scope, fields: ["runtime_kind": runtimeKind]), view: view)
        #expect((discovered["profiles"] as? [[String: Any]])?.count == 1)
        #expect((discovered["profiles"] as? [[String: Any]])?.first?["openclaw_agents"] == nil)
        let preparedResponse = try await manager.apply(command("prepare", scope: scope, fields: ["runtime_kind": runtimeKind,
            "persona_id": "persona-a", "workspace_id": "ws_11111111111111111111111111111111", "profile_candidate_id": "rt_profile_a"]), view: view)
        #expect((preparedResponse["desktop_preparation"] as? [String: String])?["device_public_key"] == key)
        let enroll = try command("enroll", scope: scope, fields: ["preparation_id": id.uuidString, "code": "fixture-one-use-proof"])
        if staleInventory {
            await #expect(throws: AgentBridgeFailure.scopeChanged) { _ = try await manager.apply(enroll, view: view) }
            #expect(await transport.operations.last == "enroll")
        }
        var completion = enroll
        if reopen {
            manager.invalidate(view)
            manager.register(view, appURL: DesktopEnvironmentConfiguration.production.appURL)
            let fresh = try await manager.apply(command("state"), view: view)
            completion = try command("repair", scope: try #require(fresh["scope"] as? String), fields: [
                "workspace_id": "ws_11111111111111111111111111111111", "persona_id": "persona-a", "connection_id": "conn-a", "connection_generation": 7])
        }
        if missingScope || featureApproval == false {
            let failure: AgentBridgeFailure = approveHost == false ? .hermesHostConsentRequired : .runtimeConflict
            await #expect(throws: failure) { _ = try await manager.apply(completion, view: view) }
            #expect(helpCount == (missingScope ? 1 : 0))
            #expect(appsCount == (approveApps == false ? 1 : 0))
            #expect(hostCount == (approveHost == false ? 1 : 0))
            #expect(confirmCount == 0)
            #expect(await transport.operations == expected.map { $0.0 })
            #expect(await targetFixture.saves == (staleInventory ? [7, 8] : [7]))
            return
        }
        let result = try await manager.apply(completion, view: view)
        if reopen { #expect((result["connections"] as? [[String: Any]])?.first?["prepared_target"] == nil) }
        #expect(Set(result.keys) == (reopen ? ["ok", "connection_id", "persona_id", "connections"] : ["ok", "connection_id", "persona_id"]))
        await #expect(throws: AgentBridgeFailure.scopeChanged) { _ = try await manager.apply(enroll, view: view) }
        #expect(await transport.operations == expected.map { $0.0 })
        #expect(appsCount == (approveApps == true ? 1 : 0))
        #expect(hostCount == (approveHost == true ? 1 : 0))
        #expect(confirmCount == (featureApproval == true ? 1 : 0))
        #expect(await targetFixture.saves == (staleInventory ? [7, 8] : [7]))
        #expect(registration.calls == ["register"])
    }
    @Test(arguments: ["cancel", "document", "session", "missing_cookie"]) @MainActor func nativeAgentPickerCancelOrScopeChangeNeverPrepares(_ outcome: String) async throws {
        let transport = AgentBridgeFixtureTransport([
            ("status", #"{"connections":[]}"#),
            ("discover", #"{"profiles":[{"profile_candidate_id":"rt_profile_a","account_candidate_id":"rt_account_a","label":"Work","runtime_kind":"openclaw","openclaw_agents":[{"agent_candidate_id":"rt_a","label":"Research"},{"agent_candidate_id":"rt_b","label":"Writer"}]}],"discovery_status":"complete"}"#),
            ("status", #"{"connections":[]}"#)
        ])
        let client = AgentBridgeControlClient(transport: transport)
        let service = AgentBridgeService(registration: AgentBridgeFixtureRegistration(), client: client,
            preferences: UserDefaults(suiteName: "AgentBridgeTests." + UUID().uuidString)!, requireSignature: {}, clearDisabledPreference: {})
        let view = WKWebView()
        var manager: AgentBridgeSetupManager!
        var cookie = "personastack_session=fixture"
        manager = AgentBridgeSetupManager(service: service, client: client, configuration: { _ in .production },
            approveEnvironment: { _ in }, prepareBackgroundEnable: {}, cookieReader: { _, _ in cookie },
            chooseOpenClawAgent: { _, _ in
                if outcome == "cancel" { return nil }
                if outcome == "document" { manager.invalidate(view) }
                if outcome == "session" { manager.invalidateSession() }
                if outcome == "missing_cookie" { cookie = "" }
                return "rt_b"
            })
        manager.register(view, appURL: DesktopEnvironmentConfiguration.production.appURL)
        let state = try await manager.apply(AgentBridgePageCommand.parse(["version": "2", "action": "state", "scope": ""]), view: view)
        let scope = try #require(state["scope"] as? String)
        _ = try await manager.apply(AgentBridgePageCommand.parse(["version": "2", "action": "discover", "scope": scope, "runtime_kind": "openclaw"]), view: view)
        let command = try AgentBridgePageCommand.parse(["version": "2", "action": "prepare", "scope": scope, "runtime_kind": "openclaw",
            "persona_id": "persona-a", "workspace_id": "ws_11111111111111111111111111111111", "profile_candidate_id": "rt_profile_a"])
        let expected: AgentBridgeFailure = outcome == "cancel" ? .runtimeConflict : .scopeChanged
        await #expect(throws: expected) { _ = try await manager.apply(command, view: view) }
        #expect(await transport.operations == ["status", "discover", "status"])
    }

}

@Suite struct AgentBridgeRetirementTests {
    @Test(arguments: ["migration_prepare", "migration_repair", "migration_cancel", "migration_help"])
    func retiredPrivateOperationsAreRejected(_ operation: String) {
        #expect(throws: AgentBridgeFailure.invalidRequest) {
            try AgentBridgeRequest(operation: operation, payload: [:])
        }
    }
    @Test func retiredPageProposalIsRejectedWithCompleteOldSchema() {
        #expect(throws: AgentBridgeFailure.invalidRequest) {
            try AgentBridgePageCommand.parse(["version": "2", "action": "migration_prepare", "scope": "native-document",
                "runtime_kind": "hermes", "workspace_id": "ws_11111111111111111111111111111111",
                "persona_id": "persona-a", "profile_candidate_id": "rt_profile_a", "connection_id": "conn-a",
                "connection_generation": 7])
        }
    }
}

@Suite struct AgentBridgeStopBackgroundTests {
    @Test @MainActor func idleStopQuiescesAndDisablesBeforeUnregister() async throws {
        let transport = AgentBridgeFixtureTransport([
            ("quiesce", #"{"quiesced":true,"active_run_ids":[]}"#),
            ("stop_background", #"{"disabled":true}"#)
        ])
        let registration = AgentBridgeFixtureRegistration()
        registration.status = .enabled
        let preferences = UserDefaults(suiteName: "AgentBridgeStopBackgroundTests." + UUID().uuidString)!
        let service = AgentBridgeService(registration: registration,
            client: AgentBridgeControlClient(transport: transport), preferences: preferences,
            requireSignature: {}, clearDisabledPreference: {})
        try await service.stopBackground()
        #expect(await transport.operations == ["quiesce", "stop_background"])
        #expect(registration.calls == ["unregister"])
        #expect(registration.status == .notRegistered)
        #expect(preferences.bool(forKey: AgentBridgeService.disabledKey))
    }
    @Test @MainActor func assignedWorkStopsDisableBeforeAnyUnregister() async {
        let transport = AgentBridgeFixtureTransport([
            ("quiesce", #"{"quiesced":true,"active_run_ids":["run-a"]}"#)
        ])
        let registration = AgentBridgeFixtureRegistration()
        registration.status = .enabled
        let preferences = UserDefaults(suiteName: "AgentBridgeStopBackgroundTests." + UUID().uuidString)!
        let service = AgentBridgeService(registration: registration,
            client: AgentBridgeControlClient(transport: transport), preferences: preferences,
            requireSignature: {}, clearDisabledPreference: {})
        await #expect(throws: AgentBridgeFailure.busy) { try await service.stopBackground() }
        #expect(await transport.operations == ["quiesce"])
        #expect(registration.calls.isEmpty)
        #expect(registration.status == .enabled)
        #expect(!preferences.bool(forKey: AgentBridgeService.disabledKey))
    }
}
