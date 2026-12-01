import Foundation
import Testing
import AgentOSAdapters
@testable import AgentOSCore

extension GH_81Tests {
    private static let ticket = "GH-81"
    static let area = "Tests/Acceptance/"
    static let behaviourSuite = "SlotRefillTests"
    static let featureSuite = area + "Landing/SlotRefillTests.swift"
    static let featureHelper = area + "Landing/SlotRefillTestsSupport.swift"
    static let spec = NodeSpec(
        id: "wn-GH-81", parent: nil, kind: .leaf, title: "Refill free landing slots",
        intent: "Fill a free slot with ready work", acceptanceCriteria: ["Free slots receive ready work"],
        touches: ["Sources"])
    static var ticketFolder: String { area + spec.testTarget }

    enum MarkerStyle: CaseIterable, Sendable {
        case trait, comment, xctest, empty
    }

    enum SuiteShape: CaseIterable, Sendable {
        case attributed, inferredFromTests, xctest

        var source: String {
            switch self {
            case .attributed:
                """
                import Testing
                @Suite(.ticket("GH-81"))
                struct SlotRefillTests { @Test func fillsAFreeSlot() {} }

                """
            case .inferredFromTests:
                """
                import Testing
                // Ticket: GH-81
                struct SlotRefillTests { @Test func fillsAFreeSlot() {} }

                """
            case .xctest:
                """
                import XCTest
                // Ticket: GH-81
                final class SlotRefillTests: XCTestCase { func testFillsAFreeSlot() {} }

                """
            }
        }
    }

    static func existingTests(_ style: MarkerStyle) -> [String: String] {
        switch style {
        case .trait:
            [area + "Landing/ExistingSlotsTests.swift":
                "import Testing\n@Suite(.ticket(\"GH-9\")) struct ExistingSlotsTests { @Test func exists() {} }\n"]
        case .comment:
            [area + "Landing/ExistingSlotsTests.swift":
                "import Testing\n// Ticket: GH-9\n@Suite struct ExistingSlotsTests { @Test func exists() {} }\n"]
        case .xctest:
            [area + "Landing/ExistingSlotsTests.swift":
                "import XCTest\n// Ticket: GH-9\nfinal class ExistingSlotsTests: XCTestCase { func testExists() {} }\n"]
        case .empty:
            ["Package.swift": """
                // swift-tools-version: 6.0
                import PackageDescription
                let package = Package(name: "Fixture", targets: [
                    .testTarget(name: "Acceptance", path: "Tests/Acceptance")
                ])

                """]
        }
    }

    static func expectInstruction(_ prompt: String, _ pattern: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let normalized = prompt.replacingOccurrences(of: "`", with: "")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(
            normalized.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil,
            "Missing author instruction matching \(pattern)", sourceLocation: sourceLocation
        )
    }

    static func replay(_ records: [RecordedEvent]) throws -> Ledger {
        let decoded = try JSONDecoder().decode([RecordedEvent].self, from: JSONEncoder().encode(records))
        let store = InMemoryLedgerStore()
        store.append(decoded)
        return try Ledger(store: store)
    }

    final class Fixture: Sendable {
        let root: URL
        let ledger: Ledger
        let workspace: MemoryWorkspace
        let author: Author
        let preflight: ObservingPreflight
        let reconciler: Reconciler
        private let layout: LeafTestLayout?
        private let recorded: [String]?

        init(
            layout: LeafTestLayout?, baseline: [String: String] = [:],
            edits: [String: String?] = [:], recorded: [String]? = nil, updatedTests: [String] = []
        ) throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: "GH-81-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            self.layout = layout
            self.recorded = recorded
            ledger = try Ledger()
            let config = try RepoConfig.parse("""
                {"test":{"command":"swift test","only":"--filter {suite}"},
                 "leafTests":{"target":"Acceptance","folder":"Tests/Acceptance","layout":"\((layout ?? .ticket).rawValue)"}}
                """).config
            let repositoryWorkspace = try RepositoryWorkspace(
                root: root, storage: root.appending(path: "storage"), config: config,
                landingBranch: "agentos/main", defaultBranch: "main")
            workspace = MemoryWorkspace(root: root.appending(path: "worktree"), baseline: baseline, repository: repositoryWorkspace)
            author = Author(workspace: workspace, edits: edits, updatedTests: updatedTests)
            preflight = ObservingPreflight(ledger: ledger)
            let services = Services()
            var policy = Policy(guesswork: .autonomous)
            policy.review.level = .none
            reconciler = Reconciler(
                ledger: ledger, tracker: services, external: services, workspace: workspace,
                artifacts: services, checks: services,
                team: AgentTeam(name: "GH-81", decomposer: services, testAuthor: author, implementer: services),
                policy: policy, acceptanceTestPreflight: preflight)
        }

        func start() async throws {
            var kinds: [EventKind] = [.nodeCreated(spec: GH_81Tests.spec, ticket: GH_81Tests.ticket)]
            if let layout { kinds.append(.testLayoutChosen(layout: layout)) }
            if let recorded {
                kinds += [
                    .runStarted(run: "earlier-author", role: .testAuthor),
                    .testsRecorded(files: recorded, suite: GH_81Tests.behaviourSuite),
                    .runFinished(run: "earlier-author", outcome: "acceptance tests committed"),
                    .brokenTestReported(.init(testName: "SlotRefillTests.fillsAFreeSlot", reason: "Revise the test fixture")),
                ]
            }
            try await ledger.append(kinds.map { LedgerEvent(node: GH_81Tests.spec.id, by: .reconciler, kind: $0) })
            let current = try await node()
            _ = try await reconciler.authorTests(current)
        }

        func node() async throws -> NodeState {
            try #require(await ledger.workingState().nodes[GH_81Tests.spec.id])
        }

        func retry(edits: [String: String?]) async throws {
            await author.replaceEdits(edits)
            try await ledger.append([
                LedgerEvent(node: GH_81Tests.spec.id, by: .reconciler, kind: .flagCleared(.escalated)),
            ])
            _ = try await reconciler.authorTests(node())
        }

        func authorPrompt() async throws -> String {
            let task = try #require(await author.tasks.first)
            return CopilotTestAuthor.prompt(for: task)
        }

        func removeFiles() {
            do { try FileManager.default.removeItem(at: root) }
            catch { Issue.record("Couldn't remove GH-81 fixture files: \(error)") }
        }
    }

    actor Author: TestAuthor {
        let workspace: MemoryWorkspace
        private var edits: [String: String?]
        let updatedTests: [String]
        private(set) var tasks: [AgentTask] = []

        init(workspace: MemoryWorkspace, edits: [String: String?], updatedTests: [String]) {
            self.workspace = workspace
            self.edits = edits
            self.updatedTests = updatedTests
        }
        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            tasks.append(task)
            try await workspace.apply(edits)
            return AgentReport(updatedTests: updatedTests)
        }
        func replaceEdits(_ edits: [String: String?]) { self.edits = edits }
    }

    actor ObservingPreflight: AcceptanceTestPreflight {
        let ledger: Ledger
        private(set) var observedNodes: [NodeState] = []
        init(ledger: Ledger) { self.ledger = ledger }
        func compileTests(in directory: URL, testFolder: String, expectedAPI: [String]) async -> AcceptanceTestPreflightResult {
            if let node = await ledger.workingState().nodes[GH_81Tests.spec.id] { observedNodes.append(node) }
            return .compiled
        }
    }

    actor MemoryWorkspace: Workspace {
        nonisolated let root: URL
        nonisolated let repository: RepositoryWorkspace
        let baseline: [String: String]
        private var committed: [String: String]

        init(root: URL, baseline: [String: String], repository: RepositoryWorkspace) {
            self.root = root
            self.baseline = baseline
            self.committed = baseline
            self.repository = repository
        }
        nonisolated var testArea: String { GH_81Tests.area }
        nonisolated var agentContext: String {
            let framework = baseline.values.contains { $0.contains("import XCTest") } ? "XCTest" : "Swift Testing"
            return repository.agentContext + " The Acceptance target uses \(framework)."
        }
        nonisolated func testFolder(for spec: NodeSpec) -> String { repository.testFolder(for: spec) }
        nonisolated func worktree(for id: NodeID) -> URL { root }
        nonisolated func branch(for id: NodeID) -> String { "agentos/leaf/\(id)" }
        func prepare() async throws {}
        func createWorktree(for id: NodeID) async throws -> URL {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for file in try diskFiles().keys { try apply([file: nil]) }
            committed = baseline
            try apply(baseline.mapValues { Optional($0) })
            return root
        }
        func removeWorktree(for id: NodeID) async throws {}
        func apply(_ edits: [String: String?]) throws {
            for (file, contents) in edits {
                let url = root.appending(path: file)
                if let contents {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try contents.write(to: url, atomically: true, encoding: .utf8)
                } else if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            }
        }
        private func diskFiles() throws -> [String: String] {
            let enumerator = try #require(FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey]))
            let rootComponents = root.resolvingSymlinksInPath().pathComponents
            var files: [String: String] = [:]
            for case let file as URL in enumerator {
                if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    let components = file.resolvingSymlinksInPath().pathComponents
                    try #require(Array(components.prefix(rootComponents.count)) == rootComponents)
                    let path = components.dropFirst(rootComponents.count).joined(separator: "/")
                    files[path] = try String(contentsOf: file, encoding: .utf8)
                }
            }
            return files
        }
        func addedFiles(in directory: URL) async throws -> [String] {
            try diskFiles().keys.filter { committed[$0] == nil }.sorted()
        }
        func discardChanges(keeping paths: [String], in directory: URL) async throws {
            let files = try diskFiles()
            for path in Set(files.keys).union(committed.keys) {
                let kept = paths.contains {
                    let prefix = $0.hasSuffix("/") ? String($0.dropLast()) : $0
                    return path == prefix || path.hasPrefix(prefix + "/")
                }
                if !kept { try apply([path: committed[path]]) }
            }
        }
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? {
            let next = try diskFiles()
            guard next != committed else { return nil }
            committed = next
            return "acceptance-tests"
        }
        func committedFiles() -> [String: String] { committed }
        func changedFiles(in directory: URL) async throws -> [String] {
            Set(baseline.keys).union(committed.keys).filter { baseline[$0] != committed[$0] }.sorted()
        }
        func head(of directory: URL) async throws -> String { "acceptance-tests" }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {}
        func landOnMain(_ id: NodeID) async throws -> String { throw AgentFailure("GH-81 never lands work") }
        nonisolated func existingComponents() -> [String] { ["Sources"] }
        func prepareBuild(in directory: URL) async throws {}
    }

    struct Services: TrackerAdapter, ExternalDependencySource, ArtifactStore, CheckRunner, Decomposer, Implementer {
        func pendingSignals() async -> [Signal] { [] }
        func ticket(_ key: String) async -> Ticket? { nil }
        func consume(_ signal: Signal, reply: String) async {}
        func createChildTicket(parent: String, spec: NodeSpec, by: Participant) async throws -> String {
            throw AgentFailure("GH-81 fixtures already have a leaf")
        }
        func comment(on key: String, _ text: String) async {}
        func setStatus(of key: String, to status: String) async {}
        func deliveredKeys() async -> Set<String> { [] }
        func put(named name: String, contents: Data) throws -> StoredArtifact {
            StoredArtifact(path: name, sha256: Hashing.sha256(contents))
        }
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            CheckOutput(passed: true, summary: "fixture", log: "")
        }
        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            throw AgentFailure("GH-81 does not decompose work")
        }
        func implement(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("GH-81 stops after test authoring")
        }
    }
}
