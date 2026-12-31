import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Darwin
import Foundation
import Testing

extension GH_265Tests {
    enum Tool: String, CaseIterable, Sendable {
        case bash = "Bash", write = "Write", edit = "Edit", multiEdit = "MultiEdit"
        case notebookEdit = "NotebookEdit", read = "Read"

        var path: String {
            self == .notebookEdit ? "Tests/Acceptance/Example.ipynb" : "Tests/Acceptance/Example.swift"
        }

        func neutral(path: String) -> AgentToolCall {
            switch self {
            case .bash: AgentToolCall(kind: .shell, command: "git push")
            case .read: AgentToolCall(kind: .read, paths: [path])
            default: AgentToolCall(kind: .write, paths: [path])
            }
        }

        func claudeInput(in directory: URL, path: String) throws -> Data {
            let fields: [String: Any] = switch self {
            case .bash: ["command": "git push"]
            case .write: ["file_path": path, "content": "fixture"]
            case .edit: ["file_path": path, "old_string": "before", "new_string": "after"]
            case .multiEdit: ["file_path": path, "edits": [["old_string": "before", "new_string": "after"]]]
            case .notebookEdit: ["notebook_path": path, "new_source": "fixture", "edit_mode": "insert", "cell_type": "code"]
            case .read: ["file_path": path]
            }
            return try JSONSerialization.data(withJSONObject: [
                "session_id": "fixture-session", "cwd": directory.path, "permission_mode": "default",
                "hook_event_name": "PreToolUse", "tool_name": rawValue, "tool_input": fields,
            ])
        }
    }

    enum Sample: CaseIterable, Sendable {
        case lockedWrite, lockedEdit, lockedMultiEdit, lockedNotebookEdit, lockedRead
        case predictedWrite, unpredictedWrite, deniedShell

        var tool: Tool {
            switch self {
            case .lockedEdit: .edit
            case .lockedMultiEdit: .multiEdit
            case .lockedNotebookEdit: .notebookEdit
            case .lockedRead: .read
            case .deniedShell: .bash
            default: .write
            }
        }

        var path: String {
            switch self {
            case .predictedWrite: "Sources/Planned.swift"
            case .unpredictedWrite: "Sources/Unplanned.swift"
            default: tool.path
            }
        }

        var decision: AgentGuardDecision {
            switch self {
            case .predictedWrite, .lockedRead: .allow
            case .unpredictedWrite: .warn
            default: .deny
            }
        }

        func claudeInput(in directory: URL) throws -> Data {
            try tool.claudeInput(in: directory, path: path)
        }

        func copilotInput(in directory: URL) throws -> Data {
            let name: String
            let fields: [String: String]
            switch tool {
            case .bash: (name, fields) = ("bash", ["command": "git push"])
            case .read: (name, fields) = ("view", ["path": path])
            default: (name, fields) = ("edit", ["path": path, "old_str": "before", "new_str": "after"])
            }
            let args = try JSONSerialization.data(withJSONObject: fields)
            return try JSONSerialization.data(withJSONObject: [
                "sessionId": "fixture-session", "timestamp": 1, "cwd": directory.path,
                "toolName": name, "toolArgs": String(decoding: args, as: UTF8.self),
            ])
        }
    }

    struct ClaudeReply: Decodable {
        struct Output: Decodable {
            let hookEventName: String
            let permissionDecision: String?
            let permissionDecisionReason: String?
        }
        let output: Output?
        let continues: Bool?
        let decision: String?

        private enum CodingKeys: String, CodingKey {
            case output = "hookSpecificOutput", continues = "continue", decision
        }

        init(_ bytes: Data) throws { self = try JSONDecoder().decode(Self.self, from: bytes) }
    }

    struct CopilotReply: Decodable {
        let permissionDecision: String?
        let permissionDecisionReason: String?

        init(_ bytes: Data) throws { self = try JSONDecoder().decode(Self.self, from: bytes) }
    }

    struct Settings: Decodable {
        struct Matcher: Decodable {
            struct Hook: Decodable {
                let type: String
                let command: String?
            }
            let matcher: String?
            let hooks: [Hook]

            func matches(_ tool: Tool) -> Bool {
                guard let matcher, !matcher.isEmpty, matcher != "*" else { return true }
                return tool.rawValue.range(of: matcher, options: .regularExpression) != nil
            }
        }
        let hooks: [String: [Matcher]]
    }

    struct GuardHook {
        let settings: URL
        let command: URL
        let manifest: URL

        func readManifest() throws -> AgentGuardRun {
            try JSONDecoder().decode(AgentGuardRun.self, from: Data(contentsOf: manifest))
        }
    }

    struct Launch: Sendable {
        let arguments: [String]
        let home: String

        var settingsValues: [String] {
            arguments.indices.compactMap { index in
                let argument = arguments[index]
                if argument.hasPrefix("--settings=") { return String(argument.dropFirst("--settings=".count)) }
                guard argument == "--settings" else { return nil }
                return index + 1 < arguments.count ? arguments[index + 1] : ""
            }
        }
    }

    struct Probe: Sendable {
        let directory: URL
        let executable: URL
        private let release: FileHandle

        init(in root: URL, version: String = "2.1.50") throws {
            directory = root.appending(path: "probe-\(UUID().uuidString)")
            executable = directory.appending(path: "claude")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let fifo = directory.appending(path: "release").path
            guard mkfifo(fifo, 0o600) == 0 else { throw POSIXError(.EIO) }
            let descriptor = open(fifo, O_RDWR | O_CLOEXEC)
            guard descriptor >= 0 else { throw POSIXError(.EIO) }
            release = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            let script = #"""
                #!/bin/sh
                set -eu
                if [ "${1:-}" = --version ]; then
                    printf '%s\n' '\#(version) (Claude Code)'
                    exit 0
                fi
                here=$(/usr/bin/dirname "$0")
                printf '%s\0' "$@" > "$here/arguments"
                printf '%s' "$HOME" > "$here/home"
                : > "$here/ready"
                IFS= read -r line < "$here/release"
                printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"Fixture implementation","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1}}'
                """#
            try Data((script + "\n").utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func observe<Result: Sendable, Observation>(
            _ launch: @escaping @Sendable () async throws -> Result,
            inspect: (Launch) async throws -> Observation
        ) async throws -> (Result, Observation) {
            let finished = TestGate()
            let task = Task {
                defer { finished.open() }
                return try await launch()
            }
            defer { task.cancel() }
            let ready = directory.appending(path: "ready")
            var released = false
            do {
                try await eventually("The scripted Claude launch recorded its arguments") {
                    finished.isOpen || FileManager.default.fileExists(atPath: ready.path)
                }
                try #require(FileManager.default.fileExists(atPath: ready.path), "The run returned without launching Claude.")
                let bytes = try Data(contentsOf: directory.appending(path: "arguments"))
                let arguments = String(decoding: bytes, as: UTF8.self).components(separatedBy: "\0").dropLast()
                let home = try String(contentsOf: directory.appending(path: "home"), encoding: .utf8)
                let observation = try await inspect(Launch(arguments: Array(arguments), home: home))
                try release.write(contentsOf: Data("finish\n".utf8))
                released = true
                let result = try await withHangGuard("The scripted Claude run finishes after release") { try await task.value }
                return (result, observation)
            } catch {
                if !released && !finished.isOpen {
                    do {
                        try release.write(contentsOf: Data("finish\n".utf8))
                        _ = try await withHangGuard("The scripted process releases its fixture") { await task.result }
                    } catch {
                        Issue.record("Could not release the scripted Claude process: \(error)")
                    }
                }
                throw error
            }
        }
    }

    struct Fixture: Sendable {
        let root: URL
        var home: URL { root.appending(path: "isolated home") }
        var worktree: URL { root.appending(path: "worktree") }
        var storage: URL { root.appending(path: "harness guard storage") }
        var artifacts: URL { root.appending(path: "artifacts") }
        var environment: [String: String] {
            ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "CLAUDE_CONFIG_DIR": home.appending(path: ".claude").path]
        }
        var scope: AgentWriteScope {
            AgentWriteScope(directory: worktree, predictedPaths: [Sample.predictedWrite.path],
                            testArea: "Tests/", testFolder: "Tests/Acceptance",
                            recordedTestFiles: [Tool.write.path, Tool.notebookEdit.path], testsLocked: true)
        }

        init() throws {
            let scratch = ProcessInfo.processInfo.environment["AGENTOS_GH265_SCRATCH"].map { URL(filePath: $0) }
                ?? FileManager.default.temporaryDirectory
            root = scratch.resolvingSymlinksInPath().appending(path: "GH-265 \(UUID().uuidString)")
            for directory in [home, worktree, storage] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        }

        func remove() {
            do { try FileManager.default.removeItem(at: root) }
            catch { Issue.record("Could not clean up the Claude guard fixture: \(error)") }
        }

        func runtime(executable: URL) throws -> some AgentRuntime {
            AgentOSAdapters.ClaudeCodeRuntime(executable: executable.path, environment: environment,
                guardStorage: storage, guardCommand: try guardCommand(), now: { .now })
        }

        func guardCommand() throws -> URL {
            let configuration = try #require(CopilotGuardConfiguration.forHarness(mode: .enforce, storage: storage))
            try #require(FileManager.default.isExecutableFile(atPath: configuration.command.path),
                         "SwiftPM must build the agentos helper beside the test bundle.")
            return configuration.command
        }

        func request(id: RunID, mode: AgentGuardMode) -> AgentRuntimeRequest {
            AgentRuntimeRequest(prompt: "Fixture implementation", workingDirectory: worktree,
                extraReadableDirectories: [], model: nil, fallbackModels: [], effort: nil, fallbackEfforts: [],
                deniedTools: [], protectedPaths: [], guardRules: .init(mode: mode, role: .implementer, scope: scope),
                timeout: HangGuard.timeout, log: root.appending(path: "\(id).log"), silent: false, runID: id)
        }

        func manifest(id: RunID, mode: AgentGuardMode) -> AgentGuardRun {
            AgentGuardRun(id: id, role: .implementer, mode: mode, scope: scope,
                          liveLog: root.appending(path: "\(id).log"), hitRecord: storage.appending(path: "\(id).jsonl"))
        }

        func guardHook(from launch: Launch, for tool: Tool = .write) throws -> GuardHook {
            let values = launch.settingsValues
            try #require(values.count == 1, "Claude must receive one run-specific --settings file.")
            let settings = try #require(values.first)
            let url = URL(filePath: settings, relativeTo: worktree).absoluteURL.resolvingSymlinksInPath()
            try #require(isInStorage(url), "The settings file must be in harness storage: \(url.path)")
            let config = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: url))
            let hooks = config.hooks["PreToolUse"]?.filter { $0.matches(tool) }.flatMap(\.hooks) ?? []
            let hook = try #require(hooks.first { $0.type == "command" }, "No PreToolUse command for \(tool.rawValue).")
            let command = try #require(hook.command)
            let regex = try NSRegularExpression(pattern: #"'([^']*)'|"([^"]*)"|([^\s'"]+)"#)
            let words = regex.matches(in: command, range: NSRange(command.startIndex..., in: command)).compactMap { match in
                (1...3).compactMap { Range(match.range(at: $0), in: command).map { String(command[$0]) } }.first
            }
            try #require(words.count == 6, "Expected agentos guard --tool claude-code --run <manifest>: \(command)")
            try #require(Array(words[1...4]) == ["guard", "--tool", "claude-code", "--run"])
            let helper = try guardCommand()
            try #require(words[0] == helper.path, "The hook must call the harness guard helper.")
            let manifest = URL(filePath: words[5], relativeTo: worktree).absoluteURL.resolvingSymlinksInPath()
            try #require(isInStorage(manifest), "The run scope must be in harness storage.")
            return GuardHook(settings: url, command: helper, manifest: manifest)
        }

        private func isInStorage(_ url: URL) -> Bool {
            url.path.hasPrefix(storage.resolvingSymlinksInPath().path + "/")
        }

        func invoke(_ hook: GuardHook, input: Data) async throws -> Data {
            try await invokeGuard(hook.command, arguments: ["guard", "--tool", "claude-code", "--run", hook.manifest.path],
                                  input: input)
        }

        func invokeGuard(_ command: URL, arguments: [String], input: Data) async throws -> Data {
            let stdin = root.appending(path: "hook-input-\(UUID().uuidString).json")
            try input.write(to: stdin)
            // Send stdin to the verified executable and argv; never evaluate a generated shell string.
            let result = try await ProcessRunner.run("/bin/sh",
                ["-c", #"exec "$@" < "$GH265_STDIN""#, "fixture", command.path] + arguments,
                in: worktree, timeout: HangGuard.timeout, log: root.appending(path: "hook-output.log"),
                environmentPolicy: .harness,
                environment: environment.merging(["GH265_STDIN": stdin.path]) { _, new in new })
            try #require(result.status == 0, "agentos guard failed: \(result.output)")
            return Data(result.output.utf8)
        }

        func seedClaudeConfiguration() throws {
            for (directory, text) in [(home, "Personal"), (worktree, "Project")] {
                let config = directory.appending(path: ".claude")
                try FileManager.default.createDirectory(at: config.appending(path: "rules"), withIntermediateDirectories: true)
                try Data("{\"env\":{\"FIXTURE\":\"\(text)\"}}\n".utf8).write(to: config.appending(path: "settings.json"))
                try Data("\(text) instructions\n".utf8).write(to: config.appending(path: "rules/style.md"))
            }
            try Data("# Project instructions\n".utf8).write(to: worktree.appending(path: "CLAUDE.md"))
        }

        func claudeConfiguration() throws -> [URL: Entry] {
            var entries: [URL: Entry] = [:]
            func read(_ url: URL) throws {
                var directory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) else { return }
                if directory.boolValue {
                    entries[url] = .directory
                    for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                        try read(child)
                    }
                } else {
                    entries[url] = .file(try Data(contentsOf: url))
                }
            }
            for url in [home.appending(path: ".claude"), worktree.appending(path: ".claude"),
                        worktree.appending(path: "CLAUDE.md")] { try read(url) }
            return entries
        }

        enum Entry: Equatable { case directory, file(Data) }

        func readyReconciler(runtime: any AgentRuntime, mode: AgentGuardMode) async throws -> (Reconciler, Ledger, NodeSpec) {
            let spec = NodeSpec(id: "wn-claude-guard", kind: .leaf, title: "Guard a Claude run",
                                intent: "Keep acceptance tests locked", acceptanceCriteria: ["Guard edits"],
                                touches: scope.predictedPaths)
            let tests = worktree.appending(path: scope.testFolder)
            try FileManager.default.createDirectory(at: tests, withIntermediateDirectories: true)
            try Data("// Locked fixture tests\n".utf8).write(to: worktree.appending(path: Tool.write.path))
            let ledger = try Ledger()
            try await ledger.append([
                LedgerEvent(node: spec.id, by: .reconciler, kind: .nodeCreated(spec: spec, ticket: spec.id)),
                LedgerEvent(node: spec.id, by: .human("Fixture operator"), kind: .gateOpened(.breakdown)),
                LedgerEvent(node: spec.id, by: .reconciler, kind: .testsFixed(digest: Hashing.digest(of: tests))),
                LedgerEvent(node: spec.id, by: .reconciler, kind: .phaseChanged(to: .ready)),
                LedgerEvent(node: spec.id, by: .human("Fixture operator"), kind: .gateOpened(.build)),
            ])
            let config = AgentRuntimeConfiguration(model: nil, effort: nil, fallbackModels: [], fallbackEfforts: [],
                extraReadableDirectories: [], deniedTools: [], protectedPaths: [], guardMode: mode, timeout: HangGuard.timeout)
            let team = AgentTeam(name: "Claude guard fixture",
                decomposer: RuntimeDecomposer(runtime: runtime, configuration: config),
                testAuthor: RuntimeTestAuthor(runtime: runtime, configuration: config),
                implementer: RuntimeImplementer(runtime: runtime, configuration: config))
            let reconciler = Reconciler(ledger: ledger, tracker: LocalTrackerAdapter(tracker: LocalTracker(store: nil)),
                external: NoExternal(), workspace: FixtureWorkspace(directory: worktree),
                artifacts: FileArtifactStore(directory: artifacts), checks: PassingChecks(), team: team)
            return (reconciler, ledger, spec)
        }
    }

    private struct FixtureWorkspace: Workspace {
        let directory: URL
        var testArea: String { "Tests/" }
        var agentContext: String { "" }
        func prepare() async throws {}
        func branch(for id: NodeID) -> String { "agentos/leaf/\(id)" }
        func worktree(for id: NodeID) -> URL { directory }
        func createWorktree(for id: NodeID) async throws -> URL { directory }
        func removeWorktree(for id: NodeID) async throws {}
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? { "candidate" }
        func head(of directory: URL) async throws -> String { "candidate" }
        func changedFiles(in directory: URL) async throws -> [String] { [Sample.predictedWrite.path] }
        func testFolder(for spec: NodeSpec) -> String { "Tests/Acceptance" }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {}
        func landOnMain(_ id: NodeID) async throws -> String { throw AgentFailure("Unexpected landing in Claude guard fixture.") }
        func existingComponents() -> [String] { ["Sources"] }
        func prepareBuild(in directory: URL) async throws {}
    }

    private struct NoExternal: ExternalDependencySource {
        func deliveredKeys() async -> Set<String> { [] }
    }

    private struct PassingChecks: CheckRunner {
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            CheckOutput(passed: true, summary: "Fixture passed", log: "")
        }
    }
}
