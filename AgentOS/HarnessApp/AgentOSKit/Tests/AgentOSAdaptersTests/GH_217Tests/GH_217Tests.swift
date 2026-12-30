// Expected API: the reconciler records the effective pipeline in RunConfigurationParts.pipelineVariant.
// WorkingState.runConfigurations exposes the fingerprint and parts by run ID. A review has its own
// configuration with role == .reviewer, separate from its enclosing writer or verifier run.
// All three criteria are observable through the ledger; none are diff-only.

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_217Tests {
    @Test(arguments: [
        (LeafPipeline.relay, nil as LeafPipeline?, "relay"),
        (.relay, .relay, "relay"),
        (.singleOwner, nil, "single-owner"),
        (.singleOwner, .singleOwner, "single-owner"),
        (.singleOwner, .relay, "relay"),
    ])
    func aDecomposerRecordsTheEffectivePipeline(choice: (LeafPipeline, LeafPipeline?, String)) async throws {
        let (harness, repo, expected) = choice
        _ = try await Self.configuration(for: .decomposer, harness: harness, repo: repo, expected: expected)
    }

    @Test(arguments: [AgentRole.testAuthor, .implementer], [false, true])
    func relayWorkersRecordRelayEvenWhenTheHarnessAllowsSingleOwner(role: AgentRole, narrowed: Bool) async throws {
        _ = try await Self.configuration(for: role, harness: narrowed ? .singleOwner : .relay,
                                         repo: narrowed ? .relay : nil, expected: "relay")
    }

    @Test
    func anOwnerRecordsSingleOwnerInheritedFromTheHarness() async throws {
        _ = try await Self.configuration(for: .owner, harness: .singleOwner, repo: nil, expected: "single-owner")
    }

    @Test(arguments: [
        (LeafPipeline.relay, nil as LeafPipeline?, "relay"),
        (.singleOwner, .relay, "relay"),
        (.singleOwner, nil, "single-owner"),
    ], [ReviewStage.acceptanceTests, .change])
    func aReviewerRecordsTheEffectivePipelineSeparatelyFromTheEnclosingRun(
        choice: (LeafPipeline, LeafPipeline?, String), stage: ReviewStage
    ) async throws {
        let (harness, repo, expected) = choice
        let role: AgentRole = stage == .change ? .verifier : (expected == "relay" ? .testAuthor : .owner)
        let fixture = try Fixture(role: role, harness: harness, repo: repo)
        defer { fixture.cleanUp() }
        let records = try await fixture.run(untilReview: stage)
        try #require(await fixture.agents.reviewedStages.contains(stage), "The candidate must reach the \(stage) review.")
        let completedReviews = records.compactMap { record -> ReviewRecord? in
            guard case .reviewRecorded(let review) = record.event.kind else { return nil }
            return review
        }
        try #require(completedReviews.contains { $0.stage == stage && $0.result.passed },
                     "The \(stage) review must complete successfully.")
        let state = await fixture.ledger.workingState()
        let reviews = state.runConfigurations.filter { $0.value.parts.role == .reviewer }
        #expect(reviews.count == completedReviews.count, "Each completed review needs its own recorded run configuration.")
        let enclosingRuns = Self.startedRuns(role, in: records)
        try #require(!enclosingRuns.isEmpty, "The enclosing \(role.rawValue) must actually run.")
        for (run, review) in reviews {
            #expect(!enclosingRuns.contains(run), "A reviewer configuration must not replace the enclosing run's.")
            #expect(review.parts.pipelineVariant == expected)
        }
        if stage == .acceptanceTests {
            _ = try Self.expectConfiguration(for: role, in: records, state: state, expected: expected)
        }
    }

    @Test
    func changingOnlyTheEffectivePipelineChangesTheFingerprint() async throws {
        let relay = try await Self.configuration(for: .decomposer, harness: .singleOwner,
                                                 repo: .relay, expected: "relay")
        let singleOwner = try await Self.configuration(for: .decomposer, harness: .singleOwner,
                                                       repo: nil, expected: "single-owner")
        let anotherRelay = try await Self.configuration(for: .decomposer, harness: .singleOwner,
                                                        repo: .relay, expected: "relay")
        let relayPin = try #require(relay.parts.pinnedWorkflowFingerprint)
        let singleOwnerPin = try #require(singleOwner.parts.pinnedWorkflowFingerprint)
        #expect(relayPin != singleOwnerPin, "The effective pipeline changes the pinned workflow fingerprint.")
        let relayFields = try Self.partsWithoutPipeline(relay.parts)
        let singleOwnerFields = try Self.partsWithoutPipeline(singleOwner.parts)
        try #require(relayFields == singleOwnerFields, "Only the pipeline and its effect on the workflow pin may differ.")
        #expect(relay.fingerprint == anotherRelay.fingerprint, "Equivalent run configurations must match.")
        #expect(relay.fingerprint != singleOwner.fingerprint)
    }

    @Test(arguments: [
        (LeafPipeline.relay, nil as LeafPipeline?, "relay"),
        (.singleOwner, .relay, "relay"),
        (.singleOwner, nil, "single-owner"),
    ], [false, true])
    func leafVerifierRunsRecordConfigurationWithOrWithoutABenchmark(
        choice: (LeafPipeline, LeafPipeline?, String), benchmark: Bool
    ) async throws {
        let (harness, repo, expected) = choice
        let fixture = try Fixture(role: .verifier, harness: harness, repo: repo, benchmark: benchmark)
        defer { fixture.cleanUp() }
        let records = try await fixture.run()
        let runs = Self.startedRuns(.verifier, in: records)
        try #require(!runs.isEmpty, "Verification must actually run in both modes.")
        try #require(await fixture.agents.checkCalls > 0, "The verifier must reach the check runner.")
        let state = await fixture.ledger.workingState()
        _ = try Self.expectConfiguration(for: .verifier, in: records, state: state, expected: expected)
    }

    @Test
    func aPreChangeRelayLedgerReplaysWithItsOriginalFingerprints() async throws {
        let directory = try Self.fixtureDirectory()
        defer { Self.remove(directory) }
        let url = directory.appending(path: "ledger.jsonl")
        try Self.preChangeLedger.write(to: url, atomically: true, encoding: .utf8)
        let ledger = try Ledger(store: FileLedgerStore(fileURL: url))
        let chain = await ledger.verifyChain()
        try #require(chain.isIntact, "\(chain.problem?.reason ?? "")")
        let state = await ledger.workingState()

        for (run, fingerprint) in [
            ("before-217-tests", "13b32170236f29b084d4c8e68f588ac1e73ffd54ad0314df3dbb87c852c76697"),
            ("before-217-build", "a0167f0cffcd0404c52f1c173a9498cb53771c30f3729b2fedba62a17e886d11"),
        ] {
            let configuration = try #require(state.runConfigurations[run], "Missing replayed configuration for \(run)")
            #expect(configuration.parts.pipelineVariant == "relay")
            #expect(configuration.fingerprint == fingerprint)
            #expect(Hashing.sha256(Hashing.canonicalJSON(configuration.parts)) == fingerprint)
        }
    }

    private static func configuration(
        for role: AgentRole, harness: LeafPipeline, repo: LeafPipeline?, expected: String
    ) async throws -> RecordedRunConfiguration {
        let fixture = try Fixture(role: role, harness: harness, repo: repo)
        defer { fixture.cleanUp() }
        let records = try await fixture.run()
        return try Self.expectConfiguration(for: role, in: records, state: await fixture.ledger.workingState(),
                                            expected: expected)
    }

    private static func expectConfiguration(
        for role: AgentRole, in records: [RecordedEvent], state: WorkingState, expected: String
    ) throws -> RecordedRunConfiguration {
        let runs = Self.startedRuns(role, in: records)
        try #require(!runs.isEmpty, "The fixture must start a \(role.rawValue) run.")
        let configurations = try runs.map { run in
            let recorded = try #require(state.runConfigurations[run], "Missing configuration for \(role) \(run).")
            #expect(recorded.parts.role == role)
            #expect(recorded.parts.pipelineVariant == expected)
            return recorded
        }
        return try #require(configurations.first)
    }

    private static func startedRuns(_ role: AgentRole, in records: [RecordedEvent]) -> [RunID] {
        records.compactMap {
            guard case .runStarted(let run, let actual) = $0.event.kind, actual == role else { return nil }
            return run
        }
    }

    private static func partsWithoutPipeline(_ parts: RunConfigurationParts) throws -> NSDictionary {
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(parts))
        var fields = try #require(json as? [String: Any])
        fields.removeValue(forKey: "pipelineVariant")
        fields.removeValue(forKey: "pinnedWorkflowFingerprint")
        fields["effectivePolicyJSON"] = try JSONSerialization.jsonObject(with: Data(parts.effectivePolicyJSON.utf8))
        return NSDictionary(dictionary: fields)
    }

    private static func fixtureDirectory() throws -> URL {
        let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let directory = package.appending(path: ".build/GH217-fixtures/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func remove(_ directory: URL) {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record("Could not remove GH-217 fixture: \(error)") }
    }

    // Fixed JSONL in the pre-change format, with the original payload hashes and fingerprints.
    private static let preChangeLedger = #"""
        {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000001","kind":{"runConfigurationRecorded":{"fingerprint":"13b32170236f29b084d4c8e68f588ac1e73ffd54ad0314df3dbb87c852c76697","parts":{"agentRuntimeName":"copilot","agentRuntimeVersion":"1.0.114","effectivePolicyJSON":"{\"guesswork\":\"ask\"}","effort":"high","harnessBuild":{"commit":"197682a","modified":false},"model":"fixture-model","pipelineVariant":"relay","role":"testAuthor"},"run":"before-217-tests"}},"node":"legacy-leaf"},"hash":"4460f876deb030deb2a4ed13012d800e9a7ccfc66c3d6c05e244f7c74ba7cb89","position":0,"previousHash":"0000000000000000000000000000000000000000000000000000000000000000"}
        {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000002","kind":{"runConfigurationRecorded":{"fingerprint":"a0167f0cffcd0404c52f1c173a9498cb53771c30f3729b2fedba62a17e886d11","parts":{"agentRuntimeName":"copilot","agentRuntimeVersion":"1.0.114","effectivePolicyJSON":"{\"guesswork\":\"ask\"}","effort":"high","harnessBuild":{"commit":"197682a","modified":false},"model":"fixture-model","pipelineVariant":"relay","role":"implementer"},"run":"before-217-build"}},"node":"legacy-leaf"},"hash":"feddb3e864aaacec75575377f04542f1d2174c381bcfa62f1dce14b9fe0acd65","position":1,"previousHash":"4460f876deb030deb2a4ed13012d800e9a7ccfc66c3d6c05e244f7c74ba7cb89"}
        """#
}

private extension GH_217Tests {
    struct Fixture: Sendable {
        let root: URL
        let ledger: Ledger
        let agents = Agents()
        let reconciler: Reconciler
        let tracker = LocalTracker(project: "GH217", store: nil)
        let spec: NodeSpec
        let role: AgentRole
        let workspace: Checkout
        let benchmarkContext: BenchmarkSessionContext?

        init(role: AgentRole, harness: LeafPipeline, repo: LeafPipeline? = nil, benchmark: Bool = false) throws {
            self.role = role
            var settings = HarnessSettings()
            settings.pipeline = harness
            settings.review.level = .agent
            let config = RepoConfig(test: .init(command: "swift test"), agents: repo.map { .init(pipeline: $0.rawValue) })
            let policy = EffectivePolicy.resolve(harness: settings, repo: config, defaultBranch: "main").policy
            let build = HarnessBuild(commit: nil, modified: false)
            benchmarkContext = benchmark ? BenchmarkSessionContext(
                startedBy: "Fixture operator", budget: RunBudget(amount: 100, unit: .aiCredits),
                pipelineVariant: policy.pipeline.rawValue, harnessBuild: build) : nil
            spec = NodeSpec(id: "wn-GH217-fixture", parent: nil, kind: role == .decomposer ? .composite : .leaf,
                            title: "Count samples", intent: "Return the number of samples",
                            acceptanceCriteria: ["Return one for one sample"], touches: ["Sources"])
            ledger = try Ledger()
            root = try GH_217Tests.fixtureDirectory()
            workspace = Checkout(directory: root.appending(path: "worktree"))
            var team = AgentTeam(name: "GH-217", decomposer: agents, testAuthor: agents, implementer: agents)
            team.owner = agents
            team.reviewer = agents
            team.runSettings = { _ in AgentRunSettings(model: "fixture-model", effort: "high") }
            reconciler = Reconciler(
                ledger: ledger, tracker: LocalTrackerAdapter(tracker: tracker), external: NoExternalSystem(),
                workspace: workspace, artifacts: FileArtifactStore(directory: root.appending(path: "artifacts")),
                checks: agents, team: team, policy: policy, harnessBuild: build,
                benchmarkPerson: benchmarkContext?.startedBy, budget: benchmarkContext?.budget)
        }

        func run(untilReview stage: ReviewStage? = nil) async throws -> [RecordedEvent] {
            let person = Participant.human("Fixture operator")
            if let benchmarkContext {
                try await ledger.append([LedgerEvent(node: nil, by: person, kind: .benchmarkSessionStarted(benchmarkContext))])
            }
            let ticket = await tracker.createTicket(title: spec.title, description: spec.intent,
                                                    acceptanceCriteria: spec.acceptanceCriteria, by: person)
            var events: [EventKind] = [
                .nodeCreated(spec: spec, ticket: ticket.key),
                .gateOpened(role == .decomposer || role == .testAuthor ? .breakdown : .build),
            ]
            if role == .implementer || role == .verifier {
                let directory = try await workspace.createWorktree(for: spec.id)
                try Agents.writeTests(in: directory, folder: workspace.testFolder(for: spec))
                events += [
                    .testsFixed(digest: Hashing.digest(of: directory.appending(path: workspace.testFolder(for: spec)))),
                    .phaseChanged(to: .ready),
                ]
                if role == .verifier {
                    try Agents.writeCode(in: directory)
                    events += [.changeSubmitted(run: "fixture-builder", commit: "candidate"), .phaseChanged(to: .checking)]
                }
            }
            try await ledger.append(events.map { LedgerEvent(node: spec.id, by: person, kind: $0) })
            return try await withHangGuard("GH-217 \(role.rawValue) run completes") {
                while !Task.isCancelled {
                    let report = await self.reconciler.runRound(waitForAgents: true)
                    try #require(report.safeStop == nil, "\(report.safeStop ?? "")")
                    let records = await self.ledger.records(for: self.spec.id)
                    let runs = Set(GH_217Tests.startedRuns(self.role, in: records))
                    if report.isIdle || records.contains(where: {
                        if let stage, case .reviewRecorded(let review) = $0.event.kind { return review.stage == stage }
                        if stage == nil, case .runFinished(let run, _) = $0.event.kind { return runs.contains(run) }
                        return false
                    }) { return records }
                }
                throw CancellationError()
            }
        }

        func cleanUp() { GH_217Tests.remove(root) }
    }

    actor Agents: Decomposer, TestAuthor, Implementer, Owner, Reviewer, CheckRunner {
        private(set) var reviewedStages: [ReviewStage] = []
        private(set) var checkCalls = 0

        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown { Breakdown(children: []) }

        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            try Self.writeTests(in: task.directory, folder: task.testFolder)
            return AgentReport()
        }

        func implement(_ task: AgentTask) async throws -> AgentReport {
            try Self.writeCode(in: task.directory)
            return AgentReport()
        }

        func own(_ task: AgentTask) async throws -> AgentReport {
            _ = try await writeAcceptanceTests(task)
            return try await implement(task)
        }

        func review(_ request: ReviewRequest) async throws -> ReviewResult {
            reviewedStages.append(request.stage)
            return ReviewResult(passed: true, findings: [])
        }

        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            checkCalls += 1
            return CheckOutput(passed: true, summary: "Passed", log: "Test run with 1 test passed")
        }

        static func writeCode(in directory: URL) throws {
            let source = directory.appending(path: Checkout.source)
            try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "func sampleCount() -> Int { 1 }\n".write(to: source, atomically: true, encoding: .utf8)
        }

        static func writeTests(in directory: URL, folder: String) throws {
            let folder = directory.appending(path: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "import Testing\n@Test func countsOneSample() { #expect(sampleCount() == 1) }\n"
                .write(to: folder.appending(path: "Acceptance.swift"), atomically: true, encoding: .utf8)
        }
    }

    struct Checkout: Workspace {
        static let source = "Sources/Counter.swift"
        let directory: URL
        let testArea = "Tests/"
        let agentContext = ""

        func prepare() async throws {}
        func branch(for id: NodeID) -> String { "agentos/leaf/\(id)" }
        func worktree(for id: NodeID) -> URL { directory }
        func createWorktree(for id: NodeID) async throws -> URL {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }
        func removeWorktree(for id: NodeID) async throws { try FileManager.default.removeItem(at: directory) }
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? { "candidate" }
        func head(of directory: URL) async throws -> String { "candidate" }
        func changedFiles(in directory: URL) async throws -> [String] {
            ["Tests/Acceptance/Acceptance.swift", Self.source].filter {
                FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
            }
        }
        func reviewContext(in directory: URL, against branch: String) async throws -> ReviewContext {
            let files = try await changedFiles(in: directory)
            return ReviewContext(baseBranch: branch, commit: "candidate", fullDiff: files.joined(separator: "\n"),
                                 changedFiles: files, recentChanges: [], uiEvidence: nil)
        }
        func testFolder(for spec: NodeSpec) -> String { "Tests/Acceptance" }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {}
        func landOnMain(_ id: NodeID) async throws -> String { "landed" }
        func existingComponents() -> [String] { ["Sources"] }
        func prepareBuild(in directory: URL) async throws {}
    }
}
