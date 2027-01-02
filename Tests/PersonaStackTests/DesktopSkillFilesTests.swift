import Foundation
import Testing
@testable import PersonaStackCore

struct DesktopSkillFilesTests {
    private let origin = URL(string: "https://my.personastack.ai")!
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("skill-transfer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }
    private var artifacts: [LocalSessionSkillFile] {
        [.init(relativePath: "SKILL.md", content: "---\nname: review\ndescription: Review code.\n---\nReview it.\n"), .init(relativePath: "references/checklist.md", content: "Keep original bytes.\r\n")]
    }

    @Test func roundTripAndBaselineKeepWorkspaceAndRevisionIdentity() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        let downloaded = try files.write(root: root, name: "review", files: artifacts, expectedDigest: "", overwrite: false, origin: origin)
        #expect(downloaded.files == artifacts)
        let baseline = DesktopSkillBaseline(workspaceID: "ws_11111111111111111111111111111111", skillID: "catalog-skill", configID: "config-skill", revision: 3, configVersion: 4, digest: downloaded.digest)
        try files.saveBaseline(baseline, directory: downloaded.directory, origin: origin)
        let uploaded = try #require(files.list(root, origin: origin).first)
        #expect(uploaded.baseline == baseline)
        #expect(uploaded.files == artifacts)
        #expect(try files.read(uploaded.directory, origin: URL(string: "https://other.example")!).baseline == nil)
    }

    @Test func conflictRequiresCurrentDigestAndExplicitOverwrite() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        let first = try files.write(root: root, name: "review", files: artifacts, expectedDigest: "", overwrite: false, origin: origin)
        try Data("Local edits".utf8).write(to: first.directory.appendingPathComponent("references/checklist.md"))
        #expect(throws: LocalSessionError.staleRequest) { try files.write(root: root, name: "review", files: artifacts, expectedDigest: first.digest, overwrite: true, origin: origin) }
        let changed = try files.read(first.directory, origin: origin)
        #expect(throws: LocalSessionError.unsafeFiles) { try files.write(root: root, name: "review", files: artifacts, expectedDigest: changed.digest, overwrite: false, origin: origin) }
        #expect(try files.read(first.directory, origin: origin).digest == changed.digest)
        let replaced = try files.write(root: root, name: "review", files: artifacts, expectedDigest: changed.digest, overwrite: true, origin: origin)
        #expect(replaced.digest == first.digest)
    }

    @Test(arguments: [true, false])
    func replacementTargetsSelectedSkillOrCollectionChildWithoutNestedArtifacts(directRoot: Bool) throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        let original = try files.write(root: root, name: "review", files: artifacts, expectedDigest: "", overwrite: false, origin: origin)
        let selected = directRoot ? original.directory : root
        let incoming = [LocalSessionSkillFile(relativePath: "SKILL.md", content: "Updated skill")]
        #expect(throws: LocalSessionError.staleRequest) {
            try files.write(root: selected, name: "review", files: incoming, expectedDigest: "stale", overwrite: true, origin: origin)
        }
        #expect(throws: LocalSessionError.unsafeFiles) {
            try files.write(root: selected, name: "review", files: incoming, expectedDigest: original.digest, overwrite: false, origin: origin)
        }
        #expect(try files.read(original.directory, origin: origin).files == original.files)
        let result = try files.write(root: selected, name: "review", files: incoming, expectedDigest: original.digest, overwrite: true, origin: origin)
        #expect(result.directory == original.directory)
        #expect(result.files.contains(incoming[0]))
        #expect(result.files.contains(artifacts[1]))
        #expect(!FileManager.default.fileExists(atPath: original.directory.appendingPathComponent("review").path))
        #expect(throws: LocalSessionError.staleRequest) {
            try files.write(root: selected, name: "review", files: artifacts, expectedDigest: original.digest, overwrite: true, origin: origin)
        }
        #expect(try files.read(original.directory, origin: origin).digest == result.digest)
    }

    @Test func directSkillCapabilityRejectsOtherNamesWithoutChangingSiblings() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        let original = try files.write(root: root, name: "review", files: artifacts, expectedDigest: "", overwrite: false, origin: origin)
        let sibling = try files.write(root: root, name: "neighbor", files: artifacts, expectedDigest: "", overwrite: false, origin: origin)
        for name in ["review-copy", "neighbor"] {
            #expect(throws: DesktopSkillTransferError.collectionFolderRequired) {
                try files.write(root: original.directory, name: name, files: [.init(relativePath: "SKILL.md", content: "Forbidden")], expectedDigest: "", overwrite: true, origin: origin)
            }
            #expect(!FileManager.default.fileExists(atPath: original.directory.appendingPathComponent(name).path))
        }
        #expect(try files.read(original.directory, origin: origin).files == original.files)
        #expect(try files.read(sibling.directory, origin: origin).files == sibling.files)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("review-copy").path))
        // Granting the collection explicitly permits creating the copy under that root.
        let copy = try files.write(root: root, name: "review-copy", files: artifacts, expectedDigest: "", overwrite: false, origin: origin)
        #expect(copy.directory.deletingLastPathComponent() == (try DesktopSkillFiles.canonicalDirectory(root)))
    }

    @Test func downloadPreservesUnrelatedDestinationFiles() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        let first = try files.write(root: root, name: "review", files: artifacts, expectedDigest: "", overwrite: false, origin: origin)
        try Data("User note".utf8).write(to: first.directory.appendingPathComponent("note.txt"))
        let current = try files.read(first.directory, origin: origin)
        let written = try files.write(root: root, name: "review", files: artifacts, expectedDigest: current.digest, overwrite: true, origin: origin)
        #expect(written.files.contains(.init(relativePath: "note.txt", content: "User note")))
        #expect(written.digest != first.digest)
    }

    @Test(arguments: ["bytes", "count", "collision"])
    func plannedMergeIsRejectedBeforeChangingAnyDestinationBytes(limit: String) throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        let retained: [LocalSessionSkillFile]
        let incoming: [LocalSessionSkillFile]
        switch limit {
        case "bytes":
            retained = [.init(relativePath: "retained.txt", content: String(repeating: "a", count: 300 * 1024))]
            incoming = [.init(relativePath: "SKILL.md", content: "Changed skill"), .init(relativePath: "incoming.txt", content: String(repeating: "b", count: 300 * 1024))]
        case "count":
            retained = (0..<126).map { .init(relativePath: "retained-\($0).txt", content: "Keep \($0)") }
            incoming = [.init(relativePath: "SKILL.md", content: "Changed skill"), .init(relativePath: "incoming-one.txt", content: "New"), .init(relativePath: "incoming-two.txt", content: "New")]
        default:
            retained = [.init(relativePath: "note.txt", content: "Keep")]
            incoming = [.init(relativePath: "SKILL.md", content: "Changed skill"), .init(relativePath: "note.txt/child.txt", content: "New")]
        }
        let original = [.init(relativePath: "SKILL.md", content: "Original skill")] + retained
        let first = try files.write(root: root, name: "review", files: original, expectedDigest: "", overwrite: false, origin: origin)
        let before = try Dictionary(uniqueKeysWithValues: first.files.map { ($0.relativePath, try Data(contentsOf: first.directory.appendingPathComponent($0.relativePath))) })
        #expect(throws: LocalSessionError.invalidBundle) {
            try files.write(root: root, name: "review", files: incoming, expectedDigest: first.digest, overwrite: true, origin: origin)
        }
        let after = try files.read(first.directory, origin: origin)
        #expect(after.digest == first.digest)
        #expect(after.files == first.files)
        for (path, bytes) in before { #expect(try Data(contentsOf: first.directory.appendingPathComponent(path)) == bytes) }
    }

    @Test func rejectsSymlinksTraversalBinaryAndOversizeBeforeMutation() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        for name in ["../bad", "/bad", ".hidden", "a/b"] {
            #expect(throws: LocalSessionError.invalidRequest) { try files.write(root: root, name: name, files: artifacts, expectedDigest: "", overwrite: false, origin: origin) }
        }
        let invalid = artifacts + [.init(relativePath: "../outside", content: "No")]
        #expect(throws: LocalSessionError.invalidBundle) { try files.write(root: root, name: "bad", files: invalid, expectedDigest: "", overwrite: false, origin: origin) }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("bad").path))
        let skill = try files.write(root: root, name: "review", files: artifacts, expectedDigest: "", overwrite: false, origin: origin)
        let link = skill.directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        #expect(throws: LocalSessionError.unsafeFiles) { try files.read(skill.directory, origin: origin) }
        try FileManager.default.removeItem(at: link)
        let binary = skill.directory.appendingPathComponent("binary")
        try Data([0xff, 0xfe]).write(to: binary)
        #expect(throws: LocalSessionError.unsafeFiles) { try files.read(skill.directory, origin: origin) }
        try FileManager.default.removeItem(at: binary)
        let large = artifacts + [.init(relativePath: "large", content: String(repeating: "a", count: 512 * 1024))]
        #expect(throws: LocalSessionError.invalidBundle) { try files.write(root: root, name: "oversize", files: large, expectedDigest: "", overwrite: false, origin: origin) }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("oversize").path))
    }

    @Test func baselineCannotHideLaterLocalChanges() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        let first = try files.write(root: root, name: "review", files: artifacts, expectedDigest: "", overwrite: false, origin: origin)
        try Data("Changed".utf8).write(to: first.directory.appendingPathComponent("SKILL.md"))
        #expect(throws: LocalSessionError.staleRequest) {
            try files.saveBaseline(.init(workspaceID: "ws_11111111111111111111111111111111", skillID: "skill", configID: "config", revision: 1, configVersion: 1, digest: first.digest), directory: first.directory, origin: origin)
        }
    }
    @Test func unsupportedNeighborIsVisibleWithoutBlockingAValidSkill() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        _ = try files.write(root: root, name: "review", files: artifacts, expectedDigest: "", overwrite: false, origin: origin)
        let bad = root.appendingPathComponent("unsupported")
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: false)
        try Data("Skill".utf8).write(to: bad.appendingPathComponent("SKILL.md"))
        try Data([0xff]).write(to: bad.appendingPathComponent("binary"))
        let listing = try files.previewList(root, origin: origin)
        #expect(listing.skills.map(\.name) == ["review"])
        #expect(listing.errors.map(\.name) == ["unsupported"])
        #expect(throws: LocalSessionError.unsafeFiles) { try files.list(root, origin: origin) }
    }

}

extension DesktopSkillFilesTests {
    @Test(arguments: [false, true])
    func concurrentDownloadCommitsOnlyOneRevision(replacing: Bool) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let live = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("live"))
        let origin = self.origin
        let digest = replacing ? try live.write(root: root, name: "review", files: artifacts,
            expectedDigest: "", overwrite: false, origin: origin).digest : ""
        let destination = root.appendingPathComponent("review")
        let selected = replacing ? destination : root
        let (stages, staged) = AsyncStream<Void>.makeStream()
        let resume = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { staged.finish() }
            var firstCheck = true
            do {
                _ = try live.write(root: root, name: "review", files: [.init(relativePath: "SKILL.md", content: "Live")],
                                   expectedDigest: digest, overwrite: replacing, origin: origin) {
                    if firstCheck { firstCheck = false; return }
                    staged.yield(())
                    guard resume.wait(timeout: .now() + 20) == .success else { throw LocalSessionError.staleRequest }
                }
            } catch { Issue.record(error) }
        }
        // A second process bypasses the in-process transfer queue. Pause the first
        // writer at the final grant check so both writes use the original digest.
        var competed = false
        for await _ in stages {
            competed = true
            await #expect(processExitsWith: .success) {
                [root = root as URL, selected = selected as URL, digest = digest as String, replacing, origin = origin as URL] in
                let dev = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("dev"))
                do {
                    _ = try dev.write(root: selected, name: "review", files: [.init(relativePath: "SKILL.md", content: "Dev")],
                                      expectedDigest: digest, overwrite: replacing, origin: origin)
                    throw LocalSessionError.unsafeFiles
                } catch LocalSessionError.staleRequest {}
            }
            resume.signal()
        }
        try #require(competed)
        let committed = try live.read(destination, origin: origin)
        #expect(committed.files.contains(.init(relativePath: "SKILL.md", content: "Live")))
        if replacing { #expect(committed.files.contains(artifacts[1])) }
        let dev = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("dev"))
        #expect(throws: LocalSessionError.staleRequest) {
            try dev.write(root: selected, name: "review", files: artifacts, expectedDigest: digest, overwrite: replacing, origin: origin)
        }
        #expect(try live.read(destination, origin: origin).digest == committed.digest)
    }

    @Test func competingBuildChecksLockAcrossCreateSwapAndBaseline() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let dev = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("dev"))
        let live = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("live"))
        let folder = root.appendingPathComponent("review")
        withExtendedLifetime(try #require(DesktopMutationLock(destination: folder))) { () -> Void in
            #expect(throws: LocalSessionError.staleRequest) {
                try dev.write(root: root, name: "review", files: artifacts, expectedDigest: "", overwrite: false, origin: origin)
            }
        }
        let first = try live.write(root: root, name: "review", files: artifacts, expectedDigest: "", overwrite: false, origin: origin)
        let baseline = DesktopSkillBaseline(workspaceID: "ws_11111111111111111111111111111111", skillID: "catalog",
            configID: "config", revision: 1, configVersion: 1, digest: first.digest)
        withExtendedLifetime(try #require(DesktopMutationLock(destination: folder))) { () -> Void in
            #expect(throws: LocalSessionError.staleRequest) {
                try dev.write(root: first.directory, name: "review", files: artifacts, expectedDigest: first.digest, overwrite: true, origin: origin)
            }
            #expect(throws: LocalSessionError.staleRequest) {
                try dev.saveBaseline(baseline, directory: first.directory, origin: origin)
            }
        }
        try live.saveBaseline(baseline, directory: first.directory, origin: origin)
        #expect(try live.read(first.directory, origin: origin).baseline == baseline)
        #expect(try dev.read(first.directory, origin: origin).baseline == nil)
    }

    @Test func cancellationBeforeExchangePreservesTheCompleteOriginal() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        let original = try files.write(root: root, name: "review", files: artifacts, expectedDigest: "", overwrite: false, origin: origin)
        var checks = 0
        #expect(throws: LocalSessionError.staleRequest) {
            try files.write(root: root, name: "review", files: [.init(relativePath: "SKILL.md", content: "Changed")],
                            expectedDigest: original.digest, overwrite: true, origin: origin) {
                checks += 1
                if checks == 2 { throw LocalSessionError.staleRequest }
            }
        }
        #expect(checks == 2)
        #expect(try files.read(original.directory, origin: origin).files == original.files)
    }

    @Test func simultaneousDirectAndCollectionWritesOnlyCommitOneRevision() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = self.origin
        let files = DesktopSkillFiles(metadataRoot: root.appendingPathComponent("metadata"))
        let original = try files.write(root: root, name: "review", files: artifacts, expectedDigest: "", overwrite: false, origin: origin)
        let committed = try await withThrowingTaskGroup(of: Bool.self) { group in
            for (index, folder) in [root, original.directory].enumerated() {
                group.addTask {
                    do {
                        _ = try files.write(root: folder, name: "review", files: [.init(relativePath: "SKILL.md", content: String(index))],
                                            expectedDigest: original.digest, overwrite: true, origin: origin)
                        return true
                    } catch LocalSessionError.staleRequest { return false }
                }
            }
            var count = 0
            for try await success in group where success { count += 1 }
            return count
        }
        #expect(committed == 1)
    }
}
