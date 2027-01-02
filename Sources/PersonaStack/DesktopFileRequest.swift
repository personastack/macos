import Foundation
import PersonaStackCore

/// Only the gateway executor establishes lease authority. The token, when
/// present, has already been checked before dispatch to the filesystem.
enum DesktopFileRequest {
    static let chunk = 256 * 1024
    static let transferLimit = 40 * 1024 * 1024
    enum Source { case path(String), handle(UUID) }
    enum Range { case bytes(Int), lines(Int, Int) }
    enum Mode: String { case create, append, replace }
    enum Direction: String { case upload, download }
    struct Query: Equatable {
        let root: String
        let name: String?
        let glob: String?
        let text: String?
    }

    case stat(String)
    case list(String, Int, Int)
    case search(Query, Int, UUID?)
    case open(String)
    case read(Source, Range, Int)
    case close(UUID)
    case write(String, Mode, Data, Int?, String?)
    case patch(String, String, String, String)
    case mkdir(String)
    case remove(String)
    case move(String, String)
    case copy(String, String)
    case upload(String, Int, String)
    case download(String)
    case send(UUID, Int, Data)
    case receive(UUID, Int, Int)
    case commit(UUID, String?)
    case abort(UUID)
    case status(UUID)

    var canStartLease: Bool {
        switch self {
        case .read(.handle, _, _), .close, .search(_, _, .some), .send, .receive, .commit, .abort, .status: false
        default: true
        }
    }

    init(_ raw: DesktopControlJSONValue?) throws {
        guard case .object(var fields) = raw else { throw DesktopFileError.invalid }
        fields.removeValue(forKey: "control_token")
        var input = FileFields(fields: fields)
        self = try input.parse()
        guard input.fields.isEmpty else { throw DesktopFileError.invalid }
    }
}

private struct FileFields {
    typealias Request = DesktopFileRequest
    var fields: [String: DesktopControlJSONValue]

    mutating func parse() throws -> Request {
        switch try text("action") {
        case "stat": return try .stat(path())
        case "list": return try .list(path(), number("offset", 0...100_000, default: 0), limit())
        case "search": return try search()
        case "open": return try .open(path())
        case "read": return try read()
        case "close": return try .close(id("handle"))
        case "write": return try write()
        case "patch": return try .patch(path(), text("expected"), text("replacement", empty: true), text("expected_revision"))
        case "mkdir": return try .mkdir(path())
        case "remove": return try .remove(path())
        case "move": return try .move(path("source"), path("destination"))
        case "copy": return try .copy(path("source"), path("destination"))
        case "transfer_begin": return try begin()
        case "transfer_chunk": return try transferChunk()
        case "transfer_commit": return try .commit(id("transfer_id"), digest())
        case "transfer_abort": return try .abort(id("transfer_id"))
        case "transfer_status": return try .status(id("transfer_id"))
        default: throw DesktopFileError.invalid
        }
    }

    private mutating func search() throws -> Request {
        let query = try Request.Query(root: path("root"), name: optional("name_contains"),
                                      glob: optional("name_glob"), text: optional("content_contains"))
        guard query.name != nil || query.glob != nil || query.text != nil else { throw DesktopFileError.invalid }
        return try .search(query, limit(), fields["continuation"] != nil ? id("continuation") : nil)
    }

    private mutating func read() throws -> Request {
        let source: Request.Source = fields["path"] != nil ? .path(try path()) : .handle(try id("handle"))
        let range: Request.Range
        if fields["offset"] != nil {
            range = .bytes(try number("offset"))
        } else {
            range = try .lines(number("start_line", 1...Int(Int32.max)), number("line_count", 1...10_000))
        }
        return try .read(source, range, number("length", 1...Request.chunk, default: Request.chunk))
    }

    private mutating func write() throws -> Request {
        guard let mode = Request.Mode(rawValue: try text("mode")) else { throw DesktopFileError.invalid }
        let revision = mode == .create ? nil : try text("expected_revision")
        let offset = mode == .replace && fields["offset"] != nil ? try number("offset") : nil
        return try .write(path(), mode, bytes(), offset, revision)
    }

    private mutating func begin() throws -> Request {
        switch try text("direction") {
        case "download": return try .download(path())
        case "upload":
            return try .upload(path(), number("size", 1...Request.transferLimit), digest() ?? "")
        default: throw DesktopFileError.invalid
        }
    }

    private mutating func digest() throws -> String? {
        guard fields["sha256"] != nil else { return nil }
        let hash = try text("sha256")
        guard hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw DesktopFileError.invalid }
        return hash
    }

    private mutating func transferChunk() throws -> Request {
        let transfer = try id("transfer_id")
        let offset = try number("offset", 0...Request.transferLimit)
        if fields["length"] != nil { return try .receive(transfer, offset, number("length", 1...Request.chunk)) }
        let content = try bytes()
        guard !content.isEmpty else { throw DesktopFileError.invalid }
        return .send(transfer, offset, content)
    }

    private mutating func limit() throws -> Int { try number("limit", 1...500, default: 100) }

    private mutating func number(_ key: String, _ range: ClosedRange<Int> = 0...9_007_199_254_740_991,
                                 default fallback: Int? = nil) throws -> Int {
        if fields[key] == nil, let fallback { return fallback }
        guard case .number(let value) = fields.removeValue(forKey: key),
              let integer = Int(exactly: value), range.contains(integer) else { throw DesktopFileError.invalid }
        return integer
    }

    private mutating func text(_ key: String, empty: Bool = false) throws -> String {
        guard case .string(let value) = fields.removeValue(forKey: key), !value.utf8.contains(0),
              empty || !value.isEmpty else { throw DesktopFileError.invalid }
        return value
    }

    private mutating func optional(_ key: String) throws -> String? {
        guard fields[key] != nil else { return nil }
        let value = try text(key, empty: true)
        guard value.utf8.count <= 4096 else { throw DesktopFileError.invalid }
        return value.isEmpty ? nil : value
    }

    private mutating func id(_ key: String) throws -> UUID {
        guard let id = UUID(uuidString: try text(key)) else { throw DesktopFileError.invalid }
        return id
    }

    private mutating func path(_ key: String = "path") throws -> String {
        let value = try text(key)
        guard value.hasPrefix("/"), value.utf8.count <= 4096,
              !value.split(separator: "/").contains(where: {
                  $0 == "." || $0 == ".." || DesktopFilePath.isStagingName(String($0))
              })
        else { throw DesktopFileError.invalid }
        return value
    }

    private mutating func bytes() throws -> Data {
        let encoded = try text("content_base64", empty: true)
        guard let data = Data(base64Encoded: encoded), data.count <= Request.chunk else { throw DesktopFileError.invalid }
        return data
    }
}
