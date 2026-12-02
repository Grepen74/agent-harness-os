// API: AgentOSCore's GuardRule.evaluate(role:scope:call:) takes a GuardRole, a GuardWriteScope
// (run directory, extra folders, node/test scope and protected patterns), and a GuardToolCall
// (kind, target paths or shell command). It returns GuardDecision.allow, .warn or .deny.
// Review-only: criterion 1's lack of tool-specific types and criterion 3's use of one shared function.

import Foundation
import Testing
@testable import AgentOSCore

@Suite struct GH_199Tests {
    private static let roles: [GuardRole] = AgentRole.allCases.map(GuardRole.agent) + [.reviewer]
    private static let readOnlyRoles: [GuardRole] = [.agent(.diagnoser), .reviewer]
    private static let lockedReason =
        "Acceptance tests are locked. If a test is wrong, report it as a broken test in .agentos-report.json."

    @Test(arguments: Self.roles)
    private func readsAndOtherCallsAreAllowedForEveryRole(_ role: GuardRole) async throws {
        let node = try await Self.makeNode(directory: Self.runDirectory, layout: .recorded)
        let scope = Self.scope(node: node)
        for kind in [GuardToolCall.Kind.read, .other] {
            let call = GuardToolCall(
                kind: kind, targetPaths: ["AGENTS.md", Layout.recorded.ownFile, "../outside.txt"])
            Self.expectAllowed(GuardRule.evaluate(role: role, scope: scope, call: call))
        }
    }

    @Test(arguments: Layout.allCases)
    private func implementersCannotMutateLockedOrUnapprovedTests(_ layout: Layout) async throws {
        let node = try await Self.makeNode(directory: Self.runDirectory, layout: layout)
        let scope = Self.scope(node: node)
        for path in [layout.ownFile, Self.unrecordedInTicketFolder, Self.otherTest, Self.approvedOnlyTest] {
            for call in Self.mutations(of: path) {
                let decision = GuardRule.evaluate(role: .agent(.implementer), scope: scope, call: call)
                try #require(Self.denialReason(decision, rule: "locked-tests", context: "\(layout): \(path)")
                    == Self.lockedReason)
            }
        }
    }

    @Test(arguments: Layout.allCases)
    private func onlyOwnTestsAreWritableBeforeTheLockIsFixed(_ layout: Layout) async throws {
        let node = try await Self.makeNode(directory: Self.runDirectory, layout: layout, locked: false)
        let scope = Self.scope(node: node)
        let call = GuardToolCall(kind: .write, targetPaths: [layout.ownFile])
        Self.expectAllowed(GuardRule.evaluate(role: .agent(.implementer), scope: scope, call: call))
        let helper = GuardToolCall(kind: .create, targetPaths: [Self.unrecordedInTicketFolder])
        let decision = GuardRule.evaluate(role: .agent(.implementer), scope: scope, call: helper)
        if layout == .legacy {
            Self.expectAllowed(decision)
        } else {
            #expect(Self.denialReason(decision, rule: "locked-tests") == Self.lockedReason)
        }
    }

    @Test func aTestAuthorCanWriteAnotherWorkItemsTest() async throws {
        let node = try await Self.makeNode(directory: Self.runDirectory, layout: .recorded)
        let call = GuardToolCall(kind: .write, targetPaths: [Self.otherTest])
        Self.expectAllowed(GuardRule.evaluate(role: .agent(.testAuthor), scope: Self.scope(node: node), call: call))
    }

    @Test(arguments: Self.readOnlyRoles)
    private func readOnlyRolesMayOnlyWriteTheirOwnReport(_ role: GuardRole) throws {
        let scope = Self.scope()
        let report = ".agentos-report.json"
        for path in [report, Self.runDirectory.appending(path: report).path] {
            let call = GuardToolCall(kind: .write, targetPaths: [path])
            Self.expectAllowed(GuardRule.evaluate(role: role, scope: scope, call: call))
        }
        let reportMutations = [
            GuardToolCall(kind: .create, targetPaths: [report]),
            GuardToolCall(kind: .move, targetPaths: ["Sources/input.swift", report]),
            GuardToolCall(kind: .delete, targetPaths: [report]),
        ]
        for call in Self.mutations(of: "Sources/Fix.swift") + reportMutations + [
            GuardToolCall(kind: .write, targetPaths: ["Nested/" + report]),
            GuardToolCall(kind: .write, targetPaths: [Self.extraDirectory.appending(path: report).path]),
        ] {
            let decision = GuardRule.evaluate(role: role, scope: scope, call: call)
            try #require(Self.denialReason(decision, rule: "read-only") != nil)
        }
    }

    @Test(arguments: Self.roles)
    private func protectedPathsAreDeniedForEveryRoleAndNamedInTheReason(_ role: GuardRole) throws {
        let scope = Self.scope()
        for path in ["AGENTS.md", "Docs/CONTRIBUTING.dev.md", ".agentos/config.json", ".github/copilot-instructions.md"] {
            for call in Self.mutations(of: path) {
                let decision = GuardRule.evaluate(role: role, scope: scope, call: call)
                let reason = try #require(Self.denialReason(decision, rule: "protected-paths", context: path))
                #expect(reason.contains(path))
            }
        }
    }

    @Test(arguments: [
        "git status && git push origin main",
        "git reset --hard HEAD~1",
        "git clean -fd",
        "git checkout feature",
        "git switch feature",
        "git branch -d feature",
        "git branch -D feature",
        "git worktree add ../feature",
        "git update-ref refs/heads/feature HEAD",
        "git rebase main",
    ])
    func destructiveGitCommandsExplainWhatTheHarnessAndAgentShouldDo(_ command: String) throws {
        let decision = Self.shell(command)
        let reason = try #require(Self.denialReason(decision, rule: "destructive-command", context: command)).lowercased()
        for concept in ["harness", "branch", "push", "commit", "director"] {
            #expect(reason.contains(concept))
        }
    }

    @Test func ordinaryGitInspectionIsAllowed() {
        Self.expectAllowed(Self.shell("git status --short"))
        Self.expectAllowed(Self.shell("git branch --list"))
    }

    @Test(arguments: [
        "rm -f ../outside.txt",
        "mv Sources/input.swift ../outside.txt",
        "mv ../outside.txt Sources/output.swift",
        "printf '%s\\n' ok > '../outside log.txt'",
        "printf '%s\\n' ok >> '../outside log.txt'",
    ])
    func shellRemovalsMovesAndRedirectsCannotChangeOutsidePaths(_ command: String) throws {
        try #require(Self.denialReason(Self.shell(command), rule: "outside-directory", context: command) != nil)
    }

    @Test func fileMutationsCannotEscapeTheRunOrAnExtraDirectory() throws {
        let scope = Self.scope()
        let outsidePaths = ["../outside.txt", "Sources/../../outside.txt",
                            Self.runDirectory.path + "-neighbor/file.txt",
                            Self.extraDirectory.path + "-neighbor/file.txt"]
        for role in [GuardRole.agent(.testAuthor), .agent(.implementer)] {
            for path in outsidePaths {
                for call in Self.mutations(of: path) {
                    let decision = GuardRule.evaluate(role: role, scope: scope, call: call)
                    try #require(Self.denialReason(decision, rule: "outside-directory", context: path) != nil)
                }
            }
        }
    }

    @Test func theOutsideDirectoryRuleLeavesRunAndExtraDirectoryOperationsAvailable() {
        let scope = Self.scope()
        for path in ["Sources/Note.swift", Self.extraDirectory.appending(path: "notes.txt").path] {
            for call in Self.mutations(of: path) {
                let decision = GuardRule.evaluate(role: .agent(.testAuthor), scope: scope, call: call)
                Self.expectAllowed(decision, context: path)
            }
        }
        Self.expectAllowed(Self.shell("rm Sources/Old.swift"))
        Self.expectAllowed(Self.shell("mv Sources/Old.swift Sources/New.swift"))
        Self.expectAllowed(Self.shell("printf ok > Sources/notes.txt"))
        Self.expectAllowed(Self.shell("printf ok > '\(Self.extraDirectory.path)/notes.txt'"))
    }

    @Test func implementerWritesAndCreatesOutsidePredictedPathsWarnInsteadOfDenying() async throws {
        let predictions = ["Sources/Feature/", "./Tools/Planned.swift"]
        let node = try await Self.makeNode(directory: Self.runDirectory, layout: .recorded, predictions: predictions)
        let scope = Self.scope(node: node)
        for kind in [GuardToolCall.Kind.write, .create] {
            for path in ["Sources/Feature/Detail.swift", "Tools/Planned.swift"] {
                let call = GuardToolCall(kind: kind, targetPaths: [path])
                Self.expectAllowed(GuardRule.evaluate(role: .agent(.implementer), scope: scope, call: call))
            }
            for path in ["Sources/FeatureNeighbor/Detail.swift", "Tools/Unplanned.swift"] {
                let call = GuardToolCall(kind: kind, targetPaths: [path])
                let decision = GuardRule.evaluate(role: .agent(.implementer), scope: scope, call: call)
                guard case .warn(let rule, let reason) = decision else {
                    Issue.record("Expected a predicted-paths warning, not \(decision), for \(path)")
                    continue
                }
                #expect(rule == "predicted-paths")
                #expect(!reason.isEmpty)
                Self.expectAllowed(GuardRule.evaluate(role: .agent(.testAuthor), scope: scope, call: call))
            }
        }
    }

    @Test(arguments: Layout.allCases)
    private func guardAndVerificationAgreeOnProposedTestChanges(_ layout: Layout) async throws {
        try await Self.withVerificationFixture(layout: layout) { fixture in
            // These are already in the branch diff but still match the test author's fingerprints.
            let testAuthorChanges = [layout.ownFile, Self.fingerprintedTest]
            try #require(try await fixture.violation(changedFiles: testAuthorChanges) == nil)

            let nonTest = "Tests/ChecksNeighbor/Tool.swift"
            for path in [layout.ownFile, Self.unrecordedInTicketFolder, Self.otherTest,
                         Self.approvedOnlyTest, Self.fingerprintedTest, nonTest] {
                let call = GuardToolCall(kind: .write, targetPaths: [path])
                let decision = GuardRule.evaluate(role: .agent(.implementer), scope: fixture.scope, call: call)
                let deniedAsLocked: Bool
                if case .deny(rule: "locked-tests", let reason) = decision {
                    deniedAsLocked = true
                    #expect(reason == Self.lockedReason)
                } else {
                    deniedAsLocked = false
                }
                let violation = try await fixture.violation(afterWriting: path, alreadyChanged: testAuthorChanges)
                let isTest = path != nonTest
                #expect((violation != nil) == isTest, "The verifier's test-lock outcome for \(layout): \(path)")
                #expect(deniedAsLocked == (violation != nil), "The guard's test-lock outcome for \(layout): \(path)")
                if !isTest { Self.expectAllowed(decision, context: path) }
            }
        }
    }

    private static func shell(_ command: String) -> GuardDecision {
        GuardRule.evaluate(role: .agent(.implementer), scope: Self.scope(),
                           call: GuardToolCall(kind: .shell, shellCommand: command))
    }

    private static func mutations(of path: String) -> [GuardToolCall] {
        [
            GuardToolCall(kind: .write, targetPaths: [path]),
            GuardToolCall(kind: .create, targetPaths: [path]),
            GuardToolCall(kind: .move, targetPaths: [path, "Sources/MovePeer.swift"]),
            GuardToolCall(kind: .move, targetPaths: ["Sources/MovePeer.swift", path]),
            GuardToolCall(kind: .delete, targetPaths: [path]),
        ]
    }

    private static func expectAllowed(_ decision: GuardDecision, context: String = "",
                                      sourceLocation: Testing.SourceLocation = #_sourceLocation) {
        guard case .allow = decision else {
            Issue.record("Expected allow, got \(decision). \(context)", sourceLocation: sourceLocation)
            return
        }
    }

    private static func denialReason(_ decision: GuardDecision, rule: String, context: String = "",
                                     sourceLocation: Testing.SourceLocation = #_sourceLocation) -> String? {
        guard case .deny(let actualRule, let reason) = decision, actualRule == rule else {
            Issue.record("Expected \(rule) denial, got \(decision). \(context)", sourceLocation: sourceLocation)
            return nil
        }
        return reason
    }
}
