import AppKit
import PersonaStackCore
import SwiftUI

enum DesktopSettingsSection: String, CaseIterable, Identifiable {
    case general = "General"
    case notifications = "Notifications"
    case desktopControl = "Desktop Control"
    case cliConnections = "CLI Connections"
    case backgroundAgents = "Background Agents"
    case skills = "Skills"
    case iMessage = "iMessage"
    case servers = "Servers"
    case updates = "Updates"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .notifications: "bell"
        case .desktopControl: "desktopcomputer"
        case .cliConnections: "terminal"
        case .backgroundAgents: "cpu"
        case .skills: "books.vertical"
        case .iMessage: "message"
        case .servers: "server.rack"
        case .updates: "arrow.down.circle"
        }
    }
}

@MainActor
final class DesktopSettingsNavigation: ObservableObject {
    static let shared = DesktopSettingsNavigation()
    static let windowID = "desktop-settings"
    @Published var selection: DesktopSettingsSection = .general
    weak var window: NSWindow?
    private var awaitingActivation = false

    func show(_ section: DesktopSettingsSection? = nil, openWindow: OpenWindowAction) {
        reveal(section, appIsActive: NSApp.isActive, prepare: {
            NSApp.setActivationPolicy(.regular)
            NSApp.unhide(nil)
        }) { openWindow(id: Self.windowID) }
        NSApp.activate(ignoringOtherApps: true)
    }

    // Unhiding the app can deliver activation before the window becomes key.
    // Only that activation belongs to Settings. Later app-switcher opens are ordinary.
    func consumeActivation() -> Bool {
        defer { awaitingActivation = false }
        return awaitingActivation
    }

    func reveal(_ section: DesktopSettingsSection?, appIsActive: Bool = true,
                prepare: () -> Void = {}, open: () -> Void) {
        if !appIsActive { awaitingActivation = true }
        if let section { selection = section }
        prepare()
        guard let window, window.isVisible || window.isMiniaturized else {
            open()
            return
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    static func openHosted(path: String, query: [String: String], openWindow: OpenWindowAction) {
        MainWebViewHost.shared.openDesktopFlow(path: path, query: query)
        MainWebViewHost.showMainWindow { openWindow(id: "personastack-main") }
    }
}

// Bind only this scene's window. The main host remains the Dock reopen target.
private struct SettingsWindowReference: NSViewRepresentable {
    final class Reference: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { DesktopSettingsNavigation.shared.window = window }
        }
    }
    func makeNSView(context: Context) -> Reference { Reference() }
    func updateNSView(_ view: Reference, context: Context) {}
}

struct DesktopSettingsCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { DesktopSettingsNavigation.shared.show(openWindow: openWindow) }
                .keyboardShortcut(",", modifiers: .command)
            Button("Server Settings…") { DesktopSettingsNavigation.shared.show(.servers, openWindow: openWindow) }
                .keyboardShortcut("u", modifiers: [.command, .option, .shift])
        }
    }
}

struct DesktopSettingsWindow: View {
    @ObservedObject private var navigation = DesktopSettingsNavigation.shared
    @ObservedObject private var settings = DesktopEnvironmentSettings.shared

    var body: some View {
        HStack(spacing: 0) {
            List(DesktopSettingsSection.allCases, selection: Binding<DesktopSettingsSection?>(
                get: { navigation.selection },
                set: { if let section = $0 { navigation.selection = section } }
            )) { section in
                Label(section.rawValue, systemImage: section.symbol)
                    .padding(.vertical, 4)
                    .tag(section)
            }
            .accessibilityLabel("Settings sections")
            .listStyle(.sidebar)
            .frame(width: 202)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(navigation.selection.rawValue)
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    detail
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            .id(navigation.selection)
        }
        .frame(minWidth: 730, minHeight: 410)
        .background(SettingsWindowReference())
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            guard let window = event.object as? NSWindow, window === navigation.window else { return }
            _ = navigation.consumeActivation()
            settings.cancelDraft()
        }
    }

    @ViewBuilder private var detail: some View {
        switch navigation.selection {
        case .general: GeneralSettingsView()
        case .notifications: NotificationSettingsView()
        case .desktopControl: DesktopControlSettingsView()
        case .cliConnections: CLIConnectionsSettingsView()
        case .backgroundAgents: BackgroundAgentsSettingsView()
        case .skills: SkillsSettingsView()
        case .iMessage: IMessageSettingsView()
        case .servers: ServerSettingsView()
        case .updates: DesktopUpdatesSettingsView()
        }
    }
}

private struct NotificationSettingsView: View {
    @AppStorage(DesktopConcernNotificationSettings.enabledKey) private var enabled = true

    var body: some View {
        Toggle("Concern Notifications", isOn: $enabled)
        Text("Show a notification when a persona raises a concern. Update reminders are separate.")
            .foregroundStyle(.secondary)
    }
}

private struct SkillsSettingsView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var settings = DesktopEnvironmentSettings.shared

    var body: some View {
        Text("Choose a workspace and review the skills to transfer in the main PersonaStack window.")
            .foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 12) {
            Button("Upload to Workspace…") {
                DesktopSettingsNavigation.openHosted(path: "/user/desktop/skills", query: ["direction": "upload"], openWindow: openWindow)
            }
            Button("Download from Workspace…") {
                DesktopSettingsNavigation.openHosted(path: "/user/desktop/skills", query: ["direction": "download"], openWindow: openWindow)
            }
        }
        .disabled(settings.isApplying)
    }
}
