// Expected API: AgentRuntime declares environmentSettings and environmentTokens. EffectivePolicy.resolve
// takes the selected runtime and reads agents.environment from harness settings and repo JSON. The
// agentEnvironment and checkEnvironment allowlists answer allows(_:) for a variable name; refused
// repo additions are in problems. All GH-299 criteria are behavioral; process launches are out of scope.

import AgentOSAdapters
import AgentOSCore
import Foundation
import Testing

@Suite struct GH_299Tests {
    @Test
    func builtInsAllowOnlyTheBaselineAndMatchLocaleNames() throws {
        let effective = try Self.resolve()

        for allowlist in [effective.agentEnvironment, effective.checkEnvironment] {
            for name in ["PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "TERM", "DEVELOPER_DIR",
                         "LC_ALL", "LC_CTYPE", "LC_MESSAGES"] {
                #expect(allowlist.allows(name), "The baseline should allow \(name).")
            }
            for name in ["SSH_AUTH_SOCK", "LANGUAGE", "XLC_ALL", "AWS_SECRET_ACCESS_KEY", "NPM_TOKEN"]
                + Self.copilotNames + Self.claudeNames {
                #expect(!allowlist.allows(name), "The baseline should not allow \(name).")
            }
        }
    }

    @Test
    func copilotDeclaresItsSettingsAndLoginTokensSeparately() {
        let unused = URL(filePath: "/unused-gh-299")
        let runtime = AgentOSAdapters.CopilotRuntime(
            executable: unused.path, environment: ["COPILOT_HOME": unused.path],
            guardStorage: unused, guardCommand: unused, now: { .now })

        Self.expectDeclarations(runtime, settings: Self.copilotSettings, tokens: Self.copilotTokens)
    }

    @Test
    func claudeCodeDeclaresItsSettingsAndLoginTokensSeparately() {
        let unused = URL(filePath: "/unused-gh-299")
        let runtime = AgentOSAdapters.ClaudeCodeRuntime(
            executable: unused.path, environment: [:], guardStorage: unused, guardCommand: unused, now: { .now })

        Self.expectDeclarations(runtime, settings: Self.claudeSettings, tokens: Self.claudeTokens)
    }

    @Test
    func bothAllowlistsUseFakeRuntimeSettingsWithoutImplicitTokensOrCopilotNames() throws {
        let effective = try Self.resolve(runtime: Self.fake)

        for allowlist in [effective.agentEnvironment, effective.checkEnvironment] {
            #expect(allowlist.allows("FAKE_HOME"))
            #expect(!allowlist.allows("FAKE_TOKEN"), "A runtime's declaration alone must not allow its token.")
            for name in Self.copilotNames {
                #expect(!allowlist.allows(name), "A fake runtime should not inherit \(name) from Copilot.")
            }
        }
    }

    @Test
    func harnessAdditionsAndRepoRemovalsApplyToBothAllowlists() throws {
        let effective = try Self.resolve(
            harness: #"{"agents":{"environment":{"allow":["BUILD_COLOR","CACHE_*","DROP_EXACT","FAKE_TOKEN"]}}}"#,
            repo: """
            {"test":{"command":"unused"},"agents":{"environment":{
                "remove":["HOME","LC_CTYPE","CACHE_PRIVATE_*","DROP_EXACT","FAKE_HOME","FAKE_TOKEN"]
            }}}
            """,
            runtime: Self.fake)

        for allowlist in [effective.agentEnvironment, effective.checkEnvironment] {
            for name in ["PATH", "LC_ALL", "BUILD_COLOR", "CACHE_PUBLIC", "CACHE_PUBLIC_SECOND"] {
                #expect(allowlist.allows(name), "Unremoved \(name) should still be allowed.")
            }
            for name in ["HOME", "LC_CTYPE", "CACHE_PRIVATE_READ", "CACHE_PRIVATE_WRITE", "DROP_EXACT",
                         "FAKE_HOME", "FAKE_TOKEN"] {
                #expect(!allowlist.allows(name), "Repo removal should exclude \(name).")
            }
        }
    }

    @Test(arguments: ["FAKE_TOKEN", "FAKE_*"])
    func onlyAgentRunsHonorAnExplicitTokenAllowance(entry: String) throws {
        let effective = try Self.resolve(
            harness: #"{"agents":{"environment":{"allow":["\#(entry)"]}}}"#, runtime: Self.fake)

        #expect(effective.agentEnvironment.allows("FAKE_TOKEN"), "An agent run should honor \(entry).")
        #expect(!effective.checkEnvironment.allows("FAKE_TOKEN"), "Checks must exclude tokens even with \(entry).")
        #expect(effective.checkEnvironment.allows("FAKE_HOME"), "Token exclusion must keep runtime settings.")
        if entry == "FAKE_*" {
            #expect(effective.agentEnvironment.allows("FAKE_TRACE"))
            #expect(effective.checkEnvironment.allows("FAKE_TRACE"), "Token exclusion must not drop the entire glob.")
        }
    }

    @Test
    func repoCannotAddANewNameOrBroadenAnAllowedNameWithAPattern() throws {
        let effective = try Self.resolve(
            harness: #"{"agents":{"environment":{"allow":["BUILD_COLOR"]}}}"#,
            repo: #"{"test":{"command":"unused"},"agents":{"environment":{"allow":["REPO_ONLY","BUILD_*"]}}}"#)

        for entry in ["REPO_ONLY", "BUILD_*"] {
            #expect(effective.problems.contains { finding in
                finding.check == "config.policy" && finding.severity == .blocker
                    && [finding.title, finding.detail].contains { $0.contains(entry) }
            }, "The repo's attempt to add \(entry) should be a named policy blocker.")
        }
        for allowlist in [effective.agentEnvironment, effective.checkEnvironment] {
            #expect(allowlist.allows("BUILD_COLOR"), "The harness's existing allowance should still apply.")
            #expect(!allowlist.allows("REPO_ONLY"))
            #expect(!allowlist.allows("BUILD_OTHER"))
        }
    }

    @Test
    func repoEntriesAlreadyCoveredByHarnessAllowancesAreNotBlockers() throws {
        let effective = try Self.resolve(
            harness: #"{"agents":{"environment":{"allow":["BUILD_COLOR","CACHE_*"]}}}"#,
            repo: #"{"test":{"command":"unused"},"agents":{"environment":{"allow":["BUILD_COLOR","CACHE_PUBLIC"]}}}"#)

        #expect(!effective.problems.contains { $0.check == "config.policy" && $0.severity == .blocker })
        for allowlist in [effective.agentEnvironment, effective.checkEnvironment] {
            #expect(allowlist.allows("BUILD_COLOR"))
            #expect(allowlist.allows("CACHE_PUBLIC"))
            #expect(allowlist.allows("CACHE_OTHER"), "Redundant repo entries should not narrow a harness pattern.")
        }
    }

    private struct Runtime: AgentRuntime {
        let name = "fake"
        let environmentSettings: [String]
        let environmentTokens: [String]

        func run(_ request: AgentRuntimeRequest) async -> AgentRuntimeResult {
            AgentRuntimeResult(output: "")
        }
    }

    private static let fake = Runtime(environmentSettings: ["FAKE_HOME"], environmentTokens: ["FAKE_TOKEN"])
    private static let copilotSettings = ["COPILOT_HOME", "COPILOT_MODEL"]
    private static let copilotTokens = ["COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"]
    private static let copilotNames = copilotSettings + copilotTokens
    private static let claudeSettings = ["CLAUDE_CONFIG_DIR"]
    private static let claudeTokens = ["ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN"]
    private static let claudeNames = claudeSettings + claudeTokens

    private static func resolve(
        harness: String = "{}", repo: String? = nil,
        runtime: any AgentRuntime = Runtime(environmentSettings: [], environmentTokens: [])
    ) throws -> EffectivePolicy {
        let settings = try JSONDecoder().decode(HarnessSettings.self, from: Data(harness.utf8))
        let config = try repo.map { try RepoConfig.parse($0).config }
        return EffectivePolicy.resolve(harness: settings, repo: config, defaultBranch: "main", runtime: runtime)
    }

    private static func expectDeclarations(_ runtime: any AgentRuntime, settings: [String], tokens: [String]) {
        let declaredSettings = Set(runtime.environmentSettings)
        let declaredTokens = Set(runtime.environmentTokens)
        for name in settings {
            #expect(declaredSettings.contains(name), "\(runtime.name) should declare \(name) as a setting.")
            #expect(!declaredTokens.contains(name))
        }
        for name in tokens {
            #expect(declaredTokens.contains(name), "\(runtime.name) should declare \(name) as a login token.")
            #expect(!declaredSettings.contains(name))
        }
    }
}
