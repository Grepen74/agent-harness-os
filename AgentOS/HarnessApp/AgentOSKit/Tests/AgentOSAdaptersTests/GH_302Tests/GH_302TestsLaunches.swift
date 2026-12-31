@testable import AgentOSAdapters
@testable import AgentOSCore
import AgentOSTestSupport
import Foundation
import Synchronization
import Testing

extension GH_302Tests {
    final class LaunchLog: Sendable {
        struct Launch: Sendable {
            let executable: String
            let arguments: [String]
            let policy: ProcessRunner.EnvironmentPolicy

            var tool: String? {
                if executable.hasSuffix("/tar") { return "tar" }
                var gitArguments: ArraySlice<String>
                if executable.hasSuffix("/git") { gitArguments = arguments[...] }
                else if executable.hasSuffix("/env"), arguments.first == "git" { gitArguments = arguments.dropFirst() }
                else { return nil }
                while gitArguments.first == "-c" { gitArguments = gitArguments.dropFirst(2) }
                return gitArguments.first
            }

            var label: String {
                if let tool { return "harness tool \(tool)" }
                return "\(URL(filePath: executable).lastPathComponent) \(arguments.first ?? "")"
            }
        }

        private let log = Mutex<[Launch]>([])
        var launches: [Launch] { log.withLock { $0 } }

        func record(_ executable: String, _ arguments: [String], _ policy: ProcessRunner.EnvironmentPolicy) {
            log.withLock { $0.append(Launch(executable: executable, arguments: arguments, policy: policy)) }
        }

        func expectAgent(_ label: String, where matches: (Launch) -> Bool) {
            let found = launches.filter(matches)
            #expect(!found.isEmpty, "Missing launch: \(label); recorded \(launches.map(\.label))")
            for launch in found {
                if case .agent = launch.policy { continue }
                Issue.record("\(label): \(launch.label) selected the harness policy instead of the agent policy")
            }
        }

        func expectHarness(_ label: String, where matches: (Launch) -> Bool) {
            let found = launches.filter(matches)
            #expect(!found.isEmpty, "Missing launch: \(label); recorded \(launches.map(\.label))")
            for launch in found {
                if case .harness = launch.policy { continue }
                Issue.record("\(label) selected the agent policy instead of the harness policy")
            }
        }

        func expectRuntime(_ executable: URL, switches: [String]) {
            let matching = launches.filter { $0.executable == executable.path }
            for flag in switches {
                #expect(matching.contains { $0.arguments.contains(flag) },
                        "Missing \(executable.lastPathComponent) \(flag); recorded \(launches.map(\.label))")
            }
            expectAgent("all launches of \(executable.lastPathComponent)") { $0.executable == executable.path }
        }

        func expectChecks(_ stages: [String]) {
            for stage in stages {
                #expect(launches.contains { launch in
                    launch.executable == "/bin/sh" && launch.arguments.contains { $0.contains("GH302-BEGIN-\(stage)") }
                }, "Missing \(stage) check; recorded \(launches.map(\.label))")
            }
            expectAgent("all shell check launches") { $0.executable == "/bin/sh" }
        }

        func expectHarnessTools(_ tools: [String]) {
            for tool in tools {
                expectHarness(tool) { $0.tool == tool }
            }
            expectHarness("all Git and archive housekeeping launches") { $0.tool != nil }
        }
    }

    func copilotModelDiscoveryLaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let binary = try fixture.script("fake-copilot-acp", #"""
            [ "$1" = --acp ] || exit 2
            IFS= read -r line || exit 3
            printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{}}'
            IFS= read -r line || exit 4
            printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"fixture","configOptions":[{"id":"model","category":"model","currentValue":"fixture","options":[{"value":"fixture","name":"Fixture"}]}]}}'
            """#)
        let launches = try await fixture.recordLaunches {
            let catalog = try await CopilotModelDetector(executable: binary.path, timeout: .seconds(60)).detect()
            #expect(catalog.defaultModel == "fixture")
        }
        launches.expectRuntime(binary, switches: ["--acp"])
    }

    @Test func copilotAgentReceivesVariablesAddedForTheLaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let binary = try fixture.script("fake-copilot", Self.runtimeScript)
        let guardHelper = try fixture.script("unused-guard-helper", "exit 0")
        let home = try fixture.directory("launch-copilot-home")
        let additions = ["GH302_LAUNCH_INPUT": "one-agent-launch", "COPILOT_HOME": home.path]
        let runtime = AgentOSAdapters.CopilotRuntime(executable: binary.path, environment: additions,
                                                      guardStorage: fixture.root, guardCommand: guardHelper, now: { .now })
        let launches = try await fixture.recordLaunches {
            let result = try await runtime.run(AgentRuntimeRequest(prompt: "Print environment", directory: fixture.root))
            try #require(result.outcome == .finished, "\(result.output)")
            let environment = try fixture.readEnvironment(at: fixture.root.appending(path: "environment-agent"))
            #expect(environment["GH302_LAUNCH_INPUT"] == additions["GH302_LAUNCH_INPUT"])
            #expect(environment["COPILOT_HOME"] == home.path)
            #expect(environment["GH302_HARNESS_ONLY"] == nil)
        }
        launches.expectRuntime(binary, switches: ["--version", "-p"])
    }

    func reviewerLaunch(kind: Runtime, command: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let binary = try fixture.script("fake-\(kind.rawValue)", Self.runtimeScript)
        let config = RepoConfig(test: .init(command: "true"), agents: .init(runtime: kind.rawValue))
        var settings = HarnessSettings()
        if command {
            settings.review.reviewer = .init(type: "command", command: "/bin/cat >/dev/null; "
                + #"printf '%s\n' '{"passed":true,"findings":[]}'"#)
        }
        let policy = EffectivePolicy.resolve(harness: settings, repo: config, defaultBranch: "main")
        let reviewer = try #require(RepositorySession.agentTeam(executable: binary.path, policy: policy)?.reviewer)
        let request = ReviewRequest(stage: .change,
                                    spec: .init(id: "fixture", kind: .leaf, title: "Review a change", intent: "", acceptanceCriteria: []),
                                    acceptanceTests: [:], context: .init(baseBranch: "main", commit: "fixture", fullDiff: "",
                                                                         changedFiles: [], recentChanges: [], uiEvidence: nil),
                                    directory: fixture.root)
        let launches = try await fixture.recordLaunches {
            let result = try await reviewer.review(request)
            #expect(result.passed)
        }
        if command {
            launches.expectAgent("configured reviewer command") { $0.executable == "/bin/sh" }
        } else {
            launches.expectRuntime(binary, switches: kind == .copilot ? ["-p"] : ["-p", "--version"])
        }
    }

    func copilotLessonsLaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try await fixture.makeCommit()
        let storage = try fixture.directory("lessons-storage")
        guard case .repo(let location) = await ReadinessScanner().locate(fixture.root) else {
            Issue.record("Lessons fixture was not recognized as a repository")
            return
        }
        let ledger = try AgentOSCore.Ledger(store: RepositoryStorage.ledgerStore(for: location.identity, in: storage))
        for id in ["1", "2", "3"] {
            let spec = NodeSpec(id: id, kind: .leaf, title: "Lesson \(id)", intent: "", acceptanceCriteria: [])
            try await ledger.append([
                LedgerEvent(node: id, by: .reconciler, kind: .nodeCreated(spec: spec, ticket: "FIX-\(id)")),
                LedgerEvent(node: id, by: .reconciler, kind: .brokenTestReported(
                    .init(testName: "Fixture.flakyTest", reason: "The test did not wait for the fixture."))),
            ])
        }
        let lesson = try #require(LessonFinder.groups(in: await ledger.allRecords().map(\.event)).first)
        let binary = try fixture.script("fake-copilot-lesson", """
            case "$1" in
                --version) printf '%s\\n' '2.1.100' ;;
                -p)
                    printf '%s\\n' '{"\(lesson.key)":{"rule":"Wait for an explicit signal.","placement":"agentsMD"}}' ;;
                *) exit 2 ;;
            esac
            """)
        let report = fixture.root.appending(path: "lessons.md")
        let launches = try await fixture.recordLaunches {
            let run = await LessonsCommand.run(arguments: ["--out", report.path], workingDirectory: fixture.root,
                                               storageRoot: storage, locateCopilot: { binary.path })
            try #require(run.status == 0, "\(run.output)")
            #expect(try String(contentsOf: report, encoding: .utf8).contains("Wait for an explicit signal."))
        }
        launches.expectRuntime(binary, switches: ["--version", "-p"])
    }

    func benchmarkBaselineLaunches(kind: Runtime) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.directory("benchmark source")
        let commit = try await fixture.materializeRepository(at: source)
        let binary = try fixture.script("fake-\(kind.rawValue)", Self.runtimeScript)
        let support = try fixture.directory("benchmark-support")
        let setFile = fixture.root.appending(path: "set.json")
        let destination = fixture.root.appending(path: "benchmark-output")
        let set: [String: Any] = ["name": "Launch policies", "entries": [[
            "repository": source.path, "commit": commit, "category": "small", "budget": 1, "blockedBy": [],
            "ticket": ["title": "Fixture", "description": "Replay baseline", "acceptanceCriteria": ["Run checks"]],
        ]]]
        try JSONSerialization.data(withJSONObject: set).write(to: setFile)
        let environment = BenchmarkEnvironment(applicationSupportDirectory: support,
                                               git: BenchmarkEnvironment.live.git, trackerTransport: OfflineTransport())
        let launches = try await fixture.recordLaunches {
            let result = await BenchmarkRunner.run(
                arguments: ["bench", setFile.path, "--out", destination.path, "--runtime", kind.rawValue],
                workingDirectory: fixture.root, harnessBuild: .init(commit: "fixture", modified: false),
                login: "fixture", environment: environment, locateRuntime: { _ in binary.path },
                makeTeam: { _, _ in nil })
            try #require(result.status == 0, "\(result.output)")
            let report = try JSONDecoder().decode(BenchmarkReport.self, from:
                Data(contentsOf: destination.appending(path: "report.json")))
            let storage = try #require(report.entryRuns.first?.storage)
            let records = try FileLedgerStore(fileURL: storage.appending(path: "ledger.jsonl")).loadAll()
            #expect(records.contains {
                if case .baselineChecked(let baseline) = $0.event.kind { return baseline.passed }
                return false
            },
                    "Replay must pass baseline before stopping at team creation: \(report.entryRuns.first?.reason ?? "")")
        }
        launches.expectChecks(["prepare", "build", "test", "extra"])
        launches.expectHarnessTools(["clone", "checkout", "archive", "tar"])
        launches.expectRuntime(binary, switches: kind == .copilot ? ["--version"] : ["--version", "auth"])
        if kind == .claude {
            launches.expectAgent("Claude Code auth status") {
                $0.executable == binary.path && $0.arguments == ["auth", "status"]
            }
        }
    }

    private struct OfflineTransport: GitHubTransport {
        func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
            Issue.record("Benchmark should not call GitHub")
            throw AgentFailure("Offline fixture")
        }
    }
}

extension GH_302Tests.Fixture {
    func withLaunchLog<T>(_ launches: GH_302Tests.LaunchLog, parent override: [String: String]? = nil,
                          operation: () async throws -> T) async rethrows -> T {
        try await ProcessRunner.$inheritedEnvironment.withValue(override ?? parent) {
            try await ProcessRunner.$observeLaunch.withValue(launches.record) {
                try await operation()
            }
        }
    }

    func recordLaunches(_ operation: () async throws -> Void) async throws -> GH_302Tests.LaunchLog {
        let launches = GH_302Tests.LaunchLog()
        try await withLaunchLog(launches, operation: operation)
        return launches
    }

    func materializeRepository(at directory: URL? = nil) async throws -> String {
        let directory = directory ?? root
        let commit = "4e40378013167384a53d0477772b205eb430d025"
        // One commit containing the four benchmark probes, a Swift manifest and the tracked restore fixture.
        let objects = [
            "e8/88cefa041fd97e67b9ccc1ca3147b2bd132acd": "eJydkEGLwjAQhfenhAHrJVJRhN3eFEW99LQ33UOaTrWYpiVJxaXkv5u0u4LiQXucmff43rxElAmZfX1+NJDUuUghaqBSWDGFEEFYaxUmuQwrlUuTkeFA7/dySNab6XgyWqzW23j0pyZBQG5ylOe7+al9FS//zUCBl0XBZPoitM3aD9m9aSkY1Ma/+x7Zu/qBWx6FUopfx3KWiDS6zg1an4YfkZ80RLsGJCt8+Xgxir3dTOvqF7AD2h8KAln27eJq349h6oCuKZhzjpVhkmN3o5CVIkXlTu0ifBRYewWrwL/0",
            "5b/4943aaaeccf499456f72dde61dd37a90d04678": "eJxLyslPUjA0Z0hKLE7NycxLVUjLrCgpLUrlAgBs4wic",
            "9c/8ab5bde78a73e6bc18b7f8ad5e8211abf72c27": "eJwrKUpNVTC2ZDA0MDAzMVFIzs9Ly0zXyyrOz2N40XHuF4v8zbr0nWcOnjJ037RXWOssAIVgEwQ=",
            "33/db10d87c85200316e190be7136d090d4108784": "eJxLyslPUrA0ZtDXVyguz0wr0S3Jz88p1i1LLSrOzM+zUjDTM+DKzC3ILypRCEhMzk5MT3VJLU4uyiwoAUpz5aSWKBRAhBVsYQo08hJzU60UlNwyK0pKi1KVNLkA0xwiMA==",
            "40/71c121fc7bf16a9b60f3a7ff0680ed9d70a4c0": "eJwrKUpNVTA0NGUwMQACBb3E9NS8kvxihjldW/c+7yp+tkdi+4+1cU2Cq7/rqBsaGJiZmCgEJCZnA5XpFZdnppUwGN8WuFHTqsAs9nDCvkKzCxOuCLS3QBWmZVaUlBal6pVUlDBEezqvWnfmy0zX/KK7z2QvV0244FYBAJpRMqs=",
            "4e/40378013167384a53d0477772b205eb430d025": "eJyVjUEKwkAMRV3PKbIXJNE6Y0HElfdIMwkOdGwZUunxFfUC/tVbvMeXqdbiQMe48aYKHSYS2pNJGowi90NEO3Ayw3hCzX1OyJ1g4MXvU4NbWX1pCmf7wlVXrvOou/J48ljyBRC2+F6Qz5PrP034qeEFeaY2Mg==",
        ]
        func write(_ data: Data, to path: String) throws {
            let file = directory.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        for (path, encoded) in objects {
            try write(try #require(Data(base64Encoded: encoded)), to: ".git/objects/\(path)")
        }
        try write(Data("ref: refs/heads/main\n".utf8), to: ".git/HEAD")
        try write(Data("\(commit)\n".utf8), to: ".git/refs/heads/main")
        let index = "RElSQwAAAAIAAAADAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACBpAAAAAAAAAAAAAAAAOiIzvoEH9l+Z7nMwcoxR7K9EyrNABQuYWdlbnRvcy9jb25maWcuanNvbgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgaQAAAAAAAAAAAAAAAAz2xDYfIUgAxbhkL5xNtCQ1BCHhAANUGFja2FnZS5zd2lmdAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACBpAAAAAAAAAAAAAAAAFtJQ6quzPSZRW9y3eYd03qQ0EZ4AAtmaXh0dXJlLnR4dAAAAAAAAAAdOZRAjY0pZZuiBmCYiLt7d/Mqhw=="
        try write(try #require(Data(base64Encoded: index)), to: ".git/index")
        try await ProcessRunner.$inheritedEnvironment.withValue(parent) {
            for path in [".agentos/config.json", "Package.swift", "fixture.txt"] {
                let result = try await ProcessRunner.run("/usr/bin/git", ["show", "HEAD:\(path)"], in: directory,
                                                         environmentPolicy: .harness)
                try #require(result.status == 0, "\(path): \(result.output)")
                try write(Data(result.output.utf8), to: path)
            }
        }
        return commit
    }
}
