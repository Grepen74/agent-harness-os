import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import CryptoKit
import Foundation
import Synchronization
import Testing

extension GH_259Tests {
    enum Profile: String, Sendable {
        case original, current

        static let roles: [AgentRole] = [.decomposer, .testAuthor, .implementer, .reviewer]
        static let instructionsPath = "review.md"

        var instructions: Data {
            Data((self == .original ? "Check authorization boundaries.\n" : "Check transaction isolation.\n").utf8)
        }

        var blobID: String {
            let blob = Data("blob \(instructions.count)\u{0}".utf8) + instructions
            return Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined()
        }

        var policy: AgentOSCore.Policy {
            var policy = AgentOSCore.Policy()
            policy.review.level = self == .original ? .agentAndHuman : .agent
            policy.review.areas = ["Billing": self == .original ? .agentAndHuman : .agent]
            policy.review.maxRounds = self == .original ? 2 : 4
            policy.review.instructions = Self.instructionsPath
            policy.review.reviewer = ReviewerSelection(type: "specific", model: settings(for: .reviewer)?.model)
            policy.guesswork = self == .original ? .ask : .autonomous
            policy.leafTestLayout = self == .original ? .ticket : .feature
            return policy
        }

        func settings(for role: AgentRole) -> AgentRunSettings? {
            guard Self.roles.contains(role) else { return nil }
            return AgentRunSettings(model: "\(rawValue)-\(role.rawValue)", effort: self == .original ? "low" : "high")
        }
    }

    struct Item: Sendable {
        let id: NodeID
        let ticket: String
    }

    struct Fixture: Sendable {
        static let starter = Participant.human("Morgan, requirement starter")
        static let requester = Participant.human("Alex, repin requester")
        static let label = "harness:repin"

        let directory: URL
        let store: FileLedgerStore
        let ledger: Ledger
        let artifacts: FileArtifactStore
        let checkout: Checkout
        let tracker = LocalTracker(project: "GH", store: nil)
        let runtime: RuntimeProbe
        let reviewer = ReviewProbe()

        init(holdImplementer: Bool = false) throws {
            let directory = FileManager.default.temporaryDirectory.appending(path: "GH-259-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let store = FileLedgerStore(fileURL: directory.appending(path: "ledger.jsonl"))
            self.directory = directory
            self.store = store
            ledger = try Ledger(store: store)
            artifacts = FileArtifactStore(directory: directory.appending(path: "artifacts"))
            checkout = Checkout(root: directory, profile: .original, landingHold: LandingHold())
            runtime = RuntimeProbe(held: holdImplementer)
        }

        func cleanUp() {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Could not clean up the GH-259 fixture: \(error)") }
        }

        func reconciler(_ profile: Profile, policy: AgentOSCore.Policy? = nil) -> Reconciler {
            let implementer = profile.settings(for: .implementer)
            let config = AgentRuntimeConfiguration(
                model: implementer?.model, effort: implementer.flatMap { ReasoningEffort(rawValue: $0.effort) },
                fallbackModels: [nil], fallbackEfforts: [nil], extraReadableDirectories: [],
                deniedTools: [], protectedPaths: [], guardMode: .off, timeout: .seconds(300))
            let idle = UnusedAgents()
            var team = AgentTeam(name: "Repin fixture", decomposer: idle, testAuthor: idle,
                                 implementer: RuntimeImplementer(runtime: runtime, configuration: config))
            team.reviewer = reviewer
            team.runSettings = { profile.settings(for: $0) }
            return Reconciler(ledger: ledger, tracker: tracker.adapter, external: NoExternalSystem(),
                              workspace: Checkout(root: directory, profile: profile, landingHold: checkout.landingHold),
                              artifacts: artifacts, checks: PassingChecks(), team: team, policy: policy ?? profile.policy)
        }

        func adopt(title: String, under parent: Item? = nil, kind: NodeKind = .composite,
                   adopted: Bool = true, split: Bool = false) async throws -> Item {
            let ticket = await tracker.createTicket(title: title, description: "Serve account holders.",
                                                    acceptanceCriteria: ["Return a response."],
                                                    parentKey: parent?.ticket, by: Self.starter)
            let item = Item(id: "wn-\(ticket.key)", ticket: ticket.key)
            if adopted {
                let spec = NodeSpec(id: item.id, parent: parent?.id, kind: kind, title: title,
                                    intent: ticket.description, acceptanceCriteria: ticket.acceptanceCriteria,
                                    touches: ["Sources/Service"])
                try await record([.nodeCreated(spec: spec, ticket: ticket.key)], on: item, by: Self.starter)
                if split { try await record([.phaseChanged(to: .split)], on: item) }
            }
            return item
        }

        func startedRequirement() async throws -> Item {
            let root = try await adopt(title: "Account services", split: true)
            await tracker.addLabel("harness:breakdown", to: root.ticket, by: Self.starter)
            try await round(reconciler(.original))
            try #require(try await node(root).gates.contains(.breakdown), "The fixture must open its first gate.")
            return root
        }

        func leaf(under parent: Item, title: String) async throws -> Item {
            let item = try await adopt(title: title, under: parent, kind: .leaf)
            let spec = try await node(item).spec
            let tree = try await checkout.createWorktree(for: item.id)
            let file = checkout.testFolder(for: spec) + "/ResponseTests.swift"
            let url = tree.appending(path: file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "import Testing\n".write(to: url, atomically: true, encoding: .utf8)
            // Both leaf worktrees keep the old checkout copy, even after the current committed file changes.
            try Profile.original.instructions.write(to: tree.appending(path: Profile.instructionsPath))
            try await record([.testsRecorded(files: [file], suite: spec.testTarget),
                              .testsFixed(digest: Hashing.digest(ofRecordedFiles: [file], in: tree)),
                              .phaseChanged(to: .ready)], on: item)
            return item
        }

        func queue(_ item: Item) async throws {
            let run = "submitted-\(item.id)"
            try await record([.gateOpened(.build)], on: item, by: Self.starter)
            try await record([.changeSubmitted(run: run, commit: checkout.candidate(for: item.id))],
                             on: item, by: .agent(run: run, role: .implementer))
            try await record([.phaseChanged(to: .landing)], on: item)
        }

        func node(_ item: Item) async throws -> NodeState {
            try #require(await ledger.workingState().nodes[item.id])
        }

        func record(_ kinds: [EventKind], on item: Item, by participant: Participant = .reconciler) async throws {
            try await ledger.append(kinds.map { LedgerEvent(node: item.id, by: participant, kind: $0) })
        }

        func pins(in ledger: Ledger) async
            -> [(event: LedgerEvent, settings: RequirementWorkflowSettings, fingerprint: String, artifact: StoredArtifact?)] {
            await ledger.allRecords().compactMap { record in
                guard case .requirementWorkflowPinned(let settings, let fingerprint, let artifact) = record.event.kind
                else { return nil }
                return (record.event, settings, fingerprint, artifact)
            }
        }

        func repin(_ item: Item, using reconciler: Reconciler, sourceLocation: SourceLocation = #_sourceLocation)
            async throws {
            await tracker.addLabel(Self.label, to: item.ticket, by: Self.requester)
            try await round(reconciler)
            let accepted = await ledger.records(for: item.id).contains {
                guard case .signalAccepted(let ticket, let command, _) = $0.event.kind else { return false }
                return ticket == item.ticket && command.label == Self.label
            }
            try #require(accepted, "The started requirement's repin must be accepted.", sourceLocation: sourceLocation)
        }

        func refuseRepin(on item: Item, using reconciler: Reconciler, waitForAgents: Bool = true,
                         sourceLocation: SourceLocation = #_sourceLocation, reason: (String) -> Bool) async throws {
            let before = await pins(in: ledger).map(\.event.id)
            await tracker.addLabel(Self.label, to: item.ticket, by: Self.requester)
            try await round(reconciler, waitForAgents: waitForAgents)
            let replies = await tracker.ticket(item.ticket)?.comments.map(\.text) ?? []
            #expect(replies.contains { $0.contains(Self.label) && reason($0) },
                    "Expected a repin refusal with the reason on \(item.ticket); got \(replies).",
                    sourceLocation: sourceLocation)
            let rejected = await ledger.allRecords().contains {
                guard case .signalRejected(let ticket, let command, let explanation) = $0.event.kind
                else { return false }
                return ticket == item.ticket && command.label == Self.label && reason(explanation)
            }
            #expect(rejected, "Repin must be refused, not ignored or accepted.", sourceLocation: sourceLocation)
            #expect(await pins(in: ledger).map(\.event.id) == before, sourceLocation: sourceLocation)
        }

        @discardableResult
        func round(_ reconciler: Reconciler, waitForAgents: Bool = true) async throws -> RoundReport {
            let report = try await withHangGuard("GH-259 reconcile round") {
                await reconciler.runRound(waitForAgents: waitForAgents)
            }
            try #require(report.safeStop == nil, "\(report.safeStop ?? "")")
            return report
        }

        func rounds(until condition: @escaping @Sendable () async throws -> Bool, using reconciler: Reconciler)
            async throws {
            try await withHangGuard("GH-259 reconcile until the observed step or idle") {
                while try await !condition(), !Task.isCancelled {
                    if try await round(reconciler).isIdle { return }
                }
            }
        }
    }

    actor RuntimeProbe: AgentRuntime {
        let held: Bool
        let entered = TestGate()
        let release = TestGate()
        private(set) var requests: [AgentRuntimeRequest] = []

        init(held: Bool) { self.held = held }

        func run(_ request: AgentRuntimeRequest) async throws -> AgentRuntimeResult {
            requests.append(request)
            entered.open()
            if held { try await release.wait() }
            return AgentRuntimeResult(output: "")
        }
    }

    actor ReviewProbe: Reviewer {
        private(set) var requests: [ReviewRequest] = []

        func review(_ request: ReviewRequest) async throws -> ReviewResult {
            requests.append(request)
            return ReviewResult(passed: true, findings: [])
        }
    }

    final class LandingHold: Sendable {
        let node = Mutex<NodeID?>(nil)
    }

    struct Checkout: Workspace {
        let root: URL
        let profile: Profile
        let landingHold: LandingHold
        let testArea = "Tests/"
        let agentContext = ""

        func committedWorkflowFile(at path: String) async throws -> CommittedWorkflowFile? {
            guard path == Profile.instructionsPath else { return nil }
            return CommittedWorkflowFile(blobID: profile.blobID, contents: profile.instructions)
        }

        func prepare() async throws {}
        func branch(for id: NodeID) -> String { "leaf/\(id)" }
        func worktree(for id: NodeID) -> URL { root.appending(path: id) }
        func createWorktree(for id: NodeID) async throws -> URL {
            let directory = worktree(for: id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }
        func removeWorktree(for id: NodeID) async throws { try FileManager.default.removeItem(at: worktree(for: id)) }
        func candidate(for id: NodeID) -> String { "candidate-\(id)" }
        func head(of directory: URL) async throws -> String { candidate(for: directory.lastPathComponent) }
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? {
            try await head(of: directory)
        }
        func changedFiles(in directory: URL) async throws -> [String] {
            ["Sources/Service/\(directory.lastPathComponent).swift"]
        }
        func reviewContext(in directory: URL, against branch: String) async throws -> ReviewContext {
            try await ReviewContext(baseBranch: branch, commit: head(of: directory),
                                    fullDiff: "+ response", changedFiles: changedFiles(in: directory),
                                    recentChanges: [], uiEvidence: nil)
        }
        func testFolder(for spec: NodeSpec) -> String { testArea + spec.id }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {}
        func landOnMain(_ id: NodeID) async throws -> String { candidate(for: id) }
        func whyLandingMustWait(for id: NodeID) async throws -> String? {
            landingHold.node.withLock { $0 == id } ? "The fixture holds the candidate before landing." : nil
        }
        func existingComponents() -> [String] { [] }
        func prepareBuild(in directory: URL) async throws {}
    }

    struct PassingChecks: CheckRunner {
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            CheckOutput(passed: true, summary: "Fixture checks passed", log: "Passed")
        }
    }

    struct UnusedAgents: Decomposer, TestAuthor {
        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            Issue.record("The fixture's breakdown is already recorded.")
            return Breakdown(children: [])
        }

        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            Issue.record("The fixture's tests are already locked.")
            return AgentReport()
        }
    }
}
