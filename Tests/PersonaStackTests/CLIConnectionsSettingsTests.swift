import Foundation
import Testing
@testable import PersonaStackCore
@testable import PersonaStack

@MainActor
struct CLIConnectionsSettingsTests {
    @Test func discoveryDistinguishesMissingToolsFromFailureAndRoutesEachSupportedAction() async throws {
        let list = CLIConnectionList()
        await list.refresh(.production) { client, configuration in
            #expect(configuration == .production)
            switch client {
            case .plugin(.codex): throw LocalSessionError.missingHarness
            case .plugin(.claudeCode): throw LocalSessionError.outdatedHarness
            case .mcp(.opencode): throw ManagedMCPError.invalidConfiguration
            case .mcp(.gemini): return .init(.available, profile: "profile")
            case .mcp(.pi): return .init(.configured, profile: "profile")
            }
        }
        #expect(CLIConnection.all.map(\.title) == ["Codex", "Claude Code", "OpenCode v2", "Gemini", "Pi"])
        #expect(CLIConnection.all.compactMap { list.rows[$0]?.state } ==
                [.missing, .incompatible, .failed, .available, .configured])
        for client in CLIConnection.all {
            #expect(client.installationGuide.scheme == "https")
            var hosted: [String] = []
            var managed: [ManagedMCPAction] = []
            for action in ManagedMCPAction.allCases {
                client.perform(action, result: .init(.configured, profile: "selected"), hosted: { path, query in
                    #expect(path == "/user/desktop/harnesses")
                    #expect(query.count == 2)
                    #expect(query["harness"] == (client == .plugin(.codex) ? "codex" : "claude_code"))
                    hosted.append(query["mode"] ?? "")
                }, managed: { command, harness, profile in
                    #expect(client == .mcp(harness))
                    #expect(profile == "selected")
                    managed.append(command)
                })
            }
            switch client {
            case .plugin:
                #expect(hosted == ["configure", "remove"])
                #expect(managed.isEmpty)
            case .mcp:
                #expect(hosted.isEmpty)
                #expect(managed == [.configure, .check, .reconnect, .remove])
            }
        }
    }

    @Test func partialPluginSetupStaysManageableEvenIfAnotherPersonaIsReady() {
        func record(_ ready: Bool, legacy: Bool = false) -> LocalSessionFiles.Connection {
            .init(connectionID: UUID().uuidString, workspaceID: "workspace", personaID: "persona",
                  personaName: "Fixture", profile: "work",
                  mcpURL: DesktopEnvironmentConfiguration.production.mcpEndpointURL.absoluteString + "?connection_id=abc",
                  legacy: legacy, mcpReady: ready, hookReady: ready)
        }
        #expect(CLIConnection.pluginStatus([], configuration: .production).state == .available)
        #expect(CLIConnection.pluginStatus([record(true)], configuration: .production).state == .configured)
        #expect(CLIConnection.pluginStatus([record(true), record(false)], configuration: .production).state == .incomplete)
        #expect(CLIConnection.pluginStatus([record(true, legacy: true)], configuration: .production).state == .incomplete)
        #expect(CLIConnection.pluginStatus([record(true)], configuration: .lan).state == .incomplete)
    }

    @Test func newScanAndLossOfServerTrustInvalidateDelayedProbeResults() async {
        let list = CLIConnectionList()
        let (events, gate) = AsyncStream<Void>.makeStream()
        let (waiting, started) = AsyncStream<Void>.makeStream()
        let first = Task {
            await list.refresh(.production) { client, _ in
                if client == .mcp(.pi) {
                    started.yield()
                    for await _ in events { break }
                }
                return .init(.configured, profile: "old")
            }
        }
        for await _ in waiting { break }
        await list.refresh(.lan) { _, _ in .init(.available, profile: "new") }
        gate.finish()
        started.finish()
        await first.value
        #expect(list.rows.count == 5)
        #expect(list.rows.values.allSatisfy { $0 == .init(.available, profile: "new") })
        await list.refresh(nil) { _, _ in
            Issue.record("An untrusted server cannot authorize discovery.")
            return .init(.failed)
        }
        #expect(list.rows.isEmpty)
    }
}
