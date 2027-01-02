import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import PersonaStackCore
import Testing
@testable import PersonaStack

/// Native command frames only. No live gateway, enrollment, or GUI permissions required.
@Suite(.serialized) @MainActor final class DesktopControlLocalWorkflowTests {
    private typealias Fields = [String: DesktopControlJSONValue]
    private let owner = DesktopControlTarget(installationID: "mac", workspaceID: "workspace", configID: "config",
                                             personaID: "persona", runID: "run", generation: 1, configVersion: 1)
    private let executor = DesktopControlCommandExecutor()
    private var frameBytes = 0

    private func project() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("desktop workflow \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    @discardableResult
    private func call(_ operation: String, _ arguments: Fields = [:]) async throws -> Fields {
        var fields = arguments
        if operation != "desktop_control_status" { fields["control_token"] = .string("auto") }
        let frame = DesktopControlFrame(type: "command", requestID: UUID().uuidString, target: owner, operation: operation,
            arguments: .object(fields), deadlineAt: Date().addingTimeInterval(20), managedVersion: 1)
        let request = try roundTrip(frame)
        let reply = await executor.handle(request, proxy: nil)
        let response = try roundTrip(reply)
        guard response.requestID == frame.requestID, case .object(let result)? = response.result else {
            Issue.record("Native workflow failed \(operation) \(response.errorCode ?? "missing response")")
            throw CocoaError(.fileReadUnknown)
        }
        return result
    }

    private func roundTrip(_ frame: DesktopControlFrame) throws -> DesktopControlFrame {
        let bytes = try JSONEncoder().encode(frame)
        frameBytes += bytes.count
        #expect(bytes.count < 8 * 1024 * 1024)
        return try JSONDecoder().decode(DesktopControlFrame.self, from: bytes)
    }

    @Test func failingProjectTestCanBeRepairedFromOneSourceLine() async throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("check.sh")
        let unrelated = root.appendingPathComponent("asset.bin")
        let untouched = Data(repeating: 0xff, count: 10 * 1024 * 1024)
        let source = "# " + String(repeating: "a", count: 256 * 1024) + "\nscore=1\ntest \"$score\" -eq 2\n"
        try Data(source.utf8).write(to: script)
        try untouched.write(to: unrelated)
        let command: Fields = ["command": .string("/bin/sh check.sh"), "working_directory": .string(root.path),
                               "wait_ms": .number(5000)]
        let failed = try await call("desktop_control_execute", command)
        #expect(failed["exit_code"] == .number(1))
        #expect(failed["output_complete"] == .bool(true))
        let token = try #require(executor.currentLease?.token)
        let beforeEdit = frameBytes
        let line = try await call("desktop_control_file", ["action": .string("read"), "path": .string(script.path),
            "start_line": .number(2), "line_count": .number(1)])
        #expect(line["content_text"] == .string("score=1\n"))
        #expect(line["byte_length"] == .number(8))
        let revision = try #require(line["revision"])
        try await call("desktop_control_file", ["action": .string("patch"), "path": .string(script.path),
            "expected_revision": revision, "expected": .string("score=1"), "replacement": .string("score=2")])
        let editBytes = frameBytes - beforeEdit
        #expect(editBytes < 8192)
        print("Encoded read and patch frames: \(editBytes) bytes for \(source.utf8.count + untouched.count) project bytes")
        let passed = try await call("desktop_control_execute", command)
        #expect(passed["exit_code"] == .number(0))
        #expect(passed["output_complete"] == .bool(true))
        #expect(passed["execution_id"] != failed["execution_id"])
        #expect(try String(contentsOf: script, encoding: .utf8) == source.replacingOccurrences(of: "score=1", with: "score=2"))
        #expect(try Data(contentsOf: unrelated) == untouched)
        #expect(executor.currentLease?.token == token)
        #expect(await executor.close())
    }

    @Test(arguments: [10, 40])
    func pdfRoundTripAcrossBoundedNativeFrames(mebibytes: Int) async throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sample.pdf")
        let fixture = PDFFixture(size: mebibytes * 1024 * 1024)
        let started = ContinuousClock.now
        let upload = try await call("desktop_control_file", ["action": .string("transfer_begin"),
            "direction": .string("upload"), "path": .string(file.path), "size": .number(Double(fixture.size))])
        let uploadID = try #require(upload["transfer_id"])
        var digest = SHA256()
        var heartbeatCount = 0
        var slowestHeartbeat = Duration.zero
        func checkBusy() async throws {
            let before = ContinuousClock.now
            let status = try await call("desktop_control_status")
            slowestHeartbeat = max(slowestHeartbeat, before.duration(to: .now))
            heartbeatCount += 1
            #expect(status["busy"] == .bool(true))
            #expect(status["available"] == .bool(true))
        }
        let chunk = 256 * 1024
        let offsets = stride(from: 0, to: fixture.size, by: chunk)
        for offset in offsets {
            let data = fixture.page(offset: offset, length: chunk)
            digest.update(data: data)
            let result = try await call("desktop_control_file", ["action": .string("transfer_chunk"),
                "transfer_id": uploadID, "offset": .number(Double(offset)), "content_base64": .string(data.base64EncodedString())])
            #expect(result["offset"] == .number(Double(offset + data.count)))
            if offset % (2 * 1024 * 1024) == 0 { try await checkBusy() }
        }
        let hash = DesktopControlJSONValue.string(digest.finalize().map { String(format: "%02x", $0) }.joined())
        let committed = try await call("desktop_control_file", ["action": .string("transfer_commit"),
            "transfer_id": uploadID, "sha256": hash])
        #expect(committed["state"] == .string("committed"))
        #expect(committed["sha256"] == hash)
        #expect(CGPDFDocument(file as CFURL)?.numberOfPages == 1)
        let download = try await call("desktop_control_file", ["action": .string("transfer_begin"),
            "direction": .string("download"), "path": .string(file.path)])
        let downloadID = try #require(download["transfer_id"])
        #expect(download["size"] == .number(Double(fixture.size)))
        #expect(download["sha256"] == hash)
        var received = 0
        for offset in offsets {
            let result = try await call("desktop_control_file", ["action": .string("transfer_chunk"),
                "transfer_id": downloadID, "offset": .number(Double(offset)), "length": .number(Double(chunk))])
            guard case .string(let raw)? = result["content_base64"], let data = Data(base64Encoded: raw) else {
                Issue.record("Missing download chunk"); await executor.close(); return
            }
            #expect(data == fixture.page(offset: offset, length: chunk))
            received += data.count
            #expect(result["offset"] == .number(Double(received)))
            if offset % (2 * 1024 * 1024) == 0 { try await checkBusy() }
        }
        let receipt = try await call("desktop_control_file", ["action": .string("transfer_commit"), "transfer_id": downloadID])
        #expect(receipt["state"] == .string("committed"))
        #expect(received == fixture.size)
        let elapsed = started.duration(to: .now)
        // Stop with an unpublished transfer in progress. Only the completed PDF should survive.
        let partialPath = root.appendingPathComponent("partial.pdf")
        let partial = try await call("desktop_control_file", ["action": .string("transfer_begin"),
            "direction": .string("upload"), "path": .string(partialPath.path), "size": .number(Double(fixture.size))])
        let partialID = try #require(partial["transfer_id"])
        try await call("desktop_control_file", ["action": .string("transfer_chunk"),
            "transfer_id": partialID, "offset": .number(0), "content_base64": .string("JVBERg==")])
        let stopping = ContinuousClock.now
        #expect(await executor.close())
        let stopped = stopping.duration(to: .now)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["sample.pdf"])
        var usage = rusage()
        #expect(getrusage(RUSAGE_SELF, &usage) == 0)
        print("Native PDF upload/download \(received) bytes each, elapsed \(elapsed), test process peak RSS \(usage.ru_maxrss) bytes, \(heartbeatCount) status probes (max \(slowestHeartbeat)), Stop \(stopped)")
    }
}

/// One valid page with a whitespace-padded content stream and a real cross-reference table.
/// The generator holds just the PDF metadata plus one requested chunk.
private struct PDFFixture {
    let size: Int
    private let header: Data
    private let trailer: Data

    init(size: Int) {
        self.size = size
        var text = "%PDF-1.4\n"
        var offsets: [Int] = []
        for object in ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
                       "<< /Type /Page /Parent 2 0 R /Resources << >> /MediaBox [0 0 72 72] /Contents 4 0 R >>"] {
            offsets.append(text.utf8.count)
            text += "\(offsets.count) 0 obj\n\(object)\nendobj\n"
        }
        offsets.append(text.utf8.count)
        let end = "\nendstream\nendobj\n"
        var xref = "xref\n0 5\n0000000000 65535 f \n"
        for offset in offsets { xref += String(format: "%010d 00000 n \n", offset) }
        xref += "trailer\n<< /Size 5 /Root 1 0 R >>\nstartxref\n00000000\n%%EOF\n"
        let start = size - xref.utf8.count
        trailer = Data((end + xref.replacingOccurrences(of: "\n00000000\n", with: "\n\(start)\n")).utf8)
        text += "4 0 obj\n<< /Length 00000000 >>\nstream\n"
        let length = start - end.utf8.count - text.utf8.count
        header = Data(text.replacingOccurrences(of: "00000000", with: "\(length)").utf8)
    }

    func page(offset: Int, length: Int) -> Data {
        var data = Data(repeating: 32, count: length)
        if offset == 0 { data.replaceSubrange(0..<header.count, with: header) }
        if offset + length == size { data.replaceSubrange((length - trailer.count)..<length, with: trailer) }
        return data
    }
}
