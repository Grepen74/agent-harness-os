import Foundation
import Testing
@testable import AgentOSAdapters
import AgentOSCore

/// `.agentos/scratch` is a protected path: what a run or a test fixture leaves there must never be committed.
extension RepositoryWorkspaceTests {
    enum ScratchLeftover: CaseIterable, Sendable {
        /// A fixture left a file and nobody committed it.
        case leftBehind
        /// The agent committed the leftover itself.
        case committedByTheAgent
        /// The landing branch tracks a scratch file, and the run changed it.
        case trackedFileChanged
    }

    @Test("Committing an agent's work leaves scratch as the leaf started, with a working copy ready for review",
          arguments: ScratchLeftover.allCases)
    func committedWorkLeavesScratchAsTheLeafStarted(_ leftover: ScratchLeftover) async throws {
        let repo = try await makeRepo()
        let tracked = ".agentos/scratch/run-other/attempts.log"
        if leftover == .trackedFileChanged {
            try FileManager.default.createDirectory(at: repo.appending(path: ".agentos/scratch/run-other"),
                                                    withIntermediateDirectories: true)
            try "on main\n".write(to: repo.appending(path: tracked), atomically: true, encoding: .utf8)
            try await runGit(["add", "."], in: repo)
            try await runGit(["-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "-q", "-m", "scratch"], in: repo)
        }
        let storage = FileManager.default.temporaryDirectory.appending(path: "agentos-storage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: storage) }
        let workspace = try RepositoryWorkspace(root: repo, storage: storage, config: Self.config,
                                                landingBranch: "agentos/GH-1", defaultBranch: "main")
        try await workspace.prepare()
        _ = try await workspace.prepareRequirementBranch(for: NodeIdentity(ticketKey: "GH-1", nodeID: "wn-1"), leaves: ["wn-1"])
        let directory = try await workspace.createWorktree(for: "wn-1")
        try FileManager.default.createDirectory(at: directory.appending(path: ".agentos/scratch/run-other"),
                                                withIntermediateDirectories: true)
        try "attempt\n".write(to: directory.appending(path: tracked), atomically: true, encoding: .utf8)
        try "hello\n".write(to: directory.appending(path: "app.txt"), atomically: true, encoding: .utf8)
        if leftover == .committedByTheAgent {
            try await runGit(["add", "-A"], in: directory)
            try await runGit(["-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "-q", "-m", "agent"], in: directory)
        }

        #expect(try await workspace.commitAll(in: directory, message: "work", author: "run-1") != nil)

        let changed = try await workspace.changedFiles(in: directory)
        #expect(changed.contains("app.txt"))
        #expect(!changed.contains { $0.hasPrefix(".agentos/scratch") }, "\(changed)")
        _ = try await workspace.reviewContext(in: directory, against: "agentos/GH-1")
    }

    private func runGit(_ arguments: [String], in directory: URL) async throws {
        let result = try await ProcessRunner.run("/usr/bin/env", ["git"] + arguments, in: directory, environmentPolicy: .harness)
        try #require(result.status == 0, "\(result.output)")
    }
}
