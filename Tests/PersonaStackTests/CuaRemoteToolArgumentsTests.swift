import Foundation
import Testing
@testable import PersonaStackCore

struct CuaRemoteToolArgumentsTests {
    @Test(arguments: ["browser_cdp", "screen_lock", "agent_display", "install_extension", "install_ffmpeg", "set_config", "check_permissions", "start_session", "end_session", "escalate_session", "list_sessions"])
    func administrativeToolsAreNotRemoteArguments(name: String) {
        #expect(throws: (any Error).self) {
            try CuaRemoteToolArguments.prepare(name: name, arguments: .object([:]), session: "owned")
        }
    }

    @Test func toolsRequiringSessionUseHostAuthorityDuringValidation() throws {
        let cases: [(String, [String: DesktopControlJSONValue])] = [
            ("browser_window_tabs", ["pid": .number(55), "window_id": .number(45)]),
            ("active_context", [:]),
            ("get_agent_cursor_state", [:]),
            ("set_agent_cursor", ["enabled": .bool(true)]),
        ]
        for (name, fields) in cases {
            var expected = fields
            expected["session"] = .string("owned")
            #expect(try CuaRemoteToolArguments.prepare(name: name, arguments: .object(fields), session: "owned") == .object(expected))
            var foreign = fields
            foreign["session"] = .string("foreign")
            #expect(throws: (any Error).self) {
                try CuaRemoteToolArguments.prepare(name: name, arguments: .object(foreign), session: "owned")
            }
        }
    }

    @Test func callersCannotChooseSessionAuthority() {
        for key in ["session", "_session_id", "_transport_session_id", "_public_session_label", "unknown"] {
            #expect(throws: (any Error).self) {
                try CuaRemoteToolArguments.prepare(name: "get_config", arguments: .object([key: .string("foreign")]), session: "owned")
            }
        }
    }

    @Test func browserArgumentsUseTheReviewedUpstreamContract() throws {
        let fields: [String: DesktopControlJSONValue] = ["profile": .object(["mode": .string("isolated_new")]), "allow_launch": .bool(true)]
        var expected = fields
        expected["session"] = .string("owned")
        #expect(try CuaRemoteToolArguments.prepare(name: "browser_prepare", arguments: .object(fields), session: "owned") == .object(expected))
        var oldFacade = fields
        oldFacade["confirm"] = .bool(true)
        #expect(try CuaRemoteToolArguments.prepare(name: "browser_prepare", arguments: .object(oldFacade), session: "owned") == .object(expected))
        #expect(try CuaRemoteToolArguments.prepare(name: "browser_prepare", arguments: .object(["confirm": .bool(true)]), session: "owned") == .object(expected))
        for invalid in [DesktopControlJSONValue.bool(false), .string("true"), .null] {
            #expect(throws: (any Error).self) {
                try CuaRemoteToolArguments.prepare(name: "browser_prepare", arguments: .object(["confirm": invalid]), session: "owned")
            }
        }
    }

    @Test func batchValidatesEveryActionAndInheritsOneTargetAndSession() throws {
        typealias Value = DesktopControlJSONValue
        let key: [String: Value] = ["key": .string("a")]
        func step(_ name: String, _ args: [String: Value]) -> Value {
            .object(["tool": .string(name), "args": .object(args)])
        }
        let first = step("press_key", key)
        var batch: [String: Value] = [
            "pid": .number(1), "window_id": .number(20), "observe": .object([:]),
            "steps": .array([first, step("type_text", ["text": .string("test")])]),
            "delivery_mode": .string("background"),
        ]
        func prepare(_ fields: [String: Value]) throws -> Value {
            try CuaRemoteToolArguments.prepare(name: "run_steps", arguments: .object(fields), session: "owned")
        }
        let expected = batch.merging(["session": .string("owned")]) { _, new in new }
        #expect(try prepare(batch) == .object(expected))
        batch["observe"] = .object(["include_screenshot": .bool(true), "include_accessibility_tree": .bool(false)])
        let observed = batch.merging(["session": .string("owned")]) { _, new in new }
        #expect(try prepare(batch) == .object(observed))
        for options: [String: Value] in [
            ["include_screenshot": .string("yes")], ["session": .string("foreign")], ["window_id": .number(42)],
            ["capture_id": .string("stale")], ["screenshot_out_file": .string("/tmp/output.png")],
            ["delivery_mode": .string("foreground")], ["unknown": .bool(true)]
        ] {
            var invalid = batch
            invalid["observe"] = .object(options)
            #expect(throws: (any Error).self) { try prepare(invalid) }
        }
        for (field, value) in [
            "pid": Value.number(-1), "window_id": .number(0), "observe": .object(["pid": .number(21)]),
            "steps": .array(Array(repeating: first, count: 65)), "foreground_fallback": .bool(true),
        ] {
            var invalid = batch
            invalid[field] = value
            #expect(throws: (any Error).self) { try prepare(invalid) }
        }
        for invalid in [
            step("press_key", [:]), step("run_steps", [:]), step("kill_app", [:]),
            step("end_session", [:]), step("press_key", ["key": .bool(true)]),
            Value.object(["tool": .string("click")]),
            .object(["tool": .string("click"), "args": .object([:]), "pid": .number(21)]),
        ] {
            batch["steps"] = .array([first, invalid])
            #expect(throws: (any Error).self) { try prepare(batch) }
        }
        for field in ["target", "scope", "pid", "window_id", "session", "_session_id", "capture_id", "delivery_mode"] {
            var args = key
            args[field] = ["pid", "window_id"].contains(field) ? .number(21) : .string("foreground")
            batch["steps"] = .array([first, step("press_key", args)])
            #expect(throws: (any Error).self) { try prepare(batch) }
        }
    }

    @Test func lockOverridesAndLocalScreenshotPathsAreNeverForwarded() {
        let cases: [(String, DesktopControlJSONValue)] = [
            ("press_key", .object(["key": .string("a"), "locked_input": .bool(true)])),
            ("click", .object(["debug_image_out": .string("/tmp/output.png")])),
            ("get_window_state", .object(["pid": .number(1), "window_id": .number(2),
                                          "screenshot_out_file": .string("/tmp/output.png")])),
        ]
        for (name, arguments) in cases {
            #expect(throws: (any Error).self) {
                try CuaRemoteToolArguments.prepare(name: name, arguments: arguments, session: "owned")
            }
            let batch = DesktopControlJSONValue.object([
                "pid": .number(1), "window_id": .number(2),
                "steps": .array([.object(["tool": .string(name), "args": arguments])]),
            ])
            #expect(throws: (any Error).self) {
                try CuaRemoteToolArguments.prepare(name: "run_steps", arguments: batch, session: "owned")
            }
        }
    }
}
