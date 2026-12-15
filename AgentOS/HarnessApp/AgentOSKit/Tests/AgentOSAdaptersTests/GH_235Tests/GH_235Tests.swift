// Expected API: each Copilot child reply has a tierSignals object (filesTouched, newContract,
// designAmbiguity: "low", "medium" or "high"), exposed as ChildProposal.tierSignals: LeafTierSignals?.
// EventKind.leafTierRecorded(tier:signals:source:) uses LeafTier and LeafTierSource. NodeState.leafTier
// exposes the same payload as LeafTierRecord?; the existing LedgerPane displays it.
// Reviewer-only criterion 6: docs/real-repo-mode.md describes the three signals, max rule and ledger event.
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing
@testable import AgentOSAdapters
import AgentOSCore

@Suite struct GH_235Tests {
    @Test func decomposerParsesThreeIndependentSignalsForEachChild() throws {
        let reply = try Self.parse([
            Self.child("Show a greeting", signals: Self.signals("low", "medium", "high")),
            Self.child("Save a greeting", signals: Self.signals("high", "low", "medium")),
        ])
        #expect(reply.children.map(\.title) == ["Show a greeting", "Save a greeting"])
        let display = try #require(reply.children.first { $0.title == "Show a greeting" }?.tierSignals)
        let store = try #require(reply.children.first { $0.title == "Save a greeting" }?.tierSignals)
        Self.expect(display, files: .low, contract: .medium, ambiguity: .high)
        Self.expect(store, files: .high, contract: .low, ambiguity: .medium)
    }

    @Test func decomposerPromptRequestsTheSignalsAndExplainsTheirThresholds() throws {
        let instructions = CopilotDecomposer.prompt(for: BreakdownRequest(spec: Self.sampleSpec))
            .components(separatedBy: "<<<SPEC")[0]
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        try #require(Self.matches(instructions, #""children"\s*:\s*\[\s*\{.{0,1800}?"affectedTests"\s*:"#),
                     "The helper must find the existing child reply format in the live prompt.")

        let schema = instructions.range(
            of: #""children"\s*:\s*\[\s*\{[^}]*?"tierSignals"\s*:\s*\{[^}]+\}"#,
            options: .regularExpression)
        #expect(schema.map { range in
            let shape = instructions[range].components(separatedBy: #""tierSignals""#).last ?? ""
            return ["filesTouched", "newContract", "designAmbiguity"].allSatisfy { shape.contains("\"\($0)\"") }
        } == true, "Each child reply must ask for all three fields inside tierSignals.")

        Self.expectThreshold(#"(?:one|1|a single) file\b"#, .low, in: instructions)
        Self.expectThreshold(#"(?:2\s*[-–—]\s*5|(?:two|2) (?:to|through) (?:five|5)) files?.{0,35}?(?:one|1|a single|same) component"#,
                             .medium, in: instructions)
        Self.expectThreshold(#"(?:more than (?:five|5)|(?:6|six) or more|>\s*5|more files|\bmore(?=[, ]+or))"#,
                             .high, in: instructions)
        Self.expectThreshold(#"(?:several|multiple|more than one|(?:2|two) or more|different) components?"#,
                             .high, in: instructions)
        #expect(Self.matches(instructions, #"\bdependenc(?:y|ies)\b"#))
        #expect(Self.matches(instructions, #"\bpublic APIs?\b"#))
        Self.expectThreshold(#"(?:newContract|dependency|contract|public API)[^.!?]{0,70}?\bnone\b|\bno (?:new )?(?:dependency|contract|public API)"#,
                             .low, in: instructions)
        Self.expectThreshold(#"\bany\b[^.!?]{0,70}?(?:new dependency|contract|public API)|(?:newContract|dependency|contract|public API)[^.!?]{0,70}?\bany\b"#,
                             .medium, minimum: true, in: instructions)
        Self.expectThreshold(#"(?:designAmbiguity|ambiguity)[^.!?]{0,45}?\bnone\b|\bno (?:design )?ambiguity\b|\bno open questions\b"#,
                             .low, in: instructions)
        Self.expectThreshold(#"(?:one|1|a single) (?:real |design |meaningful )?choice"#, .medium, in: instructions)
        Self.expectThreshold(#"(?<!no )\b(?:open|unresolved) questions"#, .high, in: instructions)
    }

    @Test(arguments: [
        PathExample(name: "one file", paths: ["Sources/Display/Label.swift"], expected: .low),
        PathExample(name: "two files", paths: (1...2).map { "Sources/Display/File\($0).swift" }, expected: .medium),
        PathExample(name: "five files", paths: (1...5).map { "Sources/Display/File\($0).swift" }, expected: .medium),
        PathExample(name: "six files", paths: (1...6).map { "Sources/Display/File\($0).swift" }, expected: .high),
        PathExample(name: "directory prefix", paths: ["Sources/Display/"], expected: .medium),
        PathExample(name: "glob", paths: ["Sources/Display/*.swift"], expected: .medium),
        PathExample(name: "two components", paths: ["Sources/Display/Label.swift", "Sources/Storage/Writer.swift"],
                    touches: ["Display", "Storage"], expected: .high),
        PathExample(name: "decomposer estimates higher", paths: ["Sources/Display/Label.swift"],
                    proposed: .high, expected: .high),
        PathExample(name: "no predictions", paths: nil, expected: .high),
    ])
    func keepsTheHigherOfPredictedPathsAndDecomposerEstimate(_ example: PathExample) async throws {
        let child = Self.child("Show a greeting", touches: example.touches, paths: example.paths,
                               signals: Self.signals(example.proposed.rawValue, "low", "low"))
        let fixture = try Fixture(breakdown: Self.parse([child]))
        let root = try await fixture.approveSingleLeaf()
        try await Self.expectEvent(in: fixture.ledger, for: root.id, tier: example.expected,
                                   files: example.expected, because: example.name)
    }

    @Test(arguments: ["filesTouched", "newContract", "designAmbiguity"], [false, true])
    func missingOrUnrecognisedSignalsCountAsHighWithoutLosingOtherSignals(field: String, unrecognised: Bool) async throws {
        var proposed = Self.signals("low", "low", "low")
        proposed[field] = unrecognised ? "not-a-tier" : nil
        let fixture = try Fixture(breakdown: Self.parse([Self.child("Show a greeting", signals: proposed)]))
        let root = try await fixture.approveSingleLeaf()
        try await Self.expectEvent(in: fixture.ledger, for: root.id, tier: .high,
                                   files: field == "filesTouched" ? .high : .low,
                                   contract: field == "newContract" ? .high : .low,
                                   ambiguity: field == "designAmbiguity" ? .high : .low,
                                   because: "\(field) is \(unrecognised ? "unrecognised" : "missing")")
    }

    @Test(arguments: [false, true])
    func breakdownRecordsOneEstimatePerNewLeafAtItsHighestSignal(previewFirst: Bool) async throws {
        let examples: [(String, LeafTier, LeafTier, LeafTier, LeafTier)] = [
            ("Show a greeting", .low, .low, .low, .low),
            ("Expose a greeting", .low, .medium, .low, .medium),
            ("Choose a greeting layout", .low, .low, .medium, .medium),
            ("Resolve greeting ambiguity", .low, .medium, .high, .high),
        ]
        let children = examples.enumerated().map { index, example in
            let (title, files, contract, ambiguity, _) = example
            return Self.child(title, paths: ["Sources/Display/Greeting\(index).swift"],
                              signals: Self.signals(files.rawValue, contract.rawValue, ambiguity.rawValue))
        }
        let fixture = try Fixture(breakdown: Self.parse(children))
        let ticket = await fixture.makeTicket()
        if previewFirst {
            try await fixture.signal(.preview, on: ticket)
            let preview = try #require(await fixture.ledger.workingState().previews[ticket.key])
            #expect(Set(preview.proposal.map(\.title)) == Set(examples.map(\.0)))
        }
        try await fixture.signal(.breakdown, on: ticket)
        let state = await fixture.ledger.workingState()
        let root = try #require(state.nodes[Planner.rootSpec(for: ticket).id])
        let leaves = root.children.compactMap { state.nodes[$0] }.filter { $0.spec.kind == .leaf }
        try #require(Set(leaves.map(\.spec.title)) == Set(examples.map(\.0)), "The harness should create all four leaves.")
        for (title, files, contract, ambiguity, tier) in examples {
            let leaf = try #require(leaves.first { $0.spec.title == title })
            try await Self.expectEvent(in: fixture.ledger, for: leaf.id, tier: tier,
                                       files: files, contract: contract, ambiguity: ambiguity, because: title)
        }
    }

    @Test(arguments: [true, false])
    func singlePieceBreakdownRecordsEstimateOnTheOriginalNode(hasSignals: Bool) async throws {
        let fixture = try Fixture(breakdown: Self.parse([
            Self.child("Show a greeting", signals: hasSignals ? Self.signals("low", "medium", "low") : nil),
        ]))
        let root = try await fixture.approveSingleLeaf()
        try await Self.expectEvent(in: fixture.ledger, for: root.id, tier: hasSignals ? .medium : .high,
                                   files: hasSignals ? .low : .high, contract: hasSignals ? .medium : .high,
                                   ambiguity: hasSignals ? .low : .high, because: root.spec.title)
    }

    @Test func ledgerReplaysTierSignalsAndSourceIntoWorkingState() async throws {
        let ledger = try await Self.sampleLedger(tier: .high, files: .medium, contract: .low, ambiguity: .high)
        let records = await ledger.allRecords()
        let store = InMemoryLedgerStore()
        store.append(try Hashing.decoder().decode([RecordedEvent].self, from: Hashing.canonicalJSON(records)))
        let reopened = try Ledger(store: store)
        #expect(await reopened.verifyChain().isIntact)
        for source in [ledger, reopened] {
            let node = try #require(await source.workingState().nodes[Self.sampleSpec.id])
            let tier = try #require(node.leafTier, "The working state must expose the recorded estimate.")
            #expect(tier.tier == .high)
            #expect(tier.source == .estimate)
            Self.expect(tier.signals, files: .medium, contract: .low, ambiguity: .high)
        }
    }

    @MainActor
    @Test func ledgerPaneExplainsTheTierSourceAndEachSignal() async throws {
        let ledger = try await Self.sampleLedger(tier: .low, files: .low, contract: .low, ambiguity: .low)
        let model = HarnessViewModel()
        await model.refreshLedger(from: ledger)
        let text = try RenderedUI.text(of: LedgerPane().environment(model), size: CGSize(width: 1500, height: 650))
        try #require(RenderedUI.shows(Self.sampleSpec.title, in: text),
                     "Validate text recognition against the existing node-created row: \(text)")
        for alternatives in [
            ["low"], ["estimate"], ["1 file", "one file", "single file"],
            ["no new contract", "no new dependency", "no contract change"],
            ["no open questions", "no ambiguity", "no design ambiguity"],
        ] {
            #expect(alternatives.contains { RenderedUI.shows($0, in: text) },
                    "The tier row must explain \(alternatives[0]): \(text)")
        }
    }

    @Test func preTierLedgerStillVerifiesAndReplaysWithoutInventingATier() async throws {
        let records = try Self.legacyLedger.split(separator: "\n").map {
            try Hashing.decoder().decode(RecordedEvent.self, from: Data($0.utf8))
        }
        let store = InMemoryLedgerStore()
        store.append(records)
        let ledger = try Ledger(store: store)
        let chain = await ledger.verifyChain()
        #expect(chain.isIntact)
        #expect(chain.checked == records.count)
        let state = await ledger.workingState()
        let parent = try #require(state.nodes["old-parent"])
        let child = try #require(state.nodes["old-leaf"])
        #expect(parent.children.contains(child.id))
        #expect(parent.gates.contains(.build))
        #expect(child.spec.parent == parent.id)
        #expect(child.spec.kind == .leaf)
        #expect(child.phase == .building)
        #expect(child.testsDigest == "legacy-tests")
        #expect(child.leafTier == nil)
    }

    struct PathExample: Sendable {
        let name: String
        let paths: [String]?
        var touches = ["Display"]
        var proposed: LeafTier = .low
        let expected: LeafTier
    }

    private static let sampleSpec = NodeSpec(
        id: "sample-leaf", parent: nil, kind: .leaf, title: "Greeting label",
        intent: "Show a greeting to visitors", acceptanceCriteria: ["A greeting is visible"],
        touches: ["Display"], dependsOn: [])

    private static func sampleLedger(tier: LeafTier, files: LeafTier, contract: LeafTier,
                                     ambiguity: LeafTier) async throws -> Ledger {
        let spec = Self.sampleSpec
        let ledger = try Ledger()
        try await ledger.append([
            LedgerEvent(node: spec.id, by: .reconciler, kind: .nodeCreated(spec: spec, ticket: "SAMPLE-1")),
            LedgerEvent(node: spec.id, by: .reconciler, kind: .leafTierRecorded(
                tier: tier, signals: LeafTierSignals(filesTouched: files, newContract: contract, designAmbiguity: ambiguity),
                source: .estimate)),
        ])
        return ledger
    }

    private static func signals(_ files: String, _ contract: String, _ ambiguity: String) -> [String: String] {
        ["filesTouched": files, "newContract": contract, "designAmbiguity": ambiguity]
    }

    private static func child(_ title: String, touches: [String] = ["Display"],
                              paths: [String]? = ["Sources/Display/Label.swift"],
                              signals: [String: String]?) -> [String: Any] {
        var fields: [String: Any] = [
            "title": title, "acceptanceCriteria": ["The result of '\(title)' is visible."],
            "touches": touches,
        ]
        if let paths { fields["predictedPaths"] = paths }
        if let signals { fields["tierSignals"] = signals }
        return fields
    }

    private static func parse(_ children: [[String: Any]]) throws -> Breakdown {
        let json = try JSONSerialization.data(withJSONObject: ["children": children])
        return try #require(CopilotDecomposer.parse(String(decoding: json, as: UTF8.self)),
                            "A usable breakdown must not be discarded because a tier signal is missing or unknown.")
    }

    private static func expectEvent(in ledger: Ledger, for node: NodeID, tier: LeafTier, files: LeafTier,
                                    contract: LeafTier = .low, ambiguity: LeafTier = .low, because: String) async throws {
        let estimates = await ledger.records(for: node).compactMap { record -> (LeafTier, LeafTierSignals)? in
            guard case .leafTierRecorded(let tier, let signals, .estimate) = record.event.kind else { return nil }
            return (tier, signals)
        }
        try #require(estimates.count == 1, "Expected one leafTierRecorded estimate for \(because).")
        let estimate = try #require(estimates.first)
        #expect(estimate.0 == tier, "\(because) must be \(tier.rawValue).")
        Self.expect(estimate.1, files: files, contract: contract, ambiguity: ambiguity, because: because)
    }

    private static func expect(_ signals: LeafTierSignals, files: LeafTier, contract: LeafTier,
                               ambiguity: LeafTier, because: String = "") {
        #expect(signals.filesTouched == files, "Files touched: \(because)")
        #expect(signals.newContract == contract, "New dependency, contract or public API: \(because)")
        #expect(signals.designAmbiguity == ambiguity, "Design ambiguity: \(because)")
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func expectThreshold(_ condition: String, _ tier: LeafTier,
                                        minimum: Bool = false, in text: String) {
        let level = minimum
            ? #"(?:\b(?:at least|minimum(?: of)?)\s+\#(tier.rawValue)\b|\b\#(tier.rawValue) (?:or (?:higher|high)|at minimum)\b)"#
            : #"\b\#(tier.rawValue)\b"#
        let between = #"(?:(?!\b(?:low|medium|high)\b)[^.!?;]){0,70}?"#
        #expect(Self.matches(text, "(?:\(condition))\(between)\(level)|\(level)\(between)(?:\(condition))"),
                "The prompt must associate \(condition) with \(tier.rawValue).")
    }

    private struct Fixture: Sendable {
        let ledger: Ledger
        let tracker = LocalTracker(store: nil)
        let reconciler: Reconciler

        init(breakdown: Breakdown) throws {
            ledger = try Ledger()
            let services = BreakdownServices(breakdown: breakdown)
            reconciler = Reconciler(
                ledger: ledger, tracker: LocalTrackerAdapter(tracker: tracker), external: services,
                workspace: services, artifacts: services, checks: services,
                team: AgentTeam(name: "Estimation fixture", decomposer: services,
                                testAuthor: services, implementer: services))
        }

        func makeTicket() async -> Ticket {
            await tracker.createTicket(title: "Greeting workflow", description: "Expose a greeting to visitors.",
                                       acceptanceCriteria: ["A greeting is visible."], by: .human("Morgan"))
        }

        func signal(_ command: HarnessCommand, on ticket: Ticket) async throws {
            await tracker.addLabel(command.label, to: ticket.key, by: .human("Morgan"))
            try await withHangGuard("waiting for \(command.label) on \(ticket.key)") {
                while true {
                    try Task.checkCancellation()
                    let report = await self.reconciler.runRound(waitForAgents: true)
                    try #require(report.safeStop == nil, "Harness stopped: \(report.safeStop ?? "")")
                    if report.isIdle { return }
                }
            }
        }

        func approveSingleLeaf() async throws -> NodeState {
            let ticket = await makeTicket()
            try await signal(.breakdown, on: ticket)
            let node = try #require(await ledger.workingState().nodes[Planner.rootSpec(for: ticket).id])
            try #require(node.spec.kind == .leaf && node.children.isEmpty,
                         "The original ticket must become the leaf when no split is needed.")
            return node
        }
    }

    private struct BreakdownServices: Workspace, ExternalDependencySource, ArtifactStore, CheckRunner,
                                      Decomposer, TestAuthor, Implementer {
        let breakdown: Breakdown
        private let unexpected = AgentFailure("Breakdown must not build or land a leaf")

        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown { breakdown }
        func prepare() async throws {}
        func branch(for id: NodeID) -> String { "agentos/\(id)" }
        func worktree(for id: NodeID) -> URL { URL(fileURLWithPath: ".", isDirectory: true) }
        func createWorktree(for id: NodeID) async throws -> URL { throw unexpected }
        func removeWorktree(for id: NodeID) async throws {}
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? { throw unexpected }
        func head(of directory: URL) async throws -> String { throw unexpected }
        func changedFiles(in directory: URL) async throws -> [String] { throw unexpected }
        var testArea: String { "Tests/" }
        func testFolder(for spec: NodeSpec) -> String { "Tests/\(spec.testTarget)" }
        var agentContext: String { "" }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { throw unexpected }
        func abortRebase(_ directory: URL) async throws { throw unexpected }
        func resetForRework(_ directory: URL) async throws { throw unexpected }
        func landOnMain(_ id: NodeID) async throws -> String { throw unexpected }
        func existingComponents() -> [String] { ["Display", "Storage"] }
        func prepareBuild(in directory: URL) async throws { throw unexpected }
        func createSnapshot() async throws -> URL? { nil }
        func removeSnapshot(_ directory: URL) async {}
        func deliveredKeys() async -> Set<String> { [] }
        func put(named name: String, contents: Data) throws -> StoredArtifact { throw unexpected }
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            Issue.record(unexpected)
            return CheckOutput(passed: false, summary: unexpected.description, log: "")
        }
        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport { throw unexpected }
        func implement(_ task: AgentTask) async throws -> AgentReport { throw unexpected }
    }

    // Frozen pre-tier records, from the GH_202 legacy fixture. Do not rehash with current production code.
    private static let legacyLedger = #"""
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000001","kind":{"nodeCreated":{"spec":{"acceptanceCriteria":["Legacy acceptance"],"dependsOn":[],"id":"old-parent","intent":"Legacy work","kind":"composite","profile":"simple-app","title":"old-parent","touches":["Engine"]},"ticket":"OLD-1"}},"node":"old-parent"},"hash":"1ebd08a8ec7a56ceccf802376d0ceb8d1142e5c89e9c115a62608d167d264ae1","position":0,"previousHash":"0000000000000000000000000000000000000000000000000000000000000000"}
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000002","kind":{"nodeCreated":{"spec":{"acceptanceCriteria":["Legacy acceptance"],"dependsOn":[],"id":"old-leaf","intent":"Legacy work","kind":"leaf","parent":"old-parent","profile":"simple-app","title":"old-leaf","touches":["Engine"]},"ticket":"OLD-2"}},"node":"old-leaf"},"hash":"a7fd05e8b9fcd83fe3131c75c9aec38a6262982b863bc6edeccdce0989b36835","position":1,"previousHash":"1ebd08a8ec7a56ceccf802376d0ceb8d1142e5c89e9c115a62608d167d264ae1"}
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"human":{"_0":"Legacy operator"}},"id":"00000000-0000-0000-0000-000000000003","kind":{"gateOpened":{"_0":"build"}},"node":"old-parent"},"hash":"790091975821bb65ca9b1b6079ace45a1f417ba5f0f8a4db469bf436c1b0d467","position":2,"previousHash":"a7fd05e8b9fcd83fe3131c75c9aec38a6262982b863bc6edeccdce0989b36835"}
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000004","kind":{"testsFixed":{"digest":"legacy-tests"}},"node":"old-leaf"},"hash":"d0ab8cdee669404c56327eef9c3566e529298cd3243dbb4b41ba1dfa1650512c","position":3,"previousHash":"790091975821bb65ca9b1b6079ace45a1f417ba5f0f8a4db469bf436c1b0d467"}
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000005","kind":{"phaseChanged":{"to":"building"}},"node":"old-leaf"},"hash":"382937b5ff54a9034f6d9db05581df3564279e6828888b79200c13dfd5164eb3","position":4,"previousHash":"d0ab8cdee669404c56327eef9c3566e529298cd3243dbb4b41ba1dfa1650512c"}
    """#
}
