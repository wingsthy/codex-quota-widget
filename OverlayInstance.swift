import Darwin
import Foundation

// All installed copies for this user share the same lock. Keep the file in
// place so a second launch cannot lock a new inode while the first is alive.
final class OverlayInstance {
    enum Status: Error { case alreadyRunning }
    private let descriptor: Int32

    init(in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("overlay-instance.lock").path
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let error = errno
            close(fd)
            if error == EWOULDBLOCK { throw Status.alreadyRunning }
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
        descriptor = fd
    }

    deinit { close(descriptor) }
}
