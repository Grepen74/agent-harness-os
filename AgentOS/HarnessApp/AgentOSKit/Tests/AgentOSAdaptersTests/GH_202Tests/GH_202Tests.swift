// Expected API: AgentRunRecording.current?.record(guardHit:) reports one effective deny or warn.
// EventKind.guardHitRecorded(run:hit:) persists it with the node and run; GuardHit carries rule, target,
// decision and reason. LedgerPane, HarnessViewModel.records(for:) and the diagnosis prompt expose the history.
import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_202Tests {
    @Test(arguments: Scenario.allCases)
    func everyReportedGuardHitSurvivesReopeningTheLedger(scenario: Scenario) async throws {
        let directory = try Self.scratchDirectory()
        defer { Self.removeFixture(directory) }
        let store = FileLedgerStore(fileURL: directory.appending(path: "ledger.jsonl"))
        let ledger = try Ledger(store: store)
        let runs = try await Self.implement(scenario, ledger: ledger, in: directory)
        let liveRecords = await ledger.allRecords()
        let reopened = try Ledger(store: store)
        #expect(await reopened.verifyChain().isIntact)
        let storedEntries = Self.guardEntries(in: await reopened.allRecords())

        for run in runs {
            #expect(liveRecords.contains {
                if case .runStarted(run, .implementer) = $0.event.kind { return true }
                return false
            })
            if scenario == .failedRun {
                #expect(liveRecords.contains {
                    if case .runFinished(run, let outcome) = $0.event.kind {
                        return outcome.contains(Driver.failure)
                    }
                    return false
                })
            } else {
                #expect(liveRecords.contains {
                    if case .changeSubmitted(run, _) = $0.event.kind { return true }
                    return false
                }, "Reporting hits must not prevent the agent from submitting its other work.")
            }

            let entries = storedEntries.filter { $0.run == run }
            try #require(entries.count == scenario.hits.count,
                         "A separate event must survive for every hit, including repeated warnings.")
            #expect(entries.allSatisfy { $0.node == Self.node.id })
            for expected in scenario.hits {
                #expect(entries.filter { $0.hit == expected }.count
                        == scenario.hits.filter { $0 == expected }.count,
                        "The hit must retain its rule, target, effective decision and reason: \(expected.target)")
            }
        }
        #expect(Set(storedEntries.map(\.run)) == Set(runs))
    }

    @Test
    func aPreGuardLedgerStillVerifiesAndReplaysOpenGatesLockedTestsAndAnActiveRun() async throws {
        let directory = try Self.scratchDirectory()
        defer { Self.removeFixture(directory) }
        let file = directory.appending(path: "legacy-ledger.jsonl")
        try Self.legacyLedger.write(to: file, atomically: true, encoding: .utf8)
        let ledger = try Ledger(store: FileLedgerStore(fileURL: file))

        let chain = await ledger.verifyChain()
        #expect(chain.isIntact, "\(chain.problem?.reason ?? "")")
        #expect(chain.checked == 8)
        let state = await ledger.workingState()
        let parent = try #require(state.node(forTicket: "OLD-1"))
        let leaf = try #require(state.node(forTicket: "OLD-2"))
        #expect(parent.children.contains(leaf.id))
        #expect(state.hasGate(.build, at: leaf.id))
        #expect(leaf.phase == .building)
        #expect(leaf.testsDigest == "legacy-tests")
        #expect(leaf.activeRun?.run == "old-active")
        #expect(leaf.activeRun?.role == .implementer)
        #expect(Self.guardEntries(in: await ledger.allRecords()).isEmpty)
    }

    @MainActor
    @Test(arguments: [false, true])
    func theLedgerPaneShowsTheRunRuleTargetAndDecisionForEachGuardEvent(warning: Bool) async throws {
        let ledger = try Ledger()
        let model = HarnessViewModel()
        let size = CGSize(width: 1100, height: 650)
        try await ledger.append([
            Self.created(Self.node),
            Self.event(Self.node.id, .runFinished(run: "run-control", outcome: "Fixture completed")),
        ])
        await model.refreshLedger(from: ledger)
        let reference = try RenderedUI.text(of: LedgerPane().environment(model), size: size)
        try #require(RenderedUI.shows("Fixture completed", in: reference),
                     "The shared renderer must be able to read an existing ledger row.")

        let hit = warning ? Self.scopeWarning : Self.lockedDenial
        try await ledger.append([Self.event(Self.node.id, .guardHitRecorded(run: Self.run, hit: hit))])
        await model.refreshLedger(from: ledger)
        let text = try RenderedUI.text(of: LedgerPane().environment(model), size: size)

        for field in [Self.run, hit.rule, hit.target] {
            #expect(RenderedUI.shows(field, in: text), "Missing \(field) in ledger pane:\n\(text)")
        }
        #expect(Self.decisionWords(hit.decision).contains { RenderedUI.shows($0, in: text) },
                "Missing \(hit.decision) in ledger pane:\n\(text)")
    }

    @MainActor
    @Test
    func nodeHistoryListsBothDecisionsWithoutIncludingAnotherNodesGuardHits() async throws {
        let directory = try Self.scratchDirectory()
        defer { Self.removeFixture(directory) }
        let ledger = try Ledger()
        let runs = try await Self.implement(.enforce, ledger: ledger, in: directory)
        try await ledger.append(Self.otherHistory)
        let model = HarnessViewModel()
        await model.refreshHistory(from: ledger)

        let entries = Self.guardEntries(in: model.records(for: Self.node.id))
        for run in runs {
            for hit in Scenario.enforce.hits {
                #expect(entries.contains { $0.run == run && $0.hit == hit }, "Missing history for \(hit.target).")
            }
        }
        #expect(entries.allSatisfy { runs.contains($0.run) })
        let otherEntries = Self.guardEntries(in: model.records(for: Self.otherNode.id))
        #expect(otherEntries.map(\.hit) == [Self.otherDenial])
    }

    @Test
    func theDiagnoserPromptIncludesTheNodesGuardHitsAndWhyTheyHappened() async throws {
        let directory = try Self.scratchDirectory()
        defer { Self.removeFixture(directory) }
        let driver = Driver()
        let ledger = try Ledger()
        try await Self.seedHistory(in: ledger)
        try await ledger.append([
            Self.event(Self.node.id, .flagSet(.escalated, reason: "Fixture needs diagnosis")),
        ])
        let reconciler = Self.reconciler(
            ledger: ledger, workspace: FixtureWorkspace(root: directory), driver: driver)
        try await Self.runRound(reconciler)

        let requests = await driver.diagnosisRequests
        let request = try #require(requests.first { $0.ticketKey == Self.node.id })
        #expect(request.history.contains { $0.contains("Fixture needs diagnosis") },
                "The fixture must reach diagnosis using the existing node history.")
        let prompt = CopilotDiagnoser.prompt(for: request)
        for hit in [Self.lockedDenial, Self.scopeWarning] {
            let entry = try #require(
                request.history.first { $0.localizedCaseInsensitiveContains(hit.target) },
                "Missing the guard hit for \(hit.target) from diagnosis history.")
            for field in [Self.run, hit.rule, hit.target, hit.reason] {
                #expect(entry.localizedCaseInsensitiveContains(field))
                #expect(prompt.localizedCaseInsensitiveContains(field))
            }
            #expect(Self.decisionWords(hit.decision).contains { entry.localizedCaseInsensitiveContains($0) })
            #expect(Self.decisionWords(hit.decision).contains { prompt.localizedCaseInsensitiveContains($0) })
        }
        #expect(!prompt.contains(Self.otherDenial.target))
    }
}
