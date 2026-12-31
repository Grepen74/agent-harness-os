import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import CryptoKit
import Foundation
import Testing

extension GH_256Tests {
    struct Configuration {
        var policy: Policy
        var runs = Dictionary(uniqueKeysWithValues: AgentRole.allCases.map {
            ($0.rawValue, AgentRunSettings(model: "model-\($0.rawValue)", effort: "high"))
        })
        var deniedTools = ["original-denied-tool"]
        var timeout = 600
        var checkCommand = "printf 'original check command\\n'"

        init() {
            policy = Policy(guesswork: .assumeAndReport)
            policy.review.level = .agent
            policy.review.areas = ["Engine": .agentAndHuman, "Storage": .agent]
            policy.review.instructions = Fixture.originalPath
            policy.review.maxRounds = 3
            policy.review.reviewer.model = "reviewer-selected"
        }
    }

    struct Fixture: Sendable {
        static let originalPath = "docs/review.md"
        static let otherPath = "docs/alternate-review.md"
        static let missingPath = "docs/not-yet-on-main.md"
        static let original = Data("Review the exact candidate.\n\nKeep the final newline.\n".utf8)
        static let replacement = Data("These updated instructions must not replace the pin.\n".utf8)
        static let alternate = Data("Follow the new review checklist.\n".utf8)
        static let person = Participant.human("Fixture operator")

        let ledger: Ledger
        let store: FileLedgerStore
        let checkout: Checkout
        let agents: Agents
        let artifacts: FileArtifactStore
        private let root: URL
        private let tracker = LocalTracker(project: "GH256", store: nil)

        init(assumptions: Bool = false, rejectAcceptanceTests: Bool = false, legacy: String? = nil,
             alternateInstructions: Data = original) throws {
            let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            let base = ProcessInfo.processInfo.environment["GH256_FIXTURE_SCRATCH"].map { URL(filePath: $0) }
                ?? package.appending(path: ".build")
            root = base.appending(path: "GH256-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = root.appending(path: "ledger.jsonl")
            if let legacy { try legacy.write(to: file, atomically: true, encoding: .utf8) }
            store = FileLedgerStore(fileURL: file)
            ledger = try Ledger(store: store)
            checkout = Checkout(root: root.appending(path: "worktrees"), alternateInstructions: alternateInstructions)
            agents = Agents(assumptions: assumptions, rejectAcceptanceTests: rejectAcceptanceTests)
            artifacts = FileArtifactStore(directory: root.appending(path: "artifacts"))
        }

        func reconciler(_ config: Configuration, runRealCheck: Bool = false,
                        closedTicket: String? = nil) throws -> Reconciler {
            var team = AgentTeam(name: "GH-256", decomposer: agents, testAuthor: agents, implementer: agents)
            team.owner = agents
            team.reviewer = agents
            let runs = config.runs
            team.runSettings = { runs[$0.rawValue] }
            let repoConfig = RepoConfig(test: .init(command: config.checkCommand, only: config.checkCommand))
            var effective = EffectivePolicy.resolve(harness: HarnessSettings(), repo: repoConfig, defaultBranch: "main")
            effective.policy = config.policy
            effective.maxParallelAgents = config.policy.maxParallelAgents
            effective.deniedTools = config.deniedTools
            effective.agentTimeouts["implementer"] = config.timeout
            let adapter = LocalTrackerAdapter(tracker: tracker)
            let trackerAdapter: any TrackerAdapter
            if let closedTicket {
                trackerAdapter = ClosedTicketTracker(base: adapter, closedTicket: closedTicket)
            } else {
                trackerAdapter = adapter
            }
            return Reconciler(
                ledger: ledger, tracker: trackerAdapter, external: NoExternalSystem(),
                workspace: checkout, artifacts: artifacts,
                checks: runRealCheck ? CommandCheckRunner(config: repoConfig) as any CheckRunner : agents,
                team: team, policy: config.policy, requirementBranches: checkout,
                effectivePolicyJSON: try RepositoryRunPolicy(policy: effective, config: repoConfig).json())
        }

        func makeRepository() async throws -> RepositoryLocation {
            let directory = root.appending(path: "repository")
            try Self.write(Self.original, to: directory.appending(path: Self.originalPath))
            try await git(["init", "-q", "-b", "main"], in: directory)
            try await git(["add", Self.originalPath], in: directory)
            try await git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                           "commit", "-qm", "Review instructions"], in: directory)
            let commit = try await git(["rev-parse", "HEAD"], in: directory)
            return RepositoryLocation(root: directory, identity: directory.path, branch: "main",
                                      commit: commit.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        @discardableResult
        private func git(_ arguments: [String], in directory: URL) async throws -> String {
            let result = try await ProcessRunner.run("/usr/bin/env", ["git"] + arguments,
                                                     in: directory, timeout: .seconds(120), environmentPolicy: .harness)
            try #require(result.status == 0, "\(arguments): \(result.output)")
            return result.output
        }

        func session(_ config: Configuration, in location: RepositoryLocation,
                     runtime: WritingRuntime) throws -> RepositorySession {
            let runtimeConfig = AgentRuntimeConfiguration(
                model: nil, effort: nil, fallbackModels: [], fallbackEfforts: [], extraReadableDirectories: [],
                deniedTools: [], protectedPaths: [], guardMode: .off, timeout: .seconds(120))
            var team = AgentTeam(name: "GH-256", decomposer: agents, testAuthor: agents,
                                 implementer: RuntimeImplementer(runtime: runtime, configuration: runtimeConfig))
            if config.policy.pipeline == .singleOwner {
                team.owner = RuntimeOwner(runtime: runtime, configuration: runtimeConfig)
                team.reviewer = agents
            }
            team.singleOwnerReviewer = agents
            let repoConfig = RepoConfig(test: .init(command: config.checkCommand),
                                        leafTests: .init(target: "Checks", folder: "Tests/Checks"))
            var policy = EffectivePolicy.resolve(harness: HarnessSettings(), repo: repoConfig, defaultBranch: "main")
            policy.policy = config.policy
            return try RepositorySession(location: location, storage: root.appending(path: "session"),
                                         ledger: ledger, config: repoConfig, policy: policy, team: team,
                                         checks: agents, tracker: tracker)
        }

        func addRoot() async throws -> NodeReference {
            try await addNode(parent: nil)
        }

        func addLeaf(under parent: NodeReference) async throws -> NodeReference {
            try await addNode(parent: parent)
        }

        private func addNode(parent: NodeReference?) async throws -> NodeReference {
            let ticket = await tracker.createTicket(title: "Count readings", description: "Report the number of readings.",
                                                    acceptanceCriteria: ["Return one for one reading."],
                                                    parentKey: parent?.ticket, by: Self.person)
            let node = NodeReference(id: "wn-\(ticket.key)", ticket: ticket.key)
            let spec = NodeSpec(id: node.id, parent: parent?.id, kind: parent == nil ? .composite : .leaf,
                                title: ticket.title, intent: ticket.description,
                                acceptanceCriteria: ticket.acceptanceCriteria, touches: [node.id],
                                predictedPaths: [Checkout.source(node.id)])
            let events: [EventKind] = [.nodeCreated(spec: spec, ticket: ticket.key)]
                + (parent == nil ? [.phaseChanged(to: .split)] : [])
            try await ledger.append(events.map { LedgerEvent(node: node.id, by: Self.person, kind: $0) })
            return node
        }

        func startRoot(using reconciler: Reconciler) async throws -> NodeReference {
            let root = try await addRoot()
            try await open(.go, on: root, using: reconciler)
            return root
        }

        func label(_ command: HarnessCommand, on node: NodeReference) async {
            await tracker.addLabel(command.label, to: node.ticket, by: Self.person)
        }

        func ticket(_ node: NodeReference) async -> Ticket? { await tracker.ticket(node.ticket) }

        func record(_ kinds: [EventKind], on node: NodeReference) async throws {
            try await ledger.append(kinds.map { LedgerEvent(node: node.id, by: Self.person, kind: $0) })
        }

        func open(_ command: HarnessCommand, on root: NodeReference, using reconciler: Reconciler) async throws {
            await label(command, on: root)
            try await round(reconciler)
            let records = await ledger.allRecords()
            try #require(records.contains {
                if case .signalAccepted(root.ticket, command, _) = $0.event.kind { return true }
                return false
            }, "The fixture must actually open the requested gate.")
        }

        func changeMainInstructions(at path: String = Self.originalPath) async throws {
            await checkout.advanceMain(updating: path)
            let tip = try await checkout.mainTip()
            try await ledger.record(Baseline(commit: tip, passed: true, summary: "Baseline passed", seconds: 0, log: nil))
        }

        @discardableResult
        func round(_ reconciler: Reconciler) async throws -> RoundReport {
            try await withHangGuard("GH-256 round completes") {
                let round = await reconciler.runRound(waitForAgents: true)
                try #require(round.safeStop == nil, "\(round.safeStop ?? "")")
                return round
            }
        }

        func settle(_ reconciler: Reconciler) async throws {
            try await withHangGuard("GH-256 workflow settles") {
                while !Task.isCancelled {
                    let round = await reconciler.runRound(waitForAgents: true)
                    try #require(round.safeStop == nil, "\(round.safeStop ?? "")")
                    if round.isIdle { return }
                }
                throw CancellationError()
            }
        }

        func pins(for id: NodeID, in reopened: Ledger? = nil) async -> [Pin] {
            await (reopened ?? ledger).records(for: id).compactMap { record in
                guard case let .requirementWorkflowPinned(settings, fingerprint, artifact) = record.event.kind
                else { return nil }
                return Pin(settings: settings, fingerprint: fingerprint, artifact: artifact)
            }
        }

        func cleanUp() {
            do { try FixtureFolder.remove(root) }
            catch { Issue.record("Could not clean up GH-256 fixture: \(error)") }
        }

        static func gitBlobID(_ contents: Data) -> String {
            let blob = Data("blob \(contents.count)\u{0}".utf8) + contents
            return Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined()
        }

        struct NodeReference: Sendable {
            let id: NodeID
            let ticket: String
        }

        struct Pin: Sendable {
            let settings: RequirementWorkflowSettings
            let fingerprint: String
            let artifact: StoredArtifact?
        }

        private struct ClosedTicketTracker: TrackerAdapter {
            let base: LocalTrackerAdapter
            let closedTicket: String

            func isClosed(_ key: String) async -> Bool { key == closedTicket }
            func pendingSignals() async -> [Signal] { await base.pendingSignals() }
            func ticket(_ key: String) async -> Ticket? { await base.ticket(key) }
            func contextTickets() async -> [Ticket] { await base.contextTickets() }
            func consume(_ signal: Signal, reply: String) async { await base.consume(signal, reply: reply) }
            func createChildTicket(parent: String, spec: NodeSpec, by who: Participant) async -> String {
                await base.createChildTicket(parent: parent, spec: spec, by: who)
            }
            func comment(on key: String, _ text: String) async { await base.comment(on: key, text) }
            func setStatus(of key: String, to status: String) async { await base.setStatus(of: key, to: status) }
        }

        actor WritingRuntime: AgentRuntime {
            private(set) var roles: [NodeID: Set<AgentRole>] = [:]

            func run(_ request: AgentRuntimeRequest) async throws -> AgentRuntimeResult {
                let directory = request.workingDirectory
                let role = request.guardRules.role
                roles[directory.lastPathComponent, default: []].insert(role)
                try Fixture.write(Data("func sampleCount() -> Int { 1 }\n".utf8),
                                  to: directory.appending(path: Checkout.source(directory.lastPathComponent)))
                if role == .owner {
                    let folder = request.guardRules.scope.testFolder
                    try Fixture.write(Data("import Testing\n@Test func countsOneReading() { #expect(1 == 1) }\n".utf8),
                                      to: directory.appending(path: "\(folder)/Acceptance.swift"))
                }
                return AgentRuntimeResult(output: "")
            }
        }

        actor Agents: Decomposer, TestAuthor, Implementer, Owner, Reviewer, CheckRunner {
            struct Review: Sendable {
                let node: NodeID
                let stage: ReviewStage
                let instructions: String
                let worktreeBytes: Data
            }

            let assumptions: Bool
            let rejectAcceptanceTests: Bool
            private(set) var reviews: [Review] = []
            private(set) var calls: [(node: NodeID, role: AgentRole)] = []

            init(assumptions: Bool, rejectAcceptanceTests: Bool) {
                self.assumptions = assumptions
                self.rejectAcceptanceTests = rejectAcceptanceTests
            }

            func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown { Breakdown(children: []) }

            func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
                calls.append((task.spec.id, .testAuthor))
                try writeTests(task)
                return report
            }

            func implement(_ task: AgentTask) async throws -> AgentReport {
                calls.append((task.spec.id, .implementer))
                try writeSource(task)
                return AgentReport()
            }

            func own(_ task: AgentTask) async throws -> AgentReport {
                calls.append((task.spec.id, .owner))
                try writeTests(task)
                try writeSource(task)
                return report
            }

            func review(_ request: ReviewRequest) async throws -> ReviewResult {
                let bytes = try Data(contentsOf: request.directory.appending(path: originalPath))
                reviews.append(Review(node: request.spec.id, stage: request.stage, instructions: request.instructions,
                                      worktreeBytes: bytes))
                if rejectAcceptanceTests && request.stage == .acceptanceTests {
                    return ReviewResult(passed: false, findings: ["Check the empty input case."])
                }
                return ReviewResult(passed: true, findings: [])
            }

            func runChecks(in directory: URL, only suite: String?) async -> CheckOutput {
                CheckOutput(passed: true, summary: "Passed", log: "Test run with 1 test passed")
            }

            private var report: AgentReport {
                AgentReport(assumptions: assumptions ? ["Use one sample (follows docs/review.md: candidate)."] : [])
            }

            private func writeTests(_ task: AgentTask) throws {
                try Fixture.write(Data("import Testing\n@Test func countsOneReading() { #expect(1 == 1) }\n".utf8),
                                  to: task.directory.appending(path: "\(task.testFolder)/Acceptance.swift"))
            }

            private func writeSource(_ task: AgentTask) throws {
                try Fixture.write(Data("func sampleCount() -> Int { 1 }\n".utf8),
                                  to: task.directory.appending(path: Checkout.source(task.spec.id)))
            }
        }

        actor Checkout: Workspace, RequirementBranchRepository {
            private nonisolated let root: URL
            private var main = "initial-main"
            private var revisions: [String: [String: Data]]
            private var tips: [String: String] = [:]
            private var leafRequirements: [NodeID: String] = [:]
            private(set) var publishingRequests: [Bool] = []
            nonisolated let testArea = "Tests/"
            nonisolated let agentContext = ""
            nonisolated let defaultBranch = "main"

            init(root: URL, alternateInstructions: Data) {
                self.root = root
                revisions = ["initial-main": [originalPath: original, otherPath: alternateInstructions]]
            }

            func prepare() async throws {}
            func advanceMain(updating path: String) {
                main = "updated-main"
                revisions[main] = revisions["initial-main"]
                revisions[main]?[path] = replacement
            }

            func committedWorkflowFile(at path: String) async throws -> CommittedWorkflowFile? {
                revisions[main]?[path].map { CommittedWorkflowFile(blobID: gitBlobID($0), contents: $0) }
            }

            nonisolated func requirementBranch(for ticket: String) -> String { "agentos/\(ticket)" }
            func tip(of branch: String) async throws -> String? { branch == defaultBranch ? main : tips[branch] }
            func refreshMain(publishing: Bool) async throws -> String? {
                publishingRequests.append(publishing)
                return nil
            }

            func prepareRequirementBranch(for requirement: NodeIdentity, leaves: [NodeID]) async throws -> String? {
                let branch = requirementBranch(for: requirement.ticketKey)
                for leaf in leaves { leafRequirements[leaf] = branch }
                guard tips[branch] == nil else { return nil }
                tips[branch] = main
                return main
            }

            func isAncestor(_ ancestor: String, of descendant: String) async throws -> Bool {
                ancestor == descendant || (ancestor == "initial-main" && descendant == "updated-main")
            }

            func mergeMain(_ main: String, into branch: String) async throws -> RebaseResult {
                tips[branch] = main
                return .clean
            }

            func changedFiles(in commit: String) async throws -> [String] { [originalPath] }
            func requirementIsMerged(_ requirement: NodeIdentity) async throws -> Bool { true }
            nonisolated func branch(for id: NodeID) -> String { "agentos/leaf/\(id)" }
            nonisolated func worktree(for id: NodeID) -> URL { root.appending(path: id) }
            nonisolated func testFolder(for spec: NodeSpec) -> String { "Tests/\(spec.id)" }
            nonisolated func existingComponents() -> [String] { [] }
            nonisolated static func source(_ id: NodeID) -> String { "Sources/\(id).swift" }

            func createWorktree(for id: NodeID) async throws -> URL {
                let directory = worktree(for: id)
                try rebaseFiles(in: directory)
                return directory
            }

            private func rebaseFiles(in directory: URL) throws {
                let id = directory.lastPathComponent
                let revision = try #require(leafRequirements[id].flatMap { tips[$0] })
                for (path, contents) in try #require(revisions[revision]) {
                    try Fixture.write(contents, to: directory.appending(path: path))
                }
            }

            func removeWorktree(for id: NodeID) async throws { try FixtureFolder.remove(worktree(for: id)) }
            func commitAll(in directory: URL, message: String, author: String) async throws -> String? {
                try await head(of: directory)
            }
            func head(of directory: URL) async throws -> String { Hashing.digest(of: directory) }
            func changedFiles(in directory: URL) async throws -> [String] {
                let id = directory.lastPathComponent
                return ["Tests/\(id)/Acceptance.swift", Self.source(id)].filter {
                    FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
                }
            }

            func reviewContext(in directory: URL, against branch: String) async throws -> ReviewContext {
                let files = try await changedFiles(in: directory)
                return try await ReviewContext(baseBranch: branch, commit: head(of: directory),
                                               fullDiff: files.joined(separator: "\n"), changedFiles: files,
                                               recentChanges: [], uiEvidence: nil)
            }

            func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult {
                try rebaseFiles(in: directory)
                return .clean
            }
            func abortRebase(_ directory: URL) async throws {}
            func resetForRework(_ directory: URL) async throws {}
            func landOnMain(_ id: NodeID) async throws -> String { try await head(of: worktree(for: id)) }
            func prepareBuild(in directory: URL) async throws {}
        }

        private static func write(_ contents: Data, to file: URL) throws {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: file, options: .atomic)
        }
    }

    // On-disk pre-upgrade JSONL, first five records from the existing GH-202 legacy fixture.
    static let legacyLedger = #"""
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000001","kind":{"nodeCreated":{"spec":{"acceptanceCriteria":["Legacy acceptance"],"dependsOn":[],"id":"old-parent","intent":"Legacy work","kind":"composite","profile":"simple-app","title":"old-parent","touches":["Engine"]},"ticket":"OLD-1"}},"node":"old-parent"},"hash":"1ebd08a8ec7a56ceccf802376d0ceb8d1142e5c89e9c115a62608d167d264ae1","position":0,"previousHash":"0000000000000000000000000000000000000000000000000000000000000000"}
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000002","kind":{"nodeCreated":{"spec":{"acceptanceCriteria":["Legacy acceptance"],"dependsOn":[],"id":"old-leaf","intent":"Legacy work","kind":"leaf","parent":"old-parent","profile":"simple-app","title":"old-leaf","touches":["Engine"]},"ticket":"OLD-2"}},"node":"old-leaf"},"hash":"a7fd05e8b9fcd83fe3131c75c9aec38a6262982b863bc6edeccdce0989b36835","position":1,"previousHash":"1ebd08a8ec7a56ceccf802376d0ceb8d1142e5c89e9c115a62608d167d264ae1"}
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"human":{"_0":"Legacy operator"}},"id":"00000000-0000-0000-0000-000000000003","kind":{"gateOpened":{"_0":"build"}},"node":"old-parent"},"hash":"790091975821bb65ca9b1b6079ace45a1f417ba5f0f8a4db469bf436c1b0d467","position":2,"previousHash":"a7fd05e8b9fcd83fe3131c75c9aec38a6262982b863bc6edeccdce0989b36835"}
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000004","kind":{"testsFixed":{"digest":"legacy-tests"}},"node":"old-leaf"},"hash":"d0ab8cdee669404c56327eef9c3566e529298cd3243dbb4b41ba1dfa1650512c","position":3,"previousHash":"790091975821bb65ca9b1b6079ace45a1f417ba5f0f8a4db469bf436c1b0d467"}
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000005","kind":{"phaseChanged":{"to":"building"}},"node":"old-leaf"},"hash":"382937b5ff54a9034f6d9db05581df3564279e6828888b79200c13dfd5164eb3","position":4,"previousHash":"d0ab8cdee669404c56327eef9c3566e529298cd3243dbb4b41ba1dfa1650512c"}
    """#
}
