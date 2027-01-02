import Foundation
import PersonaStackCore
import Testing
@testable import PersonaStack

@Suite struct DesktopFileServiceTests {
    private let service = DesktopFileService()
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("desktop-files-\(UUID().uuidString)", isDirectory: true)

    private func fixture() throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root.appendingPathComponent("sample.txt")
    }

    @discardableResult
    private func call(_ action: String, _ fields: DesktopFileResult, lease: String = "test") async throws -> DesktopFileResult {
        var arguments = fields
        arguments["action"] = .string(action)
        arguments["control_token"] = .string("auto")
        let data = try await service.call(.object(arguments), lease: lease)
        return try JSONDecoder().decode(DesktopFileResult.self, from: data)
    }

    @Test func lazyLeaseRequiresValidIndependentArguments() throws {
        let path = DesktopControlJSONValue.string("/tmp/example")
        let id = DesktopControlJSONValue.string(UUID().uuidString)
        #expect(try DesktopFileService.validate(.object(["action": .string("read"), "path": path, "offset": .number(0)])))
        #expect(try !DesktopFileService.validate(.object(["action": .string("read"), "handle": id, "offset": .number(0)])))
        #expect(try !DesktopFileService.validate(.object(["action": .string("transfer_status"), "transfer_id": id])))
        let invalid: [DesktopFileResult] = [
            ["action": .string("read"), "path": path, "handle": id, "offset": .number(0)],
            ["action": .string("read"), "path": path, "start_line": .number(1)],
            ["action": .string("read"), "path": path, "offset": .number(-1)],
            ["action": .string("read"), "path": path, "offset": .number(0), "length": .number(262145)],
            ["action": .string("write"), "path": path, "mode": .string("replace"), "content_base64": .string("YWJj")],
            ["action": .string("stat"), "path": .string("/tmp/../file")],
            ["action": .string("stat"), "path": .string("relative")],
            ["action": .string("transfer_begin"), "direction": .string("upload"), "path": path, "size": .number(41943041)]
        ]
        for fields in invalid {
            #expect(throws: DesktopFileError.invalid) { try DesktopFileService.validate(.object(fields)) }
        }
    }

    @Test func directRangesAndLeaseScopedHandles() async throws {
        let file = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("ignore\nαβ\nlast".utf8).write(to: file)
        let path = DesktopControlJSONValue.string(file.path)
        let lines = try await call("read", ["path": path, "start_line": .number(2), "line_count": .number(1)])
        #expect(lines["content_text"] == .string("αβ\n"))
        #expect(lines["next_line"] == .number(3))
        #expect(lines["next_offset"] == .number(12))
        #expect(lines["revision"] != nil)
        #expect(await service.openHandleCount == 0)
        let partial = try await call("read", ["path": path, "offset": .number(7), "length": .number(3)])
        #expect(partial["content_text"] == .string("α"))
        #expect(partial["next_offset"] == .number(9))
        let opened = try await call("open", ["path": path])
        let handle = try #require(opened["handle"])
        #expect(await service.openHandleCount == 1)
        let read: DesktopFileResult = ["handle": handle, "offset": .number(12)]
        await #expect(throws: DesktopFileError.missing) { try await call("read", read, lease: "another") }
        try Data("new".utf8).write(to: file, options: .atomic)
        let stale = try await call("read", read)
        #expect(stale["changed_since_open"] == .bool(true))
        let closed = try await call("close", ["handle": handle])
        #expect(closed["closed"] == .bool(true))
        await #expect(throws: DesktopFileError.missing) { try await call("read", read) }
    }

    @Test func editsRequireFreshRevisionAndOneExactMatch() async throws {
        let file = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = DesktopControlJSONValue.string(file.path)
        let create: DesktopFileResult = ["path": path, "mode": .string("create"), "content_base64": .string("YWJj")]
        let created = try await call("write", create)
        await #expect(throws: DesktopFileError.changed) { try await call("write", create) }
        let revision = try #require(created["revision"])
        let patch: DesktopFileResult = ["path": path, "expected_revision": revision, "expected": .string("bc"), "replacement": .string("aa")]
        let edited = try await call("patch", patch)
        let newer = try #require(edited["revision"])
        #expect(revision != newer)
        #expect(try Data(contentsOf: file) == Data("aaa".utf8))
        await #expect(throws: DesktopFileError.changed) {
            try await call("patch", ["path": path, "expected_revision": newer, "expected": .string("aa"), "replacement": .string("")])
        }
        let appended = try await call("write", ["path": path, "mode": .string("append"), "expected_revision": newer,
                                               "content_base64": .string("YWJj")])
        #expect(try Data(contentsOf: file) == Data("aaaabc".utf8))
        let current = try #require(appended["revision"])
        try await call("write", ["path": path, "mode": .string("replace"), "expected_revision": current,
                                 "content_base64": .string("YWJj"), "offset": .number(0)])
        #expect(try Data(contentsOf: file) == Data("abcabc".utf8))
        try Data("user save".utf8).write(to: file, options: .atomic)
        await #expect(throws: DesktopFileError.changed) { try await call("patch", patch) }
        #expect(try Data(contentsOf: file) == Data("user save".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [file.lastPathComponent])
    }

    @Test func directoryOperationsAreLocalBoundedAndNeverOverwrite() async throws {
        let file = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let copy = root.appendingPathComponent("dest")
        try await call("mkdir", ["path": .string(source.path)])
        try Data("first\nneedle".utf8).write(to: source.appendingPathComponent("one"))
        try Data("needle".utf8).write(to: source.appendingPathComponent("two"))
        let page = try await call("list", ["path": .string(source.path), "limit": .number(1)])
        #expect(page["next_offset"] == .number(1))
        var query: DesktopFileResult = ["root": .string(root.path), "limit": .number(1), "content_contains": .string("needle")]
        let first = try await call("search", query)
        guard case .array(let hits) = first["matches"] else { Issue.record("Missing matches"); return }
        #expect(hits.count == 1)
        let continuation = try #require(first["continuation"])
        query["continuation"] = continuation
        query["limit"] = .number(10)
        let second = try await call("search", query)
        #expect(second["complete"] == .bool(true))
        #expect(second["matches"] != first["matches"])
        let request: DesktopFileResult = ["source": .string(source.path), "destination": .string(copy.path)]
        await #expect(throws: DesktopFileError.invalid) {
            try await call("copy", ["source": .string(source.path), "destination": .string(source.path + "/nested")])
        }
        try await call("copy", request)
        await #expect(throws: DesktopFileError.changed) { try await call("copy", request) }
        await #expect(throws: DesktopFileError.changed) { try await call("move", request) }
        await #expect(throws: DesktopFileError.operation) { try await call("remove", ["path": .string(source.path)]) }
        try await call("move", ["source": .string(copy.appendingPathComponent("two").path), "destination": .string(file.path)])
        #expect(try Data(contentsOf: file) == Data("needle".utf8))
        let link = copy.appendingPathComponent("redirect")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        await #expect(throws: DesktopFileError.operation) {
            try await call("copy", ["source": .string(copy.path), "destination": .string(root.path + "/unsafe")])
        }
        #expect(!FileManager.default.fileExists(atPath: root.path + "/unsafe"))
        try await call("remove", ["path": .string(link.path)])
        #expect(FileManager.default.fileExists(atPath: file.path))
    }
}

extension DesktopFileServiceTests {
    private var abcDigest: DesktopControlJSONValue {
        .string("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func uploadStagesAndReconcilesWithoutRepeatingPublication() async throws {
        let file = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let begin = try await call("transfer_begin", [
            "direction": .string("upload"), "path": .string(file.path), "size": .number(3)
        ])
        let id = try #require(begin["transfer_id"])
        let second: DesktopFileResult = ["transfer_id": id, "offset": .number(1), "content_base64": .string("YmM=")]
        await #expect(throws: DesktopFileError.range) { try await call("transfer_chunk", second) }
        try await call("transfer_chunk", ["transfer_id": id, "offset": .number(0), "content_base64": .string("YQ==")])
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let list = try await call("list", ["path": .string(root.path)])
        #expect(list["entries"] == .array([]))
        let sent = try await call("transfer_chunk", second)
        #expect(sent["offset"] == .number(3))
        let request: DesktopFileResult = ["transfer_id": id, "sha256": abcDigest]
        let committed = try await call("transfer_commit", request)
        #expect(committed["state"] == .string("committed"))
        #expect(try Data(contentsOf: file) == Data("abc".utf8))
        try Data("user edit".utf8).write(to: file)
        let reconciled = try await call("transfer_status", ["transfer_id": id])
        let retried = try await call("transfer_commit", request)
        #expect(reconciled == committed)
        #expect(retried == committed)
        #expect(try Data(contentsOf: file) == Data("user edit".utf8))
    }

    @Test func failedOrStoppedTransferCannotPublishOrResume() async throws {
        let file = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let request: DesktopFileResult = ["direction": .string("upload"), "path": .string(file.path), "size": .number(3)]
        let begin = try await call("transfer_begin", request)
        let id = try #require(begin["transfer_id"])
        try await call("transfer_chunk", ["transfer_id": id, "offset": .number(0), "content_base64": .string("YWJk")])
        await #expect(throws: DesktopFileError.changed) {
            try await call("transfer_commit", ["transfer_id": id, "sha256": abcDigest])
        }
        let status = try await call("transfer_status", ["transfer_id": id])
        #expect(status["state"] == .string("aborted"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        let other = try await call("transfer_begin", request)
        let transfer = try #require(other["transfer_id"])
        try await call("transfer_chunk", ["transfer_id": transfer, "offset": .number(0), "content_base64": .string("YWJj")])
        service.fence("test")
        await #expect(throws: DesktopFileError.missing) {
            try await call("transfer_commit", ["transfer_id": transfer, "sha256": abcDigest])
        }
        await service.endLease("test")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        await #expect(throws: DesktopFileError.missing) {
            try await call("transfer_status", ["transfer_id": transfer], lease: "next")
        }
    }

    @Test func downloadOnlyReturnsRequestedBytesAndRejectsSourceChange() async throws {
        let file = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("abc".utf8).write(to: file)
        let request: DesktopFileResult = ["direction": .string("download"), "path": .string(file.path)]
        let begin = try await call("transfer_begin", request)
        let id = try #require(begin["transfer_id"])
        #expect(begin["sha256"] == abcDigest)
        let page = try await call("transfer_chunk", ["transfer_id": id, "offset": .number(0), "length": .number(2)])
        #expect(page == ["offset": .number(2), "content_base64": .string("YWI=")])
        let final = try await call("transfer_chunk", ["transfer_id": id, "offset": .number(2), "length": .number(2)])
        #expect(final == ["offset": .number(3), "content_base64": .string("Yw==")])
        let committed = try await call("transfer_commit", ["transfer_id": id])
        #expect(committed["state"] == .string("committed"))
        let next = try await call("transfer_begin", request)
        let changed = try #require(next["transfer_id"])
        try Data("xyz".utf8).write(to: file, options: .atomic)
        await #expect(throws: DesktopFileError.changed) {
            try await call("transfer_chunk", ["transfer_id": changed, "offset": .number(0), "length": .number(3)])
        }
        let aborted = try await call("transfer_abort", ["transfer_id": changed])
        #expect(aborted["state"] == .string("aborted"))
    }
}

extension DesktopFileServiceTests {
    @Test func uploadRejectsCompetingCreateOrEditedStage() async throws {
        let file = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let request: DesktopFileResult = ["direction": .string("upload"), "path": .string(file.path),
                                          "size": .number(3), "sha256": abcDigest]
        for competingCreate in [false, true] {
            let begin = try await call("transfer_begin", request)
            let id = try #require(begin["transfer_id"])
            try await call("transfer_chunk", ["transfer_id": id, "offset": .number(0), "content_base64": .string("YWJj")])
            let stages = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            let stage = try #require(stages.first)
            try Data("xyz".utf8).write(to: competingCreate ? file : stage)
            await #expect(throws: DesktopFileError.changed) {
                try await call("transfer_commit", ["transfer_id": id, "sha256": abcDigest])
            }
            #expect(!FileManager.default.fileExists(atPath: stage.path))
            #expect(FileManager.default.fileExists(atPath: file.path) == competingCreate)
        }
        #expect(try Data(contentsOf: file) == Data("xyz".utf8))
    }

    @Test func pinnedDescriptorAndParentRejectReplacedPaths() async throws {
        let file = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("first".utf8).write(to: file)
        let original = try DesktopFileReader(file.path)
        let stage = try DesktopStagedFile(file.path, create: false)
        try stage.handle.write(contentsOf: Data("agent".utf8))
        try Data("saved".utf8).write(to: file, options: .atomic)
        #expect(throws: DesktopFileError.changed) { try stage.publish(replacing: original, check: {}) }
        #expect(try Data(contentsOf: file) == Data("saved".utf8))

        let parent = root.appendingPathComponent("out")
        let renamed = root.appendingPathComponent("renamed")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        let destination = DesktopControlJSONValue.string(parent.appendingPathComponent("upload").path)
        let open = try await call("transfer_begin", ["direction": .string("upload"), "path": destination, "size": .number(3)])
        let id = try #require(open["transfer_id"])
        try await call("transfer_chunk", ["transfer_id": id, "offset": .number(0), "content_base64": .string("YWJj")])
        try FileManager.default.moveItem(at: parent, to: renamed)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        await #expect(throws: DesktopFileError.changed) {
            try await call("transfer_commit", ["transfer_id": id, "sha256": abcDigest])
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: renamed.path).isEmpty)
    }
}
