import Foundation
import Testing
@testable import AgentOSAdapters
import AgentOSCore

/// The GitHub Copilot app saves each session's turn snapshots under `refs/copilot/checkpoints/`. Sessions in other
/// worktrees of the repo write them while agents run.
extension RepositoryWorkspaceTests {
    static let checkpoint = "refs/copilot/checkpoints/519e1231/00000000000000000004/121f8869"

    @Test("Copilot app checkpoint refs created, moved or deleted while an agent runs aren't your git state", arguments: [
        (nil, ["update-ref", checkpoint, "HEAD"]),
        (["update-ref", checkpoint, "HEAD^{tree}"], ["update-ref", checkpoint, "HEAD"]),
        (["update-ref", checkpoint, "HEAD"], ["update-ref", "-d", checkpoint]),
    ] as [([String]?, [String])])
    func copilotCheckpointRefsAreNotYourGitState(before: [String]?, command: [String]) async throws {
        let repo = try await makeRepo()
        if let before { _ = try await ProcessRunner.run("/usr/bin/env", ["git"] + before, in: repo, environmentPolicy: .harness) }
        let session = try await session(repo, team: team(runsGit: command))
        let key = await ticket(session)

        await session.runUntilFinished()

        let node = try #require(await session.ledger.workingState().node(forTicket: key))
        #expect(node.flags[.escalated] == nil, "\(node.flags)")
        #expect(node.phase == .proven)
    }

    @Test("A checkpoint ref changing alongside one of your refs escalates the agent, naming only your ref")
    func aCheckpointBesideARealChangeNamesOnlyTheRealChange() async throws {
        let repo = try await makeRepo()
        let both = "!git update-ref \(Self.checkpoint) HEAD && git tag sneaky"
        let session = try await session(repo, team: team(runsGit: ["-c", "alias.both=\(both)", "both"]))
        let key = await ticket(session)

        await session.runUntilFinished()

        let node = try #require(await session.ledger.workingState().node(forTicket: key))
        let escalation = try #require(node.flags[.escalated], "\(node.flags)")
        #expect(escalation.contains("changed your repo outside agentos/: refs/tags/sneaky."), "\(escalation)")
        #expect(!escalation.contains("refs/copilot/"), "\(escalation)")
    }

    @Test("Other refs under refs/copilot/ are still your git state")
    func otherCopilotRefsAreYourGitState() async throws {
        let repo = try await makeRepo()
        let session = try await session(repo, team: team(runsGit: ["update-ref", "refs/copilot/other", "HEAD"]))
        let key = await ticket(session)

        await session.runUntilFinished()

        let node = try #require(await session.ledger.workingState().node(forTicket: key))
        #expect(node.flags[.escalated]?.contains("changed your repo outside agentos/: refs/copilot/other") == true,
                "\(node.flags)")
    }
}
