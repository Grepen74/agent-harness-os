import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

extension GH_175Tests {
    struct GH175Entry: Encodable, Sendable {
        let id: String
        let repository: String
        let commit: String
        let ticket: TicketData
        let category = "small"
        let budget: Double
        let blockedBy: [String]

        struct TicketData: Encodable, Sendable {
            let title: String
            let description: String
            let acceptanceCriteria: [String]
        }
    }

    final class GH175Fixture: Sendable {
        static let login = "benchmark-starter"
        static let build = HarnessBuild(commit: String(repeating: "a", count: 40), modified: false)
        let root: URL
        let source: URL
        let output: URL
        let personalStorage: URL
        let pinned: String
        let latest: String
        let failingBaseline: String
        let blockedCommit: String
        let agents: GH175Agents
        let environmentSpy: GH175EnvironmentSpy

        init(remoteTracker: Bool = false) async throws {
            let parent =
                ProcessInfo.processInfo.environment["GH175_TEST_SCRATCH"]
                .map { URL(filePath: $0, directoryHint: .isDirectory) }
                ?? FileManager.default.temporaryDirectory
            root = parent.appending(path: "GH175-\(UUID().uuidString)")
            source = root.appending(path: "source")
            output = root.appending(path: "output")
            personalStorage = root.appending(path: "personal-application-support")
            agents = GH175Agents(output: output)
            environmentSpy = GH175EnvironmentSpy(source: source)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: personalStorage, withIntermediateDirectories: true)
            try Self.write(Self.package, to: source.appending(path: "Package.swift"))
            try Self.write(
                "public let value = 0\n", to: source.appending(path: "Sources/Sample/Value.swift"))
            try Self.write(
                "import Testing\n@Test func existingTest() { #expect(true) }\n",
                to: source.appending(path: "Tests/SampleTests/ExistingTests.swift"))
            try Self.write("# Sample\n", to: source.appending(path: "README.md"))
            try Self.write("Use the configured checks.\n", to: source.appending(path: "AGENTS.md"))
            try Self.write(".build/\n", to: source.appending(path: ".gitignore"))
            let config = Self.config(remoteTracker: remoteTracker)
            try Self.write(config, to: source.appending(path: ".agentos/config.json"))
            try Self.write("pinned\n", to: source.appending(path: "version.txt"))
            try await Self.git(["init", "-q", "-b", "main"], in: source)
            try await Self.git(["config", "user.name", "Benchmark fixture"], in: source)
            try await Self.git(["config", "user.email", "benchmark@example.invalid"], in: source)
            pinned = try await Self.commit("pinned", in: source)
            try Self.write("baseline fails\n", to: source.appending(path: "baseline-fails"))
            failingBaseline = try await Self.commit("failing baseline", in: source)
            try FileManager.default.removeItem(at: source.appending(path: "baseline-fails"))
            var blockedConfig = try #require(
                JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any])
            blockedConfig.removeValue(forKey: "leafTests")
            try JSONSerialization.data(withJSONObject: blockedConfig).write(
                to: source.appending(path: ".agentos/config.json"))
            blockedCommit = try await Self.commit("missing acceptance-test location", in: source)
            try Self.write(config, to: source.appending(path: ".agentos/config.json"))
            try Self.write("latest\n", to: source.appending(path: "version.txt"))
            latest = try await Self.commit("newer main", in: source)
            // A dirty checkout must not influence the pinned baseline or be copied into a replay.
            try Self.write("personal uncommitted file\n", to: source.appending(path: "personal.txt"))
            try Self.write("dirty checkout\n", to: source.appending(path: "version.txt"))
            #expect(try await Self.git(["show", "\(pinned):version.txt"], in: source) == "pinned")
            #expect(try await Self.git(["show", "main:version.txt"], in: source) == "latest")
        }

        func entry(
            _ id: String, commit: String? = nil, repository: String? = nil,
            budget: Double = 100, blockedBy: [String] = []
        ) -> GH175Entry {
            GH175Entry(
                id: id, repository: repository ?? source.path, commit: commit ?? pinned,
                ticket: .init(
                    title: id, description: "Replay \(id)",
                    acceptanceCriteria: ["The value is updated"]),
                budget: budget, blockedBy: blockedBy)
        }

        func replay(
            _ entries: [GH175Entry], runs: Int = 1, publishing: Bool = false,
            humanReview: Bool = false
        ) async throws -> BenchmarkReport {
            struct SetFile: Encodable {
                let name: String
                let entries: [GH175Entry]
            }
            let file = root.appending(path: "set.json")
            try JSONEncoder().encode(SetFile(name: "GH-175 replay", entries: entries)).write(to: file)
            var settings = HarnessSettings()
            settings.pullRequests = publishing
            settings.review.level = humanReview ? .agentAndHuman : .none
            let spy = environmentSpy
            let runner = BenchmarkRunner(
                team: agents.team, harness: settings, harnessBuild: Self.build, login: Self.login,
                environment: BenchmarkEnvironment(
                    applicationSupportDirectory: personalStorage,
                    git: { arguments, directory in try await spy.git(arguments, in: directory) },
                    trackerTransport: spy))
            return try await withHangGuard("GH-175 unattended replay") {
                try await runner.run(arguments: [
                    file.path, "--out", self.output.path, "--variant", "relay", "--runs", String(runs),
                ])
            }
        }

        func sourceSnapshot() async throws -> [String] {
            [
                try await Self.git(["for-each-ref", "--format=%(refname) %(objectname)"], in: source),
                try await Self.git(["symbolic-ref", "HEAD"], in: source),
                try await Self.git(["--no-optional-locks", "status", "--porcelain=v1"], in: source),
                try await Self.git(["diff", "--binary", "HEAD"], in: source),
                try String(contentsOf: source.appending(path: "personal.txt"), encoding: .utf8),
            ]
        }

        func cleanUp() {
            do { try FixtureFolder.remove(root) } catch {
                Issue.record("Could not remove GH-175 fixture: \(error)")
            }
        }

        @discardableResult
        static func git(_ arguments: [String], in directory: URL) async throws -> String {
            let result = try await ProcessRunner.run("/usr/bin/git", arguments, in: directory, environmentPolicy: .harness)
            guard result.status == 0 else {
                throw AgentFailure("git \(arguments) exited with status \(result.status): \(result.output)")
            }
            return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private static func commit(_ message: String, in directory: URL) async throws -> String {
            try await git(["add", "."], in: directory)
            try await git(["commit", "-q", "-m", message], in: directory)
            return try await git(["rev-parse", "HEAD"], in: directory)
        }

        static func write(_ text: String, to file: URL) throws {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }

        private static let package = """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Sample", targets: [
                .target(name: "Sample"),
                .testTarget(name: "SampleTests", dependencies: ["Sample"])
            ])
            """

        private static func config(remoteTracker: Bool) -> String {
            """
            {
              "test": {
                "command": "if test -f baseline-fails; then printf 'baseline fails'; exit 1; fi; printf 'Test run with 1 test passed.\\\\n'",
                "only": "--filter {suiteRegex}"
              },
              "leafTests": { "target": "SampleTests", "folder": "Tests/SampleTests" },
              "components": ["Sources/Sample"],
              "tracker": { "type": "\(remoteTracker ? "github-issues" : "local")", "repo": "benchmark/isolated" },
              "pullRequests": \(remoteTracker ? "true" : "false")
            }
            """
        }
    }

    actor GH175EnvironmentSpy: GitHubTransport {
        let source: URL
        private(set) var sourceCommands: [[String]] = []
        private(set) var forbiddenGit: [[String]] = []
        private(set) var remoteRequests = 0

        init(source: URL) { self.source = source }

        func git(_ arguments: [String], in directory: URL) async throws -> String {
            if directory.standardizedFileURL == source.standardizedFileURL
                || arguments.contains(source.path)
            {
                sourceCommands.append(arguments)
            }
            if arguments.contains(where: { ["push", "fetch", "pull", "ls-remote"].contains($0) }) {
                forbiddenGit.append(arguments)
                throw AgentFailure("Benchmark attempted a forbidden remote git operation")
            }
            return try await GH175Fixture.git(arguments, in: directory)
        }

        func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
            remoteRequests += 1
            throw AgentFailure("Benchmark must not contact a remote tracker")
        }
    }

    actor GH175Agents: Decomposer, TestAuthor, AgentOSCore.Implementer, Reviewer {
        struct EntryStart: Sendable {
            let title: String
            let previouslyProvenTitles: Set<String>
        }
        let output: URL
        private var questionTitles: Set<String> = []
        private var authorCredits: [String: Double] = [:]
        private(set) var entryStarts: [EntryStart] = []
        private(set) var overlappingEntries: [String] = []

        init(output: URL) { self.output = output }

        nonisolated var team: AgentTeam {
            var result = AgentTeam(
                name: "GH-175 fake agents", decomposer: self, testAuthor: self, implementer: self)
            result.reviewer = self
            result.runSettings = { _ in AgentRunSettings(model: "fixture-model", effort: "low") }
            return result
        }

        func askQuestion(for title: String) { questionTitles.insert(title) }
        func charge(_ credits: Double, whenAuthoring title: String) { authorCredits[title] = credits }

        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            var proven: Set<String> = []
            for file in Self.ledgerFiles(in: output) {
                let currentStorage = request.log?.deletingLastPathComponent().deletingLastPathComponent()
                if file.deletingLastPathComponent().standardizedFileURL
                    == currentStorage?.standardizedFileURL
                {
                    continue
                }
                let ledger = try Ledger(store: FileLedgerStore(fileURL: file))
                let records = await ledger.allRecords()
                let state = await ledger.workingState()
                proven.formUnion(state.nodes.values.filter { $0.phase == .proven }.map(\.spec.title))
                let starts = Set(
                    records.compactMap { record -> RunID? in
                        if case .runStarted(let id, _) = record.event.kind { return id }
                        return nil
                    })
                let ends = Set(
                    records.compactMap { record -> RunID? in
                        if case .runFinished(let id, _) = record.event.kind { return id }
                        return nil
                    })
                if !starts.isSubset(of: ends) { overlappingEntries.append(request.spec.title) }
                if state.nodes.values.contains(where: { $0.spec.parent == nil && $0.phase != .proven }) {
                    overlappingEntries.append(request.spec.title)
                }
            }
            entryStarts.append(EntryStart(title: request.spec.title, previouslyProvenTitles: proven))
            AgentRunRecording.current?.record(credits: 0)
            return Breakdown(children: [])
        }

        private static func ledgerFiles(in output: URL) -> [URL] {
            guard let walker = FileManager.default.enumerator(at: output, includingPropertiesForKeys: nil)
            else {
                return []
            }
            return walker.compactMap { $0 as? URL }.filter { $0.lastPathComponent == "ledger.jsonl" }
        }

        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            AgentRunRecording.current?.record(credits: authorCredits[task.spec.title] ?? 0)
            if questionTitles.contains(task.spec.title) {
                return AgentReport(questions: [
                    AgentQuestion(question: "Which behavior should this leaf use?")
                ])
            }
            let source = """
                import Testing
                @Suite struct \(task.spec.testTarget) {
                    @Test func theValueIsUpdated() { #expect(true) }
                }
                """
            try GH175Fixture.write(
                source, to: task.directory.appending(path: task.testFolder + "/Acceptance.swift"))
            return AgentReport()
        }

        func implement(_ task: AgentTask) async throws -> AgentReport {
            AgentRunRecording.current?.record(credits: 0)
            try GH175Fixture.write(
                "public let value = 1\n",
                to: task.directory.appending(path: "Sources/Sample/Value.swift"))
            return AgentReport()
        }

        func review(_ request: ReviewRequest) async throws -> ReviewResult {
            AgentRunRecording.current?.record(credits: 0)
            return ReviewResult(passed: true, findings: [])
        }
    }
}
