import AgentOSAdapters
import AgentOSCore
import AgentOSSimulation
import AgentOSTestSupport
import Foundation
import Testing

extension GH_204Tests {
    static let spec = NodeSpec(id: "usage-node", kind: .leaf, title: "Record run usage",
                               intent: "Show what the run used", acceptanceCriteria: ["Report usage"])

    static func finishRound(_ reconciler: Reconciler) async throws {
        let result = try await withHangGuard("Reconciler round finishing the agent run") {
            await reconciler.runRound(waitForAgents: true)
        }
        try #require(result.safeStop == nil, "Unexpected safe stop: \(result.safeStop ?? "")")
    }

    static func reviewRequest(in directory: URL) -> ReviewRequest {
        ReviewRequest(stage: .change, spec: Self.spec, acceptanceTests: [:],
                      context: ReviewContext(baseBranch: "main", commit: "candidate", fullDiff: "", changedFiles: [],
                                             recentChanges: [], uiEvidence: nil),
                      directory: directory)
    }

    struct Fixture: Sendable {
        let directory: URL
        var store: FileLedgerStore { FileLedgerStore(fileURL: directory.appending(path: "ledger.jsonl")) }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appending(path: "GH-204-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        func remove() {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Could not remove the usage fixture: \(error)") }
        }

        func reconciler(ledger: Ledger, tracker: LocalTracker,
                        report: @escaping @Sendable (AgentRunRecording) async throws -> Void) -> Reconciler {
            let agent = ReportingAgent(report: report)
            var team = AgentTeam(name: "Usage fixture", decomposer: agent, testAuthor: agent, implementer: agent)
            team.diagnoser = agent
            return Reconciler(ledger: ledger, tracker: LocalTrackerAdapter(tracker: tracker),
                              external: MockExternalSystem(fileURL: nil), workspace: IdleWorkspace(root: directory),
                              artifacts: FileArtifactStore(directory: directory.appending(path: "artifacts")),
                              checks: UnexpectedChecks(), team: team)
        }

        func diagnose(previousCredits: Double? = nil,
                      report: @escaping @Sendable (AgentRunRecording) async throws -> Void) async throws
            -> (ledger: Ledger, ledgerRecords: [RecordedEvent], run: RunID) {
            let ledger = try Ledger(store: store)
            let tracker = LocalTracker(store: nil)
            let spec = GH_204Tests.spec
            let ticket = await tracker.createTicket(title: spec.title, description: spec.intent,
                                                    acceptanceCriteria: spec.acceptanceCriteria,
                                                    by: .human("Test operator"))
            var events: [EventKind] = [.nodeCreated(spec: spec, ticket: ticket.key)]
            if let previousCredits {
                let earlier = "previous-author"
                events += [.runStarted(run: earlier, role: .testAuthor),
                           .agentCreditsRecorded(run: earlier, credits: previousCredits),
                           .runFinished(run: earlier, outcome: "tests written")]
            }
            events.append(.flagSet(.escalated, reason: "Exercise diagnosis without changing the workspace"))
            try await ledger.append(events.map { LedgerEvent(node: spec.id, by: .reconciler, kind: $0) })
            try await GH_204Tests.finishRound(reconciler(ledger: ledger, tracker: tracker, report: report))

            let records = await ledger.records(for: spec.id)
            let run = try #require(records.lazy.compactMap { record -> RunID? in
                guard case .runStarted(let run, .diagnoser) = record.event.kind else { return nil }
                return run
            }.first, "The reconciler must start the fixture's reporting agent.")
            try #require(records.contains { record in
                guard case .runFinished(let id, let outcome) = record.event.kind, run == id else { return false }
                return outcome == "diagnosed"
            }, "The reporting agent must finish successfully: \(records.map { $0.event.kind.summary })")
            return (ledger, records, run)
        }

        func copilotReviewer() throws -> CopilotReviewer {
            let executable = directory.appending(path: "copilot")
            try """
                #!/bin/sh
                while [ "$#" -gt 0 ]; do
                  case "$1" in
                    --model) model="$2"; shift ;;
                  esac
                  shift
                done
                case "$model" in
                  unavailable)
                    echo 'AI Credits 0.5 (12s)'
                    echo 'Execution failed: Model "unavailable" is not available.' >&2
                    exit 1 ;;
                  available)
                    echo '{"passed":true,"findings":[]}'
                    echo 'AI Credits 1 (12s)' ;;
                  *) exit 2 ;;
                esac

                """.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            var cli = CopilotCLI(executable: executable.path, model: "unavailable", fallbackModels: ["available"],
                                 timeout: HangGuard.timeout)
            cli.cliSettings = directory.appending(path: "missing-settings.json")
            cli.environment = [:]
            return CopilotReviewer(cli: cli)
        }
    }

    // Write the pre-change wire format directly, without today's EventKind or Ledger encoders.
    static func writeLegacyHistory(to file: URL) throws -> [String] {
        let node: [String: Any] = [
            "id": Self.spec.id, "kind": "leaf", "title": "Usage history", "intent": "Legacy work",
            "acceptanceCriteria": ["Report usage"], "touches": [], "dependsOn": [], "profile": "simple-app",
        ]
        let kinds: [[String: Any]] = [
            ["nodeCreated": ["spec": node, "ticket": "OLD-204"]],
            ["runStarted": ["run": "old-author", "role": "testAuthor"]],
            ["agentCreditsRecorded": ["run": "old-author", "credits": 1.5]],
            ["runFinished": ["run": "old-author", "outcome": "tests written"]],
            ["runStarted": ["run": "old-review", "role": "implementer"]],
            ["runCostRecorded": ["run": "old-review", "aiCredits": 1.5]],
            ["runFinished": ["run": "old-review", "outcome": "submitted"]],
        ]
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        var previous = String(repeating: "0", count: 64)
        var hashes: [String] = []
        var data = Data()
        for (position, kind) in kinds.enumerated() {
            let event: [String: Any] = [
                "id": String(format: "00000000-0000-0000-0000-%012d", position + 1),
                "node": Self.spec.id, "by": ["reconciler": [:]], "at": "2026-11-20T12:00:00Z", "kind": kind,
            ]
            var record: [String: Any] = ["position": position, "previousHash": previous, "event": event]
            previous = Hashing.sha256(try JSONSerialization.data(withJSONObject: record, options: options))
            record["hash"] = previous
            hashes.append(previous)
            data.append(try JSONSerialization.data(withJSONObject: record, options: options))
            data.append(0x0A)
        }
        try data.write(to: file)
        return hashes
    }

    private struct ReportingAgent: Diagnoser, Decomposer, TestAuthor, Implementer {
        let report: @Sendable (AgentRunRecording) async throws -> Void

        func diagnose(_ request: DiagnosisRequest) async throws -> Diagnosis {
            let recording = try #require(AgentRunRecording.current, "The harness must install a recorder for the run.")
            try await report(recording)
            return Diagnosis(cause: "Fixture diagnosis", nextStep: "Review the ticket")
        }

        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            let recording = try #require(AgentRunRecording.current, "The harness must install a recorder for the preview.")
            try await report(recording)
            return Breakdown(children: [])
        }

        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("The usage fixture does not author tests")
        }

        func implement(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("The usage fixture does not implement changes")
        }
    }

    private struct IdleWorkspace: Workspace {
        let root: URL
        func prepare() async throws {}
        func branch(for id: NodeID) -> String { "agentos/leaf/\(id)" }
        func worktree(for id: NodeID) -> URL { root.appending(path: id) }
        func createWorktree(for id: NodeID) async throws -> URL { throw unsupported }
        func removeWorktree(for id: NodeID) async throws { throw unsupported }
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? { throw unsupported }
        func head(of directory: URL) async throws -> String { throw unsupported }
        func changedFiles(in directory: URL) async throws -> [String] { throw unsupported }
        var testArea: String { "Tests/" }
        func testFolder(for spec: NodeSpec) -> String { "Tests/\(spec.id)" }
        var agentContext: String { "" }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { throw unsupported }
        func abortRebase(_ directory: URL) async throws { throw unsupported }
        func resetForRework(_ directory: URL) async throws { throw unsupported }
        func landOnMain(_ id: NodeID) async throws -> String { throw unsupported }
        func existingComponents() -> [String] { [] }
        func prepareBuild(in directory: URL) async throws { throw unsupported }
        private var unsupported: AgentFailure { AgentFailure("The usage fixture never modifies a workspace") }
    }

    private struct UnexpectedChecks: CheckRunner {
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            Issue.record("The usage fixture does not run workspace checks")
            return CheckOutput(passed: false, summary: "Unexpected check", log: "")
        }
    }
}
