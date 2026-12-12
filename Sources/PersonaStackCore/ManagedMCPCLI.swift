import Foundation

/// OAuth and credential storage belong to the selected CLI. These commands never
/// receive web content, a persona label, or a bearer from the hosted session.
public enum ManagedMCPHarness: String, CaseIterable, Sendable {
    case opencode, gemini, pi

    public var title: String {
        switch self {
        case .opencode: "OpenCode v2"
        case .gemini: "Gemini"
        case .pi: "Pi"
        }
    }

    func add(_ name: String, endpoint: URL) -> [String] {
        let url = endpoint.absoluteString
        switch self {
        case .opencode: return ["mcp", "add", name, "--global", "--url", url]
        case .gemini: return ["mcp", "add", "--transport", "http", "--scope", "user", name, url]
        case .pi: return ["mcp", "add", name, "--url", url]
        }
    }

    func login(_ name: String) -> [String] {
        switch self {
        case .opencode: ["mcp", "auth", name]
        case .gemini: ["-i", "/mcp auth " + name]
        case .pi: ["mcp", "login", name]
        }
    }
}

public enum ManagedMCPError: Error, Equatable, Sendable {
    case missingCLI, incompatible, invalidConfiguration, changedEntry, unconfirmed, login, unavailable
}

public struct ManagedMCPCLI: Sendable {
    public let harness: ManagedMCPHarness
    let configurationFiles: [URL]
    let executable: String
    let environment: [String]
    let invoke: @Sendable ([String]) throws -> Void

    /// Load the user's path once. Preserve executable symlinks and wrapper scripts.
    /// Run commands outside any project and pass each argument separately.
    public static func discover(_ harness: ManagedMCPHarness) throws -> Self {
        let marker = "PERSONASTACK_" + UUID().uuidString
        let script = "printf '\\n\(marker)\\0'; command -v \(harness.rawValue); "
            + "printf '\\0%s\\0%s\\0%s\\0%s\\0%s\\0%s\\0' \"$HOME\" \"$PATH\" \"$GEMINI_CLI_HOME\" \"$PI_CODING_AGENT_DIR\" \"$XDG_CONFIG_HOME\" \"$OPENCODE_PROFILE\""
        let shell = try LocalSessionProbe.loginShell()
        let probe = try SystemCuaProcessRunner(timeout: 8).run(URL(fileURLWithPath: "/bin/bash"),
            arguments: LocalSessionLauncher.loginArguments(shell: shell, command: "exec /bin/sh -c " + LocalSessionLauncher.shellQuote(script)))
        guard probe.status == 0 else { throw ManagedMCPError.unconfirmed }
        let fields = try parseDiscovery(probe.stdout, marker: marker)
        let executable = fields[0]
        guard FileManager.default.isExecutableFile(atPath: executable) else { throw ManagedMCPError.missingCLI }
        var values = ["HOME=" + fields[1], "PATH=" + fields[2]]
        switch harness {
        case .gemini:
            if !fields[3].isEmpty { values.append("GEMINI_CLI_HOME=" + fields[3]) }
        case .pi:
            if !fields[4].isEmpty { values.append("PI_CODING_AGENT_DIR=" + fields[4]) }
        case .opencode:
            if !fields[5].isEmpty { values.append("XDG_CONFIG_HOME=" + fields[5]) }
            if !fields[6].isEmpty { values.append("OPENCODE_PROFILE=" + fields[6]) }
        }
        let environment = values
        @Sendable func run(_ args: [String]) throws -> String {
            let budget: TimeInterval = ["auth", "login"].contains(args.dropFirst().first ?? "") ? 180 : 30
            let result = try SystemCuaProcessRunner(timeout: budget).run(URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "cd / && exec /usr/bin/env \"$@\"", "personastack"] + environment + [executable] + args)
            guard result.status == 0 else { throw ManagedMCPError.unconfirmed }
            return String(decoding: result.stdout, as: UTF8.self)
        }
        let files: [URL]
        switch harness {
        case .gemini:
            let home = fields[3].isEmpty ? fields[1] : fields[3]
            files = [URL(fileURLWithPath: home).appendingPathComponent(".gemini/settings.json")]
        case .pi:
            let agent = fields[4].isEmpty ? fields[1] + "/.pi/agent" : fields[4]
            files = [URL(fileURLWithPath: agent).appendingPathComponent("mcp.json")]
        case .opencode:
            // Wrappers can select different global profiles. Ask this executable.
            guard try run(["--version"]).range(of: #"^(opencode )?v?2\."#, options: .regularExpression) != nil else {
                throw ManagedMCPError.incompatible
            }
            let directory = try openCodeDirectory(run(["debug", "paths"]))
            files = ["opencode.json", "opencode.jsonc"].map { directory.appendingPathComponent($0) }
        }
        return Self(harness: harness, configurationFiles: files, executable: executable,
                    environment: environment, invoke: { _ = try run($0) })
    }

    static func openCodeDirectory(_ output: String) throws -> URL {
        let paths = output.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2, parts[0] == "config" else { return nil }
            return parts[1].trimmingCharacters(in: .whitespaces)
        }
        guard paths.count == 1, paths[0].hasPrefix("/") else { throw ManagedMCPError.incompatible }
        return URL(fileURLWithPath: paths[0], isDirectory: true)
    }

    static func parseDiscovery(_ output: Data, marker: String) throws -> [String] {
        guard let result = String(data: output, encoding: .utf8),
              let boundary = result.range(of: "\n" + marker + "\0") else { throw ManagedMCPError.unconfirmed }
        var fields = String(result[boundary.upperBound...]).components(separatedBy: "\0")
        guard fields.count == 8, fields.removeLast().isEmpty else { throw ManagedMCPError.unconfirmed }
        fields[0] = fields[0].trimmingCharacters(in: .newlines)
        guard !fields[0].isEmpty else { throw ManagedMCPError.missingCLI }
        guard fields.prefix(3).allSatisfy({ !$0.isEmpty }),
              fields.prefix(6).allSatisfy({ $0.isEmpty || $0.hasPrefix("/") }),
              fields.allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil })
        else { throw ManagedMCPError.unconfirmed }
        return fields
    }

    /// Gemini's /mcp auth is an interactive command. Give it a real terminal.
    /// The file contains only locally discovered paths and a native UUID.
    func geminiLoginScript(id: UUID) -> Data {
        let arguments = environment + [executable] + harness.login(Self.name(id))
        let command = arguments.map(LocalSessionLauncher.shellQuote).joined(separator: " ")
        return Data("""
        #!/bin/sh
        /bin/rm -f "$0"
        workspace=$(/usr/bin/mktemp -d -t PersonaStack-Gemini) || exit 1
        trap '/bin/rmdir "$workspace" 2>/dev/null || true' EXIT
        cd "$workspace" || exit 1
        unset GEMINI_CLI_HOME
        /usr/bin/env \(command)

        """.utf8)
    }

    static func name(_ id: UUID) -> String { "personastack-" + id.uuidString.lowercased() }
}
