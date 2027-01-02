import Darwin
import Foundation
import PersonaStackCore

enum DesktopFileError: Error {
    case invalid, denied, missing, expired, range, limit, changed, operation, unknown

    var code: String {
        switch self {
        case .invalid: "invalid_arguments"
        case .denied: "desktop_file_permission_denied"
        case .missing: "desktop_file_handle_expired"
        case .expired: "desktop_file_search_continuation_expired"
        case .range: "desktop_file_range_invalid"
        case .limit: "desktop_file_handle_limit"
        case .changed: "desktop_file_changed"
        case .operation: "desktop_file_operation_failed"
        case .unknown: "outcome_unknown"
        }
    }

    var message: String {
        switch self {
        case .invalid: "Check the file arguments and use an absolute path on the Mac."
        case .denied: "macOS denied the file operation. Choose a location your account can access."
        case .missing: "The file handle or transfer expired. Check the file before starting again."
        case .expired: "This search expired. Start the search again."
        case .range: "Check the file offset, byte count and requested lines."
        case .limit: "The open file or transfer limit was reached. Close a handle before trying again."
        case .changed: "File revision or expected content does not match. Check the latest file before editing."
        case .operation: "Check the file type, path, destination and size limits. Use a direct path without symbolic links."
        case .unknown: "The file may have changed. Inspect the destination before repeating the operation."
        }
    }

    static func system(_ number: Int32 = errno) -> DesktopFileError {
        switch number {
        case EACCES, EPERM: .denied
        case EEXIST: .changed
        default: .operation
        }
    }
}

typealias DesktopFileResult = [String: DesktopControlJSONValue]

extension stat {
    var fileRevision: String {
        "\(st_dev):\(st_ino):\(st_size):\(st_mtimespec.tv_sec):\(st_mtimespec.tv_nsec):\(st_ctimespec.tv_sec):\(st_ctimespec.tv_nsec)"
    }

    var fileKind: mode_t { st_mode & S_IFMT }

    var modified: String {
        let date = Date(timeIntervalSince1970: Double(st_mtimespec.tv_sec) + Double(st_mtimespec.tv_nsec) / 1e9)
        return date.ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true))
    }

    func matches(_ other: stat) -> Bool { st_dev == other.st_dev && st_ino == other.st_ino }
}

extension FileHandle {
    func fileInfo() throws -> stat {
        var info = stat()
        guard fstat(fileDescriptor, &info) == 0 else { throw DesktopFileError.system() }
        return info
    }
}

/// Pin the containing directory for every change. Follow only the three
/// system-provided aliases frequently used by tools and temporary files.
struct DesktopFilePath {
    let path: String
    let parent: FileHandle
    let name: String

    static func isStagingName(_ name: String) -> Bool {
        let prefix = ".personastack-"
        guard name.hasPrefix(prefix), name.hasSuffix(".tmp") else { return false }
        return UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(4))) != nil
    }

    init(_ path: String) throws {
        self.path = path
        let parts = path.split(separator: "/")
        name = parts.last.map(String.init) ?? "."
        var base = "/" + parts.dropLast().joined(separator: "/")
        if parts.count > 1, let first = parts.first, ["tmp", "etc", "var"].contains(String(first)) {
            base = "/private" + base
        }
        let fd = Darwin.open(base, O_RDONLY | O_NOFOLLOW_ANY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw DesktopFileError.system() }
        parent = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    var directory: Int32 { parent.fileDescriptor }

    func metadata() throws -> stat {
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw DesktopFileError.system() }
        return info
    }

    func entry() throws -> DesktopFileResult {
        let info = try metadata()
        let kind: String
        var target = DesktopControlJSONValue.null
        switch info.fileKind {
        case S_IFDIR: kind = "directory"
        case S_IFREG: kind = "file"
        case S_IFLNK:
            kind = "symlink"
            let value = try FileManager.default.destinationOfSymbolicLink(atPath: path)
            let base = URL(fileURLWithPath: path, isDirectory: false).deletingLastPathComponent()
            target = .string(URL(fileURLWithPath: value, relativeTo: base).standardizedFileURL.path)
        default: kind = "other"
        }
        return ["path": .string(path), "name": .string(name == "." ? "/" : name),
                "kind": .string(kind), "size": .number(Double(info.st_size)),
                "modified_at": .string(info.modified), "revision": .string(info.fileRevision), "symlink_target": target]
    }

    func ensureCurrentParent() throws {
        let current = try DesktopFilePath(path)
        guard try parent.fileInfo().matches(current.parent.fileInfo()) else { throw DesktopFileError.changed }
    }

    func checkAbsent() throws {
        var info = stat()
        guard name != ".", fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT
        else { throw DesktopFileError.changed }
    }

    func openFile() throws -> FileHandle {
        let original = try metadata()
        guard original.fileKind == S_IFREG else { throw DesktopFileError.operation }
        let fd = openat(directory, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw DesktopFileError.system() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard try file.fileInfo().fileRevision == original.fileRevision else { throw DesktopFileError.changed }
        return file
    }

    func move(to destination: Self) throws {
        guard name != ".", destination.name != "." else { throw DesktopFileError.invalid }
        guard renameatx_np(directory, name, destination.directory, destination.name, UInt32(RENAME_EXCL)) == 0
        else { throw DesktopFileError.system() }
    }

    func remove() throws {
        guard name != "." else { throw DesktopFileError.invalid }
        let flags = try metadata().fileKind == S_IFDIR ? AT_REMOVEDIR : 0
        guard unlinkat(directory, name, flags) == 0 else { throw DesktopFileError.system() }
    }
}

struct DesktopFileReader {
    let source: DesktopFilePath
    let handle: FileHandle
    let original: stat

    init(_ value: String) throws {
        source = try DesktopFilePath(value)
        handle = try source.openFile()
        original = try handle.fileInfo()
    }

    func checkUnchanged() throws {
        try source.ensureCurrentParent()
        guard try source.metadata().fileRevision == original.fileRevision,
              try handle.fileInfo().fileRevision == original.fileRevision else { throw DesktopFileError.changed }
    }

    func bytes(offset: Int, length: Int) throws -> Data {
        guard offset >= 0, length > 0 else { throw DesktopFileError.range }
        try handle.seek(toOffset: UInt64(offset))
        var data = try handle.read(upToCount: length) ?? Data()
        while !data.isEmpty, data.count < length, data.count + offset < original.st_size {
            try DesktopControlExecution.check()
            guard let next = try handle.read(upToCount: length - data.count), !next.isEmpty else { break }
            data.append(next)
        }
        return data
    }
}

/// An unpublished sibling, never visible at the requested path until commit.
/// Keep the same descriptor through all chunks and verify identity on cleanup.
final class DesktopStagedFile {
    let destination: DesktopFilePath
    let temporary = ".personastack-\(UUID().uuidString).tmp"
    let handle: FileHandle
    private var published = false

    init(_ path: String, create: Bool) throws {
        destination = try DesktopFilePath(path)
        if create { try destination.checkAbsent() }
        let fd = openat(destination.directory, temporary, O_RDWR | O_CREAT | O_NOFOLLOW | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DesktopFileError.system() }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func ownsStage() -> Bool {
        var named = stat()
        return fstatat(destination.directory, temporary, &named, AT_SYMLINK_NOFOLLOW) == 0
            && (try? handle.fileInfo().matches(named)) == true
    }

    deinit {
        if !published && ownsStage() { _ = unlinkat(destination.directory, temporary, 0) }
    }

    func publish(replacing source: DesktopFileReader? = nil, check: () throws -> Void) throws {
        if let source {
            guard fcopyfile(source.handle.fileDescriptor, handle.fileDescriptor, nil,
                            copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR)) == 0,
                  fchmod(handle.fileDescriptor, source.original.st_mode & 0o777) == 0
            else { throw DesktopFileError.system() }
        }
        try handle.synchronize()
        try destination.ensureCurrentParent()
        guard ownsStage() else { throw DesktopFileError.changed }
        let dir = destination.directory
        try source?.checkUnchanged()
        try check()
        if let source, try destination.metadata().fileRevision != source.original.fileRevision {
            throw DesktopFileError.changed
        }
        let flags: UInt32 = source == nil ? UInt32(RENAME_EXCL) : 0
        guard renameatx_np(dir, temporary, dir, destination.name, flags) == 0 else { throw DesktopFileError.system() }
        published = true
    }
}
