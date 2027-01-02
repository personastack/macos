import Foundation

public enum NotificationBridge {
    public struct Mention {
        public let reference: String
        public let info: [String: String]
        public var identifier: String { "personastack-mention-" + reference }

        private static let selectors = ["stack_id", "workspace_id", "account_id", "mention_ref"]

        private init?(selectors: [String: String], appURL: URL) {
            guard selectors.count == Self.selectors.count,
                  Self.selectors.dropLast().allSatisfy({ ChatWindowCommand.validPersonaID(selectors[$0] ?? "") }),
                  let ref = selectors["mention_ref"], ref.utf8.count == 64,
                  ref.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  let origin = NotificationBridge.appOrigin(appURL) else { return nil }
            reference = ref
            var metadata = selectors
            metadata["app_origin"] = origin
            info = metadata
        }

        public init?(body: Any, appURL: URL) {
            guard var payload = body as? [String: String],
                  payload.removeValue(forKey: "version") == "1",
                  payload.removeValue(forKey: "event") == "stack_stream_mention" else { return nil }
            self.init(selectors: payload, appURL: appURL)
        }

        public static func destination(identifier: String, info: [AnyHashable: Any], appURL: URL) -> URL? {
            guard var selectors = info as? [String: String],
                  let origin = selectors.removeValue(forKey: "app_origin"),
                  let mention = Mention(selectors: selectors, appURL: appURL),
                  mention.info["app_origin"] == origin, mention.identifier == identifier,
                  var parts = URLComponents(url: appURL, resolvingAgainstBaseURL: false) else { return nil }
            parts.path = "/user/stacks/settings"
            parts.queryItems = Self.selectors.map { URLQueryItem(name: $0, value: selectors[$0]) }
            parts.fragment = nil
            return parts.url
        }
    }

    public struct Presentation {
        public let personaID: String
        public let personaName: String
        public let preview: String
        public let avatarPNG: Data?

        public var title: String { "\(personaName) raised a concern" }
    }

    public static func isNewConcernEvent(_ body: Any) -> Bool {
        guard let payload = body as? [String: Any], payload["event"] as? String == "created" else { return false }
        if payload["version"] as? String == "1" { return payload.count == 2 }
        if payload["version"] as? String == "3" { return presentation(body) != nil }
        return payload["version"] as? String == "2" && payload.count == 4 && navigationIDs(payload) != nil
    }

    public static func presentation(_ body: Any) -> Presentation? {
        guard let payload = body as? [String: Any], payload.count == 8,
              payload["version"] as? String == "3", payload["event"] as? String == "created",
              navigationIDs(payload) != nil,
              let personaID = payload["persona_id"] as? String, ChatWindowCommand.validPersonaID(personaID),
              let name = payload["persona_name"] as? String, validText(name, limit: 256),
              let preview = payload["preview"] as? String, validText(preview, limit: 180),
              let encoded = payload["avatar_png"] as? String, encoded.utf8.count <= 131_072 else { return nil }
        let image = encoded.isEmpty ? nil : Data(base64Encoded: encoded)
        guard encoded.isEmpty || image != nil else { return nil }
        return Presentation(personaID: personaID, personaName: name, preview: preview, avatarPNG: image)
    }

    private static func validText(_ value: String, limit: Int) -> Bool {
        !value.isEmpty && value.unicodeScalars.count <= limit
            && value.trimmingCharacters(in: .whitespacesAndNewlines) == value
            && !value.unicodeScalars.contains(where: { $0.value < 0x20 || (0x7f...0x9f).contains($0.value) })
    }

    private static func appOrigin(_ appURL: URL) -> String? {
        guard var origin = URLComponents(url: appURL, resolvingAgainstBaseURL: false),
              origin.user == nil, origin.password == nil else { return nil }
        origin.path = ""
        origin.query = nil
        origin.fragment = nil
        return origin.url?.absoluteString
    }

    public static func notificationInfo(_ body: Any, appURL: URL) -> [String: String]? {
        guard isNewConcernEvent(body), let payload = body as? [String: Any],
              let origin = appOrigin(appURL) else { return nil }
        var info = ["app_origin": origin]
        if let ids = navigationIDs(payload) {
            info["concern_id"] = ids.concern
            info["workspace_id"] = ids.workspace
        }
        return info
    }

    public static func concernDestination(_ info: [AnyHashable: Any], appURL: URL) -> URL? {
        let keys = Set(info.keys.compactMap { $0 as? String })
        guard keys.count == info.count,
              keys == ["app_origin"] || keys == ["app_origin", "concern_id", "workspace_id"],
              let origin = info["app_origin"] as? String, let originURL = URL(string: origin),
              originURL.user == nil, originURL.password == nil,
              ChatWindowCommand.sameOrigin(originURL, appURL),
              var parts = URLComponents(url: appURL, resolvingAgainstBaseURL: false) else { return nil }
        parts.path = "/user/concerns"
        parts.query = nil
        parts.fragment = nil
        if keys.count == 3 {
            guard let concern = info["concern_id"] as? String, let workspace = info["workspace_id"] as? String,
                  let ids = navigationIDs(["concern_id": concern, "workspace_id": workspace]) else { return nil }
            parts.queryItems = [URLQueryItem(name: "workspace_id", value: ids.workspace),
                                URLQueryItem(name: "concern_id", value: ids.concern)]
        }
        return parts.url
    }

    private static func navigationIDs(_ payload: [String: Any]) -> (concern: String, workspace: String)? {
        guard let concern = payload["concern_id"] as? String,
              !concern.isEmpty, concern.utf8.count <= 512,
              concern.trimmingCharacters(in: .whitespacesAndNewlines) == concern,
              !concern.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let workspace = payload["workspace_id"] as? String,
              ChatWindowCommand.validPersonaID(workspace) else { return nil }
        return (concern, workspace)
    }
}
