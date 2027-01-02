import CryptoKit
import Darwin
import Foundation

public enum ManagedMCPAction: Sendable, CaseIterable {
    case configure, check, reconnect, remove
}

public enum ManagedMCPResult: Equatable, Sendable {
    case configured, checked, removed, geminiTerminal(Data)
}

extension ManagedMCPCLI {
    // A fresh, unguessable CLI server name is also the local ownership receipt.
    // Keep it across partial adds so a retry can inspect the same entry.
    public func ownershipKey(_ configuration: DesktopEnvironmentConfiguration) -> String {
        let profile = configurationFiles.map { $0.deletingLastPathComponent().resolvingSymlinksInPath().path }
        let scope = [harness.rawValue, configuration.preferenceIdentity] + profile
        let digest = SHA256.hash(data: Data(scope.joined(separator: "\0").utf8))
        return "managedMCP." + Data(digest).base64EncodedString()
    }

    public func perform(_ action: ManagedMCPAction, configuration: DesktopEnvironmentConfiguration,
                        preferences: UserDefaults = .standard, expectedProfile: String? = nil) throws -> ManagedMCPResult {
        // OpenCode can write either extension. Both builds discover the same ordered pair.
        var lock: DesktopMutationLock?
        if action != .check {
            guard let file = configurationFiles.first,
                  let held = DesktopMutationLock(destination: file) else { throw ManagedMCPError.changedEntry }
            lock = held
        }
        defer { withExtendedLifetime(lock) {} }
        let key = ownershipKey(configuration)
        if let expectedProfile, key != expectedProfile { throw ManagedMCPError.changedEntry }
        let endpoint = configuration.mcpEndpointURL
        let stored = preferences.string(forKey: key).flatMap(UUID.init(uuidString:))
        guard stored != nil || action == .configure else { throw ManagedMCPError.unavailable }
        let id = stored ?? UUID()
        let name = Self.name(id)
        let current = try registration(name, endpoint: endpoint)
        switch action {
        case .configure:
            if current == nil {
                preferences.set(id.uuidString, forKey: key)
                do { try invoke(harness.add(name, endpoint: endpoint)) }
                catch { throw ManagedMCPError.unconfirmed }
                guard try registration(name, endpoint: endpoint) != nil else { throw ManagedMCPError.unconfirmed }
            } else if stored == nil {
                throw ManagedMCPError.changedEntry
            }
        case .check, .reconnect:
            guard current != nil else { throw ManagedMCPError.unavailable }
            if action == .check { return .checked }
        case .remove:
            guard let current else { throw ManagedMCPError.unavailable }
            try remove(name, registration: current)
            guard try registration(name, endpoint: endpoint) == nil else { throw ManagedMCPError.unconfirmed }
            preferences.removeObject(forKey: key)
            return .removed
        }
        if harness == .gemini { return .geminiTerminal(geminiLoginScript(id: id)) }
        do { try invoke(harness.login(name)) }
        catch { throw ManagedMCPError.login }
        guard try registration(name, endpoint: endpoint) != nil else { throw ManagedMCPError.unconfirmed }
        return .configured
    }

    private struct Registration {
        let file: URL
        let data: Data
    }

    private func registration(_ name: String, endpoint: URL) throws -> Registration? {
        var match: Registration?
        for file in configurationFiles {
            guard let data = try Self.contents(file) else { continue }
            let root = try Self.json(data)
            let entries: [String: Any]?
            if harness == .opencode {
                let mcp = root["mcp"] as? [String: Any]
                entries = mcp?["servers"] as? [String: Any]
            } else {
                entries = root["mcpServers"] as? [String: Any]
            }
            guard let value = entries?[name] else { continue }
            guard match == nil, let entry = value as? [String: String],
                  owns(entry, endpoint: endpoint.absoluteString) else { throw ManagedMCPError.changedEntry }
            match = Registration(file: file, data: data)
        }
        return match
    }

    private func owns(_ entry: [String: String], endpoint: String) -> Bool {
        switch harness {
        case .opencode: entry == ["type": "remote", "url": endpoint]
        case .gemini: entry == ["type": "http", "url": endpoint] || entry == ["httpUrl": endpoint]
        case .pi: entry == ["url": endpoint]
        }
    }

    private static func contents(_ file: URL) throws -> Data? {
        var status = stat()
        guard lstat(file.path, &status) == 0 else {
            if errno == ENOENT { return nil }
            throw ManagedMCPError.invalidConfiguration
        }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_uid == getuid(), status.st_nlink == 1,
              status.st_size <= 4 * 1024 * 1024 else { throw ManagedMCPError.invalidConfiguration }
        return try Data(contentsOf: file)
    }

    private static func json(_ data: Data) throws -> [String: Any] {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) as? [String: Any]
        else { throw ManagedMCPError.invalidConfiguration }
        return root
    }

    private func remove(_ name: String, registration: Registration) throws {
        switch harness {
        case .gemini: try invoke(["mcp", "remove", "--scope", "user", name])
        case .pi: try invoke(["mcp", "remove", name])
        case .opencode:
            // V2 has 'logout' but no 'remove'. Preserve JSONC comments and the
            // exact spelling of every sibling, including environment references.
            let data = try Self.removingOpenCodeEntry(name, from: registration.data)
            guard try Self.contents(registration.file) == registration.data else { throw ManagedMCPError.changedEntry }
            try data.write(to: registration.file, options: .atomic)
        }
    }

    private static func removingOpenCodeEntry(_ name: String, from data: Data) throws -> Data {
        var expected = try json(data)
        guard var mcp = expected["mcp"] as? [String: Any],
              var servers = mcp["servers"] as? [String: Any],
              servers.removeValue(forKey: name) != nil,
              let original = String(data: data, encoding: .utf8),
              original.components(separatedBy: name).count == 2 else { throw ManagedMCPError.changedEntry }
        mcp["servers"] = servers
        expected["mcp"] = mcp
        // This name is exclusively a native UUID prefixed by "personastack-".
        let member = "\"" + name + #""\s*:\s*\{[^{}]*\}"#
        for pattern in [member + #"\s*,"#, #",\s*"# + member, member] {
            guard let range = original.range(of: pattern, options: .regularExpression) else { continue }
            let updated = Data(original.replacingCharacters(in: range, with: "").utf8)
            if let parsed = try? json(updated), NSDictionary(dictionary: parsed).isEqual(to: expected) { return updated }
        }
        throw ManagedMCPError.changedEntry
    }
}
