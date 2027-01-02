import Darwin
import Foundation
import Testing
@testable import PersonaStackCore

private actor AgentBridgeDeadlineTransport: AgentBridgeControlTransport {
    enum Reply: Equatable, Sendable { case verified, cancelled, expired }
    let reply: Reply
    private(set) var calls = 0
    init(_ reply: Reply) { self.reply = reply }
    func exchange(_ request: Data) throws -> Data {
        calls += 1
        let envelope = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        #expect(envelope["operation"] as? String == "check")
        if reply == .cancelled { withUnsafeCurrentTask { $0?.cancel() } }
        var response: [String: Any] = ["version": 1, "request_id": envelope["request_id"]!]
        if reply == .expired {
            response["error"] = ["code": "operation_timeout", "message": "Local operation timed out or was cancelled. Check this connection before trying again."]
        } else {
            response["result"] = ["connections": []]
        }
        return try JSONSerialization.data(withJSONObject: response)
    }
}

@Suite struct AgentBridgeControlClientTests {
    @Test func sameUserSocketCannotImpersonateTheBundledHelper() throws {
        var pair = [Int32](repeating: -1, count: 2)
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer {
            Darwin.close(pair[0])
            Darwin.close(pair[1])
        }
        #expect(throws: AgentBridgeFailure.serviceUnavailable) {
            try AgentBridgeIdentity.verifyPeer(pair[0])
        }
    }

    @Test func helperSocketsStaySeparateEvenWithLongHomePaths() {
        let long = URL(fileURLWithPath: "/Users/" + String(repeating: "x", count: 100) + "/AgentBridge")
        for build in [DesktopBuild.production, .dev] {
            let app = build == .dev ? "PersonaStack Dev" : "PersonaStack"
            let suffix = "/Library/Application Support/\(app)/AgentBridge"
            #expect(AgentBridgeNativePaths.directory(for: build).path.hasSuffix(suffix))
            let normal = URL(fileURLWithPath: "/Users/test" + suffix)
            #expect(AgentBridgeNativePaths.controlDirectory(for: normal, build: build) == normal)
            let fallback = AgentBridgeNativePaths.controlDirectory(for: long, build: build)
            let variant = build == .dev ? "dev-" : ""
            #expect(fallback.path == "/private/tmp/personastack-agent-bridge-\(variant)\(getuid())")
            #expect(fallback.appendingPathComponent("control.sock").path.utf8.count <= 103)
        }
    }

    @Test func aliasedSupportFolderCannotChangeSiblingEnvironments() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let live = root.appendingPathComponent("PersonaStack")
        let dev = root.appendingPathComponent("PersonaStack Dev")
        let liveBridge = live.appendingPathComponent("AgentBridge")
        try files.createDirectory(at: live, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try AgentBridgeEnvironments.approve(.production, directory: liveBridge)
        let file = liveBridge.appendingPathComponent("environments.json")
        let before = try Data(contentsOf: file)
        try files.createSymbolicLink(at: dev, withDestinationURL: live)
        #expect(throws: AgentBridgeFailure.serviceUnavailable) {
            try AgentBridgeEnvironments.approve(.lan, directory: dev.appendingPathComponent("AgentBridge"))
        }
        #expect(try Data(contentsOf: file) == before)
    }

    @Test func socketWaitIncludesHelperDeadlineReplyGrace() {
        #expect(AgentBridgeSocketTransport.responseTimeoutSeconds == 10)
        #expect(AgentBridgeSocketTransport.responseTimeoutSeconds > 8)
    }

    @Test func cancelledCallerDoesNotDispatch() async {
        let transport = AgentBridgeDeadlineTransport(.verified)
        let client = AgentBridgeControlClient(transport: transport)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.send(AgentBridgeRequest(operation: "check", payload: [:]), returning: AgentBridgeConnections.self)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(await transport.calls == 0)
    }

    @Test func cancellationDuringExchangeNeverAcceptsAReply() async {
        let transport = AgentBridgeDeadlineTransport(.cancelled)
        let client = AgentBridgeControlClient(transport: transport)
        let task = Task {
            try await client.send(AgentBridgeRequest(operation: "check", payload: [:]), returning: AgentBridgeConnections.self)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(await transport.calls == 1)
    }

    @Test func helperExpiryIsAFiniteFailureWithoutRetryOrReadiness() async {
        let transport = AgentBridgeDeadlineTransport(.expired)
        let client = AgentBridgeControlClient(transport: transport)
        await #expect(throws: AgentBridgeFailure.operationTimeout) {
            _ = try await client.send(AgentBridgeRequest(operation: "check", payload: [:]), returning: AgentBridgeConnections.self)
        }
        #expect(await transport.calls == 1)
    }
}
