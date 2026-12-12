import AppKit
import PersonaStackCore
import ServiceManagement
import SwiftUI

struct AgentBridgeMenu: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Menu("Background Agents") {
            Section("Agents on This Mac") { LocalAgentActions() }
            Section("Hermes/OpenClaw") { ExternalAgentActions() }
            Divider()
            Button("Background Agents Settings…") {
                DesktopSettingsNavigation.shared.show(.backgroundAgents, openWindow: openWindow)
            }
        }
    }

    static let credentialRecoveryMessage = "Restore access to your login Keychain. Sign out of macOS and sign back in to restart the background helper. Signing out of PersonaStack does not restart it."

    static func localStopCleanupFailure(_ failure: AgentBridgeFailure?) -> String {
        if failure == .credentialUnavailable {
            return "Local runtime stop was confirmed. " + credentialRecoveryMessage
        }
        return "Local runtime stop was confirmed. Background service cleanup is unconfirmed. Check again."
    }

    static func localStatus(_ snapshot: AgentBridgeLocalRuntimeSnapshot) -> String {
        if snapshot.installerActive { return "A local runtime operation is in progress." }
        if snapshot.hasBlockingReason { return "Local runtime status is unavailable. Check again." }
        if snapshot.safeReason == "local_data_removed" { return "Local runtime files were removed. Start a new setup to run agents on this Mac." }
        if snapshot.running { return "Local runtime is running. Agent status is available in settings." }
        if snapshot.installed { return "Local runtime is stopped. Agent files are retained." }
        return "Local runtime is not installed."
    }
}

struct BackgroundAgentsSettingsView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var controls = AgentBridgeControls.shared
    @ObservedObject private var settings = DesktopEnvironmentSettings.shared

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                LocalAgentActions()
                Divider()
                Button("Open Agent Locations…") {
                    DesktopSettingsNavigation.openHosted(path: "/user/kubernetes/clusters", query: [:], openWindow: openWindow)
                }
                .disabled(settings.isApplying)
                Button("Remove Local Data…", role: .destructive) {
                    Task { await controls.local(.remove) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        } label: { Label("Agents on This Mac", systemImage: "desktopcomputer") }
        .disabled(controls.busy)

        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text("Linked profiles can keep working after you quit or sign out of PersonaStack. Keep your Mac awake and signed in.")
                    .foregroundStyle(.secondary)
                ExternalAgentActions()
                Divider()
                Button("Enable Background Agents") { Task { await controls.external(.enable) } }
                Button("Open Agent Personas…") {
                    DesktopSettingsNavigation.openHosted(path: "/user/personas", query: [:], openWindow: openWindow)
                }
                .disabled(settings.isApplying)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        } label: { Label("Hermes/OpenClaw", systemImage: "link") }
        .disabled(controls.busy)
    }
}

private struct LocalAgentActions: View {
    @ObservedObject private var controls = AgentBridgeControls.shared

    var body: some View {
        Text(controls.localMessage).foregroundStyle(.secondary)
        Group {
            Button("Check Status") { Task { await controls.local(.status) } }
            Button("Stop Agents on This Mac…") { Task { await controls.local(.stop) } }
            Button("Resume Agents on This Mac") { Task { await controls.local(.resume) } }
        }
        .disabled(controls.busy)
    }
}

private struct ExternalAgentActions: View {
    @ObservedObject private var controls = AgentBridgeControls.shared
    @AppStorage(AgentBridgeService.disabledKey) private var disabled = false
    @AppStorage(AgentBridgeService.errorKey) private var backgroundError = ""

    var body: some View {
        Text(controls.externalMessage.isEmpty ? status : controls.externalMessage).foregroundStyle(.secondary)
        if !backgroundError.isEmpty { Text(backgroundError).foregroundStyle(.red) }
        Group {
            if !disabled && AgentBridgeService.shared.hasRegisteredService {
                Button("Stop Hermes/OpenClaw") { Task { await controls.external(.stop) } }
            }
            if disabled || controls.admissionPaused {
                Button("Resume Hermes/OpenClaw") { Task { await controls.external(.resume) } }
            }
        }
        .disabled(controls.busy)
    }

    private var status: String {
        if disabled { return "Background agents stopped. Native runtimes remain installed." }
        switch AgentBridgeService.shared.status {
        case .enabled: return "Background helper enabled."
        case .requiresApproval: return "Allow PersonaStack in Login Items & Extensions."
        default: return "Enable background agents in Settings."
        }
    }
}
