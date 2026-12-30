// API: RepositorySnapshot.claudeCode carries the result of probing Claude Code
// (missing or installed with a detected version and sign-in status; nil means not probed).
// ReadinessRules.findings(for:harness:baseline:) assesses it for the configured runtime.
// Review-only AC5: docs/real-repo-mode.md lists the Claude Code readiness findings.

import AgentOSAdapters
import AgentOSCore
import Foundation
import Testing

@Suite struct GH_267Tests {
    @Test func missingClaudeCodeBlocksReadinessAndExplainsHowToInstallIt() {
        let scan = Self.scan(runtime: "claude-code", claudeCode: .missing)
        let installHelp = [
            #"\b(?:brew|npm|winget)\s+install\b[^\n]*\bclaude(?:-code)?\b"#,
            #"\bhttps://\S+\b(?:install|setup|quickstart|download)\b"#,
        ]

        #expect(!scan.isReady)
        #expect(scan.findings.contains { finding in
            finding.severity == .blocker && Self.mentionsClaude(finding) &&
                installHelp.contains { Self.matches($0, in: Self.message(finding)) }
        }, "Expected a Claude Code blocker with an installation command or Claude Code setup link: \(scan.findings)")
    }

    @Test func signedOutClaudeCodeBlocksReadinessAndExplainsHowToSignIn() {
        let scan = Self.scan(runtime: "claude-code", claudeCode: .installed(version: Self.currentVersion, signedIn: false))
        let signInHelp = [
            #"\bclaude\s+auth\s+login\b"#,
            #"/login\b"#,
            #"\bhttps://\S+\b(?:authentication|sign-in|log-in)\b"#,
            #"\b(?:run|open|launch|start)\s+`?claude`?\b[^.\n]*\b(?:sign|log)\s+in\b"#,
        ]

        #expect(!scan.isReady)
        #expect(scan.findings.contains { finding in
            finding.severity == .blocker && Self.mentionsClaude(finding) &&
                signInHelp.contains { Self.matches($0, in: Self.message(finding)) }
        }, "Expected a Claude Code blocker explaining how to sign in: \(scan.findings)")
    }

    @Test(arguments: [AgentGuardMode.warn, .enforce])
    func oldClaudeCodeWarnsWithoutBlockingAndExplainsThatAfterRunChecksStillApply(_ guardMode: AgentGuardMode) throws {
        let scan = Self.scan(runtime: "claude-code", guardMode: guardMode,
                             claudeCode: .installed(version: Self.oldVersion, signedIn: true))

        let warning = try #require(scan.findings.first { finding in
            finding.title == Self.unguardedTitle && Self.mentionsClaude(finding)
        }, "Expected a Claude Code guard warning with agents.guard=\(guardMode.rawValue): \(scan.findings)")
        let message = Self.message(warning)
        #expect(warning.severity == .warning)
        #expect(message.contains(Self.oldVersion))
        #expect(Self.matches(#"\bafter[- ]run checks\b[^\n]*\b(?:still|continue|remain)\b"#, in: message),
                "The warning must explain that after-run checks still apply: \(message)")
        #expect(scan.isReady, "Lack of hook support is not a blocker: \(scan.findings)")
    }

    @Test func guardOffDoesNotWarnAboutOldClaudeCode() {
        let scan = Self.scan(runtime: "claude-code", guardMode: .off,
                             claudeCode: .installed(version: Self.oldVersion, signedIn: true))

        #expect(!scan.findings.contains { $0.title == Self.unguardedTitle },
                "Missing hooks are not a readiness warning when the guard is off: \(scan.findings)")
    }

    @Test func claudeCodeWithHookSupportDoesNotProduceAnUnguardedWarning() {
        let scan = Self.scan(runtime: "claude-code",
                             claudeCode: .installed(version: Self.currentVersion, signedIn: true))

        #expect(!scan.findings.contains { $0.title == Self.unguardedTitle },
                "A version with hook support must not warn that runs are unguarded: \(scan.findings)")
    }

    @Test(arguments: [
        RepositorySnapshot.ClaudeCodeStatus.missing,
        .installed(version: "0.0.1", signedIn: false),
    ])
    func copilotHasNoClaudeCodeFindings(_ claudeCode: RepositorySnapshot.ClaudeCodeStatus) {
        let scan = Self.scan(runtime: "copilot", claudeCode: claudeCode)

        #expect(scan.isReady, "Claude Code must not prevent Copilot runs: \(scan.findings)")
        #expect(!scan.findings.contains { Self.mentionsClaude($0) || $0.title == Self.unguardedTitle },
                "Only the selected runtime should cause readiness findings: \(scan.findings)")
    }

    private static let oldVersion = "0.0.1"
    private static let currentVersion = "999.0.0"
    private static let unguardedTitle = "Agent runs are unguarded"

    private static func scan(runtime: String, guardMode: AgentGuardMode = .enforce,
                             claudeCode: RepositorySnapshot.ClaudeCodeStatus) -> ReadinessScan {
        let branch = "main"
        let commit = "abc1234567"
        let contents = [
            RepoConfig.path: """
                {"test":{"command":"swift test","only":"--filter {suiteRegex}"},
                 "leafTests":{"target":"DemoTests","folder":"Tests/DemoTests"},
                 "agents":{"runtime":"\(runtime)","guard":"\(guardMode.rawValue)"}}
                """,
            "Package.swift": #"targets: [.testTarget(name: "DemoTests")]"#,
            "README.md": "# Fixture",
            "AGENTS.md": "Build with `swift build`, test with `swift test`.",
            "CONTRIBUTING.md": "## Definition of Done\nTests pass.",
            ".github/CODEOWNERS": "* @maintainer",
        ]
        var snapshot = RepositorySnapshot(branch: branch, commit: commit, files: contents.keys.sorted(), contents: contents)
        snapshot.claudeCode = claudeCode
        snapshot.copilotVersion = Self.currentVersion
        let baseline = Baseline(commit: commit, passed: true, summary: "Passed", seconds: 0, log: nil)
        var harness = HarnessSettings()
        harness.agentGuard = .off
        let findings = ReadinessRules.findings(for: snapshot, harness: harness, baseline: baseline)
        return ReadinessScan(branch: branch, commit: commit, findings: findings)
    }

    private static func message(_ finding: Finding) -> String {
        [finding.title, finding.detail, finding.suggestion ?? ""].joined(separator: "\n")
    }

    private static func mentionsClaude(_ finding: Finding) -> Bool {
        Self.matches(#"\bclaude\b"#, in: "\(finding.check)\n\(Self.message(finding))")
    }

    private static func matches(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
