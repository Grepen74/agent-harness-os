import Foundation
import Testing
@testable import AgentOSAdapters
@testable import AgentOSCore

extension GH_83Tests {
    static func makeScratchDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "GH-83-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func removeFiles(in directory: URL) {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record("Could not remove GH-83 fixture: \(error)") }
    }

    static func write(_ contents: String, to path: String, in directory: URL) throws {
        let file = directory.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try contents.write(to: file, atomically: true, encoding: .utf8)
    }

    static func readFiles(in directory: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: directory.path) where path != ".git" {
            let file = directory.appending(path: path)
            let values = try file.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true {
                result[path] = try String(contentsOf: file, encoding: .utf8)
            }
        }
        return result
    }

    struct Observation: Sendable {
        let contents: [String: String]
        let ownedFiles: [String]?
        let prompt: String
    }

    final class Fixture: Sendable {
        let directory: URL
        let ledger: Ledger
        let workspace: RepositoryWorkspace
        let landingCommit: String
        let landingContents: [String: String]
        let tracker = Tracker()
        let observer: Observer
        let reconciler: Reconciler
        private let layout: LeafTestLayout
        private let recorded: [String]?
        private let updated: [String]
        private let recordsLayout: Bool

        init(layout: LeafTestLayout, earlier: [String: String], landing: [String: String],
             recorded: [String]?, updated: [String] = [], recordsLayout: Bool = true) async throws {
            directory = try GH_83Tests.makeScratchDirectory()
            self.layout = layout
            self.recorded = recorded
            self.updated = updated
            self.recordsLayout = recordsLayout
            ledger = try Ledger()
            let repository = directory.appending(path: "repository")
            try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
            let initialized = try await ProcessRunner.run(
                "/usr/bin/env", ["git", "init", "-q", "-b", "main"], in: repository, timeout: .seconds(15),
                environmentPolicy: .harness
            )
            try #require(initialized.status == 0, "Could not initialize fixture repository: \(initialized.output)")
            workspace = try RepositoryWorkspace(
                root: repository, storage: directory.appending(path: "storage"),
                config: RepoConfig(
                    test: .init(command: "true"),
                    leafTests: .init(target: "Acceptance", folder: "Tests/Acceptance/")
                ),
                landingBranch: "agentos/main", defaultBranch: "main"
            )
            try GH_83Tests.write("fixture baseline\n", to: "baseline.txt", in: repository)
            _ = try #require(try await workspace.commitAll(
                in: repository, message: "Fixture baseline", author: "GH83"
            ))
            try await workspace.prepare()
            _ = try await workspace.prepareRequirementBranch(
                for: NodeIdentity(ticketKey: "GH-73", nodeID: "wn-GH-73"),
                leaves: [GH_83Tests.spec.id, "wn-GH-84"]
            )
            let previous = try await workspace.createWorktree(for: GH_83Tests.spec.id)
            for (file, contents) in earlier { try GH_83Tests.write(contents, to: file, in: previous) }
            _ = try #require(try await workspace.commitAll(
                in: previous, message: "Earlier leaf tests", author: "GH83"
            ))
            let other = try await workspace.createWorktree(for: "wn-GH-84")
            for (file, contents) in landing { try GH_83Tests.write(contents, to: file, in: other) }
            _ = try #require(try await workspace.commitAll(
                in: other, message: "Other leaf tests", author: "GH84"
            ))
            landingCommit = try await workspace.landOnMain("wn-GH-84")
            landingContents = try GH_83Tests.readFiles(in: other)
            try await workspace.removeWorktree(for: "wn-GH-84")
            observer = Observer()
            reconciler = Self.makeReconciler(ledger: ledger, tracker: tracker, workspace: workspace, observer: observer)
        }

        static func makeReconciler(
            ledger: Ledger, tracker: Tracker, workspace: RepositoryWorkspace, observer: Observer
        ) -> Reconciler {
            Reconciler(
                ledger: ledger, tracker: tracker, external: NoExternalSystem(), workspace: workspace,
                artifacts: Artifacts(), checks: Checks(),
                team: AgentTeam(name: "GH-83", decomposer: observer, testAuthor: observer, implementer: observer),
                policy: Policy(guesswork: .autonomous)
            )
        }

        func append(_ kinds: [EventKind]) async throws {
            try await ledger.append(kinds.map { LedgerEvent(node: GH_83Tests.spec.id, by: .reconciler, kind: $0) })
        }

        func returnTests() async throws {
            var kinds: [EventKind] = [.nodeCreated(spec: GH_83Tests.spec, ticket: "GH-83")]
            if recordsLayout { kinds.append(.testLayoutChosen(layout: layout)) }
            kinds.append(.runStarted(run: "earlier-author", role: .testAuthor))
            if let recorded {
                kinds.append(.testsRecorded(
                    files: recorded, suite: layout == .feature ? "ArrivalTests" : "GH_83Tests"
                ))
            }
            kinds += [
                .runFinished(run: "earlier-author", outcome: "tests committed"),
                .otherTestsUpdated(files: updated, digest: "fixture-updated-tests"),
                .reviewRecorded(ReviewRecord(
                    stage: .acceptanceTests,
                    result: ReviewResult(passed: false, findings: [GH_83Tests.feedback]),
                    commit: "earlier-tests", uiEvidence: nil
                )),
            ]
            try await append(kinds)
        }

        func reloadLedger() async throws -> Ledger {
            let encoded = try JSONEncoder().encode(await ledger.allRecords())
            let records = try JSONDecoder().decode([RecordedEvent].self, from: encoded)
            let store = InMemoryLedgerStore()
            store.append(records)
            let reloaded = try Ledger(store: store)
            #expect(await reloaded.verifyChain().isIntact)
            return reloaded
        }

        func observeAuthor(ledger replacement: Ledger? = nil) async throws -> Observation {
            let activeLedger = replacement ?? ledger
            let runner = replacement == nil ? reconciler : Self.makeReconciler(
                ledger: activeLedger, tracker: tracker, workspace: workspace, observer: observer
            )
            let node = try #require(await activeLedger.workingState().nodes[GH_83Tests.spec.id])
            let before = await observer.observations.count
            await observer.use(activeLedger)
            _ = try await runner.authorTests(node)
            let observations = await observer.observations
            try #require(observations.count == before + 1, "The test author must actually start.")
            return try #require(observations.last)
        }

        func removeFiles() {
            GH_83Tests.removeFiles(in: directory)
        }
    }

    actor Observer: Decomposer, TestAuthor, Implementer {
        private var ledger: Ledger?
        private(set) var observations: [Observation] = []

        func use(_ ledger: Ledger) { self.ledger = ledger }

        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            let ledger = try #require(ledger)
            let node = try #require(await ledger.workingState().nodes[task.spec.id])
            observations.append(Observation(
                contents: try GH_83Tests.readFiles(in: task.directory), ownedFiles: node.testFiles,
                prompt: CopilotTestAuthor.prompt(for: task)
            ))
            // Observe the next run's inputs without introducing placement/review behavior from sibling items.
            throw AgentFailure("GH-83 fixture stopped after observing the returned tests")
        }

        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            throw AgentFailure("GH-83 fixtures already have a leaf")
        }
        func implement(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("GH-83 fixtures do not implement changes")
        }
    }

    actor Tracker: TrackerAdapter {
        private var signals: [Signal] = []
        func send(_ command: HarnessCommand) {
            signals.append(Signal(ticket: "GH-83", command: command, setBy: .human("Reviewer")))
        }
        func pendingSignals() -> [Signal] { signals }
        func ticket(_ key: String) -> Ticket? {
            guard key == "GH-83" else { return nil }
            return Ticket(key: key, title: GH_83Tests.spec.title, description: GH_83Tests.spec.intent,
                          acceptanceCriteria: GH_83Tests.spec.acceptanceCriteria, createdBy: .human("Reviewer"))
        }
        func consume(_ signal: Signal, reply: String) { signals.removeAll { $0.command == signal.command } }
        func createChildTicket(parent: String, spec: NodeSpec, by: Participant) throws -> String {
            throw AgentFailure("GH-83 fixtures do not create tracker tickets")
        }
        func comment(on key: String, _ text: String) {}
        func setStatus(of key: String, to status: String) {}
    }

    struct Checks: CheckRunner {
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            CheckOutput(passed: true, summary: "Fixture checks", log: "Fixture checks")
        }
    }

    struct Artifacts: ArtifactStore {
        func put(named name: String, contents: Data) throws -> StoredArtifact {
            StoredArtifact(path: name, sha256: Hashing.sha256(contents))
        }
    }
}
