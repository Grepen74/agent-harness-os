// Expected API: Policy.pipeline selects the effective LeafPipeline (.relay or .singleOwner).
// AgentTeam.owner accepts an Owner whose build(_ task: AgentTask) returns an AgentReport.
// AgentRole.owner has the title and wire value "owner". Both review stages use Reviewer.review(_:)
// with artifact-only input, including ReviewRequest.checkResults: [CheckResult].
// The simulator supplies its owner through AgentTeam.scripted. No source-only criteria.
import AgentOSCore
import AgentOSSimulation
import Foundation
import Testing

@Suite struct GH_185Tests {
    @Test func ownerIsShownAndRecordedAsOwner() throws {
        let owner = try #require(AgentRole(rawValue: "owner"), "The ledger needs its own owner role")
        #expect(owner.title == "owner")
        let event = EventKind.runStarted(run: "leaf-run", role: owner)
        #expect(event.summary.contains("owner"))
        let decoded = try JSONDecoder().decode(EventKind.self, from: JSONEncoder().encode(event))
        guard case .runStarted("leaf-run", let role) = decoded else {
            Issue.record("The owner run start must survive encoding and decoding")
            return
        }
        #expect(role == owner)
    }

    @Test func preOwnerLedgerStillVerifiesAndReplaysLegacyRoles() async throws {
        let records = try Hashing.decoder().decode([RecordedEvent].self, from: Data(Self.legacyLedger.utf8))
        let store = InMemoryLedgerStore()
        store.append(records)
        let ledger = try Ledger(store: store)
        let chain = await ledger.verifyChain()
        #expect(chain.isIntact, "\(chain.problem?.reason ?? "")")
        #expect(chain.checked == records.count)
        let state = await ledger.workingState()
        let leaf = try #require(state.node(forTicket: "OLD-2"))
        #expect(state.nodes["old-parent"]?.children.contains(leaf.id) == true)
        #expect(state.hasGate(.build, at: leaf.id))
        #expect(leaf.phase == .building)
        #expect(leaf.testsDigest == "legacy-tests")
        #expect(leaf.activeRun?.run == "old-active")
        #expect(leaf.activeRun?.role == .implementer)
        #expect(Self.writers(await ledger.records(for: leaf.id)).map(\.role) == ["testAuthor", "implementer"])
    }

    @Test(arguments: [HarnessCommand.build, .go])
    func onlyAnOpenBuildGateStartsTheOneOwnerRun(signal: HarnessCommand) async throws {
        try await Self.withFixture { fixture in
            let id = try await fixture.adoptLeaf()
            try await fixture.drain()
            let state = await fixture.ledger.workingState()
            #expect(state.hasGate(.breakdown, at: id))
            #expect(!state.hasGate(.build, at: id))
            #expect(Self.runs(await fixture.ledger.records(for: id)).isEmpty,
                    "A breakdown gate alone must not start any leaf run")
            #expect(await fixture.driver.ownerTasks.isEmpty)

            try await fixture.signal(signal)
            let records = await fixture.ledger.records(for: id)
            let gate = try #require(records.first { if case .gateOpened(.build) = $0.event.kind { true } else { false } })
            #expect(gate.event.by.isHuman)
            let writers = Self.writers(records)
            #expect(writers.map(\.role) == ["owner"])
            let owner = try #require(writers.first { $0.role == "owner" })
            #expect(gate.position < owner.position)
            #expect(await fixture.driver.ownerTasks.map(\.run) == [owner.run])
        }
    }

    @Test func ownerSubmitsTestsAndCodeTogetherBeforePreflightAndTestsAreFixedAfterReview() async throws {
        try await Self.withFixture(edit: .listed) { fixture in
            let id = try await fixture.adoptLeaf()
            try await fixture.signal(.build)

            let task = try #require(await fixture.driver.ownerTasks.first, "The owner must write both artifacts")
            let own = fixture.workspace.testFolder(for: task.spec)
            #expect(task.testFolder == own)
            #expect(task.directory == fixture.workspace.worktree(for: id))
            let preflight = try #require(await fixture.driver.preflights.first, "The owner's tests must compile first")
            #expect(preflight.folder == own)
            #expect(preflight.tests == Self.ownerTest)
            #expect(preflight.source == Self.ownerSource)
            let requests = await fixture.driver.requests
            let review = try #require(requests.first { $0.stage == .acceptanceTests })
            #expect(review.acceptanceTests["\(own)/OwnerAcceptance.swift"] == Self.ownerTest)
            #expect(review.context.changedFiles.contains(Self.otherTest))
            let calls = await fixture.driver.calls
            let compile = try #require(calls.firstIndex(of: .preflight))
            let reviewCall = try #require(calls.firstIndex(of: .review(.acceptanceTests)))
            #expect(compile < reviewCall)

            let records = await fixture.ledger.records(for: id)
            let passed = try #require(records.first(where: { Self.passedReview(.acceptanceTests, $0) }))
            let fixed = try #require(records.first { if case .testsFixed = $0.event.kind { true } else { false } })
            #expect(passed.position < fixed.position)
            #expect(await fixture.workspace.landedFiles["\(own)/OwnerAcceptance.swift"] == Self.ownerTest)
            #expect(await fixture.workspace.landedFiles[Self.sourcePath] == Self.ownerSource)
            #expect(await fixture.workspace.landedFiles[Self.otherTest] == Self.updatedTest)
            #expect(await fixture.ledger.workingState().nodes[id]?.updatedOtherTests.contains(Self.otherTest) == true)
        }
    }

    @Test func aFailedAcceptanceTestReviewDoesNotLockTheTestsOrPermitLanding() async throws {
        try await Self.withFixture(rejectTests: true) { fixture in
            let id = try await fixture.adoptLeaf()
            try await fixture.signal(.build)
            try #require(await fixture.driver.ownerTasks.first, "The reviewer must receive work written by the owner")
            let records = await fixture.ledger.records(for: id)
            try #require(records.contains {
                if case .reviewRecorded(let review) = $0.event.kind {
                    return review.stage == .acceptanceTests && !review.result.passed
                }
                return false
            }, "The independent reviewer must actually reject the owner's tests")
            #expect(!records.contains {
                switch $0.event.kind {
                case .testsFixed, .landed: return true
                default: return false
                }
            })
            #expect(!(await fixture.driver.requests).contains { $0.stage == .change })
        }
    }

    @Test(arguments: [NeighborEdit.unlisted, .protected])
    func unlistedOrProtectedTestEditsCannotLand(edit: NeighborEdit) async throws {
        try await Self.withFixture(edit: edit) { fixture in
            let id = try await fixture.adoptLeaf()
            try await fixture.signal(.build)
            try #require(await fixture.driver.didWriteNeighbor, "Exercise a real edit, not just a report entry")

            let landed = await fixture.workspace.landedFiles
            #expect(landed[Self.otherTest] == Self.originalTest,
                    "The landing branch must not take an unlisted test or a protected test even if listed")
            #expect(await fixture.ledger.workingState().nodes[id]?.updatedOtherTests.contains(Self.otherTest) == false)
        }
    }

    @Test func fixedTestsPassTheirOwnSuiteAndChangeReviewBeforeQueueingAndLanding() async throws {
        try await Self.withFixture { fixture in
            let id = try await fixture.adoptLeaf()
            try await fixture.signal(.build)

            let records = await fixture.ledger.records(for: id)
            let fixed = try #require(records.first { if case .testsFixed = $0.event.kind { true } else { false } },
                                     "Lock the tests before running the own suite")
            let checked = try #require(records.first {
                if case .evidenceRecorded(let evidence) = $0.event.kind {
                    return evidence.passed && evidence.checks?.contains(Self.ownCheck) == true
                }
                return false
            }, "Record a passing result from the selected own suite")
            let reviewed = try #require(records.first(where: { Self.passedReview(.change, $0) }))
            let queued = try #require(records.first {
                if case .phaseChanged(to: .landing) = $0.event.kind { true } else { false }
            })
            let landed = try #require(records.first { if case .landed = $0.event.kind { true } else { false } })
            let proven = try #require(records.first {
                if case .phaseChanged(to: .proven) = $0.event.kind { true } else { false }
            })
            #expect(fixed.position < checked.position)
            #expect(checked.position < reviewed.position)
            #expect(reviewed.position < queued.position)
            #expect(queued.position < landed.position)
            #expect(landed.position < proven.position)
            #expect(await fixture.ledger.workingState().nodes[id]?.phase == .proven)
        }
    }

    @Test func bothReviewsReceiveArtifactsAndNeitherReceivesTheOwnersLogOrReport() async throws {
        try await Self.withFixture { fixture in
            let id = try await fixture.adoptLeaf()
            try await fixture.signal(.build)
            let task = try #require(await fixture.driver.ownerTasks.first)
            let ownerLog = try #require(task.log, "Keep a real owner log to test that it is not passed on")
            #expect(try String(contentsOf: ownerLog, encoding: .utf8).contains(Self.logMarker))
            let requests = await fixture.driver.requests
            for stage in [ReviewStage.acceptanceTests, .change] {
                try #require(requests.contains { $0.stage == stage }, "Missing \(stage) review")
            }
            for request in requests {
                #expect(request.spec.id == id)
                #expect(request.spec.title == Self.title)
                #expect(request.spec.intent == Self.intent)
                #expect(request.spec.acceptanceCriteria == [Self.criterion])
                #expect(request.clarifications.contains(Self.answer))
                let testPath = "\(task.testFolder)/OwnerAcceptance.swift"
                #expect(request.acceptanceTests[testPath] == Self.ownerTest)
                if request.stage == .change {
                    #expect(request.context.fullDiff.contains(Self.sourcePath))
                    #expect(request.context.fullDiff.contains(Self.ownerSource))
                    #expect(request.checkResults.contains(Self.ownCheck))
                } else {
                    #expect(request.context.fullDiff.contains(testPath))
                }

                // Look across the entire request, not just today's known text fields; a reviewer can
                // consume any field it is handed. Its own output log is fine.
                let payload = String(reflecting: request)
                #expect(request.log != ownerLog)
                for forbidden in [ownerLog.lastPathComponent, Self.logMarker, Self.reportAPI, Self.reportAssumption] {
                    #expect(!payload.contains(forbidden), "\(request.stage) review received owner-only data")
                }
            }
        }
    }

    @Test(arguments: [LeafPipeline.singleOwner, .relay])
    func scriptedTeamProvesTheSameGoTicketWithTheSelectedWriters(pipeline: LeafPipeline) async throws {
        try await Self.withFixture(pipeline: pipeline, team: .scripted) { fixture in
            try await fixture.signal(.go)
            let state = await fixture.ledger.workingState()
            let ticket = try #require(state.node(forTicket: fixture.ticket))
            let leaves = state.requirementLeaves(for: ticket.id)
            let leaf = try #require(leaves.first)
            #expect(leaves.count == 1)
            #expect(ticket.phase == .proven)
            #expect(leaf.phase == .proven)
            let roles = Self.writers(await fixture.ledger.records(for: leaf.id)).map(\.role)
            #expect(roles == (pipeline == .singleOwner ? ["owner"] : ["testAuthor", "implementer"]))
        }
    }

    private static func runs(_ records: [RecordedEvent]) -> [(run: RunID, role: String, position: Int)] {
        records.compactMap {
            guard case .runStarted(let run, let role) = $0.event.kind else { return nil }
            return (run, role.rawValue, $0.position)
        }
    }

    private static func writers(_ records: [RecordedEvent]) -> [(run: RunID, role: String, position: Int)] {
        runs(records).filter { ["owner", "testAuthor", "implementer"].contains($0.role) }
    }

    private static func passedReview(_ stage: ReviewStage, _ record: RecordedEvent) -> Bool {
        guard case .reviewRecorded(let review) = record.event.kind else { return false }
        return review.stage == stage && review.result.passed
    }
}
