import Darwin
import Foundation
import os
import PersonaStackCore
import UniformTypeIdentifiers

/// One executor per installation. Serialize file updates away from the main
/// thread. Stop can fence an in-flight copy before its final rename.
actor DesktopFileService {
    private let revoked = OSAllocatedUnfairLock<String?>(initialState: nil)
    private var owner: String?
    private var files: [UUID: DesktopFileReader] = [:]
    var openHandleCount: Int { files.count }
    private var searches: [UUID: DesktopFileSearch] = [:]
    private var transfers = DesktopFileTransfers()

    nonisolated static func validate(_ arguments: DesktopControlJSONValue?) throws -> Bool {
        try DesktopFileRequest(arguments).canStartLease
    }

    nonisolated func fence(_ lease: String) {
        revoked.withLock { $0 = lease }
    }

    func endLease(_ lease: String) {
        guard owner == lease else { return }
        fence(lease)
        files.removeAll()
        searches.removeAll()
        transfers = DesktopFileTransfers()
        owner = nil
    }

    func call(_ arguments: DesktopControlJSONValue?, lease: String) throws -> Data {
        let request = try DesktopFileRequest(arguments)
        guard !lease.isEmpty, owner == lease || owner == nil, revoked.withLock({ $0 != lease })
        else { throw DesktopFileError.missing }
        owner = lease
        try check()
        do {
            let result = try perform(request)
            try check()
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            let data = try encoder.encode(result)
            guard data.count < 8 * 1024 * 1024 - 4096 else { throw DesktopFileError.range }
            return data
        } catch let error as CocoaError {
            if [.fileReadNoPermission, .fileWriteNoPermission].contains(error.code) { throw DesktopFileError.denied }
            throw DesktopFileError.operation
        } catch let error as POSIXError {
            throw DesktopFileError.system(error.code.rawValue)
        }
    }

    func check() throws {
        try DesktopControlExecution.check()
        guard let owner, revoked.withLock({ $0 != owner }) else { throw DesktopFileError.missing }
    }

    private func perform(_ request: DesktopFileRequest) throws -> DesktopFileResult {
        switch request {
        case .stat(let path): return try DesktopFilePath(path).entry()
        case let .list(path, offset, limit): return try list(path, offset: offset, limit: limit)
        case let .search(query, limit, continuation):
            return try search(query, limit: limit, continuation: continuation)
        case .open(let path): return try openFile(path)
        case let .read(source, range, length):
            let file = try reader(source)
            return try read(file, range: range, length: length)
        case .close(let id):
            guard files.removeValue(forKey: id) != nil else { throw DesktopFileError.missing }
            return ["closed": .bool(true)]
        case .write, .patch, .mkdir, .remove, .move, .copy:
            return try mutate(request)
        case .upload, .download, .receive, .send, .abort, .commit, .status:
            return try transfers.perform(request, check: check)
        }
    }

    private func reader(_ source: DesktopFileRequest.Source) throws -> DesktopFileReader {
        switch source {
        case .path(let path): return try DesktopFileReader(path)
        case .handle(let id):
            guard let file = files[id] else { throw DesktopFileError.missing }
            return file
        }
    }

    private func openFile(_ path: String) throws -> DesktopFileResult {
        guard files.count < 32 else { throw DesktopFileError.limit }
        let file = try DesktopFileReader(path)
        let size = Int(file.original.st_size)
        let id = UUID()
        let image = ["image/png", "image/jpeg", "image/webp"].contains(file.mimeType) && size <= 5 * 1024 * 1024
        var result = try read(file, range: .bytes(0), length: image ? max(1, size) : DesktopFileRequest.chunk)
        if image {
            guard case .string(let data) = result.removeValue(forKey: "content_base64"),
                  result["byte_length"] == .number(Double(size)), result["changed_since_open"] == .bool(false)
            else { throw DesktopFileError.changed }
            result.removeValue(forKey: "content_text")
            result.removeValue(forKey: "line_count")
            result["encoding"] = .string("image")
            result["content"] = .array([.object(["type": .string("image"), "data": .string(data), "mimeType": .string(file.mimeType)])])
        }
        files[id] = file
        result["handle"] = .string(id.uuidString.lowercased())
        result["size"] = .number(Double(size))
        result["modified_at"] = .string(file.original.modified)
        return result
    }

    private func read(_ file: DesktopFileReader, range: DesktopFileRequest.Range, length: Int) throws -> DesktopFileResult {
        let offset: Int
        var firstLine: Int?
        var lineLimit: Int?
        switch range {
        case .bytes(let start):
            offset = start
            if start == 0 { firstLine = 1 }
        case .lines(let start, let count):
            offset = try lineStart(file, line: start)
            firstLine = start
            lineLimit = count
        }
        var data = try file.bytes(offset: offset, length: length)
        if let limit = lineLimit {
            var lines = 0
            for i in data.indices where data[i] == 10 {
                lines += 1
                if lines == limit { data = data.prefix(i + 1); break }
            }
        }
        let current = try file.handle.fileInfo()
        let changed = current.fileRevision != file.original.fileRevision ||
            (try? file.source.metadata().fileRevision) != file.original.fileRevision
        if offset + data.count < current.st_size { data = utf8Prefix(data) }
        let next = offset + data.count
        let eof = data.isEmpty || next >= current.st_size
        let newlineCount = data.count(where: { $0 == 10 })
        var result: DesktopFileResult = [
            "path": .string(file.source.path), "byte_offset": .number(Double(offset)),
            "byte_length": .number(Double(data.count)), "next_offset": .number(Double(next)),
            "end_of_file": .bool(eof), "changed_since_open": .bool(changed), "revision": .string(file.original.fileRevision),
            "mime_type": .string(file.mimeType), "encoding": .string("base64"), "content_base64": .string(data.base64EncodedString()),
            "truncated": .bool(!eof && lineLimit.map { newlineCount < $0 } == true),
            "line_start": .null, "next_line": .null, "line_count": .null
        ]
        if !data.contains(0), let text = String(data: data, encoding: .utf8) {
            let final = data.isEmpty || data.last == 10 ? 0 : 1
            result["content_text"] = .string(text)
            result["encoding"] = .string("utf-8")
            result["line_count"] = .number(Double(newlineCount + final))
            if let firstLine {
                result["line_start"] = .number(Double(firstLine))
                result["next_line"] = .number(Double(firstLine + newlineCount + (eof ? final : 0)))
            }
        }
        return result
    }

    private func lineStart(_ file: DesktopFileReader, line: Int) throws -> Int {
        var remaining = line - 1
        var offset = 0
        while remaining > 0 {
            try check()
            let data = try file.bytes(offset: offset, length: 64 * 1024)
            if data.isEmpty { break }
            for i in data.indices where data[i] == 10 {
                remaining -= 1
                if remaining == 0 { return offset + i + 1 }
            }
            offset += data.count
        }
        return offset
    }

    /// Align a page ending in an incomplete scalar. Return original bytes for
    /// binary data and for very short reads that couldn't otherwise advance.
    private func utf8Prefix(_ data: Data) -> Data {
        guard data.count > 1, !data.contains(0), let last = data.last, last >= 128 else { return data }
        for i in data.indices.suffix(3).reversed() {
            let byte = data[i]
            if (128...191).contains(byte) { continue }
            guard i > 0, (194...244).contains(byte) else { return data }
            let width = byte < 224 ? 2 : byte < 240 ? 3 : 4
            guard data.count - i < width, String(data: data.prefix(i), encoding: .utf8) != nil else { return data }
            return data.prefix(i)
        }
        return data
    }

    private func list(_ path: String, offset: Int, limit: Int) throws -> DesktopFileResult {
        let directory = try DesktopDirectory(path)
        for _ in 0..<offset {
            try check()
            if try directory.next() == nil { break }
        }
        var entries: [DesktopControlJSONValue] = []
        while entries.count < limit {
            try check()
            guard let item = try directory.next() else { break }
            entries.append(.object(try item.entry()))
        }
        let more = try directory.next() != nil
        return ["entries": .array(entries), "next_offset": more ? .number(Double(offset + entries.count)) : .null]
    }

    private func search(_ query: DesktopFileRequest.Query, limit: Int, continuation: UUID?) throws -> DesktopFileResult {
        searches = searches.filter { $0.value.expiration > .now }
        let search: DesktopFileSearch
        if let continuation {
            guard let existing = searches[continuation], existing.query == query else { throw DesktopFileError.expired }
            search = existing
            searches[continuation] = nil
        } else {
            guard searches.count < 32 else { throw DesktopFileError.limit }
            search = DesktopFileSearch(query)
        }
        let result = try search.page(limit: limit, check: check)
        if !search.finished { searches[search.id] = search }
        return result
    }
}

private extension DesktopFileReader {
    var mimeType: String {
        UTType(filenameExtension: (source.path as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
}
