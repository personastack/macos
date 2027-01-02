import AppKit
import PersonaStackCore
import ServiceManagement
import SwiftUI

struct AgentBridgeMenu: View {
    @ObservedObject private var controls = AgentBridgeControls.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Divider()
        LocalPersonaSetupButton()
        LocalPersonaLifecycleActions()
        if controls.localState.needsRecoveryControls {
            Menu("Local Persona Controls") {
                Text("For a Mac you’ve already set up")
                StopLocalPersonasButton()
                ResumeLocalPersonasButton()
            }
        }
        Button("Connect Hermes or OpenClaw…") {
            DesktopSettingsNavigation.shared.show(.externalAgents, openWindow: openWindow)
        }
    }

    static let credentialRecoveryMessage = "Restore access to your login Keychain. Sign out of macOS and sign back in to restart the background helper. Signing out of PersonaStack does not restart it."

    static func localStopCleanupFailure(_ failure: AgentBridgeFailure?) -> String {
        if failure == .credentialUnavailable {
            return "Local runtime stop was confirmed. " + credentialRecoveryMessage
        }
        return "Local runtime stop was confirmed. Background service cleanup is unconfirmed. Check again."
    }
}

private struct LocalPersonaSetupButton: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var controls = AgentBridgeControls.shared
    @ObservedObject private var settings = DesktopEnvironmentSettings.shared

    var body: some View {
        Button(controls.localState.command) {
            DesktopSettingsNavigation.openHosted(path: "/user/kubernetes/clusters", query: ["setup": "this-mac"], openWindow: openWindow)
        }
        .disabled(controls.busy || settings.isApplying)
    }
}

private struct LocalPersonaLifecycleActions: View {
    @ObservedObject private var controls = AgentBridgeControls.shared

    var body: some View {
        if controls.localState == .running {
            StopLocalPersonasButton()
        } else if controls.localState == .stopped {
            ResumeLocalPersonasButton()
        }
    }
}

private struct StopLocalPersonasButton: View {
    @ObservedObject private var controls = AgentBridgeControls.shared

    var body: some View {
        Button("Stop Local Personas…") { Task { await controls.local(.stop) } }
            .disabled(controls.busy)
    }
}

private struct ResumeLocalPersonasButton: View {
    @ObservedObject private var controls = AgentBridgeControls.shared

    var body: some View {
        Button("Resume Local Personas") { Task { await controls.local(.resume) } }
            .disabled(controls.busy)
    }
}

struct LocalPersonasSettingsView: View {
    @ObservedObject private var controls = AgentBridgeControls.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("This Mac runs the work. Your AI provider supplies the model. Keep your Mac awake, connected to the internet and signed in to macOS.")
            Text("Choose an AI provider and assign it to the personas you want to run here. Desktop Control is optional.")
                .foregroundStyle(.secondary)
            if !controls.localMessage.isEmpty {
                Text(controls.localMessage)
            }
            LocalPersonaSetupButton()
                .buttonStyle(.borderedProminent)
            LocalPersonaLifecycleActions()
            Divider()
            DisclosureGroup("Advanced") {
                VStack(alignment: .leading, spacing: 10) {
                    Button("Check Status") { Task { await controls.local(.status) } }
                    // A retired or unresponsive helper cannot report retained files.
                    if controls.localState.needsRecoveryControls {
                        StopLocalPersonasButton()
                        ResumeLocalPersonasButton()
                    }
                    Button("Remove Local Data…", role: .destructive) {
                        Task { await controls.local(.remove) }
                    }
                }
                .disabled(controls.busy)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
            }
        }
        .task { await controls.refreshIfEnabled() }
    }
}

struct ExternalAgentsSettingsView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var controls = AgentBridgeControls.shared
    @ObservedObject private var settings = DesktopEnvironmentSettings.shared
    @AppStorage(AgentBridgeService.disabledKey) private var disabled = false
    @AppStorage(AgentBridgeService.errorKey) private var backgroundError = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Link an existing Hermes or OpenClaw profile to a persona. Linked profiles can keep working after you quit or sign out of PersonaStack. Keep your Mac awake and signed in.")
            Text(controls.externalMessage.isEmpty ? status : controls.externalMessage)
                .foregroundStyle(.secondary)
            if !backgroundError.isEmpty { Text(backgroundError).foregroundStyle(.red) }
            if !disabled && AgentBridgeService.shared.hasRegisteredService {
                Button("Stop Hermes and OpenClaw") { Task { await controls.external(.stop) } }
            }
            if disabled || controls.admissionPaused {
                Button("Resume Hermes and OpenClaw") { Task { await controls.external(.resume) } }
            } else if AgentBridgeService.shared.status != .enabled {
                Button("Enable Hermes and OpenClaw") { Task { await controls.external(.enable) } }
                    .buttonStyle(.borderedProminent)
            }
            Button("Link a Persona…") {
                DesktopSettingsNavigation.openHosted(path: "/user/personas", query: [:], openWindow: openWindow)
            }
            .disabled(settings.isApplying)
        }
        .disabled(controls.busy)
    }

    private var status: String {
        if disabled { return "Hermes and OpenClaw are stopped. Profiles are retained." }
        switch AgentBridgeService.shared.status {
        case .enabled: return "Background helper enabled."
        case .requiresApproval: return "Allow PersonaStack in Login Items & Extensions."
        default: return "Enable background work to connect a profile."
        }
    }
}
