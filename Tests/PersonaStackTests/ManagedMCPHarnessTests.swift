import Foundation
import Testing
@testable import PersonaStackCore

private final class MCPFixture: @unchecked Sendable {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var file: URL { directory.appendingPathComponent("settings.json") }
    let suite = UUID().uuidString
    let preferences: UserDefaults
    let harness: ManagedMCPHarness
    var calls: [[String]] = []
    var failLogin = false
    var omitWrite = false
    var cli: ManagedMCPCLI {
        ManagedMCPCLI(harness: harness, configurationFiles: [file], executable: "/a b/it's/gemini",
                      environment: ["PATH=/bin"], invoke: { try self.run($0) })
    }

    init(_ harness: ManagedMCPHarness) throws {
        self.harness = harness
        preferences = UserDefaults(suiteName: suite)!
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        preferences.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    func run(_ args: [String]) throws {
        calls.append(args)
        switch args[1] {
        case "add":
            if omitWrite { return }
            let name = harness == .gemini ? args[6] : args[2]
            let url = DesktopEnvironmentConfiguration.production.mcpEndpointURL.absoluteString
            let config: String
            switch harness {
            case .gemini: config = #"{"mcpServers":{"\#(name)":{"type":"http","url":"\#(url)"}}}"#
            case .pi: config = #"{"mcpServers":{"\#(name)":{"url":"\#(url)"}}}"#
            case .opencode:
                config = """
                { // preserve this
                  "mcp":{"servers":{"one":{"url":"sibling"}, "\(name)":{"type":"remote","url":"\(url)"},}}
                }
                """
            }
            try Data(config.utf8).write(to: file)
        case "remove": try Data("{}".utf8).write(to: file)
        default: if failLogin { throw ManagedMCPError.login }
        }
    }

    @discardableResult func perform(_ action: ManagedMCPAction) throws -> ManagedMCPResult {
        try cli.perform(action, configuration: .production, preferences: preferences)
    }
}

struct ManagedMCPHarnessTests {
    @Test func configureThroughAliasFencesRemovalAndPreservesSiblingOnRetry() throws {
        let live = try MCPFixture(.opencode)
        let dev = try MCPFixture(.opencode)
        try live.perform(.configure)
        let alias = dev.directory.appendingPathComponent("profile")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: live.directory)
        let shared = alias.appendingPathComponent(live.file.lastPathComponent)
        let cli = ManagedMCPCLI(harness: .opencode, configurationFiles: [shared], executable: "opencode",
                                environment: []) { args in
            guard args[1] == "add" else { return }
            // Simulate the CLI reading and then replacing the shared file. Removal
            // between those steps would silently resurrect the retired entry.
            let before = try String(contentsOf: shared, encoding: .utf8)
            let removal = DispatchGroup()
            DispatchQueue.global().async(group: removal) {
                #expect(throws: ManagedMCPError.changedEntry) { try live.perform(.remove) }
            }
            try #require(removal.wait(timeout: .now() + 10) == .success)
            #expect(try String(contentsOf: shared, encoding: .utf8) == before)
            let entry = #""\#(args[2])":{"type":"remote","url":"\#(args[5])"},"#
            let after = before.replacingOccurrences(of: #""servers":{"#, with: #""servers":{"# + entry)
            try Data(after.utf8).write(to: shared, options: .atomic)
        }
        #expect(try cli.perform(.configure, configuration: .lan, preferences: dev.preferences) == .configured)
        #expect(try live.perform(.check) == .checked)
        #expect(try live.perform(.remove) == .removed)
        #expect(try cli.perform(.check, configuration: .lan, preferences: dev.preferences) == .checked)
        let remaining = try String(contentsOf: shared, encoding: .utf8)
        #expect(remaining.contains(#""one":{"url":"sibling"}"#))
        #expect(remaining.contains("// preserve this"))
    }

    @Test(arguments: ManagedMCPHarness.allCases)
    func competingRegistrationPreservesTheCurrentEntry(_ harness: ManagedMCPHarness) throws {
        let fixture = try MCPFixture(harness)
        try fixture.perform(.configure)
        let saved = try Data(contentsOf: fixture.file)
        do {
            let held = try #require(DesktopMutationLock(destination: fixture.file))
            defer { withExtendedLifetime(held) {} }
            #expect(throws: ManagedMCPError.changedEntry) { try fixture.perform(.remove) }
            #expect(try Data(contentsOf: fixture.file) == saved)
            #expect(try fixture.perform(.check) == .checked)
        }
        #expect(try fixture.perform(.remove) == .removed)
    }

    @Test func geminiSignInUsesAnEmptyWorkspaceAndRemovesItsLauncher() throws {
        let fixture = try MCPFixture(.gemini)
        let stub = fixture.directory.appendingPathComponent("user's gemini")
        let launcher = fixture.directory.appendingPathComponent("login.command")
        let id = UUID()
        let probe = """
        #!/bin/sh
        test "$1" = -i && test "$2" = "/mcp auth \(ManagedMCPCLI.name(id))" || exit 1
        test -z "$(/bin/ls -A)" || exit 2
        /bin/pwd
        """
        try Data(probe.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        let cli = ManagedMCPCLI(harness: .gemini, configurationFiles: [fixture.file],
                                executable: stub.path, environment: ["PATH=/bin"], invoke: { _ in })
        try cli.geminiLoginScript(id: id).write(to: launcher)
        let result = try SystemCuaProcessRunner(timeout: 5).run(URL(fileURLWithPath: "/bin/sh"), arguments: [launcher.path])
        #expect(result.status == 0)
        let directory = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        #expect(directory.contains("/PersonaStack-Gemini."))
        #expect(!FileManager.default.fileExists(atPath: directory))
        #expect(!FileManager.default.fileExists(atPath: launcher.path))
    }

    @Test(arguments: ManagedMCPHarness.allCases)
    func configureCheckReconnectAndRemove(_ harness: ManagedMCPHarness) throws {
        let fixture = try MCPFixture(harness)
        let result = try fixture.perform(.configure)
        let stored = try #require(fixture.preferences.string(forKey: fixture.cli.ownershipKey(.production)))
        let name = "personastack-" + stored.lowercased()
        let url = DesktopEnvironmentConfiguration.production.mcpEndpointURL.absoluteString
        switch harness {
        case .opencode:
            #expect(fixture.calls == [["mcp", "add", name, "--global", "--url", url], ["mcp", "auth", name]])
        case .gemini:
            #expect(fixture.calls == [["mcp", "add", "--transport", "http", "--scope", "user", name, url]])
            guard case .geminiTerminal(let bytes) = result else { Issue.record("Missing Gemini terminal"); return }
            let script = String(decoding: bytes, as: UTF8.self)
            #expect(script.contains("'/a b/it'\\''s/gemini' '-i' '/mcp auth \(name)'"))
            #expect(!script.contains(url))
        case .pi:
            #expect(fixture.calls == [["mcp", "add", name, "--url", url], ["mcp", "login", name]])
        }
        #expect(try fixture.perform(.check) == .checked)
        #expect(throws: ManagedMCPError.unavailable) {
            try fixture.cli.perform(.remove, configuration: .lan, preferences: fixture.preferences)
        }
        #expect(try fixture.perform(.reconnect) == result)
        #expect(fixture.calls.filter { $0[1] == "add" }.count == 1)
        #expect(try fixture.perform(.remove) == .removed)
        switch harness {
        case .opencode:
            let content = try String(contentsOf: fixture.file, encoding: .utf8)
            #expect(content.contains("// preserve this"))
            #expect(content.contains(#""one":{"url":"sibling"}"#))
            #expect(!content.contains(name))
        case .gemini: #expect(fixture.calls.last == ["mcp", "remove", "--scope", "user", name])
        case .pi: #expect(fixture.calls.last == ["mcp", "remove", name])
        }
        #expect(throws: ManagedMCPError.unavailable) { try fixture.perform(.check) }
    }

    @Test func aProfileChangeAfterDiscoveryCannotAuthorizeAnyAction() throws {
        let first = try MCPFixture(.pi)
        let second = try MCPFixture(.pi)
        let previous = first.cli.ownershipKey(.production)
        try second.perform(.configure)
        let calls = second.calls
        for action in ManagedMCPAction.allCases {
            #expect(throws: ManagedMCPError.changedEntry) {
                try second.cli.perform(action, configuration: .production,
                                       preferences: second.preferences, expectedProfile: previous)
            }
        }
        #expect(second.calls == calls)
        #expect(try second.perform(.check) == .checked)
    }

    @Test func partialSetupAndEditedEntry() throws {
        let fixture = try MCPFixture(.pi)
        fixture.omitWrite = true
        #expect(throws: ManagedMCPError.unconfirmed) { try fixture.perform(.configure) }
        #expect(fixture.calls.count == 1)
        fixture.omitWrite = false
        fixture.failLogin = true
        #expect(throws: ManagedMCPError.login) { try fixture.perform(.configure) }
        fixture.failLogin = false
        #expect(try fixture.perform(.configure) == .configured)
        #expect(fixture.calls[0] == fixture.calls[1])
        let original = try String(contentsOf: fixture.file, encoding: .utf8)
        let changed = original.replacingOccurrences(of: "https://mcp.", with: "https://other.")
        try Data(changed.utf8).write(to: fixture.file)
        let count = fixture.calls.count
        for action in ManagedMCPAction.allCases {
            #expect(throws: ManagedMCPError.changedEntry) { try fixture.perform(action) }
        }
        #expect(fixture.calls.count == count)
        #expect(try String(contentsOf: fixture.file, encoding: .utf8) == changed)
    }

    @Test func missingCLIAndProfileDiscovery() throws {
        let fields = "\0/home/me\0/bin\0\0\0/home/me/config\0work\0"
        #expect(throws: ManagedMCPError.missingCLI) {
            try ManagedMCPCLI.parseDiscovery(Data(("\nmarker\0" + fields).utf8), marker: "marker")
        }
        let paths = try ManagedMCPCLI.parseDiscovery(Data(("banner\nmarker\0/bin/opencode\n" + fields).utf8), marker: "marker")
        #expect(paths.last == "work")
        let profile = try ManagedMCPCLI.openCodeDirectory("home    /home/me\nconfig   /home/me/Work Profile/opencode\n")
        #expect(profile.path == "/home/me/Work Profile/opencode")
    }
}
