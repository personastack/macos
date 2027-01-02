import AppKit
import Combine
import PersonaStackCore

/// Machine state only. Provider assignments and persona activity belong to the hosted app.
enum LocalPersonaState {
    case unchecked, absent, preparing, running, stopped, unavailable

    init(installed: Bool, running: Bool, active: Bool, blocked: Bool) {
        if active { self = .preparing }
        else if running { self = .running }
        else if blocked { self = .unavailable }
        else { self = installed ? .stopped : .absent }
    }

    var command: String {
        switch self {
        case .running, .stopped: "Manage Local Personas…"
        default: "Run Agent Personas on This Mac…"
        }
    }

    var needsRecoveryControls: Bool {
        self == .unchecked || self == .unavailable || self == .preparing
    }

    var message: String {
        switch self {
        case .unchecked: ""
        case .absent: "This Mac hasn’t been set up to run personas."
        case .preparing: "Local setup is in progress."
        case .running: "The local runtime is running. Check your AI provider for assigned personas."
        case .stopped: "The local runtime is stopped. Your files are retained."
        case .unavailable: "Local runtime status is unavailable. Check again."
        }
    }
}

/// The menu and Settings issue commands to the same login helper. Keep one
/// operation in flight across both surfaces, but keep each family's result.
@MainActor
final class AgentBridgeControls: ObservableObject {
    static let shared = AgentBridgeControls()

    enum LocalAction { case status, stop, resume, remove }
    enum ExternalAction { case enable, stop, resume }

    @Published private(set) var localState = LocalPersonaState.unchecked
    @Published private(set) var localMessage = ""
    private var observation = 0
    @Published private(set) var externalMessage = ""
    @Published private(set) var admissionPaused = false
    @Published private(set) var busy = false

    private let service: AgentBridgeService
    private let prepareUpdater: () throws -> Void
    private let restoreUpdater: () -> Void

    init(service: AgentBridgeService = .shared,
         prepareUpdater: @escaping () throws -> Void = { try DesktopUpdater.shared.prepareToEnableBackgroundAgents() },
         restoreUpdater: @escaping () -> Void = { DesktopUpdater.shared.restoreAutomaticDownloadsAfterAgentsStopped() }) {
        self.service = service
        self.prepareUpdater = prepareUpdater
        self.restoreUpdater = restoreUpdater
    }

    func refreshForMenu(_ menu: NSMenu) async {
        guard menu.item(withTitle: localState.command) != nil else { return }
        await refreshIfEnabled()
    }

    // A passive check must never register a helper or delay an explicit Stop.
    func refreshIfEnabled() async {
        guard !busy else { return }
        guard service.status == .enabled else {
            if localState == .running || localState == .preparing { display(.unavailable) }
            return
        }
        observation += 1
        let request = observation
        let snapshot = try? await service.localRuntimeSnapshot()
        guard !busy, request == observation else { return }
        if let snapshot { display(snapshot) }
        else { display(.unavailable) }
    }

    func observe(_ runtime: LocalClusterRuntimeStatus) {
        guard !busy else { return }
        display(LocalPersonaState(installed: runtime.installed, running: runtime.running,
                                  active: runtime.installerActive, blocked: runtime.reason != nil && !runtime.verifiedRemoved))
    }

    private func display(_ snapshot: AgentBridgeLocalRuntimeSnapshot) {
        display(LocalPersonaState(installed: snapshot.installed, running: snapshot.running,
                                  active: snapshot.installerActive, blocked: snapshot.hasBlockingReason))
    }

    private func display(_ state: LocalPersonaState) {
        observation += 1
        if state != localState { localState = state }
        if localMessage != state.message { localMessage = state.message }
    }

    func local(_ action: LocalAction, confirm: @MainActor (LocalAction) -> Bool = AgentBridgeControls.confirmLocal) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if action == .stop || action == .remove {
            guard confirm(action) else { return }
        }
        observation += 1
        localMessage = "Working…"
        do {
            switch action {
            case .status: break
            case .stop:
                try await service.stopLocalRuntime()
                do { display(try await service.localRuntimeSnapshot()) }
                catch {
                    display(.stopped)
                    localMessage = "Local runtime stop was confirmed. Current status is unavailable. Check again."
                }
                do {
                    try await service.retireIfUnused()
                    restoreUpdater()
                } catch {
                    localMessage = AgentBridgeMenu.localStopCleanupFailure(error as? AgentBridgeFailure)
                }
                return
            case .resume:
                try prepareUpdater()
                try await service.resumeLocalRuntime()
            case .remove:
                try await service.removeLocalRuntimeData()
                display(.absent)
                localMessage = "Local runtime files were removed. Cloud connection settings may still need attention."
                do {
                    try await service.retireIfUnused()
                    restoreUpdater()
                } catch {
                    localMessage = "Local runtime files were removed. Background service status is unavailable. Check again."
                }
                return
            }
            display(try await service.localRuntimeSnapshot())
        } catch {
            display(.unavailable)
            switch error as? AgentBridgeFailure {
            case .backgroundApprovalRequired:
                localMessage = "Allow PersonaStack in General → Login Items & Extensions, then check again."
            case .busy, .localRuntimeActive:
                localMessage = "A local operation is still finishing. Check again."
            default:
                localMessage = action == .remove
                    ? "Local removal has not been confirmed. Check status before retrying."
                    : "Local runtime status is unavailable. Check again. Existing files are retained."
            }
        }
    }

    static func confirmLocal(_ action: LocalAction) -> Bool {
        if action == .remove {
            let alert = LocalClusterRemovalConfirmation.makeAlert(
                messageText: "Remove local agent files?",
                informativeText: "This stops the managed runtime and permanently removes its local agent files. This cannot be undone. Cloud connections may still need attention in Settings. Hermes/OpenClaw files are unchanged.",
                alertStyle: .warning)
            return alert.runModal() == .alertFirstButtonReturn
        }
        let alert = NSAlert()
        alert.messageText = "Stop local personas?"
        alert.informativeText = "This interrupts work running on this Mac. Files and persona pause settings are preserved. Hermes and OpenClaw connections are unaffected."
        alert.addButton(withTitle: "Stop")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func external(_ action: ExternalAction) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        externalMessage = "Working…"
        do {
            switch action {
            case .enable, .resume:
                try prepareUpdater()
                try await service.ensureEnabled()
                try await service.resume()
            case .stop:
                try await service.stopBackground()
                restoreUpdater()
            }
            // Hosted setup can change the same helper after this action. Let
            // the views derive normal status from registration and saved intent.
            externalMessage = ""
            admissionPaused = false
        } catch {
            if action == .stop && error as? AgentBridgeFailure == .busy { admissionPaused = true }
            switch error as? AgentBridgeFailure {
            case .busy:
                externalMessage = "Finish or stop assigned work, then retry. If an update is staged, finish it first."
            case .localRuntimeActive:
                externalMessage = "Choose Stop Local Personas before replacing the background helper."
            case .backgroundApprovalRequired:
                externalMessage = "Allow PersonaStack in General → Login Items & Extensions, then retry."
            case .credentialUnavailable:
                externalMessage = AgentBridgeMenu.credentialRecoveryMessage
            default:
                externalMessage = "Hermes and OpenClaw are unavailable. Check their settings and try again."
            }
        }
    }
}
