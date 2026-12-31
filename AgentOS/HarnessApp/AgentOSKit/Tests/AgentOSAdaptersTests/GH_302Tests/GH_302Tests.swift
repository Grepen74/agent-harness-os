// API: ProcessRunner.run(..., environmentPolicy:, environment:) selects harness or allowlisted
// inheritance; additions are per launch. Its scoped inheritedEnvironment supplies the parent env.
// ProcessRunner.$observeLaunch reports the executable, arguments and selected policy for every
// launch, including synchronous probes and the interactive Copilot model-discovery process.
// BaselineRunner and the Swift check adapters accept an EffectivePolicy; Swift checks can use
// a supplied swift executable. RepositorySession applies the effective policy to its own
// command checks and to both agent runtimes. LessonsCommand accepts a Copilot locator for offline runs.
// Diff review: explicit policy selection at every production launch (criterion 1), and the
// allowlist, token exclusion and machine-level sandbox wording in Safety (criterion 6).
@testable import AgentOSAdapters
@testable import AgentOSCore
import AgentOSSimulation
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_302Tests {
    @Test(arguments: LaunchPath.allCases)
    func everyRuntimeAndCheckLaunchSelectsAgentPolicy(path: LaunchPath) async throws {
        switch path {
        case .copilot: try await runtimeVersionAndAgentLaunchesUseTheAgentPolicy(kind: .copilot)
        case .claude: try await runtimeVersionAndAgentLaunchesUseTheAgentPolicy(kind: .claude)
        case .modelDiscovery: try await copilotModelDiscoveryLaunch()
        case .lessons: try await copilotLessonsLaunch()
        case .copilotReviewer: try await reviewerLaunch(kind: .copilot, command: false)
        case .claudeReviewer: try await reviewerLaunch(kind: .claude, command: false)
        case .commandReviewer: try await reviewerLaunch(kind: .copilot, command: true)
        case .leaf: try await prepareBuildTestAndExtraCommandsUseTheCheckAllowlist(kind: .leafCheck)
        case .landing: try await prepareBuildTestAndExtraCommandsUseTheCheckAllowlist(kind: .landingCheck)
        case .final: try await prepareBuildTestAndExtraCommandsUseTheCheckAllowlist(kind: .finalVerification)
        case .baseline: try await exportedBaselineRunsEveryCommandWithTheCheckAllowlist()
        case .benchmarkCopilot: try await benchmarkBaselineLaunches(kind: .copilot)
        case .benchmarkClaude: try await benchmarkBaselineLaunches(kind: .claude)
        case .swift: try await swiftTestVersionAndAcceptancePreflightUseTheCheckAllowlist()
        }
    }

    enum LaunchPath: String, CaseIterable, Sendable {
        case copilot, claude, modelDiscovery, lessons, copilotReviewer, claudeReviewer, commandReviewer
        case leaf, landing, final, baseline, benchmarkCopilot, benchmarkClaude, swift
    }

    @Test(arguments: [false, true])
    func processPoliciesChooseWhatToInheritAndBothKeepTheHarnessPath(allowsPath: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await ProcessRunner.$inheritedEnvironment.withValue(fixture.parent) {
            let extra = ["GH302_ADDED": "one launch", "HOME": "launch-home"]
            let harness = try await Self.printEnvironment(.harness, adding: extra, in: fixture.root)
            let allowlist = (allowsPath ? ["PATH"] : []) + ["HOME", "LC_*"]
            let agent = try await Self.printEnvironment(.agent(allowlist: allowlist), adding: extra, in: fixture.root)

            #expect(harness["NPM_TOKEN"] == fixture.parent["NPM_TOKEN"])
            #expect(harness["__XCODE_GH302"] == nil)
            #expect(harness["__XPC_DYLD_GH302"] == nil)
            #expect(agent["NPM_TOKEN"] == nil)
            #expect(agent["LC_CTYPE"] == fixture.parent["LC_CTYPE"])
            for (name, environment) in [("harness", harness), ("agent", agent)] {
                #expect(environment["HOME"] == "launch-home", "\(name): launch additions override inherited values")
                #expect(environment["GH302_ADDED"] == "one launch", "\(name): launch additions survive filtering")
                #expect(environment["PATH"]?.hasPrefix(fixture.normalizedPath) == true, "\(name): preserve PATH")
            }
            let next = try await Self.printEnvironment(.harness, in: fixture.root)
            #expect(next["GH302_ADDED"] == nil)
            #expect(next["HOME"] == fixture.parent["HOME"])
        }
    }

    @Test(arguments: [false, true])
    func repoConfigRemovesVariablesFromAgentAndCheckLaunchesWithoutRemovingPath(removing: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let binary = try fixture.script("fake-copilot", Self.runtimeScript)
        let config = RepoConfig(
            test: .init(command: "/usr/bin/env > environment-check"),
            leafTests: .init(target: "AcceptanceTests", folder: "Tests/AcceptanceTests"),
            agents: .init(runtime: "copilot", environment: .init(remove: removing ? ["TERM", "PATH"] : [])))
        let policy = try Self.policy(config)
        let location = RepositoryLocation(root: fixture.root, identity: "fixture", branch: "main", commit: "candidate")
        let storage = try fixture.directory("storage")
        var parent = fixture.parent
        parent["TERM"] = "xterm-256color"
        try await ProcessRunner.$inheritedEnvironment.withValue(parent) {
            let team = try #require(RepositorySession.agentTeam(executable: binary.path, policy: policy))
            let runtime = try #require(team.runtime)
            let result = try await runtime.run(.init(prompt: "Print the environment", directory: fixture.root))
            try #require(result.outcome == .finished, "\(result.output)")

            let session = try RepositorySession(location: location, storage: storage, ledger: Ledger(),
                                                config: config, policy: policy, team: .scripted)
            let checks = await session.reconciler.checks
            let output = await checks.runChecks(in: fixture.root, only: nil)
            try #require(output.passed, "\(output.summary)")

            for kind in ["agent", "check"] {
                let environment = try fixture.readEnvironment(at: fixture.root.appending(path: "environment-\(kind)"))
                #expect(environment["TERM"] == (removing ? nil : parent["TERM"]), "\(kind): honor repo removal of TERM")
                #expect(environment["PATH"]?.hasPrefix(fixture.normalizedPath) == true, "\(kind): preserve PATH")
            }
        }
    }

    private func runtimeVersionAndAgentLaunchesUseTheAgentPolicy(kind: Runtime) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let binary = try fixture.script("fake-\(kind.rawValue)", Self.runtimeScript)
        let versionDirectory = try fixture.directory("version")
        let config = RepoConfig(test: .init(command: "true"), agents: .init(runtime: kind.rawValue))
        let policy = try Self.policy(config)
        let guardRules = AgentRuntimeRequest(prompt: "", directory: fixture.root).guardRules
        let request = AgentRuntimeRequest(
            prompt: "Print the environment", workingDirectory: fixture.root, extraReadableDirectories: [],
            model: nil, fallbackModels: [], effort: kind == .claude ? .max : nil, fallbackEfforts: [],
            deniedTools: [], protectedPaths: [], guardRules: guardRules, timeout: .seconds(60), log: nil, silent: true)

        let log = try await fixture.recordLaunches {
            let runtime = try #require(RepositorySession.agentTeam(executable: binary.path, policy: policy)?.runtime)
            #expect(runtime.name == kind.rawValue)
            #expect(runtime.version(in: versionDirectory) == "2.1.100")
            let result = try await runtime.run(request)
            try #require(result.outcome == .finished, "\(kind.rawValue) must complete the scripted run")

            var launches = [
                ("version", versionDirectory.appending(path: "environment-version")),
                ("agent", fixture.root.appending(path: "environment-agent")),
            ]
            if kind == .claude {
                launches += [
                    ("run-time version", fixture.root.appending(path: "environment-version")),
                    ("effort help", fixture.root.appending(path: "environment-help")),
                ]
            }
            for (launch, file) in launches {
                let environment = try fixture.readEnvironment(at: file)
                let label = "\(kind.rawValue) \(launch)"
                #expect(environment["HOME"] == fixture.parent["HOME"], "\(label) must see HOME")
                #expect(environment[kind.setting] == fixture.parent[kind.setting], "\(label) must see \(kind.setting)")
                #expect(environment["AWS_SECRET_ACCESS_KEY"] == nil, "\(label) leaked a cloud key")
                #expect(environment["NPM_TOKEN"] == nil, "\(label) leaked a registry token")
                #expect(environment["GH302_HARNESS_ONLY"] == nil, "\(label) inherited the harness environment")
            }
        }
        log.expectRuntime(binary, switches: kind == .copilot ? ["--version", "-p"] : ["--version", "--help", "-p"])
    }

    private func prepareBuildTestAndExtraCommandsUseTheCheckAllowlist(kind: JobCheckKind) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try await fixture.makeCommit()
        var config = Self.checkConfig()
        let build = try #require(config.build?.command)
        config.build?.command = build + " && printf 'changed\\n' > fixture.txt"
        let checkedConfig = config
        let policy = try Self.policy(config, allowCheckInputs: true)
        let location = RepositoryLocation(root: fixture.root, identity: "fixture", branch: "main", commit: "candidate")
        let storage = try fixture.directory("storage")
        let launches = LaunchLog()
        let result = try await fixture.withLaunchLog(launches) {
            let session = try RepositorySession(location: location, storage: storage, ledger: Ledger(),
                                                config: checkedConfig, policy: policy, team: .scripted)
            let runner = await session.reconciler.runner
            let checks = await session.reconciler.checks
            let job = Job(id: "check", node: "fixture", run: "run-fixture", kind: .check(kind), startingCommit: "candidate",
                          checkSuite: kind == .leafCheck ? "FixtureTests" : nil)
            let claim = JobClaim(id: "claim", jobID: job.id, runnerID: runner.id)
            return try await withHangGuard("\(kind.rawValue) check commands") {
                try await runner.runCheck(job, claim: claim, in: fixture.root, log: nil, checks: checks)
            }
        }
        let output = try #require(result.checkOutput)
        try #require(output.passed, "\(kind.rawValue): \(output.summary)")
        let stages = ["prepare", "build", "test"] + (kind == .leafCheck ? [] : ["extra"])
        try fixture.expectCheckEnvironments(for: stages, in: output.log, context: kind.rawValue)
        launches.expectChecks(stages)
        launches.expectHarnessTools(["rev-parse", "status", "restore"])
        #expect(try String(contentsOf: fixture.root.appending(path: "fixture.txt"), encoding: .utf8) == "baseline fixture\n")
    }

    private func exportedBaselineRunsEveryCommandWithTheCheckAllowlist() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let commit = try await fixture.makeCommit()
        let config = Self.checkConfig()
        let storage = try fixture.directory("storage")
        let policy = try Self.policy(config, allowCheckInputs: true)
        let launches = LaunchLog()
        let baseline = try await fixture.withLaunchLog(launches) {
            try await withHangGuard("baseline check commands") {
                try await BaselineRunner(storage: storage).run(
                    config: config, commit: commit, repo: fixture.root, ledger: Ledger(), policy: policy)
            }
        }
        try #require(baseline.passed, "\(baseline.summary)")
        let artifact = try #require(baseline.log)
        let log = try String(contentsOfFile: artifact.path, encoding: .utf8)
        let stages = ["prepare", "build", "test", "extra"]
        try fixture.expectCheckEnvironments(for: stages, in: log, context: "baseline")
        launches.expectChecks(stages)
        launches.expectHarnessTools(["archive", "tar"])
    }

    private func swiftTestVersionAndAcceptancePreflightUseTheCheckAllowlist() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let swift = try fixture.script("swift-fixture", #"""
            case "$1" in
                --version) /usr/bin/env > environment-version && printf '%s\n' 'Swift fixture version' ;;
                test) /usr/bin/env > environment-test ;;
                build) /usr/bin/env > environment-build ;;
                *) exit 2 ;;
            esac
            """#)
        try "// Fixture manifest\n".write(to: fixture.root.appending(path: "Package.swift"), atomically: true, encoding: .utf8)
        let tests = try fixture.directory("Tests")
        try "// Fixture test\n".write(to: tests.appending(path: "FixtureTests.swift"), atomically: true, encoding: .utf8)
        let policy = try Self.policy(Self.checkConfig(), allowCheckInputs: true)
        let checks = SwiftPMCheckRunner(swiftExecutable: swift.path, policy: policy)
        let preflight = SwiftAcceptanceTestPreflight(swiftExecutable: swift.path, policy: policy)

        let launches = try await fixture.recordLaunches {
            try await withHangGuard("Swift check commands") {
                let versions = await checks.toolVersions(in: fixture.root, log: nil)
                #expect(versions["swift"] == "Swift fixture version")
                let output = await checks.runChecks(in: fixture.root, only: nil)
                try #require(output.passed, "\(output.summary)")
                let selected = await checks.runChecks(in: fixture.root, only: "FixtureTests")
                try #require(selected.passed, "\(selected.summary)")
                let folderPreflight = await preflight.compileTests(in: fixture.root, testFolder: "Tests", expectedAPI: [])
                guard case .compiled = folderPreflight else {
                    Issue.record("The fixture folder preflight did not compile: \(folderPreflight)")
                    return
                }
                let compiled = await preflight.compileTests(in: fixture.root, testFolder: "Tests",
                                                            testFiles: ["Tests/FixtureTests.swift"], expectedAPI: [])
                guard case .compiled = compiled else {
                    Issue.record("The fixture preflight did not compile: \(compiled)")
                    return
                }
            }
        }
        try fixture.expectCheckEnvironments(for: ["version", "test", "build"], in: fixture.root, context: "Swift checks")
        launches.expectRuntime(swift, switches: ["--version", "test", "build"])
        launches.expectAgent("filtered Swift test") {
            $0.executable == swift.path && $0.arguments.starts(with: ["test", "--filter"])
        }
        launches.expectAgent("Swift acceptance-test build") {
            $0.executable == swift.path && $0.arguments.starts(with: ["build", "--build-tests"])
        }
    }

    @Test func harnessGitAndGhKeepInheritedVariablesAndOneCallCredentials() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let gh = try fixture.script("gh-fixture", #"""
            [ "$GH302_HARNESS_ONLY" = "harness-only" ] || exit 3
            case "$1" in
                auth)
                    [ "$2 $3 $4" = "token --user fixture" ] || exit 4
                    printf '%s\n' 'one-call-token' ;;
                api)
                    [ "$GH_TOKEN" = "one-call-token" ] || exit 5
                    printf '%s\n' '{"request":"accepted"}' ;;
                *) exit 6 ;;
            esac
            """#)
        let transport = GhCLITransport(executable: gh.path, account: "fixture")
        let authentication = GitHubGitAuthentication(gh: transport)
        let config = Self.checkConfig()
        let workspace = try RepositoryWorkspace(root: fixture.root, storage: fixture.directory("storage"),
                                                config: config, landingBranch: "agentos/main", defaultBranch: "main")
        let parent = fixture.parent.merging([
            "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "alias.gh302-printenv",
            "GIT_CONFIG_VALUE_0": "!/usr/bin/env",
        ]) { _, fixtureValue in fixtureValue }

        let launches = LaunchLog()
        try await fixture.withLaunchLog(launches, parent: parent) {
            let body = try await transport.request("GET", "repos/example/fixture/issues", body: nil)
            let response = try JSONDecoder().decode([String: String].self, from: body)
            #expect(response["request"] == "accepted")
            // Exercise the same authenticated workspace launch as publication, without a remote or a push.
            let output = try await authentication.run(["gh302-printenv"]) {
                try await workspace.git($0, in: fixture.root, environment: $1)
            }
            launches.expectHarnessTools(["gh302-printenv"])
            launches.expectHarness("gh auth token") { $0.executable == gh.path && $0.arguments.starts(with: ["auth", "token"]) }
            launches.expectHarness("gh API call") { $0.executable == gh.path && $0.arguments.first == "api" }
            let environment = Fixture.parse(output)
            #expect(environment["GH_TOKEN"] == "one-call-token")
            #expect(environment["GH302_HARNESS_ONLY"] == "harness-only")
            let following = try await workspace.git(["gh302-printenv"], in: fixture.root)
            #expect(Fixture.parse(following)["GH_TOKEN"] == parent["GH_TOKEN"], "The account token must be per launch.")
        }
    }

    enum Runtime: String, Sendable {
        case copilot
        case claude = "claude-code"

        var setting: String { self == .copilot ? "COPILOT_HOME" : "CLAUDE_CONFIG_DIR" }
    }
}

extension GH_302Tests {
    static let runtimeScript = #"""
        case "${1:-}" in
            --version)
                /usr/bin/env > environment-version || exit 2
                printf '%s\n' '2.1.100' ;;
            --help)
                /usr/bin/env > environment-help || exit 2
                printf '%s\n' '--effort low medium high max' ;;
            auth)
                [ "$2" = status ] || exit 2
                printf '%s\n' '{"loggedIn":true}' ;;
            *)
                /usr/bin/env > environment-agent || exit 2
                case "$0" in
                    *claude-code) printf '%s\n' '{"type":"result","subtype":"success","result":"{\"passed\":true,\"findings\":[]}","is_error":false}' ;;
                    *) /usr/bin/env; printf '%s\n' '{"passed":true,"findings":[]}' ;;
                esac ;;
        esac
        """#

    static func printEnvironment(_ policy: ProcessRunner.EnvironmentPolicy, adding: [String: String] = [:],
                                 in directory: URL) async throws -> [String: String] {
        let result = try await ProcessRunner.run("/usr/bin/env", [], in: directory, timeout: .seconds(60),
                                                 environmentPolicy: policy, environment: adding)
        try #require(result.status == 0)
        return Fixture.parse(result.output)
    }

    static func policy(_ config: RepoConfig, allowCheckInputs: Bool = false) throws -> EffectivePolicy {
        let settings: HarnessSettings
        if allowCheckInputs {
            let allow = ["GH302_CHECK_*"] + Fixture.tokenNames
            let json = try JSONSerialization.data(withJSONObject: ["agents": ["environment": ["allow": allow]]])
            settings = try JSONDecoder().decode(HarnessSettings.self, from: json)
        } else {
            settings = HarnessSettings()
        }
        return EffectivePolicy.resolve(harness: settings, repo: config, defaultBranch: "main")
    }

    static func checkConfig() -> RepoConfig {
        func probe(_ stage: String) -> String {
            "/usr/bin/printf '%s\\n' GH302-BEGIN-\(stage)"
                + " && /usr/bin/env && /usr/bin/printf '%s\\n' GH302-END-\(stage)"
        }
        return RepoConfig(build: .init(prepare: probe("prepare"), command: probe("build")),
                          test: .init(command: probe("test"), only: "&& : {suite}"),
                          checks: [.init(name: "extra", command: probe("extra"))],
                          leafTests: .init(target: "AcceptanceTests", folder: "Tests/AcceptanceTests"))
    }

    struct Fixture: Sendable {
        static let tokenNames = ["COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN",
                                 "ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN"]
        let root: URL
        let parent: [String: String]
        var normalizedPath: String { "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (parent["PATH"] ?? "") }

        init() throws {
            let parentDirectory = ProcessInfo.processInfo.environment["GH302_TEST_SCRATCH"]
                .map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
            root = parentDirectory.appending(path: "GH-302-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            parent = [
                "HOME": root.path, "PATH": root.appending(path: "tools").path,
                "LC_CTYPE": "C", "COPILOT_HOME": root.appending(path: "copilot-home").path,
                "CLAUDE_CONFIG_DIR": root.appending(path: "claude-config").path,
                "AWS_SECRET_ACCESS_KEY": "fixture-cloud-key", "NPM_TOKEN": "fixture-registry-token",
                "GH302_HARNESS_ONLY": "harness-only", "GH302_CHECK_INPUT": "allowed-check-input",
                "__XCODE_GH302": "fixture-xcode", "__XPC_DYLD_GH302": "fixture-xpc",
                "GIT_ALLOW_PROTOCOL": "file", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            ].merging(Dictionary(uniqueKeysWithValues: Self.tokenNames.map { ($0, "fixture-\($0)") })) { first, _ in first }
        }

        func directory(_ name: String) throws -> URL {
            let url = root.appending(path: name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        func script(_ name: String, _ body: String) throws -> URL {
            let url = root.appending(path: name)
            try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url
        }

        func makeCommit() async throws -> String {
            try await materializeRepository()
        }

        func readEnvironment(at file: URL) throws -> [String: String] {
            Self.parse(try String(contentsOf: file, encoding: .utf8))
        }

        static func parse(_ output: String) -> [String: String] {
            var environment: [String: String] = [:]
            for line in output.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if parts.count == 2 { environment[String(parts[0])] = String(parts[1]) }
            }
            return environment
        }

        func expectCheckEnvironments(for stages: [String], in directory: URL, context: String) throws {
            for stage in stages {
                let environment = try readEnvironment(at: directory.appending(path: "environment-\(stage)"))
                expectCheckEnvironment(environment, label: "\(context) \(stage)")
            }
        }

        func expectCheckEnvironments(for stages: [String], in log: String, context: String) throws {
            for stage in stages {
                let begin = try #require(log.range(of: "\nGH302-BEGIN-\(stage)\n"))
                let rest = log[begin.upperBound...]
                let end = try #require(rest.range(of: "\nGH302-END-\(stage)\n"))
                expectCheckEnvironment(Self.parse(String(rest[..<end.lowerBound])), label: "\(context) \(stage)")
            }
        }

        func expectCheckEnvironment(_ environment: [String: String], label: String) {
            #expect(environment["HOME"] == parent["HOME"], "\(label): built-in HOME")
            #expect(environment["GH302_CHECK_INPUT"] == parent["GH302_CHECK_INPUT"], "\(label): configured allow pattern")
            let allowed = Set(["HOME", "PATH", "LC_CTYPE", "GH302_CHECK_INPUT"])
            let disallowed = Set(parent.keys).subtracting(allowed).intersection(environment.keys)
            #expect(disallowed.isEmpty, "\(label) inherited variables outside the check allowlist: \(disallowed.sorted())")
        }

        func remove() {
            do { try FileManager.default.removeItem(at: root) }
            catch { Issue.record("Could not remove GH-302 fixture: \(error)") }
        }
    }
}
