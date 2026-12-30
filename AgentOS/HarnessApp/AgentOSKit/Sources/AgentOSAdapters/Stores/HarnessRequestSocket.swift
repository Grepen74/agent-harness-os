import AgentOSCore
import Darwin
import Dispatch
import Foundation
import OSLog
import Synchronization

/// Owned by StorageLock, which stops it before relinquishing the flock.
final class HarnessRequestSocket: Sendable {
    private struct State {
        var handler: HarnessRequestHandler
        var peerUID: @Sendable (Int32) throws -> uid_t
        var peers: Set<Int32> = []
        var stopped = false
    }

    private static let log = Logger(subsystem: "AgentOS", category: "HarnessRequestSocket")
    private static let io = DispatchQueue(label: "AgentOS.RequestPeers", attributes: .concurrent)
    private static let maxPeers = 16
    private static let maxLineBytes = 1 << 20
    private let state: Mutex<State>
    private let source: any DispatchSourceRead
    private let path: String

    init(directory: URL, handler: HarnessRequestHandler, peerUID: @escaping @Sendable (Int32) throws -> uid_t) throws {
        let folder = directory.appending(path: "requests")
        try Self.makePrivate(folder)
        path = folder.appending(path: "harness.sock").path
        try Self.removeStaleSocket(at: path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.error() }
        var bound = false
        do {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Self.error() }
            try Self.bind(fd, path: path, folder: folder)
            bound = true
            guard chmod(path, 0o600) == 0, listen(fd, Int32(Self.maxPeers)) == 0 else { throw Self.error() }
        } catch {
            Darwin.close(fd)
            if bound { Self.unlinkSocket(at: path) }
            throw error
        }
        state = Mutex(State(handler: handler, peerUID: peerUID))
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        source.setEventHandler { [weak self] in self?.acceptPeer(on: fd) }
        source.setCancelHandler { Darwin.close(fd) }
        source.activate()
    }

    func use(_ handler: HarnessRequestHandler, peerUID: @escaping @Sendable (Int32) throws -> uid_t) {
        state.withLock {
            $0.handler = handler
            $0.peerUID = peerUID
        }
    }

    func stop() {
        state.withLock { state in
            guard !state.stopped else { return }
            state.stopped = true
            source.cancel()
            for peer in state.peers { shutdown(peer, SHUT_RDWR) }
            Self.unlinkSocket(at: path)
        }
    }

    private func acceptPeer(on listener: Int32) {
        state.withLock { state in
            guard !state.stopped else { return }
            let peer = accept(listener, nil, nil)
            guard peer >= 0 else {
                if errno != EAGAIN && errno != EINTR {
                    Self.log.error("Couldn't accept harness request: \(Self.error().localizedDescription)")
                }
                return
            }
            guard state.peers.count < Self.maxPeers else {
                Darwin.close(peer)
                return
            }
            var noSignal: Int32 = 1
            var timeout = timeval(tv_sec: 10, tv_usec: 0)
            guard fcntl(peer, F_SETFD, FD_CLOEXEC) == 0, fcntl(peer, F_SETFL, 0) == 0,
                  setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0,
                  setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
                  setsockopt(peer, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else {
                Self.log.error("Couldn't configure harness request peer: \(Self.error().localizedDescription)")
                Darwin.close(peer)
                return
            }
            state.peers.insert(peer)
            let peerUID = state.peerUID
            Task { await self.serve(peer, peerUID: peerUID) }
        }
    }

    private func serve(_ peer: Int32, peerUID: @escaping @Sendable (Int32) throws -> uid_t) async {
        defer {
            state.withLock { state in
                state.peers.remove(peer)
                Darwin.close(peer)
            }
        }
        var pending = Data()
        do {
            let identity = try await Self.onIO { Self.identify(peer, peerUID: peerUID) }
            while state.withLock({ !$0.stopped }) {
                let input = pending
                let (line, remainder) = try await Self.onIO { try Self.readLine(peer, pending: input) }
                guard let line, let current = state.withLock({ $0.stopped ? nil : $0.handler }) else { return }
                let oversized = line.count > Self.maxLineBytes
                let reply = oversized
                    ? try HarnessRequestLine.reject("Request line exceeds 1 MiB.")
                    : try await HarnessRequestLine.reply(to: line, from: identity, using: current)
                try await Self.onIO { try Self.write(reply, to: peer) }
                if oversized { return }
                if case .rejected = identity { return }
                pending = remainder
            }
        } catch let error as POSIXError where [.EAGAIN, .EPIPE, .ECONNRESET].contains(error.code) {
            // Idle or disconnected peer.
        } catch {
            Self.log.error("Couldn't serve harness request: \(error.localizedDescription)")
        }
    }

    static func effectivePeerUID(_ peer: Int32) throws -> uid_t {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(peer, &uid, &gid) == 0 else { throw error() }
        return uid
    }

    private static func identify(_ peer: Int32,
                                 peerUID: @Sendable (Int32) throws -> uid_t) -> HarnessRequestLine.PeerIdentity {
        let uid: uid_t
        do {
            uid = try peerUID(peer)
        } catch {
            log.error("Couldn't verify harness request peer credentials: \(error.localizedDescription)")
            return .rejected("Couldn't verify the peer's credentials.")
        }
        guard uid == geteuid() else {
            return .rejected("The peer UID does not match the harness owner.")
        }
        var entry = passwd()
        var found: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16_384)
        return buffer.withUnsafeMutableBufferPointer { buffer in
            let code = getpwuid_r(uid, &entry, buffer.baseAddress, buffer.count, &found)
            guard code == 0, found != nil, let name = entry.pw_name else {
                return .rejected("Couldn't resolve the peer's UID to a login name.")
            }
            return .verified(String(cString: name))
        }
    }

    private static func onIO<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            io.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    private static func readLine(_ fd: Int32, pending: Data) throws -> (Data?, Data) {
        var bytes = pending
        var scanned = bytes.startIndex
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            if let newline = bytes[scanned...].firstIndex(of: 0x0A) {
                return (bytes.prefix(upTo: newline), Data(bytes.suffix(from: newline + 1)))
            }
            if bytes.count > maxLineBytes { return (bytes, Data()) }
            scanned = bytes.endIndex
            let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if count == 0 { return (bytes.isEmpty ? nil : bytes, Data()) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw error() }
            bytes.append(contentsOf: buffer.prefix(count))
        }
    }

    private static func write(_ reply: Data, to fd: Int32) throws {
        try reply.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var sent = 0
            while sent < bytes.count {
                let count = send(fd, base.advanced(by: sent), bytes.count - sent, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw count == 0 ? POSIXError(.EPIPE) : error() }
                sent += count
            }
        }
    }

    private static func makePrivate(_ folder: URL) throws {
        if mkdir(folder.path, 0o700) != 0 && errno != EEXIST { throw error() }
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw error() }
        defer { Darwin.close(fd) }
        var details = stat()
        guard fstat(fd, &details) == 0 else { throw error() }
        guard details.st_uid == geteuid() else { throw POSIXError(.EPERM) }
        guard fchmod(fd, 0o700) == 0 else { throw error() }
    }

    private static func removeStaleSocket(at path: String) throws {
        var details = stat()
        if lstat(path, &details) != 0 {
            if errno == ENOENT { return }
            throw error()
        }
        guard details.st_mode & S_IFMT == S_IFSOCK else { throw POSIXError(.EEXIST) }
        guard unlink(path) == 0 else { throw error() }
    }

    private static func unlinkSocket(at path: String) {
        if unlink(path) != 0 && errno != ENOENT {
            log.error("Couldn't remove the harness request socket: \(error().localizedDescription)")
        }
    }

    private static func bind(_ fd: Int32, path: String, folder: URL) throws {
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        if path.utf8CString.count <= capacity {
            try bind(fd, address: &address, path: path, capacity: capacity)
        } else {
            // Darwin limits the address, not the socket's resolved filesystem path.
            var template = Array("/var/tmp/agentos-requests.XXXXXX".utf8CString)
            let scratch = try template.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress, let name = mkdtemp(base) else { throw error() }
                return URL(fileURLWithPath: String(cString: name), isDirectory: true)
            }
            let alias = scratch.appending(path: "r").path
            defer {
                if unlink(alias) != 0 && errno != ENOENT {
                    log.error("Couldn't remove the harness socket directory alias: \(error().localizedDescription)")
                }
                if rmdir(scratch.path) != 0 {
                    log.error("Couldn't remove the harness socket alias folder: \(error().localizedDescription)")
                }
            }
            guard symlink(folder.path, alias) == 0 else { throw error() }
            try bind(fd, address: &address, path: "\(alias)/harness.sock", capacity: capacity)
        }
    }

    private static func bind(_ fd: Int32, address: inout sockaddr_un, path: String, capacity: Int) throws {
        let bytes = path.utf8CString
        guard bytes.count <= capacity else { throw POSIXError(.ENAMETOOLONG) }
        let length = MemoryLayout<sockaddr_un>.size - capacity + bytes.count
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map(UInt8.init(bitPattern:))) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(length)) }
        }
        guard bound == 0 else { throw error() }
    }

    private static func error() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
