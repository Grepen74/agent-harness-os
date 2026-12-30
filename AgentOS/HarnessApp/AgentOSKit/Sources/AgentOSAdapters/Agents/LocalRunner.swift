import AgentOSCore
import Foundation

public struct LocalRunner: Runner {
    private let execution: InProcessAgentRunner
    public var id: String { execution.id }

    init(id: String) {
        execution = InProcessAgentRunner(id: id, head: { _ in
            throw AgentFailure("This runner is not configured to read worktree commits.")
        }, readLog: Self.readLog)
    }

    public init(id: String, workspace: any Workspace, artifacts: (any ArtifactStore)? = nil) {
        execution = InProcessAgentRunner(id: id, head: { try await workspace.agentCheckoutHead(in: $0) },
                                         evidence: { try Self.collectEvidence(in: $0, artifacts: artifacts) },
                                         readLog: Self.readLog)
    }

    public func runAgent<Value: Sendable>(_ job: Job, claim: JobClaim, in directory: URL?, log: URL?,
                                          operation: @Sendable () async throws -> Value) async throws
        -> AgentJobExecution<Value> {
        try await execution.runAgent(job, claim: claim, in: directory, log: log, operation: operation)
    }

    private static func readLog(_ log: URL) throws -> String? {
        do {
            return String(decoding: try Data(contentsOf: log), as: UTF8.self)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private static func collectEvidence(in directory: URL, artifacts: (any ArtifactStore)?) throws -> [StoredArtifact] {
        let manifest = directory.appending(path: RepositoryWorkspace.uiEvidenceFile)
        guard FileManager.default.fileExists(atPath: manifest.path) else { return [] }
        func file(_ path: String) throws -> URL {
            let resolved = try RepositoryWorkspace.resolveUIEvidencePath(path, in: directory)
            guard try resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw AgentFailure("Agent evidence must be a regular file in the worktree: \(path)")
            }
            return resolved
        }
        let manifestFile = try file(RepositoryWorkspace.uiEvidenceFile)
        let ui = try JSONDecoder().decode(UIReviewEvidence.self, from: Data(contentsOf: manifestFile))
        let paths = Set(ui.snapshotPaths + [ui.beforeScreenshot, ui.afterScreenshot].compactMap { $0 })
        let evidence = try paths.sorted().map(file)
        return try ([manifestFile] + evidence).map { url in
            let contents = try Data(contentsOf: url)
            if let artifacts {
                return try artifacts.put(named: "\(UUID().uuidString)-\(url.lastPathComponent)", contents: contents)
            }
            return StoredArtifact(path: url.path, sha256: Hashing.sha256(contents))
        }
    }
}
