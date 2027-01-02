import Foundation
import Combine
import PersonaStackCore
import Testing
@testable import PersonaStack

@Suite struct DesktopControlPresentationTests {
    @Test @MainActor func cuaRecoveryDoesNotLeaveASecondConnectionFailure() {
        let failures: [Error] = [CuaMCPProxyError.serviceMismatch, CuaDriverInstallError.invalidSignature,
                                 CuaStandaloneServiceError.startTimedOut]
        for failure in failures {
            let connectionFailure = DesktopControlRuntime.connectionFailureMessage(failure)
            let failed = DesktopControlPresentation(enabled: true, paused: false, connected: true,
                readiness: "cua_unavailable", hasError: !connectionFailure.isEmpty)
            #expect(failed.message == "CUA connection needs attention")
            let recovered = DesktopControlPresentation(enabled: true, paused: false, connected: true,
                readiness: "ready", hasError: !connectionFailure.isEmpty)
            #expect(recovered.state == .ready)
        }
    }

    @Test @MainActor func cuaReadinessDoesNotHideConnectionOrCredentialFailures() {
        let failures: [Error] = [DesktopControlEnrollmentError.credentialAccessRequired,
                                 URLError(.notConnectedToInternet)]
        for failure in failures {
            let connectionFailure = DesktopControlRuntime.connectionFailureMessage(failure)
            #expect(connectionFailure == failure.localizedDescription)
            let state = DesktopControlPresentation(enabled: true, paused: false, connected: true,
                readiness: "ready", hasError: !connectionFailure.isEmpty)
            #expect(state.state == .needsAttention)
        }
    }

    @Test @MainActor func unchangedPollingDoesNotInvalidateMenuPresentation() {
        var current = DesktopControlPresentation(enabled: true, paused: false, connected: true, readiness: "ready")
        let store = DesktopControlPresentationStore(snapshotProvider: { current })
        var changes = 0
        let observation = store.objectWillChange.sink { changes += 1 }
        for _ in 0..<5 { store.refresh() }
        #expect(changes == 0)
        current = DesktopControlPresentation(enabled: true, paused: true, connected: true, readiness: "ready")
        store.refresh()
        #expect(changes == 1 && store.snapshot.state == .paused)
        store.refresh()
        #expect(changes == 1)
        withExtendedLifetime(observation) {}
    }
    private var activity: DesktopControlActivity {
        .init(personaName: "Prototype", workspaceName: "Home", operation: .shell, elapsedSeconds: 125)
    }

    @Test func enabledDoesNotImplyConnectedOrReady() {
        let offline = DesktopControlPresentation(enabled: true, paused: false, connected: false, readiness: "ready")
        #expect(offline.state == .connecting)
        let denied = DesktopControlPresentation(enabled: true, paused: false, connected: true, readiness: "permission_required")
        #expect(denied.state == .needsAttention)
        #expect(offline.symbol != denied.symbol)
    }

    @Test func activeOwnerAndElapsedTimeAreVisibleOnlyForCurrentConnection() {
        let active = DesktopControlPresentation(enabled: true, paused: false, connected: true, readiness: "ready", activity: activity)
        #expect(active.state == .controlling)
        #expect(active.activity?.ownerLabel == "Prototype · Home")
        #expect(active.activity?.elapsedLabel == "2 min")
        let disconnected = DesktopControlPresentation(enabled: true, paused: false, connected: false, readiness: "ready", activity: activity)
        #expect(disconnected.activity == nil)
        let paused = DesktopControlPresentation(enabled: true, paused: true, connected: true, readiness: "ready", activity: activity)
        #expect(paused.activity == nil)
        let switching = DesktopControlPresentation(enabled: true, paused: false, connected: true, readiness: "ready",
                                                  environmentSwitchPending: true, activity: activity)
        #expect(switching.activity == nil)
    }

    @Test func degradedActiveWorkKeepsStopAvailable() throws {
        let state = DesktopControlPresentation(enabled: true, paused: false, connected: true,
                                               readiness: "permission_required", hasError: true, activity: activity)
        #expect(state.activity != nil)
        let action = try #require(DesktopMenuRelayAction(relayEnabled: true, relayPaused: false, hasError: true,
                                                       hasTrustedConfiguration: true, environmentSwitchPending: false,
                                                       activelyControlling: state.activity != nil))
        #expect(action.title == "Stop Desktop Control")
        #expect(action.isEnabled)
    }

    @Test func cleanupDoesNotClaimControlStoppedSuccessfully() {
        let pending = DesktopControlPresentation(enabled: true, paused: true, connected: true, readiness: "paused", cleanupPending: true)
        #expect(pending.message == "Stopping Desktop Control…")
        let failed = DesktopControlPresentation(enabled: true, paused: true, connected: true, readiness: "paused", cleanupFailed: true)
        #expect(failed.state == .needsAttention)
        #expect(failed.message == "Desktop Control cleanup needs attention.")
    }

    @Test func disconnectedPauseDoesNotClaimAnActiveConnection() {
        let state = DesktopControlPresentation(enabled: true, paused: true, connected: false, readiness: "paused")
        #expect(state.message == "Desktop Control paused. Disconnected.")
    }

    @Test func categoriesNeverUseRemoteArgumentsOrUnknownOperationText() {
        #expect(DesktopControlActivityKind(operation: "desktop_control_execute") == .shell)
        #expect(DesktopControlActivityKind(operation: "secret command text") == nil)
        #expect(DesktopControlActivityKind(operation: "desktop_control_status") == nil)
    }

    @Test func reportHasOnlyAllowlistedLocalStatus() {
        let report = Self.report()
        #expect(report.text.contains("Processes: 2"))
        #expect(report.text.contains("Last successful connection: Not observed"))
        #expect(!report.text.contains("Prototype"))
        #expect(!report.text.contains("Home"))
        #expect(!report.text.contains("control_token"))
        #expect(report.text.count < 1500)
    }

    static func report() -> DesktopControlDiagnosticReport {
        .init(appVersion: "0.1.0", driverVersion: "0.91.1", state: .ready, connected: true,
              lastConnection: nil, guiReady: true, nativeReady: true, session: .unlocked,
              login: .enabled, reconnectPending: false, cleanupPending: false,
              resources: .init(activeProcesses: 2, openFileHandles: 1, bufferedOutputBytes: 32, outputGapsTotal: 0))
    }
}

@MainActor
@Suite struct DesktopControlDiagnosticsModelTests {
    @Test func openingReadsWithoutRepairAndClosingFencesThePendingRead() async {
        var finish: CheckedContinuation<DesktopControlDiagnosticReport, Never>?
        var reads = 0
        var repairs = 0
        let model = DesktopControlDiagnosticsModel(read: {
            reads += 1
            return await withCheckedContinuation { finish = $0 }
        }, repair: { repairs += 1 })
        model.start()
        for _ in 0..<100 where finish == nil { await Task.yield() }
        #expect(reads == 1)
        #expect(repairs == 0)
        model.stop()
        finish?.resume(returning: DesktopControlPresentationTests.report())
        for _ in 0..<10 { await Task.yield() }
        #expect(model.report == nil)
        #expect(repairs == 0)
    }

    @Test func repairIsExplicitAndFailureRemainsVisible() async {
        struct Failure: LocalizedError { var errorDescription: String? { "Service unavailable" } }
        var repairs = 0
        let model = DesktopControlDiagnosticsModel(read: { DesktopControlPresentationTests.report() }, repair: {
            repairs += 1
            throw Failure()
        })
        #expect(repairs == 0)
        await model.repairControl()
        #expect(repairs == 1)
        #expect(!model.isRepairing)
        #expect(model.repairError == DesktopControlRuntime.cuaSetupFailureMessage(Failure()))
        #expect(!model.needsCuaSetup)
        #expect(model.cuaGuidance == nil)
    }
}

@MainActor @Test func cuaConnectionCheckShowsProgressThenSuccessAndRefreshesReport() async {
    var finish: CheckedContinuation<Void, Never>?
    var reads = 0
    let model = DesktopControlDiagnosticsModel(read: {
        reads += 1
        return DesktopControlPresentationTests.report()
    }, repair: { await withCheckedContinuation { finish = $0 } })
    let check = Task { await model.repairControl() }
    for _ in 0..<100 where finish == nil { await Task.yield() }
    #expect(model.isRepairing)
    #expect(model.repairMessage == "Checking CUA connection…")
    await model.repairControl()
    #expect(reads == 0)
    finish?.resume()
    await check.value
    #expect(!model.isRepairing && model.repairError == nil)
    #expect(model.repairMessage?.contains("CUA is ready") == true)
    #expect(reads == 1 && model.report != nil)
}

@MainActor @Test func desktopClosingDiagnosticsFencesCheckResult() async {
    var finish: CheckedContinuation<Void, Never>?
    let model = DesktopControlDiagnosticsModel(read: {
        Issue.record("A closed check must not refresh the report")
        return DesktopControlPresentationTests.report()
    }, repair: { await withCheckedContinuation { finish = $0 } })
    let check = Task { await model.repairControl() }
    for _ in 0..<100 where finish == nil { await Task.yield() }
    model.stop()
    finish?.resume()
    await check.value
    #expect(model.report == nil && model.repairMessage == nil && model.repairError == nil)
}

@MainActor @Test func desktopClosedCheckCannotClearReopenedCheckProgress() async {
    var pending: [CheckedContinuation<Void, Never>] = []
    let model = DesktopControlDiagnosticsModel(read: { DesktopControlPresentationTests.report() }, repair: {
        await withCheckedContinuation { pending.append($0) }
    })
    let old = Task { await model.repairControl() }
    for _ in 0..<100 where pending.count < 1 { await Task.yield() }
    model.stop()
    #expect(!model.isRepairing)
    let current = Task { await model.repairControl() }
    for _ in 0..<100 where pending.count < 2 { await Task.yield() }
    pending[0].resume()
    await old.value
    #expect(model.isRepairing)
    #expect(model.repairMessage == "Checking CUA connection…")
    pending[1].resume()
    await current.value
    #expect(!model.isRepairing)
    #expect(model.repairMessage?.contains("CUA is ready") == true)
}
