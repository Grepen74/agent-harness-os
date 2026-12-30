// API contract: Reconciler.runRound(waitForAgents:) persists
// EventKind.unreliableTestDiagnosed(suites: [String], landing: String) on the affected LedgerEvent.node.
// The landing identifies the checked candidate commit for a single node or the Ledger's batch name
// for a batch. Read the typed event back through Ledger.allRecords() after reopening its store.
// No criteria are source-only.

import AgentOSAdapters
import AgentOSCore
import Foundation
import Testing

@Suite struct GH_251Tests {
    @Test
    func aSingleLandingThatPassesQuietlyRecordsTheOriginalFailingSuites() async throws {
        let suites = ["ExistingClockTests", "ExistingQueueTests"]
        let result = try await Fixture.run(
            leaves: [Self.single], full: [.failure(suites), .success]
        )

        try Self.expectLanded(Self.single, in: result)
        let comments = result.comments[Self.single.id, default: []]
        for suite in suites {
            #expect(comments.contains { $0.contains("Unreliable test:") && $0.contains(suite) })
        }
        let recorded = result.diagnosis(for: Self.single.id)
        let diagnosis = try #require(recorded, "A single landing that passes quietly must record a diagnosis")
        #expect(diagnosis.suites.sorted() == suites.sorted())
        #expect(diagnosis.landing == Self.single.candidate)
    }

    @Test
    func anUnderLoadEscalationRecordsSuitesFromBothFailedFullChecks() async throws {
        let initial = ["ExistingClockTests", "ExistingQueueTests"]
        let quiet = ["ExistingQueueTests", "ExistingStorageTests"]
        let result = try await Fixture.run(
            leaves: [Self.single], full: [.failure(initial), .failure(quiet)],
            baseline: .failure(["BaselineOnlyTests"])
        )

        let node = try #require(result.state.nodes[Self.single.id])
        let reason = try #require(node.flags[.escalated])
        #expect(reason.contains("Unreliable tests or interference under load"))
        #expect(reason.contains("No failed attempt counted"))
        #expect(reason.contains("harness:retry"))
        #expect(node.phase == .landing)
        #expect(node.landedCommit == nil)
        #expect(node.failedAttempts == Self.single.priorAttempts)
        let comments = result.comments[Self.single.id, default: []]
        #expect(comments.contains { $0.contains("Unreliable tests or interference under load") })
        #expect(!comments.contains { $0.contains("Landed on") })

        let recorded = result.diagnosis(for: Self.single.id)
        let diagnosis = try #require(recorded, "Under-load escalation must record a diagnosis even without a merge")
        #expect(diagnosis.suites.sorted() == Set(initial + quiet).sorted())
        #expect(diagnosis.landing == Self.single.candidate)
    }

    @Test(arguments: [false, true])
    func aBatchThatPassesQuietlyRecordsTheFirstCheckSuitesForEachMember(waitsToLand: Bool) async throws {
        let members = [Self.single, Self.second]
        let suites = [Self.single.suite, "ExistingClockTests"]
        let result = try await Fixture.run(
            leaves: members, full: [.failure(suites), .success], waitsToLand: waitsToLand
        )

        let batch = try #require(result.records.compactMap { record -> LandingBatchCheck? in
            guard case .landingBatchChecked(let check) = record.event.kind, check.passed else { return nil }
            return check
        }.first, "The candidates must pass as a batch, not as single landings")
        #expect(Set(batch.nodes) == Set(members.map(\.id)))
        for member in members {
            if waitsToLand {
                let node = try #require(result.state.nodes[member.id])
                #expect(node.phase == .landing)
                #expect(node.landedCommit == nil)
                #expect(node.flags[.escalated] == nil)
                #expect(node.failedAttempts == member.priorAttempts)
                #expect(result.comments[member.id, default: []].contains { $0.contains("Waiting to land") })
            } else {
                try Self.expectLanded(member, in: result, batch: batch.name)
            }
        }

        let diagnoses = result.diagnoses
        try #require(diagnoses.count == members.count, "Record exactly one diagnosis per batch member")
        #expect(Set(diagnoses.map(\.node)) == Set(members.map { Optional($0.id) }))
        for diagnosis in diagnoses {
            #expect(diagnosis.suites.sorted() == suites.sorted())
            #expect(diagnosis.landing == batch.name)
        }
    }

    @Test
    func aCleanFirstCheckLandsWithoutAQuietRerunDiagnosis() async throws {
        let result = try await Fixture.run(leaves: [Self.single], full: [.success])

        let node = try #require(result.state.nodes[Self.single.id])
        #expect(node.landedCommit == Self.single.candidate)
        #expect(node.failedAttempts == Self.single.priorAttempts)
        #expect(result.diagnoses.isEmpty)
        #expect(!result.comments[Self.single.id, default: []].contains { $0.contains("Unreliable test:") })
    }

    @Test
    func aLedgerFromBeforeDiagnosesStillReplaysItsLandedWorkAndFailedAttempts() async throws {
        let root = try Fixture.makeDirectory()
        defer { Fixture.removeDirectory(root) }
        let store = FileLedgerStore(fileURL: root.appending(path: "historical-ledger.jsonl"))
        try Data(Self.historicalLedger.utf8).write(to: store.fileURL)

        let ledger = try Ledger(store: store)

        #expect(await ledger.verifyChain().isIntact)
        let node = try #require(await ledger.workingState().node(forTicket: "OLD-251"))
        #expect(node.phase == .proven)
        #expect(node.landedCommit == "legacy-landing-tip")
        #expect(node.failedAttempts == 1)
    }

    private static let single = Fixture.Leaf(ticket: "DEMO-1", priorAttempts: 1)
    private static let second = Fixture.Leaf(ticket: "DEMO-2", priorAttempts: 2)

    private static func expectLanded(_ leaf: Fixture.Leaf, in result: Fixture.Result, batch: String? = nil) throws {
        let node = try #require(result.state.nodes[leaf.id])
        #expect(node.phase == .proven)
        #expect(node.landedCommit == leaf.candidate)
        #expect(node.flags[.escalated] == nil)
        #expect(node.failedAttempts == leaf.priorAttempts)
        let comments = result.comments[leaf.id, default: []]
        #expect(comments.contains { $0.contains("Landed on") && $0.contains(leaf.candidate.prefix(8)) })
        if let batch {
            #expect(comments.contains { $0.contains("Unreliable test:") && $0.contains(batch) })
        } else {
            #expect(comments.contains { $0.contains("Unreliable test:") })
        }
    }

    // Frozen JSONL in the ledger format that predates the new event; do not encode it using today's types.
    private static let historicalLedger = #"""
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000001","kind":{"nodeCreated":{"spec":{"acceptanceCriteria":["Legacy acceptance"],"dependsOn":[],"id":"legacy-leaf","intent":"Legacy work","kind":"leaf","profile":"simple-app","title":"Legacy work","touches":["Engine"]},"ticket":"OLD-251"}},"node":"legacy-leaf"},"hash":"b639e1d4e1e9879c8abb7de2578e8592d6f80c1a1a47e37e98859e772b6e01c9","position":0,"previousHash":"0000000000000000000000000000000000000000000000000000000000000000"}
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000002","kind":{"attemptFailed":{"summary":"Prior implementation failed"}},"node":"legacy-leaf"},"hash":"1607ffe44f06fd56374200d507a1d2750599a570fda38d37d51e6b12426122d2","position":1,"previousHash":"b639e1d4e1e9879c8abb7de2578e8592d6f80c1a1a47e37e98859e772b6e01c9"}
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000003","kind":{"landed":{"commit":"legacy-landing-tip"}},"node":"legacy-leaf"},"hash":"3d8e0ff3b384961ca1ca8a10509715edc0f0f878746d75f50247f98d2e2b6ddc","position":2,"previousHash":"1607ffe44f06fd56374200d507a1d2750599a570fda38d37d51e6b12426122d2"}
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000004","kind":{"phaseChanged":{"to":"proven"}},"node":"legacy-leaf"},"hash":"f6c542f26026ec784dfe5061f4a71668aff64b7e6788365ebe796c823d43e9f8","position":3,"previousHash":"3d8e0ff3b384961ca1ca8a10509715edc0f0f878746d75f50247f98d2e2b6ddc"}
    """#
}
