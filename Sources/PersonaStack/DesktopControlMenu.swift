import AppKit
import Combine
import PersonaStackCore
import ServiceManagement
import SwiftUI

@MainActor
private final class DesktopControlMenuStatus: ObservableObject {
    static let shared = DesktopControlMenuStatus()
    @Published var revision = 0
    private var refresh: AnyCancellable?

    init() {
        // Menu tracking must not rebuild SwiftUI's native submenu hierarchy.
        refresh = Timer.publish(every: 2, on: .main, in: .default)
            .autoconnect()
            .sink { [weak self] _ in self?.revision &+= 1 }
    }
}

struct DesktopControlMenu: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var serverSettings = DesktopEnvironmentSettings.shared
    @AppStorage("desktopControlLoginItemError") private var loginItemError = ""
    @ObservedObject private var status = DesktopControlMenuStatus.shared
    @ObservedObject private var presentation = DesktopControlPresentationStore.shared
    private let relay = DesktopRelayPreferences()

    var body: some View {
        Button("Open PersonaStack") {
            MainWebViewHost.showMainWindow {
                openWindow(id: "personastack-main")
            }
        }
        Divider()
        connectionStatus
        if let activity = presentation.snapshot.activity {
            Text(activity.ownerLabel)
            Text("\(activity.operation?.rawValue ?? "Control session") · \(activity.elapsedLabel)")
                .font(.caption)
        }
        if !loginItemError.isEmpty {
            Text(loginItemError)
                .font(.caption)
                .foregroundStyle(.red)
        }
        if let action = relayAction {
            Button(action.title) {
                toggleRelay()
            }
            .disabled(!action.isEnabled)
        }
        Divider()
        Menu {
            Text(DesktopControlRuntime.shared.isCuaReady() ? "CUA: Ready" : "CUA: Not ready")
            Button("Desktop Control Settings…") {
                DesktopSettingsNavigation.shared.show(.desktopControl, openWindow: openWindow)
            }
        } label: {
            Label { Text("Desktop Control") } icon: {
                Image(nsImage: DesktopControlIcon.image).renderingMode(.original)
            }
        }
        AgentBridgeMenu()
        IMessageMenu()
        Divider()
        Button("Settings…") { DesktopSettingsNavigation.shared.show(openWindow: openWindow) }
        Button("Check for Updates…") { DesktopUpdater.shared.checkForUpdates() }
        Divider()
        Button("Quit PersonaStack") {
            NSApp.terminate(nil)
        }
    }

    private var connectionStatus: some View {
        Label { Text(relayStatus) } icon: {
            if presentation.snapshot.state == .controlling {
                Image(nsImage: DesktopControlIcon.image).renderingMode(.original)
            } else {
                Image(systemName: presentation.snapshot.symbol)
            }
        }
            .foregroundStyle(statusColor)
            .onReceive(status.objectWillChange) { _ in
                DesktopLoginItemRegistration.clearResolvedApprovalError()
            }
    }

    private var relayAction: DesktopMenuRelayAction? {
        DesktopMenuRelayAction(relayEnabled: relay.relayEnabled, relayPaused: relay.relayPaused,
                               hasError: !relay.relayError.isEmpty,
                               hasTrustedConfiguration: serverSettings.hasTrustedConfiguration,
                               environmentSwitchPending: DesktopControlRuntime.shared.hasPendingEnvironmentSwitch,
                               activelyControlling: presentation.snapshot.activity != nil,
                               cleanupPending: presentation.snapshot.cleanupPending)
    }

    private var relayStatus: String {
        _ = status.revision
        if !serverSettings.hasTrustedConfiguration { return "Set all three server URLs to enable Desktop Control" }
        if DesktopControlRuntime.shared.hasPendingEnvironmentSwitch { return "Server change incomplete. Retry Settings → Servers, check the CUA connection, or disconnect." }
        return presentation.snapshot.message
    }

    private var statusColor: Color {
        switch presentation.snapshot.state {
        case .ready: .green
        case .controlling: .blue
        case .needsAttention: .orange
        default: .secondary
        }
    }

    @MainActor
    private func toggleRelay() {
        loginItemError = ""
        let runtime = DesktopControlRuntime.shared
        if runtime.presentationSnapshot().activity != nil || (relay.relayEnabled && !relay.relayPaused && relay.relayError.isEmpty) {
            guard let generation = runtime.beginPause() else { return }
            relay.relayPaused = true
            presentation.refresh()
            Task {
                await runtime.pause(generation: generation)
                guard runtime.isCurrentLifecycle(generation) else { return }
                relay.relayPaused = runtime.paused
                presentation.refresh()
            }
            return
        }
        Task { await resumeRelay() }
    }

    @MainActor
    private func resumeRelay() async {
        let runtime = DesktopControlRuntime.shared
        var generation: UUID?
        relay.relayError = ""
        do {
            let current = try runtime.beginResume()
            generation = current
            try await runtime.authorizeSavedInstallation(generation: current)
            try await runtime.resume(generation: current)
            guard runtime.isCurrentLifecycle(current) else { return }
            guard runtime.hasActiveInstallation else {
                relay.relayEnabled = false
                relay.relayPaused = false
                relay.relayError = "No active Desktop Control configuration remains. Open PersonaStack to add one."
                return
            }
            relay.relayEnabled = true
            relay.relayPaused = false
        } catch is CancellationError {
            return
        } catch {
            guard let generation, runtime.isCurrentLifecycle(generation) else { return }
            relay.relayError = DesktopControlRuntime.connectionFailureMessage(error)
            relay.relayEnabled = runtime.hasActiveInstallation
            relay.relayPaused = runtime.paused
        }
    }
}

@MainActor
private struct DesktopRelayPreferences {
    private var serverSettings: DesktopEnvironmentSettings { .shared }

    var relayEnabled: Bool {
        get { serverSettings.hasTrustedConfiguration && UserDefaults.standard.bool(forKey: preferenceKey(DesktopControlPreferenceKeys.relayEnabled)) }
        nonmutating set {
            guard serverSettings.hasTrustedConfiguration else { return }
            UserDefaults.standard.set(newValue, forKey: preferenceKey(DesktopControlPreferenceKeys.relayEnabled))
        }
    }

    var relayPaused: Bool {
        get {
            serverSettings.hasTrustedConfiguration
                && (UserDefaults.standard.bool(forKey: preferenceKey(DesktopControlPreferenceKeys.relayPaused))
                    || DesktopControlRuntime.shared.paused)
        }
        nonmutating set {
            guard serverSettings.hasTrustedConfiguration else { return }
            UserDefaults.standard.set(newValue, forKey: preferenceKey(DesktopControlPreferenceKeys.relayPaused))
        }
    }

    var relayError: String {
        get { serverSettings.hasTrustedConfiguration ? UserDefaults.standard.string(forKey: preferenceKey(DesktopControlPreferenceKeys.relayError)) ?? "" : "" }
        nonmutating set {
            guard serverSettings.hasTrustedConfiguration else { return }
            UserDefaults.standard.set(newValue, forKey: preferenceKey(DesktopControlPreferenceKeys.relayError))
        }
    }

    private func preferenceKey(_ key: (DesktopEnvironmentConfiguration) -> String) -> String {
        key(serverSettings.configuration)
    }
}

struct GeneralSettingsView: View {
    @AppStorage("desktopControlLoginItemError") private var loginItemError = ""
    @State private var changingLoginItem = false
    @ObservedObject private var status = DesktopControlMenuStatus.shared

    var body: some View {
        let _ = status.revision
        let service = DesktopLoginItemRegistration.Service.current
        Group {
            Toggle("Launch at Login", isOn: Binding(
                get: { service.launchAtLoginEnabled },
                set: { enabled in setLaunchAtLogin(enabled) }
            ))
            if !service.launchAtLoginEnabled && service.awaitingApproval {
                Button("Cancel Launch at Login Request") { setLaunchAtLogin(false) }
            }
        }
        .disabled(changingLoginItem || service.hasPendingRegistration || !service.isAcceptingRegistrations)
        Text("Open PersonaStack automatically when you sign in. Turning this off also disables automatic recovery after a crash.")
            .foregroundStyle(.secondary)
        if !loginItemError.isEmpty {
            Text(loginItemError).foregroundStyle(.red)
        }
    }

    @MainActor
    private func setLaunchAtLogin(_ enabled: Bool) {
        guard !changingLoginItem else { return }
        changingLoginItem = true
        Task {
            loginItemError = await Self.requestLaunchAtLogin(enabled)
            changingLoginItem = false
        }
    }

    @MainActor
    static func requestLaunchAtLogin(
        _ enabled: Bool = true,
        register: @MainActor () async throws -> SMAppService.Status = { try await DesktopLoginItemRegistration.registerCurrentExecutable() },
        disable: @MainActor () async throws -> Void = { try await DesktopLoginItemRegistration.disableLaunchAtLogin() },
        openSettings: @MainActor () -> Void = { SMAppService.openSystemSettingsLoginItems() }
    ) async -> String {
        do {
            if !enabled {
                try await disable()
                return ""
            }
            let status = try await register()
            guard status != .enabled else { return "" }
            openSettings()
            return status == .requiresApproval ? DesktopLoginItemRegistration.approvalMessage : DesktopLoginItemRegistration.unconfirmedMessage
        } catch is CancellationError {
            return ""
        } catch {
            return error.localizedDescription
        }
    }
}

struct DesktopControlSettingsView: View {
    @AppStorage("desktopControlLoginItemError") private var loginItemError = ""
    @AppStorage("desktopControlRepairError") private var repairError = ""
    @ObservedObject private var status = DesktopControlMenuStatus.shared
    @ObservedObject private var serverSettings = DesktopEnvironmentSettings.shared
    private let relay = DesktopRelayPreferences()

    var body: some View {
        let _ = status.revision
        if !loginItemError.isEmpty {
            Text(loginItemError).foregroundStyle(.red)
        }
        if !relay.relayError.isEmpty {
            Text(relay.relayError)
                .font(.caption)
                .foregroundStyle(.red)
        }
        if !repairError.isEmpty && !DesktopControlRuntime.shared.isCuaReady() {
            Text(repairError)
                .font(.caption)
                .foregroundStyle(.red)
        }
        Text(DesktopControlRuntime.shared.isCuaReady() ? "CUA: Ready" : "CUA: Not ready")
        if !DesktopControlRuntime.shared.isCuaReady() {
            Text(DesktopControlRuntime.shared.cuaSetupMessage).font(.caption)
        }
        Text(DesktopControlRuntime.shared.gatewayConnected ? "PersonaStack: Connected" : "PersonaStack: Disconnected")
        Divider()
        Button("Set Up CUA…") {
            CuaSetupWindow.shared.presentForRepair()
        }
        Button("Diagnostics…") {
            DesktopControlDiagnosticsWindow.shared.present()
        }
        Button("Check CUA Connection") {
            DesktopControlDiagnosticsWindow.shared.present(checkConnection: true)
        }
        .disabled(DesktopControlRuntime.shared.isDisconnecting || serverSettings.isApplying)
        if relay.relayEnabled || DesktopControlRuntime.shared.hasPendingEnvironmentSwitch {
            Divider()
            Button("Disconnect This Mac…", role: .destructive) {
                confirmDisconnect()
            }
            .disabled(DesktopControlRuntime.shared.isDisconnecting || serverSettings.isApplying)
        }
    }

    @MainActor
    private func confirmDisconnect() {
        let alert = NSAlert()
        alert.messageText = DesktopMachineDisconnectConfirmation.title
        alert.informativeText = DesktopMachineDisconnectConfirmation.detail
        alert.addButton(withTitle: DesktopMachineDisconnectConfirmation.action)
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await disconnectRelay() }
    }

    @MainActor
    private func disconnectRelay() async {
        loginItemError = ""
        relay.relayError = ""
        let runtime = DesktopControlRuntime.shared
        var generation: UUID?
        do {
            let current = try runtime.beginDisconnect()
            generation = current
            try await runtime.disconnect(generation: current)
            guard runtime.isCurrentLifecycle(current) else { return }
            relay.relayEnabled = false
            relay.relayPaused = false
        } catch is CancellationError {
            return
        } catch {
            guard let generation, runtime.isCurrentLifecycle(generation) else { return }
            if runtime.hasActiveInstallation {
                relay.relayEnabled = true
                relay.relayPaused = true
            } else {
                relay.relayEnabled = false
                relay.relayPaused = false
            }
            loginItemError = error.localizedDescription
        }
    }
}

enum DesktopMachineDisconnectConfirmation {
    static let title = "Disconnect this Mac from PersonaStack?"
    static let detail = "Desktop Control and iMessage will stop for every workspace. CUA stays installed and running."
    static let action = "Disconnect This Mac"
}

/// Presentation of the existing relay action, shared by its single menu button.
struct DesktopMenuRelayAction: Equatable {
    let title: String
    let isEnabled: Bool

    init?(relayEnabled: Bool, relayPaused: Bool, hasError: Bool,
          hasTrustedConfiguration: Bool, environmentSwitchPending: Bool,
          activelyControlling: Bool = false, cleanupPending: Bool = false) {
        guard relayEnabled || !environmentSwitchPending || activelyControlling else { return nil }
        if cleanupPending { title = "Stopping PersonaStack Control…" }
        else if activelyControlling { title = "Stop PersonaStack Control" }
        else if hasError { title = "Retry PersonaStack Connection" }
        else if !relayEnabled { title = "Connect PersonaStack" }
        else { title = relayPaused ? "Resume PersonaStack Control" : "Pause PersonaStack Control" }
        isEnabled = !cleanupPending && (activelyControlling
            || (!environmentSwitchPending && (relayEnabled || hasTrustedConfiguration)))
    }
}
