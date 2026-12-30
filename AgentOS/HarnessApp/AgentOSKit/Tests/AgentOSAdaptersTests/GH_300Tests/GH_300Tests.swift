// API contract: StorageLock.startRequests(using:holderKind:harnessVersion:) serves the shared handler
// at requests/harness.sock; an overload accepts a peerUID lookup so tests can supply credentials.
// JSON lines carry the shared request ID and actor, named arguments, and a result or rejection.reason.
// HarnessRequestHandler.registerRecorded(_:perform:) mirrors registerReadOnly(_:perform:), but saves
// successful commands as requestRecorded events under the verified human. All criteria are behavioral.

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Darwin
import Dispatch
import Foundation
import Testing

@Suite struct GH_300Tests {
    @Test(arguments: [true, false])
    func aReplayOnTheSameOrAnotherConnectionReturnsOneExecution(reuseConnection: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let counter = await fixture.registerCounter()
        try await fixture.start()
        let request = fixture.request("gh300-count")

        let first: HarnessReply
        let replay: HarnessReply
        if reuseConnection {
            let replies = try await UnixPeer.exchange([request, request], at: fixture.socket)
            first = replies[0]
            replay = replies[1]
        } else {
            first = try await fixture.send(request)
            replay = try await fixture.send(request)
        }

        #expect(first.id == request.id)
        #expect(try Self.result(Count.self, from: first) == Count(executions: 1))
        #expect(replay == first)
        #expect(await counter.executions == 1)

        let distinct = fixture.request("gh300-count")
        let next = try await fixture.send(distinct)
        #expect(try Self.result(Count.self, from: next) == Count(executions: 2),
                "Deduplication must key on the request ID, not the command or connection.")
    }

    @Test func aClaimedActorMustMatchThePeersLoginEvenForAReplay() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let counter = await fixture.registerCounter()
        try await fixture.start()
        let legitimate = fixture.request("gh300-count")
        let mismatch = HarnessRequest(version: legitimate.version, id: legitimate.id, command: legitimate.command,
                                      actor: .human(fixture.login + "-not-the-peer"))

        try Self.expectIdentityRejection(await fixture.send(mismatch))
        #expect(await counter.executions == 0)

        let accepted = try await fixture.send(legitimate)
        #expect(try Self.result(Count.self, from: accepted) == Count(executions: 1))

        try Self.expectIdentityRejection(await fixture.send(mismatch))
        #expect(await counter.executions == 1)
    }

    @Test func aDifferentUIDIsRejectedEvenWhenTheClaimedActorMatchesIt() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let counter = await fixture.registerCounter()
        let uid: uid_t = geteuid() == 0 ? 1 : 0
        let otherLogin = try Self.login(for: uid)
        try #require(otherLogin != fixture.login)
        try await fixture.start(peerUID: { descriptor in
            var actualUID: uid_t = 0
            var actualGID: gid_t = 0
            guard getpeereid(descriptor, &actualUID, &actualGID) == 0 else { throw UnixPeer.error() }
            return uid
        })

        // Trying both names distinguishes a UID check from either checking only the login or ignoring the lookup.
        for login in [otherLogin, fixture.login] {
            let request = fixture.request("gh300-count", actor: .human(login))
            try Self.expectIdentityRejection(await fixture.send(request))
            #expect(await counter.executions == 0)
        }
    }

    @Test func registeredRecordedCommandIsAuditedAsThePeerButStatusIsNot() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        await fixture.handler.registerRecorded("gh300-record") { arguments, person in
            guard person == fixture.login else { return .rejected("Unexpected person: \(person)") }
            return .result(arguments)
        }
        try await fixture.start()
        let input = Count(executions: 42)
        let request = fixture.request("gh300-record", arguments: try JSONEncoder().encode(input))

        let recorded = try await fixture.send(request)
        #expect(try Self.result(Count.self, from: recorded) == input)

        let events = try fixture.ledgerEvents()
        let matching = events.filter { event in
            if case .requestRecorded(let id, _, _) = event.kind { return id == request.id }
            return false
        }
        try #require(matching.count == 1, "Expected one saved request record for \(request.id).")
        let audit = try #require(matching.first)
        #expect(audit.by == .human(fixture.login))
        guard case .requestRecorded(_, .named(let name, let arguments), let result) = audit.kind else {
            Issue.record("Expected the registered named command in the request record.")
            return
        }
        #expect(name == "gh300-record")
        #expect(try JSONDecoder().decode(Count.self, from: arguments) == input)
        #expect(try JSONDecoder().decode(Count.self, from: result) == input)

        let status = fixture.request("status")
        let readOnly = try await fixture.send(status)
        #expect(try Self.result(Status.self, from: readOnly).holderKind == "work")
        #expect(try fixture.ledgerEvents().map(\.id) == events.map(\.id),
                "Getting status must not add a ledger record.")
    }

    private struct Count: Codable, Equatable {
        let executions: Int
    }

    private struct Status: Decodable {
        let holderKind: String
    }

    private actor Counter {
        private(set) var executions = 0

        func run() -> HarnessReply.Outcome {
            executions += 1
            return .result(Data("{\"executions\":\(executions)}".utf8))
        }
    }

    private struct Fixture: Sendable {
        let login: String
        let directory: URL
        let lock: StorageLock
        let handler: HarnessRequestHandler
        let store: FileLedgerStore
        var socket: URL { directory.appending(path: "requests/harness.sock") }

        init() throws {
            login = try GH_300Tests.login(for: geteuid())
            var template = Array(URL.temporaryDirectory.appending(path: "gh300.XXXXXX").path.utf8CString)
            directory = try template.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress, let path = mkdtemp(base) else { throw UnixPeer.error() }
                return URL(fileURLWithPath: String(cString: path), isDirectory: true)
            }
            do {
                lock = try StorageLock(directory: directory)
                store = FileLedgerStore(fileURL: directory.appending(path: "ledger.jsonl"))
                handler = try HarnessRequestHandler(ledger: Ledger(store: store)) { _, _ in
                    .rejected("No built-in operation in this fixture.")
                }
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }

        func start(peerUID: (@Sendable (Int32) throws -> uid_t)? = nil) async throws {
            try await withHangGuard("Starting the request listener") {
                if let peerUID {
                    try await lock.startRequests(using: handler, holderKind: .work,
                                                 harnessVersion: "300-test", peerUID: peerUID)
                } else {
                    try await lock.startRequests(using: handler, holderKind: .work, harnessVersion: "300-test")
                }
            }
        }

        func close() {
            lock.release()
            try? FileManager.default.removeItem(at: directory)
        }

        func registerCounter() async -> Counter {
            let counter = Counter()
            await handler.registerReadOnly("gh300-count") { _, _ in await counter.run() }
            return counter
        }

        func request(_ name: String, arguments: Data = Data("{}".utf8), actor: Participant? = nil) -> HarnessRequest {
            HarnessRequest(version: HarnessRequest.currentVersion, id: UUID(), command: .named(name, arguments: arguments),
                           actor: actor ?? .human(login))
        }

        func send(_ request: HarnessRequest) async throws -> HarnessReply {
            let reply = try await UnixPeer.exchange([request], at: socket)[0]
            #expect(reply.id == request.id)
            return reply
        }

        func ledgerEvents() throws -> [LedgerEvent] {
            try store.loadAll().map(\.event)
        }
    }

    private static func login(for uid: uid_t) throws -> String {
        var entry = passwd()
        var found: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16_384)
        return try buffer.withUnsafeMutableBufferPointer { buffer in
            let error = getpwuid_r(uid, &entry, buffer.baseAddress, buffer.count, &found)
            guard error == 0 else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
            try #require(found != nil && entry.pw_name != nil, "No login name for UID \(uid).")
            return String(cString: entry.pw_name)
        }
    }

    private static func result<T: Decodable>(_ type: T.Type, from reply: HarnessReply) throws -> T {
        guard case .result(let bytes) = reply.outcome else {
            throw UnixPeer.Failure("Expected a command result; got \(reply.outcome).")
        }
        return try JSONDecoder().decode(type, from: bytes)
    }

    private static func expectIdentityRejection(_ reply: HarnessReply,
                                                 at location: Testing.SourceLocation = #_sourceLocation) throws {
        let reason: String? = switch reply.outcome {
        case .rejected(let reason): reason
        case .result: nil
        }
        let text = try #require(reason, "Expected an identity rejection, got \(reply.outcome).", sourceLocation: location)
        let identityTerms = ["uid", "user", "owner", "actor", "peer", "login", "identity", "credential", "account", "permission"]
        #expect(identityTerms.contains { text.lowercased().contains($0) },
                "Expected an identity rejection reason, got: \(text)", sourceLocation: location)
    }
}

private enum UnixPeer {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func error() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    static func exchange(_ requests: [HarnessRequest], at socket: URL) async throws -> [HarnessReply] {
        try await withHangGuard("Exchanging JSON lines with the harness socket") {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(with: Result {
                        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
                        guard fd >= 0 else { throw error() }
                        defer { Darwin.close(fd) }
                        try configure(fd)
                        try connect(fd, path: socket.path)
                        return try requests.map { request in
                            try write(request, to: fd)
                            return try readReply(from: fd)
                        }
                    })
                }
            }
        }
    }

    private static func configure(_ fd: Int32) throws {
        var noSignal: Int32 = 1
        var timeout = timeval(tv_sec: Int(HangGuard.seconds), tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0
        else { throw error() }
    }

    private static func connect(_ fd: Int32, path: String) throws {
        var address = sockaddr_un()
        let bytes = Array(path.utf8) + [0]
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count <= capacity else { throw Failure("Unix socket path is too long: \(path)") }
        let length = MemoryLayout<sockaddr_un>.size - capacity + bytes.count
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard Darwin.connect(fd, $0, socklen_t(length)) == 0 else {
                    throw Failure("Couldn't connect to the harness request socket: \(error())")
                }
            }
        }
    }

    private static func write(_ request: HarnessRequest, to fd: Int32) throws {
        guard case .named(let name, let arguments) = request.command else {
            throw Failure("This test peer only sends named commands.")
        }
        var line = try JSONSerialization.data(withJSONObject: [
            "version": request.version,
            "id": request.id.uuidString,
            "command": ["name": name, "arguments": try JSONSerialization.jsonObject(with: arguments)],
            "actor": try JSONSerialization.jsonObject(with: JSONEncoder().encode(request.actor)),
        ])
        line.append(0x0A)
        try line.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw Failure("Expected a nonempty request line.") }
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.send(fd, base.advanced(by: sent), bytes.count - sent, 0)
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else { throw error() }
                guard count > 0 else { throw Failure("Socket closed while sending request.") }
                sent += count
            }
        }
    }

    private static func readReply(from fd: Int32) throws -> HarnessReply {
        var line = Data()
        while line.count < 65_536 {
            var byte: UInt8 = 0
            let count = Darwin.recv(fd, &byte, 1, 0)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw error() }
            guard count > 0 else { throw Failure("Socket closed without a newline-terminated reply.") }
            if byte == 0x0A { return try decodeReply(line) }
            line.append(byte)
        }
        throw Failure("No newline in the first 64 KiB of the socket reply.")
    }

    private static func decodeReply(_ line: Data) throws -> HarnessReply {
        guard let json = try JSONSerialization.jsonObject(with: line) as? [String: Any],
              let idText = json["id"] as? String, let id = UUID(uuidString: idText) else {
            throw Failure("Expected a JSON reply with a request ID.")
        }
        switch (json["result"], json["rejection"]) {
        case (let result?, nil):
            let bytes = try JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed, .sortedKeys])
            return HarnessReply(id: id, outcome: .result(bytes))
        case (nil, let rejection as [String: Any]):
            guard let reason = rejection["reason"] as? String else {
                throw Failure("Expected a rejection reason.")
            }
            return HarnessReply(id: id, outcome: .rejected(reason))
        default:
            throw Failure("Expected exactly one of result or rejection.")
        }
    }
}
