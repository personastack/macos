import CryptoKit
import Foundation
import PersonaStackCore

/// Transfers never outlive the desktop lease. Replies to status calls carry
/// metadata only, including after a successful rename with a lost response.
final class DesktopFileTransfers {
    private enum Endpoint {
        case input(DesktopFileReader)
        case output(DesktopStagedFile)
    }

    private struct Receipt {
        enum State: String { case open, committed, aborted }
        let id = UUID()
        let direction: DesktopFileRequest.Direction
        let size: Int
        var hash: String
        var state: State = .open
        var result: DesktopFileResult {
            ["transfer_id": .string(id.uuidString.lowercased()), "direction": .string(direction.rawValue),
             "size": .number(Double(size)), "sha256": .string(hash), "state": .string(state.rawValue)]
        }
    }

    private final class Operation {
        var receipt: Receipt
        let endpoint: Endpoint
        var offset = 0
        var digest = SHA256()

        init(_ receipt: Receipt, _ endpoint: Endpoint) {
            self.receipt = receipt
            self.endpoint = endpoint
        }

        func send(_ content: Data) throws -> DesktopFileResult {
            guard case .output(let file) = endpoint, content.count <= receipt.size - offset else { throw DesktopFileError.range }
            try file.handle.seek(toOffset: UInt64(offset))
            try file.handle.write(contentsOf: content)
            offset += content.count
            return ["offset": .number(Double(offset))]
        }

        func receive(_ length: Int) throws -> DesktopFileResult {
            guard case .input(let input) = endpoint, offset < receipt.size else { throw DesktopFileError.range }
            try input.checkUnchanged()
            let requested = min(length, receipt.size - offset)
            let content = try input.bytes(offset: offset, length: requested)
            guard content.count == requested else { throw DesktopFileError.changed }
            try input.checkUnchanged()
            digest.update(data: content)
            offset += content.count
            return ["offset": .number(Double(offset)), "content_base64": .string(content.base64EncodedString())]
        }

        func commit(_ sha256: String?, check: () throws -> Void) throws {
            guard offset == receipt.size else { throw DesktopFileError.changed }
            switch endpoint {
            case .output(let stage):
                let actual = try stage.handle.checksum(size: receipt.size, check: check)
                guard actual == sha256, receipt.hash.isEmpty || actual == receipt.hash else { throw DesktopFileError.changed }
                try stage.publish(check: check)
                receipt.hash = actual
            case .input(let file):
                guard digest.finalize().hex == receipt.hash else { throw DesktopFileError.changed }
                try file.checkUnchanged()
            }
        }
    }

    private var active: [UUID: Operation] = [:]
    private var finished: [Receipt] = []

    func perform(_ request: DesktopFileRequest, check: () throws -> Void) throws -> DesktopFileResult {
        switch request {
        case .upload(let path, let size, let hash):
            try ensureCapacity()
            return try begin(Receipt(direction: .upload, size: size, hash: hash), .output(DesktopStagedFile(path, create: true)))
        case .download(let path):
            try ensureCapacity()
            return try download(path, check: check)
        case .send(let id, let offset, let content): return try operation(id, offset: offset).send(content)
        case .receive(let id, let offset, let length): return try operation(id, offset: offset).receive(length)
        case .status(let id): return try receipt(id).result
        case .abort(let id): return try finish(id, state: .aborted)
        case .commit(let id, let hash):
            if let op = active[id] {
                do { try op.commit(hash, check: check) }
                catch {
                    _ = try finish(id, state: .aborted)
                    throw error
                }
            }
            return try finish(id, state: .committed)
        default: throw DesktopFileError.invalid
        }
    }

    private func ensureCapacity() throws {
        guard active.count < 4 else { throw DesktopFileError.limit }
    }

    private func begin(_ receipt: Receipt, _ endpoint: Endpoint) -> DesktopFileResult {
        active[receipt.id] = Operation(receipt, endpoint)
        return receipt.result
    }

    private func download(_ path: String, check: () throws -> Void) throws -> DesktopFileResult {
        let input = try DesktopFileReader(path)
        let size = Int(input.original.st_size)
        guard (1...DesktopFileRequest.transferLimit).contains(size) else { throw DesktopFileError.range }
        let hash = try input.handle.checksum(size: size, check: check)
        try input.checkUnchanged()
        return begin(Receipt(direction: .download, size: size, hash: hash), .input(input))
    }

    private func operation(_ id: UUID, offset: Int) throws -> Operation {
        guard let op = active[id] else { throw DesktopFileError.missing }
        guard op.offset == offset else { throw DesktopFileError.range }
        return op
    }

    private func receipt(_ id: UUID) throws -> Receipt {
        if let op = active[id] { return op.receipt }
        guard let result = finished.first(where: { $0.id == id }) else { throw DesktopFileError.missing }
        return result
    }

    private func finish(_ id: UUID, state: Receipt.State) throws -> DesktopFileResult {
        if var result = active.removeValue(forKey: id)?.receipt {
            result.state = state
            if finished.count == 32 { finished.removeFirst() }
            finished.append(result)
            return result.result
        }
        return try receipt(id).result
    }
}

private extension FileHandle {
    func checksum(size: Int, check: () throws -> Void) throws -> String {
        let original = try fileInfo()
        guard original.st_size == size else { throw DesktopFileError.changed }
        var digest = SHA256()
        var remaining = size
        try seek(toOffset: 0)
        while remaining > 0 {
            try check()
            guard let bytes = try read(upToCount: min(DesktopFileRequest.chunk, remaining)), !bytes.isEmpty
            else { throw DesktopFileError.changed }
            digest.update(data: bytes)
            remaining -= bytes.count
        }
        guard try fileInfo().fileRevision == original.fileRevision else { throw DesktopFileError.changed }
        return digest.finalize().hex
    }
}

private extension SHA256.Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
