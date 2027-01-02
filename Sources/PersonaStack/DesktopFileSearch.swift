import Darwin
import Foundation
import PersonaStackCore

/// Keep just one open directory per paged listing or search.
final class DesktopDirectory {
    private let directory: UnsafeMutablePointer<DIR>
    private let url: URL

    init(_ path: String) throws {
        let item = try DesktopFilePath(["/tmp", "/etc", "/var"].contains(path) ? "/private" + path : path)
        let fd = openat(item.directory, item.name, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw DesktopFileError.system() }
        guard let directory = fdopendir(fd) else {
            let error = DesktopFileError.system()
            Darwin.close(fd)
            throw error
        }
        self.directory = directory
        url = URL(fileURLWithPath: path, isDirectory: true)
    }

    deinit { closedir(directory) }

    func next() throws -> DesktopFilePath? {
        while true {
            errno = 0
            guard let raw = readdir(directory) else {
                guard errno == 0 else { throw DesktopFileError.system() }
                return nil
            }
            let name = withUnsafePointer(to: raw.pointee.d_name) { p in
                p.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(validatingCString: $0) }
            }
            guard let name else { throw DesktopFileError.operation }
            if name == "." || name == ".." || DesktopFilePath.isStagingName(name) { continue }
            let item = try DesktopFilePath(url.appendingPathComponent(name, isDirectory: false).path)
            var original = stat()
            guard fstat(dirfd(directory), &original) == 0,
                  try item.parent.fileInfo().matches(original) else { throw DesktopFileError.changed }
            return item
        }
    }
}

final class DesktopFileSearch {
    let id = UUID()
    let query: DesktopFileRequest.Query
    private var pending: [String]
    private var current: DesktopDirectory?
    private var incompleteSeen = false
    private(set) var expiration = ContinuousClock.now + .seconds(120)
    var finished: Bool { current == nil && pending.isEmpty }

    init(_ query: DesktopFileRequest.Query) {
        self.query = query
        pending = [query.root]
    }

    func page(limit: Int, check: () throws -> Void) throws -> DesktopFileResult {
        let deadline = ContinuousClock.now + .seconds(2)
        var matches: [DesktopControlJSONValue] = []
        var incomplete: [DesktopControlJSONValue] = []
        while !finished, matches.count < limit, incomplete.count < 500, ContinuousClock.now < deadline {
            try check()
            if current == nil, let next = pending.popLast() { current = try DesktopDirectory(next) }
            guard let item = try current?.next() else { current = nil; continue }
            let kind = try item.metadata().fileKind
            if kind == S_IFDIR {
                guard pending.count < 10_000 else { throw DesktopFileError.limit }
                pending.append(item.path)
            }
            let byName = query.name.map { item.name.localizedCaseInsensitiveContains($0) } ?? false
            let byGlob = query.glob.map { fnmatch($0, item.name, 0) == 0 } ?? false
            var lines: [DesktopControlJSONValue] = []
            var truncated = false
            if kind == S_IFREG, let needle = query.text {
                (lines, truncated) = try scan(item, needle: needle, check: check)
                if truncated { incomplete.append(.string(item.path)) }
            }
            if byName || byGlob || !lines.isEmpty {
                var entry = try item.entry()
                entry["matched_lines"] = .array(lines)
                entry["content_scan_truncated"] = .bool(truncated)
                matches.append(.object(entry))
            }
        }
        if !incomplete.isEmpty { incompleteSeen = true }
        expiration = .now + .seconds(120)
        return ["matches": .array(matches), "continuation": finished ? .null : .string(id.uuidString.lowercased()),
                "incomplete_content_paths": .array(incomplete), "complete": .bool(finished && !incompleteSeen)]
    }

    private func scan(_ item: DesktopFilePath, needle: String, check: () throws -> Void) throws -> ([DesktopControlJSONValue], Bool) {
        let input = try DesktopFileReader(item.path)
        let size = 4 * 1024 * 1024
        let data = try input.bytes(offset: 0, length: size)
        let truncated = input.original.st_size > size
        try input.checkUnchanged()
        guard !data.contains(0) else { return ([], truncated) }
        var lines: [DesktopControlJSONValue] = []
        var start = 0
        var number = 1
        while start < data.count {
            try check()
            let end = data[start...].firstIndex(of: 10) ?? data.count
            if let line = String(data: data[start..<end], encoding: .utf8),
               line.localizedCaseInsensitiveContains(needle) {
                lines.append(.number(Double(number)))
                if lines.count == 100 { return (lines, truncated || end + 1 < data.count) }
            }
            number += 1
            start = end + 1
        }
        return (lines, truncated)
    }
}
