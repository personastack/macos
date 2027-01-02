import Darwin
import Foundation
import PersonaStackCore

extension DesktopFileService {
    private static let patchLimit = 4 * 1024 * 1024

    func mutate(_ request: DesktopFileRequest) throws -> DesktopFileResult {
        switch request {
        case let .write(path, mode, content, offset, revision):
            let source = try mode == .create ? nil : DesktopFileReader(path)
            guard source?.original.fileRevision == revision else { throw DesktopFileError.changed }
            let stage = try DesktopStagedFile(path, create: source == nil)
            if let source, mode == .append || offset != nil {
                let size = Int(source.original.st_size)
                let start = offset ?? size
                guard size <= Self.patchLimit, start <= Self.patchLimit - content.count else { throw DesktopFileError.range }
                try copyBytes(source, to: stage.handle)
                try stage.handle.seek(toOffset: UInt64(start))
            }
            try stage.handle.write(contentsOf: content)
            return try publish(stage, replacing: source)
        case let .patch(path, expected, replacement, revision):
            let source = try DesktopFileReader(path)
            guard source.original.fileRevision == revision else { throw DesktopFileError.changed }
            guard source.original.st_size <= Self.patchLimit else { throw DesktopFileError.range }
            var data = try source.bytes(offset: 0, length: Self.patchLimit)
            let needle = Data(expected.utf8)
            guard data.count == source.original.st_size, String(data: data, encoding: .utf8) != nil,
                  let first = data.range(of: needle), first == data.range(of: needle, options: .backwards)
            else { throw DesktopFileError.changed }
            guard data.count - needle.count + replacement.utf8.count <= Self.patchLimit else { throw DesktopFileError.range }
            data.replaceSubrange(first, with: replacement.utf8)
            let stage = try DesktopStagedFile(path, create: false)
            try stage.handle.write(contentsOf: data)
            return try publish(stage, replacing: source)
        case let .mkdir(path):
            let item = try DesktopFilePath(path)
            try check()
            try item.makeDirectory()
            return ["created": .bool(true)]
        case let .move(from, to):
            let source = try DesktopFilePath(from)
            let destination = try DesktopFilePath(to)
            try check()
            try source.move(to: destination)
            return ["moved": .bool(true)]
        case let .remove(path):
            let item = try DesktopFilePath(path)
            try check()
            try item.remove()
            return ["removed": .bool(true)]
        case let .copy(from, to):
            try copy(from: DesktopFilePath(from), to: DesktopFilePath(to))
            return ["copied": .bool(true)]
        default: throw DesktopFileError.invalid
        }
    }

    private func publish(_ stage: DesktopStagedFile, replacing source: DesktopFileReader?) throws -> DesktopFileResult {
        try stage.publish(replacing: source, check: check)
        do { return try stage.destination.entry() }
        catch { throw DesktopFileError.unknown }
    }

    private func copyBytes(_ source: DesktopFileReader, to handle: FileHandle) throws {
        var offset = 0
        while offset < source.original.st_size {
            try check()
            let length = min(DesktopFileRequest.chunk, Int(source.original.st_size) - offset)
            let data = try source.bytes(offset: offset, length: length)
            guard !data.isEmpty else { throw DesktopFileError.changed }
            try handle.write(contentsOf: data)
            offset += data.count
        }
        try source.checkUnchanged()
    }

    /// Build a new tree beside its destination, then publish it without
    /// overwriting a competing create. Only remove the entries we created.
    private func copy(from source: DesktopFilePath, to destination: DesktopFilePath) throws {
        try destination.checkAbsent()
        let original = try source.metadata()
        if original.fileKind == S_IFDIR { try destination.rejectAncestor(original) }
        let base = (destination.path as NSString).deletingLastPathComponent
        let temp = (base as NSString).appendingPathComponent(".personastack-\(UUID().uuidString).tmp")
        let stage = try DesktopFilePath(temp)
        var created: [(String, stat)] = []
        var available = 256 * 1024 * 1024
        defer {
            for (path, original) in created.reversed() {
                guard let item = try? DesktopFilePath(path), (try? item.metadata().matches(original)) == true else { continue }
                try? item.remove()
            }
        }
        func build(_ src: DesktopFilePath, _ dst: DesktopFilePath, depth: Int) throws {
            try check()
            guard depth <= 32, created.count < 4096 else { throw DesktopFileError.limit }
            let info = try src.metadata()
            switch info.fileKind {
            case S_IFDIR:
                try dst.makeDirectory()
                created.append((dst.path, try dst.metadata()))
                let directory = try DesktopDirectory(src.path)
                while let child = try directory.next() {
                    let target = try DesktopFilePath((dst.path as NSString).appendingPathComponent(child.name))
                    try build(child, target, depth: depth + 1)
                }
            case S_IFREG:
                let reader = try DesktopFileReader(src.path)
                guard reader.original.fileRevision == info.fileRevision else { throw DesktopFileError.changed }
                guard info.st_size <= available else { throw DesktopFileError.limit }
                available -= Int(info.st_size)
                let output = try DesktopStagedFile(dst.path, create: true)
                try copyBytes(reader, to: output.handle)
                guard fchmod(output.handle.fileDescriptor, 0o600 | (info.st_mode & 0o100)) == 0
                else { throw DesktopFileError.system() }
                try output.publish(check: check)
                created.append((dst.path, try output.handle.fileInfo()))
            default: throw DesktopFileError.operation
            }
            guard try src.metadata().fileRevision == info.fileRevision else { throw DesktopFileError.changed }
        }
        try build(source, stage, depth: 0)
        try destination.ensureCurrentParent()
        guard try created.first?.1.matches(stage.metadata()) == true else { throw DesktopFileError.changed }
        try check()
        try stage.move(to: destination)
        created.removeAll()
    }
}

private extension DesktopFilePath {
    /// Compare directory identities, including when the paths use different
    /// case, Unicode normalization or system aliases such as /tmp.
    func rejectAncestor(_ source: stat) throws {
        var current = parent
        while true {
            let info = try current.fileInfo()
            guard !source.matches(info) else { throw DesktopFileError.invalid }
            let fd = openat(current.fileDescriptor, "..", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw DesktopFileError.system() }
            current = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            if try current.fileInfo().matches(info) { return }
        }
    }

    func makeDirectory() throws {
        guard mkdirat(directory, name, 0o700) == 0 else { throw DesktopFileError.system() }
    }
}
