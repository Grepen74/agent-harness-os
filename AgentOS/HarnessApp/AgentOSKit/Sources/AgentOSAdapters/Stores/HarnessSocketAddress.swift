import Darwin
import Foundation
import OSLog

enum HarnessSocketAddress {
    private static let log = Logger(subsystem: "AgentOS", category: "HarnessSocketAddress")
    static let socketName = "harness.sock"

    static func directory(in storage: URL) -> URL {
        storage.appending(path: "requests")
    }

    static func withAddress<T>(in folder: URL, _ operation: (UnsafePointer<sockaddr>, socklen_t) throws -> T) throws -> T {
        let path = folder.appending(path: socketName).path
        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        if path.utf8CString.count <= capacity {
            return try withAddress(path, operation)
        }

        // Darwin limits the address, not the socket's resolved filesystem path.
        var template = Array("/var/tmp/agentos-requests.XXXXXX".utf8CString)
        let scratch = try template.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress, let name = mkdtemp(base) else { throw posixError() }
            return URL(fileURLWithPath: String(cString: name), isDirectory: true)
        }
        let alias = scratch.appending(path: "r").path
        defer {
            if unlink(alias) != 0 && errno != ENOENT {
                log.error("Couldn't remove the harness socket directory alias: \(posixError().localizedDescription)")
            }
            if rmdir(scratch.path) != 0 {
                log.error("Couldn't remove the harness socket alias folder: \(posixError().localizedDescription)")
            }
        }
        guard symlink(folder.path, alias) == 0 else { throw posixError() }
        return try withAddress("\(alias)/\(socketName)", operation)
    }

    private static func withAddress<T>(_ path: String, _ operation: (UnsafePointer<sockaddr>, socklen_t) throws -> T) throws -> T {
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let bytes = path.utf8CString
        guard bytes.count <= capacity else { throw POSIXError(.ENAMETOOLONG) }
        let length = MemoryLayout<sockaddr_un>.size - capacity + bytes.count
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map(UInt8.init(bitPattern:))) }
        return try withUnsafePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try operation($0, socklen_t(length)) }
        }
    }

    static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
