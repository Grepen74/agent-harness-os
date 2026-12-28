// API: Reconciler posts tier comments via TrackerAdapter and accepts the three harness:tier-* labels.
// ChildProposal.tierSignals supplies estimates; EventKind.leafTierRecorded(tier:signals:source:)
// is the ledger contract. RepoConfig resolves tiers.pipeline, tiers.floors and signals.disable.
// AC6 is review-only: docs/real-repo-mode.md describes the tier comment and override labels.

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_238Tests {
    @Test("AC1: each child ticket explains its own tier, signals, pipeline and override labels")
    func childTicketsExplainTheirTiers() async throws {
        try await withFixture(proposals: [proposal("Greeting"), proposal("Help", hasChoices: true)]) { fixture in
            await fixture.label("harness:breakdown")
            try await fixture.drain()
            let children = await fixture.tracker.tickets().filter { $0.key != fixture.ticket }
            let greeting = try #require(children.first { $0.title == "Greeting" })
            let help = try #require(children.first { $0.title == "Help" })

            let low = try #require(tierComment(in: greeting.comments, for: .low), "Missing tier on \(greeting.key).")
            #expect(mentions(low, /\b(?:1|one) file\b/))
            #expect(mentions(low, /\b(?:no new (?:dependency|contract|api)|(?:dependency|contract|api):?\s+none)\b/))
            #expect(mentions(low, /\b(?:no (?:open questions|(?:design )?ambiguity)|(?:ambiguity|questions):?\s+none)\b/))
            #expect(low.contains("single-owner"))
            expectOverrideInstructions(low)

            let medium = try #require(tierComment(in: help.comments, for: .medium), "Missing tier on \(help.key).")
            #expect(mentions(medium, /\b(?:2|two) files\b/))
            #expect(mentions(medium, /\b(?:new|introduces? (?:an? )?)(?:\s*public)?\s*(?:dependency|contract|api)\b/))
            #expect(mentions(medium, /\b(?:1|one|a)(?: real| design)? (?:choice|decision)\b/))
            #expect(medium.contains("relay"))
            expectOverrideInstructions(medium)
        }
    }

    @Test("AC1: a ticket that becomes a leaf explains which floor raised its tier")
    func theLeafTicketExplainsItsFloor() async throws {
        try await withFixture(proposals: [proposal("Greeting")], floor: true) { fixture in
            await fixture.label("harness:breakdown")
            try await fixture.drain()
            let node = try #require(await fixture.ledger.workingState().node(forTicket: fixture.ticket))
            #expect(node.spec.kind == .leaf)

            let comment = try #require(tierComment(in: await fixture.comments(), for: .high))
            #expect(comment.contains("floor"))
            #expect(comment.contains("sources/greeting") || comment.contains("configured") || comment.contains("repo"),
                    "The ticket should identify the repo's configured floor as the reason.")
            expectOverrideInstructions(comment)
        }
    }

    @Test("AC2: all three labels record a person override before the first writer and choose its pipeline",
          arguments: [LeafTier.low, .medium, .high])
    func aLabelBeforeTheFirstRunChoosesThePipeline(override: LeafTier) async throws {
        try await withFixture(floor: override == .low) { fixture in
            if override == .low {
                // The two-file estimate is medium, and the configured path floor raises it to high.
                try await fixture.seedLeaf(tier: .high, source: .floor, fileCount: 2)
            } else {
                try await fixture.seedLeaf(tier: .low, source: .estimate)
            }
            #expect(await fixture.writers.roles.isEmpty)
            await fixture.label(tierLabel(override))
            try await fixture.drain()

            #expect(await fixture.personTiers() == [override])
            await fixture.label("harness:build")
            try await fixture.drain()
            #expect(await fixture.writers.roles == [writer(for: override)])
        }
    }

    @Test("AC3 and AC4: an active writer keeps its pipeline across retry, until retest",
          arguments: [LeafTier.low, .high])
    func aLabelDuringTheFirstRunWaitsForRetest(initial: LeafTier) async throws {
        let override: LeafTier = initial == .low ? .high : .low
        try await withFixture(holdFirstWriter: true) { fixture in
            try await fixture.seedLeaf(tier: initial, source: .estimate, fileCount: initial == .low ? 1 : 6)
            await fixture.label("harness:build")
            try await fixture.startHeldWriter()
            #expect(await fixture.writers.roles == [writer(for: initial)])

            let postedBefore = await fixture.comments().count
            await fixture.label(tierLabel(override))
            try await fixture.round(waiting: false)
            #expect(await fixture.personTiers() == [override], "Record the person's tier while the old writer is active.")
            #expect(await fixture.ledger.workingState().nodes[fixture.node]?.activeRun?.role == writer(for: initial))

            let newComments = Array(await fixture.comments().dropFirst(postedBefore))
            #expect(newComments.contains {
                let text = $0.text.lowercased()
                return mentions(text, /\b(?:until|after|next|when|on|deferred)\b[^.!?\n]{0,72}harness:retest\b/)
                    || mentions(text, /\bharness:retest\b[^.!?\n]{0,72}\b(?:appl\w*|switch\w*|chang\w*|take effect)\b/)
            }, "The reply should explain that the new pipeline waits for harness:retest.")
            #expect(newComments.lazy.map { $0.text.lowercased() }.contains {
                namesTier(override, in: $0) && namesPerson(in: $0) && namesCurrentPipeline(pipeline(for: initial), in: $0)
            }, "The updated tier comment should identify the person override and the pipeline still in effect.")

            fixture.writers.releaseFirst.open()
            try await fixture.drain()
            #expect(await fixture.ledger.workingState().nodes[fixture.node]?.flags[.needsInput] != nil)
            await fixture.tracker.addComment("Use the welcome page.", to: fixture.ticket, by: person)
            await fixture.label("harness:retry")
            try await fixture.drain()
            #expect(await fixture.writers.roles == [writer(for: initial), writer(for: initial)])

            await fixture.label("harness:retest")
            try await fixture.drain()
            #expect(await fixture.writers.roles == [writer(for: initial), writer(for: initial), writer(for: override)])
        }
    }

    @Test("AC4: successive person overrides each post a fresh comment with the effective pipeline")
    func successiveOverridesRefreshTheTicketComment() async throws {
        try await withFixture { fixture in
            try await fixture.seedLeaf(tier: .medium, source: .estimate, fileCount: 2)
            for override in [LeafTier.high, .low] {
                let postedBefore = await fixture.comments().count
                await fixture.label(tierLabel(override))
                try await fixture.drain()

                let newComments = await fixture.comments().dropFirst(postedBefore)
                #expect(newComments.contains {
                    let text = $0.text.lowercased()
                    return namesTier(override, in: text) && namesPerson(in: text)
                        && namesCurrentPipeline(pipeline(for: override), in: text)
                }, "Changing to \(override.rawValue) needs a new tier comment with its source and pipeline.")
            }
            #expect(await fixture.personTiers() == [.high, .low])
        }
    }

    @Test("AC5: disabling the tier signals rejects each override without changing the selected writer",
          arguments: [LeafTier.low, .medium, .high])
    func disabledTierLabelsDoNotOverrideTheTier(override: LeafTier) async throws {
        let initial: LeafTier = override == .low ? .medium : .low
        try await withFixture(disable: tierLabels) { fixture in
            try await fixture.seedLeaf(tier: initial, source: .estimate, fileCount: initial == .medium ? 2 : 1)
            await fixture.label(tierLabel(override))
            try await fixture.drain()
            #expect(await fixture.comments().contains {
                let text = $0.text.lowercased()
                return text.contains(tierLabel(override)) && (text.contains("isn't enabled") || text.contains("disabled"))
            }, "A disabled tier label should get the normal disabled-signal reply.")
            #expect(await fixture.personTiers().isEmpty)

            await fixture.label("harness:build")
            try await fixture.drain()
            #expect(await fixture.writers.roles == [writer(for: initial)])
        }
    }

    @Test("Fixture probe: the existing build and retry signals run the configured writer; retest restarts it",
          arguments: [LeafPipeline.relay, .singleOwner])
    func fixtureRunsAndRestartsTheLegacyWriter(legacy: LeafPipeline) async throws {
        try await withFixture(legacy: legacy, holdFirstWriter: true) { fixture in
            try await fixture.seedLeaf()
            await fixture.label("harness:build")
            try await fixture.startHeldWriter()
            let role: AgentRole = legacy == .relay ? .testAuthor : .owner
            #expect(await fixture.ledger.workingState().nodes[fixture.node]?.activeRun?.role == role)

            fixture.writers.releaseFirst.open()
            try await fixture.drain()
            await fixture.tracker.addComment("Use the welcome page.", to: fixture.ticket, by: person)
            await fixture.label("harness:retry")
            try await fixture.drain()
            await fixture.label("harness:retest")
            try await fixture.drain()
            #expect(await fixture.writers.roles == [role, role, role])
        }
    }
}

private let person = Participant.human("Casey")
private let tierLabels = ["harness:tier-low", "harness:tier-medium", "harness:tier-high"]
private let floorGlob = "Sources/Greeting/**"

private func tierLabel(_ tier: LeafTier) -> String { "harness:tier-\(tier.rawValue)" }
private func pipeline(for tier: LeafTier) -> String { tier == .low ? "single-owner" : "relay" }
private func writer(for tier: LeafTier) -> AgentRole { tier == .low ? .owner : .testAuthor }

private func mentions(_ text: String, _ pattern: some RegexComponent) -> Bool {
    text.firstMatch(of: pattern) != nil
}

private func namesTier(_ tier: LeafTier, in text: String) -> Bool {
    let prose = tierLabels.reduce(text) { $0.replacingOccurrences(of: $1, with: "") }
    return prose.contains("tier")
        && prose.split(whereSeparator: { !$0.isLetter }).contains(Substring(tier.rawValue))
}

private func namesPerson(in text: String) -> Bool {
    mentions(text, /\b(?:person|human|casey)\b/)
}

private func namesCurrentPipeline(_ pipeline: String, in text: String) -> Bool {
    let other = pipeline == "relay" ? "single-owner" : "relay"
    guard text.contains(pipeline) else { return false }
    if !text.contains(other) { return true }
    let current = #"(?:current|in effect|still|keeps?|remain\w*|continu\w*|stays?)"#
    let withoutOther = "(?:(?!\\b\(other)\\b)[^.;\\n])"
    let description = "\\b\(current)\\b\(withoutOther){0,40}\\b\(pipeline)\\b"
        + "|\\b\(pipeline)\\b\(withoutOther){0,25}\\b(?:\(current)|until)\\b"
    return text.range(of: description, options: .regularExpression) != nil
}

private func tierComment(in comments: [AgentOSCore.Comment], for tier: LeafTier) -> String? {
    comments.lazy.map { $0.text.lowercased() }.first {
        namesTier(tier, in: $0) && $0.contains(pipeline(for: tier))
    }
}

private func expectOverrideInstructions(_ text: String) {
    for label in tierLabels { #expect(text.contains(label), "The tier comment should explain \(label).") }
    #expect(mentions(text, /\b(?:override|change|choose|set|add|apply|use|label)\b/))
}

private func proposal(_ component: String, hasChoices: Bool = false) -> ChildProposal {
    var paths = ["Sources/\(component)/Title.swift"]
    if hasChoices { paths.append("Sources/\(component)/Entry.swift") }
    var child = ChildProposal(title: component, acceptanceCriteria: ["Display the \(component) title."],
                              touches: [component], predictedPaths: paths)
    child.tierSignals = .init(fileCount: paths.count, hasNewContract: hasChoices,
                              designAmbiguity: hasChoices ? .oneChoice : .none)
    return child
}

private func withFixture(
    proposals: [ChildProposal] = [], floor: Bool = false, disable: [String] = [],
    legacy: LeafPipeline? = nil, holdFirstWriter: Bool = false,
    _ exercise: (TierOverrideFixture) async throws -> Void
) async throws {
    let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let scratch = ProcessInfo.processInfo.environment["AGENTOS_GH238_SCRATCH"].map {
        URL(filePath: $0, directoryHint: .isDirectory)
    } ?? package.appending(path: ".build", directoryHint: .isDirectory)
    let root = scratch.appending(path: "GH238-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer {
        do { try FileManager.default.removeItem(at: root) }
        catch { Issue.record("Could not remove the tier fixture: \(error)") }
    }
    let fixture = try await TierOverrideFixture(root: root, proposals: proposals, floor: floor, disable: disable,
                                                legacy: legacy, holdFirstWriter: holdFirstWriter)
    let result: Result<Void, any Error>
    do {
        try await exercise(fixture)
        result = .success(())
    } catch {
        result = .failure(error)
    }
    fixture.writers.releaseFirst.open()
    try await withHangGuard("stop the tier fixture") { await fixture.reconciler.shutdown(reason: "Fixture finished") }
    try result.get()
}

private struct TierOverrideFixture: Sendable {
    let ledger: Ledger
    let tracker: LocalTracker
    let writers: Writers
    let reconciler: Reconciler
    let ticket: String
    var node: NodeID { "wn-\(ticket)" }

    init(root: URL, proposals: [ChildProposal], floor: Bool, disable: [String],
         legacy: LeafPipeline?, holdFirstWriter: Bool) async throws {
        ledger = try Ledger()
        tracker = LocalTracker(store: nil)
        writers = Writers(holdFirst: holdFirstWriter)
        var team = AgentTeam(name: "Tier fixture", decomposer: Proposals(children: proposals),
                             testAuthor: writers, implementer: UnexpectedImplementer())
        team.owner = writers
        team.reviewer = UnusedReviewer()

        var config: [String: Any] = ["test": ["command": "swift test"], "signals": ["disable": disable]]
        if legacy == nil {
            config["tiers"] = [
                "pipeline": ["low": "single-owner", "medium": "relay", "high": "relay"],
                "floors": floor ? [floorGlob: "high"] : [:]
            ]
        }
        let repo = try JSONDecoder().decode(RepoConfig.self, from: JSONSerialization.data(withJSONObject: config))
        var harness = HarnessSettings()
        harness.pipeline = legacy ?? .singleOwner
        let policy = EffectivePolicy.resolve(harness: harness, repo: repo, defaultBranch: "main").policy
        reconciler = Reconciler(ledger: ledger, tracker: LocalTrackerAdapter(tracker: tracker),
                                external: NoDependencies(), workspace: FixtureWorkspace(root: root),
                                artifacts: FileArtifactStore(directory: root.appending(path: "artifacts")),
                                checks: UnusedChecks(), team: team, policy: policy)
        ticket = await tracker.createTicket(title: "Welcome page", description: "Show a welcome page.",
                                            acceptanceCriteria: ["Display the welcome title."], by: person).key
    }

    func seedLeaf(tier: LeafTier? = nil, source: LeafTierSource = .estimate, fileCount: Int = 1) async throws {
        let paths = (1...fileCount).map { "Sources/Greeting/File\($0).swift" }
        let spec = NodeSpec(id: node, parent: nil, kind: .leaf, title: "Greeting", intent: "Show a greeting.",
                            acceptanceCriteria: ["Display the greeting."], touches: ["Greeting"], predictedPaths: paths)
        var events = [LedgerEvent(node: node, by: person, kind: .nodeCreated(spec: spec, ticket: ticket))]
        if let tier {
            let signals = LeafTierSignals(fileCount: fileCount, hasNewContract: false, designAmbiguity: .none)
            events.append(LedgerEvent(node: node, by: .reconciler,
                                      kind: .leafTierRecorded(tier: tier, signals: signals, source: source)))
        }
        try await ledger.append(events)
    }

    func label(_ name: String) async { await tracker.addLabel(name, to: ticket, by: person) }

    func comments() async -> [AgentOSCore.Comment] { await tracker.ticket(ticket)?.comments ?? [] }

    func personTiers() async -> [LeafTier] {
        await ledger.records(for: node).compactMap {
            if case .leafTierRecorded(let tier, _, .person) = $0.event.kind { return tier }
            return nil
        }
    }

    @discardableResult
    func round(waiting: Bool) async throws -> RoundReport {
        let report = try await withHangGuard("run a tier fixture round") {
            await reconciler.runRound(waitForAgents: waiting)
        }
        try #require(report.safeStop == nil, "\(report.safeStop ?? "")")
        return report
    }

    func drain() async throws {
        try await withHangGuard("reconcile the tier fixture to idle") {
            while !(try await round(waiting: true)).isIdle { try Task.checkCancellation() }
        }
    }

    func startHeldWriter() async throws {
        try await withHangGuard("start the first writer") {
            while !writers.firstStarted.isOpen {
                let report = try await round(waiting: false)
                try #require(!report.isIdle, "The fixture went idle before starting the first writer.")
                if report.hasRunningAgents { try await writers.firstStarted.wait() }
            }
        }
    }
}

private struct Proposals: Decomposer {
    let children: [ChildProposal]
    func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown { Breakdown(children: children) }
}

private actor Writers: TestAuthor, Owner {
    nonisolated let firstStarted = TestGate()
    nonisolated let releaseFirst = TestGate()
    let holdFirst: Bool
    private(set) var roles: [AgentRole] = []

    init(holdFirst: Bool) { self.holdFirst = holdFirst }

    func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport { try await write(as: .testAuthor) }
    func own(_ task: AgentTask) async throws -> AgentReport { try await write(as: .owner) }

    private func write(as role: AgentRole) async throws -> AgentReport {
        roles.append(role)
        if roles.count == 1 {
            firstStarted.open()
            if holdFirst { try await releaseFirst.wait() }
        }
        return AgentReport(questions: [roles.count == 1 ? "Which page shows the greeting?" : "Which title should it use?"])
    }
}

private struct NoDependencies: ExternalDependencySource {
    func deliveredKeys() async -> Set<String> { [] }
}

private struct UnexpectedImplementer: Implementer {
    func implement(_ task: AgentTask) async throws -> AgentReport {
        throw AgentFailure("The fixture's writers ask a question before implementation.")
    }
}

private struct UnusedReviewer: Reviewer {
    func review(_ request: ReviewRequest) async throws -> ReviewResult {
        throw AgentFailure("The fixture's writers ask a question before review.")
    }
}

private struct UnusedChecks: CheckRunner {
    func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
        Issue.record("The fixture's writers ask a question before running checks.")
        return CheckOutput(passed: false, summary: "Unexpected check", log: "")
    }
}

private struct FixtureWorkspace: Workspace {
    let root: URL
    let testArea = "Tests/"
    let agentContext = ""

    func prepare() async throws {}
    func existingComponents() -> [String] { ["Greeting", "Help"] }
    func branch(for id: NodeID) -> String { "leaf/\(id)" }
    func worktree(for id: NodeID) -> URL { root.appending(path: branch(for: id), directoryHint: .isDirectory) }
    func testFolder(for spec: NodeSpec) -> String { testArea + spec.testTarget }
    func createWorktree(for id: NodeID) async throws -> URL {
        let directory = worktree(for: id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
    func removeWorktree(for id: NodeID) async throws {
        let directory = worktree(for: id)
        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
    }
    func prepareBuild(in directory: URL) async throws {}
    func head(of directory: URL) async throws -> String { "fixture-base" }
    func changedFiles(in directory: URL) async throws -> [String] { [] }
    func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
    func abortRebase(_ directory: URL) async throws {}
    func resetForRework(_ directory: URL) async throws {}
    func commitAll(in directory: URL, message: String, author: String) async throws -> String? {
        throw AgentFailure("The fixture's writers ask a question before committing changes.")
    }
    func landOnMain(_ id: NodeID) async throws -> String {
        throw AgentFailure("The fixture's writers ask a question before landing.")
    }
}
