// Expected API: RepositoryStorage.lock(for:in:kind:now:) takes a lock as .app or .work
// and returns a StorageLock with a holderRecord (kind, PID and acquisition time).
// StorageLock.readHolderRecord(in:) reads the persisted record without taking the lock.
// The app presents StorageLock.Busy.description; `agentos work` prints it and exits 1.
// Diff-only criterion 5: real-repo-mode.md describes the busy message and automatic dead-holder recovery.

import AgentOSAdapters
import AgentOSTestSupport
import Darwin
import Foundation
import Testing

@Suite struct GH_295Tests {
    private static let appAcquiredAt = Date(timeIntervalSince1970: 1_736_790_600)

    @Test func aSecondAppGetsTheHolderNamePIDTimeAndRetryAdvice() throws {
        let directory = try WorkFixture.scratch()
        defer { WorkFixture.remove(directory) }
        let app = try RepositoryStorage.lock(for: "repo", in: directory, kind: .app, now: { Self.appAcquiredAt })
        defer { app.release() }

        let failure = #expect(throws: StorageLock.Busy.self) {
            try RepositoryStorage.lock(for: "repo", in: directory, kind: .app)
        }

        let message = try #require(failure?.description)
        Self.expectHolder(in: message, name: "the AgentOS app", pid: getpid(), since: Self.appAcquiredAt)
        let advice = message.lowercased()
        #expect(advice.contains("close") || advice.contains("quit"), "\(message)")
        #expect(advice.contains("rescan") || advice.contains("retry") || advice.contains("try again"), "\(message)")
    }

    @Test func workPrintsTheMatchingBusyMessageAndExitsOneWhenTheAppHoldsTheLock() async throws {
        let fixture = try await WorkFixture.make()
        defer { fixture.remove() }
        let app = try fixture.openAsApp(now: { Self.appAcquiredAt })
        defer { app.release() }
        let appFailure = #expect(throws: StorageLock.Busy.self) { try fixture.openAsApp() }
        let expectedMessage = try #require(appFailure?.description)

        let result = try await fixture.runWork()

        #expect(result.status == 1, "\(result.output)")
        #expect(result.output.contains(expectedMessage), "\(result.output)")
        Self.expectHolder(in: result.output, name: "the AgentOS app", pid: getpid(), since: Self.appAcquiredAt)
    }

    @Test func appContentionNamesTheRunningWorkCommandItsPIDAndAcquisitionTime() async throws {
        let fixture = try await WorkFixture.make()
        defer { fixture.remove() }
        try await fixture.withHoldingWork { child in
            let failure = #expect(throws: StorageLock.Busy.self) { try fixture.openAsApp() }
            let message = try #require(failure?.description)
            let holder = try StorageLock.readHolderRecord(in: fixture.storage)

            #expect(holder.kind == .work)
            #expect(holder.pid == child.pid)
            Self.expectHolder(in: message, name: "agentos work", pid: child.pid, since: holder.acquiredAt)
        }
    }

    @Test func aKilledHolderLeavesAFileThatTheNewHolderTakesOverAndUpdates() async throws {
        let fixture = try await WorkFixture.make()
        defer { fixture.remove() }
        try await fixture.withHoldingWork { child in
            let previous = try StorageLock.readHolderRecord(in: fixture.storage)
            #expect(previous.kind == .work)
            #expect(previous.pid == child.pid)

            try await child.killAndWait()
            try #require(child.process.terminationReason == .uncaughtSignal)
            try #require(child.process.terminationStatus == SIGKILL)
            try #require(FileManager.default.fileExists(atPath: fixture.storage.appending(path: "harness.lock").path))

            let replacement = try fixture.openAsApp(now: { Self.appAcquiredAt })
            defer { replacement.release() }

            let persisted = try StorageLock.readHolderRecord(in: fixture.storage)
            #expect(persisted.kind == .app)
            #expect(persisted.pid == getpid())
            #expect(persisted.acquiredAt == Self.appAcquiredAt)
        }
    }

    @Test(arguments: [StorageLock.HolderKind.app, .work])
    func theHolderCanReadItsOwnKindPIDAndAcquisitionTime(kind: StorageLock.HolderKind) throws {
        let directory = try WorkFixture.scratch()
        defer { WorkFixture.remove(directory) }
        let lock = try RepositoryStorage.lock(for: "repo", in: directory, kind: kind, now: { Self.appAcquiredAt })
        defer { lock.release() }

        #expect(lock.holderRecord.kind == kind)
        #expect(lock.holderRecord.pid == getpid())
        #expect(lock.holderRecord.acquiredAt == Self.appAcquiredAt)
    }

    private static func expectHolder(in message: String, name: String, pid: Int32, since: Date,
                                     sourceLocation: Testing.SourceLocation = #_sourceLocation) {
        #expect(message.contains(name), "\(message)", sourceLocation: sourceLocation)
        #expect(message.range(of: "\\bpid\\D*\\b\(pid)\\b", options: [.caseInsensitive, .regularExpression]) != nil,
                "\(message)", sourceLocation: sourceLocation)
        let date = since.formatted(date: .abbreviated, time: .shortened)
        #expect(message.contains(date), "Expected \(date) in \(message)", sourceLocation: sourceLocation)
    }
}
