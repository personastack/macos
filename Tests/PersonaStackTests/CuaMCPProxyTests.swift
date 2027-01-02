import Darwin
import Foundation
import Testing
@testable import PersonaStackCore

@Suite
struct CuaMCPProxyTests {
    @Test
    func reportsChildExitAfterInitialization() async throws {
        let script = #"""
        #!/usr/bin/python3
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            if request.get("method") == "initialize":
                result = {"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"cua","version":"0.91.1"}}
                print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
            elif request.get("method") == "notifications/initialized":
                break
        """#
        let executable = try executableScript(script)
        defer { try? FileManager.default.removeItem(at: executable.deletingLastPathComponent()) }
        let proxy = CuaMCPProxy(executableURL: executable)
        _ = try await proxy.start()
        let deadline = Date().addingTimeInterval(2)
        while await proxy.isProcessRunning(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await !proxy.isProcessRunning())
        await proxy.stop()
    }

    @Test
    func acceptsLocalScreenshotResponseLargerThanRelayFrame() async throws {
        let script = #"""
        #!/usr/bin/python3
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            if method == "notifications/initialized":
                continue
            if method == "initialize":
                result = {"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"cua","version":"0.91.1"}}
            else:
                result = {"content":[{"type":"image","mimeType":"image/png","data":"A" * (9 * 1024 * 1024)}]}
                # Exercise multiple buffered lines before the large response.
                print(json.dumps({"jsonrpc":"2.0","method":"notifications/progress"}), flush=True)
                print(json.dumps({"jsonrpc":"2.0","id":-1,"result":{}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
        """#
        let executable = try executableScript(script)
        defer { try? FileManager.default.removeItem(at: executable.deletingLastPathComponent()) }
        let proxy = CuaMCPProxy(executableURL: executable)
        _ = try await proxy.start()
        for _ in 0..<2 {
            let response = try await proxy.callTool(name: "get_desktop_state", argumentsJSON: Data("{}".utf8), timeout: 5)
            #expect(response.count > 8 * 1024 * 1024)
        }
        await proxy.stop()
    }

    @Test
    func rejectsOversizedUnterminatedLocalResponse() async throws {
        let script = #"""
        #!/usr/bin/python3
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            if request.get("method") == "notifications/initialized":
                continue
            if request.get("method") == "initialize":
                result = {"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"cua","version":"0.91.1"}}
                print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
            else:
                sys.stdout.write("A" * (33 * 1024 * 1024))
                sys.stdout.flush()
        """#
        let executable = try executableScript(script)
        defer { try? FileManager.default.removeItem(at: executable.deletingLastPathComponent()) }
        let proxy = CuaMCPProxy(executableURL: executable)
        _ = try await proxy.start()
        await #expect(throws: CuaMCPProxyError.responseTooLarge) {
            try await proxy.callTool(name: "get_desktop_state", argumentsJSON: Data("{}".utf8), timeout: 5)
        }
        #expect(await !proxy.isProcessRunning())
        await proxy.stop()
    }

    @Test
    func stopKillsAnUnresponsiveProxyWithinItsDeadline() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("cua-proxy-unresponsive-\(UUID().uuidString)")
        let script = #"""
        #!/usr/bin/python3
        import json, pathlib, signal, sys, time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        for line in sys.stdin:
            request = json.loads(line)
            if request.get("method") == "initialize":
                result = {"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"cua","version":"0.91.1"}}
                print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
            elif request.get("method") == "notifications/initialized":
                pathlib.Path("\#(marker.path)").write_text("ready")
                while True:
                    time.sleep(1)
        """#
        let executable = try executableScript(script)
        defer {
            try? FileManager.default.removeItem(at: marker)
            try? FileManager.default.removeItem(at: executable.deletingLastPathComponent())
        }
        let proxy = CuaMCPProxy(executableURL: executable)
        _ = try await proxy.start()
        let deadline = Date().addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: marker.path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: marker.path))
        let started = Date()
        await proxy.stop()
        #expect(Date().timeIntervalSince(started) < 3)
    }

    @Test
    func fullChildStdinIsInterruptibleAndBounded() async throws {
        for interruptWrite in [true, false] {
            let marker = FileManager.default.temporaryDirectory.appendingPathComponent("cua-proxy-idle-child-\(UUID().uuidString)")
            let script = #"""
            #!/usr/bin/python3
            import json, time, sys
            for line in sys.stdin:
                request = json.loads(line)
                if request.get("method") == "initialize":
                    result = {"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"cua","version":"0.91.1"}}
                    print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
                elif request.get("method") == "notifications/initialized":
                    with open("\#(marker.path)", "w") as output:
                        output.write("idle")
                    time.sleep(4)
                    break
            """#
            let executable = try executableScript(script)
            defer {
                try? FileManager.default.removeItem(at: marker)
                try? FileManager.default.removeItem(at: executable.deletingLastPathComponent())
            }
            let proxy = CuaMCPProxy(executableURL: executable)
            _ = try await proxy.start()
            let readyDeadline = Date().addingTimeInterval(2)
            while !FileManager.default.fileExists(atPath: marker.path), Date() < readyDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(FileManager.default.fileExists(atPath: marker.path))
            let arguments = Data("{\"padding\":\"\(String(repeating: "x", count: 1024 * 1024))\"}".utf8)
            let call = Task { try await proxy.callTool(name: "click", argumentsJSON: arguments, timeout: 1) }
            try await Task.sleep(for: .milliseconds(100))
            let started = Date()
            if interruptWrite {
                proxy.interrupt()
                await #expect(throws: CuaMCPProxyError.interrupted) { try await call.value }
                #expect(Date().timeIntervalSince(started) < 1)
            } else {
                await #expect(throws: CuaMCPProxyError.timeout) { try await call.value }
                #expect(Date().timeIntervalSince(started) < 2)
            }
            await proxy.stop()
        }
    }

    @Test
    func interruptionWakesAnInFlightGuiCallWithoutStoppingTheDaemon() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("cua-proxy-call-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let script = #"""
        #!/usr/bin/python3
        import json, sys, time
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            if method == "initialize":
                result = {"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"cua","version":"0.91.1"}}
            elif method == "tools/call":
                with open("\#(marker.path)", "w") as output:
                    output.write("started")
                time.sleep(20)
                result = {"content":[]}
            else:
                continue
            print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
        """#
        let executable = try executableScript(script)
        defer { try? FileManager.default.removeItem(at: executable.deletingLastPathComponent()) }
        let proxy = CuaMCPProxy(executableURL: executable)
        _ = try await proxy.start()
        let call = Task {
            try await proxy.callTool(name: "click", argumentsJSON: Data("{}".utf8))
        }
        let deadline = Date().addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: marker.path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: marker.path))
        let interruptedAt = Date()
        proxy.interrupt()
        await #expect(throws: CuaMCPProxyError.interrupted) { try await call.value }
        #expect(Date().timeIntervalSince(interruptedAt) < 1)
        await proxy.stop()
    }

    @Test func advertisedCatalogRejectsChangedSchemaEvenWithAllNames() async throws {
        let proxy = CuaMCPProxy(executableURL: URL(fileURLWithPath: "/unused"))
        let tools = CuaDriverCompatibility.requiredTools.sorted().map { name in
            DesktopControlJSONValue.object(["name": .string(name), "inputSchema":
                name == "click" ? .object(["type": .string("object")]) : CuaToolCatalog.reviewedSchema(name)!])
        }
        let response = try JSONEncoder().encode(DesktopControlJSONValue.object(["result": .object(["tools": .array(tools)])]))
        await #expect(throws: CuaMCPProxyError.invalidToolCatalog) { try await proxy.validateToolCatalog(response) }
    }

    @Test
    func initializesListsAndCallsOnlyApprovedTools() async throws {
        let schemas = CuaDriverCompatibility.requiredTools.sorted().map { name in
            DesktopControlJSONValue.object(["name": .string(name), "inputSchema": CuaToolCatalog.reviewedSchema(name)!])
        }
        let toolsJSON = try JSONEncoder().encode(schemas).base64EncodedString()
        let stoppedMarker = FileManager.default.temporaryDirectory.appendingPathComponent("cua-proxy-stopped-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: stoppedMarker) }
        let script = #"""
        #!/usr/bin/python3
        import atexit, json, signal, sys
        def record_exit():
            with open("\#(stoppedMarker.path)", "w") as marker:
                marker.write("stopped")
        atexit.register(record_exit)
        def stop_handler(*_):
            record_exit()
            raise SystemExit(0)
        signal.signal(signal.SIGTERM, stop_handler)
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            if method == "notifications/initialized":
                continue
            if method == "initialize":
                result = {"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"cua","version":"0.91.1","telemetry":__import__("os").environ.get("CUA_DRIVER_RS_TELEMETRY_ENABLED"),"update_check":__import__("os").environ.get("CUA_DRIVER_RS_UPDATE_CHECK"),"argv":sys.argv[1:]}}
            elif method == "tools/list":
                result = {"tools": json.loads(__import__("base64").b64decode("\#(toolsJSON)"))}
            elif method == "tools/call":
                result = {"content":[{"type":"text","text":request["params"]["name"]}]}
            else:
                result = {}
            print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
        """#
        let url = try executableScript(script)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let proxy = CuaMCPProxy(executableURL: url)

        do {
            let initialize = try await proxy.start()
            let initializeObject = try #require(JSONSerialization.jsonObject(with: initialize) as? [String: Any])
            #expect(initializeObject["result"] != nil)
            let serverInfo = try #require((initializeObject["result"] as? [String: Any])?["serverInfo"] as? [String: Any])
            #expect(serverInfo["telemetry"] as? String == "0")
            #expect(serverInfo["update_check"] as? String == "false")
            #expect(serverInfo["argv"] as? [String] == ["mcp", "--legacy-mcp"])
            let listed = try await proxy.listTools()
            let toolNames = try await proxy.validateToolCatalog(listed)
            #expect(toolNames == CuaDriverCompatibility.exposedTools)
            let args = Data(#"{"include_screenshots":false}"#.utf8)
            let called = try await proxy.callTool(name: "get_desktop_state", argumentsJSON: args)
            #expect(String(decoding: called, as: UTF8.self).contains("get_desktop_state"))
            await #expect(throws: CuaMCPProxyError.invalidToolName) {
                try await proxy.callTool(name: "permissions", argumentsJSON: Data("{}".utf8))
            }
            await proxy.stop()
            #expect(FileManager.default.fileExists(atPath: stoppedMarker.path))
        } catch {
            await proxy.stop()
            throw error
        }
    }

    @Test
    func explicitSocketIsPassedToThePinnedMCPProxy() async throws {
        let script = #"""
        #!/usr/bin/python3
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            if request.get("method") == "initialize":
                result = {"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"cua","version":"0.91.1","argv":sys.argv[1:]}}
                print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
        """#
        let executable = try executableScript(script)
        defer { try? FileManager.default.removeItem(at: executable.deletingLastPathComponent()) }
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("cua named socket-\(UUID().uuidString).sock")
        let proxy = CuaMCPProxy(executableURL: executable, socketURL: socket)

        do {
            let response = try await proxy.start()
            let object = try #require(JSONSerialization.jsonObject(with: response) as? [String: Any])
            let result = try #require(object["result"] as? [String: Any])
            let serverInfo = try #require(result["serverInfo"] as? [String: Any])
            #expect(serverInfo["argv"] as? [String] == ["mcp", "--legacy-mcp", "--socket", socket.path, "--embedded"])
            await proxy.stop()
        } catch {
            await proxy.stop()
            throw error
        }
    }

    @Test
    func socketIdentityUsesTheKernelPeerAndRejectsAnotherDaemonPID() async throws {
        let socketURL = URL(fileURLWithPath: "/tmp/cua-peer-\(UUID().uuidString.prefix(8)).sock")
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let path = socketURL.path.utf8CString
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in path.enumerated() { buffer[index] = UInt8(bitPattern: byte) }
        }
        let listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw CuaMCPProxyError.processExited }
        defer {
            _ = Darwin.close(listener)
            _ = Darwin.unlink(socketURL.path)
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bound == 0)
        #expect(Darwin.listen(listener, 16) == 0)
        #expect(CuaSocketIdentity.peerPID(at: socketURL) == Darwin.getpid())

        let proxy = CuaMCPProxy(
            executableURL: URL(fileURLWithPath: "/nonexistent/fake-cua"),
            socketURL: socketURL,
            expectedDaemonPID: Darwin.getpid() + 1
        )
        await #expect(throws: CuaMCPProxyError.serviceMismatch) { try await proxy.start() }

        let script = #"""
        #!/usr/bin/python3
        import json, pathlib, sys
        directory = pathlib.Path(__file__).parent
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            if method == "notifications/initialized": continue
            if method == "initialize":
                with (directory / "starts").open("a") as out: out.write("start\n")
                result = {"capabilities":{}}
            elif method == "tools/call" and request["params"] == {"name":"end_session","arguments":{"session":"owned-session"}}:
                with (directory / "calls").open("a") as out: out.write("end_session\n")
                result = {"structuredContent":{"session":"owned-session","active":False}}
            else: sys.exit(2)
            print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
        """#
        let executable = try executableScript(script)
        let directory = executable.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owned = CuaMCPProxy(executableURL: executable, socketURL: socketURL, expectedDaemonPID: Darwin.getpid())
        _ = try await owned.start()
        let hidden = socketURL.appendingPathExtension("hidden")
        try FileManager.default.moveItem(at: socketURL, to: hidden)
        defer { _ = Darwin.unlink(hidden.path) }
        await #expect(throws: CuaMCPProxyError.serviceMismatch) { try await owned.listTools() }
        #expect(await owned.isProcessRunning())
        #expect(!(await owned.sessionOwnerHasExited()))
        try FileManager.default.moveItem(at: hidden, to: socketURL)
        _ = try await owned.callTool(name: "end_session", argumentsJSON: Data(#"{"session":"owned-session"}"#.utf8), timeout: 5)
        #expect(try String(contentsOf: directory.appendingPathComponent("starts"), encoding: .utf8) == "start\n")
        #expect(try String(contentsOf: directory.appendingPathComponent("calls"), encoding: .utf8) == "end_session\n")
        await owned.stop()

    }

    @Test
    func missingSelectedSocketCannotStartTheMCPProxy() async {
        let socketURL = URL(fileURLWithPath: "/tmp/cua-missing-\(UUID().uuidString.prefix(8)).sock")
        let proxy = CuaMCPProxy(
            executableURL: URL(fileURLWithPath: "/nonexistent/fake-cua"),
            socketURL: socketURL,
            expectedDaemonPID: Darwin.getpid()
        )
        await #expect(throws: CuaMCPProxyError.serviceMismatch) { try await proxy.start() }
    }

    @Test
    func nativeHostDiagnosticKeepsFixedArgumentsAlongsidePublicHealthTool() async throws {
        let script = #"""
        #!/usr/bin/python3
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            if request.get("method") == "notifications/initialized":
                continue
            result = {"structuredContent": request.get("params", {})}
            print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
        """#
        let executable = try executableScript(script)
        defer { try? FileManager.default.removeItem(at: executable.deletingLastPathComponent()) }
        let proxy = CuaMCPProxy(executableURL: executable)
        do {
            _ = try await proxy.start()
            _ = try await proxy.callTool(name: "health_report", argumentsJSON: Data("{}".utf8))
            await #expect(throws: CuaMCPProxyError.invalidToolName) {
                try await proxy.callTool(name: "unreviewed_health", argumentsJSON: Data("{}".utf8))
            }
            let report = try await proxy.hostIdentityReport()
            let envelope = try #require(JSONSerialization.jsonObject(with: report) as? [String: Any])
            let result = try #require(envelope["result"] as? [String: Any])
            let called = try #require(result["structuredContent"] as? [String: Any])
            #expect(called["name"] as? String == "health_report")
            #expect((called["arguments"] as? [String: Any])?["include"] as? [String] == ["bundle_identity"])
            await proxy.stop()
        } catch {
            await proxy.stop()
            throw error
        }
    }

    @Test
    func expiredCallIsRejectedBeforeWritingAndLeavesProxyUsable() async throws {
        let script = #"""
        #!/usr/bin/python3
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            if request.get("method") == "notifications/initialized":
                continue
            if request.get("method") == "initialize":
                result = {"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"cua","version":"0.91.1"}}
            else:
                # An expired click must never reach this process.
                result = {"tool":request["params"]["name"]}
                if result["tool"] == "click":
                    sys.exit(4)
            print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
        """#
        let executable = try executableScript(script)
        defer { try? FileManager.default.removeItem(at: executable.deletingLastPathComponent()) }
        let proxy = CuaMCPProxy(executableURL: executable)
        _ = try await proxy.start()
        await #expect(throws: DesktopControlExecution.Expired.self) {
            try await DesktopControlExecution.$deadline.withValue(.distantPast) {
                _ = try await proxy.callTool(name: "click", argumentsJSON: Data("{}".utf8))
            }
        }
        let response = try await proxy.callTool(name: "active_context", argumentsJSON: Data("{}".utf8))
        #expect(String(decoding: response, as: UTF8.self).contains("active_context"))
        await proxy.stop()
    }

    @Test
    func commandExpiringBehindBusyProxyNeverReachesDriver() async throws {
        let script = #"""
        #!/usr/bin/python3
        import json, pathlib, sys, time
        root = pathlib.Path(__file__).parent
        for line in sys.stdin:
            request = json.loads(line)
            if request.get("method") == "notifications/initialized":
                continue
            if request.get("method") == "initialize":
                result = {"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"cua","version":"0.91.1"}}
            else:
                name = request["params"]["name"]
                if name == "get_desktop_state":
                    (root / "entered").touch()
                    end = time.monotonic() + 3
                    while not (root / "release").exists() and time.monotonic() < end:
                        time.sleep(0.01)
                if name == "click":
                    (root / "unexpected-click").touch()
                result = {"tool":name}
            print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
        """#
        let executable = try executableScript(script)
        let root = executable.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let proxy = CuaMCPProxy(executableURL: executable)
        do {
            _ = try await proxy.start()
            let busy = Task { try await proxy.callTool(name: "get_desktop_state", argumentsJSON: Data("{}".utf8)) }
            let until = ContinuousClock.now + .seconds(2)
            while !FileManager.default.fileExists(atPath: root.appendingPathComponent("entered").path), ContinuousClock.now < until {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(FileManager.default.fileExists(atPath: root.appendingPathComponent("entered").path))
            let deadline = Date().addingTimeInterval(0.03)
            let queued = Task {
                try await DesktopControlExecution.$deadline.withValue(deadline) {
                    try await proxy.callTool(name: "click", argumentsJSON: Data("{}".utf8))
                }
            }
            try await Task.sleep(for: .milliseconds(60))
            try Data().write(to: root.appendingPathComponent("release"))
            _ = try await busy.value
            await #expect(throws: DesktopControlExecution.Expired.self) { _ = try await queued.value }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("unexpected-click").path))
            _ = try await proxy.callTool(name: "active_context", argumentsJSON: Data("{}".utf8))
            await proxy.stop()
        } catch {
            await proxy.stop()
            throw error
        }
    }

    @Test(arguments: [false, true])
    func interruptedResponseKeepsOriginalCleanupTransport(cancelled: Bool) async throws {
        let script = #"""
        #!/usr/bin/python3
        import json, pathlib, sys, time
        directory = pathlib.Path(__file__).parent
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            if method == "notifications/initialized": continue
            if method == "initialize":
                with (directory / "starts").open("a") as out: out.write("start\n")
                result = {"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"cua","version":"0.91.1"}}
            elif method == "tools/call":
                name = request["params"]["name"]
                with (directory / "calls").open("a") as out: out.write(name + "\n")
                if name == "active_context":
                    (directory / "entered").write_text("ready")
                    while not (directory / "release").exists(): time.sleep(0.01)
                    result = {"content":[]}
                elif name == "end_session":
                    assert request["params"]["arguments"] == {"session":"owned-session"}
                    result = {"structuredContent":{"session":"owned-session","active":False}}
                else: sys.exit(2)
            else: sys.exit(2)
            print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
        """#
        let executable = try executableScript(script)
        let directory = executable.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let proxy = CuaMCPProxy(executableURL: executable)
        _ = try await proxy.start()
        let call = Task {
            try await proxy.callTool(name: "active_context", argumentsJSON: Data("{}".utf8), timeout: 5)
        }
        let entered = directory.appendingPathComponent("entered")
        let deadline = Date().addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: entered.path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: entered.path))
        if cancelled {
            call.cancel()
            await #expect(throws: CancellationError.self) { try await call.value }
        } else {
            proxy.interrupt()
            await #expect(throws: CuaMCPProxyError.interrupted) { try await call.value }
        }
        #expect(!(await proxy.sessionOwnerHasExited()))
        try Data().write(to: directory.appendingPathComponent("release"))
        let response = try await proxy.callTool(name: "end_session", argumentsJSON: Data(#"{"session":"owned-session"}"#.utf8), timeout: 5)
        #expect(String(decoding: response, as: UTF8.self).contains("owned-session"))
        #expect(await proxy.isProcessRunning())
        #expect(try String(contentsOf: directory.appendingPathComponent("starts"), encoding: .utf8) == "start\n")
        #expect(try String(contentsOf: directory.appendingPathComponent("calls"), encoding: .utf8) == "active_context\nend_session\n")
        await proxy.stop()
        await #expect(throws: CuaMCPProxyError.notStarted) {
            _ = try await proxy.callTool(name: "end_session", argumentsJSON: Data(#"{"session":"owned-session"}"#.utf8))
        }
    }

    @Test func cleanupDoesNotCreateAFreshUnownedTransport() async {
        let proxy = CuaMCPProxy(executableURL: URL(fileURLWithPath: "/must-not-launch"),
            socketURL: URL(fileURLWithPath: "/missing/cua.sock"), expectedDaemonPID: Darwin.getpid())
        #expect(!(await proxy.sessionOwnerHasExited()))
        await #expect(throws: CuaMCPProxyError.notStarted) {
            _ = try await proxy.callTool(name: "end_session", argumentsJSON: Data(#"{"session":"owned-session"}"#.utf8), timeout: 5)
        }
        #expect(!(await proxy.isProcessRunning()))
    }

    @Test func daemonExitProofRequiresKernelConfirmedAbsence() async throws {
        let live = CuaMCPProxy(executableURL: URL(fileURLWithPath: "/unused"), expectedDaemonPID: Darwin.getpid())
        #expect(!(await live.sessionOwnerHasExited()))
        let liveProtocol: any CuaToolCalling = live
        #expect(!(await liveProtocol.sessionOwnerHasExited()))
        let executable = try #require(strdup("/usr/bin/true"))
        defer { free(executable) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [executable, nil]
        var environment: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        let launched = arguments.withUnsafeMutableBufferPointer { argv in
            environment.withUnsafeMutableBufferPointer { env in
                posix_spawn(&pid, executable, nil, nil, argv.baseAddress, env.baseAddress)
            }
        }
        try #require(launched == 0)
        try #require(pid > 0)
        var status: Int32 = 0
        var reaped = waitpid(pid, &status, 0)
        while reaped == -1 && errno == EINTR { reaped = waitpid(pid, &status, 0) }
        try #require(reaped == pid)
        #expect(status == 0)
        let absent = Darwin.kill(pid, 0)
        let absenceError = errno
        #expect(absent == -1)
        #expect(absenceError == ESRCH)
        let exited = CuaMCPProxy(executableURL: URL(fileURLWithPath: "/unused"), expectedDaemonPID: pid)
        #expect(await exited.sessionOwnerHasExited())
        let exitedProtocol: any CuaToolCalling = exited
        #expect(await exitedProtocol.sessionOwnerHasExited())
    }

    private func executableScript(_ body: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cua-mcp-proxy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let script = directory.appendingPathComponent("fake-cua")
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }
}
