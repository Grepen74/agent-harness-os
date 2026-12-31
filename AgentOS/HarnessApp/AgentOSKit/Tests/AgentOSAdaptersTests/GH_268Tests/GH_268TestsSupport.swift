import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

extension GH_268Tests {
    struct Fixture: Sendable {
        struct Entry: Sendable {
            let id: String
            let title: String
        }

        static let build = HarnessBuild(commit: String(repeating: "a", count: 40), modified: false)
        static let entries = [
            Entry(id: "search", title: "Find a saved note"),
            Entry(id: "rename", title: "Rename a saved note"),
        ]
        static let uncloneable = Entry(id: "labels", title: "Label a saved note")

        let root: URL
        var source: URL { root.appending(path: "source") }
        var output: URL { root.appending(path: "output") }
        var arguments: [String] { ["bench", "set.json", "--out", "output"] }

        init() throws {
            let parent = ProcessInfo.processInfo.environment["GH268_TEST_SCRATCH"]
                .map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
            root = parent.appending(path: "GH268-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        }

        func createSource() async throws -> String {
            try write("""
                // swift-tools-version: 6.0
                import PackageDescription
                let package = Package(name: "Notes", targets: [
                    .target(name: "Notes"), .testTarget(name: "NotesTests", dependencies: ["Notes"])
                ])
                """, to: source.appending(path: "Package.swift"))
            try write("public let notes: [String] = []\n", to: source.appending(path: "Sources/Notes/Notes.swift"))
            try write("import Notes\nimport Testing\n@Test func startsWithNoSavedNotes() { #expect(notes.isEmpty) }\n",
                      to: source.appending(path: "Tests/NotesTests/NotesTests.swift"))
            try write(#"""
                {
                  "test": { "command": "printf 'Test run with 1 test passed.\\n'", "only": "--filter {suiteRegex}" },
                  "leafTests": { "target": "NotesTests", "folder": "Tests/NotesTests" },
                  "components": ["Sources/Notes"]
                }
                """#, to: source.appending(path: ".agentos/config.json"))
            _ = try await Self.git(["init", "-q", "-b", "main"], in: source)
            _ = try await Self.git(["add", "."], in: source)
            _ = try await Self.git([
                "-c", "user.name=Benchmark Fixture", "-c", "user.email=bench@example.invalid",
                "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "Notes fixture",
            ], in: source)
            return try await Self.git(["rev-parse", "HEAD"], in: source)
        }

        func writeSet(commit: String = String(repeating: "b", count: 40), includeUncloneableEntry: Bool = false) throws {
            let entries = Self.entries + (includeUncloneableEntry ? [Self.uncloneable] : [])
            let rows: [[String: Any]] = entries.map { entry in
                [
                    "id": entry.id,
                    "repository": entry.id == Self.uncloneable.id ? root.appending(path: "missing-source").path : source.path,
                    "commit": commit,
                    "category": "small",
                    "budget": 100,
                    "ticket": [
                        "title": entry.title, "description": "Replay this ticket against Notes.",
                        "acceptanceCriteria": ["Show the updated notes."],
                    ],
                ]
            }
            try JSONSerialization.data(withJSONObject: ["name": "Notes benchmark", "entries": rows])
                .write(to: root.appending(path: "set.json"))
        }

        func runtimeExecutables() throws -> [String: String] {
            var paths: [String: String] = [:]
            for runtime in Selection.allCases {
                let url = root.appending(path: "bin/\(runtime == .copilot ? "copilot" : "claude")")
                try write("""
                    #!/bin/sh
                    case "$*" in
                      --version) printf '%s\\n' '\(runtime.version)' ;;
                      'auth status'*) printf '%s\\n' '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty"}' ;;
                      *) exit 1 ;;
                    esac
                    """, to: url)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
                paths[runtime.rawValue] = url.path
            }
            return paths
        }

        var environment: BenchmarkEnvironment {
            BenchmarkEnvironment(
                applicationSupportDirectory: root.appending(path: "unused-personal-storage"),
                git: { args, directory in try await Self.git(args, in: directory) }, trackerTransport: OfflineTracker())
        }

        var environmentThatMustNotStart: BenchmarkEnvironment {
            BenchmarkEnvironment(
                applicationSupportDirectory: root.appending(path: "unused-personal-storage"),
                git: { args, _ in
                    Issue.record("Benchmark entered replay: \(args)")
                    throw AgentFailure("Replay should not start without the selected runtime")
                }, trackerTransport: OfflineTracker())
        }

        func readReport() throws -> BenchmarkReport {
            try JSONDecoder().decode(BenchmarkReport.self, from: Data(contentsOf: output.appending(path: "report.json")))
        }

        func readMarkdown() throws -> String {
            try String(contentsOf: output.appending(path: "report.md"), encoding: .utf8)
        }

        func remove() {
            do { try FixtureFolder.remove(root) }
            catch { Issue.record("Could not clean up the private benchmark fixture: \(error)") }
        }

        private func write(_ string: String, to url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try string.write(to: url, atomically: true, encoding: .utf8)
        }

        private static func git(_ args: [String], in directory: URL) async throws -> String {
            let result = try await ProcessRunner.run("/usr/bin/git", args, in: directory,
                                                    timeout: .seconds(30), environmentPolicy: .harness, environment: ["GIT_ALLOW_PROTOCOL": "file"])
            guard result.status == 0 else {
                throw AgentFailure("Fixture git \(args) failed: \(result.output)")
            }
            return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    actor RecordingRuntime: AgentRuntime {
        let selection: Selection
        private(set) var requests: [AgentRuntimeRequest] = []

        init(_ selection: Selection) { self.selection = selection }

        nonisolated var name: String { selection.rawValue }
        nonisolated func version(in directory: URL) -> String? { selection.version }

        nonisolated var team: AgentTeam {
            let configuration = AgentRuntimeConfiguration(
                model: nil, effort: nil, fallbackModels: [], fallbackEfforts: [],
                extraReadableDirectories: [], deniedTools: [], protectedPaths: [], guardMode: .off,
                timeout: .seconds(30))
            var team = AgentTeam(
                name: name, decomposer: RuntimeDecomposer(runtime: self, configuration: configuration),
                testAuthor: RuntimeTestAuthor(runtime: self, configuration: configuration),
                implementer: RuntimeImplementer(runtime: self, configuration: configuration))
            team.runtime = self
            return team
        }

        func run(_ request: AgentRuntimeRequest) async -> AgentRuntimeResult {
            requests.append(request)
            return AgentRuntimeResult(
                outcome: .finished, output: #"{"questions":["What should happen to notes without a title?"]}"#,
                usage: RunUsage(costs: [selection.unit: selection.cost],
                                inputTokens: selection == .claudeCode ? 40 : nil,
                                outputTokens: selection == .claudeCode ? 12 : nil),
                model: nil, effort: nil, runtimeName: name, runtimeVersion: selection.version)
        }
    }
}

private struct OfflineTracker: GitHubTransport {
    func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
        Issue.record("Benchmark attempted a remote tracker request: \(method) \(path)")
        throw AgentFailure("The benchmark fixture is offline")
    }
}
