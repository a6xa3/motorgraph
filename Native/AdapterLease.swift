import CryptoKit
import Darwin
import Foundation

/// One recorder per adapter. Builds up to 0.10.0 lock the same file, so keep its name.
final class AdapterLease {
    private let descriptor: Int32

    init(identifier: UUID) throws {
        let key = SHA256.hash(data: Data(identifier.uuidString.uppercased().utf8))
            .map { String(format: "%02x", $0) }.joined()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("vag-logger-\(key).lock")
        let fd = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            Darwin.close(fd)
            if code == EWOULDBLOCK {
                throw NSError(domain: "VAGLogger", code: Int(code), userInfo: [
                    NSLocalizedDescriptionKey: "Сканер занят другим сеансом «Моторографа». Сначала завершите предыдущую запись."
                ])
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        descriptor = fd
    }

    deinit { Darwin.close(descriptor) }
}
