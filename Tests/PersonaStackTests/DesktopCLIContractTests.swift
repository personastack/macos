import Foundation
import Testing
@testable import PersonaStackCore
@testable import PersonaStack

private actor DesktopCLIFake: DesktopShellControlling {
    private let id = UUID()
    private var active = false
    private var calls: [String] = []
    private var input: Data?
    private var cursor: UInt64 = 0
    func history() -> [String] { calls }
    func diagnostics() -> DesktopShellDiagnostics {
        DesktopShellDiagnostics(activeProcesses: active ? 1 : 0, openFileHandles: active ? 3 : 0, bufferedOutputBytes: 0, outputGapsTotal: 0)
    }
    func retainedExecutionIDs() -> Set<UUID> { active ? [id] : [] }
    func start(command: String, workingDirectory: String, timeout: TimeInterval, terminalMode: DesktopTerminalMode,
               rows: UInt16, columns: UInt16, waitMilliseconds: Int) throws -> DesktopProcessRead {
        #expect(command == "command with ' shell syntax; $(code)")
        #expect(workingDirectory == "/tmp")
        #expect(timeout == 300)
        #expect(waitMilliseconds == 1000)
        calls.append("start"); active = true
        return result(chunks: [])
    }
    func read(id: UUID, after: UInt64, wait: Duration) throws -> DesktopProcessRead {
        #expect(id == self.id); #expect(after == cursor)
        calls.append("read")
        cursor += 1
        return result(chunks: [DesktopOutputChunk(sequence: cursor, stream: input == nil ? .stdout : .stderr,
                                                data: input ?? Data("prompt:".utf8))])
    }
    func write(id: UUID, input: DesktopProcessInput) throws {
        #expect(id == self.id)
        calls.append("write")
        if case .data(let data) = input { self.input = data }
    }
    func status(id: UUID) throws -> DesktopProcessRead { calls.append("status"); return result(chunks: []) }
    func cancel(id: UUID) throws { calls.append("cancel"); active = false }
    func requestStopAll() { calls.append("stop"); active = false }
    func closeAll() -> Bool { calls.append("close"); active = false; return true }
    private func result(chunks: [DesktopOutputChunk]) -> DesktopProcessRead {
        DesktopProcessRead(executionID: id, chunks: chunks, nextCursor: cursor, earliestCursor: 1,
                           outputGap: false, state: input == nil ? .running : .exited, exitCode: input == nil ? nil : 7,
                           signal: nil, terminalMode: .pipe, outputComplete: input != nil)
    }
}

@Suite struct DesktopCLIArgumentsTests {
    private let token = DesktopControlJSONValue.string(UUID().uuidString)
    @Test func strictInputsAndCommandBytes() throws {
        let values: [String: DesktopControlJSONValue] = ["control_token": token, "command": .string("echo '$HOME'; printf '\\xff'"), "working_directory": .string("/tmp")]
        let parsed = try DesktopCLIArguments(operation: "desktop_control_execute", arguments: .object(values))
        #expect(parsed.mode == .pipe)
        #expect(parsed.timeout == 300)
        #expect(parsed.command == "echo '$HOME'; printf '\\xff'")
        for (key, value) in [("unknown", .bool(true)), ("terminal_mode", .string("bad")), ("timeout_seconds", .number(0)),
                             ("terminal_rows", .number(20)), ("command", .string("a\0b")), ("working_directory", .string("relative")),
                             ("working_directory", .string("")), ("command", .string(" ")), ("wait_ms", .number(-1)), ("wait_ms", .number(0.5)),
                             ("wait_ms", .number(10001))] as [(String, DesktopControlJSONValue)] {
            var invalid = values; invalid[key] = value
            #expect(throws: DesktopShellError.self) { try DesktopCLIArguments(operation: "desktop_control_execute", arguments: .object(invalid)) }
        }
    }
    @Test func writeSupportsFinalDataAndEOFButsRejectsInterruptConflict() throws {
        let values: [String: DesktopControlJSONValue] = ["control_token": token, "execution_id": .string(UUID().uuidString),
            "data_base64": .string(Data([0, 255, 195]).base64EncodedString()), "close_stdin": .bool(true)]
        let parsed = try DesktopCLIArguments(operation: "desktop_control_exec_write", arguments: .object(values))
        #expect(parsed.inputs.count == 2)
        guard case .data(let bytes) = parsed.inputs[0] else { Issue.record("missing bytes"); return }
        #expect(bytes == Data([0, 255, 195]))
        var invalid = values; invalid["interrupt"] = .bool(true)
        #expect(throws: DesktopShellError.self) { try DesktopCLIArguments(operation: "desktop_control_exec_write", arguments: .object(invalid)) }
    }
    @Test func bufferPreservesSplitUTF8AndBinaryBytesWithExplicitCursorGaps() {
        var buffer = DesktopShellOutputBuffer(maximumBytes: 4)
        let firstDropped = buffer.append(Data([0xC3]), stream: .stdout)
        let secondDropped = buffer.append(Data([0xA9, 0xFF, 0]), stream: .stderr)
        #expect(!firstDropped)
        #expect(!secondDropped)
        #expect(buffer.chunks.flatMap { $0.data } == [0xC3, 0xA9, 0xFF, 0])
        #expect(!buffer.hasGap(after: 0))
        let thirdDropped = buffer.append(Data([1, 2]), stream: .stdout)
        #expect(thirdDropped)
        #expect(buffer.earliestCursor == 3)
        #expect(buffer.hasGap(after: 0))
        #expect(!buffer.hasGap(after: 2))
        #expect(buffer.bufferedBytes == 2)
        let bounded = DesktopShellExecutor.bounded(buffer.chunks, limit: 1)
        #expect(bounded.isEmpty)
        #expect(DesktopShellExecutor.bounded(buffer.chunks, limit: 2).count == 1)
        buffer.incompleteOutput = true
        #expect(buffer.hasGap(after: 3))
    }

    @Test func tinyChunksHaveMetadataBoundsAndCursorPagination() {
        var buffer = DesktopShellOutputBuffer(maximumBytes: 1024, maximumChunks: 3)
        for byte in 0..<3 { _ = buffer.append(Data([UInt8(byte)]), stream: .stdout) }
        let dropped = buffer.append(Data([3]), stream: .stderr)
        #expect(dropped)
        #expect(buffer.chunks.count == 3)
        #expect(buffer.bufferedBytes == 3)
        #expect(buffer.earliestCursor == 2)
        #expect(buffer.hasGap(after: 0))
        let first = DesktopShellExecutor.bounded(buffer.chunks, limit: 1024, maximumChunks: 2)
        #expect(first.map(\.sequence) == [2, 3])
        guard let cursor = first.last?.sequence else { Issue.record("missing first page"); return }
        let second = DesktopShellExecutor.bounded(buffer.chunks.filter { $0.sequence > cursor }, limit: 1024, maximumChunks: 2)
        #expect(second.map(\.sequence) == [4])
        #expect(!buffer.hasGap(after: cursor))
        let many = (1...257).map { DesktopOutputChunk(sequence: UInt64($0), stream: .stdout, data: Data([0])) }
        #expect(DesktopShellExecutor.bounded(many, limit: 1024).count == DesktopShellExecutor.maximumReadChunks)
        #expect(DesktopShellExecutor.maximumReadChunks == 256)
        #expect(DesktopShellExecutor.maximumBufferedChunksPerProcess == 4096)
    }

    @Test func resultIsByteSafeAndPinsOutputCompletion() throws {
        let value = DesktopProcessRead(executionID: UUID(), chunks: [.init(sequence: 1, stream: .stdout, data: Data([0, 255, 195]))],
            nextCursor: 1, earliestCursor: 1, outputGap: true, state: .exited, exitCode: 7, signal: nil, terminalMode: .pty, outputComplete: false)
        let json = try JSONSerialization.data(withJSONObject: value.resultObject)
        let result = try JSONDecoder().decode(DesktopControlJSONValue.self, from: json)
        guard case .object(let fields) = result else { Issue.record("not object"); return }
        #expect(fields["merged_output"] == .bool(true))
        #expect(fields["output_complete"] == .bool(false))
        #expect(fields["exit_code"] == .number(7))
        #expect(fields["signal"] == nil)
        #expect(fields["chunks"] == .array([.object(["sequence": .number(1), "stream": .string("stdout"), "data_base64": .string("AP/D")])]))
    }
}

@Suite @MainActor struct DesktopCLILeaseTests {
    private func target(_ persona: String = "persona", run: String = "run") -> DesktopControlTarget {
        DesktopControlTarget(installationID: "installation", workspaceID: "workspace", configID: "config",
                             personaID: persona, runID: run, generation: 1, configVersion: 1)
    }
    private func frame(_ operation: String, target: DesktopControlTarget, args: [String: DesktopControlJSONValue] = [:]) -> DesktopControlFrame {
        DesktopControlFrame(type: "command", requestID: UUID().uuidString, target: target, operation: operation,
                            arguments: .object(args), deadlineAt: Date().addingTimeInterval(45))
    }
    @Test(arguments: ["run", "harness:11111111-1111-4111-8111-111111111111"])
    func sharedLeaseWorkflowAndForeignScopeDenials(run: String) async throws {
        let fake = DesktopCLIFake()
        let executor = DesktopControlCommandExecutor(shell: fake)
        let owner = target(run: run)
        let acquired = await executor.handle(frame("desktop_control_acquire", target: owner), proxy: nil)
        guard case .object(let lease)? = acquired.result, let token = lease["control_token"] else { Issue.record("missing token"); return }
        let started = await executor.handle(frame("desktop_control_execute", target: owner, args: ["control_token": token,
            "command": .string("command with ' shell syntax; $(code)"), "working_directory": .string("/tmp")]), proxy: nil)
        guard case .object(let start)? = started.result, let id = start["execution_id"] else { Issue.record("missing ID \(started.errorCode ?? "")"); return }
        let args = ["control_token": token, "execution_id": id]
        let before = await fake.history()
        for operation in ["desktop_control_exec_read", "desktop_control_exec_write", "desktop_control_exec_status", "desktop_control_exec_cancel"] {
            let denied = await executor.handle(frame(operation, target: target("foreign"), args: args), proxy: nil)
            #expect(denied.errorCode == "desktop_control_required")
        }
        #expect(await fake.history() == before)
        var foreignID = args; foreignID["execution_id"] = .string(UUID().uuidString)
        let missing = await executor.handle(frame("desktop_control_exec_read", target: owner, args: foreignID), proxy: nil)
        #expect(missing.errorCode == "desktop_execution_not_found")
        #expect(await fake.history() == before)
        let prompt = await executor.handle(frame("desktop_control_exec_read", target: owner, args: args), proxy: nil)
        guard case .object(let promptFields)? = prompt.result else { Issue.record("no prompt"); return }
        #expect(promptFields["state"] == .string("running"))
        var write = args; write["data_base64"] = .string(Data("answer".utf8).base64EncodedString())
        #expect(await executor.handle(frame("desktop_control_exec_write", target: owner, args: write), proxy: nil).type == "result")
        var read = args; read["cursor"] = .number(1)
        let final = await executor.handle(frame("desktop_control_exec_read", target: owner, args: read), proxy: nil)
        guard case .object(let fields)? = final.result else { Issue.record("no final"); return }
        #expect(fields["exit_code"] == .number(7))
        #expect(fields["output_complete"] == .bool(true))
        #expect(await executor.handle(frame("desktop_control_release", target: owner, args: ["control_token": token]), proxy: nil).type == "result")
        #expect(await fake.history().suffix(2) == ["stop", "close"])
        #expect(await executor.handle(frame("desktop_control_exec_status", target: owner, args: args), proxy: nil).errorCode == "desktop_control_required")
        #expect(await executor.close())
    }
    @Test(arguments: ["run", "harness:11111111-1111-4111-8111-111111111111"])
    func staleVersionAndRevokedConfigCannotReadOrResumeOwnedCLI(run: String) async throws {
        let fake = DesktopCLIFake()
        let executor = DesktopControlCommandExecutor(shell: fake)
        let owner = target(run: run)
        let acquired = await executor.handle(frame("desktop_control_acquire", target: owner), proxy: nil)
        guard case .object(let lease)? = acquired.result, let token = lease["control_token"] else { Issue.record("missing token"); return }
        let start = await executor.handle(frame("desktop_control_execute", target: owner, args: ["control_token": token,
            "command": .string("command with ' shell syntax; $(code)"), "working_directory": .string("/tmp")]), proxy: nil)
        guard case .object(let result)? = start.result, let id = result["execution_id"] else { Issue.record("missing id"); return }
        let args = ["control_token": token, "execution_id": id]
        let stale = DesktopControlTarget(installationID: "installation", workspaceID: "workspace", configID: "config",
                                       personaID: "persona", runID: run, generation: 1, configVersion: 0)
        let before = await fake.history()
        #expect(await executor.handle(frame("desktop_control_exec_read", target: stale, args: args), proxy: nil).errorCode == "desktop_control_config_revoked")
        #expect(await fake.history() == before)
        let revoke = DesktopControlTarget(installationID: "installation", workspaceID: "workspace", configID: "config",
                                        personaID: "", runID: "", generation: 0, configVersion: 1)
        #expect(await executor.handle(frame("desktop_control_revoke_config", target: revoke), proxy: nil).type == "result")
        #expect(await fake.history().suffix(2) == ["stop", "close"])
        #expect(await executor.handle(frame("desktop_control_exec_read", target: owner, args: args), proxy: nil).errorCode == "desktop_control_config_revoked")
        #expect(await executor.handle(frame("desktop_control_acquire", target: owner), proxy: nil).errorCode == "desktop_control_config_revoked")
        #expect(await executor.close())
    }

    @Test(arguments: ["run", "harness:11111111-1111-4111-8111-111111111111"])
    func expiryAndCloseStopCommandsBeforeAnotherOwnerAcquires(run: String) async {
        let fake = DesktopCLIFake()
        var clock = ContinuousClock.now
        let executor = DesktopControlCommandExecutor(now: { clock }, shell: fake)
        _ = await executor.handle(frame("desktop_control_acquire", target: target(run: run)), proxy: nil)
        clock += .seconds(91)
        _ = await executor.handle(frame("desktop_control_acquire", target: target("next")), proxy: nil)
        #expect(await fake.history() == ["stop", "close"])
        #expect(await executor.close())
        #expect(await fake.history() == ["stop", "close", "stop", "close"])
    }

    @Test(arguments: [false, true])
    func harnessConnectionAndEqualUUIDManagedRunCannotBorrowCLILease(managedFirst: Bool) async throws {
        let uuid = "11111111-1111-4111-8111-111111111111"
        let fake = DesktopCLIFake()
        let executor = DesktopControlCommandExecutor(shell: fake)
        let owner = target(run: managedFirst ? uuid : "harness:\(uuid)")
        let acquired = await executor.handle(frame("desktop_control_acquire", target: owner), proxy: nil)
        guard case .object(let lease)? = acquired.result, let token = lease["control_token"] else {
            Issue.record("missing token"); return
        }
        let reused = await executor.handle(frame("desktop_control_acquire", target: owner), proxy: nil)
        #expect(reused.result == acquired.result)
        #expect(executor.currentLease?.runID == owner.runID)
        let started = await executor.handle(frame("desktop_control_execute", target: owner, args: ["control_token": token,
            "command": .string("command with ' shell syntax; $(code)"), "working_directory": .string("/tmp")]), proxy: nil)
        guard case .object(let fields)? = started.result, let id = fields["execution_id"] else {
            Issue.record("missing execution handle"); return
        }
        let before = await fake.history()
        let contenders = [target(run: managedFirst ? "harness:\(uuid)" : uuid),
                          target(run: "harness:22222222-2222-4222-8222-222222222222")]
        for contender in contenders {
            #expect(await executor.handle(frame("desktop_control_acquire", target: contender), proxy: nil).errorCode == "desktop_busy")
            for operation in ["desktop_control_exec_read", "desktop_control_exec_status", "desktop_control_exec_cancel", "desktop_control_exec_write"] {
                var args = ["control_token": token, "execution_id": id]
                if operation == "desktop_control_exec_write" { args["close_stdin"] = .bool(true) }
                #expect(await executor.handle(frame(operation, target: contender, args: args), proxy: nil).errorCode == "desktop_control_required")
            }
            #expect(await executor.handle(frame("desktop_control_release", target: contender, args: ["control_token": token]), proxy: nil).errorCode == "desktop_control_required")
        }
        #expect(await fake.history() == before)
        #expect(await executor.handle(frame("desktop_control_exec_status", target: owner,
            args: ["control_token": token, "execution_id": id]), proxy: nil).type == "result")
        #expect(await executor.handle(frame("desktop_control_release", target: owner, args: ["control_token": token]), proxy: nil).type == "result")
        #expect(await fake.history().suffix(2) == ["stop", "close"])
        let successor = contenders[0]
        let replacement = await executor.handle(frame("desktop_control_acquire", target: successor), proxy: nil)
        guard case .object(let newLease)? = replacement.result, let newToken = newLease["control_token"] else {
            Issue.record("missing replacement token"); return
        }
        #expect(newToken != token)
        let afterCleanup = await fake.history()
        #expect(await executor.handle(frame("desktop_control_exec_status", target: successor,
            args: ["control_token": newToken, "execution_id": id]), proxy: nil).errorCode == "desktop_execution_not_found")
        #expect(await fake.history() == afterCleanup)
        #expect(await executor.close())
    }
}

@Suite @MainActor struct ManagedDesktopControlTests {
    private func frame(_ operation: String, run: String = "run", version: Int64 = 1, managed: Int? = 1,
                       token: String = "auto", args: [String: DesktopControlJSONValue] = [:]) -> DesktopControlFrame {
        let target = DesktopControlTarget(installationID: "installation", workspaceID: "workspace", configID: "config",
                                          personaID: "persona", runID: run, generation: 1, configVersion: version)
        var fields = args
        if operation != "desktop_control_status" && operation != "desktop_control_acquire" {
            fields["control_token"] = .string(token)
        }
        return DesktopControlFrame(type: "command", requestID: UUID().uuidString, target: target, operation: operation,
                                   arguments: .object(fields), deadlineAt: Date().addingTimeInterval(30), managedVersion: managed)
    }

    private var fakeCommand: [String: DesktopControlJSONValue] {
        ["command": .string("command with ' shell syntax; $(code)"), "working_directory": .string("/tmp")]
    }

    @Test func passiveStatusMalformedAndStaleRequestsNeverReserve() async throws {
        let fake = DesktopCLIFake()
        let executor = DesktopControlCommandExecutor(shell: fake)
        let status = frame("desktop_control_status")
        let decoded = try JSONDecoder().decode(DesktopControlFrame.self, from: JSONEncoder().encode(status))
        #expect(decoded.managedVersion == 1)
        #expect(await executor.handle(decoded, proxy: nil).type == "result")
        let id = DesktopControlJSONValue.string(UUID().uuidString)
        for request in [
            frame("desktop_control_execute", managed: nil, args: fakeCommand),
            frame("desktop_control_execute", managed: 2, args: fakeCommand),
            frame("desktop_control_execute", token: "invalid", args: fakeCommand),
            frame("desktop_control_execute", token: "", args: fakeCommand),
            frame("desktop_control_execute", args: ["command": .string("")]),
            frame("desktop_control_exec_status", args: ["execution_id": id]),
            frame("desktop_control_file", args: ["action": .string("close"), "handle": id]),
            frame("desktop_control_release"),
        ] {
            #expect(await executor.handle(request, proxy: nil).type == "failure")
            #expect(executor.currentLease == nil)
        }
        #expect(await fake.history().isEmpty)
        #expect(await executor.close())
    }

    @Test func simultaneousFirstCommandsChooseOneOwnerAndEndRunFencesLateWork() async throws {
        let fake = DesktopCLIFake()
        let executor = DesktopControlCommandExecutor(shell: fake)
        let requests = (0..<8).map { frame("desktop_control_execute", run: "run-\($0)", args: fakeCommand) }
        let tasks = requests.map { request in Task { @MainActor in await executor.handle(request, proxy: nil) } }
        var success = 0
        for task in tasks {
            let response = await task.value
            if response.type == "result" { success += 1 } else { #expect(response.errorCode == "desktop_busy") }
        }
        #expect(success == 1)
        let lease = try #require(executor.currentLease)
        #expect(await fake.history() == ["start"])
        #expect(await executor.handle(frame("desktop_control_release", run: lease.runID, version: 2), proxy: nil).type == "failure")
        #expect(await executor.handle(frame("desktop_control_acquire", run: lease.runID), proxy: nil).type == "failure")
        #expect(executor.currentLease?.token == lease.token)
        let done = frame("desktop_control_release", run: lease.runID, args: ["end_run": .bool(true)])
        #expect(await executor.handle(done, proxy: nil).type == "result")
        #expect(await fake.history() == ["start", "stop", "close"])
        #expect(await executor.handle(frame("desktop_control_execute", run: lease.runID, args: fakeCommand), proxy: nil).type == "failure")
        #expect(executor.currentLease == nil)
        let harness = "harness:11111111-1111-4111-8111-111111111111"
        #expect(await executor.handle(frame("desktop_control_execute", run: harness, args: fakeCommand), proxy: nil).type == "result")
        #expect(await executor.handle(done, proxy: nil).type == "result")
        #expect(await executor.handle(frame("desktop_control_release", run: harness, args: ["end_run": .bool(true)]), proxy: nil).type == "failure")
        #expect(executor.currentLease?.runID == harness)
        #expect(await executor.handle(frame("desktop_control_release", run: harness), proxy: nil).type == "result")
        #expect(executor.currentLease == nil)
        #expect(await executor.close())
    }

    @Test func runningProcessExtendsIdleButNeverHardLimit() async throws {
        var clock = ContinuousClock.now
        let fake = DesktopCLIFake()
        let executor = DesktopControlCommandExecutor(now: { clock }, shell: fake)
        #expect(await executor.handle(frame("desktop_control_execute", args: fakeCommand), proxy: nil).type == "result")
        let token = try #require(executor.currentLease?.token)
        clock += .seconds(91)
        await executor.expireLeaseIfNeeded()
        #expect(executor.currentLease?.token == token)
        clock += .seconds(1709)
        await executor.expireLeaseIfNeeded()
        #expect(executor.currentLease == nil)
        #expect(await fake.history() == ["start", "stop", "close"])
        #expect(await executor.close())
    }

    @Test(arguments: [0, 7])
    func shortCommandReturnsFinalBytesAndNativeHome(exit: Int) async throws {
        let executor = DesktopControlCommandExecutor()
        let command = "printf 'out-marker'; printf 'err-marker' >&2; exit \(exit)"
        let request = frame("desktop_control_execute", args: ["command": .string(command), "wait_ms": .number(5_000)])
        let reply = await executor.handle(request, proxy: nil)
        #expect(await executor.close())
        guard case .object(let fields)? = reply.result, case .array(let chunks)? = fields["chunks"] else {
            Issue.record("missing command output \(reply.errorCode ?? "")"); return
        }
        #expect(fields["working_directory"] == .string(FileManager.default.homeDirectoryForCurrentUser.path))
        #expect(fields["control_token"] == nil)
        #expect(fields["state"] == .string("exited"))
        #expect(fields["exit_code"] == .number(Double(exit)))
        #expect(fields["output_complete"] == .bool(true))
        var output: [String: Data] = [:]
        for chunk in chunks {
            guard case .object(let part) = chunk, case .string(let stream)? = part["stream"],
                  case .string(let raw)? = part["data_base64"], let bytes = Data(base64Encoded: raw) else {
                Issue.record("invalid output chunk"); return
            }
            output[stream, default: Data()].append(bytes)
        }
        #expect(output["stdout"]?.suffix(10) == Data("out-marker".utf8))
        #expect(output["stderr"]?.suffix(10) == Data("err-marker".utf8))
    }

    @Test func quietCommandReturnsHandleAndCanBeCancelled() async throws {
        let executor = DesktopControlCommandExecutor()
        let start = frame("desktop_control_execute", args: ["command": .string("sleep 20"), "wait_ms": .number(50)])
        let reply = await executor.handle(start, proxy: nil)
        guard case .object(let fields)? = reply.result, let id = fields["execution_id"] else {
            Issue.record("missing command handle"); await executor.close(); return
        }
        #expect(fields["state"] == .string("running"))
        let cancel = frame("desktop_control_exec_cancel", args: ["execution_id": id])
        #expect(await executor.handle(cancel, proxy: nil).type == "result")
        #expect(await executor.handle(frame("desktop_control_release"), proxy: nil).type == "result")
        #expect(await executor.handle(cancel, proxy: nil).errorCode == "desktop_control_required")
        #expect(executor.currentLease == nil)
        #expect(await executor.close())
    }
}

private actor ManagedObservationFixture: CuaToolCalling {
    private(set) var observed = false
    func sessionOwnerHasExited() -> Bool { true }
    func callTool(name: String, argumentsJSON: Data, timeout: Int32) throws -> Data {
        #expect(["active_context", "get_window_state", "get_browser_state"].contains(name))
        observed = true
        return Data(#"{"jsonrpc":"2.0","id":1,"result":{"content":[]}}"#.utf8)
    }
}

extension ManagedDesktopControlTests {
    @Test(arguments: ["get_window_state", "get_browser_state"])
    func onlyFreshWindowObservationCanAcquire(_ name: String) async throws {
        let proxy = ManagedObservationFixture()
        let executor = DesktopControlCommandExecutor()
        let window: [String: DesktopControlJSONValue] = ["pid": .number(41), "window_id": .number(52)]
        let prepare = frame("desktop_control_browser", args: ["tool": .string("browser_prepare"), "arguments": .object(window)])
        #expect(await executor.handle(prepare, proxy: proxy).errorCode == "desktop_control_required")
        var stale = window
        stale[name == "get_window_state" ? "since" : "refresh_target_id"] = .string("prior")
        let continuation = frame("desktop_control_observe", args: ["tool": .string(name), "arguments": .object(stale)])
        #expect(await executor.handle(continuation, proxy: proxy).errorCode == "desktop_control_required")
        #expect(executor.currentLease == nil)
        #expect(await proxy.observed == false)
        let fresh = frame("desktop_control_observe", args: ["tool": .string(name), "arguments": .object(window)])
        #expect(await executor.handle(fresh, proxy: proxy).type == "result")
        #expect(await proxy.observed)
        #expect(await executor.close())
    }

    @Test func staleInputCannotStartControlAndFreshObservationSharesLeaseWithFilesAndShell() async throws {
        let proxy = ManagedObservationFixture()
        let fake = DesktopCLIFake()
        let executor = DesktopControlCommandExecutor(shell: fake)
        let click = frame("desktop_control_input", args: ["tool": .string("click"), "arguments": .object([:])])
        #expect(await executor.handle(click, proxy: proxy).errorCode == "desktop_control_required")
        let malformed = frame("desktop_control_observe", args: ["tool": .string("active_context"),
            "arguments": .object(["session": .string("borrowed")])])
        #expect(await executor.handle(malformed, proxy: proxy).errorCode == "invalid_arguments")
        #expect(executor.currentLease == nil)
        #expect(await proxy.observed == false)
        let observe = frame("desktop_control_observe", args: ["tool": .string("active_context"), "arguments": .object([:])])
        #expect(await executor.handle(observe, proxy: proxy).type == "result")
        let token = try #require(executor.currentLease?.token)
        let path = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try Data("hello".utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let open = frame("desktop_control_file", args: ["action": .string("open"), "path": .string(path.path)])
        let reply = await executor.handle(open, proxy: nil)
        guard case .object(let fields)? = reply.result, let handle = fields["handle"] else {
            Issue.record("missing handle \(reply.errorCode ?? "")"); await executor.close(); return
        }
        #expect(await executor.diagnostics().openFileHandles == 1)
        #expect(await executor.handle(frame("desktop_control_execute", args: fakeCommand), proxy: nil).type == "result")
        #expect(executor.currentLease?.token == token)
        #expect(await executor.handle(frame("desktop_control_release"), proxy: nil).type == "result")
        #expect(await executor.diagnostics().openFileHandles == 0)
        let close = frame("desktop_control_file", args: ["action": .string("close"), "handle": handle])
        #expect(await executor.handle(close, proxy: nil).errorCode == "desktop_control_required")
        #expect(await executor.handle(click, proxy: proxy).errorCode == "desktop_control_required")
        #expect(executor.currentLease == nil)
        #expect(await executor.close())
    }
}

extension ManagedDesktopControlTests {
    @Test func hostedCancellationEndsExplicitLeaseAndItsProcess() async throws {
        let fake = DesktopCLIFake()
        let executor = DesktopControlCommandExecutor(shell: fake)
        let acquired = await executor.handle(frame("desktop_control_acquire"), proxy: nil)
        guard case .object(let result)? = acquired.result, case .string(let token)? = result["control_token"]
        else { Issue.record("missing explicit token"); return }
        let command = frame("desktop_control_execute", token: token, args: fakeCommand)
        #expect(await executor.handle(command, proxy: nil).type == "result")
        let stop = frame("desktop_control_release", args: ["end_run": .bool(true)])
        #expect(await executor.handle(stop, proxy: nil).type == "result")
        #expect(await fake.history() == ["start", "stop", "close"])
        #expect(executor.currentLease == nil)
        #expect(await executor.handle(command, proxy: nil).type == "failure")
        #expect(await executor.close())
    }

    @Test func runEndingBeforeItsFirstCommandFencesDelayedWork() async throws {
        let fake = DesktopCLIFake()
        let executor = DesktopControlCommandExecutor(shell: fake)
        let finished = frame("desktop_control_release", args: ["end_run": .bool(true)])
        #expect(await executor.handle(finished, proxy: nil).type == "result")
        #expect(await executor.handle(frame("desktop_control_execute", args: fakeCommand), proxy: nil).type == "failure")
        #expect(await executor.handle(frame("desktop_control_acquire"), proxy: nil).type == "failure")
        #expect(executor.currentLease == nil)
        #expect(await fake.history().isEmpty)
        #expect(await executor.handle(frame("desktop_control_acquire", run: "next"), proxy: nil).type == "result")
        #expect(await executor.handle(frame("desktop_control_release", run: "next"), proxy: nil).type == "failure")
        #expect(executor.currentLease?.runID == "next")
        #expect(await executor.close())
    }
}
