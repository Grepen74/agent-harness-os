import Foundation
import Testing
@testable import AgentOSAdapters
import AgentOSCore

/// `.agentos/scratch` is a protected path: what a run or a test fixture leaves there must never be committed.
extension RepositoryWorkspaceTests {
    @Test("Committing an agent's work leaves out files left in any scratch folder")
    func committedWorkLeavesOutScratchLeftovers() async throws {
        let repo = try await makeRepo()
        let storage = FileManager.default.temporaryDirectory.appending(path: "agentos-storage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: storage) }
        let workspace = try RepositoryWorkspace(root: repo, storage: storage, config: Self.config,
                                                landingBranch: "agentos/GH-1", defaultBranch: "main")
        try await workspace.prepare()
        _ = try await workspace.prepareRequirementBranch(for: NodeIdentity(ticketKey: "GH-1", nodeID: "wn-1"), leaves: ["wn-1"])
        let directory = try await workspace.createWorktree(for: "wn-1")
        let leftover = directory.appending(path: ".agentos/scratch/run-other/fixture")
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        try "attempt\n".write(to: leftover.appending(path: "attempts.log"), atomically: true, encoding: .utf8)
        try "hello\n".write(to: directory.appending(path: "app.txt"), atomically: true, encoding: .utf8)

        let commit = try #require(try await workspace.commitAll(in: directory, message: "work", author: "run-1"))

        let files = try await ProcessRunner.run("/usr/bin/env", ["git", "show", "--name-only", "--format=", commit],
                                                in: directory).output
        #expect(files.contains("app.txt"))
        #expect(!files.contains(".agentos/scratch"))
    }
}
