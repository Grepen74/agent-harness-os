import AgentOSCore
import AgentOSTestSupport
import Darwin
import Foundation
import Synchronization
import Testing
@testable import AgentOSAdapters

extension GH_227Tests {
    struct Fixture: Sendable {
        private static let lockedTest = "Tests/Fixture/Acceptance.swift"
        static let waitForRelease = #"""
            : > "$here/ready"
            IFS= read -r line < "$here/release"
            echo 'fixture released'
            """#

        let root: URL
        let release: FileHandle
        var executable: URL { root.appending(path: "copilot") }
        var worktree: URL { root.appending(path: "working directory") }
        var home: URL { root.appending(path: "personal Copilot home") }
        var storage: URL { root.appending(path: "harness storage") }
        var log: URL { storage.appending(path: "live.log") }
        private var extraDirectories: [URL] { ["reference notes", "design notes"].map { root.appending(path: $0) } }

        init(script: String = "echo 'finished'", versionScript: String = "echo 'GitHub Copilot CLI 1.42.7'") throws {
            let scratch = ProcessInfo.processInfo.environment["GH_227_SCRATCH"].map { URL(filePath: $0) }
            let root = (scratch ?? FileManager.default.temporaryDirectory).resolvingSymlinksInPath()
                .appending(path: "GH-227-\(UUID().uuidString)")
            let fifo = root.appending(path: "release").path
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            guard mkfifo(fifo, 0o600) == 0 else { throw POSIXError(.EIO) }
            let descriptor = open(fifo, O_RDWR | O_CLOEXEC)
            guard descriptor >= 0 else { throw POSIXError(.EIO) }
            self.root = root
            release = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            for directory in [worktree, storage, home.appending(path: "hooks")] + extraDirectories {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try Data(#"{"model":"personal-model"}"#.utf8).write(to: home.appending(path: "settings.json"))
            try Data(#"{"version":1,"hooks":{}}"#.utf8).write(to: home.appending(path: "hooks/personal.json"))
            try Data("fixture project instructions\n".utf8).write(to: worktree.appending(path: "README.md"))
            let program = #"""
                #!/bin/sh
                set -eu
                here=$(/usr/bin/dirname "$0")
                if [ "${1:-}" = --version ]; then
                  : > "$here/version-queried"
                  \#(versionScript)
                  exit 0
                fi
                printf '%s\0' "$@" > "$here/arguments"
                /bin/pwd -P > "$here/cwd"
                model=default
                effort=default
                while [ "$#" -gt 0 ]; do
                  case "$1" in
                    --model) model="$2"; shift ;;
                    --reasoning-effort) effort="$2"; shift ;;
                    -p|-C|--add-dir|--deny-tool|--plugin-dir) shift ;;
                  esac
                  shift
                done
                printf '%s/%s\n' "$model" "$effort" >> "$here/attempts"
                \#(script)

                """#
            try Data(program.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func remove() {
            do { try FileManager.default.removeItem(at: root) }
            catch { Issue.record("Could not remove Copilot fixture: \(error)") }
        }

        func request(prompt: String = "Run the fixture", model: String? = nil, fallbackModels: [String?] = [],
                     effort: ReasoningEffort? = nil, fallbackEfforts: [ReasoningEffort?] = [], silent: Bool = true,
                     testsLocked: Bool = true, timeout: Duration = HangGuard.timeout) -> AgentRuntimeRequest {
            let scope = AgentWriteScope(directory: worktree, predictedPaths: ["Tests/Fixture/"],
                                        testArea: "Tests/", testFolder: "Tests/Fixture",
                                        recordedTestFiles: [Self.lockedTest], testsLocked: testsLocked,
                                        extraReadableDirectories: extraDirectories, protectedPaths: [".env"])
            return AgentRuntimeRequest(
                prompt: prompt, workingDirectory: worktree, extraReadableDirectories: extraDirectories, model: model,
                fallbackModels: fallbackModels, effort: effort, fallbackEfforts: fallbackEfforts,
                deniedTools: ["network installs", "git push"], protectedPaths: [".env"],
                guardRules: AgentRuntimeGuardRules(mode: .enforce, role: .implementer, scope: scope),
                timeout: timeout, log: log, silent: silent)
        }

        func guardConfiguration() throws -> CopilotGuardConfiguration {
            let configuration = try #require(CopilotGuardConfiguration.forHarness(mode: .enforce, storage: storage))
            try #require(FileManager.default.isExecutableFile(atPath: configuration.command.path),
                         "The SwiftPM-built agentos guard helper must be available")
            return configuration
        }

        func runtime(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) throws -> AgentOSAdapters.CopilotRuntime {
            AgentOSAdapters.CopilotRuntime(
                executable: executable.path, environment: ["COPILOT_HOME": home.path, "HOME": home.path],
                guardStorage: storage, guardCommand: try guardConfiguration().command, now: now)
        }

        func runLegacyCLI(_ cli: CopilotCLI) async throws -> String {
            let spec = NodeSpec(id: "wn-guard-fixture", kind: .leaf, title: "Guard fixture", intent: "Test a guarded launch",
                                acceptanceCriteria: ["Guard tool calls"], touches: ["Tests/Fixture/"])
            let task = AgentTask(spec: spec, run: "guard-fixture", directory: worktree, testFolder: "Tests/Fixture",
                                 scratchDirectory: storage, log: log, testArea: "Tests/",
                                 recordedTestFiles: [Self.lockedTest], acceptanceTestsLocked: true)
            return try await cli.run("fixture probe", in: worktree, log: log,
                                     guardContext: .init(role: .implementer, task: task))
        }

        func text(_ file: String) throws -> String {
            let path = root.appending(path: file)
            try #require(FileManager.default.fileExists(atPath: path.path), "The fake Copilot did not record \(file)")
            return try String(contentsOf: path, encoding: .utf8)
        }

        func arguments() throws -> [String] {
            Array(try text("arguments").components(separatedBy: "\0").dropLast())
        }

        func attempts() throws -> [String] { try text("attempts").split(whereSeparator: \.isNewline).map(String.init) }

        static func values(for flag: String, in argv: [String]) -> [String] {
            zip(argv, argv.dropFirst()).compactMap { $0 == flag ? $1 : nil }
        }

        func contents(of directory: URL) throws -> [String: Data] {
            try FileManager.default.subpathsOfDirectory(atPath: directory.path).reduce(into: [:]) { snapshot, path in
                let file = directory.appending(path: path)
                if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    snapshot[path] = try Data(contentsOf: file)
                }
            }
        }

        func observe<Inspection, Output: Sendable>(
            _ launch: @escaping @Sendable () async throws -> Output, inspect: () async throws -> Inspection
        ) async throws -> (Inspection, Output) {
            let ready = root.appending(path: "ready")
            if FileManager.default.fileExists(atPath: ready.path) { try FileManager.default.removeItem(at: ready) }
            let finished = Mutex(false)
            let agent = Task {
                defer { finished.withLock { $0 = true } }
                return try await launch()
            }
            do {
                try await eventually("Copilot launched and recorded its arguments") {
                    FileManager.default.fileExists(atPath: ready.path) || finished.withLock { $0 }
                }
                try #require(FileManager.default.fileExists(atPath: ready.path), "Copilot completed without starting the fixture")
                let inspected = try await inspect()
                try release.write(contentsOf: Data("finish\n".utf8))
                return (inspected, try await agent.value)
            } catch {
                agent.cancel()
                _ = await agent.result
                throw error
            }
        }

        struct Hook {
            let plugin: URL
            let arguments: [String]
        }

        struct Reply: Decodable {
            let permissionDecision: String?
            let permissionDecisionReason: String?
        }

        func hook() throws -> Hook {
            let pluginPath = try #require(try Self.values(for: "--plugin-dir", in: arguments()).first,
                                          "Copilot did not receive a per-run hook plugin")
            let plugin = URL(filePath: pluginPath)
            let config = plugin.appending(path: "hooks/hooks.json")
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any]
            let stages = json?["hooks"] as? [String: [[String: String]]]
            let command = try #require(stages?["preToolUse"]?.first?["bash"])
            let regex = try NSRegularExpression(pattern: #"'([^']*)'|"([^"]*)"|([^\s'"]+)"#)
            let args = regex.matches(in: command, range: NSRange(command.startIndex..., in: command)).compactMap { match in
                (1...3).compactMap { Range(match.range(at: $0), in: command).map { String(command[$0]) } }.first
            }
            try #require(args.count == 6)
            #expect(Array(args[1...4]) == ["guard", "--tool", "copilot", "--run"])
            let prefix = storage.resolvingSymlinksInPath().path + "/"
            #expect(plugin.resolvingSymlinksInPath().path.hasPrefix(prefix))
            #expect(URL(filePath: args[5]).resolvingSymlinksInPath().path.hasPrefix(prefix))
            return Hook(plugin: plugin, arguments: args)
        }

        func invoke(_ hook: Hook) async throws -> Reply {
            try #require(hook.arguments.first == (try guardConfiguration()).command.path)
            let input = root.appending(path: "guard-input.json")
            let payload: [String: Any] = ["sessionId": "fixture", "timestamp": 1, "cwd": worktree.path,
                                          "toolName": "edit", "toolArgs": ["path": Self.lockedTest]]
            try JSONSerialization.data(withJSONObject: payload).write(to: input)
            // Pass validated argv without evaluating generated shell source.
            let output = try await ProcessRunner.run("/bin/sh",
                ["-c", #"exec "$@" < "$GUARD_FIXTURE_STDIN""#, "guard-fixture"] + hook.arguments,
                in: worktree, timeout: HangGuard.timeout, log: root.appending(path: "guard-output.log"),
                environmentPolicy: .harness,
                environment: ["GUARD_FIXTURE_STDIN": input.path])
            try #require(output.status == 0, "\(output.output)")
            return try JSONDecoder().decode(Reply.self, from: Data(output.output.utf8))
        }
    }
}
