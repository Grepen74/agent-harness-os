// One harness runs a repo at a time: the lease on the repo's remote says which, and pushes with --force-with-lease
// make taking it compare-and-swap. Real git, with a bare repo as the remote and a clone per Mac.
@testable import AgentOSAdapters
import AgentOSCore
import Foundation
import Testing

@Suite struct RepositoryLeaseTests {
    static let macA = RepositoryLease.Holder(id: "aaaa", machine: "Mac A")
    static let macB = RepositoryLease.Holder(id: "bbbb", machine: "Mac B")

    @Test func aSecondHarnessFindsTheRepoRunElsewhereUntilTheFirstGivesItBack() async throws {
        let repo = try await Remote()
        defer { repo.remove() }
        let a = try await repo.lease(Self.macA)
        let b = try await repo.lease(Self.macB)

        #expect(await a.hold() == .held)
        #expect(await a.hold() == .held)
        guard case .heldElsewhere(let holder, _) = await b.hold() else { Issue.record("Mac B ran too"); return }
        #expect(holder == Self.macA)

        await a.release()
        #expect(!(await a.isHeld))
        #expect(await b.hold() == .held)
        guard case .heldElsewhere(let other, _) = await a.hold() else { Issue.record("Mac A took it back"); return }
        #expect(other == Self.macB)
    }

    @Test func aLeaseNotRenewedForLongMayBeTakenAndItsHolderFindsOut() async throws {
        let repo = try await Remote()
        defer { repo.remove() }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let a = try await repo.lease(Self.macA, at: start)
        let b = try await repo.lease(Self.macB, at: start.addingTimeInterval(14 * 60))
        #expect(await a.hold() == .held)
        guard case .heldElsewhere = await b.hold() else { Issue.record("taken before it expired"); return }

        let later = try await repo.lease(Self.macB, at: start.addingTimeInterval(16 * 60))
        #expect(await later.hold() == .held, "Mac A's Mac was off: its lease expired")
        await a.renew()
        #expect(!(await a.isHeld))
        #expect(await a.lastHolderElsewhere == Self.macB)
    }

    @Test func aPersonCanTakeOverAtOnce() async throws {
        let repo = try await Remote()
        defer { repo.remove() }
        let a = try await repo.lease(Self.macA)
        let b = try await repo.lease(Self.macB)
        #expect(await a.hold() == .held)

        try await b.takeOver()
        #expect(await b.isHeld)
        #expect(await b.hold() == .held)
        await a.renew()
        #expect(!(await a.isHeld), "Mac A stops at its next renewal")
        guard case .heldElsewhere(let holder, _) = await a.hold() else { Issue.record("Mac A kept running"); return }
        #expect(holder == Self.macB)
        await a.release()
        #expect(await b.hold() == .held, "a harness that lost the lease doesn't give back the other's")
    }

    @Test func theSameHarnessKeepsItsLeaseAcrossSessions() async throws {
        let repo = try await Remote()
        defer { repo.remove() }
        let first = try await repo.lease(Self.macA)
        #expect(await first.hold() == .held)
        let next = try await repo.lease(Self.macA)
        #expect(await next.hold() == .held)
    }

    @Test func aRemoteThatCantBeReachedIsUnknownNotHeld() async throws {
        let repo = try await Remote()
        defer { repo.remove() }
        let a = try await repo.lease(Self.macA)
        try FileManager.default.removeItem(at: repo.origin)
        guard case .unknown = await a.hold() else { Issue.record("held without a remote"); return }
        #expect(!(await a.isHeld))
    }

    @Test func aRepoWithoutTheRemoteHasNoLease() async throws {
        let repo = try await Remote()
        defer { repo.remove() }
        let clone = try await repo.clone()
        try await Remote.git(["remote", "remove", "origin"], in: clone)
        #expect(await RepositoryLease.forRepository(at: clone, storage: repo.directory.appending(path: "storage")) == nil)
        let lease = await RepositoryLease.forRepository(at: try await repo.clone(), storage: repo.directory.appending(path: "s"))
        #expect(lease != nil)
        let id = try String(contentsOf: repo.directory.appending(path: "s/harness-id"), encoding: .utf8)
        #expect(!id.isEmpty, "the harness keeps its id for the next launch")
    }

    @Test func aPushThatLandedButSeemedToFailIsStillThisHarnesssLease() async throws {
        let repo = try await Remote()
        defer { repo.remove() }
        let clone = try await repo.clone()
        let landsButFails = Flag()
        let a = RepositoryLease(holder: Self.macA, renewEvery: nil) { arguments, environment in
            let output = try await Remote.git(arguments, in: clone, environment: environment)
            if arguments.first == "push", await landsButFails.take() { throw AgentFailure("git push: timed out") }
            return output
        }
        #expect(await a.hold() == .held)
        await landsButFails.set()
        await a.renew()
        #expect(await a.isHeld, "a renewal that may have failed keeps the lease until it expires")
        await a.renew()
        #expect(await a.isHeld, "the lease on the remote is this harness's own newer commit")
        await landsButFails.set()
        await a.renew()
        await a.release()
        #expect(try await repo.leaseOnRemote() == nil, "given back although this harness lost track of its commit")
        let b = try await repo.lease(Self.macB)
        #expect(await b.hold() == .held)
    }

    @Test func objectIDsAreFoundAmongGitsWarnings() throws {
        let id = String(repeating: "a1", count: 20)
        #expect(try RepositoryLease.objectID(in: "warning: something\n\(id)\n") == id)
        #expect(throws: AgentFailure.self) { try RepositoryLease.objectID(in: "fatal: no") }
        let listing = "warning: x\n\(id)\trefs/agentos/lease-seen\n\(id)\trefs/agentos/lease\n"
        #expect(RepositoryLease.objectID(in: listing, ref: RepositoryLease.ref) == id)
        #expect(RepositoryLease.objectID(in: "", ref: RepositoryLease.ref) == nil)
    }

    private actor Flag {
        private var on = false
        func set() { on = true }
        func take() -> Bool { defer { on = false }; return on }
    }

    @Test func theLeaseSaysWhoAndWhen() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let message = RepositoryLease.message(for: Self.macA, at: date)
        let lease = RepositoryLease.parse(message, commit: "c")
        #expect(lease?.holder == Self.macA)
        #expect(lease?.renewed == date)
        #expect(RepositoryLease.parse("something else", commit: "c") == nil)
    }

    /// A bare remote with one commit, and clones of it.
    struct Remote {
        let directory = FileManager.default.temporaryDirectory.appending(path: "agentos-lease-\(UUID().uuidString)")
        var origin: URL { directory.appending(path: "origin.git") }

        init() async throws {
            let seed = directory.appending(path: "seed")
            try FileManager.default.createDirectory(at: seed, withIntermediateDirectories: true)
            try await Self.git(["init", "-q", "-b", "main"], in: seed)
            try "hello".write(to: seed.appending(path: "README.md"), atomically: true, encoding: .utf8)
            try await Self.git(["add", "."], in: seed)
            try await Self.git(["-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "seed"], in: seed)
            try await Self.git(["clone", "-q", "--bare", seed.path, origin.path], in: directory)
        }

        func clone() async throws -> URL {
            let clone = directory.appending(path: "clone-\(UUID().uuidString.prefix(8))")
            try await Self.git(["clone", "-q", origin.path, clone.path], in: directory)
            return clone
        }

        func lease(_ holder: RepositoryLease.Holder, at date: Date? = nil) async throws -> RepositoryLease {
            let clone = try await clone()
            return RepositoryLease(holder: holder, renewEvery: nil, now: { date ?? Date() }) { arguments, environment in
                try await Self.git(arguments, in: clone, environment: environment)
            }
        }

        func leaseOnRemote() async throws -> String? {
            RepositoryLease.objectID(in: try await Self.git(["ls-remote", origin.path, RepositoryLease.ref], in: directory),
                                     ref: RepositoryLease.ref)
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }

        @discardableResult
        static func git(_ arguments: [String], in directory: URL, environment: [String: String] = [:]) async throws -> String {
            let result = try await ProcessRunner.run("/usr/bin/env", ["git"] + arguments, in: directory,
                                                     timeout: .seconds(60), environmentPolicy: .harness, environment: environment)
            guard result.status == 0 else { throw AgentFailure("git \(arguments.first ?? ""): \(result.output)") }
            return result.output
        }
    }
}
