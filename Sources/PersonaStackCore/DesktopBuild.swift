import Foundation

/// Only a packaged Dev identity opts in. Switching servers never changes local ownership.
public enum DesktopBuild: String, Sendable {
    case production = "ai.personastack.desktop"
    case dev = "ai.personastack.desktop.dev"

    public static let current = DesktopBuild(rawValue: Bundle.main.bundleIdentifier ?? "") ?? .production
    public static let isDev = current == .dev
    public static let bundleID = current.rawValue
    public static let displayName = isDev ? "PersonaStack Dev" : "PersonaStack"
    public static let defaultConfiguration = current.profile

    public var profile: DesktopEnvironmentConfiguration { self == .dev ? .lan : .production }
    public var supportDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(self == .dev ? "PersonaStack Dev" : "PersonaStack", isDirectory: true)
    }
}
