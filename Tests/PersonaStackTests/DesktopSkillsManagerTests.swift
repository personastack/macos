import AppKit
import Foundation
import Testing
import WebKit
@testable import PersonaStack
@testable import PersonaStackCore

@MainActor
struct DesktopSkillsManagerTests {
    private let origin = URL(string: "https://my.personastack.ai")!
    private let workspace = "ws_11111111111111111111111111111111"
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("skill-manager-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }
    private func request(_ action: String, _ fields: [String: Any] = [:]) -> [String: Any] {
        fields.merging(["version": "1", "action": action]) { _, new in new }
    }
    private func skills(_ manager: DesktopSkillsManager, view: WKWebView, folder: String) async throws -> [[String: Any]] {
        try #require(try await manager.apply(request("list", ["folder_id": folder]), view: view)["skills"] as? [[String: Any]])
    }
    private func save(_ baseline: DesktopSkillBaseline, localID: String, folder: String, manager: DesktopSkillsManager, view: WKWebView) async throws {
        var body = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(baseline)) as? [String: Any])
        body["local_id"] = localID; body["folder_id"] = folder
        #expect(try await manager.apply(request("baseline", body), view: view)["ok"] as? Bool == true)
    }

    @Test func previewRefreshMultiUploadReadbackAndFailedRetryUseRealManagerHandles() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        for name in ["alpha", "beta", "gamma"] {
            _ = try files.write(root: root, name: name, files: [.init(relativePath: "SKILL.md", content: "Skill \(name)"), .init(relativePath: "asset.txt", content: "Asset \(name)")], expectedDigest: "", overwrite: false, origin: origin)
        }
        let manager = DesktopSkillsManager(files: files, pickFolder: { _ in root })
        let view = WKWebView(); manager.register(view, appURL: origin)
        let folder = try #require(try await manager.apply(request("choose_folder", ["direction": "upload"]), view: view)["folder_id"] as? String)
        let preview = try await skills(manager, view: view, folder: folder)
        var uploaded: [String: DesktopSkillBaseline] = [:]
        var attempts: [String: Int] = [:]
        var finished = Set<String>()
        // The hosted controller refreshes before each upload. One API failure is retried.
        for pass in 0..<2 {
            for item in preview {
                let id = try #require(item["local_id"] as? String)
                guard !finished.contains(id) else { continue }
                let refreshed = try await skills(manager, view: view, folder: folder)
                let current = try #require(refreshed.first { $0["local_id"] as? String == id })
                #expect(current["digest"] as? String == item["digest"] as? String)
                let name = try #require(current["name"] as? String)
                attempts[name, default: 0] += 1
                if pass == 0 && name == "beta" { continue }
                // Strict fake API commits and returns separate catalog/configuration identities.
                let digest = try #require(current["digest"] as? String)
                #expect(uploaded[name] == nil)
                uploaded[name] = DesktopSkillBaseline(workspaceID: workspace, skillID: "catalog-\(name)", configID: "config-\(name)", revision: 3, configVersion: 4, digest: digest)
                let readback = try #require(uploaded[name])
                try await save(readback, localID: id, folder: folder, manager: manager, view: view)
                finished.insert(id)
            }
        }
        #expect(finished.count == 3)
        #expect(attempts == ["alpha": 1, "beta": 2, "gamma": 1])
        let readback = try await skills(manager, view: view, folder: folder)
        for item in readback {
            let name = try #require(item["name"] as? String)
            let encoded = try JSONSerialization.data(withJSONObject: try #require(item["baseline"] as? [String: Any]))
            #expect(try JSONDecoder().decode(DesktopSkillBaseline.self, from: encoded) == uploaded[name])
            #expect(preview.contains { $0["local_id"] as? String == item["local_id"] as? String })
        }
    }

    @Test func vanishedSkillsFolderChangesAndNavigationInvalidateOldHandles() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        let local = try files.write(root: root, name: "review", files: [.init(relativePath: "SKILL.md", content: "Review")], expectedDigest: "", overwrite: false, origin: origin)
        var selected = root
        let manager = DesktopSkillsManager(files: files, pickFolder: { _ in selected })
        let view = WKWebView(); manager.register(view, appURL: origin)
        let folder = try #require(try await manager.apply(request("choose_folder", ["direction": "upload"]), view: view)["folder_id"] as? String)
        let initial = try await skills(manager, view: view, folder: folder)
        let id = try #require(initial.first?["local_id"] as? String)
        let baseline = DesktopSkillBaseline(workspaceID: workspace, skillID: "catalog", configID: "config", revision: 1, configVersion: 1, digest: local.digest)
        try FileManager.default.moveItem(at: local.directory.appendingPathComponent("SKILL.md"), to: local.directory.appendingPathComponent("removed.txt"))
        #expect(try await skills(manager, view: view, folder: folder).isEmpty)
        await #expect(throws: LocalSessionError.invalidRequest) { try await save(baseline, localID: id, folder: folder, manager: manager, view: view) }
        try FileManager.default.moveItem(at: local.directory.appendingPathComponent("removed.txt"), to: local.directory.appendingPathComponent("SKILL.md"))
        let restored = try await skills(manager, view: view, folder: folder)
        let restoredID = try #require(restored.first?["local_id"] as? String)
        #expect(restoredID != id)
        selected = local.directory
        let changed = try #require(try await manager.apply(request("choose_folder", ["direction": "upload"]), view: view)["folder_id"] as? String)
        #expect(changed != folder)
        await #expect(throws: LocalSessionError.invalidRequest) { _ = try await skills(manager, view: view, folder: folder) }
        await #expect(throws: LocalSessionError.invalidRequest) { try await save(baseline, localID: restoredID, folder: changed, manager: manager, view: view) }
        let current = try await skills(manager, view: view, folder: changed)
        let currentID = try #require(current.first?["local_id"] as? String)
        manager.invalidate(view)
        await #expect(throws: LocalSessionError.invalidRequest) { try await save(baseline, localID: currentID, folder: changed, manager: manager, view: view) }
    }

    @Test func writeAndRefreshRetainSameHandleAndBaselineRejectsChangedContent() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        let manager = DesktopSkillsManager(files: files, pickFolder: { _ in root })
        let view = WKWebView(); manager.register(view, appURL: origin)
        let folder = try #require(try await manager.apply(request("choose_folder", ["direction": "download"]), view: view)["folder_id"] as? String)
        let written = try await manager.apply(request("write", ["folder_id": folder, "name": "review", "files": [["path": "SKILL.md", "content": "Review"]], "expected_digest": "", "overwrite": false]), view: view)
        let id = try #require(written["local_id"] as? String)
        let digest = try #require(written["digest"] as? String)
        #expect(try await skills(manager, view: view, folder: folder).first?["local_id"] as? String == id)
        let baseline = DesktopSkillBaseline(workspaceID: workspace, skillID: "catalog", configID: "config", revision: 1, configVersion: 1, digest: digest)
        try Data("Local change".utf8).write(to: root.appendingPathComponent("review/SKILL.md"))
        await #expect(throws: LocalSessionError.staleRequest) { try await save(baseline, localID: id, folder: folder, manager: manager, view: view) }
        #expect(try files.read(root.appendingPathComponent("review"), origin: origin).baseline == nil)
    }

    @Test(arguments: [true, false])
    func downloadReplacesDirectRootOrCollectionChildWithinPickerCapability(directRoot: Bool) async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        let original = try files.write(root: root, name: "review", files: [.init(relativePath: "SKILL.md", content: "Review"), .init(relativePath: "note.txt", content: "Keep")], expectedDigest: "", overwrite: false, origin: origin)
        let neighbor = try files.write(root: root, name: "neighbor", files: [.init(relativePath: "SKILL.md", content: "Neighbor")], expectedDigest: "", overwrite: false, origin: origin)
        let selected = directRoot ? original.directory : root
        let manager = DesktopSkillsManager(files: files, pickFolder: { _ in selected })
        let view = WKWebView(); manager.register(view, appURL: origin)
        let folder = try #require(try await manager.apply(request("choose_folder", ["direction": "download"]), view: view)["folder_id"] as? String)
        let listed = try await skills(manager, view: view, folder: folder)
        let preview = try #require(listed.first { $0["name"] as? String == "review" })
        let id = try #require(preview["local_id"] as? String)
        let initialDigest = try #require(preview["digest"] as? String)
        var write = request("write", ["folder_id": folder, "name": "review", "files": [["path": "SKILL.md", "content": "Updated"]], "expected_digest": "stale", "overwrite": true])
        await #expect(throws: LocalSessionError.staleRequest) { _ = try await manager.apply(write, view: view) }
        #expect(try files.read(original.directory, origin: origin).digest == initialDigest)
        write["expected_digest"] = initialDigest
        let result = try await manager.apply(write, view: view)
        #expect(result["local_id"] as? String == id)
        let refreshed = try await skills(manager, view: view, folder: folder)
        let updated = try #require(refreshed.first { $0["local_id"] as? String == id })
        let digest = try #require(updated["digest"] as? String)
        #expect(digest == result["digest"] as? String)
        let current = try files.read(original.directory, origin: origin)
        #expect(current.files == [.init(relativePath: "SKILL.md", content: "Updated"), .init(relativePath: "note.txt", content: "Keep")])
        let baseline = DesktopSkillBaseline(workspaceID: workspace, skillID: "catalog", configID: "config", revision: 2, configVersion: 2, digest: digest)
        try await save(baseline, localID: id, folder: folder, manager: manager, view: view)
        #expect(try files.read(original.directory, origin: origin).baseline == baseline)
        await #expect(throws: LocalSessionError.staleRequest) { _ = try await manager.apply(write, view: view) }
        if directRoot {
            write["name"] = "neighbor"; write["expected_digest"] = neighbor.digest
            await #expect(throws: DesktopSkillTransferError.collectionFolderRequired) { _ = try await manager.apply(write, view: view) }
            #expect(DesktopSkillsManager.errorMessage(DesktopSkillTransferError.collectionFolderRequired) == "Choose a folder containing skills to download a copy or a skill with a different name.")
            #expect(!FileManager.default.fileExists(atPath: original.directory.appendingPathComponent("neighbor").path))
        }
        #expect(!FileManager.default.fileExists(atPath: original.directory.appendingPathComponent("review").path))
        #expect(try files.read(neighbor.directory, origin: origin).files == neighbor.files)
        #expect(try files.read(original.directory, origin: origin).digest == digest)
    }
}

extension DesktopSkillsManagerTests {
    @Test func pagedPreviewLoadsContentsOnlyForSelectedHandles() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        for name in ["a", "b", "c", "d", "e"] {
            _ = try files.write(root: root, name: name, files: [.init(relativePath: "SKILL.md", content: "Hello")],
                                expectedDigest: "", overwrite: false, origin: origin)
        }
        let manager = DesktopSkillsManager(files: files, pickFolder: { _ in root })
        let view = WKWebView()
        manager.register(view, appURL: origin)
        let picker = try await manager.apply(request("choose_folder", ["direction": "upload"]), view: view)
        let folder = try #require(picker["folder_id"] as? String)
        let first = try await manager.apply(request("list", ["folder_id": folder, "cursor": ""]), view: view)
        let rows = try #require(first["skills"] as? [[String: Any]])
        #expect(rows.count == 4 && rows.allSatisfy { $0["files"] == nil })
        let id = try #require(rows.first?["local_id"] as? String)
        let cursor = try #require(first["next_cursor"] as? String)
        let next = request("list", ["folder_id": folder, "cursor": cursor])
        let last = try await manager.apply(next, view: view)
        #expect((last["skills"] as? [[String: Any]])?.count == 1 && last["next_cursor"] == nil)
        do {
            _ = try await manager.apply(next, view: view)
            Issue.record("Consumed cursors must be rejected")
        } catch LocalSessionError.staleRequest {}
        let selected = try await manager.apply(request("read", ["folder_id": folder, "local_id": id]), view: view)
        let record = try #require((selected["skills"] as? [[String: Any]])?.first)
        #expect((record["files"] as? [[String: String]])?.first?["content"] == "Hello")
    }
}
