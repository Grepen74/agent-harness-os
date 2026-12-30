import AgentOSAdapters
import AgentOSCore
import Foundation

extension GH_290Tests {
    actor RecordingWorkspace: Workspace {
        nonisolated let root: URL
        private var heads: [URL: String] = [:]
        private(set) var sharedMoves: [String] = []

        init(root: URL) { self.root = root }

        nonisolated var testArea: String { "Tests/" }
        nonisolated var agentContext: String { "" }
        nonisolated func existingComponents() -> [String] { [] }
        nonisolated func branch(for id: NodeID) -> String { "agentos/leaf/\(id)" }
        nonisolated func worktree(for id: NodeID) -> URL { root.appending(path: id, directoryHint: .isDirectory) }
        nonisolated func testFolder(for spec: NodeSpec) -> String { testArea + spec.testTarget }

        func prepare() async throws {}
        func prepareBuild(in directory: URL) async throws {}
        func createWorktree(for id: NodeID) async throws -> URL {
            let directory = worktree(for: id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }

        func removeWorktree(for id: NodeID) async throws {
            let directory = worktree(for: id)
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        }

        func leaveCommit(_ commit: String, in directory: URL) { heads[directory.standardizedFileURL] = commit }

        func commitAll(in directory: URL, message: String, author: String) async throws -> String? {
            let commit = "submission-\(directory.lastPathComponent)"
            leaveCommit(commit, in: directory)
            return commit
        }

        func head(of directory: URL) async throws -> String { heads[directory.standardizedFileURL] ?? "starting-tree" }

        func changedFiles(in directory: URL) async throws -> [String] {
            let enumerator = FileManager.default.enumerator(atPath: directory.path)
            return (enumerator?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".swift") }.sorted()
        }

        func reviewContext(in directory: URL, against branch: String) async throws -> ReviewContext {
            let evidence: UIReviewEvidence?
            let manifest = directory.appending(path: EvidenceRuntime.evidenceManifest)
            if FileManager.default.fileExists(atPath: manifest.path) {
                evidence = try JSONDecoder().decode(UIReviewEvidence.self, from: Data(contentsOf: manifest))
            } else {
                evidence = nil
            }
            return try await ReviewContext(baseBranch: branch, commit: head(of: directory), fullDiff: "candidate patch",
                                           changedFiles: changedFiles(in: directory), recentChanges: [], uiEvidence: evidence)
        }

        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {}

        func catchUpRequirementBranch(for requirement: NodeIdentity) async throws -> String {
            sharedMoves.append("catchUpRequirementBranch")
            return "unexpected-shared-move"
        }
        func landOnMain(_ id: NodeID) async throws -> String {
            sharedMoves.append("landOnMain")
            throw AgentFailure("Unexpected landing")
        }
        func landBatch(_ batch: LandingBatchWorkspace) async throws -> LandingBatchMove {
            sharedMoves.append("landBatch")
            throw AgentFailure("Unexpected batch landing")
        }
    }

    actor EvidenceRuntime: AgentRuntime {
        static let output = "Final answer: implemented the requested behavior."
        static let commit = "agent-created-tip"
        static let evidenceManifest = ".agentos-ui-evidence.json"
        static let evidenceName = "snapshot.txt"
        static let evidenceBytes = Data("Rendered account view evidence\n".utf8)
        private let workspace: RecordingWorkspace
        private let outcome: AgentRuntimeOutcome
        private(set) var requestedModels: [String?] = []

        init(workspace: RecordingWorkspace, outcome: AgentRuntimeOutcome) {
            self.workspace = workspace
            self.outcome = outcome
        }

        nonisolated var implementer: RuntimeImplementer {
            RuntimeImplementer(runtime: self, configuration: .init(
                model: "requested-model", effort: nil, fallbackModels: ["actual-model"], fallbackEfforts: [],
                extraReadableDirectories: [], deniedTools: [], protectedPaths: [], guardMode: .off,
                timeout: .seconds(30)))
        }

        nonisolated var name: String { "fixture-runtime" }
        nonisolated func version(in directory: URL) -> String? { "7.4.2" }

        func run(_ request: AgentRuntimeRequest) async throws -> AgentRuntimeResult {
            requestedModels.append(request.model)
            let directory = request.workingDirectory
            let relativePath = ".agentos-ui-evidence/\(Self.evidenceName)"
            let evidence = directory.appending(path: relativePath)
            try FileManager.default.createDirectory(at: evidence.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Self.evidenceBytes.write(to: evidence)
            let manifest = UIReviewEvidence(snapshotPaths: [relativePath], windowsOpened: true, windowsClosed: true,
                                            beforeScreenshot: nil, afterScreenshot: nil)
            try JSONEncoder().encode(manifest).write(to: directory.appending(path: Self.evidenceManifest))
            await workspace.leaveCommit(Self.commit, in: directory)
            AgentLog.append("Intermediate stream text, not the final response.", to: request.log)
            return AgentRuntimeResult(outcome: outcome, output: Self.output, usage: nil, model: "actual-model",
                                      effort: nil, runtimeName: name, runtimeVersion: "7.4.2")
        }
    }
}
