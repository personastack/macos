import AppKit
import PersonaStackCore
import WebKit

@MainActor
final class DesktopSkillsManager: NSObject, WKScriptMessageHandlerWithReply {
    static let shared = DesktopSkillsManager()
    private final class Page {
        let origin: URL
        var folders: [String: URL] = [:]
        var skills: [String: URL] = [:]
        var preview: DesktopSkillFiles.Preview?
        var cursor: String?
        var listingID = UUID()
        var listed = Set<URL>()
        var grant = Progress(totalUnitCount: 1)
        var generation = UUID() {
            didSet {
                grant.cancel()
                grant = Progress(totalUnitCount: 1)
                preview = nil
                cursor = nil
                listed.removeAll()
            }
        }
        init(_ origin: URL) { self.origin = origin }
    }
    private let pages = NSMapTable<WKWebView, Page>.weakToStrongObjects()
    private let files: DesktopSkillFiles
    private let pickFolder: @MainActor (String) async -> URL?
    init(files: DesktopSkillFiles = .init(), pickFolder: @escaping @MainActor (String) async -> URL? = DesktopSkillsManager.openFolderPanel) {
        self.files = files; self.pickFolder = pickFolder; super.init()
    }
    func register(_ view: WKWebView, appURL: URL) { invalidate(view); pages.setObject(Page(appURL), forKey: view) }
    func unregister(_ view: WKWebView) { invalidate(view); pages.removeObject(forKey: view) }
    func invalidate(_ view: WKWebView) {
        guard let page = pages.object(forKey: view) else { return }
        page.folders.removeAll(); page.skills.removeAll(); page.generation = UUID()
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard let view = message.webView, let page = pages.object(forKey: view), ChatWindowManager.trusted(message, base: page.origin),
              let body = message.body as? [String: Any] else { replyHandler(nil, LocalSessionError.invalidRequest.rawValue); return }
        Task {
            do { replyHandler(try await apply(body, page: page), nil) }
            catch { replyHandler(nil, Self.errorMessage(error)) }
        }
    }

    static func errorMessage(_ error: Error) -> String {
        if error as? LocalSessionError == .staleRequest {
            return "The folder or transfer changed. Review the latest files and try again."
        }
        return (error as? DesktopSkillTransferError)?.rawValue ?? (error as? LocalSessionError ?? .unsafeFiles).rawValue
    }

    func apply(_ body: [String: Any], view: WKWebView) async throws -> [String: Any] {
        guard let page = pages.object(forKey: view) else { throw LocalSessionError.invalidRequest }
        return try await apply(body, page: page)
    }

    private func apply(_ body: [String: Any], page: Page) async throws -> [String: Any] {
        let schemas: [String: Set<String>] = [
            "choose_folder": ["direction"], "list": body["cursor"] == nil ? ["folder_id"] : ["folder_id", "cursor"],
            "read": ["folder_id", "local_id"],
            "write": ["folder_id", "name", "files", "overwrite", "expected_digest"],
            "baseline": ["folder_id", "local_id", "workspace_id", "skill_id", "config_id", "revision", "config_version", "digest"]
        ]
        guard body["version"] as? String == "1", let action = body["action"] as? String, let extras = schemas[action],
              Set(body.keys) == extras.union(["version", "action"]) else { throw LocalSessionError.invalidRequest }
        if action == "choose_folder" { return try await chooseFolder(body, page: page) }
        guard let folderID = body["folder_id"] as? String, let folder = page.folders[folderID] else { throw LocalSessionError.invalidRequest }
        switch action {
        case "list":
            guard body["cursor"] == nil || body["cursor"] is String else { throw LocalSessionError.invalidRequest }
            return try await list(folder, page: page, cursor: body["cursor"] as? String)
        case "read":
            guard let id = body["local_id"] as? String, let directory = page.skills[id],
                  directory == folder || directory.deletingLastPathComponent() == folder else { throw LocalSessionError.invalidRequest }
            let generation = page.generation, origin = page.origin, files = self.files
            let skill = try await Task.detached { try files.read(directory, origin: origin) }.value
            guard page.generation == generation, page.skills[id] == directory else { throw LocalSessionError.staleRequest }
            return ["ok": true, "skills": [try Self.describe(skill, id: id, metadataOnly: false)]]
        case "write": return try await write(body, folder: folder, page: page)
        case "baseline": return try await baseline(body, folder: folder, page: page)
        default: throw LocalSessionError.invalidRequest
        }
    }

    private func chooseFolder(_ body: [String: Any], page: Page) async throws -> [String: Any] {
        guard let direction = body["direction"] as? String, ["upload", "download"].contains(direction) else { throw LocalSessionError.invalidRequest }
        let generation = page.generation
        let selected = await pickFolder(direction)
        guard page.generation == generation else { throw LocalSessionError.staleRequest }
        guard let selected else { return ["ok": false, "cancelled": true] }
        let folder = try DesktopSkillFiles.canonicalDirectory(selected)
        if let current = page.folders.first(where: { $0.value == folder }) {
            return ["ok": true, "folder_id": current.key, "display_path": selected.path]
        }
        page.folders.removeAll(); page.skills.removeAll(); page.generation = UUID()
        let id = UUID().uuidString; page.folders[id] = folder
        return ["ok": true, "folder_id": id, "display_path": selected.path]
    }

    private static func openFolderPanel(_ direction: String) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.message = direction == "upload" ? "Choose a skill folder or a folder containing skills." : "Choose where to download workspace skills."
        let response = await withCheckedContinuation { continuation in panel.begin { continuation.resume(returning: $0) } }
        return response == .OK ? panel.url : nil
    }

    private func list(_ folder: URL, page: Page, cursor: String?) async throws -> [String: Any] {
        let origin = page.origin, generation = page.generation, files = self.files
        let continuation: DesktopSkillFiles.Preview?
        if let cursor, !cursor.isEmpty {
            guard cursor == page.cursor, let preview = page.preview else { throw LocalSessionError.staleRequest }
            continuation = preview
        } else {
            continuation = nil
            page.listed.removeAll()
        }
        let request = UUID()
        page.listingID = request
        page.cursor = nil
        page.preview = nil
        let (listing, pending) = try await Task.detached {
            var preview = try continuation ?? files.beginPreview(folder)
            let listing = try files.nextPreview(&preview, origin: origin, paged: cursor != nil)
            return (listing, preview)
        }.value
        guard page.generation == generation, page.listingID == request else { throw LocalSessionError.staleRequest }
        page.listed.formUnion(listing.skills.map(\.directory))
        if pending.remaining {
            page.preview = pending
            page.cursor = UUID().uuidString
        } else {
            page.skills = page.skills.filter { page.listed.contains($0.value) }
        }
        let response = try listing.skills.map { skill -> [String: Any] in
            let id = skillHandle(skill.directory, page: page)
            return try Self.describe(skill, id: id, metadataOnly: cursor != nil)
        }
        var result: [String: Any] = ["ok": true, "skills": response, "errors": listing.errors.map { ["name": $0.name, "message": $0.message] }]
        if let cursor = page.cursor { result["next_cursor"] = cursor }
        return result
    }

    private static func describe(_ skill: DesktopLocalSkill, id: String, metadataOnly: Bool) throws -> [String: Any] {
        var value: [String: Any] = ["local_id": id, "name": skill.name, "digest": skill.digest]
        if !metadataOnly { value["files"] = skill.files.map { ["path": $0.relativePath, "content": $0.content] } }
        if let baseline = skill.baseline { value["baseline"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(baseline)) }
        return value
    }

    private func write(_ body: [String: Any], folder: URL, page: Page) async throws -> [String: Any] {
        guard let name = body["name"] as? String, DesktopSkillFiles.safeName(name),
              let digest = body["expected_digest"] as? String, digest.utf8.count <= 128,
              let overwrite = body["overwrite"] as? NSNumber, CFGetTypeID(overwrite) == CFBooleanGetTypeID(),
              let rawFiles = body["files"] as? [Any], rawFiles.count <= 128 else { throw LocalSessionError.invalidRequest }
        var remaining = 512 * 1024
        let artifacts = try rawFiles.map { raw -> LocalSessionSkillFile in
            guard let file = raw as? [String: String], file.count == 2, let path = file["path"], path.utf8.count <= 1024,
                  let content = file["content"], content.utf8.count <= remaining else { throw LocalSessionError.invalidRequest }
            remaining -= content.utf8.count
            return LocalSessionSkillFile(relativePath: path, content: content)
        }
        let files = self.files, origin = page.origin, generation = page.generation, grant = page.grant
        let replace = overwrite.boolValue
        let skill = try await Task.detached {
            try files.write(root: folder, name: name, files: artifacts, expectedDigest: digest, overwrite: replace, origin: origin) {
                guard !grant.isCancelled else { throw LocalSessionError.staleRequest }
            }
        }.value
        guard page.generation == generation else { throw LocalSessionError.staleRequest }
        let id = skillHandle(skill.directory, page: page)
        return ["ok": true, "local_id": id, "digest": skill.digest]
    }

    private func skillHandle(_ directory: URL, page: Page) -> String {
        if let existing = page.skills.first(where: { $0.value == directory }) { return existing.key }
        let id = UUID().uuidString; page.skills[id] = directory
        return id
    }

    private func baseline(_ body: [String: Any], folder: URL, page: Page) async throws -> [String: Any] {
        guard let localID = body["local_id"] as? String, let directory = page.skills[localID], directory == folder || directory.deletingLastPathComponent() == folder else { throw LocalSessionError.invalidRequest }
        let baseline = try JSONDecoder().decode(DesktopSkillBaseline.self, from: JSONSerialization.data(withJSONObject: body))
        let files = self.files, origin = page.origin, grant = page.grant
        try await Task.detached {
            try files.saveBaseline(baseline, directory: directory, origin: origin) {
                guard !grant.isCancelled else { throw LocalSessionError.staleRequest }
            }
        }.value
        guard !grant.isCancelled else { throw LocalSessionError.staleRequest }
        return ["ok": true]
    }
}
