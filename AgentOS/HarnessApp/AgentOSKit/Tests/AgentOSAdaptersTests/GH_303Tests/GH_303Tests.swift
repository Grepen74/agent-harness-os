// API: AgentOSAdapters.HarnessRequestClient(storage:timeout:) takes the repo's storage directory.
// send(_:) exchanges one shared HarnessRequest for its HarnessReply; transport failures are thrown.
// The endpoint and status payload use the GH-297 contract; recorded commands use GH-300's handler.
// Diff review only: criterion 4 (endpoint location and permissions, JSON lines, status, command
// consumers and unavailable-harness guidance in real-repo-mode.md, linked from phase 11a).

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Darwin
import Foundation
import Testing

@Suite struct GH_303Tests {
    @Test(arguments: ["app", "work"])
    func statusReturnsTheMatchingReplyAndTheActualLockHolder(_ holder: String) async throws {
        let repo = try RepoStorage()
        defer { repo.remove() }
        let acquiredAt = Date(timeIntervalSince1970: 1_767_430_293)
        let lock = try repo.lock(holder, acquiredAt: acquiredAt)
        defer { lock.release() }
        let version = "303.7.2"
        let handler = try HarnessRequestHandler(ledger: Ledger()) { _, _ in .rejected("Unexpected command") }
        try await Self.start(lock, handler: handler, holder: holder, version: version)

        let request = Self.request("status")
        let reply = try await Self.send(request, to: repo)

        #expect(reply.id == request.id)
        let status = try Self.result(Status.self, from: reply)
        #expect(status.holderKind == holder)
        #expect(status.pid == getpid())
        #expect(status.harnessVersion == version)
        let reportedTime = try #require(
            (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(status.acquiredAt))
            ?? (try? Date.ISO8601FormatStyle().parse(status.acquiredAt))
        )
        #expect(reportedTime == acquiredAt)
    }

    @Test func sendSkipsAReplyForADifferentRequestID() async throws {
        let repo = try RepoStorage()
        defer { repo.remove() }
        let listener = try Socket(at: repo.socket, listening: true)
        let request = Self.request("gh303-match")
        let replies = try [(UUID(), false), (request.id, true)].reduce(into: Data()) { data, reply in
            data.append(try JSONSerialization.data(withJSONObject: [
                "id": reply.0.uuidString,
                "result": ["saved": reply.1],
            ]))
            data.append(0x0A)
        }

        async let served: Void = listener.reply(with: replies)
        let reply = try await Self.send(request, to: repo)

        try #require(reply.id == request.id, "The first valid reply belongs to a different request")
        #expect(try Self.result(Saved.self, from: reply).saved)
        try await served
    }

    @Test func aMissingSocketReportsHowToStartTheHarness() async throws {
        let repo = try RepoStorage()
        defer { repo.remove() }
        #expect(!FileManager.default.fileExists(atPath: repo.socket.path))

        try await Self.expectNoHarness(Self.request("status"), at: repo)
    }

    @Test func aRefusedConnectionReportsHowToStartTheHarness() async throws {
        let repo = try RepoStorage()
        defer { repo.remove() }
        // Closing the bound descriptor leaves a socket entry with no listener.
        do { _ = try Socket(at: repo.socket, listening: false) }
        let attributes = try FileManager.default.attributesOfItem(atPath: repo.socket.path)
        try #require(attributes[.type] as? FileAttributeType == .typeSocket)

        try await Self.expectNoHarness(Self.request("status"), at: repo)
    }

    @Test func aSilentListenerReceivesOneRequestAndTheClientReportsHowToStartTheHarness() async throws {
        let repo = try RepoStorage()
        defer { repo.remove() }
        let listener = try Socket(at: repo.socket, listening: true)
        let request = Self.request("status")

        try await Self.expectNoHarness(request, at: repo, timeout: .seconds(1))

        // The kernel queues the connection and request while the listener deliberately does nothing.
        let lines = try listener.takeRequestLines()
        try #require(lines.count == 1, "Expected exactly one JSON line on the listening socket")
        let received = try JSONSerialization.jsonObject(with: lines[0]) as? [String: Any]
        let id = try #require(received?["id"] as? String)
        #expect(UUID(uuidString: id) == request.id)
        #expect(received?["version"] as? Int == request.version)
        #expect((received?["command"] as? [String: Any])?["name"] as? String == "status")
        try #expect(!listener.hasPendingConnection(), "The client opened a second connection for the request")
    }

    @Test func theHarnessAloneAuditsAcceptedCommandsWhenTheLedgerPathIsReadOnly() async throws {
        let repo = try RepoStorage()
        defer { repo.remove() }
        let lock = try repo.lock("work")
        defer { lock.release() }
        let store = try HeldLedgerWriter(file: repo.ledger)
        let ledger = try Ledger(store: store)
        let seed = LedgerEvent(node: nil, by: .human(NSUserName()), kind: .harnessPaused(reason: "Fixture"))
        try await ledger.append([seed])
        let original = try Data(contentsOf: repo.ledger)
        try #require(try store.loadAll().map(\.event.id) == [seed.id])
        try #require(await ledger.verifyChain().isIntact)
        try Self.requireReadOnly(repo.ledger)

        let handler = HarnessRequestHandler(ledger: ledger) { _, _ in .rejected("Unexpected command") }
        let name = "gh303-record"
        let refused = "The action must be approved first."
        await handler.registerRecorded(name) { bytes, person in
            guard person == NSUserName() else { return .rejected("Unexpected actor: \(person)") }
            guard (try? JSONDecoder().decode(Approval.self, from: bytes))?.approved == true else {
                return .rejected(refused)
            }
            return .result(Data(#"{"saved":true}"#.utf8))
        }
        try await Self.start(lock, handler: handler, holder: "work", version: "303.7.2")

        let statusRequest = Self.request("status")
        let statusReply = try await Self.send(statusRequest, to: repo)
        #expect(statusReply.id == statusRequest.id)
        #expect(try Self.result(Status.self, from: statusReply).holderKind == "work")
        #expect(try Data(contentsOf: repo.ledger) == original, "Status must not write the ledger")

        let deniedArguments = try JSONEncoder().encode(Approval(approved: false))
        let direct = await handler.handle(Self.request(name, arguments: deniedArguments))
        #expect(direct.outcome == .rejected(refused))
        let denied = Self.request(name, arguments: deniedArguments)
        let deniedReply = try await Self.send(denied, to: repo)
        #expect(deniedReply.id == denied.id)
        #expect(deniedReply.outcome == direct.outcome)
        #expect(try Data(contentsOf: repo.ledger) == original, "Rejection must not write the ledger")

        let accepted = Self.request(name, arguments: try JSONEncoder().encode(Approval(approved: true)))
        let reply = try await Self.send(accepted, to: repo)

        #expect(reply.id == accepted.id)
        #expect(try Self.result(Saved.self, from: reply).saved)
        try Self.requireReadOnly(repo.ledger)
        #expect(try Data(contentsOf: repo.ledger).starts(with: original))
        let records = try store.loadAll()
        try #require(records.count == 2, "Only the harness's audit may be appended")
        #expect(records[0].event.id == seed.id)
        let audit = records[1].event
        #expect(audit.by == .human(NSUserName()))
        guard case .requestRecorded(let id, .named(let recordedName, let arguments), let result) = audit.kind else {
            Issue.record("Expected a request audit, got \(audit.kind)")
            return
        }
        #expect(id == accepted.id)
        #expect(recordedName == name)
        #expect(try JSONDecoder().decode(Approval.self, from: arguments).approved)
        #expect(try JSONDecoder().decode(Saved.self, from: result).saved)
        #expect(await ledger.allRecords().map(\.event.id) == records.map(\.event.id))
        #expect(await ledger.verifyChain().isIntact)
    }

    private struct Status: Decodable {
        let holderKind: String
        let pid: Int32
        let acquiredAt: String
        let harnessVersion: String
    }

    private struct Approval: Codable { let approved: Bool }
    private struct Saved: Decodable { let saved: Bool }

    private static let unavailable = "No harness is running for this repo: open it in the AgentOS app or run `agentos work`."

    private static func request(_ name: String, arguments: Data = Data("{}".utf8)) -> HarnessRequest {
        HarnessRequest(version: HarnessRequest.currentVersion, id: UUID(), command: .named(name, arguments: arguments),
                       actor: .human(NSUserName()))
    }

    private static func start(_ lock: StorageLock, handler: HarnessRequestHandler,
                              holder: String, version: String) async throws {
        try await withHangGuard("Start the harness request listener") {
            try await lock.startRequests(using: handler, holderKind: holder == "app" ? .app : .work,
                                         harnessVersion: version)
        }
    }

    private static func send(_ request: HarnessRequest, to repo: RepoStorage,
                             timeout: Duration = .seconds(15)) async throws -> HarnessReply {
        try await withHangGuard("Send \(request.id) to the harness") {
            try await HarnessRequestClient(storage: repo.directory, timeout: timeout).send(request)
        }
    }

    private static func expectNoHarness(_ request: HarnessRequest, at repo: RepoStorage,
                                        timeout: Duration = .seconds(15),
                                        sourceLocation: Testing.SourceLocation = #_sourceLocation) async throws {
        do {
            let reply = try await Self.send(request, to: repo, timeout: timeout)
            Issue.record("Expected a transport error, got \(reply)", sourceLocation: sourceLocation)
        } catch {
            try #require(error.localizedDescription == Self.unavailable, sourceLocation: sourceLocation)
        }
    }

    private static func result<T: Decodable>(_ type: T.Type, from reply: HarnessReply) throws -> T {
        let result: Data? = if case .result(let bytes) = reply.outcome { bytes } else { nil }
        return try JSONDecoder().decode(type, from: #require(result, "Unexpected reply: \(reply.outcome)"))
    }

    private static func requireReadOnly(_ file: URL) throws {
        let fd = open(file.path, O_WRONLY | O_CLOEXEC)
        let code = errno
        if fd >= 0 { close(fd) }
        try #require(fd == -1 && code == EACCES, "The client must be unable to open ledger.jsonl for writing")
    }

    private struct RepoStorage: Sendable {
        let root: URL
        var directory: URL { RepositoryStorage.directory(for: "r", in: root) }
        var socket: URL { directory.appending(path: "requests/harness.sock") }
        var ledger: URL { RepositoryStorage.ledgerStore(for: "r", in: root).fileURL }

        init() throws {
            var template = Array(URL.temporaryDirectory.appending(path: "303.XXXXXX").path.utf8CString)
            root = try template.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress, let path = mkdtemp(base) else { throw GH_303Tests.posixError() }
                return URL(fileURLWithPath: String(cString: path), isDirectory: true)
            }
        }

        func lock(_ holder: String, acquiredAt: Date = Date(timeIntervalSince1970: 1_767_430_293)) throws -> StorageLock {
            try RepositoryStorage.lock(for: "r", in: root, kind: holder == "app" ? .app : .work, now: { acquiredAt })
        }

        func remove() { try? FixtureFolder.remove(root) }
    }

    private final class HeldLedgerWriter: LedgerStore {
        private let reader: FileLedgerStore
        private let writer: FileHandle

        init(file: URL) throws {
            let fd = open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw GH_303Tests.posixError() }
            writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            reader = FileLedgerStore(fileURL: file)
            // Only the harness retains this file descriptor; every later open sees a read-only file.
            guard fchmod(fd, 0o400) == 0 else { throw GH_303Tests.posixError() }
        }

        func loadAll() throws -> [RecordedEvent] { try reader.loadAll() }

        func append(_ records: [RecordedEvent]) throws {
            var data = Data()
            for record in records {
                data.append(Hashing.canonicalJSON(record))
                data.append(0x0A)
            }
            try writer.write(contentsOf: data)
        }

        func synchronize() throws { try writer.synchronize() }
    }

    private final class Socket: Sendable {
        private let fd: Int32

        init(at url: URL, listening: Bool) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var address = sockaddr_un()
            let path = Array(url.path.utf8CString)
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            try #require(path.count <= capacity, "Fixture socket path too long: \(url.path)")
            let length = MemoryLayout<sockaddr_un>.size - capacity + path.count
            address.sun_len = UInt8(length)
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.map(UInt8.init(bitPattern:))) }

            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw GH_303Tests.posixError() }
            do {
                let bound = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(length)) }
                }
                guard bound == 0, chmod(url.path, 0o600) == 0,
                      fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
                      !listening || listen(fd, 4) == 0 else { throw GH_303Tests.posixError() }
                self.fd = fd
            } catch {
                close(fd)
                throw error
            }
        }

        deinit { close(fd) }

        func takeRequestLines() throws -> [Data] {
            let connection = try #require(try acceptPending(), "The client never connected to the silent listener")
            defer { close(connection) }
            var data = Data()
            try Self.readAvailable(from: connection, into: &data)
            try #require(data.last == 0x0A, "Expected a newline-terminated status request")
            return data.split(separator: 0x0A).map { Data($0) }
        }

        func reply(with lines: Data) async throws {
            var accepted: Int32?
            try await eventually("The client connects to the fake listener") {
                accepted = try acceptPending()
                return accepted != nil
            }
            let connection = try #require(accepted)
            let peer = FileHandle(fileDescriptor: connection, closeOnDealloc: true)
            defer { try? peer.close() }
            var enabled: Int32 = 1
            guard setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
            else { throw GH_303Tests.posixError() }

            var request = Data()
            try await eventually("The client sends a complete request line") {
                try Self.readAvailable(from: connection, into: &request)
                return request.contains(0x0A)
            }
            try peer.write(contentsOf: lines)
        }

        private static func readAvailable(from connection: Int32, into data: inout Data) throws {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = recv(connection, &buffer, buffer.count, MSG_DONTWAIT)
                if count < 0 && errno == EINTR { continue }
                if count == 0 || (count < 0 && errno == EAGAIN) { break }
                guard count > 0 else { throw GH_303Tests.posixError() }
                data.append(contentsOf: buffer.prefix(count))
                try #require(data.count <= 65_536, "Unexpectedly large request")
            }
        }

        func hasPendingConnection() throws -> Bool {
            guard let connection = try acceptPending() else { return false }
            close(connection)
            return true
        }

        private func acceptPending() throws -> Int32? {
            while true {
                let connection = accept(fd, nil, nil)
                if connection >= 0 { return connection }
                if errno == EAGAIN { return nil }
                if errno != EINTR { throw GH_303Tests.posixError() }
            }
        }
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
