import Foundation
import PersonaStackCore
import ServiceManagement
import Testing
import WebKit
@testable import PersonaStack

private final class LocalClusterLifecycleEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func append(_ value: String) { lock.withLock { entries.append(value) } }
    var values: [String] { lock.withLock { entries } }
}
private final class LocalClusterLifecycleKeychain: DesktopControlKeychainAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: Data] = [:]
    private var locked = false
    private var custodyLocked = false
    func setLocked(_ value: Bool) { lock.withLock { locked = value } }
    func setCustodyLocked(_ value: Bool) { lock.withLock { custodyLocked = value } }
    let refuseWrites: Bool
    let events: LocalClusterLifecycleEvents
    init(key: Data, custody: Data, installationID: String, events: LocalClusterLifecycleEvents, refuseWrites: Bool) {
        entries["ai.personastack.desktop.local-cluster-installation/installation-ed25519-v1"] = key
        if !custody.isEmpty { entries["ai.personastack.desktop.local-cluster-custody/" + installationID] = custody }
        self.events = events; self.refuseWrites = refuseWrites
    }
    func read(service: String, account: String, interaction: DesktopControlKeychainInteraction) throws -> Data? {
        try lock.withLock {
            if locked || (custodyLocked && service.hasSuffix("local-cluster-custody")) { throw AgentBridgeFailure.credentialUnavailable }
            return entries[service + "/" + account]
        }
    }
    func write(_ data: Data, service: String, account: String, interaction: DesktopControlKeychainInteraction) throws {
        guard !refuseWrites else { throw AgentBridgeFailure.credentialUnavailable }
        events.append("key-write")
        lock.withLock { entries[service + "/" + account] = data }
    }
    func remove(service: String, account: String) throws { Issue.record("Lifecycle must not delete retained credentials") }
}
@MainActor private final class LocalClusterLifecycleRegistration: AgentBridgeServiceRegistration {
    var status: SMAppService.Status { .enabled }
    func register() throws { Issue.record("Unexpected registration") }
    func unregister() async throws { Issue.record("Unexpected unregister") }
}
private enum LocalClusterReadbackFailure: Sendable { case unavailable, network }
private enum LocalClusterReadbackScopeChange: Sendable { case none, cookie, document }
@MainActor private final class LocalClusterReadbackFence {
    var cookie = "personastack_session=fixture"
    var invalidate: (() -> Void)?
    let change: LocalClusterReadbackScopeChange
    init(_ change: LocalClusterReadbackScopeChange) { self.change = change }
    func readbackFailed() {
        if change == .cookie { cookie = "personastack_session=changed" }
        if change == .document { invalidate?() }
    }
}
private actor LocalClusterLifecycleHTTP: LocalClusterHTTPTransport {
    enum EnrollmentScenario { case changeAfterPrepare, rejectRedeem, loseRedeemResponse, changeAfterRedeem, rotate }
    let fingerprint: String
    let failStop: Bool
    let failRetire: Bool
    let extraFingerprint: String?
    let readbackFailure: LocalClusterReadbackFailure?
    let readbackFence: LocalClusterReadbackFence
    let events: LocalClusterLifecycleEvents
    private var enrollment: EnrollmentScenario?
    private var eligibility = "eligible"
    private var selected = "controller:a"
    func selectNewController() { selected = "controller:b"; enrollment = .rotate }
    private var workspaceID = "ws-a"
    private var capabilitiesReady = true
    func setEligibility(_ value: String) { eligibility = value }
    func setCapabilitiesReady(_ value: Bool) { capabilitiesReady = value }
    func switchWorkspace() { workspaceID = "ws-b" }
    func simulateEnrollment(_ scenario: EnrollmentScenario) { enrollment = scenario; visible = false }
    private(set) var scopeReads = 0
    private(set) var canonicalTargetReadbacks = 0
    var status = "active"
    var version: Int64 = 7
    var visible = true
    init(fingerprint: String, failStop: Bool, failRetire: Bool, disabled: Bool, extraFingerprint: String?, readbackFailure: LocalClusterReadbackFailure?, readbackFence: LocalClusterReadbackFence, events: LocalClusterLifecycleEvents) {
        status = disabled ? "disabled" : "active"
        self.fingerprint = fingerprint; self.extraFingerprint = extraFingerprint; self.failStop = failStop; self.failRetire = failRetire; self.events = events
        self.readbackFailure = readbackFailure; self.readbackFence = readbackFence
    }
    func request(_ request: URLRequest) async throws -> (Data, Int) {
        let path = try #require(request.url?.path)
        #expect(request.value(forHTTPHeaderField: "X-PersonaStack-Native-Client") == "macos-local-cluster-v1")
        if path == "/user/kubernetes/clusters/native-scope" {
            #expect(request.httpMethod == "GET")
            scopeReads += 1
            if enrollment == .loseRedeemResponse && visible { canonicalTargetReadbacks += 1 }
            if status == "disabled", let readbackFailure {
                events.append("cloud-readback-unavailable")
                await readbackFence.readbackFailed()
                if readbackFailure == .network { throw URLError(.networkConnectionLost) }
                return (Data("{}".utf8), 503)
            }
            let cluster: [String: Any] = ["cluster_id": "cluster-own", "name": "This Mac", "management": ["kind": "macos_app", "installation_id": fingerprint],
                "status": status, "config_version": version, "connection_state": "connected", "agent_connected": status == "active", "agent_capabilities_ready": capabilitiesReady]
            var clusters = visible ? [cluster] : []
            if let extraFingerprint {
                var other = cluster
                other["cluster_id"] = "cluster-another-mac"
                other["management"] = ["kind": "macos_app", "installation_id": extraFingerprint]
                clusters.append(other)
            }
            return (try JSONSerialization.data(withJSONObject: ["user_id": "user-a", "workspace_id": workspaceID, "app_origin": "https://my.personastack.ai",
                "managed_mac_eligibility": eligibility, "cluster_agent_image": selected, "clusters": clusters]), 200)
        }
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "X-PersonaStack-Workspace-ID") == "ws-a")
        let requestBody = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: requestBody) as? [String: Any])
        if path == "/user/kubernetes/clusters/desktop-setups" && enrollment != nil {
            if enrollment == .rotate {
                #expect(body["operation"] as? String == "rotate")
                #expect(body["integration_id"] as? String == "cluster-own")
                #expect(body["expected_config_version"] as? Int64 == version)
                events.append("cloud-rotate-prepare")
            } else {
                #expect(Set(body.keys) == ["installation_public_key", "document_id", "operation", "name"])
                #expect(body["operation"] as? String == "create")
                events.append("cloud-create-prepare")
            }
            if enrollment == .changeAfterPrepare { eligibility = "images_unavailable" }
            var receipt = body
            receipt["setup_id"] = "setup-lost"
            receipt["expires_at"] = ISO8601DateFormatter().string(from: Date().addingTimeInterval(120))
            receipt["user_id"] = "user-a"; receipt["workspace_id"] = "ws-a"
            receipt["app_origin"] = "https://my.personastack.ai"; receipt["installation_id"] = fingerprint
            return (try JSONSerialization.data(withJSONObject: receipt), 200)
        }
        if path == "/user/kubernetes/clusters/desktop-setups/setup-lost/redeem" && enrollment != nil {
            #expect(Set(body.keys) == ["installation_public_key", "document_id", "signature"])
            #expect(Data(base64Encoded: try #require(body["signature"] as? String))?.count == 64)
            if enrollment == .rejectRedeem {
                events.append("cloud-redeem-refused")
                eligibility = "images_unavailable"
                return (Data(#"{"ok":false,"error":{"code":"managed_mac_images_unavailable"}}"#.utf8), 409)
            }
            if enrollment == .changeAfterRedeem || enrollment == .rotate {
                let issued = selected
                visible = true
                if enrollment == .changeAfterRedeem { selectNewController() }
                events.append("cloud-issued-" + issued)
                return (try JSONSerialization.data(withJSONObject: ["cluster_id": "cluster-own", "setup_manifest": "manifest-" + issued,
                    "cluster_agent_image": issued]), 200)
            }
            events.append("cloud-redeem-response-lost")
            visible = true // The API committed before the transport lost its response.
            throw URLError(.networkConnectionLost)
        }
        #expect(body["expected_config_version"] as? Int64 == version)
        switch path {
        case "/user/kubernetes/clusters/cluster-own/stop":
            events.append("cloud-stop")
            return (Data(failStop ? "{}".utf8 : #"{"accepted":true}"#.utf8), failStop ? 503 : 200)
        case "/user/kubernetes/clusters/cluster-own/native-status":
            status = try #require(body["status"] as? String); version += 1
            events.append("cloud-" + status)
            return (try JSONSerialization.data(withJSONObject: ["cluster_id": "cluster-own", "installation_id": fingerprint, "status": status, "config_version": version]), 200)
        case "/user/kubernetes/clusters/cluster-own/retire":
            events.append("cloud-retire")
            if failRetire { return (Data("{}".utf8), 503) }
            visible = false
            return (try JSONSerialization.data(withJSONObject: ["cluster_id": "cluster-own", "installation_id": fingerprint, "retirement_state": "retiring"]), 200)
        default:
            Issue.record("Unexpected cloud operation: \(path)")
            throw AgentBridgeFailure.invalidRequest
        }
    }
}
private actor LocalClusterLifecycleControl: AgentBridgeControlTransport {
    let binding: [String: String]
    let events: LocalClusterLifecycleEvents
    var removed: Bool
    var blank = false
    var unbound = false
    private var pullFailure = false
    private var controllerImage = "controller:a"
    private var controllerReady: Bool? = true
    func setControllerReady(_ ready: Bool?) { controllerReady = ready }
    func failImagePull() { pullFailure = true }
    func recoverImagePull() { pullFailure = false }
    func useUnboundInstallation() { unbound = true }
    var running: Bool
    var partial: Bool
    let repairFails: Bool
    let localStopFails: Bool
    let bindingChangesAfterReadbackFailure: Bool
    var task: [String: Any]?
    init(fingerprint: String, removed: Bool, disabled: Bool, partial: Bool, repairFails: Bool, localStopFails: Bool, bindingChangesAfterReadbackFailure: Bool, events: LocalClusterLifecycleEvents) {
        binding = ["integration_id": "cluster-own", "installation_id": fingerprint]
        self.removed = removed; self.partial = partial; self.repairFails = repairFails; self.localStopFails = localStopFails; self.bindingChangesAfterReadbackFailure = bindingChangesAfterReadbackFailure
        running = !removed && !disabled && !partial; self.events = events
    }
    func exchange(_ request: Data) async throws -> Data {
        let object = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let operation = try #require(object["operation"] as? String)
        let payload = try #require(object["payload"] as? [String: Any])
        let result: [String: Any]
        switch operation {
        case "status": result = ["connections": [], "local_cluster_control_version": 1]
        case "local_cluster_runtime_status":
            var value: [String: Any] = ["installed": !removed && !blank && !partial, "running": running, "kubernetes_available": running, "enabled": running, "installer_active": false]
            if running && !unbound { value["controller_image"] = controllerImage }
            if let controllerReady { value["controller_ready"] = running && !pullFailure && controllerReady }
            if removed { value["safe_reason"] = "local_data_removed"; value["action"] = "none" }
            if partial { value["safe_reason"] = "local_data_unavailable"; value["action"] = "details" }
            if running && pullFailure { value["safe_reason"] = "controller_image_pull_failed"; value["action"] = "retry" }
            result = value
        case "local_cluster_binding":
            var value: [String: Any] = ["removed": removed]
            if blank { value["previous_removed_binding"] = binding } else if !unbound { value["binding"] = binding }
            if bindingChangesAfterReadbackFailure && events.values.contains("cloud-readback-unavailable") {
                var changed = binding; changed["integration_id"] = "cluster-changed"
                value["binding"] = changed
            }
            result = value
        case "local_cluster_status":
            if let task, payload["attempt_id"] != nil || !blank { result = ["local_cluster": task] }
            else { result = ["local_cluster": ["state": "no_task", "action": "none"]] }
        case "local_cluster_runtime_stop":
            if partial { Issue.record("Partial removal must not depend on reconstructing Lima Stop metadata"); throw AgentBridgeFailure.serviceUnavailable }
            events.append("local-stop")
            if localStopFails { throw AgentBridgeFailure.serviceUnavailable }
            running = false; task = nil
            result = ["active": true]
        case "local_cluster_runtime_resume":
            #expect(!removed)
            events.append("local-resume"); running = true
            let scope = try #require(payload["scope"] as? [String: Any])
            let snapshot: [String: Any] = ["attempt_id": "22222222-2222-4222-8222-222222222222", "scope": scope, "state": "completed", "operation": "resume", "action": "none"]
            task = snapshot; result = ["local_cluster": snapshot]
        case "local_cluster_start":
            events.append("local-repair")
            if repairFails { throw AgentBridgeFailure.serviceUnavailable }
            let scope = try #require(payload["scope"] as? [String: Any])
            let snapshot: [String: Any] = ["attempt_id": "22222222-2222-4222-8222-222222222222", "scope": scope, "state": "installed", "operation": "install", "action": "none"]
            task = snapshot; result = ["local_cluster": snapshot]
        case "local_cluster_apply":
            #expect(payload["binding"] as? [String: String] == binding)
            let manifest = try #require(payload["manifest"] as? String)
            #expect(["native-only-fixture", "manifest-controller:b"].contains(manifest))
            let scope = try #require(payload["scope"] as? [String: Any])
            let attempt = try #require(payload["attempt_id"] as? String)
            events.append("local-apply")
            pullFailure = manifest == "native-only-fixture"
            if !pullFailure { controllerImage = "controller:b"; unbound = false }
            let snapshot: [String: Any] = ["attempt_id": attempt, "scope": scope, "state": "completed", "operation": "apply", "action": "none"]
            task = snapshot; result = ["local_cluster": snapshot]
        case "local_cluster_remove", "local_cluster_new_setup":
            let selected = try #require(payload["binding"] as? [String: String])
            #expect(selected == binding)
            if operation == "local_cluster_remove" { running = false; partial = false }
            else { #expect(!running) }
            let scope = try #require(payload["scope"] as? [String: Any])
            let op = operation == "local_cluster_remove" ? "remove" : "new_setup"
            events.append("local-" + op)
            if op == "remove" { removed = true }
            else { #expect(removed); removed = false; blank = true }
            let snapshot: [String: Any] = ["attempt_id": "22222222-2222-4222-8222-222222222222", "scope": scope, "state": "completed", "operation": op, "action": "none"]
            task = snapshot; result = ["local_cluster": snapshot]
        default:
            Issue.record("Unexpected helper operation: \(operation)")
            throw AgentBridgeFailure.invalidRequest
        }
        return try JSONSerialization.data(withJSONObject: ["version": 1, "request_id": object["request_id"]!, "result": result])
    }
}

@Suite @MainActor struct LocalClusterLifecycleManagerTests {
    private struct Rig {
        let manager: LocalClusterSetupManager
        let view: WKWebView
        let keychain: LocalClusterLifecycleKeychain
        let events: LocalClusterLifecycleEvents
        let fingerprint: String
        let http: LocalClusterLifecycleHTTP
        let control: LocalClusterLifecycleControl
    }
    private func rig(removed: Bool = false, disabled: Bool = false, wrongRetainedKey: Bool = false, changeCookieOnThirdRead: Bool = false, partial: Bool = false, repairFails: Bool = false, startupFailure: Bool = false, failStop: Bool = false, failRetire: Bool = false, refuseWrites: Bool = false, readbackFailure: LocalClusterReadbackFailure? = nil, readbackScopeChange: LocalClusterReadbackScopeChange = .none, localStopFails: Bool = false, bindingChangesAfterReadbackFailure: Bool = false, destructiveConsent: Bool = true, missingCustody: Bool = false, legacyCustody: Bool = false, approveRotation: Bool = false) throws -> Rig {
        let key = try LocalClusterInstallationKey(rawRepresentation: Data(repeating: 7, count: 32))
        let retainedKey = wrongRetainedKey ? try LocalClusterInstallationKey(rawRepresentation: Data(repeating: 8, count: 32)) : key
        let events = LocalClusterLifecycleEvents()
        let enrollment = try JSONDecoder().decode(LocalClusterEnrollment.self, from: Data(#"{"cluster_id":"cluster-own","setup_manifest":"native-only-fixture","cluster_agent_image":"controller:a"}"#.utf8))
        let scope = LocalClusterScope(appOrigin: "https://my.personastack.ai", accountID: "user-a", workspaceID: "ws-a", documentID: UUID())
        let custody = LocalClusterCredentialCustody(scope: scope, enrollment: enrollment)
        var saved = try JSONEncoder().encode(custody)
        if legacyCustody {
            var value = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
            value.removeValue(forKey: "clusterAgentImage")
            saved = try JSONSerialization.data(withJSONObject: value)
        }
        let keychain = LocalClusterLifecycleKeychain(key: retainedKey.rawRepresentation, custody: missingCustody ? Data() : saved, installationID: key.installationID, events: events, refuseWrites: refuseWrites)
        let control = LocalClusterLifecycleControl(fingerprint: key.installationID, removed: removed, disabled: disabled, partial: partial, repairFails: repairFails, localStopFails: localStopFails, bindingChangesAfterReadbackFailure: bindingChangesAfterReadbackFailure, events: events)
        let client = AgentBridgeControlClient(transport: control)
        let readbackFence = LocalClusterReadbackFence(readbackScopeChange)
        let http = LocalClusterLifecycleHTTP(fingerprint: key.installationID, failStop: failStop, failRetire: failRetire, disabled: disabled,
            extraFingerprint: wrongRetainedKey ? retainedKey.installationID : nil, readbackFailure: readbackFailure, readbackFence: readbackFence, events: events)
        let preferences = try #require(UserDefaults(suiteName: "LocalClusterLifecycle." + UUID().uuidString))
        let service = AgentBridgeService(registration: LocalClusterLifecycleRegistration(), client: client, preferences: preferences, requireSignature: {}, clearDisabledPreference: {})
        var cookieReads = 0
        let manager = LocalClusterSetupManager(client: client, hosted: LocalClusterEnrollmentClient(transport: http), service: service,
            qualifiedRuntime: true, keychain: keychain, requireSignature: {}, prepareBackgroundEnable: { if startupFailure { throw AgentBridgeFailure.credentialUnavailable } }, approveEnvironment: { _ in },
            helperControlVersion: { 1 }, requirementsReader: { Issue.record("Existing lifecycle must not read fresh setup requirements"); throw AgentBridgeFailure.runtimeUnsupported },
            confirmSetupBudget: { _ in Issue.record("Existing lifecycle must not prompt for fresh setup"); return false }, configuration: { _ in .production }, cookieReader: { _, _ in
                cookieReads += 1
                return changeCookieOnThirdRead && cookieReads >= 3 ? "personastack_session=changed" : readbackFence.cookie
            },
            csrfReader: { _ in "csrf-fixture" }, confirmRemove: { destructiveConsent }, confirmNewSetup: { destructiveConsent }, confirmRotation: {
                events.append(approveRotation ? "rotation-approved" : "rotation-review-declined")
                return approveRotation
            })
        let view = WKWebView(); manager.register(view, appURL: DesktopEnvironmentConfiguration.production.appURL)
        readbackFence.invalidate = { [weak manager, weak view] in
            guard let view else { return }; manager?.invalidate(view)
        }
        return Rig(manager: manager, view: view, keychain: keychain, events: events, fingerprint: key.installationID, http: http, control: control)
    }
    private func run(_ action: String, _ rig: Rig) async throws -> [String: Any] {
        let initial = try await rig.manager.apply(LocalClusterPageCommand.parse(["version": "1", "action": "state", "scope": ""]), view: rig.view)
        let scope = try #require(initial["scope"] as? String)
        return try await rig.manager.apply(LocalClusterPageCommand.parse(["version": "1", "action": action, "scope": scope]), view: rig.view)
    }
    @Test(arguments: ["unknown", "images_unavailable"])
    func deniedImagesSuppressReadyButKeepShutdownAndRemoval(eligibility: String) async throws {
        let rig = try rig()
        let ready = try await run("state", rig)
        #expect(ready["cluster_id"] as? String == "cluster-own")
        await rig.http.setEligibility(eligibility)
        let blocked = try await run("state", rig)
        #expect(blocked["managed_mac_eligibility"] as? String == eligibility)
        #expect(blocked["api_readiness"] as? String == "unknown")
        #expect(blocked["cluster_id"] == nil)
        #expect((blocked["lifecycle"] as? [String: Any])?["available_actions"] as? [String] == ["remove", "stop", "disconnect"])
        let expected: AgentBridgeFailure = eligibility == "unknown" ? .statusUnavailable : .managedImagesUnavailable
        for action in ["repair", "start", "reconnect", "new_setup", "continue"] {
            await #expect(throws: expected) { _ = try await run(action, rig) }
        }
        #expect(rig.events.values.isEmpty)
        _ = try await run("disconnect", rig)
        let removed = try await run("remove", rig)
        #expect((removed["lifecycle"] as? [String: Any])?["local"] as? String == "removed")
        #expect((removed["lifecycle"] as? [String: Any])?["available_actions"] as? [String] == [])
        #expect(rig.events.values == ["cloud-stop", "cloud-disabled", "local-stop", "cloud-retire", "local-remove"])
    }

    @Test func readinessRequiresLiveControllerProof() async throws {
        let rig = try rig()
        for ready in [nil, false] as [Bool?] {
            await rig.control.setControllerReady(ready)
            let blocked = try await run("state", rig)
            #expect(blocked["api_readiness"] as? String != "connected")
            #expect(blocked["cluster_id"] == nil)
        }
        await rig.control.setControllerReady(true)
        let current = try await run("state", rig)
        #expect(current["cluster_id"] as? String == "cluster-own")
        #expect(rig.events.values.isEmpty)
    }

    @Test func olderV1HelperRequiresAnUpdateWhileCleanupRemainsAvailable() async throws {
        let rig = try rig()
        await rig.control.setControllerReady(nil)
        let blocked = try await run("state", rig)
        let native = try #require(blocked["native_status"] as? [String: Any])
        #expect(native["safe_reason"] as? String == "helper_update_required")
        #expect(native["action"] as? String == "update_app")
        #expect(blocked["api_readiness"] as? String == "unknown")
        #expect((blocked["lifecycle"] as? [String: Any])?["available_actions"] as? [String] == ["remove", "stop", "disconnect"])
        for action in ["install", "continue", "repair", "reconnect", "start", "new_setup"] {
            await #expect(throws: AgentBridgeFailure.helperUpdateRequired) { _ = try await run(action, rig) }
        }
        #expect(rig.events.values.isEmpty)
        _ = try await run("disconnect", rig)
        _ = try await run("remove", rig)
        #expect(rig.events.values == ["cloud-stop", "cloud-disabled", "local-stop", "cloud-retire", "local-remove"])
    }

    @Test(arguments: [false, true])
    func oldOrLegacyCredentialNeedsExplicitConsentWithNoMutationOnDecline(legacy: Bool) async throws {
        let rig = try rig(legacyCustody: legacy)
        await rig.http.selectNewController()
        let blocked = try await run("state", rig)
        #expect(blocked["cluster_id"] == nil)
        #expect((blocked["native_status"] as? [String: Any])?["safe_reason"] as? String == "controller_update_required")
        let raw = try JSONSerialization.data(withJSONObject: blocked)
        #expect(!String(decoding: raw, as: UTF8.self).contains("controller:"))
        #expect(rig.events.values.isEmpty)
        await #expect(throws: AgentBridgeFailure.enrollmentUncertain) { _ = try await run("continue", rig) }
        #expect(rig.events.values == ["rotation-review-declined"])
    }

    @Test(arguments: [false, true])
    func staleControllerCanBeReplacedAfterHelperRestartEvenIfPullFailed(failed: Bool) async throws {
        let rig = try rig(approveRotation: true)
        await rig.http.selectNewController()
        if failed { await rig.control.failImagePull() }
        let blocked = try await run("state", rig)
        #expect((blocked["native_status"] as? [String: Any])?["safe_reason"] as? String == "controller_update_required")
        #expect(blocked["api_readiness"] as? String == "unknown")
        #expect(rig.events.values.isEmpty)
        let current = try await run("continue", rig)
        #expect(current["cluster_id"] as? String == "cluster-own")
        #expect(rig.events.values == ["rotation-approved", "local-resume", "cloud-rotate-prepare", "cloud-issued-controller:b", "key-write", "local-apply"])
        let data = try #require(try rig.keychain.read(service: "ai.personastack.desktop.local-cluster-custody", account: rig.fingerprint, interaction: .forbidden))
        let saved = try JSONDecoder().decode(LocalClusterCredentialCustody.self, from: data)
        #expect(saved.clusterAgentImage == "controller:b")
        #expect(saved.manifest == "manifest-controller:b")
    }

    @Test func changedEligibleSelectionAfterRedeemNeverAppliesOldManifest() async throws {
        let rig = try rig(missingCustody: true, approveRotation: true)
        await rig.http.simulateEnrollment(.changeAfterRedeem)
        await rig.control.useUnboundInstallation()
        _ = try await run("repair", rig)
        await #expect(throws: AgentBridgeFailure.controllerUpdateRequired) { _ = try await run("continue", rig) }
        let blocked = try await run("state", rig)
        #expect((blocked["native_status"] as? [String: Any])?["safe_reason"] as? String == "controller_update_required")
        #expect(blocked["cluster_id"] == nil)
        #expect(rig.events.values == ["local-repair", "cloud-create-prepare", "cloud-issued-controller:a", "key-write"])
        let recovered = try await run("continue", rig)
        #expect(recovered["cluster_id"] as? String == "cluster-own")
        #expect(rig.events.values.suffix(5) == ["rotation-approved", "cloud-rotate-prepare", "cloud-issued-controller:b", "key-write", "local-apply"])
    }

    @Test func ineligibleAfterPrepareNeverRedeemsCredentials() async throws {
        let rig = try rig(missingCustody: true)
        await rig.http.simulateEnrollment(.changeAfterPrepare)
        await rig.control.useUnboundInstallation()
        _ = try await run("repair", rig)
        await #expect(throws: AgentBridgeFailure.managedImagesUnavailable) { _ = try await run("continue", rig) }
        let refreshed = try await run("state", rig)
        #expect(refreshed["managed_mac_eligibility"] as? String == "images_unavailable")
        #expect(refreshed["cluster_id"] == nil)
        #expect(rig.events.values == ["local-repair", "cloud-create-prepare"])
    }

    @Test func explicitImageRefusalAllowsUserRetryAfterRecoveryWithoutAutomaticReplay() async throws {
        let rig = try rig(missingCustody: true)
        await rig.http.simulateEnrollment(.rejectRedeem)
        await rig.control.useUnboundInstallation()
        _ = try await run("repair", rig)
        await #expect(throws: AgentBridgeFailure.managedImagesUnavailable) { _ = try await run("continue", rig) }
        await rig.http.setEligibility("eligible")
        let recovered = try await run("state", rig)
        #expect(recovered["cluster_id"] == nil)
        #expect(rig.events.values == ["local-repair", "cloud-create-prepare", "cloud-redeem-refused"])
        await rig.http.simulateEnrollment(.changeAfterPrepare)
        await #expect(throws: AgentBridgeFailure.managedImagesUnavailable) { _ = try await run("continue", rig) }
        #expect(rig.events.values == ["local-repair", "cloud-create-prepare", "cloud-redeem-refused", "cloud-create-prepare"])
    }

    @Test func controllerPullFailureRecoversByPassiveStatusOnlyWithinOriginalWorkspace() async throws {
        let rig = try rig()
        _ = try await run("repair", rig)
        let blocked = try await run("continue", rig)
        let native = try #require(blocked["native_status"] as? [String: Any])
        #expect(native["safe_reason"] as? String == "controller_image_pull_failed")
        #expect(native["action"] as? String == "retry")
        #expect(native["operation"] == nil)
        #expect(blocked["api_readiness"] as? String == "unknown")
        #expect(blocked["cluster_id"] == nil)
        #expect((blocked["lifecycle"] as? [String: Any])?["available_actions"] as? [String] == ["remove", "stop", "disconnect"])
        let scope = try #require(blocked["scope"] as? String)
        let checkAgain = try LocalClusterPageCommand.parse(["version": "1", "action": "state", "scope": scope])
        await rig.control.recoverImagePull()
        await rig.http.setCapabilitiesReady(false)
        let waiting = try await rig.manager.apply(checkAgain, view: rig.view)
        #expect(waiting["api_readiness"] as? String == "waiting_on_cluster_to_connect")
        #expect(waiting["cluster_id"] == nil)
        await rig.http.setCapabilitiesReady(true)
        let ready = try await rig.manager.apply(checkAgain, view: rig.view)
        #expect(ready["api_readiness"] as? String == "connected")
        #expect(ready["cluster_id"] as? String == "cluster-own")
        #expect((ready["native_status"] as? [String: Any])?["safe_reason"] == nil)
        await rig.http.switchWorkspace()
        await #expect(throws: AgentBridgeFailure.scopeChanged) { _ = try await rig.manager.apply(checkAgain, view: rig.view) }
        #expect(rig.events.values == ["local-repair", "local-apply"])
    }
    @Test func lostSuccessfulRedeemRecoversCanonicalTargetWithoutMutationReplayOrRotation() async throws {
        let rig = try rig(missingCustody: true)
        await rig.http.simulateEnrollment(.loseRedeemResponse)
        await rig.control.useUnboundInstallation()
        let prepared = try await run("repair", rig)
        let scope = try #require(prepared["scope"] as? String)
        await #expect(throws: URLError.self) { _ = try await run("continue", rig) }
        let readsBefore = await rig.http.scopeReads
        let recovered = try await rig.manager.apply(LocalClusterPageCommand.parse(["version": "1", "action": "state", "scope": scope]), view: rig.view)
        #expect(await rig.http.scopeReads > readsBefore)
        #expect(await rig.http.canonicalTargetReadbacks == 1)
        #expect(recovered["api_readiness"] as? String == "unknown")
        #expect(recovered["cluster_id"] == nil)
        #expect(rig.events.values == ["local-repair", "cloud-create-prepare", "cloud-redeem-response-lost"])
        await #expect(throws: AgentBridgeFailure.enrollmentUncertain) { _ = try await run("continue", rig) }
        #expect(rig.events.values == ["local-repair", "cloud-create-prepare", "cloud-redeem-response-lost", "rotation-review-declined"])
        let retained = try rig.keychain.read(service: "ai.personastack.desktop.local-cluster-installation", account: "installation-ed25519-v1", interaction: .forbidden)
        let bytes = try #require(retained)
        #expect(try LocalClusterInstallationKey(rawRepresentation: bytes).installationID == rig.fingerprint)
    }

    @Test(arguments: ["remove", "new_setup"])
    func cancelledDestructiveReviewPreservesTargetCredentialsAndNativeState(action: String) async throws {
        let rig = try rig(removed: action == "new_setup", destructiveConsent: false)
        await #expect(throws: AgentBridgeFailure.busy) { _ = try await run(action, rig) }
        #expect(rig.events.values.isEmpty)
        let retainedValue = try rig.keychain.read(service: "ai.personastack.desktop.local-cluster-installation", account: "installation-ed25519-v1", interaction: .forbidden)
        let retained = try #require(retainedValue)
        #expect(try LocalClusterInstallationKey(rawRepresentation: retained).installationID == rig.fingerprint)
        let response = try await run("state", rig)
        #expect((response["lifecycle"] as? [String: Any])?["local"] as? String == (action == "new_setup" ? "removed" : "running"))
        #expect(rig.events.values.isEmpty)
    }

    @Test(arguments: [false, true])
    func sessionAndDocumentRetirementPreserveRunningVMAndBackgroundIntent(session: Bool) async throws {
        let rig = try rig()
        let initial = try await run("state", rig)
        let scope = try #require(initial["scope"] as? String)
        let readsBefore = await rig.http.scopeReads
        if session { rig.manager.invalidateSession() } else { rig.manager.unregister(rig.view) }
        await #expect(throws: AgentBridgeFailure.scopeChanged) {
            _ = try await rig.manager.apply(LocalClusterPageCommand.parse(["version": "1", "action": "remove", "scope": scope]), view: rig.view)
        }
        #expect(rig.events.values.isEmpty)
        #expect(await rig.http.scopeReads == readsBefore)
        // A new authenticated document observes the same target and running VM.
        rig.manager.register(rig.view, appURL: DesktopEnvironmentConfiguration.production.appURL)
        let restored = try await run("state", rig)
        #expect(restored["cluster_id"] as? String == "cluster-own")
        #expect((restored["lifecycle"] as? [String: Any])?["local"] as? String == "running")
        #expect(rig.events.values.isEmpty)
    }

    @Test func disconnectRetainsIndependentStopFailureAfterDisableAndLocalStop() async throws {
        let rig = try rig(failStop: true)
        let response = try await run("disconnect", rig)
        let lifecycle = try #require(response["lifecycle"] as? [String: Any])
        #expect(lifecycle["cloud"] as? String == "disconnected")
        #expect(lifecycle["local"] as? String == "stopped")
        #expect(lifecycle["failure"] as? String == "stop_unconfirmed")
        #expect(rig.events.values == ["cloud-stop", "cloud-disabled", "local-stop"])
    }
    @Test(arguments: [LocalClusterReadbackFailure.unavailable, .network])
    private func disconnectStillStopsLocallyWhenDisabledCloudReadbackIsUnavailable(failure: LocalClusterReadbackFailure) async throws {
        let rig = try rig(readbackFailure: failure)
        let response = try await run("disconnect", rig)
        let lifecycle = try #require(response["lifecycle"] as? [String: Any])
        #expect(lifecycle["cloud"] as? String == "unknown")
        #expect(lifecycle["local"] as? String == "stopped")
        #expect(lifecycle["failure"] as? String == "status_change_unconfirmed")
        #expect(response["api_readiness"] as? String == "unknown")
        #expect(response["cluster_id"] == nil)
        #expect(rig.events.values == ["cloud-stop", "cloud-disabled", "cloud-readback-unavailable", "local-stop", "cloud-readback-unavailable"])
    }
    @Test(arguments: [LocalClusterReadbackScopeChange.cookie, .document])
    private func disconnectReadbackFailureCannotStopAfterRealScopeChange(change: LocalClusterReadbackScopeChange) async throws {
        let rig = try rig(readbackFailure: .unavailable, readbackScopeChange: change)
        await #expect(throws: AgentBridgeFailure.scopeChanged) { _ = try await run("disconnect", rig) }
        #expect(rig.events.values == ["cloud-stop", "cloud-disabled", "cloud-readback-unavailable"])
    }
    @Test func disconnectReadbackFailureCannotStopAfterPrivateBindingChange() async throws {
        let rig = try rig(readbackFailure: .unavailable, bindingChangesAfterReadbackFailure: true)
        await #expect(throws: AgentBridgeFailure.scopeChanged) { _ = try await run("disconnect", rig) }
        #expect(rig.events.values == ["cloud-stop", "cloud-disabled", "cloud-readback-unavailable"])
    }
    @Test func disconnectReadbackAndLocalStopFailureRemainUnconfirmed() async throws {
        let rig = try rig(readbackFailure: .unavailable, localStopFails: true)
        let response = try await run("disconnect", rig)
        let lifecycle = try #require(response["lifecycle"] as? [String: Any])
        #expect(lifecycle["cloud"] as? String == "unknown")
        #expect(lifecycle["local"] as? String == "running")
        #expect(lifecycle["failure"] as? String == "local_stop_unconfirmed")
        #expect(response["api_readiness"] as? String == "unknown")
        #expect(response["cluster_id"] == nil)
        #expect(rig.events.values == ["cloud-stop", "cloud-disabled", "cloud-readback-unavailable", "local-stop", "cloud-readback-unavailable"])
    }
    @Test func healthyResumeDoesNotRepeatFreshSetupConsent() async throws {
        let rig = try rig()
        _ = try await run("start", rig)
        #expect(rig.events.values == ["local-resume"])
    }
    @Test func reconnectReusesCustodyKeyAndExactTargetWithoutRotation() async throws {
        let rig = try rig(disabled: true)
        let response = try await run("reconnect", rig)
        let lifecycle = try #require(response["lifecycle"] as? [String: Any])
        #expect(lifecycle["cloud"] as? String == "connected")
        #expect(lifecycle["local"] as? String == "running")
        #expect(lifecycle["failure"] == nil)
        #expect(rig.events.values == ["cloud-active", "local-resume"])
        let retained = try rig.keychain.read(service: "ai.personastack.desktop.local-cluster-installation", account: "installation-ed25519-v1", interaction: .forbidden)
        let bytes = try #require(retained)
        #expect(try LocalClusterInstallationKey(rawRepresentation: bytes).installationID == rig.fingerprint)
    }
    @Test func cloudRetirementFailureDoesNotClaimLocalFilesWereRetained() async throws {
        let rig = try rig(failRetire: true)
        let response = try await run("remove", rig)
        let lifecycle = try #require(response["lifecycle"] as? [String: Any])
        #expect(lifecycle["local"] as? String == "removed")
        #expect(lifecycle["failure"] as? String == "retirement_unconfirmed")
        #expect(rig.events.values == ["cloud-retire", "local-remove"])
    }
    @Test func pendingCloudRetirementAndCompletedLocalRemovalStaySeparate() async throws {
        let rig = try rig()
        let response = try await run("remove", rig)
        let lifecycle = try #require(response["lifecycle"] as? [String: Any])
        #expect(lifecycle["cloud"] as? String == "retirement_pending")
        #expect(lifecycle["local"] as? String == "removed")
        #expect(lifecycle["available_actions"] as? [String] == ["new_setup"])
    }
    @Test func partialRemovalCanRetryWithoutSeparateLimaStop() async throws {
        let rig = try rig(partial: true, failRetire: true)
        let response = try await run("remove", rig)
        let lifecycle = try #require(response["lifecycle"] as? [String: Any])
        #expect(lifecycle["local"] as? String == "removed")
        #expect(rig.events.values == ["cloud-retire", "local-remove"])
    }
    @Test func fastRepairCompletionDoesNotLeaveRequestActionBusy() async throws {
        let rig = try rig()
        let response = try await run("repair", rig)
        let lifecycle = try #require(response["lifecycle"] as? [String: Any])
        let native = try #require(response["native_status"] as? [String: Any])
        #expect(lifecycle["action"] as? String == "none")
        #expect(native["state"] as? String == "installed")
        #expect(rig.events.values == ["local-repair"])
    }
    @Test func failedRepairDoesNotLeaveRequestActionBusy() async throws {
        let rig = try rig(repairFails: true)
        await #expect(throws: AgentBridgeFailure.serviceUnavailable) { _ = try await run("repair", rig) }
        let response = try await run("state", rig)
        let lifecycle = try #require(response["lifecycle"] as? [String: Any])
        #expect(lifecycle["action"] as? String == "none")
        #expect(rig.events.values == ["local-repair"])
    }
    @Test func externalStartupCredentialErrorIsNotLocalCustodyGuidance() async throws {
        let rig = try rig(startupFailure: true)
        await #expect(throws: AgentBridgeFailure.credentialUnavailable) { _ = try await run("repair", rig) }
        let response = try await run("state", rig)
        let native = try #require(response["native_status"] as? [String: Any])
        #expect(native["safe_reason"] as? String != "local_credentials_unavailable")
        #expect(rig.events.values.isEmpty)
    }
    @Test func lockedNativeKeyCanBeRecheckedWithoutGeneratingAnotherIdentity() async throws {
        let rig = try rig()
        rig.keychain.setLocked(true)
        let blocked = try await run("repair", rig)
        #expect((blocked["native_status"] as? [String: Any])?["safe_reason"] as? String == "local_credentials_unavailable")
        rig.keychain.setLocked(false)
        let refreshed = try await run("state", rig)
        let native = try #require(refreshed["native_status"] as? [String: Any])
        let lifecycle = try #require(refreshed["lifecycle"] as? [String: Any])
        #expect(native["safe_reason"] as? String != "local_credentials_unavailable")
        #expect((lifecycle["available_actions"] as? [String])?.contains("repair") == true)
        #expect(lifecycle["failure"] == nil)
        _ = try await run("repair", rig)
        #expect(rig.events.values == ["local-repair"])
    }
    @Test func lockedNativeCustodyCanBeRecheckedBeforeSameTargetReconnect() async throws {
        let rig = try rig(disabled: true)
        rig.keychain.setCustodyLocked(true)
        let blocked = try await run("reconnect", rig)
        #expect((blocked["native_status"] as? [String: Any])?["safe_reason"] as? String == "local_credentials_unavailable")
        rig.keychain.setCustodyLocked(false)
        let refreshed = try await run("state", rig)
        #expect((refreshed["native_status"] as? [String: Any])?["safe_reason"] as? String != "local_credentials_unavailable")
        _ = try await run("reconnect", rig)
        #expect(rig.events.values == ["cloud-active", "local-resume"])
    }
    @Test func anotherOwnedMacKeyCannotCreateOrSelectATargetForThisRuntime() async throws {
        let rig = try rig(wrongRetainedKey: true)
        let response = try await run("install", rig)
        #expect(response["api_readiness"] as? String == "unknown")
        #expect(response["cluster_id"] == nil)
        #expect((response["native_status"] as? [String: Any])?["safe_reason"] as? String == "local_credentials_unavailable")
        #expect(rig.events.values.isEmpty)
    }
    @Test func changedCookieDuringNativeStateCannotEmitPriorReadyTarget() async throws {
        let rig = try rig(changeCookieOnThirdRead: true)
        await #expect(throws: AgentBridgeFailure.scopeChanged) { _ = try await run("state", rig) }
        #expect(rig.events.values.isEmpty)
    }
    @Test func blankSetupCannotRekeyAnExistingRuntime() async throws {
        let rig = try rig()
        let response = try await run("new_setup", rig)
        let lifecycle = try #require(response["lifecycle"] as? [String: Any])
        #expect(lifecycle["failure"] as? String == "new_setup_unconfirmed")
        #expect(rig.events.values.isEmpty)
    }
    @Test func failedFreshKeyWriteCannotReleaseRemovedTombstone() async throws {
        let rig = try rig(removed: true, refuseWrites: true)
        let response = try await run("new_setup", rig)
        let lifecycle = try #require(response["lifecycle"] as? [String: Any])
        #expect(lifecycle["local"] as? String == "removed")
        #expect(lifecycle["failure"] as? String == "new_setup_unconfirmed")
        #expect(!rig.events.values.contains("local-new_setup"))
    }
    @Test func explicitBlankSetupPersistsFreshIdentityBeforeReleasingTombstone() async throws {
        let rig = try rig(removed: true)
        let response = try await run("new_setup", rig)
        let lifecycle = try #require(response["lifecycle"] as? [String: Any])
        #expect(lifecycle["cloud"] as? String == "unknown")
        #expect(lifecycle["local"] as? String == "stopped")
        #expect(lifecycle["available_actions"] as? [String] == ["install"])
        #expect(rig.events.values == ["key-write", "local-new_setup"])
        let retained = try rig.keychain.read(service: "ai.personastack.desktop.local-cluster-installation", account: "installation-ed25519-v1", interaction: .forbidden)
        let bytes = try #require(retained)
        #expect(try LocalClusterInstallationKey(rawRepresentation: bytes).installationID != rig.fingerprint)
    }
}
