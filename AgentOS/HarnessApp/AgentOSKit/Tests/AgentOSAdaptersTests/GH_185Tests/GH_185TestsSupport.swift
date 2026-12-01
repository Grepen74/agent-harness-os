import AgentOSAdapters
import AgentOSCore
import AgentOSSimulation
import AgentOSTestSupport
import Foundation
import Testing

extension GH_185Tests {
    static let person = Participant.human("Acceptance operator")
    static let title = "Greeting"
    static let intent = "Show a friendly greeting to the user."
    static let criterion = "Greeting: Hello"
    static let answer = Clarification(questions: ["Where is the greeting shown?"], answer: "On the welcome page.")
    static let sourcePath = "Sources/Greeting/Greeting.swift"
    static let otherTest = "Tests/OlderTests/OlderTests.swift"
    static let originalTest = "// Expect the older wording.\n"
    static let updatedTest = "// Expect the updated wording.\n"
    static let logMarker = "PRIVATE_OWNER_TRANSCRIPT_IN_185"
    static let reportAPI = "PrivateOwnerExpectedAPI185"
    static let reportAssumption = "Private owner assumption 185 (follows README.md: Try it: the simulator)"
    static let ownCheck = CheckResult(name: "selected acceptance suite", passed: true, summary: "Greeting checked")
    static let ownerTest = """
        import Testing
        import Greeting
        @Test func showsFriendlyGreeting() {
            #expect(Greeting.facts["greeting"] == "Hello")
        }
        """
    static let ownerSource = """
        public enum Greeting {
            public static let facts = [
                "greeting": "Hello",
            ]
        }
        """

    enum NeighborEdit: Sendable { case none, listed, unlisted, protected }

    static func withFixture(
        pipeline: LeafPipeline = .singleOwner, edit: NeighborEdit = .none,
        rejectTests: Bool = false, team: AgentTeam? = nil,
        _ exercise: (Fixture) async throws -> Void
    ) async throws {
        let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let scratch = ProcessInfo.processInfo.environment["GH185_TEST_SCRATCH"].map {
            URL(filePath: $0, directoryHint: .isDirectory)
        } ?? package.appending(path: ".build", directoryHint: .isDirectory)
        let root = scratch.appending(path: "GH185-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: root) }
            catch { Issue.record("Could not remove the GH185 fixture: \(error)") }
        }
        try await exercise(Fixture(root: root, pipeline: pipeline, edit: edit,
                                   rejectTests: rejectTests, scriptedTeam: team))
    }

    struct Fixture: Sendable {
        let ledger: Ledger
        let tracker: LocalTracker
        let workspace: BranchWorkspace
        let driver: Driver
        let reconciler: Reconciler
        let ticket: String

        init(root: URL, pipeline: LeafPipeline, edit: NeighborEdit,
             rejectTests: Bool, scriptedTeam: AgentTeam?) async throws {
            ledger = try Ledger()
            tracker = LocalTracker(store: nil)
            workspace = BranchWorkspace(root: root)
            driver = Driver(edit: edit, rejectTests: rejectTests)
            var team = scriptedTeam ?? .scripted
            if scriptedTeam == nil {
                team.owner = driver
                team.reviewer = driver
            }
            var policy = Policy(protectedPaths: edit == .protected ? [GH_185Tests.otherTest] : [],
                                guesswork: .autonomous)
            policy.pipeline = pipeline
            reconciler = Reconciler(ledger: ledger, tracker: LocalTrackerAdapter(tracker: tracker),
                                    external: NoExternalDependencies(), workspace: workspace,
                                    artifacts: FileArtifactStore(directory: root.appending(path: "artifacts")),
                                    checks: driver, team: team, policy: policy, acceptanceTestPreflight: driver)
            ticket = await tracker.createTicket(title: GH_185Tests.title, description: GH_185Tests.intent,
                                                acceptanceCriteria: [GH_185Tests.criterion], by: GH_185Tests.person).key
        }

        func adoptLeaf() async throws -> NodeID {
            let id = "wn-\(ticket)"
            let spec = NodeSpec(id: id, parent: nil, kind: .leaf, title: GH_185Tests.title,
                                intent: GH_185Tests.intent, acceptanceCriteria: [GH_185Tests.criterion],
                                touches: ["Greeting"])
            var events: [EventKind] = [
                .nodeCreated(spec: spec, ticket: ticket), .gateOpened(.breakdown), .questionsAnswered(GH_185Tests.answer)
            ]
            if driver.edit != .none {
                events.append(.testUpdatesApproved(files: [GH_185Tests.otherTest]))
            }
            try await ledger.append(events.map { LedgerEvent(node: id, by: GH_185Tests.person, kind: $0) })
            return id
        }

        func signal(_ command: HarnessCommand) async throws {
            await tracker.addLabel(command.label, to: ticket, by: GH_185Tests.person)
            try await drain()
        }

        func drain() async throws {
            try await withHangGuard("reconcile the greeting fixture to idle") {
                while true {
                    try Task.checkCancellation()
                    let report = await reconciler.runRound(waitForAgents: true)
                    try #require(report.safeStop == nil, "\(report.safeStop ?? "")")
                    if report.isIdle { return }
                }
            }
        }
    }

    struct NoExternalDependencies: ExternalDependencySource {
        func deliveredKeys() async -> Set<String> { [] }
    }

    actor Driver: Owner, Reviewer, AcceptanceTestPreflight, CheckRunner {
        enum Call: Equatable { case preflight, review(ReviewStage) }

        struct Preflight: Sendable {
            let folder: String
            let tests: String?
            let source: String?
        }

        let edit: NeighborEdit
        let rejectTests: Bool
        private(set) var ownerTasks: [AgentTask] = []
        private(set) var didWriteNeighbor = false
        private(set) var preflights: [Preflight] = []
        private(set) var requests: [ReviewRequest] = []
        private(set) var calls: [Call] = []

        init(edit: NeighborEdit, rejectTests: Bool) {
            self.edit = edit
            self.rejectTests = rejectTests
        }

        func build(_ task: AgentTask) async throws -> AgentReport {
            ownerTasks.append(task)
            try Files.write(GH_185Tests.ownerTest, to: task.directory.appending(path: "\(task.testFolder)/OwnerAcceptance.swift"))
            try Files.write(GH_185Tests.ownerSource, to: task.directory.appending(path: GH_185Tests.sourcePath))
            if let log = task.log { try Files.write(GH_185Tests.logMarker, to: log) }
            if edit != .none {
                try Files.write(GH_185Tests.updatedTest, to: task.directory.appending(path: GH_185Tests.otherTest))
                didWriteNeighbor = true
            }
            return AgentReport(assumptions: [GH_185Tests.reportAssumption], expectedAPI: [GH_185Tests.reportAPI],
                               updatedTests: edit == .listed || edit == .protected ? [GH_185Tests.otherTest] : [])
        }

        func compileTests(in directory: URL, testFolder: String, expectedAPI: [String]) async -> AcceptanceTestPreflightResult {
            calls.append(.preflight)
            do {
                let files = try Files.read(in: directory)
                preflights.append(Preflight(folder: testFolder,
                                            tests: files["\(testFolder)/OwnerAcceptance.swift"],
                                            source: files[GH_185Tests.sourcePath]))
                return .compiled
            } catch {
                Issue.record("Cannot read preflight artifacts: \(error)")
                return .diagnostics([], fullLog: "\(error)")
            }
        }

        func review(_ request: ReviewRequest) async throws -> ReviewResult {
            calls.append(.review(request.stage))
            requests.append(request)
            if rejectTests && request.stage == .acceptanceTests {
                return ReviewResult(passed: false, findings: ["The greeting assertion does not prove the criterion."])
            }
            return ReviewResult(passed: true, findings: [])
        }

        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            do {
                let files = try Files.read(in: directory)
                let expectations = files.filter { path, _ in
                    path.hasPrefix(testTarget.map { "Tests/\($0)/" } ?? "Tests/")
                }.values.flatMap { $0.matches(of: /#expect\((\w+)\.facts\["([^"]+)"\] == "([^"]+)"\)/) }
                // Stand in for running the scripted fact tests, as the simulator's other flow tests do.
                let passed = !expectations.isEmpty && expectations.allSatisfy {
                    let (_, component, key, value) = $0.output
                    return files["Sources/\(component)/\(component).swift"]?.contains("\"\(key)\": \"\(value)\"") == true
                }
                let summary = passed ? "Greeting checked" : "The greeting suite is missing or its facts don't match"
                return CheckOutput(passed: passed, summary: summary, log: summary,
                                   checks: passed && testTarget != nil ? [GH_185Tests.ownCheck] : [])
            } catch {
                return CheckOutput(passed: false, summary: "Cannot read greeting suite", log: "\(error)")
            }
        }
    }

    actor BranchWorkspace: Workspace {
        nonisolated let root: URL
        private var branches: [URL: [String: String]] = [:]
        private var heads: [URL: String] = [:]
        private var serial = 0
        private(set) var landedFiles = [GH_185Tests.otherTest: GH_185Tests.originalTest]

        init(root: URL) { self.root = root }

        nonisolated var testArea: String { "Tests/" }
        nonisolated var agentContext: String { "" }
        nonisolated func branch(for id: NodeID) -> String { "work/\(id)" }
        nonisolated func worktree(for id: NodeID) -> URL {
            root.appending(path: branch(for: id), directoryHint: .isDirectory)
        }
        nonisolated func testFolder(for spec: NodeSpec) -> String { "Tests/\(spec.testTarget)" }
        nonisolated func existingComponents() -> [String] { [] }
        func prepare() async throws {}
        func prepareBuild(in directory: URL) async throws {}

        func createWorktree(for id: NodeID) async throws -> URL {
            try await createWorktree(for: id, keeping: [])
        }

        func createWorktree(for id: NodeID, keeping paths: [String]) async throws -> URL {
            let directory = worktree(for: id)
            let next = Self.keeping(paths, from: branches[directory] ?? [:], over: landedFiles)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Files.replace(in: directory, with: next)
            branches[directory] = next
            heads[directory] = "base"
            return directory
        }

        func removeWorktree(for id: NodeID) async throws {
            let directory = worktree(for: id)
            if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
            branches.removeValue(forKey: directory)
            heads.removeValue(forKey: directory)
        }

        func discardChanges(keeping paths: [String], in directory: URL) async throws {
            try Files.replace(in: directory, with: Self.keeping(paths, from: Files.read(in: directory),
                                                                over: trackedBranch(directory)))
        }

        func commitAll(in directory: URL, message: String, author: String) async throws -> String? {
            let workingFiles = try Files.read(in: directory)
            guard try workingFiles != trackedBranch(directory) else { return nil }
            serial += 1
            branches[directory] = workingFiles
            heads[directory] = "commit-\(serial)"
            return heads[directory]
        }

        func head(of directory: URL) async throws -> String {
            guard let head = heads[directory] else { throw AgentFailure("No fixture commit at \(directory.path)") }
            return head
        }

        func changedFiles(in directory: URL) async throws -> [String] {
            let branch = try trackedBranch(directory)
            return Set(branch.keys).union(landedFiles.keys).filter { branch[$0] != landedFiles[$0] }.sorted()
        }

        func reviewContext(in directory: URL, against branch: String) async throws -> ReviewContext {
            let files = try await changedFiles(in: directory)
            let candidate = try trackedBranch(directory)
            let diff = files.map { "diff -- \($0)\n-\(landedFiles[$0] ?? "")\n+\(candidate[$0] ?? "")" }
                .joined(separator: "\n")
            return try await ReviewContext(baseBranch: branch, commit: head(of: directory), fullDiff: diff,
                                           changedFiles: files, recentChanges: [], uiEvidence: nil)
        }

        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {
            let paths = try await changedFiles(in: directory).filter { $0.hasPrefix(testArea) }
            let next = try Self.keeping(paths, from: trackedBranch(directory), over: landedFiles)
            try Files.replace(in: directory, with: next)
            branches[directory] = next
        }

        func landOnMain(_ id: NodeID) async throws -> String {
            let directory = worktree(for: id)
            landedFiles = try trackedBranch(directory)
            return try await head(of: directory)
        }

        private func trackedBranch(_ directory: URL) throws -> [String: String] {
            guard let branch = branches[directory] else {
                throw AgentFailure("No fixture branch at \(directory.path)")
            }
            return branch
        }

        private static func keeping(_ paths: [String], from candidate: [String: String],
                                    over base: [String: String]) -> [String: String] {
            func matches(_ file: String) -> Bool { paths.contains { file == $0 || file.hasPrefix($0 + "/") } }
            return base.filter { !matches($0.key) }.merging(candidate.filter { matches($0.key) }) { _, edit in edit }
        }
    }

    private enum Files {
        static func write(_ text: String, to file: URL) throws {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }

        static func read(in directory: URL) throws -> [String: String] {
            guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                                                              options: [.skipsHiddenFiles]) else {
                throw AgentFailure("Cannot enumerate fixture files in \(directory.path)")
            }
            let prefix = directory.standardizedFileURL.path + "/"
            var contents: [String: String] = [:]
            for case let file as URL in files where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                contents[String(file.standardizedFileURL.path.dropFirst(prefix.count))] = try String(contentsOf: file, encoding: .utf8)
            }
            return contents
        }

        static func replace(in directory: URL, with snapshot: [String: String]) throws {
            for path in try read(in: directory).keys where snapshot[path] == nil {
                try FileManager.default.removeItem(at: directory.appending(path: path))
            }
            for (file, text) in snapshot { try write(text, to: directory.appending(path: file)) }
        }
    }
}
