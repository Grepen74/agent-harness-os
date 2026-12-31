import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

extension GH_171Tests {
    enum RunPath: Sendable {
        case testAuthor, implementer, decomposer, diagnoser, preview
        var role: AgentRole {
            switch self {
            case .testAuthor: .testAuthor
            case .implementer: .implementer
            case .decomposer, .preview: .decomposer
            case .diagnoser: .diagnoser
            }
        }
    }

    final class Files: Sendable {
        static let buildCommit = "92fe9f30a1b2c3d4e5f60718293a4b5c6d7e8f90"
        static let workedOnCommit = "aabbccddeeff00112233445566778899aabbccddee"
        let directory: URL
        let repository: URL
        let bin: URL
        let stampFile: URL

        static var harnessDirectory: URL {
            URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        }

        init() throws {
            directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: "GH-171-\(UUID().uuidString)")
            repository = directory.appending(path: "repository")
            bin = directory.appending(path: "bin")
            stampFile = directory.appending(path: "harness-build.json")
            try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        }

        func writeStamp(modified: Bool) throws {
            try JSONSerialization.data(withJSONObject: [
                "commit": Self.buildCommit, "modified": modified,
            ]).write(to: stampFile)
        }

        func prepareGit(status: String, hasCommit: Bool = true) throws {
            try status.write(to: directory.appending(path: "status"), atomically: true, encoding: .utf8)
            let script = """
                #!/bin/sh
                base="$(cd "$(dirname "$0")/.." && pwd)"
                test "$1" = "-C" && test "$2" -ef "$base/repository" || exit 64
                shift 2
                case "$*" in
                  *rev-parse*HEAD*) \(hasCommit ? "printf '%s\\n' '\(Self.buildCommit)'" : "exit 128") ;;
                  *status*--porcelain*) cat "$base/status" ;;
                  *) printf 'Unsupported fixture git command: %s\\n' "$*" >&2; exit 64 ;;
                esac
                """
            let executable = bin.appending(path: "git")
            try (script + "\n").write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func stamp() async throws {
            let result = try await withHangGuard("GH-171 build stamp") {
                try await ProcessRunner.run(
                    "/bin/sh", [Self.harnessDirectory.appending(path: "scripts/stamp-harness-build.sh").path,
                                self.repository.path, self.stampFile.path],
                    in: self.directory, log: self.directory.appending(path: "stamp.log"),
                    environmentPolicy: .harness,
                    environment: ["PATH": self.bin.path + ":/usr/bin:/bin"])
            }
            try #require(result.status == 0, "\(result.output)")
        }

        func remove() {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Could not remove GH-171 fixture files: \(error)") }
        }
    }

    final class RunFixture: Sendable {
        let files: Files
        let path: RunPath
        let spec: NodeSpec
        let ledger: Ledger
        let agents: Agents
        let workspace: MemoryWorkspace
        let reconciler: Reconciler

        init(path: RunPath, variant: String? = nil) throws {
            files = try Files()
            self.path = path
            spec = NodeSpec(id: "wn-GH-171-fixture", parent: nil,
                            kind: path.role == .decomposer ? .composite : .leaf,
                            title: "Configuration fixture", intent: "Record a run's variant",
                            acceptanceCriteria: ["Record the selected pipeline"], touches: ["Engine"])
            ledger = try Ledger()
            workspace = MemoryWorkspace(root: files.repository)
            agents = Agents()
            var team = AgentTeam(name: "GH-171", decomposer: agents, testAuthor: agents, implementer: agents)
            team.diagnoser = agents
            team.runSettings = { _ in AgentRunSettings(model: "fixture-model", effort: "high") }
            let tracker = Tracker(preview: path == .preview, key: spec.id)
            if let variant {
                var policy = Policy()
                policy.pipeline = try #require(AgentPipeline(rawValue: variant))
                reconciler = Reconciler(ledger: ledger, tracker: tracker, external: NoExternal(), workspace: workspace,
                                        artifacts: Artifacts(), checks: Checks(), team: team, policy: policy)
            } else {
                reconciler = Reconciler(ledger: ledger, tracker: tracker, external: NoExternal(), workspace: workspace,
                                        artifacts: Artifacts(), checks: Checks(), team: team)
            }
        }

        func run() async throws {
            let directory = try await workspace.createWorktree(for: spec.id)
            let folder = directory.appending(path: workspace.testFolder(for: spec))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "// Existing fixture acceptance tests\n".write(
                to: folder.appending(path: "Acceptance.swift"), atomically: true, encoding: .utf8)
            if path != .preview {
                try await ledger.append([
                    event(.nodeCreated(spec: spec, ticket: spec.id)),
                    LedgerEvent(node: spec.id, by: .human("Fixture operator"), kind: .gateOpened(.breakdown)),
                ])
                if path == .implementer {
                    try await ledger.append([
                        event(.testsFixed(digest: Hashing.digest(of: folder))),
                        event(.phaseChanged(to: .ready)),
                        LedgerEvent(node: spec.id, by: .human("Fixture operator"), kind: .gateOpened(.build)),
                    ])
                }
                if path == .diagnoser {
                    // A single-owner leaf waits for the build gate before anything, diagnosis included.
                    try await ledger.append([
                        LedgerEvent(node: spec.id, by: .human("Fixture operator"), kind: .gateOpened(.build)),
                        event(.flagSet(.escalated, reason: "Fixture diagnosis requested")),
                    ])
                }
            }
            try await withHangGuard("GH-171 \(path) run") {
                let report = await self.reconciler.runRound(waitForAgents: true)
                try #require(report.safeStop == nil, "\(report.safeStop ?? "")")
            }
        }

        private func event(_ kind: EventKind) -> LedgerEvent {
            LedgerEvent(node: spec.id, by: .reconciler, kind: kind)
        }
    }

    actor Agents: Decomposer, TestAuthor, Implementer, Diagnoser {
        private(set) var calls = 0
        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            calls += 1
            return Breakdown(children: [])
        }
        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            calls += 1
            let folder = task.directory.appending(path: task.testFolder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "// Authored fixture acceptance tests\n".write(
                to: folder.appending(path: "Acceptance.swift"), atomically: true, encoding: .utf8)
            return AgentReport()
        }
        func implement(_ task: AgentTask) async throws -> AgentReport {
            calls += 1
            return AgentReport()
        }
        func diagnose(_ request: DiagnosisRequest) async throws -> Diagnosis {
            calls += 1
            return Diagnosis(cause: "Fixture diagnosis", nextStep: "Read the ticket")
        }
    }

    struct UnusedAgents: Decomposer, TestAuthor, Implementer {
        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            throw AgentFailure("The claim-only fixture unexpectedly ran a decomposer")
        }
        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("The claim-only fixture unexpectedly ran a test author")
        }
        func implement(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("The claim-only fixture unexpectedly ran an implementer")
        }
    }

    struct MemoryWorkspace: Workspace {
        let root: URL
        func prepare() async throws {}
        func branch(for id: NodeID) -> String { "agentos/leaf/\(id)" }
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
        var testArea: String { "Tests/" }
        func testFolder(for spec: NodeSpec) -> String { "Tests/Acceptance" }
        var agentContext: String { "" }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {}
        func landOnMain(_ id: NodeID) async throws -> String { "landed" }
        func existingComponents() -> [String] { ["Engine"] }
        func prepareBuild(in directory: URL) async throws {}
    }

    actor Tracker: TrackerAdapter {
        let preview: Bool
        let key: String
        private var consumed = false
        init(preview: Bool, key: String) { self.preview = preview; self.key = key }
        func pendingSignals() async -> [Signal] {
            preview && !consumed ? [Signal(ticket: key, command: .preview, setBy: .human("Fixture operator"))] : []
        }
        func ticket(_ key: String) async -> Ticket? {
            guard preview, key == self.key else { return nil }
            return Ticket(key: key, title: "Configuration fixture", description: "Preview the selected pipeline",
                          acceptanceCriteria: ["Record the pipeline"], createdBy: .human("Fixture operator"))
        }
        func consume(_ signal: Signal, reply: String) async { consumed = true }
        func createChildTicket(parent: String, spec: NodeSpec, by: Participant) async throws -> String {
            throw AgentFailure("The fixture does not propose child tickets")
        }
        func comment(on key: String, _ text: String) async {}
        func setStatus(of key: String, to status: String) async {}
    }

    struct NoExternal: ExternalDependencySource {
        func deliveredKeys() async -> Set<String> { [] }
    }

    struct Artifacts: ArtifactStore {
        func put(named name: String, contents: Data) throws -> StoredArtifact {
            StoredArtifact(path: name, sha256: Hashing.sha256(contents))
        }
    }

    struct Checks: CheckRunner {
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            CheckOutput(passed: true, summary: "Fixture passed", log: "")
        }
    }
}
