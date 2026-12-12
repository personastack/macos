import AppKit
import PersonaStackCore
import SwiftUI

struct ManagedMCPHarnessMenu: View {
    @ObservedObject private var controller = ManagedMCPHarnessController.shared
    @ObservedObject private var settings = DesktopEnvironmentSettings.shared

    var body: some View {
        ForEach(ManagedMCPHarness.allCases, id: \.rawValue) { harness in
            Menu(harness.title) {
                if controller.busy { Text("Working on a CLI connection…") }
                if !settings.hasTrustedConfiguration { Text("Save all three URLs in Server Settings first.") }
                Group {
                    Button("Configure Persona…") { controller.start(.configure, harness) }
                    Button("Check Setup") { controller.start(.check, harness) }
                    Button("Reconnect MCP…") { controller.start(.reconnect, harness) }
                    Button("Remove Persona…") { controller.start(.remove, harness) }
                }
                .disabled(controller.busy || settings.isApplying || !settings.hasTrustedConfiguration)
            }
        }
    }
}

@MainActor
final class ManagedMCPHarnessController: ObservableObject {
    static let shared = ManagedMCPHarnessController()
    @Published private(set) var busy = false

    func start(_ action: ManagedMCPAction, _ harness: ManagedMCPHarness) {
        let settings = DesktopEnvironmentSettings.shared
        guard !busy, !settings.isApplying, settings.hasTrustedConfiguration else { return }
        let configuration = settings.configuration
        let generation = settings.generation
        busy = true
        guard action == .check || confirm(action, harness, configuration.mcpEndpointURL) else {
            busy = false
            return
        }
        Task {
            defer { busy = false }
            do {
                let cli = try await Task.detached { try ManagedMCPCLI.discover(harness) }.value
                if action == .configure || action == .reconnect {
                    try await LocalSessionMCPRedirectValidator.validate(configuration.mcpEndpointURL)
                }
                guard generation == settings.generation, configuration == settings.configuration,
                      !settings.isApplying, settings.hasTrustedConfiguration else { throw ManagedMCPError.unconfirmed }
                let result = try await Task.detached { try cli.perform(action, configuration: configuration) }.value
                switch result {
                case .configured:
                    show(harness, "The local entry is configured. Check the connection in \(harness.title) before using your persona.")
                case .checked:
                    show(harness, "The local MCP entry matches this server. Check sign-in and tool availability in \(harness.title).")
                case .removed:
                    show(harness, "Removed the managed MCP entry. Your PersonaStack persona is unchanged. Manage any saved sign-in in \(harness.title).")
                case .geminiTerminal(let script):
                    do { try await openTerminal(script) } catch { throw ManagedMCPError.login }
                }
            } catch {
                show(harness, Self.explanation(error, harness))
            }
        }
    }

    private func confirm(_ action: ManagedMCPAction, _ harness: ManagedMCPHarness, _ endpoint: URL) -> Bool {
        let alert = NSAlert()
        let removing = action == .remove
        alert.messageText = removing ? "Remove PersonaStack from \(harness.title)?" : "Connect \(harness.title) to PersonaStack?"
        let login = harness == .gemini ? "Finish sign-in in Gemini in Terminal." : "Finish sign-in in your browser."
        alert.informativeText = removing
            ? "Remove only the managed entry for \(endpoint.absoluteString) from the current CLI profile. This keeps your persona and any saved CLI sign-in."
            : "Use the current CLI profile for \(endpoint.absoluteString). \(login) Choose your persona during authorization. The CLI stores your sign-in."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: removing ? "Remove" : "Continue")
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func show(_ harness: ManagedMCPHarness, _ message: String) {
        let alert = NSAlert()
        alert.messageText = harness.title + " · PersonaStack"
        alert.informativeText = message
        alert.runModal()
    }

    static func explanation(_ error: Error, _ harness: ManagedMCPHarness) -> String {
        if let error = error as? LocalSessionError { return error.localizedDescription }
        switch error as? ManagedMCPError {
        case .missingCLI, .incompatible: return "Install or update \(harness.title) and make it available in your login shell. Then try again."
        case .changedEntry, .invalidConfiguration: return "Review the MCP settings in \(harness.title). PersonaStack could not verify its own entry. Check the current profile before retrying."
        case .login: return "The local entry was saved. Sign-in was not confirmed. Choose Reconnect MCP to try again."
        case .unavailable: return "No managed MCP entry was found for this profile and server. Choose Configure Persona to add one."
        default: return "Setup could not be confirmed. Check the CLI version and choose Check Setup before retrying."
        }
    }

    private func openTerminal(_ script: Data) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("PersonaStack-\(UUID().uuidString).command")
        try script.write(to: file, options: .withoutOverwriting)
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
            _ = try await NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: .init())
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }
}
