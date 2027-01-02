import Combine
import Foundation
import PersonaStackCore

enum CLIConnection: Hashable, Sendable {
    case plugin(LocalSessionHarness)
    case mcp(ManagedMCPHarness)

    static let all = LocalSessionHarness.allCases.map(Self.plugin) + ManagedMCPHarness.allCases.map(Self.mcp)

    var title: String {
        switch self {
        case .plugin(let harness): harness.displayName
        case .mcp(let harness): harness.title
        }
    }

    var installationGuide: URL {
        switch self {
        case .plugin(.codex): URL(string: "https://developers.openai.com/codex/cli/")!
        case .plugin(.claudeCode): URL(string: "https://code.claude.com/docs/en/setup")!
        case .mcp(.opencode): URL(string: "https://opencode.ai/v2/docs/")!
        case .mcp(.gemini): URL(string: "https://geminicli.com/docs/get-started/installation/")!
        case .mcp(.pi): URL(string: "https://pi.dev/")!
        }
    }

    enum State: String, Sendable {
        case checking = "Checking…"
        case available = "Available"
        case configured = "Configured"
        case incomplete = "Needs attention"
        case missing = "Not installed"
        case incompatible = "Update required"
        case failed = "Check failed"
    }

    struct Result: Equatable, Sendable {
        let state: State
        let profile: String?

        init(_ state: State, profile: String? = nil) {
            self.state = state
            self.profile = profile
        }
    }

    /// Only local receipts are available here. They cannot prove live sign-in.
    func inspect(_ configuration: DesktopEnvironmentConfiguration) throws -> Result {
        switch self {
        case .plugin(let harness):
            let targets = LocalSessionProbe.profiles(harness, current: try LocalSessionProbe.inspect(harness))
            guard !targets.isEmpty else { throw LocalSessionError.unsafeFiles }
            let files = LocalSessionFiles()
            var records: [LocalSessionFiles.Connection] = []
            for target in targets {
                try Task.checkCancellation()
                records += try files.connections(harness, probe: target.installation, appURL: configuration.appURL)
            }
            return Self.pluginStatus(records, configuration: configuration)
        case .mcp(let harness):
            let cli = try ManagedMCPCLI.discover(harness)
            let profile = cli.ownershipKey(configuration)
            do {
                _ = try cli.perform(.check, configuration: configuration, expectedProfile: profile)
                return Result(.configured, profile: profile)
            } catch ManagedMCPError.unavailable {
                return Result(.available, profile: profile)
            }
        }
    }

    static func pluginStatus(_ records: [LocalSessionFiles.Connection],
                             configuration: DesktopEnvironmentConfiguration) -> Result {
        guard !records.isEmpty else { return Result(.available) }
        for record in records {
            guard !record.legacy, record.mcpReady, record.hookReady,
                  var components = URLComponents(string: record.mcpURL) else { return Result(.incomplete) }
            components.query = nil
            guard let endpoint = components.url, configuration.permitsMCP(endpoint, for: configuration.appURL)
            else { return Result(.incomplete) }
        }
        return Result(.configured)
    }

    /// Codex and Claude Code keep their hosted profile picker and permission checks.
    /// The other clients confirm the same CLI profile again before acting.
    @MainActor func perform(_ action: ManagedMCPAction, result: Result,
                            hosted: (String, [String: String]) -> Void,
                            managed: (ManagedMCPAction, ManagedMCPHarness, String) -> Void) {
        switch self {
        case .plugin(let harness):
            guard action == .configure || action == .remove else { return }
            hosted("/user/desktop/harnesses", ["harness": harness.rawValue, "mode": action == .remove ? "remove" : "configure"])
        case .mcp(let harness):
            guard let profile = result.profile else { return }
            managed(action, harness, profile)
        }
    }
}

@MainActor
final class CLIConnectionList: ObservableObject {
    @Published private(set) var rows: [CLIConnection: CLIConnection.Result] = [:]
    private var request = UUID()

    /// Publish independently so one slow login shell cannot block the other rows.
    func refresh(_ configuration: DesktopEnvironmentConfiguration?,
                 inspect: @escaping @Sendable (CLIConnection, DesktopEnvironmentConfiguration) async throws -> CLIConnection.Result
                    = { try $0.inspect($1) }) async {
        let current = UUID()
        request = current
        rows = [:]
        guard let configuration else { return }
        await withTaskGroup(of: (CLIConnection, CLIConnection.Result).self) { group in
            for client in CLIConnection.all {
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        return (client, try await inspect(client, configuration))
                    } catch LocalSessionError.missingHarness, ManagedMCPError.missingCLI {
                        return (client, .init(.missing))
                    } catch LocalSessionError.outdatedHarness, ManagedMCPError.incompatible {
                        return (client, .init(.incompatible))
                    } catch {
                        return (client, .init(.failed))
                    }
                }
            }
            for await (client, result) in group {
                guard request == current, !Task.isCancelled else { group.cancelAll(); return }
                rows[client] = result
            }
        }
    }
}
