// API: AgentGuardCommand responds to hook JSON through an AgentToolHookAdapter,
// using the role, scope and mode in AgentGuardRun. It can read back the run's hits.
// CopilotCLI.agentGuard supplies effective mode, storage and the agentos executable.
// The launched preToolUse command uses `agentos guard --tool copilot --run <manifest>`.
// Review-only portion of AC1: Copilot wire and launch configuration code lives only
// in the Copilot adapter. The tests check behaviour, not where the code lives.

import AgentOSCore
import AgentOSTestSupport
import Darwin
import Foundation
import Testing
@testable import AgentOSAdapters

@Suite struct GH_201Tests {
    @Test("AC1: Copilot gets the core rule's denial reason; allow and warn permit the call",
          arguments: Call.allCases)
    func copilotRepliesUsingTheCoreRule(call: Call) throws {
        let files = try Files()
        defer { files.remove() }
        let run = files.run()
        let ruling = AgentGuardRule.evaluate(role: run.role, scope: run.scope, call: call.neutral)
        #expect(ruling.decision == call.decision)

        let reply = try Self.copilotReply(AgentGuardCommand.respond(
            to: call.copilotInput(in: files.worktree), using: CopilotHookAdapter(), run: run))
        #expect(reply.decision == (call.decision == .deny ? "deny" : "allow"))
        if call.decision == .deny {
            let reason = try #require(ruling.reason)
            #expect(reply.reason == reason)
        }
    }

    @Test("AC1: the same edit is permitted for a test author and warn mode never denies",
          arguments: [AgentGuardMode.enforce, .warn])
    func roleAndEffectiveModeChangeTheReply(mode: AgentGuardMode) throws {
        let files = try Files()
        defer { files.remove() }
        let input = try Call.lockedEdit.copilotInput(in: files.worktree)
        let implementer = try Self.copilotReply(AgentGuardCommand.respond(
            to: input, using: CopilotHookAdapter(), run: files.run(mode: mode)))
        #expect(implementer.decision == (mode == .enforce ? "deny" : "allow"))
        let author = try Self.copilotReply(AgentGuardCommand.respond(
            to: input, using: CopilotHookAdapter(), run: files.run(role: .testAuthor)))
        #expect(author.decision == "allow")
    }

    @Test("AC2: a fake protocol gets the same effective decisions as Copilot",
          arguments: Call.allCases, [AgentGuardMode.enforce, .warn])
    func fakeToolAndCopilotMakeTheSameDecisions(call: Call, mode: AgentGuardMode) throws {
        let files = try Files()
        defer { files.remove() }
        let copilot = files.run(id: "copilot", mode: mode)
        let fake = files.run(id: "fake", mode: mode)
        let wire = try JSONEncoder().encode(FakeHook.Request(
            action: call.neutral.kind, files: call.neutral.paths, shell: call.neutral.command))
        let fakeReply = try JSONDecoder().decode(FakeHook.Response.self, from: AgentGuardCommand.respond(
            to: wire, using: FakeHook(), run: fake))
        let copilotReply = try Self.copilotReply(AgentGuardCommand.respond(
            to: call.copilotInput(in: files.worktree), using: CopilotHookAdapter(), run: copilot))

        let effective: AgentGuardDecision = call.decision == .deny && mode == .warn ? .warn : call.decision
        #expect(fakeReply.proceed == (effective != .deny))
        #expect(copilotReply.decision == (fakeReply.proceed ? "allow" : "deny"))
        if effective == .deny { #expect(fakeReply.explanation == copilotReply.reason) }
        let fakeHits = try AgentGuardCommand.readHits(at: fake.hitRecord)
        let copilotHits = try AgentGuardCommand.readHits(at: copilot.hitRecord)
        #expect(fakeHits.map(\.decision) == (effective == .allow ? [] : [effective]))
        #expect(fakeHits.map(\.decision) == copilotHits.map(\.decision))
        #expect(fakeHits.map(\.rule) == copilotHits.map(\.rule))
        #expect(fakeHits.map(\.target) == copilotHits.map(\.target))
    }

    @Test("Fixture probe: the fake adapter round-trips and the scripted Copilot captures real arguments")
    func fixturesWorkWithoutAGuard() async throws {
        let call = Call.predictedEdit
        let request = try JSONEncoder().encode(FakeHook.Request(action: .write, files: [call.path], shell: nil))
        #expect(try FakeHook().toolCall(from: request) == call.neutral)
        let response = try FakeHook().reply(denialReason: "Fixture reason")
        #expect(try JSONDecoder().decode(FakeHook.Response.self, from: response)
            == FakeHook.Response(proceed: false, explanation: "Fixture reason"))

        let files = try Files()
        defer { files.remove() }
        try files.makeGitFixture()
        let status = try await files.gitStatus()
        #expect(status == "?? untracked-fixture.txt\n")
        let probe = try LaunchProbe(in: files.root)
        let cli = files.cli(executable: probe.executable)
        try await probe.observe { try await cli.run("probe", in: files.worktree, log: files.log) } inspect: { launch in
            #expect(launch.arguments == cli.arguments(prompt: "probe", in: files.worktree))
            let hooks = try launch.hooks()
            #expect(hooks.isEmpty)
        }
        for path in RunPath.allCases {
            let roleProbe = try LaunchProbe(in: files.root)
            let roleCLI = files.cli(executable: roleProbe.executable)
            try await roleProbe.observe { try await files.launch(path, cli: roleCLI) } inspect: { launch in
                #expect(launch.arguments.contains("-p"))
            }
        }

        let plugin = files.storage.appending(path: "fixture plugin")
        try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        let manifest = files.storage.appending(path: "fixture scope.json")
        let command = "'/harness/agentos' guard --tool copilot --run '\(manifest.path)'"
        let config = ["hooks": ["preToolUse": [["type": "command", "bash": command]]]]
        try JSONSerialization.data(withJSONObject: config).write(to: plugin.appending(path: "hooks.json"))
        let hook = try #require(try Launch(arguments: ["--plugin-dir", plugin.path], environmentHome: "").hooks().first)
        #expect(try hook.manifest().path == manifest.path)
    }

    @Test("AC3: each Copilot role launches with a preToolUse guard in enforce and warn mode",
          arguments: RunPath.allCases, [AgentGuardMode.enforce, .warn])
    func everyCopilotRoleLaunchesWithAGuard(path: RunPath, mode: AgentGuardMode) async throws {
        let files = try Files()
        defer { files.remove() }
        let probe = try LaunchProbe(in: files.root)
        var cli = files.cli(executable: probe.executable)
        cli.agentGuard = try files.configuration(mode)
        let configured = cli
        try await probe.observe { try await files.launch(path, cli: configured) } inspect: { launch in
            let hook = try #require(try launch.hooks().first, "No preToolUse hook was passed to Copilot for \(path).")
            let args = try hook.guardArguments()
            #expect(args.first == configured.agentGuard?.command.path)
            let run = try hook.readRun()
            #expect(run.mode == mode)
            if let role = path.role { #expect(run.role == role) }
        }
    }

    @Test("AC4: off keeps the same Copilot launch arguments and configures no hook")
    func offLaunchMatchesTheUnguardedLaunch() async throws {
        let files = try Files()
        defer { files.remove() }
        let baseline = try LaunchProbe(in: files.root)
        let off = try LaunchProbe(in: files.root)
        let baselineCLI = files.cli(executable: baseline.executable)
        let unguardedArguments = try await baseline.observe {
            try await files.launch(.implementer, cli: baselineCLI)
        } inspect: { $0.arguments }
        var cli = files.cli(executable: off.executable)
        cli.agentGuard = try files.configuration(.off)
        let configured = cli
        try await off.observe { try await files.launch(.implementer, cli: configured) } inspect: { launch in
            #expect(launch.arguments == unguardedArguments)
            let hooks = try launch.hooks()
            #expect(hooks.isEmpty)
        }
    }

    @Test("AC5: guard files are per-run in harness storage, not Copilot home or the worktree")
    func twoRunsKeepTheirConfigurationAndScopesInHarnessStorage() async throws {
        let files = try Files()
        defer { files.remove() }
        try files.makeGitFixture()
        let homeBefore = try files.homeContents()
        let gitBefore = try await files.gitStatus()
        var configuredPaths = Set<URL>()
        var manifestPaths = Set<URL>()

        for id in ["first-run", "second-run"] {
            let probe = try LaunchProbe(in: files.root)
            var cli = files.cli(executable: probe.executable)
            cli.agentGuard = try files.configuration(.enforce)
            let configured = cli
            let paths = try await probe.observe {
                try await files.launch(.implementer, cli: configured, id: id)
            } inspect: { launch in
                let hook = try #require(try launch.hooks().first, "Copilot was launched without its run-specific hook.")
                let manifest = try hook.manifest()
                #expect(files.isInStorage(hook.file))
                #expect(files.isInStorage(manifest))
                let run = try hook.readRun()
                #expect(run.id == id)
                #expect(run.scope.directory.standardizedFileURL.path == files.worktree.path)
                #expect(run.scope.recordedTestFiles.contains(Call.lockedEdit.path))
                #expect(run.scope.testsLocked)
                #expect(try files.homeContents() == homeBefore)
                #expect(try await files.gitStatus() == gitBefore)
                return (hook.file, manifest)
            }
            #expect(configuredPaths.insert(paths.0).inserted, "A new run needs its own hook configuration.")
            #expect(manifestPaths.insert(paths.1).inserted, "A new run needs its own write scope.")
            #expect(try files.homeContents() == homeBefore)
            #expect(try await files.gitStatus() == gitBefore)
        }
    }

    @Test("AC6: the configured command logs hits before Copilot exits and the harness reads both afterwards",
          arguments: [AgentGuardMode.enforce, .warn])
    func configuredHookAppendsHitsDuringTheRunAndHandsThemBack(mode: AgentGuardMode) async throws {
        let files = try Files()
        defer { files.remove() }
        let probe = try LaunchProbe(in: files.root)
        var cli = files.cli(executable: probe.executable)
        cli.agentGuard = try files.configuration(mode)
        let configured = cli
        let recording = AgentRunRecording()
        let persisted = try await probe.observe {
            try await AgentRunRecording.$current.withValue(recording) {
                try await files.launch(.implementer, cli: configured)
            }
        } inspect: { launch in
            let hook = try #require(try launch.hooks().first, "No hook was available to send live tool calls to.")
            let run = try hook.readRun()
            #expect(files.isInStorage(run.hitRecord))
            AgentLog.append("Earlier fixture output", to: files.log)
            for call in [Call.predictedEdit, .lockedEdit, .unpredictedEdit] {
                let reply = try await files.invoke(hook, call: call)
                #expect(reply.decision == (mode == .enforce && call == .lockedEdit ? "deny" : "allow"))
            }
            let hits = try AgentGuardCommand.readHits(at: run.hitRecord)
            #expect(hits.map(\.decision) == [mode == .enforce ? .deny : .warn, .warn])
            #expect(hits.map { files.relativeTarget($0.target) } == [Call.lockedEdit.path, Call.unpredictedEdit.path])
            let expectedRules = [Call.lockedEdit, .unpredictedEdit].map {
                AgentGuardRule.evaluate(role: run.role, scope: run.scope, call: $0.neutral).rule
            }
            #expect(hits.map { Optional($0.rule) } == expectedRules)
            let live = try String(contentsOf: files.log, encoding: .utf8)
            #expect(live.contains("Earlier fixture output"), "Adding hits must not replace the live log.")
            for hit in hits {
                #expect(!hit.rule.isEmpty)
                #expect(live.split(separator: "\n").contains { line in
                    let decision = line.localizedCaseInsensitiveContains(hit.decision.rawValue)
                        || (hit.decision == .deny && line.localizedCaseInsensitiveContains("denied"))
                    return line.contains(hit.rule) && line.contains(files.relativeTarget(hit.target)) && decision
                }, "The same hit's rule, target and decision must be visible while Copilot is still running.")
            }
            return hits
        }
        #expect(recording.guardHits == persisted)
    }

    enum Call: CaseIterable, Sendable {
        case predictedEdit, lockedEdit, unpredictedEdit, lockedRead, deniedShell

        var path: String {
            switch self {
            case .predictedEdit: "Sources/Planned.swift"
            case .lockedEdit, .lockedRead: "Tests/GH_201Tests/Acceptance.swift"
            case .unpredictedEdit: "Sources/Unplanned.swift"
            case .deniedShell: ""
            }
        }

        var decision: AgentGuardDecision {
            switch self {
            case .predictedEdit, .lockedRead: .allow
            case .lockedEdit, .deniedShell: .deny
            case .unpredictedEdit: .warn
            }
        }

        var neutral: AgentToolCall {
            switch self {
            case .lockedRead: AgentToolCall(kind: .read, paths: [path])
            case .deniedShell: AgentToolCall(kind: .shell, command: "git push")
            default: AgentToolCall(kind: .write, paths: [path])
            }
        }

        func copilotInput(in directory: URL) throws -> Data {
            let tool: String
            let fields: [String: String]
            switch self {
            case .lockedRead: (tool, fields) = ("view", ["path": path])
            case .deniedShell: (tool, fields) = ("bash", ["command": "git push"])
            default: (tool, fields) = ("edit", ["path": path, "old_str": "old code", "new_str": "new code"])
            }
            let args = try JSONSerialization.data(withJSONObject: fields)
            return try JSONSerialization.data(withJSONObject: [
                "sessionId": "fixture-session", "timestamp": 1, "cwd": directory.path,
                "toolName": tool, "toolArgs": String(decoding: args, as: UTF8.self),
            ])
        }
    }

    enum RunPath: CaseIterable, Sendable {
        case decomposer, testAuthor, implementer, owner, diagnoser, reviewer

        var role: AgentRole? {
            switch self {
            case .decomposer: .decomposer
            case .testAuthor: .testAuthor
            case .implementer: .implementer
            case .owner: .owner
            case .diagnoser: .diagnoser
            case .reviewer: nil
            }
        }
    }

    private struct FakeHook: AgentToolHookAdapter {
        struct Request: Codable { let action: AgentToolCall.Kind; let files: [String]; let shell: String? }
        struct Response: Codable, Equatable { let proceed: Bool; let explanation: String? }

        func toolCall(from input: Data) throws -> AgentToolCall {
            let request = try JSONDecoder().decode(Request.self, from: input)
            return AgentToolCall(kind: request.action, paths: request.files, command: request.shell)
        }

        func reply(denialReason: String?) throws -> Data {
            try JSONEncoder().encode(Response(proceed: denialReason == nil, explanation: denialReason))
        }
    }

    private struct CopilotReply: Decodable {
        let permissionDecision: String?
        let permissionDecisionReason: String?
        var decision: String { permissionDecision ?? "allow" }
        var reason: String? { permissionDecisionReason }
    }

    private static func copilotReply(_ data: Data) throws -> CopilotReply {
        try JSONDecoder().decode(CopilotReply.self, from: data)
    }
}

private extension GH_201Tests {
    struct Files: Sendable {
        let root: URL
        var worktree: URL { root.appending(path: "worktree") }
        var home: URL { root.appending(path: "personal Copilot home") }
        var storage: URL { root.appending(path: "harness storage") }
        var log: URL { storage.appending(path: "live.log") }
        var spec: NodeSpec {
            NodeSpec(id: "wn-guard-fixture", kind: .leaf, title: "Guard fixture", intent: "Test a guarded launch",
                     acceptanceCriteria: ["Guard tool calls"], touches: [Call.predictedEdit.path])
        }

        init() throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: "GH-201 fixture \(UUID().uuidString)")
            for directory in [worktree, storage, home.appending(path: "hooks")] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try Data("{ \"model\": \"personal-fixture\" }\n".utf8).write(to: home.appending(path: "settings.json"))
            try Data("{ \"version\": 1, \"hooks\": {} }\n".utf8).write(to: home.appending(path: "hooks/personal.json"))
        }

        func remove() {
            do { try FileManager.default.removeItem(at: root) }
            catch { Issue.record("Could not remove guard test fixture: \(error)") }
        }

        func cli(executable: URL) -> CopilotCLI {
            var cli = CopilotCLI(executable: executable.path, timeout: HangGuard.timeout)
            cli.environment["COPILOT_HOME"] = home.path
            cli.cliSettings = home.appending(path: "settings.json")
            return cli
        }

        func configuration(_ mode: AgentGuardMode) throws -> CopilotGuardConfiguration {
            let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            let candidates = [Bundle.main.bundleURL.deletingLastPathComponent().appending(path: "agentos"),
                              package.appending(path: ".build/debug/agentos")]
            let executable = try #require(candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) })
            return CopilotGuardConfiguration(mode: mode, storage: storage, command: executable)
        }

        func run(id: RunID = "guard-fixture", role: AgentRole = .implementer,
                 mode: AgentGuardMode = .enforce) -> AgentGuardRun {
            AgentGuardRun(id: id, role: role, mode: mode, scope: AgentWriteScope(
                directory: worktree, predictedPaths: spec.touches + (role == .testAuthor ? ["Tests/"] : []),
                testArea: "Tests/", testFolder: "Tests/GH_201Tests",
                recordedTestFiles: [Call.lockedEdit.path], testsLocked: role == .implementer),
                liveLog: log, hitRecord: storage.appending(path: "\(id).jsonl"))
        }

        func launch(_ path: RunPath, cli: CopilotCLI, id: RunID = "guard-fixture") async throws -> String {
            let team = AgentTeam.copilot(cli, pipeline: .singleOwner)
            let task = AgentTask(spec: spec, run: id, directory: worktree, testFolder: "Tests/GH_201Tests",
                                 scratchDirectory: worktree.appending(path: ".agentos/scratch/\(id)"), log: log,
                                 testArea: "Tests/", recordedTestFiles: [Call.lockedEdit.path],
                                 acceptanceTestsLocked: path == .implementer)
            switch path {
            case .decomposer:
                _ = try await team.decomposer.proposeChildren(BreakdownRequest(spec: spec, log: log, codebase: worktree))
            case .testAuthor:
                _ = try await team.testAuthor.writeAcceptanceTests(task)
            case .implementer:
                _ = try await team.implementer.implement(task)
            case .owner:
                let owner = try #require(team.owner)
                _ = try await owner.build(task)
            case .diagnoser:
                _ = try await CopilotDiagnoser(cli: cli).diagnose(DiagnosisRequest(
                    ticketKey: "fixture", title: spec.title, acceptanceCriteria: spec.acceptanceCriteria,
                    escalation: "Explain the fixture", history: [], logs: [], directory: worktree, log: log))
            case .reviewer:
                _ = try await CopilotReviewer(cli: cli).review(ReviewRequest(
                    stage: .change, spec: spec, acceptanceTests: [:], context: ReviewContext(
                        baseBranch: "main", commit: "candidate", fullDiff: "", changedFiles: [],
                        recentChanges: [], uiEvidence: nil), directory: worktree, log: log))
            }
            return try String(contentsOf: log, encoding: .utf8)
        }

        func makeGitFixture() throws {
            // An empty repository for read-only git status; no git command creates or updates refs or the index.
            let git = worktree.appending(path: ".git")
            for directory in [git.appending(path: "refs"), git.appending(path: "objects")] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try Data("ref: refs/heads/main\n".utf8).write(to: git.appending(path: "HEAD"))
            try Data("fixture\n".utf8).write(to: worktree.appending(path: "untracked-fixture.txt"))
        }

        func gitStatus() async throws -> String {
            let result = try await ProcessRunner.run(
                "/usr/bin/git", ["status", "--porcelain", "--untracked-files=all", "--ignored"],
                in: worktree, timeout: HangGuard.timeout, log: root.appending(path: "status.log"),
                environmentPolicy: .harness,
                environment: ["GIT_OPTIONAL_LOCKS": "0", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"])
            try #require(result.status == 0, "\(result.output)")
            return result.output
        }

        func homeContents() throws -> [String: Data] {
            let paths = try FileManager.default.subpathsOfDirectory(atPath: home.path)
            return try paths.reduce(into: [:]) { result, path in
                let url = home.appending(path: path)
                if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    result[path] = try Data(contentsOf: url)
                }
            }
        }

        func isInStorage(_ file: URL) -> Bool {
            file.resolvingSymlinksInPath().path.hasPrefix(storage.resolvingSymlinksInPath().path + "/")
        }

        func relativeTarget(_ path: String) -> String {
            let prefix = worktree.path + "/"
            return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
        }

        func invoke(_ hook: Hook, call: Call) async throws -> CopilotReply {
            let command = try hook.guardArguments()
            try #require(command.first == (try configuration(.enforce)).command.path)
            let input = root.appending(path: "hook-input.json")
            try call.copilotInput(in: worktree).write(to: input)
            // Forward verified argv and stdin without evaluating the generated shell command.
            let result = try await ProcessRunner.run("/bin/sh",
                ["-c", #"exec "$@" < "$GUARD_FIXTURE_STDIN""#, "guard-fixture"] + command,
                in: worktree, timeout: HangGuard.timeout, log: root.appending(path: "hook-output.log"),
                environmentPolicy: .harness,
                environment: ["GUARD_FIXTURE_STDIN": input.path])
            try #require(result.status == 0, "\(result.output)")
            return try copilotReply(Data(result.output.utf8))
        }
    }

    struct LaunchProbe {
        let base: URL
        let executable: URL
        let release: FileHandle

        init(in root: URL) throws {
            base = root.appending(path: "probe-\(UUID().uuidString)")
            executable = base.appending(path: "copilot")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let fifo = base.appending(path: "release").path
            guard mkfifo(fifo, 0o600) == 0 else { throw POSIXError(.EIO) }
            let descriptor = open(fifo, O_RDWR | O_CLOEXEC)
            guard descriptor >= 0 else { throw POSIXError(.EIO) }
            release = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            let script = #"""
                #!/bin/sh
                set -eu
                here=$(/usr/bin/dirname "$0")
                printf '%s\0' "$@" > "$here/arguments"
                printf '%s' "${COPILOT_HOME:-}" > "$here/home"
                : > "$here/ready"
                IFS= read -r line < "$here/release"
                printf '%s\n' '{"questions":["Fixture question?"],"passed":true,"findings":[],"cause":"fixture","nextStep":"read the log"}'
                """#
            try Data((script + "\n").utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func observe<T: Sendable>(_ launch: @escaping @Sendable () async throws -> String,
                                  inspect: (Launch) async throws -> T) async throws -> T {
            let agent = Task { try await launch() }
            do {
                try await eventually("Scripted Copilot recorded its launch") {
                    FileManager.default.fileExists(atPath: base.appending(path: "ready").path)
                }
                let bytes = try Data(contentsOf: base.appending(path: "arguments"))
                let arguments = String(decoding: bytes, as: UTF8.self).components(separatedBy: "\0").dropLast()
                let home = try String(contentsOf: base.appending(path: "home"), encoding: .utf8)
                let result = try await inspect(Launch(arguments: Array(arguments), environmentHome: home))
                try release.write(contentsOf: Data("finish\n".utf8))
                _ = try await agent.value
                return result
            } catch {
                agent.cancel()
                _ = await agent.result
                throw error
            }
        }
    }

    struct Launch: Sendable {
        let arguments: [String]
        let environmentHome: String

        func hooks() throws -> [Hook] {
            let plugins = zip(arguments, arguments.dropFirst()).compactMap { flag, value in
                flag == "--plugin-dir" ? URL(filePath: value) : nil
            }
            var configs = plugins.flatMap { [$0.appending(path: "hooks/hooks.json"), $0.appending(path: "hooks.json")] }
            // Do not inspect the user's real home, even if a broken launch left it as the default.
            if !environmentHome.isEmpty {
                let home = URL(filePath: environmentHome)
                if home.pathComponents.contains(where: { $0.hasPrefix("GH-201 fixture ") }) {
                    configs.append(home.appending(path: "settings.json"))
                    let folder = home.appending(path: "hooks")
                    if FileManager.default.fileExists(atPath: folder.path) {
                        configs += try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                            .filter { $0.pathExtension == "json" }
                    }
                }
            }
            return try configs.filter { FileManager.default.fileExists(atPath: $0.path) }.flatMap { file in
                let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
                let stages = json?["hooks"] as? [String: Any]
                let commands = stages?["preToolUse"] as? [[String: Any]] ?? []
                return commands.compactMap { hook -> Hook? in
                    guard hook["type"] as? String == "command",
                          let command = (hook["bash"] ?? hook["command"]) as? String else { return nil }
                    return Hook(file: file, command: command)
                }
            }
        }
    }

    struct Hook {
        let file: URL
        let command: String

        func guardArguments() throws -> [String] {
            let regex = try NSRegularExpression(pattern: #"'([^']*)'|"([^"]*)"|([^\s'"]+)"#)
            let words = regex.matches(in: command, range: NSRange(command.startIndex..., in: command)).compactMap { match in
                (1...3).compactMap { Range(match.range(at: $0), in: command).map { String(command[$0]) } }.first
            }
            try #require(words.count == 6, "Expected agentos guard --tool copilot --run <manifest>: \(command)")
            try #require(Array(words[1...4]) == ["guard", "--tool", "copilot", "--run"])
            return words
        }

        func manifest() throws -> URL { URL(filePath: try guardArguments()[5]) }

        func readRun() throws -> AgentGuardRun {
            try JSONDecoder().decode(AgentGuardRun.self, from: Data(contentsOf: manifest()))
        }
    }
}
