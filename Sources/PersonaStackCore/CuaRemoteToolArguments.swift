import Foundation

/// Validates caller data before adding a host-owned Cua session label. The label
/// is not the PersonaStack lease token and carries no transport authority.
public enum CuaRemoteToolArguments {
    public static func prepare(name: String, arguments: DesktopControlJSONValue,
                               session: String) throws -> DesktopControlJSONValue {
        guard CuaDriverCompatibility.exposedTools.contains(name), !session.isEmpty, case .object(var fields) = arguments,
              fields["session"] == nil else { throw CuaToolCatalog.ValidationError.invalidArguments }
        // The deployed MCP catalog still requires this legacy intent field.
        // Normalize its wire shape only. CUA retains all local consent and policy.
        if name == "browser_prepare", let confirm = fields.removeValue(forKey: "confirm") {
            guard confirm == .bool(true) else { throw CuaToolCatalog.ValidationError.invalidArguments }
            if fields.isEmpty {
                fields = ["allow_launch": .bool(true), "profile": .object(["mode": .string("isolated_new")])]
            }
        }
        var validationFields = fields
        if CuaToolCatalog.acceptsSession(name) { validationFields["session"] = .string(session) }
        try CuaToolCatalog.validate(tool: name, arguments: .object(validationFields))
        if name == "run_steps" { try validateSteps(fields) }
        // Even upstream tools whose schema has no session field need the owned
        // public label here. The trusted transport derives its internal identity
        // from this field before invocation (recording/config ownership).
        fields["session"] = .string(session)
        return .object(fields)
    }

    // The driver's batch schema leaves args and observe open. A single batch
    // can only operate on its top-level window under the owned session.
    private static func validateSteps(_ fields: [String: DesktopControlJSONValue]) throws {
        guard case .number(let pid)? = fields["pid"], pid > 0,
              case .number(let windowID)? = fields["window_id"], windowID > 0,
              fields["foreground_fallback"] == nil,
              case .array(let steps)? = fields["steps"] else { throw CuaToolCatalog.ValidationError.invalidArguments }
        let inherited: Set<String> = ["pid", "window_id", "capture_id", "target", "scope", "session",
                                      "delivery_mode", "foreground_fallback"]
        if let observe = fields["observe"] {
            guard case .object(var options) = observe, inherited.isDisjoint(with: options.keys)
            else { throw CuaToolCatalog.ValidationError.invalidArguments }
            // The driver inherits the batch window. Supply it for validation only.
            options["pid"] = .number(pid)
            options["window_id"] = .number(windowID)
            try CuaToolCatalog.validate(tool: "get_window_state", arguments: .object(options))
        }
        for step in steps {
            // The pinned schema already restricts tool to the seven input actions.
            guard case .object(let item) = step, item.count == 2,
                  case .string(let name)? = item["tool"],
                  case .object(let arguments)? = item["args"],
                  inherited.isDisjoint(with: arguments.keys) else { throw CuaToolCatalog.ValidationError.invalidArguments }
            try CuaToolCatalog.validate(tool: name, arguments: .object(arguments))
        }
    }
}
