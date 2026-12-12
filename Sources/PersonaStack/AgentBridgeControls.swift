import AppKit
import Combine
import PersonaStackCore

/// The menu and Settings issue commands to the same login helper. Keep one
/// operation in flight across both surfaces, but keep each family's result.
@MainActor
final class AgentBridgeControls: ObservableObject {
    static let shared = AgentBridgeControls()

    enum LocalAction { case status, stop, resume, remove }
    enum ExternalAction { case enable, stop, resume }

    @Published private(set) var localMessage = "Status not checked."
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

    func local(_ action: LocalAction, confirm: @MainActor (LocalAction) -> Bool = AgentBridgeControls.confirmLocal) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if action == .stop || action == .remove {
            guard confirm(action) else { return }
        }
        localMessage = "Working…"
        do {
            switch action {
            case .status: break
            case .stop:
                try await service.stopLocalRuntime()
                do { localMessage = AgentBridgeMenu.localStatus(try await service.localRuntimeSnapshot()) }
                catch { localMessage = "Local runtime stop was confirmed. Current status is unavailable. Check again." }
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
                localMessage = "Local runtime files were removed. Cloud connection settings may still need attention."
                do {
                    try await service.retireIfUnused()
                    restoreUpdater()
                } catch {
                    localMessage = "Local runtime files were removed. Background service status is unavailable. Check again."
                }
                return
            }
            localMessage = AgentBridgeMenu.localStatus(try await service.localRuntimeSnapshot())
        } catch {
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
        alert.messageText = "Stop agents on this Mac?"
        alert.informativeText = "This stops the local runtime and interrupts its active work. Agent files are retained. Hermes/OpenClaw connections keep their current state."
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
                externalMessage = "Stop Agents on This Mac before replacing the background helper."
            case .backgroundApprovalRequired:
                externalMessage = "Allow PersonaStack in General → Login Items & Extensions, then retry."
            case .credentialUnavailable:
                externalMessage = AgentBridgeMenu.credentialRecoveryMessage
            default:
                externalMessage = "Background agents are unavailable. Try Enable Background Agents again."
            }
        }
    }
}
