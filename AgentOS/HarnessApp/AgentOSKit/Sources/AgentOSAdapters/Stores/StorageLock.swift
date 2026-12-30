import AgentOSCore
import Darwin
import Foundation
import Synchronization

/// An exclusive `flock` on `<storage>/harness.lock` keeps two harnesses from forking the same ledger.
/// The file stays in place; the OS releases the lock when its holder exits.
public final class StorageLock: Sendable {
    public enum HolderKind: Codable, Equatable, Sendable {
        case app
        case work
        case other(String)
    }

    public struct HolderRecord: Codable, Equatable, Sendable {
        public let kind: HolderKind
        public let pid: Int32
        public let acquiredAt: Date

        fileprivate var description: String {
            let name = switch kind {
            case .app: "the AgentOS app"
            case .work: "agentos work"
            case .other(let name): name
            }
            return "\(name) (pid \(pid), since \(acquiredAt.formatted(date: .abbreviated, time: .shortened)))"
        }
    }

    public struct Busy: Error, CustomStringConvertible {
        public let directory: URL
        /// The recorded process that holds the lock, if its details are available.
        public let holder: String?

        public var description: String {
            let owner = holder ?? "another AgentOS process"
            return "This repo is locked by \(owner). Close the repo there or stop that command, then rescan or try again."
        }
    }

    public let holderRecord: HolderRecord
    public var acquiredAt: Date { holderRecord.acquiredAt }

    public typealias RequestHolderKind = HolderKind

    private struct Held {
        let descriptor: Int32
        var requests: HarnessRequestSocket?
    }

    private let directory: URL
    private let held: Mutex<Held?>

    public init(directory: URL, kind: HolderKind = .other(ProcessInfo.processInfo.processName),
                now: () -> Date = { .now }) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(Self.lockFile(in: directory).path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            guard code == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            let holder = try? Self.readHolderRecord(in: directory)
            throw Busy(directory: directory, holder: holder?.description)
        }
        let record = HolderRecord(kind: kind, pid: getpid(), acquiredAt: now())
        do {
            var note = try JSONEncoder().encode(record)
            note.append(0x0A)
            // Publish the whole line before trimming the old tail. Replacing the inode would break flock.
            let written = note.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, 0) }
            guard written == note.count else {
                throw POSIXError(written < 0 ? POSIXErrorCode(rawValue: errno) ?? .EIO : .EIO)
            }
            guard ftruncate(descriptor, off_t(note.count)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            flock(descriptor, LOCK_UN)
            close(descriptor)
            throw error
        }
        self.holderRecord = record
        self.directory = directory
        self.held = Mutex(Held(descriptor: descriptor))
    }

    /// Reads the last published record without acquiring the lock; it does not establish liveness.
    public static func readHolderRecord(in directory: URL) throws -> HolderRecord {
        let note = try Data(contentsOf: lockFile(in: directory))
        return try JSONDecoder().decode(HolderRecord.self, from: note.prefix { $0 != 0x0A })
    }

    private static func lockFile(in directory: URL) -> URL {
        directory.appending(path: "harness.lock")
    }

    /// Publishes the endpoint only while this lock is held. A reopened ledger can supply a new handler.
    public func startRequests(using handler: HarnessRequestHandler, holderKind: HolderKind,
                              harnessVersion: String) async throws {
        try await startRequests(using: handler, holderKind: holderKind, harnessVersion: harnessVersion,
                                peerUID: HarnessRequestSocket.effectivePeerUID)
    }

    public func startRequests(using handler: HarnessRequestHandler, holderKind: HolderKind,
                              harnessVersion: String, peerUID: @escaping @Sendable (Int32) throws -> uid_t) async throws {
        struct Status: Encodable {
            let holderKind: String
            let pid: Int32
            let acquiredAt: Date
            let harnessVersion: String
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let kind = switch holderKind {
        case .app: "app"
        case .work: "work"
        case .other(let name): name
        }
        let status = try encoder.encode(Status(holderKind: kind, pid: holderRecord.pid,
                                               acquiredAt: acquiredAt, harnessVersion: harnessVersion))
        await handler.registerReadOnly("status") { _, _ in .result(status) }
        try held.withLock { held in
            guard let current = held else { throw POSIXError(.EBADF) }
            if let requests = current.requests {
                requests.use(handler, peerUID: peerUID)
            } else {
                held?.requests = try HarnessRequestSocket(directory: directory, handler: handler, peerUID: peerUID)
            }
        }
    }

    /// Lets another window or app open the repo. Also done when the lock goes away.
    public func release() {
        held.withLock { held in
            // Unlocked explicitly: the lock belongs to the open file, and a process this one is starting at the same
            // moment shares it until its exec drops the descriptor. Closing alone would leave the repo locked till then.
            if let current = held {
                current.requests?.stop()
                flock(current.descriptor, LOCK_UN)
                close(current.descriptor)
            }
            held = nil
        }
    }

    deinit { release() }
}
