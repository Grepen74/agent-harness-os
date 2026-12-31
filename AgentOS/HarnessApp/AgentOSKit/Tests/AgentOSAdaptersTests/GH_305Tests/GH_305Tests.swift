// API: ReadinessRules.findings(for:harness:baseline:environment:) takes the harness's
// environment explicitly. The GH-299 resolver exposes the harness allowlist as
// HarnessSettings.agents?.environment?.allow; agents.runtime comes from the repository config.
// Diff review only: AC4, the readiness-scan table in real-repo-mode.md lists the check and its severity.
// Parent GH-128 AC5: these tests cover the readiness warning, not token delivery to processes.

import AgentOSAdapters
import AgentOSCore
import Foundation
import Testing

@Suite struct GH_305Tests {
    @Test(arguments: [
        ("copilot", "COPILOT_GITHUB_TOKEN"),
        ("claude-code", "ANTHROPIC_API_KEY"),
    ])
    func allowedNonemptyTokenWarnsAboutShellAccessAndExplainsHowToRemoveIt(
        _ runtime: String, _ token: String
    ) throws {
        let findings = Self.findings(runtime: runtime, allow: [token], environment: [token: "test-token"])
        try #require(findings.contains { $0.check == "config" && $0.severity == .info },
                     "The readiness rules must recognize the fixture's repo config.")
        let warning = try #require(Self.tokenWarnings(for: token, in: findings).first,
                                   "Readiness must warn about \(token) when explicitly allowed.")
        let message = Self.message(warning)

        let commands = #"(?:agent(?:['\u2019]s)?\s+shell commands?|shell commands?\s+(?:(?:run|started|launched|invoked) by (?:the )?agent|(?:the )?agent runs))"#
        #expect(Self.matches(#"\b\#(commands)\s+(?:(?:can|may|could|will)\s+)?(?:read|access|see|inherit)\b"#, in: message) ||
                Self.matches(#"\b(?:(?:read(?:able)?|accessed|seen|inherited) by|(?:available|visible|exposed) to)\s+(?:the\s+)?\#(commands)\b"#,
                             in: message),
                "Explain that the agent's shell commands can read the token.")
        let tool = runtime == "claude-code" ? "claude" : "copilot"
        let loginCommand = Self.matches(#"\b\#(tool)\s+(?:auth\s+)?/?login\b"#, in: message)
        let loginAdvice = Self.matches(#"\b(?:sign|log)\s+in\s+(?:with|using|to|through|via|in)\b[^.!?\n]*\b\#(tool)\b"#,
                                       in: message) ||
            Self.matches(#"\b(?:use|prefer|switch to|open|launch)\b(?=[^.!?\n]*\b\#(tool)\b)[^.!?\n]*\b(?:login|sign[- ]in|log in)\b"#,
                         in: message)
        #expect(loginCommand || loginAdvice, "Suggest signing in with \(runtime) itself instead of using the token.")
        #expect(Self.matches(#"\b(?:remove|drop|delete)\b[^.!?\n]*\bfrom\s+(?:the\s+)?[`"']?agents\.environment\.allow\b"#,
                             in: message),
                "Tell the person to remove the variable from agents.environment.allow.")
    }

    @Test func setButDisallowedTokenDoesNotWarn() {
        let token = "COPILOT_GITHUB_TOKEN"
        let findings = Self.findings(allow: [], environment: [token: "test-token"])

        #expect(Self.environmentWarnings(in: findings).isEmpty)
    }

    @Test(arguments: [nil, ""] as [String?])
    func allowedButUnsetOrEmptyTokenDoesNotWarn(_ value: String?) {
        let token = "COPILOT_GITHUB_TOKEN"
        var environment: [String: String] = [:]
        environment[token] = value
        let findings = Self.findings(allow: [token], environment: environment)

        #expect(Self.environmentWarnings(in: findings).isEmpty)
    }

    @Test(arguments: ["copilot", "claude-code"])
    func onlyTheConfiguredRuntimeTokenNamesWarnWhenBothToolsTokensAreAllowed(_ runtime: String) {
        // GH-128's "The agent tool's login" specifies these runtime declarations.
        let copilotTokens = ["COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"]
        let claudeTokens = ["ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN"]
        let allTokens = copilotTokens + claudeTokens
        let environment = Dictionary(uniqueKeysWithValues: allTokens.map { ($0, "test-token") })
        let findings = Self.findings(runtime: runtime, allow: allTokens, environment: environment)
        let (selected, other) = runtime == "copilot" ? (copilotTokens, claudeTokens) : (claudeTokens, copilotTokens)

        for token in selected {
            #expect(!Self.tokenWarnings(for: token, in: findings).isEmpty,
                    "The \(runtime) scan must warn about its allowed token \(token).")
        }
        for token in other {
            #expect(Self.tokenWarnings(for: token, in: findings).isEmpty,
                    "The \(runtime) scan must not warn about the other runtime's token \(token).")
        }
    }

    private static func findings(runtime: String = "copilot", allow: [String],
                                 environment: [String: String]) -> [Finding] {
        let contents = [RepoConfig.path: """
            {"test":{"command":"swift test","only":"--filter {suiteRegex}"},
             "leafTests":{"target":"DemoTests","folder":"Tests/DemoTests"},
             "agents":{"runtime":"\(runtime)"}}
            """]
        let snapshot = RepositorySnapshot(branch: "main", commit: "abc1234567",
                                          files: Array(contents.keys), contents: contents)
        var harness = HarnessSettings()
        harness.agents = .init(environment: .init(allow: allow))
        return ReadinessRules.findings(for: snapshot, harness: harness, environment: environment)
    }

    private static func tokenWarnings(for token: String, in findings: [Finding]) -> [Finding] {
        environmentWarnings(in: findings).filter { finding in
            message(finding).range(of: "\\b\(token)\\b", options: .regularExpression) != nil
        }
    }

    private static func environmentWarnings(in findings: [Finding]) -> [Finding] {
        findings.filter { $0.check == "agents.environment" && $0.severity == .warning }
    }

    private static func message(_ finding: Finding) -> String {
        [finding.title, finding.detail, finding.suggestion ?? ""].joined(separator: "\n")
    }

    private static func matches(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
