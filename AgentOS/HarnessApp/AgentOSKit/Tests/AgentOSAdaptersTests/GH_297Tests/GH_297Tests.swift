// API contract: once acquired, StorageLock.startRequests(using:holderKind:harnessVersion:) serves the
// supplied HarnessRequestHandler and registers status against the lock's acquiredAt. StorageLock.release()
// removes the listener. On the wire, named arguments and results are JSON values, and a rejection has a reason.
import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Darwin
import Dispatch
import Foundation
import Testing

@Suite struct GH_297Tests {
    @Test(arguments: [false, true])
    func onlyTheHolderBindsAPrivateSocketAndReleaseRemovesIt(longPath: Bool) async throws {
        let storage = try Storage(longPath: longPath)
        defer { storage.remove() }
        let lock = try StorageLock(directory: storage.directory)
        defer { lock.release() }
        let handler = try Self.handler()
        let fileManager = FileManager.default

        await #expect(throws: StorageLock.Busy.self) {
            let contender = try StorageLock(directory: storage.directory)
            defer { contender.release() }
            try await contender.startRequests(using: handler, holderKind: .work, harnessVersion: Self.version)
        }
        #expect(!fileManager.fileExists(atPath: storage.requests.path))

        try await lock.startRequests(using: handler, holderKind: .app, harnessVersion: Self.version)
        let folder = try fileManager.attributesOfItem(atPath: storage.requests.path)
        let socket = try fileManager.attributesOfItem(atPath: storage.socket.path)
        #expect(folder[.type] as? FileAttributeType == .typeDirectory)
        #expect(folder[.posixPermissions] as? Int == 0o700)
        #expect(socket[.type] as? FileAttributeType == .typeSocket)
        #expect(socket[.posixPermissions] as? Int == 0o600)

        await #expect(throws: StorageLock.Busy.self) {
            let contender = try StorageLock(directory: storage.directory)
            defer { contender.release() }
            let otherHandler = try Self.handler()
            try await contender.startRequests(using: otherHandler, holderKind: .work, harnessVersion: Self.version)
        }
        let status = try await Self.status(from: storage)
        #expect(status.holderKind == "app")

        lock.release()
        #expect(!fileManager.fileExists(atPath: storage.socket.path))
        #expect(throws: POSIXError(.ENOENT)) { try GH297UnixPeer.checkConnect(to: storage.connectPath) }
    }

    @Test func aNewHolderReplacesAnOrphanedSocketAndAnswersRequests() async throws {
        let storage = try Storage()
        defer { storage.remove() }
        try FileManager.default.createDirectory(at: storage.requests, withIntermediateDirectories: true)
        // The kernel closes a dead holder's descriptor but leaves its socket directory entry behind.
        try GH297UnixPeer.leaveOrphan(at: storage.connectPath)
        let oldSocket = try FileManager.default.attributesOfItem(atPath: storage.socket.path)
        try #require(oldSocket[.type] as? FileAttributeType == .typeSocket)
        try #require(throws: POSIXError(.ECONNREFUSED)) {
            try GH297UnixPeer.checkConnect(to: storage.connectPath)
        }
        let lock = try StorageLock(directory: storage.directory)
        defer { lock.release() }

        try await lock.startRequests(using: Self.handler(), holderKind: .work, harnessVersion: Self.version)

        let status = try await Self.status(from: storage)
        #expect(status.holderKind == "work")
        #expect(status.pid == getpid())
    }

    @Test func invalidRequestLinesGetAJSONRejectionWithAReason() async throws {
        let storage = try Storage()
        defer { storage.remove() }
        let lock = try StorageLock(directory: storage.directory)
        defer { lock.release() }
        try await lock.startRequests(using: Self.handler(), holderKind: .app, harnessVersion: Self.version)

        let invalidLines = [
            "{not JSON}",
            #"{"version":1,"id":42,"command":{"name":"status","arguments":{}}}"#,
        ]
        for line in invalidLines {
            let response = try await GH297UnixPeer.exchange(Data(line.utf8), at: storage.connectPath)
            let reply = try Self.object(from: response)
            #expect(reply["result"] == nil, "Invalid line: \(line)")
            let rejection = try #require(reply["rejection"] as? [String: Any], "Invalid line: \(line)")
            let reason = try #require(rejection["reason"] as? String, "Invalid line: \(line)")
            #expect(!reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Invalid line: \(line)")
        }
    }

    @Test(arguments: ["app", "work"])
    func statusReportsTheLockHoldersKindPIDAcquisitionTimeAndVersion(_ kind: String) async throws {
        let storage = try Storage()
        defer { storage.remove() }
        let lock = try StorageLock(directory: storage.directory)
        defer { lock.release() }
        let handler = try Self.handler()
        try await lock.startRequests(using: handler, holderKind: kind == "app" ? .app : .work,
                                     harnessVersion: Self.version)

        let status = try await Self.status(from: storage)

        #expect(status.holderKind == kind)
        #expect(status.pid == getpid())
        #expect(status.harnessVersion == Self.version)
        let acquisition = try #require(
            (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(status.acquiredAt))
            ?? (try? Date.ISO8601FormatStyle().parse(status.acquiredAt)),
            "status must encode the lock acquisition time in ISO 8601"
        )
        #expect(acquisition.timeIntervalSince1970.rounded(.down) == lock.acquiredAt.timeIntervalSince1970.rounded(.down))

        let inProcess = await handler.handle(Self.request(name: "status"))
        guard case .result(let bytes) = inProcess.outcome else {
            Issue.record("status is not registered on the shared handler: \(inProcess.outcome)")
            return
        }
        #expect(try JSONDecoder().decode(Status.self, from: bytes) == status)
    }

    @Test func aJSONRequestPreservesItsIDAndArgumentsThroughTheSuppliedHandler() async throws {
        let storage = try Storage()
        defer { storage.remove() }
        let lock = try StorageLock(directory: storage.directory)
        defer { lock.release() }
        let handler = try Self.handler()
        let name = "probe-\(UUID())"
        await handler.registerReadOnly(name) { arguments, person in
            guard person == NSUserName(), let input = try? JSONDecoder().decode(Probe.self, from: arguments) else {
                return .rejected("The handler did not receive the expected actor and arguments.")
            }
            return .result(Data(#"{"answer":"\#(input.answer)"}"#.utf8))
        }
        try await lock.startRequests(using: handler, holderKind: .work, harnessVersion: Self.version)
        let input = Probe(answer: UUID().uuidString)
        let request = Self.request(name: name, arguments: try JSONEncoder().encode(input))

        let reply = try await Self.send(request, to: storage)

        #expect(try Self.result(Probe.self, from: reply) == input)
    }

    @Test func unknownVersionsAndCommandsReturnTheSharedHandlersRejectionReasons() async throws {
        let storage = try Storage()
        defer { storage.remove() }
        let lock = try StorageLock(directory: storage.directory)
        defer { lock.release() }
        let handler = try Self.handler()
        try await lock.startRequests(using: handler, holderKind: .work, harnessVersion: Self.version)
        let futureVersion = HarnessRequest.currentVersion + 1
        let unknownName = "not-registered-\(UUID())"

        for (request, expected) in [
            (Self.request(name: "status", version: futureVersion), "Unsupported request version \(futureVersion)."),
            (Self.request(name: unknownName), "Unknown request command '\(unknownName)'."),
        ] {
            let direct = HarnessRequest(version: request.version, id: UUID(), command: request.command,
                                        actor: request.actor)
            let inProcess = await handler.handle(direct)
            #expect(inProcess.outcome == .rejected(expected))
            let reply = try await Self.send(request, to: storage)
            #expect(reply["result"] == nil)
            let rejection = try #require(reply["rejection"] as? [String: Any])
            #expect(rejection["reason"] as? String == expected)
        }
    }

    private static let version = "297.1.2"

    private struct Status: Decodable, Equatable {
        let holderKind: String
        let pid: Int32
        let acquiredAt: String
        let harnessVersion: String
    }

    private struct Probe: Codable, Equatable {
        let answer: String
    }

    private struct Storage: Sendable {
        let root: URL
        let directory: URL
        let connectPath: String
        var requests: URL { directory.appending(path: "requests") }
        var socket: URL { requests.appending(path: "harness.sock") }

        init(longPath: Bool = false) throws {
            // Leave room for the socket suffix in Darwin's fixed-size Unix address.
            let path = URL.temporaryDirectory.appending(path: "gh297.XXXXXX").path
            var template = Array(path.utf8CString)
            root = try template.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress, let pointer = mkdtemp(base) else { throw GH297UnixPeer.error() }
                return URL(fileURLWithPath: String(cString: pointer), isDirectory: true)
            }
            if longPath {
                directory = root.appending(path: String(repeating: "repo-storage-", count: 10))
                let alias = root.appending(path: "repo")
                connectPath = alias.appending(path: "requests/harness.sock").path
                do {
                    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
                } catch {
                    try? FileManager.default.removeItem(at: root)
                    throw error
                }
            } else {
                directory = root
                connectPath = root.appending(path: "requests/harness.sock").path
            }
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private static func handler() throws -> HarnessRequestHandler {
        try HarnessRequestHandler(ledger: Ledger()) { _, _ in .rejected("No built-in operation in this fixture.") }
    }

    private static func request(name: String, arguments: Data = Data("{}".utf8),
                                version: Int = HarnessRequest.currentVersion) -> HarnessRequest {
        HarnessRequest(version: version, id: UUID(), command: .named(name, arguments: arguments),
                       actor: .human(NSUserName()))
    }

    private static func send(_ request: HarnessRequest, to storage: Storage) async throws -> [String: Any] {
        guard case .named(let name, let arguments) = request.command else {
            throw GH297UnixPeer.Failure("The fixture sends named commands only.")
        }
        let line = try JSONSerialization.data(withJSONObject: [
            "version": request.version,
            "id": request.id.uuidString,
            "command": ["name": name, "arguments": try JSONSerialization.jsonObject(with: arguments)],
            "actor": try JSONSerialization.jsonObject(with: JSONEncoder().encode(request.actor)),
        ])
        let reply = try await object(from: GH297UnixPeer.exchange(line, at: storage.connectPath))
        let replyID = try #require(reply["id"] as? String)
        #expect(UUID(uuidString: replyID) == request.id)
        return reply
    }

    private static func object(from line: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
    }

    private static func result<Value: Decodable>(_ type: Value.Type, from reply: [String: Any]) throws -> Value {
        #expect(reply["rejection"] == nil)
        let payload = try #require(reply["result"], "Expected a result, got \(reply)")
        return try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: payload))
    }

    private static func status(from storage: Storage) async throws -> Status {
        try await result(Status.self, from: send(request(name: "status"), to: storage))
    }
}

private enum GH297UnixPeer {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func error() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    static func exchange(_ line: Data, at path: String) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result {
                    try Self.withSocket { fd in
                        try Self.connect(fd, to: path)
                        try Self.writeLine(line, to: fd)
                        return try Self.readLine(from: fd)
                    }
                })
            }
        }
    }

    static func checkConnect(to path: String) throws {
        try withSocket { fd in try connect(fd, to: path) }
    }

    static func leaveOrphan(at path: String) throws {
        try withSocket { fd in try listen(fd, at: path) }
    }

    private static func withSocket<T>(_ operation: (Int32) throws -> T) throws -> T {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw error() }
        defer { Darwin.close(fd) }
        try setOptions(fd)
        return try operation(fd)
    }

    private static func setOptions(_ fd: Int32) throws {
        var noSignal: Int32 = 1
        var timeout = timeval(tv_sec: Int(HangGuard.seconds), tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0
        else { throw error() }
    }

    private static func connect(_ fd: Int32, to path: String) throws {
        try withAddress(path) { address, length in
            guard Darwin.connect(fd, address, length) == 0 else { throw error() }
        }
    }

    private static func listen(_ fd: Int32, at path: String) throws {
        try withAddress(path) { address, length in
            guard Darwin.bind(fd, address, length) == 0, Darwin.listen(fd, 1) == 0 else { throw error() }
        }
    }

    private static func withAddress<T>(_ path: String, _ operation: (UnsafePointer<sockaddr>, socklen_t) throws -> T)
        throws -> T {
        var address = sockaddr_un()
        let bytes = Array(path.utf8CString)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count <= capacity else { throw Failure("Unix socket path is too long: \(path)") }
        let length = MemoryLayout<sockaddr_un>.size - capacity + bytes.count
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map(UInt8.init(bitPattern:))) }
        return try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { try operation($0, socklen_t(length)) }
        }
    }

    private static func writeLine(_ line: Data, to fd: Int32) throws {
        var message = line
        message.append(0x0A)
        try message.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw Failure("Expected a nonempty request line.") }
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.send(fd, base.advanced(by: sent), bytes.count - sent, 0)
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else { throw error() }
                guard count > 0 else { throw Failure("Socket closed while writing a JSON line.") }
                sent += count
            }
        }
    }

    private static func readLine(from fd: Int32) throws -> Data {
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while response.count < 65_536 {
            let count = buffer.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw error() }
            guard count > 0 else { throw Failure("Socket closed before sending a newline-terminated reply.") }
            response.append(contentsOf: buffer.prefix(count))
            if let newline = response.firstIndex(of: 0x0A) {
                guard newline == response.index(before: response.endIndex) else {
                    throw Failure("Socket sent excess data after the reply line.")
                }
                return response.prefix(upTo: newline)
            }
        }
        throw Failure("No newline in the first 64 KiB of the socket reply.")
    }
}
