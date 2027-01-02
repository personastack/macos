import CryptoKit
import Darwin
import Foundation

/// Dev and live coordinate on a stable inode outside the files they replace.
/// Keep it after release so a second opener can never lock a different inode.
package final class DesktopMutationLock {
    private let descriptor: Int32

    package init?(destination: URL) {
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath()
        let path = parent.appendingPathComponent(destination.lastPathComponent).standardizedFileURL.path
        let key = SHA256.hash(data: Data(path.lowercased().precomposedStringWithCanonicalMapping.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/PersonaStack Shared/Locks", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return nil }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { return nil }
        let fd = openat(folder, key, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        descriptor = fd
    }

    deinit { close(descriptor) }
}
