// Expected API: opening a requirement's first gate through Reconciler.runRound(waitForAgents:)
// pins the team's per-role run settings. Descendant launches use the pin in AgentRuntimeRequest
// and EventKind.agentConfigured, including the separate run identified by ReviewRecord.run.
// The requirement's NodeState.requirementWorkflowPin exposes its fingerprint; the optional
// RunConfigurationParts.pinnedWorkflowFingerprint persists it and is nil on older records.

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_258Tests {
    @Test(arguments: [AgentRole.decomposer, .testAuthor, .implementer, .owner, .diagnoser])
    func agentsLaunchAndRecordTheirRoleSettingsFromTheRequirementPin(_ role: AgentRole) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let launch = try await fixture.launch(role)

        Self.expectSettings(launch, Profile.pinned.settings(for: role))
    }

    @Test func aReviewUsesThePinnedReviewerModelAndEffortAfterSettingsChange() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let launch = try await fixture.launch(.reviewer)

        let expected = Profile.pinned.settings(for: .reviewer)
        Self.expectSettings(launch, expected)
        let review = try #require(launch.review)
        #expect(review.stage == .acceptanceTests)
        #expect(review.result.passed)
        #expect(review.result.model == expected.model)
        #expect(review.result.settings?.effort == expected.effort)
    }

    @Test func aRequirementWhoseFirstGateOpensAfterTheChangeUsesTheNewSettings() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let earlier = try await fixture.adoptPausedRoot("Earlier")
        let later = try await fixture.adoptPausedRoot("Later")
        try await fixture.openFirstGate(earlier, using: .pinned)
        let before = await fixture.ledger.workingState()
        #expect(before.nodes[later.id]?.gates.isEmpty == true)
        try await fixture.openFirstGate(later, using: .current)
        try await fixture.record(.flagCleared(.needsInput), on: later.id)
        try await fixture.round(using: .current)

        let launch = try await fixture.observedLaunch(.decomposer, on: later.id)
        Self.expectSettings(launch, Profile.current.settings(for: .decomposer))
        #expect(launch.breakdownFinished, "The new requirement should complete its breakdown using the new settings.")
    }

    @Test(arguments: [AgentRole.decomposer, .reviewer])
    func unavailablePinnedModelFallsBackAndRecordsWhatRan(_ role: AgentRole) async throws {
        let control = try Fixture(fallbackRole: role)
        defer { control.cleanUp() }
        let unchanged = try await control.launch(role, using: .pinned)
        let baseline = try #require(Self.fallbackSettings(in: unchanged, for: role),
                                    "The CLI fixture must exercise the existing fallback without a settings change.")
        let fixture = try Fixture(fallbackRole: role)
        defer { fixture.cleanUp() }
        let launch = try await fixture.launch(role)

        let initial = Profile.pinned.settings(for: role)
        try #require(launch.model == initial.model, "The unavailable pinned model must be tried before fallback.")
        if role == .reviewer {
            let review = try #require(launch.review)
            #expect(review.result.passed)
            #expect(review.result.unavailableModels?.contains(initial.model) == true)
            #expect(review.result.model == Fixture.backupModel)
        } else {
            #expect(launch.breakdownFinished, "The fallback must let breakdown finish.")
        }
        let actual = try #require(Self.fallbackSettings(in: launch, for: role),
                                  "Expected recorded fallback from the unavailable pinned \(role) model.")
        #expect(actual.model == baseline.model)
        #expect(actual.effort == initial.effort)
        #expect(actual.fallback?.contains(initial.model) == true)
        #expect(actual.fallback?.contains("available") == true)
    }

    @Test func descendantAndReviewerRunConfigurationsPersistTheirRequirementsPin() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let root = try await fixture.adoptPausedRoot("Pinned")
        try await fixture.openFirstGate(root, using: .pinned)
        let originalPin = await fixture.ledger.workingState().nodes[root.id]?.requirementWorkflowPin?.fingerprint
        let leaf = try await fixture.prepare(.reviewer, below: root)
        try await fixture.round(using: .current)
        let author = try await fixture.observedLaunch(.testAuthor, on: leaf)
        let reviewer = try await fixture.observedLaunch(.reviewer, on: leaf)

        let reopened = try Ledger(store: fixture.store)
        try #require(await reopened.verifyChain().problem == nil, "The run configurations must survive ledger verification.")
        let state = await reopened.workingState()
        let authorParts = try #require(state.runConfiguration(for: author.run, on: leaf)?.parts)
        let reviewerParts = try #require(state.runConfiguration(for: reviewer.run, on: leaf)?.parts)
        let pin = try #require(originalPin, "The root's first gate records a pin.")
        #expect(!pin.isEmpty)
        #expect(state.nodes[root.id]?.requirementWorkflowPin?.fingerprint == pin)
        #expect(authorParts.pinnedWorkflowFingerprint == pin)
        #expect(reviewerParts.pinnedWorkflowFingerprint == pin)
    }

    @Test func oldRunConfigurationRecordsDecodeAndKeepTheirOriginalShape() throws {
        let oldEvent = Data("""
            {"runConfigurationRecorded":{"run":"old-run","fingerprint":"original-fingerprint","parts":{
              "harnessBuild":{"modified":false},"effectivePolicyJSON":"{}","role":"implementer",
              "model":"old-model","effort":"low","agentRuntimeName":"copilot","agentRuntimeVersion":"1.0.114",
              "pipelineVariant":"relay"
            }}}
            """.utf8)
        let decoded = try Hashing.decoder().decode(EventKind.self, from: oldEvent)
        guard case .runConfigurationRecorded(let run, let fingerprint, let parts) = decoded else {
            Issue.record("An old configuration event must still decode as a run configuration.")
            return
        }
        #expect(run == "old-run")
        #expect(fingerprint == "original-fingerprint")
        #expect(parts.model == "old-model")
        #expect(parts.effort == "low")
        #expect(parts.pinnedWorkflowFingerprint == nil)
        let original = try #require(JSONSerialization.jsonObject(with: oldEvent) as? NSDictionary)
        let reencoded = try #require(JSONSerialization.jsonObject(with: Hashing.canonicalJSON(decoded)) as? NSDictionary)
        #expect(reencoded.isEqual(original), "Older ledger payloads must still verify after re-encoding.")
    }

    private static func expectSettings(_ launch: Launch, _ expected: AgentRunSettings) {
        #expect(launch.model == expected.model, "The runtime must start with the requirement's model.")
        #expect(launch.effort?.rawValue == expected.effort,
                "The runtime must start with the requirement's reasoning effort.")
        #expect(launch.events.first == expected, "agentConfigured must describe the settings at launch.")
    }

    private static func fallbackSettings(in launch: Launch, for role: AgentRole) -> AgentRunSettings? {
        if role == .reviewer {
            return launch.review?.result.settings.flatMap { $0.fallback == nil ? nil : $0 }
        }
        return launch.events.first { $0.fallback != nil }
    }

    private struct Launch {
        let run: RunID
        let model: String?
        let effort: ReasoningEffort?
        let events: [AgentRunSettings]
        let review: ReviewRecord?
        let breakdownFinished: Bool
    }

    private enum Profile: String, Sendable {
        case pinned, current

        func settings(for role: AgentRole) -> AgentRunSettings {
            let modelRole = role == .owner ? AgentRole.implementer : role
            let effort: ReasoningEffort
            switch modelRole {
            case .decomposer: effort = self == .pinned ? .high : .low
            case .testAuthor: effort = self == .pinned ? .medium : .high
            case .implementer: effort = self == .pinned ? .xhigh : .medium
            case .reviewer: effort = self == .pinned ? .low : .high
            case .diagnoser: effort = self == .pinned ? .minimal : .medium
            default: effort = .none
            }
            return AgentRunSettings(model: "\(rawValue)-\(modelRole.rawValue)", effort: effort.rawValue)
        }
    }

    private struct Fixture: Sendable {
        static let backupModel = "offered-review-backup"
        static let human = Participant.human("Fixture operator")
        let directory: URL
        let workspace: FixtureWorkspace
        let tracker = LocalTracker(project: "PIN", store: nil)
        let store: FileLedgerStore
        let ledger: Ledger
        let probe: Probe

        init(fallbackRole: AgentRole? = nil) throws {
            directory = FileManager.default.temporaryDirectory.appending(path: "GH-258-\(UUID().uuidString)")
            workspace = FixtureWorkspace(root: directory)
            store = FileLedgerStore(fileURL: directory.appending(path: "ledger.jsonl"))
            ledger = try Ledger(store: store)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            probe = try Probe(directory: directory, fallbackRole: fallbackRole)
        }

        func cleanUp() {
            do { try FixtureFolder.remove(directory) }
            catch { Issue.record("Could not remove the GH-258 fixture: \(error)") }
        }

        func adoptPausedRoot(_ title: String) async throws -> NodeSpec {
            let ticket = try #require(await tracker.newTicket(
                title: title, description: "Demonstrate settings during a requirement's workflow",
                acceptanceCriteria: ["Work starts with the selected settings."], blockedBy: [], by: Self.human))
            let root = NodeSpec(id: "wn-\(ticket.key)", parent: nil, kind: .composite, title: title,
                                intent: ticket.description, acceptanceCriteria: ticket.acceptanceCriteria)
            try await record(.nodeCreated(spec: root, ticket: ticket.key), on: root.id, by: Self.human)
            try await record(.flagSet(.needsInput, reason: "Fixture waits after opening its gate"), on: root.id)
            return root
        }

        func openFirstGate(_ root: NodeSpec, using profile: Profile, pipeline: LeafPipeline = .relay) async throws {
            let ticket = try #require(await ledger.workingState().nodes[root.id]?.ticket)
            await tracker.addLabel("harness:breakdown", to: ticket, by: Self.human)
            try await round(using: profile, pipeline: pipeline)
            let state = await ledger.workingState()
            try #require(state.hasGate(.breakdown, at: root.id), "The first gate must be opened by a human signal.")
            try #require(await probe.calls.isEmpty, "The paused requirement must not have run yet.")
        }

        func launch(_ role: AgentRole, using profile: Profile = .current) async throws -> Launch {
            let pipeline: LeafPipeline = role == .owner ? .singleOwner : .relay
            let root = try await adoptPausedRoot("Pinned")
            try await openFirstGate(root, using: .pinned, pipeline: pipeline)
            let node = try await prepare(role, below: root)
            try await round(using: profile, pipeline: pipeline)
            return try await observedLaunch(role, on: node)
        }

        func prepare(_ role: AgentRole, below root: NodeSpec) async throws -> NodeID {
            try await record(.flagCleared(.needsInput), on: root.id)
            guard role != .decomposer else { return root.id }
            // Represent a completed breakdown, leaving the selected descendant step ready to run.
            let group = NodeSpec(id: "\(root.id)-group", parent: root.id, kind: .composite, title: "Group",
                                 intent: root.intent, acceptanceCriteria: root.acceptanceCriteria)
            let leaf = NodeSpec(id: "\(root.id)-leaf", parent: group.id, kind: .leaf, title: "Leaf",
                                intent: root.intent, acceptanceCriteria: root.acceptanceCriteria, touches: ["Engine"])
            try await ledger.append([
                LedgerEvent(node: group.id, by: .reconciler, kind: .nodeCreated(spec: group, ticket: group.id)),
                LedgerEvent(node: leaf.id, by: .reconciler, kind: .nodeCreated(spec: leaf, ticket: leaf.id)),
                LedgerEvent(node: root.id, by: .reconciler, kind: .phaseChanged(to: .split)),
                LedgerEvent(node: group.id, by: .reconciler, kind: .phaseChanged(to: .split)),
            ])
            if role == .implementer || role == .owner {
                let tree = try await workspace.createWorktree(for: leaf.id)
                try FixtureWorkspace.writeTest(in: tree)
                try await record(.testsFixed(digest: Hashing.digest(of: tree.appending(path: workspace.testFolder(for: leaf)))),
                                 on: leaf.id)
                try await record(.phaseChanged(to: .ready), on: leaf.id)
                let ticket = try #require(await ledger.workingState().nodes[root.id]?.ticket)
                await tracker.addLabel("harness:build", to: ticket, by: Self.human)
            }
            if role == .diagnoser {
                _ = try await workspace.createWorktree(for: leaf.id)
                try await record(.flagSet(.escalated, reason: "Fixture requests diagnosis"), on: leaf.id)
            }
            return leaf.id
        }

        func round(using profile: Profile, pipeline: LeafPipeline = .relay) async throws {
            var policy = Policy()
            policy.pipeline = pipeline
            policy.review.level = .agent
            policy.review.reviewer = ReviewerSelection(type: "specific", model: profile.settings(for: .reviewer).model)
            policy.review.reviewerFallbacks = [Self.backupModel, nil]
            let team = probe.team(profile: profile, reviewer: policy.review)
            // Rescan replaces the reconciler/team, but keeps the existing requirement ledger.
            let reconciler = Reconciler(ledger: ledger, tracker: tracker.adapter, external: NoExternal(),
                                        workspace: workspace, artifacts: FileArtifactStore(directory: directory.appending(path: "artifacts")),
                                        checks: Checks(), team: team, policy: policy)
            try await withHangGuard("GH-258 reconcile \(profile)") {
                let report = await reconciler.runRound(waitForAgents: true)
                try #require(report.safeStop == nil, "\(report.safeStop ?? "")")
            }
        }

        func record(_ kind: EventKind, on node: NodeID, by author: Participant = .reconciler) async throws {
            try await ledger.append([LedgerEvent(node: node, by: author, kind: kind)])
        }

        func observedLaunch(_ role: AgentRole, on node: NodeID) async throws -> Launch {
            let kinds = await ledger.records(for: node).map(\.event.kind)
            let reviews = kinds.compactMap { kind -> ReviewRecord? in
                guard case .reviewRecorded(let review) = kind else { return nil }
                return review
            }
            let review = role == .reviewer ? reviews.last : nil
            let run = try #require(review?.run ?? kinds.compactMap { kind -> RunID? in
                guard case .runStarted(let run, let startedRole) = kind, startedRole == role else { return nil }
                return run
            }.first, "Expected a recorded \(role) run on \(node).")
            let workingDirectory = role == .decomposer ? workspace.root : workspace.worktree(for: node)
            let requests = await probe.calls.filter {
                $0.role == role && $0.request.workingDirectory == workingDirectory
            }
            let request = try #require(requests.first?.request, "Expected \(role) to reach the runtime on \(node).")
            let events = kinds.compactMap { kind -> AgentRunSettings? in
                guard case .agentConfigured(let configured, let settings) = kind, configured == run else { return nil }
                return settings
            }
            let finalNode = await ledger.workingState().nodes[node]
            let breakdownFinished = role == .decomposer && finalNode?.spec.kind == .leaf
            return Launch(run: run, model: request.model, effort: request.effort, events: events, review: review,
                          breakdownFinished: breakdownFinished)
        }
    }

    private actor Probe {
        struct Call {
            let role: AgentRole
            let request: AgentRuntimeRequest
        }
        private(set) var calls: [Call] = []
        let fallbackRole: AgentRole?
        let copilot: AgentOSAdapters.CopilotRuntime?

        init(directory: URL, fallbackRole: AgentRole?) throws {
            self.fallbackRole = fallbackRole
            guard let fallbackRole else { copilot = nil; return }
            let executable = directory.appending(path: "copilot-fixture")
            try """
                #!/bin/sh
                if [ "$#" -eq 1 ] && [ "$1" = '--version' ]; then
                    printf '%s\\n' '1.0.114'
                    exit 0
                fi
                model=''
                while [ "$#" -gt 0 ]; do
                    case "$1" in
                        --model) model="$2"; shift ;;
                        -p|-C|--deny-tool|--reasoning-effort) shift ;;
                    esac
                    shift
                done
                if [ "$model" = '\(Profile.pinned.settings(for: fallbackRole).model)' ]; then
                    printf 'Execution failed: Model "%s" is not available.\\n' "$model" >&2
                    exit 1
                fi
                printf '%s\\n' '\(Self.response(for: fallbackRole))'
                """.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            copilot = AgentOSAdapters.CopilotRuntime(
                executable: executable.path, environment: ["COPILOT_HOME": directory.path, "COPILOT_MODEL": ""],
                guardStorage: directory, guardCommand: executable, now: { .now })
        }

        nonisolated func team(profile: Profile, reviewer: ReviewPolicy) -> AgentTeam {
            func runtime(_ role: AgentRole) -> BoundRuntime { BoundRuntime(role: role, probe: self) }
            func config(_ role: AgentRole) -> AgentRuntimeConfiguration {
                let value = profile.settings(for: role)
                return AgentRuntimeConfiguration(
                    model: role == .reviewer ? reviewer.reviewer.model : value.model,
                    effort: ReasoningEffort(rawValue: value.effort),
                    fallbackModels: role == .reviewer ? reviewer.reviewerFallbacks : [nil],
                    fallbackEfforts: [nil], extraReadableDirectories: [], deniedTools: [], protectedPaths: [],
                    guardMode: .off, timeout: .seconds(30))
            }
            let decomposer = RuntimeDecomposer(runtime: runtime(.decomposer), configuration: config(.decomposer))
            var team = AgentTeam(name: "Pin fixture", decomposer: decomposer,
                                 testAuthor: RuntimeTestAuthor(runtime: runtime(.testAuthor), configuration: config(.testAuthor)),
                                 implementer: RuntimeImplementer(runtime: runtime(.implementer), configuration: config(.implementer)))
            team.owner = RuntimeOwner(runtime: runtime(.owner), configuration: config(.owner))
            team.reviewer = RuntimeReviewer(runtime: runtime(.reviewer), configuration: config(.reviewer))
            team.diagnoser = RuntimeDiagnoser(runtime: runtime(.diagnoser), configuration: config(.diagnoser))
            team.runSettings = { profile.settings(for: $0) }
            return team
        }

        func run(_ request: AgentRuntimeRequest, as role: AgentRole) async throws -> AgentRuntimeResult {
            calls.append(Call(role: role, request: request))
            if role == fallbackRole, let copilot { return try await copilot.run(request) }
            if role == .testAuthor { try FixtureWorkspace.writeTest(in: request.workingDirectory) }
            if role == .reviewer {
                return AgentRuntimeResult(outcome: .finished, output: Self.response(for: role), usage: nil,
                                          model: request.model, effort: request.effort,
                                          runtimeName: "fixture-runtime", runtimeVersion: "1")
            }
            return AgentRuntimeResult(output: Self.response(for: role))
        }

        private static func response(for role: AgentRole) -> String {
            switch role {
            case .decomposer: #"{"children":[{"title":"Small change","acceptanceCriteria":["Keep the workflow settings"]}]}"#
            case .reviewer: #"{"passed":true,"findings":[]}"#
            case .diagnoser: #"{"cause":"Fixture escalation","nextStep":"Review the escalation"}"#
            default: ""
            }
        }
    }

    private struct BoundRuntime: AgentRuntime {
        let role: AgentRole
        let probe: Probe

        func run(_ request: AgentRuntimeRequest) async throws -> AgentRuntimeResult {
            try await probe.run(request, as: role)
        }
    }

    private struct FixtureWorkspace: Workspace {
        let root: URL
        let testArea = "Tests/"
        let agentContext = ""
        func prepare() async throws {}
        func branch(for id: NodeID) -> String { "agentos/\(id)" }
        func worktree(for id: NodeID) -> URL { root.appending(path: id) }
        func createWorktree(for id: NodeID) async throws -> URL {
            let directory = worktree(for: id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }
        func removeWorktree(for id: NodeID) async throws {}
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? { "candidate" }
        func head(of directory: URL) async throws -> String { "candidate" }
        func changedFiles(in directory: URL) async throws -> [String] { ["Tests/Acceptance/Acceptance.swift"] }
        func reviewContext(in directory: URL, against branch: String) async throws -> ReviewContext {
            ReviewContext(baseBranch: branch, commit: "candidate", fullDiff: "+// Fixture test",
                          changedFiles: try await changedFiles(in: directory), recentChanges: [], uiEvidence: nil)
        }
        func testFolder(for spec: NodeSpec) -> String { "Tests/Acceptance" }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {}
        func landOnMain(_ id: NodeID) async throws -> String { "landed" }
        func existingComponents() -> [String] { ["Engine"] }
        func prepareBuild(in directory: URL) async throws {}
        func createSnapshot() async throws -> URL? { root }

        static func writeTest(in directory: URL) throws {
            let folder = directory.appending(path: "Tests/Acceptance")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "// Fixture test\n".write(to: folder.appending(path: "Acceptance.swift"), atomically: true, encoding: .utf8)
        }
    }

    private struct NoExternal: ExternalDependencySource {
        func deliveredKeys() async -> Set<String> { [] }
    }

    private struct Checks: CheckRunner {
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            CheckOutput(passed: true, summary: "Fixture passed", log: "")
        }
    }
}
