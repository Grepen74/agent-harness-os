import AgentOSCore
import Darwin
import Dispatch
import Foundation

/// Sends a named request to the local lock holder without opening the ledger.
public struct HarnessRequestClient: Sendable {
    enum Failure: LocalizedError {
        case unavailable
        case unnamedCommand
        case invalidReply

        var errorDescription: String? {
            switch self {
            case .unavailable: "No harness is running for this repo: open it in the AgentOS app or run `agentos work`."
            case .unnamedCommand: "The local harness endpoint only accepts named commands."
            case .invalidReply: "The local harness endpoint sent an invalid reply."
            }
        }
    }

    private static let io = DispatchQueue(label: "AgentOS.RequestClient", attributes: .concurrent)
    private let folder: URL
    private let timeout: Duration

    public init(storage: URL, timeout: Duration = .seconds(10)) {
        self.folder = HarnessSocketAddress.directory(in: storage)
        self.timeout = timeout
    }

    public func send(_ request: HarnessRequest) async throws -> HarnessReply {
        let line = try HarnessRequestLine.encode(request)
        return try await withCheckedThrowingContinuation { continuation in
            Self.io.async {
                continuation.resume(with: Result {
                    try exchange(line, id: request.id, deadline: ContinuousClock.now.advanced(by: timeout))
                })
            }
        }
    }

    private func exchange(_ line: Data, id: UUID, deadline: ContinuousClock.Instant) throws -> HarnessReply {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HarnessSocketAddress.posixError() }
        defer { Darwin.close(fd) }
        var noSignal: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw HarnessSocketAddress.posixError()
        }
        try HarnessSocketAddress.withAddress(in: folder) { address, length in
            if Darwin.connect(fd, address, length) != 0 {
                let error = HarnessSocketAddress.posixError()
                switch error.code {
                case .ENOENT, .ECONNREFUSED: throw Failure.unavailable
                case .EINPROGRESS, .EINTR:
                    try Self.wait(fd, for: POLLOUT, deadline: deadline)
                    var code: Int32 = 0
                    var size = socklen_t(MemoryLayout<Int32>.size)
                    guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size) == 0 else {
                        throw HarnessSocketAddress.posixError()
                    }
                    if code == ENOENT || code == ECONNREFUSED { throw Failure.unavailable }
                    if code != 0 { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
                default: throw error
                }
            }
        }
        try Self.write(line, to: fd, deadline: deadline)
        return try Self.readReply(from: fd, id: id, deadline: deadline)
    }

    private static func write(_ line: Data, to fd: Int32, deadline: ContinuousClock.Instant) throws {
        try line.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.send(fd, bytes.baseAddress?.advanced(by: offset), bytes.count - offset, 0)
                if count < 0 && (errno == EINTR || errno == EAGAIN) {
                    try wait(fd, for: POLLOUT, deadline: deadline)
                    continue
                }
                guard count > 0 else { throw count == 0 ? POSIXError(.EPIPE) : HarnessSocketAddress.posixError() }
                offset += count
            }
        }
    }

    private static func readReply(from fd: Int32, id: UUID, deadline: ContinuousClock.Instant) throws -> HarnessReply {
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            try wait(fd, for: POLLIN, deadline: deadline)
            let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count >= 0 else { throw HarnessSocketAddress.posixError() }
            guard count != 0 else { throw pending.isEmpty ? Failure.unavailable : Failure.invalidReply }
            var scan = pending.endIndex
            pending.append(contentsOf: buffer.prefix(count))
            while let newline = pending[scan...].firstIndex(of: 0x0A) {
                if let reply = try HarnessRequestLine.decodeReply(pending.prefix(upTo: newline), matching: id) {
                    return reply
                }
                pending.removeFirst(newline - pending.startIndex + 1)
                scan = pending.startIndex
            }
        }
    }

    private static func wait(_ fd: Int32, for event: Int32, deadline: ContinuousClock.Instant) throws {
        var descriptor = pollfd(fd: fd, events: Int16(event), revents: 0)
        while true {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw Failure.unavailable }
            let milliseconds = (remaining / .milliseconds(1)).rounded(.up)
            let ready = poll(&descriptor, 1, Int32(min(milliseconds, Double(Int32.max))))
            // Let the socket operation report EOF or the specific error on a hangup.
            if ready > 0 { return }
            if ready < 0 && errno != EINTR { throw HarnessSocketAddress.posixError() }
        }
    }
}
