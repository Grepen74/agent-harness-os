import Foundation
import Testing
import AgentOSAdapters
import AgentOSCore
@testable import AgentOSSimulation

@Suite("Harness flow")
struct FlowTests {
    @Test func nothingHappensWithoutASignal() async throws {
        let sim = try makeSimulation()
        await sim.loadDemo()
        await sim.runUntilFinished()
        #expect(await sim.ledger.allRecords().isEmpty)
    }

    @Test func labelsSetByAgentsAreRejected() async throws {
        let sim = try makeSimulation()
        await sim.loadDemo()
        await sim.signal(.breakdown, "APP-1", by: .agent(run: "rogue", role: .implementer))
        #expect(await sim.node("APP-1") == nil)
        #expect(await sim.lastComment("APP-1").contains("Only humans"))
        #expect(await sim.tracker.ticket("APP-1")?.labels.isEmpty == true)
    }

    @Test func ticketsThatAreNotReadyGetAnExplanation() async throws {
        let sim = try makeSimulation()
        await sim.loadDemo()
        await sim.signal(.breakdown, "APP-2")
        #expect(await sim.node("APP-2") == nil)
        #expect(await sim.lastComment("APP-2").contains("acceptance criterion"))
    }

    @Test func previewCreatesNothingAndBreakdownReusesIt() async throws {
        let sim = try makeSimulation()
        await sim.loadDemo()
        await sim.signal(.preview, "APP-1")
        #expect(await sim.node("APP-1") == nil)
        #expect(await sim.tracker.tickets().count == 2)
        let preview = try #require(await sim.ledger.workingState().previews["APP-1"])

        await sim.signal(.breakdown, "APP-1")
        let created = await sim.ledger.workingState().nodes.values.filter { $0.spec.parent == "wn-APP-1" }.map(\.spec)
        // IDs may change once the child tickets exist; everything else must be what the preview proposed.
        let withoutIDs = { (specs: [NodeSpec]) in Set(specs.map { var spec = $0; spec.id = ""; return spec }) }
        #expect(withoutIDs(created) == withoutIDs(preview.proposal))
    }

    struct SecondChildBuildsOnTheFirst: Decomposer {
        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            var breakdown = try await ScriptedDecomposer().proposeChildren(request)
            breakdown.children[1].after = [1]
            breakdown.children[0].after = [1, 2] // Not earlier children: ignored.
            return breakdown
        }
    }

    /// Which nodes' work was already in the code each node's first implementer started from.
    actor WorkSeenAtStart {
        var byNode: [String: Set<String>] = [:]
        func record(_ nodes: Set<String>, for node: String) { if byNode[node] == nil { byNode[node] = nodes } }
    }

    struct RecordingImplementer: Implementer {
        let seen: WorkSeenAtStart
        func implement(_ task: AgentTask) async throws -> AgentReport {
            let present = task.spec.touches.flatMap {
                ScriptedFacts.read(ScriptedFacts.sourceFile($0, in: task.directory)).values.map(\.node)
            }
            await seen.record(Set(present), for: task.spec.id)
            return try await ScriptedImplementer().implement(task)
        }
    }

    @Test func aChildThatBuildsOnAnEarlierSiblingIsBuiltOnlyOnceThatSiblingIsProven() async throws {
        let seen = WorkSeenAtStart()
        let team = AgentTeam(name: "Ordered", decomposer: SecondChildBuildsOnTheFirst(),
                             testAuthor: ScriptedTestAuthor(), implementer: RecordingImplementer(seen: seen))
        let sim = try Simulation(directory: temporaryDirectory(), team: team, checks: FakeCheckRunner())
        let ticket = try #require(await sim.tracker.newTicket(
            title: "Greeting", description: "Greet people",
            acceptanceCriteria: ["The greeting is stored", "The greeting is shown"], blockedBy: [], by: alice))
        await sim.signal(.go, ticket.key)

        let state = await sim.ledger.workingState()
        let children = try #require(state.node(forTicket: ticket.key)?.children.compactMap { state.nodes[$0] })
        try #require(children.count == 2)
        let (first, second) = (children[0], children[1])
        #expect(first.spec.after == nil)
        #expect(second.spec.after == [first.spec.specHash])
        #expect(children.allSatisfy { $0.phase == .proven })
        let breakdown = await sim.tracker.ticket(ticket.key)?.comments.map(\.text).first { $0.contains("Broken down") }
        #expect(breakdown?.contains("The greeting is shown  touches: Greeting  (waits for child 1)") == true)

        let records = await sim.ledger.allRecords()
        let firstLanded = try #require(records.firstIndex {
            if case .landed = $0.event.kind { return $0.event.node == first.id } else { return false }
        })
        let secondBuilt = try #require(records.firstIndex {
            if case .runStarted(_, .implementer) = $0.event.kind { return $0.event.node == second.id } else { return false }
        })
        #expect(secondBuilt > firstLanded)
        // Its tests were written before the first child landed; its implementer still starts from that work.
        #expect(await seen.byNode[second.spec.id]?.contains(first.spec.id) == true)
        #expect(second.reworks == 0)
        #expect(records.contains {
            if case .flagSet(.blocked, let reason) = $0.event.kind {
                return $0.event.node == second.id && reason == "Waiting for \(first.displayName)"
            }
            return false
        })
    }

    @Test func epicFlowsToProvenOnceTheExternalDependencyIsDelivered() async throws {
        let sim = try makeSimulation()
        await sim.loadDemo()
        await sim.signal(.breakdown, "APP-1")
        await sim.signal(.build, "APP-1")

        let waiting = try #require(await sim.ledger.workingState().nodes.values.first { $0.spec.kind == .leaf && $0.spec.dependsOn == ["BACKEND-42"] })
        #expect(waiting.flags[.blocked] != nil)
        #expect(await sim.node("APP-1")?.phase == .split)

        await sim.external.deliver("BACKEND-42")
        await sim.runUntilFinished()

        let state = await sim.ledger.workingState()
        #expect(state.nodes.count == 4) // the epic and its three leaves
        #expect(state.nodes.values.allSatisfy { $0.phase == .proven })
        #expect(await sim.tracker.ticket("APP-1")?.status == "In review")
        #expect(await sim.ledger.verifyChain().isIntact)

        // Leaves that overlap in WeatherUI/WeatherService either wait for each other or are reworked on the
        // latest requirement branch. Neither counts as a failed attempt.
        #expect(state.nodes.values.allSatisfy { $0.failedAttempts == 0 })
        // The requirement combines its leaves without changing main.
        let snapshot = try #require(try await sim.workspace.createSnapshot(for: waiting.id))
        let service = ScriptedFacts.read(ScriptedFacts.sourceFile("WeatherService", in: snapshot))
        #expect(service["temperature unit"]?.value == "Celsius")
        #expect(service["fetches the forecast from backend-42"]?.value == "yes")
        await sim.workspace.removeSnapshot(snapshot)
        #expect(try await sim.workspace.mainLog().count == 1)
    }

    @Test func aSmallTicketIsItsOwnLeaf() async throws {
        let sim = try makeSimulation()
        await sim.tracker.createTicket(title: "Greeting", description: "Say hi", acceptanceCriteria: ["Says hello"], by: alice)
        await sim.signal(.breakdown, "APP-1")

        let node = try #require(await sim.node("APP-1"))
        #expect(node.spec.kind == .leaf)
        #expect(node.children.isEmpty)
        #expect(await sim.tracker.tickets().count == 1)
        #expect(node.testsDigest != nil) // went straight on to its acceptance tests
    }

    @Test func everyAgentRunKeepsItsOwnLog() async throws {
        let sim = try makeSimulation()
        await sim.tracker.createTicket(title: "Greeting", description: "Say hi", acceptanceCriteria: ["Says hello"], by: alice)
        await sim.signal(.go, "APP-1")

        let records = await sim.ledger.allRecords()
        let runs = records.compactMap { record -> (RunID, AgentRole)? in
            if case .runStarted(let run, let role) = record.event.kind, role != .verifier { return (run, role) }
            return nil
        }
        #expect(runs.map(\.1) == [.decomposer, .testAuthor, .implementer])
        for (run, role) in runs {
            let log = sim.workspace.artifactsDirectory.appending(path: AgentLog.fileName(node: "wn-APP-1", run: run))
            #expect(try !String(contentsOf: log, encoding: .utf8).isEmpty, "\(role)")
        }
    }

    @Test func everyAgentRunRecordsItsModelAndEffort() async throws {
        var team = AgentTeam.scripted
        team.runSettings = { AgentRunSettings(model: "model-\($0.rawValue)", effort: "high") }
        let sim = try Simulation(directory: temporaryDirectory(), team: team, checks: FakeCheckRunner())
        await sim.tracker.createTicket(title: "Greeting", description: "Say hi", acceptanceCriteria: ["Says hello"], by: alice)
        await sim.signal(.go, "APP-1")

        let records = await sim.ledger.allRecords()
        let started = records.compactMap { record -> RunID? in
            if case .runStarted(let run, let role) = record.event.kind, role != .verifier { return run }
            return nil
        }
        let configured = records.compactMap { record -> (RunID, AgentRunSettings)? in
            if case .agentConfigured(let run, let settings) = record.event.kind { return (run, settings) }
            return nil
        }
        #expect(configured.map(\.0) == started)
        #expect(configured.map(\.1.model) == ["model-decomposer", "model-testAuthor", "model-implementer"])
    }

    @Test func aRunThatFellBackRecordsWhatRanAndAPreviewNamesItsModel() async throws {
        struct FallingBack: Implementer {
            let scripted: any Implementer
            func implement(_ task: AgentTask) async throws -> AgentReport {
                AgentRunRecording.current?.record(fallback: AgentRunSettings(model: "other", effort: "low", fallback: "gone"))
                return try await scripted.implement(task) as? AgentReport ?? AgentReport()
            }
        }
        let scripted = AgentTeam.scripted
        var team = AgentTeam(name: "falling back", decomposer: scripted.decomposer, testAuthor: scripted.testAuthor,
                             implementer: FallingBack(scripted: scripted.implementer))
        team.runSettings = { AgentRunSettings(model: "model-\($0.rawValue)", effort: "high") }
        let sim = try Simulation(directory: temporaryDirectory(), team: team, checks: FakeCheckRunner())
        await sim.tracker.createTicket(title: "Greeting", description: "Say hi", acceptanceCriteria: ["Says hello"], by: alice)
        await sim.signal(.preview, "APP-1")
        let preview = await sim.tracker.ticket("APP-1")?.comments.map(\.text).first { $0.contains("Preview #1") } ?? ""
        #expect(preview.contains("Proposed by model-decomposer, reasoning effort high (run-"))
        await sim.signal(.go, "APP-1")

        let configured = await sim.ledger.allRecords().compactMap { record -> (NodeID?, AgentRunSettings)? in
            if case .agentConfigured(_, let settings) = record.event.kind { return (record.event.node, settings) }
            return nil
        }
        // The preview was the breakdown: it's recorded without a node, and accepting it runs no decomposer again.
        #expect(configured.map(\.0) == [nil, "wn-APP-1", "wn-APP-1", "wn-APP-1"])
        #expect(configured.map(\.1.model) == ["model-decomposer", "model-testAuthor", "model-implementer", "other"])
        #expect(configured.last?.1.fallback == "gone")
    }

    // A round lasts as long as its slowest agent or landing check; tickets showed the status from before it.
    @Test func theTicketShowsLandingWhileTheLandingCheckRuns() async throws {
        let checks = HeldLandingChecks()
        let sim = try Simulation(directory: temporaryDirectory(), team: .scripted, checks: checks)
        await sim.tracker.createTicket(title: "Greeting", description: "Say hi", acceptanceCriteria: ["Says hello"], by: alice)
        await sim.tracker.addLabel(HarnessCommand.go.label, to: "APP-1", by: alice)
        let running = Task { await sim.runUntilFinished() }

        await checks.landingStarted()
        #expect(await sim.tracker.ticket("APP-1")?.status == "Landing")
        await checks.release()
        _ = await running.value
        #expect(await sim.tracker.ticket("APP-1")?.status == "In review")
    }

    @Test func breakdownOnALeafIsRejected() async throws {
        let sim = try makeSimulation()
        await sim.loadDemo()
        await sim.signal(.breakdown, "APP-1")
        let leaf = try #require(await sim.ledger.workingState().nodes.values.first { $0.spec.parent == "wn-APP-1" })

        await sim.signal(.breakdown, leaf.ticket)
        #expect(await sim.lastComment(leaf.ticket).contains("is a leaf"))
        #expect(await sim.node(leaf.ticket)?.gates.isEmpty == true)
    }

    @Test func goBreaksDownBuildsAndChecksInOneSignal() async throws {
        let sim = try makeSimulation()
        await sim.tracker.createTicket(title: "Greeting", description: "Say hi", acceptanceCriteria: ["Says hello", "Says bye"], by: alice)
        await sim.signal(.go, "APP-1")

        let state = await sim.ledger.workingState()
        #expect(state.nodes.count == 3)
        #expect(state.nodes.values.allSatisfy { $0.phase == .proven })
    }

    @Test func signalsTheProfileDoesNotOfferAreRejected() async throws {
        let sim = try Simulation(directory: temporaryDirectory(), team: .scripted, checks: FakeCheckRunner(),
                                 policy: Policy(allowedSignals: [.preview, .breakdown, .build, .retry]))
        await sim.tracker.createTicket(title: "Greeting", description: "Say hi", acceptanceCriteria: ["Says hello"], by: alice)
        await sim.signal(.go, "APP-1")
        #expect(await sim.node("APP-1") == nil)
        #expect(await sim.lastComment("APP-1").contains("isn't enabled"))
    }

    @Test func aLeafIsProvenOnlyOnceItHasLandedOnItsRequirementBranch() async throws {
        let sim = try makeSimulation()
        await sim.tracker.createTicket(title: "Greeting", description: "Say hi", acceptanceCriteria: ["Says hello"], by: alice)
        await sim.signal(.breakdown, "APP-1")
        #expect(try await sim.workspace.mainLog().count == 1)

        await sim.signal(.build, "APP-1")
        let leaf = try #require(await sim.node("APP-1"))
        #expect(leaf.phase == .proven)
        let landed = try #require(leaf.landedCommit)
        let history = try await ProcessRunner.run(
            "/usr/bin/env", ["git", "log", "--format=%h %an: %s", "agentos/APP-1"], in: sim.workspace.repoDirectory,
            environmentPolicy: .harness
        )
        try #require(history.status == 0, "\(history.output)")
        let log = history.output.split(separator: "\n").map(String.init)
        #expect(log.first?.hasPrefix(String(landed.prefix(7))) == true)
        #expect(log.first?.contains(leaf.lastSubmission!.run) == true) // the commit is authored by the run that built it
        #expect(leaf.evidence.contains { $0.check.contains("landing") && $0.commit == landed })
        #expect(leaf.evidence.last?.builtBy != leaf.evidence.last?.checkedBy)
        #expect(try await sim.workspace.mainLog().count == 1)
    }

    @Test func contradictingWorkOnSeparateRequirementBranchesDoesNotConflict() async throws {
        let sim = try makeSimulation()
        await sim.tracker.createTicket(title: "Units", description: "Metric", acceptanceCriteria: ["Temperature unit: Celsius [Weather]"], by: alice)
        await sim.signal(.breakdown, "APP-1")
        await sim.signal(.build, "APP-1")
        #expect(await sim.node("APP-1")?.phase == .proven)

        await sim.tracker.createTicket(title: "US", description: "Imperial", acceptanceCriteria: ["Temperature unit: Fahrenheit [Weather]"], by: alice)
        await sim.signal(.breakdown, "APP-2")
        await sim.signal(.build, "APP-2")

        let contradicting = try #require(await sim.node("APP-2"))
        #expect(contradicting.phase == .proven)
        #expect(contradicting.flags[.escalated] == nil)
        let first = try #require(await sim.node("APP-1"))
        let firstSnapshot = try #require(try await sim.workspace.createSnapshot(for: first.id))
        let facts = ScriptedFacts.read(ScriptedFacts.sourceFile("Weather", in: firstSnapshot))
        #expect(facts["temperature unit"]?.value == "Celsius")
        await sim.workspace.removeSnapshot(firstSnapshot)
    }

    @Test func repeatedFailureEscalatesAndRetryResumes() async throws {
        let sim = try makeSimulation()
        await sim.tracker.createTicket(title: "Greeting", description: "Say hi", acceptanceCriteria: ["Says hello"], by: alice)
        await sim.signal(.breakdown, "APP-1")
        await sim.tracker.addLabel("sim:always-fail", to: "APP-1", by: alice)
        await sim.signal(.build, "APP-1")

        let leaf = try #require(await sim.node("APP-1"))
        #expect(leaf.flags[.escalated] != nil)
        #expect(await sim.tracker.ticket("APP-1")?.status == "Needs human")

        // The human "fixes" the problem, then asks the harness to try again.
        await sim.tracker.removeLabel("sim:always-fail", from: "APP-1")
        await sim.signal(.retry, "APP-1")
        #expect(await sim.node("APP-1")?.phase == .proven)
    }

    @Test func restartContinuesFromTheLedger() async throws {
        let directory = temporaryDirectory()
        let first = try makeSimulation(directory)
        await first.tracker.createTicket(title: "Greeting", description: "Say hi", acceptanceCriteria: ["Says hello"], by: alice)
        await first.signal(.breakdown, "APP-1")
        // Simulate a crash in the middle of a build: the run started but never finished.
        let leaf = try #require(await first.node("APP-1"))
        try await first.ledger.append([
            LedgerEvent(node: leaf.id, by: .reconciler, kind: .runStarted(run: "run-crashed", role: .implementer)),
            LedgerEvent(node: leaf.id, by: .reconciler, kind: .phaseChanged(to: .building)),
        ])

        let second = try makeSimulation(directory)
        #expect(await second.reconciler.recoverAfterRestart().count == 1)
        await second.signal(.build, "APP-1")
        #expect(await second.node("APP-1")?.phase == .proven)
    }

    @Test func tamperedLedgerStopsTheHarness() async throws {
        let sim = try makeSimulation()
        await sim.loadDemo()
        await sim.signal(.breakdown, "APP-1")
        try await sim.tamperWithLedgerForDemo()

        await sim.tracker.addLabel(HarnessCommand.build.label, to: "APP-1", by: alice)
        let report = await sim.step()
        #expect(report.safeStop != nil)
        #expect(await sim.tracker.ticket("APP-1")?.labels.isEmpty == false)

        #expect(try await sim.restoreLedgerAfterTamperDemo())
        #expect(try await makeSimulation(sim.directory).ledger.verifyChain().isIntact)
    }

    @Test func tamperDuringARoundStillRestoresAnIntactLedger() async throws {
        let sim = try makeSimulation()
        await sim.loadDemo()
        await sim.signal(.preview, "APP-1")
        await sim.tracker.addLabel(HarnessCommand.breakdown.label, to: "APP-1", by: alice)

        async let round = sim.step()
        try await sim.tamperWithLedgerForDemo()
        _ = await round

        #expect(try await sim.restoreLedgerAfterTamperDemo())
        #expect(try await makeSimulation(sim.directory).ledger.verifyChain().isIntact)
    }

    @Test func aTrackerRefusingAChildTicketEscalatesAndRetryCreatesOnlyTheRest() async throws {
        let sim = try makeSimulation()
        let flaky = FlakyTracker(inner: LocalTrackerAdapter(tracker: sim.tracker))
        let reconciler = Reconciler(
            ledger: sim.ledger, tracker: flaky, external: sim.external, workspace: sim.workspace,
            artifacts: FileArtifactStore(directory: sim.workspace.artifactsDirectory), checks: FakeCheckRunner(),
            team: .scripted, policy: Policy())
        await sim.tracker.createTicket(title: "Greeting", description: "Say hi", acceptanceCriteria: ["Says hello", "Says bye"], by: alice)
        await sim.tracker.addLabel(HarnessCommand.breakdown.label, to: "APP-1", by: alice)
        await flaky.refuse(after: 1)
        for _ in 0..<5 { await reconciler.runRound(waitForAgents: true) }

        let stopped = try #require(await sim.node("APP-1"))
        #expect(stopped.flags[.escalated] != nil)
        #expect(stopped.children.count == 1)

        await flaky.refuse(after: nil)
        await sim.tracker.addLabel(HarnessCommand.retry.label, to: "APP-1", by: alice)
        for _ in 0..<5 { await reconciler.runRound(waitForAgents: true) }
        let node = try #require(await sim.node("APP-1"))
        #expect(node.phase == .split)
        #expect(node.children.count == 2)
        #expect(await sim.tracker.tickets().count == 3)
    }
}

/// Creates child tickets until told to refuse, like a tracker hitting a rate limit.
private actor FlakyTracker: TrackerAdapter {
    let inner: LocalTrackerAdapter
    private var allowed: Int?
    init(inner: LocalTrackerAdapter) { self.inner = inner }

    func refuse(after count: Int?) { allowed = count }

    func pendingSignals() async -> [Signal] { await inner.pendingSignals() }
    func ticket(_ key: String) async -> Ticket? { await inner.ticket(key) }
    func consume(_ signal: Signal, reply: String) async { await inner.consume(signal, reply: reply) }
    func comment(on key: String, _ text: String) async { await inner.comment(on: key, text) }
    func setStatus(of key: String, to status: String) async { await inner.setStatus(of: key, to: status) }
    func createChildTicket(parent: String, spec: NodeSpec, by who: Participant) async throws -> String {
        if let left = allowed {
            guard left > 0 else { throw CancellationError() }
            allowed = left - 1
        }
        return try await inner.createChildTicket(parent: parent, spec: spec, by: who)
    }
}
