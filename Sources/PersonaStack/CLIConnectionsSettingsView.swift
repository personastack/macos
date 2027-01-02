import AppKit
import PersonaStackCore
import SwiftUI

struct CLIConnectionsSettingsView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.appearsActive) private var active
    @StateObject private var list = CLIConnectionList()
    @ObservedObject private var controller = ManagedMCPHarnessController.shared
    @ObservedObject private var settings = DesktopEnvironmentSettings.shared
    @ObservedObject private var local = LocalSessionManager.shared
    @State private var refreshID = UUID()

    private struct Scan: Equatable {
        let generation: UUID
        let profiles: UUID
        let refresh: UUID
        let enabled: Bool
    }

    private var scan: Scan {
        Scan(generation: settings.generation, profiles: local.connectionsRevision, refresh: refreshID,
             enabled: settings.hasTrustedConfiguration && !settings.isApplying && !controller.busy)
    }

    var body: some View {
        let context = scan
        HStack {
            Text("Connect your personas to command-line tools on this Mac.")
                .foregroundStyle(.secondary)
            Spacer()
            Button("Refresh", systemImage: "arrow.clockwise") { refreshID = UUID() }
                .disabled(!context.enabled)
        }
        if DesktopBuild.isDev {
            Text("For Dev, point CODEX_HOME or CLAUDE_CONFIG_DIR to the personastack-dev folder inside your selected profile.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        if !settings.hasTrustedConfiguration {
            Text("Save all three URLs in \(DesktopBuild.serverSettingsPath) first.").foregroundStyle(.secondary)
        } else if settings.isApplying || controller.busy {
            ProgressView(settings.isApplying ? "Changing servers…" : "Updating CLI connection…")
                .controlSize(.small)
        }
        GroupBox {
            VStack(spacing: 0) {
                ForEach(CLIConnection.all, id: \.self) { client in
                    if client != CLIConnection.all.first { Divider() }
                    let result = list.rows[client] ?? .init(.checking)
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(client.title).font(.headline)
                            if context.enabled {
                                HStack(spacing: 5) {
                                    Circle().fill(color(result.state)).frame(width: 7, height: 7)
                                        .accessibilityHidden(true)
                                    Text(result.state.rawValue)
                                }
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        Spacer()
                        if context.enabled {
                            controls(client, result: result, context: context)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 12)
                }
            }
        }
        .task(id: context) {
            await list.refresh(context.enabled ? settings.configuration : nil)
        }
        .onChange(of: active) { _, next in
            if next { refreshID = UUID() }
        }
        Text("Configured means a local setup was found. Check sign-in and tool access in the CLI. Install opens the developer’s instructions in your browser.")
            .font(.callout).foregroundStyle(.secondary)
        if list.rows.values.contains(where: { $0.state == .failed }) {
            Text("Check your login shell and CLI profile permissions, then refresh.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func color(_ state: CLIConnection.State) -> Color {
        switch state {
        case .configured: .green
        case .available: .blue
        case .checking, .missing: .secondary
        case .failed, .incompatible, .incomplete: .orange
        }
    }

    @ViewBuilder
    private func controls(_ client: CLIConnection, result: CLIConnection.Result, context: Scan) -> some View {
        let act: (ManagedMCPAction) -> Void = { action in
            guard context == scan, context.enabled, list.rows[client] == result else { return }
            client.perform(action, result: result, hosted: { path, query in
                DesktopSettingsNavigation.openHosted(path: path, query: query, openWindow: openWindow)
            }, managed: { controller.start($0, $1, profile: $2) })
        }
        switch result.state {
        case .checking:
            ProgressView().controlSize(.small).accessibilityLabel("Checking \(client.title)")
        case .missing, .incompatible:
            let title = result.state == .missing ? "Install…" : "Update…"
            Button(title) { NSWorkspace.shared.open(client.installationGuide) }
                .accessibilityLabel("\(title) \(client.title)")
        case .available:
            Button("Connect…") { act(.configure) }
                .accessibilityLabel("Connect \(client.title)")
        case .failed where result.profile == nil && isMCP(client):
            Button("Retry") { refreshID = UUID() }
                .accessibilityLabel("Retry checking \(client.title)")
        case .configured, .incomplete, .failed:
            Menu("Manage…") {
                Button("Configure Persona…") { act(.configure) }
                if isMCP(client) {
                    Button("Check Setup") { act(.check) }
                    Button("Reconnect MCP…") { act(.reconnect) }
                }
                Divider()
                Button("Remove Persona…", role: .destructive) { act(.remove) }
            }
            .fixedSize()
            .accessibilityLabel("Manage \(client.title)")
        }
    }

    private func isMCP(_ client: CLIConnection) -> Bool {
        if case .mcp = client { return true }
        return false
    }
}
